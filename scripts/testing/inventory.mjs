import { spawnSync } from 'node:child_process'
import { readFile, readdir } from 'node:fs/promises'
import { join, posix, relative, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { DEFAULT_L4_SUITE_ID, discoverL4Suite } from './l4-discovery.mjs'
import { findScenarioById } from './scenario-registry.mjs'

const workerPath = fileURLToPath(new URL('./node-discovery-worker.mjs', import.meta.url))
export const DEFAULT_MIGRATION_LEDGER_PATH = 'docs/testing/migration-ledger.json'

export const VALID_LAYERS = ['L1', 'L2', 'L3', 'L4', 'legacy', 'node']

export function normalizeLayer(raw) {
  if (typeof raw !== 'string') return null
  const trimmed = raw.trim()
  const lower = trimmed.toLowerCase()
  if (lower === 'l1' || lower === 'unit') return 'L1'
  if (lower === 'l2' || lower === 'integration') return 'L2'
  if (lower === 'l3' || lower === 'component') return 'L3'
  if (lower === 'l4' || lower === 'ui' || lower === 'xcuitest') return 'L4'
  if (lower === 'legacy') return 'legacy'
  if (lower === 'node') return 'node'
  return null
}

export function classifyLayer(entry) {
  if (entry?.layer && VALID_LAYERS.includes(entry.layer)) return entry.layer
  const suite = entry?.suite ?? entry?.id ?? ''
  const target = entry?.target ?? ''
  if (suite === 'swift:AgentDeckUnitTests' || target === 'AgentDeckUnitTests') return 'L1'
  if (suite === 'swift:AgentDeckIntegrationTests' || target === 'AgentDeckIntegrationTests') return 'L2'
  if (suite === 'swift:AgentDeckComponentTests' || target === 'AgentDeckComponentTests') return 'L3'
  if (
    suite === 'swift:AgentDeckUITests' ||
    target === 'AgentDeckUITests' ||
    suite.startsWith('xcuitest:')
  ) {
    return 'L4'
  }
  if (entry?.runner === 'node' || suite.startsWith('node:')) return 'node'
  if (entry?.runner === 'swift' || suite.startsWith('swift:')) return 'legacy'
  return 'unknown'
}

export function compareStrings(a, b) {
  return a < b ? -1 : a > b ? 1 : 0
}

function toPosixRelative(cwd, filePath) {
  const rel = filePath.startsWith('/') ? relative(cwd, filePath) : filePath
  return rel.split(sep).join(posix.sep).replace(/^\.\//, '')
}

function defaultExec(command, args, options = {}) {
  const result = spawnSync(command, args, {
    cwd: options.cwd,
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
    env: options.env ?? process.env,
  })
  return {
    status: result.status,
    signal: result.signal,
    stdout: result.stdout ?? '',
    stderr: result.stderr ?? '',
    error: result.error ?? null,
  }
}

async function listNodeTestFiles(cwd, target) {
  const dir = join(cwd, target)
  let entries
  try {
    entries = await readdir(dir, { withFileTypes: true })
  } catch (error) {
    if (error?.code === 'ENOENT') {
      return { files: [], missingDir: true }
    }
    throw error
  }
  const files = entries
    .filter(entry => entry.isFile() && entry.name.endsWith('.test.mjs'))
    .map(entry => toPosixRelative(cwd, join(target, entry.name)))
    .sort(compareStrings)
  return { files, missingDir: false }
}

export async function discoverNodeSuite({
  id,
  cwd,
  target,
  files,
  nodeBin = process.execPath,
  exec = defaultExec,
}) {
  let resolvedFiles
  if (Array.isArray(files)) {
    resolvedFiles = files.map(f => toPosixRelative(cwd, f)).sort(compareStrings)
  } else {
    try {
      const listed = await listNodeTestFiles(cwd, target)
      resolvedFiles = listed.files
    } catch (error) {
      return {
        suite: {
          id,
          runner: 'node',
          target,
          status: 'discovery_failure',
          reason: `Failed to scan Node test directory ${target}: ${error.message}`,
          discoveredCount: 0,
          selectedCount: 0,
        },
        cases: [],
      }
    }
  }

  if (resolvedFiles.length === 0) {
    return {
      suite: {
        id,
        runner: 'node',
        target,
        status: 'empty_suite',
        reason: `No Node test files matched suite ${id} under ${target}`,
        discoveredCount: 0,
        selectedCount: 0,
      },
      cases: [],
    }
  }

  const childEnv = { ...process.env }
  delete childEnv.NODE_TEST_CONTEXT
  const run = exec(nodeBin, [workerPath, ...resolvedFiles], { cwd, env: childEnv })
  if (run.error) {
    return {
      suite: {
        id,
        runner: 'node',
        target,
        status: 'discovery_failure',
        reason: `Failed to launch Node discovery worker: ${run.error.message}`,
        discoveredCount: 0,
        selectedCount: 0,
      },
      cases: [],
    }
  }

  let parsed = null
  const trimmedStdout = (run.stdout || '').trim()
  if (trimmedStdout) {
    const lines = trimmedStdout.split(/\r?\n/)
    for (let i = lines.length - 1; i >= 0; i -= 1) {
      try {
        parsed = JSON.parse(lines[i])
        break
      } catch {
        // Keep scanning backwards for JSON line in case imported module wrote debug output
      }
    }
  }

  if (run.status !== 0 || !parsed || parsed.ok !== true) {
    const detail = parsed?.error
      ? `${parsed.file ? `${parsed.file}: ` : ''}${parsed.error.name}: ${parsed.error.message}`
      : (run.stderr || run.stdout || `exit code ${run.status ?? 'null'}`).trim()
    return {
      suite: {
        id,
        runner: 'node',
        target,
        status: 'discovery_failure',
        reason: `Node test discovery failed for ${id}: ${detail}`,
        discoveredCount: 0,
        selectedCount: 0,
      },
      cases: [],
    }
  }

  const occurrenceCounts = new Map()
  const cases = parsed.cases.map(item => {
    const relFile = toPosixRelative(cwd, item.file)
    const fullTitle = item.suitePath.length > 0
      ? `${item.suitePath.join(' > ')} > ${item.name}`
      : item.name
    const baseKey = `${id}:${relFile}::${fullTitle}`
    const seen = (occurrenceCounts.get(baseKey) ?? 0) + 1
    occurrenceCounts.set(baseKey, seen)
    const caseId = seen === 1 ? baseKey : `${baseKey}#${seen}`
    return {
      id: caseId,
      suite: id,
      runner: 'node',
      layer: 'node',
      file: relFile,
      container: relFile,
      suitePath: [...item.suitePath],
      name: item.name,
      declaredSkip: Boolean(item.declaredSkip),
      declaredTodo: Boolean(item.declaredTodo),
    }
  })

  cases.sort((a, b) => compareStrings(a.id, b.id))

  if (cases.length === 0) {
    return {
      suite: {
        id,
        runner: 'node',
        target,
        status: 'empty_suite',
        reason: `Node suite ${id} discovered 0 test cases across ${resolvedFiles.length} file(s)`,
        discoveredCount: 0,
        selectedCount: 0,
      },
      cases: [],
    }
  }

  return {
    suite: {
      id,
      runner: 'node',
      target,
      layer: 'node',
      status: 'ok',
      reason: null,
      discoveredCount: cases.length,
      selectedCount: cases.length,
    },
    cases,
  }
}

function parseSwiftTestIdentifier(line) {
  const dotIndex = line.indexOf('.')
  const slashIndex = line.indexOf('/', dotIndex + 1)
  if (dotIndex <= 0 || slashIndex <= dotIndex + 1 || slashIndex >= line.length - 1) {
    return null
  }
  const target = line.slice(0, dotIndex)
  const container = line.slice(dotIndex + 1, slashIndex)
  const name = line.slice(slashIndex + 1)
  return {
    target,
    container,
    name,
    swiftIdentifier: line,
  }
}

export function discoverSwiftSuites({
  cwd,
  skipBuild = false,
  enableCodeCoverage = false,
  swiftBin = 'swift',
  exec = defaultExec,
}) {
  if (!skipBuild) {
    const buildArgs = ['build', '--build-tests']
    if (enableCodeCoverage) {
      buildArgs.push('--enable-code-coverage')
    }
    const buildRun = exec(swiftBin, buildArgs, { cwd })
    if (buildRun.error || buildRun.status !== 0) {
      const detail = buildRun.error
        ? buildRun.error.message
        : (buildRun.stderr || buildRun.stdout || `exit code ${buildRun.status ?? 'null'}`).trim()
      return {
        suites: [{
          id: 'swift',
          runner: 'swift',
          target: 'swift',
          status: 'discovery_failure',
          reason: `Swift test build failed: ${detail}`,
          discoveredCount: 0,
          selectedCount: 0,
        }],
        cases: [],
      }
    }
  }

  const listRun = exec(swiftBin, ['test', 'list', '--skip-build'], { cwd })
  if (listRun.error || listRun.status !== 0) {
    const detail = listRun.error
      ? listRun.error.message
      : (listRun.stderr || listRun.stdout || `exit code ${listRun.status ?? 'null'}`).trim()
    return {
      suites: [{
        id: 'swift',
        runner: 'swift',
        target: 'swift',
        status: 'discovery_failure',
        reason: `Swift test discovery failed: ${detail}`,
        discoveredCount: 0,
        selectedCount: 0,
      }],
      cases: [],
    }
  }

  const lines = (listRun.stdout || '')
    .split(/\r?\n/)
    .map(line => line.trim())
    .filter(Boolean)

  if (lines.length === 0) {
    return {
      suites: [{
        id: 'swift',
        runner: 'swift',
        target: 'swift',
        status: 'empty_suite',
        reason: 'SwiftPM discovered 0 test cases',
        discoveredCount: 0,
        selectedCount: 0,
      }],
      cases: [],
    }
  }

  const byTarget = new Map()
  const cases = []
  for (const line of lines) {
    const parsed = parseSwiftTestIdentifier(line)
    if (!parsed) {
      return {
        suites: [{
          id: 'swift',
          runner: 'swift',
          target: 'swift',
          status: 'discovery_failure',
          reason: `Unrecognized SwiftPM test identifier: ${line}`,
          discoveredCount: 0,
          selectedCount: 0,
        }],
        cases: [],
      }
    }
    const suiteId = `swift:${parsed.target}`
    const layer = classifyLayer({ id: suiteId, target: parsed.target, runner: 'swift' })
    if (!byTarget.has(parsed.target)) {
      byTarget.set(parsed.target, {
        id: suiteId,
        runner: 'swift',
        target: parsed.target,
        layer,
        status: 'ok',
        reason: null,
        discoveredCount: 0,
        selectedCount: 0,
      })
    }
    const suiteEntry = byTarget.get(parsed.target)
    suiteEntry.discoveredCount += 1
    suiteEntry.selectedCount += 1
    cases.push({
      id: `swift:${parsed.swiftIdentifier}`,
      suite: suiteId,
      runner: 'swift',
      target: parsed.target,
      layer,
      container: parsed.container,
      name: parsed.name,
      swiftIdentifier: parsed.swiftIdentifier,
    })
  }

  const suites = [...byTarget.values()].sort((a, b) => compareStrings(a.id, b.id))
  cases.sort((a, b) => compareStrings(a.id, b.id))

  return { suites, cases }
}

export const DEFAULT_NODE_SUITES = [
  { id: 'node:agent-monitor', target: 'Tests/AgentMonitorTests' },
  { id: 'node:test-infra', target: 'Tests/TestInfraTests' },
]

const LAYER_TO_SWIFT_TARGET = {
  L1: 'swift:AgentDeckUnitTests',
  L2: 'swift:AgentDeckIntegrationTests',
  L3: 'swift:AgentDeckComponentTests',
}

export const EXIT_CODES = {
  OK: 0,
  TEST_FAILURE: 1,
  DISCOVERY_FAILURE: 2,
  EMPTY_SUITE: 3,
  FILTERED_OUT: 4,
}

export function exitCodeForManifestStatus(status) {
  switch (status) {
    case 'ok':
      return EXIT_CODES.OK
    case 'discovery_failure':
      return EXIT_CODES.DISCOVERY_FAILURE
    case 'empty_suite':
      return EXIT_CODES.EMPTY_SUITE
    case 'filtered_out':
      return EXIT_CODES.FILTERED_OUT
    default:
      return EXIT_CODES.DISCOVERY_FAILURE
  }
}

export function resolveCommitSha(cwd, exec = defaultExec) {
  const res = exec('git', ['rev-parse', 'HEAD'], { cwd })
  if (res.error || res.status !== 0) {
    return 'unknown'
  }
  return (res.stdout || '').trim() || 'unknown'
}

function caseMatchesFilter(testCase, regex) {
  if (regex.test(testCase.id)) return true
  if (regex.test(testCase.name)) return true
  if (regex.test(testCase.container)) return true
  if (testCase.file && regex.test(testCase.file)) return true
  if (testCase.swiftIdentifier && regex.test(testCase.swiftIdentifier)) return true
  if (testCase.xcuitestIdentifier && regex.test(testCase.xcuitestIdentifier)) return true
  return false
}

function makeManifestError({ commit, selection, reason }) {
  return {
    schemaVersion: 1,
    commit,
    selection,
    status: 'discovery_failure',
    reason,
    summary: {
      suiteCount: 0,
      discoveredCases: 0,
      selectedCases: 0,
      emptySuites: 0,
      failedSuites: 1,
      filteredOutSuites: 0,
    },
    suites: [],
    cases: [],
  }
}

function normalizeScenarioToken(value) {
  return String(value ?? '').toLowerCase().replace(/[^a-z0-9]+/g, '')
}

async function resolveScenarioCaseIds(cwd, scenario, ledgerPath = DEFAULT_MIGRATION_LEDGER_PATH) {
  const absPath = join(cwd, ledgerPath)
  let ledger
  try {
    ledger = JSON.parse(await readFile(absPath, 'utf8'))
  } catch (error) {
    if (error?.code === 'ENOENT') return null
    throw error
  }
  const matchedIds = new Set()
  const batches = Array.isArray(ledger?.batches) ? ledger.batches : []
  for (const batch of batches) {
    const entries = Array.isArray(batch?.entries) ? batch.entries : []
    for (const entry of entries) {
      if (entry?.scenarioId !== scenario) continue
      const newCases = Array.isArray(entry.newCases) ? entry.newCases : []
      for (const nc of newCases) {
        if (typeof nc === 'string') matchedIds.add(nc)
        else if (nc?.id) matchedIds.add(nc.id)
      }
      if (Array.isArray(entry.additionalCaseIds)) {
        for (const id of entry.additionalCaseIds) {
          if (id) matchedIds.add(id)
        }
      }
    }
  }
  return matchedIds.size > 0 ? matchedIds : null
}

function caseMatchesScenarioFallback(testCase, scenario) {
  const targetToken = normalizeScenarioToken(scenario)
  if (!targetToken) return false
  return (
    normalizeScenarioToken(testCase.id).includes(targetToken) ||
    normalizeScenarioToken(testCase.container).includes(targetToken) ||
    normalizeScenarioToken(testCase.name).includes(targetToken)
  )
}

export async function buildManifest({
  cwd,
  suites: suiteSelectors = [],
  layers: layerSelectors = [],
  allLayers = false,
  scenario = null,
  filter = null,
  affectedPlan = null,
  skipBuild = false,
  enableCodeCoverage = false,
  commit,
  nodeSuites = DEFAULT_NODE_SUITES,
  l4Config = null,
  swiftBin = 'swift',
  nodeBin = process.execPath,
  exec = defaultExec,
}) {
  const explicitSuiteSelectors = Array.isArray(suiteSelectors) ? [...suiteSelectors] : []
  const resolvedCommit = commit ?? resolveCommitSha(cwd, exec)
  const normalizedLayers = []
  const effectiveLayerInputs = affectedPlan
    ? (affectedPlan.layers ?? []).filter(l => l !== 'L4')
    : (layerSelectors ?? [])
  for (const rawLayer of effectiveLayerInputs) {
    const canonical = normalizeLayer(rawLayer)
    if (!canonical) {
      return makeManifestError({
        commit: resolvedCommit,
        selection: {
          suites: explicitSuiteSelectors.length > 0 ? explicitSuiteSelectors : ['all'],
          filter: filter ?? null,
          layers: [...(layerSelectors ?? [])],
          ...(allLayers ? { allLayers: true } : {}),
          ...(scenario ? { scenario } : {}),
        },
        reason: `Unknown layer selector: ${rawLayer} (expected one of ${VALID_LAYERS.join(', ')})`,
      })
    }
    if (!normalizedLayers.includes(canonical)) {
      normalizedLayers.push(canonical)
    }
  }

  // Derive effective suite selectors:
  // - Affected mode: use affectedPlan suites (NEVER auto-includes L4!)
  // - Default (no suites, no layers, no allLayers): ['all'] (daily SwiftPM + Node; NEVER L4!)
  // - Explicit layers only (e.g. --layer L4 or --layer L1): map layers to their suites without adding unrelated suites.
  // - --all-layers: daily suites (or explicit suites) PLUS L4.
  let normalizedSelectors
  if (affectedPlan) {
    const rawAffectedSuites = affectedPlan.fallback
      ? (affectedPlan.suites?.length > 0 ? affectedPlan.suites : ['all'])
      : (affectedPlan.suites ?? [])
    normalizedSelectors = rawAffectedSuites.filter(s => s !== 'xcuitest' && !s.startsWith('xcuitest:'))
    if (normalizedSelectors.length === 0) {
      normalizedSelectors = ['all']
    }
  } else if (explicitSuiteSelectors.length > 0) {
    normalizedSelectors = [...explicitSuiteSelectors]
  } else if (normalizedLayers.length > 0 && !allLayers) {
    normalizedSelectors = []
  } else {
    normalizedSelectors = ['all']
  }

  if (!affectedPlan && explicitSuiteSelectors.length === 0 && normalizedLayers.length > 0 && !allLayers) {
    for (const layer of normalizedLayers) {
      if (layer === 'L4') {
        if (!normalizedSelectors.includes(DEFAULT_L4_SUITE_ID)) {
          normalizedSelectors.push(DEFAULT_L4_SUITE_ID)
        }
      } else if (layer === 'node') {
        if (!normalizedSelectors.includes('node')) {
          normalizedSelectors.push('node')
        }
      } else if (layer === 'legacy') {
        if (!normalizedSelectors.includes('swift:AgentDeckTests')) {
          normalizedSelectors.push('swift:AgentDeckTests')
        }
      } else if (LAYER_TO_SWIFT_TARGET[layer]) {
        const targetSuite = LAYER_TO_SWIFT_TARGET[layer]
        if (!normalizedSelectors.includes(targetSuite)) {
          normalizedSelectors.push(targetSuite)
        }
      }
    }
  } else if (!affectedPlan && normalizedLayers.includes('L4') && !normalizedSelectors.includes(DEFAULT_L4_SUITE_ID)) {
    normalizedSelectors.push(DEFAULT_L4_SUITE_ID)
  }

  if (!affectedPlan && allLayers && !normalizedSelectors.includes(DEFAULT_L4_SUITE_ID)) {
    normalizedSelectors.push(DEFAULT_L4_SUITE_ID)
  }

  const affectedSelectionFields = affectedPlan
    ? {
        mode: 'affected',
        scope: affectedPlan.fallback ? 'fallback_full_daily' : 'partial',
        isPartial: !affectedPlan.fallback,
        fullPassProof: false,
        fallback: Boolean(affectedPlan.fallback),
        fallbackReason: affectedPlan.fallbackReason ?? null,
        baseRef: affectedPlan.baseRef ?? null,
        mergeBase: affectedPlan.mergeBase ?? null,
        changedFiles: affectedPlan.changedFiles ?? [],
        matchedRules: affectedPlan.matchedRules ?? [],
        unmappedFiles: affectedPlan.unmappedFiles ?? [],
        filters: affectedPlan.filters ?? [],
        scenarios: affectedPlan.scenarios ?? [],
        rationale: affectedPlan.rationale ?? null,
        recommendedL4: affectedPlan.recommendedL4 ?? [],
      }
    : {}

  const selection = {
    suites: normalizedSelectors,
    filter: filter ?? null,
    ...(normalizedLayers.length > 0 ? { layers: normalizedLayers } : {}),
    ...(allLayers && !affectedPlan ? { allLayers: true } : {}),
    ...(scenario ? { scenario } : {}),
    ...affectedSelectionFields,
  }

  let filterRegex = null
  if (filter !== null && filter !== undefined && filter !== '') {
    try {
      filterRegex = new RegExp(filter)
    } catch (error) {
      return makeManifestError({
        commit: resolvedCommit,
        selection,
        reason: `Invalid filter regex ${JSON.stringify(filter)}: ${error.message}`,
      })
    }
  }

  const nodeSuiteMap = new Map(nodeSuites.map(s => [s.id, s]))
  const selectorSet = new Set(normalizedSelectors)
  const layerSet = normalizedLayers.length > 0 ? new Set(normalizedLayers) : null
  const includeAll = selectorSet.has('all')
  const wantAllSwift = includeAll || selectorSet.has('swift')
  const wantAllNode = includeAll || selectorSet.has('node')
  const wantL4 = !affectedPlan && (selectorSet.has('xcuitest') || selectorSet.has(DEFAULT_L4_SUITE_ID))
  const explicitSwiftSelectors = normalizedSelectors.filter(s => s.startsWith('swift:'))
  const explicitNodeSelectors = normalizedSelectors.filter(s => s.startsWith('node:'))

  const needSwiftByLayer = !layerSet || [...layerSet].some(l => l !== 'node' && l !== 'L4')
  const needNodeByLayer = !layerSet || layerSet.has('node')

  for (const selector of normalizedSelectors) {
    if (selector === 'all' || selector === 'swift' || selector === 'node' || selector === 'xcuitest' || selector === DEFAULT_L4_SUITE_ID) continue
    if (selector.startsWith('swift:')) continue
    if (selector.startsWith('node:')) {
      const isOptional = Boolean(affectedPlan?.suiteFilters?.[selector]?.optional)
      if (!nodeSuiteMap.has(selector) && !isOptional) {
        return makeManifestError({
          commit: resolvedCommit,
          selection,
          reason: `Unknown suite selector: ${selector}`,
        })
      }
      continue
    }
    return makeManifestError({
      commit: resolvedCommit,
      selection,
      reason: `Unknown suite selector: ${selector}`,
    })
  }

  const discoveredSuites = []
  const discoveredCases = []

  if ((wantAllSwift || explicitSwiftSelectors.length > 0) && needSwiftByLayer) {
    const swiftResult = discoverSwiftSuites({ cwd, skipBuild, enableCodeCoverage, swiftBin, exec })
    if (swiftResult.suites.some(s => s.status !== 'ok')) {
      discoveredSuites.push(...swiftResult.suites)
    } else if (wantAllSwift) {
      const matchedSuites = layerSet
        ? swiftResult.suites.filter(s => layerSet.has(classifyLayer(s)))
        : swiftResult.suites
      const matchedSuiteIds = new Set(matchedSuites.map(s => s.id))
      discoveredSuites.push(...matchedSuites)
      discoveredCases.push(...swiftResult.cases.filter(c => matchedSuiteIds.has(c.suite)))
    } else {
      const available = new Set(swiftResult.suites.map(s => s.id))
      const unknownSwift = explicitSwiftSelectors.filter(
        sel => !available.has(sel) && !affectedPlan?.suiteFilters?.[sel]?.optional,
      )
      if (unknownSwift.length > 0) {
        return makeManifestError({
          commit: resolvedCommit,
          selection,
          reason: `Unknown suite selector: ${unknownSwift.join(', ')}`,
        })
      }
      const wanted = new Set(explicitSwiftSelectors.filter(sel => available.has(sel)))
      const matchedSuites = swiftResult.suites.filter(
        s => wanted.has(s.id) && (!layerSet || layerSet.has(classifyLayer(s))),
      )
      const matchedSuiteIds = new Set(matchedSuites.map(s => s.id))
      discoveredSuites.push(...matchedSuites)
      discoveredCases.push(...swiftResult.cases.filter(c => matchedSuiteIds.has(c.suite)))
    }
  }

  const selectedNodeDefs = needNodeByLayer
    ? (wantAllNode
        ? [...nodeSuites].sort((a, b) => compareStrings(a.id, b.id))
        : [...new Set(explicitNodeSelectors)]
            .filter(id => nodeSuiteMap.has(id))
            .sort(compareStrings)
            .map(id => nodeSuiteMap.get(id)))
    : []

  for (const def of selectedNodeDefs) {
    const nodeResult = await discoverNodeSuite({
      id: def.id,
      cwd,
      target: def.target,
      files: def.files,
      nodeBin,
      exec,
    })
    discoveredSuites.push(nodeResult.suite)
    discoveredCases.push(...nodeResult.cases)
  }

  if (wantL4) {
    const l4Result = await discoverL4Suite({
      cwd,
      ...(l4Config ?? {}),
    })
    discoveredSuites.push(l4Result.suite)
    discoveredCases.push(...l4Result.cases)
  }

  const runnerRank = runner => (runner === 'swift' ? 0 : (runner === 'node' ? 1 : 2))
  discoveredSuites.sort((a, b) => {
    const rankDiff = runnerRank(a.runner) - runnerRank(b.runner)
    return rankDiff !== 0 ? rankDiff : compareStrings(a.id, b.id)
  })

  let scenarioCaseIds = null
  let scenarioSpec = null
  if (scenario) {
    try {
      scenarioSpec = await findScenarioById({ cwd, scenarioId: scenario })
    } catch (error) {
      return makeManifestError({
        commit: resolvedCommit,
        selection,
        reason: `Failed to load scenario ${JSON.stringify(scenario)}: ${error.message}`,
      })
    }
    try {
      scenarioCaseIds = await resolveScenarioCaseIds(cwd, scenario)
    } catch (error) {
      return makeManifestError({
        commit: resolvedCommit,
        selection,
        reason: `Failed to read migration ledger for scenario ${JSON.stringify(scenario)}: ${error.message}`,
      })
    }
  }

  let selectedCases = [...discoveredCases]

  // Apply per-suite affected filters when in non-fallback affected mode
  const hasAffectedSuiteFilters = Boolean(
    affectedPlan && !affectedPlan.fallback && affectedPlan.suiteFilters,
  )
  if (hasAffectedSuiteFilters) {
    const affectedScenarioCaseIds = new Set()
    for (const scId of affectedPlan.scenarios ?? []) {
      try {
        const ids = await resolveScenarioCaseIds(cwd, scId)
        if (ids) {
          for (const id of ids) affectedScenarioCaseIds.add(id)
        }
      } catch {
        // Ignore unreadable ledger for optional scenario augmentation
      }
    }

    const filteredByAffected = []
    const casesBySuite = new Map()
    for (const c of selectedCases) {
      const list = casesBySuite.get(c.suite) ?? []
      list.push(c)
      casesBySuite.set(c.suite, list)
    }

    for (const suite of discoveredSuites) {
      const suiteCases = casesBySuite.get(suite.id) ?? []
      const sf = affectedPlan.suiteFilters[suite.id]
      if (!sf || sf.fullSuite) {
        filteredByAffected.push(...suiteCases)
        continue
      }
      const regexes = []
      for (const pattern of sf.regexes ?? []) {
        try {
          regexes.push(new RegExp(pattern))
        } catch (error) {
          return makeManifestError({
            commit: resolvedCommit,
            selection,
            reason: `Invalid affected filter regex ${JSON.stringify(pattern)} for ${suite.id}: ${error.message}`,
          })
        }
      }
      const matched = suiteCases.filter(c => {
        if (affectedScenarioCaseIds.has(c.id)) return true
        if ((affectedPlan.scenarios ?? []).some(sc => caseMatchesScenarioFallback(c, sc))) return true
        return regexes.some(rx => caseMatchesFilter(c, rx))
      })
      if (matched.length > 0) {
        filteredByAffected.push(...matched)
      } else if (sf.fallbackToFullSuite) {
        filteredByAffected.push(...suiteCases)
      }
    }

    // Zero-match conservative safety net: never silently emit 0 cases in affected mode!
    if (filteredByAffected.length === 0 && discoveredCases.length > 0 && !filterRegex && !scenario) {
      const zeroMatchReason = 'Affected suite filters matched 0 discovered test cases; conservatively falling back to complete L1-L3 + Node suites.'
      const fallbackPlan = {
        ...affectedPlan,
        scope: 'fallback_full_daily',
        fallback: true,
        isPartial: false,
        fullPassProof: false,
        fallbackReason: affectedPlan.fallbackReason
          ? `${affectedPlan.fallbackReason} | ${zeroMatchReason}`
          : zeroMatchReason,
        layers: ['L1', 'L2', 'L3', 'legacy', 'node'],
        suites: ['all'],
        suiteFilters: null,
        filters: [],
        scenarios: [],
        rationale: {
          summary: 'Conservative fallback to full L1-L3 + Node suites (affected filters matched 0 cases).',
          reasons: [...(affectedPlan.rationale?.reasons ?? []), zeroMatchReason],
        },
      }
      return buildManifest({
        cwd,
        suites: suiteSelectors,
        layers: layerSelectors,
        allLayers: false,
        scenario,
        filter,
        affectedPlan: fallbackPlan,
        skipBuild,
        enableCodeCoverage,
        commit: resolvedCommit,
        nodeSuites,
        l4Config,
        swiftBin,
        nodeBin,
        exec,
      })
    }

    selectedCases = filteredByAffected
  }

  if (scenario) {
    const explicitLinked = new Set([
      ...(scenarioCaseIds ?? []),
      ...(Array.isArray(scenarioSpec?.linkedCases) ? scenarioSpec.linkedCases : []),
    ])
    if (scenarioSpec) {
      selectedCases = selectedCases.filter(
        c => explicitLinked.has(c.id) || caseMatchesScenarioFallback(c, scenario),
      )
    } else if (explicitLinked.size > 0) {
      selectedCases = selectedCases.filter(c => explicitLinked.has(c.id))
    } else {
      selectedCases = selectedCases.filter(c => caseMatchesScenarioFallback(c, scenario))
    }
  }
  if (filterRegex) {
    selectedCases = selectedCases.filter(c => caseMatchesFilter(c, filterRegex))
  }

  const suiteOrder = new Map(discoveredSuites.map((s, idx) => [s.id, idx]))
  selectedCases.sort((a, b) => {
    const suiteDiff = (suiteOrder.get(a.suite) ?? 0) - (suiteOrder.get(b.suite) ?? 0)
    return suiteDiff !== 0 ? suiteDiff : compareStrings(a.id, b.id)
  })

  const selectedBySuite = new Map()
  for (const c of selectedCases) {
    selectedBySuite.set(c.suite, (selectedBySuite.get(c.suite) ?? 0) + 1)
  }

  const hasNarrowingFilter = Boolean(filterRegex || scenario || hasAffectedSuiteFilters)
  const finalizedSuites = discoveredSuites.map(s => {
    if (s.status !== 'ok') {
      return { ...s, selectedCount: 0 }
    }
    const selCount = selectedBySuite.get(s.id) ?? 0
    if (hasNarrowingFilter && selCount === 0 && s.discoveredCount > 0) {
      const desc = scenario && filter
        ? `Scenario ${JSON.stringify(scenario)} + filter ${JSON.stringify(filter)}`
        : (scenario
            ? `Scenario ${JSON.stringify(scenario)}`
            : (filter ? `Filter ${JSON.stringify(filter)}` : 'Affected suite filter'))
      return {
        ...s,
        status: 'filtered_out',
        reason: `${desc} matched 0 of ${s.discoveredCount} case(s) in ${s.id}`,
        selectedCount: 0,
      }
    }
    return {
      ...s,
      selectedCount: selCount,
    }
  })

  const discoveredTotal = finalizedSuites.reduce((sum, s) => sum + s.discoveredCount, 0)
  const selectedTotal = selectedCases.length
  const failedSuites = finalizedSuites.filter(s => s.status === 'discovery_failure')
  const emptySuites = finalizedSuites.filter(s => s.status === 'empty_suite')
  const filteredOutSuites = finalizedSuites.filter(s => s.status === 'filtered_out')

  let status = 'ok'
  let reason = null
  if (failedSuites.length > 0) {
    status = 'discovery_failure'
    reason = failedSuites.map(s => s.reason).filter(Boolean).join('; ')
  } else if (emptySuites.length > 0) {
    status = 'empty_suite'
    reason = emptySuites.map(s => s.reason).filter(Boolean).join('; ')
  } else if (selectedTotal === 0 && discoveredTotal > 0 && hasNarrowingFilter) {
    status = 'filtered_out'
    const desc = scenario && filter
      ? `Scenario ${JSON.stringify(scenario)} + filter ${JSON.stringify(filter)}`
      : (scenario ? `Scenario ${JSON.stringify(scenario)}` : `Filter ${JSON.stringify(filter)}`)
    reason = `${desc} matched 0 of ${discoveredTotal} discovered case(s)`
  } else if (selectedTotal === 0) {
    status = 'empty_suite'
    reason = 'Manifest contains 0 selected test cases'
  }

  const scenarioMetadata = scenarioSpec
    ? {
        scenarioId: scenarioSpec.scenarioId,
        title: scenarioSpec.title,
        harness: scenarioSpec.harness,
        entryMethod: scenarioSpec.entryMethod,
        countsTowardNativeCoverage: Boolean(scenarioSpec.countsTowardNativeCoverage),
        monitorProtocolVersion: scenarioSpec.monitorProtocolVersion,
        vendorMonitorCommit: scenarioSpec.vendorMonitorCommit,
        checkLocations: [...scenarioSpec.checkLocations],
      }
    : null

  return {
    schemaVersion: 1,
    commit: resolvedCommit,
    selection,
    ...(scenarioMetadata ? { scenarioMetadata } : {}),
    status,
    reason,
    summary: {
      suiteCount: finalizedSuites.length,
      discoveredCases: discoveredTotal,
      selectedCases: selectedTotal,
      emptySuites: emptySuites.length,
      failedSuites: failedSuites.length,
      filteredOutSuites: filteredOutSuites.length,
    },
    suites: finalizedSuites,
    cases: selectedCases,
  }
}

function summarizeCaseRef(c) {
  return {
    id: c.id,
    suite: c.suite,
    runner: c.runner,
    container: c.container,
    name: c.name,
  }
}

function tokenizeCaseName(name) {
  const withoutTestPrefix = name.startsWith('test') && name.length > 4 && /[A-Z_]/.test(name[4])
    ? name.slice(4)
    : name
  return withoutTestPrefix
    .replace(/([a-z0-9])([A-Z])/g, '$1 $2')
    .replace(/([A-Z]+)([A-Z][a-z])/g, '$1 $2')
    .toLowerCase()
    .split(/[^a-z0-9]+/)
    .filter(Boolean)
}

function tokenDiceSimilarity(nameA, nameB) {
  const tokensA = tokenizeCaseName(nameA)
  const tokensB = tokenizeCaseName(nameB)
  if (tokensA.length === 0 || tokensB.length === 0) return 0
  const countsA = new Map()
  for (const tok of tokensA) countsA.set(tok, (countsA.get(tok) ?? 0) + 1)
  let shared = 0
  for (const tok of tokensB) {
    const remaining = countsA.get(tok) ?? 0
    if (remaining > 0) {
      shared += 1
      countsA.set(tok, remaining - 1)
    }
  }
  return (2 * shared) / (tokensA.length + tokensB.length)
}

export function diffManifests(baseManifest, headManifest, { renameMap = {} } = {}) {
  const baseCases = baseManifest?.cases ?? []
  const headCases = headManifest?.cases ?? []
  const baseById = new Map(baseCases.map(c => [c.id, c]))
  const headById = new Map(headCases.map(c => [c.id, c]))

  let unchanged = 0
  const removedMap = new Map()
  const addedMap = new Map()

  for (const c of baseCases) {
    if (headById.has(c.id)) unchanged += 1
    else removedMap.set(c.id, c)
  }
  for (const c of headCases) {
    if (!baseById.has(c.id)) addedMap.set(c.id, c)
  }

  const renamed = []

  // Pass 1: Explicit rename map
  for (const [oldId, newId] of Object.entries(renameMap)) {
    if (removedMap.has(oldId) && addedMap.has(newId)) {
      renamed.push({
        from: summarizeCaseRef(removedMap.get(oldId)),
        to: summarizeCaseRef(addedMap.get(newId)),
        reason: 'explicit',
      })
      removedMap.delete(oldId)
      addedMap.delete(newId)
    }
  }

  // Pass 2: Exact symbol moves (same runner + container + name, e.g. Swift target split in P2)
  const addedBySymbol = new Map()
  for (const c of addedMap.values()) {
    const key = `${c.runner}\0${c.container}\0${c.name}`
    const list = addedBySymbol.get(key) ?? []
    list.push(c)
    addedBySymbol.set(key, list)
  }
  const removedBySymbol = new Map()
  for (const c of removedMap.values()) {
    const key = `${c.runner}\0${c.container}\0${c.name}`
    const list = removedBySymbol.get(key) ?? []
    list.push(c)
    removedBySymbol.set(key, list)
  }
  for (const [key, remList] of removedBySymbol.entries()) {
    const addList = addedBySymbol.get(key)
    if (remList.length === 1 && addList && addList.length === 1) {
      const from = remList[0]
      const to = addList[0]
      renamed.push({
        from: summarizeCaseRef(from),
        to: summarizeCaseRef(to),
        reason: 'moved',
      })
      removedMap.delete(from.id)
      addedMap.delete(to.id)
    }
  }

  // Pass 3: Same-container similar-name rename (strict mutual best match >= 0.60)
  const groupKey = c => `${c.runner}\0${c.suite}\0${c.container}`
  const removedByGroup = new Map()
  const addedByGroup = new Map()
  for (const c of removedMap.values()) {
    const key = groupKey(c)
    const list = removedByGroup.get(key) ?? []
    list.push(c)
    removedByGroup.set(key, list)
  }
  for (const c of addedMap.values()) {
    const key = groupKey(c)
    const list = addedByGroup.get(key) ?? []
    list.push(c)
    addedByGroup.set(key, list)
  }

  for (const [key, remList] of removedByGroup.entries()) {
    const addList = addedByGroup.get(key)
    if (!addList || addList.length === 0) continue

    const bestForRem = new Map()
    for (const rem of remList) {
      let best = null
      let bestScore = 0
      let tie = false
      for (const add of addList) {
        const score = tokenDiceSimilarity(rem.name, add.name)
        if (score > bestScore) {
          bestScore = score
          best = add
          tie = false
        } else if (score === bestScore && score > 0) {
          tie = true
        }
      }
      if (best && !tie && bestScore >= 0.6) {
        bestForRem.set(rem.id, { target: best, score: bestScore })
      }
    }

    const bestForAdd = new Map()
    for (const add of addList) {
      let best = null
      let bestScore = 0
      let tie = false
      for (const rem of remList) {
        const score = tokenDiceSimilarity(rem.name, add.name)
        if (score > bestScore) {
          bestScore = score
          best = rem
          tie = false
        } else if (score === bestScore && score > 0) {
          tie = true
        }
      }
      if (best && !tie && bestScore >= 0.6) {
        bestForAdd.set(add.id, { target: best, score: bestScore })
      }
    }

    for (const [remId, match] of bestForRem.entries()) {
      const reverse = bestForAdd.get(match.target.id)
      if (reverse && reverse.target.id === remId) {
        renamed.push({
          from: summarizeCaseRef(removedMap.get(remId)),
          to: summarizeCaseRef(match.target),
          reason: 'similar-name',
        })
        removedMap.delete(remId)
        addedMap.delete(match.target.id)
      }
    }
  }

  const added = [...addedMap.values()].map(summarizeCaseRef).sort((a, b) => compareStrings(a.id, b.id))
  const removed = [...removedMap.values()].map(summarizeCaseRef).sort((a, b) => compareStrings(a.id, b.id))
  renamed.sort((a, b) => compareStrings(a.from.id, b.from.id) || compareStrings(a.to.id, b.to.id))

  const baseSuiteCounts = new Map()
  for (const c of baseCases) baseSuiteCounts.set(c.suite, (baseSuiteCounts.get(c.suite) ?? 0) + 1)
  const headSuiteCounts = new Map()
  for (const c of headCases) headSuiteCounts.set(c.suite, (headSuiteCounts.get(c.suite) ?? 0) + 1)

  const allSuiteIds = [...new Set([
    ...(baseManifest?.suites ?? []).map(s => s.id),
    ...(headManifest?.suites ?? []).map(s => s.id),
    ...baseSuiteCounts.keys(),
    ...headSuiteCounts.keys(),
  ])].sort(compareStrings)

  const suiteDeltas = allSuiteIds.map(suite => {
    const baseCount = baseSuiteCounts.get(suite) ?? 0
    const headCount = headSuiteCounts.get(suite) ?? 0
    return { suite, baseCount, headCount, delta: headCount - baseCount }
  })

  const baseCommit = baseManifest?.commit ?? 'unknown'
  const headCommit = headManifest?.commit ?? 'unknown'
  const hasChanges = added.length > 0 || removed.length > 0 || renamed.length > 0

  return {
    schemaVersion: 1,
    base: {
      commit: baseCommit,
      selection: baseManifest?.selection ?? null,
      totalCases: baseCases.length,
    },
    head: {
      commit: headCommit,
      selection: headManifest?.selection ?? null,
      totalCases: headCases.length,
    },
    sameCommit: baseCommit === headCommit,
    hasChanges,
    summary: {
      unchanged,
      added: added.length,
      removed: removed.length,
      renamed: renamed.length,
    },
    suiteDeltas,
    added,
    removed,
    renamed,
  }
}

export function recordCrossCommitChange(changelog, diff, { note = null } = {}) {
  const existingEntries = Array.isArray(changelog?.entries) ? [...changelog.entries] : []
  const entry = {
    baseCommit: diff.base.commit,
    headCommit: diff.head.commit,
    note,
    summary: { ...diff.summary },
    suiteDeltas: diff.suiteDeltas.map(d => ({ ...d })),
    addedIds: diff.added.map(c => c.id),
    removedIds: diff.removed.map(c => c.id),
    renamed: diff.renamed.map(r => ({
      from: r.from.id,
      to: r.to.id,
      reason: r.reason,
    })),
  }
  const existingIdx = existingEntries.findIndex(
    e => e.baseCommit === entry.baseCommit && e.headCommit === entry.headCommit,
  )
  if (existingIdx !== -1) {
    existingEntries[existingIdx] = entry
  } else {
    existingEntries.push(entry)
  }
  return {
    schemaVersion: 1,
    entries: existingEntries,
  }
}
