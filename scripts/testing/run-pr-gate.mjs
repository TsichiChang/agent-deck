#!/usr/bin/env node
import { appendFile, mkdir, writeFile } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import { DEFAULT_MIGRATION_LEDGER_PATH, DEFAULT_NODE_SUITES, EXIT_CODES } from './inventory.mjs'
import {
  DEFAULT_NODE_BASELINE_PATH,
  DEFAULT_PR_GATE_OUT_DIR,
  DEFAULT_SWIFT_BASELINE_PATH,
  VALID_COVERAGE_STAGES,
  formatPrGateMarkdownSummary,
  formatPrGateSummaryText,
  runPrGate,
} from './pr-gate.mjs'
import {
  DEFAULT_DECLARATIONS_DIR,
  DEFAULT_SUPPORTED_HARNESSES_PATH,
  DEFAULT_VENDOR_HARNESSES_PATH,
} from './scenario-coverage-checker.mjs'
import { DEFAULT_SCENARIOS_DIR } from './scenario-registry.mjs'

function printHelp() {
  process.stdout.write(`Usage: node scripts/testing/run-pr-gate.mjs [options]

Reusable PR / pre-release full L1–L3 + Node gate runner.
Always executes the complete current-commit manifest for L1, L2, L3, and Node suites
(never substitutes a partial ./test.sh affected run, never launches L4 desktop UI or real models).

Options:
  --cwd <dir>                   Repository root / working directory (default: process.cwd())
  --base <ref>                  Git base ref for new-business-lines coverage diff (default: origin/main)
  --out-dir <dir>               Output directory for sanitized reports (default: ${DEFAULT_PR_GATE_OUT_DIR})
  --json-out <path>             Override PR gate JSON report output path
  --html-out <path>             Override PR gate HTML report output path
  --swift-coverage-out <path>   Override standalone Swift coverage JSON output path
  --node-coverage-out <path>    Override standalone Node coverage JSON output path
  --coverage <scope>            Coverage scope: all (default), swift, node, or none
  --coverage-stage <stage>      Staged threshold check: observe (default), enforce_new, or enforce_all
  --skip-build                  Skip 'swift build --build-tests'
  --no-swift                    Run Node suites only (for isolated test-infra fixtures)
  --swift-bin <path>            Override swift executable path
  --node-suite <id>=<dir>       Override/define Node suite(s) for isolated verification
  --required-suite <id>         Repeatable explicit required suite ID override
  --support-manifest <path>     Override supported-harnesses manifest (default: ${DEFAULT_SUPPORTED_HARNESSES_PATH})
  --declarations-dir <dir>      Override declarations directory (default: ${DEFAULT_DECLARATIONS_DIR})
  --scenarios-dir <dir>         Override scenarios directory (default: ${DEFAULT_SCENARIOS_DIR})
  --vendor-harnesses <path>     Override vendor harnesses.json (default: ${DEFAULT_VENDOR_HARNESSES_PATH})
  --migration-ledger <path>     Override migration ledger path (default: ${DEFAULT_MIGRATION_LEDGER_PATH})
  --swift-baseline <path>       Override Swift baseline JSON path (default: ${DEFAULT_SWIFT_BASELINE_PATH})
  --node-baseline <path>        Override Node baseline JSON path (default: ${DEFAULT_NODE_BASELINE_PATH})
  --step-summary <path>         Write Markdown summary to <path> (defaults to GITHUB_STEP_SUMMARY if set)
  --json                        Print sanitized PR gate JSON report to stdout
  --quiet                       Suppress streaming child suite output
  -h, --help                    Show this help

Exit codes:
  0  PR full L1-L3 gate passed (all suites, 5 coverage categories, and enforced thresholds)
  1  Gate failed (assertion failure, skipped required case, interruption, missing suite, scenario/P0/regression gap, or enforced threshold failure)
  2  CLI usage or discovery error
  5  Environment error
`)
}

function requireValue(argv, idx, flag) {
  if (idx >= argv.length || argv[idx] === undefined) {
    throw new Error(`Missing value for ${flag}`)
  }
  return argv[idx]
}

