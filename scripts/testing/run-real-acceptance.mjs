#!/usr/bin/env node
import { createAcceptanceDriverRegistry } from './acceptance-drivers/index.mjs'
import {
  ACCEPTANCE_EXIT_CODES,
  LOCAL_SAFE_HARNESS,
  SUPPORTED_HARNESSES,
  formatAcceptanceSummaryText,
  runRealAcceptance,
} from './real-acceptance-runner.mjs'

function printHelp() {
  process.stdout.write(`Usage: node scripts/testing/run-real-acceptance.mjs --zip <path> [options]

Explicit local real-Agent release-acceptance entrypoint for a verified candidate AgentDeck ZIP.
Runs in an isolated --profile directory and temporary project under the current macOS user,
enforcing strict scope/budget/timeout guardrails and emitting sanitized JSON & HTML reports.

Required:
  --zip <path>                    Path to candidate signed .zip archive

Candidate Metadata & Assertions:
  --release-run-id <id>           Release run identifier (e.g. GitHub Actions run ID)
  --task-id <id>                  Acceptance task identifier
  --commit <sha>                  Candidate git commit SHA
  --source <label>                Candidate source label (e.g. local-dry-run, github-actions-run:<id>)
  --expected-source <label>       Assert candidate source matches exactly
  --expected-version <semver>     Assert Info.plist CFBundleShortVersionString
  --expected-build <num>          Assert Info.plist CFBundleVersion
  --expected-bundle-id <id>       Assert Info.plist CFBundleIdentifier (default: org.agentdeck.t3control)
  --expected-sha256 <hex>         Assert candidate ZIP SHA-256 digest
  --sha256-file <path>            Read expected SHA-256 from SHA256SUMS.txt
  --expected-node-version <ver>   Assert bundled Node version matches

Targets, Authorization & Safety Budget:
  --harness <name>                Repeatable target harness (${SUPPORTED_HARNESSES.join(', ')})
  --allowed-task <id>             Repeatable explicit allowlist of task IDs permitted in this run
  --max-invocations <n>           Maximum model/driver invocations across the run (default: 5)
  --max-cost-usd <usd>            Maximum USD cost ceiling across the run (default: 1.0)
  --max-duration-ms <ms>          Maximum total wall-clock duration in ms (default: 180000)
  --per-task-timeout-ms <ms>      Maximum per-task timeout in ms (default: 60000)
  --startup-timeout-ms <ms>       Isolated instance startup timeout in ms (default: 15000)
  --shutdown-timeout-ms <ms>      Isolated instance graceful shutdown timeout in ms (default: 8000)
  --allow-real-models             Explicit opt-in required to invoke real AI models (off by default)
  --safe-self-check               Execute zero-cost bounded local-safe verification task (0 real model calls)

Output:
  --report-out <path>             Write sanitized JSON report to <path>
  --html-out <path>               Write sanitized HTML report to <path>
  --json                          Print sanitized JSON report to stdout
  -h, --help                      Show this help message

Exit codes:
  0  passed (all required items passed 4-way correlation & clean teardown)
  1  functional_failure (package/instance failure, timeout, or correlation failure; blocks release)
  2  invalid CLI usage or arguments
  3  not_run (unauthorized, out-of-scope, budget-stopped, or manually aborted)
  4  environment_blocked (missing tool, unauthenticated account, or unavailable prerequisite)
`)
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

function parseArgs(argv) {
  const opts = {
    zipPath: null,
    releaseRunId: null,
    taskId: null,
    commit: null,
    source: null,
    expectedSource: null,
    expectedVersion: null,
    expectedBuild: null,
    expectedBundleId: null,
    expectedSha256: null,
    sha256File: null,
    expectedNodeVersion: null,
    harnesses: [],
    allowedTasks: [],
    maxInvocations: 5,
    maxCostUsd: 1.0,
    maxDurationMs: 180000,
    perTaskTimeoutMs: 60000,
    startupTimeoutMs: 15000,
    shutdownTimeoutMs: 8000,
    allowRealModels: false,
    safeSelfCheck: false,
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
      case '--zip':
        opts.zipPath = requireValue(argv, ++i, '--zip')
        break
      case '--release-run-id':
        opts.releaseRunId = requireValue(argv, ++i, '--release-run-id')
        break
      case '--task-id':
        opts.taskId = requireValue(argv, ++i, '--task-id')
        break
      case '--commit':
        opts.commit = requireValue(argv, ++i, '--commit')
        break
      case '--source':
        opts.source = requireValue(argv, ++i, '--source')
        break
      case '--expected-source':
        opts.expectedSource = requireValue(argv, ++i, '--expected-source')
        break
      case '--expected-version':
        opts.expectedVersion = requireValue(argv, ++i, '--expected-version')
        break
      case '--expected-build':
        opts.expectedBuild = requireValue(argv, ++i, '--expected-build')
        break
      case '--expected-bundle-id':
        opts.expectedBundleId = requireValue(argv, ++i, '--expected-bundle-id')
        break
      case '--expected-sha256':
        opts.expectedSha256 = requireValue(argv, ++i, '--expected-sha256')
        break
      case '--sha256-file':
        opts.sha256File = requireValue(argv, ++i, '--sha256-file')
        break
      case '--expected-node-version':
        opts.expectedNodeVersion = requireValue(argv, ++i, '--expected-node-version')
        break
      case '--harness':
        opts.harnesses.push(requireValue(argv, ++i, '--harness'))
        break
      case '--allowed-task':
        opts.allowedTasks.push(requireValue(argv, ++i, '--allowed-task'))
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
      case '--safe-self-check':
        opts.safeSelfCheck = true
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

async function main() {
  let opts
  try {
    opts = parseArgs(process.argv.slice(2))
  } catch (error) {
    process.stderr.write(`Error: ${error.message}\n\n`)
    printHelp()
    process.exit(ACCEPTANCE_EXIT_CODES.INVALID_USAGE)
  }

  if (opts.help) {
    printHelp()
    process.exit(0)
  }

  if (!opts.zipPath) {
    process.stderr.write('Error: Missing required --zip <path> argument.\n\n')
    printHelp()
    process.exit(ACCEPTANCE_EXIT_CODES.INVALID_USAGE)
  }

  const harnesses = opts.safeSelfCheck
    ? [LOCAL_SAFE_HARNESS]
    : (opts.harnesses.length > 0 ? opts.harnesses : [])

  if (harnesses.length === 0) {
    process.stderr.write('Error: Specify at least one --harness <name> or pass --safe-self-check.\n\n')
    printHelp()
    process.exit(ACCEPTANCE_EXIT_CODES.INVALID_USAGE)
  }

  const tasks = opts.safeSelfCheck
    ? [
        {
          id: 'safe-roundtrip',
          harness: LOCAL_SAFE_HARNESS,
          entryKind: 'hook',
          invokesRealModel: false,
          expectedMonitorState: 'completed',
          expectedUiStatus: 'pending_review',
          expectedOutcome: 'completed',
        },
      ]
    : harnesses.map(h => ({
        id: `${h}-default`,
        harness: h,
        entryKind: 'default',
        invokesRealModel: true,
      }))

  const allowedTasks = opts.allowedTasks.length > 0
    ? opts.allowedTasks
    : tasks.map(t => t.id)

  const abortController = new AbortController()
  const onSignal = sig => {
    if (!abortController.signal.aborted) {
      abortController.abort(new Error(`Received ${sig}`))
    }
  }
  process.on('SIGINT', onSignal)
  process.on('SIGTERM', onSignal)

  try {
    const result = await runRealAcceptance({
      zipPath: opts.zipPath,
      releaseRunId: opts.releaseRunId ?? undefined,
      taskId: opts.taskId ?? undefined,
      commit: opts.commit ?? undefined,
      source: opts.source ?? undefined,
      expectedSource: opts.expectedSource ?? undefined,
      expectedVersion: opts.expectedVersion ?? undefined,
      expectedBuild: opts.expectedBuild ?? undefined,
      expectedBundleId: opts.expectedBundleId ?? undefined,
      expectedSha256: opts.expectedSha256 ?? undefined,
      sha256File: opts.sha256File ?? undefined,
      expectedNodeVersion: opts.expectedNodeVersion ?? undefined,
      explicitReleaseAcceptance: true,
      allowRealModels: opts.allowRealModels,
      harnesses,
      tasks,
      drivers: opts.safeSelfCheck ? undefined : createAcceptanceDriverRegistry().drivers,
      budget: {
        allowedTasks,
        allowedHarnesses: harnesses,
        maxInvocations: opts.maxInvocations,
        maxCostUsd: opts.safeSelfCheck ? 0 : opts.maxCostUsd,
        maxDurationMs: opts.maxDurationMs,
        perTaskTimeoutMs: opts.perTaskTimeoutMs,
      },
      startupTimeoutMs: opts.startupTimeoutMs,
      shutdownTimeoutMs: opts.shutdownTimeoutMs,
      signal: abortController.signal,
      reportOut: opts.reportOut,
      htmlOut: opts.htmlOut,
    })

    if (opts.json) {
      process.stdout.write(JSON.stringify(result.report, null, 2) + '\n')
    } else {
      process.stdout.write(formatAcceptanceSummaryText(result.report))
    }

    process.exit(result.exitCode)
  } finally {
    process.off('SIGINT', onSignal)
    process.off('SIGTERM', onSignal)
  }
}

await main()
