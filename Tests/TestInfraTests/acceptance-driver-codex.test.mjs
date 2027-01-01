import assert from 'node:assert/strict'
import { lstat, mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import {
  CODEX_ENTRY_POINTS,
  CODEX_HARNESS,
  buildCodexAcceptanceTaskPlan,
  buildCodexIsolatedEnv,
  createCodexAcceptanceDriver,
  evaluateCodexLifecycleSemantics,
  probeCodexAvailability,
  verifyIndependentEntryEvidence,
} from '../../scripts/testing/acceptance-drivers/codex.mjs'
import { OUTCOME_STATES, runRealAcceptance } from '../../scripts/testing/real-acceptance-runner.mjs'

test('declares all three independent Codex entry points and defers exact window jump to manual audit', () => {
  assert.equal(CODEX_HARNESS, 'codex')
  assert.deepEqual(
    Object.keys(CODEX_ENTRY_POINTS).sort(),
    ['disk_scan', 'hook', 't3_host_correlation'],
  )

  assert.equal(CODEX_ENTRY_POINTS.hook.entryKind, 'hook')
  assert.equal(CODEX_ENTRY_POINTS.hook.adapterSourceKind, 'hook')
  assert.equal(CODEX_ENTRY_POINTS.hook.independentEvidenceRequired, true)

  assert.equal(CODEX_ENTRY_POINTS.disk_scan.entryKind, 'disk_scan')
  assert.equal(CODEX_ENTRY_POINTS.disk_scan.adapterSourceKind, 'poller')
  assert.equal(CODEX_ENTRY_POINTS.disk_scan.independentEvidenceRequired, true)

  assert.equal(CODEX_ENTRY_POINTS.t3_host_correlation.entryKind, 't3_host_correlation')
  assert.equal(CODEX_ENTRY_POINTS.t3_host_correlation.adapterSourceKind, 'daemon')
  assert.equal(CODEX_ENTRY_POINTS.t3_host_correlation.independentEvidenceRequired, true)
  assert.equal(CODEX_ENTRY_POINTS.t3_host_correlation.verifiesNativeToAgentDeckSessionCorrelation, true)
  assert.equal(CODEX_ENTRY_POINTS.t3_host_correlation.exactWindowJumpVerification, 'manual_audit_only')

  const plan = buildCodexAcceptanceTaskPlan()
  const entryKinds = new Set(plan.map(t => t.entryKind))
  assert.deepEqual([...entryKinds].sort(), ['disk_scan', 'hook', 't3_host_correlation'])
  assert.ok(plan.every(t => t.harness === 'codex'))

  const taskKinds = new Set(plan.map(t => t.taskKind))
  for (const required of [
    'lifecycle_create',
    'lifecycle_work',
    'lifecycle_finish',
    'lifecycle_cancel',
    'exit_restart_recovery',
    'safe_error',
    'auto_retry',
    'question',
    'approval',
    'subagent',
    't3_question_turn_retention',
  ]) {
    assert.ok(taskKinds.has(required), `Expected task plan to include ${required}`)
  }
})

test('probeCodexAvailability performs read-only version and auth checks without invoking models', async () => {
  const fakeHome = await mkdtemp(join(tmpdir(), 'agentdeck-codex-probe-'))
  try {
    const execCalls = []
    const missingCli = await probeCodexAvailability({
      homeDir: fakeHome,
      env: {},
      exec: (cmd, args) => {
        execCalls.push([cmd, args])
        return { status: null, stdout: '', stderr: '', error: Object.assign(new Error('ENOENT'), { code: 'ENOENT' }) }
      },
    })
    assert.equal(missingCli.available, false)
    assert.equal(missingCli.authenticated, false)
    assert.equal(missingCli.status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(missingCli.version, null)
    assert.deepEqual(execCalls[0], ['codex', ['--version']])

    const unauth = await probeCodexAvailability({
      homeDir: fakeHome,
      env: {},
      exec: (cmd, args) => {
        if (cmd === 'codex' && args[0] === '--version') {
          return { status: 0, stdout: 'codex-cli 0.42.0\n', stderr: '', error: null }
        }
        return { status: 1, stdout: '', stderr: 'not found', error: null }
      },
    })
    assert.equal(unauth.available, true)
    assert.equal(unauth.authenticated, false)
    assert.equal(unauth.status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(unauth.version, 'codex-cli 0.42.0')

    await mkdir(join(fakeHome, '.codex'), { recursive: true })
    await writeFile(join(fakeHome, '.codex', 'auth.json'), JSON.stringify({ token: 'fake-local-token' }), 'utf8')
    await mkdir(join(fakeHome, '.t3', 'userdata'), { recursive: true })
    await writeFile(join(fakeHome, '.t3', 'userdata', 'statev2.sqlite'), '', 'utf8')

    const readyCalls = []
    const ready = await probeCodexAvailability({
      homeDir: fakeHome,
      env: {},
      exec: (cmd, args) => {
        readyCalls.push([cmd, args])
        if (cmd === 'codex' && args[0] === '--version') {
          return { status: 0, stdout: 'codex-cli 0.42.0\n', stderr: '', error: null }
        }
        if (cmd === 't3' && args[0] === '--version') {
          return { status: 0, stdout: 't3 0.9.1\n', stderr: '', error: null }
        }
        return { status: 1, stdout: '', stderr: '', error: null }
      },
    })
    assert.equal(ready.available, true)
    assert.equal(ready.authenticated, true)
    assert.equal(ready.status, OUTCOME_STATES.PASSED)
    assert.equal(ready.version, 'codex-cli 0.42.0')
    assert.equal(ready.entries.hook.ready, true)
    assert.equal(ready.entries.disk_scan.ready, true)
    assert.equal(ready.entries.t3_host_correlation.ready, true)
    assert.equal(ready.t3Host.version, 't3 0.9.1')
    // Must ONLY run read-only --version probes, never prompt/exec/run
    assert.ok(readyCalls.every(([, args]) => args.length === 1 && args[0] === '--version'))

    // Verify driver exposes harness, entryPoints, probe
    const driver = createCodexAcceptanceDriver()
    assert.equal(driver.harness, 'codex')
    assert.deepEqual(Object.keys(driver.entryPoints).sort(), ['disk_scan', 'hook', 't3_host_correlation'])
    assert.equal(typeof driver.probe, 'function')
  } finally {
    await rm(fakeHome, { recursive: true, force: true })
  }
})

test('buildCodexIsolatedEnv scopes CODEX_HOME, T3CODE_HOME, and AGENT_MONITOR_SOCKET inside profileDir without touching personal dirs', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-codex-env-'))
  const fakeHome = join(workDir, 'fake-home')
  const profileDir = join(workDir, 'profile')
  const projectDir = join(workDir, 'project')
  const dailyCodexDir = join(fakeHome, '.codex')
  const dailyT3Dir = join(fakeHome, '.t3')
  const dailySocket = join(fakeHome, '.agent-monitor', 'ingest.sock')
  const isolatedSocket = join(profileDir, 'monitor.sock')

  try {
    await mkdir(dailyCodexDir, { recursive: true })
    await mkdir(dailyT3Dir, { recursive: true })
    await mkdir(profileDir, { recursive: true })
    await mkdir(projectDir, { recursive: true })
    await writeFile(join(dailyCodexDir, 'auth.json'), JSON.stringify({ api_key: 'sk-test-fake-000000000000' }), 'utf8')
    const beforeAuthStat = await lstat(join(dailyCodexDir, 'auth.json'))

    const registeredPaths = []
    const scoped = await buildCodexIsolatedEnv({
      profileDir,
      projectDir,
      instance: { socketPath: isolatedSocket, runID: 'run-codex-1' },
      homeDir: fakeHome,
      baseEnv: {
        PATH: '/usr/bin:/bin',
        CODEX_HOME: dailyCodexDir,
        T3CODE_HOME: dailyT3Dir,
        AGENT_MONITOR_SOCKET: dailySocket,
        AGENTDECK_SCENARIO_FILE: '/should/be/stripped',
      },
      registerTempPath: p => registeredPaths.push(p),
    })

    assert.equal(scoped.env.CODEX_HOME, join(profileDir, 'codex-home'))
    assert.equal(scoped.env.T3CODE_HOME, join(profileDir, 't3-home'))
    assert.equal(scoped.env.AGENT_MONITOR_SOCKET, isolatedSocket)
    assert.equal(scoped.env.AGENTDECK_SCENARIO_FILE, undefined)
    assert.notEqual(scoped.env.CODEX_HOME, dailyCodexDir)
    assert.notEqual(scoped.env.T3CODE_HOME, dailyT3Dir)
    assert.notEqual(scoped.env.AGENT_MONITOR_SOCKET, dailySocket)

    assert.ok(registeredPaths.includes(scoped.codexHome))
    assert.ok(registeredPaths.includes(scoped.t3Home))
    const codexHomeStat = await lstat(scoped.codexHome)
    const t3HomeStat = await lstat(scoped.t3Home)
    assert.equal(codexHomeStat.isDirectory(), true)
    assert.equal(t3HomeStat.isDirectory(), true)

    // Personal ~/.codex/auth.json must remain completely untouched
    const afterAuthStat = await lstat(join(dailyCodexDir, 'auth.json'))
    assert.equal(afterAuthStat.ino, beforeAuthStat.ino)
    assert.equal(afterAuthStat.mtimeMs, beforeAuthStat.mtimeMs)

    // Rejects daily monitor socket
    await assert.rejects(
      () =>
        buildCodexIsolatedEnv({
          profileDir,
          projectDir,
          instance: { socketPath: dailySocket },
          homeDir: fakeHome,
          baseEnv: {},
        }),
      /daily.*socket|isolated.*socket/i,
    )
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('verifyIndependentEntryEvidence records separate provenance for all 3 entries and never lets another entry mask missing evidence', () => {
  const sessionId = 'codex:019a0000-1111-7000-8000-000000000001'
  const turnId = 'turn-alpha-1'
  const now = 1797837600000

  const allThreeObservations = {
    hook: {
      observed: true,
      sourceKind: 'hook',
      adapterId: 'codex-hook',
      signalType: 'Stop',
      sessionId,
      turnId,
      observedAt: now + 10,
    },
    disk_scan: {
      observed: true,
      sourceKind: 'poller',
      adapterId: 'codex-fast-scan',
      signalType: 'task_complete',
      sessionId,
      turnId,
      observedAt: now + 20,
    },
    t3_host_correlation: {
      observed: true,
      sourceKind: 'daemon',
      adapterId: 'codex-daemon',
      signalType: 'turn/completed',
      sessionId,
      turnId,
      observedAt: now + 30,
    },
  }

  const hookOk = verifyIndependentEntryEvidence({
    entryKind: 'hook',
    observations: allThreeObservations,
    expectedSessionId: sessionId,
    expectedTurnId: turnId,
  })
  assert.equal(hookOk.ok, true)
  assert.equal(hookOk.entryKind, 'hook')
  assert.equal(hookOk.provenance.byEntry.hook.observed, true)
  assert.equal(hookOk.provenance.byEntry.disk_scan.observed, true)
  assert.equal(hookOk.provenance.byEntry.t3_host_correlation.observed, true)

  const diskOk = verifyIndependentEntryEvidence({
    entryKind: 'disk_scan',
    observations: allThreeObservations,
    expectedSessionId: sessionId,
    expectedTurnId: turnId,
  })
  assert.equal(diskOk.ok, true)
  assert.equal(diskOk.entryKind, 'disk_scan')

  const t3Ok = verifyIndependentEntryEvidence({
    entryKind: 't3_host_correlation',
    observations: allThreeObservations,
    expectedSessionId: sessionId,
    expectedTurnId: turnId,
    t3Correlation: {
      t3ThreadId: 't3-codex-alpha',
      nativeThreadRef: '019a0000-1111-7000-8000-000000000001',
      agentDeckSessionId: 't3:t3-codex-alpha',
      matched: true,
      siblingLeakDetected: false,
    },
  })
  assert.equal(t3Ok.ok, true)
  assert.equal(t3Ok.provenance.t3Correlation.agentDeckSessionId, 't3:t3-codex-alpha')
  assert.equal(t3Ok.provenance.exactWindowJumpVerification.deferredToManualAudit, true)

  // Missing hook MUST NOT be masked by disk_scan + t3_host_correlation observing the same task
  const hookMissing = verifyIndependentEntryEvidence({
    entryKind: 'hook',
    observations: {
      hook: null,
      disk_scan: allThreeObservations.disk_scan,
      t3_host_correlation: allThreeObservations.t3_host_correlation,
    },
    expectedSessionId: sessionId,
    expectedTurnId: turnId,
  })
  assert.equal(hookMissing.ok, false)
  assert.equal(hookMissing.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(hookMissing.mismatches.some(m => m.code === 'missing_independent_entry_evidence'))
  assert.deepEqual(hookMissing.provenance.maskedByOtherEntries.sort(), ['disk_scan', 't3_host_correlation'])

  // Missing disk_scan MUST NOT be masked by hook
  const diskMissing = verifyIndependentEntryEvidence({
    entryKind: 'disk_scan',
    observations: {
      hook: allThreeObservations.hook,
      disk_scan: { observed: false },
    },
    expectedSessionId: sessionId,
    expectedTurnId: turnId,
  })
  assert.equal(diskMissing.ok, false)
  assert.ok(diskMissing.mismatches.some(m => m.code === 'missing_independent_entry_evidence'))
  assert.deepEqual(diskMissing.provenance.maskedByOtherEntries, ['hook'])

  // Missing t3_host_correlation MUST NOT be masked by hook + disk_scan
  const t3Missing = verifyIndependentEntryEvidence({
    entryKind: 't3_host_correlation',
    observations: {
      hook: allThreeObservations.hook,
      disk_scan: allThreeObservations.disk_scan,
    },
    expectedSessionId: sessionId,
    expectedTurnId: turnId,
    t3Correlation: {
      t3ThreadId: 't3-codex-alpha',
      nativeThreadRef: '019a0000-1111-7000-8000-000000000001',
      agentDeckSessionId: 't3:t3-codex-alpha',
      matched: true,
    },
  })
  assert.equal(t3Missing.ok, false)
  assert.ok(t3Missing.mismatches.some(m => m.code === 'missing_independent_entry_evidence'))

  // Poller masquerading in hook slot is rejected
  const spoofedHook = verifyIndependentEntryEvidence({
    entryKind: 'hook',
    observations: {
      hook: { ...allThreeObservations.disk_scan, sourceKind: 'poller' },
    },
    expectedSessionId: sessionId,
    expectedTurnId: turnId,
  })
  assert.equal(spoofedHook.ok, false)
  assert.ok(spoofedHook.mismatches.some(m => m.code === 'entry_source_kind_mismatch'))

  // Broken T3 native <-> AgentDeck session correlation is rejected
  const badT3Correlation = verifyIndependentEntryEvidence({
    entryKind: 't3_host_correlation',
    observations: allThreeObservations,
    expectedSessionId: sessionId,
    expectedTurnId: turnId,
    t3Correlation: {
      t3ThreadId: 't3-codex-alpha',
      nativeThreadRef: '019a0000-9999-7000-8000-000000000099',
      agentDeckSessionId: 't3:t3-codex-beta',
      matched: false,
      siblingLeakDetected: true,
    },
  })
  assert.equal(badT3Correlation.ok, false)
  assert.ok(badT3Correlation.mismatches.some(m => m.code === 't3_session_correlation_mismatch'))
})

function makeDriverFixtureHelpers(workDir) {
  const profileDir = join(workDir, 'profile')
  const projectDir = join(workDir, 'project')
  const instance = {
    runID: 'run-codex-test',
    pid: 4242,
    socketPath: join(profileDir, 'monitor.sock'),
  }
  const okProbe = async () => ({
    harness: 'codex',
    available: true,
    authenticated: true,
    status: OUTCOME_STATES.PASSED,
    version: 'codex-cli 0.42.0',
    reason: null,
    t3Host: { available: true, version: 't3 0.9.1', stateDbFound: true },
    entries: {
      hook: { ready: true, reason: null },
      disk_scan: { ready: true, reason: null },
      t3_host_correlation: { ready: true, reason: null },
    },
  })
  return { profileDir, projectDir, instance, okProbe }
}

test('createCodexAcceptanceDriver verifies lifecycle tasks (create, work, finish, cancel, exit_restart_recovery, safe_error) and never marks cancel/disconnect/exit as success', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-codex-lifecycle-'))
  const { profileDir, projectDir, instance, okProbe } = makeDriverFixtureHelpers(workDir)
  try {
    await mkdir(profileDir, { recursive: true })
    await mkdir(projectDir, { recursive: true })

    // 1. Standard lifecycle tasks pass cleanly with matching 4-way evidence
    const lifecycleCases = [
      {
        task: {
          id: 'codex-hook-create',
          harness: 'codex',
          entryKind: 'hook',
          taskKind: 'lifecycle_create',
          expectedMonitorState: 'idle',
          expectedUiStatus: 'idle',
          expectedOutcome: 'created',
        },
        signalType: 'SessionStart',
        monitorState: 'idle',
        uiStatus: 'idle',
        outcome: 'created',
        notifications: { completionCount: 0, prematureCompletionCount: 0 },
      },
      {
        task: {
          id: 'codex-hook-work',
          harness: 'codex',
          entryKind: 'hook',
          taskKind: 'lifecycle_work',
          expectedMonitorState: 'working',
          expectedUiStatus: 'working',
          expectedOutcome: 'working',
        },
        signalType: 'UserPromptSubmit',
        monitorState: 'working',
        uiStatus: 'working',
        outcome: 'working',
        notifications: { completionCount: 0, prematureCompletionCount: 0 },
      },
      {
        task: {
          id: 'codex-hook-finish',
          harness: 'codex',
          entryKind: 'hook',
          taskKind: 'lifecycle_finish',
          expectedMonitorState: 'finished',
          expectedUiStatus: 'pending_review',
          expectedOutcome: 'completed',
        },
        signalType: 'Stop',
        monitorState: 'finished',
        uiStatus: 'pending_review',
        outcome: 'completed',
        notifications: { completionCount: 1, prematureCompletionCount: 0 },
      },
      {
        task: {
          id: 'codex-hook-cancel',
          harness: 'codex',
          entryKind: 'hook',
          taskKind: 'lifecycle_cancel',
          expectedMonitorState: 'cancelled',
          expectedUiStatus: 'cancelled',
          expectedOutcome: 'cancelled',
        },
        signalType: 'Interrupt',
        monitorState: 'cancelled',
        uiStatus: 'cancelled',
        outcome: 'cancelled',
        cancelled: true,
        notifications: { completionCount: 0, prematureCompletionCount: 0 },
      },
      {
        task: {
          id: 'codex-disk-recovery',
          harness: 'codex',
          entryKind: 'disk_scan',
          taskKind: 'exit_restart_recovery',
          expectedMonitorState: 'finished',
          expectedUiStatus: 'pending_review',
          expectedOutcome: 'recovered',
        },
        signalType: 'task_complete',
        monitorState: 'finished',
        uiStatus: 'pending_review',
        outcome: 'recovered',
        recovery: {
          restarted: true,
          confirmedTurnPreserved: true,
          inProgressLostTurnStatus: 'unknown',
        },
        notifications: { completionCount: 1, prematureCompletionCount: 0 },
      },
      {
        task: {
          id: 'codex-disk-safe-error',
          harness: 'codex',
          entryKind: 'disk_scan',
          taskKind: 'safe_error',
          expectedMonitorState: 'error',
          expectedUiStatus: 'error',
          expectedOutcome: 'error',
        },
        signalType: 'task_complete:codex_error_info',
        monitorState: 'error',
        uiStatus: 'error',
        outcome: 'error',
        safeError: { safe: true, errorCode: 'safe_test_error' },
        notifications: { completionCount: 0, prematureCompletionCount: 0 },
      },
    ]

    for (const c of lifecycleCases) {
      const driver = createCodexAcceptanceDriver({
        probe: okProbe,
        executeTask: async ({ task, projectDir: pDir }) => {
          const now = Date.now()
          const sessionId = `codex:sess-${task.id}`
          const turnId = `turn-${task.id}`
          const artifactPath = join(pDir, `${task.id}.json`)
          await writeFile(artifactPath, JSON.stringify({ sessionId, turnId, outcome: c.outcome }), 'utf8')
          const sourceKind = CODEX_ENTRY_POINTS[task.entryKind].adapterSourceKind
          return {
            invocations: 1,
            costUsd: 0.01,
            sessionId,
            turnId,
            cancelled: Boolean(c.cancelled),
            recovery: c.recovery ?? null,
            safeError: c.safeError ?? null,
            notifications: c.notifications,
            observations: {
              [task.entryKind]: {
                observed: true,
                sourceKind,
                adapterId: `codex-${task.entryKind}`,
                signalType: c.signalType,
                sessionId,
                turnId,
                observedAt: now + 5,
              },
            },
            toolSignal: {
              harness: 'codex',
              entryKind: task.entryKind,
              sessionId,
              turnId,
              eventType: c.signalType,
              state: c.monitorState,
              projectPath: pDir,
              timestamp: now + 5,
            },
            monitorSession: {
              harness: 'codex',
              sourceKind: task.entryKind,
              adapterSourceKind: sourceKind,
              sessionId,
              turnId,
              state: c.monitorState,
              projectPath: pDir,
              observedAt: now + 10,
            },
            uiState: {
              sessionId,
              turnId,
              visible: true,
              status: c.uiStatus,
              observedAt: now + 15,
            },
            taskResult: {
              sessionId,
              turnId,
              verified: true,
              outcome: c.outcome,
              projectPath: pDir,
              artifacts: [artifactPath],
            },
          }
        },
      })

      const res = await driver({ task: c.task, instance, projectDir, profileDir })
      assert.equal(res.ok, true, `Expected ${c.task.id} to pass, got failures: ${JSON.stringify(res.failureCodes)}`)
      assert.equal(res.status, OUTCOME_STATES.PASSED)
      assert.equal(res.toolVersion, 'codex-cli 0.42.0')
      assert.equal(res.evidence.taskResult.verified, true)
    }

    // 2. Cancelled task falsely reported as completed/pending_review MUST FAIL
    const falseCancel = evaluateCodexLifecycleSemantics({
      taskKind: 'lifecycle_cancel',
      cancelled: true,
      toolSignal: { eventType: 'Interrupt', state: 'cancelled' },
      monitorSession: { state: 'finished' },
      uiState: { status: 'pending_review' },
      taskResult: { outcome: 'completed', verified: true },
      notifications: { completionCount: 1, prematureCompletionCount: 0 },
    })
    assert.equal(falseCancel.ok, false)
    assert.ok(falseCancel.mismatches.some(m => m.code === 'cancel_falsely_marked_success'))

    // 3. Monitor disconnect during finish MUST NEVER be marked success
    const disconnectFinish = evaluateCodexLifecycleSemantics({
      taskKind: 'lifecycle_finish',
      monitorDisconnected: true,
      toolSignal: { eventType: 'turn.started', state: 'working' },
      monitorSession: { state: 'stale', reason: 'process_lost' },
      uiState: { status: 'pending_review' },
      taskResult: { outcome: 'completed', verified: true },
    })
    assert.equal(disconnectFinish.ok, false)
    assert.ok(disconnectFinish.mismatches.some(m => m.code === 'disconnect_or_exit_falsely_marked_success'))

    // 4. Tool exit without authoritative turn_completed MUST NEVER be marked success
    const exitNoComplete = evaluateCodexLifecycleSemantics({
      taskKind: 'lifecycle_finish',
      toolExitedWithoutCompletion: true,
      toolSignal: { eventType: 'SessionEnd', state: 'ended' },
      monitorSession: { state: 'ended', reason: 'exited' },
      uiState: { status: 'pending_review' },
      taskResult: { outcome: 'completed', verified: true },
    })
    assert.equal(exitNoComplete.ok, false)
    assert.ok(exitNoComplete.mismatches.some(m => m.code === 'disconnect_or_exit_falsely_marked_success'))

    // 5. Recovery where an in-progress lost turn was falsely marked completed MUST FAIL
    const badRecovery = evaluateCodexLifecycleSemantics({
      taskKind: 'exit_restart_recovery',
      recovery: {
        restarted: true,
        confirmedTurnPreserved: true,
        inProgressLostTurnStatus: 'completed',
      },
      monitorSession: { state: 'finished' },
      uiState: { status: 'pending_review' },
      taskResult: { outcome: 'recovered', verified: true },
    })
    assert.equal(badRecovery.ok, false)
    assert.ok(badRecovery.mismatches.some(m => m.code === 'disconnect_or_exit_falsely_marked_success'))
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('auto_retry verifies transient retry observation, final result matching, zero premature notifications, and strictly single completion notification', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-codex-retry-'))
  const { profileDir, projectDir, instance, okProbe } = makeDriverFixtureHelpers(workDir)
  try {
    await mkdir(profileDir, { recursive: true })
    await mkdir(projectDir, { recursive: true })

    const makeRetryDriver = ({ retries, notifications, finalOutcome = 'completed', uiStatus = 'pending_review', monitorState = 'finished' }) =>
      createCodexAcceptanceDriver({
        probe: okProbe,
        executeTask: async ({ task, projectDir: pDir }) => {
          const now = Date.now()
          const sessionId = 'codex:019a0000-2222-7000-8000-000000000002'
          const turnId = 'turn-retry-1'
          const artifactPath = join(pDir, 'retry-result.txt')
          await writeFile(artifactPath, `final:${finalOutcome}`, 'utf8')
          return {
            invocations: 1,
            costUsd: 0.02,
            sessionId,
            turnId,
            retries,
            notifications,
            t3Correlation: {
              t3ThreadId: 't3-codex-retry',
              nativeThreadRef: '019a0000-2222-7000-8000-000000000002',
              agentDeckSessionId: 't3:t3-codex-retry',
              matched: true,
              siblingLeakDetected: false,
            },
            observations: {
              t3_host_correlation: {
                observed: true,
                sourceKind: 'daemon',
                adapterId: 'codex-daemon',
                signalType: 'turn/completed',
                sessionId,
                turnId,
                observedAt: now + 5,
              },
            },
            toolSignal: {
              harness: 'codex',
              entryKind: task.entryKind,
              sessionId,
              turnId,
              eventType: 'turn/completed',
              state: monitorState,
              projectPath: pDir,
              timestamp: now + 5,
            },
            monitorSession: {
              harness: 'codex',
              sourceKind: task.entryKind,
              adapterSourceKind: 'daemon',
              sessionId,
              turnId,
              state: monitorState,
              projectPath: pDir,
              observedAt: now + 10,
            },
            uiState: {
              sessionId,
              turnId,
              visible: true,
              status: uiStatus,
              observedAt: now + 15,
            },
            taskResult: {
              sessionId,
              turnId,
              verified: true,
              outcome: finalOutcome,
              projectPath: pDir,
              artifacts: [artifactPath],
            },
          }
        },
      })

    const retryTask = {
      id: 'codex-t3-auto-retry',
      harness: 'codex',
      entryKind: 't3_host_correlation',
      taskKind: 'auto_retry',
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    }

    // 1. Valid auto-retry: 2 transient retries, 0 premature notifications, exactly 1 final completion notification
    const passRes = await makeRetryDriver({
      retries: { attempts: 2, observedTransientRetryState: true, finalOutcome: 'completed' },
      notifications: { completionCount: 1, prematureCompletionCount: 0 },
    })({ task: retryTask, instance, projectDir, profileDir })
    assert.equal(passRes.ok, true)
    assert.equal(passRes.status, OUTCOME_STATES.PASSED)

    // 2. Premature notification during retry -> MUST FAIL
    const prematureRes = await makeRetryDriver({
      retries: { attempts: 1, observedTransientRetryState: true, finalOutcome: 'completed' },
      notifications: { completionCount: 1, prematureCompletionCount: 1 },
    })({ task: retryTask, instance, projectDir, profileDir })
    assert.equal(prematureRes.ok, false)
    assert.ok(prematureRes.failureCodes.includes('premature_completion_notification'))

    // 3. Duplicate completion notification (2 notifications for 1 turn) -> MUST FAIL
    const dupRes = await makeRetryDriver({
      retries: { attempts: 2, observedTransientRetryState: true, finalOutcome: 'completed' },
      notifications: { completionCount: 2, prematureCompletionCount: 0 },
    })({ task: retryTask, instance, projectDir, profileDir })
    assert.equal(dupRes.ok, false)
    assert.ok(dupRes.failureCodes.includes('duplicate_completion_notification'))

    // 4. Zero retry attempts observed -> MUST FAIL
    const noRetryRes = await makeRetryDriver({
      retries: { attempts: 0, observedTransientRetryState: false, finalOutcome: 'completed' },
      notifications: { completionCount: 1, prematureCompletionCount: 0 },
    })({ task: retryTask, instance, projectDir, profileDir })
    assert.equal(noRetryRes.ok, false)
    assert.ok(noRetryRes.failureCodes.includes('auto_retry_not_observed'))

    // 5. Final retry outcome mismatch (retries exhausted with error, taskResult claims completed) -> MUST FAIL
    const mismatchRes = await makeRetryDriver({
      retries: { attempts: 3, observedTransientRetryState: true, finalOutcome: 'error' },
      notifications: { completionCount: 1, prematureCompletionCount: 0 },
      finalOutcome: 'completed',
    })({ task: retryTask, instance, projectDir, profileDir })
    assert.equal(mismatchRes.ok, false)
    assert.ok(mismatchRes.failureCodes.includes('auto_retry_final_result_mismatch'))

    // 6. Auto-retry requested on hook (which declares transient_retry blind spot) -> MUST FAIL without guessing
    const hookRetryRes = await makeRetryDriver({
      retries: { attempts: 1, observedTransientRetryState: true, finalOutcome: 'completed' },
      notifications: { completionCount: 1, prematureCompletionCount: 0 },
    })({ task: { ...retryTask, entryKind: 'hook' }, instance, projectDir, profileDir })
    assert.equal(hookRetryRes.ok, false)
    assert.ok(hookRetryRes.failureCodes.includes('unsupported_entry_capability'))
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('interactive flows verify question, approval (no side effect before approval), and subagent aggregation on supported entries only', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-codex-interactive-'))
  const { profileDir, projectDir, instance, okProbe } = makeDriverFixtureHelpers(workDir)
  try {
    await mkdir(profileDir, { recursive: true })
    await mkdir(projectDir, { recursive: true })

    const makeInteractiveDriver = ({ entryKind = 't3_host_correlation', interactive, outcome = 'completed', uiStatus = 'pending_review', monitorState = 'finished', notifications = { completionCount: 1, prematureCompletionCount: 0 } }) =>
      createCodexAcceptanceDriver({
        probe: okProbe,
        executeTask: async ({ task, projectDir: pDir }) => {
          const now = Date.now()
          const sessionId = 'codex:019a0000-3333-7000-8000-000000000003'
          const turnId = `turn-${task.id}`
          const artifactPath = join(pDir, `${task.id}.txt`)
          await writeFile(artifactPath, `result:${outcome}`, 'utf8')
          const sourceKind = CODEX_ENTRY_POINTS[entryKind].adapterSourceKind
          return {
            invocations: 1,
            costUsd: 0.01,
            sessionId,
            turnId,
            interactive,
            notifications,
            t3Correlation: entryKind === 't3_host_correlation'
              ? {
                  t3ThreadId: 't3-codex-interactive',
                  nativeThreadRef: '019a0000-3333-7000-8000-000000000003',
                  agentDeckSessionId: 't3:t3-codex-interactive',
                  matched: true,
                  siblingLeakDetected: false,
                }
              : null,
            observations: {
              [entryKind]: {
                observed: true,
                sourceKind,
                adapterId: `codex-${entryKind}`,
                signalType: entryKind === 'hook' ? 'Stop' : 'turn/completed',
                sessionId,
                turnId,
                observedAt: now + 5,
              },
            },
            toolSignal: {
              harness: 'codex',
              entryKind,
              sessionId,
              turnId,
              eventType: entryKind === 'hook' ? 'Stop' : 'turn/completed',
              state: monitorState,
              projectPath: pDir,
              timestamp: now + 5,
            },
            monitorSession: {
              harness: 'codex',
              sourceKind: entryKind,
              adapterSourceKind: sourceKind,
              sessionId,
              turnId,
              state: monitorState,
              projectPath: pDir,
              observedAt: now + 10,
            },
            uiState: {
              sessionId,
              turnId,
              visible: true,
              status: uiStatus,
              observedAt: now + 15,
            },
            taskResult: {
              sessionId,
              turnId,
              verified: true,
              outcome,
              projectPath: pDir,
              artifacts: [artifactPath],
            },
          }
        },
      })

    // 1. Question flow on t3_host_correlation: pass + failure modes + unsupported on hook
    const questionTask = {
      id: 'codex-t3-question',
      harness: 'codex',
      entryKind: 't3_host_correlation',
      taskKind: 'question',
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    }
    const qPass = await makeInteractiveDriver({
      interactive: {
        questionObserved: true,
        questionWaitingStatus: 'waiting_input',
        questionAnswered: true,
        prematureCompletionWhileWaiting: false,
      },
    })({ task: questionTask, instance, projectDir, profileDir })
    assert.equal(qPass.ok, true)

    const qUnobserved = await makeInteractiveDriver({
      interactive: {
        questionObserved: false,
        questionAnswered: true,
      },
    })({ task: questionTask, instance, projectDir, profileDir })
    assert.equal(qUnobserved.ok, false)
    assert.ok(qUnobserved.failureCodes.includes('question_state_not_observed'))

    const qPremature = await makeInteractiveDriver({
      interactive: {
        questionObserved: true,
        questionWaitingStatus: 'waiting_input',
        questionAnswered: true,
        prematureCompletionWhileWaiting: true,
      },
    })({ task: questionTask, instance, projectDir, profileDir })
    assert.equal(qPremature.ok, false)
    assert.ok(qPremature.failureCodes.includes('premature_completion_while_waiting'))

    const qHookUnsupported = await makeInteractiveDriver({
      entryKind: 'hook',
      interactive: {
        questionObserved: true,
        questionWaitingStatus: 'waiting_input',
        questionAnswered: true,
      },
    })({ task: { ...questionTask, entryKind: 'hook' }, instance, projectDir, profileDir })
    assert.equal(qHookUnsupported.ok, false)
    assert.ok(qHookUnsupported.failureCodes.includes('unsupported_entry_capability'))

    // 2. Approval flow on t3_host_correlation: pass + side effect before approval fails + denied marked success fails + unsupported on disk_scan
    const approvalTask = {
      id: 'codex-t3-approval',
      harness: 'codex',
      entryKind: 't3_host_correlation',
      taskKind: 'approval',
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    }
    const aPass = await makeInteractiveDriver({
      interactive: {
        approvalObserved: true,
        approvalWaitingStatus: 'waiting_approval',
        sideEffectBeforeApproval: false,
        approvalDecision: 'approved',
        approvalResolved: true,
      },
    })({ task: approvalTask, instance, projectDir, profileDir })
    assert.equal(aPass.ok, true)

    const aSideEffectEarly = await makeInteractiveDriver({
      interactive: {
        approvalObserved: true,
        approvalWaitingStatus: 'waiting_approval',
        sideEffectBeforeApproval: true,
        approvalDecision: 'approved',
        approvalResolved: true,
      },
    })({ task: approvalTask, instance, projectDir, profileDir })
    assert.equal(aSideEffectEarly.ok, false)
    assert.ok(aSideEffectEarly.failureCodes.includes('side_effect_before_approval'))

    const aDeniedMarkedSuccess = await makeInteractiveDriver({
      interactive: {
        approvalObserved: true,
        approvalWaitingStatus: 'waiting_approval',
        sideEffectBeforeApproval: false,
        approvalDecision: 'denied',
        approvalResolved: true,
      },
      outcome: 'completed',
      uiStatus: 'pending_review',
      monitorState: 'finished',
    })({ task: approvalTask, instance, projectDir, profileDir })
    assert.equal(aDeniedMarkedSuccess.ok, false)
    assert.ok(aDeniedMarkedSuccess.failureCodes.includes('approval_denied_falsely_marked_success'))

    const aDiskUnsupported = await makeInteractiveDriver({
      entryKind: 'disk_scan',
      interactive: {
        approvalObserved: true,
        sideEffectBeforeApproval: false,
        approvalDecision: 'approved',
        approvalResolved: true,
      },
    })({ task: { ...approvalTask, entryKind: 'disk_scan' }, instance, projectDir, profileDir })
    assert.equal(aDiskUnsupported.ok, false)
    assert.ok(aDiskUnsupported.failureCodes.includes('unsupported_entry_capability'))

    // 3. Subagent flow on hook and t3_host_correlation: must aggregate into parent session, never leak as independent top-level session
    const subagentHookTask = {
      id: 'codex-hook-subagent',
      harness: 'codex',
      entryKind: 'hook',
      taskKind: 'subagent',
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    }
    const subPass = await makeInteractiveDriver({
      entryKind: 'hook',
      interactive: {
        subagentObserved: true,
        parentSessionId: 'codex:019a0000-3333-7000-8000-000000000003',
        aggregatedIntoParentSession: true,
        displayedAsIndependentSession: false,
      },
    })({ task: subagentHookTask, instance, projectDir, profileDir })
    assert.equal(subPass.ok, true)

    const subLeaked = await makeInteractiveDriver({
      entryKind: 't3_host_correlation',
      interactive: {
        subagentObserved: true,
        parentSessionId: 'codex:019a0000-3333-7000-8000-000000000003',
        aggregatedIntoParentSession: false,
        displayedAsIndependentSession: true,
      },
    })({ task: { ...subagentHookTask, id: 'codex-t3-subagent', entryKind: 't3_host_correlation' }, instance, projectDir, profileDir })
    assert.equal(subLeaked.ok, false)
    assert.ok(subLeaked.failureCodes.includes('subagent_leaked_as_top_level_session'))
    assert.ok(subLeaked.failureCodes.includes('subagent_not_aggregated'))
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('t3_question_turn_retention retains waiting state while T3 question is open, restores Turn 1 result after answer, and prevents Turn 1 from overwriting Turn 2', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-codex-retention-'))
  const { profileDir, projectDir, instance, okProbe } = makeDriverFixtureHelpers(workDir)
  try {
    await mkdir(profileDir, { recursive: true })
    await mkdir(projectDir, { recursive: true })

    const makeRetentionDriver = ({ interactive, finalTurnId = 'turn-2', finalOutcome = 'completed' }) =>
      createCodexAcceptanceDriver({
        probe: okProbe,
        executeTask: async ({ task, projectDir: pDir }) => {
          const now = Date.now()
          const sessionId = 'codex:019a0000-4444-7000-8000-000000000004'
          const artifactPath = join(pDir, `${task.id}.txt`)
          await writeFile(artifactPath, `final:${finalTurnId}:${finalOutcome}`, 'utf8')
          return {
            invocations: 1,
            costUsd: 0.02,
            sessionId,
            turnId: finalTurnId,
            interactive,
            notifications: { completionCount: 1, prematureCompletionCount: 0 },
            t3Correlation: {
              t3ThreadId: 't3-codex-retention',
              nativeThreadRef: '019a0000-4444-7000-8000-000000000004',
              agentDeckSessionId: 't3:t3-codex-retention',
              matched: true,
              siblingLeakDetected: false,
            },
            observations: {
              t3_host_correlation: {
                observed: true,
                sourceKind: 'daemon',
                adapterId: 'codex-daemon',
                signalType: 'turn/completed',
                sessionId,
                turnId: finalTurnId,
                observedAt: now + 5,
              },
            },
            toolSignal: {
              harness: 'codex',
              entryKind: task.entryKind,
              sessionId,
              turnId: finalTurnId,
              eventType: 'turn/completed',
              state: 'finished',
              projectPath: pDir,
              timestamp: now + 5,
            },
            monitorSession: {
              harness: 'codex',
              sourceKind: task.entryKind,
              adapterSourceKind: 'daemon',
              sessionId,
              turnId: finalTurnId,
              state: 'finished',
              projectPath: pDir,
              observedAt: now + 10,
            },
            uiState: {
              sessionId,
              turnId: finalTurnId,
              visible: true,
              status: 'pending_review',
              observedAt: now + 15,
            },
            taskResult: {
              sessionId,
              turnId: finalTurnId,
              verified: true,
              outcome: finalOutcome,
              projectPath: pDir,
              artifacts: [artifactPath],
            },
          }
        },
      })

    const retentionTask = {
      id: 'codex-t3-question-turn-retention',
      harness: 'codex',
      entryKind: 't3_host_correlation',
      taskKind: 't3_question_turn_retention',
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    }

    // 1. Valid sequence: Turn 1 finishes while T3 question open -> retains waiting_input (1 queue entry) -> answer restores Turn 1 pending_review -> Turn 2 completes without being overwritten by Turn 1
    const passRes = await makeRetentionDriver({
      interactive: {
        turn1TurnId: 'turn-1',
        turn1FinishedWhileT3QuestionOpen: true,
        statusWhileQuestionOpen: 'waiting_input',
        queueEntryCountWhileQuestionOpen: 1,
        turn1RestoredAfterQuestionAnswered: true,
        restoredTurnIdAfterAnswer: 'turn-1',
        restoredStatusAfterAnswer: 'pending_review',
        turn2TurnId: 'turn-2',
        turn2Outcome: 'completed',
        finalTurnId: 'turn-2',
        finalOutcome: 'completed',
        turn2OverwrittenByTurn1: false,
      },
    })({ task: retentionTask, instance, projectDir, profileDir })
    assert.equal(passRes.ok, true)

    // 2. Did not retain waiting state when T3 question was still open (jumped straight to pending_review) -> MUST FAIL
    const droppedQuestion = await makeRetentionDriver({
      interactive: {
        turn1TurnId: 'turn-1',
        turn1FinishedWhileT3QuestionOpen: true,
        statusWhileQuestionOpen: 'pending_review',
        queueEntryCountWhileQuestionOpen: 1,
        turn1RestoredAfterQuestionAnswered: true,
        restoredTurnIdAfterAnswer: 'turn-1',
        restoredStatusAfterAnswer: 'pending_review',
        turn2TurnId: 'turn-2',
        turn2Outcome: 'completed',
        finalTurnId: 'turn-2',
        finalOutcome: 'completed',
        turn2OverwrittenByTurn1: false,
      },
    })({ task: retentionTask, instance, projectDir, profileDir })
    assert.equal(droppedQuestion.ok, false)
    assert.ok(droppedQuestion.failureCodes.includes('t3_question_not_retained'))

    // 3. Duplicate Attention Queue entry while T3 question open -> MUST FAIL
    const dupQueue = await makeRetentionDriver({
      interactive: {
        turn1TurnId: 'turn-1',
        turn1FinishedWhileT3QuestionOpen: true,
        statusWhileQuestionOpen: 'waiting_input',
        queueEntryCountWhileQuestionOpen: 2,
        turn1RestoredAfterQuestionAnswered: true,
        restoredTurnIdAfterAnswer: 'turn-1',
        restoredStatusAfterAnswer: 'pending_review',
        turn2TurnId: 'turn-2',
        turn2Outcome: 'completed',
        finalTurnId: 'turn-2',
        finalOutcome: 'completed',
        turn2OverwrittenByTurn1: false,
      },
    })({ task: retentionTask, instance, projectDir, profileDir })
    assert.equal(dupQueue.ok, false)
    assert.ok(dupQueue.failureCodes.includes('t3_question_duplicate_queue_entry'))

    // 4. Turn 1 result not restored after answering T3 question -> MUST FAIL
    const lostTurn1 = await makeRetentionDriver({
      interactive: {
        turn1TurnId: 'turn-1',
        turn1FinishedWhileT3QuestionOpen: true,
        statusWhileQuestionOpen: 'waiting_input',
        queueEntryCountWhileQuestionOpen: 1,
        turn1RestoredAfterQuestionAnswered: false,
        restoredTurnIdAfterAnswer: null,
        restoredStatusAfterAnswer: 'idle',
        turn2TurnId: 'turn-2',
        turn2Outcome: 'completed',
        finalTurnId: 'turn-2',
        finalOutcome: 'completed',
        turn2OverwrittenByTurn1: false,
      },
    })({ task: retentionTask, instance, projectDir, profileDir })
    assert.equal(lostTurn1.ok, false)
    assert.ok(lostTurn1.failureCodes.includes('turn1_result_not_restored_after_answer'))

    // 5. Turn 2 result overwritten by Turn 1 (stale turnId or flag) -> MUST FAIL
    const overwrittenTurn2 = await makeRetentionDriver({
      finalTurnId: 'turn-1',
      interactive: {
        turn1TurnId: 'turn-1',
        turn1FinishedWhileT3QuestionOpen: true,
        statusWhileQuestionOpen: 'waiting_input',
        queueEntryCountWhileQuestionOpen: 1,
        turn1RestoredAfterQuestionAnswered: true,
        restoredTurnIdAfterAnswer: 'turn-1',
        restoredStatusAfterAnswer: 'pending_review',
        turn2TurnId: 'turn-2',
        turn2Outcome: 'completed',
        finalTurnId: 'turn-1',
        finalOutcome: 'completed',
        turn2OverwrittenByTurn1: true,
      },
    })({ task: retentionTask, instance, projectDir, profileDir })
    assert.equal(overwrittenTurn2.ok, false)
    assert.ok(overwrittenTurn2.failureCodes.includes('turn2_overwritten_by_turn1'))
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('separates missing_evidence, environment_blocked, and functional_failure, redacts secrets/prompts/paths, refuses unauthorized real models, and cleans up only run-scoped resources via runRealAcceptance', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-codex-e2e-'))
  const personalFile = join(workDir, 'personal-codex-auth.json')
  const fakeHome = join(workDir, 'fake-home')
  const fakeVerifyWorkDir = join(workDir, 'fake-verify-work')
  const fakeAppPath = join(fakeVerifyWorkDir, 'extracted', 'AgentDeck.app')
  const fakeExecPath = join(fakeAppPath, 'Contents', 'MacOS', 'AgentDeck')
  const fakeNodePath = join(fakeAppPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin', 'node')

  try {
    await mkdir(join(fakeAppPath, 'Contents', 'MacOS'), { recursive: true })
    await mkdir(join(fakeAppPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin'), { recursive: true })
    await mkdir(fakeHome, { recursive: true })
    await writeFile(fakeExecPath, '#!/bin/sh\n', 'utf8')
    await writeFile(fakeNodePath, '#!/bin/sh\n', 'utf8')
    await writeFile(personalFile, JSON.stringify({ keepMe: true }), 'utf8')

    // 1. Default real executor MUST refuse unauthorized live model execution (never spawns models)
    const { profileDir, projectDir, instance, okProbe } = makeDriverFixtureHelpers(workDir)
    await mkdir(profileDir, { recursive: true })
    await mkdir(projectDir, { recursive: true })
    const defaultDriver = createCodexAcceptanceDriver({
      probe: okProbe,
      baseEnv: {},
      homeDir: fakeHome,
    })
    await assert.rejects(
      () =>
        defaultDriver({
          task: { id: 'codex-hook-finish', harness: 'codex', entryKind: 'hook', taskKind: 'lifecycle_finish' },
          instance,
          projectDir,
          profileDir,
        }),
      /Refusing to execute live Codex model task/i,
    )

    // 2. Driver-level environment_blocked reason is redacted and categorized as environment_blocked
    const envBlockedDriver = createCodexAcceptanceDriver({
      homeDir: fakeHome,
      probe: async () => ({
        harness: 'codex',
        available: true,
        authenticated: true,
        status: OUTCOME_STATES.PASSED,
        version: 'codex-cli 0.42.0',
        reason: null,
        t3Host: { available: false, version: null, stateDbFound: false },
        entries: {
          hook: { ready: true, reason: null },
          disk_scan: { ready: true, reason: null },
          t3_host_correlation: {
            ready: false,
            reason: `Missing T3 state DB at ${fakeHome}/.t3/userdata/statev2.sqlite (api_key=sk-test-secret1234567890)`,
          },
        },
      }),
    })
    const envBlockedRes = await envBlockedDriver({
      task: { id: 'codex-t3-finish', harness: 'codex', entryKind: 't3_host_correlation', taskKind: 'lifecycle_finish' },
      instance,
      projectDir,
      profileDir,
    })
    assert.equal(envBlockedRes.status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(envBlockedRes.failureCategory, 'environment_blocked')
    assert.ok(!envBlockedRes.reason.includes(fakeHome), 'Expected home path redacted in env-blocked reason')
    assert.ok(!envBlockedRes.reason.includes('sk-test-secret1234567890'), 'Expected secret redacted in env-blocked reason')

    // 3. Full runRealAcceptance integration: passed + missing_evidence + environment_blocked + functional_failure + redaction + scoped cleanup
    const createdScopedDirs = []
    const codexDriver = createCodexAcceptanceDriver({
      homeDir: fakeHome,
      probe: async () => ({
        harness: 'codex',
        available: true,
        authenticated: true,
        status: OUTCOME_STATES.PASSED,
        version: 'codex-cli 0.42.0',
        reason: null,
        t3Host: { available: false, version: null, stateDbFound: false },
        entries: {
          hook: { ready: true, reason: null },
          disk_scan: { ready: true, reason: null },
          t3_host_correlation: { ready: false, reason: 'T3 host unavailable on this machine' },
        },
      }),
      executeTask: async ({ task, projectDir: pDir, codexHome, t3Home }) => {
        createdScopedDirs.push(codexHome, t3Home)
        const now = Date.now()
        const sessionId = `codex:sess-${task.id}`
        const turnId = `turn-${task.id}`
        const artifactPath = join(pDir, `${task.id}.txt`)
        await writeFile(artifactPath, `ok:${task.id}`, 'utf8')

        if (task.id === 'case-missing-hook') {
          // Only disk_scan observed, hook missing -> missing_evidence (MUST NOT be masked by disk_scan)
          return {
            invocations: 1,
            costUsd: 0,
            sessionId,
            turnId,
            observations: {
              hook: null,
              disk_scan: {
                observed: true,
                sourceKind: 'poller',
                adapterId: 'codex-fast-scan',
                signalType: 'task_complete',
                sessionId,
                turnId,
                observedAt: now + 5,
              },
            },
            toolSignal: {
              harness: 'codex',
              entryKind: 'hook',
              sessionId,
              turnId,
              eventType: 'Stop',
              state: 'finished',
              projectPath: pDir,
              timestamp: now + 5,
            },
            monitorSession: {
              harness: 'codex',
              sourceKind: 'hook',
              sessionId,
              turnId,
              state: 'finished',
              projectPath: pDir,
              observedAt: now + 10,
            },
            uiState: { sessionId, turnId, visible: true, status: 'pending_review', observedAt: now + 15 },
            taskResult: { sessionId, turnId, verified: true, outcome: 'completed', projectPath: pDir, artifacts: [artifactPath] },
          }
        }

        if (task.id === 'case-functional-mismatch') {
          // All evidence present, but UI shows wrong turnId -> functional_failure
          return {
            invocations: 1,
            costUsd: 0,
            sessionId,
            turnId,
            observations: {
              disk_scan: {
                observed: true,
                sourceKind: 'poller',
                adapterId: 'codex-fast-scan',
                signalType: 'task_complete',
                sessionId,
                turnId,
                observedAt: now + 5,
              },
            },
            toolSignal: {
              harness: 'codex',
              entryKind: 'disk_scan',
              sessionId,
              turnId,
              eventType: 'task_complete',
              state: 'finished',
              projectPath: pDir,
              timestamp: now + 5,
              prompt: 'TOP_SECRET_USER_PROMPT_SHOULD_NOT_APPEAR',
            },
            monitorSession: {
              harness: 'codex',
              sourceKind: 'disk_scan',
              sessionId,
              turnId,
              state: 'finished',
              projectPath: pDir,
              observedAt: now + 10,
            },
            uiState: { sessionId, turnId: 'turn-wrong-stale', visible: true, status: 'pending_review', observedAt: now + 15 },
            taskResult: { sessionId, turnId, verified: true, outcome: 'completed', projectPath: pDir, artifacts: [artifactPath] },
          }
        }

        // Passing case with secret/prompt payload that MUST be redacted in final report
        return {
          invocations: 1,
          costUsd: 0,
          sessionId,
          turnId,
          observations: {
            disk_scan: {
              observed: true,
              sourceKind: 'poller',
              adapterId: 'codex-fast-scan',
              signalType: 'task_complete',
              sessionId,
              turnId,
              observedAt: now + 5,
            },
          },
          toolSignal: {
            harness: 'codex',
            entryKind: 'disk_scan',
            sessionId,
            turnId,
            eventType: 'task_complete',
            state: 'finished',
            projectPath: pDir,
            timestamp: now + 5,
            prompt: 'PRIVATE_PROMPT_CONTENT_123',
            api_key: 'sk-live-abcdef1234567890',
          },
          monitorSession: {
            harness: 'codex',
            sourceKind: 'disk_scan',
            sessionId,
            turnId,
            state: 'finished',
            projectPath: pDir,
            observedAt: now + 10,
          },
          uiState: { sessionId, turnId, visible: true, status: 'pending_review', observedAt: now + 15 },
          taskResult: { sessionId, turnId, verified: true, outcome: 'completed', projectPath: pDir, artifacts: [artifactPath] },
        }
      },
    })

    let launchedProjectDir = null
    let launchedProfileDir = null
    const runResult = await runRealAcceptance(
      {
        zipPath: '/tmp/fake-candidate.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: false,
        env: {},
        homeDir: fakeHome,
        harnesses: ['codex'],
        budget: { maxInvocations: 10, maxCostUsd: 1, maxDurationMs: 30000 },
        tasks: [
          {
            id: 'case-pass-disk',
            harness: 'codex',
            entryKind: 'disk_scan',
            taskKind: 'lifecycle_finish',
            invokesRealModel: false,
            expectedMonitorState: 'finished',
            expectedUiStatus: 'pending_review',
            expectedOutcome: 'completed',
          },
          {
            id: 'case-missing-hook',
            harness: 'codex',
            entryKind: 'hook',
            taskKind: 'lifecycle_finish',
            invokesRealModel: false,
            expectedMonitorState: 'finished',
            expectedUiStatus: 'pending_review',
            expectedOutcome: 'completed',
          },
          {
            id: 'case-env-blocked-t3',
            harness: 'codex',
            entryKind: 't3_host_correlation',
            taskKind: 'lifecycle_finish',
            invokesRealModel: false,
            expectedMonitorState: 'finished',
            expectedUiStatus: 'pending_review',
            expectedOutcome: 'completed',
          },
          {
            id: 'case-functional-mismatch',
            harness: 'codex',
            entryKind: 'disk_scan',
            taskKind: 'lifecycle_finish',
            invokesRealModel: false,
            expectedMonitorState: 'finished',
            expectedUiStatus: 'pending_review',
            expectedOutcome: 'completed',
          },
        ],
        drivers: { codex: codexDriver },
        personalPathsToGuard: [personalFile],
      },
      {
        verifyPackage: async () => ({
          ok: true,
          workDir: fakeVerifyWorkDir,
          candidate: {
            commit: 'deadbeef',
            actualVersion: '1.2.3',
            actualBuild: '99',
            actualBundleId: 'com.tsichichang.agentdeck',
            zipSha256: 'a'.repeat(64),
            source: 'local',
            zipFilename: 'AgentDeck-1.2.3.zip',
          },
          steps: [],
        }),
        launchIsolatedInstance: async ({ appPath, profileDir: pDir, projectDir: projDir }) => {
          launchedProfileDir = pDir
          launchedProjectDir = projDir
          const sockPath = join(pDir, 'run', 'ingest.sock')
          await mkdir(join(pDir, 'run'), { recursive: true, mode: 0o700 })
          await writeFile(sockPath, '', 'utf8')
          return {
            ok: true,
            appPid: null,
            osExecutablePath: join(appPath, 'Contents', 'MacOS', 'AgentDeck'),
            monitorOsExecutablePath: join(appPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin', 'node'),
            identity: {
              schemaVersion: 1,
              runID: 'run-codex-e2e',
              pid: process.pid,
              bundlePath: appPath,
              executablePath: join(appPath, 'Contents', 'MacOS', 'AgentDeck'),
              profileDirectory: pDir,
              projectPath: projDir,
              socketPath: sockPath,
              monitorRuntimeDirectory: join(pDir, 'agent-monitor'),
              monitorHomeDirectory: join(pDir, 'home'),
              monitorChildPID: process.pid,
              monitorChildExecutablePath: join(appPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin', 'node'),
              createdResources: {
                socketFile: sockPath,
                temporaryDirectories: [],
                instanceFile: join(pDir, 'instance.json'),
              },
            },
            stop: async () => {},
          }
        },
        probeTool: async harness => ({
          harness,
          available: true,
          authenticated: true,
          version: 'codex-cli 0.42.0',
          reason: null,
        }),
      },
    )

    assert.equal(runResult.report.toolVersions.codex, 'codex-cli 0.42.0')
    assert.equal(runResult.report.authorization.realModelInvocationsCount, 0)

    const byId = Object.fromEntries(runResult.report.items.map(item => [item.id, item]))
    assert.equal(byId['case-pass-disk'].status, OUTCOME_STATES.PASSED)
    assert.equal(byId['case-pass-disk'].entryKind, 'disk_scan')
    assert.equal(byId['case-pass-disk'].evidence.failureCategory, null)

    assert.equal(byId['case-missing-hook'].status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
    assert.equal(byId['case-missing-hook'].evidence.failureCategory, 'missing_evidence')
    assert.ok(byId['case-missing-hook'].evidence.semanticFailureCodes.includes('missing_independent_entry_evidence'))

    assert.equal(byId['case-env-blocked-t3'].status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)

    assert.equal(byId['case-functional-mismatch'].status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
    assert.equal(byId['case-functional-mismatch'].evidence.failureCategory, 'functional_failure')
    assert.ok(byId['case-functional-mismatch'].correlation.mismatches.some(m => m.code === 'turn_id_mismatch'))

    // Redaction check across full JSON report & HTML report
    const serialized = JSON.stringify(runResult.report)
    assert.ok(!serialized.includes('PRIVATE_PROMPT_CONTENT_123'))
    assert.ok(!serialized.includes('TOP_SECRET_USER_PROMPT_SHOULD_NOT_APPEAR'))
    assert.ok(!serialized.includes('sk-live-abcdef1234567890'))
    assert.ok(!runResult.html.includes('PRIVATE_PROMPT_CONTENT_123'))
    assert.ok(!runResult.html.includes('sk-live-abcdef1234567890'))

    // Scoped cleanup removed run temp dirs (codexHome, t3Home, profile, project) and left personal file untouched
    assert.equal(runResult.report.cleanup.ok, true)
    assert.equal(runResult.report.cleanup.dailyDataUntouched, true)
    for (const dir of [...createdScopedDirs, launchedProfileDir, launchedProjectDir]) {
      await assert.rejects(() => lstat(dir))
    }
    const personalStat = await lstat(personalFile)
    assert.equal(personalStat.isFile(), true)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})
