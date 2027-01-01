import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { lstat, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import {
  PI_ENTRY_KIND,
  PI_ENTRY_POINTS,
  PI_HARNESS,
  PI_OUTCOME_CATEGORIES,
  PI_TASK_KINDS,
  createPiAcceptanceDriver,
  createPiAcceptanceTasks,
  preparePiIsolatedEnvironment,
  verifyPiAutoRetryDistinction,
  verifyPiExtensionProvenance,
  verifyPiInteractiveChecks,
  verifyPiLifecycleChecks,
} from '../../scripts/testing/acceptance-drivers/pi.mjs'
import {
  ACCEPTANCE_EXIT_CODES,
  OUTCOME_STATES,
  runRealAcceptance,
} from '../../scripts/testing/real-acceptance-runner.mjs'

test('declares Pi extension entry point metadata and canonical task plan', () => {
  assert.equal(PI_HARNESS, 'pi')
  assert.equal(PI_ENTRY_KIND, 'extension')
  assert.deepEqual(Object.values(PI_OUTCOME_CATEGORIES).sort(), [
    'environment_blocked',
    'functional_failure',
    'missing_evidence',
    'passed',
  ])

  assert.ok(Array.isArray(PI_ENTRY_POINTS) && PI_ENTRY_POINTS.length === 1)
  const extEntry = PI_ENTRY_POINTS[0]
  assert.equal(extEntry.entryKind, 'extension')
  assert.equal(extEntry.sourceKind, 'extension')
  assert.equal(extEntry.adapterIdPrefix, 'pi-ext:')
  assert.equal(extEntry.requiresNativeSignal, true)
  assert.equal(extEntry.adapterRelativePath, 'Contents/Resources/agent-monitor/src/adapters/pi.js')
  assert.deepEqual(extEntry.supportedLifecycle, [
    'create',
    'work',
    'finish',
    'cancel',
    'restart_recovery',
    'safe_error',
  ])
  assert.deepEqual(extEntry.supportedInteractions, ['question', 'approval', 'subagent'])

  const tasks = createPiAcceptanceTasks()
  const taskIds = tasks.map(t => t.id)
  assert.ok(taskIds.includes(PI_TASK_KINDS.LIFECYCLE_COMPLETE))
  assert.ok(taskIds.includes(PI_TASK_KINDS.LIFECYCLE_CANCEL))
  assert.ok(taskIds.includes(PI_TASK_KINDS.LIFECYCLE_RESTART_RECOVERY))
  assert.ok(taskIds.includes(PI_TASK_KINDS.LIFECYCLE_SAFE_ERROR))
  assert.ok(taskIds.includes(PI_TASK_KINDS.AUTO_RETRY_SETTLE))
  assert.ok(taskIds.includes(PI_TASK_KINDS.INTERACTIVE_CHECKS))

  for (const task of tasks) {
    assert.equal(task.harness, 'pi')
    assert.equal(task.entryKind, 'extension')
    assert.equal(task.invokesRealModel, true)
  }

  const cancelTask = tasks.find(t => t.id === PI_TASK_KINDS.LIFECYCLE_CANCEL)
  assert.equal(cancelTask.expectedMonitorState, 'cancelled')
  assert.equal(cancelTask.expectedUiStatus, 'idle')
  assert.equal(cancelTask.expectedOutcome, 'cancelled')

  const errorTask = tasks.find(t => t.id === PI_TASK_KINDS.LIFECYCLE_SAFE_ERROR)
  assert.equal(errorTask.expectedMonitorState, 'error')
  assert.equal(errorTask.expectedUiStatus, 'error')
  assert.equal(errorTask.expectedOutcome, 'error')

  const filtered = createPiAcceptanceTasks({
    include: [PI_TASK_KINDS.LIFECYCLE_COMPLETE, PI_TASK_KINDS.AUTO_RETRY_SETTLE],
  })
  assert.deepEqual(filtered.map(t => t.id), [
    PI_TASK_KINDS.LIFECYCLE_COMPLETE,
    PI_TASK_KINDS.AUTO_RETRY_SETTLE,
  ])
})

test('preparePiIsolatedEnvironment creates run-scoped extension shim pointing to candidate bundle and isolates monitor socket without touching homeDir', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-pi-iso-'))
  try {
    const fakeHome = join(workDir, 'home')
    const personalExtPath = join(fakeHome, '.pi/agent/extensions/agent-monitor.js')
    await mkdir(join(fakeHome, '.pi/agent/extensions'), { recursive: true })
    await writeFile(personalExtPath, '// personal user extension\n', 'utf8')
    const personalBefore = await lstat(personalExtPath)

    const bundlePath = join(workDir, 'extracted/AgentDeck.app')
    const bundledAdapter = join(bundlePath, 'Contents/Resources/agent-monitor/src/adapters/pi.js')
    await mkdir(join(bundlePath, 'Contents/Resources/agent-monitor/src/adapters'), { recursive: true })
    await writeFile(bundledAdapter, 'export default function piExt() {}\n', 'utf8')

    const profileDir = join(workDir, 'profile')
    const projectDir = join(workDir, 'project')
    const socketPath = join(profileDir, 'monitor.sock')
    await mkdir(profileDir, { recursive: true })
    await mkdir(projectDir, { recursive: true })

    const registeredPaths = []
    const prepared = await preparePiIsolatedEnvironment({
      instance: {
        runID: 'run-pi-001',
        bundlePath,
        socketPath,
      },
      task: { id: PI_TASK_KINDS.LIFECYCLE_COMPLETE },
      profileDir,
      projectDir,
      homeDir: fakeHome,
      baseEnv: {
        PATH: '/usr/bin:/bin',
        AGENT_MONITOR_DISABLED: '1',
        AGENT_MONITOR_SOCKET: join(fakeHome, '.agent-monitor/ingest.sock'),
        ANTHROPIC_API_KEY: 'sk-ant-test-key-should-be-preserved-in-child-env',
      },
      registerTempPath: p => registeredPaths.push(p),
    })

    assert.equal(prepared.ok, true)
    assert.equal(prepared.adapterPath, bundledAdapter)
    assert.ok(prepared.extensionShimPath.startsWith(profileDir))
    assert.ok(registeredPaths.includes(prepared.extensionDir))

    const shimContent = await readFile(prepared.extensionShimPath, 'utf8')
    assert.ok(shimContent.includes(bundledAdapter))
    assert.match(shimContent, /^export \{ default \} from '/)

    assert.equal(prepared.env.AGENT_MONITOR_SOCKET, socketPath)
    assert.equal(prepared.env.AGENT_MONITOR_DISABLED, undefined)
    assert.equal(prepared.env.AGENTDECK_ACCEPTANCE_RUN_ID, 'run-pi-001')
    assert.equal(prepared.env.AGENTDECK_ACCEPTANCE_TASK_ID, PI_TASK_KINDS.LIFECYCLE_COMPLETE)

    // Personal ~/.pi extension MUST remain completely untouched
    const personalAfter = await lstat(personalExtPath)
    assert.equal(personalAfter.mtimeMs, personalBefore.mtimeMs)
    assert.equal(await readFile(personalExtPath, 'utf8'), '// personal user extension\n')

    // Reject daily socket path
    const dailyRejected = await preparePiIsolatedEnvironment({
      instance: {
        runID: 'run-pi-002',
        bundlePath,
        socketPath: join(fakeHome, '.agent-monitor/ingest.sock'),
      },
      task: { id: PI_TASK_KINDS.LIFECYCLE_COMPLETE },
      profileDir,
      projectDir,
      homeDir: fakeHome,
      baseEnv: {},
    })
    assert.equal(dailyRejected.ok, false)
    assert.equal(dailyRejected.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(dailyRejected.code, 'daily_socket_forbidden')

    // Reject missing candidate bundle adapter
    const missingAdapter = await preparePiIsolatedEnvironment({
      instance: {
        runID: 'run-pi-003',
        bundlePath: join(workDir, 'missing-bundle.app'),
        socketPath,
      },
      task: { id: PI_TASK_KINDS.LIFECYCLE_COMPLETE },
      profileDir,
      projectDir,
      homeDir: fakeHome,
      baseEnv: {},
    })
    assert.equal(missingAdapter.ok, false)
    assert.equal(missingAdapter.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(missingAdapter.code, 'missing_bundled_pi_adapter')
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('verifyPiExtensionProvenance accepts traceable Pi extension events and rejects process-only, card-only, poller-only, and stale observations as missing_evidence or failure', () => {
  const projectDir = '/tmp/agentdeck-pi-proj-1'
  const taskStartedAtMs = 1700000000000

  // 1. Valid extension provenance traceable to current task & turn
  const valid = verifyPiExtensionProvenance(
    {
      extensionLoaded: true,
      extensionAdapterPath: '/tmp/extracted/AgentDeck.app/Contents/Resources/agent-monitor/src/adapters/pi.js',
      processDetected: true,
      frames: [
        {
          adapter_id: 'pi-ext:42001:pi-sess-1',
          source_kind: 'extension',
          harness: 'pi',
          type: 'instance.started',
          instance_id: 'pi:42001:pi-sess-1',
          occurred_at_ms: taskStartedAtMs + 50,
          payload: { metadata: { cwd: projectDir } },
        },
        {
          adapter_id: 'pi-ext:42001:pi-sess-1',
          source_kind: 'extension',
          harness: 'pi',
          type: 'turn.started',
          instance_id: 'pi:42001:pi-sess-1',
          occurred_at_ms: taskStartedAtMs + 100,
          payload: { turn_id: 'turn-pi-001', metadata: { cwd: projectDir } },
        },
        {
          adapter_id: 'pi-ext:42001:pi-sess-1',
          source_kind: 'extension',
          harness: 'pi',
          type: 'turn.ended',
          instance_id: 'pi:42001:pi-sess-1',
          occurred_at_ms: taskStartedAtMs + 400,
          payload: { turn_id: 'turn-pi-001' },
        },
      ],
    },
    {
      projectDir,
      taskStartedAtMs,
      expectedSessionId: 'pi:42001:pi-sess-1',
      expectedTurnId: 'turn-pi-001',
    },
  )
  assert.equal(valid.ok, true)
  assert.equal(valid.category, PI_OUTCOME_CATEGORIES.PASSED)
  assert.equal(valid.extensionVerified, true)
  assert.equal(valid.sessionId, 'pi:42001:pi-sess-1')
  assert.equal(valid.turnId, 'turn-pi-001')
  assert.equal(valid.extensionFrameCount, 3)

  // 2. Process detected ONLY (no extension loaded / no extension frames) -> missing_evidence
  const processOnly = verifyPiExtensionProvenance(
    {
      extensionLoaded: false,
      processDetected: true,
      frames: [],
      uiCardPresent: false,
    },
    { projectDir, taskStartedAtMs },
  )
  assert.equal(processOnly.ok, false)
  assert.equal(processOnly.category, PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE)
  assert.equal(processOnly.code, 'missing_extension_evidence')
  assert.match(processOnly.message, /extension/i)

  // 3. Session card appeared ONLY (with poller/scan snapshot, zero extension events) -> missing_evidence
  const cardOnly = verifyPiExtensionProvenance(
    {
      extensionLoaded: false,
      processDetected: true,
      uiCardPresent: true,
      frames: [
        {
          adapter_id: 'pi-poller:42001',
          source_kind: 'poller',
          harness: 'pi',
          type: 'state.snapshot',
          instance_id: 'pi:42001:pi-sess-1',
          occurred_at_ms: taskStartedAtMs + 100,
          payload: { metadata: { cwd: projectDir } },
        },
      ],
    },
    { projectDir, taskStartedAtMs },
  )
  assert.equal(cardOnly.ok, false)
  assert.equal(cardOnly.category, PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE)
  assert.equal(cardOnly.code, 'missing_extension_evidence')

  // 4. Extension loaded=true but only emitted instance.started with NO turn signal -> missing_evidence
  const noTurnSignal = verifyPiExtensionProvenance(
    {
      extensionLoaded: true,
      frames: [
        {
          adapter_id: 'pi-ext:42001:pi-sess-1',
          source_kind: 'extension',
          harness: 'pi',
          type: 'instance.started',
          instance_id: 'pi:42001:pi-sess-1',
          occurred_at_ms: taskStartedAtMs + 50,
          payload: { metadata: { cwd: projectDir } },
        },
      ],
    },
    { projectDir, taskStartedAtMs },
  )
  assert.equal(noTurnSignal.ok, false)
  assert.equal(noTurnSignal.category, PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE)
  assert.equal(noTurnSignal.code, 'missing_turn_traceability')

  // 5. Stale extension frames predating current task -> functional_failure (stale_extension_evidence)
  const stale = verifyPiExtensionProvenance(
    {
      extensionLoaded: true,
      frames: [
        {
          adapter_id: 'pi-ext:42001:pi-sess-old',
          source_kind: 'extension',
          harness: 'pi',
          type: 'turn.started',
          instance_id: 'pi:42001:pi-sess-old',
          occurred_at_ms: taskStartedAtMs - 10000,
          payload: { turn_id: 'turn-old', metadata: { cwd: projectDir } },
        },
      ],
    },
    { projectDir, taskStartedAtMs },
  )
  assert.equal(stale.ok, false)
  assert.equal(stale.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
  assert.ok(stale.problems.some(p => p.code === 'stale_extension_evidence'))

  // 6. Frame cwd outside temp projectDir -> functional_failure
  const outsideProject = verifyPiExtensionProvenance(
    {
      extensionLoaded: true,
      frames: [
        {
          adapter_id: 'pi-ext:42001:pi-sess-daily',
          source_kind: 'extension',
          harness: 'pi',
          type: 'turn.started',
          instance_id: 'pi:42001:pi-sess-daily',
          occurred_at_ms: taskStartedAtMs + 100,
          payload: { turn_id: 'turn-daily', metadata: { cwd: '/Users/someone/daily-repo' } },
        },
      ],
    },
    { projectDir, taskStartedAtMs },
  )
  assert.equal(outsideProject.ok, false)
  assert.equal(outsideProject.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
  assert.ok(outsideProject.problems.some(p => p.code === 'extension_cwd_outside_temp_project'))
})

test('verifyPiAutoRetryDistinction enforces 0 reminders on intermediate agent_end, same turn identity across retries, and exactly 1 reminder on final settle', () => {
  // 1. Valid auto-retry success: attempt 1 agent_end -> 0 reminders, retry -> attempt 2 same turn -> agent_settled -> 1 reminder, duplicate -> 0
  const okSuccess = verifyPiAutoRetryDistinction({
    turnId: 'turn-retry-1',
    turnGeneration: 1,
    expectedOutcome: 'completed',
    steps: [
      {
        kind: 'intermediate_agent_end',
        attempt: 1,
        turnId: 'turn-retry-1',
        turnGeneration: 1,
        monitorState: 'working',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
      {
        kind: 'auto_retry_start',
        attempt: 1,
        turnId: 'turn-retry-1',
        turnGeneration: 1,
        monitorState: 'working',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
      {
        kind: 'intermediate_agent_end',
        attempt: 2,
        turnId: 'turn-retry-1',
        turnGeneration: 1,
        monitorState: 'working',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
      {
        kind: 'agent_settled',
        aborted: false,
        turnId: 'turn-retry-1',
        turnGeneration: 1,
        monitorState: 'completed',
        completionReminderDelta: 1,
        errorAlertDelta: 0,
      },
      {
        kind: 'duplicate_trailing_signal',
        turnId: 'turn-retry-1',
        turnGeneration: 1,
        monitorState: 'completed',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
    ],
  })
  assert.equal(okSuccess.ok, true)
  assert.equal(okSuccess.category, PI_OUTCOME_CATEGORIES.PASSED)
  assert.equal(okSuccess.intermediateReminderCount, 0)
  assert.equal(okSuccess.finalReminderCount, 1)
  assert.equal(okSuccess.totalCompletionReminders, 1)

  // 2. Premature reminder triggered on intermediate agent_end -> functional_failure
  const premature = verifyPiAutoRetryDistinction({
    turnId: 'turn-retry-2',
    turnGeneration: 1,
    expectedOutcome: 'completed',
    steps: [
      {
        kind: 'intermediate_agent_end',
        attempt: 1,
        turnId: 'turn-retry-2',
        turnGeneration: 1,
        monitorState: 'completed',
        completionReminderDelta: 1,
        errorAlertDelta: 0,
      },
      {
        kind: 'auto_retry_start',
        attempt: 1,
        turnId: 'turn-retry-2',
        turnGeneration: 1,
        monitorState: 'working',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
      {
        kind: 'agent_settled',
        aborted: false,
        turnId: 'turn-retry-2',
        turnGeneration: 1,
        monitorState: 'completed',
        completionReminderDelta: 1,
        errorAlertDelta: 0,
      },
    ],
  })
  assert.equal(premature.ok, false)
  assert.equal(premature.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
  assert.ok(premature.problems.some(p => p.code === 'premature_intermediate_reminder'))

  // 3. Duplicate reminder on final settle / trailing signal -> functional_failure
  const dupReminder = verifyPiAutoRetryDistinction({
    turnId: 'turn-retry-3',
    turnGeneration: 1,
    expectedOutcome: 'completed',
    steps: [
      {
        kind: 'intermediate_agent_end',
        attempt: 1,
        turnId: 'turn-retry-3',
        turnGeneration: 1,
        monitorState: 'working',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
      {
        kind: 'agent_settled',
        aborted: false,
        turnId: 'turn-retry-3',
        turnGeneration: 1,
        monitorState: 'completed',
        completionReminderDelta: 1,
        errorAlertDelta: 0,
      },
      {
        kind: 'duplicate_trailing_signal',
        turnId: 'turn-retry-3',
        turnGeneration: 1,
        monitorState: 'completed',
        completionReminderDelta: 1,
        errorAlertDelta: 0,
      },
    ],
  })
  assert.equal(dupReminder.ok, false)
  assert.equal(dupReminder.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
  assert.ok(dupReminder.problems.some(p => p.code === 'duplicate_final_reminder'))

  // 4. Retry changed turnId / turnGeneration -> functional_failure
  const splitTurn = verifyPiAutoRetryDistinction({
    turnId: 'turn-retry-4',
    turnGeneration: 1,
    expectedOutcome: 'completed',
    steps: [
      {
        kind: 'intermediate_agent_end',
        attempt: 1,
        turnId: 'turn-retry-4',
        turnGeneration: 1,
        monitorState: 'working',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
      {
        kind: 'agent_settled',
        aborted: false,
        turnId: 'turn-retry-4-new',
        turnGeneration: 2,
        monitorState: 'completed',
        completionReminderDelta: 1,
        errorAlertDelta: 0,
      },
    ],
  })
  assert.equal(splitTurn.ok, false)
  assert.equal(splitTurn.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
  assert.ok(splitTurn.problems.some(p => p.code === 'retry_split_turn_identity'))

  // 5. Missing intermediate attempt or missing final agent_settled -> missing_evidence
  const missingIntermediate = verifyPiAutoRetryDistinction({
    turnId: 'turn-retry-5',
    turnGeneration: 1,
    expectedOutcome: 'completed',
    steps: [
      {
        kind: 'agent_settled',
        aborted: false,
        turnId: 'turn-retry-5',
        turnGeneration: 1,
        monitorState: 'completed',
        completionReminderDelta: 1,
        errorAlertDelta: 0,
      },
    ],
  })
  assert.equal(missingIntermediate.ok, false)
  assert.equal(missingIntermediate.category, PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE)
  assert.equal(missingIntermediate.code, 'missing_intermediate_attempt_evidence')

  // 6. Retry cancelled -> 0 completion reminders and 0 error alerts
  const retryCancelled = verifyPiAutoRetryDistinction({
    turnId: 'turn-retry-6',
    turnGeneration: 1,
    expectedOutcome: 'cancelled',
    steps: [
      {
        kind: 'intermediate_agent_end',
        attempt: 1,
        turnId: 'turn-retry-6',
        turnGeneration: 1,
        monitorState: 'working',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
      {
        kind: 'agent_settled',
        aborted: false,
        finalError: 'Retry cancelled',
        turnId: 'turn-retry-6',
        turnGeneration: 1,
        monitorState: 'cancelled',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
    ],
  })
  assert.equal(retryCancelled.ok, true)
  assert.equal(retryCancelled.totalCompletionReminders, 0)
  assert.equal(retryCancelled.totalErrorAlerts, 0)

  // 7. Exhausted retry error -> 0 completion reminders and exactly 1 error alert
  const retryErrorOk = verifyPiAutoRetryDistinction({
    turnId: 'turn-retry-7',
    turnGeneration: 1,
    expectedOutcome: 'error',
    steps: [
      {
        kind: 'intermediate_agent_end',
        attempt: 1,
        turnId: 'turn-retry-7',
        turnGeneration: 1,
        monitorState: 'working',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
      {
        kind: 'agent_settled',
        aborted: false,
        turnId: 'turn-retry-7',
        turnGeneration: 1,
        monitorState: 'error',
        completionReminderDelta: 0,
        errorAlertDelta: 1,
      },
    ],
  })
  assert.equal(retryErrorOk.ok, true)
  assert.equal(retryErrorOk.totalCompletionReminders, 0)
  assert.equal(retryErrorOk.totalErrorAlerts, 1)

  const retryErrorBadCompletion = verifyPiAutoRetryDistinction({
    turnId: 'turn-retry-8',
    turnGeneration: 1,
    expectedOutcome: 'error',
    steps: [
      {
        kind: 'intermediate_agent_end',
        attempt: 1,
        turnId: 'turn-retry-8',
        turnGeneration: 1,
        monitorState: 'working',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
      {
        kind: 'agent_settled',
        aborted: false,
        turnId: 'turn-retry-8',
        turnGeneration: 1,
        monitorState: 'error',
        completionReminderDelta: 1,
        errorAlertDelta: 0,
      },
    ],
  })
  assert.equal(retryErrorBadCompletion.ok, false)
  assert.equal(retryErrorBadCompletion.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
  assert.ok(retryErrorBadCompletion.problems.some(p => p.code === 'unexpected_completion_reminder'))
  assert.ok(retryErrorBadCompletion.problems.some(p => p.code === 'missing_error_alert'))

  // 8. Missing final agent_settled -> missing_evidence
  const missingSettle = verifyPiAutoRetryDistinction({
    turnId: 'turn-retry-9',
    turnGeneration: 1,
    expectedOutcome: 'completed',
    steps: [
      {
        kind: 'intermediate_agent_end',
        attempt: 1,
        turnId: 'turn-retry-9',
        turnGeneration: 1,
        monitorState: 'working',
        completionReminderDelta: 0,
        errorAlertDelta: 0,
      },
    ],
  })
  assert.equal(missingSettle.ok, false)
  assert.equal(missingSettle.category, PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE)
  assert.equal(missingSettle.code, 'missing_final_settle_evidence')
})

test('verifyPiLifecycleChecks verifies create/work/finish, cancel, exit/restart & recovery, and safe error with distinct failure/missing/blocked states', () => {
  // 1. Complete lifecycle (create -> work -> finish)
  const complete = verifyPiLifecycleChecks({
    requiredPhases: ['create', 'work', 'finish'],
    create: { observed: true, eventType: 'instance.started' },
    work: { observed: true, monitorState: 'working', uiStatus: 'working' },
    finish: { observed: true, monitorState: 'completed', uiStatus: 'pending_review', completionReminders: 1 },
  })
  assert.equal(complete.ok, true)
  assert.equal(complete.category, PI_OUTCOME_CATEGORIES.PASSED)

  // 2. Cancel lifecycle: must produce 0 completion reminders
  const cancelOk = verifyPiLifecycleChecks({
    requiredPhases: ['create', 'work', 'cancel'],
    create: { observed: true, eventType: 'instance.started' },
    work: { observed: true, monitorState: 'working', uiStatus: 'working' },
    cancel: { observed: true, eventType: 'turn.interrupted', monitorState: 'cancelled', uiStatus: 'idle', completionReminders: 0 },
  })
  assert.equal(cancelOk.ok, true)

  const cancelBadReminder = verifyPiLifecycleChecks({
    requiredPhases: ['create', 'work', 'cancel'],
    create: { observed: true, eventType: 'instance.started' },
    work: { observed: true, monitorState: 'working', uiStatus: 'working' },
    cancel: { observed: true, eventType: 'turn.interrupted', monitorState: 'cancelled', uiStatus: 'idle', completionReminders: 1 },
  })
  assert.equal(cancelBadReminder.ok, false)
  assert.equal(cancelBadReminder.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
  assert.ok(cancelBadReminder.problems.some(p => p.code === 'cancel_emitted_completion_reminder'))

  // 3. Exit/restart & recovery: preserves confirmed state or inferred idle (never guesses finished) and tracks post-restart turn
  const restartOk = verifyPiLifecycleChecks({
    requiredPhases: ['create', 'restart_recovery'],
    create: { observed: true, eventType: 'instance.started' },
    restart_recovery: {
      observed: true,
      exitedCleanly: true,
      restarted: true,
      guessedFinishedOnReload: false,
      recoveredSessionTracked: true,
    },
  })
  assert.equal(restartOk.ok, true)

  const restartGuessedFinished = verifyPiLifecycleChecks({
    requiredPhases: ['restart_recovery'],
    restart_recovery: {
      observed: true,
      exitedCleanly: true,
      restarted: true,
      guessedFinishedOnReload: true,
      recoveredSessionTracked: true,
    },
  })
  assert.equal(restartGuessedFinished.ok, false)
  assert.equal(restartGuessedFinished.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
  assert.ok(restartGuessedFinished.problems.some(p => p.code === 'reload_guessed_finished'))

  // 4. Safe error: valid error vs misclassified as finished vs safelyTriggerable=false -> environment_blocked
  const safeErrOk = verifyPiLifecycleChecks({
    requiredPhases: ['safe_error'],
    safe_error: { observed: true, safelyTriggerable: true, monitorState: 'error', uiStatus: 'error', completionReminders: 0, errorAlerts: 1 },
  })
  assert.equal(safeErrOk.ok, true)

  const safeErrMisclassified = verifyPiLifecycleChecks({
    requiredPhases: ['safe_error'],
    safe_error: { observed: true, safelyTriggerable: true, monitorState: 'completed', uiStatus: 'pending_review', completionReminders: 1, errorAlerts: 0 },
  })
  assert.equal(safeErrMisclassified.ok, false)
  assert.equal(safeErrMisclassified.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)

  const safeErrBlocked = verifyPiLifecycleChecks({
    requiredPhases: ['safe_error'],
    safe_error: { observed: false, safelyTriggerable: false, reason: 'Provider does not expose safe deterministic error trigger' },
  })
  assert.equal(safeErrBlocked.ok, false)
  assert.equal(safeErrBlocked.category, PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED)

  // 5. Missing required phase evidence -> missing_evidence
  const missingWork = verifyPiLifecycleChecks({
    requiredPhases: ['create', 'work', 'finish'],
    create: { observed: true, eventType: 'instance.started' },
    work: { observed: false },
    finish: { observed: true, monitorState: 'completed', uiStatus: 'pending_review', completionReminders: 1 },
  })
  assert.equal(missingWork.ok, false)
  assert.equal(missingWork.category, PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE)
})

test('verifyPiInteractiveChecks checks question, approval, and subagent interactions individually and enforces ADR-0007 aggregation', () => {
  const allOk = verifyPiInteractiveChecks({
    requiredChecks: ['question', 'approval', 'subagent'],
    question: {
      observed: true,
      promptKind: 'select',
      waitingReason: 'user_question',
      monitorWaitingState: 'waiting_input',
      resolved: true,
      resolution: 'unknown',
      resumedWorking: true,
    },
    approval: {
      observed: true,
      promptKind: 'confirm',
      waitingReason: 'permission_approval',
      monitorWaitingState: 'waiting_input',
      executedBeforeApproval: false,
      resolved: true,
      resolution: 'unknown',
      resumedWorking: true,
    },
    subagent: {
      observed: true,
      waitStarted: true,
      waitEnded: true,
      aggregatedIntoParent: true,
      standaloneCardCreated: false,
      parentSessionId: 'pi:42001:pi-sess-int',
    },
  })
  assert.equal(allOk.ok, true)
  assert.equal(allOk.category, PI_OUTCOME_CATEGORIES.PASSED)
  assert.equal(allOk.checks.question.status, PI_OUTCOME_CATEGORIES.PASSED)
  assert.equal(allOk.checks.approval.status, PI_OUTCOME_CATEGORIES.PASSED)
  assert.equal(allOk.checks.subagent.status, PI_OUTCOME_CATEGORIES.PASSED)

  // Side effect before approval -> functional_failure
  const prematureApprovalEffect = verifyPiInteractiveChecks({
    requiredChecks: ['approval'],
    approval: {
      observed: true,
      promptKind: 'confirm',
      waitingReason: 'permission_approval',
      monitorWaitingState: 'waiting_input',
      executedBeforeApproval: true,
      resolved: true,
      resumedWorking: true,
    },
  })
  assert.equal(prematureApprovalEffect.ok, false)
  assert.equal(prematureApprovalEffect.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
  assert.equal(prematureApprovalEffect.checks.approval.status, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)

  // Subagent spawning a standalone top-level card -> violates ADR-0007 -> functional_failure
  const standaloneSubagent = verifyPiInteractiveChecks({
    requiredChecks: ['subagent'],
    subagent: {
      observed: true,
      waitStarted: true,
      waitEnded: true,
      aggregatedIntoParent: false,
      standaloneCardCreated: true,
    },
  })
  assert.equal(standaloneSubagent.ok, false)
  assert.equal(standaloneSubagent.category, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
  assert.ok(standaloneSubagent.problems.some(p => p.code === 'subagent_standalone_card_forbidden'))

  // Missing question evidence -> missing_evidence
  const missingQuestion = verifyPiInteractiveChecks({
    requiredChecks: ['question'],
    question: { observed: false },
  })
  assert.equal(missingQuestion.ok, false)
  assert.equal(missingQuestion.category, PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE)
  assert.equal(missingQuestion.checks.question.status, PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE)

  // Interactive check blocked by headless environment -> environment_blocked
  const headlessBlocked = verifyPiInteractiveChecks({
    requiredChecks: ['question'],
    question: { observed: false, environmentBlocked: true, reason: 'Pi running with hasUI=false in current environment' },
  })
  assert.equal(headlessBlocked.ok, false)
  assert.equal(headlessBlocked.category, PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED)
  assert.equal(headlessBlocked.checks.question.status, PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED)
})

async function pathExists(p) {
  try {
    await lstat(p)
    return true
  } catch {
    return false
  }
}

async function createFakeCandidateFixture(workDir) {
  const extractedApp = join(workDir, 'extracted/AgentDeck.app')
  const appExec = join(extractedApp, 'Contents/MacOS/AgentDeck')
  const bundledNode = join(extractedApp, 'Contents/Resources/agent-monitor/runtime/bin/node')
  const bundledPiAdapter = join(extractedApp, 'Contents/Resources/agent-monitor/src/adapters/pi.js')
  await mkdir(join(extractedApp, 'Contents/MacOS'), { recursive: true })
  await mkdir(join(extractedApp, 'Contents/Resources/agent-monitor/runtime/bin'), { recursive: true })
  await mkdir(join(extractedApp, 'Contents/Resources/agent-monitor/src/adapters'), { recursive: true })
  await writeFile(appExec, '#!/bin/sh\nexit 0\n', 'utf8')
  await writeFile(bundledNode, '#!/bin/sh\nexit 0\n', 'utf8')
  await writeFile(bundledPiAdapter, 'export default function piExt() {}\n', 'utf8')

  return {
    verifyPackage: async () => ({
      ok: true,
      workDir,
      candidate: {
        commit: 'abc1234',
        actualVersion: '1.2.3',
        actualBuild: '123',
        actualBundleId: 'org.agentdeck.t3control',
        zipSha256: 'e'.repeat(64),
        source: 'local-test-fixture',
        zipFilename: 'AgentDeck-1.2.3.zip',
        bundledNodeVersion: 'v22.22.2',
      },
      steps: [{ id: 'source_and_sha256', status: 'passed' }],
    }),
    launchIsolatedInstance: async ({ appPath, profileDir }) => ({
      ok: true,
      appPid: null,
      osExecutablePath: appExec,
      monitorOsExecutablePath: bundledNode,
      identity: {
        runID: 'run-pi-test-001',
        pid: 51234,
        bundlePath: appPath,
        executablePath: appExec,
        profileDirectory: profileDir,
        socketPath: join(profileDir, 'monitor.sock'),
        monitorChildPID: null,
        monitorChildExecutablePath: bundledNode,
      },
      stop: async () => {},
    }),
    probeTool: async harness => ({
      harness,
      available: true,
      authenticated: true,
      version: 'pi 1.12.0',
      reason: null,
    }),
  }
}

function buildValidExecutionForTask({ task, projectDir, now }) {
  const sessionId = `pi:42001:${task.id}`
  const turnId = `turn-${task.id}`
  const artifactPath = join(projectDir, `${task.id}-result.json`)

  const baseFrames = [
    {
      adapter_id: `pi-ext:42001:${task.id}`,
      source_kind: 'extension',
      harness: 'pi',
      type: 'instance.started',
      instance_id: sessionId,
      occurred_at_ms: now + 10,
      payload: { metadata: { cwd: projectDir } },
    },
    {
      adapter_id: `pi-ext:42001:${task.id}`,
      source_kind: 'extension',
      harness: 'pi',
      type: 'turn.started',
      instance_id: sessionId,
      occurred_at_ms: now + 20,
      payload: { turn_id: turnId, metadata: { cwd: projectDir } },
    },
  ]

  let finalFrameType = 'turn.ended'
  let monitorState = 'completed'
  let uiStatus = 'pending_review'
  let outcome = 'completed'
  let lifecycle = {
    requiredPhases: ['create', 'work', 'finish'],
    create: { observed: true, eventType: 'instance.started' },
    work: { observed: true, monitorState: 'working', uiStatus: 'working' },
    finish: { observed: true, monitorState: 'completed', uiStatus: 'pending_review', completionReminders: 1 },
  }
  let autoRetry = null
  let interactive = null

  if (task.taskKind === PI_TASK_KINDS.LIFECYCLE_CANCEL) {
    finalFrameType = 'turn.interrupted'
    monitorState = 'cancelled'
    uiStatus = 'idle'
    outcome = 'cancelled'
    lifecycle = {
      requiredPhases: ['create', 'work', 'cancel'],
      create: { observed: true, eventType: 'instance.started' },
      work: { observed: true, monitorState: 'working', uiStatus: 'working' },
      cancel: { observed: true, eventType: 'turn.interrupted', monitorState: 'cancelled', uiStatus: 'idle', completionReminders: 0 },
    }
  } else if (task.taskKind === PI_TASK_KINDS.LIFECYCLE_RESTART_RECOVERY) {
    lifecycle = {
      requiredPhases: ['create', 'work', 'restart_recovery', 'finish'],
      create: { observed: true, eventType: 'instance.started' },
      work: { observed: true, monitorState: 'working', uiStatus: 'working' },
      restart_recovery: {
        observed: true,
        exitedCleanly: true,
        restarted: true,
        guessedFinishedOnReload: false,
        recoveredSessionTracked: true,
      },
      finish: { observed: true, monitorState: 'completed', uiStatus: 'pending_review', completionReminders: 1 },
    }
  } else if (task.taskKind === PI_TASK_KINDS.LIFECYCLE_SAFE_ERROR) {
    finalFrameType = 'error.occurred'
    monitorState = 'error'
    uiStatus = 'error'
    outcome = 'error'
    lifecycle = {
      requiredPhases: ['create', 'work', 'safe_error'],
      create: { observed: true, eventType: 'instance.started' },
      work: { observed: true, monitorState: 'working', uiStatus: 'working' },
      safe_error: { observed: true, safelyTriggerable: true, monitorState: 'error', uiStatus: 'error', completionReminders: 0, errorAlerts: 1 },
    }
  } else if (task.taskKind === PI_TASK_KINDS.AUTO_RETRY_SETTLE) {
    autoRetry = {
      turnId,
      turnGeneration: 1,
      expectedOutcome: 'completed',
      steps: [
        {
          kind: 'intermediate_agent_end',
          attempt: 1,
          turnId,
          turnGeneration: 1,
          monitorState: 'working',
          completionReminderDelta: 0,
          errorAlertDelta: 0,
        },
        {
          kind: 'auto_retry_start',
          attempt: 1,
          turnId,
          turnGeneration: 1,
          monitorState: 'working',
          completionReminderDelta: 0,
          errorAlertDelta: 0,
        },
        {
          kind: 'intermediate_agent_end',
          attempt: 2,
          turnId,
          turnGeneration: 1,
          monitorState: 'working',
          completionReminderDelta: 0,
          errorAlertDelta: 0,
        },
        {
          kind: 'agent_settled',
          aborted: false,
          turnId,
          turnGeneration: 1,
          monitorState: 'completed',
          completionReminderDelta: 1,
          errorAlertDelta: 0,
        },
        {
          kind: 'duplicate_trailing_signal',
          turnId,
          turnGeneration: 1,
          monitorState: 'completed',
          completionReminderDelta: 0,
          errorAlertDelta: 0,
        },
      ],
    }
  } else if (task.taskKind === PI_TASK_KINDS.INTERACTIVE_CHECKS) {
    interactive = {
      requiredChecks: ['question', 'approval', 'subagent'],
      question: {
        observed: true,
        promptKind: 'select',
        waitingReason: 'user_question',
        monitorWaitingState: 'waiting_input',
        resolved: true,
        resolution: 'unknown',
        resumedWorking: true,
      },
      approval: {
        observed: true,
        promptKind: 'confirm',
        waitingReason: 'permission_approval',
        monitorWaitingState: 'waiting_input',
        executedBeforeApproval: false,
        resolved: true,
        resolution: 'unknown',
        resumedWorking: true,
      },
      subagent: {
        observed: true,
        waitStarted: true,
        waitEnded: true,
        aggregatedIntoParent: true,
        standaloneCardCreated: false,
        parentSessionId: sessionId,
      },
    }
  }

  baseFrames.push({
    adapter_id: `pi-ext:42001:${task.id}`,
    source_kind: 'extension',
    harness: 'pi',
    type: finalFrameType,
    instance_id: sessionId,
    occurred_at_ms: now + 50,
    payload: { turn_id: turnId },
  })

  return {
    invocations: 1,
    costUsd: 0.01,
    toolVersion: 'pi 1.12.0',
    extensionLoaded: true,
    processDetected: true,
    uiCardPresent: true,
    sessionId,
    turnId,
    frames: baseFrames,
    monitorSession: {
      harness: 'pi',
      sourceKind: 'extension',
      sessionId,
      turnId,
      state: monitorState,
      projectPath: projectDir,
      observedAt: now + 60,
    },
    uiState: {
      sessionId,
      turnId,
      visible: true,
      status: uiStatus,
      badge: uiStatus,
      observedAt: now + 70,
    },
    taskResult: {
      sessionId,
      turnId,
      verified: true,
      outcome,
      projectPath: projectDir,
      artifacts: [artifactPath],
    },
    lifecycle,
    autoRetry,
    interactive,
  }
}

test('createPiAcceptanceDriver plugs into runRealAcceptance and verifies full lifecycle, auto-retry, interactive checks, 4-way correlation, and scoped cleanup with zero live API calls', async () => {
  const rootDir = await mkdtemp(join(tmpdir(), 'agentdeck-pi-e2e-'))
  const candidateWorkDir = await mkdtemp(join(tmpdir(), 'agentdeck-pi-cand-'))
  try {
    const fakeHome = join(rootDir, 'home')
    const personalExt = join(fakeHome, '.pi/agent/extensions/agent-monitor.js')
    const personalPrefs = join(fakeHome, 'Library/Application Support/AgentDeck/preferences.json')
    await mkdir(join(fakeHome, '.pi/agent/extensions'), { recursive: true })
    await mkdir(join(fakeHome, 'Library/Application Support/AgentDeck'), { recursive: true })
    await writeFile(personalExt, '// keep personal extension untouched\n', 'utf8')
    await writeFile(personalPrefs, '{"theme":"daily"}\n', 'utf8')

    const fixture = await createFakeCandidateFixture(candidateWorkDir)
    const tasks = createPiAcceptanceTasks({ invokesRealModel: true })

    let capturedShimPath = null
    let capturedProjectDir = null
    const piDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async ({ task, projectDir, extensionShimPath, isolatedEnv }) => {
        capturedShimPath = extensionShimPath
        capturedProjectDir = projectDir
        assert.equal(isolatedEnv.AGENT_MONITOR_DISABLED, undefined)
        assert.ok(isolatedEnv.AGENT_MONITOR_SOCKET.endsWith('monitor.sock'))
        const now = Date.now()
        const result = buildValidExecutionForTask({ task, projectDir, now })
        await writeFile(result.taskResult.artifacts[0], JSON.stringify({ ok: true, taskId: task.id }), 'utf8')
        return result
      },
    })

    assert.equal(piDriver.metadata.harness, 'pi')
    assert.equal(piDriver.metadata.entryKind, 'extension')

    const reportPath = join(rootDir, 'report.json')
    const htmlPath = join(rootDir, 'report.html')

    const runRes = await runRealAcceptance(
      {
        zipPath: '/tmp/fake-candidate.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        cwd: rootDir,
        harnesses: ['pi'],
        tasks,
        budget: {
          allowedTasks: tasks.map(t => t.id),
          allowedHarnesses: ['pi'],
          maxInvocations: 10,
          maxCostUsd: 1.0,
          maxDurationMs: 30000,
          perTaskTimeoutMs: 10000,
        },
        drivers: { pi: piDriver },
        personalPathsToGuard: [personalExt, personalPrefs],
        reportOut: reportPath,
        htmlOut: htmlPath,
      },
      fixture,
    )

    assert.equal(runRes.exitCode, ACCEPTANCE_EXIT_CODES.PASSED)
    assert.equal(runRes.report.overallStatus, OUTCOME_STATES.PASSED)
    assert.equal(runRes.report.summary.total, 6)
    assert.equal(runRes.report.summary.passed, 6)
    assert.equal(runRes.report.toolVersions.pi, 'pi 1.12.0')
    assert.equal(runRes.report.cleanup.ok, true)
    assert.equal(runRes.report.cleanup.dailyDataUntouched, true)

    for (const item of runRes.report.items) {
      assert.equal(item.status, OUTCOME_STATES.PASSED)
      assert.equal(item.entryKind, 'extension')
      assert.equal(item.correlation.matched, true)
      assert.equal(item.evidence.piAcceptance.entryKind, 'extension')
      assert.equal(item.evidence.piAcceptance.toolVersion, 'pi 1.12.0')
      assert.equal(item.evidence.piAcceptance.outcomeCategory, PI_OUTCOME_CATEGORIES.PASSED)
      assert.equal(item.evidence.piAcceptance.provenance.extensionVerified, true)
    }

    // Scoped cleanup removed temp extension shim, temp project, and extracted candidate, while leaving personal files intact
    assert.equal(await pathExists(capturedShimPath), false)
    assert.equal(await pathExists(capturedProjectDir), false)
    assert.equal(await pathExists(candidateWorkDir), false)
    assert.equal(await pathExists(personalExt), true)
    assert.equal(await pathExists(personalPrefs), true)
    assert.equal(await readFile(personalExt, 'utf8'), '// keep personal extension untouched\n')
  } finally {
    await rm(rootDir, { recursive: true, force: true })
    await rm(candidateWorkDir, { recursive: true, force: true })
  }
})

test('createPiAcceptanceDriver rejects process-only and session-card-only runs without extension evidence as missing_evidence (never passes)', async () => {
  const rootDir = await mkdtemp(join(tmpdir(), 'agentdeck-pi-neg-'))
  const candidateWorkDir = await mkdtemp(join(tmpdir(), 'agentdeck-pi-neg-cand-'))
  try {
    const fakeHome = join(rootDir, 'home')
    await mkdir(fakeHome, { recursive: true })
    const fixture = await createFakeCandidateFixture(candidateWorkDir)
    const tasks = createPiAcceptanceTasks({ include: [PI_TASK_KINDS.LIFECYCLE_COMPLETE] })

    const piDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async ({ task, projectDir }) => {
        const now = Date.now()
        const artifact = join(projectDir, 'output.txt')
        await writeFile(artifact, 'done', 'utf8')
        return {
          invocations: 1,
          costUsd: 0.01,
          toolVersion: 'pi 1.12.0',
          extensionLoaded: false,
          processDetected: true,
          uiCardPresent: true,
          sessionId: 'pi:42999:no-ext',
          turnId: 'turn-no-ext',
          frames: [
            {
              adapter_id: 'pi-poller:42999',
              source_kind: 'poller',
              harness: 'pi',
              type: 'state.snapshot',
              instance_id: 'pi:42999:no-ext',
              occurred_at_ms: now + 10,
              payload: { metadata: { cwd: projectDir } },
            },
          ],
          monitorSession: {
            harness: 'pi',
            sourceKind: 'poller',
            sessionId: 'pi:42999:no-ext',
            turnId: 'turn-no-ext',
            state: 'completed',
            projectPath: projectDir,
            observedAt: now + 20,
          },
          uiState: {
            sessionId: 'pi:42999:no-ext',
            turnId: 'turn-no-ext',
            visible: true,
            cardAppearedOnly: true,
            status: 'pending_review',
            observedAt: now + 30,
          },
          taskResult: {
            sessionId: 'pi:42999:no-ext',
            turnId: 'turn-no-ext',
            verified: true,
            outcome: 'completed',
            projectPath: projectDir,
            artifacts: [artifact],
          },
        }
      },
    })

    const runRes = await runRealAcceptance(
      {
        zipPath: '/tmp/fake-candidate.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        harnesses: ['pi'],
        tasks,
        budget: { allowedTasks: tasks.map(t => t.id), allowedHarnesses: ['pi'], maxInvocations: 2 },
        drivers: { pi: piDriver },
        personalPathsToGuard: [],
      },
      fixture,
    )

    assert.equal(runRes.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.equal(runRes.report.overallStatus, OUTCOME_STATES.FUNCTIONAL_FAILURE)
    const item = runRes.report.items[0]
    assert.equal(item.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
    assert.equal(item.correlation.matched, false)
    assert.ok(item.correlation.mismatches.some(m => m.code === 'missing_tool_signal'))
    assert.equal(item.evidence.piAcceptance.outcomeCategory, PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE)
    assert.equal(item.evidence.piAcceptance.code, 'missing_extension_evidence')
  } finally {
    await rm(rootDir, { recursive: true, force: true })
    await rm(candidateWorkDir, { recursive: true, force: true })
  }
})

test('createPiAcceptanceDriver fails when intermediate agent_end triggers premature reminder or 4-way correlation mismatches, and separates environment_blocked', async () => {
  const rootDir = await mkdtemp(join(tmpdir(), 'agentdeck-pi-modes-'))
  const cand1 = await mkdtemp(join(tmpdir(), 'agentdeck-pi-c1-'))
  const cand2 = await mkdtemp(join(tmpdir(), 'agentdeck-pi-c2-'))
  const cand3 = await mkdtemp(join(tmpdir(), 'agentdeck-pi-c3-'))
  try {
    const fakeHome = join(rootDir, 'home')
    await mkdir(fakeHome, { recursive: true })

    // 1. Premature reminder on intermediate agent_end -> functional_failure
    const retryTasks = createPiAcceptanceTasks({ include: [PI_TASK_KINDS.AUTO_RETRY_SETTLE] })
    const prematureDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async ({ task, projectDir }) => {
        const res = buildValidExecutionForTask({ task, projectDir, now: Date.now() })
        await writeFile(res.taskResult.artifacts[0], 'ok', 'utf8')
        res.autoRetry.steps[0].completionReminderDelta = 1
        return res
      },
    })
    const prematureRun = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        harnesses: ['pi'],
        tasks: retryTasks,
        budget: { allowedTasks: retryTasks.map(t => t.id), allowedHarnesses: ['pi'] },
        drivers: { pi: prematureDriver },
        personalPathsToGuard: [],
      },
      await createFakeCandidateFixture(cand1),
    )
    assert.equal(prematureRun.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.equal(prematureRun.report.items[0].status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
    assert.equal(prematureRun.report.items[0].evidence.piAcceptance.outcomeCategory, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(prematureRun.report.items[0].evidence.piAcceptance.code, 'premature_intermediate_reminder')

    // 2. 4-way correlation mismatch (UI references different turnId) -> functional_failure
    const completeTasks = createPiAcceptanceTasks({ include: [PI_TASK_KINDS.LIFECYCLE_COMPLETE] })
    const mismatchDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async ({ task, projectDir }) => {
        const res = buildValidExecutionForTask({ task, projectDir, now: Date.now() })
        await writeFile(res.taskResult.artifacts[0], 'ok', 'utf8')
        res.uiState.turnId = 'turn-wrong-stale-turn'
        return res
      },
    })
    const mismatchRun = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        harnesses: ['pi'],
        tasks: completeTasks,
        budget: { allowedTasks: completeTasks.map(t => t.id), allowedHarnesses: ['pi'] },
        drivers: { pi: mismatchDriver },
        personalPathsToGuard: [],
      },
      await createFakeCandidateFixture(cand2),
    )
    assert.equal(mismatchRun.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.equal(mismatchRun.report.items[0].correlation.matched, false)
    assert.ok(mismatchRun.report.items[0].correlation.mismatches.some(m => m.code === 'turn_id_mismatch'))
    assert.equal(mismatchRun.report.items[0].evidence.piAcceptance.outcomeCategory, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(mismatchRun.report.items[0].evidence.piAcceptance.code, 'turn_id_mismatch')

    // 3. Environment blocked (safe error not safely triggerable) -> exit code 4, environment_blocked
    const errTasks = createPiAcceptanceTasks({ include: [PI_TASK_KINDS.LIFECYCLE_SAFE_ERROR] })
    const blockedDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async () => ({
        invocations: 0,
        costUsd: 0,
        toolVersion: 'pi 1.12.0',
        environmentBlocked: true,
        reason: 'Pi provider credentials expired in local keychain',
      }),
    })
    const blockedRun = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        harnesses: ['pi'],
        tasks: errTasks,
        budget: { allowedTasks: errTasks.map(t => t.id), allowedHarnesses: ['pi'] },
        drivers: { pi: blockedDriver },
        personalPathsToGuard: [],
      },
      await createFakeCandidateFixture(cand3),
    )
    assert.equal(blockedRun.exitCode, ACCEPTANCE_EXIT_CODES.ENVIRONMENT_BLOCKED)
    assert.equal(blockedRun.report.overallStatus, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(blockedRun.report.items[0].status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(blockedRun.report.items[0].evidence.piAcceptance.outcomeCategory, PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED)
  } finally {
    await rm(rootDir, { recursive: true, force: true })
    await rm(cand1, { recursive: true, force: true })
    await rm(cand2, { recursive: true, force: true })
    await rm(cand3, { recursive: true, force: true })
  }
})

test('createPiAcceptanceDriver redacts secrets, prompts, transcripts, and personal home paths, and reaps child processes on abort', async () => {
  const rootDir = await mkdtemp(join(tmpdir(), 'agentdeck-pi-redact-'))
  const cand1 = await mkdtemp(join(tmpdir(), 'agentdeck-pi-r1-'))
  const cand2 = await mkdtemp(join(tmpdir(), 'agentdeck-pi-r2-'))
  try {
    const fakeHome = join(rootDir, 'Users/alice-secret')
    const personalExt = join(fakeHome, '.pi/agent/extensions/agent-monitor.js')
    await mkdir(join(fakeHome, '.pi/agent/extensions'), { recursive: true })
    await writeFile(personalExt, '// alice personal pi ext\n', 'utf8')

    // 1. Redaction test
    const tasks = createPiAcceptanceTasks({ include: [PI_TASK_KINDS.LIFECYCLE_COMPLETE] })
    const secretToken = 'sk-ant-api03-SUPERSECRETKEY1234567890'
    const rawPromptSecret = 'PRIVATE USER PROMPT DO NOT LEAK 987654'
    const transcriptSecret = 'PRIVATE ASSISTANT TRANSCRIPT 112233'

    const leakyDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async ({ task, projectDir }) => {
        const res = buildValidExecutionForTask({ task, projectDir, now: Date.now() })
        await writeFile(res.taskResult.artifacts[0], 'ok', 'utf8')
        res.prompt = rawPromptSecret
        res.transcript = transcriptSecret
        res.apiKey = secretToken
        res.monitorSession.note = `Authorization: Bearer ${secretToken} path=${fakeHome}/.pi/auth.json`
        res.taskResult.messages = [{ role: 'user', text: rawPromptSecret }, { role: 'assistant', text: transcriptSecret }]
        return res
      },
    })

    const runRes = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        harnesses: ['pi'],
        tasks,
        budget: { allowedTasks: tasks.map(t => t.id), allowedHarnesses: ['pi'] },
        drivers: { pi: leakyDriver },
        personalPathsToGuard: [personalExt],
      },
      await createFakeCandidateFixture(cand1),
    )

    assert.equal(runRes.exitCode, ACCEPTANCE_EXIT_CODES.PASSED)
    const serializedJson = JSON.stringify(runRes.report)
    assert.equal(serializedJson.includes(secretToken), false)
    assert.equal(serializedJson.includes(rawPromptSecret), false)
    assert.equal(serializedJson.includes(transcriptSecret), false)
    assert.equal(serializedJson.includes('alice-secret'), false)
    assert.equal(runRes.html.includes(secretToken), false)
    assert.equal(runRes.html.includes(rawPromptSecret), false)
    assert.equal(runRes.html.includes('alice-secret'), false)

    // 2. Abort & scoped child-process cleanup test
    const abortController = new AbortController()
    let spawnedPid = null
    let runExtensionDir = null
    setTimeout(() => abortController.abort(new Error('SIGINT received')), 120)

    const abortDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async ({ registerChildPid, extensionShimPath, signal }) => {
        runExtensionDir = extensionShimPath
        const child = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' })
        spawnedPid = child.pid
        registerChildPid(child.pid)
        await new Promise((_, reject) => {
          signal.addEventListener('abort', () => reject(signal.reason ?? new Error('aborted')), { once: true })
        })
      },
    })

    const abortRes = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        signal: abortController.signal,
        harnesses: ['pi'],
        tasks,
        budget: { allowedTasks: tasks.map(t => t.id), allowedHarnesses: ['pi'], perTaskTimeoutMs: 5000 },
        drivers: { pi: abortDriver },
        personalPathsToGuard: [personalExt],
      },
      await createFakeCandidateFixture(cand2),
    )

    assert.equal(abortRes.exitCode, ACCEPTANCE_EXIT_CODES.NOT_RUN)
    assert.equal(abortRes.report.budget.stoppedReason.code, 'manual_abort')
    assert.equal(abortRes.report.cleanup.ok, true)
    assert.equal(abortRes.report.cleanup.dailyDataUntouched, true)
    assert.ok(spawnedPid > 0)
    let alive = true
    try {
      process.kill(spawnedPid, 0)
    } catch {
      alive = false
    }
    assert.equal(alive, false, 'Spawned child process MUST be reaped on abort')
    assert.equal(await pathExists(runExtensionDir), false, 'Run-scoped Pi extension shim MUST be cleaned up')
    assert.equal(await pathExists(personalExt), true, 'Personal ~/.pi extension MUST remain untouched')
  } finally {
    await rm(rootDir, { recursive: true, force: true })
    await rm(cand1, { recursive: true, force: true })
    await rm(cand2, { recursive: true, force: true })
  }
})

test('createPiAcceptanceDriver classifies missing correlation pillar, safe_error non-triggerable, interactive failures/blocks, authorization gate, and budget caps', async () => {
  const rootDir = await mkdtemp(join(tmpdir(), 'agentdeck-pi-edge-'))
  const cands = await Promise.all(
    Array.from({ length: 6 }, (_, i) => mkdtemp(join(tmpdir(), `agentdeck-pi-e${i}-`))),
  )
  try {
    const fakeHome = join(rootDir, 'home')
    await mkdir(fakeHome, { recursive: true })

    // 1. Missing monitorSession pillar (with valid extension provenance) -> missing_evidence
    const completeTasks = createPiAcceptanceTasks({ include: [PI_TASK_KINDS.LIFECYCLE_COMPLETE] })
    const missingMonitorDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async ({ task, projectDir }) => {
        const res = buildValidExecutionForTask({ task, projectDir, now: Date.now() })
        await writeFile(res.taskResult.artifacts[0], 'ok', 'utf8')
        res.monitorSession = null
        return res
      },
    })
    const missingMonitorRun = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        harnesses: ['pi'],
        tasks: completeTasks,
        budget: { allowedTasks: completeTasks.map(t => t.id), allowedHarnesses: ['pi'] },
        drivers: { pi: missingMonitorDriver },
        personalPathsToGuard: [],
      },
      await createFakeCandidateFixture(cands[0]),
    )
    assert.equal(missingMonitorRun.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.equal(missingMonitorRun.report.items[0].evidence.piAcceptance.outcomeCategory, PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE)
    assert.equal(missingMonitorRun.report.items[0].evidence.piAcceptance.code, 'missing_monitor_session')

    // 2. Safe error not triggerable (without frames) -> environment_blocked
    const safeErrTasks = createPiAcceptanceTasks({ include: [PI_TASK_KINDS.LIFECYCLE_SAFE_ERROR] })
    const safeErrBlockedDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async () => ({
        invocations: 0,
        costUsd: 0,
        toolVersion: 'pi 1.12.0',
        frames: [],
        lifecycle: {
          requiredPhases: ['safe_error'],
          safe_error: {
            observed: false,
            safelyTriggerable: false,
            reason: 'Safe deterministic error trigger unavailable for current Pi provider',
          },
        },
      }),
    })
    const safeErrBlockedRun = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        harnesses: ['pi'],
        tasks: safeErrTasks,
        budget: { allowedTasks: safeErrTasks.map(t => t.id), allowedHarnesses: ['pi'] },
        drivers: { pi: safeErrBlockedDriver },
        personalPathsToGuard: [],
      },
      await createFakeCandidateFixture(cands[1]),
    )
    assert.equal(safeErrBlockedRun.exitCode, ACCEPTANCE_EXIT_CODES.ENVIRONMENT_BLOCKED)
    assert.equal(safeErrBlockedRun.report.items[0].status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(safeErrBlockedRun.report.items[0].evidence.piAcceptance.outcomeCategory, PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED)
    assert.equal(safeErrBlockedRun.report.items[0].evidence.piAcceptance.code, 'safe_error_not_triggerable')

    // 3. Interactive checks: standalone subagent card -> functional_failure
    const interactiveTasks = createPiAcceptanceTasks({ include: [PI_TASK_KINDS.INTERACTIVE_CHECKS] })
    const standaloneSubagentDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async ({ task, projectDir }) => {
        const res = buildValidExecutionForTask({ task, projectDir, now: Date.now() })
        await writeFile(res.taskResult.artifacts[0], 'ok', 'utf8')
        res.interactive.subagent.standaloneCardCreated = true
        res.interactive.subagent.aggregatedIntoParent = false
        return res
      },
    })
    const standaloneSubagentRun = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        harnesses: ['pi'],
        tasks: interactiveTasks,
        budget: { allowedTasks: interactiveTasks.map(t => t.id), allowedHarnesses: ['pi'] },
        drivers: { pi: standaloneSubagentDriver },
        personalPathsToGuard: [],
      },
      await createFakeCandidateFixture(cands[2]),
    )
    assert.equal(standaloneSubagentRun.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.equal(standaloneSubagentRun.report.items[0].evidence.piAcceptance.outcomeCategory, PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)
    assert.equal(standaloneSubagentRun.report.items[0].evidence.piAcceptance.code, 'subagent_standalone_card_forbidden')

    // 4. Interactive checks: headless question blocked -> environment_blocked
    const headlessQuestionDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async ({ task, projectDir }) => {
        const res = buildValidExecutionForTask({ task, projectDir, now: Date.now() })
        await writeFile(res.taskResult.artifacts[0], 'ok', 'utf8')
        res.interactive.question = {
          observed: false,
          environmentBlocked: true,
          reason: 'Pi session running with hasUI=false',
        }
        return res
      },
    })
    const headlessQuestionRun = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        harnesses: ['pi'],
        tasks: interactiveTasks,
        budget: { allowedTasks: interactiveTasks.map(t => t.id), allowedHarnesses: ['pi'] },
        drivers: { pi: headlessQuestionDriver },
        personalPathsToGuard: [],
      },
      await createFakeCandidateFixture(cands[3]),
    )
    assert.equal(headlessQuestionRun.exitCode, ACCEPTANCE_EXIT_CODES.ENVIRONMENT_BLOCKED)
    assert.equal(headlessQuestionRun.report.items[0].status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(headlessQuestionRun.report.items[0].evidence.piAcceptance.outcomeCategory, PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED)
    assert.equal(headlessQuestionRun.report.items[0].evidence.piAcceptance.code, 'question_environment_blocked')

    // 5. Missing explicit release acceptance authorization -> NOT_RUN and executeTask NEVER invoked
    let unauthorizedCalled = false
    const authDriver = createPiAcceptanceDriver({
      homeDir: fakeHome,
      executeTask: async () => {
        unauthorizedCalled = true
        return {}
      },
    })
    const unauthRun = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: false,
        allowRealModels: false,
        env: {},
        homeDir: fakeHome,
        harnesses: ['pi'],
        tasks: completeTasks,
        budget: { allowedTasks: completeTasks.map(t => t.id), allowedHarnesses: ['pi'] },
        drivers: { pi: authDriver },
        personalPathsToGuard: [],
      },
      await createFakeCandidateFixture(cands[4]),
    )
    assert.equal(unauthRun.exitCode, ACCEPTANCE_EXIT_CODES.NOT_RUN)
    assert.equal(unauthorizedCalled, false)
    assert.equal(unauthRun.report.items[0].status, OUTCOME_STATES.NOT_RUN)

    // 6. Default driver without executeTask -> environment_blocked (never calls live model)
    const defaultNoExecDriver = createPiAcceptanceDriver({ homeDir: fakeHome })
    const noExecRun = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        homeDir: fakeHome,
        harnesses: ['pi'],
        tasks: completeTasks,
        budget: { allowedTasks: completeTasks.map(t => t.id), allowedHarnesses: ['pi'] },
        drivers: { pi: defaultNoExecDriver },
        personalPathsToGuard: [],
      },
      await createFakeCandidateFixture(cands[5]),
    )
    assert.equal(noExecRun.exitCode, ACCEPTANCE_EXIT_CODES.ENVIRONMENT_BLOCKED)
    assert.equal(noExecRun.report.items[0].status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(noExecRun.report.items[0].evidence.piAcceptance.code, 'missing_pi_executor')
    assert.equal(noExecRun.report.budget.usage.invocations, 0)
  } finally {
    await rm(rootDir, { recursive: true, force: true })
    for (const c of cands) {
      await rm(c, { recursive: true, force: true })
    }
  }
})





