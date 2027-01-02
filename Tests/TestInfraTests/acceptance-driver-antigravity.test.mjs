import assert from 'node:assert/strict'
import { lstat, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import {
  ANTIGRAVITY_ENTRY_POINTS,
  ANTIGRAVITY_HARNESS,
  buildAntigravityAcceptanceTasks,
  buildAntigravityIsolatedEnv,
  createAntigravityAcceptanceDriver,
  evaluateAntigravityAcceptanceReport,
  probeAntigravityAvailability,
  verifyAntigravityEntryProvenance,
  verifyHostAndSessionOwnership,
  verifyStopSignalActiveTasksGuard,
} from '../../scripts/testing/acceptance-drivers/antigravity.mjs'
import {
  OUTCOME_STATES,
  runRealAcceptance,
} from '../../scripts/testing/real-acceptance-runner.mjs'

test('declares all four independent Antigravity entry points with authentic provenance metadata', () => {
  assert.equal(ANTIGRAVITY_HARNESS, 'antigravity')
  assert.deepEqual(
    ANTIGRAVITY_ENTRY_POINTS.map(e => e.entryId),
    ['hook', 'status_bar', 'standalone_client_scan', 't3_profile_dir_scan'],
  )

  const byId = Object.fromEntries(ANTIGRAVITY_ENTRY_POINTS.map(e => [e.entryId, e]))
  assert.equal(byId.hook.protocolSourceKind, 'hook')
  assert.equal(byId.hook.adapterIdPrefix, 'agy-hook')
  assert.ok(byId.hook.interactiveCapabilities.includes('question'))

  assert.equal(byId.status_bar.protocolSourceKind, 'poller')
  assert.equal(byId.status_bar.adapterIdPrefix, 'agy-statusline')
  assert.ok(byId.status_bar.interactiveCapabilities.includes('approval'))

  assert.equal(byId.standalone_client_scan.protocolSourceKind, 'poller')
  assert.equal(byId.standalone_client_scan.adapterIdPrefix, 'agy-watch-standalone')
  assert.equal(byId.standalone_client_scan.hostKind, 'standalone')
  assert.ok(byId.standalone_client_scan.interactiveCapabilities.includes('subagent'))

  assert.equal(byId.t3_profile_dir_scan.protocolSourceKind, 'poller')
  assert.equal(byId.t3_profile_dir_scan.adapterIdPrefix, 'agy-watch-t3')
  assert.equal(byId.t3_profile_dir_scan.hostKind, 't3')
  assert.ok(byId.t3_profile_dir_scan.interactiveCapabilities.includes('subagent'))
})

test('buildAntigravityAcceptanceTasks covers all 4 entries, full lifecycle, stop guard, and interactive flows', () => {
  const tasks = buildAntigravityAcceptanceTasks({ includeSafeError: true })
  assert.ok(tasks.length > 0)

  const coveredEntries = new Set(tasks.map(t => t.entryKind))
  assert.deepEqual(
    [...coveredEntries].sort(),
    ['hook', 'standalone_client_scan', 'status_bar', 't3_profile_dir_scan'],
  )

  const coveredLifecycles = new Set(tasks.flatMap(t => t.lifecycleSteps ?? []))
  for (const step of ['create', 'work', 'complete', 'cancel', 'restart_recover', 'error']) {
    assert.ok(coveredLifecycles.has(step), `Expected lifecycle step "${step}" to be covered`)
  }

  assert.ok(
    tasks.some(t => t.entryKind === 'hook' && t.interactiveFlow === 'question'),
    'Expected question interactive flow on hook entry',
  )
  assert.ok(
    tasks.some(t => t.entryKind === 'status_bar' && t.interactiveFlow === 'approval'),
    'Expected approval interactive flow on status_bar entry',
  )
  assert.ok(
    tasks.some(t => t.entryKind === 'standalone_client_scan' && t.interactiveFlow === 'subagent'),
    'Expected subagent interactive flow on standalone_client_scan entry',
  )
  assert.ok(
    tasks.some(t => t.entryKind === 't3_profile_dir_scan' && t.interactiveFlow === 'subagent'),
    'Expected subagent interactive flow on t3_profile_dir_scan entry',
  )
  assert.ok(
    tasks.some(t => t.verifiesStopSignalActiveTasksGuard === true),
    'Expected explicit stop-signal-with-active-tasks guard verification task',
  )

  const driver = createAntigravityAcceptanceDriver()
  assert.equal(typeof driver, 'function')
  assert.equal(driver.harness, 'antigravity')
  assert.deepEqual(
    driver.entries.map(e => e.entryId),
    ['hook', 'status_bar', 'standalone_client_scan', 't3_profile_dir_scan'],
  )
})

test('probeAntigravityAvailability runs read-only agy --version + auth check and never invokes models', async () => {
  const fakeHome = await mkdtemp(join(tmpdir(), 'agy-probe-home-'))
  try {
    const calls = []
    const missingExec = (cmd, args) => {
      calls.push([cmd, args])
      return { status: null, stdout: '', stderr: '', error: Object.assign(new Error('ENOENT'), { code: 'ENOENT' }) }
    }

    const missing = await probeAntigravityAvailability({
      exec: missingExec,
      env: {},
      homeDir: fakeHome,
    })
    assert.equal(missing.harness, 'antigravity')
    assert.equal(missing.available, false)
    assert.equal(missing.authenticated, false)
    assert.equal(missing.version, null)
    assert.deepEqual(calls, [['agy', ['--version']]])

    const versionExec = (cmd, args) => {
      calls.push([cmd, args])
      return { status: 0, stdout: 'agy 0.9.4-release\n', stderr: '', error: null }
    }

    const unauth = await probeAntigravityAvailability({
      exec: versionExec,
      env: {},
      homeDir: fakeHome,
    })
    assert.equal(unauth.available, true)
    assert.equal(unauth.authenticated, false)
    assert.equal(unauth.version, 'agy 0.9.4-release')
    assert.match(unauth.reason, /auth/i)

    await mkdir(join(fakeHome, '.gemini', 'antigravity-cli'), { recursive: true })
    await writeFile(join(fakeHome, '.gemini', 'antigravity-cli', 'account.json'), '{"loggedIn":true}\n', 'utf8')
    await mkdir(join(fakeHome, '.t3', 'userdata', 'providers', 'antigravity'), { recursive: true })

    const ok = await probeAntigravityAvailability({
      exec: versionExec,
      env: {},
      homeDir: fakeHome,
    })
    assert.equal(ok.available, true)
    assert.equal(ok.authenticated, true)
    assert.equal(ok.version, 'agy 0.9.4-release')
    assert.equal(ok.t3ProfileDirAvailable, true)
    assert.equal(ok.reason, null)
    assert.ok(calls.every(([cmd, args]) => cmd === 'agy' && args.length === 1 && args[0] === '--version'))
  } finally {
    await rm(fakeHome, { recursive: true, force: true })
  }
})

test('buildAntigravityIsolatedEnv strictly scopes AGENT_MONITOR_AGY_DATA_DIR, T3CODE_HOME, and AGENT_MONITOR_SOCKET inside run profile', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agy-env-scope-'))
  try {
    const fakeHome = join(workDir, 'fake-home')
    const profileDir = join(workDir, 'profile')
    const projectDir = join(workDir, 'project')
    const isolatedSocket = join(profileDir, 'monitor', 'ingest.sock')
    await mkdir(fakeHome, { recursive: true })
    await mkdir(profileDir, { recursive: true })
    await mkdir(projectDir, { recursive: true })

    const scoped = buildAntigravityIsolatedEnv({
      profileDir,
      projectDir,
      instance: { socketPath: isolatedSocket },
      homeDir: fakeHome,
      baseEnv: {
        PATH: '/usr/bin:/bin',
        HOME: fakeHome,
        AGENT_MONITOR_AGY_DATA_DIR: join(fakeHome, '.gemini', 'antigravity-cli'),
        T3CODE_HOME: join(fakeHome, '.t3'),
        AGENT_MONITOR_SOCKET: join(fakeHome, '.agent-monitor', 'ingest.sock'),
      },
    })

    assert.equal(scoped.env.AGENT_MONITOR_SOCKET, isolatedSocket)
    assert.ok(scoped.env.AGENT_MONITOR_AGY_DATA_DIR.startsWith(profileDir))
    assert.ok(scoped.env.T3CODE_HOME.startsWith(profileDir))
    assert.notEqual(scoped.env.AGENT_MONITOR_AGY_DATA_DIR, join(fakeHome, '.gemini', 'antigravity-cli'))
    assert.notEqual(scoped.env.T3CODE_HOME, join(fakeHome, '.t3'))
    assert.ok(scoped.t3ProvidersDir.startsWith(scoped.env.T3CODE_HOME))
    assert.ok(scoped.createdDirectories.includes(scoped.env.AGENT_MONITOR_AGY_DATA_DIR))
    assert.ok(scoped.createdDirectories.includes(scoped.env.T3CODE_HOME))

    // Rejects daily socket leakage
    assert.throws(
      () => buildAntigravityIsolatedEnv({
        profileDir,
        projectDir,
        instance: { socketPath: join(fakeHome, '.agent-monitor', 'ingest.sock') },
        homeDir: fakeHome,
      }),
      /daily|isolated/i,
    )
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('verifyAntigravityEntryProvenance rejects another entry masquerading for a missing entry', () => {
  const hookMaskedByStatusBar = verifyAntigravityEntryProvenance({
    entryKind: 'hook',
    evidence: {
      toolSignal: { harness: 'antigravity', entryKind: 'hook', sessionId: 'agy:s1', turnId: 't1' },
      monitorSession: {
        harness: 'antigravity',
        sourceKind: 'hook',
        protocolSourceKind: 'poller',
        adapterId: 'agy-statusline',
        sessionId: 'agy:s1',
        turnId: 't1',
      },
    },
  })
  assert.equal(hookMaskedByStatusBar.ok, false)
  assert.ok(hookMaskedByStatusBar.issues.some(i => i.code === 'entry_provenance_mismatch'))

  const t3MaskedByStandalone = verifyAntigravityEntryProvenance({
    entryKind: 't3_profile_dir_scan',
    evidence: {
      toolSignal: { harness: 'antigravity', entryKind: 't3_profile_dir_scan', sessionId: 'agy:t3-1', turnId: 't1' },
      monitorSession: {
        harness: 'antigravity',
        sourceKind: 't3_profile_dir_scan',
        protocolSourceKind: 'poller',
        adapterId: 'agy-watch-standalone',
        sessionId: 'agy:t3-1',
        turnId: 't1',
      },
    },
  })
  assert.equal(t3MaskedByStandalone.ok, false)
  assert.ok(t3MaskedByStandalone.issues.some(i => i.code === 'entry_provenance_mismatch'))

  const validHookQuestion = verifyAntigravityEntryProvenance({
    entryKind: 'hook',
    interactiveFlow: 'question',
    evidence: {
      toolSignal: { harness: 'antigravity', entryKind: 'hook', sessionId: 'agy:s1', turnId: 't1' },
      monitorSession: {
        harness: 'antigravity',
        sourceKind: 'hook',
        protocolSourceKind: 'hook',
        adapterId: 'agy-hook-abc123',
        sessionId: 'agy:s1',
        turnId: 't1',
        interactiveObservations: {
          questionPromptObserved: true,
          questionClearedObserved: true,
        },
      },
    },
  })
  assert.equal(validHookQuestion.ok, true)
})

test('verifyHostAndSessionOwnership enforces standalone vs T3 host isolation, profile paths, same-process check, and subagent aggregation', () => {
  const scopedPaths = {
    agyDataDir: '/tmp/run-1/profile/agy-data',
    t3HomeDir: '/tmp/run-1/profile/t3-home',
    t3ProvidersDir: '/tmp/run-1/profile/t3-home/userdata/providers/antigravity',
  }

  const standaloneOk = verifyHostAndSessionOwnership({
    entryKind: 'standalone_client_scan',
    scopedPaths,
    peerHostSessionIds: new Set(['agy:t3-session-1']),
    evidence: {
      monitorSession: {
        sessionId: 'agy:standalone-session-1',
        hostKind: 'standalone',
        dataRoot: '/tmp/run-1/profile/agy-data/antigravity-cli',
        subagentAggregatedIntoOwner: true,
        subagentRenderedIndependently: false,
      },
      uiState: {
        sessionId: 'agy:standalone-session-1',
        hostKind: 'standalone',
      },
    },
  })
  assert.equal(standaloneOk.ok, true)

  const standaloneLeakedT3Dir = verifyHostAndSessionOwnership({
    entryKind: 'standalone_client_scan',
    scopedPaths,
    evidence: {
      monitorSession: {
        sessionId: 'agy:standalone-session-2',
        hostKind: 'standalone',
        dataRoot: '/tmp/run-1/profile/t3-home/userdata/providers/antigravity/prof-1/antigravity-acp',
      },
      uiState: { sessionId: 'agy:standalone-session-2', hostKind: 'standalone' },
    },
  })
  assert.equal(standaloneLeakedT3Dir.ok, false)
  assert.ok(standaloneLeakedT3Dir.issues.some(i => i.code === 'cross_host_data_root_leak'))

  const t3MissingSameProcess = verifyHostAndSessionOwnership({
    entryKind: 't3_profile_dir_scan',
    scopedPaths,
    peerHostSessionIds: new Set(['agy:standalone-session-1']),
    evidence: {
      monitorSession: {
        sessionId: 'agy:t3-session-1',
        hostKind: 't3',
        dataRoot: '/tmp/run-1/profile/t3-home/userdata/providers/antigravity/prof-1/antigravity-acp',
        sameProcessVerified: false,
      },
      uiState: { sessionId: 'agy:t3-session-1', hostKind: 't3' },
    },
  })
  assert.equal(t3MissingSameProcess.ok, false)
  assert.ok(t3MissingSameProcess.issues.some(i => i.code === 't3_same_process_unverified'))

  const t3SessionHijack = verifyHostAndSessionOwnership({
    entryKind: 't3_profile_dir_scan',
    scopedPaths,
    peerHostSessionIds: new Set(['agy:shared-collision']),
    evidence: {
      monitorSession: {
        sessionId: 'agy:shared-collision',
        hostKind: 't3',
        dataRoot: '/tmp/run-1/profile/t3-home/userdata/providers/antigravity/prof-1/antigravity-acp',
        sameProcessVerified: true,
      },
      uiState: { sessionId: 'agy:shared-collision', hostKind: 't3' },
    },
  })
  assert.equal(t3SessionHijack.ok, false)
  assert.ok(t3SessionHijack.issues.some(i => i.code === 'cross_host_session_collision'))

  const standaloneMissingDataRoot = verifyHostAndSessionOwnership({
    entryKind: 'standalone_client_scan',
    scopedPaths,
    evidence: {
      monitorSession: {
        sessionId: 'agy:standalone-no-root',
        hostKind: 'standalone',
      },
      uiState: { sessionId: 'agy:standalone-no-root', hostKind: 'standalone' },
    },
  })
  assert.equal(standaloneMissingDataRoot.ok, false)
  assert.ok(standaloneMissingDataRoot.issues.some(i => i.code === 'missing_host_ownership_evidence'))

  const t3MissingDataRoot = verifyHostAndSessionOwnership({
    entryKind: 't3_profile_dir_scan',
    scopedPaths,
    evidence: {
      monitorSession: {
        sessionId: 'agy:t3-no-root',
        hostKind: 't3',
        sameProcessVerified: true,
      },
      uiState: { sessionId: 'agy:t3-no-root', hostKind: 't3' },
    },
  })
  assert.equal(t3MissingDataRoot.ok, false)
  assert.ok(t3MissingDataRoot.issues.some(i => i.code === 'missing_host_ownership_evidence'))

  const missingUiHostKind = verifyHostAndSessionOwnership({
    entryKind: 'hook',
    evidence: {
      monitorSession: {
        sessionId: 'agy:hook-no-ui-host',
        hostKind: 'standalone',
      },
      uiState: { sessionId: 'agy:hook-no-ui-host' },
    },
  })
  assert.equal(missingUiHostKind.ok, false)
  assert.ok(missingUiHostKind.issues.some(i => i.code === 'missing_host_ownership_evidence'))

  const independentSubagent = verifyHostAndSessionOwnership({
    entryKind: 't3_profile_dir_scan',
    scopedPaths,
    evidence: {
      monitorSession: {
        sessionId: 'agy:t3-subagent-leak',
        hostKind: 't3',
        dataRoot: '/tmp/run-1/profile/t3-home/userdata/providers/antigravity/prof-1/antigravity-acp',
        sameProcessVerified: true,
        subagentRenderedIndependently: true,
      },
      uiState: { sessionId: 'agy:t3-subagent-leak', hostKind: 't3' },
    },
  })
  assert.equal(independentSubagent.ok, false)
  assert.ok(independentSubagent.issues.some(i => i.code === 'subagent_leaked_as_independent_session'))
})

test('verifyStopSignalActiveTasksGuard rejects premature reminder while tasks are active, wrong turn, or duplicate reminders, and passes single correct reminder', () => {
  const validGuard = verifyStopSignalActiveTasksGuard(
    [
      {
        step: 'stop-while-active',
        stopSignalReceived: true,
        fullyIdle: false,
        activeTasksCount: 1,
        observedState: 'working',
        completionReminderEmitted: false,
      },
      {
        step: 'all-tasks-finished',
        stopSignalReceived: true,
        fullyIdle: true,
        activeTasksCount: 0,
        observedState: 'finished',
        completionReminderEmitted: true,
        reminderSessionId: 'agy:s1',
        reminderTurnId: 'turn-1',
      },
      {
        step: 'duplicate-rescan',
        stopSignalReceived: false,
        fullyIdle: true,
        activeTasksCount: 0,
        observedState: 'finished',
        completionReminderEmitted: false,
      },
    ],
    { expectedSessionId: 'agy:s1', expectedTurnId: 'turn-1' },
  )
  assert.equal(validGuard.ok, true)
  assert.equal(validGuard.totalCompletionReminders, 1)

  const prematureReminder = verifyStopSignalActiveTasksGuard(
    [
      {
        step: 'stop-while-active',
        stopSignalReceived: true,
        fullyIdle: false,
        activeTasksCount: 1,
        observedState: 'finished',
        completionReminderEmitted: true,
        reminderSessionId: 'agy:s1',
        reminderTurnId: 'turn-1',
      },
    ],
    { expectedSessionId: 'agy:s1', expectedTurnId: 'turn-1' },
  )
  assert.equal(prematureReminder.ok, false)
  assert.ok(prematureReminder.issues.some(i => i.code === 'premature_completion_while_active_tasks'))

  const duplicateReminder = verifyStopSignalActiveTasksGuard(
    [
      {
        step: 'stop-while-active',
        stopSignalReceived: true,
        fullyIdle: false,
        activeTasksCount: 1,
        observedState: 'working',
        completionReminderEmitted: false,
      },
      {
        step: 'all-tasks-finished',
        stopSignalReceived: true,
        fullyIdle: true,
        activeTasksCount: 0,
        observedState: 'finished',
        completionReminderEmitted: true,
        reminderSessionId: 'agy:s1',
        reminderTurnId: 'turn-1',
      },
      {
        step: 'duplicate-rescan',
        stopSignalReceived: false,
        fullyIdle: true,
        activeTasksCount: 0,
        observedState: 'finished',
        completionReminderEmitted: true,
        reminderSessionId: 'agy:s1',
        reminderTurnId: 'turn-1',
      },
    ],
    { expectedSessionId: 'agy:s1', expectedTurnId: 'turn-1' },
  )
  assert.equal(duplicateReminder.ok, false)
  assert.ok(duplicateReminder.issues.some(i => i.code === 'duplicate_completion_reminder'))

  const wrongTurnReminder = verifyStopSignalActiveTasksGuard(
    [
      {
        step: 'stop-while-active',
        stopSignalReceived: true,
        fullyIdle: false,
        activeTasksCount: 1,
        observedState: 'working',
        completionReminderEmitted: false,
      },
      {
        step: 'all-tasks-finished',
        stopSignalReceived: true,
        fullyIdle: true,
        activeTasksCount: 0,
        observedState: 'finished',
        completionReminderEmitted: true,
        reminderSessionId: 'agy:s1',
        reminderTurnId: 'turn-stale',
      },
    ],
    { expectedSessionId: 'agy:s1', expectedTurnId: 'turn-1' },
  )
  assert.equal(wrongTurnReminder.ok, false)
  assert.ok(wrongTurnReminder.issues.some(i => i.code === 'reminder_turn_mismatch'))

  const missingReminderIds = verifyStopSignalActiveTasksGuard(
    [
      {
        step: 'stop-while-active',
        stopSignalReceived: true,
        fullyIdle: false,
        activeTasksCount: 1,
        observedState: 'working',
        completionReminderEmitted: false,
      },
      {
        step: 'all-tasks-finished',
        stopSignalReceived: true,
        fullyIdle: true,
        activeTasksCount: 0,
        observedState: 'finished',
        completionReminderEmitted: true,
      },
    ],
    { expectedSessionId: 'agy:s1', expectedTurnId: 'turn-1' },
  )
  assert.equal(missingReminderIds.ok, false)
  assert.ok(missingReminderIds.issues.some(i => i.code === 'missing_reminder_session_id'))
  assert.ok(missingReminderIds.issues.some(i => i.code === 'missing_reminder_turn_id'))

  const cancelledZeroReminders = verifyStopSignalActiveTasksGuard(
    [
      {
        step: 'user-canceled',
        stopSignalReceived: true,
        fullyIdle: true,
        activeTasksCount: 0,
        observedState: 'idle',
        completionReminderEmitted: false,
      },
    ],
    { expectedSessionId: 'agy:s1', expectedTurnId: 'turn-2', expectedOutcome: 'cancelled' },
  )
  assert.equal(cancelledZeroReminders.ok, true)
  assert.equal(cancelledZeroReminders.totalCompletionReminders, 0)

  const cancelledWithSpuriousReminder = verifyStopSignalActiveTasksGuard(
    [
      {
        step: 'user-canceled',
        stopSignalReceived: true,
        fullyIdle: true,
        activeTasksCount: 0,
        observedState: 'idle',
        completionReminderEmitted: true,
        reminderSessionId: 'agy:s1',
        reminderTurnId: 'turn-2',
      },
    ],
    { expectedSessionId: 'agy:s1', expectedTurnId: 'turn-2', expectedOutcome: 'cancelled' },
  )
  assert.equal(cancelledWithSpuriousReminder.ok, false)
  assert.ok(cancelledWithSpuriousReminder.issues.some(i => i.code === 'unexpected_reminder_on_cancel'))
})

async function createMockRunnerFixture() {
  const root = await mkdtemp(join(tmpdir(), 'agy-accept-fixture-'))
  const fakeHome = join(root, 'home')
  const dailyPrefs = join(fakeHome, 'Library', 'Application Support', 'AgentDeck', 'preferences.json')
  const dailySocket = join(fakeHome, '.agent-monitor', 'ingest.sock')
  const dailyAgyDir = join(fakeHome, '.gemini', 'antigravity-cli')
  const dailyT3Dir = join(fakeHome, '.t3', 'userdata', 'providers', 'antigravity')
  const fakeWorkDir = join(root, 'extracted-pkg')
  const fakeAppPath = join(fakeWorkDir, 'extracted', 'AgentDeck.app')
  const fakeAppExec = join(fakeAppPath, 'Contents', 'MacOS', 'AgentDeck')
  const fakeBundledNode = join(fakeAppPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin', 'node')

  await mkdir(join(fakeHome, 'Library', 'Application Support', 'AgentDeck'), { recursive: true })
  await mkdir(join(fakeHome, '.agent-monitor'), { recursive: true })
  await mkdir(dailyAgyDir, { recursive: true })
  await mkdir(dailyT3Dir, { recursive: true })
  await mkdir(join(fakeAppPath, 'Contents', 'MacOS'), { recursive: true })
  await mkdir(join(fakeAppPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin'), { recursive: true })

  await writeFile(dailyPrefs, '{"theme":"personal"}\n', 'utf8')
  await writeFile(dailySocket, 'daily-socket-sentinel\n', 'utf8')
  await writeFile(join(dailyAgyDir, 'account.json'), '{"loggedIn":true}\n', 'utf8')
  await writeFile(fakeAppExec, '#!/bin/sh\nexit 0\n', 'utf8')
  await writeFile(fakeBundledNode, '#!/bin/sh\nexit 0\n', 'utf8')

  const deps = {
    verifyPackage: async () => ({
      ok: true,
      workDir: fakeWorkDir,
      candidate: {
        commit: 'deadbeef1234',
        actualVersion: '1.2.0',
        actualBuild: '42',
        actualBundleId: 'org.agentdeck.t3control',
        zipSha256: 'a'.repeat(64),
        source: 'local-dry-run',
        zipFilename: 'AgentDeck-1.2.0.zip',
        bundledNodeVersion: '22.22.2',
      },
      steps: [{ id: 'source_and_sha256', status: 'passed' }],
    }),
    launchIsolatedInstance: async ({ appPath, profileDir }) => {
      const socketPath = join(profileDir, 'monitor.sock')
      await writeFile(socketPath, 'isolated-socket\n', 'utf8')
      return {
        ok: true,
        appPid: null,
        osExecutablePath: join(appPath, 'Contents', 'MacOS', 'AgentDeck'),
        monitorOsExecutablePath: join(appPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin', 'node'),
        identity: {
          runID: 'run-agy-test-1',
          pid: 999999,
          bundlePath: appPath,
          executablePath: join(appPath, 'Contents', 'MacOS', 'AgentDeck'),
          profileDirectory: profileDir,
          socketPath,
          monitorRuntimeDirectory: join(profileDir, 'monitor-runtime'),
          monitorChildExecutablePath: join(appPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin', 'node'),
        },
        stop: async () => {},
      }
    },
  }

  return {
    root,
    fakeHome,
    dailyPrefs,
    dailySocket,
    dailyAgyDir,
    dailyT3Dir,
    deps,
    cleanup: async () => rm(root, { recursive: true, force: true }),
  }
}

function createFakeAntigravityExecutor(overrides = {}) {
  let seq = 0
  return async ({ task, projectDir, scopedEnv }) => {
    seq += 1
    const now = Date.now()
    const isT3 = task.entryKind === 't3_profile_dir_scan'
    const sessionId = isT3 ? `agy:t3-sess-${seq}` : `agy:standalone-sess-${seq}`
    const turnId = `turn-${task.id}-${seq}`
    const artifactPath = join(projectDir, `${task.id}-${seq}.json`)
    await writeFile(artifactPath, JSON.stringify({ sessionId, turnId, entry: task.entryKind }) + '\n', 'utf8')

    const adapterMap = {
      hook: { protocolSourceKind: 'hook', adapterId: 'agy-hook-live' },
      status_bar: { protocolSourceKind: 'poller', adapterId: 'agy-statusline' },
      standalone_client_scan: { protocolSourceKind: 'poller', adapterId: 'agy-watch-standalone' },
      t3_profile_dir_scan: { protocolSourceKind: 'poller', adapterId: 'agy-watch-t3' },
    }
    const prov = adapterMap[task.entryKind]
    const dataRoot = isT3
      ? join(scopedEnv.t3ProvidersDir, 'profile-default', 'antigravity-acp')
      : join(scopedEnv.agyDataDir, 'antigravity-cli')

    const interactiveObservations = {}
    if (task.interactiveFlow === 'question') {
      interactiveObservations.questionPromptObserved = true
      interactiveObservations.questionClearedObserved = true
    } else if (task.interactiveFlow === 'approval') {
      interactiveObservations.approvalPendingObserved = true
      interactiveObservations.approvalClearedObserved = true
    } else if (task.interactiveFlow === 'subagent') {
      interactiveObservations.subagentLinkedObserved = true
      interactiveObservations.subagentRenderedIndependently = false
    }

    const baseResult = {
      invocations: 1,
      costUsd: 0,
      stopGuardTimeline: task.verifiesStopSignalActiveTasksGuard
        ? [
            {
              step: 'stop-while-tasks-active',
              stopSignalReceived: true,
              fullyIdle: false,
              activeTasksCount: 1,
              observedState: 'working',
              completionReminderEmitted: false,
            },
            {
              step: 'all-tasks-completed',
              stopSignalReceived: true,
              fullyIdle: true,
              activeTasksCount: 0,
              observedState: task.expectedMonitorState,
              completionReminderEmitted: true,
              reminderSessionId: sessionId,
              reminderTurnId: turnId,
            },
            {
              step: 'rescan-idempotent',
              stopSignalReceived: false,
              fullyIdle: true,
              activeTasksCount: 0,
              observedState: task.expectedMonitorState,
              completionReminderEmitted: false,
            },
          ]
        : null,
      evidence: {
        toolSignal: {
          harness: ANTIGRAVITY_HARNESS,
          entryKind: task.entryKind,
          sessionId,
          turnId,
          eventType: task.expectedOutcome === 'cancelled' ? 'turn.interrupted' : 'turn.completed',
          state: task.expectedMonitorState,
          projectPath: projectDir,
          timestamp: now,
        },
        monitorSession: {
          harness: ANTIGRAVITY_HARNESS,
          sourceKind: task.entryKind,
          protocolSourceKind: prov.protocolSourceKind,
          adapterId: prov.adapterId,
          hostKind: isT3 ? 't3' : 'standalone',
          dataRoot,
          sameProcessVerified: isT3 ? true : undefined,
          subagentRenderedIndependently: false,
          interactiveObservations,
          sessionId,
          turnId,
          state: task.expectedMonitorState,
          projectPath: projectDir,
          observedAt: now + 5,
        },
        uiState: {
          sessionId,
          turnId,
          hostKind: isT3 ? 't3' : 'standalone',
          visible: true,
          status: task.expectedUiStatus,
          observedAt: now + 10,
        },
        taskResult: {
          sessionId,
          turnId,
          verified: true,
          outcome: task.expectedOutcome,
          projectPath: projectDir,
          artifacts: [artifactPath],
        },
      },
    }

    if (typeof overrides.transform === 'function') {
      return overrides.transform(baseResult, { task, projectDir, scopedEnv, sessionId, turnId })
    }
    return baseResult
  }
}

test('full runRealAcceptance with Antigravity driver verifies all 4 entries, 4-way correlation, host isolation, stop guard, and scoped cleanup', async () => {
  const fixture = await createMockRunnerFixture()
  const observedScopedDirs = []
  try {
    const baseExecutor = createFakeAntigravityExecutor()
    const driver = createAntigravityAcceptanceDriver({
      exec: () => ({ status: 0, stdout: 'agy 1.4.2\n', stderr: '', error: null }),
      executeTask: async ctx => {
        observedScopedDirs.push(ctx.scopedEnv.agyDataDir, ctx.scopedEnv.t3HomeDir)
        return baseExecutor(ctx)
      },
    })

    const tasks = buildAntigravityAcceptanceTasks({ includeSafeError: true, invokesRealModel: false })
    const { report, exitCode } = await runRealAcceptance(
      {
        zipPath: join(fixture.root, 'AgentDeck-1.2.0.zip'),
        homeDir: fixture.fakeHome,
        env: { PATH: '/usr/bin:/bin' },
        explicitReleaseAcceptance: true,
        allowRealModels: false,
        harnesses: [ANTIGRAVITY_HARNESS],
        tasks,
        drivers: { [ANTIGRAVITY_HARNESS]: driver },
        budget: {
          allowedHarnesses: [ANTIGRAVITY_HARNESS],
          allowedTasks: tasks.map(t => t.id),
          maxInvocations: 20,
          maxCostUsd: 0,
        },
        personalPathsToGuard: [
          fixture.dailyPrefs,
          fixture.dailySocket,
          fixture.dailyAgyDir,
          fixture.dailyT3Dir,
        ],
      },
      {
        ...fixture.deps,
        probeTool: (_harness, probeOpts) => driver.probe(probeOpts),
      },
    )

    assert.equal(exitCode, 0)
    assert.equal(report.overallStatus, OUTCOME_STATES.PASSED)
    assert.equal(report.toolVersions.antigravity, 'agy 1.4.2')
    assert.equal(report.cleanup.ok, true)
    assert.equal(report.cleanup.dailyDataUntouched, true)

    // Verify all run-scoped Antigravity dirs were cleaned up after run
    assert.ok(observedScopedDirs.length > 0)
    for (const dirPath of observedScopedDirs) {
      await assert.rejects(() => lstat(dirPath), { code: 'ENOENT' })
    }
    // Verify personal daily files remained intact
    assert.equal(await readFile(fixture.dailyPrefs, 'utf8'), '{"theme":"personal"}\n')
    assert.equal(await readFile(fixture.dailySocket, 'utf8'), 'daily-socket-sentinel\n')

    const agyReport = evaluateAntigravityAcceptanceReport(report, { homeDir: fixture.fakeHome })
    assert.equal(agyReport.allFourEntriesVerified, true)
    assert.deepEqual(agyReport.missingEntries, [])
    assert.equal(agyReport.toolVersion, 'agy 1.4.2')
    assert.equal(agyReport.redacted, true)
    assert.deepEqual(agyReport.categories.missingEvidence, [])
    assert.deepEqual(agyReport.categories.environmentBlocked, [])
    assert.deepEqual(agyReport.categories.functionalFailures, [])
    for (const entry of ANTIGRAVITY_ENTRY_POINTS) {
      assert.equal(agyReport.entryCoverage[entry.entryId].present, true)
      assert.equal(agyReport.entryCoverage[entry.entryId].missing, false)
      assert.equal(agyReport.entryCoverage[entry.entryId].status, OUTCOME_STATES.PASSED)
    }
  } finally {
    await fixture.cleanup()
  }
})

test('missing ANY of the 4 Antigravity entries explicitly appears in the report and is never masked by the other 3', async () => {
  for (const omittedEntry of ['hook', 'status_bar', 'standalone_client_scan', 't3_profile_dir_scan']) {
    const fixture = await createMockRunnerFixture()
    try {
      const driver = createAntigravityAcceptanceDriver({
        exec: () => ({ status: 0, stdout: 'agy 1.4.2\n', stderr: '', error: null }),
        executeTask: createFakeAntigravityExecutor(),
      })
      const remainingEntries = ANTIGRAVITY_ENTRY_POINTS
        .map(e => e.entryId)
        .filter(id => id !== omittedEntry)
      const tasks = buildAntigravityAcceptanceTasks({
        entries: remainingEntries,
        invokesRealModel: false,
      })

      const { report } = await runRealAcceptance(
        {
          zipPath: join(fixture.root, 'AgentDeck-1.2.0.zip'),
          homeDir: fixture.fakeHome,
          env: { PATH: '/usr/bin:/bin' },
          explicitReleaseAcceptance: true,
          harnesses: [ANTIGRAVITY_HARNESS],
          tasks,
          drivers: { [ANTIGRAVITY_HARNESS]: driver },
          budget: {
            allowedHarnesses: [ANTIGRAVITY_HARNESS],
            allowedTasks: tasks.map(t => t.id),
            maxInvocations: 20,
            maxCostUsd: 0,
          },
        },
        {
          ...fixture.deps,
          probeTool: (_harness, probeOpts) => driver.probe(probeOpts),
        },
      )

      const agyReport = evaluateAntigravityAcceptanceReport(report, { homeDir: fixture.fakeHome })
      assert.equal(agyReport.allFourEntriesVerified, false, `Omitting "${omittedEntry}" must fail allFourEntriesVerified`)
      assert.deepEqual(agyReport.missingEntries, [omittedEntry])
      assert.equal(agyReport.entryCoverage[omittedEntry].missing, true)
      assert.equal(agyReport.entryCoverage[omittedEntry].present, false)
      assert.equal(agyReport.entryCoverage[omittedEntry].status, 'missing_evidence')
      assert.ok(
        agyReport.categories.missingEvidence.some(
          item => item.code === 'missing_required_entry' && item.entryKind === omittedEntry,
        ),
        `Missing entry "${omittedEntry}" must be reported in categories.missingEvidence`,
      )
    } finally {
      await fixture.cleanup()
    }
  }
})

test('separates missing evidence, environment blocked, and functional failures (masking, cross-host leak, premature stop reminder) and redacts secrets', async () => {
  const fixture = await createMockRunnerFixture()
  try {
    const driver = createAntigravityAcceptanceDriver({
      exec: () => ({ status: 0, stdout: 'agy 1.4.2\n', stderr: '', error: null }),
      executeTask: createFakeAntigravityExecutor({
        transform: (result, { task, scopedEnv }) => {
          if (task.entryKind === 'hook' && task.taskKind === 'lifecycle_complete') {
            // Functional failure: premature completion reminder while active tasks remain + sensitive secret/prompt leaked in note
            result.stopGuardTimeline[0].completionReminderEmitted = true
            result.stopGuardTimeline[0].observedState = 'finished'
            result.evidence.toolSignal.rawPrompt = 'SECRET USER PROMPT CONTENT'
            result.evidence.toolSignal.apiKey = 'sk-proj-supersecretkey1234567890'
            result.evidence.toolSignal.debugNote = `Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signature12345 at ${fixture.fakeHome}/secret.txt`
          } else if (task.entryKind === 'status_bar') {
            // Missing evidence: missing uiState pillar
            result.evidence.uiState = null
          } else if (task.entryKind === 'standalone_client_scan') {
            // Functional failure: standalone scan leaked T3 data root
            result.evidence.monitorSession.dataRoot = join(scopedEnv.t3ProvidersDir, 'profile-1', 'antigravity-acp')
          } else if (task.entryKind === 't3_profile_dir_scan') {
            // Environment blocked: T3 desktop profile unavailable
            return {
              environmentBlocked: true,
              invocations: 0,
              costUsd: 0,
              reason: `T3 Antigravity profile unavailable under ${fixture.fakeHome}/.t3`,
            }
          }
          return result
        },
      }),
    })

    const tasks = buildAntigravityAcceptanceTasks({ invokesRealModel: false })
    const { report } = await runRealAcceptance(
      {
        zipPath: join(fixture.root, 'AgentDeck-1.2.0.zip'),
        homeDir: fixture.fakeHome,
        env: { PATH: '/usr/bin:/bin' },
        explicitReleaseAcceptance: true,
        harnesses: [ANTIGRAVITY_HARNESS],
        tasks,
        drivers: { [ANTIGRAVITY_HARNESS]: driver },
        budget: {
          allowedHarnesses: [ANTIGRAVITY_HARNESS],
          allowedTasks: tasks.map(t => t.id),
          maxInvocations: 20,
          maxCostUsd: 0,
        },
      },
      {
        ...fixture.deps,
        probeTool: (_harness, probeOpts) => driver.probe(probeOpts),
      },
    )

    const agyReport = evaluateAntigravityAcceptanceReport(report, { homeDir: fixture.fakeHome })
    assert.equal(agyReport.allFourEntriesVerified, false)
    assert.equal(agyReport.redacted, true)

    // 1. Missing evidence category (status_bar missing uiState)
    assert.ok(
      agyReport.categories.missingEvidence.some(m => m.entryKind === 'status_bar'),
      'status_bar missing uiState must be classified under missingEvidence',
    )

    // 2. Environment blocked category (t3_profile_dir_scan)
    assert.ok(
      agyReport.categories.environmentBlocked.some(e => e.entryKind === 't3_profile_dir_scan'),
      't3_profile_dir_scan must be classified under environmentBlocked',
    )
    assert.equal(agyReport.entryCoverage.t3_profile_dir_scan.status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)

    // 3. Functional failure category (premature stop reminder on hook + cross-host leak on standalone_client_scan)
    assert.ok(
      agyReport.categories.functionalFailures.some(
        f => f.entryKind === 'hook' && f.codes.includes('premature_completion_while_active_tasks'),
      ),
      'hook premature completion while active tasks must be in functionalFailures',
    )
    assert.ok(
      agyReport.categories.functionalFailures.some(
        f => f.entryKind === 'standalone_client_scan' && f.codes.includes('cross_host_data_root_leak'),
      ),
      'standalone cross-host data root leak must be in functionalFailures',
    )

    // 4. Sanitization: zero raw prompt, secret key, JWT, or personal home path in serialized report
    const serialized = JSON.stringify(agyReport)
    assert.doesNotMatch(serialized, /SECRET USER PROMPT CONTENT/)
    assert.doesNotMatch(serialized, /sk-proj-supersecretkey1234567890/)
    assert.doesNotMatch(serialized, /eyJhbGciOiJIUzI1NiJ9/)
    assert.ok(!serialized.includes(fixture.fakeHome), 'Personal home path must be redacted')
  } finally {
    await fixture.cleanup()
  }
})

test('default driver executor refuses to invoke live AI models in test/CI or without explicit opt-in', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agy-safety-guard-'))
  try {
    const profileDir = join(workDir, 'profile')
    const projectDir = join(workDir, 'project')
    await mkdir(profileDir, { recursive: true })
    await mkdir(projectDir, { recursive: true })

    let execCalled = false
    const driver = createAntigravityAcceptanceDriver({
      exec: () => {
        execCalled = true
        return { status: 0, stdout: '', stderr: '', error: null }
      },
    })

    const res = await driver({
      task: {
        id: 'agy-hook-lifecycle',
        harness: ANTIGRAVITY_HARNESS,
        entryKind: 'hook',
        invokesRealModel: true,
      },
      instance: { socketPath: join(profileDir, 'monitor.sock') },
      profileDir,
      projectDir,
    })

    assert.equal(execCalled, false, 'Must NEVER invoke live agy binary in automated test environment')
    assert.equal(res.environmentBlocked, true)
    assert.equal(res.invocations, 0)
    assert.match(res.reason, /real model|prohibited|opt-in|test/i)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('evaluateAntigravityAcceptanceReport preserves preflight functional failures and non-tool environment blocks', () => {
  const pkgFailedReport = {
    toolVersions: {},
    preflight: {
      status: 'failed',
      checks: [
        {
          id: 'package_source_and_verification',
          status: 'failed',
          message: 'ZIP SHA-256 mismatch.',
        },
      ],
    },
    items: [
      {
        id: 'agy-hook-lifecycle',
        harness: ANTIGRAVITY_HARNESS,
        entryKind: 'hook',
        status: OUTCOME_STATES.NOT_RUN,
        reason: 'Candidate package verification failed.',
      },
    ],
  }

  const failedEval = evaluateAntigravityAcceptanceReport(pkgFailedReport)
  assert.equal(failedEval.allFourEntriesVerified, false)
  assert.equal(failedEval.overallStatus, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(
    failedEval.categories.functionalFailures.some(
      f => f.itemId === 'preflight:package_source_and_verification',
    ),
    'Failed preflight check must appear in functionalFailures',
  )

  const missingZipReport = {
    toolVersions: {},
    preflight: {
      status: OUTCOME_STATES.ENVIRONMENT_BLOCKED,
      checks: [
        {
          id: 'package_source_and_verification',
          status: OUTCOME_STATES.ENVIRONMENT_BLOCKED,
          message: 'Candidate ZIP file not found.',
        },
      ],
    },
    items: [],
  }

  const blockedEval = evaluateAntigravityAcceptanceReport(missingZipReport)
  assert.equal(blockedEval.allFourEntriesVerified, false)
  assert.equal(blockedEval.overallStatus, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
  assert.ok(
    blockedEval.categories.environmentBlocked.some(
      b => b.itemId === 'preflight:package_source_and_verification',
    ),
    'Blocked preflight check must appear in environmentBlocked',
  )
})
