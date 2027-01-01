import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  CURRENT_MONITOR_PROTOCOL_VERSION,
  CURRENT_VENDOR_MONITOR_COMMIT,
  NATIVE_ADAPTER_ENTRY_METHODS,
  VALID_ENTRY_METHODS,
  validateScenario,
} from '../../scripts/testing/scenario-registry.mjs'
import {
  assertCodexNativeReplay,
  replayCodexNativeScenario,
} from './codex-native-replay.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const scenariosDir = join(repoRoot, 'Tests/Scenarios')
const declarationsPath = join(scenariosDir, 'declarations/codex.json')

function loadCodexScenario(scenarioId) {
  return JSON.parse(readFileSync(join(scenariosDir, `${scenarioId}.json`), 'utf8'))
}

test('codex coverage manifest declares all three independent entry points with observable states, boundaries, and unobservable signals', () => {
  assert.ok(VALID_ENTRY_METHODS.includes('t3_host_correlation'), 't3_host_correlation must be a valid entryMethod')
  assert.ok(NATIVE_ADAPTER_ENTRY_METHODS.has('t3_host_correlation'), 't3_host_correlation must count toward native coverage')

  const raw = readFileSync(declarationsPath, 'utf8')
  const manifest = JSON.parse(raw)

  assert.equal(manifest.schemaVersion, 1)
  assert.equal(manifest.harness, 'codex')
  assert.equal(manifest.monitorProtocolVersion, CURRENT_MONITOR_PROTOCOL_VERSION)
  assert.equal(manifest.vendorMonitorCommit, CURRENT_VENDOR_MONITOR_COMMIT)

  assert.ok(Array.isArray(manifest.entryPoints), 'entryPoints must be an array')
  const entryIds = manifest.entryPoints.map(ep => ep.entryMethod)
  assert.deepEqual(entryIds, ['hook', 'disk_scan', 't3_host_correlation'])

  for (const ep of manifest.entryPoints) {
    assert.equal(ep.countsTowardNativeCoverage, true, `${ep.entryMethod} must count toward native coverage`)
    assert.ok(Array.isArray(ep.scenarioIds) && ep.scenarioIds.length >= 1, `${ep.entryMethod} must reference scenarioIds`)
    assert.ok(Array.isArray(ep.observableStates) && ep.observableStates.length >= 3, `${ep.entryMethod} must declare observableStates`)
    assert.ok(Array.isArray(ep.keyBoundaryScenarios) && ep.keyBoundaryScenarios.length >= 3, `${ep.entryMethod} must declare keyBoundaryScenarios`)
    assert.ok(Array.isArray(ep.unobservableSignals) && ep.unobservableSignals.length >= 2, `${ep.entryMethod} must declare unobservableSignals`)
    for (const sig of ep.unobservableSignals) {
      assert.ok(typeof sig.signal === 'string' && sig.signal.length > 0)
      assert.ok(typeof sig.noGuessingAssertion === 'string' && sig.noGuessingAssertion.length > 0)
      assert.ok(typeof sig.scenarioId === 'string' && ep.scenarioIds.includes(sig.scenarioId))
      assert.ok(typeof sig.stepId === 'string' && sig.stepId.length > 0)
    }
  }
})

test('scenario[codex-hook-native] adapter_translation + protocol_reduction via real codex.js hook()', async () => {
  const scenario = loadCodexScenario('codex-hook-native')
  assert.deepEqual(validateScenario(scenario), [])
  assert.equal(scenario.entryMethod, 'hook')
  assert.equal(scenario.countsTowardNativeCoverage, true)

  const result = await assertCodexNativeReplay(scenario)
  assert.equal(result.scenarioId, 'codex-hook-native')
  assert.equal(result.entryPoint, 'hook')
  assert.deepEqual(result.failures, [])
  assert.equal(result.steps.length, scenario.steps.length)
  assert.ok(result.observedSourceKinds.includes('hook'))
})

test('scenario[codex-disk-scan-native] adapter_translation + protocol_reduction via real createFastCodexScanner + codex/scan.js', async () => {
  const scenario = loadCodexScenario('codex-disk-scan-native')
  assert.deepEqual(validateScenario(scenario), [])
  assert.equal(scenario.entryMethod, 'disk_scan')
  assert.equal(scenario.countsTowardNativeCoverage, true)

  const result = await assertCodexNativeReplay(scenario)
  assert.equal(result.scenarioId, 'codex-disk-scan-native')
  assert.equal(result.entryPoint, 'disk_scan')
  assert.deepEqual(result.failures, [])
  assert.equal(result.steps.length, scenario.steps.length)
  assert.ok(result.observedSourceKinds.includes('poller'))
  assert.ok(result.observedSourceKinds.includes('hook'), 'multi-signal dedup step exercises hook alongside disk_scan')
})

