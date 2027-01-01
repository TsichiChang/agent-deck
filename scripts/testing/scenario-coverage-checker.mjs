import { access, readFile, readdir } from 'node:fs/promises'
import { basename, join, resolve } from 'node:path'
import {
  DEFAULT_NODE_SUITES,
  discoverNodeSuite,
  discoverSwiftSuites,
} from './inventory.mjs'
import {
  DEFAULT_SCENARIOS_DIR,
  NATIVE_ADAPTER_ENTRY_METHODS,
  validateScenario,
} from './scenario-registry.mjs'

export const DEFAULT_SUPPORTED_HARNESSES_PATH = 'docs/testing/supported-harnesses.json'
export const DEFAULT_DECLARATIONS_DIR = 'Tests/Scenarios/declarations'
export const DEFAULT_VENDOR_HARNESSES_PATH = 'Vendor/agent-monitor/src/harnesses.json'

const SWIFT_TEST_TARGETS = [
  'AgentDeckUnitTests',
  'AgentDeckIntegrationTests',
  'AgentDeckComponentTests',
]

const NON_PASSING_STATUSES = new Set([
  'failed',
  'skipped',
  'not_started',
  'interrupted',
  'environment_error',
  'flaky',
])

function isNonEmptyString(value) {
  return typeof value === 'string' && value.trim().length > 0
}

function uniqueStrings(values) {
  const seen = new Set()
  const out = []
  for (const v of values ?? []) {
    if (!isNonEmptyString(v)) continue
    const trimmed = v.trim()
    if (!seen.has(trimmed)) {
      seen.add(trimmed)
      out.push(trimmed)
    }
  }
  return out
}

function normalizeToken(value) {
  return String(value ?? '').toLowerCase().replace(/[^a-z0-9]+/g, '')
}

export function canonicalizeStateName(rawState) {
  const s = String(rawState ?? '').trim().toLowerCase()
  if (s === 'observation_lost') return 'stale'
  return s
}

function normalizeExplicitCaseId(rawId, hintKind = null) {
  if (!isNonEmptyString(rawId)) return null
  const trimmed = rawId.trim()
  if (trimmed.startsWith('node:') || trimmed.startsWith('swift:') || trimmed.startsWith('xcuitest:')) {
    return trimmed
  }
  if (hintKind === 'node') {
    return `node:agent-monitor:${trimmed}`
  }
  if (hintKind === 'swift') {
    return `swift:${trimmed}`
  }
  if (trimmed.includes('::') && trimmed.endsWith('.test.mjs') === false) {
    return `node:agent-monitor:${trimmed}`
  }
  if (/^AgentDeck\w+Tests\.[^/]+\/\w+$/.test(trimmed)) {
    return `swift:${trimmed}`
  }
  return trimmed
}

function pct(numerator, denominator) {
  if (!denominator || denominator <= 0) return 100
  return Number(((numerator / denominator) * 100).toFixed(2))
}

async function pathExists(absPath) {
  try {
    await access(absPath)
    return true
  } catch {
    return false
  }
}

async function readJsonSafe(absPath) {
  const raw = await readFile(absPath, 'utf8')
  return JSON.parse(raw)
}

async function walkSwiftFiles(dir) {
  let entries
  try {
    entries = await readdir(dir, { withFileTypes: true })
  } catch (error) {
    if (error?.code === 'ENOENT') return []
    throw error
  }
  const files = []
  for (const entry of entries) {
    const fullPath = join(dir, entry.name)
    if (entry.isDirectory()) {
      files.push(...(await walkSwiftFiles(fullPath)))
    } else if (entry.isFile() && entry.name.endsWith('.swift')) {
      files.push(fullPath)
    }
  }
  return files.sort()
}

export async function discoverSwiftCasesFromSource(cwd, targets = SWIFT_TEST_TARGETS) {
  const cases = []
  for (const target of targets) {
    const targetDir = join(cwd, 'Tests', target)
    const files = await walkSwiftFiles(targetDir)
    for (const filePath of files) {
      const src = await readFile(filePath, 'utf8')
      let currentClass = null
      let braceDepth = 0
      let classStartDepth = null

      for (const line of src.split(/\r?\n/)) {
        const stripped = line.replace(/\/\/.*$/, '')
        const classMatch = stripped.match(
          /^\s*(?:@MainActor\s+)?(?:public\s+|internal\s+|private\s+|fileprivate\s+)?(?:final\s+)?class\s+(\w+)\s*:/,
        )
        if (classMatch && braceDepth === 0) {
          currentClass = classMatch[1]
          classStartDepth = 0
        }
        const funcMatch = stripped.match(
          /^\s*(?:@MainActor\s+)?(?:override\s+)?func\s+(test\w+)\s*\(\s*\)/,
        )
        if (funcMatch && currentClass && braceDepth === (classStartDepth ?? 0) + 1) {
          const methodName = funcMatch[1]
          const swiftIdentifier = `${target}.${currentClass}/${methodName}`
          cases.push({
            id: `swift:${swiftIdentifier}`,
            suite: `swift:${target}`,
            runner: 'swift',
            target,
            container: currentClass,
            name: methodName,
            swiftIdentifier,
          })
        }

        const openCount = (stripped.match(/\{/g) ?? []).length
        const closeCount = (stripped.match(/\}/g) ?? []).length
        braceDepth = Math.max(0, braceDepth + openCount - closeCount)
        if (braceDepth === 0 && classStartDepth !== null) {
          currentClass = null
          classStartDepth = null
        }
      }
    }
  }
  return cases
}

export async function discoverExecutableCases({
  cwd = process.cwd(),
  manifest = null,
  executableCases = null,
  nodeSuites = DEFAULT_NODE_SUITES,
  swiftBuild = false,
  skipSwiftBuild = true,
  allowStaticSwiftFallback = true,
  swiftBin = 'swift',
  nodeBin = process.execPath,
  exec,
} = {}) {
  const caseById = new Map()
  let nodeSource = 'none'
  let swiftSource = 'none'

  if (Array.isArray(executableCases)) {
    for (const item of executableCases) {
      if (typeof item === 'string') {
        caseById.set(item, {
          id: item,
          runner: item.startsWith('swift:') ? 'swift' : 'node',
          name: item,
          container: '',
        })
      } else if (item && isNonEmptyString(item.id)) {
        caseById.set(item.id, item)
      }
    }
    return {
      cases: [...caseById.values()],
      caseById,
      source: { node: 'injected', swift: 'injected', totalCases: caseById.size },
    }
  }

  // Seed from provided manifest first; only treat manifest as complete for a runner if it was unfiltered full discovery
  const isPartialManifest = Boolean(
    manifest?.selection?.filter ||
    manifest?.selection?.scenario ||
    manifest?.selection?.mode === 'affected' ||
    manifest?.selection?.isPartial,
  )
  const manifestSuiteIds = new Set((manifest?.suites ?? []).map(s => s?.id).filter(Boolean))
  let hasCompleteManifestNode = false
  let hasCompleteManifestSwift = false
  if (manifest && Array.isArray(manifest.cases)) {
    let anyNode = false
    let anySwift = false
    for (const c of manifest.cases) {
      if (!c || !isNonEmptyString(c.id)) continue
      caseById.set(c.id, c)
      if (c.runner === 'node') anyNode = true
      if (c.runner === 'swift') anySwift = true
    }
    if (
      !isPartialManifest &&
      anyNode &&
      nodeSuites.every(ns => manifestSuiteIds.has(ns.id))
    ) {
      hasCompleteManifestNode = true
      nodeSource = 'manifest'
    }
    if (
      !isPartialManifest &&
      anySwift &&
      SWIFT_TEST_TARGETS.every(t => manifestSuiteIds.has(`swift:${t}`))
    ) {
      hasCompleteManifestSwift = true
      swiftSource = 'manifest'
    }
  }

  // Always ensure Node cases are discovered if manifest didn't cover all node suites completely
  if (!hasCompleteManifestNode) {
    let discoveredAny = false
    for (const suite of nodeSuites) {
      const targetAbs = join(cwd, suite.target)
      if (!(await pathExists(targetAbs))) continue
      const res = await discoverNodeSuite({
        id: suite.id,
        cwd,
        target: suite.target,
        nodeBin,
        ...(exec ? { exec } : {}),
      })
      if (res.suite.status === 'ok') {
        discoveredAny = true
        for (const c of res.cases) {
          caseById.set(c.id, c)
        }
      }
    }
    if (discoveredAny) nodeSource = 'discovered'
  }

  // Discover Swift cases if not already populated completely from an unfiltered full manifest
  if (!hasCompleteManifestSwift) {
    const buildExists = await pathExists(join(cwd, '.build'))
    let swiftDiscovered = false
    if (swiftBuild || (skipSwiftBuild && buildExists)) {
      const res = discoverSwiftSuites({
        cwd,
        skipBuild: !swiftBuild,
        swiftBin,
        ...(exec ? { exec } : {}),
      })
      if (res.cases.length > 0 && res.suites.every(s => s.status === 'ok')) {
        swiftDiscovered = true
        swiftSource = 'swift_test_list'
        for (const c of res.cases) {
          caseById.set(c.id, c)
        }
      }
    }
    if (!swiftDiscovered && allowStaticSwiftFallback) {
      const staticCases = await discoverSwiftCasesFromSource(cwd)
      if (staticCases.length > 0) {
        swiftSource = 'static_swift_source'
        for (const c of staticCases) {
          if (!caseById.has(c.id)) {
            caseById.set(c.id, c)
          }
        }
      }
    }
  }

  return {
    cases: [...caseById.values()],
    caseById,
    source: {
      node: nodeSource,
      swift: swiftSource,
      totalCases: caseById.size,
    },
  }
}

