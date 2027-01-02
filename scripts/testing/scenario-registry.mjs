import { readFile, readdir } from 'node:fs/promises'
import { basename, join } from 'node:path'

export const DEFAULT_SCENARIOS_DIR = 'Tests/Scenarios'
export const CURRENT_MONITOR_PROTOCOL_VERSION = '1.0'
export const CURRENT_VENDOR_MONITOR_COMMIT = '3df06e970eecd981a85c44679e4353ae334a83a5'

export const VALID_CHECK_LOCATIONS = [
  'protocol_reduction',
  'adapter_translation',
  'host_action',
]

export const VALID_ENTRY_METHODS = [
  'protocol',
  'hook',
  'independent_scan',
  'disk_scan',
  'status_bar',
  'extension',
  'gateway',
  'plugin',
  't3_sqlite',
  't3_host_correlation',
  'ui_preset',
]

export const NATIVE_ADAPTER_ENTRY_METHODS = new Set([
  'hook',
  'independent_scan',
  'disk_scan',
  'status_bar',
  'extension',
  'gateway',
  'plugin',
  't3_sqlite',
  't3_host_correlation',
])

const SCENARIO_ID_PATTERN = /^[a-z0-9]+(?:-[a-z0-9]+)*$/
const HEX_COMMIT_PATTERN = /^[0-9a-f]{7,40}$/

function isNonEmptyString(value) {
  return typeof value === 'string' && value.trim().length > 0
}

export function validateScenario(scenario) {
  const errors = []
  if (!scenario || typeof scenario !== 'object' || Array.isArray(scenario)) {
    return ['Scenario must be a JSON object']
  }

  if (scenario.schemaVersion !== 1) {
    errors.push(`schemaVersion must be 1, got ${JSON.stringify(scenario.schemaVersion)}`)
  }
  if (!isNonEmptyString(scenario.scenarioId) || !SCENARIO_ID_PATTERN.test(scenario.scenarioId)) {
    errors.push(`scenarioId must be kebab-case, got ${JSON.stringify(scenario.scenarioId)}`)
  }
  if (!isNonEmptyString(scenario.title)) {
    errors.push('title must be a non-empty string')
  }
  if (!isNonEmptyString(scenario.harness)) {
    errors.push('harness must be a non-empty string')
  }
  if (!VALID_ENTRY_METHODS.includes(scenario.entryMethod)) {
    errors.push(
      `entryMethod must be one of [${VALID_ENTRY_METHODS.join(', ')}], got ${JSON.stringify(scenario.entryMethod)}`,
    )
  }
  if (typeof scenario.countsTowardNativeCoverage !== 'boolean') {
    errors.push('countsTowardNativeCoverage must be a boolean')
  }
  if (!scenario.host || typeof scenario.host !== 'object' || !isNonEmptyString(scenario.host.kind)) {
    errors.push('host must be an object with non-empty kind')
  }
  if (scenario.monitorProtocolVersion !== CURRENT_MONITOR_PROTOCOL_VERSION) {
    errors.push(
      `monitorProtocolVersion must be ${JSON.stringify(CURRENT_MONITOR_PROTOCOL_VERSION)}, got ${JSON.stringify(scenario.monitorProtocolVersion)}`,
    )
  }
  if (!isNonEmptyString(scenario.vendorMonitorCommit) || !HEX_COMMIT_PATTERN.test(scenario.vendorMonitorCommit)) {
    errors.push(
      `vendorMonitorCommit must be a valid git commit SHA matching bundled agent-monitor, got ${JSON.stringify(scenario.vendorMonitorCommit)}`,
    )
  }
  if (!Array.isArray(scenario.checkLocations) || scenario.checkLocations.length === 0) {
    errors.push('checkLocations must be a non-empty array')
  } else {
    for (const loc of scenario.checkLocations) {
      if (!VALID_CHECK_LOCATIONS.includes(loc)) {
        errors.push(`Invalid checkLocation ${JSON.stringify(loc)}; expected one of [${VALID_CHECK_LOCATIONS.join(', ')}]`)
      }
    }
  }

  // Enforce strict native coverage separation:
  // UI presets NEVER count toward native adapter coverage and NEVER claim adapter_translation.
  if (scenario.entryMethod === 'ui_preset') {
    if (scenario.countsTowardNativeCoverage === true) {
      errors.push('ui_preset scenarios MUST set countsTowardNativeCoverage=false (never counted as native adapter coverage)')
    }
    if (Array.isArray(scenario.checkLocations) && scenario.checkLocations.includes('adapter_translation')) {
      errors.push('ui_preset scenarios MUST NOT declare adapter_translation in checkLocations')
    }
  }
  if (scenario.entryMethod === 'protocol' && scenario.countsTowardNativeCoverage === true) {
    errors.push('protocol-only scenarios MUST set countsTowardNativeCoverage=false (only native adapter replay counts)')
  }

  if (!isNonEmptyString(scenario.baseTime) || Number.isNaN(Date.parse(scenario.baseTime))) {
    errors.push(`baseTime must be a valid ISO-8601 date-time, got ${JSON.stringify(scenario.baseTime)}`)
  }

  if (!Array.isArray(scenario.initialSessions) || scenario.initialSessions.length === 0) {
    errors.push('initialSessions must be a non-empty array')
  } else {
    for (const [idx, sess] of scenario.initialSessions.entries()) {
      if (!sess || !isNonEmptyString(sess.sessionId) || !isNonEmptyString(sess.instanceId) || !isNonEmptyString(sess.harness)) {
        errors.push(`initialSessions[${idx}] requires non-empty sessionId, instanceId, and harness`)
      }
    }
  }

  const declaredTurnIds = new Set()
  if (!Array.isArray(scenario.turns)) {
    errors.push('turns must be an array')
  } else {
    for (const [idx, turn] of scenario.turns.entries()) {
      if (!turn || !isNonEmptyString(turn.turnId) || !isNonEmptyString(turn.sessionId)) {
        errors.push(`turns[${idx}] requires non-empty turnId and sessionId`)
        continue
      }
      if (!Number.isInteger(turn.turnGeneration) || turn.turnGeneration < 1) {
        errors.push(`turns[${idx}] requires integer turnGeneration >= 1`)
      }
      if (declaredTurnIds.has(turn.turnId)) {
        errors.push(`Duplicate turnId ${JSON.stringify(turn.turnId)} in turns`)
      }
      declaredTurnIds.add(turn.turnId)
    }
  }

  const seenStepIds = new Set()
  if (!Array.isArray(scenario.steps) || scenario.steps.length === 0) {
    errors.push('steps must be a non-empty array')
  } else {
    for (const [idx, step] of scenario.steps.entries()) {
      if (!step || !isNonEmptyString(step.stepId)) {
        errors.push(`steps[${idx}] requires non-empty stepId`)
        continue
      }
      if (seenStepIds.has(step.stepId)) {
        errors.push(`Duplicate stepId ${JSON.stringify(step.stepId)}`)
      }
      seenStepIds.add(step.stepId)

      if (!VALID_CHECK_LOCATIONS.includes(step.checkLocation)) {
        errors.push(
          `steps[${idx}] (${step.stepId}) has invalid checkLocation ${JSON.stringify(step.checkLocation)}`,
        )
      }
      if (step.turnId !== undefined && step.turnId !== null) {
        if (!declaredTurnIds.has(step.turnId)) {
          errors.push(`steps[${idx}] (${step.stepId}) references undeclared turnId ${JSON.stringify(step.turnId)}`)
        }
      }
      if (step.advanceMs !== undefined && (!Number.isInteger(step.advanceMs) || step.advanceMs < 0)) {
        errors.push(`steps[${idx}] (${step.stepId}) advanceMs must be a non-negative integer`)
      }
    }
  }

  return errors
}

