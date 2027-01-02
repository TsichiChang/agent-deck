#!/usr/bin/env node
import { mkdir, readFile, writeFile } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import {
  formatAffectedRationaleText,
  selectAffectedTests,
} from './affected.mjs'
import {
  DEFAULT_NODE_SUITES,
  EXIT_CODES,
  VALID_LAYERS,
  buildManifest,
  diffManifests,
  exitCodeForManifestStatus,
  normalizeLayer,
  recordCrossCommitChange,
} from './inventory.mjs'
import {
  DEFAULT_L4_ARTIFACTS_DIR,
  DEFAULT_L4_XCRESULT_DIR,
} from './l4-runner.mjs'
import {
  DEFAULT_HTML_OUT,
  DEFAULT_MANIFEST_OUT,
  DEFAULT_NODE_COVERAGE_OUT,
  DEFAULT_RUN_OUT,
  runUnifiedTests,
} from './runner.mjs'
import {
  DEFAULT_SUPPORTED_HARNESSES_PATH,
  checkScenarioCoverage,
  formatScenarioCoverageText,
} from './scenario-coverage-checker.mjs'
import { formatSwiftCoverageText } from './swift-coverage.mjs'

const DEFAULT_BASELINE_PATH = 'docs/testing/test-inventory-baseline.json'

function printHelp() {
  process.stdout.write(`Usage: ./test.sh [options]

Daily test entrypoint with deterministic pre-run manifest discovery, independent suite execution, and unified JSON/HTML failure reporting.

Modes:
  (default)                   Generate pre-run manifest, run all selected Swift & Node suites independently, emit JSON + HTML reports
  affected | --affected       Select & run tests impacted by Git changes (never auto-launches L4; falls back to full L1-L3 + Node when uncertain; fullPassProof=false)
  --list | --dry-run          List discovered test manifest (and affected rationale if in affected mode) without executing any tests
  --diff <base> [head]        Compare two manifest JSON files (if head omitted, discovers live manifest)
  --diff-baseline             Compare ${DEFAULT_BASELINE_PATH} against live manifest
  --check-scenario-coverage   Verify 100% Agent scenario coverage completeness across all supported harnesses & independent entries

Selection & Discovery Options:
  --base <ref>                Git base ref for affected mode (default: origin/main or main merge-base)
  --affected-map <path>       Override declarative affected impact map JSON (default: docs/testing/affected-map.json)
  --suite <selector>          Repeatable: all, swift, node, swift:<Target>, node:<name>, xcuitest:AgentDeckUITests
  --layer <layer>             Repeatable: L1, L2, L3, L4, node (daily default excludes L4)
  --all-layers                Run daily suites PLUS explicit L4 isolated desktop UI tests
  --scenario <id>             Run/list cases belonging to a named scenario (via migration ledger or name match)
  --filter <regex>            Filter test cases by regular expression
  --skip-build                Skip 'swift build --build-tests' during Swift discovery/execution
  --cwd <dir>                 Override working directory (default: repo root)
  --node-suite <id>=<dir>     Override/define Node suite(s) for isolated discovery/testing
  --swift-bin <path>          Override swift executable path
  --xcodebuild-bin <path>     Override xcodebuild executable path for L4
  --xcresult-dir <dir>        Directory for retained L4 .xcresult bundles (default: ${DEFAULT_L4_XCRESULT_DIR})
  --l4-artifacts-dir <dir>    Directory for sanitized L4 test-window screenshots (default: ${DEFAULT_L4_ARTIFACTS_DIR})
  --generate-visual-candidates  Record L3 visual candidate PNGs into .build/test-results/visual-candidates/ for human review (never overwrites committed baselines)
  --visual-candidates-dir <d> Override output directory for --generate-visual-candidates
  --max-ui-retries <n>        Max diagnostic retries for UI wait timeouts only (default: 1; assertion failures never retry)
  --quiet                     Suppress streaming child suite output

Output & Tracking Options:
  --json                      Print JSON output for --list / --diff / --diff-baseline / run summary
  --manifest-out <path>       Write pre-run manifest JSON (default on run: ${DEFAULT_MANIFEST_OUT})
  --run-out <path>            Write post-run summary JSON (default on run: ${DEFAULT_RUN_OUT})
  --html-out <path>           Write post-run HTML report (default on run: ${DEFAULT_HTML_OUT})
  --coverage [scope]          Collect line coverage: all (default if omitted), node, swift, or none
  --coverage-base <ref>       Git base ref for new/modified business lines comparison (target 85%)
  --swift-coverage-scope <p>  Override Swift coverage scope JSON path
  --swift-coverage-out <path> Write standalone sanitized Swift coverage JSON artifact
  --node-coverage-out <path>  Write standalone Node coverage JSON (default when enabled: ${DEFAULT_NODE_COVERAGE_OUT})
  --out <path>                Write diff JSON to <path>
  --renames <map.json>        Optional JSON map of { "oldId": "newId" } for --diff
  --record-changelog <path>   Update cross-commit changelog JSON with the diff
  --note <text>               Optional note for --record-changelog entry
  -h, --help                  Show this help

Exit codes:
  0  Success (all selected tests passed, or --list/--diff succeeded)
  1  One or more test suites failed, aborted, were missing, incomplete, or flaky
  2  Discovery failure (build/load error, invalid selector or regex)
  3  Empty suite discovered (0 cases; never treated as passed)
  4  Filtered out (filter matched 0 cases; never treated as passed)
  5  Environment error (missing prerequisite/runtime tool)
`)
}

