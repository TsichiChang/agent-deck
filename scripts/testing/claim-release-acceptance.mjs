#!/usr/bin/env node
import { spawnSync } from 'node:child_process'
import { mkdir, mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises'
import { homedir, tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  RELEASE_ACCEPTANCE_EXIT_CODES,
  RELEASE_ACCEPTANCE_STATUSES,
  assertSanitizedPayloadClean,
  computeFileSha256,
  createConfirmedDefectRecord,
  formatReportCommentBody,
  sanitizeHandoffReport,
  verifyCandidateManifestIntegrity,
} from './github-release-acceptance.mjs'
import {
  formatMultiAgentAcceptanceSummaryText,
  runMultiAgentReleaseAcceptance,
} from './multi-agent-acceptance.mjs'

function nonEmptyString(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  return trimmed.length > 0 ? trimmed : null
}

function parseSha256SumsFile(contents, zipFilename) {
  const lines = String(contents ?? '').split(/\r?\n/)
  for (const line of lines) {
    const trimmed = line.trim()
    if (!trimmed) continue
    const match = trimmed.match(/^([0-9a-fA-F]{64})\s+\*?(.+)$/)
    if (!match) continue
    const [, hex, filename] = match
    if (!zipFilename || filename.trim() === zipFilename) {
      return hex.toLowerCase()
    }
  }
  return null
}

export function createGhClaimTransport({ ghBin = 'gh', repo = null } = {}) {
  const repoArgs = repo ? ['--repo', repo] : []

  return {
    async fetchCandidate({ runId, taskId, artifactName, destDir }) {
      const targetArtifact = artifactName ?? (taskId ? `release-candidate-${taskId}` : null)
      const downloadArgs = ['run', 'download', String(runId), '--dir', destDir, ...repoArgs]
      if (targetArtifact) {
        downloadArgs.push('--name', targetArtifact)
      }

      const dl = spawnSync(ghBin, downloadArgs, { encoding: 'utf8' })
      if (dl.status !== 0) {
        throw new Error(
          `Failed to download candidate artifact via gh run download (${dl.status}): ${(dl.stderr || dl.stdout || '').trim()}`,
        )
      }

      // Locate candidate-manifest.json (directly in destDir or one subdirectory deep)
      const locateFile = async filename => {
        const direct = join(destDir, filename)
        try {
          await readFile(direct)
          return direct
        } catch {
          // Search subdirectories created by gh run download
        }
        const entries = await readdir(destDir, { withFileTypes: true })
        for (const entry of entries) {
          if (!entry.isDirectory()) continue
          const nested = join(destDir, entry.name, filename)
          try {
            await readFile(nested)
            return nested
          } catch {
            // continue
          }
        }
        return null
      }

      const manifestPath = await locateFile('candidate-manifest.json')
      if (!manifestPath) {
        throw new Error(`Downloaded artifact from run ${runId} is missing candidate-manifest.json.`)
      }
      const manifest = JSON.parse(await readFile(manifestPath, 'utf8'))
      const artifactDir = dirname(manifestPath)
      const zipFilename = nonEmptyString(manifest.zipFilename) ?? `AgentDeck-${manifest.tag ?? `v${manifest.version}`}-macos-arm64.zip`
      const zipPath = join(artifactDir, zipFilename)
      const sha256SumsPath = join(artifactDir, 'SHA256SUMS.txt')
      let sha256SumsText = null
      try {
        sha256SumsText = await readFile(sha256SumsPath, 'utf8')
      } catch {
        sha256SumsText = null
      }

      return {
        manifest,
        manifestPath,
        zipPath,
        sha256SumsPath: sha256SumsText ? sha256SumsPath : null,
        sha256SumsText,
      }
    },

    async uploadReport({ manifest, issueNumber, commentBody, workDir }) {
      const targetIssue = issueNumber ?? manifest?.handoffIssueNumber
      if (!targetIssue) {
        throw new Error(
          'Cannot upload acceptance report back to GitHub: no --issue number provided and candidate manifest has no handoffIssueNumber.',
        )
      }
      const bodyFile = join(workDir, 'acceptance-comment.md')
      await writeFile(bodyFile, commentBody, 'utf8')

      const args = ['issue', 'comment', String(targetIssue), '--body-file', bodyFile, ...repoArgs]
      const res = spawnSync(ghBin, args, { encoding: 'utf8' })
      if (res.status !== 0) {
        throw new Error(
          `Failed to upload sanitized acceptance report comment via gh (${res.status}): ${(res.stderr || res.stdout || '').trim()}`,
        )
      }
      return {
        ok: true,
        issueNumber: targetIssue,
        commentUrl: (res.stdout || '').trim() || null,
      }
    },
  }
}

export async function claimAndRunReleaseAcceptance(options = {}) {
  const cwd = options.cwd ?? process.cwd()
  const homeDir = options.homeDir ?? homedir()
  const env = options.env ?? process.env
  const requestedRunId = nonEmptyString(String(options.runId ?? ''))
  const requestedTaskId = nonEmptyString(options.taskId ?? options.releaseTaskId)
  const expectedSource = nonEmptyString(options.expectedSource)
  const issueNumber =
    options.issueNumber !== undefined && options.issueNumber !== null
      ? Number.parseInt(String(options.issueNumber), 10)
      : null
  const allowRealModels = Boolean(options.allowRealModels)
  const skipUpload = Boolean(options.skipUpload)
  const keepWorkDir = Boolean(options.keepWorkDir)

  const transport =
    options.transport ??
    createGhClaimTransport({
      ghBin: options.ghBin ?? 'gh',
      repo: options.repo ?? null,
    })
  const runAcceptance = options.runAcceptance ?? runMultiAgentReleaseAcceptance

  let ownedWorkDir = null
  const workDir = options.workDir
    ? resolve(options.workDir)
    : (ownedWorkDir = await mkdtemp(join(tmpdir(), 'agentdeck-claim-release-')))

  try {
    const fetched = await transport.fetchCandidate({
      runId: requestedRunId,
      taskId: requestedTaskId,
      artifactName: options.artifactName ?? null,
      destDir: workDir,
    })

    const manifest = fetched?.manifest
    const zipPath = fetched?.zipPath
    const mismatches = []

    // 1. Validate candidate manifest integrity BEFORE launching app or invoking any model
    const integrity = verifyCandidateManifestIntegrity(manifest)
    if (!integrity.ok) {
      for (const msg of integrity.problems) {
        mismatches.push({ field: 'manifest', message: msg })
      }
    }

    if (manifest && typeof manifest === 'object') {
      if (requestedRunId && String(manifest.workflowRunId) !== requestedRunId) {
        mismatches.push({
          field: 'workflowRunId',
          expected: requestedRunId,
          actual: String(manifest.workflowRunId ?? ''),
          message: `Manifest workflowRunId (${manifest.workflowRunId}) does not match requested --run-id (${requestedRunId}).`,
        })
      }

      if (requestedTaskId && manifest.releaseTaskId !== requestedTaskId) {
        mismatches.push({
          field: 'releaseTaskId',
          expected: requestedTaskId,
          actual: manifest.releaseTaskId ?? null,
          message: `Manifest releaseTaskId (${manifest.releaseTaskId}) does not match requested --task-id (${requestedTaskId}).`,
        })
      }

      const requiredSource = expectedSource ?? `github-actions-run:${manifest.workflowRunId}`
      if (manifest.source !== requiredSource || !String(manifest.source ?? '').startsWith('github-actions-run:')) {
        mismatches.push({
          field: 'source',
          expected: requiredSource,
          actual: manifest.source ?? null,
          message: `Manifest source (${manifest.source ?? 'missing'}) does not match required GitHub Actions source (${requiredSource}).`,
        })
      }
    }

    // 2. Hash downloaded candidate ZIP and compare against manifest + SHA256SUMS BEFORE launching app or calling models
    let actualZipSha256 = null
    if (!zipPath) {
      mismatches.push({ field: 'zipPath', message: 'Downloaded candidate archive path is missing.' })
    } else {
      try {
        actualZipSha256 = await computeFileSha256(zipPath)
      } catch (error) {
        mismatches.push({
          field: 'zipPath',
          message: `Unable to read candidate ZIP at ${zipPath}: ${error.message}`,
        })
      }
    }

    if (actualZipSha256 && manifest?.zipSha256 && actualZipSha256 !== String(manifest.zipSha256).toLowerCase()) {
      mismatches.push({
        field: 'zipSha256',
        expected: String(manifest.zipSha256).toLowerCase(),
        actual: actualZipSha256,
        message: `Downloaded candidate ZIP SHA-256 (${actualZipSha256}) does not match manifest (${manifest.zipSha256}).`,
      })
    }

    if (actualZipSha256 && fetched?.sha256SumsText) {
      const sumsExpected = parseSha256SumsFile(fetched.sha256SumsText, manifest?.zipFilename)
      if (sumsExpected && sumsExpected !== actualZipSha256) {
        mismatches.push({
          field: 'sha256Sums',
          expected: sumsExpected,
          actual: actualZipSha256,
          message: `Downloaded candidate ZIP SHA-256 (${actualZipSha256}) does not match SHA256SUMS.txt (${sumsExpected}).`,
        })
      }
    }

    // STOP IMMEDIATELY BEFORE LAUNCHING APP OR INVOKING MODELS IF ANY CHECK FAILED
    if (mismatches.length > 0) {
      return {
        ok: false,
        phase: 'preflight_verification',
        status: RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH,
        exitCode: RELEASE_ACCEPTANCE_EXIT_CODES.REJECTED,
        appLaunched: false,
        modelsInvoked: false,
        uploaded: false,
        mismatches,
        reasons: mismatches.map(m => m.message),
        manifest: manifest ?? null,
        report: null,
        uploadResult: null,
      }
    }

    // 3. Execute isolated multi-agent release acceptance against the verified candidate ZIP
    const acceptanceResult = await runAcceptance({
      zipPath,
      releaseTaskId: manifest.releaseTaskId,
      releaseRunId: String(manifest.workflowRunId),
      taskId: manifest.releaseTaskId,
      commit: manifest.commit,
      source: manifest.source,
      expectedSource: manifest.source,
      expectedVersion: manifest.version,
      expectedBuild: String(manifest.build),
      expectedSha256: manifest.zipSha256,
      expectedNodeVersion: manifest.bundledNodeVersion ?? undefined,
      explicitReleaseAcceptance: true,
      allowRealModels,
      harnesses: options.harnesses?.length > 0 ? options.harnesses : undefined,
      budget: options.budget,
      startupTimeoutMs: options.startupTimeoutMs,
      shutdownTimeoutMs: options.shutdownTimeoutMs,
      signal: options.signal,
      reportOut: options.reportOut,
      htmlOut: options.htmlOut,
      cwd,
      homeDir,
      env,
    })

    // 4. Sanitize report & verify zero credentials, personal paths, or raw prompts before uploading
    const sanitizedReport = sanitizeHandoffReport(acceptanceResult.report, { cwd, homeDir })
    const cleanCheck = assertSanitizedPayloadClean(sanitizedReport)
    if (!cleanCheck.clean) {
      return {
        ok: false,
        phase: 'sanitization_guard',
        status: 'sanitization_failed',
        exitCode: RELEASE_ACCEPTANCE_EXIT_CODES.REJECTED,
        appLaunched: true,
        modelsInvoked: Boolean(sanitizedReport?.authorization?.realModelInvocationsCount > 0),
        uploaded: false,
        mismatches: [],
        reasons: cleanCheck.violations.map(v => v.message),
        manifest,
        report: null,
        uploadResult: null,
      }
    }

    if (options.reportOut) {
      const absOut = resolve(cwd, options.reportOut)
      await mkdir(dirname(absOut), { recursive: true })
      await writeFile(absOut, JSON.stringify(sanitizedReport, null, 2) + '\n', 'utf8')
    }

    const defectRecord = createConfirmedDefectRecord({ manifest, report: sanitizedReport })
    const commentBody = formatReportCommentBody({ manifest, report: sanitizedReport, defectRecord })
    const commentCleanCheck = assertSanitizedPayloadClean(commentBody)
    if (!commentCleanCheck.clean) {
      return {
        ok: false,
        phase: 'sanitization_guard',
        status: 'sanitization_failed',
        exitCode: RELEASE_ACCEPTANCE_EXIT_CODES.REJECTED,
        appLaunched: true,
        modelsInvoked: Boolean(sanitizedReport?.authorization?.realModelInvocationsCount > 0),
        uploaded: false,
        mismatches: [],
        reasons: commentCleanCheck.violations.map(v => v.message),
        manifest,
        report: null,
        uploadResult: null,
      }
    }

    // 5. Upload sanitized report back to GitHub release task
    let uploadResult = null
    let uploaded = false
    if (!skipUpload) {
      uploadResult = await transport.uploadReport({
        manifest,
        issueNumber: Number.isInteger(issueNumber) && issueNumber > 0 ? issueNumber : manifest.handoffIssueNumber,
        sanitizedReport,
        commentBody,
        defectRecord,
        workDir,
      })
      uploaded = Boolean(uploadResult?.ok !== false)
    }

    const finalStatus = sanitizedReport?.overallStatus ?? 'not_run'
    const finalExitCode = acceptanceResult?.exitCode ?? (finalStatus === 'passed' ? 0 : 1)

    return {
      ok: finalStatus === 'passed' && finalExitCode === 0,
      phase: 'completed',
      status: finalStatus,
      exitCode: finalExitCode,
      appLaunched: true,
      modelsInvoked: Boolean(sanitizedReport?.authorization?.realModelInvocationsCount > 0),
      uploaded,
      mismatches: [],
      reasons: [],
      manifest,
      report: sanitizedReport,
      defectRecord,
      uploadResult,
    }
  } finally {
    if (ownedWorkDir && !keepWorkDir) {
      await rm(ownedWorkDir, { recursive: true, force: true }).catch(() => {})
    }
  }
}

function requireValue(argv, idx, flag) {
  if (idx >= argv.length || argv[idx] === undefined || argv[idx].startsWith('--')) {
    throw new Error(`Missing value for ${flag}`)
  }
  return argv[idx]
}

function parsePositiveInt(raw, flag) {
  const value = Number.parseInt(raw, 10)
  if (!Number.isFinite(value) || value <= 0) {
    throw new Error(`Invalid positive integer for ${flag}: ${raw}`)
  }
  return value
}

function parseNonNegativeNumber(raw, flag) {
  const value = Number(raw)
  if (!Number.isFinite(value) || value < 0) {
    throw new Error(`Invalid non-negative number for ${flag}: ${raw}`)
  }
  return value
}

export function parseClaimArgs(argv) {
  const opts = {
    runId: null,
    taskId: null,
    issueNumber: null,
    repo: null,
    artifactName: null,
    expectedSource: null,
    harnesses: [],
    maxInvocations: 60,
    maxCostUsd: 3.0,
    maxDurationMs: 600000,
    perTaskTimeoutMs: 60000,
    startupTimeoutMs: 15000,
    shutdownTimeoutMs: 8000,
    allowRealModels: false,
    skipUpload: false,
    keepWorkDir: false,
    reportOut: null,
    htmlOut: null,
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
      case '--run-id':
        opts.runId = requireValue(argv, ++i, '--run-id')
        break
      case '--task-id':
      case '--release-task-id':
        opts.taskId = requireValue(argv, ++i, arg)
        break
      case '--issue':
      case '--issue-number':
        opts.issueNumber = parsePositiveInt(requireValue(argv, ++i, arg), arg)
        break
      case '--repo':
        opts.repo = requireValue(argv, ++i, '--repo')
        break
      case '--artifact-name':
        opts.artifactName = requireValue(argv, ++i, '--artifact-name')
        break
      case '--expected-source':
        opts.expectedSource = requireValue(argv, ++i, '--expected-source')
        break
      case '--harness':
        opts.harnesses.push(requireValue(argv, ++i, '--harness'))
        break
      case '--max-invocations':
        opts.maxInvocations = parsePositiveInt(requireValue(argv, ++i, '--max-invocations'), '--max-invocations')
        break
      case '--max-cost-usd':
        opts.maxCostUsd = parseNonNegativeNumber(requireValue(argv, ++i, '--max-cost-usd'), '--max-cost-usd')
        break
      case '--max-duration-ms':
        opts.maxDurationMs = parsePositiveInt(requireValue(argv, ++i, '--max-duration-ms'), '--max-duration-ms')
        break
      case '--per-task-timeout-ms':
        opts.perTaskTimeoutMs = parsePositiveInt(requireValue(argv, ++i, '--per-task-timeout-ms'), '--per-task-timeout-ms')
        break
      case '--startup-timeout-ms':
        opts.startupTimeoutMs = parsePositiveInt(requireValue(argv, ++i, '--startup-timeout-ms'), '--startup-timeout-ms')
        break
      case '--shutdown-timeout-ms':
        opts.shutdownTimeoutMs = parsePositiveInt(requireValue(argv, ++i, '--shutdown-timeout-ms'), '--shutdown-timeout-ms')
        break
      case '--allow-real-models':
        opts.allowRealModels = true
        break
      case '--skip-upload':
        opts.skipUpload = true
        break
      case '--keep-work-dir':
        opts.keepWorkDir = true
        break
      case '--report-out':
        opts.reportOut = requireValue(argv, ++i, '--report-out')
        break
      case '--html-out':
        opts.htmlOut = requireValue(argv, ++i, '--html-out')
        break
      case '--json':
        opts.json = true
        break
      default:
        throw new Error(`Unknown option: ${arg}`)
    }
  }
  return opts
}

