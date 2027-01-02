import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { validateScenario } from '../../scripts/testing/scenario-registry.mjs'
import {
  assertScenarioProtocolReplay,
  replayScenarioInMonitor,
} from './scenario-replay.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const declarationPath = join(repoRoot, 'Tests/Scenarios/declarations/hermes.json')
const scenariosDir = join(repoRoot, 'Tests/Scenarios')

function loadJson(filePath) {
  return JSON.parse(readFileSync(filePath, 'utf8'))
}

test('hermes declaration manifest declares interactive_terminal_plugin observable states, boundaries, and unobservable approval_state', () => {
  const manifest = loadJson(declarationPath)
  assert.equal(manifest.schemaVersion, 1)
  assert.equal(manifest.harness, 'hermes')
  assert.equal(manifest.monitorProtocolVersion, '1.0')
  assert.ok(Array.isArray(manifest.entryPoints) && manifest.entryPoints.length === 1)

  const entry = manifest.entryPoints[0]
  assert.equal(entry.entryPointId, 'interactive_terminal_plugin')
  assert.equal(entry.entryMethod, 'plugin')
  assert.equal(entry.countsTowardNativeCoverage, true)
  assert.equal(entry.adapterModule, 'Vendor/agent-monitor/src/adapters/hermes.py')

  for (const state of ['idle', 'working', 'waiting_input', 'finished', 'error', 'stale']) {
    assert.equal(entry.observableStates?.[state]?.supported, true, `Expected observable state ${state}`)
    assert.ok(
      Array.isArray(entry.observableStates?.[state]?.scenarioIds) &&
        entry.observableStates[state].scenarioIds.length > 0,
      `Expected scenarioIds for observable state ${state}`,
    )
  }

  assert.equal(entry.unobservableSignals?.approval_state?.blindSpotCode, 'approval_state')
  assert.match(entry.unobservableSignals?.approval_state?.noGuessRule ?? '', /permission_approval|waiting_input/i)
  assert.ok(
    Array.isArray(entry.unobservableSignals?.approval_state?.scenarioIds) &&
      entry.unobservableSignals.approval_state.scenarioIds.includes('hermes-terminal-plugin-native'),
  )

  for (const boundary of [
    'clarify_wait_and_restore',
    'long_wait_no_approval_guess',
    'subagent_delegation_and_blocking',
    'non_interactive_and_cron_filtered',
    'duplicate_events_and_reconnect',
    'monitoring_loss_and_recovery',
  ]) {
    assert.ok(entry.keyBoundaries?.[boundary], `Missing keyBoundary ${boundary}`)
    assert.ok(
      Array.isArray(entry.keyBoundaries[boundary].scenarioIds) &&
        entry.keyBoundaries[boundary].scenarioIds.length > 0,
      `Expected scenarioIds for keyBoundary ${boundary}`,
    )
  }

  assert.ok(entry.scenarioIds.includes('hermes-terminal-plugin-native'))
  assert.ok(entry.scenarioIds.includes('hermes-clarify-subagent-non-interactive'))
})

test('scenario[hermes-terminal-plugin-native] drives real bundled hermes.py adapter through lifecycle, clarify, long-wait no-guess, error, reconnect, and stale', () => {
  const scenario = loadJson(join(scenariosDir, 'hermes-terminal-plugin-native.json'))
  assert.deepEqual(validateScenario(scenario), [])
  assert.equal(scenario.harness, 'hermes')
  assert.equal(scenario.entryMethod, 'plugin')
  assert.equal(scenario.entryPointId, 'interactive_terminal_plugin')
  assert.equal(scenario.countsTowardNativeCoverage, true)
  assert.ok(scenario.checkLocations.includes('adapter_translation'))

  const result = assertScenarioProtocolReplay(scenario)
  assert.equal(result.failures.length, 0)
  assert.equal(result.nativeAdapterEvidence?.adapterModule, 'Vendor/agent-monitor/src/adapters/hermes.py')
  assert.ok(result.nativeAdapterEvidence?.framesEmitted > 0, 'Expected real frames emitted by bundled hermes.py')
  assert.ok(result.nativeAdapterEvidence?.reconnectCount >= 1, 'Expected real UDS reconnect sync batch')

  const longWaitStep = result.steps.find(s => s.stepId === 'tool-long-wait-stays-working')
  assert.ok(longWaitStep)
  const longWaitSession = longWaitStep.snapshot.sessions.find(s => s.session_id === 'hermes:hm-native-1')
  assert.equal(longWaitSession.aggregated_state, 'working')
  assert.equal(longWaitSession.root_reason, 'running')
  assert.deepEqual(longWaitSession.instances[0].pending_blockers, [])
  assert.ok(longWaitSession.instances[0].blind_spots.includes('approval_state'))
})

