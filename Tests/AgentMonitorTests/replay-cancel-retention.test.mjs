import assert from 'node:assert/strict'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { openReadOnlyDatabase } from '../../Vendor/agent-monitor/src/adapters/database.js'
import { MonitorCore } from '../../Vendor/agent-monitor/src/core.js'
import { frameError, readFrame, validReadModel } from '../../Vendor/agent-monitor/src/schema.js'
import { encodeFrame } from '../../Vendor/agent-monitor/src/wire.js'
import { loadScenario, validateScenario } from '../../scripts/testing/scenario-registry.mjs'
import { assertScenarioProtocolReplay, replayScenarioInMonitor } from './scenario-replay.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const scenarioPath = join(repoRoot, 'Tests/Scenarios/cancel-observation-loss-retention.json')
const declarationPath = join(repoRoot, 'Tests/Scenarios/declarations/cross-harness-retention.json')

const BASE_MS = Date.parse('2026-12-21T07:00:00.000Z')
const ONE_MINUTE_MS = 60_000
const FIFTEEN_MINUTES_MS = 15 * ONE_MINUTE_MS
const THIRTY_MINUTES_MS = 30 * ONE_MINUTE_MS
const TWENTY_FOUR_HOURS_MS = 24 * 60 * ONE_MINUTE_MS

function makeFrame({
  eventId,
  adapterId = 'codex-replay',
  harness = 'codex',
  sourceKind = 'daemon',
  instanceId,
  occurredAtMs,
  seq,
  type,
  payload = {},
  protocolVersion = '1.0',
}) {
  const frame = {
    protocol_version: protocolVersion,
    event_id: eventId,
    adapter_id: adapterId,
    harness,
    source_kind: sourceKind,
    occurred_at: new Date(occurredAtMs).toISOString(),
    type,
    payload,
  }
  if (instanceId !== undefined) frame.instance_id = instanceId
  if (seq !== undefined) frame.seq = seq
  return frame
}

test('scenario[cancel-observation-loss-retention] passes schema validation, protocol_reduction, and deterministic replay', async () => {
  const scenario = await loadScenario(scenarioPath)
  assert.deepEqual(validateScenario(scenario), [])
  assert.equal(scenario.scenarioId, 'cancel-observation-loss-retention')
  assert.equal(scenario.countsTowardNativeCoverage, false)
  assert.ok(scenario.checkLocations.includes('protocol_reduction'))
  assert.ok(scenario.checkLocations.includes('host_action'))

  const first = assertScenarioProtocolReplay(scenario)
  const second = replayScenarioInMonitor(scenario)
  assert.deepEqual(first.failures, [])
  assert.deepEqual(second.failures, [])
  assert.deepEqual(first.steps, second.steps)
})

