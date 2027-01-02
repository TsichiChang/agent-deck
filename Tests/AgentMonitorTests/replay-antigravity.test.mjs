import assert from 'node:assert/strict'
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { MonitorCore } from '../../Vendor/agent-monitor/src/core.js'
import { validReadModel } from '../../Vendor/agent-monitor/src/schema.js'
import { encodeFrame } from '../../Vendor/agent-monitor/src/wire.js'
import * as agyAdapter from '../../Vendor/agent-monitor/src/adapters/agy.js'
import { createT3AgyScanner } from '../../Vendor/agent-monitor/agentdeck-t3-agy.mjs'
import {
  createDarwinHarnessProbe,
  createFastAgyScanner,
} from '../../Vendor/agent-monitor/agentdeck-fast-scanners.mjs'
import { validateScenario } from '../../scripts/testing/scenario-registry.mjs'
import { assertScenarioProtocolReplay } from './scenario-replay.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const scenariosDir = join(repoRoot, 'Tests/Scenarios')
const declarationPath = join(scenariosDir, 'declarations/antigravity.json')

function loadJson(filePath) {
  return JSON.parse(readFileSync(filePath, 'utf8'))
}

function loadScenarioFile(scenarioId) {
  return loadJson(join(scenariosDir, `${scenarioId}.json`))
}

function formatEntryDiagnostic({ entryPoint, scenarioId, stepId, turnId, checkLocation }) {
  return `[entry: ${entryPoint}] [scenario: ${scenarioId}] [step: ${stepId}] [turn: ${turnId ?? 'none'}] [checkLocation: ${checkLocation}]`
}

/**
 * Verifies that a set of captured protocol frames carries authentic provenance
 * for the specified Antigravity entry point (preventing another entry point's
 * signal from masking a missing entry).
 */
function assertEntryProvenance(entryPoint, frames) {
  assert.ok(frames.length > 0, `[entry: ${entryPoint}] expected at least one translated protocol frame`)
  if (entryPoint === 'hook') {
    const hasHookSource = frames.some(
      f => f.source_kind === 'hook' && typeof f.adapter_id === 'string' && f.adapter_id.startsWith('agy-hook'),
    )
    assert.ok(
      hasHookSource,
      '[entry: hook] missing authentic hook provenance (source_kind="hook", adapter_id^="agy-hook"); another entry point cannot mask missing hook',
    )
    const hasHookAuthoritativeTurnEnd = frames.some(
      f => f.source_kind === 'hook' && f.type === 'turn.ended' && f.payload?.skip_classifier === true,
    )
    assert.ok(
      hasHookAuthoritativeTurnEnd,
      '[entry: hook] missing hook-emitted turn.ended(skip_classifier=true); status_bar or scan cannot substitute for hook turn completion',
    )
    return
  }
  if (entryPoint === 'status_bar') {
    const hasStatusLineSource = frames.some(
      f => f.source_kind === 'poller' && f.adapter_id === 'agy-statusline',
    )
    assert.ok(
      hasStatusLineSource,
      '[entry: status_bar] missing authentic status_bar provenance (source_kind="poller", adapter_id="agy-statusline"); hook or scan cannot mask missing status_bar',
    )
    const hasPermissionApproval = frames.some(
      f => f.adapter_id === 'agy-statusline'
        && f.type === 'state.snapshot'
        && f.payload?.primary_state === 'waiting_input'
        && f.payload?.reason === 'permission_approval',
    )
    assert.ok(
      hasPermissionApproval,
      '[entry: status_bar] missing status_bar-observed permission_approval waiting_input signal; hook/scan cannot observe approval_state',
    )
    return
  }
  if (entryPoint === 'standalone_client_scan') {
    const hasStandalonePoller = frames.some(
      f => f.source_kind === 'poller' && f.adapter_id === 'agy-watch-standalone',
    )
    assert.ok(
      hasStandalonePoller,
      '[entry: standalone_client_scan] missing authentic standalone_client_scan provenance (source_kind="poller", adapter_id="agy-watch-standalone"); hook, status_bar, or t3_profile_dir_scan cannot mask missing standalone_client_scan',
    )
    const hasSyncBatch = frames.some(
      f => f.adapter_id === 'agy-watch-standalone' && f.type === 'adapter.sync_end' && f.payload?.scope === 'full',
    )
    assert.ok(
      hasSyncBatch,
      '[entry: standalone_client_scan] missing full sync batch reconciliation from standalone client scanner',
    )
    return
  }
  if (entryPoint === 't3_profile_dir_scan') {
    const hasT3Poller = frames.some(
      f => f.source_kind === 'poller' && f.adapter_id === 'agy-watch-t3',
    )
    assert.ok(
      hasT3Poller,
      '[entry: t3_profile_dir_scan] missing authentic t3_profile_dir_scan provenance (source_kind="poller", adapter_id="agy-watch-t3"); standalone scan, hook, or status_bar cannot mask missing t3_profile_dir_scan',
    )
    const hasSyncBatch = frames.some(
      f => f.adapter_id === 'agy-watch-t3' && f.type === 'adapter.sync_end',
    )
    assert.ok(
      hasSyncBatch,
      '[entry: t3_profile_dir_scan] missing sync batch reconciliation from T3 profile dir scanner',
    )
    return
  }
  throw new Error(`Unsupported entryPoint: ${entryPoint}`)
}

/**
 * Wraps real agy.statusLine() messages the exact way Vendor/agent-monitor/bin/agent-monitor.js
 * frames statusline events before sending to MonitorCore.
 */
function frameAgyStatusLineMessages(messages, { occurredAt }) {
  return messages.map(msg => ({
    type: msg.type,
    instance_id: msg.instance_id,
    adapter_id: 'agy-statusline',
    harness: 'agy',
    source_kind: 'poller',
    occurred_at: occurredAt,
    payload: msg.payload ?? {},
  }))
}

/**
 * Wraps real agy.hook() messages the exact way Vendor/agent-monitor/bin/agent-monitor.js
 * and Vendor/agent-monitor/src/transport.js frame them before sending to MonitorCore.
 */
function frameAgyHookMessages(messages, { baseAdapterId = 'agy-hook', occurredAt }) {
  const scope = messages[0]?.sourceScope
  const adapter_id = scope ? `${baseAdapterId}-${scope}` : baseAdapterId
  return messages.map(msg => ({
    type: msg.type,
    instance_id: msg.instance_id,
    adapter_id,
    harness: 'agy',
    source_kind: 'hook',
    occurred_at: occurredAt,
    payload: msg.payload ?? {},
  }))
}

