import assert from 'node:assert/strict'
import { lstat, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { homedir, tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import {
  ACCEPTANCE_EXIT_CODES,
  OUTCOME_STATES,
  REAL_MODEL_DISALLOWED_ENV_KEY,
  runRealAcceptance,
} from '../../scripts/testing/real-acceptance-runner.mjs'
import {
  CLAUDE_ACCEPTANCE_ENTRIES,
  CLAUDE_ENTRY_KINDS,
  CLAUDE_HARNESS_ID,
  CLAUDE_TASK_KINDS,
  buildClaudeIsolatedEnv,
  createClaudeCodeAcceptanceDriver,
  createClaudeDefaultTasks,
  prepareClaudeTaskConfigDir,
  probeClaudeCodeAvailability,
  verifyClaudeEntryEvidence,
  verifyConcurrentApprovalsSequence,
  verifySubagentDelegation,
} from '../../scripts/testing/acceptance-drivers/claude-code.mjs'

test('Claude Code acceptance driver declares both independent entry points (hook and independent_scan) and default scoped tasks', () => {
  assert.equal(CLAUDE_HARNESS_ID, 'claude')
  assert.equal(CLAUDE_ENTRY_KINDS.HOOK, 'hook')
  assert.equal(CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN, 'independent_scan')

  const entryIds = CLAUDE_ACCEPTANCE_ENTRIES.map(e => e.entryId)
  assert.deepEqual(entryIds, ['hook', 'independent_scan'])

  const hookEntry = CLAUDE_ACCEPTANCE_ENTRIES.find(e => e.entryId === 'hook')
  const scanEntry = CLAUDE_ACCEPTANCE_ENTRIES.find(e => e.entryId === 'independent_scan')
  assert.equal(hookEntry.sourceKind, 'hook')
  assert.equal(scanEntry.sourceKind, 'poller')
  assert.equal(hookEntry.independent, true)
  assert.equal(scanEntry.independent, true)

  const driver = createClaudeCodeAcceptanceDriver()
  assert.equal(typeof driver, 'function')
  assert.equal(driver.harness, 'claude')
  assert.deepEqual(driver.entries.map(e => e.entryId), ['hook', 'independent_scan'])
  assert.equal(typeof driver.probe, 'function')
  assert.equal(typeof driver.createDefaultTasks, 'function')

  const tasks = createClaudeDefaultTasks()
  assert.ok(tasks.length >= 8, `Expected >= 8 acceptance tasks, got ${tasks.length}`)
  assert.ok(tasks.every(t => t.harness === 'claude'))
  assert.ok(tasks.every(t => t.invokesRealModel === true), 'Default real Claude tasks must require explicit real-model opt-in')

  const taskKinds = new Set(tasks.map(t => t.taskKind))
  for (const requiredKind of [
    CLAUDE_TASK_KINDS.HOOK_LIFECYCLE,
    CLAUDE_TASK_KINDS.SCAN_LIFECYCLE,
    CLAUDE_TASK_KINDS.HOOK_CANCEL,
    CLAUDE_TASK_KINDS.HOOK_EXIT_RESTART_RECOVERY,
    CLAUDE_TASK_KINDS.HOOK_SAFE_ERROR,
    CLAUDE_TASK_KINDS.INTERACTIVE_QUESTION,
    CLAUDE_TASK_KINDS.INTERACTIVE_CONCURRENT_APPROVALS,
    CLAUDE_TASK_KINDS.INTERACTIVE_SUBAGENT_DELEGATION,
  ]) {
    assert.ok(taskKinds.has(requiredKind), `Missing default task kind: ${requiredKind}`)
  }

  assert.ok(tasks.some(t => t.entryKind === 'hook'))
  assert.ok(tasks.some(t => t.entryKind === 'independent_scan'))
})

test('probeClaudeCodeAvailability performs read-only version and auth checks without invoking models and never leaks secrets or personal paths', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-claude-probe-'))
  try {
    const invocations = []
    const missingBin = await probeClaudeCodeAvailability({
      exec: (bin, args) => {
        invocations.push([bin, ...args])
        return { status: null, stdout: '', stderr: '', error: Object.assign(new Error('ENOENT'), { code: 'ENOENT' }) }
      },
      env: {},
      homeDir: workDir,
    })
    assert.equal(missingBin.harness, 'claude')
    assert.equal(missingBin.available, false)
    assert.equal(missingBin.authenticated, false)
    assert.equal(missingBin.version, null)
    assert.deepEqual(invocations, [['claude', '--version']])

    const unauthenticated = await probeClaudeCodeAvailability({
      exec: (bin, args) => {
        invocations.push([bin, ...args])
        return { status: 0, stdout: '2.1.42 (Claude Code)\n', stderr: '', error: null }
      },
      env: {},
      homeDir: workDir,
    })
    assert.equal(unauthenticated.available, true)
    assert.equal(unauthenticated.authenticated, false)
    assert.equal(unauthenticated.version, '2.1.42 (Claude Code)')
    assert.ok(unauthenticated.reason && !unauthenticated.reason.includes(workDir))

    const envAuth = await probeClaudeCodeAvailability({
      exec: () => ({ status: 0, stdout: '2.1.42 (Claude Code)\n', stderr: '', error: null }),
      env: { ANTHROPIC_API_KEY: 'sk-ant-api03-secretvalue1234567890' },
      homeDir: workDir,
    })
    assert.equal(envAuth.available, true)
    assert.equal(envAuth.authenticated, true)
    assert.equal(envAuth.authSource, 'env:ANTHROPIC_API_KEY')
    assert.ok(!JSON.stringify(envAuth).includes('sk-ant-api03-secretvalue1234567890'))

    const fakeHome = join(workDir, 'fake-home')
    await mkdir(join(fakeHome, '.claude'), { recursive: true })
    await writeFile(join(fakeHome, '.claude', '.credentials.json'), JSON.stringify({ oauth: 'present' }), 'utf8')
    const fileAuth = await probeClaudeCodeAvailability({
      exec: () => ({ status: 0, stdout: '2.1.42 (Claude Code)\n', stderr: '', error: null }),
      env: {},
      homeDir: fakeHome,
    })
    assert.equal(fileAuth.available, true)
    assert.equal(fileAuth.authenticated, true)
    assert.equal(fileAuth.authSource, 'file:.claude/.credentials.json')
    assert.ok(!JSON.stringify(fileAuth).includes(fakeHome))

    // Verify ONLY --version was ever executed (zero model invocations)
    assert.ok(invocations.every(([bin, flag]) => bin === 'claude' && flag === '--version'))
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('buildClaudeIsolatedEnv and prepareClaudeTaskConfigDir isolate CLAUDE_CONFIG_DIR and AGENT_MONITOR_SOCKET and keep hook vs scan configs separate', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-claude-env-'))
  try {
    const profileDir = join(workDir, 'profile')
    const projectDir = join(workDir, 'project')
    const socketPath = join(profileDir, 'monitor', 'ingest.sock')
    await mkdir(profileDir, { recursive: true })
    await mkdir(projectDir, { recursive: true })

    const registeredPaths = []
    const hookConfig = await prepareClaudeTaskConfigDir({
      profileDir,
      taskId: 'claude-hook-lifecycle',
      entryKind: CLAUDE_ENTRY_KINDS.HOOK,
      socketPath,
      monitorHookCommand: '/Applications/Candidate/AgentDeck.app/Contents/Resources/agent-monitor/bin/agent-monitor hook claude',
      registerTempPath: p => registeredPaths.push(p),
    })
    assert.ok(hookConfig.claudeConfigDir.startsWith(profileDir))
    assert.ok(!hookConfig.claudeConfigDir.startsWith(join(homedir(), '.claude')))
    assert.ok(registeredPaths.includes(hookConfig.claudeConfigDir))

    const hookSettings = JSON.parse(await readFile(join(hookConfig.claudeConfigDir, 'settings.json'), 'utf8'))
    assert.ok(hookSettings.hooks && typeof hookSettings.hooks === 'object')
    for (const eventName of ['SessionStart', 'UserPromptSubmit', 'PermissionRequest', 'PostToolUse', 'Stop', 'SessionEnd']) {
      assert.ok(Array.isArray(hookSettings.hooks[eventName]) && hookSettings.hooks[eventName].length > 0, `Missing hook event ${eventName}`)
    }

    const scanConfig = await prepareClaudeTaskConfigDir({
      profileDir,
      taskId: 'claude-scan-lifecycle',
      entryKind: CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN,
      socketPath,
      monitorHookCommand: '/Applications/Candidate/AgentDeck.app/Contents/Resources/agent-monitor/bin/agent-monitor hook claude',
      registerTempPath: p => registeredPaths.push(p),
    })
    assert.ok(scanConfig.claudeConfigDir.startsWith(profileDir))
    assert.notEqual(scanConfig.claudeConfigDir, hookConfig.claudeConfigDir)
    const scanSettings = JSON.parse(await readFile(join(scanConfig.claudeConfigDir, 'settings.json'), 'utf8'))
    assert.deepEqual(scanSettings.hooks, {}, 'independent_scan config must not register hooks so Hook cannot mask scan')

    const isolatedEnv = buildClaudeIsolatedEnv({
      projectDir,
      claudeConfigDir: hookConfig.claudeConfigDir,
      socketPath,
      baseEnv: {
        PATH: '/usr/bin:/bin',
        HOME: '/Users/alice',
        CLAUDE_CONFIG_DIR: '/Users/alice/.claude',
        AGENT_MONITOR_SOCKET: '/Users/alice/.agent-monitor/ingest.sock',
        AGENTDECK_PROFILE: '/Users/alice/daily-profile',
        ANTHROPIC_API_KEY: 'sk-ant-test-key',
      },
    })
    assert.equal(isolatedEnv.CLAUDE_CONFIG_DIR, hookConfig.claudeConfigDir)
    assert.equal(isolatedEnv.AGENT_MONITOR_SOCKET, socketPath)
    assert.equal(isolatedEnv.PWD, projectDir)
    assert.equal(isolatedEnv.AGENTDECK_PROFILE, undefined)
    assert.equal(isolatedEnv.ANTHROPIC_API_KEY, 'sk-ant-test-key')
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('verifyClaudeEntryEvidence enforces independent Hook and independent_scan evidence and prevents scan from masking missing Hook', () => {
  const hookEvidence = {
    toolSignal: {
      harness: 'claude',
      entryKind: 'hook',
      sessionId: 'claude:cc-101',
      turnId: 'turn-101',
      eventType: 'Stop',
      state: 'completed',
      timestamp: 1700000001000,
    },
    monitorSession: {
      harness: 'claude',
      sourceKind: 'hook',
      sessionId: 'claude:cc-101',
      turnId: 'turn-101',
      state: 'completed',
      observedAt: 1700000001100,
    },
    frameCount: 4,
  }

  const scanEvidence = {
    toolSignal: {
      harness: 'claude',
      entryKind: 'independent_scan',
      sessionId: 'claude:cc-101',
      turnId: 'turn-101',
      eventType: 'state.snapshot',
      state: 'idle',
      timestamp: 1700000001200,
    },
    monitorSession: {
      harness: 'claude',
      sourceKind: 'poller',
      entryKind: 'independent_scan',
      sessionId: 'claude:cc-101',
      turnId: 'turn-101',
      state: 'idle',
      observedAt: 1700000001300,
    },
    frameCount: 2,
  }

  // Hook passes with direct Hook evidence
  const hookOk = verifyClaudeEntryEvidence({
    entryKind: CLAUDE_ENTRY_KINDS.HOOK,
    hookEvidence,
    scanEvidence,
    expectedSessionId: 'claude:cc-101',
    expectedTurnId: 'turn-101',
  })
  assert.equal(hookOk.ok, true)
  assert.equal(hookOk.hookObserved, true)
  assert.equal(hookOk.scanObserved, true)
  assert.equal(hookOk.scanMaskedHook, false)

  // CRITICAL: Scan discovering the exact same session MUST NEVER mark missing Hook as passed
  const scanOnlyForHookTask = verifyClaudeEntryEvidence({
    entryKind: CLAUDE_ENTRY_KINDS.HOOK,
    hookEvidence: null,
    scanEvidence,
    expectedSessionId: 'claude:cc-101',
    expectedTurnId: 'turn-101',
  })
  assert.equal(scanOnlyForHookTask.ok, false)
  assert.equal(scanOnlyForHookTask.status, 'functional_failure')
  assert.equal(scanOnlyForHookTask.code, 'missing_hook_evidence')
  assert.equal(scanOnlyForHookTask.hookObserved, false)
  assert.equal(scanOnlyForHookTask.scanObserved, true)
  assert.equal(scanOnlyForHookTask.scanMaskedHook, true)

  // Also reject Hook evidence with 0 frames even if scan observed the session
  const zeroHookFrames = verifyClaudeEntryEvidence({
    entryKind: CLAUDE_ENTRY_KINDS.HOOK,
    hookEvidence: { ...hookEvidence, frameCount: 0 },
    scanEvidence,
    expectedSessionId: 'claude:cc-101',
    expectedTurnId: 'turn-101',
  })
  assert.equal(zeroHookFrames.ok, false)
  assert.equal(zeroHookFrames.code, 'missing_hook_evidence')
  assert.equal(zeroHookFrames.scanMaskedHook, true)

  // Independent scan passes with direct scan evidence
  const scanOk = verifyClaudeEntryEvidence({
    entryKind: CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN,
    hookEvidence: null,
    scanEvidence,
    expectedSessionId: 'claude:cc-101',
    expectedTurnId: 'turn-101',
  })
  assert.equal(scanOk.ok, true)
  assert.equal(scanOk.scanObserved, true)
  assert.equal(scanOk.hookObserved, false)

  // CRITICAL: Hook observing the session MUST NEVER mark missing independent_scan as passed
  const hookOnlyForScanTask = verifyClaudeEntryEvidence({
    entryKind: CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN,
    hookEvidence,
    scanEvidence: null,
    expectedSessionId: 'claude:cc-101',
    expectedTurnId: 'turn-101',
  })
  assert.equal(hookOnlyForScanTask.ok, false)
  assert.equal(hookOnlyForScanTask.status, 'functional_failure')
  assert.equal(hookOnlyForScanTask.code, 'missing_scan_evidence')
  assert.equal(hookOnlyForScanTask.hookObserved, true)
  assert.equal(hookOnlyForScanTask.scanObserved, false)
  assert.equal(hookOnlyForScanTask.hookMaskedScan, true)
})

test('verifyConcurrentApprovalsSequence verifies 2 -> 1 -> 0 resolution with single queue entry, single session, and zero duplicate notifications', () => {
  const validStages = [
    {
      stage: 'requested_two',
      sessionId: 'claude:cc-201',
      turnId: 'turn-201',
      pendingCount: 2,
      queueEntryCount: 1,
      sessionCount: 1,
      state: 'waiting_input',
      notificationCount: 1,
    },
    {
      stage: 'resolved_one',
      sessionId: 'claude:cc-201',
      turnId: 'turn-201',
      pendingCount: 1,
      queueEntryCount: 1,
      sessionCount: 1,
      state: 'waiting_input',
      notificationCount: 1,
    },
    {
      stage: 'resolved_all',
      sessionId: 'claude:cc-201',
      turnId: 'turn-201',
      pendingCount: 0,
      queueEntryCount: 1,
      sessionCount: 1,
      state: 'completed',
      notificationCount: 1,
    },
  ]

  const ok = verifyConcurrentApprovalsSequence({
    stages: validStages,
    expectedSessionId: 'claude:cc-201',
    expectedTurnId: 'turn-201',
  })
  assert.equal(ok.ok, true)
  assert.deepEqual(ok.remainingProgression, [2, 1, 0])
  assert.deepEqual(ok.problems, [])

  // Negative: extra session spawned during approvals
  const extraSession = verifyConcurrentApprovalsSequence({
    stages: [
      validStages[0],
      { ...validStages[1], sessionCount: 2 },
      validStages[2],
    ],
    expectedSessionId: 'claude:cc-201',
    expectedTurnId: 'turn-201',
  })
  assert.equal(extraSession.ok, false)
  assert.ok(extraSession.problems.some(p => p.code === 'extra_session_created'))

  // Negative: duplicate notification emitted on partial resolution
  const duplicateNotif = verifyConcurrentApprovalsSequence({
    stages: [
      validStages[0],
      { ...validStages[1], notificationCount: 2 },
      { ...validStages[2], notificationCount: 2 },
    ],
    expectedSessionId: 'claude:cc-201',
    expectedTurnId: 'turn-201',
  })
  assert.equal(duplicateNotif.ok, false)
  assert.ok(duplicateNotif.problems.some(p => p.code === 'duplicate_notification'))

  // Negative: duplicate Attention Queue entry
  const duplicateQueue = verifyConcurrentApprovalsSequence({
    stages: [
      { ...validStages[0], queueEntryCount: 2 },
      validStages[1],
      validStages[2],
    ],
    expectedSessionId: 'claude:cc-201',
    expectedTurnId: 'turn-201',
  })
  assert.equal(duplicateQueue.ok, false)
  assert.ok(duplicateQueue.problems.some(p => p.code === 'duplicate_queue_entry'))

  // Negative: remaining count jumped 2 -> 0 instead of 2 -> 1 -> 0
  const skippedDecrement = verifyConcurrentApprovalsSequence({
    stages: [
      validStages[0],
      { ...validStages[1], pendingCount: 0, state: 'working' },
      validStages[2],
    ],
    expectedSessionId: 'claude:cc-201',
    expectedTurnId: 'turn-201',
  })
  assert.equal(skippedDecrement.ok, false)
  assert.ok(skippedDecrement.problems.some(p => p.code === 'invalid_pending_progression'))
})

test('verifySubagentDelegation enforces ADR-0007 aggregation into owning top-level session with zero extra top-level sessions', () => {
  const ok = verifySubagentDelegation({
    delegation: {
      parentSessionId: 'claude:cc-301',
      turnId: 'turn-301',
      subagentId: 'claude:cc-301:sub-1',
      spawned: true,
      completed: true,
      topLevelSessionIds: ['claude:cc-301'],
      notificationCount: 1,
    },
    expectedSessionId: 'claude:cc-301',
    expectedTurnId: 'turn-301',
  })
  assert.equal(ok.ok, true)
  assert.deepEqual(ok.problems, [])

  const leakedTopLevel = verifySubagentDelegation({
    delegation: {
      parentSessionId: 'claude:cc-301',
      turnId: 'turn-301',
      subagentId: 'claude:cc-301:sub-1',
      spawned: true,
      completed: true,
      topLevelSessionIds: ['claude:cc-301', 'claude:cc-301:sub-1'],
      notificationCount: 1,
    },
    expectedSessionId: 'claude:cc-301',
    expectedTurnId: 'turn-301',
  })
  assert.equal(leakedTopLevel.ok, false)
  assert.ok(leakedTopLevel.problems.some(p => p.code === 'subagent_leaked_top_level_session'))
})

async function createFakeRunnerDeps(workDir) {
  const extractedAppPath = join(workDir, 'verify-tmp', 'extracted', 'AgentDeck.app')
  const appExec = join(extractedAppPath, 'Contents/MacOS/AgentDeck')
  const bundledNode = join(extractedAppPath, 'Contents/Resources/agent-monitor/runtime/bin/node')
  await mkdir(join(extractedAppPath, 'Contents/MacOS'), { recursive: true })
  await mkdir(join(extractedAppPath, 'Contents/Resources/agent-monitor/runtime/bin'), { recursive: true })
  await writeFile(appExec, '#!/bin/sh\nexit 0\n', 'utf8')
  await writeFile(bundledNode, '#!/bin/sh\nexit 0\n', 'utf8')

  const verifyPackage = async () => ({
    ok: true,
    workDir: join(workDir, 'verify-tmp'),
    candidate: {
      commit: 'abc1234',
      actualVersion: '0.2.2',
      actualBuild: '240',
      actualBundleId: 'org.agentdeck.t3control',
      zipSha256: 'b'.repeat(64),
      source: 'local-dry-run',
      zipFilename: 'AgentDeck-0.2.2.zip',
      bundledNodeVersion: 'v22.22.2',
    },
    steps: [{ id: 'source_and_sha256', status: 'passed' }],
  })

  const launchIsolatedInstance = async ({ appPath, profileDir }) => {
    const socketPath = join(profileDir, 'monitor', 'ingest.sock')
    await mkdir(join(profileDir, 'monitor'), { recursive: true })
    await writeFile(socketPath, '', 'utf8')
    return {
      ok: true,
      appPid: null,
      osExecutablePath: join(appPath, 'Contents/MacOS/AgentDeck'),
      monitorOsExecutablePath: join(appPath, 'Contents/Resources/agent-monitor/runtime/bin/node'),
      identity: {
        runID: 'run-claude-accept-test',
        pid: 42424,
        bundlePath: appPath,
        executablePath: join(appPath, 'Contents/MacOS/AgentDeck'),
        profileDirectory: profileDir,
        socketPath,
        monitorChildPID: 42425,
        monitorChildExecutablePath: join(appPath, 'Contents/Resources/agent-monitor/runtime/bin/node'),
      },
      stop: async () => {},
    }
  }

  return { verifyPackage, launchIsolatedInstance }
}

function createControllableClaudeBridges(scenario = {}) {
  const seenEnvs = []
  const seenTasks = []
  let turnCounter = 0

  const runClaudeTurn = async ({ task, projectDir, claudeConfigDir, socketPath, env }) => {
    turnCounter += 1
    seenTasks.push(task.id)
    seenEnvs.push({ taskId: task.id, entryKind: task.entryKind, claudeConfigDir, socketPath, env })

    if (scenario.safeErrorUnsupported && task.taskKind === CLAUDE_TASK_KINDS.HOOK_SAFE_ERROR) {
      return {
        environmentBlocked: true,
        reason: 'Safe error injection is not supported in this local environment.',
        invocations: 0,
        costUsd: 0,
      }
    }

    const sessionId = `claude:cc-${task.taskKind}-${turnCounter}`
    const turnId = `turn-${turnCounter}`
    const nowTs = Date.now()
    const artifactPath = join(projectDir, `claude-${task.taskKind}-${turnId}.txt`)
    await writeFile(artifactPath, `verified ${sessionId} ${turnId}\n`, 'utf8')

    const base = {
      sessionId,
      turnId,
      invocations: 1,
      costUsd: task.estimatedCostUsd ?? 0.01,
      artifacts: [artifactPath],
      timestamp: nowTs,
      toolVersion: '2.1.42 (Claude Code)',
      rawPrompt: scenario.injectSensitiveData ? 'SECRET USER PROMPT FOR /Users/alice/private' : undefined,
      apiKey: scenario.injectSensitiveData ? 'sk-ant-api03-supersecretkey999999' : undefined,
    }

    switch (task.taskKind) {
      case CLAUDE_TASK_KINDS.HOOK_LIFECYCLE:
        return {
          ...base,
          outcome: 'completed',
          phases: ['created', 'working', 'finished'],
          hookEvents: ['SessionStart', 'UserPromptSubmit', 'PostToolUse', 'Stop'],
          scanRows: [{ sessionId, status: 'idle', cwd: projectDir }],
        }
      case CLAUDE_TASK_KINDS.SCAN_LIFECYCLE:
        return {
          ...base,
          outcome: 'completed',
          phases: ['created', 'working', 'finished'],
          hookEvents: [],
          scanRows: [
            { sessionId, status: 'busy', cwd: projectDir },
            { sessionId, status: 'idle', cwd: projectDir },
          ],
        }
      case CLAUDE_TASK_KINDS.HOOK_CANCEL:
        return {
          ...base,
          outcome: 'cancelled',
          phases: ['created', 'working', 'cancelled'],
          hookEvents: ['SessionStart', 'UserPromptSubmit', 'Interrupt'],
        }
      case CLAUDE_TASK_KINDS.HOOK_EXIT_RESTART_RECOVERY:
        return {
          ...base,
          outcome: 'completed',
          phases: ['created', 'working', 'exited', 'restarted', 'recovered', 'finished'],
          restarted: true,
          recovered: true,
          hookEvents: ['SessionStart', 'SessionEnd', 'SessionStart', 'UserPromptSubmit', 'Stop'],
        }
      case CLAUDE_TASK_KINDS.HOOK_SAFE_ERROR:
        return {
          ...base,
          outcome: 'error',
          phases: ['created', 'working', 'error'],
          hookEvents: ['SessionStart', 'UserPromptSubmit', 'StopFailure'],
        }
      case CLAUDE_TASK_KINDS.INTERACTIVE_QUESTION:
        return {
          ...base,
          outcome: 'completed',
          phases: ['created', 'working', 'waiting_input', 'answered', 'working', 'finished'],
          questionFlow: { prompted: true, answered: true, reason: 'user_question' },
          hookEvents: ['SessionStart', 'UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'Stop'],
        }
      case CLAUDE_TASK_KINDS.INTERACTIVE_CONCURRENT_APPROVALS: {
        const badSessionCount = scenario.duplicateApprovalSession ? 2 : 1
        const badNotifCount = scenario.duplicateApprovalNotification ? 2 : 1
        return {
          ...base,
          outcome: 'completed',
          phases: ['created', 'working', 'waiting_input', 'working', 'finished'],
          approvalStages: [
            {
              stage: 'requested_two',
              sessionId,
              turnId,
              pendingCount: 2,
              queueEntryCount: 1,
              sessionCount: 1,
              state: 'waiting_input',
              notificationCount: 1,
            },
            {
              stage: 'resolved_one',
              sessionId,
              turnId,
              pendingCount: 1,
              queueEntryCount: 1,
              sessionCount: badSessionCount,
              state: 'waiting_input',
              notificationCount: badNotifCount,
            },
            {
              stage: 'resolved_all',
              sessionId,
              turnId,
              pendingCount: 0,
              queueEntryCount: 1,
              sessionCount: badSessionCount,
              state: 'completed',
              notificationCount: badNotifCount,
            },
          ],
          hookEvents: ['SessionStart', 'UserPromptSubmit', 'PermissionRequest', 'PermissionRequest', 'PostToolUse', 'PostToolUse', 'Stop'],
        }
      }
      case CLAUDE_TASK_KINDS.INTERACTIVE_SUBAGENT_DELEGATION:
        return {
          ...base,
          outcome: 'completed',
          phases: ['created', 'working', 'subagent_spawned', 'subagent_completed', 'finished'],
          subagentDelegation: {
            parentSessionId: sessionId,
            turnId,
            subagentId: `${sessionId}:sub-1`,
            spawned: true,
            completed: true,
            topLevelSessionIds: scenario.leakSubagentTopLevel ? [sessionId, `${sessionId}:sub-1`] : [sessionId],
            notificationCount: 1,
          },
          hookEvents: ['SessionStart', 'UserPromptSubmit', 'SubagentStart', 'SubagentStop', 'Stop'],
        }
      default:
        return { ...base, outcome: 'completed', phases: ['created', 'working', 'finished'] }
    }
  }

  const observeMonitor = async ({ task, sessionId, turnId, projectDir }) => {
    const nowTs = Date.now()
    const monitorTurnId = scenario.wrongMonitorTurnId ? 'turn-stale-999' : turnId
    const hookEnabled = !(scenario.disableHook && task.entryKind === CLAUDE_ENTRY_KINDS.HOOK)

    const hookObs = hookEnabled && task.entryKind === CLAUDE_ENTRY_KINDS.HOOK
      ? {
          frameCount: 4,
          toolSignal: {
            harness: 'claude',
            entryKind: 'hook',
            sessionId,
            turnId,
            eventType: task.taskKind === CLAUDE_TASK_KINDS.HOOK_CANCEL ? 'Interrupt' : 'Stop',
            state: task.expectedMonitorState,
            projectPath: projectDir,
            timestamp: nowTs,
          },
          monitorSession: {
            harness: 'claude',
            sourceKind: 'hook',
            entryKind: 'hook',
            sessionId,
            turnId: monitorTurnId,
            state: task.expectedMonitorState,
            projectPath: projectDir,
            observedAt: nowTs + 10,
          },
        }
      : null

    const scanObserved = task.entryKind === CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN || Boolean(scenario.scanAlsoObservesHook)
    const scanObs = scanObserved
      ? {
          frameCount: 2,
          toolSignal: {
            harness: 'claude',
            entryKind: 'independent_scan',
            sessionId,
            turnId,
            eventType: 'state.snapshot',
            state: task.entryKind === CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN ? task.expectedMonitorState : 'idle',
            projectPath: projectDir,
            timestamp: nowTs + 5,
          },
          monitorSession: {
            harness: 'claude',
            sourceKind: 'poller',
            entryKind: 'independent_scan',
            sessionId,
            turnId: monitorTurnId,
            state: task.entryKind === CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN ? task.expectedMonitorState : 'idle',
            projectPath: projectDir,
            observedAt: nowTs + 15,
          },
        }
      : null

    return { hook: hookObs, independent_scan: scanObs }
  }

  const observeUI = async ({ task, sessionId, turnId }) => ({
    sessionId,
    turnId: scenario.wrongUiTurnId ? 'turn-wrong-ui' : turnId,
    visible: true,
    cardAppearedOnly: false,
    status: task.expectedUiStatus,
    badge: task.expectedUiStatus,
    observedAt: Date.now() + 20,
  })

  return { runClaudeTurn, observeMonitor, observeUI, seenEnvs, seenTasks }
}

test('createClaudeCodeAcceptanceDriver integrates with runRealAcceptance across all lifecycle and interactive tasks with 4-way correlation and scoped cleanup', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-claude-full-'))
  try {
    const fakeHome = join(workDir, 'home')
    const personalPrefs = join(fakeHome, 'Library/Application Support/AgentDeck/preferences.json')
    const personalClaudeCreds = join(fakeHome, '.claude/.credentials.json')
    await mkdir(join(fakeHome, 'Library/Application Support/AgentDeck'), { recursive: true })
    await mkdir(join(fakeHome, '.claude'), { recursive: true })
    await writeFile(personalPrefs, JSON.stringify({ theme: 'daily-untouched' }), 'utf8')
    await writeFile(personalClaudeCreds, JSON.stringify({ ok: true }), 'utf8')

    const { verifyPackage, launchIsolatedInstance } = await createFakeRunnerDeps(workDir)
    const bridges = createControllableClaudeBridges({ injectSensitiveData: true })

    const driver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42 (Claude Code)\n', stderr: '', error: null }),
      runClaudeTurn: bridges.runClaudeTurn,
      observeMonitor: bridges.observeMonitor,
      observeUI: bridges.observeUI,
    })

    const tasks = driver.createDefaultTasks()
    const { report, html, exitCode } = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [personalPrefs, personalClaudeCreds],
        harnesses: ['claude'],
        tasks,
        drivers: { claude: driver },
        budget: {
          allowedHarnesses: ['claude'],
          allowedTasks: tasks.map(t => t.id),
          maxInvocations: 10,
          maxCostUsd: 1.0,
          maxDurationMs: 60000,
          perTaskTimeoutMs: 15000,
        },
      },
      {
        verifyPackage,
        launchIsolatedInstance,
        probeTool: (_h, opts) => driver.probe(opts),
      },
    )

    assert.equal(exitCode, ACCEPTANCE_EXIT_CODES.PASSED)
    assert.equal(report.overallStatus, OUTCOME_STATES.PASSED)
    assert.equal(report.toolVersions.claude, '2.1.42 (Claude Code)')
    assert.equal(report.summary.total, 8)
    assert.equal(report.summary.passed, 8)
    assert.equal(report.summary.functional_failure, 0)
    assert.equal(report.summary.environment_blocked, 0)
    assert.equal(report.summary.not_run, 0)

    // Verify independent entry points recorded and isolated env applied for every task
    assert.equal(bridges.seenEnvs.length, 8)
    for (const captured of bridges.seenEnvs) {
      assert.ok(!captured.claudeConfigDir.includes(join(fakeHome, '.claude')))
      assert.equal(captured.env.CLAUDE_CONFIG_DIR, captured.claudeConfigDir)
      assert.equal(captured.env.AGENT_MONITOR_SOCKET, captured.socketPath)
      // Config directories created inside profileDir must be cleaned up by runner teardown
      await assert.rejects(() => lstat(captured.claudeConfigDir))
    }

    // Verify zero personal paths, API keys, or raw prompts in sanitized report & HTML
    const jsonSerialized = JSON.stringify(report)
    assert.ok(!jsonSerialized.includes('/Users/alice'))
    assert.ok(!jsonSerialized.includes('sk-ant-api03-supersecretkey999999'))
    assert.ok(!jsonSerialized.includes('SECRET USER PROMPT'))
    assert.ok(!html.includes('/Users/alice'))
    assert.ok(!html.includes('sk-ant-api03-supersecretkey999999'))

    // Verify scoped cleanup left daily personal files completely untouched
    assert.equal(report.cleanup.ok, true)
    assert.equal(report.cleanup.dailyDataUntouched, true)
    assert.deepEqual(JSON.parse(await readFile(personalPrefs, 'utf8')), { theme: 'daily-untouched' })
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('runRealAcceptance marks Claude Hook task functional_failure when Hook is missing even though independent_scan discovers the same session', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-claude-nomask-'))
  try {
    const fakeHome = join(workDir, 'home')
    await mkdir(join(fakeHome, '.claude'), { recursive: true })
    await writeFile(join(fakeHome, '.claude/.credentials.json'), '{}', 'utf8')

    const { verifyPackage, launchIsolatedInstance } = await createFakeRunnerDeps(workDir)
    const bridges = createControllableClaudeBridges({
      disableHook: true,
      scanAlsoObservesHook: true,
    })

    const driver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42 (Claude Code)\n', stderr: '', error: null }),
      runClaudeTurn: bridges.runClaudeTurn,
      observeMonitor: bridges.observeMonitor,
      observeUI: bridges.observeUI,
    })

    const tasks = driver.createDefaultTasks().filter(t =>
      t.taskKind === CLAUDE_TASK_KINDS.HOOK_LIFECYCLE || t.taskKind === CLAUDE_TASK_KINDS.SCAN_LIFECYCLE,
    )

    const { report, exitCode } = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks,
        drivers: { claude: driver },
        budget: { allowedHarnesses: ['claude'], allowedTasks: tasks.map(t => t.id), maxInvocations: 4 },
      },
      {
        verifyPackage,
        launchIsolatedInstance,
        probeTool: (_h, opts) => driver.probe(opts),
      },
    )

    assert.equal(exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.equal(report.overallStatus, OUTCOME_STATES.FUNCTIONAL_FAILURE)
    const hookItem = report.items.find(i => i.id === 'claude-hook-lifecycle')
    const scanItem = report.items.find(i => i.id === 'claude-scan-lifecycle')
    assert.equal(hookItem.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
    assert.equal(hookItem.evidence.entryVerification.scanMaskedHook, true)
    assert.equal(hookItem.evidence.entryVerification.code, 'missing_hook_evidence')
    assert.equal(scanItem.status, OUTCOME_STATES.PASSED)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('runRealAcceptance rejects wrong turnId, concurrent approval regressions, untrigerrable safe error, missing opt-in, and budget exhaustion with distinct statuses', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-claude-neg-'))
  try {
    const fakeHome = join(workDir, 'home')
    await mkdir(join(fakeHome, '.claude'), { recursive: true })
    await writeFile(join(fakeHome, '.claude/.credentials.json'), '{}', 'utf8')
    const { verifyPackage, launchIsolatedInstance } = await createFakeRunnerDeps(workDir)

    // 1. Missing --allow-real-models opt-in -> not_run with 0 driver calls
    const optInBridges = createControllableClaudeBridges()
    const optInDriver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42\n', stderr: '', error: null }),
      runClaudeTurn: optInBridges.runClaudeTurn,
      observeMonitor: optInBridges.observeMonitor,
      observeUI: optInBridges.observeUI,
    })
    const optInTasks = optInDriver.createDefaultTasks().slice(0, 2)
    const optInRes = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: false,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks: optInTasks,
        drivers: { claude: optInDriver },
      },
      { verifyPackage, launchIsolatedInstance, probeTool: (_h, opts) => optInDriver.probe(opts) },
    )
    assert.equal(optInRes.exitCode, ACCEPTANCE_EXIT_CODES.NOT_RUN)
    assert.equal(optInRes.report.overallStatus, OUTCOME_STATES.NOT_RUN)
    assert.equal(optInRes.report.authorization.realModelInvocationsCount, 0)
    assert.equal(optInBridges.seenTasks.length, 0)

    // 2. Daily test env AGENTDECK_DISALLOW_REAL_MODELS=1 -> not_run with 0 calls even if allowRealModels=true
    const dailyRes = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome, [REAL_MODEL_DISALLOWED_ENV_KEY]: '1' },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks: optInTasks,
        drivers: { claude: optInDriver },
      },
      { verifyPackage, launchIsolatedInstance, probeTool: (_h, opts) => optInDriver.probe(opts) },
    )
    assert.equal(dailyRes.exitCode, ACCEPTANCE_EXIT_CODES.NOT_RUN)
    assert.equal(optInBridges.seenTasks.length, 0)

    // 3. Wrong UI turnId -> functional_failure (turn_id_mismatch)
    const wrongTurnBridges = createControllableClaudeBridges({ wrongUiTurnId: true })
    const wrongTurnDriver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42\n', stderr: '', error: null }),
      runClaudeTurn: wrongTurnBridges.runClaudeTurn,
      observeMonitor: wrongTurnBridges.observeMonitor,
      observeUI: wrongTurnBridges.observeUI,
    })
    const hookOnlyTask = wrongTurnDriver.createDefaultTasks().filter(t => t.taskKind === CLAUDE_TASK_KINDS.HOOK_LIFECYCLE)
    const wrongTurnRes = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks: hookOnlyTask,
        drivers: { claude: wrongTurnDriver },
      },
      { verifyPackage, launchIsolatedInstance, probeTool: (_h, opts) => wrongTurnDriver.probe(opts) },
    )
    assert.equal(wrongTurnRes.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.ok(wrongTurnRes.report.items[0].correlation.mismatches.some(m => m.code === 'turn_id_mismatch'))

    // 4. Concurrent approval regression (duplicate notification + extra session) -> functional_failure
    const badApprovalBridges = createControllableClaudeBridges({
      duplicateApprovalSession: true,
      duplicateApprovalNotification: true,
    })
    const badApprovalDriver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42\n', stderr: '', error: null }),
      runClaudeTurn: badApprovalBridges.runClaudeTurn,
      observeMonitor: badApprovalBridges.observeMonitor,
      observeUI: badApprovalBridges.observeUI,
    })
    const approvalTask = badApprovalDriver.createDefaultTasks().filter(
      t => t.taskKind === CLAUDE_TASK_KINDS.INTERACTIVE_CONCURRENT_APPROVALS,
    )
    const badApprovalRes = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks: approvalTask,
        drivers: { claude: badApprovalDriver },
      },
      { verifyPackage, launchIsolatedInstance, probeTool: (_h, opts) => badApprovalDriver.probe(opts) },
    )
    assert.equal(badApprovalRes.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.equal(badApprovalRes.report.items[0].evidence.approvalVerification.ok, false)

    // 5. Untrigerrable safe error -> environment_blocked (exitCode 4)
    const safeErrBridges = createControllableClaudeBridges({ safeErrorUnsupported: true })
    const safeErrDriver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42\n', stderr: '', error: null }),
      runClaudeTurn: safeErrBridges.runClaudeTurn,
      observeMonitor: safeErrBridges.observeMonitor,
      observeUI: safeErrBridges.observeUI,
    })
    const safeErrTask = safeErrDriver.createDefaultTasks().filter(t => t.taskKind === CLAUDE_TASK_KINDS.HOOK_SAFE_ERROR)
    const safeErrRes = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks: safeErrTask,
        drivers: { claude: safeErrDriver },
      },
      { verifyPackage, launchIsolatedInstance, probeTool: (_h, opts) => safeErrDriver.probe(opts) },
    )
    assert.equal(safeErrRes.exitCode, ACCEPTANCE_EXIT_CODES.ENVIRONMENT_BLOCKED)
    assert.equal(safeErrRes.report.items[0].status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)

    // 6. Budget exhaustion (maxInvocations: 1 across 2 tasks) -> first passes, second not_run
    const budgetBridges = createControllableClaudeBridges()
    const budgetDriver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42\n', stderr: '', error: null }),
      runClaudeTurn: budgetBridges.runClaudeTurn,
      observeMonitor: budgetBridges.observeMonitor,
      observeUI: budgetBridges.observeUI,
    })
    const twoTasks = budgetDriver.createDefaultTasks().slice(0, 2)
    const budgetRes = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks: twoTasks,
        drivers: { claude: budgetDriver },
        budget: { maxInvocations: 1, maxCostUsd: 1.0 },
      },
      { verifyPackage, launchIsolatedInstance, probeTool: (_h, opts) => budgetDriver.probe(opts) },
    )
    assert.equal(budgetRes.exitCode, ACCEPTANCE_EXIT_CODES.NOT_RUN)
    assert.equal(budgetRes.report.items[0].status, OUTCOME_STATES.PASSED)
    assert.equal(budgetRes.report.items[1].status, OUTCOME_STATES.NOT_RUN)
    assert.equal(budgetRes.report.budget.stoppedReason.code, 'max_invocations_exceeded')
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('runRealAcceptance distinguishes subagent top-level leak, monitor turnId mismatch, Hook masking scan, missing UI evidence, and environment-blocked bridge', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-claude-edge-'))
  try {
    const fakeHome = join(workDir, 'home')
    await mkdir(join(fakeHome, '.claude'), { recursive: true })
    await writeFile(join(fakeHome, '.claude/.credentials.json'), '{}', 'utf8')
    const { verifyPackage, launchIsolatedInstance } = await createFakeRunnerDeps(workDir)

    // 1. Subagent leaking top-level session -> functional_failure with subagentVerification.ok === false
    const subagentBridges = createControllableClaudeBridges({ leakSubagentTopLevel: true })
    const subagentDriver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42 (Claude Code)\n', stderr: '', error: null }),
      runClaudeTurn: subagentBridges.runClaudeTurn,
      observeMonitor: subagentBridges.observeMonitor,
      observeUI: subagentBridges.observeUI,
    })
    const subagentTask = subagentDriver.createDefaultTasks().filter(
      t => t.taskKind === CLAUDE_TASK_KINDS.INTERACTIVE_SUBAGENT_DELEGATION,
    )
    const subagentRes = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks: subagentTask,
        drivers: { claude: subagentDriver },
      },
      { verifyPackage, launchIsolatedInstance, probeTool: (_h, opts) => subagentDriver.probe(opts) },
    )
    assert.equal(subagentRes.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.equal(subagentRes.report.items[0].evidence.subagentVerification.ok, false)
    assert.ok(
      subagentRes.report.items[0].evidence.subagentVerification.problems.some(
        p => p.code === 'subagent_leaked_top_level_session',
      ),
    )

    // 2. Monitor turnId mismatch -> functional_failure with turn_id_mismatch
    const monitorMismatchBridges = createControllableClaudeBridges({ wrongMonitorTurnId: true })
    const monitorMismatchDriver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42 (Claude Code)\n', stderr: '', error: null }),
      runClaudeTurn: monitorMismatchBridges.runClaudeTurn,
      observeMonitor: monitorMismatchBridges.observeMonitor,
      observeUI: monitorMismatchBridges.observeUI,
    })
    const hookTask = monitorMismatchDriver.createDefaultTasks().filter(
      t => t.taskKind === CLAUDE_TASK_KINDS.HOOK_LIFECYCLE,
    )
    const monitorMismatchRes = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks: hookTask,
        drivers: { claude: monitorMismatchDriver },
      },
      { verifyPackage, launchIsolatedInstance, probeTool: (_h, opts) => monitorMismatchDriver.probe(opts) },
    )
    assert.equal(monitorMismatchRes.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.ok(monitorMismatchRes.report.items[0].correlation.mismatches.some(m => m.code === 'turn_id_mismatch'))

    // 3. Hook observing scan_lifecycle task while independent_scan is missing -> functional_failure (hookMaskedScan)
    const scanMaskBridges = createControllableClaudeBridges()
    const scanMaskDriver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42 (Claude Code)\n', stderr: '', error: null }),
      runClaudeTurn: scanMaskBridges.runClaudeTurn,
      observeMonitor: async ({ sessionId, turnId, projectDir }) => ({
        hook: {
          frameCount: 3,
          toolSignal: {
            harness: 'claude',
            entryKind: 'hook',
            sessionId,
            turnId,
            eventType: 'Stop',
            state: 'completed',
            projectPath: projectDir,
            timestamp: Date.now(),
          },
          monitorSession: {
            harness: 'claude',
            sourceKind: 'hook',
            entryKind: 'hook',
            sessionId,
            turnId,
            state: 'completed',
            projectPath: projectDir,
            observedAt: Date.now() + 5,
          },
        },
        independent_scan: null,
      }),
      observeUI: scanMaskBridges.observeUI,
    })
    const scanTask = scanMaskDriver.createDefaultTasks().filter(
      t => t.taskKind === CLAUDE_TASK_KINDS.SCAN_LIFECYCLE,
    )
    const scanMaskRes = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks: scanTask,
        drivers: { claude: scanMaskDriver },
      },
      { verifyPackage, launchIsolatedInstance, probeTool: (_h, opts) => scanMaskDriver.probe(opts) },
    )
    assert.equal(scanMaskRes.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.equal(scanMaskRes.report.items[0].evidence.entryVerification.code, 'missing_scan_evidence')
    assert.equal(scanMaskRes.report.items[0].evidence.entryVerification.hookMaskedScan, true)

    // 4. Missing UI evidence -> functional_failure with missing_ui_state
    const missingUiBridges = createControllableClaudeBridges()
    const missingUiDriver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42 (Claude Code)\n', stderr: '', error: null }),
      runClaudeTurn: missingUiBridges.runClaudeTurn,
      observeMonitor: missingUiBridges.observeMonitor,
      observeUI: async () => null,
    })
    const missingUiRes = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks: hookTask,
        drivers: { claude: missingUiDriver },
      },
      { verifyPackage, launchIsolatedInstance, probeTool: (_h, opts) => missingUiDriver.probe(opts) },
    )
    assert.equal(missingUiRes.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.ok(missingUiRes.report.items[0].correlation.mismatches.some(m => m.code === 'missing_ui_state'))

    // 5. Missing runClaudeTurn bridge -> environment_blocked (exitCode 4) with 0 invocations
    const noBridgeDriver = createClaudeCodeAcceptanceDriver({
      exec: () => ({ status: 0, stdout: '2.1.42 (Claude Code)\n', stderr: '', error: null }),
    })
    const noBridgeRes = await runRealAcceptance(
      {
        zipPath: join(workDir, 'AgentDeck-0.2.2.zip'),
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: { PATH: '/usr/bin:/bin', HOME: fakeHome },
        homeDir: fakeHome,
        personalPathsToGuard: [],
        harnesses: ['claude'],
        tasks: hookTask,
        drivers: { claude: noBridgeDriver },
      },
      { verifyPackage, launchIsolatedInstance, probeTool: (_h, opts) => noBridgeDriver.probe(opts) },
    )
    assert.equal(noBridgeRes.exitCode, ACCEPTANCE_EXIT_CODES.ENVIRONMENT_BLOCKED)
    assert.equal(noBridgeRes.report.items[0].status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(noBridgeRes.report.items[0].invocations, 0)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})
