import assert from 'node:assert/strict'
import { test } from 'node:test'
import {
  assertOpenClawScenarioReplay,
  loadOpenClawDeclaration,
  loadOpenClawScenario,
  validateOpenClawDeclaration,
} from './openclaw-native-replay.mjs'

test('openclaw declaration manifest declares both independent entry points, observable states, unobservable approval blind spot, and boundary scenarios', async () => {
  const declaration = await loadOpenClawDeclaration()
  const errors = await validateOpenClawDeclaration(declaration)
  assert.deepEqual(errors, [], `Declaration validation errors: ${errors.join('; ')}`)

  assert.equal(declaration.harness, 'openclaw')
  assert.equal(declaration.monitorProtocolVersion, '1.0')
  assert.equal(declaration.crossEntryInvariants.independentVerificationRequired, true)

  const entryIds = declaration.entryPoints.map(entry => entry.id)
  assert.deepEqual(entryIds, ['local_interactive_plugin', 'gateway_subscription'])

  const localEntry = declaration.entryPoints.find(entry => entry.id === 'local_interactive_plugin')
  assert.equal(localEntry.entryMethod, 'plugin')
  assert.equal(localEntry.countsTowardNativeCoverage, true)
  assert.ok(!localEntry.observableStates.waiting_input, 'local_interactive_plugin must NOT claim observable waiting_input approval state')
  assert.ok(localEntry.observableStates.idle)
  assert.ok(localEntry.observableStates.working)
  assert.ok(localEntry.observableStates.finished)
  assert.ok(localEntry.observableStates.error)
  assert.ok(localEntry.observableStates.stale)

  const approvalBlindSpot = localEntry.unobservableSignals.find(sig => sig.signal === 'approval_state')
  assert.ok(approvalBlindSpot, 'local_interactive_plugin must declare approval_state as an unobservable signal')
  assert.equal(approvalBlindSpot.declaredBlindSpot, 'approval_state')
  assert.equal(approvalBlindSpot.antiGuessScenarioId, 'openclaw-local-plugin-native')
  assert.match(approvalBlindSpot.reason, /long.*wait|duration|guess|synthes/i)

  const gatewayEntry = declaration.entryPoints.find(entry => entry.id === 'gateway_subscription')
  assert.equal(gatewayEntry.entryMethod, 'gateway')
  assert.equal(gatewayEntry.countsTowardNativeCoverage, true)
  assert.deepEqual(gatewayEntry.observableStates.waiting_input, ['permission_approval'])
  assert.ok(gatewayEntry.observableStates.idle)
  assert.ok(gatewayEntry.observableStates.working)
  assert.ok(gatewayEntry.observableStates.finished)
  assert.ok(gatewayEntry.observableStates.error)
  assert.ok(gatewayEntry.observableStates.stale)
})

test('scenario[openclaw-local-plugin-native] adapter_translation: local interactive plugin reports lifecycle, excludes non-interactive/cron, never guesses approvals on long wait, and isolates entry verification', async () => {
  const scenario = await loadOpenClawScenario('openclaw-local-plugin-native')
  assert.equal(scenario.entryMethod, 'plugin')
  assert.equal(scenario.countsTowardNativeCoverage, true)

  const result = await assertOpenClawScenarioReplay(scenario)
  assert.equal(result.scenarioId, 'openclaw-local-plugin-native')
  assert.equal(result.entryPoint, 'local_interactive_plugin')
  assert.deepEqual(result.verifiedEntryPoints, ['local_interactive_plugin'])
  assert.ok(
    !result.verifiedEntryPoints.includes('gateway_subscription'),
    'Receiving events only from local_interactive_plugin must never mark gateway_subscription verified',
  )

  const longWaitStep = result.steps.find(s => s.stepId === 'local-long-tool-wait-no-guessed-approval')
  assert.ok(longWaitStep)
  const session = longWaitStep.snapshot.sessions.find(s => s.session_id === 'openclaw:agent:main:local-tui-1')
  assert.ok(session)
  assert.equal(session.aggregated_state, 'working')
  assert.equal(session.root_reason, 'running')
  assert.equal(session.instances[0].pending_blockers.length, 0)
  assert.ok(session.instances[0].blind_spots.includes('approval_state'))
})

test('scenario[openclaw-gateway-approvals-native] adapter_translation: gateway subscription excludes cron/heartbeat/background, observes explicit approvals, selectively resolves targets, handles reconnects cleanly, and isolates entry verification', async () => {
  const scenario = await loadOpenClawScenario('openclaw-gateway-approvals-native')
  assert.equal(scenario.entryMethod, 'gateway')
  assert.equal(scenario.countsTowardNativeCoverage, true)

  const result = await assertOpenClawScenarioReplay(scenario)
  assert.equal(result.scenarioId, 'openclaw-gateway-approvals-native')
  assert.equal(result.entryPoint, 'gateway_subscription')
  assert.deepEqual(result.verifiedEntryPoints, ['gateway_subscription'])
  assert.ok(
    !result.verifiedEntryPoints.includes('local_interactive_plugin'),
    'Receiving events only from gateway_subscription must never mark local_interactive_plugin verified',
  )

  const selectiveStep = result.steps.find(s => s.stepId === 'gateway-resolve-first-approval-keeps-second')
  assert.ok(selectiveStep)
  const session = selectiveStep.snapshot.sessions.find(s => s.session_id === 'openclaw:agent:main:tui-ops')
  assert.ok(session)
  assert.equal(session.aggregated_state, 'waiting_input')
  assert.equal(session.root_reason, 'permission_approval')
  assert.deepEqual(
    session.instances[0].pending_blockers.map(b => b.blocker_id),
    ['approval:appr-2'],
  )

  const reconnectStep = result.steps.find(s => s.stepId === 'gateway-reconnect-replays-pending-approval')
  assert.ok(reconnectStep)
  const reconnected = reconnectStep.snapshot.sessions.find(s => s.session_id === 'openclaw:agent:main:tui-ops')
  assert.ok(reconnected)
  assert.equal(reconnected.aggregated_state, 'waiting_input')
  assert.deepEqual(
    reconnected.instances[0].pending_blockers.map(b => b.blocker_id),
    ['approval:appr-2'],
  )
})

