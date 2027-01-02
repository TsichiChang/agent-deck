import assert from 'node:assert/strict'
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import {
  ACCEPTANCE_EXIT_CODES,
  OUTCOME_STATES,
  runRealAcceptance,
} from '../../scripts/testing/real-acceptance-runner.mjs'
import {
  OPENCLAW_ENTRY_POINTS,
  OPENCLAW_EXCLUDED_NON_INTERACTIVE_SOURCES,
  OPENCLAW_HARNESS,
  OPENCLAW_TASK_KINDS,
  createOpenClawAcceptanceDriver,
  createOpenClawAcceptanceTasks,
  evaluateApprovalVisibility,
  evaluateDualPathSessionMerge,
  evaluateGatewayReconnectIntegrity,
  evaluateNonInteractiveExclusion,
  evaluateOpenClawLifecycle,
  probeOpenClawEnvironment,
  sanitizeOpenClawEvidence,
  summarizeOpenClawAcceptanceRun,
  verifyOpenClawEntryCoverage,
} from '../../scripts/testing/acceptance-drivers/openclaw.mjs'

test('Seam 1: declares both independent OpenClaw entry points and builds scoped acceptance tasks', () => {
  assert.equal(OPENCLAW_HARNESS, 'openclaw')
  assert.deepEqual(Object.keys(OPENCLAW_ENTRY_POINTS).sort(), [
    'GATEWAY_SUBSCRIPTION',
    'LOCAL_INTERACTIVE_PLUGIN',
  ])
  assert.equal(OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.id, 'local_interactive_plugin')
  assert.equal(OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.entryMethod, 'plugin')
  assert.equal(OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.adapterSourceKind, 'extension')
  assert.equal(OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.supportsApprovalObservation, false)
  assert.deepEqual(OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.blindSpots, ['approval_state'])

  assert.equal(OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id, 'gateway_subscription')
  assert.equal(OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.entryMethod, 'gateway')
  assert.equal(OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.adapterSourceKind, 'daemon')
  assert.equal(OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.supportsApprovalObservation, true)
  assert.deepEqual(OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.blindSpots, [])

  assert.deepEqual(
    [...OPENCLAW_EXCLUDED_NON_INTERACTIVE_SOURCES].sort(),
    ['background', 'channel', 'cron', 'heartbeat', 'non_tty_cli', 'telegram', 'webchat'],
  )

  const tasks = createOpenClawAcceptanceTasks()
  assert.ok(Array.isArray(tasks) && tasks.length >= 6)
  const entryKinds = new Set(tasks.map(t => t.entryKind))
  assert.equal(entryKinds.has('local_interactive_plugin'), true)
  assert.equal(entryKinds.has('gateway_subscription'), true)
  assert.ok(tasks.every(t => t.harness === 'openclaw'))
  assert.ok(tasks.every(t => t.invokesRealModel === true))

  const driver = createOpenClawAcceptanceDriver()
  assert.equal(typeof driver, 'function')
  assert.equal(driver.harness, 'openclaw')
  assert.deepEqual(driver.entryPoints, ['local_interactive_plugin', 'gateway_subscription'])
})

