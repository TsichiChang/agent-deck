#!/usr/bin/env node
import { spawnSync } from 'node:child_process'
import { mkdir, readFile, writeFile } from 'node:fs/promises'
import { dirname, posix, relative, resolve, sep } from 'node:path'
import {
  DEFAULT_NODE_SUITES,
  EXIT_CODES,
  buildManifest,
  diffManifests,
  exitCodeForManifestStatus,
  recordCrossCommitChange,
} from './inventory.mjs'

const DEFAULT_BASELINE_PATH = 'docs/testing/test-inventory-baseline.json'
const DEFAULT_MANIFEST_OUT = '.build/test-results/manifest.json'
const DEFAULT_RUN_OUT = '.build/test-results/run-summary.json'

function printHelp() {
  process.stdout.write(`Usage: ./test.sh [options]

Daily test entrypoint with deterministic pre-run manifest discovery and diffing.

Modes:
  (default)                   Generate pre-run manifest, then execute selected Swift & Node suites
  --list                      List discovered test manifest without executing any tests
  --diff <base> [head]        Compare two manifest JSON files (if head omitted, discovers live manifest)
  --diff-baseline             Compare ${DEFAULT_BASELINE_PATH} against live manifest

Selection & Discovery Options:
  --suite <selector>          Repeatable: all, swift, node, swift:<Target>, node:<name>
  --filter <regex>            Filter test cases by regular expression
  --skip-build                Skip 'swift build --build-tests' during Swift discovery/execution
  --cwd <dir>                 Override working directory (default: repo root)
  --node-suite <id>=<dir>     Override/define Node suite(s) for isolated discovery/testing

Output & Tracking Options:
  --json                      Print JSON output for --list / --diff / --diff-baseline
  --manifest-out <path>       Write pre-run manifest JSON (default on run: ${DEFAULT_MANIFEST_OUT})
  --run-out <path>            Write post-run summary JSON (default on run: ${DEFAULT_RUN_OUT})
  --out <path>                Write diff JSON to <path>
  --renames <map.json>        Optional JSON map of { "oldId": "newId" } for --diff
  --record-changelog <path>   Update cross-commit changelog JSON with the diff
  --note <text>               Optional note for --record-changelog entry
  -h, --help                  Show this help

Exit codes:
  0  Success (all selected tests passed, or --list/--diff succeeded)
  1  One or more test suites failed execution
  2  Discovery failure (build/load error, invalid selector or regex)
  3  Empty suite discovered (0 cases; never treated as passed)
  4  Filtered out (filter matched 0 cases; never treated as passed)
`)
}

function parseArgs(argv) {
  const opts = {
    mode: 'run',
    json: false,
    suites: [],
    filter: null,
    skipBuild: false,
    cwd: process.cwd(),
    manifestOut: null,
    runOut: null,
    out: null,
    diffBase: null,
    diffHead: null,
    renamesPath: null,
    recordChangelog: null,
    note: null,
    nodeSuites: null,
    help: false,
  }

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    switch (arg) {
      case '-h':
      case '--help':
        opts.help = true
        break
      case '--list':
        opts.mode = 'list'
        break
      case '--json':
        opts.json = true
        break
      case '--skip-build':
        opts.skipBuild = true
        break
      case '--suite':
        opts.suites.push(requireValue(argv, ++i, '--suite'))
        break
      case '--filter':
        opts.filter = requireValue(argv, ++i, '--filter')
        break
      case '--cwd':
        opts.cwd = resolve(process.cwd(), requireValue(argv, ++i, '--cwd'))
        break
      case '--manifest-out':
        opts.manifestOut = requireValue(argv, ++i, '--manifest-out')
        break
      case '--run-out':
        opts.runOut = requireValue(argv, ++i, '--run-out')
        break
      case '--out':
        opts.out = requireValue(argv, ++i, '--out')
        break
      case '--renames':
        opts.renamesPath = requireValue(argv, ++i, '--renames')
        break
      case '--record-changelog':
        opts.recordChangelog = requireValue(argv, ++i, '--record-changelog')
        break
      case '--note':
        opts.note = requireValue(argv, ++i, '--note')
        break
      case '--node-suite': {
        const raw = requireValue(argv, ++i, '--node-suite')
        const eq = raw.indexOf('=')
        if (eq <= 0 || eq === raw.length - 1) {
          throw new Error(`Invalid --node-suite value ${JSON.stringify(raw)}; expected <id>=<dir>`)
        }
        if (!opts.nodeSuites) opts.nodeSuites = []
        opts.nodeSuites.push({ id: raw.slice(0, eq), target: raw.slice(eq + 1) })
        break
      }
      case '--diff': {
        opts.mode = 'diff'
        opts.diffBase = requireValue(argv, ++i, '--diff')
        const next = argv[i + 1]
        if (next && !next.startsWith('-')) {
          opts.diffHead = argv[++i]
        }
        break
      }
      case '--diff-baseline':
        opts.mode = 'diff'
        opts.diffBase = DEFAULT_BASELINE_PATH
        break
      default:
        throw new Error(`Unknown option: ${arg}`)
    }
  }
  return opts
}