export async function loadScenario(filePath) {
  const raw = await readFile(filePath, 'utf8')
  const parsed = JSON.parse(raw)
  const expectedId = basename(filePath, '.json')
  if (parsed?.scenarioId !== expectedId) {
    throw new Error(
      `Scenario file ${filePath} has scenarioId=${JSON.stringify(parsed?.scenarioId)}, expected ${JSON.stringify(expectedId)}`,
    )
  }
  const errors = validateScenario(parsed)
  if (errors.length > 0) {
    throw new Error(`Invalid scenario ${filePath}:\n  - ${errors.join('\n  - ')}`)
  }
  return {
    ...parsed,
    _filePath: filePath,
  }
}

export async function listScenarios({
  cwd = process.cwd(),
  scenariosDir = DEFAULT_SCENARIOS_DIR,
} = {}) {
  const absDir = join(cwd, scenariosDir)
  let entries
  try {
    entries = await readdir(absDir, { withFileTypes: true })
  } catch (error) {
    if (error?.code === 'ENOENT') return []
    throw error
  }
  const files = entries
    .filter(e => e.isFile() && e.name.endsWith('.json') && e.name !== 'schema.json')
    .map(e => e.name)
    .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0))

  const scenarios = []
  for (const name of files) {
    scenarios.push(await loadScenario(join(absDir, name)))
  }
  return scenarios
}

export async function findScenarioById({
  cwd = process.cwd(),
  scenariosDir = DEFAULT_SCENARIOS_DIR,
  scenarioId,
}) {
  if (!isNonEmptyString(scenarioId) || !SCENARIO_ID_PATTERN.test(scenarioId)) {
    return null
  }
  const filePath = join(cwd, scenariosDir, `${scenarioId}.json`)
  try {
    return await loadScenario(filePath)
  } catch (error) {
    if (error?.code === 'ENOENT') return null
    throw error
  }
}

export function summarizeScenarioCoverage(scenarios) {
  const byCheckLocation = {
    protocol_reduction: [],
    adapter_translation: [],
    host_action: [],
  }
  const nativeAdapterScenarios = []
  const protocolOnlyScenarios = []
  const uiPresetScenarios = []

  for (const s of scenarios ?? []) {
    const locs = Array.isArray(s.checkLocations) ? s.checkLocations : []
    for (const loc of VALID_CHECK_LOCATIONS) {
      if (locs.includes(loc)) {
        byCheckLocation[loc].push(s.scenarioId)
      }
    }
    if (s.entryMethod === 'ui_preset') {
      uiPresetScenarios.push(s.scenarioId)
    } else if (
      s.countsTowardNativeCoverage === true &&
      NATIVE_ADAPTER_ENTRY_METHODS.has(s.entryMethod) &&
      locs.includes('adapter_translation')
    ) {
      nativeAdapterScenarios.push(s.scenarioId)
    } else {
      protocolOnlyScenarios.push(s.scenarioId)
    }
  }

  return {
    totalScenarios: (scenarios ?? []).length,
    byCheckLocation,
    nativeAdapterScenarios,
    protocolOnlyScenarios,
    uiPresetScenarios,
  }
}
