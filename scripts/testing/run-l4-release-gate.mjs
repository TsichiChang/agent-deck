#!/usr/bin/env node
import {
  DEFAULT_L4_GATE_HTML_OUT,
  DEFAULT_L4_GATE_REPORT_OUT,
  L4_GATE_EXIT_CODES,
  VALID_RUNNER_KINDS,
  formatL4ReleaseGateText,
  runL4ReleaseGate,
} from './l4-release-gate.mjs'
import {
  DEFAULT_L4_ARTIFACTS_DIR,
  DEFAULT_L4_DERIVED_DATA_DIR,
  DEFAULT_L4_XCRESULT_DIR,
} from './l4-runner.mjs'

function printHelp() {
  process.stdout.write(`Usage: node scripts/testing/run-l4-release-gate.mjs [options]

Execute and evaluate the AgentDeck L4 UI automation release gate against the isolated
AgentDeckTestApp.app (enforcing AGENTDECK_DISALLOW_REAL_MODELS=1).

Separates the 3 mandatory P0 release-gate workflows from the 2 non-blocking P1 workflows
(MenuBarPopoverToDashboardUITests environment probe and LightingPresetRestoreUITests).
A controlled UI timeout may retry AT MOST ONCE for diagnostics and marks the case flaky,
which still blocks canPassReleaseGate.

Options:
  --cwd <dir>                     Repository root directory (default: current working directory)
  --runner-kind <kind>            Runner environment: ${VALID_RUNNER_KINDS.join(' | ')} (default: auto-detect)
  --repeat <n>                    Number of consecutive stability runs >= 1 (default: 1)
  --probe-menubar                 Run MenuBarPopoverToDashboardUITests as non-blocking env probe (default)
  --no-probe-menubar              Skip the non-blocking menu bar environment probe
  --include-p1                    Run both optional P1 workflows as non-blocking diagnostics (default: off)
  --no-include-p1                 Do not promote or run optional LightingPresetRestoreUITests
  --max-ui-retries <0|1>          Diagnostic retry budget for controlled UI timeouts (default: 1, max: 1)
  --report-out <path>             Sanitized JSON report output (default: ${DEFAULT_L4_GATE_REPORT_OUT})
  --html-out <path>               Sanitized HTML report output (default: ${DEFAULT_L4_GATE_HTML_OUT})
  --xcresult-dir <dir>            Directory for .xcresult bundles (default: ${DEFAULT_L4_XCRESULT_DIR})
  --l4-artifacts-dir <dir>        Directory for test-window screenshots/logs (default: ${DEFAULT_L4_ARTIFACTS_DIR})
  --derived-data-dir <dir>        xcodebuild DerivedData directory (default: ${DEFAULT_L4_DERIVED_DATA_DIR})
  --xcodebuild-bin <path>         Override xcodebuild binary path (default: xcodebuild)
  --commit <sha>                  Record explicit commit SHA in report
  --json                          Print sanitized JSON gate report to stdout
  --quiet                         Suppress live xcodebuild stdout/stderr streaming
  -h, --help                      Show this help message

Exit codes:
  0  passed (all 3 required P0 workflows passed across all repeat runs; canPassReleaseGate=true)
  1  failed or flaky (P0 failure, missing/skipped P0, or flaky retry; canPassReleaseGate=false)
  2  invalid CLI usage or arguments
  5  environment_error (macOS UI testing / Automation Mode / host blocked; canPassReleaseGate=false)
`)
}

function requireValue(argv, idx, flag) {
  if (idx >= argv.length || argv[idx] === undefined || argv[idx].startsWith('--')) {
    throw new Error(`Missing value for ${flag}`)
  }
  return argv[idx]
}

function parseStrictInt(raw, flag) {
  if (!/^-?\d+$/.test(String(raw).trim())) {
    throw new Error(`Invalid integer for ${flag}: ${raw}`)
  }
  return Number.parseInt(raw, 10)
}

