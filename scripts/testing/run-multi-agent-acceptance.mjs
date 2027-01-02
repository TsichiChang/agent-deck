#!/usr/bin/env node
import {
  createAcceptanceDriverRegistry,
  loadSupportedAcceptanceMatrix,
} from './acceptance-drivers/index.mjs'
import {
  formatMultiAgentAcceptanceSummaryText,
  runMultiAgentReleaseAcceptance,
} from './multi-agent-acceptance.mjs'
import { ACCEPTANCE_EXIT_CODES } from './real-acceptance-runner.mjs'

function printHelp() {
  process.stdout.write(`Usage: node scripts/testing/run-multi-agent-acceptance.mjs --zip <path> [options]

Explicit local multi-Agent release-acceptance orchestrator for a verified candidate AgentDeck ZIP.
Expands all 8 supported harnesses/hosts and all 15 independent monitoring entry points from
docs/testing/supported-harnesses.json, wires all 7 acceptance drivers, runs concurrent multi-agent
interleaving verification, enforces strict scope/budget/timeout guardrails, performs guaranteed
scoped cleanup, and emits candidate-bound sanitized JSON & HTML reports.

Required (unless --dry-run-plan):
  --zip <path>                    Path to candidate signed .zip archive

Candidate Metadata & Assertions:
  --release-task-id <id>          Release acceptance task identifier
  --release-run-id <id>           Release run identifier (e.g. GitHub Actions run ID)
  --task-id <id>                  Alias for --release-task-id
  --commit <sha>                  Candidate git commit SHA
  --source <label>                Candidate source label (e.g. local-release, github-actions-run:<id>)
  --expected-source <label>       Assert candidate source matches exactly
  --expected-version <semver>     Assert Info.plist CFBundleShortVersionString
  --expected-build <num>          Assert Info.plist CFBundleVersion
  --expected-bundle-id <id>       Assert Info.plist CFBundleIdentifier (default: org.agentdeck.t3control)
  --expected-sha256 <hex>         Assert candidate ZIP SHA-256 digest
  --sha256-file <path>            Read expected SHA-256 from SHA256SUMS.txt
  --expected-node-version <ver>   Assert bundled Node version matches

Targets, Authorization & Safety Budget:
  --harness <name>                Optional repeatable harness filter (missing required entries still block overall pass)
  --max-invocations <n>           Maximum total invocations across per-entry + concurrent checks (default: 60)
  --max-cost-usd <usd>            Maximum total USD cost ceiling (default: 3.0)
  --max-duration-ms <ms>          Maximum total wall-clock duration in ms (default: 600000)
  --per-task-timeout-ms <ms>      Maximum per-task timeout in ms (default: 60000)
  --startup-timeout-ms <ms>       Isolated instance startup timeout in ms (default: 15000)
  --shutdown-timeout-ms <ms>      Isolated instance graceful shutdown timeout in ms (default: 8000)
  --allow-real-models             Explicit opt-in required to invoke real AI models (off by default)
  --dry-run-plan                  Expand and print the 8-harness / 15-entry acceptance plan without invoking models

Output:
  --report-out <path>             Write sanitized JSON report to <path>
  --html-out <path>               Write sanitized HTML report to <path>
  --json                          Print sanitized JSON output to stdout
  -h, --help                      Show this help message

Exit codes:
  0  passed (15/15 required entries passed + multi-agent concurrency passed + clean teardown)
  1  functional_failure (confirmed defect blocks release; manual skip prohibited)
  2  invalid CLI usage or arguments
  3  not_run / missing_evidence (unauthorized, incomplete 15-entry coverage, budget-stopped, or aborted)
  4  environment_blocked (missing tool, expired login, or quota exhausted; zero functional defects)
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
    releaseTaskId: null,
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
    maxInvocations: 60,
    maxCostUsd: 3.0,
    maxDurationMs: 600000,
    perTaskTimeoutMs: 60000,
    startupTimeoutMs: 15000,
    shutdownTimeoutMs: 8000,
    allowRealModels: false,
    dryRunPlan: false,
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
      case '--release-task-id':
        opts.releaseTaskId = requireValue(argv, ++i, '--release-task-id')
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
      case '--dry-run-plan':
        opts.dryRunPlan = true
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

  if (opts.dryRunPlan) {
    const matrix = await loadSupportedAcceptanceMatrix()
    const registry = createAcceptanceDriverRegistry()
    const plan = await registry.buildFullTaskPlan({
      harnesses: opts.harnesses.length > 0 ? opts.harnesses : undefined,
      invokesRealModel: false,
    })
    const payload = {
      kind: 'multi-agent-acceptance-plan',
      harnesses: matrix.harnesses.map(h => ({
        manifestHarness: h.manifestHarness,
        runnerHarness: h.runnerHarness,
        displayName: h.displayName,
        driverModule: h.driverModule,
        entryCount: h.entries.length,
      })),
      requiredEntries: matrix.entries.map(e => ({
        entryKey: e.entryKey,
        manifestHarness: e.manifestHarness,
        runnerHarness: e.runnerHarness,
        entryId: e.entryId,
        entryDisplayName: e.entryDisplayName,
        lifecycleRequirements: e.lifecycleRequirements,
        observableInteractiveFlows: e.observableInteractiveFlows,
      })),
      plannedTaskCount: plan.tasks.length,
      delegatedToIsolatedReplay: matrix.delegatedToIsolatedReplay,
    }
    if (opts.json) {
      process.stdout.write(JSON.stringify(payload, null, 2) + '\n')
    } else {
      process.stdout.write(
        `AgentDeck Multi-Agent Acceptance Plan: ${payload.harnesses.length} harnesses, ${payload.requiredEntries.length} required entries, ${payload.plannedTaskCount} tasks\n`,
      )
      for (const e of payload.requiredEntries) {
        process.stdout.write(`  - ${e.entryKey} (${e.entryDisplayName})\n`)
      }
    }
    process.exitCode = 0
    return
  }

  if (!opts.zipPath) {
    process.stderr.write('Error: Missing required --zip <path> argument.\n\n')
    printHelp()
    process.exit(ACCEPTANCE_EXIT_CODES.INVALID_USAGE)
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
    const result = await runMultiAgentReleaseAcceptance({
      zipPath: opts.zipPath,
      releaseTaskId: opts.releaseTaskId ?? opts.taskId ?? undefined,
      releaseRunId: opts.releaseRunId ?? undefined,
      taskId: opts.taskId ?? opts.releaseTaskId ?? undefined,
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
      harnesses: opts.harnesses.length > 0 ? opts.harnesses : undefined,
      budget: {
        maxInvocations: opts.maxInvocations,
        maxCostUsd: opts.maxCostUsd,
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
      process.stdout.write(formatMultiAgentAcceptanceSummaryText(result.report))
    }

    process.exitCode = result.exitCode
  } finally {
    process.off('SIGINT', onSignal)
    process.off('SIGTERM', onSignal)
  }
}

await main()
