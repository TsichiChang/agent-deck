import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { MonitorCore } from '../../Vendor/agent-monitor/src/core.js'
import { validReadModel } from '../../Vendor/agent-monitor/src/schema.js'
import { encodeFrame } from '../../Vendor/agent-monitor/src/wire.js'
import { loadScenario, validateScenario } from '../../scripts/testing/scenario-registry.mjs'
import {
  assertScenarioProtocolReplay,
  replayScenarioInMonitor,
} from './scenario-replay.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const scenarioPath = join(repoRoot, 'Tests/Scenarios/subagent-branch-multi-agent.json')
const declarationPath = join(repoRoot, 'Tests/Scenarios/declarations/cross-harness-multi-agent.json')

function findSession(snapshot, sessionId) {
  return snapshot.sessions.find(session => session.session_id === sessionId)
}

function countAliveBlockers(session) {
  return session.instances
    .filter(instance => instance.lifecycle === 'alive')
    .reduce((sum, instance) => sum + (instance.pending_blockers?.length ?? 0), 0)
}

function ingestEvent(core, frameInput, connectionId = 'conn:test') {
  const encoded = encodeFrame({
    protocol_version: '1.0',
    ...frameInput,
  })
  assert.ok(encoded, `Failed to encode v1 protocol frame: ${JSON.stringify(frameInput)}`)
  core.ingest(JSON.parse(encoded), connectionId)
}

test('scenario[subagent-branch-multi-agent] and cross-harness declaration pass schema validation and deterministic replay', async () => {
  const scenario = await loadScenario(scenarioPath)
  assert.deepEqual(validateScenario(scenario), [])
  assert.equal(scenario.scenarioId, 'subagent-branch-multi-agent')
  assert.equal(scenario.harness, 'multi')
  assert.equal(scenario.entryMethod, 'protocol')
  assert.equal(scenario.countsTowardNativeCoverage, false)
  assert.deepEqual(scenario.checkLocations, ['protocol_reduction', 'host_action'])

  const harnesses = new Set(scenario.initialSessions.map(session => session.harness))
  assert.ok(harnesses.has('codex'), 'Scenario must include Codex harness')
  assert.ok(harnesses.has('claude'), 'Scenario must include Claude Code harness')
  assert.ok(harnesses.has('agy'), 'Scenario must include Antigravity harness')

  const declaration = JSON.parse(readFileSync(declarationPath, 'utf8'))
  assert.equal(declaration.schemaVersion, 1)
  assert.equal(declaration.declarationId, 'cross-harness-multi-agent')
  assert.equal(declaration.ticket, 90)
  assert.equal(declaration.countsTowardNativeCoverage, false)
  assert.ok(Array.isArray(declaration.scenarioIds) && declaration.scenarioIds.includes('subagent-branch-multi-agent'))
  assert.ok(Array.isArray(declaration.harnessesCovered))
  assert.deepEqual([...declaration.harnessesCovered].sort(), ['agy', 'claude', 'codex'])
  assert.ok(Array.isArray(declaration.coveredBoundaries) && declaration.coveredBoundaries.length >= 6)
  for (const boundary of declaration.coveredBoundaries) {
    assert.ok(typeof boundary.id === 'string' && boundary.id.length > 0)
    assert.ok(typeof boundary.summary === 'string' && boundary.summary.length > 0)
    assert.ok(Array.isArray(boundary.linkedCases) && boundary.linkedCases.length > 0)
  }

  const first = assertScenarioProtocolReplay(scenario)
  const second = replayScenarioInMonitor(scenario)
  assert.deepEqual(second.failures, [])
  assert.deepEqual(first.steps, second.steps)
})