async function loadScenariosWithErrors(cwd, scenariosDir) {
  const absDir = join(cwd, scenariosDir)
  const scenariosById = new Map()
  const scenarioLoadErrors = new Map()

  let entries
  try {
    entries = await readdir(absDir, { withFileTypes: true })
  } catch (error) {
    if (error?.code === 'ENOENT') {
      return { scenariosById, scenarioLoadErrors }
    }
    throw error
  }

  const files = entries
    .filter(e => e.isFile() && e.name.endsWith('.json') && e.name !== 'schema.json')
    .map(e => e.name)
    .sort()

  for (const name of files) {
    const filePath = join(absDir, name)
    const expectedId = basename(name, '.json')
    try {
      const parsed = await readJsonSafe(filePath)
      const errors = validateScenario(parsed)
      if (parsed?.scenarioId !== expectedId) {
        errors.unshift(
          `Scenario file ${name} has scenarioId=${JSON.stringify(parsed?.scenarioId)}, expected ${JSON.stringify(expectedId)}`,
        )
      }
      const stepIds = new Set(
        Array.isArray(parsed?.steps)
          ? parsed.steps.map(st => st?.stepId).filter(isNonEmptyString)
          : [],
      )
      scenariosById.set(expectedId, {
        ...parsed,
        _filePath: filePath,
        _stepIds: stepIds,
        _validationErrors: errors,
      })
      if (errors.length > 0) {
        scenarioLoadErrors.set(expectedId, errors)
      }
    } catch (error) {
      scenarioLoadErrors.set(expectedId, [`Failed to parse ${name}: ${error.message}`])
    }
  }

  return { scenariosById, scenarioLoadErrors }
}

function normalizeObservableStates(rawEntry, defaultScenarioIds) {
  const rawStates = rawEntry.observableStates
  const normalized = []

  if (Array.isArray(rawStates)) {
    for (const item of rawStates) {
      if (!item || !isNonEmptyString(item.state)) continue
      const rawState = item.state.trim()
      const scenarioIds = uniqueStrings([
        ...(Array.isArray(item.scenarioIds) ? item.scenarioIds : []),
        ...(isNonEmptyString(item.scenarioId) ? [item.scenarioId] : []),
      ])
      const stepIds = uniqueStrings([
        ...(Array.isArray(item.stepIds) ? item.stepIds : []),
        ...(Array.isArray(item.steps) ? item.steps : []),
        ...(Array.isArray(item.scenarioSteps) ? item.scenarioSteps : []),
        ...(Array.isArray(item.verifiedSteps) ? item.verifiedSteps : []),
        ...(isNonEmptyString(item.stepId) ? [item.stepId] : []),
      ])
      const explicitCaseIds = uniqueStrings([
        ...(Array.isArray(item.testCases) ? item.testCases.map(id => normalizeExplicitCaseId(id)) : []),
        ...(Array.isArray(item.linkedCases) ? item.linkedCases.map(id => normalizeExplicitCaseId(id)) : []),
        ...(Array.isArray(item.executableCases) ? item.executableCases.map(id => normalizeExplicitCaseId(id)) : []),
      ])
      normalized.push({
        state: canonicalizeStateName(rawState),
        rawState,
        scenarioIds: scenarioIds.length > 0 ? scenarioIds : [...defaultScenarioIds],
        stepIds,
        explicitCaseIds,
      })
    }
    return normalized
  }

  if (rawStates && typeof rawStates === 'object') {
    for (const [rawStateKey, value] of Object.entries(rawStates)) {
      if (value === null || value === undefined) continue
      if (value && typeof value === 'object' && !Array.isArray(value)) {
        if (value.observable === false || value.applicable === false || value.supported === false) {
          continue
        }
      }
      const rawState = rawStateKey.trim()
      let scenarioIds = []
      let stepIds = []
      let explicitCaseIds = []

      if (Array.isArray(value)) {
        // e.g. openclaw.json: { idle: ["initialized", "user_interrupted"] }
        scenarioIds = [...defaultScenarioIds]
      } else if (typeof value === 'object') {
        if (Array.isArray(value.scenarios)) {
          for (const sub of value.scenarios) {
            if (typeof sub === 'string') {
              scenarioIds.push(sub)
            } else if (sub && typeof sub === 'object') {
              if (isNonEmptyString(sub.scenarioId)) scenarioIds.push(sub.scenarioId)
              if (Array.isArray(sub.stepIds)) stepIds.push(...sub.stepIds)
              if (Array.isArray(sub.steps)) stepIds.push(...sub.steps)
            }
          }
        }
        if (Array.isArray(value.scenarioIds)) scenarioIds.push(...value.scenarioIds)
        if (isNonEmptyString(value.scenarioId)) scenarioIds.push(value.scenarioId)
        if (Array.isArray(value.stepIds)) stepIds.push(...value.stepIds)
        if (Array.isArray(value.steps)) stepIds.push(...value.steps)
        if (Array.isArray(value.scenarioSteps)) stepIds.push(...value.scenarioSteps)
        if (Array.isArray(value.verifiedSteps)) stepIds.push(...value.verifiedSteps)
        if (isNonEmptyString(value.stepId)) stepIds.push(value.stepId)
        if (Array.isArray(value.testCases)) explicitCaseIds.push(...value.testCases.map(id => normalizeExplicitCaseId(id)))
        if (Array.isArray(value.linkedCases)) explicitCaseIds.push(...value.linkedCases.map(id => normalizeExplicitCaseId(id)))
        if (Array.isArray(value.executableCases)) explicitCaseIds.push(...value.executableCases.map(id => normalizeExplicitCaseId(id)))
      }

      const uniqueScenarios = uniqueStrings(scenarioIds)
      normalized.push({
        state: canonicalizeStateName(rawState),
        rawState,
        scenarioIds: uniqueScenarios.length > 0 ? uniqueScenarios : [...defaultScenarioIds],
        stepIds: uniqueStrings(stepIds),
        explicitCaseIds: uniqueStrings(explicitCaseIds),
      })
    }
  }

  return normalized
}

function normalizeBoundaries(rawBoundaries, defaultScenarioIds) {
  let list = []
  if (Array.isArray(rawBoundaries)) {
    list = rawBoundaries
  } else if (rawBoundaries && typeof rawBoundaries === 'object') {
    list = Object.entries(rawBoundaries).map(([key, value]) => ({
      id: key,
      ...(value && typeof value === 'object' ? value : {}),
    }))
  }

  const normalized = []
  for (const item of list) {
    if (!item || typeof item !== 'object') continue
    const boundaryId = item.id ?? item.boundaryId
    if (!isNonEmptyString(boundaryId)) continue

    const scenarioIds = uniqueStrings([
      ...(Array.isArray(item.scenarioIds) ? item.scenarioIds : []),
      ...(isNonEmptyString(item.scenarioId) ? [item.scenarioId] : []),
    ])
    const stepIds = uniqueStrings([
      ...(Array.isArray(item.stepIds) ? item.stepIds : []),
      ...(Array.isArray(item.steps) ? item.steps : []),
      ...(Array.isArray(item.scenarioSteps) ? item.scenarioSteps : []),
      ...(Array.isArray(item.verifiedSteps) ? item.verifiedSteps : []),
      ...(isNonEmptyString(item.stepId) ? [item.stepId] : []),
    ])
    const explicitCaseIds = uniqueStrings([
      ...(Array.isArray(item.testCases) ? item.testCases.map(id => normalizeExplicitCaseId(id)) : []),
      ...(Array.isArray(item.linkedCases) ? item.linkedCases.map(id => normalizeExplicitCaseId(id)) : []),
      ...(Array.isArray(item.executableCases) ? item.executableCases.map(id => normalizeExplicitCaseId(id)) : []),
      ...(Array.isArray(item.nodeCases) ? item.nodeCases.map(id => normalizeExplicitCaseId(id, 'node')) : []),
      ...(Array.isArray(item.swiftCases) ? item.swiftCases.map(id => normalizeExplicitCaseId(id, 'swift')) : []),
    ])

    normalized.push({
      id: boundaryId.trim(),
      description: item.description ?? item.title ?? item.summary ?? '',
      scenarioIds: scenarioIds.length > 0 ? scenarioIds : [...defaultScenarioIds],
      stepIds,
      explicitCaseIds,
    })
  }
  return normalized
}

