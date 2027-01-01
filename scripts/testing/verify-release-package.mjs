#!/usr/bin/env node
import { mkdir, writeFile } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import {
  formatVerificationReportText,
  verifyReleasePackage,
} from './release-package-verifier.mjs'

function printHelp() {
  process.stdout.write(`Usage: node scripts/testing/verify-release-package.mjs --zip <path> [options]

Verify a candidate signed AgentDeck macOS release ZIP in complete isolation
(never leans on repo source tree or touches daily user profile/data).

Required:
  --zip <path>                    Path to candidate signed .zip archive

Candidate Metadata & Assertions:
  --commit <sha>                  Candidate git commit SHA recorded in report
  --source <label>                Source origin recorded in report (e.g. local-dry-run, github-actions-run:<id>)
  --expected-source <label>       Assert candidate source matches exactly
  --expected-version <semver>     Assert Info.plist CFBundleShortVersionString (leading 'v' optional)
  --expected-build <num>          Assert Info.plist CFBundleVersion
  --expected-bundle-id <id>       Assert Info.plist CFBundleIdentifier (default: org.agentdeck.t3control)
  --expected-sha256 <hex>         Assert candidate ZIP SHA-256 hex digest
  --sha256-file <path>            Read expected SHA-256 from SHA256SUMS.txt
  --expected-node-version <ver>   Assert bundled Node version matches (default: current runner ${process.version})

Execution & Output:
  --report-out <path>             Write structured machine-readable JSON report to <path>
  --json                          Print JSON report to stdout
  --timeout-ms <ms>               Startup / monitor readiness timeout (default: 15000)
  --shutdown-timeout-ms <ms>      Graceful SIGTERM exit timeout (default: 8000)
  --skip-runtime                  Run static archive/signature/resource/node/hook checks only
  --keep-temp                     Keep isolated extraction/profile temp directory for debugging
  -h, --help                      Show this help message

Exit codes:
  0  All verification steps passed
  1  Verification failed (failed step recorded in output & report)
  2  Invalid CLI usage or arguments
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

function parseArgs(argv) {
  const opts = {
    zipPath: null,
    commit: null,
    source: null,
    expectedSource: null,
    expectedVersion: null,
    expectedBuild: null,
    expectedBundleId: null,
    expectedSha256: null,
    sha256File: null,
    expectedNodeVersion: null,
    reportOut: null,
    json: false,
    timeoutMs: undefined,
    shutdownTimeoutMs: undefined,
    skipRuntime: false,
    keepTemp: false,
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
      case '--commit':
      case '--expected-commit':
        opts.commit = requireValue(argv, ++i, arg)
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
      case '--report-out':
        opts.reportOut = requireValue(argv, ++i, '--report-out')
        break
      case '--json':
        opts.json = true
        break
      case '--timeout-ms':
        opts.timeoutMs = parsePositiveInt(requireValue(argv, ++i, '--timeout-ms'), '--timeout-ms')
        break
      case '--shutdown-timeout-ms':
        opts.shutdownTimeoutMs = parsePositiveInt(requireValue(argv, ++i, '--shutdown-timeout-ms'), '--shutdown-timeout-ms')
        break
      case '--skip-runtime':
        opts.skipRuntime = true
        break
      case '--keep-temp':
        opts.keepTemp = true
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
    process.exit(2)
  }

  if (opts.help) {
    printHelp()
    process.exit(0)
  }

  if (!opts.zipPath) {
    process.stderr.write('Error: Missing required --zip <path> argument.\n\n')
    printHelp()
    process.exit(2)
  }

  const report = await verifyReleasePackage(opts)

  if (opts.reportOut) {
    const outPath = resolve(opts.reportOut)
    await mkdir(dirname(outPath), { recursive: true })
    await writeFile(outPath, JSON.stringify(report, null, 2) + '\n', 'utf8')
  }

  if (opts.json) {
    process.stdout.write(JSON.stringify(report, null, 2) + '\n')
  } else {
    process.stdout.write(formatVerificationReportText(report))
  }

  process.exit(report.ok ? 0 : 1)
}

await main()