test('scenario[codex-t3-question-observation-loss] adapter_translation + protocol_reduction via real codex daemon + hook + disk_scan', async () => {
  const scenario = loadCodexScenario('codex-t3-question-observation-loss')
  assert.deepEqual(validateScenario(scenario), [])
  assert.equal(scenario.entryMethod, 't3_host_correlation')
  assert.equal(scenario.countsTowardNativeCoverage, true)

  const result = await assertCodexNativeReplay(scenario)
  assert.equal(result.scenarioId, 'codex-t3-question-observation-loss')
  assert.equal(result.entryPoint, 't3_host_correlation')
  assert.deepEqual(result.failures, [])
  assert.equal(result.steps.length, scenario.steps.length)
  assert.ok(result.observedSourceKinds.includes('daemon'))
  assert.ok(result.observedSourceKinds.includes('hook'))
  assert.ok(result.observedSourceKinds.includes('poller'))
})

test('codex coverage manifest references valid scenarios, existing stepIds, and zero personal paths or secrets', () => {
  const manifest = JSON.parse(readFileSync(declarationsPath, 'utf8'))
  const personalPathPattern = /\/Users\/(?!dev\/)[A-Za-z0-9._-]+|sk-[A-Za-z0-9]{16,}|ghp_[A-Za-z0-9]{16,}/

  for (const ep of manifest.entryPoints) {
    for (const scenarioId of ep.scenarioIds) {
      const raw = readFileSync(join(scenariosDir, `${scenarioId}.json`), 'utf8')
      assert.doesNotMatch(raw, personalPathPattern, `${scenarioId}.json must not contain personal paths or secrets`)
      const scenario = JSON.parse(raw)
      assert.deepEqual(validateScenario(scenario), [])
      assert.equal(scenario.harness, 'codex')
      assert.equal(scenario.entryMethod, ep.entryMethod)
      assert.equal(scenario.countsTowardNativeCoverage, true)
      assert.ok(scenario.checkLocations.includes('adapter_translation'))
      assert.ok(scenario.checkLocations.includes('protocol_reduction'))
      assert.ok(scenario.checkLocations.includes('host_action'))

      const stepIds = new Set(scenario.steps.map(s => s.stepId))
      for (const st of ep.observableStates) {
        if (st.scenarioId === scenarioId) {
          for (const sid of st.stepIds) {
            assert.ok(stepIds.has(sid), `${ep.entryMethod} observableState ${st.state} references missing stepId ${sid}`)
          }
        }
      }
      for (const b of ep.keyBoundaryScenarios) {
        if (b.scenarioId === scenarioId) {
          assert.ok(stepIds.has(b.stepId), `${ep.entryMethod} boundary ${b.id} references missing stepId ${b.stepId}`)
        }
      }
      for (const u of ep.unobservableSignals) {
        if (u.scenarioId === scenarioId) {
          assert.ok(stepIds.has(u.stepId), `${ep.entryMethod} unobservableSignal ${u.signal} references missing stepId ${u.stepId}`)
        }
      }
    }
  }
})

test('codex native replay is deterministic across repeated runs for all three entry points', async () => {
  for (const scenarioId of [
    'codex-hook-native',
    'codex-disk-scan-native',
    'codex-t3-question-observation-loss',
  ]) {
    const scenario = loadCodexScenario(scenarioId)
    const first = await replayCodexNativeScenario(scenario)
    const second = await replayCodexNativeScenario(scenario)
    assert.deepEqual(first.failures, [])
    assert.deepEqual(second.failures, [])
    assert.deepEqual(first.steps, second.steps, `${scenarioId} replay must be deterministic`)
  }
})

test('codex native replay failure diagnostics pinpoint entryPoint, scenario, step, turn, and checkLocation', async () => {
  const scenario = loadCodexScenario('codex-t3-question-observation-loss')
  const mutated = structuredClone(scenario)
  const step = mutated.steps.find(s => s.stepId === 't3-turn-1-auto-retry-no-premature-complete')
  assert.ok(step)
  step.expect.protocol.aggregatedState = 'finished'

  await assert.rejects(
    () => assertCodexNativeReplay(mutated),
    error => {
      assert.match(error.message, /\[entryPoint:\s*t3_host_correlation\]/)
      assert.match(error.message, /\[scenario:\s*codex-t3-question-observation-loss\]/)
      assert.match(error.message, /\[step:\s*t3-turn-1-auto-retry-no-premature-complete\]/)
      assert.match(error.message, /\[turn:\s*turn-1\]/)
      assert.match(error.message, /\[checkLocation:\s*protocol_reduction\]/)
      return true
    },
  )

  const hookScenario = loadCodexScenario('codex-hook-native')
  const mutatedHook = structuredClone(hookScenario)
  const hookStep = mutatedHook.steps.find(s => s.stepId === 'hook-turn-1-blocked-stop')
  assert.ok(hookStep)
  hookStep.expect.adapter.emittedCount = 1

  await assert.rejects(
    () => assertCodexNativeReplay(mutatedHook),
    error => {
      assert.match(error.message, /\[entryPoint:\s*hook\]/)
      assert.match(error.message, /\[scenario:\s*codex-hook-native\]/)
      assert.match(error.message, /\[step:\s*hook-turn-1-blocked-stop\]/)
      assert.match(error.message, /\[turn:\s*turn-1\]/)
      assert.match(error.message, /\[checkLocation:\s*adapter_translation\]/)
      return true
    },
  )
})



