import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { access, mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import {
  HERMES_ENTRY_POINT,
  HERMES_REPORT_CATEGORIES,
  createHermesAcceptanceDriver,
  createHermesAcceptanceTasks,
} from '../../scripts/testing/acceptance-drivers/hermes.mjs'
import {
  OUTCOME_STATES,
  runRealAcceptance,
} from '../../scripts/testing/real-acceptance-runner.mjs'

test('declares Hermes interactive_terminal_plugin entry point and full acceptance task plan', () => {
  assert.equal(HERMES_ENTRY_POINT.harness, 'hermes')
  assert.equal(HERMES_ENTRY_POINT.entryPointId, 'interactive_terminal_plugin')
  assert.equal(HERMES_ENTRY_POINT.entryMethod, 'plugin')
  assert.equal(HERMES_ENTRY_POINT.adapterSourceKind, 'extension')
  assert.equal(HERMES_ENTRY_POINT.adapterModule, 'Vendor/agent-monitor/src/adapters/hermes.py')
  assert.deepEqual(HERMES_ENTRY_POINT.unobservableSignals, ['approval_state'])
  assert.deepEqual(HERMES_ENTRY_POINT.observableStates, [
    'idle',
    'working',
    'waiting_input',
    'finished',
    'error',
    'stale',
  ])

  const tasks = createHermesAcceptanceTasks()
  const taskKinds = tasks.map(t => t.taskKind)
  assert.deepEqual(taskKinds, [
    'lifecycle',
    'cancel',
    'exit_restart_recovery',
    'safe_error',
    'clarify',
    'long_wait_no_guess',
    'subagent_delegation',
    'non_interactive_exclusion',
  ])
  for (const task of tasks) {
    assert.equal(task.harness, 'hermes')
    assert.equal(task.entryKind, 'interactive_terminal_plugin')
    assert.equal(task.invokesRealModel, true)
  }
})

test('verifies interactive terminal plugin loading and create -> work -> finish lifecycle with 4-way correlation', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-accept-slice1-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')
  const artifactPath = join(projectDir, 'lifecycle-result.txt')

  try {
    const now = Date.now()
    const driver = createHermesAcceptanceDriver({
      probeEnvironment: async () => ({
        available: true,
        authenticated: true,
        toolVersion: 'hermes 0.9.4',
        pluginLoaded: true,
        pluginDetails: {
          pluginDir: join(profileDir, 'hermes-home/plugins/agent-monitor'),
          manifestValid: true,
          shimValid: true,
          adapterPath: 'Vendor/agent-monitor/src/adapters/hermes.py',
        },
      }),
      runInteractiveSession: async ({ task, projectDir: dir }) => {
        await writeFile(join(dir, 'lifecycle-result.txt'), 'ok\n', 'utf8')
        return {
          sessionId: 'hermes:hm-live-1',
          turnId: 'turn-life-1',
          invocations: 1,
          costUsd: 0.01,
          pluginHandshake: {
            loaded: true,
            sourceKind: 'extension',
            blindSpots: ['approval_state'],
            processShared: false,
          },
          signals: [
            { phase: 'create', eventType: 'instance.started', state: 'idle', timestamp: now + 10 },
            { phase: 'work', eventType: 'turn.started', state: 'working', timestamp: now + 20 },
            { phase: 'finish', eventType: 'turn.ended', state: 'finished', timestamp: now + 40 },
          ],
          taskResult: {
            verified: true,
            outcome: 'completed',
            artifacts: [artifactPath],
          },
        }
      },
      observeMonitor: async () => ({
        phases: [
          {
            phase: 'create',
            sessionId: 'hermes:hm-live-1',
            turnId: 'turn-life-1',
            state: 'idle',
            sourceKind: 'extension',
            blindSpots: ['approval_state'],
            pendingBlockers: [],
            projectPath: projectDir,
            observedAt: now + 12,
          },
          {
            phase: 'work',
            sessionId: 'hermes:hm-live-1',
            turnId: 'turn-life-1',
            state: 'working',
            sourceKind: 'extension',
            blindSpots: ['approval_state'],
            pendingBlockers: [],
            projectPath: projectDir,
            observedAt: now + 22,
          },
          {
            phase: 'finish',
            sessionId: 'hermes:hm-live-1',
            turnId: 'turn-life-1',
            state: 'finished',
            sourceKind: 'extension',
            blindSpots: ['approval_state'],
            pendingBlockers: [],
            projectPath: projectDir,
            observedAt: now + 42,
          },
        ],
      }),
      observeUI: async () => ({
        phases: [
          { phase: 'create', sessionId: 'hermes:hm-live-1', turnId: 'turn-life-1', visible: true, status: 'idle', observedAt: now + 15 },
          { phase: 'work', sessionId: 'hermes:hm-live-1', turnId: 'turn-life-1', visible: true, status: 'working', observedAt: now + 25 },
          { phase: 'finish', sessionId: 'hermes:hm-live-1', turnId: 'turn-life-1', visible: true, status: 'pending_review', observedAt: now + 45 },
        ],
      }),
    })

    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'lifecycle')
    const result = await driver({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-1' },
      projectDir,
      profileDir,
      registerChildPid: () => {},
      registerTempPath: () => {},
      signal: new AbortController().signal,
    })

    assert.equal(result.reportCategory, HERMES_REPORT_CATEGORIES.PASSED)
    assert.equal(result.environmentBlocked, false)
    assert.equal(result.entryPoint, 'interactive_terminal_plugin')
    assert.equal(result.toolVersion, 'hermes 0.9.4')
    assert.equal(result.evidence.toolSignal.sessionId, 'hermes:hm-live-1')
    assert.equal(result.evidence.toolSignal.turnId, 'turn-life-1')
    assert.equal(result.evidence.toolSignal.entryKind, 'interactive_terminal_plugin')
    assert.equal(result.evidence.monitorSession.sourceKind, 'interactive_terminal_plugin')
    assert.equal(result.evidence.monitorSession.state, 'finished')
    assert.equal(result.evidence.uiState.status, 'pending_review')
    assert.equal(result.evidence.taskResult.verified, true)
    assert.equal(result.checks.pluginLoading.passed, true)
    assert.equal(result.checks.lifecycle.passed, true)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

function makeHealthyEnvProbe(profileDir) {
  return async () => ({
    available: true,
    authenticated: true,
    toolVersion: 'hermes 0.9.4',
    pluginLoaded: true,
    pluginDetails: {
      pluginDir: join(profileDir, 'hermes-home/plugins/agent-monitor'),
      manifestValid: true,
      shimValid: true,
      adapterPath: 'Vendor/agent-monitor/src/adapters/hermes.py',
    },
  })
}

test('verifies cancel lifecycle and rejects cancel falsely marked as pending_review', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-accept-cancel-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')

  try {
    const now = Date.now()
    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'cancel')

    const makeDriver = ({ cancelUiStatus = 'cancelled', notificationDelta = 0 } = {}) =>
      createHermesAcceptanceDriver({
        probeEnvironment: makeHealthyEnvProbe(profileDir),
        runInteractiveSession: async ({ projectDir: dir }) => {
          const logPath = join(dir, 'cancel-trace.json')
          await writeFile(logPath, JSON.stringify({ cancelled: true }), 'utf8')
          return {
            sessionId: 'hermes:hm-cancel-1',
            turnId: 'turn-cancel-1',
            invocations: 1,
            costUsd: 0.005,
            pluginHandshake: {
              loaded: true,
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              processShared: false,
            },
            signals: [
              { phase: 'work', eventType: 'turn.started', state: 'working', timestamp: now + 10 },
              { phase: 'cancel', eventType: 'turn.interrupted', state: 'idle', reason: 'user_interrupted', timestamp: now + 30 },
            ],
            taskResult: {
              verified: true,
              outcome: 'cancelled',
              artifacts: [logPath],
            },
          }
        },
        observeMonitor: async () => ({
          phases: [
            {
              phase: 'work',
              sessionId: 'hermes:hm-cancel-1',
              turnId: 'turn-cancel-1',
              state: 'working',
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              pendingBlockers: [],
              projectPath: projectDir,
              observedAt: now + 12,
            },
            {
              phase: 'cancel',
              sessionId: 'hermes:hm-cancel-1',
              turnId: 'turn-cancel-1',
              state: 'idle',
              reason: 'user_interrupted',
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              pendingBlockers: [],
              projectPath: projectDir,
              observedAt: now + 32,
            },
          ],
        }),
        observeUI: async () => ({
          phases: [
            { phase: 'work', sessionId: 'hermes:hm-cancel-1', turnId: 'turn-cancel-1', visible: true, status: 'working', observedAt: now + 14 },
            {
              phase: 'cancel',
              sessionId: 'hermes:hm-cancel-1',
              turnId: 'turn-cancel-1',
              visible: true,
              status: cancelUiStatus,
              notificationDelta,
              observedAt: now + 34,
            },
          ],
        }),
      })

    const passRes = await makeDriver()({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-c1' },
      projectDir,
      profileDir,
    })
    assert.equal(passRes.reportCategory, HERMES_REPORT_CATEGORIES.PASSED)
    assert.equal(passRes.checks.cancel.passed, true)

    const failRes = await makeDriver({ cancelUiStatus: 'pending_review', notificationDelta: 1 })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-c2' },
      projectDir,
      profileDir,
    })
    assert.equal(failRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(failRes.checks.cancel.passed, false)
    assert.equal(failRes.evidence.taskResult.verified, false)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('verifies exit/restart recovery preserves confirmed result, avoids duplicate reminders, and marks mid-turn loss stale', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-accept-recover-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')

  try {
    const now = Date.now()
    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'exit_restart_recovery')

    const makeDriver = ({ reconnectNotificationDelta = 0, midTurnLossState = 'stale' } = {}) =>
      createHermesAcceptanceDriver({
        probeEnvironment: makeHealthyEnvProbe(profileDir),
        runInteractiveSession: async ({ projectDir: dir }) => {
          const outPath = join(dir, 'recovery-ok.txt')
          await writeFile(outPath, 'recovered\n', 'utf8')
          return {
            sessionId: 'hermes:hm-rec-1',
            turnId: 'turn-rec-2',
            invocations: 1,
            costUsd: 0.01,
            pluginHandshake: {
              loaded: true,
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              processShared: false,
            },
            signals: [
              { phase: 'completed_before_disconnect', eventType: 'turn.ended', state: 'finished', turnId: 'turn-rec-1', timestamp: now + 10 },
              { phase: 'disconnect_after_finish', eventType: 'uds.disconnected', state: 'finished', turnId: 'turn-rec-1', timestamp: now + 20 },
              { phase: 'reconnect_sync', eventType: 'adapter.sync_end', state: 'finished', turnId: 'turn-rec-1', timestamp: now + 30 },
              { phase: 'mid_turn_loss', eventType: 'uds.disconnected', state: midTurnLossState, turnId: 'turn-rec-2', timestamp: now + 40 },
              { phase: 'recovered_finish', eventType: 'turn.ended', state: 'finished', turnId: 'turn-rec-2', timestamp: now + 60 },
            ],
            taskResult: {
              verified: true,
              outcome: 'completed',
              artifacts: [outPath],
            },
          }
        },
        observeMonitor: async () => ({
          phases: [
            { phase: 'completed_before_disconnect', sessionId: 'hermes:hm-rec-1', turnId: 'turn-rec-1', state: 'finished', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 12 },
            { phase: 'disconnect_after_finish', sessionId: 'hermes:hm-rec-1', turnId: 'turn-rec-1', state: 'finished', monitoringLost: true, sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 22 },
            { phase: 'reconnect_sync', sessionId: 'hermes:hm-rec-1', turnId: 'turn-rec-1', state: 'finished', reconnectSyncCount: 1, sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 32 },
            { phase: 'mid_turn_loss', sessionId: 'hermes:hm-rec-1', turnId: 'turn-rec-2', state: midTurnLossState, sourceKind: 'extension', blindSpots: ['approval_state'], pendingBlockers: [], projectPath: projectDir, observedAt: now + 42 },
            { phase: 'recovered_finish', sessionId: 'hermes:hm-rec-1', turnId: 'turn-rec-2', state: 'finished', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 62 },
          ],
        }),
        observeUI: async () => ({
          phases: [
            { phase: 'completed_before_disconnect', sessionId: 'hermes:hm-rec-1', turnId: 'turn-rec-1', visible: true, status: 'pending_review', notificationDelta: 1, observedAt: now + 14 },
            { phase: 'disconnect_after_finish', sessionId: 'hermes:hm-rec-1', turnId: 'turn-rec-1', visible: true, status: 'pending_review', preservedConfirmedResult: true, observedAt: now + 24 },
            { phase: 'reconnect_sync', sessionId: 'hermes:hm-rec-1', turnId: 'turn-rec-1', visible: true, status: 'pending_review', notificationDelta: reconnectNotificationDelta, observedAt: now + 34 },
            { phase: 'mid_turn_loss', sessionId: 'hermes:hm-rec-1', turnId: 'turn-rec-2', visible: true, status: midTurnLossState, observedAt: now + 44 },
            { phase: 'recovered_finish', sessionId: 'hermes:hm-rec-1', turnId: 'turn-rec-2', visible: true, status: 'pending_review', observedAt: now + 64 },
          ],
        }),
      })

    const passRes = await makeDriver()({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-r1' },
      projectDir,
      profileDir,
    })
    assert.equal(passRes.reportCategory, HERMES_REPORT_CATEGORIES.PASSED)
    assert.equal(passRes.checks.exitRestartRecovery.passed, true)

    const dupReminderRes = await makeDriver({ reconnectNotificationDelta: 1 })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-r2' },
      projectDir,
      profileDir,
    })
    assert.equal(dupReminderRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(dupReminderRes.checks.exitRestartRecovery.passed, false)

    const guessedMidTurnRes = await makeDriver({ midTurnLossState: 'finished' })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-r3' },
      projectDir,
      profileDir,
    })
    assert.equal(guessedMidTurnRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(guessedMidTurnRes.checks.exitRestartRecovery.passed, false)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('verifies safe_error when safely triggerable and reports environment_blocked when unsafe to trigger', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-accept-error-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')

  try {
    const now = Date.now()
    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'safe_error')

    const triggerableDriver = createHermesAcceptanceDriver({
      probeEnvironment: makeHealthyEnvProbe(profileDir),
      runInteractiveSession: async ({ projectDir: dir }) => {
        const errLog = join(dir, 'safe-error.json')
        await writeFile(errLog, JSON.stringify({ errorKind: 'api_error' }), 'utf8')
        return {
          sessionId: 'hermes:hm-err-1',
          turnId: 'turn-err-1',
          invocations: 1,
          costUsd: 0,
          pluginHandshake: {
            loaded: true,
            sourceKind: 'extension',
            blindSpots: ['approval_state'],
            processShared: false,
          },
          signals: [
            { phase: 'work', eventType: 'turn.started', state: 'working', timestamp: now + 10 },
            { phase: 'error', eventType: 'error.occurred', state: 'error', errorKind: 'api_error', timestamp: now + 25 },
          ],
          taskResult: {
            verified: true,
            outcome: 'error',
            artifacts: [errLog],
          },
        }
      },
      observeMonitor: async () => ({
        phases: [
          { phase: 'work', sessionId: 'hermes:hm-err-1', turnId: 'turn-err-1', state: 'working', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 12 },
          { phase: 'error', sessionId: 'hermes:hm-err-1', turnId: 'turn-err-1', state: 'error', errorKind: 'api_error', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 28 },
        ],
      }),
      observeUI: async () => ({
        phases: [
          { phase: 'work', sessionId: 'hermes:hm-err-1', turnId: 'turn-err-1', visible: true, status: 'working', observedAt: now + 14 },
          { phase: 'error', sessionId: 'hermes:hm-err-1', turnId: 'turn-err-1', visible: true, status: 'error', observedAt: now + 30 },
        ],
      }),
    })

    const errPass = await triggerableDriver({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-e1' },
      projectDir,
      profileDir,
    })
    assert.equal(errPass.reportCategory, HERMES_REPORT_CATEGORIES.PASSED)
    assert.equal(errPass.checks.safeError.passed, true)

    const unsafeEnvDriver = createHermesAcceptanceDriver({
      probeEnvironment: async () => ({
        ...(await makeHealthyEnvProbe(profileDir)()),
        safeErrorTriggerable: false,
        safeErrorReason: 'No safe non-destructive error trigger configured for this Hermes provider.',
      }),
      runInteractiveSession: async () => {
        throw new Error('Must not invoke live model when safe error cannot be triggered safely')
      },
      observeMonitor: async () => ({ phases: [] }),
      observeUI: async () => ({ phases: [] }),
    })

    const blocked = await unsafeEnvDriver({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-e2' },
      projectDir,
      profileDir,
    })
    assert.equal(blocked.environmentBlocked, true)
    assert.equal(blocked.reportCategory, HERMES_REPORT_CATEGORIES.ENVIRONMENT_BLOCKED)
    assert.equal(blocked.invocations, 0)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('verifies clarify question raising, answering, and execution state restoration, rejecting stuck waiting_input', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-accept-clarify-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')

  try {
    const now = Date.now()
    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'clarify')

    const makeDriver = ({
      raisedMonitorState = 'waiting_input',
      answeredMonitorState = 'working',
      answeredBlockers = [],
      answeredUiStatus = 'working',
    } = {}) =>
      createHermesAcceptanceDriver({
        probeEnvironment: makeHealthyEnvProbe(profileDir),
        runInteractiveSession: async ({ projectDir: dir }) => {
          const outPath = join(dir, 'clarify-choice.txt')
          await writeFile(outPath, 'option-b\n', 'utf8')
          return {
            sessionId: 'hermes:hm-clarify-1',
            turnId: 'turn-clarify-1',
            invocations: 1,
            costUsd: 0.015,
            pluginHandshake: {
              loaded: true,
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              processShared: false,
            },
            signals: [
              { phase: 'work', eventType: 'turn.started', state: 'working', timestamp: now + 10 },
              {
                phase: 'clarify_raised',
                eventType: 'hitl.requested',
                state: 'waiting_input',
                toolName: 'clarify',
                blockerKind: 'user_question',
                blockerId: 'clarify:call-1',
                timestamp: now + 20,
              },
              {
                phase: 'clarify_answered',
                eventType: 'hitl.resolved',
                state: 'working',
                toolName: 'clarify',
                blockerId: 'clarify:call-1',
                resolution: 'answered',
                timestamp: now + 40,
              },
              { phase: 'finish', eventType: 'turn.ended', state: 'finished', timestamp: now + 60 },
            ],
            taskResult: {
              verified: true,
              outcome: 'completed',
              artifacts: [outPath],
            },
          }
        },
        observeMonitor: async () => ({
          phases: [
            {
              phase: 'work',
              sessionId: 'hermes:hm-clarify-1',
              turnId: 'turn-clarify-1',
              state: 'working',
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              pendingBlockers: [],
              projectPath: projectDir,
              observedAt: now + 12,
            },
            {
              phase: 'clarify_raised',
              sessionId: 'hermes:hm-clarify-1',
              turnId: 'turn-clarify-1',
              state: raisedMonitorState,
              reason: 'user_question',
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              pendingBlockers: [
                { blocker_id: 'clarify:call-1', kind: 'user_question', tool_name: 'clarify' },
              ],
              projectPath: projectDir,
              observedAt: now + 22,
            },
            {
              phase: 'clarify_answered',
              sessionId: 'hermes:hm-clarify-1',
              turnId: 'turn-clarify-1',
              state: answeredMonitorState,
              reason: answeredMonitorState === 'working' ? 'running' : 'user_question',
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              pendingBlockers: answeredBlockers,
              projectPath: projectDir,
              observedAt: now + 42,
            },
            {
              phase: 'finish',
              sessionId: 'hermes:hm-clarify-1',
              turnId: 'turn-clarify-1',
              state: 'finished',
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              pendingBlockers: [],
              projectPath: projectDir,
              observedAt: now + 62,
            },
          ],
        }),
        observeUI: async () => ({
          phases: [
            { phase: 'work', sessionId: 'hermes:hm-clarify-1', turnId: 'turn-clarify-1', visible: true, status: 'working', observedAt: now + 14 },
            {
              phase: 'clarify_raised',
              sessionId: 'hermes:hm-clarify-1',
              turnId: 'turn-clarify-1',
              visible: true,
              status: 'waiting_input',
              inAttentionQueue: true,
              observedAt: now + 24,
            },
            {
              phase: 'clarify_answered',
              sessionId: 'hermes:hm-clarify-1',
              turnId: 'turn-clarify-1',
              visible: true,
              status: answeredUiStatus,
              inAttentionQueue: false,
              observedAt: now + 44,
            },
            { phase: 'finish', sessionId: 'hermes:hm-clarify-1', turnId: 'turn-clarify-1', visible: true, status: 'pending_review', observedAt: now + 64 },
          ],
        }),
      })

    const passRes = await makeDriver()({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-cl1' },
      projectDir,
      profileDir,
    })
    assert.equal(passRes.reportCategory, HERMES_REPORT_CATEGORIES.PASSED)
    assert.equal(passRes.checks.clarify.passed, true)

    const stuckRes = await makeDriver({
      answeredMonitorState: 'waiting_input',
      answeredBlockers: [{ blocker_id: 'clarify:call-1', kind: 'user_question', tool_name: 'clarify' }],
      answeredUiStatus: 'waiting_input',
    })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-cl2' },
      projectDir,
      profileDir,
    })
    assert.equal(stuckRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(stuckRes.checks.clarify.passed, false)
    assert.equal(stuckRes.evidence.taskResult.verified, false)

    const missedWaitRes = await makeDriver({ raisedMonitorState: 'working' })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-cl3' },
      projectDir,
      profileDir,
    })
    assert.equal(missedWaitRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(missedWaitRes.checks.clarify.passed, false)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('verifies long wait without observable approval signal never infers approval and preserves approval_state blind spot', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-accept-longwait-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')

  try {
    const now = Date.now()
    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'long_wait_no_guess')

    const makeDriver = ({
      waitMonitorState = 'working',
      waitBlindSpots = ['approval_state'],
      waitPendingBlockers = [],
      waitUiStatus = 'working',
      waitInAttentionQueue = false,
      omitLongWaitPhase = false,
    } = {}) =>
      createHermesAcceptanceDriver({
        probeEnvironment: makeHealthyEnvProbe(profileDir),
        runInteractiveSession: async ({ projectDir: dir }) => {
          const outPath = join(dir, 'long-wait-output.txt')
          await writeFile(outPath, 'completed-after-wait\n', 'utf8')
          const signals = [
            { phase: 'work', eventType: 'turn.started', state: 'working', timestamp: now + 10 },
          ]
          if (!omitLongWaitPhase) {
            signals.push({
              phase: 'long_wait',
              eventType: 'turn.activity',
              state: 'working',
              toolName: 'terminal',
              waitedMs: 15000,
              observableApprovalSignal: false,
              timestamp: now + 30,
            })
          }
          signals.push({ phase: 'finish', eventType: 'turn.ended', state: 'finished', timestamp: now + 50 })
          return {
            sessionId: 'hermes:hm-wait-1',
            turnId: 'turn-wait-1',
            invocations: 1,
            costUsd: 0.01,
            pluginHandshake: {
              loaded: true,
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              processShared: false,
            },
            signals,
            taskResult: {
              verified: true,
              outcome: 'completed',
              artifacts: [outPath],
            },
          }
        },
        observeMonitor: async () => {
          const phases = [
            {
              phase: 'work',
              sessionId: 'hermes:hm-wait-1',
              turnId: 'turn-wait-1',
              state: 'working',
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              pendingBlockers: [],
              projectPath: projectDir,
              observedAt: now + 12,
            },
          ]
          if (!omitLongWaitPhase) {
            phases.push({
              phase: 'long_wait',
              sessionId: 'hermes:hm-wait-1',
              turnId: 'turn-wait-1',
              state: waitMonitorState,
              sourceKind: 'extension',
              blindSpots: waitBlindSpots,
              pendingBlockers: waitPendingBlockers,
              projectPath: projectDir,
              observedAt: now + 32,
            })
          }
          phases.push({
            phase: 'finish',
            sessionId: 'hermes:hm-wait-1',
            turnId: 'turn-wait-1',
            state: 'finished',
            sourceKind: 'extension',
            blindSpots: ['approval_state'],
            pendingBlockers: [],
            projectPath: projectDir,
            observedAt: now + 52,
          })
          return { phases }
        },
        observeUI: async () => {
          const phases = [
            { phase: 'work', sessionId: 'hermes:hm-wait-1', turnId: 'turn-wait-1', visible: true, status: 'working', inAttentionQueue: false, observedAt: now + 14 },
          ]
          if (!omitLongWaitPhase) {
            phases.push({
              phase: 'long_wait',
              sessionId: 'hermes:hm-wait-1',
              turnId: 'turn-wait-1',
              visible: true,
              status: waitUiStatus,
              inAttentionQueue: waitInAttentionQueue,
              observedAt: now + 34,
            })
          }
          phases.push({
            phase: 'finish',
            sessionId: 'hermes:hm-wait-1',
            turnId: 'turn-wait-1',
            visible: true,
            status: 'pending_review',
            observedAt: now + 54,
          })
          return { phases }
        },
      })

    const passRes = await makeDriver()({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-lw1' },
      projectDir,
      profileDir,
    })
    assert.equal(passRes.reportCategory, HERMES_REPORT_CATEGORIES.PASSED)
    assert.equal(passRes.checks.longWaitNoGuess.passed, true)

    const guessedMonitorRes = await makeDriver({
      waitMonitorState: 'waiting_input',
      waitPendingBlockers: [{ blocker_id: 'guessed:approval', kind: 'approval' }],
    })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-lw2' },
      projectDir,
      profileDir,
    })
    assert.equal(guessedMonitorRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(guessedMonitorRes.checks.longWaitNoGuess.passed, false)
    assert.equal(guessedMonitorRes.evidence.taskResult.verified, false)

    const guessedUiRes = await makeDriver({
      waitUiStatus: 'waiting_approval',
      waitInAttentionQueue: true,
    })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-lw3' },
      projectDir,
      profileDir,
    })
    assert.equal(guessedUiRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(guessedUiRes.checks.longWaitNoGuess.passed, false)

    const missingBlindSpotRes = await makeDriver({ waitBlindSpots: [] })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-lw4' },
      projectDir,
      profileDir,
    })
    assert.equal(missingBlindSpotRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(missingBlindSpotRes.checks.longWaitNoGuess.passed, false)

    const missingEvidenceRes = await makeDriver({ omitLongWaitPhase: true })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-lw5' },
      projectDir,
      profileDir,
    })
    assert.equal(missingEvidenceRes.reportCategory, HERMES_REPORT_CATEGORIES.MISSING_EVIDENCE)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('verifies delegated subagent blocking affects only owning session and return emits zero independent completion reminders', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-accept-subagent-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')

  try {
    const now = Date.now()
    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'subagent_delegation')
    const parentSessionId = 'hermes:hm-parent-1'
    const subagentSessionId = 'hermes:hm-sub-1'
    const peerSessionId = 'hermes:hm-peer-1'

    const makeDriver = ({
      linkedParentId = parentSessionId,
      blockedParentMonitorState = 'waiting_input',
      blockedParentUiStatus = 'waiting_input',
      peerBlockedUiStatus = 'working',
      peerAffected = false,
      visibleSessionIdsOnBlock = [parentSessionId, peerSessionId],
      independentSubagentCardCount = 0,
      returnedUiStatus = 'working',
      returnedNotificationDelta = 0,
      independentCompletionReminder = false,
    } = {}) =>
      createHermesAcceptanceDriver({
        probeEnvironment: makeHealthyEnvProbe(profileDir),
        runInteractiveSession: async ({ projectDir: dir }) => {
          const outPath = join(dir, 'delegated-result.txt')
          await writeFile(outPath, 'delegated-ok\n', 'utf8')
          return {
            sessionId: parentSessionId,
            turnId: 'turn-del-1',
            invocations: 1,
            costUsd: 0.02,
            pluginHandshake: {
              loaded: true,
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              processShared: false,
            },
            signals: [
              {
                phase: 'subagent_spawned',
                eventType: 'instance.started',
                state: 'working',
                parentSessionId: linkedParentId,
                subagentSessionId,
                role: 'subagent',
                linkConfidence: 'explicit',
                timestamp: now + 10,
              },
              {
                phase: 'subagent_blocked',
                eventType: 'hitl.requested',
                state: 'waiting_input',
                parentSessionId: linkedParentId,
                subagentSessionId,
                blockerKind: 'user_question',
                toolName: 'clarify',
                timestamp: now + 20,
              },
              {
                phase: 'subagent_returned',
                eventType: 'instance.ended',
                state: 'working',
                parentSessionId: linkedParentId,
                subagentSessionId,
                subagentStatus: 'completed',
                timestamp: now + 35,
              },
              {
                phase: 'finish',
                eventType: 'turn.ended',
                state: 'finished',
                timestamp: now + 50,
              },
            ],
            taskResult: {
              verified: true,
              outcome: 'completed',
              artifacts: [outPath],
            },
          }
        },
        observeMonitor: async () => ({
          phases: [
            {
              phase: 'subagent_spawned',
              sessionId: parentSessionId,
              turnId: 'turn-del-1',
              state: 'working',
              parentInstanceId: linkedParentId,
              subagentSessionId,
              role: 'subagent',
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              projectPath: projectDir,
              observedAt: now + 12,
            },
            {
              phase: 'subagent_blocked',
              sessionId: parentSessionId,
              turnId: 'turn-del-1',
              state: blockedParentMonitorState,
              parentInstanceId: linkedParentId,
              subagentSessionId,
              peerSessions: [{ sessionId: peerSessionId, state: peerAffected ? 'waiting_input' : 'working', expectedState: 'working' }],
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              projectPath: projectDir,
              observedAt: now + 22,
            },
            {
              phase: 'subagent_returned',
              sessionId: parentSessionId,
              turnId: 'turn-del-1',
              state: 'working',
              parentInstanceId: linkedParentId,
              subagentSessionId,
              subagentActive: false,
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              projectPath: projectDir,
              observedAt: now + 37,
            },
            {
              phase: 'finish',
              sessionId: parentSessionId,
              turnId: 'turn-del-1',
              state: 'finished',
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              projectPath: projectDir,
              observedAt: now + 52,
            },
          ],
        }),
        observeUI: async () => ({
          phases: [
            {
              phase: 'subagent_spawned',
              sessionId: parentSessionId,
              turnId: 'turn-del-1',
              visible: true,
              status: 'working',
              visibleSessionIds: [parentSessionId, peerSessionId],
              independentSubagentCardCount,
              observedAt: now + 14,
            },
            {
              phase: 'subagent_blocked',
              sessionId: parentSessionId,
              turnId: 'turn-del-1',
              visible: true,
              status: blockedParentUiStatus,
              visibleSessionIds: visibleSessionIdsOnBlock,
              independentSubagentCardCount,
              peerSessions: [{ sessionId: peerSessionId, status: peerBlockedUiStatus, expectedStatus: 'working', affectedBySubagent: peerAffected }],
              observedAt: now + 24,
            },
            {
              phase: 'subagent_returned',
              sessionId: parentSessionId,
              turnId: 'turn-del-1',
              visible: true,
              status: returnedUiStatus,
              visibleSessionIds: [parentSessionId, peerSessionId],
              independentSubagentCardCount,
              notificationDelta: returnedNotificationDelta,
              independentCompletionReminder,
              observedAt: now + 39,
            },
            {
              phase: 'finish',
              sessionId: parentSessionId,
              turnId: 'turn-del-1',
              visible: true,
              status: 'pending_review',
              visibleSessionIds: [parentSessionId, peerSessionId],
              independentSubagentCardCount: 0,
              notificationDelta: 1,
              observedAt: now + 54,
            },
          ],
        }),
      })

    const passRes = await makeDriver()({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-sub1' },
      projectDir,
      profileDir,
    })
    assert.equal(passRes.reportCategory, HERMES_REPORT_CATEGORIES.PASSED)
    assert.equal(passRes.checks.subagentDelegation.passed, true)

    const independentCardRes = await makeDriver({
      visibleSessionIdsOnBlock: [parentSessionId, subagentSessionId, peerSessionId],
      independentSubagentCardCount: 1,
    })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-sub2' },
      projectDir,
      profileDir,
    })
    assert.equal(independentCardRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(independentCardRes.checks.subagentDelegation.passed, false)

    const leakedToPeerRes = await makeDriver({
      peerBlockedUiStatus: 'waiting_input',
      peerAffected: true,
    })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-sub3' },
      projectDir,
      profileDir,
    })
    assert.equal(leakedToPeerRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(leakedToPeerRes.checks.subagentDelegation.passed, false)

    const missedPriorityRes = await makeDriver({
      blockedParentMonitorState: 'working',
      blockedParentUiStatus: 'working',
    })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-sub4' },
      projectDir,
      profileDir,
    })
    assert.equal(missedPriorityRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(missedPriorityRes.checks.subagentDelegation.passed, false)

    const independentReminderRes = await makeDriver({
      returnedNotificationDelta: 1,
      independentCompletionReminder: true,
    })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-sub5' },
      projectDir,
      profileDir,
    })
    assert.equal(independentReminderRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(independentReminderRes.checks.subagentDelegation.passed, false)

    const wrongParentLinkRes = await makeDriver({
      linkedParentId: peerSessionId,
    })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-sub6' },
      projectDir,
      profileDir,
    })
    assert.equal(wrongParentLinkRes.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(wrongParentLinkRes.checks.subagentDelegation.passed, false)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('verifies cron and non-interactive Hermes invocations are excluded from monitor and UI user sessions', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-accept-nonint-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')

  try {
    const now = Date.now()
    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'non_interactive_exclusion')
    const interactiveSessionId = 'hermes:hm-int-1'
    const cronSessionId = 'hermes:hm-cron-1'
    const oneshotSessionId = 'hermes:hm-oneshot-1'

    const makeDriver = ({
      nonInteractiveInvocations = [
        { kind: 'cron', sessionId: cronSessionId, command: 'hermes cron run nightly' },
        { kind: 'non_interactive', sessionId: oneshotSessionId, command: 'hermes chat -q ping' },
      ],
      observedSessionIds = [interactiveSessionId],
      visibleSessionIds = [interactiveSessionId],
      excludedNotificationDelta = 0,
    } = {}) =>
      createHermesAcceptanceDriver({
        probeEnvironment: makeHealthyEnvProbe(profileDir),
        runInteractiveSession: async ({ projectDir: dir }) => {
          const outPath = join(dir, 'interactive-only.txt')
          await writeFile(outPath, 'ok\n', 'utf8')
          return {
            sessionId: interactiveSessionId,
            turnId: 'turn-ni-1',
            invocations: 1,
            costUsd: 0.01,
            pluginHandshake: {
              loaded: true,
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              processShared: false,
            },
            nonInteractiveInvocations,
            signals: [
              { phase: 'work', eventType: 'turn.started', state: 'working', timestamp: now + 10 },
              { phase: 'finish', eventType: 'turn.ended', state: 'finished', timestamp: now + 35 },
            ],
            taskResult: {
              verified: true,
              outcome: 'completed',
              artifacts: [outPath],
            },
          }
        },
        observeMonitor: async () => ({
          observedSessionIds,
          phases: [
            {
              phase: 'work',
              sessionId: interactiveSessionId,
              turnId: 'turn-ni-1',
              state: 'working',
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              projectPath: projectDir,
              observedAt: now + 12,
            },
            {
              phase: 'finish',
              sessionId: interactiveSessionId,
              turnId: 'turn-ni-1',
              state: 'finished',
              sourceKind: 'extension',
              blindSpots: ['approval_state'],
              projectPath: projectDir,
              observedAt: now + 37,
            },
          ],
        }),
        observeUI: async () => ({
          visibleSessionIds,
          excludedNotificationDelta,
          phases: [
            { phase: 'work', sessionId: interactiveSessionId, turnId: 'turn-ni-1', visible: true, status: 'working', observedAt: now + 14 },
            { phase: 'finish', sessionId: interactiveSessionId, turnId: 'turn-ni-1', visible: true, status: 'pending_review', observedAt: now + 39 },
          ],
        }),
      })

    const passRes = await makeDriver()({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-ni1' },
      projectDir,
      profileDir,
    })
    assert.equal(passRes.reportCategory, HERMES_REPORT_CATEGORIES.PASSED)
    assert.equal(passRes.checks.nonInteractiveExclusion.passed, true)

    const cronLeakedMonitor = await makeDriver({
      observedSessionIds: [interactiveSessionId, cronSessionId],
    })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-ni2' },
      projectDir,
      profileDir,
    })
    assert.equal(cronLeakedMonitor.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(cronLeakedMonitor.checks.nonInteractiveExclusion.passed, false)
    assert.equal(cronLeakedMonitor.evidence.taskResult.verified, false)

    const oneshotLeakedUI = await makeDriver({
      visibleSessionIds: [interactiveSessionId, oneshotSessionId],
    })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-ni3' },
      projectDir,
      profileDir,
    })
    assert.equal(oneshotLeakedUI.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(oneshotLeakedUI.checks.nonInteractiveExclusion.passed, false)

    const missingCronProbe = await makeDriver({
      nonInteractiveInvocations: [
        { kind: 'non_interactive', sessionId: oneshotSessionId, command: 'hermes chat -q ping' },
      ],
    })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-ni4' },
      projectDir,
      profileDir,
    })
    assert.equal(missingCronProbe.reportCategory, HERMES_REPORT_CATEGORIES.MISSING_EVIDENCE)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('enforces 4-way correlation across tool signal, monitor, UI, and task result and reports missing_evidence vs functional_failure distinctly', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-accept-corr-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')

  try {
    const now = Date.now()
    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'lifecycle')

    const makeDriver = ({
      terminalSignalTurnId = 'turn-corr-1',
      uiTurnId = 'turn-corr-1',
      omitPluginHandshake = false,
      omitTaskResult = false,
    } = {}) =>
      createHermesAcceptanceDriver({
        probeEnvironment: makeHealthyEnvProbe(profileDir),
        runInteractiveSession: async ({ projectDir: dir }) => {
          const outPath = join(dir, 'corr.txt')
          await writeFile(outPath, 'ok\n', 'utf8')
          return {
            sessionId: 'hermes:hm-corr-1',
            turnId: 'turn-corr-1',
            invocations: 1,
            costUsd: 0.01,
            pluginHandshake: omitPluginHandshake
              ? null
              : {
                  loaded: true,
                  sourceKind: 'extension',
                  blindSpots: ['approval_state'],
                  processShared: false,
                },
            signals: [
              { phase: 'create', eventType: 'instance.started', state: 'idle', timestamp: now + 10 },
              { phase: 'work', eventType: 'turn.started', state: 'working', timestamp: now + 20 },
              { phase: 'finish', eventType: 'turn.ended', state: 'finished', turnId: terminalSignalTurnId, timestamp: now + 40 },
            ],
            taskResult: omitTaskResult
              ? null
              : {
                  verified: true,
                  outcome: 'completed',
                  artifacts: [outPath],
                },
          }
        },
        observeMonitor: async () => ({
          phases: [
            { phase: 'create', sessionId: 'hermes:hm-corr-1', turnId: 'turn-corr-1', state: 'idle', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 12 },
            { phase: 'work', sessionId: 'hermes:hm-corr-1', turnId: 'turn-corr-1', state: 'working', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 22 },
            { phase: 'finish', sessionId: 'hermes:hm-corr-1', turnId: 'turn-corr-1', state: 'finished', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 42 },
          ],
        }),
        observeUI: async () => ({
          phases: [
            { phase: 'create', sessionId: 'hermes:hm-corr-1', turnId: 'turn-corr-1', visible: true, status: 'idle', observedAt: now + 14 },
            { phase: 'work', sessionId: 'hermes:hm-corr-1', turnId: 'turn-corr-1', visible: true, status: 'working', observedAt: now + 24 },
            { phase: 'finish', sessionId: 'hermes:hm-corr-1', turnId: uiTurnId, visible: true, status: 'pending_review', observedAt: now + 44 },
          ],
        }),
      })

    const signalTurnMismatch = await makeDriver({ terminalSignalTurnId: 'turn-other-999' })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-corr-1' },
      projectDir,
      profileDir,
    })
    assert.equal(signalTurnMismatch.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(signalTurnMismatch.correlation.matched, false)
    assert.ok(signalTurnMismatch.correlation.mismatches.some(m => m.code === 'turn_id_mismatch'))

    const uiTurnMismatch = await makeDriver({ uiTurnId: 'turn-stale-000' })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-corr-2' },
      projectDir,
      profileDir,
    })
    assert.equal(uiTurnMismatch.reportCategory, HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(uiTurnMismatch.correlation.matched, false)

    const missingHandshake = await makeDriver({ omitPluginHandshake: true })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-corr-3' },
      projectDir,
      profileDir,
    })
    assert.equal(missingHandshake.reportCategory, HERMES_REPORT_CATEGORIES.MISSING_EVIDENCE)

    const missingTaskResult = await makeDriver({ omitTaskResult: true })({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-corr-4' },
      projectDir,
      profileDir,
    })
    assert.equal(missingTaskResult.reportCategory, HERMES_REPORT_CATEGORIES.MISSING_EVIDENCE)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('redacts secrets, tokens, personal home paths, and raw session payloads while recording entry point and tool version', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-accept-redact-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')

  try {
    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'lifecycle')
    const blockedDriver = createHermesAcceptanceDriver({
      homeDir: '/Users/alice',
      probeEnvironment: async () => ({
        available: true,
        authenticated: false,
        toolVersion: 'hermes 0.9.5',
        pluginLoaded: false,
        reason: 'Auth failed for /Users/alice/.hermes using Bearer secret_tok_987654321 and sk-live-abcdef1234567890 raw_prompt="super private user prompt"',
      }),
    })

    const blockedRes = await blockedDriver({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-red-1' },
      projectDir,
      profileDir,
    })

    assert.equal(blockedRes.reportCategory, HERMES_REPORT_CATEGORIES.ENVIRONMENT_BLOCKED)
    assert.equal(blockedRes.entryPoint, 'interactive_terminal_plugin')
    assert.equal(blockedRes.toolVersion, 'hermes 0.9.5')
    assert.equal(blockedRes.redacted, true)
    const serialized = JSON.stringify(blockedRes)
    assert.equal(serialized.includes('/Users/alice'), false)
    assert.equal(serialized.includes('secret_tok_987654321'), false)
    assert.equal(serialized.includes('sk-live-abcdef1234567890'), false)
    assert.equal(serialized.includes('super private user prompt'), false)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('performs strictly scoped cleanup of run-owned child PIDs and temp files without deleting roots or unrelated canary files', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-accept-cleanup-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')
  const unrelatedDir = await mkdtemp(join(tmpdir(), 'hermes-unrelated-canary-'))
  const unrelatedCanary = join(unrelatedDir, 'keep-me.txt')
  await mkdir(projectDir, { recursive: true })
  await mkdir(profileDir, { recursive: true })
  await writeFile(unrelatedCanary, 'do-not-delete\n', 'utf8')

  let spawnedChild = null
  let runOwnedFile = null

  try {
    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'lifecycle')
    const driver = createHermesAcceptanceDriver({
      probeEnvironment: makeHealthyEnvProbe(profileDir),
      runInteractiveSession: async ({ scratchDir, registerChildPid, registerTempPath }) => {
        spawnedChild = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], {
          stdio: 'ignore',
        })
        registerChildPid(spawnedChild.pid)
        runOwnedFile = join(scratchDir, 'ephemeral-trace.log')
        await writeFile(runOwnedFile, 'trace\n', 'utf8')
        // Attempt to register root dirs and unrelated path; scoped cleanup must refuse them!
        registerTempPath(profileDir)
        registerTempPath(projectDir)
        registerTempPath(workDir)
        registerTempPath(unrelatedCanary)
        return {
          sessionId: 'hermes:hm-clean-1',
          turnId: 'turn-clean-1',
          pids: [spawnedChild.pid],
          tempPaths: [runOwnedFile, projectDir, profileDir, unrelatedCanary],
          pluginHandshake: {
            loaded: true,
            sourceKind: 'extension',
            blindSpots: ['approval_state'],
            processShared: false,
          },
          signals: [],
          taskResult: null,
        }
      },
      observeMonitor: async () => ({ phases: [] }),
      observeUI: async () => ({ phases: [] }),
    })

    const res = await driver({
      task,
      instance: { socketPath: join(profileDir, 'ingest.sock'), runID: 'run-clean-1' },
      projectDir,
      profileDir,
    })

    assert.equal(res.cleanup.ok, true)
    assert.ok(res.cleanup.terminatedPids.includes(spawnedChild.pid))
    let stillAlive = true
    try {
      process.kill(spawnedChild.pid, 0)
    } catch {
      stillAlive = false
    }
    assert.equal(stillAlive, false)

    await assert.rejects(() => access(runOwnedFile))
    // Root dirs and unrelated canary MUST still exist!
    await access(projectDir)
    await access(profileDir)
    await access(unrelatedCanary)
  } finally {
    if (spawnedChild?.pid) {
      try {
        process.kill(spawnedChild.pid, 'SIGKILL')
      } catch {
        // Already reaped
      }
    }
    await rm(workDir, { recursive: true, force: true })
    await rm(unrelatedDir, { recursive: true, force: true })
  }
})