function normalizeUnobservableSignals(rawSignals, defaultScenarioIds) {
  let list = []
  if (Array.isArray(rawSignals)) {
    list = rawSignals
  } else if (rawSignals && typeof rawSignals === 'object') {
    list = Object.entries(rawSignals).map(([key, value]) => ({
      id: key,
      ...(value && typeof value === 'object' ? value : {}),
    }))
  }

  const normalized = []
  for (const item of list) {
    if (!item || typeof item !== 'object') continue
    const signalId = item.id ?? item.signal
    if (!isNonEmptyString(signalId)) continue

    const blindSpot = item.blindSpot ?? item.blindSpotKey ?? item.blindSpotCode ?? (
      typeof item.declaredBlindSpot === 'string' ? item.declaredBlindSpot : null
    )
    const explicitScenarios = uniqueStrings([
      ...(Array.isArray(item.scenarioIds) ? item.scenarioIds : []),
      ...(Array.isArray(item.boundaryScenarioIds) ? item.boundaryScenarioIds : []),
      ...(isNonEmptyString(item.scenarioId) ? [item.scenarioId] : []),
      ...(isNonEmptyString(item.noGuessingScenarioId) ? [item.noGuessingScenarioId] : []),
      ...(isNonEmptyString(item.antiGuessScenarioId) ? [item.antiGuessScenarioId] : []),
    ])
    const stepIds = uniqueStrings([
      ...(Array.isArray(item.stepIds) ? item.stepIds : []),
      ...(Array.isArray(item.steps) ? item.steps : []),
      ...(Array.isArray(item.scenarioSteps) ? item.scenarioSteps : []),
      ...(Array.isArray(item.verifiedSteps) ? item.verifiedSteps : []),
      ...(Array.isArray(item.boundarySteps) ? item.boundarySteps : []),
      ...(isNonEmptyString(item.stepId) ? [item.stepId] : []),
      ...(isNonEmptyString(item.antiGuessStepId) ? [item.antiGuessStepId] : []),
      ...(isNonEmptyString(item.boundaryTest) ? [item.boundaryTest] : []),
    ])
    const explicitCaseIds = uniqueStrings([
      ...(Array.isArray(item.testCases) ? item.testCases.map(id => normalizeExplicitCaseId(id)) : []),
      ...(Array.isArray(item.linkedCases) ? item.linkedCases.map(id => normalizeExplicitCaseId(id)) : []),
      ...(Array.isArray(item.executableCases) ? item.executableCases.map(id => normalizeExplicitCaseId(id)) : []),
    ])

    const hasExplicitNoGuessingBinding =
      explicitScenarios.length > 0 || stepIds.length > 0 || explicitCaseIds.length > 0

    normalized.push({
      id: signalId.trim(),
      blindSpot: isNonEmptyString(blindSpot) ? blindSpot.trim() : null,
      matchKeys: uniqueStrings([signalId, blindSpot]),
      reason: item.reason ?? item.description ?? item.guardrail ?? '',
      scenarioIds: explicitScenarios.length > 0 ? explicitScenarios : [...defaultScenarioIds],
      hasExplicitNoGuessingBinding,
      stepIds,
      explicitCaseIds,
    })
  }
  return normalized
}

function normalizeEntryDeclaration(rawEntry, topLevelDoc, fileName) {
  const harness = rawEntry.harness ?? topLevelDoc.harness ?? null
  const entryId = rawEntry.entryPointId ?? rawEntry.entryId ?? rawEntry.id ?? rawEntry.entryMethod ?? null
  const entryMethod = rawEntry.entryMethod ?? null

  const defaultScenarioIds = uniqueStrings([
    ...(Array.isArray(rawEntry.scenarioIds) ? rawEntry.scenarioIds : []),
    ...(Array.isArray(rawEntry.scenarios) ? rawEntry.scenarios : []),
    ...(isNonEmptyString(rawEntry.scenarioId) ? [rawEntry.scenarioId] : []),
    ...(isNonEmptyString(rawEntry.independentScenarioId) ? [rawEntry.independentScenarioId] : []),
  ])

  const entryExplicitCases = uniqueStrings([
    ...(Array.isArray(rawEntry.executableCases)
      ? rawEntry.executableCases.map(id => normalizeExplicitCaseId(id))
      : []),
    ...(Array.isArray(rawEntry.testCases)
      ? rawEntry.testCases.map(id => normalizeExplicitCaseId(id))
      : []),
    ...(Array.isArray(rawEntry.linkedCases)
      ? rawEntry.linkedCases.map(id => normalizeExplicitCaseId(id))
      : []),
    ...(isNonEmptyString(rawEntry.entryMissingControl?.controlCaseId)
      ? [normalizeExplicitCaseId(rawEntry.entryMissingControl.controlCaseId)]
      : []),
  ])

  const observableStates = normalizeObservableStates(rawEntry, defaultScenarioIds)
  const keyBoundaries = normalizeBoundaries(
    rawEntry.keyBoundaries ?? rawEntry.keyBoundaryScenarios ?? rawEntry.boundaryScenarios,
    defaultScenarioIds,
  )
  const unobservableSignals = normalizeUnobservableSignals(
    rawEntry.unobservableSignals ?? rawEntry.nonObservableSignals,
    defaultScenarioIds,
  )

  return {
    fileName,
    harness: isNonEmptyString(harness) ? harness.trim() : null,
    entryId: isNonEmptyString(entryId) ? entryId.trim() : null,
    displayName: rawEntry.displayName ?? rawEntry.title ?? entryId ?? '',
    entryMethod: isNonEmptyString(entryMethod) ? entryMethod.trim() : null,
    countsTowardNativeCoverage: rawEntry.countsTowardNativeCoverage,
    scenarioIds: defaultScenarioIds,
    independentScenarioId: isNonEmptyString(rawEntry.independentScenarioId)
      ? rawEntry.independentScenarioId.trim()
      : null,
    explicitCaseIds: entryExplicitCases,
    observableStates,
    keyBoundaries,
    unobservableSignals,
  }
}

async function loadDeclarations(cwd, declarationsDir) {
  const absDir = join(cwd, declarationsDir)
  const entriesByKey = new Map()
  const duplicateEntries = []
  const crossHarnessById = new Map()
  const filesLoaded = new Set()
  const parseErrors = []

  let dirEntries
  try {
    dirEntries = await readdir(absDir, { withFileTypes: true })
  } catch (error) {
    if (error?.code === 'ENOENT') {
      return { entriesByKey, duplicateEntries, crossHarnessById, filesLoaded, parseErrors }
    }
    throw error
  }

  const files = dirEntries
    .filter(e => e.isFile() && e.name.endsWith('.json'))
    .map(e => e.name)
    .sort()

  for (const fileName of files) {
    const filePath = join(absDir, fileName)
    let doc
    try {
      doc = await readJsonSafe(filePath)
    } catch (error) {
      parseErrors.push({ fileName, message: error.message })
      continue
    }
    filesLoaded.add(fileName)

    const rawEntries = doc.entryPoints ?? doc.entries
    if (Array.isArray(rawEntries)) {
      for (const rawEntry of rawEntries) {
        if (!rawEntry || typeof rawEntry !== 'object') continue
        const norm = normalizeEntryDeclaration(rawEntry, doc, fileName)
        if (!norm.harness || !norm.entryId) continue
        const key = `${norm.harness}/${norm.entryId}`
        if (entriesByKey.has(key)) {
          duplicateEntries.push({ key, fileName, firstFile: entriesByKey.get(key).fileName })
        } else {
          entriesByKey.set(key, norm)
        }
      }
    } else if (isNonEmptyString(doc.declarationId)) {
      const defaultScenarios = uniqueStrings([
        ...(Array.isArray(doc.scenarioIds) ? doc.scenarioIds : []),
        ...(Array.isArray(doc.scenarios) ? doc.scenarios : []),
      ])
      const boundaries = normalizeBoundaries(
        doc.boundaries ?? doc.coveredBoundaries ?? doc.keyBoundaries,
        defaultScenarios,
      )
      const unobservableSignals = normalizeUnobservableSignals(
        doc.unobservableSignals ?? doc.nonObservableSignals,
        defaultScenarios,
      )
      crossHarnessById.set(doc.declarationId.trim(), {
        fileName,
        declarationId: doc.declarationId.trim(),
        title: doc.title ?? doc.declarationId,
        scenarioIds: defaultScenarios,
        boundaries,
        unobservableSignals,
      })
    }
  }

  return { entriesByKey, duplicateEntries, crossHarnessById, filesLoaded, parseErrors }
}

function resolveExecutableCasesForScenario(scenarioId, scenario, discovered) {
  const matched = new Set()
  const missingExplicit = []

  // Check explicit linkedCases declared on scenario JSON
  if (scenario && Array.isArray(scenario.linkedCases)) {
    for (const rawId of scenario.linkedCases) {
      const normId = normalizeExplicitCaseId(rawId)
      if (!normId) continue
      if (discovered.caseById.has(normId)) {
        matched.add(normId)
      } else {
        missingExplicit.push(normId)
      }
    }
  }

  const token = normalizeToken(scenarioId)
  const bracketMarker = `scenario[${scenarioId}]`

  for (const c of discovered.cases) {
    if (c.runner === 'node') {
      if (c.id.includes(bracketMarker) || (token && normalizeToken(c.id).includes(token))) {
        matched.add(c.id)
      }
    } else if (c.runner === 'swift') {
      if (token && normalizeToken(c.name).includes(token)) {
        matched.add(c.id)
      }
    }
  }

  return {
    caseIds: [...matched].sort(),
    missingExplicit: uniqueStrings(missingExplicit),
  }
}

function isNativeAdapterScenario(scenario) {
  if (!scenario) return false
  if (scenario.entryMethod === 'ui_preset') return false
  if (scenario.countsTowardNativeCoverage !== true) return false
  if (!NATIVE_ADAPTER_ENTRY_METHODS.has(scenario.entryMethod)) return false
  if (!Array.isArray(scenario.checkLocations) || !scenario.checkLocations.includes('adapter_translation')) {
    return false
  }
  return true
}