function assertSnapshotExpectations({ entryPoint, scenarioId, step, snapshot }) {
  const expectProto = step.expect?.protocol
  if (!expectProto) return
  const prefix = formatEntryDiagnostic({
    entryPoint,
    scenarioId,
    stepId: step.stepId,
    turnId: step.turnId ?? null,
    checkLocation: step.checkLocation,
  })
  if (expectProto.sessionCount !== undefined) {
    assert.equal(snapshot.sessions.length, expectProto.sessionCount, `${prefix} sessionCount mismatch`)
  }
  if (!expectProto.sessionId) return
  const session = snapshot.sessions.find(s => s.session_id === expectProto.sessionId)
  assert.ok(session, `${prefix} missing session ${expectProto.sessionId}`)
  const root = session.instances.find(i => i.instance_id === session.root_instance_id) ?? session.instances[0]
  if (expectProto.aggregatedState !== undefined) {
    assert.equal(session.aggregated_state, expectProto.aggregatedState, `${prefix} aggregatedState mismatch`)
  }
  if (expectProto.rootState !== undefined) {
    assert.equal(session.root_state, expectProto.rootState, `${prefix} rootState mismatch`)
  }
  if (expectProto.rootReason !== undefined) {
    assert.equal(session.root_reason, expectProto.rootReason, `${prefix} rootReason mismatch`)
  }
  if (expectProto.lifecycle !== undefined) {
    assert.equal(root?.lifecycle, expectProto.lifecycle, `${prefix} lifecycle mismatch`)
  }
  if (expectProto.turnGeneration !== undefined) {
    assert.equal(root?.turn_generation, expectProto.turnGeneration, `${prefix} turnGeneration mismatch`)
  }
  if (expectProto.errorCode !== undefined) {
    assert.equal(root?.error_code ?? null, expectProto.errorCode, `${prefix} errorCode mismatch`)
  }
  if (expectProto.confidence !== undefined) {
    assert.equal(root?.confidence, expectProto.confidence, `${prefix} confidence mismatch`)
  }
  if (Array.isArray(expectProto.blindSpotsIncludes)) {
    for (const spot of expectProto.blindSpotsIncludes) {
      assert.ok(
        root?.blind_spots?.includes(spot),
        `${prefix} expected blind_spots to include ${spot}, actual: ${JSON.stringify(root?.blind_spots)}`,
      )
    }
  }
}

test('scenario[antigravity-hook-native] declaration manifest declares hook entry, observable states, boundaries, and unobservable signals', () => {
  const manifest = loadJson(declarationPath)
  assert.equal(manifest.harness, 'agy')
  assert.equal(manifest.displayName, 'Antigravity')
  assert.equal(manifest.monitorProtocolVersion, '1.0')
  const hookEntry = manifest.entryPoints.find(e => e.entryId === 'hook')
  assert.ok(hookEntry, 'Manifest must declare hook entry point')
  assert.equal(hookEntry.entryMethod, 'hook')
  assert.equal(hookEntry.scenarioId, 'antigravity-hook-native')
  assert.equal(hookEntry.countsTowardNativeCoverage, true)
  for (const state of ['idle', 'working', 'waiting_input', 'finished', 'error', 'stale']) {
    assert.ok(
      hookEntry.observableStates.some(s => s.state === state),
      `hook entry must declare observable state ${state}`,
    )
  }
  for (const gap of ['approval_state', 'subagent_topology', 'transient_retry', 'background_tasks', 'process_liveness']) {
    assert.ok(
      hookEntry.unobservableSignals.some(u => u.signal === gap),
      `hook entry must declare unobservable signal ${gap}`,
    )
  }
  assert.ok(hookEntry.entryMissingControl, 'hook entry must declare entryMissingControl')
})

test('scenario[antigravity-hook-native] drives real agy.hook() + neutralResult() into MonitorCore across all states, Stop boundaries, and no-guessing gaps', () => {
  const scenario = loadScenarioFile('antigravity-hook-native')
  assert.deepEqual(validateScenario(scenario), [])
  assert.equal(scenario.harness, 'agy')
  assert.equal(scenario.entryMethod, 'hook')
  assert.equal(scenario.countsTowardNativeCoverage, true)
  assert.ok(scenario.checkLocations.includes('adapter_translation'))

  const baseMs = Date.parse(scenario.baseTime)
  let virtualNow = baseMs
  const core = new MonitorCore({ now: () => virtualNow })
  const emittedFrames = []

  for (const step of scenario.steps) {
    if (typeof step.advanceMs === 'number' && step.advanceMs > 0) {
      virtualNow += step.advanceMs
      core.tick()
    }

    if (step.nativeHookInput) {
      const neutral = agyAdapter.neutralResult(step.nativeHookInput)
      if (step.expectedNeutralResult !== undefined) {
        assert.deepEqual(neutral, step.expectedNeutralResult, `neutralResult mismatch at ${step.stepId}`)
      }
      const messages = agyAdapter.hook(step.nativeHookInput)
      const occurredAt = new Date(virtualNow).toISOString()
      const framed = frameAgyHookMessages(messages, { occurredAt })

      // Verify zero drift between real adapter output and scenario's protocolEvents
      const expectedProtoEvents = Array.isArray(step.protocolEvents) ? step.protocolEvents : []
      assert.equal(
        framed.length,
        expectedProtoEvents.length,
        `Step ${step.stepId}: real agy.hook() emitted ${framed.length} event(s), scenario declared ${expectedProtoEvents.length}`,
      )
      for (let i = 0; i < framed.length; i += 1) {
        const actual = framed[i]
        const declared = expectedProtoEvents[i]
        assert.equal(actual.type, declared.type, `Step ${step.stepId}[${i}] type mismatch`)
        assert.equal(actual.instance_id, declared.instance_id, `Step ${step.stepId}[${i}] instance_id mismatch`)
        assert.equal(actual.adapter_id, declared.adapter_id ?? 'agy-hook', `Step ${step.stepId}[${i}] adapter_id mismatch`)
        assert.equal(actual.source_kind, declared.source_kind ?? 'hook', `Step ${step.stepId}[${i}] source_kind mismatch`)
        assert.deepEqual(actual.payload, declared.payload, `Step ${step.stepId}[${i}] payload mismatch`)

        const wire = encodeFrame({
          protocol_version: '1.0',
          event_id: `real-hook:${step.stepId}:${i}`,
          ...actual,
        })
        assert.ok(wire, `Step ${step.stepId}[${i}] failed v1 wire encoding`)
        core.ingest(JSON.parse(wire), `conn:${step.stepId}:${i}`)
        emittedFrames.push(actual)
      }
    }

    const snapshot = core.snapshot()
    assert.equal(validReadModel(snapshot), true, `Step ${step.stepId} invalid read-model`)
    assertSnapshotExpectations({
      entryPoint: 'hook',
      scenarioId: scenario.scenarioId,
      step,
      snapshot,
    })
  }

  assertEntryProvenance('hook', emittedFrames)

  // Also confirm standard protocol replay passes cleanly
  const replay = assertScenarioProtocolReplay(scenario)
  assert.equal(replay.failures.length, 0)
})