test('scenario[subagent-branch-multi-agent] folds subagents into owners, isolates explicit branch, and preserves multi-request count', async () => {
  const scenario = await loadScenario(scenarioPath)
  const replay = assertScenarioProtocolReplay(scenario)
  const stepById = new Map(replay.steps.map(step => [step.stepId, step]))

  // 1. Branch subagent blocking elevates ONLY the explicit branch, never origin primary session.
  const branchBlocked = stepById.get('branch-subagent-blocks-branch-only')?.snapshot
  assert.ok(branchBlocked)
  assert.equal(branchBlocked.sessions.length, 4, 'Subagents must never create independent top-level sessions')
  assert.equal(findSession(branchBlocked, 'codex:sub-branch-1'), undefined)
  assert.equal(findSession(branchBlocked, 'codex:sub-main-1'), undefined)

  const branchAtBlock = findSession(branchBlocked, 'codex:branch-review')
  const primaryAtBranchBlock = findSession(branchBlocked, 'codex:primary-main')
  assert.ok(branchAtBlock && primaryAtBranchBlock)
  assert.equal(branchAtBlock.aggregated_state, 'waiting_input')
  assert.equal(branchAtBlock.root_state, 'working')
  assert.equal(countAliveBlockers(branchAtBlock), 1)
  assert.equal(primaryAtBranchBlock.aggregated_state, 'working', 'Branch subagent must never leak back to origin session')
  assert.equal(countAliveBlockers(primaryAtBranchBlock), 0)

  const branchRoot = branchAtBlock.instances.find(inst => inst.instance_id === 'codex:branch-review')
  assert.equal(branchRoot?.forked_from, 'codex:primary-main')
  assert.equal(branchRoot?.role, 'fork')

  // 2. Branch subagent resolving & exiting NEVER creates a card or marks still-working branch finished.
  const branchSubEnded = stepById.get('branch-subagent-resolves-and-exits-silently')?.snapshot
  assert.ok(branchSubEnded)
  assert.equal(branchSubEnded.sessions.length, 4)
  assert.equal(findSession(branchSubEnded, 'codex:branch-review')?.aggregated_state, 'working')
  assert.equal(countAliveBlockers(findSession(branchSubEnded, 'codex:branch-review')), 0)

  // 3. Mixed concurrency step: waiting_input (2 blockers: parent + subagent), unread error, finished, working.
  const mixed = stepById.get('primary-and-subagent-open-two-requests')?.snapshot
  assert.ok(mixed)
  assert.equal(mixed.sessions.length, 4)

  const primaryMixed = findSession(mixed, 'codex:primary-main')
  const branchMixed = findSession(mixed, 'codex:branch-review')
  const claudeMixed = findSession(mixed, 'claude:triage-err')
  const agyMixed = findSession(mixed, 'agy:background-build')
  assert.ok(primaryMixed && branchMixed && claudeMixed && agyMixed)

  assert.equal(primaryMixed.aggregated_state, 'waiting_input')
  assert.equal(countAliveBlockers(primaryMixed), 2, 'Primary session must aggregate parent + subagent blockers')
  const primaryBlockerIds = primaryMixed.instances
    .filter(inst => inst.lifecycle === 'alive')
    .flatMap(inst => inst.pending_blockers.map(b => b.blocker_id))
    .sort()
  assert.deepEqual(primaryBlockerIds, ['blk-main-q1', 'blk-sub-p1'])
  assert.equal(claudeMixed.aggregated_state, 'error')
  assert.equal(branchMixed.aggregated_state, 'finished')
  assert.equal(agyMixed.aggregated_state, 'working')

  // 4. Primary subagent finishing & exiting while parent still holds blk-main-q1 drops blocker count to 1 without spawning a finished session.
  const primarySubEnded = stepById.get('primary-subagent-resolves-and-finishes-while-parent-still-blocked')?.snapshot
  assert.ok(primarySubEnded)
  assert.equal(primarySubEnded.sessions.length, 4)
  const primaryAfterSub = findSession(primarySubEnded, 'codex:primary-main')
  assert.equal(primaryAfterSub?.aggregated_state, 'waiting_input')
  assert.equal(countAliveBlockers(primaryAfterSub), 1)

  // 5. Resolving remaining parent blocker returns primary to working while branch stays finished and agy stays working.
  const afterPrimaryResolved = stepById.get('resolve-primary-remaining-request')?.snapshot
  assert.ok(afterPrimaryResolved)
  assert.equal(findSession(afterPrimaryResolved, 'codex:primary-main')?.aggregated_state, 'working')
  assert.equal(countAliveBlockers(findSession(afterPrimaryResolved, 'codex:primary-main')), 0)
  assert.equal(findSession(afterPrimaryResolved, 'codex:branch-review')?.aggregated_state, 'finished')
  assert.equal(findSession(afterPrimaryResolved, 'agy:background-build')?.aggregated_state, 'working')
})