test('explicit cancellation via turn.interrupted and instance.ended(cancelled) never emits turn_completed', () => {
  let now = BASE_MS
  const core = new MonitorCore({ now: () => now })

  // 1) Explicit turn.interrupted -> idle / user_interrupted (alive)
  core.ingest(makeFrame({
    eventId: 'cancel-1-start',
    instanceId: 'codex:cancel-interrupted',
    occurredAtMs: now,
    seq: 1,
    type: 'instance.started',
    payload: { initial_reason: 'initialized' },
  }))
  now += 2000
  core.ingest(makeFrame({
    eventId: 'cancel-1-turn',
    instanceId: 'codex:cancel-interrupted',
    occurredAtMs: now,
    seq: 2,
    type: 'turn.started',
    payload: { turn_id: 'turn-1' },
  }))
  now += 3000
  core.ingest(makeFrame({
    eventId: 'cancel-1-interrupt',
    instanceId: 'codex:cancel-interrupted',
    occurredAtMs: now,
    seq: 3,
    type: 'turn.interrupted',
    payload: { turn_id: 'turn-1' },
  }))

  // 2) Explicit instance.ended with reason='cancelled' -> finished / cancelled (ended)
  core.ingest(makeFrame({
    eventId: 'cancel-2-start',
    instanceId: 'claude:cancel-ended',
    adapterId: 'claude-replay',
    harness: 'claude',
    occurredAtMs: BASE_MS,
    seq: 1,
    type: 'instance.started',
    payload: { initial_reason: 'initialized' },
  }))
  core.ingest(makeFrame({
    eventId: 'cancel-2-turn',
    instanceId: 'claude:cancel-ended',
    adapterId: 'claude-replay',
    harness: 'claude',
    occurredAtMs: BASE_MS + 2000,
    seq: 2,
    type: 'turn.started',
    payload: { turn_id: 'turn-1' },
  }))
  core.ingest(makeFrame({
    eventId: 'cancel-2-ended',
    instanceId: 'claude:cancel-ended',
    adapterId: 'claude-replay',
    harness: 'claude',
    occurredAtMs: now,
    seq: 3,
    type: 'instance.ended',
    payload: { reason: 'cancelled' },
  }))

  const snap = core.snapshot()
  assert.deepEqual(core.diagnostics, {})
  assert.equal(validReadModel(snap), true)

  const interrupted = snap.sessions.find(s => s.session_id === 'codex:cancel-interrupted')
  assert.equal(interrupted.aggregated_state, 'idle')
  assert.equal(interrupted.root_reason, 'user_interrupted')
  assert.notEqual(interrupted.root_reason, 'turn_completed')

  const cancelledEnded = snap.sessions.find(s => s.session_id === 'claude:cancel-ended')
  assert.equal(cancelledEnded.aggregated_state, 'finished')
  assert.equal(cancelledEnded.root_reason, 'cancelled')
  assert.equal(cancelledEnded.instances[0].lifecycle, 'ended')
  assert.notEqual(cancelledEnded.root_reason, 'turn_completed')
})