test('scenario[antigravity-hook-native] entry-missing control: status_bar signals alone CANNOT satisfy hook entry check', () => {
  const statusBarMessages = agyAdapter.statusLine({
    conversation_id: 'conv-hook-1',
    agent_state: 'working',
    tool_confirmation_pending: false,
    cwd: '/Users/dev/agy-project',
  })
  const idleMessages = agyAdapter.statusLine({
    conversation_id: 'conv-hook-1',
    agent_state: 'idle',
    tool_confirmation_pending: false,
    cwd: '/Users/dev/agy-project',
  })
  const foreignFrames = [...statusBarMessages, ...idleMessages].map(msg => ({
    type: msg.type,
    instance_id: msg.instance_id,
    adapter_id: 'agy-statusline',
    harness: 'agy',
    source_kind: 'poller',
    occurred_at: '2026-12-21T09:00:00.000Z',
    payload: msg.payload,
  }))

  assert.throws(
    () => assertEntryProvenance('hook', foreignFrames),
    /missing authentic hook provenance/i,
  )
})

test('scenario[antigravity-hook-native] Stop with active linked subagent retains working state until subagent completes', () => {
  const baseMs = Date.parse('2026-12-21T09:30:00.000Z')
  let nowMs = baseMs
  const core = new MonitorCore({ now: () => nowMs })
  let eventSeq = 0
  const ingestReal = (adapterId, sourceKind, messages) => {
    for (const msg of messages) {
      const wire = encodeFrame({
        protocol_version: '1.0',
        event_id: `sub-stop-${++eventSeq}`,
        adapter_id: adapterId,
        harness: 'agy',
        source_kind: sourceKind,
        occurred_at: new Date(nowMs).toISOString(),
        type: msg.type,
        instance_id: msg.instance_id,
        payload: msg.payload ?? {},
      })
      assert.ok(wire)
      core.ingest(JSON.parse(wire), `conn:${adapterId}:${eventSeq}`)
    }
  }

  ingestReal('agy-hook', 'hook', agyAdapter.hook({
    hookEventName: 'SessionStart',
    conversationId: 'parent-1',
    cwd: '/Users/dev/agy-project',
  }))
  nowMs += 1000
  ingestReal('agy-hook', 'hook', agyAdapter.hook({
    hookEventName: 'PreInvocation',
    conversationId: 'parent-1',
    invocationNum: 0,
  }))
  nowMs += 1000
  // Linked active child subagent observed via scan/topology
  ingestReal('agy-watch-standalone', 'poller', [{
    type: 'state.snapshot',
    instance_id: 'agy:child-1',
    payload: {
      primary_state: 'working',
      reason: 'running',
      lifecycle: 'alive',
      confidence: 'inferred',
      topology: {
        parent_instance_id: 'agy:parent-1',
        link_confidence: 'explicit',
        participation: 'participant',
      },
    },
  }])

  // Root receives Stop(NO_TOOL_CALL, fullyIdle: true) while child-1 is STILL working!
  nowMs += 2000
  ingestReal('agy-hook', 'hook', agyAdapter.hook({
    hookEventName: 'Stop',
    conversationId: 'parent-1',
    terminationReason: 'NO_TOOL_CALL',
    fullyIdle: true,
  }))
  const whileChildWorking = core.snapshot().sessions.find(s => s.session_id === 'agy:parent-1')
  assert.ok(whileChildWorking)
  assert.equal(whileChildWorking.root_state, 'finished')
  assert.equal(
    whileChildWorking.aggregated_state,
    'working',
    'Session MUST retain working state while child task is still executing',
  )

  // Now child-1 finishes -> session transitions to finished / turn_completed
  nowMs += 3000
  ingestReal('agy-watch-standalone', 'poller', [{
    type: 'state.snapshot',
    instance_id: 'agy:child-1',
    payload: {
      primary_state: 'finished',
      reason: 'turn_completed',
      lifecycle: 'alive',
      confidence: 'inferred',
      topology: {
        parent_instance_id: 'agy:parent-1',
        link_confidence: 'explicit',
        participation: 'participant',
      },
    },
  }])
  const afterChildDone = core.snapshot().sessions.find(s => s.session_id === 'agy:parent-1')
  assert.equal(afterChildDone.aggregated_state, 'finished')
  assert.equal(afterChildDone.root_reason, 'turn_completed')
})

test('scenario[antigravity-status-bar-native] declaration manifest declares status_bar entry, observable states, and unobservable turn_boundary/finished/error signals', () => {
  const manifest = loadJson(declarationPath)
  const entry = manifest.entryPoints.find(e => e.entryId === 'status_bar')
  assert.ok(entry, 'Manifest must declare status_bar entry point')
  assert.equal(entry.entryMethod, 'status_bar')
  assert.equal(entry.scenarioId, 'antigravity-status-bar-native')
  assert.equal(entry.countsTowardNativeCoverage, true)
  for (const state of ['idle', 'working', 'waiting_input', 'stale']) {
    assert.ok(
      entry.observableStates.some(s => s.state === state),
      `status_bar entry must declare observable state ${state}`,
    )
  }
  for (const gap of ['turn_boundary', 'user_question', 'subagent_topology', 'transient_retry', 'background_tasks', 'process_liveness']) {
    assert.ok(
      entry.unobservableSignals.some(u => u.signal === gap),
      `status_bar entry must declare unobservable signal ${gap}`,
    )
  }
  assert.ok(entry.entryMissingControl, 'status_bar entry must declare entryMissingControl')
})