function printHelp() {
  process.stdout.write(`Usage: node scripts/testing/claim-release-acceptance.mjs --run-id <id> --task-id <id> [options]

Explicit local Mac developer command to claim a GitHub Actions release acceptance task
(no persistent self-hosted runner required). Downloads the signed candidate ZIP and
immutable candidate manifest, verifies source & SHA-256 BEFORE launching the app or
calling any model, runs isolated multi-agent release acceptance under a fresh --profile,
strips personal paths/credentials/raw prompts, and uploads the sanitized report back to GitHub.

Required:
  --run-id <id>                   GitHub Actions workflow run ID for the release task
  --task-id <id>                  Release task ID (alias: --release-task-id)

GitHub Handoff Options:
  --issue <number>                GitHub issue number for report upload (defaults to manifest.handoffIssueNumber)
  --repo <owner/name>             Optional GitHub repository override for gh CLI
  --artifact-name <name>          Override workflow artifact name (default: release-candidate-<task-id>)
  --expected-source <label>       Override expected manifest source (default: github-actions-run:<run-id>)
  --skip-upload                   Run locally and emit sanitized report without posting back to GitHub

Execution & Safety Options:
  --allow-real-models             Explicit opt-in required to invoke real AI models (off by default)
  --harness <name>                Optional repeatable harness filter
  --max-invocations <n>           Maximum total invocations (default: 60)
  --max-cost-usd <usd>            Maximum USD cost ceiling (default: 3.0)
  --max-duration-ms <ms>          Maximum wall-clock duration in ms (default: 600000)
  --per-task-timeout-ms <ms>      Maximum per-task timeout in ms (default: 60000)
  --report-out <path>             Write sanitized JSON report to <path>
  --html-out <path>               Write sanitized HTML report to <path>
  --keep-work-dir                 Keep temporary downloaded artifact directory for inspection
  --json                          Print structured JSON result to stdout
  -h, --help                      Show this help message

Exit codes:
  0  Acceptance passed (15/15) and sanitized report uploaded
  1  Preflight mismatch, confirmed functional failure, or sanitization guard failure
  2  Invalid CLI usage
  3  Not run / incomplete acceptance
  4  Environment blocked (missing tool, expired auth, quota exhausted)
`)
}