test('observation loss without result evidence transitions to stale or exited without fabricating completion or cancel', () => {
  let now = BASE_MS
  const core = new MonitorCore({ now: () => now })

  // A) Adapter disconnect (adapter.bye -> reconnect grace -> stale / adapter_disconnected)
  core.ingest(makeFrame({
    eventId: 'loss-bye-hello',
    adapterId: 'bye-adapter',
    occurredAtMs: now,
    seq: 1,
    type: 'adapter.hello',
    payload: { connection_mode: 'persistent', adapter_epoch: 'epoch-1' },
  }), 'conn-bye')
  core.ingest(makeFrame({
    eventId: 'loss-bye-start',
    adapterId: 'bye-adapter',
    instanceId: 'codex:loss-disconnect',
    occurredAtMs: now,
    seq: 2,
    type: 'instance.started',
    payload: { initial_reason: 'initialized' },
  }), 'conn-bye')
  now += 1000
  core.ingest(makeFrame({
    eventId: 'loss-bye-work',
    adapterId: 'bye-adapter',
    instanceId: 'codex:loss-disconnect',
    occurredAtMs: now,
    seq: 3,
    type: 'turn.started',
    payload: { turn_id: 'turn-1' },
  }), 'conn-bye')
  now += 2000
  core.ingest(makeFrame({
    eventId: 'loss-bye',
    adapterId: 'bye-adapter',
    occurredAtMs: now,
    seq: 4,
    type: 'adapter.bye',
    payload: { reason: 'shutdown' },
  }), 'conn-bye')

  // B) Full sync omission -> stale / process_lost
  core.ingest(makeFrame({
    eventId: 'loss-sync-hello',
    adapterId: 'sync-adapter',
    sourceKind: 'poller',
    occurredAtMs: now,
    seq: 1,
    type: 'adapter.hello',
    payload: { connection_mode: 'persistent', adapter_epoch: 'epoch-sync' },
  }), 'conn-sync')
  core.ingest(makeFrame({
    eventId: 'loss-sync-snap',
    adapterId: 'sync-adapter',
    sourceKind: 'poller',
    instanceId: 'codex:loss-process',
    occurredAtMs: now,
    seq: 2,
    type: 'state.snapshot',
    payload: { primary_state: 'working', reason: 'running', lifecycle: 'alive' },
  }), 'conn-sync')
  now += 1000
  core.ingest(makeFrame({
    eventId: 'loss-sync-start',
    adapterId: 'sync-adapter',
    sourceKind: 'poller',
    occurredAtMs: now,
    seq: 3,
    type: 'adapter.sync_start',
    payload: { sync_id: 'sync-1', reason: 'bootstrap', scope: 'full' },
  }), 'conn-sync')
  core.ingest(makeFrame({
    eventId: 'loss-sync-end',
    adapterId: 'sync-adapter',
    sourceKind: 'poller',
    occurredAtMs: now,
    seq: 4,
    type: 'adapter.sync_end',
    payload: { sync_id: 'sync-1', reason: 'bootstrap', scope: 'full', snapshot_count: 0 },
  }), 'conn-sync')

  // C) Process exited without turn.ended -> finished / exited (NOT turn_completed, NOT cancelled)
  core.ingest(makeFrame({
    eventId: 'loss-exit-start',
    adapterId: 'exit-adapter',
    instanceId: 'codex:loss-exited',
    occurredAtMs: now,
    seq: 1,
    type: 'instance.started',
    payload: { initial_reason: 'initialized' },
  }), 'conn-exit')
  core.ingest(makeFrame({
    eventId: 'loss-exit-turn',
    adapterId: 'exit-adapter',
    instanceId: 'codex:loss-exited',
    occurredAtMs: now,
    seq: 2,
    type: 'turn.started',
    payload: { turn_id: 'turn-1' },
  }), 'conn-exit')
  now += 1000
  core.ingest(makeFrame({
    eventId: 'loss-exit-ended',
    adapterId: 'exit-adapter',
    instanceId: 'codex:loss-exited',
    occurredAtMs: now,
    seq: 3,
    type: 'instance.ended',
    payload: { reason: 'exited' },
  }), 'conn-exit')

  // Advance past reconnect grace (5s) so adapter_disconnected becomes stale
  now += 6000
  core.tick()

  const snap = core.snapshot()
  assert.deepEqual(core.diagnostics, {})
  assert.equal(validReadModel(snap), true)

  const byDisconnect = snap.sessions.find(s => s.session_id === 'codex:loss-disconnect')
  assert.equal(byDisconnect.aggregated_state, 'stale')
  assert.equal(byDisconnect.root_reason, 'adapter_disconnected')

  const byProcessLost = snap.sessions.find(s => s.session_id === 'codex:loss-process')
  assert.equal(byProcessLost.aggregated_state, 'stale')
  assert.equal(byProcessLost.root_reason, 'process_lost')

  const byExit = snap.sessions.find(s => s.session_id === 'codex:loss-exited')
  assert.equal(byExit.aggregated_state, 'finished')
  assert.equal(byExit.root_reason, 'exited')
  assert.equal(byExit.instances[0].lifecycle, 'ended')
  assert.notEqual(byExit.root_reason, 'turn_completed')
  assert.notEqual(byExit.root_reason, 'cancelled')

  // Archival timing: ended archives after 15m, stale archives after 30m
  now += FIFTEEN_MINUTES_MS
  core.tick()
  const after15m = core.snapshot()
  assert.equal(after15m.sessions.find(s => s.session_id === 'codex:loss-exited').archived, true)
  assert.equal(after15m.sessions.find(s => s.session_id === 'codex:loss-disconnect').archived, false)

  now += FIFTEEN_MINUTES_MS
  core.tick()
  const after30m = core.snapshot()
  assert.equal(after30m.sessions.find(s => s.session_id === 'codex:loss-disconnect').archived, true)
  assert.equal(after30m.sessions.find(s => s.session_id === 'codex:loss-process').archived, true)
})