test('scenario[antigravity-status-bar-native] drives real agy.statusLine() into MonitorCore, observes permission_approval, and never guesses finished or error', () => {
  const scenario = loadScenarioFile('antigravity-status-bar-native')
  assert.deepEqual(validateScenario(scenario), [])
  assert.equal(scenario.harness, 'agy')
  assert.equal(scenario.entryMethod, 'status_bar')
  assert.equal(scenario.countsTowardNativeCoverage, true)
  assert.ok(scenario.checkLocations.includes('adapter_translation'))

  // Sanity boundary: missing both conversation_id and session_id emits nothing
  assert.deepEqual(agyAdapter.statusLine({ agent_state: 'working' }), [])

  const baseMs = Date.parse(scenario.baseTime)
  let virtualNow = baseMs
  const core = new MonitorCore({ now: () => virtualNow })
  const emittedFrames = []

  for (const step of scenario.steps) {
    if (typeof step.advanceMs === 'number' && step.advanceMs > 0) {
      virtualNow += step.advanceMs
      core.tick()
    }

    if (step.nativeStatusLineInput) {
      const messages = agyAdapter.statusLine(step.nativeStatusLineInput)
      const occurredAt = new Date(virtualNow).toISOString()
      const framed = frameAgyStatusLineMessages(messages, { occurredAt })

      const expectedProtoEvents = Array.isArray(step.protocolEvents) ? step.protocolEvents : []
      assert.equal(
        framed.length,
        expectedProtoEvents.length,
        `Step ${step.stepId}: real agy.statusLine() emitted ${framed.length} event(s), scenario declared ${expectedProtoEvents.length}`,
      )
      for (let i = 0; i < framed.length; i += 1) {
        const actual = framed[i]
        const declared = expectedProtoEvents[i]
        assert.equal(actual.type, declared.type, `Step ${step.stepId}[${i}] type mismatch`)
        assert.equal(actual.instance_id, declared.instance_id, `Step ${step.stepId}[${i}] instance_id mismatch`)
        assert.equal(actual.adapter_id, declared.adapter_id ?? 'agy-statusline', `Step ${step.stepId}[${i}] adapter_id mismatch`)
        assert.equal(actual.source_kind, declared.source_kind ?? 'poller', `Step ${step.stepId}[${i}] source_kind mismatch`)
        assert.deepEqual(actual.payload, declared.payload, `Step ${step.stepId}[${i}] payload mismatch`)

        const wire = encodeFrame({
          protocol_version: '1.0',
          event_id: `real-statusline:${step.stepId}:${i}`,
          ...actual,
        })
        assert.ok(wire, `Step ${step.stepId}[${i}] failed v1 wire encoding`)
        core.ingest(JSON.parse(wire), `conn:statusline:${step.stepId}:${i}`)
        emittedFrames.push(actual)
      }
    }

    const snapshot = core.snapshot()
    assert.equal(validReadModel(snapshot), true, `Step ${step.stepId} invalid read-model`)
    assertSnapshotExpectations({
      entryPoint: 'status_bar',
      scenarioId: scenario.scenarioId,
      step,
      snapshot,
    })
  }

  assertEntryProvenance('status_bar', emittedFrames)

  const replay = assertScenarioProtocolReplay(scenario)
  assert.equal(replay.failures.length, 0)
})

function populateAgySummaryDb(dbPath, rows) {
  const db = new DatabaseSync(dbPath)
  try {
    db.exec(`
      CREATE TABLE IF NOT EXISTS conversation_summaries (
        conversation_id TEXT PRIMARY KEY,
        parent_conversation_id TEXT,
        status TEXT,
        not_fully_idle INTEGER,
        killed INTEGER,
        last_modified_time TEXT,
        last_user_input_time TEXT,
        last_user_input_step_index INTEGER,
        step_count INTEGER
      );
      DELETE FROM conversation_summaries;
    `)
    const insert = db.prepare(`
      INSERT INTO conversation_summaries (
        conversation_id, parent_conversation_id, status, not_fully_idle, killed,
        last_modified_time, last_user_input_time, last_user_input_step_index, step_count
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
    `)
    for (const row of rows ?? []) {
      insert.run(
        row.conversation_id,
        row.parent_conversation_id ?? '',
        row.status,
        row.not_fully_idle ?? 0,
        row.killed ?? 0,
        row.last_modified_time ?? null,
        row.last_user_input_time ?? null,
        row.last_user_input_step_index ?? 0,
        row.step_count ?? 1,
      )
    }
  } finally {
    db.close()
  }
}

function writeAgyTranscripts(rootDir, transcripts = {}) {
  for (const [conversationId, lines] of Object.entries(transcripts)) {
    const logsDir = join(rootDir, 'brain', conversationId, '.system_generated', 'logs')
    mkdirSync(logsDir, { recursive: true })
    const content = lines.map(line => JSON.stringify(line)).join('\n') + '\n'
    writeFileSync(join(logsDir, 'transcript.jsonl'), content, 'utf8')
  }
}

function formatAgyConversationsList(entries) {
  if (!entries || entries.length === 0) {
    return 'No saved conversations found.\n'
  }
  const lines = [
    `Saved conversations: ${entries.length}`,
    'ID\tSIZE\tMODIFIED\tSTATUS\tTITLE',
  ]
  for (const item of entries) {
    lines.push(`${item.id}  12.4 KB  2026-12-21 11:00  ${item.status}  ${item.title ?? 'Task'}`)
  }
  return lines.join('\n') + '\n'
}

test('scenario[antigravity-status-bar-native] entry-missing control: hook signals alone CANNOT satisfy status_bar entry check', () => {
  const hookFrames = [
    ...frameAgyHookMessages(
      agyAdapter.hook({ hookEventName: 'PreToolUse', conversationId: 'conv-status-1', toolCall: { id: 'tc-1', name: 'run_command' } }),
      { occurredAt: '2026-12-21T10:00:00.000Z' },
    ),
    ...frameAgyHookMessages(
      agyAdapter.hook({ hookEventName: 'PreToolUse', conversationId: 'conv-status-1', toolCall: { id: 'q-1', name: 'ask_question' } }),
      { occurredAt: '2026-12-21T10:00:01.000Z' },
    ),
  ]

  assert.throws(
    () => assertEntryProvenance('status_bar', hookFrames),
    /missing authentic status_bar provenance/i,
  )
})

