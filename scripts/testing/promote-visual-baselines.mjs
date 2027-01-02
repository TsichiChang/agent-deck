#!/usr/bin/env node
import { createHash } from 'node:crypto'
import { copyFile, mkdir, readFile, writeFile } from 'node:fs/promises'
import { basename, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

const DEFAULT_CANDIDATES_DIR = '.build/test-results/visual-candidates'
const DEFAULT_BASELINES_DIR = 'Tests/AgentDeckComponentTests/VisualBaselines'

const DISALLOWED_AUTOMATED_APPROVERS = new Set([
  'agent',
  'ai',
  'auto',
  'automated',
  'bot',
  'ci',
  'claude',
  'codex',
  'copilot',
  'github-actions',
  'robot',
  'system',
])

function sha256Hex(buffer) {
  return createHash('sha256').update(buffer).digest('hex')
}

export function validateHumanApprover(raw) {
  const trimmed = String(raw ?? '').trim()
  if (!trimmed) {
    throw new Error('Missing required --approved-by <human-reviewer>: promoting visual baselines requires explicit human review.')
  }
  const normalized = trimmed.toLowerCase()
  if (DISALLOWED_AUTOMATED_APPROVERS.has(normalized) || /(^|[-_\s])(bot|agent|ci|auto)([-_\s]|$)/i.test(trimmed)) {
    throw new Error(`Invalid --approved-by "${trimmed}": must identify a human reviewer (automated/agent identities are not permitted).`)
  }
  return trimmed
}

export async function promoteVisualBaselines({
  cwd = process.cwd(),
  candidatesDir = DEFAULT_CANDIDATES_DIR,
  baselinesDir = DEFAULT_BASELINES_DIR,
  approvedBy,
  note = null,
  only = [],
  dryRun = false,
  now = new Date().toISOString(),
} = {}) {
  const reviewer = validateHumanApprover(approvedBy)
  const candidatesAbs = resolve(cwd, candidatesDir)
  const baselinesAbs = resolve(cwd, baselinesDir)
  const candidatesManifestPath = join(candidatesAbs, 'candidates-manifest.json')

  let candidatesManifest
  try {
    candidatesManifest = JSON.parse(await readFile(candidatesManifestPath, 'utf8'))
  } catch (error) {
    throw new Error(`Cannot read candidates manifest at ${candidatesManifestPath}: ${error.message}`)
  }

  const allCandidates = Array.isArray(candidatesManifest.candidates) ? candidatesManifest.candidates : []
  if (allCandidates.length === 0) {
    throw new Error(`Candidates manifest at ${candidatesManifestPath} contains zero candidates.`)
  }

  const onlySet = new Set(only.filter(Boolean))
  const selected = onlySet.size > 0
    ? allCandidates.filter(c => onlySet.has(c.id))
    : allCandidates

  if (selected.length === 0) {
    throw new Error(`No candidates matched --only selector: ${[...onlySet].join(', ')}`)
  }

  // Verify every selected candidate PNG exists and matches its manifest SHA-256 BEFORE modifying any baseline.
  const verifiedCandidates = []
  for (const cand of selected) {
    const safeFile = basename(cand.candidateFile)
    const candidatePath = join(candidatesAbs, safeFile)
    const pngBytes = await readFile(candidatePath)
    const actualSha = sha256Hex(pngBytes)
    if (cand.candidateSha256 && actualSha !== cand.candidateSha256) {
      throw new Error(
        `SHA-256 mismatch for candidate '${cand.id}' (${safeFile}): expected ${cand.candidateSha256}, actual ${actualSha}. Refusing to promote.`,
      )
    }
    verifiedCandidates.push({
      cand,
      safeFile,
      candidatePath,
      sha256: actualSha,
    })
  }

  const baselineManifestPath = join(baselinesAbs, 'manifest.json')
  let existingManifest = null
  try {
    existingManifest = JSON.parse(await readFile(baselineManifestPath, 'utf8'))
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error
  }

  const candidateEnv = candidatesManifest.environment
  if (!candidateEnv || typeof candidateEnv.osMajorVersion !== 'number') {
    throw new Error(`Candidates manifest at ${candidatesManifestPath} is missing environment.osMajorVersion.`)
  }
  const osProfileKey = String(candidateEnv.osMajorVersion)

  // Preserve/migrate any existing OS profiles without clobbering other macOS versions.
  const environments = {}
  if (existingManifest?.environments && typeof existingManifest.environments === 'object') {
    for (const [key, profile] of Object.entries(existingManifest.environments)) {
      if (profile && typeof profile === 'object') {
        environments[key] = profile
      }
    }
  } else if (existingManifest?.environment && typeof existingManifest.environment.osMajorVersion === 'number') {
    const legacyKey = String(existingManifest.environment.osMajorVersion)
    environments[legacyKey] = {
      environment: existingManifest.environment,
      directory: '.',
      approvedBy: existingManifest.approvedBy ?? 'unknown',
      approvedAt: existingManifest.approvedAt ?? now,
      note: existingManifest.note ?? null,
      baselines: Array.isArray(existingManifest.baselines) ? existingManifest.baselines : [],
    }
  }

  const existingProfile = environments[osProfileKey] ?? null
  const existingKeys = Object.keys(environments)
  const targetDirectory = existingProfile?.directory
    ?? (existingKeys.length === 0 ? '.' : `macos-${osProfileKey}`)
  const targetBaselinesAbs = targetDirectory === '.'
    ? baselinesAbs
    : resolve(baselinesAbs, targetDirectory)

  const mergedById = new Map()
  for (const entry of existingProfile?.baselines ?? []) {
    mergedById.set(entry.id, entry)
  }

  const promoted = []
  for (const item of verifiedCandidates) {
    const { cand, safeFile, sha256 } = item
    const nextEntry = {
      id: cand.id,
      surface: cand.surface,
      variant: cand.variant,
      file: safeFile,
      logicalWidth: cand.logicalWidth,
      logicalHeight: cand.logicalHeight,
      pixelWidth: cand.pixelWidth,
      pixelHeight: cand.pixelHeight,
      backingScale: cand.backingScale,
      appearance: cand.appearance,
      sha256,
      description: cand.description ?? '',
    }
    mergedById.set(cand.id, nextEntry)
    promoted.push({
      id: cand.id,
      file: targetDirectory === '.' ? safeFile : `${targetDirectory}/${safeFile}`,
      status: cand.status,
      previousSha256: cand.baselineSha256 ?? null,
      newSha256: sha256,
      changedPixels: cand.changedPixels ?? 0,
      totalPixels: cand.totalPixels ?? 0,
    })
  }

  const nextProfile = {
    environment: candidateEnv,
    directory: targetDirectory,
    approvedBy: reviewer,
    approvedAt: now,
    note: note ?? null,
    baselines: [...mergedById.values()].sort((a, b) => a.id.localeCompare(b.id)),
  }
  environments[osProfileKey] = nextProfile

  const sortedEnvironments = Object.fromEntries(
    Object.keys(environments)
      .sort((a, b) => Number(a) - Number(b) || a.localeCompare(b))
      .map(key => [key, environments[key]]),
  )

  const rootProfile = Object.values(sortedEnvironments).find(p => (p.directory ?? '.') === '.') ?? nextProfile

  const updatedManifest = {
    schemaVersion: 1,
    environment: rootProfile.environment,
    approvedBy: rootProfile.approvedBy,
    approvedAt: rootProfile.approvedAt,
    note: rootProfile.note ?? null,
    baselines: rootProfile.baselines,
    environments: sortedEnvironments,
  }

  if (!dryRun) {
    await mkdir(targetBaselinesAbs, { recursive: true })
    for (const item of verifiedCandidates) {
      await copyFile(item.candidatePath, join(targetBaselinesAbs, item.safeFile))
    }
    await writeFile(baselineManifestPath, JSON.stringify(updatedManifest, null, 2) + '\n', 'utf8')

    const approvalLogPath = join(baselinesAbs, 'approval-log.json')
    let approvalLog = { schemaVersion: 1, entries: [] }
    try {
      approvalLog = JSON.parse(await readFile(approvalLogPath, 'utf8'))
    } catch (error) {
      if (error?.code !== 'ENOENT') throw error
    }
    approvalLog.entries = Array.isArray(approvalLog.entries) ? approvalLog.entries : []
    approvalLog.entries.push({
      approvedAt: now,
      approvedBy: reviewer,
      note: note ?? null,
      osProfileKey,
      directory: targetDirectory,
      environment: candidateEnv,
      promoted,
    })
    await writeFile(approvalLogPath, JSON.stringify(approvalLog, null, 2) + '\n', 'utf8')
  }

  return {
    dryRun,
    approvedBy: reviewer,
    approvedAt: now,
    note: note ?? null,
    osProfileKey,
    directory: targetDirectory,
    baselinesDir: baselinesAbs,
    promoted,
    totalBaselines: nextProfile.baselines.length,
    availableOSProfiles: Object.keys(sortedEnvironments),
  }
}

function parseArgs(argv) {
  const opts = {
    cwd: process.cwd(),
    candidatesDir: DEFAULT_CANDIDATES_DIR,
    baselinesDir: DEFAULT_BASELINES_DIR,
    approvedBy: null,
    note: null,
    only: [],
    dryRun: false,
    json: false,
    help: false,
  }
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    switch (arg) {
      case '-h':
      case '--help':
        opts.help = true
        break
      case '--dry-run':
        opts.dryRun = true
        break
      case '--json':
        opts.json = true
        break
      case '--cwd':
        opts.cwd = resolve(process.cwd(), argv[++i])
        break
      case '--candidates-dir':
        opts.candidatesDir = argv[++i]
        break
      case '--baselines-dir':
        opts.baselinesDir = argv[++i]
        break
      case '--approved-by':
        opts.approvedBy = argv[++i]
        break
      case '--note':
        opts.note = argv[++i]
        break
      case '--only':
        opts.only.push(argv[++i])
        break
      default:
        throw new Error(`Unknown option: ${arg}`)
    }
  }
  return opts
}