function requireValue(argv, idx, flag) {
  if (idx >= argv.length || argv[idx] === undefined) {
    throw new Error(`Missing value for ${flag}`)
  }
  return argv[idx]
}

async function writeJsonFile(filePath, data) {
  await mkdir(dirname(filePath), { recursive: true })
  await writeFile(filePath, JSON.stringify(data, null, 2) + '\n', 'utf8')
}

function portablePath(cwd, absPath) {
  if (!absPath) return null
  const rel = relative(cwd, absPath)
  if (!rel.startsWith('..') && !rel.startsWith('/')) {
    return rel.split(sep).join(posix.sep)
  }
  return absPath
}

function formatManifestText(manifest) {
  const lines = [
    `Commit: ${manifest.commit}`,
    `Selection: suites=[${manifest.selection.suites.join(', ')}] filter=${manifest.selection.filter ?? 'none'}`,
    `Status: ${manifest.status}${manifest.reason ? ` (${manifest.reason})` : ''}`,
    `Summary: ${manifest.summary.selectedCases}/${manifest.summary.discoveredCases} cases across ${manifest.summary.suiteCount} suite(s)`,
  ]
  for (const s of manifest.suites) {
    lines.push(`  [${s.status}] ${s.id}: ${s.selectedCount}/${s.discoveredCount}${s.reason ? ` — ${s.reason}` : ''}`)
  }
  for (const c of manifest.cases) {
    lines.push(`  ${c.id}`)
  }
  return lines.join('\n') + '\n'
}

function formatDiffText(diff) {
  const lines = [
    `Base commit: ${diff.base.commit} (${diff.base.totalCases} cases)`,
    `Head commit: ${diff.head.commit} (${diff.head.totalCases} cases)`,
    `Same commit: ${diff.sameCommit}`,
    `Changes: unchanged=${diff.summary.unchanged} added=${diff.summary.added} removed=${diff.summary.removed} renamed=${diff.summary.renamed}`,
  ]
  for (const d of diff.suiteDeltas) {
    const sign = d.delta > 0 ? `+${d.delta}` : String(d.delta)
    lines.push(`  suite ${d.suite}: ${d.baseCount} -> ${d.headCount} (${sign})`)
  }
  for (const r of diff.renamed) {
    lines.push(`  ~ [${r.reason}] ${r.from.id} -> ${r.to.id}`)
  }
  for (const a of diff.added) {
    lines.push(`  + ${a.id}`)
  }
  for (const r of diff.removed) {
    lines.push(`  - ${r.id}`)
  }
  return lines.join('\n') + '\n'
}