test('scenario[antigravity-client-scan-native] declaration manifest declares standalone_client_scan entry, observable states, boundaries, and unobservable signals', () => {
  const manifest = loadJson(declarationPath)
  const entry = manifest.entryPoints.find(e => e.entryId === 'standalone_client_scan')
  assert.ok(entry, 'Manifest must declare standalone_client_scan entry point')
  assert.equal(entry.entryMethod, 'disk_scan')
  assert.equal(entry.scenarioId, 'antigravity-client-scan-native')
  assert.equal(entry.countsTowardNativeCoverage, true)
  for (const state of ['idle', 'working', 'finished', 'error', 'stale']) {
    assert.ok(
      entry.observableStates.some(s => s.state === state),
      `standalone_client_scan entry must declare observable state ${state}`,
    )
  }
  for (const gap of ['approval_state', 'user_question', 'transient_retry', 'background_tasks', 'turn_boundary', 'process_liveness']) {
    assert.ok(
      entry.unobservableSignals.some(u => u.signal === gap),
      `standalone_client_scan entry must declare unobservable signal ${gap}`,
    )
  }
  assert.ok(entry.entryMissingControl, 'standalone_client_scan entry must declare entryMissingControl')
})

test('scenario[antigravity-client-scan-native] drives real agy.scan() over isolated SQLite + transcript.jsonl + CLI stub into MonitorCore', async t => {
  const scenario = loadScenarioFile('antigravity-client-scan-native')
  assert.deepEqual(validateScenario(scenario), [])
  assert.equal(scenario.harness, 'agy')
  assert.equal(scenario.entryMethod, 'disk_scan')
  assert.equal(scenario.countsTowardNativeCoverage, true)
  assert.ok(scenario.checkLocations.includes('adapter_translation'))

  const home = realpathSync(mkdtempSync('/tmp/ad-agy-client-scan-'))
  t.after(() => rmSync(home, { recursive: true, force: true }))
  const dataRoot = join(home, '.gemini', 'antigravity-cli')
  mkdirSync(dataRoot, { recursive: true })
  const dbPath = join(dataRoot, 'conversation_summaries.db')
  const listOutputFile = join(home, 'agy-list-output.txt')
  const agyStub = join(home, 'agy-stub.sh')
  writeFileSync(agyStub, `#!/bin/sh\ncat "${listOutputFile}"\n`, 'utf8')
  chmodSync(agyStub, 0o755)

  const baseMs = Date.parse(scenario.baseTime)
  let virtualNow = baseMs
  const core = new MonitorCore({ now: () => virtualNow })
  const emittedFrames = []
  let seq = 0
  const adapterId = 'agy-watch-standalone'
  const connId = 'conn:agy-watch-standalone'

  const ingestFrame = (frame, stepId, idx) => {
    const wire = encodeFrame({
      protocol_version: '1.0',
      event_id: `real-client-scan:${stepId}:${idx}`,
      adapter_id: adapterId,
      harness: 'agy',
      source_kind: 'poller',
      seq: ++seq,
      ...frame,
    })
    assert.ok(wire, `Step ${stepId}[${idx}] failed v1 wire encoding`)
    core.ingest(JSON.parse(wire), connId)
    emittedFrames.push({
      adapter_id: adapterId,
      harness: 'agy',
      source_kind: 'poller',
      ...frame,
    })
  }

  // Persistent poller handshake matching Vendor/agent-monitor/src/observe.js watch()
  ingestFrame({
    type: 'adapter.hello',
    occurred_at: new Date(virtualNow).toISOString(),
    payload: {
      connection_mode: 'persistent',
      adapter_epoch: 'epoch-client-scan-1',
    },
  }, 'bootstrap', 0)

  for (const step of scenario.steps) {
    if (typeof step.advanceMs === 'number' && step.advanceMs > 0) {
      virtualNow += step.advanceMs
      core.tick()
    }

    if (step.nativeClientScanInput) {
      const input = step.nativeClientScanInput
      writeFileSync(listOutputFile, formatAgyConversationsList(input.conversationsList), 'utf8')
      populateAgySummaryDb(dbPath, input.dbRows)
      writeAgyTranscripts(dataRoot, input.transcripts ?? {})

      const scanResult = await agyAdapter.scan({
        home,
        executable: agyStub,
      })
      assert.equal(scanResult.scope, 'full', `Step ${step.stepId} expected full scan scope`)

      const syncId = `sync-${step.stepId}`
      const reason = input.syncReason ?? 'resync'
      const occurredAt = new Date(virtualNow).toISOString()

      // Compare real agy.scan() snapshots against scenario's declared state.snapshot events
      const declaredSnapshots = (step.protocolEvents ?? []).filter(e => e.type === 'state.snapshot')
      assert.equal(
        scanResult.snapshots.length,
        declaredSnapshots.length,
        `Step ${step.stepId}: real agy.scan() returned ${scanResult.snapshots.length} snapshots, scenario declared ${declaredSnapshots.length}`,
      )

      ingestFrame({
        type: 'adapter.sync_start',
        occurred_at: occurredAt,
        payload: { sync_id: syncId, reason, scope: scanResult.scope },
      }, step.stepId, 0)

      for (let i = 0; i < scanResult.snapshots.length; i += 1) {
        const snap = scanResult.snapshots[i]
        const declared = declaredSnapshots[i]
        assert.equal(snap.instance_id, declared.instance_id, `Step ${step.stepId} snap[${i}] instance_id mismatch`)
        const { sync_id: _ignoredSyncId, ...declaredPayloadWithoutSync } = declared.payload
        assert.deepEqual(
          snap.payload,
          declaredPayloadWithoutSync,
          `Step ${step.stepId} snap[${i}] payload mismatch`,
        )

        ingestFrame({
          type: 'state.snapshot',
          instance_id: snap.instance_id,
          occurred_at: snap.occurred_at,
          payload: { ...snap.payload, sync_id: syncId },
        }, step.stepId, i + 1)
      }

      ingestFrame({
        type: 'adapter.sync_end',
        occurred_at: occurredAt,
        payload: {
          sync_id: syncId,
          reason,
          scope: scanResult.scope,
          snapshot_count: scanResult.snapshots.length,
        },
      }, step.stepId, scanResult.snapshots.length + 1)
    }

    const snapshot = core.snapshot()
    assert.equal(validReadModel(snapshot), true, `Step ${step.stepId} invalid read-model`)
    assertSnapshotExpectations({
      entryPoint: 'standalone_client_scan',
      scenarioId: scenario.scenarioId,
      step,
      snapshot,
    })
  }

  assertEntryProvenance('standalone_client_scan', emittedFrames)

  const replay = assertScenarioProtocolReplay(scenario)
  assert.equal(replay.failures.length, 0)
})