function parseArgs(argv) {
  const opts = {
    mode: 'run',
    affected: false,
    affectedBase: null,
    affectedMap: null,
    json: false,
    suites: [],
    layers: [],
    allLayers: false,
    scenario: null,
    filter: null,
    skipBuild: false,
    cwd: process.cwd(),
    manifestOut: null,
    runOut: null,
    htmlOut: null,
    xcresultDir: null,
    l4ArtifactsDir: null,
    coverage: 'none',
    coverageBase: null,
    nodeCoverageOut: null,
    out: null,
    diffBase: null,
    diffHead: null,
    renamesPath: null,
    recordChangelog: null,
    note: null,
    nodeSuites: null,
    swiftBin: 'swift',
    xcodebuildBin: 'xcodebuild',
    maxUiRetries: 1,
    swiftCoverageScope: null,
    swiftCoverageOut: null,
    generateVisualCandidates: false,
    visualCandidatesDir: null,
    supportManifest: DEFAULT_SUPPORTED_HARNESSES_PATH,
    runSummaryPath: null,
    requireRunPass: false,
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
      case 'affected':
      case '--affected':
        opts.affected = true
        break
      case '--base':
      case '--affected-base':
        opts.affectedBase = requireValue(argv, ++i, arg)
        break
      case '--affected-map':
        opts.affectedMap = requireValue(argv, ++i, '--affected-map')
        break
      case '--list':
      case '--dry-run':
        opts.mode = 'list'
        break
      case '--json':
        opts.json = true
        break
      case '--skip-build':
        opts.skipBuild = true
        break
      case '--quiet':
        opts.quiet = true
        break
      case '--suite':
        opts.suites.push(requireValue(argv, ++i, '--suite'))
        break
      case '--layer': {
        const rawLayer = requireValue(argv, ++i, '--layer')
        const canonical = normalizeLayer(rawLayer)
        if (!canonical) {
          throw new Error(`Invalid --layer value ${JSON.stringify(rawLayer)}; expected one of: ${VALID_LAYERS.join(', ')}`)
        }
        opts.layers.push(canonical)
        break
      }
      case '--all-layers':
        opts.allLayers = true
        break
      case '--scenario':
        opts.scenario = requireValue(argv, ++i, '--scenario')
        break
      case '--xcodebuild-bin':
        opts.xcodebuildBin = requireValue(argv, ++i, '--xcodebuild-bin')
        break
      case '--xcresult-dir':
        opts.xcresultDir = requireValue(argv, ++i, '--xcresult-dir')
        break
      case '--l4-artifacts-dir':
        opts.l4ArtifactsDir = requireValue(argv, ++i, '--l4-artifacts-dir')
        break
      case '--generate-visual-candidates':
        opts.generateVisualCandidates = true
        break
      case '--visual-candidates-dir':
        opts.visualCandidatesDir = requireValue(argv, ++i, '--visual-candidates-dir')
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
      case '--html-out':
        opts.htmlOut = requireValue(argv, ++i, '--html-out')
        break
      case '--coverage': {
        const next = argv[i + 1]
        if (next && !next.startsWith('-')) {
          const val = next.trim().toLowerCase()
          if (!['all', 'node', 'swift', 'none'].includes(val)) {
            throw new Error(`Invalid --coverage value ${JSON.stringify(next)}; expected all, node, swift, or none`)
          }
          opts.coverage = val
          i += 1
        } else {
          opts.coverage = 'all'
        }
        break
      }
      case '--coverage=all':
      case '--coverage=swift':
      case '--coverage=node':
      case '--coverage=none':
        opts.coverage = arg.slice('--coverage='.length)
        break
      case '--coverage-base':
        opts.coverageBase = requireValue(argv, ++i, '--coverage-base')
        break
      case '--node-coverage-out':
        opts.nodeCoverageOut = requireValue(argv, ++i, '--node-coverage-out')
        break
      case '--swift-coverage-scope':
        opts.swiftCoverageScope = requireValue(argv, ++i, '--swift-coverage-scope')
        break
      case '--swift-coverage-out':
        opts.swiftCoverageOut = requireValue(argv, ++i, '--swift-coverage-out')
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
      case '--swift-bin':
        opts.swiftBin = requireValue(argv, ++i, '--swift-bin')
        break
      case '--max-ui-retries': {
        const raw = requireValue(argv, ++i, '--max-ui-retries')
        const parsed = Number(raw)
        if (!Number.isInteger(parsed) || parsed < 0) {
          throw new Error(`Invalid --max-ui-retries value ${JSON.stringify(raw)}; expected non-negative integer`)
        }
        opts.maxUiRetries = parsed
        break
      }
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
      case '--check-scenario-coverage':
        opts.mode = 'scenario-coverage'
        break
      case '--support-manifest':
        opts.supportManifest = requireValue(argv, ++i, '--support-manifest')
        break
      case '--run-summary':
        opts.runSummaryPath = requireValue(argv, ++i, '--run-summary')
        break
      case '--require-run-pass':
        opts.requireRunPass = true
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

function formatManifestText(manifest) {
  const layerSuffix = manifest.selection.layers?.length ? ` layers=[${manifest.selection.layers.join(', ')}]` : ''
  const scenarioSuffix = manifest.selection.scenario ? ` scenario=${manifest.selection.scenario}` : ''
  const lines = [
    `Commit: ${manifest.commit}`,
    `Selection: suites=[${manifest.selection.suites.join(', ')}]${layerSuffix}${scenarioSuffix} filter=${manifest.selection.filter ?? 'none'}`,
    `Status: ${manifest.status}${manifest.reason ? ` (${manifest.reason})` : ''}`,
    `Summary: ${manifest.summary.selectedCases}/${manifest.summary.discoveredCases} cases across ${manifest.summary.suiteCount} suite(s)`,
  ]
  for (const s of manifest.suites) {
    lines.push(`  [${s.status}] ${s.id}${s.layer ? ` (${s.layer})` : ''}: ${s.selectedCount}/${s.discoveredCount}${s.reason ? ` — ${s.reason}` : ''}`)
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

function formatRunSummaryText(report) {
  const s = report.summary
  const lines = [
    '',
    `=== AgentDeck Test Summary (${report.overallStatus}) ===`,
    `Total: ${s.total} | passed=${s.passed} failed=${s.failed} skipped=${s.skipped} not_started=${s.not_started} interrupted=${s.interrupted} environment_error=${s.environment_error} flaky=${s.flaky}`,
  ]
  if (report.selection?.mode === 'affected') {
    lines.push(
      `Scope: affected (${report.selection.scope ?? (report.selection.isPartial ? 'partial' : 'fallback_full_daily')}) | isPartial=${Boolean(report.selection.isPartial)} | fullPassProof=false`,
    )
    if (report.selection.fallback && report.selection.fallbackReason) {
      lines.push(`Fallback reason: ${report.selection.fallbackReason}`)
    }
    if (Array.isArray(report.selection.recommendedL4) && report.selection.recommendedL4.length > 0) {
      lines.push('Recommended explicit L4 runs (NOT auto-launched):')
      for (const wf of report.selection.recommendedL4) {
        lines.push(`  - [${wf.priority}] ${wf.id}: ${wf.command}`)
      }
    }
  }
  for (const suite of report.suites) {
    lines.push(
      `  [${suite.status}] ${suite.id} (${suite.layer}): ${suite.counts.passed}/${suite.expectedCases} passed` +
      (suite.reason ? ` — ${suite.reason}` : ''),
    )
  }
  if (report.coverage?.swift) {
    lines.push(formatSwiftCoverageText(report.coverage.swift))
  }
  if (report.coverage?.node) {
    const nc = report.coverage.node
    const biz = nc.summary.business
    const pctText = biz.lineCoveragePct === null ? 'uncollected' : `${biz.lineCoveragePct}%`
    lines.push(
      `Node coverage [${nc.status}]: ${biz.coveredLines}/${biz.executableLines} business lines (${pctText}, target ${biz.targetPct}%, gap ${biz.gapToTargetPct}%)`,
    )
    if (biz.uncollectedCount > 0) {
      lines.push(`  Uncollected Node modules: ${biz.uncollectedModules.join(', ')}`)
    }
    const nl = nc.newBusinessLines
    if (nl.status === 'not_applicable') {
      lines.push(`  New Node business lines (${nl.baseRef ?? 'none'}): not_applicable`)
    } else if (nl.status === 'unavailable') {
      lines.push(`  New Node business lines (${nl.baseRef ?? 'none'}): unavailable — ${nl.reason ?? ''}`)
    } else {
      lines.push(
        `  New Node business lines (${nl.baseRef}): ${nl.coveredLines}/${nl.executableLines} (${nl.lineCoveragePct}%, target ${nl.targetPct}%, gap ${nl.gapToTargetPct}%)`,
      )
    }
  }
  if (report.scenarioCoverage) {
    const sc = report.scenarioCoverage
    const ep = sc.summary.entryPoints
    lines.push(
      `Scenario coverage [${sc.status}]: harnesses=${sc.summary.harnessesCovered}/${sc.summary.harnessesTotal} entries=${ep.covered}/${ep.total} covered (${ep.selectedInRun}/${ep.total} selected, ${ep.passedInRun}/${ep.total} passed)`,
    )
  }
  if (report.artifacts?.jsonReportPath) {
    lines.push(`JSON report: ${report.artifacts.jsonReportPath}`)
  }
  if (report.artifacts?.htmlReportPath) {
    lines.push(`HTML report: ${report.artifacts.htmlReportPath}`)
  }
  if (report.artifacts?.swiftCoveragePath) {
    lines.push(`Swift coverage JSON: ${report.artifacts.swiftCoveragePath}`)
  }
  if (Array.isArray(report.artifacts?.xcresultPaths) && report.artifacts.xcresultPaths.length > 0) {
    lines.push(`Xcode result bundle(s): ${report.artifacts.xcresultPaths.join(', ')}`)
  }
  if (report.artifacts?.nodeCoveragePath) {
    lines.push(`Node coverage JSON: ${report.artifacts.nodeCoveragePath}`)
  }
  return lines.join('\n') + '\n'
}

async function handleDiff(opts) {
  const basePath = resolve(opts.cwd, opts.diffBase)
  let baseManifest
  try {
    baseManifest = JSON.parse(await readFile(basePath, 'utf8'))
  } catch (error) {
    process.stderr.write(`Failed to read base manifest ${basePath}: ${error.message}\n`)
    process.exitCode = EXIT_CODES.DISCOVERY_FAILURE
    return
  }

  let headManifest
  if (opts.diffHead) {
    const headPath = resolve(opts.cwd, opts.diffHead)
    try {
      headManifest = JSON.parse(await readFile(headPath, 'utf8'))
    } catch (error) {
      process.stderr.write(`Failed to read head manifest ${headPath}: ${error.message}\n`)
      process.exitCode = EXIT_CODES.DISCOVERY_FAILURE
      return
    }
  } else {
    headManifest = await buildManifest({
      cwd: opts.cwd,
      suites: opts.suites.length > 0 ? opts.suites : (baseManifest.selection?.suites ?? ['all']),
      layers: opts.layers.length > 0 ? opts.layers : (baseManifest.selection?.layers ?? []),
      allLayers: opts.allLayers || Boolean(baseManifest.selection?.allLayers),
      scenario: opts.scenario ?? baseManifest.selection?.scenario ?? null,
      filter: opts.filter ?? baseManifest.selection?.filter ?? null,
      skipBuild: opts.skipBuild,
      swiftBin: opts.swiftBin,
      nodeSuites: opts.nodeSuites ?? DEFAULT_NODE_SUITES,
    })
    if (headManifest.status !== 'ok') {
      process.stderr.write(`Cannot diff: live manifest discovery status=${headManifest.status}: ${headManifest.reason}\n`)
      process.exitCode = exitCodeForManifestStatus(headManifest.status)
      return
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

async function handleList(opts) {
  const affectedPlan = opts.affected
    ? await selectAffectedTests({
        cwd: opts.cwd,
        baseRef: opts.affectedBase,
        mapPath: opts.affectedMap,
      })
    : null

  const manifest = await buildManifest({
    cwd: opts.cwd,
    suites: opts.suites,
    layers: opts.layers,
    allLayers: opts.affected ? false : opts.allLayers,
    scenario: opts.scenario,
    filter: opts.filter,
    affectedPlan,
    skipBuild: opts.skipBuild,
    swiftBin: opts.swiftBin,
    nodeSuites: opts.nodeSuites ?? DEFAULT_NODE_SUITES,
  })

  if (opts.manifestOut) {
    await writeJsonFile(resolve(opts.cwd, opts.manifestOut), manifest)
  }

  if (opts.json) {
    process.stdout.write(JSON.stringify(manifest, null, 2) + '\n')
  } else {
    if (affectedPlan) {
      const effectivePlan = {
        ...affectedPlan,
        scope: manifest.selection?.scope ?? affectedPlan.scope,
        fallback: manifest.selection?.fallback ?? affectedPlan.fallback,
        fallbackReason: manifest.selection?.fallbackReason ?? affectedPlan.fallbackReason,
        isPartial: manifest.selection?.isPartial ?? affectedPlan.isPartial,
        fullPassProof: false,
        layers: manifest.selection?.layers ?? affectedPlan.layers,
        suites: manifest.selection?.suites ?? affectedPlan.suites,
        rationale: manifest.selection?.rationale ?? affectedPlan.rationale,
        recommendedL4: manifest.selection?.recommendedL4 ?? affectedPlan.recommendedL4,
      }
      process.stdout.write(formatAffectedRationaleText(effectivePlan))
    }
    process.stdout.write(formatManifestText(manifest))
  }
  if (manifest.status !== 'ok') {
    process.stderr.write(`Test discovery status=${manifest.status}: ${manifest.reason}\n`)
  }
  process.exitCode = exitCodeForManifestStatus(manifest.status)
}

function buildReproducibleRunCommand(opts) {
  const parts = ['./test.sh']
  if (opts.affected) {
    parts.push('affected')
    if (opts.affectedBase) {
      parts.push('--base', opts.affectedBase)
    }
  }
  for (const s of opts.suites) {
    parts.push('--suite', s)
  }
  for (const l of opts.layers) {
    parts.push('--layer', l)
  }
  if (opts.allLayers && !opts.affected) {
    parts.push('--all-layers')
  }
  if (opts.scenario) {
    parts.push('--scenario', opts.scenario)
  }
  if (opts.filter) {
    parts.push('--filter', opts.filter)
  }
  if (opts.coverage && opts.coverage !== 'none') {
    parts.push('--coverage', opts.coverage)
  }
  if (opts.coverageBase) {
    parts.push('--coverage-base', opts.coverageBase)
  }
  return parts.join(' ')
}

async function handleRun(opts) {
  const result = await runUnifiedTests({
    cwd: opts.cwd,
    suites: opts.suites,
    layers: opts.layers,
    allLayers: opts.affected ? false : opts.allLayers,
    scenario: opts.scenario,
    filter: opts.filter,
    affected: opts.affected,
    affectedBase: opts.affectedBase,
    affectedMapPath: opts.affectedMap,
    onAffectedPlan: plan => {
      if (!opts.json && !opts.quiet) {
        process.stdout.write(formatAffectedRationaleText(plan))
      }
    },
    skipBuild: opts.skipBuild,
    nodeSuites: opts.nodeSuites ?? DEFAULT_NODE_SUITES,
    swiftBin: opts.swiftBin,
    xcodebuildBin: opts.xcodebuildBin,
    manifestOut: opts.manifestOut ?? DEFAULT_MANIFEST_OUT,
    runOut: opts.runOut ?? DEFAULT_RUN_OUT,
    htmlOut: opts.htmlOut ?? DEFAULT_HTML_OUT,
    xcresultDir: opts.xcresultDir ?? DEFAULT_L4_XCRESULT_DIR,
    l4ArtifactsDir: opts.l4ArtifactsDir ?? DEFAULT_L4_ARTIFACTS_DIR,
    coverage: opts.coverage,
    coverageBase: opts.coverageBase,
    nodeCoverageOut: opts.nodeCoverageOut,
    swiftCoverageScope: opts.swiftCoverageScope,
    swiftCoverageOut: opts.swiftCoverageOut,
    reproduceCommand: buildReproducibleRunCommand(opts),
    maxUiRetries: opts.maxUiRetries,
    quiet: opts.quiet || opts.json,
    generateVisualCandidates: opts.generateVisualCandidates,
    visualCandidatesDir: opts.visualCandidatesDir,
  })

  if (opts.json) {
    process.stdout.write(JSON.stringify(result.report, null, 2) + '\n')
  } else if (!opts.quiet) {
    process.stdout.write(formatRunSummaryText(result.report))
  }

  process.exitCode = result.exitCode
}

async function handleScenarioCoverage(opts) {
  let runReport = null
  if (opts.runSummaryPath) {
    try {
      runReport = JSON.parse(await readFile(resolve(opts.cwd, opts.runSummaryPath), 'utf8'))
    } catch (error) {
      process.stderr.write(`Failed to read --run-summary ${opts.runSummaryPath}: ${error.message}\n`)
      process.exitCode = EXIT_CODES.DISCOVERY_FAILURE
      return
    }
  }

  let result
  try {
    result = await checkScenarioCoverage({
      cwd: opts.cwd,
      supportManifestPath: opts.supportManifest,
      runReport,
      requireRunPass: opts.requireRunPass,
      nodeSuites: opts.nodeSuites ?? DEFAULT_NODE_SUITES,
      swiftBuild: false,
      skipSwiftBuild: true,
      allowStaticSwiftFallback: true,
      swiftBin: opts.swiftBin,
    })
  } catch (error) {
    process.stderr.write(`Scenario coverage check failed: ${error.message}\n`)
    process.exitCode = EXIT_CODES.DISCOVERY_FAILURE
    return
  }

  if (opts.out) {
    await writeJsonFile(resolve(opts.cwd, opts.out), result)
  }

  if (opts.json) {
    process.stdout.write(JSON.stringify(result, null, 2) + '\n')
  } else {
    process.stdout.write(formatScenarioCoverageText(result))
  }

  process.exitCode = result.status === 'passed' ? EXIT_CODES.OK : EXIT_CODES.TEST_FAILURE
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

  if (opts.mode === 'diff') {
    await handleDiff(opts)
  } else if (opts.mode === 'list') {
    await handleList(opts)
  } else if (opts.mode === 'scenario-coverage') {
    await handleScenarioCoverage(opts)
  } else {
    await handleRun(opts)
  }
}

await main()
