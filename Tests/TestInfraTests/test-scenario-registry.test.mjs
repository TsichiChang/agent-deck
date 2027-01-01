import assert from 'node:assert/strict'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  VALID_CHECK_LOCATIONS,
  VALID_ENTRY_METHODS,
  listScenarios,
  loadScenario,
  summarizeScenarioCoverage,
  validateScenario,
} from '../../scripts/testing/scenario-registry.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))

test('scenario registry validates required metadata, checkLocations, and ui_preset native coverage rules', () => {
  assert.deepEqual(VALID_CHECK_LOCATIONS, [
    'protocol_reduction',
    'adapter_translation',
    'host_action',
  ])
  assert.ok(VALID_ENTRY_METHODS.includes('protocol'))
  assert.ok(VALID_ENTRY_METHODS.includes('ui_preset'))
  assert.ok(VALID_ENTRY_METHODS.includes('hook'))

  const validProtocolScenario = {
    schemaVersion: 1,
    scenarioId: 'sample-protocol',
    title: 'Sample protocol replay',
    harness: 'codex',
    entryMethod: 'protocol',
    countsTowardNativeCoverage: false,
    host: {
      kind: 'codexDesktop',
      workspacePath: '/Users/dev/agent-deck',
      nativeSessionId: 'sample-1',
    },
    monitorProtocolVersion: '1.0',
    vendorMonitorCommit: '3df06e970eecd981a85c44679e4353ae334a83a5',
    checkLocations: ['protocol_reduction', 'host_action'],
    baseTime: '2026-12-21T07:00:00.000Z',
    initialSessions: [
      {
        sessionId: 'codex:sample-1',
        instanceId: 'codex:sample-1',
        harness: 'codex',
        title: 'Sample Session',
        cwd: '/Users/dev/agent-deck',
        adapterId: 'codex-protocol-replay',
        sourceKind: 'daemon',
      },
    ],
    turns: [
      {
        turnId: 'turn-1',
        sessionId: 'codex:sample-1',
        turnGeneration: 1,
      },
    ],
    steps: [
      {
        stepId: 'step-1',
        turnId: 'turn-1',
        checkLocation: 'protocol_reduction',
        description: 'Start session and turn',
        advanceMs: 0,
        protocolEvents: [
          {
            type: 'instance.started',
            instance_id: 'codex:sample-1',
            payload: { initial_reason: 'initialized' },
          },
        ],
        expect: {
          protocol: {
            sessionId: 'codex:sample-1',
            aggregatedState: 'idle',
          },
        },
      },
    ],
  }

  assert.deepEqual(validateScenario(validProtocolScenario), [])

  // UI preset MUST NOT count toward native adapter coverage or claim adapter_translation
  const badUiPreset = {
    ...validProtocolScenario,
    scenarioId: 'bad-ui-preset',
    entryMethod: 'ui_preset',
    countsTowardNativeCoverage: true,
    checkLocations: ['adapter_translation', 'host_action'],
  }
  const uiPresetErrors = validateScenario(badUiPreset)
  assert.ok(uiPresetErrors.some(e => /ui_preset/i.test(e) && /native/i.test(e)))
  assert.ok(uiPresetErrors.some(e => /ui_preset/i.test(e) && /adapter_translation/i.test(e)))

  // Invalid checkLocation and undeclared turnId must be caught
  const badStep = {
    ...validProtocolScenario,
    steps: [
      {
        ...validProtocolScenario.steps[0],
        turnId: 'turn-999',
        checkLocation: 'unknown_location',
      },
    ],
  }
  const stepErrors = validateScenario(badStep)
  assert.ok(stepErrors.some(e => /checkLocation/i.test(e)))
  assert.ok(stepErrors.some(e => /turn-999/i.test(e)))
})

test('summarizeScenarioCoverage separates protocol_reduction, adapter_translation, host_action and excludes ui_preset from native coverage', () => {
  const summary = summarizeScenarioCoverage([
    {
      scenarioId: 'cross-turn-delayed-receipt',
      harness: 'codex',
      entryMethod: 'protocol',
      countsTowardNativeCoverage: false,
      checkLocations: ['protocol_reduction', 'host_action'],
    },
    {
      scenarioId: 'claude-hook-native',
      harness: 'claude',
      entryMethod: 'hook',
      countsTowardNativeCoverage: true,
      checkLocations: ['adapter_translation', 'protocol_reduction', 'host_action'],
    },
    {
      scenarioId: 'dashboard-ui-preset',
      harness: 'codex',
      entryMethod: 'ui_preset',
      countsTowardNativeCoverage: false,
      checkLocations: ['host_action'],
    },
  ])

  assert.deepEqual(summary.byCheckLocation.protocol_reduction, [
    'cross-turn-delayed-receipt',
    'claude-hook-native',
  ])
  assert.deepEqual(summary.byCheckLocation.adapter_translation, ['claude-hook-native'])
  assert.deepEqual(summary.byCheckLocation.host_action, [
    'cross-turn-delayed-receipt',
    'claude-hook-native',
    'dashboard-ui-preset',
  ])
  assert.deepEqual(summary.nativeAdapterScenarios, ['claude-hook-native'])
  assert.deepEqual(summary.uiPresetScenarios, ['dashboard-ui-preset'])
  assert.ok(!summary.nativeAdapterScenarios.includes('dashboard-ui-preset'))
})

test('loadScenario rejects mismatched filename vs scenarioId and listScenarios loads bundled P3 scenarios', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-scenario-reg-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  const mismatchedFile = join(dir, 'wrong-name.json')
  await writeFile(mismatchedFile, JSON.stringify({
    schemaVersion: 1,
    scenarioId: 'different-id',
    title: 'Mismatch',
    harness: 'codex',
    entryMethod: 'protocol',
    countsTowardNativeCoverage: false,
    host: { kind: 'codexDesktop' },
    monitorProtocolVersion: '1.0',
    vendorMonitorCommit: '3df06e970eecd981a85c44679e4353ae334a83a5',
    checkLocations: ['protocol_reduction'],
    baseTime: '2026-12-21T07:00:00.000Z',
    initialSessions: [{ sessionId: 'codex:1', instanceId: 'codex:1', harness: 'codex' }],
    turns: [{ turnId: 't1', sessionId: 'codex:1', turnGeneration: 1 }],
    steps: [{ stepId: 's1', turnId: 't1', checkLocation: 'protocol_reduction', description: 'init' }],
  }), 'utf8')

  await assert.rejects(() => loadScenario(mismatchedFile), /scenarioId/i)

  const bundled = await listScenarios({ cwd: repoRoot })
  const ids = bundled.map(s => s.scenarioId)
  assert.ok(ids.includes('cross-turn-delayed-receipt'), `Expected cross-turn-delayed-receipt in ${ids}`)
  assert.ok(ids.includes('core-lifecycle-transitions'), `Expected core-lifecycle-transitions in ${ids}`)
  for (const scenario of bundled) {
    assert.deepEqual(validateScenario(scenario), [], `Scenario ${scenario.scenarioId} failed validation`)
  }
})