function buildRunCaseIndex(runReport) {
  if (!runReport || typeof runReport !== 'object') {
    return {
      attached: false,
      selectedCaseIds: new Set(),
      statusByCaseId: new Map(),
    }
  }

  const selectedCaseIds = new Set()
  const statusByCaseId = new Map()

  if (Array.isArray(runReport.manifest?.cases)) {
    for (const c of runReport.manifest.cases) {
      if (c && isNonEmptyString(c.id)) {
        selectedCaseIds.add(c.id)
      }
    }
  }

  if (Array.isArray(runReport.cases)) {
    for (const c of runReport.cases) {
      if (!c || !isNonEmptyString(c.id)) continue
      selectedCaseIds.add(c.id)
      if (isNonEmptyString(c.status)) {
        statusByCaseId.set(c.id, c.status)
      }
    }
  }

  return {
    attached: true,
    selectedCaseIds,
    statusByCaseId,
  }
}

function evaluateRunStatusForCases(linkedCaseIds, covered, runIndex) {
  if (!runIndex.attached) {
    return {
      selectedInRun: false,
      allSelectedInRun: false,
      passedInRun: false,
      selectedCaseIds: [],
      passedCaseIds: [],
      nonPassingCases: [],
      unselectedCaseIds: [...linkedCaseIds],
      runStatus: 'not_run',
    }
  }

  const selectedCaseIds = []
  const passedCaseIds = []
  const nonPassingCases = []
  const unselectedCaseIds = []

  for (const id of linkedCaseIds) {
    if (!runIndex.selectedCaseIds.has(id)) {
      unselectedCaseIds.push(id)
      continue
    }
    selectedCaseIds.push(id)
    const status = runIndex.statusByCaseId.get(id) ?? 'not_started'
    if (status === 'passed') {
      passedCaseIds.push(id)
    } else {
      nonPassingCases.push({ id, status })
    }
  }

  const selectedInRun = covered && selectedCaseIds.length > 0
  const allSelectedInRun = covered && linkedCaseIds.length > 0 && unselectedCaseIds.length === 0
  // STRICT RULE: skipped, interrupted, not_started, failed, flaky, environment_error NEVER count as passedInRun!
  const passedInRun =
    covered &&
    linkedCaseIds.length > 0 &&
    selectedCaseIds.length === linkedCaseIds.length &&
    nonPassingCases.length === 0 &&
    passedCaseIds.length === linkedCaseIds.length

  let runStatus = 'not_selected'
  if (passedInRun) {
    runStatus = 'passed'
  } else if (nonPassingCases.length > 0) {
    const statuses = new Set(nonPassingCases.map(c => c.status))
    if (statuses.has('failed')) runStatus = 'failed'
    else if (statuses.has('interrupted')) runStatus = 'interrupted'
    else if (statuses.has('environment_error')) runStatus = 'environment_error'
    else if (statuses.has('not_started')) runStatus = 'not_started'
    else if (statuses.has('flaky')) runStatus = 'flaky'
    else if (statuses.has('skipped')) runStatus = 'skipped'
    else runStatus = nonPassingCases[0].status
  } else if (selectedInRun && unselectedCaseIds.length > 0) {
    runStatus = 'partially_selected'
  }

  return {
    selectedInRun,
    allSelectedInRun,
    passedInRun,
    selectedCaseIds,
    passedCaseIds,
    nonPassingCases,
    unselectedCaseIds,
    runStatus,
  }
}

function summarizeMetricList(items) {
  const total = items.length
  const covered = items.filter(i => i.covered).length
  const selectedInRun = items.filter(i => i.selectedInRun).length
  const passedInRun = items.filter(i => i.passedInRun).length
  return {
    total,
    covered,
    selectedInRun,
    passedInRun,
    coveragePct: pct(covered, total),
    selectedPct: pct(selectedInRun, total),
    passedPct: pct(passedInRun, total),
  }
}

function makeFailure({
  code,
  category,
  harness,
  harnessDisplayName,
  entryId = null,
  state = null,
  missingItem,
  message,
}) {
  return {
    code,
    category,
    harness,
    harnessDisplayName: harnessDisplayName ?? harness,
    entryId,
    state,
    missingItem,
    message,
  }
}

