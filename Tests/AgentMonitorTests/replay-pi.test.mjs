import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import piExtension, { observePiSession } from '../../Vendor/agent-monitor/src/adapters/pi.js'
import { createPiObserver } from '../../Vendor/agent-monitor/src/adapters/pi/observer.js'
import { MonitorCore } from '../../Vendor/agent-monitor/src/core.js'
import { encodeFrame } from '../../Vendor/agent-monitor/src/wire.js'
import { validateScenario } from '../../scripts/testing/scenario-registry.mjs'
import {
  assertScenarioProtocolReplay,
  replayScenarioInMonitor,
  verifyPiExtensionEntry,
} from './scenario-replay.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const scenariosDir = join(repoRoot, 'Tests/Scenarios')

function loadScenarioJson(scenarioId) {
  return JSON.parse(readFileSync(join(scenariosDir, `${scenarioId}.json`), 'utf8'))
}

test('scenario[pi-extension-retry-success] drives real Pi extension adapter from session_start through auto-retry to final success', () => {
  const scenario = loadScenarioJson('pi-extension-retry-success')
  const result = assertScenarioProtocolReplay(scenario)

  assert.equal(result.scenarioId, 'pi-extension-retry-success')
  assert.equal(result.entryMethod, 'extension')
  assert.equal(result.failures.length, 0)

  const entryCheck = verifyPiExtensionEntry(result, {
    expectedSessionIds: ['pi:42001:pi-sess-retry-ok'],
  })
  assert.equal(entryCheck.ok, true, entryCheck.failures.map(f => f.message).join('\n'))
  assert.equal(entryCheck.entryMethod, 'extension')
})