test('scenario[hermes-clarify-subagent-non-interactive] verifies subagent ownership/blocking, zero independent subagent cards, cron/non-interactive filtering, and reconnect dedup', () => {
  const scenario = loadJson(join(scenariosDir, 'hermes-clarify-subagent-non-interactive.json'))
  assert.deepEqual(validateScenario(scenario), [])
  assert.equal(scenario.harness, 'hermes')
  assert.equal(scenario.entryMethod, 'plugin')
  assert.equal(scenario.entryPointId, 'interactive_terminal_plugin')
  assert.equal(scenario.countsTowardNativeCoverage, true)
  assert.ok(scenario.checkLocations.includes('adapter_translation'))

  const result = assertScenarioProtocolReplay(scenario)
  assert.equal(result.failures.length, 0)
  assert.equal(result.nativeAdapterEvidence?.adapterModule, 'Vendor/agent-monitor/src/adapters/hermes.py')
  assert.ok(result.nativeAdapterEvidence?.framesEmitted > 0)
  assert.ok(result.nativeAdapterEvidence?.reconnectCount >= 1)

  const probes = result.nativeAdapterEvidence?.nonInteractiveProbes ?? []
  assert.ok(probes.length >= 10, `Expected >= 10 non-interactive/cron probes, got ${probes.length}`)
  for (const probe of probes) {
    assert.equal(probe.hooksRegistered, 0, `Non-interactive probe ${probe.id} must register 0 hooks`)
    assert.equal(probe.framesEmitted, 0, `Non-interactive probe ${probe.id} must emit 0 frames`)
  }

  const subagentStopStep = result.steps.find(s => s.stepId === 'subagent-stopped-no-independent-card')
  assert.ok(subagentStopStep)
  assert.deepEqual(
    subagentStopStep.snapshot.sessions.map(s => s.session_id).sort(),
    ['hermes:hm-alpha', 'hermes:hm-beta'],
  )
})

test('hermes native plugin replay is deterministic across repeated runs', () => {
  for (const scenarioId of [
    'hermes-terminal-plugin-native',
    'hermes-clarify-subagent-non-interactive',
  ]) {
    const scenario = loadJson(join(scenariosDir, `${scenarioId}.json`))
    const first = replayScenarioInMonitor(scenario)
    const second = replayScenarioInMonitor(scenario)
    assert.deepEqual(first.failures, [])
    assert.deepEqual(second.failures, [])
    assert.deepEqual(first.steps, second.steps)
  }
})

test('hermes native replay failure report pinpoints entry point, scenario, step, turn, and checkLocation', () => {
  const scenario = loadJson(join(scenariosDir, 'hermes-terminal-plugin-native.json'))
  const mutated = structuredClone(scenario)
  const step = mutated.steps.find(s => s.stepId === 'tool-long-wait-stays-working')
  assert.ok(step)
  step.expect.protocol.aggregatedState = 'waiting_input'

  assert.throws(
    () => assertScenarioProtocolReplay(mutated),
    error => {
      assert.match(error.message, /\[entry:\s*hermes:interactive_terminal_plugin\]/)
      assert.match(error.message, /\[scenario:\s*hermes-terminal-plugin-native\]/)
      assert.match(error.message, /\[step:\s*tool-long-wait-stays-working\]/)
      assert.match(error.message, /\[turn:\s*hm-t1\]/)
      assert.match(error.message, /\[checkLocation:\s*adapter_translation\]/)
      assert.match(error.message, /expected.*waiting_input/i)
      assert.match(error.message, /actual.*working/i)
      return true
    },
  )
})