export async function checkScenarioCoverage({
  cwd = process.cwd(),
  supportManifestPath = DEFAULT_SUPPORTED_HARNESSES_PATH,
  declarationsDir = DEFAULT_DECLARATIONS_DIR,
  scenariosDir = DEFAULT_SCENARIOS_DIR,
  vendorHarnessesPath = DEFAULT_VENDOR_HARNESSES_PATH,
  manifest = null,
  runReport = null,
  executableCases = null,
  requireRunPass = false,
  nodeSuites = DEFAULT_NODE_SUITES,
  swiftBuild = false,
  skipSwiftBuild = true,
  allowStaticSwiftFallback = true,
  swiftBin = 'swift',
  nodeBin = process.execPath,
  exec,
} = {}) {
  const failures = []
  const resolvedSupportPath = resolve(cwd, supportManifestPath)
  const supportManifest = await readJsonSafe(resolvedSupportPath)

  // 1. Cross-check Vendor/agent-monitor/src/harnesses.json so no newly added harness escapes CI
  const supportedHarnessIds = new Set(
    (supportManifest.harnesses ?? []).map(h => h.harness).filter(isNonEmptyString),
  )
  if (vendorHarnessesPath) {
    const absVendorPath = resolve(cwd, vendorHarnessesPath)
    if (await pathExists(absVendorPath)) {
      const vendorHarnesses = await readJsonSafe(absVendorPath)
      if (Array.isArray(vendorHarnesses)) {
        for (const vh of vendorHarnesses) {
          if (!vh || !isNonEmptyString(vh.id)) continue
          if (!supportedHarnessIds.has(vh.id)) {
            failures.push(
              makeFailure({
                code: 'unmapped_vendor_harness',
                category: 'support_manifest',
                harness: vh.id,
                harnessDisplayName: vh.displayName ?? vh.id,
                entryId: null,
                state: null,
                missingItem: vh.id,
                message: `Harness "${vh.id}" (${vh.displayName ?? vh.id}) exists in ${vendorHarnessesPath} but is missing from ${supportManifestPath}`,
              }),
            )
          }
        }
      }
    }
  }

  // 2. Discover real executable test cases (Node + Swift)
  const discovered = await discoverExecutableCases({
    cwd,
    manifest: manifest ?? runReport?.manifest ?? null,
    executableCases,
    nodeSuites,
    swiftBuild,
    skipSwiftBuild,
    allowStaticSwiftFallback,
    swiftBin,
    nodeBin,
    exec,
  })

  // 3. Load scenarios and declarations
  const { scenariosById, scenarioLoadErrors } = await loadScenariosWithErrors(cwd, scenariosDir)
  const {
    entriesByKey,
    duplicateEntries,
    crossHarnessById,
    filesLoaded,
    parseErrors,
  } = await loadDeclarations(cwd, declarationsDir)

  for (const err of parseErrors) {
    failures.push(
      makeFailure({
        code: 'invalid_declaration',
        category: 'entry_point',
        harness: 'unknown',
        harnessDisplayName: 'Declaration',
        entryId: null,
        state: null,
        missingItem: err.fileName,
        message: `Failed to parse declaration ${err.fileName}: ${err.message}`,
      }),
    )
  }

  for (const dup of duplicateEntries) {
    const [h, e] = dup.key.split('/')
    failures.push(
      makeFailure({
        code: 'duplicate_entry_declaration',
        category: 'entry_point',
        harness: h,
        harnessDisplayName: h,
        entryId: e,
        state: null,
        missingItem: dup.key,
        message: `Duplicate declaration for entry "${dup.key}" in ${dup.fileName} (already declared in ${dup.firstFile})`,
      }),
    )
  }

  const runIndex = buildRunCaseIndex(runReport)

  // Cache scenario -> resolved executable cases
  const scenarioCasesCache = new Map()
  function getScenarioCases(scenarioId) {
    if (!scenarioCasesCache.has(scenarioId)) {
      scenarioCasesCache.set(
        scenarioId,
        resolveExecutableCasesForScenario(scenarioId, scenariosById.get(scenarioId), discovered),
      )
    }
    return scenarioCasesCache.get(scenarioId)
  }

  // Helper to validate a list of scenarios, steps, and explicit case IDs for an item
  function verifyItemReferences({
    harness,
    harnessDisplayName,
    entryId,
    state = null,
    category,
    itemLabel,
    scenarioIds,
    stepIds = [],
    explicitCaseIds = [],
    requireNative = true,
  }) {
    const itemFailures = []
    const validScenarioIds = []
    const nativeScenarioIds = []
    const linkedCases = new Set()

    if (scenarioIds.length === 0 && explicitCaseIds.length === 0) {
      itemFailures.push(
        makeFailure({
          code: 'missing_scenario',
          category,
          harness,
          harnessDisplayName,
          entryId,
          state,
          missingItem: itemLabel,
          message: `[${harnessDisplayName} / ${entryId ?? 'cross-harness'}${state ? ` / ${state}` : ''}] Missing scenario reference for ${itemLabel}`,
        }),
      )
    }

    const availableStepsAcrossScenarios = new Set()

    for (const sid of scenarioIds) {
      const scenario = scenariosById.get(sid)
      const loadErrs = scenarioLoadErrors.get(sid)
      if (!scenario) {
        itemFailures.push(
          makeFailure({
            code: 'missing_scenario',
            category,
            harness,
            harnessDisplayName,
            entryId,
            state,
            missingItem: sid,
            message: `[${harnessDisplayName} / ${entryId ?? 'cross-harness'}${state ? ` / ${state}` : ''}] Referenced scenario "${sid}" does not exist under ${scenariosDir}`,
          }),
        )
        continue
      }
      if (requireNative && !isNativeAdapterScenario(scenario)) {
        itemFailures.push(
          makeFailure({
            code: 'non_native_scenario_substitution',
            category,
            harness,
            harnessDisplayName,
            entryId,
            state,
            missingItem: sid,
            message: `[${harnessDisplayName} / ${entryId ?? 'cross-harness'}${state ? ` / ${state}` : ''}] Scenario "${sid}" (entryMethod=${scenario.entryMethod}, countsTowardNativeCoverage=${scenario.countsTowardNativeCoverage}) cannot fill a native monitoring coverage requirement`,
          }),
        )
        continue
      }
      if (loadErrs && loadErrs.length > 0) {
        itemFailures.push(
          makeFailure({
            code: 'invalid_scenario',
            category,
            harness,
            harnessDisplayName,
            entryId,
            state,
            missingItem: sid,
            message: `[${harnessDisplayName} / ${entryId ?? 'cross-harness'}${state ? ` / ${state}` : ''}] Scenario "${sid}" failed validation: ${loadErrs.join('; ')}`,
          }),
        )
        continue
      }

      validScenarioIds.push(sid)
      if (isNativeAdapterScenario(scenario)) {
        nativeScenarioIds.push(sid)
      }
      for (const st of scenario._stepIds) {
        availableStepsAcrossScenarios.add(st)
      }

      const resolved = getScenarioCases(sid)
      for (const missingCaseId of resolved.missingExplicit) {
        itemFailures.push(
          makeFailure({
            code: 'missing_executable_case',
            category,
            harness,
            harnessDisplayName,
            entryId,
            state,
            missingItem: missingCaseId,
            message: `[${harnessDisplayName} / ${entryId ?? 'cross-harness'}${state ? ` / ${state}` : ''}] Scenario "${sid}" references non-existent executable test case "${missingCaseId}"`,
          }),
        )
      }
      if (resolved.caseIds.length === 0) {
        itemFailures.push(
          makeFailure({
            code: 'missing_executable_case',
            category,
            harness,
            harnessDisplayName,
            entryId,
            state,
            missingItem: `cases-for:${sid}`,
            message: `[${harnessDisplayName} / ${entryId ?? 'cross-harness'}${state ? ` / ${state}` : ''}] Scenario "${sid}" has zero matching executable test cases in discovered manifest`,
          }),
        )
      } else {
        for (const cid of resolved.caseIds) linkedCases.add(cid)
      }
    }

    // Verify all explicitly declared stepIds exist in at least one valid referenced scenario
    if (stepIds.length > 0 && validScenarioIds.length > 0) {
      for (const stepId of stepIds) {
        if (!availableStepsAcrossScenarios.has(stepId)) {
          itemFailures.push(
            makeFailure({
              code: 'missing_step',
              category,
              harness,
              harnessDisplayName,
              entryId,
              state,
              missingItem: stepId,
              message: `[${harnessDisplayName} / ${entryId ?? 'cross-harness'}${state ? ` / ${state}` : ''}] Referenced step "${stepId}" not found in scenarios [${validScenarioIds.join(', ')}]`,
            }),
          )
        }
      }
    }

    // Verify all explicit test case IDs exist in discovered test manifest
    for (const cid of explicitCaseIds) {
      if (!discovered.caseById.has(cid)) {
        itemFailures.push(
          makeFailure({
            code: 'missing_executable_case',
            category,
            harness,
            harnessDisplayName,
            entryId,
            state,
            missingItem: cid,
            message: `[${harnessDisplayName} / ${entryId ?? 'cross-harness'}${state ? ` / ${state}` : ''}] Referenced executable test case "${cid}" does not exist in discovered test manifest`,
          }),
        )
      } else {
        linkedCases.add(cid)
      }
    }

    const linkedCaseIds = [...linkedCases].sort()
    const covered =
      itemFailures.length === 0 &&
      (requireNative ? nativeScenarioIds.length > 0 : validScenarioIds.length > 0) &&
      linkedCaseIds.length > 0

    const runEval = evaluateRunStatusForCases(linkedCaseIds, covered, runIndex)
    if (requireRunPass && runIndex.attached && covered && !runEval.passedInRun) {
      const detail = runEval.nonPassingCases.length > 0
        ? runEval.nonPassingCases.map(c => `${c.id} (${c.status})`).join(', ')
        : `unselected cases: ${runEval.unselectedCaseIds.join(', ')}`
      itemFailures.push(
        makeFailure({
          code: 'run_case_not_passed',
          category,
          harness,
          harnessDisplayName,
          entryId,
          state,
          missingItem: itemLabel,
          message: `[${harnessDisplayName} / ${entryId ?? 'cross-harness'}${state ? ` / ${state}` : ''}] Item "${itemLabel}" is covered statically but did not pass in this run (${runEval.runStatus}): ${detail}`,
        }),
      )
    }

    failures.push(...itemFailures)

    return {
      covered,
      validScenarioIds,
      nativeScenarioIds,
      linkedCaseIds,
      ...runEval,
      failureCount: itemFailures.length,
    }
  }

  // 4. Evaluate every supported harness & independent entry point
  const allEntryResults = []
  const allStateResults = []
  const allBoundaryResults = []
  const allUnobservableResults = []
  const harnessResults = []

  for (const supportedHarness of supportManifest.harnesses ?? []) {
    const harness = supportedHarness.harness
    const harnessDisplayName = supportedHarness.displayName ?? harness
    const declarationFile = supportedHarness.declarationFile
    const harnessEntryResults = []

    const declarationFileMissing = declarationFile && !filesLoaded.has(declarationFile)
    if (declarationFileMissing) {
      failures.push(
        makeFailure({
          code: 'missing_declaration',
          category: 'entry_point',
          harness,
          harnessDisplayName,
          entryId: null,
          state: null,
          missingItem: `${declarationsDir}/${declarationFile}`,
          message: `[${harnessDisplayName}] Missing declaration file ${declarationsDir}/${declarationFile}`,
        }),
      )
    }

    for (const supportedEntry of supportedHarness.entries ?? []) {
      const entryId = supportedEntry.entryId
      const entryDisplayName = supportedEntry.displayName ?? entryId
      const entryKey = `${harness}/${entryId}`
      const decl = entriesByKey.get(entryKey)
      const requireNative = supportedEntry.requiresNativeCoverage !== false

      if (!decl) {
        const failureCode = declarationFileMissing ? 'missing_declaration' : 'undeclared_entry_point'
        failures.push(
          makeFailure({
            code: failureCode,
            category: 'entry_point',
            harness,
            harnessDisplayName,
            entryId,
            state: null,
            missingItem: entryKey,
            message: `[${harnessDisplayName} / ${entryId}] Independent monitoring entry point "${entryId}" has no declaration in ${declarationsDir}/${declarationFile ?? '*.json'}`,
          }),
        )

        // Still emit uncovered placeholders for required observable states & unobservable signals so counts accurately show gaps
        const missingStates = (supportedEntry.requiredObservableStates ?? []).map(reqState => ({
          harness,
          harnessDisplayName,
          entryId,
          state: canonicalizeStateName(reqState),
          rawState: reqState,
          covered: false,
          selectedInRun: false,
          passedInRun: false,
          runStatus: runIndex.attached ? 'not_selected' : 'not_run',
          scenarioIds: [],
          linkedCaseIds: [],
        }))
        const missingSignals = (supportedEntry.requiredUnobservableSignals ?? []).map(reqSig => ({
          harness,
          harnessDisplayName,
          entryId,
          signal: reqSig,
          covered: false,
          selectedInRun: false,
          passedInRun: false,
          runStatus: runIndex.attached ? 'not_selected' : 'not_run',
          scenarioIds: [],
          linkedCaseIds: [],
        }))
        allStateResults.push(...missingStates)
        allUnobservableResults.push(...missingSignals)

        const entryRes = {
          harness,
          harnessDisplayName,
          entryId,
          displayName: entryDisplayName,
          entryMethod: supportedEntry.entryMethod,
          declarationFile: declarationFile ?? null,
          declared: false,
          covered: false,
          selectedInRun: false,
          passedInRun: false,
          runStatus: runIndex.attached ? 'not_selected' : 'not_run',
          nativeScenarioIds: [],
          linkedCaseIds: [],
          observableStates: missingStates,
          keyBoundaries: [],
          unobservableSignals: missingSignals,
        }
        harnessEntryResults.push(entryRes)
        allEntryResults.push(entryRes)
        continue
      }

      // Entry exists in declaration! Verify entry-level native coverage metadata & scenarios
      const entryPreFailures = []
      if (requireNative && decl.countsTowardNativeCoverage !== true) {
        entryPreFailures.push(
          makeFailure({
            code: 'non_native_scenario_substitution',
            category: 'entry_point',
            harness,
            harnessDisplayName,
            entryId,
            state: null,
            missingItem: `${entryKey}.countsTowardNativeCoverage`,
            message: `[${harnessDisplayName} / ${entryId}] Native entry declaration MUST set countsTowardNativeCoverage=true (got ${JSON.stringify(decl.countsTowardNativeCoverage)})`,
          }),
        )
      }
      if (requireNative && decl.entryMethod === 'ui_preset') {
        entryPreFailures.push(
          makeFailure({
            code: 'non_native_scenario_substitution',
            category: 'entry_point',
            harness,
            harnessDisplayName,
            entryId,
            state: null,
            missingItem: `${entryKey}.entryMethod`,
            message: `[${harnessDisplayName} / ${entryId}] Simulated ui_preset entryMethod cannot satisfy native monitoring entry "${entryId}"`,
          }),
        )
      }
      failures.push(...entryPreFailures)

      const entryRefCheck = verifyItemReferences({
        harness,
        harnessDisplayName,
        entryId,
        category: 'entry_point',
        itemLabel: entryKey,
        scenarioIds: decl.scenarioIds,
        explicitCaseIds: decl.explicitCaseIds,
        requireNative,
      })

      // Also check that at least one valid native scenario matches this entry's native entryMethod or harness/entryPoint
      // (prevents another entry's scenario from silently masquerading as this entry)
      if (requireNative && entryRefCheck.nativeScenarioIds.length > 0 && supportedEntry.entryMethod) {
        const matchesEntry = entryRefCheck.nativeScenarioIds.some(sid => {
          const sc = scenariosById.get(sid)
          if (!sc) return false
          const scEntryPoint = sc.entryPoint ?? sc.entryPointId ?? null
          if (scEntryPoint && scEntryPoint === entryId) return true
          if (sc.entryMethod === supportedEntry.entryMethod) {
            if (sc.harness === harness || sc.harness === 'multi') return true
          }
          return false
        })
        if (!matchesEntry) {
          const mismatchFailure = makeFailure({
            code: 'entry_method_mismatch',
            category: 'entry_point',
            harness,
            harnessDisplayName,
            entryId,
            state: null,
            missingItem: `${entryKey} (expected entryMethod=${supportedEntry.entryMethod})`,
            message: `[${harnessDisplayName} / ${entryId}] None of the native scenarios [${entryRefCheck.nativeScenarioIds.join(', ')}] match harness="${harness}" and entryMethod="${supportedEntry.entryMethod}" / entryPoint="${entryId}"`,
          })
          entryPreFailures.push(mismatchFailure)
          failures.push(mismatchFailure)
        }
      }

      // 4a. Observable states (100% of required + declared states)
      const declaredStatesByCanon = new Map()
      for (const st of decl.observableStates) {
        declaredStatesByCanon.set(st.state, st)
      }

      const requiredStates = (supportedEntry.requiredObservableStates ?? []).map(canonicalizeStateName)
      const stateOrder = uniqueStrings([
        ...requiredStates,
        ...decl.observableStates.map(s => s.state),
      ])

      const entryStateResults = []
      for (const canonState of stateOrder) {
        const stDecl = declaredStatesByCanon.get(canonState)
        if (!stDecl) {
          failures.push(
            makeFailure({
              code: 'missing_observable_state',
              category: 'observable_state',
              harness,
              harnessDisplayName,
              entryId,
              state: canonState,
              missingItem: `${entryKey}:${canonState}`,
              message: `[${harnessDisplayName} / ${entryId} / ${canonState}] Required observable state "${canonState}" is missing from declaration`,
            }),
          )
          const stRes = {
            harness,
            harnessDisplayName,
            entryId,
            state: canonState,
            rawState: canonState,
            covered: false,
            selectedInRun: false,
            passedInRun: false,
            runStatus: runIndex.attached ? 'not_selected' : 'not_run',
            scenarioIds: [],
            linkedCaseIds: [],
          }
          entryStateResults.push(stRes)
          allStateResults.push(stRes)
          continue
        }

        const stCheck = verifyItemReferences({
          harness,
          harnessDisplayName,
          entryId,
          state: canonState,
          category: 'observable_state',
          itemLabel: `${entryKey}:${canonState}`,
          scenarioIds: stDecl.scenarioIds,
          stepIds: stDecl.stepIds,
          explicitCaseIds: stDecl.explicitCaseIds,
          requireNative,
        })

        const stRes = {
          harness,
          harnessDisplayName,
          entryId,
          state: canonState,
          rawState: stDecl.rawState,
          covered: stCheck.covered,
          selectedInRun: stCheck.selectedInRun,
          passedInRun: stCheck.passedInRun,
          runStatus: stCheck.runStatus,
          nonPassingCases: stCheck.nonPassingCases,
          scenarioIds: stCheck.validScenarioIds,
          linkedCaseIds: stCheck.linkedCaseIds,
        }
        entryStateResults.push(stRes)
        allStateResults.push(stRes)
      }

      // 4b. Key boundaries (100% of declared key boundaries; entry must declare at least 1)
      const entryBoundaryResults = []
      if (decl.keyBoundaries.length === 0) {
        failures.push(
          makeFailure({
            code: 'missing_boundary_coverage',
            category: 'key_boundary',
            harness,
            harnessDisplayName,
            entryId,
            state: null,
            missingItem: `${entryKey}:keyBoundaries`,
            message: `[${harnessDisplayName} / ${entryId}] Declaration must declare at least one key boundary scenario`,
          }),
        )
      }
      for (const boundary of decl.keyBoundaries) {
        const bCheck = verifyItemReferences({
          harness,
          harnessDisplayName,
          entryId,
          state: null,
          category: 'key_boundary',
          itemLabel: `${entryKey}:boundary:${boundary.id}`,
          scenarioIds: boundary.scenarioIds,
          stepIds: boundary.stepIds,
          explicitCaseIds: boundary.explicitCaseIds,
          requireNative,
        })
        const bRes = {
          harness,
          harnessDisplayName,
          entryId,
          boundaryId: boundary.id,
          description: boundary.description,
          covered: bCheck.covered,
          selectedInRun: bCheck.selectedInRun,
          passedInRun: bCheck.passedInRun,
          runStatus: bCheck.runStatus,
          nonPassingCases: bCheck.nonPassingCases,
          scenarioIds: bCheck.validScenarioIds,
          linkedCaseIds: bCheck.linkedCaseIds,
        }
        entryBoundaryResults.push(bRes)
        allBoundaryResults.push(bRes)
      }

      // 4c. Unobservable signals (100% of required + declared unobservable signals MUST have no-guessing boundary tests)
      const entryUnobsResults = []
      const declaredSignalKeys = new Set()
      for (const sig of decl.unobservableSignals) {
        for (const k of sig.matchKeys) declaredSignalKeys.add(k)
      }

      for (const reqSig of supportedEntry.requiredUnobservableSignals ?? []) {
        if (!declaredSignalKeys.has(reqSig)) {
          failures.push(
            makeFailure({
              code: 'missing_unobservable_no_guessing',
              category: 'unobservable_signal',
              harness,
              harnessDisplayName,
              entryId,
              state: reqSig,
              missingItem: `${entryKey}:unobservable:${reqSig}`,
              message: `[${harnessDisplayName} / ${entryId} / ${reqSig}] Required unobservable signal "${reqSig}" is missing no-guessing boundary declaration`,
            }),
          )
          const missingU = {
            harness,
            harnessDisplayName,
            entryId,
            signal: reqSig,
            blindSpot: reqSig,
            covered: false,
            selectedInRun: false,
            passedInRun: false,
            runStatus: runIndex.attached ? 'not_selected' : 'not_run',
            scenarioIds: [],
            linkedCaseIds: [],
          }
          entryUnobsResults.push(missingU)
          allUnobservableResults.push(missingU)
        }
      }

      for (const sig of decl.unobservableSignals) {
        if (!sig.hasExplicitNoGuessingBinding) {
          failures.push(
            makeFailure({
              code: 'missing_unobservable_no_guessing',
              category: 'unobservable_signal',
              harness,
              harnessDisplayName,
              entryId,
              state: sig.id,
              missingItem: `${entryKey}:unobservable:${sig.id}`,
              message: `[${harnessDisplayName} / ${entryId} / ${sig.id}] Unobservable signal "${sig.id}" must declare an explicit no-guessing boundary scenario/step/case`,
            }),
          )
        }
        const uCheck = verifyItemReferences({
          harness,
          harnessDisplayName,
          entryId,
          state: sig.id,
          category: 'unobservable_signal',
          itemLabel: `${entryKey}:unobservable:${sig.id}`,
          scenarioIds: sig.scenarioIds,
          stepIds: sig.stepIds,
          explicitCaseIds: sig.explicitCaseIds,
          requireNative,
        })
        const uRes = {
          harness,
          harnessDisplayName,
          entryId,
          signal: sig.id,
          blindSpot: sig.blindSpot,
          covered: sig.hasExplicitNoGuessingBinding && uCheck.covered,
          selectedInRun: sig.hasExplicitNoGuessingBinding && uCheck.selectedInRun,
          passedInRun: sig.hasExplicitNoGuessingBinding && uCheck.passedInRun,
          runStatus: uCheck.runStatus,
          nonPassingCases: uCheck.nonPassingCases,
          scenarioIds: uCheck.validScenarioIds,
          linkedCaseIds: uCheck.linkedCaseIds,
        }
        entryUnobsResults.push(uRes)
        allUnobservableResults.push(uRes)
      }

      // Aggregate entry-level linked cases & coverage/selection/pass status
      const entryLinkedCaseSet = new Set(entryRefCheck.linkedCaseIds)
      for (const s of entryStateResults) for (const cid of s.linkedCaseIds) entryLinkedCaseSet.add(cid)
      for (const b of entryBoundaryResults) for (const cid of b.linkedCaseIds) entryLinkedCaseSet.add(cid)
      for (const u of entryUnobsResults) for (const cid of u.linkedCaseIds) entryLinkedCaseSet.add(cid)
      const entryLinkedCaseIds = [...entryLinkedCaseSet].sort()

      const entryHasAllSubItemsCovered =
        entryPreFailures.length === 0 &&
        entryRefCheck.covered &&
        entryBoundaryResults.length > 0 &&
        entryStateResults.every(s => s.covered) &&
        entryBoundaryResults.every(b => b.covered) &&
        entryUnobsResults.every(u => u.covered)

      const entryRunEval = evaluateRunStatusForCases(
        entryLinkedCaseIds,
        entryHasAllSubItemsCovered,
        runIndex,
      )

      const entryRes = {
        harness,
        harnessDisplayName,
        entryId,
        displayName: entryDisplayName,
        entryMethod: supportedEntry.entryMethod,
        declarationFile: decl.fileName,
        declared: true,
        covered: entryHasAllSubItemsCovered,
        selectedInRun: entryRunEval.selectedInRun,
        allSelectedInRun: entryRunEval.allSelectedInRun,
        passedInRun: entryRunEval.passedInRun,
        runStatus: entryRunEval.runStatus,
        nonPassingCases: entryRunEval.nonPassingCases,
        nativeScenarioIds: entryRefCheck.nativeScenarioIds,
        linkedCaseIds: entryLinkedCaseIds,
        observableStates: entryStateResults,
        keyBoundaries: entryBoundaryResults,
        unobservableSignals: entryUnobsResults,
      }
      harnessEntryResults.push(entryRes)
      allEntryResults.push(entryRes)
    }

    const harnessCovered =
      !declarationFileMissing &&
      harnessEntryResults.length > 0 &&
      harnessEntryResults.every(e => e.covered)
    const harnessSelectedInRun =
      harnessCovered && harnessEntryResults.some(e => e.selectedInRun)
    const harnessPassedInRun =
      harnessCovered && harnessEntryResults.every(e => e.passedInRun)

    harnessResults.push({
      harness,
      displayName: harnessDisplayName,
      declarationFile: declarationFile ?? null,
      entryCount: harnessEntryResults.length,
      coveredEntries: harnessEntryResults.filter(e => e.covered).length,
      selectedInRunEntries: harnessEntryResults.filter(e => e.selectedInRun).length,
      passedInRunEntries: harnessEntryResults.filter(e => e.passedInRun).length,
      covered: harnessCovered,
      selectedInRun: harnessSelectedInRun,
      passedInRun: harnessPassedInRun,
      entries: harnessEntryResults.map(e => ({
        entryId: e.entryId,
        displayName: e.displayName,
        entryMethod: e.entryMethod,
        covered: e.covered,
        selectedInRun: e.selectedInRun,
        passedInRun: e.passedInRun,
        runStatus: e.runStatus,
      })),
    })
  }

  // 5. Evaluate cross-harness declarations (retention + multi-agent)
  const crossHarnessResults = []
  const allCrossHarnessBoundaries = []

  for (const expectedCross of supportManifest.crossHarnessDeclarations ?? []) {
    const declId = expectedCross.declarationId
    const displayName = expectedCross.displayName ?? declId
    const decl = crossHarnessById.get(declId)

    if (!decl) {
      failures.push(
        makeFailure({
          code: 'missing_declaration',
          category: 'cross_harness_boundary',
          harness: 'cross-harness',
          harnessDisplayName: displayName,
          entryId: declId,
          state: null,
          missingItem: `${declarationsDir}/${expectedCross.declarationFile ?? `${declId}.json`}`,
          message: `[Cross-Harness / ${declId}] Missing cross-harness declaration file ${declarationsDir}/${expectedCross.declarationFile ?? `${declId}.json`}`,
        }),
      )
      crossHarnessResults.push({
        declarationId: declId,
        displayName,
        covered: false,
        selectedInRun: false,
        passedInRun: false,
        boundaries: [],
        linkedCaseIds: [],
      })
      continue
    }

    const boundaryResults = []
    const crossCaseSet = new Set()
    for (const boundary of decl.boundaries) {
      const bCheck = verifyItemReferences({
        harness: 'cross-harness',
        harnessDisplayName: displayName,
        entryId: declId,
        state: null,
        category: 'cross_harness_boundary',
        itemLabel: `${declId}:boundary:${boundary.id}`,
        scenarioIds: boundary.scenarioIds,
        stepIds: boundary.stepIds,
        explicitCaseIds: boundary.explicitCaseIds,
        requireNative: false,
      })
      for (const cid of bCheck.linkedCaseIds) crossCaseSet.add(cid)
      const bRes = {
        declarationId: declId,
        boundaryId: boundary.id,
        description: boundary.description,
        covered: bCheck.covered,
        selectedInRun: bCheck.selectedInRun,
        passedInRun: bCheck.passedInRun,
        runStatus: bCheck.runStatus,
        nonPassingCases: bCheck.nonPassingCases,
        scenarioIds: bCheck.validScenarioIds,
        linkedCaseIds: bCheck.linkedCaseIds,
      }
      boundaryResults.push(bRes)
      allCrossHarnessBoundaries.push(bRes)
    }

    const crossLinkedCaseIds = [...crossCaseSet].sort()
    const crossCovered = boundaryResults.length > 0 && boundaryResults.every(b => b.covered)
    const crossRunEval = evaluateRunStatusForCases(crossLinkedCaseIds, crossCovered, runIndex)
    crossHarnessResults.push({
      declarationId: declId,
      displayName,
      declarationFile: decl.fileName,
      covered: crossCovered,
      selectedInRun: crossRunEval.selectedInRun,
      passedInRun: crossRunEval.passedInRun,
      runStatus: crossRunEval.runStatus,
      nonPassingCases: crossRunEval.nonPassingCases,
      boundaries: boundaryResults,
      linkedCaseIds: crossLinkedCaseIds,
    })
  }

  // 6. Compute summary metrics with strictly separated covered / selectedInRun / passedInRun
  const entryPointsSummary = summarizeMetricList(allEntryResults)
  const observableStatesSummary = summarizeMetricList(allStateResults)
  const keyBoundariesSummary = summarizeMetricList(allBoundaryResults)
  const unobservableSignalsSummary = summarizeMetricList(allUnobservableResults)
  const crossHarnessSummary = summarizeMetricList(allCrossHarnessBoundaries)

  const allTrackedItems = [
    ...allEntryResults,
    ...allStateResults,
    ...allBoundaryResults,
    ...allUnobservableResults,
    ...allCrossHarnessBoundaries,
  ]
  const overallSummary = summarizeMetricList(allTrackedItems)

  const staticFailures = failures.filter(f => f.code !== 'run_case_not_passed')
  const coverageComplete =
    staticFailures.length === 0 &&
    entryPointsSummary.total > 0 &&
    entryPointsSummary.covered === entryPointsSummary.total &&
    observableStatesSummary.covered === observableStatesSummary.total &&
    keyBoundariesSummary.covered === keyBoundariesSummary.total &&
    unobservableSignalsSummary.covered === unobservableSignalsSummary.total &&
    crossHarnessSummary.covered === crossHarnessSummary.total

  const runAllPassed = runIndex.attached
    ? coverageComplete &&
      overallSummary.total > 0 &&
      overallSummary.passedInRun === overallSummary.total
    : null

  const passed = requireRunPass && runIndex.attached
    ? coverageComplete && runAllPassed === true && failures.length === 0
    : coverageComplete && failures.length === 0

  return {
    schemaVersion: 1,
    status: passed ? 'passed' : 'failed',
    coverageComplete,
    runAttached: runIndex.attached,
    runAllPassed,
    requireRunPass: Boolean(requireRunPass),
    summary: {
      harnessesTotal: harnessResults.length,
      harnessesCovered: harnessResults.filter(h => h.covered).length,
      harnessesSelectedInRun: harnessResults.filter(h => h.selectedInRun).length,
      harnessesPassedInRun: harnessResults.filter(h => h.passedInRun).length,
      entryPoints: entryPointsSummary,
      observableStates: observableStatesSummary,
      keyBoundaries: keyBoundariesSummary,
      unobservableSignals: unobservableSignalsSummary,
      crossHarnessBoundaries: crossHarnessSummary,
      overall: overallSummary,
    },
    harnesses: harnessResults,
    entryPoints: allEntryResults,
    crossHarness: crossHarnessResults,
    failures,
    caseDiscoverySource: discovered.source,
    reproduceCommand: 'node scripts/testing/check-scenario-coverage.mjs',
  }
}