export function parseArgs(argv) {
  const opts = {
    cwd: process.cwd(),
    runnerKind: null,
    repeat: 1,
    probeMenubar: true,
    includeP1: false,
    maxUiRetries: 1,
    reportOut: DEFAULT_L4_GATE_REPORT_OUT,
    htmlOut: DEFAULT_L4_GATE_HTML_OUT,
    xcresultDir: DEFAULT_L4_XCRESULT_DIR,
    l4ArtifactsDir: DEFAULT_L4_ARTIFACTS_DIR,
    derivedDataDir: DEFAULT_L4_DERIVED_DATA_DIR,
    xcodebuildBin: 'xcodebuild',
    commit: null,
    json: false,
    quiet: false,
    help: false,
  }

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    switch (arg) {
      case '-h':
      case '--help':
        opts.help = true
        break
      case '--cwd':
        opts.cwd = requireValue(argv, ++i, '--cwd')
        break
      case '--runner-kind': {
        const val = requireValue(argv, ++i, '--runner-kind')
        if (!VALID_RUNNER_KINDS.includes(val)) {
          throw new Error(
            `Invalid --runner-kind: ${val} (expected one of ${VALID_RUNNER_KINDS.join(', ')})`,
          )
        }
        opts.runnerKind = val
        break
      }
      case '--repeat': {
        const val = parseStrictInt(requireValue(argv, ++i, '--repeat'), '--repeat')
        if (val < 1) {
          throw new Error(`Invalid --repeat: ${val} (expected integer >= 1)`)
        }
        opts.repeat = val
        break
      }
      case '--probe-menubar':
        opts.probeMenubar = true
        break
      case '--no-probe-menubar':
        opts.probeMenubar = false
        break
      case '--include-p1':
        opts.includeP1 = true
        break
      case '--no-include-p1':
        opts.includeP1 = false
        break
      case '--max-ui-retries': {
        const val = parseStrictInt(requireValue(argv, ++i, '--max-ui-retries'), '--max-ui-retries')
        if (val < 0 || val > 1) {
          throw new Error(
            `Invalid --max-ui-retries: ${val} (controlled UI timeouts may retry AT MOST ONCE: 0 or 1)`,
          )
        }
        opts.maxUiRetries = val
        break
      }
      case '--report-out':
        opts.reportOut = requireValue(argv, ++i, '--report-out')
        break
      case '--html-out':
        opts.htmlOut = requireValue(argv, ++i, '--html-out')
        break
      case '--xcresult-dir':
        opts.xcresultDir = requireValue(argv, ++i, '--xcresult-dir')
        break
      case '--l4-artifacts-dir':
        opts.l4ArtifactsDir = requireValue(argv, ++i, '--l4-artifacts-dir')
        break
      case '--derived-data-dir':
        opts.derivedDataDir = requireValue(argv, ++i, '--derived-data-dir')
        break
      case '--xcodebuild-bin':
        opts.xcodebuildBin = requireValue(argv, ++i, '--xcodebuild-bin')
        break
      case '--commit':
        opts.commit = requireValue(argv, ++i, '--commit')
        break
      case '--json':
        opts.json = true
        break
      case '--quiet':
        opts.quiet = true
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
    process.exitCode = L4_GATE_EXIT_CODES.INVALID_USAGE
    return
  }

  if (opts.help) {
    printHelp()
    process.exitCode = 0
    return
  }

  try {
    const result = await runL4ReleaseGate({
      cwd: opts.cwd,
      runnerKind: opts.runnerKind,
      repeat: opts.repeat,
      probeMenubar: opts.probeMenubar,
      includeP1: opts.includeP1,
      maxUiRetries: opts.maxUiRetries,
      reportOut: opts.reportOut,
      htmlOut: opts.htmlOut,
      xcresultDir: opts.xcresultDir,
      l4ArtifactsDir: opts.l4ArtifactsDir,
      derivedDataDir: opts.derivedDataDir,
      xcodebuildBin: opts.xcodebuildBin,
      commit: opts.commit,
      quiet: opts.quiet,
    })

    if (opts.json) {
      process.stdout.write(JSON.stringify(result.report, null, 2) + '\n')
    } else {
      process.stdout.write(formatL4ReleaseGateText(result.report))
    }

    process.exitCode = result.exitCode
  } catch (error) {
    process.stderr.write(`Error: ${error?.message ?? String(error)}\n`)
    process.exitCode = L4_GATE_EXIT_CODES.FAILED
  }
}

await main()
