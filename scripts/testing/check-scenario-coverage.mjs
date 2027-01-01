#!/usr/bin/env node
import { mkdir, readFile, writeFile } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import {
  DEFAULT_DECLARATIONS_DIR,
  DEFAULT_SUPPORTED_HARNESSES_PATH,
  DEFAULT_VENDOR_HARNESSES_PATH,
  checkScenarioCoverage,
  formatScenarioCoverageText,
} from './scenario-coverage-checker.mjs'
import { DEFAULT_SCENARIOS_DIR } from './scenario-registry.mjs'

function printHelp() {
  process.stdout.write(`Usage: node scripts/testing/check-scenario-coverage.mjs [options]

Verify 100% Agent scenario coverage completeness across all supported harnesses, independent entry points,
observable states, declared key boundaries, unobservable signal no-guessing tests, and real executable test cases.

Options:
  --cwd <dir>                   Working directory / repository root (default: process.cwd())
  --support-manifest <path>     Canonical supported-harnesses manifest (default: ${DEFAULT_SUPPORTED_HARNESSES_PATH})
  --declarations-dir <dir>      Declarations directory (default: ${DEFAULT_DECLARATIONS_DIR})
  --scenarios-dir <dir>         Scenarios directory (default: ${DEFAULT_SCENARIOS_DIR})
  --vendor-harnesses <path>     Vendor harnesses.json path (default: ${DEFAULT_VENDOR_HARNESSES_PATH})
  --manifest <path>             Pre-discovered test manifest JSON file
  --run-summary <path>          Unified run-summary JSON file to compute selectedInRun & passedInRun
  --require-run-pass            Fail if any required covered item did not pass in --run-summary
  --swift-build                 Run 'swift build --build-tests' before Swift test discovery
  --skip-build                  Skip 'swift build' and reuse existing .build / static fallback (default)
  --no-static-swift-fallback    Disable static Swift XCTest source fallback if .build is absent
  --out <path>                  Write JSON report to <path>
  --json                        Print JSON report to stdout
  -h, --help                    Show this help

Exit codes:
  0  Coverage completeness check passed (100% covered, and 100% passed if --require-run-pass)
  1  One or more coverage gaps, invalid declarations/scenarios, missing cases, or non-passing run items
  2  CLI usage or file read error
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
    supportManifestPath: DEFAULT_SUPPORTED_HARNESSES_PATH,
    declarationsDir: DEFAULT_DECLARATIONS_DIR,
    scenariosDir: DEFAULT_SCENARIOS_DIR,
    vendorHarnessesPath: DEFAULT_VENDOR_HARNESSES_PATH,
    manifestPath: null,
    runSummaryPath: null,
    requireRunPass: false,
    swiftBuild: false,
    allowStaticSwiftFallback: true,
    outPath: null,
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
        opts.cwd = resolve(process.cwd(), requireValue(argv, ++i, '--cwd'))
        break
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
      case '--manifest':
        opts.manifestPath = requireValue(argv, ++i, '--manifest')
        break
      case '--run-summary':
        opts.runSummaryPath = requireValue(argv, ++i, '--run-summary')
        break
      case '--require-run-pass':
        opts.requireRunPass = true
        break
      case '--swift-build':
        opts.swiftBuild = true
        break
      case '--skip-build':
      case '--skip-swift-build':
        opts.swiftBuild = false
        break
      case '--no-static-swift-fallback':
        opts.allowStaticSwiftFallback = false
        break
      case '--out':
        opts.outPath = requireValue(argv, ++i, '--out')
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
    process.stderr.write(`${error.message}\n`)
    process.exitCode = 2
    return
  }

  if (opts.help) {
    printHelp()
    process.exitCode = 0
    return
  }

  let manifest = null
  let runReport = null
  try {
    if (opts.manifestPath) {
      manifest = JSON.parse(await readFile(resolve(opts.cwd, opts.manifestPath), 'utf8'))
    }
    if (opts.runSummaryPath) {
      runReport = JSON.parse(await readFile(resolve(opts.cwd, opts.runSummaryPath), 'utf8'))
    }
  } catch (error) {
    process.stderr.write(`Failed to read input JSON: ${error.message}\n`)
    process.exitCode = 2
    return
  }

  let result
  try {
    result = await checkScenarioCoverage({
      cwd: opts.cwd,
      supportManifestPath: opts.supportManifestPath,
      declarationsDir: opts.declarationsDir,
      scenariosDir: opts.scenariosDir,
      vendorHarnessesPath: opts.vendorHarnessesPath,
      manifest,
      runReport,
      requireRunPass: opts.requireRunPass,
      swiftBuild: opts.swiftBuild,
      skipSwiftBuild: !opts.swiftBuild,
      allowStaticSwiftFallback: opts.allowStaticSwiftFallback,
    })
  } catch (error) {
    process.stderr.write(`Scenario coverage check error: ${error.message}\n`)
    process.exitCode = 2
    return
  }

  if (opts.outPath) {
    const outAbs = resolve(opts.cwd, opts.outPath)
    await mkdir(dirname(outAbs), { recursive: true })
    await writeFile(outAbs, JSON.stringify(result, null, 2) + '\n', 'utf8')
  }

  if (opts.json) {
    process.stdout.write(JSON.stringify(result, null, 2) + '\n')
  } else {
    process.stdout.write(formatScenarioCoverageText(result))
  }

  process.exitCode = result.status === 'passed' ? 0 : 1
}

await main()