export function formatScenarioCoverageText(result) {
  const s = result.summary
  const lines = [
    `=== AgentDeck Scenario Coverage Completeness (${result.status}) ===`,
    `Harnesses: ${s.harnessesCovered}/${s.harnessesTotal} covered | ${s.harnessesSelectedInRun}/${s.harnessesTotal} selected in run | ${s.harnessesPassedInRun}/${s.harnessesTotal} passed in run`,
    `Independent Entry Points: ${s.entryPoints.covered}/${s.entryPoints.total} (${s.entryPoints.coveragePct}%) covered | ${s.entryPoints.selectedInRun}/${s.entryPoints.total} selected | ${s.entryPoints.passedInRun}/${s.entryPoints.total} passed`,
    `Observable States:        ${s.observableStates.covered}/${s.observableStates.total} (${s.observableStates.coveragePct}%) covered | ${s.observableStates.selectedInRun}/${s.observableStates.total} selected | ${s.observableStates.passedInRun}/${s.observableStates.total} passed`,
    `Key Boundaries:           ${s.keyBoundaries.covered}/${s.keyBoundaries.total} (${s.keyBoundaries.coveragePct}%) covered | ${s.keyBoundaries.selectedInRun}/${s.keyBoundaries.total} selected | ${s.keyBoundaries.passedInRun}/${s.keyBoundaries.total} passed`,
    `Unobservable Signals:     ${s.unobservableSignals.covered}/${s.unobservableSignals.total} (${s.unobservableSignals.coveragePct}%) covered | ${s.unobservableSignals.selectedInRun}/${s.unobservableSignals.total} selected | ${s.unobservableSignals.passedInRun}/${s.unobservableSignals.total} passed`,
    `Cross-Harness Boundaries: ${s.crossHarnessBoundaries.covered}/${s.crossHarnessBoundaries.total} (${s.crossHarnessBoundaries.coveragePct}%) covered | ${s.crossHarnessBoundaries.selectedInRun}/${s.crossHarnessBoundaries.total} selected | ${s.crossHarnessBoundaries.passedInRun}/${s.crossHarnessBoundaries.total} passed`,
  ]

  lines.push('Entries:')
  for (const e of result.entryPoints ?? []) {
    const covTag = e.covered ? 'covered' : 'MISSING'
    const selTag = e.selectedInRun ? 'selected' : 'not_selected'
    const passTag = result.runAttached ? (e.passedInRun ? 'passed' : e.runStatus) : 'not_run'
    lines.push(
      `  [${covTag} | ${selTag} | ${passTag}] ${e.harnessDisplayName} (${e.harness}) / ${e.entryId} (${e.entryMethod}) — states=${e.observableStates.filter(x => x.covered).length}/${e.observableStates.length} boundaries=${e.keyBoundaries.filter(x => x.covered).length}/${e.keyBoundaries.length} unobservable=${e.unobservableSignals.filter(x => x.covered).length}/${e.unobservableSignals.length}`,
    )
  }

  if (Array.isArray(result.failures) && result.failures.length > 0) {
    lines.push(`Failures (${result.failures.length}):`)
    for (const f of result.failures) {
      lines.push(
        `  - [${f.code}] harness=${f.harness} entry=${f.entryId ?? 'none'} state=${f.state ?? 'none'} missing=${f.missingItem} — ${f.message}`,
      )
    }
  }

  return lines.join('\n') + '\n'
}