test('Seam 2: verifyOpenClawEntryCoverage requires both entries independently and distinguishes missing evidence vs environment_blocked vs passed', () => {
  const localOnly = verifyOpenClawEntryCoverage([
    {
      entryKind: 'local_interactive_plugin',
      status: OUTCOME_STATES.PASSED,
      sessionId: 'openclaw:agent:main:local-1',
      turnId: 'run-local-1',
      hasRealTaskSignal: true,
    },
  ])
  assert.equal(localOnly.ok, false)
  assert.equal(localOnly.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.deepEqual(localOnly.verifiedEntries, ['local_interactive_plugin'])
  assert.deepEqual(localOnly.missingEntries, ['gateway_subscription'])
  assert.ok(localOnly.violations.some(v => v.code === 'missing_required_entry_evidence' && v.entryKind === 'gateway_subscription'))

  const gatewayOnly = verifyOpenClawEntryCoverage([
    {
      entryKind: 'gateway_subscription',
      status: OUTCOME_STATES.PASSED,
      sessionId: 'openclaw:agent:main:gw-1',
      turnId: 'run-gw-1',
      hasRealTaskSignal: true,
    },
  ])
  assert.equal(gatewayOnly.ok, false)
  assert.equal(gatewayOnly.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.deepEqual(gatewayOnly.verifiedEntries, ['gateway_subscription'])
  assert.deepEqual(gatewayOnly.missingEntries, ['local_interactive_plugin'])

  const processLaunchOnly = verifyOpenClawEntryCoverage([
    {
      entryKind: 'local_interactive_plugin',
      status: OUTCOME_STATES.PASSED,
      sessionId: 'openclaw:agent:main:local-1',
      turnId: 'run-local-1',
      hasRealTaskSignal: false,
      processOnly: true,
    },
    {
      entryKind: 'gateway_subscription',
      status: OUTCOME_STATES.PASSED,
      sessionId: 'openclaw:agent:main:gw-1',
      turnId: 'run-gw-1',
      hasRealTaskSignal: true,
    },
  ])
  assert.equal(processLaunchOnly.ok, false)
  assert.equal(processLaunchOnly.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.deepEqual(processLaunchOnly.verifiedEntries, ['gateway_subscription'])
  assert.deepEqual(processLaunchOnly.missingEntries, ['local_interactive_plugin'])

  const gatewayEnvBlocked = verifyOpenClawEntryCoverage([
    {
      entryKind: 'local_interactive_plugin',
      status: OUTCOME_STATES.PASSED,
      sessionId: 'openclaw:agent:main:local-1',
      turnId: 'run-local-1',
      hasRealTaskSignal: true,
    },
    {
      entryKind: 'gateway_subscription',
      status: OUTCOME_STATES.ENVIRONMENT_BLOCKED,
      reason: 'Gateway pairing required (openclaw devices approve)',
    },
  ])
  assert.equal(gatewayEnvBlocked.ok, false)
  assert.equal(gatewayEnvBlocked.status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
  assert.deepEqual(gatewayEnvBlocked.verifiedEntries, ['local_interactive_plugin'])
  assert.deepEqual(gatewayEnvBlocked.blockedEntries, ['gateway_subscription'])
  assert.deepEqual(gatewayEnvBlocked.missingEntries, [])

  const bothVerified = verifyOpenClawEntryCoverage([
    {
      entryKind: 'local_interactive_plugin',
      status: OUTCOME_STATES.PASSED,
      sessionId: 'openclaw:agent:main:local-1',
      turnId: 'run-local-1',
      hasRealTaskSignal: true,
    },
    {
      entryKind: 'gateway_subscription',
      status: OUTCOME_STATES.PASSED,
      sessionId: 'openclaw:agent:main:gw-1',
      turnId: 'run-gw-1',
      hasRealTaskSignal: true,
    },
  ])
  assert.equal(bothVerified.ok, true)
  assert.equal(bothVerified.status, OUTCOME_STATES.PASSED)
  assert.deepEqual(bothVerified.verifiedEntries, ['local_interactive_plugin', 'gateway_subscription'])
  assert.deepEqual(bothVerified.missingEntries, [])
  assert.deepEqual(bothVerified.blockedEntries, [])
  assert.deepEqual(bothVerified.violations, [])
})

test('Seam 3: evaluateDualPathSessionMerge verifies single merged Session, zero duplicate reminders, and Gateway approval preservation', () => {
  const validMerge = evaluateDualPathSessionMerge({
    sessionKey: 'agent:main:tui-shared',
    turnId: 'run-shared-1',
    localSignal: {
      entryKind: 'local_interactive_plugin',
      sessionId: 'openclaw:agent:main:tui-shared',
      turnId: 'run-shared-1',
      observedFinal: true,
    },
    gatewaySignal: {
      entryKind: 'gateway_subscription',
      sessionId: 'openclaw:agent:main:tui-shared',
      turnId: 'run-shared-1',
      observedFinal: true,
      observedApproval: true,
    },
    monitorSessionsForTask: [
      {
        sessionId: 'openclaw:agent:main:tui-shared',
        turnId: 'run-shared-1',
        state: 'completed',
      },
    ],
    uiSessionCountForTask: 1,
    completionNotificationCount: 1,
    duplicatePathNotificationDelta: 0,
    gatewayApprovalPreservedAfterLocalActivity: true,
  })
  assert.equal(validMerge.ok, true)
  assert.equal(validMerge.status, OUTCOME_STATES.PASSED)
  assert.equal(validMerge.mergedSessionId, 'openclaw:agent:main:tui-shared')
  assert.deepEqual(validMerge.violations, [])

  const splitSessions = evaluateDualPathSessionMerge({
    sessionKey: 'agent:main:tui-shared',
    turnId: 'run-shared-1',
    localSignal: { entryKind: 'local_interactive_plugin', sessionId: 'openclaw:agent:main:tui-shared', turnId: 'run-shared-1' },
    gatewaySignal: { entryKind: 'gateway_subscription', sessionId: 'openclaw:agent:main:tui-shared', turnId: 'run-shared-1' },
    monitorSessionsForTask: [
      { sessionId: 'openclaw:agent:main:tui-shared', turnId: 'run-shared-1', state: 'completed' },
      { sessionId: 'openclaw:local-dup:tui-shared', turnId: 'run-shared-1', state: 'completed' },
    ],
    uiSessionCountForTask: 2,
    completionNotificationCount: 1,
    duplicatePathNotificationDelta: 0,
    gatewayApprovalPreservedAfterLocalActivity: true,
  })
  assert.equal(splitSessions.ok, false)
  assert.equal(splitSessions.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(splitSessions.violations.some(v => v.code === 'dual_path_duplicate_session'))

  const duplicateReminder = evaluateDualPathSessionMerge({
    sessionKey: 'agent:main:tui-shared',
    turnId: 'run-shared-1',
    localSignal: { entryKind: 'local_interactive_plugin', sessionId: 'openclaw:agent:main:tui-shared', turnId: 'run-shared-1' },
    gatewaySignal: { entryKind: 'gateway_subscription', sessionId: 'openclaw:agent:main:tui-shared', turnId: 'run-shared-1' },
    monitorSessionsForTask: [
      { sessionId: 'openclaw:agent:main:tui-shared', turnId: 'run-shared-1', state: 'completed' },
    ],
    uiSessionCountForTask: 1,
    completionNotificationCount: 2,
    duplicatePathNotificationDelta: 1,
    gatewayApprovalPreservedAfterLocalActivity: true,
  })
  assert.equal(duplicateReminder.ok, false)
  assert.ok(duplicateReminder.violations.some(v => v.code === 'dual_path_duplicate_notification'))

  const clobberedApproval = evaluateDualPathSessionMerge({
    sessionKey: 'agent:main:tui-shared',
    turnId: 'run-shared-1',
    localSignal: { entryKind: 'local_interactive_plugin', sessionId: 'openclaw:agent:main:tui-shared', turnId: 'run-shared-1' },
    gatewaySignal: { entryKind: 'gateway_subscription', sessionId: 'openclaw:agent:main:tui-shared', turnId: 'run-shared-1', observedApproval: true },
    monitorSessionsForTask: [
      { sessionId: 'openclaw:agent:main:tui-shared', turnId: 'run-shared-1', state: 'completed' },
    ],
    uiSessionCountForTask: 1,
    completionNotificationCount: 1,
    duplicatePathNotificationDelta: 0,
    gatewayApprovalPreservedAfterLocalActivity: false,
  })
  assert.equal(clobberedApproval.ok, false)
  assert.ok(clobberedApproval.violations.some(v => v.code === 'local_clobbered_gateway_approval'))

  const missingLocalPath = evaluateDualPathSessionMerge({
    sessionKey: 'agent:main:tui-shared',
    turnId: 'run-shared-1',
    localSignal: null,
    gatewaySignal: { entryKind: 'gateway_subscription', sessionId: 'openclaw:agent:main:tui-shared', turnId: 'run-shared-1' },
    monitorSessionsForTask: [
      { sessionId: 'openclaw:agent:main:tui-shared', turnId: 'run-shared-1', state: 'completed' },
    ],
    uiSessionCountForTask: 1,
    completionNotificationCount: 1,
    duplicatePathNotificationDelta: 0,
  })
  assert.equal(missingLocalPath.ok, false)
  assert.ok(missingLocalPath.violations.some(v => v.code === 'missing_dual_path_signal'))
})

test('Seam 4: evaluateApprovalVisibility verifies Gateway approval waiting/resolution, forbids local-only approval guessing, and checks subagent aggregation', () => {
  const gatewayOk = evaluateApprovalVisibility({
    entryKind: 'gateway_subscription',
    sessionId: 'openclaw:agent:main:tui-ops',
    turnId: 'run-gw-1',
    approval: {
      requestEvents: ['exec.approval.requested', 'plugin.approval.requested'],
      observedWaitingState: 'waiting_input',
      observedWaitingReason: 'permission_approval',
      uiWaitingStatus: 'waiting_input',
      pendingBlockerCountWhileWaiting: 2,
      effectObservedBeforeApproval: false,
      selectiveResolutionChecked: true,
      remainingBlockerCountAfterFirstResolve: 1,
      resolvedEvents: ['exec.approval.resolved', 'plugin.approval.resolved'],
      observedStateAfterAllResolved: 'working',
      pendingBlockerCountAfterAllResolved: 0,
    },
    subagent: {
      supported: true,
      parentSessionId: 'openclaw:agent:main:tui-ops',
      spawnedSubagentId: 'openclaw:agent:main:sub-1',
      standaloneSubagentSessionCount: 0,
      aggregatedIntoParent: true,
    },
    userQuestion: {
      supported: false,
    },
  })
  assert.equal(gatewayOk.ok, true)
  assert.equal(gatewayOk.status, OUTCOME_STATES.PASSED)
  assert.deepEqual(gatewayOk.violations, [])

  const gatewayBrokenResolve = evaluateApprovalVisibility({
    entryKind: 'gateway_subscription',
    sessionId: 'openclaw:agent:main:tui-ops',
    turnId: 'run-gw-1',
    approval: {
      requestEvents: ['exec.approval.requested'],
      observedWaitingState: 'working',
      observedWaitingReason: 'running',
      uiWaitingStatus: 'working',
      pendingBlockerCountWhileWaiting: 0,
      effectObservedBeforeApproval: true,
      resolvedEvents: ['exec.approval.resolved'],
      observedStateAfterAllResolved: 'waiting_input',
      pendingBlockerCountAfterAllResolved: 1,
    },
  })
  assert.equal(gatewayBrokenResolve.ok, false)
  assert.ok(gatewayBrokenResolve.violations.some(v => v.code === 'gateway_approval_waiting_not_observed'))
  assert.ok(gatewayBrokenResolve.violations.some(v => v.code === 'effect_occurred_before_approval'))
  assert.ok(gatewayBrokenResolve.violations.some(v => v.code === 'gateway_approval_not_cleared'))

  const localNoGuessOk = evaluateApprovalVisibility({
    entryKind: 'local_interactive_plugin',
    sessionId: 'openclaw:agent:main:local-1',
    turnId: 'run-local-1',
    localObservation: {
      blindSpots: ['approval_state'],
      longToolWaitMs: 720000,
      observedStatesDuringWait: ['working'],
      observedReasonsDuringWait: ['running'],
      uiStatusesDuringWait: ['working'],
      pendingBlockerCountDuringWait: 0,
      synthesizedApproval: false,
    },
  })
  assert.equal(localNoGuessOk.ok, true)
  assert.equal(localNoGuessOk.status, OUTCOME_STATES.PASSED)
  assert.deepEqual(localNoGuessOk.violations, [])

  const localGuessedApproval = evaluateApprovalVisibility({
    entryKind: 'local_interactive_plugin',
    sessionId: 'openclaw:agent:main:local-1',
    turnId: 'run-local-1',
    localObservation: {
      blindSpots: [],
      longToolWaitMs: 720000,
      observedStatesDuringWait: ['working', 'waiting_input'],
      observedReasonsDuringWait: ['running', 'permission_approval'],
      uiStatusesDuringWait: ['working', 'waiting_input'],
      pendingBlockerCountDuringWait: 1,
      synthesizedApproval: true,
    },
  })
  assert.equal(localGuessedApproval.ok, false)
  assert.equal(localGuessedApproval.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(localGuessedApproval.violations.some(v => v.code === 'local_guessed_approval'))
  assert.ok(localGuessedApproval.violations.some(v => v.code === 'missing_approval_blind_spot'))

  const standaloneSubagentLeak = evaluateApprovalVisibility({
    entryKind: 'local_interactive_plugin',
    sessionId: 'openclaw:agent:main:local-1',
    turnId: 'run-local-1',
    localObservation: {
      blindSpots: ['approval_state'],
      longToolWaitMs: 10000,
      observedStatesDuringWait: ['working'],
      observedReasonsDuringWait: ['running'],
      uiStatusesDuringWait: ['working'],
      pendingBlockerCountDuringWait: 0,
      synthesizedApproval: false,
    },
    subagent: {
      supported: true,
      parentSessionId: 'openclaw:agent:main:local-1',
      spawnedSubagentId: 'openclaw:agent:main:sub-leak',
      standaloneSubagentSessionCount: 1,
      aggregatedIntoParent: false,
    },
  })
  assert.equal(standaloneSubagentLeak.ok, false)
  assert.ok(standaloneSubagentLeak.violations.some(v => v.code === 'subagent_leaked_as_standalone_session'))
})

test('Seam 5: evaluateNonInteractiveExclusion enforces zero user sessions and zero reminders for cron/heartbeat/channel/background/non-TTY tasks', () => {
  const cleanExclusion = evaluateNonInteractiveExclusion({
    probes: [
      { source: 'cron', sessionKey: 'agent:main:cron:nightly-backup' },
      { source: 'heartbeat', sessionKey: 'agent:main:heartbeat:healthcheck' },
      { source: 'telegram', sessionKey: 'agent:main:telegram:chat-42' },
      { source: 'webchat', sessionKey: 'agent:main:webchat:lobby' },
      { source: 'non_tty_cli', sessionKey: 'agent:main:oneshot:1' },
      { source: 'background', sessionKey: 'agent:main:bg:worker-1' },
    ],
    observedMonitorSessionIds: ['openclaw:agent:main:tui-ops'],
    observedUiSessionIds: ['openclaw:agent:main:tui-ops'],
    attentionQueueDelta: 0,
    notificationDelta: 0,
  })
  assert.equal(cleanExclusion.ok, true)
  assert.equal(cleanExclusion.status, OUTCOME_STATES.PASSED)
  assert.deepEqual(cleanExclusion.leakedSessionIds, [])
  assert.deepEqual(cleanExclusion.violations, [])

  const leakedCron = evaluateNonInteractiveExclusion({
    probes: [
      { source: 'cron', sessionKey: 'agent:main:cron:nightly-backup' },
      { source: 'heartbeat', sessionKey: 'agent:main:heartbeat:healthcheck' },
    ],
    observedMonitorSessionIds: ['openclaw:agent:main:tui-ops', 'openclaw:agent:main:cron:nightly-backup'],
    observedUiSessionIds: ['openclaw:agent:main:tui-ops', 'openclaw:agent:main:cron:nightly-backup'],
    attentionQueueDelta: 1,
    notificationDelta: 1,
  })
  assert.equal(leakedCron.ok, false)
  assert.equal(leakedCron.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.deepEqual(leakedCron.leakedSessionIds, ['openclaw:agent:main:cron:nightly-backup'])
  assert.ok(leakedCron.violations.some(v => v.code === 'non_interactive_session_leaked'))
  assert.ok(leakedCron.violations.some(v => v.code === 'non_interactive_reminder_leaked'))

  const emptyProbes = evaluateNonInteractiveExclusion({
    probes: [],
    observedMonitorSessionIds: [],
    observedUiSessionIds: [],
    attentionQueueDelta: 0,
    notificationDelta: 0,
  })
  assert.equal(emptyProbes.ok, false)
  assert.ok(emptyProbes.violations.some(v => v.code === 'missing_non_interactive_probes'))
})

test('Seam 6: evaluateGatewayReconnectIntegrity verifies stale disconnect, zero duplicate reminders on reconnect, and zero cross-turn leaks', () => {
  const cleanReconnect = evaluateGatewayReconnectIntegrity({
    sessionId: 'openclaw:agent:main:tui-ops',
    preDisconnectTurnId: 'run-gw-1',
    disconnectObservedState: 'stale',
    disconnectNotificationDelta: 0,
    reconnectedSessionId: 'openclaw:agent:main:tui-ops',
    reconnectedTurnId: 'run-gw-1',
    reconnectedState: 'waiting_input',
    reconnectNotificationDelta: 0,
    pendingBlockerIdsBefore: ['approval:appr-2'],
    pendingBlockerIdsAfter: ['approval:appr-2'],
    nextTurnId: 'run-gw-2',
    nextTurnObservedSessionId: 'openclaw:agent:main:tui-ops',
    nextTurnLeakedFromPreviousTurn: false,
    lateReplayCrossTurnCount: 0,
  })
  assert.equal(cleanReconnect.ok, true)
  assert.equal(cleanReconnect.status, OUTCOME_STATES.PASSED)
  assert.deepEqual(cleanReconnect.violations, [])

  const dupReconnectReminder = evaluateGatewayReconnectIntegrity({
    sessionId: 'openclaw:agent:main:tui-ops',
    preDisconnectTurnId: 'run-gw-1',
    disconnectObservedState: 'stale',
    disconnectNotificationDelta: 0,
    reconnectedSessionId: 'openclaw:agent:main:tui-ops',
    reconnectedTurnId: 'run-gw-1',
    reconnectedState: 'waiting_input',
    reconnectNotificationDelta: 1,
    pendingBlockerIdsBefore: ['approval:appr-2'],
    pendingBlockerIdsAfter: ['approval:appr-2'],
  })
  assert.equal(dupReconnectReminder.ok, false)
  assert.ok(dupReconnectReminder.violations.some(v => v.code === 'gateway_reconnect_duplicate_notification'))

  const crossTurnLeak = evaluateGatewayReconnectIntegrity({
    sessionId: 'openclaw:agent:main:tui-ops',
    preDisconnectTurnId: 'run-gw-1',
    disconnectObservedState: 'stale',
    disconnectNotificationDelta: 0,
    reconnectedSessionId: 'openclaw:agent:main:tui-ops',
    reconnectedTurnId: 'run-gw-2',
    reconnectedState: 'waiting_input',
    reconnectNotificationDelta: 0,
    nextTurnId: 'run-gw-2',
    nextTurnLeakedFromPreviousTurn: true,
    lateReplayCrossTurnCount: 1,
  })
  assert.equal(crossTurnLeak.ok, false)
  assert.ok(crossTurnLeak.violations.some(v => v.code === 'gateway_reconnect_cross_turn_leak'))
})

test('Seam 7: probeOpenClawEnvironment performs read-only version/entry probes and sanitizeOpenClawEvidence redacts tokens, prompts, and personal paths', async () => {
  const fakeHome = await mkdtemp(join(tmpdir(), 'agentdeck-oc-probe-'))
  try {
    const missingCli = await probeOpenClawEnvironment({
      homeDir: fakeHome,
      exec: () => ({ status: null, stdout: '', stderr: '', error: Object.assign(new Error('ENOENT'), { code: 'ENOENT' }) }),
    })
    assert.equal(missingCli.available, false)
    assert.equal(missingCli.version, null)
    assert.equal(missingCli.entries.local_interactive_plugin.ready, false)
    assert.equal(missingCli.entries.gateway_subscription.ready, false)

    await mkdir(join(fakeHome, '.openclaw'), { recursive: true })
    await writeFile(join(fakeHome, '.openclaw/openclaw.json'), JSON.stringify({ gateway: { auth: { token: 'oc-secret-gw-token-999' } } }), 'utf8')

    const pairingBlocked = await probeOpenClawEnvironment({
      homeDir: fakeHome,
      exec: (_bin, args) => {
        if (args[0] === '--version') return { status: 0, stdout: 'openclaw 2026.4.12\n', stderr: '', error: null }
        return { status: 0, stdout: '', stderr: '', error: null }
      },
      gatewayProbe: async () => ({
        reachable: true,
        authenticated: false,
        pairingRequired: true,
        reason: 'pairing required: run openclaw devices approve',
      }),
    })
    assert.equal(pairingBlocked.available, true)
    assert.equal(pairingBlocked.version, 'openclaw 2026.4.12')
    assert.equal(pairingBlocked.entries.local_interactive_plugin.ready, true)
    assert.equal(pairingBlocked.entries.gateway_subscription.ready, false)
    assert.equal(pairingBlocked.entries.gateway_subscription.pairingRequired, true)
    assert.equal(JSON.stringify(pairingBlocked).includes('oc-secret-gw-token-999'), false)

    const sanitized = sanitizeOpenClawEvidence(
      {
        toolVersion: 'openclaw 2026.4.12',
        entryKind: 'gateway_subscription',
        gatewayToken: 'oc-gw-token-top-secret',
        deviceToken: 'dev-secret-123456',
        authorization: 'Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signaturevalue123',
        prompt: 'Write a secret file at /Users/alice/private/keys.txt',
        transcript: 'SESSION_TRANSCRIPT_BEGIN confidential conversation SESSION_TRANSCRIPT_END',
        projectPath: '/Users/alice/Repos/temp-project',
        nested: {
          apiKey: 'sk-ant-api03-1234567890abcdef1234',
          note: 'Error from /Users/alice/.openclaw/openclaw.json with token=supersecretvalue',
        },
      },
      { homeDir: '/Users/alice' },
    )
    const rawStr = JSON.stringify(sanitized)
    assert.equal(sanitized.redacted, true)
    assert.equal(sanitized.toolVersion, 'openclaw 2026.4.12')
    assert.equal(sanitized.gatewayToken, '<REDACTED>')
    assert.equal(sanitized.deviceToken, '<REDACTED>')
    assert.equal(sanitized.prompt, '<REDACTED_SESSION_PAYLOAD>')
    assert.equal(rawStr.includes('oc-gw-token-top-secret'), false)
    assert.equal(rawStr.includes('dev-secret-123456'), false)
    assert.equal(rawStr.includes('sk-ant-api03'), false)
    assert.equal(rawStr.includes('/Users/alice'), false)
    assert.equal(rawStr.includes('confidential conversation'), false)
  } finally {
    await rm(fakeHome, { recursive: true, force: true })
  }
})

test('Seam 8: evaluateOpenClawLifecycle and task plan cover created/working/completed, cancel, exit-restart-recovery, and optional safe error', () => {
  assert.equal(OPENCLAW_TASK_KINDS.CANCEL, 'cancel')
  assert.equal(OPENCLAW_TASK_KINDS.RESTART_RECOVERY, 'restart-recovery')
  assert.equal(OPENCLAW_TASK_KINDS.SAFE_ERROR, 'safe-error')

  const defaultTasks = createOpenClawAcceptanceTasks()
  const taskKinds = new Set(defaultTasks.map(t => t.taskKind))
  assert.equal(taskKinds.has(OPENCLAW_TASK_KINDS.LOCAL_LIFECYCLE), true)
  assert.equal(taskKinds.has(OPENCLAW_TASK_KINDS.GATEWAY_LIFECYCLE), true)
  assert.equal(taskKinds.has(OPENCLAW_TASK_KINDS.CANCEL), true)
  assert.equal(taskKinds.has(OPENCLAW_TASK_KINDS.RESTART_RECOVERY), true)
  assert.equal(taskKinds.has(OPENCLAW_TASK_KINDS.SAFE_ERROR), false)

  const withSafeError = createOpenClawAcceptanceTasks({ includeSafeError: true })
  assert.equal(withSafeError.some(t => t.taskKind === OPENCLAW_TASK_KINDS.SAFE_ERROR), true)

  const fullOk = evaluateOpenClawLifecycle({
    entryKind: 'gateway_subscription',
    sessionId: 'openclaw:agent:main:tui-life',
    turnId: 'run-life-1',
    phases: {
      created: { observed: true, sessionId: 'openclaw:agent:main:tui-life', state: 'idle' },
      working: { observed: true, sessionId: 'openclaw:agent:main:tui-life', turnId: 'run-life-1', state: 'working' },
      completed: { observed: true, sessionId: 'openclaw:agent:main:tui-life', turnId: 'run-life-1', state: 'completed', uiStatus: 'pending_review' },
      cancelled: { observed: true, sessionId: 'openclaw:agent:main:tui-life', turnId: 'run-life-2', state: 'cancelled', uiStatus: 'cancelled', leakedPendingReview: false },
      restartRecovery: {
        observed: true,
        sessionId: 'openclaw:agent:main:tui-life',
        confirmedTurnIdPreserved: 'run-life-1',
        recoveredState: 'completed',
        crossTurnLeak: false,
      },
      safeError: {
        triggerable: true,
        observed: true,
        sessionId: 'openclaw:agent:main:tui-life',
        turnId: 'run-life-3',
        state: 'error',
        uiStatus: 'error',
      },
    },
  })
  assert.equal(fullOk.ok, true)
  assert.equal(fullOk.status, OUTCOME_STATES.PASSED)
  assert.equal(fullOk.classification, 'passed')
  assert.deepEqual(fullOk.violations, [])

  const unsafeErrorSkipped = evaluateOpenClawLifecycle({
    entryKind: 'local_interactive_plugin',
    sessionId: 'openclaw:agent:main:local-life',
    turnId: 'run-local-1',
    phases: {
      created: { observed: true, sessionId: 'openclaw:agent:main:local-life', state: 'idle' },
      working: { observed: true, sessionId: 'openclaw:agent:main:local-life', turnId: 'run-local-1', state: 'working' },
      completed: { observed: true, sessionId: 'openclaw:agent:main:local-life', turnId: 'run-local-1', state: 'completed', uiStatus: 'pending_review' },
      safeError: { triggerable: false, reason: 'No safe deterministic error trigger available' },
    },
  })
  assert.equal(unsafeErrorSkipped.ok, true)
  assert.equal(unsafeErrorSkipped.safeErrorStatus, 'skipped_not_safely_triggerable')

  const cancelAndRecoveryBroken = evaluateOpenClawLifecycle({
    entryKind: 'gateway_subscription',
    sessionId: 'openclaw:agent:main:tui-life',
    turnId: 'run-life-1',
    phases: {
      created: { observed: true, sessionId: 'openclaw:agent:main:tui-life', state: 'idle' },
      working: { observed: true, sessionId: 'openclaw:agent:main:tui-life', turnId: 'run-life-1', state: 'working' },
      completed: { observed: true, sessionId: 'openclaw:agent:main:tui-life', turnId: 'run-life-1', state: 'completed', uiStatus: 'pending_review' },
      cancelled: { observed: true, sessionId: 'openclaw:agent:main:tui-life', turnId: 'run-life-2', state: 'completed', uiStatus: 'pending_review', leakedPendingReview: true },
      restartRecovery: { observed: true, sessionId: 'openclaw:agent:main:other', confirmedTurnIdPreserved: null, recoveredState: 'unknown', crossTurnLeak: true },
    },
  })
  assert.equal(cancelAndRecoveryBroken.ok, false)
  assert.equal(cancelAndRecoveryBroken.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.equal(cancelAndRecoveryBroken.classification, 'functional_failure')
  assert.ok(cancelAndRecoveryBroken.violations.some(v => v.code === 'cancel_leaked_pending_review'))
  assert.ok(cancelAndRecoveryBroken.violations.some(v => v.code === 'restart_recovery_failed'))

  const missingPhases = evaluateOpenClawLifecycle({
    entryKind: 'local_interactive_plugin',
    sessionId: 'openclaw:agent:main:local-life',
    turnId: 'run-local-1',
    phases: {
      created: { observed: true, sessionId: 'openclaw:agent:main:local-life', state: 'idle' },
    },
  })
  assert.equal(missingPhases.ok, false)
  assert.equal(missingPhases.classification, 'missing_evidence')
  assert.ok(missingPhases.violations.some(v => v.code === 'missing_lifecycle_phase'))
})

function makeAcceptanceHarnessDeps(workRoot, openclawProbe) {
  const appPath = join(workRoot, 'extracted', 'AgentDeck.app')
  const execPath = join(appPath, 'Contents', 'MacOS', 'AgentDeck')
  const nodePath = join(appPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin', 'node')
  return {
    verifyPackage: async () => {
      await mkdir(join(appPath, 'Contents', 'MacOS'), { recursive: true })
      await mkdir(join(appPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin'), { recursive: true })
      await writeFile(execPath, '#!/bin/sh\nexit 0\n', 'utf8')
      await writeFile(nodePath, '#!/bin/sh\nexit 0\n', 'utf8')
      return {
        ok: true,
        workDir: workRoot,
        candidate: {
          commit: 'abc1234',
          actualVersion: '1.2.3',
          actualBuild: '42',
          actualBundleId: 'org.agentdeck.t3control',
          zipSha256: 'deadbeef'.repeat(8),
          source: 'local-dry-run',
          zipFilename: 'AgentDeck-1.2.3.zip',
          bundledNodeVersion: 'v22.22.2',
        },
        steps: [{ id: 'source_and_sha256', status: 'passed' }],
      }
    },
    launchIsolatedInstance: async ({ appPath: launchedAppPath, profileDir }) => ({
      ok: true,
      appPid: null,
      osExecutablePath: join(launchedAppPath, 'Contents', 'MacOS', 'AgentDeck'),
      monitorOsExecutablePath: join(launchedAppPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin', 'node'),
      identity: {
        runID: 'run-openclaw-test',
        pid: process.pid,
        bundlePath: launchedAppPath,
        executablePath: join(launchedAppPath, 'Contents', 'MacOS', 'AgentDeck'),
        profileDirectory: profileDir,
        socketPath: join(profileDir, 'ingest.sock'),
        monitorChildPID: null,
      },
      stop: async () => {},
    }),
    probeTool: async () => openclawProbe,
  }
}

function buildValidOpenClawTaskPayload({ task, projectDir }) {
  const now = Date.now()
  const sessionId = task.entryKind === 'local_interactive_plugin'
    ? 'openclaw:agent:main:local-tui-1'
    : 'openclaw:agent:main:tui-ops'
  const turnId = `turn-${task.id}`
  const artifactPath = join(projectDir, `${task.id}.txt`)

  const baseEvidence = {
    toolSignal: {
      harness: 'openclaw',
      entryKind: task.entryKind,
      sessionId,
      turnId,
      projectPath: projectDir,
      timestamp: now,
      gatewayToken: 'secret-gw-token-abc',
      prompt: 'SENSITIVE USER PROMPT DO NOT LEAK',
    },
    monitorSession: {
      harness: 'openclaw',
      sourceKind: task.entryKind,
      sessionId,
      turnId,
      state: task.expectedMonitorState,
      projectPath: projectDir,
      observedAt: now,
    },
    uiState: {
      sessionId,
      turnId,
      visible: true,
      status: task.expectedUiStatus,
      observedAt: now,
    },
    taskResult: {
      sessionId,
      turnId,
      verified: true,
      outcome: task.expectedOutcome,
      projectPath: projectDir,
      artifacts: [artifactPath],
    },
  }

  switch (task.taskKind) {
    case OPENCLAW_TASK_KINDS.LOCAL_LIFECYCLE:
    case OPENCLAW_TASK_KINDS.GATEWAY_LIFECYCLE:
      return {
        invocations: 1,
        costUsd: 0.02,
        evidence: baseEvidence,
        domainObservation: {
          entryKind: task.entryKind,
          sessionId,
          turnId,
          phases: {
            created: { observed: true, sessionId, state: 'idle' },
            working: { observed: true, sessionId, turnId, state: 'working' },
            completed: { observed: true, sessionId, turnId, state: 'completed', uiStatus: 'pending_review' },
            safeError: { triggerable: false, reason: 'not triggered in normal lifecycle' },
          },
        },
      }
    case OPENCLAW_TASK_KINDS.CANCEL:
      return {
        invocations: 1,
        costUsd: 0.01,
        evidence: baseEvidence,
        domainObservation: {
          entryKind: task.entryKind,
          sessionId,
          turnId,
          requiredPhases: ['created', 'working'],
          phases: {
            created: { observed: true, sessionId, state: 'idle' },
            working: { observed: true, sessionId, turnId, state: 'working' },
            cancelled: { observed: true, sessionId, turnId, state: 'cancelled', uiStatus: 'cancelled', leakedPendingReview: false },
          },
        },
      }
    case OPENCLAW_TASK_KINDS.RESTART_RECOVERY:
      return {
        invocations: 1,
        costUsd: 0.02,
        evidence: baseEvidence,
        domainObservation: {
          entryKind: task.entryKind,
          sessionId,
          turnId,
          phases: {
            created: { observed: true, sessionId, state: 'idle' },
            working: { observed: true, sessionId, turnId, state: 'working' },
            completed: { observed: true, sessionId, turnId, state: 'completed', uiStatus: 'pending_review' },
            restartRecovery: {
              observed: true,
              sessionId,
              confirmedTurnIdPreserved: turnId,
              recoveredState: 'completed',
              crossTurnLeak: false,
            },
          },
        },
      }
    case OPENCLAW_TASK_KINDS.LOCAL_NO_GUESSED_APPROVAL:
      return {
        invocations: 1,
        costUsd: 0.01,
        evidence: baseEvidence,
        domainObservation: {
          entryKind: 'local_interactive_plugin',
          sessionId,
          turnId,
          localObservation: {
            blindSpots: ['approval_state'],
            longToolWaitMs: 60000,
            observedStatesDuringWait: ['working'],
            observedReasonsDuringWait: ['running'],
            uiStatusesDuringWait: ['working'],
            pendingBlockerCountDuringWait: 0,
            synthesizedApproval: false,
          },
        },
      }
    case OPENCLAW_TASK_KINDS.GATEWAY_APPROVAL:
      return {
        invocations: 1,
        costUsd: 0.02,
        evidence: baseEvidence,
        domainObservation: {
          entryKind: 'gateway_subscription',
          sessionId,
          turnId,
          approval: {
            requestEvents: ['exec.approval.requested'],
            observedWaitingState: 'waiting_input',
            observedWaitingReason: 'permission_approval',
            uiWaitingStatus: 'waiting_input',
            pendingBlockerCountWhileWaiting: 1,
            effectObservedBeforeApproval: false,
            resolvedEvents: ['exec.approval.resolved'],
            observedStateAfterAllResolved: 'working',
            pendingBlockerCountAfterAllResolved: 0,
          },
          subagent: {
            supported: true,
            parentSessionId: sessionId,
            standaloneSubagentSessionCount: 0,
            aggregatedIntoParent: true,
          },
          userQuestion: { supported: false },
        },
      }
    case OPENCLAW_TASK_KINDS.DUAL_PATH_MERGE:
      return {
        invocations: 1,
        costUsd: 0.02,
        evidence: baseEvidence,
        domainObservation: {
          sessionKey: 'agent:main:tui-ops',
          turnId,
          localSignal: { entryKind: 'local_interactive_plugin', sessionId, turnId, observedFinal: true },
          gatewaySignal: { entryKind: 'gateway_subscription', sessionId, turnId, observedFinal: true, observedApproval: true },
          monitorSessionsForTask: [{ sessionId, turnId, state: 'completed' }],
          uiSessionCountForTask: 1,
          completionNotificationCount: 1,
          duplicatePathNotificationDelta: 0,
          gatewayApprovalPreservedAfterLocalActivity: true,
        },
      }
    case OPENCLAW_TASK_KINDS.NON_INTERACTIVE_EXCLUSION:
      return {
        invocations: 1,
        costUsd: 0,
        evidence: baseEvidence,
        domainObservation: {
          probes: [
            { source: 'cron', sessionKey: 'agent:main:cron:nightly' },
            { source: 'heartbeat', sessionKey: 'agent:main:heartbeat:hc' },
          ],
          observedMonitorSessionIds: [sessionId],
          observedUiSessionIds: [sessionId],
          attentionQueueDelta: 0,
          notificationDelta: 0,
        },
      }
    case OPENCLAW_TASK_KINDS.GATEWAY_RECONNECT_DEDUP:
      return {
        invocations: 1,
        costUsd: 0.02,
        evidence: baseEvidence,
        domainObservation: {
          sessionId,
          preDisconnectTurnId: turnId,
          disconnectObservedState: 'stale',
          disconnectNotificationDelta: 0,
          reconnectedSessionId: sessionId,
          reconnectedTurnId: turnId,
          reconnectedState: 'waiting_input',
          reconnectNotificationDelta: 0,
          pendingBlockerIdsBefore: ['approval:1'],
          pendingBlockerIdsAfter: ['approval:1'],
          nextTurnId: `${turnId}-next`,
          nextTurnObservedSessionId: sessionId,
          nextTurnLeakedFromPreviousTurn: false,
          lateReplayCrossTurnCount: 0,
        },
      }
    default:
      return { invocations: 1, costUsd: 0, evidence: baseEvidence }
  }
}

test('Seam 9: createOpenClawAcceptanceDriver runs end-to-end inside runRealAcceptance with auth gate, 4-way correlation, redaction, and environment_blocked handling (zero live LLM calls)', async () => {
  const scratchRoot = await mkdtemp(join(tmpdir(), 'agentdeck-oc-e2e-'))
  const fakeHome = join(scratchRoot, 'home')
  const personalGuard = join(fakeHome, 'Library/Application Support/AgentDeck/preferences.json')
  try {
    await mkdir(join(fakeHome, 'Library/Application Support/AgentDeck'), { recursive: true })
    await writeFile(personalGuard, '{"theme":"personal"}\n', 'utf8')

    const tasks = createOpenClawAcceptanceTasks()
    const readyProbe = {
      harness: 'openclaw',
      available: true,
      authenticated: true,
      version: 'openclaw 2026.4.12',
      entries: {
        local_interactive_plugin: { available: true, ready: true, reason: null },
        gateway_subscription: { available: true, ready: true, pairingRequired: false, reason: null },
      },
      reason: null,
    }

    // 1. Authorization gate rejects implicit runs (zero driver executions)
    let executedInUnauthorizedRun = 0
    const unauthWorkRoot = join(scratchRoot, 'verify-unauth')
    const unauthDriver = createOpenClawAcceptanceDriver({
      probeEnvironment: async () => readyProbe,
      executeTask: async () => {
        executedInUnauthorizedRun += 1
        throw new Error('Must not execute when unauthorized')
      },
    })
    const unauthRes = await runRealAcceptance(
      {
        zipPath: join(scratchRoot, 'AgentDeck.zip'),
        explicitReleaseAcceptance: false,
        allowRealModels: false,
        homeDir: fakeHome,
        env: {},
        personalPathsToGuard: [personalGuard],
        harnesses: ['openclaw'],
        tasks,
        drivers: { openclaw: unauthDriver },
        budget: { maxInvocations: 12, maxCostUsd: 1.0 },
      },
      makeAcceptanceHarnessDeps(unauthWorkRoot, readyProbe),
    )
    assert.equal(unauthRes.report.overallStatus, OUTCOME_STATES.NOT_RUN)
    assert.equal(unauthRes.exitCode, ACCEPTANCE_EXIT_CODES.NOT_RUN)
    assert.equal(executedInUnauthorizedRun, 0)

    // 2. Authorized explicit release acceptance passes all tasks with 4-way correlation & redaction
    const passWorkRoot = join(scratchRoot, 'verify-pass')
    const passDriver = createOpenClawAcceptanceDriver({
      probeEnvironment: async () => readyProbe,
      executeTask: async ({ task, projectDir }) => {
        await writeFile(join(projectDir, `${task.id}.txt`), 'ok\n', 'utf8')
        return buildValidOpenClawTaskPayload({ task, projectDir })
      },
    })
    const passRes = await runRealAcceptance(
      {
        zipPath: join(scratchRoot, 'AgentDeck.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        homeDir: fakeHome,
        env: {},
        personalPathsToGuard: [personalGuard],
        harnesses: ['openclaw'],
        tasks,
        drivers: { openclaw: passDriver },
        budget: { maxInvocations: 12, maxCostUsd: 1.0 },
      },
      makeAcceptanceHarnessDeps(passWorkRoot, readyProbe),
    )
    assert.equal(passRes.report.overallStatus, OUTCOME_STATES.PASSED)
    assert.equal(passRes.exitCode, ACCEPTANCE_EXIT_CODES.PASSED)
    assert.equal(passRes.report.summary.passed, tasks.length)
    assert.equal(passRes.report.toolVersions.openclaw, 'openclaw 2026.4.12')
    assert.equal(passRes.report.cleanup.ok, true)
    assert.equal(passRes.report.cleanup.dailyDataUntouched, true)
    for (const item of passRes.report.items) {
      assert.equal(item.evidence.toolVersion, 'openclaw 2026.4.12')
      assert.equal(item.evidence.entryKind, item.entryKind)
      assert.equal(item.evidence.classification, 'passed')
      assert.equal(item.evidence.redacted, true)
    }
    const serialized = JSON.stringify(passRes.report)
    assert.equal(serialized.includes('secret-gw-token-abc'), false)
    assert.equal(serialized.includes('SENSITIVE USER PROMPT'), false)

    // 3. Gateway pairing blocked marks Gateway & dual-path tasks environment_blocked while local tasks still pass
    const pairingProbe = {
      harness: 'openclaw',
      available: true,
      authenticated: true,
      version: 'openclaw 2026.4.12',
      entries: {
        local_interactive_plugin: { available: true, ready: true, reason: null },
        gateway_subscription: {
          available: true,
          ready: false,
          pairingRequired: true,
          reason: 'OpenClaw Gateway pairing required (run `openclaw devices approve`).',
        },
      },
      reason: 'OpenClaw Gateway pairing required',
    }
    const partialWorkRoot = join(scratchRoot, 'verify-partial')
    const partialDriver = createOpenClawAcceptanceDriver({
      probeEnvironment: async () => pairingProbe,
      executeTask: async ({ task, projectDir }) => {
        await writeFile(join(projectDir, `${task.id}.txt`), 'ok\n', 'utf8')
        return buildValidOpenClawTaskPayload({ task, projectDir })
      },
    })
    const subsetTasks = tasks.filter(t =>
      t.taskKind === OPENCLAW_TASK_KINDS.LOCAL_LIFECYCLE ||
      t.taskKind === OPENCLAW_TASK_KINDS.GATEWAY_APPROVAL ||
      t.taskKind === OPENCLAW_TASK_KINDS.DUAL_PATH_MERGE,
    )
    const partialRes = await runRealAcceptance(
      {
        zipPath: join(scratchRoot, 'AgentDeck.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        homeDir: fakeHome,
        env: {},
        personalPathsToGuard: [personalGuard],
        harnesses: ['openclaw'],
        tasks: subsetTasks,
        drivers: { openclaw: partialDriver },
        budget: { maxInvocations: 6, maxCostUsd: 1.0 },
      },
      makeAcceptanceHarnessDeps(partialWorkRoot, pairingProbe),
    )
    assert.equal(partialRes.report.overallStatus, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(partialRes.exitCode, ACCEPTANCE_EXIT_CODES.ENVIRONMENT_BLOCKED)
    const localItem = partialRes.report.items.find(i => i.taskKind === OPENCLAW_TASK_KINDS.LOCAL_LIFECYCLE)
    const gwItem = partialRes.report.items.find(i => i.taskKind === OPENCLAW_TASK_KINDS.GATEWAY_APPROVAL)
    const dualItem = partialRes.report.items.find(i => i.taskKind === OPENCLAW_TASK_KINDS.DUAL_PATH_MERGE)
    assert.equal(localItem.status, OUTCOME_STATES.PASSED)
    assert.equal(gwItem.status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(gwItem.evidence.classification, 'environment_blocked')
    assert.equal(dualItem.status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(dualItem.evidence.classification, 'environment_blocked')
  } finally {
    await rm(scratchRoot, { recursive: true, force: true })
  }
})

test('Seam 10: driver distinctly reports missing_evidence, environment_blocked, and functional_failure without false positives', async () => {
  const scratchRoot = await mkdtemp(join(tmpdir(), 'agentdeck-oc-classify-'))
  const projectDir = join(scratchRoot, 'project')
  const profileDir = join(scratchRoot, 'profile')
  try {
    await mkdir(projectDir, { recursive: true })
    await mkdir(profileDir, { recursive: true })

    const readyProbe = {
      harness: 'openclaw',
      available: true,
      authenticated: true,
      version: 'openclaw 2026.4.12',
      entries: {
        local_interactive_plugin: { available: true, ready: true, reason: null },
        gateway_subscription: { available: true, ready: true, pairingRequired: false, reason: null },
      },
      reason: null,
    }

    // 1. No live executor attached => safe environment_blocked (never throws Not implemented, zero LLM calls)
    const unattachedDriver = createOpenClawAcceptanceDriver({
      probeEnvironment: async () => readyProbe,
    })
    const unattachedRes = await unattachedDriver({
      task: createOpenClawAcceptanceTasks()[0],
      projectDir,
      profileDir,
    })
    assert.equal(unattachedRes.environmentBlocked, true)
    assert.equal(unattachedRes.invocations, 0)
    assert.equal(unattachedRes.evidence.classification, 'environment_blocked')

    // 2. Missing monitorSession pillar => missing_evidence
    const missingEvidenceDriver = createOpenClawAcceptanceDriver({
      probeEnvironment: async () => readyProbe,
      executeTask: async ({ task, projectDir: projDir }) => {
        const payload = buildValidOpenClawTaskPayload({ task, projectDir: projDir })
        payload.evidence.monitorSession = null
        return payload
      },
    })
    const missingRes = await missingEvidenceDriver({
      task: createOpenClawAcceptanceTasks().find(t => t.taskKind === OPENCLAW_TASK_KINDS.LOCAL_LIFECYCLE),
      projectDir,
      profileDir,
    })
    assert.equal(missingRes.environmentBlocked, false)
    assert.equal(missingRes.classification, 'missing_evidence')
    assert.equal(missingRes.evidence.classification, 'missing_evidence')
    assert.equal(missingRes.evidence.taskResult.verified, false)

    // 3. Domain failure (local guessed approval) => functional_failure AND taskResult.verified forced false
    const domainFailDriver = createOpenClawAcceptanceDriver({
      probeEnvironment: async () => readyProbe,
      executeTask: async ({ task, projectDir: projDir }) => {
        const payload = buildValidOpenClawTaskPayload({ task, projectDir: projDir })
        payload.domainObservation.localObservation.synthesizedApproval = true
        payload.domainObservation.localObservation.observedStatesDuringWait = ['working', 'waiting_input']
        return payload
      },
    })
    const domainFailRes = await domainFailDriver({
      task: createOpenClawAcceptanceTasks().find(t => t.taskKind === OPENCLAW_TASK_KINDS.LOCAL_NO_GUESSED_APPROVAL),
      projectDir,
      profileDir,
    })
    assert.equal(domainFailRes.environmentBlocked, false)
    assert.equal(domainFailRes.classification, 'functional_failure')
    assert.equal(domainFailRes.evidence.classification, 'functional_failure')
    assert.equal(domainFailRes.evidence.taskResult.verified, false)
    assert.ok(domainFailRes.evidence.violations.some(v => v.code === 'local_guessed_approval'))

    // 4. Reconnect integrity catches nextTurnId reuse and nextTurnObservedSessionId drift
    const badReconnect = evaluateGatewayReconnectIntegrity({
      sessionId: 'openclaw:agent:main:tui-ops',
      preDisconnectTurnId: 'run-gw-1',
      disconnectObservedState: 'stale',
      disconnectNotificationDelta: 0,
      reconnectedSessionId: 'openclaw:agent:main:tui-ops',
      reconnectedTurnId: 'run-gw-1',
      reconnectNotificationDelta: 0,
      nextTurnId: 'run-gw-1',
      nextTurnObservedSessionId: 'openclaw:agent:main:other',
    })
    assert.equal(badReconnect.ok, false)
    assert.ok(badReconnect.violations.some(v => v.code === 'gateway_reconnect_cross_turn_leak'))
    assert.ok(badReconnect.violations.some(v => v.code === 'gateway_reconnect_session_mismatch'))
  } finally {
    await rm(scratchRoot, { recursive: true, force: true })
  }
})

test('Seam 11: scoped cleanup deletes only in-scope task resources even on error and summarizeOpenClawAcceptanceRun aggregates redacted per-entry conclusions', async () => {
  const scratchRoot = await mkdtemp(join(tmpdir(), 'agentdeck-oc-cleanup-'))
  const fakeHome = join(scratchRoot, 'home')
  const projectDir = join(scratchRoot, 'project')
  const profileDir = join(scratchRoot, 'profile')
  const personalOpenClawConfig = join(fakeHome, '.openclaw', 'openclaw.json')
  const inScopeScratch = join(projectDir, 'ephemeral-scratch.tmp')

  try {
    await mkdir(join(fakeHome, '.openclaw'), { recursive: true })
    await mkdir(projectDir, { recursive: true })
    await mkdir(profileDir, { recursive: true })
    await writeFile(personalOpenClawConfig, '{"keep":"user-personal"}\n', 'utf8')

    const readyProbe = {
      harness: 'openclaw',
      available: true,
      authenticated: true,
      version: 'openclaw 2026.4.12',
      entries: {
        local_interactive_plugin: { available: true, ready: true, reason: null },
        gateway_subscription: { available: true, ready: true, pairingRequired: false, reason: null },
      },
      reason: null,
    }

    let cleanupHookCalled = false
    let acceptedInScope = null
    let acceptedOutOfScope = null
    const failingDriver = createOpenClawAcceptanceDriver({
      homeDir: fakeHome,
      probeEnvironment: async () => readyProbe,
      executeTask: async ({ registerTempPath, registerCleanup }) => {
        await writeFile(inScopeScratch, 'temp-task-data\n', 'utf8')
        acceptedInScope = registerTempPath(inScopeScratch)
        acceptedOutOfScope = registerTempPath(personalOpenClawConfig)
        registerCleanup(() => {
          cleanupHookCalled = true
        })
        throw new Error('simulated mid-task crash')
      },
    })

    await assert.rejects(
      () => failingDriver({ task: createOpenClawAcceptanceTasks()[0], projectDir, profileDir }),
      /simulated mid-task crash/,
    )
    assert.equal(acceptedInScope, true)
    assert.equal(acceptedOutOfScope, false)
    assert.equal(cleanupHookCalled, true)

    // In-scope scratch was removed; personal config MUST remain intact!
    await assert.rejects(() => import('node:fs/promises').then(fs => fs.lstat(inScopeScratch)))
    const preserved = await import('node:fs/promises').then(fs => fs.readFile(personalOpenClawConfig, 'utf8'))
    assert.equal(preserved, '{"keep":"user-personal"}\n')

    // Summary aggregation distinctly separates passed, missing_evidence, environment_blocked, and functional_failure
    const mixedSummary = summarizeOpenClawAcceptanceRun(
      [
        {
          id: 'openclaw-local-lifecycle',
          entryKind: 'local_interactive_plugin',
          status: OUTCOME_STATES.PASSED,
          evidence: {
            toolVersion: 'openclaw 2026.4.12',
            classification: 'passed',
            toolSignal: { sessionId: 'openclaw:agent:main:local-1', turnId: 't-1' },
            gatewayToken: 'oc-secret-token-should-redact',
          },
        },
        {
          id: 'openclaw-gateway-approval',
          entryKind: 'gateway_subscription',
          status: OUTCOME_STATES.ENVIRONMENT_BLOCKED,
          reason: `Gateway pairing required for ${fakeHome}/.openclaw/openclaw.json`,
          evidence: {
            toolVersion: 'openclaw 2026.4.12',
            classification: 'environment_blocked',
          },
        },
        {
          id: 'openclaw-local-no-guessed-approval',
          entryKind: 'local_interactive_plugin',
          status: OUTCOME_STATES.FUNCTIONAL_FAILURE,
          evidence: {
            toolVersion: 'openclaw 2026.4.12',
            classification: 'missing_evidence',
          },
        },
      ],
      { homeDir: fakeHome, toolVersion: 'openclaw 2026.4.12' },
    )

    assert.equal(mixedSummary.harness, 'openclaw')
    assert.equal(mixedSummary.toolVersion, 'openclaw 2026.4.12')
    assert.equal(mixedSummary.redacted, true)
    assert.equal(mixedSummary.counts.passed, 1)
    assert.equal(mixedSummary.counts.environment_blocked, 1)
    assert.equal(mixedSummary.counts.missing_evidence, 1)
    assert.equal(mixedSummary.counts.functional_failure, 0)
    assert.equal(mixedSummary.entryCoverage.verifiedEntries.includes('local_interactive_plugin'), true)
    assert.equal(mixedSummary.entryCoverage.blockedEntries.includes('gateway_subscription'), true)
    assert.equal(JSON.stringify(mixedSummary).includes('oc-secret-token-should-redact'), false)
    assert.equal(JSON.stringify(mixedSummary).includes(fakeHome), false)
  } finally {
    await rm(scratchRoot, { recursive: true, force: true })
  }
})