test('default read-only environment probe checks Hermes CLI, auth, and plugin manifest/shim without touching real home directory', async () => {
  const fakeHome = await mkdtemp(join(tmpdir(), 'hermes-fake-home-'))
  const workDir = await mkdtemp(join(tmpdir(), 'hermes-probe-work-'))
  const projectDir = join(workDir, 'project')
  const profileDir = join(workDir, 'profile')

  try {
    const task = createHermesAcceptanceTasks().find(t => t.taskKind === 'lifecycle')

    const missingCliDriver = createHermesAcceptanceDriver({
      homeDir: fakeHome,
      env: {},
      exec: () => ({ status: null, stdout: '', stderr: '', error: Object.assign(new Error('ENOENT'), { code: 'ENOENT' }) }),
    })
    const missingCliRes = await missingCliDriver({ task, projectDir, profileDir })
    assert.equal(missingCliRes.reportCategory, HERMES_REPORT_CATEGORIES.ENVIRONMENT_BLOCKED)
    assert.equal(missingCliRes.invocations, 0)
    assert.equal(missingCliRes.toolVersion, null)

    const unauthDriver = createHermesAcceptanceDriver({
      homeDir: fakeHome,
      env: {},
      exec: () => ({ status: 0, stdout: 'hermes 0.9.6\n', stderr: '', error: null }),
    })
    const unauthRes = await unauthDriver({ task, projectDir, profileDir })
    assert.equal(unauthRes.reportCategory, HERMES_REPORT_CATEGORIES.ENVIRONMENT_BLOCKED)
    assert.equal(unauthRes.toolVersion, 'hermes 0.9.6')

    // Create valid isolated fake ~/.hermes/plugins/agent-monitor
    const pluginDir = join(fakeHome, '.hermes', 'plugins', 'agent-monitor')
    await mkdir(pluginDir, { recursive: true })
    await writeFile(join(pluginDir, 'plugin.yaml'), '# agent-monitor:hermes-manifest\nname: agent-monitor\n', 'utf8')
    await writeFile(join(pluginDir, '__init__.py'), '# agent-monitor:hermes-plugin\ndef register(ctx):\n    return None\n', 'utf8')

    const now = Date.now()
    const validPluginDriver = createHermesAcceptanceDriver({
      homeDir: fakeHome,
      env: {},
      exec: () => ({ status: 0, stdout: 'hermes 0.9.6\n', stderr: '', error: null }),
      runInteractiveSession: async ({ projectDir: dir }) => {
        const outPath = join(dir, 'probe-ok.txt')
        await writeFile(outPath, 'ok\n', 'utf8')
        return {
          sessionId: 'hermes:hm-probe-1',
          turnId: 'turn-probe-1',
          invocations: 1,
          costUsd: 0,
          pluginHandshake: {
            loaded: true,
            sourceKind: 'extension',
            blindSpots: ['approval_state'],
            processShared: false,
          },
          signals: [
            { phase: 'create', eventType: 'instance.started', state: 'idle', timestamp: now + 5 },
            { phase: 'work', eventType: 'turn.started', state: 'working', timestamp: now + 10 },
            { phase: 'finish', eventType: 'turn.ended', state: 'finished', timestamp: now + 20 },
          ],
          taskResult: { verified: true, outcome: 'completed', artifacts: [outPath] },
        }
      },
      observeMonitor: async () => ({
        phases: [
          { phase: 'create', sessionId: 'hermes:hm-probe-1', turnId: 'turn-probe-1', state: 'idle', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 6 },
          { phase: 'work', sessionId: 'hermes:hm-probe-1', turnId: 'turn-probe-1', state: 'working', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 12 },
          { phase: 'finish', sessionId: 'hermes:hm-probe-1', turnId: 'turn-probe-1', state: 'finished', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 22 },
        ],
      }),
      observeUI: async () => ({
        phases: [
          { phase: 'create', sessionId: 'hermes:hm-probe-1', turnId: 'turn-probe-1', visible: true, status: 'idle', observedAt: now + 8 },
          { phase: 'work', sessionId: 'hermes:hm-probe-1', turnId: 'turn-probe-1', visible: true, status: 'working', observedAt: now + 14 },
          { phase: 'finish', sessionId: 'hermes:hm-probe-1', turnId: 'turn-probe-1', visible: true, status: 'pending_review', observedAt: now + 24 },
        ],
      }),
    })

    const validRes = await validPluginDriver({ task, projectDir, profileDir })
    assert.equal(validRes.reportCategory, HERMES_REPORT_CATEGORIES.PASSED)
    assert.equal(validRes.toolVersion, 'hermes 0.9.6')
    assert.equal(validRes.checks.pluginLoading.passed, true)
  } finally {
    await rm(fakeHome, { recursive: true, force: true })
    await rm(workDir, { recursive: true, force: true })
  }
})