test('scenario[pi-extension-retry-success] extension entry check FAILS when process or session appears without extension signal', () => {
  // 1) Process/session exists in a non-extension poller snapshot with ZERO extension signals
  const processOnlyScenario = {
    schemaVersion: 1,
    scenarioId: 'pi-process-without-extension-signal',
    title: 'Process-only Pi session without extension signal must fail extension entry check',
    harness: 'pi',
    entryMethod: 'extension',
    countsTowardNativeCoverage: true,
    host: { kind: 'tmux', paneId: '%99', workspacePath: '/Users/dev/agent-deck', supportsJump: true },
    monitorProtocolVersion: '1.0',
    vendorMonitorCommit: '3df06e970eecd981a85c44679e4353ae334a83a5',
    checkLocations: ['adapter_translation', 'protocol_reduction'],
    baseTime: '2026-12-21T09:05:00.000Z',
    initialSessions: [
      {
        sessionId: 'pi:42999:pi-sess-no-ext',
        instanceId: 'pi:42999:pi-sess-no-ext',
        harness: 'pi',
        title: 'Uninstrumented Pi Process',
        cwd: '/Users/dev/agent-deck',
        adapterId: 'pi-poller-scan:42999',
        sourceKind: 'poller',
      },
    ],
    turns: [],
    steps: [
      {
        stepId: 'process-only-snapshot',
        turnId: null,
        checkLocation: 'adapter_translation',
        description: 'Bare process/session appears without Pi extension signal',
        advanceMs: 0,
        protocolEvents: [
          {
            type: 'state.snapshot',
            instance_id: 'pi:42999:pi-sess-no-ext',
            adapter_id: 'pi-poller-scan:42999',
            source_kind: 'poller',
            payload: {
              lifecycle: 'alive',
              primary_state: 'idle',
              reason: 'initialized',
              process: { pid: 42999, started_at: '2026-12-21T09:00:00.000Z', shared: false },
            },
          },
        ],
      },
    ],
  }

  const processOnlyResult = replayScenarioInMonitor(processOnlyScenario)
  const check = verifyPiExtensionEntry(processOnlyResult, {
    expectedSessionIds: ['pi:42999:pi-sess-no-ext'],
  })
  assert.equal(check.ok, false, 'Bare process/session without extension signal MUST fail extension entry check')
  assert.ok(check.failures.length > 0)
  assert.match(check.failures[0].message, /\[entry:\s*extension\]/)
  assert.match(check.failures[0].message, /\[scenario:\s*pi-process-without-extension-signal\]/)
  assert.match(check.failures[0].message, /\[step:/)

  // 2) Real createPiObserver receiving agent_start WITHOUT session_start emits zero events & zero snapshots
  const observer = createPiObserver({
    pid: 42999,
    sessionId: 'pi-sess-no-start',
    mode: 'tui',
    hasUI: true,
    cwd: '/Users/dev/agent-deck',
    process: { pid: 42999, started_at: '2026-12-21T09:00:00.000Z', shared: false },
  })
  assert.deepEqual(observer.observe({ type: 'agent_start' }), [])
  assert.deepEqual(observer.observe({ type: 'agent_settled', aborted: false }), [])
  assert.deepEqual(observer.snapshots(), [])
})

test('scenario[pi-extension-retry-failure-and-loss] verifies retry final failure, duplicate non-notify, and observation loss between retries vs confirmed turn', () => {
  const scenario = loadScenarioJson('pi-extension-retry-failure-and-loss')
  const result = assertScenarioProtocolReplay(scenario)

  assert.equal(result.scenarioId, 'pi-extension-retry-failure-and-loss')
  assert.equal(result.entryMethod, 'extension')
  assert.equal(result.countsTowardNativeCoverage, true)
  assert.equal(result.failures.length, 0)

  const entryCheck = verifyPiExtensionEntry(result, {
    expectedSessionIds: [
      'pi:42002:pi-sess-retry-fail',
      'pi:42003:pi-sess-confirmed-loss',
    ],
  })
  assert.equal(entryCheck.ok, true, entryCheck.failures.map(f => f.message).join('\n'))
})

test('pi extension retry cancellation settles as turn.interrupted (idle/user_interrupted) without completion reminder', () => {
  const observer = createPiObserver({
    pid: 42010,
    sessionId: 'pi-sess-retry-cancel',
    mode: 'tui',
    hasUI: true,
    cwd: '/Users/dev/agent-deck',
    process: { pid: 42010, started_at: '2026-12-21T09:00:00.000Z', shared: false },
  })
  const core = new MonitorCore({ now: () => Date.parse('2026-12-21T09:10:00.000Z') })
  let seq = 0
  const ingest = events => {
    for (const ev of events) {
      const encoded = encodeFrame({
        protocol_version: '1.0',
        event_id: `cancel-${++seq}`,
        adapter_id: observer.source.adapter_id,
        harness: observer.source.harness,
        source_kind: observer.source.source_kind,
        occurred_at: '2026-12-21T09:10:00.000Z',
        seq,
        type: ev.type,
        instance_id: ev.instance_id,
        payload: ev.payload,
      })
      assert.ok(encoded)
      core.ingest(JSON.parse(encoded), 'conn:cancel')
    }
  }

  ingest(observer.observe({ type: 'session_start', reason: 'startup', isIdle: true, hasPendingMessages: false }))
  ingest(observer.observe({ type: 'agent_start' }))
  assert.deepEqual(observer.observe({
    type: 'agent_end',
    messages: [{ role: 'assistant', stopReason: 'error', content: [] }],
  }), [])
  ingest(observer.observe({ type: 'auto_retry_start', attempt: 1, delayMs: 1000 }))
  ingest(observer.observe({ type: 'auto_retry_end', attempt: 1, success: false, finalError: 'Retry cancelled' }))
  const settled = observer.observe({ type: 'agent_settled', aborted: false })
  assert.deepEqual(settled.map(e => e.type), ['turn.interrupted'])
  ingest(settled)

  const session = core.snapshot().sessions[0]
  assert.equal(session.aggregated_state, 'idle')
  assert.equal(session.root_state, 'idle')
  assert.equal(session.root_reason, 'user_interrupted')
})

test('pi extension unobservable signals boundary tests verify no-guessing behavior across all declared blind spots', () => {
  // 1) transient_retry blind spot in plain TUI extension: agent_end without auto_retry_* does NOT guess finished or error
  const tuiObserver = createPiObserver({
    pid: 42020,
    sessionId: 'pi-sess-blindspots',
    mode: 'tui',
    hasUI: true,
    cwd: '/Users/dev/agent-deck',
    process: { pid: 42020, started_at: '2026-12-21T09:00:00.000Z', shared: false },
  })
  assert.ok(tuiObserver.defaultBlindSpots.includes('transient_retry'))
  assert.ok(tuiObserver.defaultBlindSpots.includes('approval_state'))
  assert.ok(tuiObserver.defaultBlindSpots.includes('user_question'))
  assert.ok(tuiObserver.defaultBlindSpots.includes('subagent_topology'))
  assert.ok(tuiObserver.defaultBlindSpots.includes('background_tasks'))

  tuiObserver.observe({ type: 'session_start', reason: 'startup', isIdle: true, hasPendingMessages: false })
  tuiObserver.observe({ type: 'agent_start' })
  assert.deepEqual(
    tuiObserver.observe({
      type: 'agent_end',
      messages: [{ role: 'assistant', stopReason: 'stop', content: [{ type: 'text', text: 'Intermediate output' }] }],
    }),
    [],
    'agent_end alone MUST NOT guess finished before agent_settled',
  )
  assert.equal(tuiObserver.snapshots()[0].payload.primary_state, 'working')
  assert.equal(tuiObserver.snapshots()[0].payload.reason, 'running')

  // 2) approval_state / user_question: unknown dialog kind ignored; ui_prompt_end emits resolution=unknown (no guessing)
  assert.deepEqual(tuiObserver.observe({ type: 'ui_prompt_start', kind: 'toast' }), [])
  const opened = tuiObserver.observe({ type: 'ui_prompt_start', kind: 'select' })
  assert.equal(opened.length, 1)
  assert.equal(opened[0].payload.kind, 'user_question')
  const closed = tuiObserver.observe({ type: 'ui_prompt_end' })
  assert.equal(closed.length, 1)
  assert.equal(closed[0].payload.resolution, 'unknown')

  // 3) hasUI=false: ui_prompt_start MUST NOT guess waiting_input
  const headlessObserver = createPiObserver({
    pid: 42021,
    sessionId: 'pi-sess-headless',
    mode: 'tui',
    hasUI: false,
    cwd: '/Users/dev/agent-deck',
    process: { pid: 42021, started_at: '2026-12-21T09:00:00.000Z', shared: true },
  })
  assert.ok(headlessObserver.defaultBlindSpots.includes('process_liveness'))
  headlessObserver.observe({ type: 'session_start', reason: 'startup', isIdle: true, hasPendingMessages: false })
  headlessObserver.observe({ type: 'agent_start' })
  assert.deepEqual(headlessObserver.observe({ type: 'ui_prompt_start', kind: 'confirm' }), [])

  // 4) subagent_topology: invalid link_confidence MUST NOT guess topology
  assert.deepEqual(
    tuiObserver.observe({ type: 'topology', parent_instance_id: 'pi:1:parent', link_confidence: 'guessed' }),
    [],
  )

  // 5) background_tasks: unawaited/non-finite/missing-id tasks ignored without guessing
  assert.deepEqual(
    tuiObserver.observe({
      type: 'background_tasks',
      tasks: [{ id: 'bg-1', finite: false, awaited: true }],
    }),
    [],
  )
  assert.deepEqual(
    tuiObserver.observe({
      type: 'background_tasks',
      tasks: [{ finite: true, awaited: true }],
    }),
    [],
  )

  // 6) process_liveness: crash_log in extension mode MUST NOT guess crashed
  assert.deepEqual(
    tuiObserver.observe({
      type: 'crash_log',
      processGone: true,
      sessionFile: '/Users/dev/.pi/session.jsonl',
      startedAt: '2026-12-21T09:00:00.000Z',
      endedAt: '2026-12-21T09:10:00.000Z',
      records: [{ sessionFile: '/Users/dev/.pi/session.jsonl', timestamp: '2026-12-21T09:05:00.000Z', kind: 'fatal_error' }],
    }),
    [],
  )

  // 7) reload without previous state MUST report inferred idle + turn_boundary blind spot (NEVER guess finished)
  const reloadObserver = createPiObserver({
    pid: 42022,
    sessionId: 'pi-sess-reload-noguess',
    mode: 'tui',
    hasUI: true,
    cwd: '/Users/dev/agent-deck',
    process: { pid: 42022, started_at: '2026-12-21T09:00:00.000Z', shared: false },
  })
  const [reloadSnap] = reloadObserver.observe({
    type: 'session_start',
    reason: 'reload',
    isIdle: true,
    hasPendingMessages: false,
  })
  assert.equal(reloadSnap.type, 'state.snapshot')
  assert.equal(reloadSnap.payload.primary_state, 'idle')
  assert.equal(reloadSnap.payload.reason, 'unknown')
  assert.equal(reloadSnap.payload.confidence, 'inferred')
  assert.ok(reloadSnap.payload.blind_spots.includes('turn_boundary'))
})

test('real piExtension(pi) registers native lifecycle hooks and observePiSession guards native extension events', () => {
  const registered = new Map()
  const mockPi = {
    on(type, handler) {
      registered.set(type, handler)
      return () => registered.delete(type)
    },
  }
  const previousDisabled = process.env.AGENT_MONITOR_DISABLED
  delete process.env.AGENT_MONITOR_DISABLED
  try {
    piExtension(mockPi)
  } finally {
    if (previousDisabled !== undefined) process.env.AGENT_MONITOR_DISABLED = previousDisabled
  }

  for (const requiredEvent of [
    'session_start',
    'session_shutdown',
    'agent_start',
    'agent_end',
    'agent_settled',
    'tool_execution_start',
    'tool_execution_end',
    'ui_prompt_start',
    'ui_prompt_end',
  ]) {
    assert.ok(registered.has(requiredEvent), `Expected piExtension to subscribe to ${requiredEvent}`)
  }

  // observePiSession MUST ignore native extension events (single owner) and unknown sessions
  assert.equal(observePiSession('non-existent-session', { type: 'agent_start' }), undefined)
  assert.equal(observePiSession('non-existent-session', { type: 'auto_retry_start', attempt: 1 }), undefined)
})

test('scenario[pi-extension-retry-success] and scenario[pi-extension-retry-failure-and-loss] are deterministic across repeated runs', () => {
  function stripEphemeralBlockerIds(steps) {
    return steps.map(step => ({
      stepId: step.stepId,
      turnId: step.turnId,
      checkLocation: step.checkLocation,
      timestampMs: step.timestampMs,
      timestampIso: step.timestampIso,
      hadProtocolEvents: step.hadProtocolEvents,
      emittedNativeTypes: step.emittedNativeTypes,
      sessions: step.snapshot.sessions.map(s => ({
        session_id: s.session_id,
        aggregated_state: s.aggregated_state,
        root_state: s.root_state,
        root_reason: s.root_reason,
        updated_at: s.updated_at,
        instances: s.instances.map(i => ({
          instance_id: i.instance_id,
          primary_state: i.primary_state,
          reason: i.reason,
          lifecycle: i.lifecycle,
          turn_generation: i.turn_generation,
          blind_spots: i.blind_spots,
          blockerKinds: i.pending_blockers.map(b => b.kind),
        })),
      })),
    }))
  }

  for (const scenarioId of ['pi-extension-retry-success', 'pi-extension-retry-failure-and-loss']) {
    const spec = loadScenarioJson(scenarioId)
    const first = replayScenarioInMonitor(spec)
    const second = replayScenarioInMonitor(spec)
    assert.deepEqual(first.failures, [])
    assert.deepEqual(second.failures, [])
    assert.deepEqual(stripEphemeralBlockerIds(first.steps), stripEphemeralBlockerIds(second.steps))
  }
})

test('scenario[pi-extension-retry-success] failure diagnostics pinpoint entry point, scenario, step, turn, and checkLocation', () => {
  const mutated = structuredClone(loadScenarioJson('pi-extension-retry-success'))
  const step = mutated.steps.find(s => s.stepId === 'turn-1-attempt-1-agent-end-no-premature-reminder')
  assert.ok(step)
  step.expect.protocol.aggregatedState = 'finished'

  assert.throws(
    () => assertScenarioProtocolReplay(mutated),
    error => {
      assert.match(error.message, /\[entry:\s*extension\]/)
      assert.match(error.message, /\[scenario:\s*pi-extension-retry-success\]/)
      assert.match(error.message, /\[step:\s*turn-1-attempt-1-agent-end-no-premature-reminder\]/)
      assert.match(error.message, /\[turn:\s*turn-1\]/)
      assert.match(error.message, /\[checkLocation:\s*adapter_translation\]/)
      return true
    },
  )
})

test('declarative Pi coverage manifest Tests/Scenarios/declarations/pi.json declares extension entry, observable states, boundaries, unobservable signals, and valid native scenarios', () => {
  const declarationPath = join(scenariosDir, 'declarations', 'pi.json')
  const decl = JSON.parse(readFileSync(declarationPath, 'utf8'))

  assert.equal(decl.schemaVersion, 1)
  assert.equal(decl.harness, 'pi')
  assert.equal(decl.displayName, 'Pi')
  assert.ok(Array.isArray(decl.entryPoints) && decl.entryPoints.length >= 1)

  const extEntry = decl.entryPoints.find(e => e.entryMethod === 'extension')
  assert.ok(extEntry, 'Expected Pi declaration to include entryMethod="extension"')
  assert.equal(extEntry.countsTowardNativeCoverage, true)
  assert.equal(extEntry.requiresNativeSignal, true)
  assert.ok(Array.isArray(extEntry.scenarios) && extEntry.scenarios.length >= 2)

  // Verify every declared scenario exists, validates, and counts toward native coverage
  const scenarioById = new Map()
  for (const scenarioId of extEntry.scenarios) {
    const spec = loadScenarioJson(scenarioId)
    assert.deepEqual(validateScenario(spec), [], `Scenario ${scenarioId} failed validation`)
    assert.equal(spec.harness, 'pi')
    assert.equal(spec.entryMethod, 'extension')
    assert.equal(spec.countsTowardNativeCoverage, true)
    assert.ok(spec.checkLocations.includes('adapter_translation'))
    scenarioById.set(scenarioId, spec)
  }

  // Verify all 6 canonical states are declared and mapped to valid scenario + step IDs
  for (const state of ['idle', 'working', 'waiting_input', 'finished', 'error', 'stale']) {
    const stateDecl = extEntry.observableStates?.[state]
    assert.ok(stateDecl, `Missing observableStates.${state} in declarations/pi.json`)
    assert.equal(stateDecl.observable, true)
    assert.ok(Array.isArray(stateDecl.scenarios) && stateDecl.scenarios.length > 0)
    for (const ref of stateDecl.scenarios) {
      const spec = scenarioById.get(ref.scenarioId)
      assert.ok(spec, `observableStates.${state} references undeclared scenario ${ref.scenarioId}`)
      const stepIds = new Set(spec.steps.map(s => s.stepId))
      for (const stepId of ref.stepIds ?? []) {
        assert.ok(stepIds.has(stepId), `observableStates.${state} references unknown stepId ${stepId} in ${ref.scenarioId}`)
      }
    }
  }

  // Verify key boundary scenarios cover all #94 requirements
  const boundaryIds = new Set((extEntry.keyBoundaryScenarios ?? []).map(b => b.id))
  for (const requiredBoundary of [
    'extension_entry_requires_signal',
    'agent_end_does_not_prematurely_notify_during_retry',
    'retry_final_success_notifies_once',
    'retry_final_failure_reports_error',
    'retry_cancelled_reports_interrupted',
    'duplicate_signals_do_not_renotify',
    'observation_loss_between_retries_never_infers_success',
    'observation_loss_after_confirmed_turn_retains_confirmed_state',
  ]) {
    assert.ok(boundaryIds.has(requiredBoundary), `Missing keyBoundaryScenarios entry: ${requiredBoundary}`)
  }

  // Verify unobservable signals declare blind spots + no-guessing assertions
  const unobsIds = new Set((extEntry.unobservableSignals ?? []).map(u => u.id))
  for (const requiredBlindSpot of [
    'transient_retry',
    'approval_state',
    'user_question',
    'subagent_topology',
    'background_tasks',
    'process_liveness',
  ]) {
    assert.ok(unobsIds.has(requiredBlindSpot), `Missing unobservableSignals entry: ${requiredBlindSpot}`)
  }
  for (const item of extEntry.unobservableSignals ?? []) {
    assert.ok(typeof item.noGuessingAssertion === 'string' && item.noGuessingAssertion.length > 0)
    assert.ok(
      (Array.isArray(item.scenarioIds) && item.scenarioIds.length > 0) ||
      (Array.isArray(item.testCases) && item.testCases.length > 0),
      `Unobservable signal ${item.id} must reference at least one boundary scenario or test case`,
    )
  }
})