test('scenario[antigravity-client-scan-native] entry-missing control: T3 profile dir handles alone CANNOT trigger or leak into standalone client scan', async t => {
  const home = realpathSync(mkdtempSync('/tmp/ad-agy-client-missing-'))
  t.after(() => rmSync(home, { recursive: true, force: true }))
  // Create ONLY T3 profile dir DB (NO standalone ~/.gemini/antigravity-cli conversations)
  const t3Root = join(home, '.t3', 'userdata', 'providers', 'antigravity', 'profile-a', 'antigravity-acp')
  mkdirSync(join(t3Root, 'conversations'), { recursive: true })
  populateAgySummaryDb(join(t3Root, 'conversation_summaries.db'), [{
    conversation_id: 't3-only-1',
    status: 'CASCADE_RUN_STATUS_RUNNING',
    not_fully_idle: 1,
    last_modified_time: '2026-12-21T11:00:00Z',
  }])

  const listOutputFile = join(home, 'agy-empty.txt')
  writeFileSync(listOutputFile, 'No saved conversations found.\n', 'utf8')
  const agyStub = join(home, 'agy-empty.sh')
  writeFileSync(agyStub, `#!/bin/sh\ncat "${listOutputFile}"\n`, 'utf8')
  chmodSync(agyStub, 0o755)

  // Real standalone scan returns 0 snapshots (never leaks T3 profile dir sessions)
  const standaloneResult = await agyAdapter.scan({ home, executable: agyStub })
  assert.deepEqual(standaloneResult, { snapshots: [], scope: 'full' })

  // Fast standalone scanner ignores T3 ACP lsof handles completely
  let clock = 10_000
  let adapterCalls = 0
  const lsofStdout = [
    'p500',
    'cantigravity',
    `n${t3Root}/conversation_summaries.db`,
    `n${t3Root}/conversations/t3-only-1.db`,
  ].join('\n')
  const probe = createDarwinHarnessProbe({ ttlMs: 0, now: () => clock, runLsof: async () => lsofStdout })
  const fastScanner = createFastAgyScanner({
    probe,
    home,
    backstopMs: 60_000,
    now: () => clock,
    loadAdapter: async () => ({
      scan: async () => {
        adapterCalls += 1
        return agyAdapter.scan({ home, executable: agyStub })
      },
    }),
  })
  assert.deepEqual(await fastScanner.scan({}), { snapshots: [], scope: 'full' })
  assert.equal(adapterCalls, 1)
  clock += 5000
  assert.deepEqual(await fastScanner.scan({ previousSnapshots: [] }), { snapshots: [], scope: 'full' })
  assert.equal(adapterCalls, 1, 'T3 ACP handle MUST NOT trigger standalone client rescan')

  // And hook/status_bar signals alone fail standalone_client_scan provenance check
  const foreignFrames = frameAgyStatusLineMessages(
    agyAdapter.statusLine({ conversation_id: 'client-main-1', agent_state: 'working' }),
    { occurredAt: '2026-12-21T11:00:00.000Z' },
  )
  assert.throws(
    () => assertEntryProvenance('standalone_client_scan', foreignFrames),
    /missing authentic standalone_client_scan provenance/i,
  )
})

function buildLsofOutput(processes, { providersDir, standaloneRoot }) {
  const lines = []
  for (const proc of processes ?? []) {
    lines.push(`p${proc.pid}`)
    lines.push(`c${proc.command}`)
    for (const file of proc.files ?? []) {
      if (file.scope === 'standalone') {
        lines.push(`n${join(standaloneRoot, file.relPath)}`)
      } else {
        const profile = file.profile ?? 'profile-a'
        lines.push(`n${join(providersDir, profile, 'antigravity-acp', file.relPath)}`)
      }
    }
  }
  return lines.join('\n') + (lines.length ? '\n' : '')
}

test('scenario[antigravity-t3-dir-scan-native] declaration manifest declares all 4 independent entry points with native coverage and no overlaps', () => {
  const manifest = loadJson(declarationPath)
  assert.equal(manifest.harness, 'agy')
  assert.deepEqual(
    manifest.entryPoints.map(e => e.entryId),
    ['hook', 'status_bar', 'standalone_client_scan', 't3_profile_dir_scan'],
  )
  const scenarioIds = new Set(manifest.entryPoints.map(e => e.scenarioId))
  assert.equal(scenarioIds.size, 4, 'Each of the 4 entry points must map to a distinct scenarioId')
  for (const entry of manifest.entryPoints) {
    assert.equal(entry.countsTowardNativeCoverage, true)
    assert.ok(entry.observableStates.length > 0, `${entry.entryId} must declare observableStates`)
    assert.ok(entry.keyBoundaryScenarios.length > 0, `${entry.entryId} must declare keyBoundaryScenarios`)
    assert.ok(entry.unobservableSignals.length > 0, `${entry.entryId} must declare unobservableSignals`)
    assert.ok(entry.entryMissingControl?.controlCaseId, `${entry.entryId} must declare entryMissingControl`)
  }

  const t3Entry = manifest.entryPoints.find(e => e.entryId === 't3_profile_dir_scan')
  assert.equal(t3Entry.entryMethod, 't3_sqlite')
  assert.equal(t3Entry.scenarioId, 'antigravity-t3-dir-scan-native')
  for (const state of ['idle', 'working', 'finished', 'error', 'stale']) {
    assert.ok(
      t3Entry.observableStates.some(s => s.state === state),
      `t3_profile_dir_scan entry must declare observable state ${state}`,
    )
  }
})