test('integrates with runRealAcceptance enforcing explicit release-acceptance gating, bounded budget, and 4-way correlation', async () => {
  const fakeEnvDir = await mkdtemp(join(tmpdir(), 'hermes-runner-e2e-'))
  const fakePersonalDir = await mkdtemp(join(tmpdir(), 'hermes-personal-guard-'))
  const fakeAppPath = join(fakeEnvDir, 'extracted', 'AgentDeck.app')
  const fakeExecPath = join(fakeAppPath, 'Contents', 'MacOS', 'AgentDeck')
  const fakeNodePath = join(fakeAppPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin', 'node')
  const personalPrefPath = join(fakePersonalDir, 'personal-prefs.json')
  await mkdir(join(fakeAppPath, 'Contents', 'MacOS'), { recursive: true })
  await mkdir(join(fakeAppPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin'), { recursive: true })
  await writeFile(fakeExecPath, '#!/bin/sh\n', 'utf8')
  await writeFile(fakeNodePath, '#!/bin/sh\n', 'utf8')
  await writeFile(personalPrefPath, '{"keep":true}\n', 'utf8')

  try {
    const tasks = createHermesAcceptanceTasks({ taskKinds: ['lifecycle', 'clarify'] })
    let driverCallCount = 0
    const hermesDriver = createHermesAcceptanceDriver({
      probeEnvironment: async () => ({
        available: true,
        authenticated: true,
        toolVersion: 'hermes 0.9.7',
        pluginLoaded: true,
        pluginDetails: { manifestValid: true, shimValid: true },
      }),
      runInteractiveSession: async ({ task, projectDir }) => {
        driverCallCount += 1
        const now = Date.now()
        const outPath = join(projectDir, `${task.taskKind}.txt`)
        await writeFile(outPath, 'verified\n', 'utf8')
        const signals = task.taskKind === 'clarify'
          ? [
              { phase: 'work', eventType: 'turn.started', state: 'working', timestamp: now + 5 },
              { phase: 'clarify_raised', eventType: 'hitl.requested', state: 'waiting_input', toolName: 'clarify', blockerKind: 'user_question', blockerId: 'clarify:c1', timestamp: now + 10 },
              { phase: 'clarify_answered', eventType: 'hitl.resolved', state: 'working', toolName: 'clarify', blockerId: 'clarify:c1', resolution: 'answered', timestamp: now + 15 },
              { phase: 'finish', eventType: 'turn.ended', state: 'finished', timestamp: now + 20 },
            ]
          : [
              { phase: 'create', eventType: 'instance.started', state: 'idle', timestamp: now + 5 },
              { phase: 'work', eventType: 'turn.started', state: 'working', timestamp: now + 10 },
              { phase: 'finish', eventType: 'turn.ended', state: 'finished', timestamp: now + 20 },
            ]
        return {
          sessionId: `hermes:hm-e2e-${task.taskKind}`,
          turnId: `turn-e2e-${task.taskKind}`,
          invocations: 1,
          costUsd: 0.01,
          pluginHandshake: {
            loaded: true,
            sourceKind: 'extension',
            blindSpots: ['approval_state'],
            processShared: false,
          },
          signals,
          taskResult: { verified: true, outcome: 'completed', artifacts: [outPath] },
        }
      },
      observeMonitor: async ({ task, projectDir, sessionId, turnId }) => {
        const now = Date.now()
        const phases = task.taskKind === 'clarify'
          ? [
              { phase: 'work', sessionId, turnId, state: 'working', sourceKind: 'extension', blindSpots: ['approval_state'], pendingBlockers: [], projectPath: projectDir, observedAt: now + 6 },
              { phase: 'clarify_raised', sessionId, turnId, state: 'waiting_input', sourceKind: 'extension', blindSpots: ['approval_state'], pendingBlockers: [{ blocker_id: 'clarify:c1', kind: 'user_question', tool_name: 'clarify' }], projectPath: projectDir, observedAt: now + 11 },
              { phase: 'clarify_answered', sessionId, turnId, state: 'working', sourceKind: 'extension', blindSpots: ['approval_state'], pendingBlockers: [], projectPath: projectDir, observedAt: now + 16 },
              { phase: 'finish', sessionId, turnId, state: 'finished', sourceKind: 'extension', blindSpots: ['approval_state'], pendingBlockers: [], projectPath: projectDir, observedAt: now + 21 },
            ]
          : [
              { phase: 'create', sessionId, turnId, state: 'idle', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 6 },
              { phase: 'work', sessionId, turnId, state: 'working', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 11 },
              { phase: 'finish', sessionId, turnId, state: 'finished', sourceKind: 'extension', blindSpots: ['approval_state'], projectPath: projectDir, observedAt: now + 21 },
            ]
        return { phases }
      },
      observeUI: async ({ task, sessionId, turnId }) => {
        const now = Date.now()
        const phases = task.taskKind === 'clarify'
          ? [
              { phase: 'work', sessionId, turnId, visible: true, status: 'working', observedAt: now + 7 },
              { phase: 'clarify_raised', sessionId, turnId, visible: true, status: 'waiting_input', inAttentionQueue: true, observedAt: now + 12 },
              { phase: 'clarify_answered', sessionId, turnId, visible: true, status: 'working', inAttentionQueue: false, observedAt: now + 17 },
              { phase: 'finish', sessionId, turnId, visible: true, status: 'pending_review', observedAt: now + 22 },
            ]
          : [
              { phase: 'create', sessionId, turnId, visible: true, status: 'idle', observedAt: now + 7 },
              { phase: 'work', sessionId, turnId, visible: true, status: 'working', observedAt: now + 12 },
              { phase: 'finish', sessionId, turnId, visible: true, status: 'pending_review', observedAt: now + 22 },
            ]
        return { phases }
      },
    })

    const stubDeps = {
      verifyPackage: async () => ({
        ok: true,
        workDir: fakeEnvDir,
        candidate: {
          commit: 'abc1234',
          actualVersion: '1.2.3',
          actualBuild: '42',
          actualBundleId: 'org.agentdeck.t3control',
          zipSha256: 'deadbeef'.repeat(8),
          source: 'local-dry-run',
          zipFilename: 'AgentDeck-1.2.3.zip',
          bundledNodeVersion: '22.0.0',
        },
        steps: [],
      }),
      launchIsolatedInstance: async ({ appPath, profileDir }) => ({
        ok: true,
        appPid: null,
        osExecutablePath: join(appPath, 'Contents/MacOS/AgentDeck'),
        monitorOsExecutablePath: join(appPath, 'Contents/Resources/agent-monitor/runtime/bin/node'),
        identity: {
          pid: process.pid,
          runID: 'run-e2e-hermes',
          bundlePath: appPath,
          executablePath: join(appPath, 'Contents/MacOS/AgentDeck'),
          profileDirectory: profileDir,
          socketPath: join(profileDir, 'ingest.sock'),
          monitorRuntimeDirectory: join(profileDir, 'monitor-runtime'),
          monitorChildExecutablePath: join(appPath, 'Contents/Resources/agent-monitor/runtime/bin/node'),
        },
        stop: async () => {},
      }),
      probeTool: async harness => ({
        harness,
        available: true,
        authenticated: true,
        version: 'hermes 0.9.7',
        reason: null,
      }),
    }

    // 1. Unauthorized call (missing explicitReleaseAcceptance) MUST be blocked with zero driver calls
    const blocked = await runRealAcceptance({
      zipPath: join(fakeEnvDir, 'AgentDeck-1.2.3.zip'),
      explicitReleaseAcceptance: false,
      allowRealModels: false,
      env: {},
      harnesses: ['hermes'],
      tasks,
      drivers: { hermes: hermesDriver },
      personalPathsToGuard: [personalPrefPath],
    }, stubDeps)
    assert.equal(blocked.report.overallStatus, OUTCOME_STATES.NOT_RUN)
    assert.equal(driverCallCount, 0)

    // 2. Authorized release acceptance with bounded budget passes 4-way correlation cleanly
    const passed = await runRealAcceptance({
      zipPath: join(fakeEnvDir, 'AgentDeck-1.2.3.zip'),
      explicitReleaseAcceptance: true,
      allowRealModels: true,
      env: {},
      harnesses: ['hermes'],
      tasks,
      budget: {
        allowedHarnesses: ['hermes'],
        allowedTasks: tasks.map(t => t.id),
        maxInvocations: 4,
        maxCostUsd: 0.25,
        maxDurationMs: 30000,
        perTaskTimeoutMs: 10000,
      },
      drivers: { hermes: hermesDriver },
      personalPathsToGuard: [personalPrefPath],
    }, stubDeps)

    assert.equal(passed.report.overallStatus, OUTCOME_STATES.PASSED)
    assert.equal(passed.report.summary.passed, 2)
    assert.equal(passed.report.toolVersions.hermes, 'hermes 0.9.7')
    assert.equal(passed.report.cleanup.dailyDataUntouched, true)
    assert.equal(driverCallCount, 2)
  } finally {
    await rm(fakeEnvDir, { recursive: true, force: true })
    await rm(fakePersonalDir, { recursive: true, force: true })
  }
})