function escapeHtml(value) {
  if (value === null || value === undefined) return ''
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

function badge(label, color) {
  return `<span class="badge" style="background:${color}">${escapeHtml(label)}</span>`
}

function statusBadge(ok, trueLabel = 'yes', falseLabel = 'no', warn = false) {
  if (ok) return badge(trueLabel, '#15803d')
  return badge(falseLabel, warn ? '#a16207' : '#b91c1c')
}

export function renderScenarioCoverageHtmlSection(result) {
  if (!result) return ''
  const s = result.summary ?? {}
  const categories = [
    { key: 'entryPoints', label: 'Independent Entry Points', data: s.entryPoints },
    { key: 'observableStates', label: 'Observable States', data: s.observableStates },
    { key: 'keyBoundaries', label: 'Key Boundaries', data: s.keyBoundaries },
    { key: 'unobservableSignals', label: 'Unobservable Signal No-Guessing', data: s.unobservableSignals },
    { key: 'crossHarnessBoundaries', label: 'Cross-Harness Boundaries', data: s.crossHarnessBoundaries },
  ]

  const categoryRows = categories.map(cat => {
    const d = cat.data ?? { total: 0, covered: 0, selectedInRun: 0, passedInRun: 0, coveragePct: 0, selectedPct: 0, passedPct: 0 }
    return `<tr data-scenario-coverage-category="${escapeHtml(cat.key)}">
  <td><strong>${escapeHtml(cat.label)}</strong></td>
  <td>${escapeHtml(d.covered)} / ${escapeHtml(d.total)} (${escapeHtml(d.coveragePct)}%)</td>
  <td>${escapeHtml(d.selectedInRun)} / ${escapeHtml(d.total)} (${escapeHtml(d.selectedPct)}%)</td>
  <td>${escapeHtml(d.passedInRun)} / ${escapeHtml(d.total)} (${escapeHtml(d.passedPct)}%)</td>
</tr>`
  }).join('\n')

  const entryRows = (result.entryPoints ?? []).map(e => {
    const statesCovered = (e.observableStates ?? []).filter(x => x.covered).length
    const statesTotal = (e.observableStates ?? []).length
    const boundariesCovered = (e.keyBoundaries ?? []).filter(x => x.covered).length
    const boundariesTotal = (e.keyBoundaries ?? []).length
    const unobsCovered = (e.unobservableSignals ?? []).filter(x => x.covered).length
    const unobsTotal = (e.unobservableSignals ?? []).length
    const runPassLabel = result.runAttached ? (e.passedInRun ? 'passed' : (e.runStatus ?? 'not_passed')) : 'not_run'
    const runPassColor = e.passedInRun
      ? '#15803d'
      : (!result.runAttached || NON_PASSING_STATUSES.has(e.runStatus) ? '#a16207' : '#6b7280')

    return `<tr data-harness="${escapeHtml(e.harness)}" data-entry-id="${escapeHtml(e.entryId)}" data-covered="${escapeHtml(String(e.covered))}" data-selected-in-run="${escapeHtml(String(e.selectedInRun))}" data-passed-in-run="${escapeHtml(String(e.passedInRun))}">
  <td><strong>${escapeHtml(e.harnessDisplayName)}</strong> (<code>${escapeHtml(e.harness)}</code>)</td>
  <td><code>${escapeHtml(e.entryId)}</code> <span class="muted">(${escapeHtml(e.entryMethod)})</span></td>
  <td>${statusBadge(e.covered, 'covered', 'missing')}</td>
  <td>${statusBadge(e.selectedInRun, 'selected', 'not_selected', true)}</td>
  <td>${badge(runPassLabel, runPassColor)}</td>
  <td>${escapeHtml(statesCovered)} / ${escapeHtml(statesTotal)}</td>
  <td>${escapeHtml(boundariesCovered)} / ${escapeHtml(boundariesTotal)}</td>
  <td>${escapeHtml(unobsCovered)} / ${escapeHtml(unobsTotal)}</td>
  <td>${(e.nativeScenarioIds ?? []).map(id => `<code>${escapeHtml(id)}</code>`).join(', ') || '—'}</td>
</tr>`
  }).join('\n')

  const failureItems = (result.failures ?? []).map(f =>
    `<li data-failure-code="${escapeHtml(f.code)}" data-harness="${escapeHtml(f.harness)}" data-entry-id="${escapeHtml(f.entryId ?? '')}"><code>[${escapeHtml(f.code)}]</code> <strong>${escapeHtml(f.harnessDisplayName)}</strong> / <code>${escapeHtml(f.entryId ?? '—')}</code>${f.state ? ` / <code>${escapeHtml(f.state)}</code>` : ''} — missing: <code>${escapeHtml(f.missingItem)}</code> — ${escapeHtml(f.message)}</li>`,
  ).join('\n')

  return `
  <section id="scenario-coverage" data-scenario-coverage-status="${escapeHtml(result.status)}" data-coverage-complete="${escapeHtml(String(Boolean(result.coverageComplete)))}" data-run-attached="${escapeHtml(String(Boolean(result.runAttached)))}">
    <h2>Agent Scenario Coverage Completeness ${statusBadge(result.status === 'passed', 'passed', 'failed')}</h2>
    <p class="muted">
      Harnesses Covered: <strong>${escapeHtml(s.harnessesCovered ?? 0)} / ${escapeHtml(s.harnessesTotal ?? 0)}</strong> ·
      Selected in Run: <strong>${escapeHtml(s.harnessesSelectedInRun ?? 0)} / ${escapeHtml(s.harnessesTotal ?? 0)}</strong> ·
      Passed in Run: <strong>${escapeHtml(s.harnessesPassedInRun ?? 0)} / ${escapeHtml(s.harnessesTotal ?? 0)}</strong> ·
      Reproduce: <code class="repro">${escapeHtml(result.reproduceCommand ?? 'node scripts/testing/check-scenario-coverage.mjs')}</code>
    </p>
    <table>
      <thead>
        <tr>
          <th>Category</th>
          <th>Covered</th>
          <th>Selected in Run</th>
          <th>Passed in Run</th>
        </tr>
      </thead>
      <tbody>
        ${categoryRows}
      </tbody>
    </table>
    <h3>Independent Harness Monitoring Entry Points (${escapeHtml((result.entryPoints ?? []).length)})</h3>
    <table>
      <thead>
        <tr>
          <th>Harness / Host</th>
          <th>Independent Entry</th>
          <th>Covered</th>
          <th>Selected in Run</th>
          <th>Passed in Run</th>
          <th>Observable States</th>
          <th>Key Boundaries</th>
          <th>Unobservable No-Guess</th>
          <th>Native Scenarios</th>
        </tr>
      </thead>
      <tbody>
        ${entryRows}
      </tbody>
    </table>
    ${failureItems ? `<h3>Coverage Gaps &amp; Failures (${escapeHtml(result.failures.length)})</h3><ul>${failureItems}</ul>` : ''}
  </section>`
}
