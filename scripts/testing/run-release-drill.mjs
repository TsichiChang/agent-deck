#!/usr/bin/env node
import { realpathSync } from 'node:fs'
import { mkdir, readFile, writeFile } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { DEFAULT_BRANCH_PROTECTION_CONFIG_PATH } from './configure-branch-protection.mjs'
import {
  RELEASE_DRILL_EXIT_CODES,
  formatReleaseDrillText,
  renderReleaseDrillHtml,
  runFullReleaseDrill,
} from './release-drill.mjs'

function requireCliValue(argv, idx, flag) {
  if (idx >= argv.length || argv[idx] === undefined || argv[idx].startsWith('--')) {
    throw new Error(`Missing value for ${flag}`)
  }
  return argv[idx]
}

export function parseRunReleaseDrillArgs(argv) {
  const opts = {
    cwd: process.cwd(),
    outPath: null,
    htmlOutPath: null,
    runSummaryPath: null,
    l4ReportPath: null,
    swiftCoveragePath: null,
    nodeCoveragePath: null,
    branchProtectionConfigPath: DEFAULT_BRANCH_PROTECTION_CONFIG_PATH,
    skipBuild: true,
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
      case '--cwd':
        opts.cwd = resolve(process.cwd(), requireCliValue(argv, ++i, '--cwd'))
        break
      case '--out':
        opts.outPath = requireCliValue(argv, ++i, '--out')
        break
      case '--html-out':
        opts.htmlOutPath = requireCliValue(argv, ++i, '--html-out')
        break
      case '--run-summary':
        opts.runSummaryPath = requireCliValue(argv, ++i, '--run-summary')
        break
      case '--l4-report':
        opts.l4ReportPath = requireCliValue(argv, ++i, '--l4-report')
        break
      case '--swift-coverage':
        opts.swiftCoveragePath = requireCliValue(argv, ++i, '--swift-coverage')
        break
      case '--node-coverage':
        opts.nodeCoveragePath = requireCliValue(argv, ++i, '--node-coverage')
        break
      case '--branch-protection-config':
        opts.branchProtectionConfigPath = requireCliValue(argv, ++i, '--branch-protection-config')
        break
      case '--skip-build':
        opts.skipBuild = true
        break
      case '--build':
        opts.skipBuild = false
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
  process.stdout.write(`Usage: node scripts/testing/run-release-drill.mjs [options]

Execute the complete non-publishing AgentDeck Release Decision & Failure Drill Suite:
  - Drills all 4 decision paths (pass, wait, manual_skip, and every reject path) across local & GitHub gates
  - Audits all 5 Spec #70 coverage categories (100% covered; covered vs. passedInRun shown separately)
  - Audits Swift & Node business line coverage separately (90% core / 85% new, uncollected modules listed)
  - Validates declarative required checks & Environment config in --dry-run mode (zero GitHub mutations)
  - Emits sanitized JSON and HTML drill evidence reports (zero public releases, zero tags pushed, zero live models)

Options:
  --cwd <dir>                          Repository root directory (default: process.cwd())
  --out <path>                         Write sanitized JSON report to <path>
  --html-out <path>                    Write sanitized HTML report to <path>
  --run-summary <path>                 Optional unified test run summary JSON to compute passedInRun
  --l4-report <path>                   Optional L4 P0 release gate JSON report to compute L4 passedInRun
  --swift-coverage <path>              Optional fresh Swift coverage JSON (defaults to committed baseline)
  --node-coverage <path>               Optional fresh Node coverage JSON (defaults to committed baseline)
  --branch-protection-config <path>    Declarative branch protection config (default: ${DEFAULT_BRANCH_PROTECTION_CONFIG_PATH})
  --skip-build                         Skip swift build during discovery (default)
  --build                              Allow swift build during discovery
  --json                               Print sanitized JSON report to stdout
  -h, --help                           Show this help message
`)
}

async function readOptionalJson(cwd, filePath) {
  if (!filePath) return null
  const abs = resolve(cwd, filePath)
  return JSON.parse(await readFile(abs, 'utf8'))
}

export async function runReleaseDrillCli(argv = process.argv.slice(2)) {
  let opts
  try {
    opts = parseRunReleaseDrillArgs(argv)
  } catch (error) {
    process.stderr.write(`Error: ${error.message}\n\n`)
    printHelp()
    return RELEASE_DRILL_EXIT_CODES.INVALID_USAGE
  }

  if (opts.help) {
    printHelp()
    return RELEASE_DRILL_EXIT_CODES.PASSED
  }

  const runReport = await readOptionalJson(opts.cwd, opts.runSummaryPath)
  const l4Report = await readOptionalJson(opts.cwd, opts.l4ReportPath)

  const report = await runFullReleaseDrill({
    cwd: opts.cwd,
    skipBuild: opts.skipBuild,
    runReport,
    l4Report,
    swiftCoveragePath: opts.swiftCoveragePath,
    nodeCoveragePath: opts.nodeCoveragePath,
    branchProtectionConfigPath: opts.branchProtectionConfigPath,
  })

  if (opts.outPath) {
    const outAbs = resolve(opts.cwd, opts.outPath)
    await mkdir(dirname(outAbs), { recursive: true })
    await writeFile(outAbs, `${JSON.stringify(report, null, 2)}\n`, 'utf8')
  }

  if (opts.htmlOutPath) {
    const htmlAbs = resolve(opts.cwd, opts.htmlOutPath)
    await mkdir(dirname(htmlAbs), { recursive: true })
    const html = renderReleaseDrillHtml(report, { cwd: opts.cwd })
    await writeFile(htmlAbs, html, 'utf8')
  }

  if (opts.json) {
    process.stdout.write(`${JSON.stringify(report, null, 2)}\n`)
  } else {
    process.stdout.write(formatReleaseDrillText(report))
  }

  return report.exitCode
}

function resolveCanonicalPath(p) {
  try {
    return realpathSync(p)
  } catch {
    return resolve(p)
  }
}

const isMainModule =
  Boolean(process.argv[1]) &&
  resolveCanonicalPath(process.argv[1]) === resolveCanonicalPath(fileURLToPath(import.meta.url))

if (isMainModule) {
  process.exitCode = await runReleaseDrillCli(process.argv.slice(2))
}