test('scenario[antigravity-t3-dir-scan-native] drives real createT3AgyScanner() with same-process index+DB check, partial scan, subagent retention, and standalone isolation', async t => {
  const scenario = loadScenarioFile('antigravity-t3-dir-scan-native')
  assert.deepEqual(validateScenario(scenario), [])
  assert.equal(scenario.harness, 'agy')
  assert.equal(scenario.entryMethod, 't3_sqlite')
  assert.equal(scenario.countsTowardNativeCoverage, true)
  assert.ok(scenario.checkLocations.includes('adapter_translation'))

  const sandbox = realpathSync(mkdtempSync('/tmp/ad-agy-t3-scan-'))
  t.after(() => rmSync(sandbox, { recursive: true, force: true }))
  const providersDir = join(sandbox, '.t3', 'userdata', 'providers', 'antigravity')
  const profileARoot = join(providersDir, 'profile-a', 'antigravity-acp')
  const profileBRoot = join(providersDir, 'profile-b', 'antigravity-acp')
  const standaloneRoot = join(sandbox, '.gemini', 'antigravity-cli')
  mkdirSync(join(profileARoot, 'conversations'), { recursive: true })
  mkdirSync(join(profileBRoot, 'conversations'), { recursive: true })
  mkdirSync(join(standaloneRoot, 'conversations'), { recursive: true })

  // Seed standalone DB (MUST NEVER leak into T3 scanner even when open in lsof!)
  populateAgySummaryDb(join(standaloneRoot, 'conversation_summaries.db'), [{
    conversation_id: 'standalone-leak-check',
    status: 'CASCADE_RUN_STATUS_RUNNING',
    not_fully_idle: 1,
    last_modified_time: '2026-12-21T12:00:00Z',
  }])

  // Seed profile-b DB (index in profile-a MUST NOT unlock conversation DB in profile-b!)
  populateAgySummaryDb(join(profileBRoot, 'conversation_summaries.db'), [{
    conversation_id: 'profile-b-secret',
    status: 'CASCADE_RUN_STATUS_RUNNING',
    not_fully_idle: 1,
    last_modified_time: '2026-12-21T12:00:00Z',
  }])

  let currentLsof = ''
  const scanner = createT3AgyScanner({
    providersDir,
    listFiles: async () => currentLsof,
  })

  // Boundary checks on same-process & cross-profile isolation BEFORE scenario replay
  populateAgySummaryDb(join(profileARoot, 'conversation_summaries.db'), [{
    conversation_id: 't3-main-1',
    status: 'CASCADE_RUN_STATUS_RUNNING',
    not_fully_idle: 1,
    last_modified_time: '2026-12-21T12:00:00Z',
  }])
  // 1. Split PIDs (index in p101, conversation DB in p102) -> MUST return empty
  currentLsof = buildLsofOutput([
    { pid: 101, command: 'antigravity', files: [{ profile: 'profile-a', relPath: 'conversation_summaries.db' }] },
    { pid: 102, command: 'antigravity', files: [{ profile: 'profile-a', relPath: 'conversations/t3-main-1.db' }] },
  ], { providersDir, standaloneRoot })
  assert.deepEqual(await scanner.scan({}), { snapshots: [], scope: 'full' })

  // 2. Non-antigravity process holds both -> MUST return empty
  currentLsof = buildLsofOutput([
    {
      pid: 103,
      command: 'codex',
      files: [
        { profile: 'profile-a', relPath: 'conversation_summaries.db' },
        { profile: 'profile-a', relPath: 'conversations/t3-main-1.db' },
      ],
    },
  ], { providersDir, standaloneRoot })
  assert.deepEqual(await scanner.scan({}), { snapshots: [], scope: 'full' })

  // 3. Cross-profile: same process holds profile-a index + profile-b conversation DB -> MUST return empty
  currentLsof = buildLsofOutput([
    {
      pid: 104,
      command: 'antigravity',
      files: [
        { profile: 'profile-a', relPath: 'conversation_summaries.db' },
        { profile: 'profile-b', relPath: 'conversations/profile-b-secret.db' },
      ],
    },
  ], { providersDir, standaloneRoot })
  assert.deepEqual(await scanner.scan({}), { snapshots: [], scope: 'full' })

  // Now drive every step of antigravity-t3-dir-scan-native through REAL createT3AgyScanner -> MonitorCore
  const baseMs = Date.parse(scenario.baseTime)
  let virtualNow = baseMs
  const core = new MonitorCore({ now: () => virtualNow })
  const emittedFrames = []
  let seq = 0
  const adapterId = 'agy-watch-t3'
  const connId = 'conn:agy-watch-t3'

  const ingestFrame = (frame, stepId, idx) => {
    const wire = encodeFrame({
      protocol_version: '1.0',
      event_id: `real-t3-scan:${stepId}:${idx}`,
      adapter_id: adapterId,
      harness: 'agy',
      source_kind: 'poller',
      seq: ++seq,
      ...frame,
    })
    assert.ok(wire, `Step ${stepId}[${idx}] failed v1 wire encoding`)
    core.ingest(JSON.parse(wire), connId)
    emittedFrames.push({
      adapter_id: adapterId,
      harness: 'agy',
      source_kind: 'poller',
      ...frame,
    })
  }

  ingestFrame({
    type: 'adapter.hello',
    occurred_at: new Date(virtualNow).toISOString(),
    payload: {
      connection_mode: 'persistent',
      adapter_epoch: 'epoch-t3-dir-scan-1',
    },
  }, 'bootstrap', 0)

  for (const step of scenario.steps) {
    if (typeof step.advanceMs === 'number' && step.advanceMs > 0) {
      virtualNow += step.advanceMs
      core.tick()
    }

    if (step.nativeT3DirScanInput) {
      const input = step.nativeT3DirScanInput
      populateAgySummaryDb(join(profileARoot, 'conversation_summaries.db'), input.dbRows)
      writeAgyTranscripts(profileARoot, input.transcripts ?? {})
      currentLsof = buildLsofOutput(input.lsofProcesses, { providersDir, standaloneRoot })

      let incompleteObserved = false
      const scanResult = await scanner.scan({
        onIncomplete: () => { incompleteObserved = true },
      })
      const expectedScope = input.expectedScope ?? 'full'
      assert.equal(scanResult.scope, expectedScope, `Step ${step.stepId} scope mismatch`)
      if (expectedScope === 'partial') {
        assert.equal(incompleteObserved, true, `Step ${step.stepId} expected onIncomplete callback`)
      }

      // Ensure standalone session NEVER leaked into T3 snapshots
      assert.ok(
        !scanResult.snapshots.some(s => s.instance_id.includes('standalone-leak-check')),
        `Step ${step.stepId}: standalone agy session leaked into T3 scanner!`,
      )

      const syncId = `sync-${step.stepId}`
      const reason = input.syncReason ?? 'resync'
      const occurredAt = new Date(virtualNow).toISOString()

      const declaredSnapshots = (step.protocolEvents ?? []).filter(e => e.type === 'state.snapshot')
      assert.equal(
        scanResult.snapshots.length,
        declaredSnapshots.length,
        `Step ${step.stepId}: real createT3AgyScanner() returned ${scanResult.snapshots.length} snapshots, scenario declared ${declaredSnapshots.length}`,
      )

      ingestFrame({
        type: 'adapter.sync_start',
        occurred_at: occurredAt,
        payload: { sync_id: syncId, reason, scope: scanResult.scope },
      }, step.stepId, 0)

      for (let i = 0; i < scanResult.snapshots.length; i += 1) {
        const snap = scanResult.snapshots[i]
        const declared = declaredSnapshots[i]
        assert.equal(snap.instance_id, declared.instance_id, `Step ${step.stepId} snap[${i}] instance_id mismatch`)
        const { sync_id: _ignoredSyncId, ...declaredPayloadWithoutSync } = declared.payload
        assert.deepEqual(
          snap.payload,
          declaredPayloadWithoutSync,
          `Step ${step.stepId} snap[${i}] payload mismatch`,
        )

        ingestFrame({
          type: 'state.snapshot',
          instance_id: snap.instance_id,
          occurred_at: snap.occurred_at,
          payload: { ...snap.payload, sync_id: syncId },
        }, step.stepId, i + 1)
      }

      ingestFrame({
        type: 'adapter.sync_end',
        occurred_at: occurredAt,
        payload: {
          sync_id: syncId,
          reason,
          scope: scanResult.scope,
          snapshot_count: scanResult.snapshots.length,
        },
      }, step.stepId, scanResult.snapshots.length + 1)
    }

    const snapshot = core.snapshot()
    assert.equal(validReadModel(snapshot), true, `Step ${step.stepId} invalid read-model`)
    assertSnapshotExpectations({
      entryPoint: 't3_profile_dir_scan',
      scenarioId: scenario.scenarioId,
      step,
      snapshot,
    })
  }

  assertEntryProvenance('t3_profile_dir_scan', emittedFrames)

  const replay = assertScenarioProtocolReplay(scenario)
  assert.equal(replay.failures.length, 0)
})