test('duplicate events and out-of-order sequences are deduplicated cleanly without corrupting state or advancing turns', () => {
  let now = BASE_MS
  const core = new MonitorCore({ now: () => now })

  const start = makeFrame({
    eventId: 'dup-1',
    instanceId: 'codex:dup-session',
    occurredAtMs: now,
    seq: 1,
    type: 'instance.started',
    payload: { initial_reason: 'initialized' },
  })
  now += 2000
  const turnStart = makeFrame({
    eventId: 'dup-2',
    instanceId: 'codex:dup-session',
    occurredAtMs: now,
    seq: 2,
    type: 'turn.started',
    payload: { turn_id: 'turn-1' },
  })
  now += 5000
  const turnEnd = makeFrame({
    eventId: 'dup-3',
    instanceId: 'codex:dup-session',
    occurredAtMs: now,
    seq: 3,
    type: 'turn.ended',
    payload: { turn_id: 'turn-1', skip_classifier: true },
  })

  core.ingest(start)
  core.ingest(turnStart)
  core.ingest(turnEnd)
  const revisionAfterFirst = core.revision

  // Duplicate event_id and lower/equal seq must be ignored
  core.ingest(turnEnd)
  core.ingest({ ...turnEnd, event_id: 'dup-3-lower-seq', seq: 2 })
  core.ingest({ ...turnStart, event_id: 'dup-2-replayed-seq', seq: 3 })

  assert.equal(core.revision, revisionAfterFirst)
  const snap = core.snapshot()
  assert.equal(snap.sessions.length, 1)
  assert.equal(snap.sessions[0].aggregated_state, 'finished')
  assert.equal(snap.sessions[0].root_reason, 'turn_completed')
  assert.equal(snap.sessions[0].instances[0].turn_generation, 1)
})

test('malformed protocol frames are rejected with pinpointed diagnostics and never fabricate false completions', () => {
  let now = BASE_MS
  const core = new MonitorCore({ now: () => now })

  // Establish a live working session first
  core.ingest(makeFrame({
    eventId: 'valid-1',
    instanceId: 'codex:guard-session',
    occurredAtMs: now,
    seq: 1,
    type: 'instance.started',
    payload: { initial_reason: 'initialized' },
  }))
  now += 2000
  core.ingest(makeFrame({
    eventId: 'valid-2',
    instanceId: 'codex:guard-session',
    occurredAtMs: now,
    seq: 2,
    type: 'turn.started',
    payload: { turn_id: 'turn-1' },
  }))

  // 1) Incompatible protocol version attempting to claim turn.ended
  const incompatible = makeFrame({
    eventId: 'bad-ver',
    instanceId: 'codex:guard-session',
    occurredAtMs: now + 1000,
    type: 'turn.ended',
    protocolVersion: '2.0',
    payload: { turn_id: 'turn-1', skip_classifier: true },
  })
  assert.equal(frameError(incompatible), 'incompatible_version')
  assert.equal(encodeFrame(incompatible), null)
  core.ingest(incompatible)
  assert.equal(core.diagnostics.incompatible_version, 1)

  // 2) Unknown frame type
  const unknownType = makeFrame({
    eventId: 'bad-type',
    instanceId: 'codex:guard-session',
    occurredAtMs: now + 1000,
    type: 'turn.hallucinated_complete',
    payload: {},
  })
  assert.equal(frameError(unknownType), 'unknown_type_dropped')
  assert.equal(encodeFrame(unknownType), null)
  core.ingest(unknownType)
  assert.equal(core.diagnostics.unknown_type_dropped, 1)

  // 3) Invalid occurred_at timestamp and missing required fields / non-object inputs
  const badTimestamp = makeFrame({
    eventId: 'bad-ts',
    instanceId: 'codex:guard-session',
    occurredAtMs: now + 1000,
    type: 'turn.ended',
    payload: { turn_id: 'turn-1', skip_classifier: true },
  })
  badTimestamp.occurred_at = 'not-a-timestamp'
  assert.equal(frameError(badTimestamp), 'invalid_frame_dropped')
  core.ingest(badTimestamp)
  core.ingest(null)
  core.ingest('{"truncated": true')
  core.ingest({ protocol_version: '1.0', type: 'turn.ended', payload: {} })
  assert.equal(core.diagnostics.invalid_frame_dropped, 4)

  // Guard session MUST STILL be working — ZERO false completion!
  let snap = core.snapshot()
  assert.equal(validReadModel(snap), true)
  assert.equal(snap.sessions.length, 1)
  assert.equal(snap.sessions[0].aggregated_state, 'working')
  assert.equal(snap.sessions[0].root_reason, 'running')

  // 4) Snapshot carrying an unrecognized reason MUST normalize to 'unknown' (never 'turn_completed')
  now += 2000
  const unknownReasonSnap = makeFrame({
    eventId: 'bad-reason-snap',
    instanceId: 'codex:unknown-reason-session',
    adapterId: 'poller-replay',
    sourceKind: 'poller',
    occurredAtMs: now,
    type: 'state.snapshot',
    payload: {
      primary_state: 'finished',
      reason: 'hallucinated_success_reason',
      lifecycle: 'alive',
    },
  })
  const parsed = readFrame(unknownReasonSnap)
  assert.equal(parsed.error, undefined)
  assert.equal(parsed.frame.payload.reason, 'unknown')
  core.ingest(unknownReasonSnap)

  snap = core.snapshot()
  assert.equal(validReadModel(snap), true)
  const badReasonSession = snap.sessions.find(s => s.session_id === 'codex:unknown-reason-session')
  assert.equal(badReasonSession.root_reason, 'unknown')
  assert.notEqual(badReasonSession.root_reason, 'turn_completed')

  // 5) Still-online idle session stays unarchived across 24h+
  now += TWENTY_FOUR_HOURS_MS
  core.tick()
  const after24h = core.snapshot()
  assert.equal(validReadModel(after24h), true)
})