export function parseArgs(argv) {
  const opts = {
    cwd: process.cwd(),
    baseRef: 'origin/main',
    outDir: DEFAULT_PR_GATE_OUT_DIR,
    jsonOut: null,
    htmlOut: null,
    swiftCoverageOut: null,
    nodeCoverageOut: null,
    coverage: 'all',
    coverageStage: 'observe',
    skipBuild: false,
    runSwiftSuites: true,
    swiftBin: 'swift',
    nodeSuites: null,
    requiredSuites: null,
    supportManifestPath: DEFAULT_SUPPORTED_HARNESSES_PATH,
    declarationsDir: DEFAULT_DECLARATIONS_DIR,
    scenariosDir: DEFAULT_SCENARIOS_DIR,
    vendorHarnessesPath: DEFAULT_VENDOR_HARNESSES_PATH,
    migrationLedgerPath: DEFAULT_MIGRATION_LEDGER_PATH,
    swiftBaselinePath: DEFAULT_SWIFT_BASELINE_PATH,
    nodeBaselinePath: DEFAULT_NODE_BASELINE_PATH,
    stepSummaryPath: process.env.GITHUB_STEP_SUMMARY || null,
    explicitStepSummary: false,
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
        opts.cwd = resolve(process.cwd(), requireValue(argv, ++i, '--cwd'))
        break
      case '--base':
      case '--coverage-base':
        opts.baseRef = requireValue(argv, ++i, arg)
        break
      case '--out-dir':
        opts.outDir = requireValue(argv, ++i, '--out-dir')
        break
      case '--json-out':
        opts.jsonOut = requireValue(argv, ++i, '--json-out')
        break
      case '--html-out':
        opts.htmlOut = requireValue(argv, ++i, '--html-out')
        break
      case '--swift-coverage-out':
        opts.swiftCoverageOut = requireValue(argv, ++i, '--swift-coverage-out')
        break
      case '--node-coverage-out':
        opts.nodeCoverageOut = requireValue(argv, ++i, '--node-coverage-out')
        break
      case '--coverage': {
        const val = requireValue(argv, ++i, '--coverage').trim().toLowerCase()
        if (!['all', 'swift', 'node', 'none'].includes(val)) {
          throw new Error(`Invalid --coverage value ${JSON.stringify(val)}; expected all, swift, node, or none`)
        }
        opts.coverage = val
        break
      }
      case '--coverage-stage': {
        const val = requireValue(argv, ++i, '--coverage-stage').trim().toLowerCase()
        if (!VALID_COVERAGE_STAGES.includes(val)) {
          throw new Error(`Invalid --coverage-stage value ${JSON.stringify(val)}; expected one of ${VALID_COVERAGE_STAGES.join(', ')}`)
        }
        opts.coverageStage = val
        break
      }
      case '--skip-build':
        opts.skipBuild = true
        break
      case '--no-swift':
        opts.runSwiftSuites = false
        break
      case '--swift-bin':
        opts.swiftBin = requireValue(argv, ++i, '--swift-bin')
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
      case '--required-suite': {
        const val = requireValue(argv, ++i, '--required-suite')
        if (!opts.requiredSuites) opts.requiredSuites = []
        opts.requiredSuites.push(val)
        break
      }
      case '--support-manifest':
        opts.supportManifestPath = requireValue(argv, ++i, '--support-manifest')
        break
      case '--declarations-dir':
        opts.declarationsDir = requireValue(argv, ++i, '--declarations-dir')
        break
      case '--scenarios-dir':
        opts.scenariosDir = requireValue(argv, ++i, '--scenarios-dir')
        break
      case '--vendor-harnesses':
        opts.vendorHarnessesPath = requireValue(argv, ++i, '--vendor-harnesses')
        break
      case '--migration-ledger':
        opts.migrationLedgerPath = requireValue(argv, ++i, '--migration-ledger')
        break
      case '--swift-baseline':
        opts.swiftBaselinePath = requireValue(argv, ++i, '--swift-baseline')
        break
      case '--node-baseline':
        opts.nodeBaselinePath = requireValue(argv, ++i, '--node-baseline')
        break
      case '--step-summary':
        opts.stepSummaryPath = requireValue(argv, ++i, '--step-summary')
        opts.explicitStepSummary = true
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
    process.stderr.write(`${error.message}\n`)
    process.exitCode = EXIT_CODES.DISCOVERY_FAILURE
    return
  }

  if (opts.help) {
    printHelp()
    process.exitCode = EXIT_CODES.OK
    return
  }

  process.env.AGENTDECK_DISALLOW_REAL_MODELS = '1'

  const result = await runPrGate({
    cwd: opts.cwd,
    baseRef: opts.baseRef,
    outDir: opts.outDir,
    jsonOut: opts.jsonOut,
    htmlOut: opts.htmlOut,
    swiftCoverageOut: opts.swiftCoverageOut,
    nodeCoverageOut: opts.nodeCoverageOut,
    coverage: opts.coverage,
    coverageStage: opts.coverageStage,
    skipBuild: opts.skipBuild,
    runSwiftSuites: opts.runSwiftSuites,
    swiftBin: opts.swiftBin,
    nodeSuites: opts.nodeSuites ?? DEFAULT_NODE_SUITES,
    requiredSuites: opts.requiredSuites,
    supportManifestPath: opts.supportManifestPath,
    declarationsDir: opts.declarationsDir,
    scenariosDir: opts.scenariosDir,
    vendorHarnessesPath: opts.vendorHarnessesPath,
    migrationLedgerPath: opts.migrationLedgerPath,
    swiftBaselinePath: opts.swiftBaselinePath,
    nodeBaselinePath: opts.nodeBaselinePath,
    quiet: opts.quiet || opts.json,
  })

  if (opts.stepSummaryPath) {
    const absSummary = resolve(opts.cwd, opts.stepSummaryPath)
    await mkdir(dirname(absSummary), { recursive: true })
    const md = formatPrGateMarkdownSummary(result.report)
    if (opts.explicitStepSummary) {
      await writeFile(absSummary, md, 'utf8')
    } else {
      await appendFile(absSummary, md, 'utf8')
    }
  }

  if (opts.json) {
    process.stdout.write(JSON.stringify(result.report, null, 2) + '\n')
  } else if (!opts.quiet) {
    process.stdout.write(formatPrGateSummaryText(result.report))
  }

  process.exitCode = result.exitCode
}

await main()
