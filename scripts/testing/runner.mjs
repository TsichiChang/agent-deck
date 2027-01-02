import { spawn } from 'node:child_process'
import { access, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join, posix, relative, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { selectAffectedTests } from './affected.mjs'
import { renderHtmlReport } from './html-report.mjs'
import { DEFAULT_NODE_SUITES, buildManifest } from './inventory.mjs'
import {
  DEFAULT_L4_ARTIFACTS_DIR,
  DEFAULT_L4_DERIVED_DATA_DIR,
  DEFAULT_L4_XCRESULT_DIR,
  runL4Suite,
} from './l4-runner.mjs'
import { analyzeNodeCoverage } from './node-coverage.mjs'
import { isRetryableUITimeout, reconcileRun } from './reconcile.mjs'
import { sanitizeReport } from './sanitize.mjs'
import {
  DEFAULT_SUPPORTED_HARNESSES_PATH,
  checkScenarioCoverage,
} from './scenario-coverage-checker.mjs'
import { collectSwiftCoverage, resolveSwiftCodecovPath } from './swift-coverage.mjs'

const nodeEventReporterPath = fileURLToPath(new URL('./node-event-reporter.mjs', import.meta.url))
const nodeExecHookPath = fileURLToPath(new URL('./node-exec-hook.mjs', import.meta.url))

export const DEFAULT_MANIFEST_OUT = '.build/test-results/manifest.json'
export const DEFAULT_RUN_OUT = '.build/test-results/run-summary.json'
export const DEFAULT_HTML_OUT = '.build/test-results/report.html'
export const DEFAULT_NODE_COVERAGE_OUT = '.build/test-results/node-coverage.json'

function escapeRegex(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

function portablePath(cwd, absPath) {
  if (!absPath) return null
  const rel = relative(cwd, absPath)
  if (!rel.startsWith('..') && !rel.startsWith('/')) {
    return rel.split(sep).join(posix.sep)
  }
  return absPath
}

async function writeJsonFile(filePath, data) {
  await mkdir(dirname(filePath), { recursive: true })
  await writeFile(filePath, JSON.stringify(data, null, 2) + '\n', 'utf8')
}

async function writeTextFile(filePath, text) {
  await mkdir(dirname(filePath), { recursive: true })
  await writeFile(filePath, text, 'utf8')
}

async function readNdjsonEvents(filePath) {
  let raw
  try {
    raw = await readFile(filePath, 'utf8')
  } catch (error) {
    if (error?.code === 'ENOENT') return []
    throw error
  }
  const events = []
  for (const line of raw.split(/\r?\n/)) {
    const trimmed = line.trim()
    if (!trimmed) continue
    try {
      events.push(JSON.parse(trimmed))
    } catch {
      // Ignore partial trailing line if process crashed mid-write
    }
  }
  return events
}

function spawnCapture(command, args, { cwd, env, quiet = false }) {
  return new Promise(resolvePromise => {
    let stdout = ''
    let stderr = ''
    let settled = false

    let child
    try {
      child = spawn(command, args, {
        cwd,
        env,
        stdio: ['ignore', 'pipe', 'pipe'],
      })
    } catch (error) {
      resolvePromise({
        exitCode: null,
        signal: null,
        spawnError: { code: error?.code ?? null, message: error?.message ?? String(error) },
        stdout: '',
        stderr: '',
      })
      return
    }

    child.stdout?.setEncoding('utf8')
    child.stderr?.setEncoding('utf8')
    child.stdout?.on('data', chunk => {
      stdout += chunk
      if (!quiet) process.stdout.write(chunk)
    })
    child.stderr?.on('data', chunk => {
      stderr += chunk
      if (!quiet) process.stderr.write(chunk)
    })

    child.on('error', error => {
      if (settled) return
      settled = true
      resolvePromise({
        exitCode: null,
        signal: null,
        spawnError: { code: error?.code ?? null, message: error?.message ?? String(error) },
        stdout,
        stderr,
      })
    })

    child.on('close', (code, signal) => {
      if (settled) return
      settled = true
      resolvePromise({
        exitCode: code,
        signal: signal ?? null,
        spawnError: null,
        stdout,
        stderr,
      })
    })
  })
}

async function runSwiftSuite({
  suite,
  manifest,
  cwd,
  filter,
  scenario,
  layers,
  suites,
  swiftBin,
  quiet,
  maxUiRetries,
  eventsDir,
  suiteIndex,
  enableCodeCoverage = false,
  nodeV8CoverageDir = null,
  generateVisualCandidates = false,
  visualCandidatesDir = null,
}) {
  const baseSwiftArgs = ['test', '--skip-build']
  if (enableCodeCoverage) {
    baseSwiftArgs.push('--enable-code-coverage')
  }
  const suiteCases = manifest.cases.filter(c => c.suite === suite.id)
  const isSubset = suiteCases.length > 0 && suiteCases.length < suite.discoveredCount
  const totalSwiftSuites = manifest.suites.filter(s => s.runner === 'swift').length
  const hasExplicitSwiftScope =
    totalSwiftSuites > 1 ||
    (layers?.length ?? 0) > 0 ||
    suites.some(sel => sel.startsWith('swift:'))

  const MAX_SWIFT_FILTER_IDENTIFIERS = 200
  const swiftFilterBatches = []
  if (isSubset || filter || scenario) {
    const swiftIdentifiers = suiteCases.map(c => c.swiftIdentifier).filter(Boolean)
    if (swiftIdentifiers.length > 0) {
      for (let offset = 0; offset < swiftIdentifiers.length; offset += MAX_SWIFT_FILTER_IDENTIFIERS) {
        const chunk = swiftIdentifiers.slice(offset, offset + MAX_SWIFT_FILTER_IDENTIFIERS)
        swiftFilterBatches.push(`^(${chunk.map(escapeRegex).join('|')})$`)
      }
    } else {
      swiftFilterBatches.push(`^${escapeRegex(suite.target)}\\.`)
    }
  } else if (hasExplicitSwiftScope) {
    swiftFilterBatches.push(`^${escapeRegex(suite.target)}\\.`)
  } else {
    swiftFilterBatches.push(null)
  }

  let aggregateExitCode = 0
  let aggregateSignal = null
  let aggregateSpawnError = null
  const stdoutParts = []
  const stderrParts = []
  const events = []

  for (let batchIdx = 0; batchIdx < swiftFilterBatches.length; batchIdx += 1) {
    const batchFilter = swiftFilterBatches[batchIdx]
    const swiftArgs = batchFilter ? [...baseSwiftArgs, '--filter', batchFilter] : [...baseSwiftArgs]
    const eventsPath = swiftFilterBatches.length === 1
      ? join(eventsDir, `swift-${suiteIndex}.ndjson`)
      : join(eventsDir, `swift-${suiteIndex}-batch-${batchIdx}.ndjson`)
    const childEnv = {
      ...process.env,
      AGENTDECK_XCTEST_EVENTS_PATH: eventsPath,
      AGENTDECK_DISALLOW_REAL_MODELS: '1',
    }
    if (generateVisualCandidates) {
      childEnv.AGENTDECK_SNAPSHOT_RECORD_CANDIDATES = '1'
      if (visualCandidatesDir) {
        childEnv.AGENTDECK_VISUAL_CANDIDATES_DIR = resolve(cwd, visualCandidatesDir)
      }
    } else {
      delete childEnv.AGENTDECK_SNAPSHOT_RECORD_CANDIDATES
    }
    if (nodeV8CoverageDir) {
      childEnv.NODE_V8_COVERAGE = nodeV8CoverageDir
    } else {
      delete childEnv.NODE_V8_COVERAGE
    }
    const batchRun = await spawnCapture(swiftBin, swiftArgs, { cwd, env: childEnv, quiet })
    const batchEvents = await readNdjsonEvents(eventsPath)
    events.push(...batchEvents)
    if (batchRun.stdout) stdoutParts.push(batchRun.stdout)
    if (batchRun.stderr) stderrParts.push(batchRun.stderr)
    if (batchRun.spawnError) {
      aggregateSpawnError = batchRun.spawnError
      aggregateExitCode = batchRun.exitCode
      aggregateSignal = batchRun.signal
      break
    }
    if (batchRun.signal && !aggregateSignal) {
      aggregateSignal = batchRun.signal
    }
    if (batchRun.exitCode !== 0 && aggregateExitCode === 0) {
      aggregateExitCode = batchRun.exitCode
    }
  }

  const run = {
    exitCode: aggregateExitCode,
    signal: aggregateSignal,
    spawnError: aggregateSpawnError,
    stdout: stdoutParts.join(''),
    stderr: stderrParts.join(''),
  }

  const suiteExec = {
    id: suite.id,
    runner: 'swift',
    exitCode: run.exitCode,
    signal: run.signal,
    spawnError: run.spawnError,
    environmentError: run.spawnError
      ? `Swift test runner unavailable (${run.spawnError.code ?? 'spawn_error'}): ${run.spawnError.message}`
      : null,
    stdout: run.stdout,
    stderr: run.stderr,
    events,
    retriesByCaseId: {},
  }

  if (maxUiRetries > 0 && !run.spawnError) {
    const probeReport = reconcileRun({
      manifest: { ...manifest, suites: [suite], cases: suiteCases },
      suiteExecutions: [suiteExec],
    })
    const retryableCases = probeReport.cases.filter(
      c => c.status === 'failed' && isRetryableUITimeout(c.attempts?.[0]),
    )

    for (let i = 0; i < retryableCases.length; i += 1) {
      const targetCase = suiteCases.find(sc => sc.id === retryableCases[i].id)
      if (!targetCase?.swiftIdentifier) continue
      const retryAttempts = []
      for (let retryNum = 1; retryNum <= maxUiRetries; retryNum += 1) {
        const retryEventsPath = join(eventsDir, `swift-${suiteIndex}-retry-${i}-${retryNum}.ndjson`)
        const retryEnv = {
          ...process.env,
          AGENTDECK_XCTEST_EVENTS_PATH: retryEventsPath,
          AGENTDECK_DISALLOW_REAL_MODELS: '1',
        }
        const retrySwiftArgs = ['test', '--skip-build']
        if (enableCodeCoverage) {
          retrySwiftArgs.push('--enable-code-coverage')
        }
        retrySwiftArgs.push('--filter', `^${escapeRegex(targetCase.swiftIdentifier)}$`)
        const retryRun = await spawnCapture(
          swiftBin,
          retrySwiftArgs,
          { cwd, env: retryEnv, quiet },
        )
        const retryEvents = await readNdjsonEvents(retryEventsPath)
        const retryProbe = reconcileRun({
          manifest: { ...manifest, suites: [suite], cases: [targetCase] },
          suiteExecutions: [{
            id: suite.id,
            runner: 'swift',
            exitCode: retryRun.exitCode,
            signal: retryRun.signal,
            spawnError: retryRun.spawnError,
            stdout: retryRun.stdout,
            stderr: retryRun.stderr,
            events: retryEvents,
          }],
        })
        const retryCase = retryProbe.cases[0]
        const firstAttempt = retryCase?.attempts?.[0]
        retryAttempts.push({
          attempt: retryNum + 1,
          status: retryCase?.status ?? 'failed',
          failureKind: firstAttempt?.failureKind ?? null,
          durationMs: retryCase?.durationMs ?? 0,
          startedAt: firstAttempt?.startedAt ?? null,
          finishedAt: firstAttempt?.finishedAt ?? null,
          expected: retryCase?.expected ?? null,
          actual: retryCase?.actual ?? null,
          step: firstAttempt?.step ?? `retry-${retryNum + 1}`,
          sanitizedLog: retryCase?.sanitizedLog ?? '',
        })
        if (retryCase?.status === 'passed') {
          break
        }
      }
      suiteExec.retriesByCaseId[targetCase.id] = retryAttempts
    }
  }

  return suiteExec
}

async function runNodeSuite({
  suite,
  manifest,
  cwd,
  filter,
  scenario,
  nodeBin,
  quiet,
  maxUiRetries,
  eventsDir,
  suiteIndex,
  nodeV8CoverageDir = null,
}) {
  const suiteCases = manifest.cases.filter(c => c.suite === suite.id)
  const isSubset = suiteCases.length > 0 && suiteCases.length < suite.discoveredCount
  const files = [...new Set(suiteCases.map(c => c.file))]
  const eventsPath = join(eventsDir, `node-${suiteIndex}.ndjson`)

  const nodeArgs = [
    '--import',
    nodeExecHookPath,
    '--test',
    '--test-reporter=spec',
    '--test-reporter-destination=stdout',
    `--test-reporter=${nodeEventReporterPath}`,
    '--test-reporter-destination=stdout',
  ]
  if (isSubset || filter || scenario) {
    const exactNames = [...new Set(suiteCases.map(c => escapeRegex(c.name)))]
    nodeArgs.push(`--test-name-pattern=^(${exactNames.join('|')})$`)
  }
  nodeArgs.push(...files)

  const childEnv = {
    ...process.env,
    AGENTDECK_NODE_EVENTS_PATH: eventsPath,
    AGENTDECK_DISALLOW_REAL_MODELS: '1',
  }
  delete childEnv.NODE_TEST_CONTEXT
  if (nodeV8CoverageDir) {
    childEnv.NODE_V8_COVERAGE = nodeV8CoverageDir
  } else {
    delete childEnv.NODE_V8_COVERAGE
  }

  const run = await spawnCapture(nodeBin, nodeArgs, { cwd, env: childEnv, quiet })
  const events = await readNdjsonEvents(eventsPath)

  const suiteExec = {
    id: suite.id,
    runner: 'node',
    exitCode: run.exitCode,
    signal: run.signal,
    spawnError: run.spawnError,
    environmentError: run.spawnError
      ? `Node test runner unavailable (${run.spawnError.code ?? 'spawn_error'}): ${run.spawnError.message}`
      : null,
    stdout: run.stdout,
    stderr: run.stderr,
    events,
    retriesByCaseId: {},
  }

  if (maxUiRetries > 0 && !run.spawnError) {
    const probeReport = reconcileRun({
      manifest: { ...manifest, suites: [suite], cases: suiteCases },
      suiteExecutions: [suiteExec],
    })
    const retryableCases = probeReport.cases.filter(
      c => c.status === 'failed' && isRetryableUITimeout(c.attempts?.[0]),
    )

    for (let i = 0; i < retryableCases.length; i += 1) {
      const targetCase = suiteCases.find(sc => sc.id === retryableCases[i].id)
      if (!targetCase?.file) continue
      const retryAttempts = []
      for (let retryNum = 1; retryNum <= maxUiRetries; retryNum += 1) {
        const retryEventsPath = join(eventsDir, `node-${suiteIndex}-retry-${i}-${retryNum}.ndjson`)
        const retryEnv = {
          ...process.env,
          AGENTDECK_NODE_EVENTS_PATH: retryEventsPath,
          AGENTDECK_DISALLOW_REAL_MODELS: '1',
        }
        delete retryEnv.NODE_TEST_CONTEXT
        if (nodeV8CoverageDir) {
          retryEnv.NODE_V8_COVERAGE = nodeV8CoverageDir
        } else {
          delete retryEnv.NODE_V8_COVERAGE
        }
        const retryArgs = [
          '--import',
          nodeExecHookPath,
          '--test',
          '--test-reporter=spec',
          '--test-reporter-destination=stdout',
          `--test-reporter=${nodeEventReporterPath}`,
          '--test-reporter-destination=stdout',
          `--test-name-pattern=^${escapeRegex(targetCase.name)}$`,
          targetCase.file,
        ]
        const retryRun = await spawnCapture(nodeBin, retryArgs, { cwd, env: retryEnv, quiet })
        const retryEvents = await readNdjsonEvents(retryEventsPath)
        const retryProbe = reconcileRun({
          manifest: { ...manifest, suites: [suite], cases: [targetCase] },
          suiteExecutions: [{
            id: suite.id,
            runner: 'node',
            exitCode: retryRun.exitCode,
            signal: retryRun.signal,
            spawnError: retryRun.spawnError,
            stdout: retryRun.stdout,
            stderr: retryRun.stderr,
            events: retryEvents,
          }],
        })
        const retryCase = retryProbe.cases[0]
        const firstAttempt = retryCase?.attempts?.[0]
        retryAttempts.push({
          attempt: retryNum + 1,
          status: retryCase?.status ?? 'failed',
          failureKind: firstAttempt?.failureKind ?? null,
          durationMs: retryCase?.durationMs ?? 0,
          startedAt: firstAttempt?.startedAt ?? null,
          finishedAt: firstAttempt?.finishedAt ?? null,
          expected: retryCase?.expected ?? null,
          actual: retryCase?.actual ?? null,
          step: firstAttempt?.step ?? `retry-${retryNum + 1}`,
          sanitizedLog: retryCase?.sanitizedLog ?? '',
        })
        if (retryCase?.status === 'passed') {
          break
        }
      }
      suiteExec.retriesByCaseId[targetCase.id] = retryAttempts
    }
  }

  return suiteExec
}

function isSwiftCoverageRequested(coverage) {
  if (coverage === true) return true
  if (!coverage || coverage === 'none' || coverage === false) return false
  if (typeof coverage === 'string') {
    const normalized = coverage.trim().toLowerCase()
    return normalized === 'all' || normalized === 'swift'
  }
  if (Array.isArray(coverage)) {
    return coverage.some(v => v === 'all' || v === 'swift')
  }
  return Boolean(coverage.swift)
}

function isNodeCoverageRequested(coverage) {
  if (coverage === true) return true
  if (!coverage || coverage === 'none' || coverage === false) return false
  if (typeof coverage === 'string') {
    const normalized = coverage.trim().toLowerCase()
    return normalized === 'all' || normalized === 'node'
  }
  if (Array.isArray(coverage)) {
    return coverage.some(v => v === 'all' || v === 'node')
  }
  return Boolean(coverage.node)
}

function buildNodeCoverageReproduceCommand({ suites, filter, coverageBase }) {
  const parts = ['./test.sh']
  for (const s of suites) {
    if (s !== 'all') parts.push('--suite', s)
  }
  if (filter) {
    parts.push('--filter', `'${String(filter).replace(/'/g, `'\\''`)}'`)
  }
  parts.push('--coverage', 'node')
  if (coverageBase) {
    parts.push('--coverage-base', coverageBase)
  }
  return parts.join(' ')
}

export async function runUnifiedTests({
  cwd = process.cwd(),
  suites = [],
  layers = [],
  allLayers = false,
  scenario = null,
  filter = null,
  affected = false,
  affectedBase = null,
  affectedMapPath = null,
  affectedImpactMap = null,
  affectedPlan = null,
  onAffectedPlan = null,
  skipBuild = false,
  commit,
  nodeSuites = DEFAULT_NODE_SUITES,
  l4Config = null,
  swiftBin = 'swift',
  nodeBin = process.execPath,
  xcodebuildBin = 'xcodebuild',
  manifestOut = DEFAULT_MANIFEST_OUT,
  runOut = DEFAULT_RUN_OUT,
  htmlOut = DEFAULT_HTML_OUT,
  xcresultDir = DEFAULT_L4_XCRESULT_DIR,
  l4ArtifactsDir = DEFAULT_L4_ARTIFACTS_DIR,
  derivedDataDir = DEFAULT_L4_DERIVED_DATA_DIR,
  l4Env = {},
  coverage = 'none',
  coverageBase = null,
  nodeCoverageOut = null,
  expectedNodeBusinessModules = null,
  swiftCoverageScope = null,
  swiftCoverageOut = null,
  reproduceCommand = null,
  maxUiRetries = 1,
  quiet = false,
  generateVisualCandidates = false,
  visualCandidatesDir = null,
  includeScenarioCoverage = true,
  supportManifestPath = DEFAULT_SUPPORTED_HARNESSES_PATH,
} = {}) {
  const swiftCoverageEnabled = isSwiftCoverageRequested(coverage)
  const collectNodeCoverage = isNodeCoverageRequested(coverage)
  const resolvedAffectedPlan = affectedPlan ?? (
    affected
      ? await selectAffectedTests({
          cwd,
          baseRef: affectedBase,
          mapPath: affectedMapPath,
          impactMap: affectedImpactMap,
        })
      : null
  )
  const manifest = await buildManifest({
    cwd,
    suites,
    layers,
    allLayers: resolvedAffectedPlan ? false : allLayers,
    scenario,
    filter,
    affectedPlan: resolvedAffectedPlan,
    skipBuild,
    enableCodeCoverage: swiftCoverageEnabled,
    commit,
    nodeSuites,
    l4Config,
    swiftBin,
    nodeBin,
  })
  const effectiveAffectedPlan = resolvedAffectedPlan
    ? {
        ...resolvedAffectedPlan,
        scope: manifest.selection?.scope ?? resolvedAffectedPlan.scope,
        fallback: manifest.selection?.fallback ?? resolvedAffectedPlan.fallback,
        fallbackReason: manifest.selection?.fallbackReason ?? resolvedAffectedPlan.fallbackReason,
        isPartial: manifest.selection?.isPartial ?? resolvedAffectedPlan.isPartial,
        fullPassProof: false,
        layers: manifest.selection?.layers ?? resolvedAffectedPlan.layers,
        suites: manifest.selection?.suites ?? resolvedAffectedPlan.suites,
        rationale: manifest.selection?.rationale ?? resolvedAffectedPlan.rationale,
        recommendedL4: manifest.selection?.recommendedL4 ?? resolvedAffectedPlan.recommendedL4,
      }
    : null
  if (effectiveAffectedPlan && typeof onAffectedPlan === 'function') {
    onAffectedPlan(effectiveAffectedPlan)
  }
  const normalizedSuites = manifest.selection?.suites ?? (suites.length > 0 ? suites : ['all'])

  const manifestAbs = manifestOut ? resolve(cwd, manifestOut) : null
  const runAbs = runOut ? resolve(cwd, runOut) : null
  const htmlAbs = htmlOut ? resolve(cwd, htmlOut) : null
  const swiftCovAbs = swiftCoverageOut ? resolve(cwd, swiftCoverageOut) : null
  const nodeCovAbs = collectNodeCoverage
    ? resolve(cwd, nodeCoverageOut ?? DEFAULT_NODE_COVERAGE_OUT)
    : null

  // Always write pre-run manifest BEFORE running any test suite
  if (manifestAbs) {
    await writeJsonFile(manifestAbs, manifest)
  }

  const artifacts = {
    manifestPath: portablePath(cwd, manifestAbs),
    jsonReportPath: portablePath(cwd, runAbs),
    htmlReportPath: portablePath(cwd, htmlAbs),
    ...(swiftCovAbs ? { swiftCoveragePath: portablePath(cwd, swiftCovAbs) } : {}),
    ...(nodeCovAbs ? { nodeCoveragePath: portablePath(cwd, nodeCovAbs) } : {}),
  }

  const runnableSwiftSuites = manifest.suites.filter(s => s.runner === 'swift' && s.status === 'ok' && s.selectedCount > 0)
  const runnableNodeSuites = manifest.suites.filter(s => s.runner === 'node' && s.status === 'ok' && s.selectedCount > 0)
  const runnableL4Suites = manifest.suites.filter(s => s.runner === 'xcuitest' && s.status === 'ok' && s.selectedCount > 0)

  const suiteExecutions = []
  const swiftCodecovExports = []
  const swiftCodecovPaths = []
  const eventsDir = await mkdtemp(join(tmpdir(), 'agentdeck-test-events-'))
  // Always create a brand-new per-run temp directory for V8 coverage (never reuse stale data!)
  const nodeV8CoverageDir = collectNodeCoverage
    ? await mkdtemp(join(tmpdir(), 'agentdeck-node-v8-cov-'))
    : null

  let rawNodeCoverage = null

  try {
    // Independent suite continuation: ALWAYS run all runnable Swift, Node, and L4 suites even if one fails!
    for (let i = 0; i < runnableSwiftSuites.length; i += 1) {
      const execResult = await runSwiftSuite({
        suite: runnableSwiftSuites[i],
        manifest,
        cwd,
        filter,
        scenario,
        layers,
        suites: normalizedSuites,
        swiftBin,
        quiet,
        maxUiRetries,
        eventsDir,
        suiteIndex: i,
        enableCodeCoverage: swiftCoverageEnabled,
        nodeV8CoverageDir,
        generateVisualCandidates,
        visualCandidatesDir,
      })
      suiteExecutions.push(execResult)

      if (swiftCoverageEnabled && !execResult.spawnError) {
        const { path: codecovPath } = resolveSwiftCodecovPath({ cwd, swiftBin })
        if (codecovPath) {
          swiftCodecovPaths.push(codecovPath)
          try {
            const rawCodecov = await readFile(codecovPath, 'utf8')
            swiftCodecovExports.push(JSON.parse(rawCodecov))
          } catch {
            // Unreadable codecov JSON leaves affected modules explicitly marked uncollected
          }
        }
      }
    }

    for (let i = 0; i < runnableNodeSuites.length; i += 1) {
      const execResult = await runNodeSuite({
        suite: runnableNodeSuites[i],
        manifest,
        cwd,
        filter,
        scenario,
        nodeBin,
        quiet,
        maxUiRetries,
        eventsDir,
        suiteIndex: i,
        nodeV8CoverageDir,
      })
      suiteExecutions.push(execResult)
    }

    for (let i = 0; i < runnableL4Suites.length; i += 1) {
      const execResult = await runL4Suite({
        suite: runnableL4Suites[i],
        manifest,
        cwd,
        filter,
        scenario,
        xcodebuildBin,
        quiet,
        maxUiRetries,
        xcresultDir,
        l4ArtifactsDir,
        derivedDataDir,
        eventsDir,
        suiteIndex: i,
        envOverrides: l4Env,
      })
      suiteExecutions.push(execResult)
    }

    if (collectNodeCoverage) {
      rawNodeCoverage = await analyzeNodeCoverage({
        cwd,
        v8CoverageDir: nodeV8CoverageDir,
        baseRef: coverageBase,
        commit: manifest.commit,
        reproduceCommand: buildNodeCoverageReproduceCommand({
          suites: normalizedSuites,
          filter,
          coverageBase,
        }),
        expectedBusinessModules: expectedNodeBusinessModules,
      })
    }
  } finally {
    await rm(eventsDir, { recursive: true, force: true })
    if (nodeV8CoverageDir) {
      await rm(nodeV8CoverageDir, { recursive: true, force: true })
    }
  }

  const rawReport = reconcileRun({
    manifest,
    suiteExecutions,
    artifacts,
  })

  if (swiftCoverageEnabled) {
    const swiftCoverage = await collectSwiftCoverage({
      cwd,
      swiftBin,
      codecovExports: swiftCodecovExports,
      codecovPaths: [...new Set(swiftCodecovPaths)],
      baseRef: coverageBase,
      scopeConfigPath: swiftCoverageScope,
      command: reproduceCommand ?? `./test.sh --coverage ${coverage}${coverageBase ? ` --coverage-base ${coverageBase}` : ''}`,
      commit: manifest.commit,
    })
    rawReport.coverage = {
      ...(rawReport.coverage ?? {}),
      swift: swiftCoverage,
    }
  }

  if (rawNodeCoverage) {
    rawReport.coverage = {
      ...(rawReport.coverage ?? {}),
      node: rawNodeCoverage,
    }
  }

  if (includeScenarioCoverage) {
    const absSupportManifest = resolve(cwd, supportManifestPath)
    let hasSupportManifest = false
    try {
      await access(absSupportManifest)
      hasSupportManifest = true
    } catch {
      hasSupportManifest = false
    }
    if (hasSupportManifest) {
      rawReport.scenarioCoverage = await checkScenarioCoverage({
        cwd,
        supportManifestPath,
        manifest,
        runReport: rawReport,
        nodeSuites,
        swiftBuild: false,
        skipSwiftBuild: true,
        allowStaticSwiftFallback: true,
        swiftBin,
        nodeBin,
      })
    }
  }

  const report = sanitizeReport(rawReport, { cwd })
  if (report.coverage?.node) {
    report.coverage.node.redacted = true
  }
  const html = renderHtmlReport(report)

  if (runAbs) {
    await writeJsonFile(runAbs, report)
  }
  if (swiftCovAbs && report.coverage?.swift) {
    await writeJsonFile(swiftCovAbs, report.coverage.swift)
  }
  if (htmlAbs) {
    await writeTextFile(htmlAbs, html)
  }
  if (nodeCovAbs && report.coverage?.node) {
    await writeJsonFile(nodeCovAbs, report.coverage.node)
  }

  return {
    manifest,
    report,
    html,
    exitCode: report.exitCode,
    ...(effectiveAffectedPlan ? { affectedPlan: effectiveAffectedPlan } : {}),
  }
}