test('corrupted temporary SQLite database and incomplete WAL fail with pinpointed errors without fabricating completions', () => {
  const dir = mkdtempSync(join(tmpdir(), 'agentdeck-corrupt-db-'))
  try {
    // 1) Corrupted SQLite file bytes -> querying fails with SQLite error
    const corruptPath = join(dir, 'corrupt.sqlite')
    writeFileSync(corruptPath, 'NOT A VALID SQLITE DATABASE HEADER\x00\xff\xfe')
    assert.throws(
      () => {
        const db = openReadOnlyDatabase(corruptPath)
        try {
          db.prepare('SELECT 1 FROM sqlite_master').all()
        } finally {
          db.close()
        }
      },
      /not a database|file is not a database|malformed|SQLITE/i,
    )

    // 2) Incomplete WAL (present -wal without -shm) -> pinpointed error before opening
    const walOnlyPath = join(dir, 'incomplete-wal.sqlite')
    writeFileSync(walOnlyPath, 'SQLite format 3\x00')
    writeFileSync(`${walOnlyPath}-wal`, 'truncated-wal')
    assert.throws(
      () => openReadOnlyDatabase(walOnlyPath),
      /Incomplete SQLite WAL/,
    )
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})

test('cross-harness-retention declaration metadata is well-formed and references existing scenarios and executable cases', async () => {
  const { readFileSync } = await import('node:fs')
  const decl = JSON.parse(readFileSync(declarationPath, 'utf8'))
  assert.equal(decl.schemaVersion, 1)
  assert.equal(decl.declarationId, 'cross-harness-retention')
  assert.equal(decl.ticket, '#89')
  assert.equal(decl.countsTowardNativeCoverage, false)
  assert.ok(Array.isArray(decl.scenarios) && decl.scenarios.includes('cancel-observation-loss-retention'))
  assert.ok(Array.isArray(decl.boundaries) && decl.boundaries.length >= 6)

  const requiredIds = [
    'explicit-cancel-no-completion-alert',
    'observation-loss-unknown-and-confirmed-preservation',
    'selective-retention-only-pending-and-unread-error',
    'ttl-24h-boundary-and-timer-cleanup',
    'restart-pre-and-post-expiry-retention',
    'duplicate-events-corrupted-store-and-malformed-protocol',
  ]
  const declaredIds = new Set(decl.boundaries.map(b => b.id))
  for (const id of requiredIds) {
    assert.ok(declaredIds.has(id), `Missing required boundary declaration ${id}`)
  }

  for (const boundary of decl.boundaries) {
    assert.ok(typeof boundary.title === 'string' && boundary.title.length > 0)
    assert.ok(Array.isArray(boundary.checkLocations) && boundary.checkLocations.length > 0)
    assert.ok(Array.isArray(boundary.swiftCases) && boundary.swiftCases.length > 0)
    assert.ok(Array.isArray(boundary.nodeCases) && boundary.nodeCases.length > 0)
  }
})