test('scenario[antigravity-t3-dir-scan-native] entry-missing control: standalone client handles alone CANNOT satisfy T3 profile dir scan', async t => {
  const sandbox = realpathSync(mkdtempSync('/tmp/ad-agy-t3-missing-'))
  t.after(() => rmSync(sandbox, { recursive: true, force: true }))
  const providersDir = join(sandbox, '.t3', 'userdata', 'providers', 'antigravity')
  const standaloneRoot = join(sandbox, '.gemini', 'antigravity-cli')
  mkdirSync(providersDir, { recursive: true })
  mkdirSync(join(standaloneRoot, 'conversations'), { recursive: true })
  populateAgySummaryDb(join(standaloneRoot, 'conversation_summaries.db'), [{
    conversation_id: 'standalone-only-1',
    status: 'CASCADE_RUN_STATUS_RUNNING',
    not_fully_idle: 1,
    last_modified_time: '2026-12-21T12:00:00Z',
  }])

  const lsofStandaloneOnly = buildLsofOutput([
    {
      pid: 201,
      command: 'agy',
      files: [
        { scope: 'standalone', relPath: 'conversation_summaries.db' },
        { scope: 'standalone', relPath: 'conversations/standalone-only-1.db' },
      ],
    },
  ], { providersDir, standaloneRoot })

  const scanner = createT3AgyScanner({
    providersDir,
    listFiles: async () => lsofStandaloneOnly,
  })
  assert.deepEqual(await scanner.scan({}), { snapshots: [], scope: 'full' })

  // Standalone scan frames cannot pass t3_profile_dir_scan provenance check
  assert.throws(
    () => assertEntryProvenance('t3_profile_dir_scan', [{
      type: 'state.snapshot',
      instance_id: 'agy:standalone-only-1',
      adapter_id: 'agy-watch-standalone',
      harness: 'agy',
      source_kind: 'poller',
      payload: { primary_state: 'working', reason: 'running', lifecycle: 'alive' },
    }]),
    /missing authentic t3_profile_dir_scan provenance/i,
  )
})

test('Antigravity scenario replay failure diagnostics pinpoint entry point, scenario, step, turnId, and checkLocation', () => {
  const cases = [
    ['antigravity-hook-native', 'hook', 'hook-turn-1-stop-fully-idle', 'turn-1'],
    ['antigravity-status-bar-native', 'status_bar', 'status-bar-permission-approval-pending', 'status-cycle-1'],
    ['antigravity-client-scan-native', 'standalone_client_scan', 'client-scan-stop-while-tasks-active', 'client-turn-1'],
    ['antigravity-t3-dir-scan-native', 't3_profile_dir_scan', 't3-scan-stop-while-subagent-active', 't3-turn-1'],
  ]
  for (const [scenarioId, expectedEntry, stepId, expectedTurn] of cases) {
    const mutated = structuredClone(loadScenarioFile(scenarioId))
    const step = mutated.steps.find(s => s.stepId === stepId)
    assert.ok(step, `Missing step ${stepId} in ${scenarioId}`)
    step.expect.protocol.aggregatedState = 'error'

    assert.throws(
      () => assertScenarioProtocolReplay(mutated),
      error => {
        assert.match(error.message, new RegExp(`\\[entry:\\s*${expectedEntry}\\]`))
        assert.match(error.message, new RegExp(`\\[scenario:\\s*${scenarioId}\\]`))
        assert.match(error.message, new RegExp(`\\[step:\\s*${stepId}\\]`))
        assert.match(error.message, new RegExp(`\\[turn:\\s*${expectedTurn}\\]`))
        assert.match(error.message, /\[checkLocation:\s*adapter_translation\]/)
        return true
      },
    )
  }
})

test('Antigravity scenario fixtures and coverage manifest contain zero personal paths or secrets', () => {
  const files = [
    declarationPath,
    join(scenariosDir, 'antigravity-hook-native.json'),
    join(scenariosDir, 'antigravity-status-bar-native.json'),
    join(scenariosDir, 'antigravity-client-scan-native.json'),
    join(scenariosDir, 'antigravity-t3-dir-scan-native.json'),
  ]
  const forbiddenPatterns = [
    /\/Users\/(?!dev\b|test\b|example-dev\b)[^/\s"']+/i,
    /sk-[a-zA-Z0-9]{20,}/,
    /ghp_[a-zA-Z0-9]{20,}/,
    /AIza[0-9A-Za-z_-]{20,}/,
  ]
  if (process.env.HOME && process.env.HOME !== '/Users/dev') {
    forbiddenPatterns.push(new RegExp(process.env.HOME.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')))
  }
  for (const filePath of files) {
    const raw = readFileSync(filePath, 'utf8')
    for (const rx of forbiddenPatterns) {
      assert.doesNotMatch(raw, rx, `Personal path or secret matched ${rx} in ${filePath}`)
    }
  }
})