test('MonitorCore converges identically under reordered subagent/session arrival and duplicate protocol frames', () => {
  const baseMs = Date.parse('2026-12-21T09:00:00.000Z')

  function runOrder({ childFirst, reverseHarnesses, duplicateFrames }) {
    let now = baseMs
    const core = new MonitorCore({ now: () => now, mergeBufferMs: 500 })
    const seqByAdapter = new Map()

    const send = (ev, offsetMs) => {
      now = Math.max(now, baseMs + offsetMs)
      const adapterId = ev.adapter_id
      const seq = (seqByAdapter.get(adapterId) ?? 0) + 1
      seqByAdapter.set(adapterId, seq)
      const frame = {
        event_id: `evt:${adapterId}:${seq}:${ev.type}`,
        occurred_at: new Date(baseMs + offsetMs).toISOString(),
        seq,
        ...ev,
      }
      ingestEvent(core, frame, `conn:${adapterId}`)
      if (duplicateFrames) {
        // Re-deliver exact same frame (idempotency check)
        ingestEvent(core, frame, `conn:${adapterId}`)
      }
    }

    const codexInit = () => {
      if (childFirst) {
        send({
          adapter_id: 'codex-a',
          harness: 'codex',
          source_kind: 'daemon',
          instance_id: 'codex:sub-1',
          type: 'instance.started',
          payload: {
            initial_reason: 'initialized',
            topology: { parent_instance_id: 'codex:root-1', role: 'subagent', link_confidence: 'explicit' },
            metadata: { cwd: '/Users/dev/agent-deck', title: 'Child Worker' },
          },
        }, 100)
        send({
          adapter_id: 'codex-a',
          harness: 'codex',
          source_kind: 'daemon',
          instance_id: 'codex:sub-1',
          type: 'turn.started',
          payload: { turn_id: 'sub-t1' },
        }, 150)
        send({
          adapter_id: 'codex-a',
          harness: 'codex',
          source_kind: 'daemon',
          instance_id: 'codex:sub-1',
          type: 'hitl.requested',
          payload: { blocker_id: 'blk-sub', kind: 'permission_approval', summary: 'Approve child tool' },
        }, 200)
      }

      send({
        adapter_id: 'codex-a',
        harness: 'codex',
        source_kind: 'daemon',
        instance_id: 'codex:root-1',
        type: 'instance.started',
        payload: {
          initial_reason: 'initialized',
          metadata: { cwd: '/Users/dev/agent-deck', title: 'Root Codex' },
        },
      }, 250)
      send({
        adapter_id: 'codex-a',
        harness: 'codex',
        source_kind: 'daemon',
        instance_id: 'codex:root-1',
        type: 'turn.started',
        payload: { turn_id: 'root-t1' },
      }, 300)
      send({
        adapter_id: 'codex-a',
        harness: 'codex',
        source_kind: 'daemon',
        instance_id: 'codex:root-1',
        type: 'hitl.requested',
        payload: { blocker_id: 'blk-root', kind: 'user_question', summary: 'Confirm plan' },
      }, 350)

      if (!childFirst) {
        send({
          adapter_id: 'codex-a',
          harness: 'codex',
          source_kind: 'daemon',
          instance_id: 'codex:sub-1',
          type: 'instance.started',
          payload: {
            initial_reason: 'initialized',
            topology: { parent_instance_id: 'codex:root-1', role: 'subagent', link_confidence: 'explicit' },
            metadata: { cwd: '/Users/dev/agent-deck', title: 'Child Worker' },
          },
        }, 400)
        send({
          adapter_id: 'codex-a',
          harness: 'codex',
          source_kind: 'daemon',
          instance_id: 'codex:sub-1',
          type: 'turn.started',
          payload: { turn_id: 'sub-t1' },
        }, 450)
        send({
          adapter_id: 'codex-a',
          harness: 'codex',
          source_kind: 'daemon',
          instance_id: 'codex:sub-1',
          type: 'hitl.requested',
          payload: { blocker_id: 'blk-sub', kind: 'permission_approval', summary: 'Approve child tool' },
        }, 500)
      }
    }

    const claudeInit = () => {
      send({
        adapter_id: 'claude-a',
        harness: 'claude',
        source_kind: 'daemon',
        instance_id: 'claude:err-1',
        type: 'instance.started',
        payload: { initial_reason: 'initialized', metadata: { cwd: '/Users/dev/agent-deck', title: 'Claude Error' } },
      }, 260)
      send({
        adapter_id: 'claude-a',
        harness: 'claude',
        source_kind: 'daemon',
        instance_id: 'claude:err-1',
        type: 'turn.started',
        payload: { turn_id: 'cl-t1' },
      }, 310)
      send({
        adapter_id: 'claude-a',
        harness: 'claude',
        source_kind: 'daemon',
        instance_id: 'claude:err-1',
        type: 'error.occurred',
        payload: { kind: 'runtime_error', error_code: 'ERR_SYNTAX', error_message: 'Syntax error' },
      }, 360)
    }

    const agyInit = () => {
      send({
        adapter_id: 'agy-a',
        harness: 'agy',
        source_kind: 'daemon',
        instance_id: 'agy:work-1',
        type: 'instance.started',
        payload: { initial_reason: 'initialized', metadata: { cwd: '/Users/dev/agent-deck', title: 'AGY Worker' } },
      }, 270)
      send({
        adapter_id: 'agy-a',
        harness: 'agy',
        source_kind: 'daemon',
        instance_id: 'agy:work-1',
        type: 'turn.started',
        payload: { turn_id: 'agy-t1' },
      }, 320)
    }

    const steps = reverseHarnesses ? [agyInit, claudeInit, codexInit] : [codexInit, claudeInit, agyInit]
    for (const fn of steps) fn()

    now = baseMs + 2000
    core.tick()
    const snapshot = core.snapshot()
    assert.ok(validReadModel(snapshot), 'MonitorSnapshot must conform to v1 read model')

    return new Map(
      snapshot.sessions.map(session => [
        session.session_id,
        {
          aggregatedState: session.aggregated_state,
          instanceCount: session.instances.length,
          blockerIds: session.instances
            .filter(i => i.lifecycle === 'alive')
            .flatMap(i => i.pending_blockers.map(b => b.blocker_id))
            .sort(),
        },
      ]),
    )
  }

  const canonical = runOrder({ childFirst: false, reverseHarnesses: false, duplicateFrames: false })
  const childFirstAndReversed = runOrder({ childFirst: true, reverseHarnesses: true, duplicateFrames: false })
  const withDuplicates = runOrder({ childFirst: true, reverseHarnesses: true, duplicateFrames: true })

  assert.equal(canonical.size, 3)
  assert.deepEqual(childFirstAndReversed, canonical)
  assert.deepEqual(withDuplicates, canonical)
  assert.deepEqual(canonical.get('codex:root-1'), {
    aggregatedState: 'waiting_input',
    instanceCount: 2,
    blockerIds: ['blk-root', 'blk-sub'],
  })
  assert.deepEqual(canonical.get('claude:err-1'), {
    aggregatedState: 'error',
    instanceCount: 1,
    blockerIds: [],
  })
  assert.deepEqual(canonical.get('agy:work-1'), {
    aggregatedState: 'working',
    instanceCount: 1,
    blockerIds: [],
  })
})