async function main() {
  let opts
  try {
    opts = parseClaimArgs(process.argv.slice(2))
  } catch (error) {
    process.stderr.write(`Error: ${error.message}\n\n`)
    printHelp()
    process.exit(RELEASE_ACCEPTANCE_EXIT_CODES.INVALID_USAGE)
  }

  if (opts.help) {
    printHelp()
    process.exit(0)
  }

  if (!opts.runId || !opts.taskId) {
    process.stderr.write('Error: Missing required --run-id <id> and --task-id <id> arguments.\n\n')
    printHelp()
    process.exit(RELEASE_ACCEPTANCE_EXIT_CODES.INVALID_USAGE)
  }

  const abortController = new AbortController()
  const onSignal = sig => {
    if (!abortController.signal.aborted) {
      abortController.abort(new Error(`Received ${sig}`))
    }
  }
  process.on('SIGINT', onSignal)
  process.on('SIGTERM', onSignal)

  try {
    const result = await claimAndRunReleaseAcceptance({
      runId: opts.runId,
      taskId: opts.taskId,
      issueNumber: opts.issueNumber,
      repo: opts.repo,
      artifactName: opts.artifactName,
      expectedSource: opts.expectedSource,
      harnesses: opts.harnesses,
      budget: {
        maxInvocations: opts.maxInvocations,
        maxCostUsd: opts.maxCostUsd,
        maxDurationMs: opts.maxDurationMs,
        perTaskTimeoutMs: opts.perTaskTimeoutMs,
      },
      startupTimeoutMs: opts.startupTimeoutMs,
      shutdownTimeoutMs: opts.shutdownTimeoutMs,
      allowRealModels: opts.allowRealModels,
      skipUpload: opts.skipUpload,
      keepWorkDir: opts.keepWorkDir,
      reportOut: opts.reportOut,
      htmlOut: opts.htmlOut,
      signal: abortController.signal,
    })

    if (opts.json) {
      process.stdout.write(JSON.stringify(result, null, 2) + '\n')
    } else if (result.report) {
      process.stdout.write(formatMultiAgentAcceptanceSummaryText(result.report))
      if (result.uploadResult?.commentUrl) {
        process.stdout.write(`Uploaded sanitized report: ${result.uploadResult.commentUrl}\n`)
      }
    } else {
      process.stderr.write(
        `Claim stopped during ${result.phase} (${result.status}): ${(result.reasons ?? []).join('; ')}\n`,
      )
    }

    process.exitCode = result.exitCode
  } finally {
    process.off('SIGINT', onSignal)
    process.off('SIGTERM', onSignal)
  }
}

const isMain = process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)
if (isMain) {
  await main()
}
