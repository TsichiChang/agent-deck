import assert from 'node:assert/strict'
import { readFileSync, readdirSync } from 'node:fs'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  assertScenarioProtocolReplay,
  replayScenarioInMonitor,
} from './scenario-replay.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const scenariosDir = join(repoRoot, 'Tests/Scenarios')

function discoverScenarioSpecsSync() {
  const names = readdirSync(scenariosDir)
    .filter(name => name.endsWith('.json') && name !== 'schema.json')
    .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0))
  return names.map(name => {
    const filePath = join(scenariosDir, name)
    const spec = JSON.parse(readFileSync(filePath, 'utf8'))
    return { filePath, spec }
  })
}

const discoveredScenarios = discoverScenarioSpecsSync()

for (const { spec } of discoveredScenarios) {
  if (spec.countsTowardNativeCoverage === true) {
    continue
  }
  if (!Array.isArray(spec.checkLocations) || !spec.checkLocations.includes('protocol_reduction')) {
    continue
  }
  test(`scenario[${spec.scenarioId}] protocol_reduction: ${spec.title}`, () => {
    const result = assertScenarioProtocolReplay(spec)
    assert.equal(result.scenarioId, spec.scenarioId)
    assert.equal(result.failures.length, 0)
    assert.ok(result.steps.length === spec.steps.length)
  })
}

test('scenario[cross-turn-delayed-receipt] protocol replay is deterministic across repeated runs', () => {
  const entry = discoveredScenarios.find(s => s.spec.scenarioId === 'cross-turn-delayed-receipt')
  assert.ok(entry, 'cross-turn-delayed-receipt scenario must exist')
  const first = replayScenarioInMonitor(entry.spec)
  const second = replayScenarioInMonitor(entry.spec)
  assert.deepEqual(first.failures, [])
  assert.deepEqual(second.failures, [])
  assert.deepEqual(first.steps, second.steps)
})

test('scenario protocol replay failure diagnostics pinpoint scenario, step, turnId, and checkLocation', () => {
  const entry = discoveredScenarios.find(s => s.spec.scenarioId === 'cross-turn-delayed-receipt')
  assert.ok(entry)
  const mutated = structuredClone(entry.spec)
  const step = mutated.steps.find(s => s.stepId === 'turn-2-complete')
  assert.ok(step)
  step.expect.protocol.aggregatedState = 'error'

  assert.throws(
    () => assertScenarioProtocolReplay(mutated),
    error => {
      assert.match(error.message, /\[scenario:\s*cross-turn-delayed-receipt\]/)
      assert.match(error.message, /\[step:\s*turn-2-complete\]/)
      assert.match(error.message, /\[turn:\s*turn-2\]/)
      assert.match(error.message, /\[checkLocation:\s*protocol_reduction\]/)
      assert.match(error.message, /expected.*error/i)
      assert.match(error.message, /actual.*finished/i)
      return true
    },
  )
})