test('scenario[openclaw-dual-path-ownership-native] adapter_translation: same task across both paths resolves to one Session, selective approval resolution updates only target, and duplicate cross-path completion emits cleanly', async () => {
  const scenario = await loadOpenClawScenario('openclaw-dual-path-ownership-native')
  assert.equal(scenario.countsTowardNativeCoverage, true)

  const result = await assertOpenClawScenarioReplay(scenario)
  assert.equal(result.scenarioId, 'openclaw-dual-path-ownership-native')
  assert.deepEqual(result.verifiedEntryPoints, ['local_interactive_plugin', 'gateway_subscription'])

  const localOnlyStep = result.steps.find(s => s.stepId === 'dual-path-local-starts-shared-task')
  assert.ok(localOnlyStep)
  assert.deepEqual(localOnlyStep.verifiedEntryPoints, ['local_interactive_plugin'])

  const bothJoinedStep = result.steps.find(s => s.stepId === 'dual-path-gateway-joins-same-task-and-excludes-cron')
  assert.ok(bothJoinedStep)
  assert.equal(bothJoinedStep.snapshot.sessions.length, 2)
  assert.deepEqual(bothJoinedStep.verifiedEntryPoints, ['local_interactive_plugin', 'gateway_subscription'])

  const resolvedTargetStep = result.steps.find(s => s.stepId === 'dual-path-resolve-shared-approval-only-updates-target')
  assert.ok(resolvedTargetStep)
  const shared = resolvedTargetStep.snapshot.sessions.find(s => s.session_id === 'openclaw:agent:main:tui-shared')
  const peer = resolvedTargetStep.snapshot.sessions.find(s => s.session_id === 'openclaw:agent:main:tui-peer')
  assert.equal(shared.aggregated_state, 'working')
  assert.equal(shared.instances[0].pending_blockers.length, 0)
  assert.equal(peer.aggregated_state, 'waiting_input')
  assert.deepEqual(peer.instances[0].pending_blockers.map(b => b.blocker_id), ['approval:appr-peer-1'])
})

test('openclaw declaration manifest scenarioIds and stepIds resolve to valid native scenarios on disk', async () => {
  const declaration = await loadOpenClawDeclaration()
  const loadedById = new Map()
  for (const entry of declaration.entryPoints) {
    for (const scenarioId of entry.scenarioIds) {
      if (!loadedById.has(scenarioId)) {
        const spec = await loadOpenClawScenario(scenarioId)
        assert.equal(spec.countsTowardNativeCoverage, true, `${scenarioId} must count toward native coverage`)
        loadedById.set(scenarioId, spec)
      }
    }
    for (const sig of entry.unobservableSignals) {
      if (sig.antiGuessScenarioId) {
        const spec = loadedById.get(sig.antiGuessScenarioId) ?? await loadOpenClawScenario(sig.antiGuessScenarioId)
        if (sig.antiGuessStepId) {
          assert.ok(
            spec.steps.some(step => step.stepId === sig.antiGuessStepId),
            `Missing anti-guess step ${sig.antiGuessStepId} in ${sig.antiGuessScenarioId}`,
          )
        }
      }
    }
    for (const boundary of entry.boundaryScenarios) {
      const spec = loadedById.get(boundary.scenarioId) ?? await loadOpenClawScenario(boundary.scenarioId)
      assert.ok(
        spec.steps.some(step => step.stepId === boundary.stepId),
        `Missing boundary step ${boundary.stepId} in ${boundary.scenarioId}`,
      )
    }
  }
})

test('openclaw native replay failure diagnostics pinpoint entry point, scenario, step, turn, and checkLocation', async () => {
  const scenario = await loadOpenClawScenario('openclaw-gateway-approvals-native')
  const mutated = structuredClone(scenario)
  const step = mutated.steps.find(s => s.stepId === 'gateway-resolve-first-approval-keeps-second')
  assert.ok(step)
  step.expect.protocol.pendingBlockerCount = 0

  await assert.rejects(
    () => assertOpenClawScenarioReplay(mutated),
    error => {
      assert.match(error.message, /\[entry:\s*gateway_subscription\]/)
      assert.match(error.message, /\[scenario:\s*openclaw-gateway-approvals-native\]/)
      assert.match(error.message, /\[step:\s*gateway-resolve-first-approval-keeps-second\]/)
      assert.match(error.message, /\[turn:\s*run-gw-1\]/)
      assert.match(error.message, /\[checkLocation:\s*adapter_translation\]/)
      return true
    },
  )
})