function printHelp() {
  process.stdout.write(`Usage: node scripts/testing/promote-visual-baselines.mjs --approved-by <human-reviewer> [options]

Promotes human-reviewed visual snapshot candidates from ${DEFAULT_CANDIDATES_DIR} into ${DEFAULT_BASELINES_DIR}.
Never run without visually reviewing candidate PNGs first.

Options:
  --approved-by <name>       Required human reviewer name (automated/bot/agent identities are rejected)
  --note <text>              Optional review note recorded in approval-log.json and manifest.json
  --only <snapshot-id>       Repeatable: promote only specific snapshot ID(s)
  --candidates-dir <dir>     Override candidate directory (default: ${DEFAULT_CANDIDATES_DIR})
  --baselines-dir <dir>      Override committed baselines directory (default: ${DEFAULT_BASELINES_DIR})
  --dry-run                  Preview promotion without modifying committed baselines
  --json                     Emit JSON output
  -h, --help                 Show this help
`)
}

const isMain = process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)
if (isMain) {
  try {
    const opts = parseArgs(process.argv.slice(2))
    if (opts.help) {
      printHelp()
      process.exit(0)
    }
    const result = await promoteVisualBaselines(opts)
    if (opts.json) {
      process.stdout.write(JSON.stringify(result, null, 2) + '\n')
    } else {
      const prefix = result.dryRun ? '[DRY-RUN] Would promote' : 'Promoted'
      process.stdout.write(`${prefix} ${result.promoted.length} visual baseline(s) (approvedBy=${result.approvedBy}):\n`)
      for (const item of result.promoted) {
        process.stdout.write(`  - ${item.id} (${item.status}, sha256=${item.newSha256.slice(0, 12)})\n`)
      }
    }
  } catch (error) {
    process.stderr.write(`${error.message}\n`)
    process.exit(1)
  }
}