function escapeRegex(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

async function handleDiff(opts) {
  const basePath = resolve(opts.cwd, opts.diffBase)
  let baseManifest
  try {
    baseManifest = JSON.parse(await readFile(basePath, 'utf8'))
  } catch (error) {
    process.stderr.write(`Failed to read base manifest ${basePath}: ${error.message}\n`)
    process.exit(EXIT_CODES.DISCOVERY_FAILURE)
  }

  let headManifest
  if (opts.diffHead) {
    const headPath = resolve(opts.cwd, opts.diffHead)
    try {
      headManifest = JSON.parse(await readFile(headPath, 'utf8'))
    } catch (error) {
      process.stderr.write(`Failed to read head manifest ${headPath}: ${error.message}\n`)
      process.exit(EXIT_CODES.DISCOVERY_FAILURE)
    }
  } else {
    headManifest = await buildManifest({
      cwd: opts.cwd,
      suites: opts.suites.length > 0 ? opts.suites : (baseManifest.selection?.suites ?? ['all']),
      filter: opts.filter ?? baseManifest.selection?.filter ?? null,
      skipBuild: opts.skipBuild,
      nodeSuites: opts.nodeSuites ?? DEFAULT_NODE_SUITES,
    })
    if (headManifest.status !== 'ok') {
      process.stderr.write(`Cannot diff: live manifest discovery status=${headManifest.status}: ${headManifest.reason}\n`)
      process.exit(exitCodeForManifestStatus(headManifest.status))
    }
  }

  let renameMap = {}
  if (opts.renamesPath) {
    const renamesAbs = resolve(opts.cwd, opts.renamesPath)
    renameMap = JSON.parse(await readFile(renamesAbs, 'utf8'))
  }

  const diff = diffManifests(baseManifest, headManifest, { renameMap })
  if (opts.out) {
    await writeJsonFile(resolve(opts.cwd, opts.out), diff)
  }
  if (opts.recordChangelog) {
    const changelogAbs = resolve(opts.cwd, opts.recordChangelog)
    let existing = { schemaVersion: 1, entries: [] }
    try {
      existing = JSON.parse(await readFile(changelogAbs, 'utf8'))
    } catch (error) {
      if (error?.code !== 'ENOENT') throw error
    }
    const updated = recordCrossCommitChange(existing, diff, { note: opts.note })
    await writeJsonFile(changelogAbs, updated)
  }

  if (opts.json) {
    process.stdout.write(JSON.stringify(diff, null, 2) + '\n')
  } else {
    process.stdout.write(formatDiffText(diff))
  }
}

async function handleListOrRun(opts) {
  const manifest = await buildManifest({
    cwd: opts.cwd,
    suites: opts.suites.length > 0 ? opts.suites : ['all'],
    filter: opts.filter,
    skipBuild: opts.skipBuild,
    nodeSuites: opts.nodeSuites ?? DEFAULT_NODE_SUITES,
  })

  const manifestOutPath = opts.manifestOut
    ? resolve(opts.cwd, opts.manifestOut)
    : (opts.mode === 'run' ? resolve(opts.cwd, DEFAULT_MANIFEST_OUT) : null)

  if (manifestOutPath) {
    await writeJsonFile(manifestOutPath, manifest)
  }

  if (opts.mode === 'list') {
    if (opts.json) {
      process.stdout.write(JSON.stringify(manifest, null, 2) + '\n')
    } else {
      process.stdout.write(formatManifestText(manifest))
    }
    if (manifest.status !== 'ok') {
      process.stderr.write(`Test discovery status=${manifest.status}: ${manifest.reason}\n`)
    }
    process.exit(exitCodeForManifestStatus(manifest.status))
  }

  // Execution mode: refuse to run or report pass when manifest is failed, empty, or filtered out
  if (manifest.status !== 'ok') {
    process.stderr.write(`Cannot run tests (status=${manifest.status}): ${manifest.reason}\n`)
    const runOutPath = resolve(opts.cwd, opts.runOut ?? DEFAULT_RUN_OUT)
    await writeJsonFile(runOutPath, {
      schemaVersion: 1,
      commit: manifest.commit,
      selection: manifest.selection,
      manifestPath: portablePath(opts.cwd, manifestOutPath),
      manifest,
      execution: {
        status: manifest.status,
        suites: [],
      },
    })
    process.exit(exitCodeForManifestStatus(manifest.status))
  }

  const suiteResults = []
  const swiftSuites = manifest.suites.filter(s => s.runner === 'swift' && s.selectedCount > 0)
  const nodeSuites = manifest.suites.filter(s => s.runner === 'node' && s.selectedCount > 0)

  for (const suite of swiftSuites) {
    const swiftArgs = ['test', '--skip-build']
    if (opts.filter) {
      const swiftFilter = opts.filter.startsWith('swift:')
        ? opts.filter.slice('swift:'.length)
        : opts.filter
      swiftArgs.push('--filter', swiftFilter)
    } else if (swiftSuites.length > 0 && manifest.suites.filter(s => s.runner === 'swift').length > 1) {
      swiftArgs.push('--filter', `^${escapeRegex(suite.target)}\\.`)
    } else if (opts.suites.some(sel => sel.startsWith('swift:'))) {
      swiftArgs.push('--filter', `^${escapeRegex(suite.target)}\\.`)
    }
    const res = spawnSync('swift', swiftArgs, {
      cwd: opts.cwd,
      stdio: 'inherit',
    })
    const exitCode = res.status ?? 1
    suiteResults.push({
      id: suite.id,
      runner: 'swift',
      expectedCases: suite.selectedCount,
      exitCode,
      status: exitCode === 0 ? 'passed' : 'failed',
    })
  }

  for (const suite of nodeSuites) {
    const suiteCases = manifest.cases.filter(c => c.suite === suite.id)
    const files = [...new Set(suiteCases.map(c => c.file))]
    const nodeArgs = ['--test']
    if (opts.filter) {
      const exactNames = [...new Set(suiteCases.map(c => escapeRegex(c.name)))]
      nodeArgs.push(`--test-name-pattern=^(${exactNames.join('|')})$`)
    }
    nodeArgs.push(...files)
    const childEnv = { ...process.env }
    delete childEnv.NODE_TEST_CONTEXT
    const res = spawnSync(process.execPath, nodeArgs, {
      cwd: opts.cwd,
      stdio: 'inherit',
      env: childEnv,
    })
    const exitCode = res.status ?? 1
    suiteResults.push({
      id: suite.id,
      runner: 'node',
      expectedCases: suite.selectedCount,
      exitCode,
      status: exitCode === 0 ? 'passed' : 'failed',
    })
  }

  const allPassed = suiteResults.length > 0 && suiteResults.every(r => r.status === 'passed')
  const runOutPath = resolve(opts.cwd, opts.runOut ?? DEFAULT_RUN_OUT)
  await writeJsonFile(runOutPath, {
    schemaVersion: 1,
    commit: manifest.commit,
    selection: manifest.selection,
    manifestPath: portablePath(opts.cwd, manifestOutPath),
    manifest,
    execution: {
      status: allPassed ? 'passed' : 'failed',
      suites: suiteResults,
    },
  })

  process.exit(allPassed ? EXIT_CODES.OK : EXIT_CODES.TEST_FAILURE)
}

async function main() {
  let opts
  try {
    opts = parseArgs(process.argv.slice(2))
  } catch (error) {
    process.stderr.write(`${error.message}\n`)
    process.exit(EXIT_CODES.DISCOVERY_FAILURE)
  }

  if (opts.help) {
    printHelp()
    process.exit(EXIT_CODES.OK)
  }

  if (opts.mode === 'diff') {
    await handleDiff(opts)
  } else {
    await handleListOrRun(opts)
  }
}

await main()
