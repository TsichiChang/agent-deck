import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { chmod, lstat, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  ACCEPTANCE_EXIT_CODES,
  LOCAL_SAFE_HARNESS,
  OUTCOME_STATES,
  REAL_MODEL_DISALLOWED_ENV_KEY,
  correlateTurnEvidence,
  createBudgetGuard,
  evaluateRealModelAuthorization,
  renderAcceptanceHtmlReport,
  runRealAcceptance,
  sanitizeAcceptanceReport,
} from '../../scripts/testing/real-acceptance-runner.mjs'
import { REQUIRED_MONITOR_FILES } from '../../scripts/testing/release-package-verifier.mjs'
import { runUnifiedTests } from '../../scripts/testing/runner.mjs'

const realAcceptanceCliPath = fileURLToPath(
  new URL('../../scripts/testing/run-real-acceptance.mjs', import.meta.url),
)

test('evaluateRealModelAuthorization blocks real model calls unless explicit release-acceptance opt-in is granted', () => {
  const defaultDenied = evaluateRealModelAuthorization({}, {})
  assert.equal(defaultDenied.authorized, false)
  assert.equal(defaultDenied.code, 'missing_explicit_entrypoint')

  const noOptInFlag = evaluateRealModelAuthorization(
    { explicitReleaseAcceptance: true, allowRealModels: false },
    {},
  )
  assert.equal(noOptInFlag.authorized, false)
  assert.equal(noOptInFlag.code, 'missing_real_model_opt_in')

  const blockedByDailyEnv = evaluateRealModelAuthorization(
    { explicitReleaseAcceptance: true, allowRealModels: true },
    { [REAL_MODEL_DISALLOWED_ENV_KEY]: '1' },
  )
  assert.equal(blockedByDailyEnv.authorized, false)
  assert.equal(blockedByDailyEnv.code, 'blocked_in_daily_test_or_ci')

  const blockedByPrCiEnv = evaluateRealModelAuthorization(
    { explicitReleaseAcceptance: true, allowRealModels: true },
    { CI: 'true', GITHUB_EVENT_NAME: 'pull_request' },
  )
  assert.equal(blockedByPrCiEnv.authorized, false)
  assert.equal(blockedByPrCiEnv.code, 'blocked_in_daily_test_or_ci')

  const blockedByAllLayersEnv = evaluateRealModelAuthorization(
    { explicitReleaseAcceptance: true, allowRealModels: true },
    { AGENTDECK_ALL_LAYERS: '1' },
  )
  assert.equal(blockedByAllLayersEnv.authorized, false)
  assert.equal(blockedByAllLayersEnv.code, 'blocked_in_daily_test_or_ci')

  const allowed = evaluateRealModelAuthorization(
    { explicitReleaseAcceptance: true, allowRealModels: true },
    {},
  )
  assert.equal(allowed.authorized, true)
  assert.equal(allowed.code, null)

  assert.deepEqual(Object.values(OUTCOME_STATES).sort(), [
    'environment_blocked',
    'functional_failure',
    'not_run',
    'passed',
  ])
})

test('daily unified test runner enforces AGENTDECK_DISALLOW_REAL_MODELS=1 and never triggers real model calls', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-daily-guard-'))
  try {
    const suiteDir = join(workDir, 'suite')
    await mkdir(suiteDir, { recursive: true })
    const probePath = join(workDir, 'env-probe.json')
    await writeFile(
      join(suiteDir, 'guard.test.mjs'),
      `import { writeFileSync } from 'node:fs'
import { test } from 'node:test'
test('daily suite sees real models disallowed', () => {
  writeFileSync(${JSON.stringify(probePath)}, JSON.stringify({
    disallow: process.env[${JSON.stringify(REAL_MODEL_DISALLOWED_ENV_KEY)}] ?? null,
  }))
})
`,
      'utf8',
    )

    const result = await runUnifiedTests({
      cwd: workDir,
      suites: ['node:guard'],
      nodeSuites: [{ id: 'node:guard', target: 'suite' }],
      manifestOut: null,
      runOut: null,
      htmlOut: null,
      quiet: true,
    })

    assert.equal(result.exitCode, 0)
    const observed = JSON.parse(await readFile(probePath, 'utf8'))
    assert.equal(observed.disallow, '1')
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

function makeValidTurnEvidence(overrides = {}) {
  const projectDir = overrides.projectDir ?? '/tmp/ad-accept-proj-1'
  const base = {
    toolSignal: {
      harness: 'claude',
      entryKind: 'hook',
      sessionId: 'sess-turn-1',
      turnId: 'turn-001',
      eventType: 'turn.completed',
      state: 'completed',
      projectPath: projectDir,
      timestamp: 1700000001000,
    },
    monitorSession: {
      harness: 'claude',
      sourceKind: 'hook',
      sessionId: 'sess-turn-1',
      turnId: 'turn-001',
      state: 'completed',
      projectPath: projectDir,
      observedAt: 1700000001200,
    },
    uiState: {
      sessionId: 'sess-turn-1',
      turnId: 'turn-001',
      visible: true,
      status: 'pending_review',
      badge: 'pending_review',
      observedAt: 1700000001400,
    },
    taskResult: {
      sessionId: 'sess-turn-1',
      turnId: 'turn-001',
      verified: true,
      outcome: 'completed',
      projectPath: projectDir,
      artifacts: [join(projectDir, 'output.txt')],
    },
  }
  return {
    toolSignal: overrides.toolSignal === null ? null : { ...base.toolSignal, ...(overrides.toolSignal ?? {}) },
    monitorSession: overrides.monitorSession === null ? null : { ...base.monitorSession, ...(overrides.monitorSession ?? {}) },
    uiState: overrides.uiState === null ? null : { ...base.uiState, ...(overrides.uiState ?? {}) },
    taskResult: overrides.taskResult === null ? null : { ...base.taskResult, ...(overrides.taskResult ?? {}) },
  }
}

test('correlateTurnEvidence passes only when all 4 pillars correlate on same session, turn, entry, project, UI state, and verified result', () => {
  const expectation = {
    harness: 'claude',
    entryKind: 'hook',
    expectedMonitorState: 'completed',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
    projectDir: '/tmp/ad-accept-proj-1',
    taskStartedAtMs: 1700000000000,
  }

  const ok = correlateTurnEvidence(makeValidTurnEvidence(), expectation)
  assert.equal(ok.matched, true)
  assert.equal(ok.status, OUTCOME_STATES.PASSED)
  assert.equal(ok.sessionId, 'sess-turn-1')
  assert.equal(ok.turnId, 'turn-001')
  assert.deepEqual(ok.mismatches, [])
})

test('correlateTurnEvidence rejects wrong session, wrong/missing turn, process-launch-only, card-only, entry mismatch, stale evidence, and missing task result as functional_failure', () => {
  const expectation = {
    harness: 'claude',
    entryKind: 'hook',
    expectedMonitorState: 'completed',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
    projectDir: '/tmp/ad-accept-proj-1',
    taskStartedAtMs: 1700000000000,
  }

  const wrongSession = correlateTurnEvidence(
    makeValidTurnEvidence({ monitorSession: { sessionId: 'sess-other-daily' } }),
    expectation,
  )
  assert.equal(wrongSession.matched, false)
  assert.equal(wrongSession.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(wrongSession.mismatches.some(m => m.code === 'session_id_mismatch'))

  const wrongTurn = correlateTurnEvidence(
    makeValidTurnEvidence({ uiState: { turnId: 'turn-previous' } }),
    expectation,
  )
  assert.equal(wrongTurn.matched, false)
  assert.equal(wrongTurn.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(wrongTurn.mismatches.some(m => m.code === 'turn_id_mismatch'))

  const missingTurn = correlateTurnEvidence(
    makeValidTurnEvidence({ monitorSession: { turnId: '' } }),
    expectation,
  )
  assert.equal(missingTurn.matched, false)
  assert.equal(missingTurn.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(missingTurn.mismatches.some(m => m.code === 'missing_turn_id'))

  const processOnly = correlateTurnEvidence(
    makeValidTurnEvidence({
      toolSignal: { eventType: 'process.started', state: 'process_only', processOnly: true },
      monitorSession: { state: 'process_only', processOnly: true },
    }),
    expectation,
  )
  assert.equal(processOnly.matched, false)
  assert.equal(processOnly.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(processOnly.mismatches.some(m => m.code === 'process_launch_only'))

  const cardOnly = correlateTurnEvidence(
    makeValidTurnEvidence({ uiState: { cardAppearedOnly: true, status: 'working' } }),
    expectation,
  )
  assert.equal(cardOnly.matched, false)
  assert.equal(cardOnly.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(cardOnly.mismatches.some(m => m.code === 'card_appeared_only' || m.code === 'ui_state_mismatch'))

  const scanMasqueradingAsHook = correlateTurnEvidence(
    makeValidTurnEvidence({ monitorSession: { sourceKind: 'scan' } }),
    expectation,
  )
  assert.equal(scanMasqueradingAsHook.matched, false)
  assert.equal(scanMasqueradingAsHook.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(scanMasqueradingAsHook.mismatches.some(m => m.code === 'entry_kind_mismatch'))

  const missingUi = correlateTurnEvidence(
    makeValidTurnEvidence({ uiState: null }),
    expectation,
  )
  assert.equal(missingUi.matched, false)
  assert.equal(missingUi.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(missingUi.mismatches.some(m => m.code === 'missing_ui_state'))

  const unverifiedResult = correlateTurnEvidence(
    makeValidTurnEvidence({ taskResult: { verified: false, artifacts: [] } }),
    expectation,
  )
  assert.equal(unverifiedResult.matched, false)
  assert.equal(unverifiedResult.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(unverifiedResult.mismatches.some(m => m.code === 'task_result_unverified'))

  const escapedArtifact = correlateTurnEvidence(
    makeValidTurnEvidence({ taskResult: { artifacts: ['/Users/alice/Documents/secret.txt'] } }),
    expectation,
  )
  assert.equal(escapedArtifact.matched, false)
  assert.equal(escapedArtifact.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(escapedArtifact.mismatches.some(m => m.code === 'artifact_outside_temp_project'))

  const staleSession = correlateTurnEvidence(
    makeValidTurnEvidence({ monitorSession: { observedAt: 1699999990000 } }),
    expectation,
  )
  assert.equal(staleSession.matched, false)
  assert.equal(staleSession.status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.ok(staleSession.mismatches.some(m => m.code === 'stale_evidence'))
})

test('createBudgetGuard enforces task scope, invocation count, cost, duration, and abort signal limits', () => {
  let fakeNow = 1000
  const controller = new AbortController()
  const guard = createBudgetGuard({
    allowedTasks: ['safe-roundtrip', 'cancel-turn'],
    allowedHarnesses: ['claude', 'local-safe'],
    maxInvocations: 2,
    maxCostUsd: 0.25,
    maxDurationMs: 5000,
    perTaskTimeoutMs: 2000,
    signal: controller.signal,
    now: () => fakeNow,
  })

  const outOfScopeTask = guard.checkBeforeTask({ id: 'delete-repo', harness: 'claude', estimatedCostUsd: 0.01 })
  assert.equal(outOfScopeTask.allowed, false)
  assert.equal(outOfScopeTask.code, 'task_out_of_scope')

  const outOfScopeHarness = guard.checkBeforeTask({ id: 'safe-roundtrip', harness: 'codex', estimatedCostUsd: 0.01 })
  assert.equal(outOfScopeHarness.allowed, false)
  assert.equal(outOfScopeHarness.code, 'harness_out_of_scope')

  const okFirst = guard.checkBeforeTask({ id: 'safe-roundtrip', harness: 'claude', estimatedCostUsd: 0.1 })
  assert.equal(okFirst.allowed, true)
  const afterFirst = guard.recordUsage({ invocations: 1, costUsd: 0.15 })
  assert.equal(afterFirst.exceeded, false)

  const overEstimatedCost = guard.checkBeforeTask({ id: 'cancel-turn', harness: 'claude', estimatedCostUsd: 0.2 })
  assert.equal(overEstimatedCost.allowed, false)
  assert.equal(overEstimatedCost.code, 'max_cost_exceeded')

  const okSecond = guard.checkBeforeTask({ id: 'cancel-turn', harness: 'claude', estimatedCostUsd: 0.05 })
  assert.equal(okSecond.allowed, true)
  guard.recordUsage({ invocations: 1, costUsd: 0.05 })

  const overInvocations = guard.checkBeforeTask({ id: 'safe-roundtrip', harness: 'claude', estimatedCostUsd: 0 })
  assert.equal(overInvocations.allowed, false)
  assert.equal(overInvocations.code, 'max_invocations_exceeded')

  fakeNow = 7000
  const overDuration = guard.checkBeforeTask({ id: 'safe-roundtrip', harness: 'claude', estimatedCostUsd: 0 })
  assert.equal(overDuration.allowed, false)
  assert.equal(overDuration.code, 'max_duration_exceeded')

  controller.abort(new Error('user pressed Ctrl+C'))
  const aborted = guard.checkBeforeTask({ id: 'safe-roundtrip', harness: 'claude', estimatedCostUsd: 0 })
  assert.equal(aborted.allowed, false)
  assert.equal(aborted.code, 'manual_abort')
})

test('sanitizeAcceptanceReport and renderAcceptanceHtmlReport strip credentials, personal paths, and raw session transcripts', () => {
  const rawReport = {
    schemaVersion: 1,
    kind: 'real-acceptance',
    releaseRunId: 'gh-run-12345',
    taskId: 'acceptance-001',
    overallStatus: OUTCOME_STATES.FUNCTIONAL_FAILURE,
    candidate: {
      commit: '5fbffe6',
      version: '0.2.1',
      build: '233',
      zipSha256: 'a'.repeat(64),
      source: 'github-actions-run:12345',
    },
    toolVersions: { claude: '1.2.3' },
    budget: {
      limits: { maxInvocations: 3, maxCostUsd: 0.5, maxDurationMs: 60000 },
      usage: { invocations: 1, costUsd: 0.02, durationMs: 420 },
      stoppedReason: null,
    },
    summary: { total: 4, passed: 1, functional_failure: 1, environment_blocked: 1, not_run: 1 },
    items: [
      {
        id: 'claude-hook',
        harness: 'claude',
        entryKind: 'hook',
        status: OUTCOME_STATES.FUNCTIONAL_FAILURE,
        reason: 'Auth header Authorization: Bearer superSecretBearerToken999 failed at /Users/example-dev/Repos/agent-deck/secret with sk-proj-ABC1234567890XYZ',
        evidence: {
          prompt: 'PRIVATE_USER_PROMPT_DO_NOT_LEAK',
          messages: [{ role: 'user', content: 'SECRET_CONVERSATION_MESSAGE' }],
          rawSession: { transcript: 'SECRET_TRANSCRIPT_BODY' },
          apiKey: 'ghp_1234567890abcdefghij1234567890abcd',
          cookie: 'sessionid=ultraSecretCookieValue',
          log: 'SESSION_TRANSCRIPT_BEGIN\nTOP_SECRET_LINE\nSESSION_TRANSCRIPT_END\nPath: /Users/alice/.codex/auth.json',
        },
      },
    ],
  }

  const sanitized = sanitizeAcceptanceReport(rawReport, {
    cwd: '/Users/example-dev/Repos/agent-deck',
    homeDir: '/Users/example-dev',
  })
  const jsonText = JSON.stringify(sanitized)
  const htmlText = renderAcceptanceHtmlReport(sanitized)

  for (const output of [jsonText, htmlText]) {
    assert.equal(output.includes('superSecretBearerToken999'), false)
    assert.equal(output.includes('sk-proj-ABC1234567890XYZ'), false)
    assert.equal(output.includes('ghp_1234567890abcdefghij1234567890abcd'), false)
    assert.equal(output.includes('ultraSecretCookieValue'), false)
    assert.equal(output.includes('PRIVATE_USER_PROMPT_DO_NOT_LEAK'), false)
    assert.equal(output.includes('SECRET_CONVERSATION_MESSAGE'), false)
    assert.equal(output.includes('SECRET_TRANSCRIPT_BODY'), false)
    assert.equal(output.includes('TOP_SECRET_LINE'), false)
    assert.equal(output.includes('/Users/example-dev'), false)
    assert.equal(output.includes('/Users/alice'), false)
  }

  assert.equal(sanitized.redacted, true)
  assert.equal(sanitized.items[0].evidence.prompt, '<REDACTED_SESSION_PAYLOAD>')
  assert.equal(sanitized.items[0].evidence.messages, '<REDACTED_SESSION_PAYLOAD>')
  assert.equal(sanitized.items[0].evidence.apiKey, '<REDACTED>')
  assert.ok(htmlText.includes('functional_failure'))
  assert.ok(htmlText.includes('environment_blocked'))
  assert.ok(htmlText.includes('not_run'))
  assert.ok(htmlText.includes('passed'))
})

async function pathExists(p) {
  try {
    await lstat(p)
    return true
  } catch {
    return false
  }
}

function makeFakeVerifyResult(extractWorkDir, overrides = {}) {
  return {
    schemaVersion: 1,
    ok: true,
    failedStep: null,
    workDir: extractWorkDir,
    candidate: {
      commit: '5fbffe6',
      source: 'local-dry-run',
      expectedSource: 'local-dry-run',
      zipPath: join(extractWorkDir, 'AgentDeck.zip'),
      zipFilename: 'AgentDeck.zip',
      zipSizeBytes: 1234,
      zipSha256: 'b'.repeat(64),
      expectedSha256: 'b'.repeat(64),
      actualVersion: '0.2.1',
      actualBuild: '233',
      actualBundleId: 'org.agentdeck.t3control',
      bundledNodeVersion: '22.22.2',
      runnerNodeVersion: '22.22.2',
      ...(overrides.candidate ?? {}),
    },
    steps: [{ id: 'source_and_sha256', status: 'passed', message: 'ok' }],
    ...overrides,
  }
}

function makeFakeInstanceLauncher({ appBundlePath, failReason = null, onStop = null } = {}) {
  return async ({ appPath, profileDir, projectDir }) => {
    const resolvedBundle = appBundlePath ?? appPath
    const socketPath = join(profileDir, 'run', 'ingest.sock')
    await mkdir(join(profileDir, 'run'), { recursive: true, mode: 0o700 })
    await writeFile(socketPath, '', 'utf8')
    const identity = {
      schemaVersion: 1,
      runID: 'run-fixture-001',
      pid: process.pid,
      bundlePath: resolvedBundle,
      executablePath: join(resolvedBundle, 'Contents/MacOS/AgentDeck'),
      profileDirectory: profileDir,
      projectPath: projectDir,
      socketPath,
      monitorRuntimeDirectory: join(profileDir, 'agent-monitor'),
      monitorHomeDirectory: join(profileDir, 'home'),
      monitorChildPID: process.pid,
      monitorChildExecutablePath: join(resolvedBundle, 'Contents/Resources/agent-monitor/runtime/bin/node'),
      createdResources: {
        socketFile: socketPath,
        temporaryDirectories: [],
        instanceFile: join(profileDir, 'instance.json'),
      },
    }
    if (failReason) {
      return { ok: false, reason: failReason, identity, stop: async () => { onStop?.() } }
    }
    return {
      ok: true,
      identity,
      osExecutablePath: join(resolvedBundle, 'Contents/MacOS/AgentDeck'),
      monitorOsExecutablePath: join(resolvedBundle, 'Contents/Resources/agent-monitor/runtime/bin/node'),
      stop: async () => {
        onStop?.()
        await rm(socketPath, { force: true }).catch(() => {})
      },
    }
  }
}

test('runRealAcceptance preflight rejects bad candidate ZIP, unverified instance identity, and blocks unauthenticated tools before any task executes', async () => {
  const guardDir = await mkdtemp(join(tmpdir(), 'agentdeck-personal-guard-'))
  const personalFile = join(guardDir, 'preferences.json')
  await writeFile(personalFile, JSON.stringify({ daily: true }), 'utf8')

  let driverInvocations = 0
  const spyDriver = async () => {
    driverInvocations += 1
    throw new Error('driver must never be called when preflight rejects or blocks')
  }

  try {
    // 1. Bad candidate ZIP SHA-256 / source mismatch -> functional_failure, zero driver calls, cleaned up
    const badZipWork = await mkdtemp(join(tmpdir(), 'agentdeck-badzip-'))
    const badZipRes = await runRealAcceptance(
      {
        releaseRunId: 'rel-1',
        taskId: 'preflight-bad-zip',
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        harnesses: ['claude'],
        tasks: [{ id: 'claude-hook', harness: 'claude', entryKind: 'hook' }],
        drivers: { claude: spyDriver },
        personalPathsToGuard: [personalFile],
      },
      {
        verifyPackage: async () => makeFakeVerifyResult(badZipWork, {
          ok: false,
          failedStep: 'source_and_sha256',
          steps: [{ id: 'source_and_sha256', status: 'failed', message: 'SHA-256 mismatch' }],
        }),
      },
    )
    assert.equal(driverInvocations, 0)
    assert.equal(badZipRes.report.overallStatus, OUTCOME_STATES.FUNCTIONAL_FAILURE)
    assert.equal(badZipRes.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
    assert.equal(badZipRes.report.items[0].status, OUTCOME_STATES.NOT_RUN)
    assert.equal(await pathExists(badZipWork), false, 'extracted candidate dir must be cleaned up on preflight failure')
    assert.equal(badZipRes.report.cleanup.dailyDataUntouched, true)

    // 2. Unverified running instance (bundle path mismatch) -> functional_failure, stopped & cleaned up
    const badInstWork = await mkdtemp(join(tmpdir(), 'agentdeck-badinst-'))
    let stopped = false
    const badInstRes = await runRealAcceptance(
      {
        releaseRunId: 'rel-2',
        taskId: 'preflight-bad-inst',
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        harnesses: ['claude'],
        tasks: [{ id: 'claude-hook', harness: 'claude', entryKind: 'hook' }],
        drivers: { claude: spyDriver },
        personalPathsToGuard: [personalFile],
      },
      {
        verifyPackage: async () => makeFakeVerifyResult(badInstWork),
        launchIsolatedInstance: makeFakeInstanceLauncher({
          appBundlePath: '/Applications/AgentDeck.app', // wrong bundle origin!
          onStop: () => { stopped = true },
        }),
      },
    )
    assert.equal(driverInvocations, 0)
    assert.equal(stopped, true, 'mismatched instance must be stopped during cleanup')
    assert.equal(badInstRes.report.overallStatus, OUTCOME_STATES.FUNCTIONAL_FAILURE)
    assert.equal(badInstRes.report.preflight.checks.some(c => c.id === 'running_instance_verification' && c.status === 'failed'), true)
    assert.equal(await pathExists(badInstWork), false)

    // 3. Missing auth / unauthenticated tool -> environment_blocked, zero driver calls, cleaned up
    const noAuthWork = await mkdtemp(join(tmpdir(), 'agentdeck-noauth-'))
    let createdProjectDir = null
    const noAuthRes = await runRealAcceptance(
      {
        releaseRunId: 'rel-3',
        taskId: 'preflight-no-auth',
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        harnesses: ['claude'],
        tasks: [{ id: 'claude-hook', harness: 'claude', entryKind: 'hook' }],
        drivers: { claude: spyDriver },
        personalPathsToGuard: [personalFile],
      },
      {
        verifyPackage: async () => makeFakeVerifyResult(noAuthWork),
        launchIsolatedInstance: async args => {
          createdProjectDir = args.projectDir
          return makeFakeInstanceLauncher()(args)
        },
        probeTool: async harness => ({
          harness,
          available: true,
          authenticated: false,
          version: '1.0.9',
          reason: 'Claude Code CLI is not logged in',
        }),
      },
    )
    assert.equal(driverInvocations, 0)
    assert.equal(noAuthRes.report.overallStatus, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(noAuthRes.exitCode, ACCEPTANCE_EXIT_CODES.ENVIRONMENT_BLOCKED)
    assert.equal(noAuthRes.report.items[0].status, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    assert.equal(noAuthRes.report.toolVersions.claude, '1.0.9')
    assert.equal(await pathExists(noAuthWork), false)
    assert.equal(await pathExists(createdProjectDir), false)
    assert.equal(await pathExists(personalFile), true)
  } finally {
    await rm(guardDir, { recursive: true, force: true })
  }
})

test('runRealAcceptance enforces unauthorized block, out-of-scope task, maxInvocations, maxCostUsd, timeout, and AbortSignal with scoped cleanup', async () => {
  const guardDir = await mkdtemp(join(tmpdir(), 'agentdeck-budget-guard-'))
  const personalFile = join(guardDir, 'preferences.json')
  await writeFile(personalFile, JSON.stringify({ daily: true }), 'utf8')

  const okProbe = async harness => ({
    harness,
    available: true,
    authenticated: true,
    version: '2.0.0',
    reason: null,
  })

  const makePassingDriver = ({ costUsd = 0.01, delayMs = 0, onCall = null } = {}) => async ({ task, projectDir, signal }) => {
    onCall?.(task.id)
    if (delayMs > 0) {
      await new Promise((resolvePromise, rejectPromise) => {
        const timer = setTimeout(resolvePromise, delayMs)
        signal?.addEventListener('abort', () => {
          clearTimeout(timer)
          rejectPromise(signal.reason ?? new Error('aborted'))
        }, { once: true })
      })
    }
    const artifact = join(projectDir, `${task.id}.txt`)
    await writeFile(artifact, `ok:${task.id}`, 'utf8')
    const now = Date.now()
    return {
      invocations: 1,
      costUsd,
      evidence: {
        toolSignal: {
          harness: task.harness,
          entryKind: task.entryKind,
          sessionId: `sess-${task.id}`,
          turnId: `turn-${task.id}`,
          eventType: 'turn.completed',
          state: 'completed',
          projectPath: projectDir,
          timestamp: now,
        },
        monitorSession: {
          harness: task.harness,
          sourceKind: task.entryKind,
          sessionId: `sess-${task.id}`,
          turnId: `turn-${task.id}`,
          state: 'completed',
          projectPath: projectDir,
          observedAt: now + 10,
        },
        uiState: {
          sessionId: `sess-${task.id}`,
          turnId: `turn-${task.id}`,
          visible: true,
          status: 'pending_review',
          observedAt: now + 20,
        },
        taskResult: {
          sessionId: `sess-${task.id}`,
          turnId: `turn-${task.id}`,
          verified: true,
          outcome: 'completed',
          projectPath: projectDir,
          artifacts: [artifact],
        },
      },
    }
  }

  try {
    // 1. Unauthorized real-model invocation -> blocked before package extraction or running any task
    let unauthCalls = 0
    let unauthVerifyCalls = 0
    const unauthRes = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: false,
        allowRealModels: false,
        env: {},
        harnesses: ['claude'],
        tasks: [{ id: 'claude-hook', harness: 'claude', entryKind: 'hook', invokesRealModel: true }],
        drivers: { claude: makePassingDriver({ onCall: () => { unauthCalls += 1 } }) },
        personalPathsToGuard: [personalFile],
      },
      {
        verifyPackage: async () => {
          unauthVerifyCalls += 1
          throw new Error('must not verify/extract when unauthorized')
        },
        launchIsolatedInstance: makeFakeInstanceLauncher(),
        probeTool: okProbe,
      },
    )
    assert.equal(unauthCalls, 0)
    assert.equal(unauthVerifyCalls, 0)
    assert.equal(unauthRes.report.authorization.realModelInvocationsCount, 0)
    assert.equal(unauthRes.report.budget.stoppedReason.code, 'unauthorized_real_model_invocation')
    assert.equal(unauthRes.report.overallStatus, OUTCOME_STATES.NOT_RUN)
    assert.equal(unauthRes.report.cleanup.ok, true)
    assert.equal(unauthRes.report.cleanup.removedPaths.length >= 1, true)

    // 2. Out-of-scope task -> blocked before running
    let scopeCalls = 0
    let scopeVerifyCalls = 0
    const scopeRes = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        harnesses: ['claude'],
        budget: { allowedTasks: ['safe-only'] },
        tasks: [{ id: 'forbidden-task', harness: 'claude', entryKind: 'hook', invokesRealModel: true }],
        drivers: { claude: makePassingDriver({ onCall: () => { scopeCalls += 1 } }) },
        personalPathsToGuard: [personalFile],
      },
      {
        verifyPackage: async () => {
          scopeVerifyCalls += 1
          throw new Error('must not verify/extract when task is out of scope')
        },
        launchIsolatedInstance: makeFakeInstanceLauncher(),
        probeTool: okProbe,
      },
    )
    assert.equal(scopeCalls, 0)
    assert.equal(scopeVerifyCalls, 0)
    assert.equal(scopeRes.report.budget.stoppedReason.code, 'task_out_of_scope')
    assert.equal(scopeRes.report.items[0].status, OUTCOME_STATES.NOT_RUN)
    assert.equal(scopeRes.report.cleanup.ok, true)

    // 3. maxInvocations exceeded -> stops after first task, second stays not_run
    const invokedIds = []
    const invWork = await mkdtemp(join(tmpdir(), 'agentdeck-inv-'))
    const invRes = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        harnesses: ['claude'],
        budget: { allowedTasks: ['t1', 't2'], maxInvocations: 1, maxCostUsd: 1.0, maxDurationMs: 10000 },
        tasks: [
          { id: 't1', harness: 'claude', entryKind: 'hook', invokesRealModel: true },
          { id: 't2', harness: 'claude', entryKind: 'hook', invokesRealModel: true },
        ],
        drivers: { claude: makePassingDriver({ onCall: id => invokedIds.push(id) }) },
        personalPathsToGuard: [personalFile],
      },
      {
        verifyPackage: async () => makeFakeVerifyResult(invWork),
        launchIsolatedInstance: makeFakeInstanceLauncher(),
        probeTool: okProbe,
      },
    )
    assert.deepEqual(invokedIds, ['t1'])
    assert.equal(invRes.report.items[0].status, OUTCOME_STATES.PASSED)
    assert.equal(invRes.report.items[1].status, OUTCOME_STATES.NOT_RUN)
    assert.equal(invRes.report.budget.stoppedReason.code, 'max_invocations_exceeded')
    assert.equal(invRes.report.overallStatus, OUTCOME_STATES.NOT_RUN)
    assert.equal(await pathExists(invWork), false)

    // 4. maxCostUsd exceeded after task 1 actual cost -> task 2 blocked
    const costInvoked = []
    const costWork = await mkdtemp(join(tmpdir(), 'agentdeck-cost-'))
    const costRes = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        harnesses: ['claude'],
        budget: { allowedTasks: ['c1', 'c2'], maxInvocations: 5, maxCostUsd: 0.10, maxDurationMs: 10000 },
        tasks: [
          { id: 'c1', harness: 'claude', entryKind: 'hook', invokesRealModel: true, estimatedCostUsd: 0.05 },
          { id: 'c2', harness: 'claude', entryKind: 'hook', invokesRealModel: true, estimatedCostUsd: 0.02 },
        ],
        drivers: { claude: makePassingDriver({ costUsd: 0.12, onCall: id => costInvoked.push(id) }) },
        personalPathsToGuard: [personalFile],
      },
      {
        verifyPackage: async () => makeFakeVerifyResult(costWork),
        launchIsolatedInstance: makeFakeInstanceLauncher(),
        probeTool: okProbe,
      },
    )
    assert.deepEqual(costInvoked, ['c1'])
    assert.equal(costRes.report.items[1].status, OUTCOME_STATES.NOT_RUN)
    assert.equal(costRes.report.budget.stoppedReason.code, 'max_cost_exceeded')
    assert.equal(await pathExists(costWork), false)

    // 5. Per-task timeout -> terminates task, records task_timeout as functional_failure, cleans up
    const timeoutWork = await mkdtemp(join(tmpdir(), 'agentdeck-timeout-'))
    let timeoutProjectDir = null
    const timeoutRes = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        harnesses: ['claude'],
        budget: { allowedTasks: ['slow-task'], maxInvocations: 2, maxCostUsd: 1, maxDurationMs: 5000, perTaskTimeoutMs: 80 },
        tasks: [{ id: 'slow-task', harness: 'claude', entryKind: 'hook', invokesRealModel: true }],
        drivers: { claude: makePassingDriver({ delayMs: 2000 }) },
        personalPathsToGuard: [personalFile],
      },
      {
        verifyPackage: async () => makeFakeVerifyResult(timeoutWork),
        launchIsolatedInstance: async args => {
          timeoutProjectDir = args.projectDir
          return makeFakeInstanceLauncher()(args)
        },
        probeTool: okProbe,
      },
    )
    assert.equal(timeoutRes.report.items[0].status, OUTCOME_STATES.FUNCTIONAL_FAILURE)
    assert.equal(timeoutRes.report.items[0].stopReason.code, 'task_timeout')
    assert.equal(timeoutRes.report.overallStatus, OUTCOME_STATES.FUNCTIONAL_FAILURE)
    assert.equal(await pathExists(timeoutWork), false)
    assert.equal(await pathExists(timeoutProjectDir), false)

    // 6. AbortSignal interruption mid-task -> stops immediately, records manual_abort, cleans up run resources only
    const abortController = new AbortController()
    const abortWork = await mkdtemp(join(tmpdir(), 'agentdeck-abort-'))
    let abortProjectDir = null
    let instanceStoppedOnAbort = false
    setTimeout(() => abortController.abort(new Error('SIGINT received')), 60)
    const abortRes = await runRealAcceptance(
      {
        zipPath: '/tmp/fake.zip',
        explicitReleaseAcceptance: true,
        allowRealModels: true,
        env: {},
        signal: abortController.signal,
        harnesses: ['claude'],
        budget: { allowedTasks: ['abort-1', 'abort-2'], maxInvocations: 3, maxCostUsd: 1, maxDurationMs: 5000, perTaskTimeoutMs: 3000 },
        tasks: [
          { id: 'abort-1', harness: 'claude', entryKind: 'hook', invokesRealModel: true },
          { id: 'abort-2', harness: 'claude', entryKind: 'hook', invokesRealModel: true },
        ],
        drivers: { claude: makePassingDriver({ delayMs: 2000 }) },
        personalPathsToGuard: [personalFile],
      },
      {
        verifyPackage: async () => makeFakeVerifyResult(abortWork),
        launchIsolatedInstance: async args => {
          abortProjectDir = args.projectDir
          return makeFakeInstanceLauncher({ onStop: () => { instanceStoppedOnAbort = true } })(args)
        },
        probeTool: okProbe,
      },
    )
    assert.equal(abortRes.report.items[0].status, OUTCOME_STATES.NOT_RUN)
    assert.equal(abortRes.report.items[1].status, OUTCOME_STATES.NOT_RUN)
    assert.equal(abortRes.report.budget.stoppedReason.code, 'manual_abort')
    assert.equal(abortRes.report.overallStatus, OUTCOME_STATES.NOT_RUN)
    assert.equal(instanceStoppedOnAbort, true)
    assert.equal(await pathExists(abortWork), false)
    assert.equal(await pathExists(abortProjectDir), false)
    assert.equal(await pathExists(personalFile), true)
    assert.equal(abortRes.report.cleanup.dailyDataUntouched, true)
  } finally {
    await rm(guardDir, { recursive: true, force: true })
  }
})

const ACCEPT_FAKE_NODE_C = String.raw`
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#ifndef FAKE_NODE_VERSION
#define FAKE_NODE_VERSION "v22.22.2"
#endif

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int sig) { (void)sig; g_stop = 1; }

int main(int argc, char **argv) {
  if (argc >= 2 && strcmp(argv[1], "--version") == 0) {
    printf("%s\n", FAKE_NODE_VERSION);
    return 0;
  }
  if (argc >= 3 && strcmp(argv[2], "setup-rpc") == 0) {
    char buf[4096];
    while (read(STDIN_FILENO, buf, sizeof(buf)) > 0) {}
    printf("{\"ok\":true,\"harnesses\":[]}\n");
    return 0;
  }
  const char *sock_path = NULL;
  for (int i = 1; i + 1 < argc; i++) {
    if (strcmp(argv[i], "--socket") == 0) sock_path = argv[i + 1];
  }
  if (!sock_path) return 2;

  signal(SIGTERM, on_sig);
  signal(SIGINT, on_sig);

  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return 3;
  struct sockaddr_un addr;
  memset(&addr, 0, sizeof(addr));
  addr.sun_family = AF_UNIX;
  if (strlen(sock_path) >= sizeof(addr.sun_path)) return 4;
  strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);
  unlink(sock_path);
  if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) return 5;
  chmod(sock_path, 0600);
  if (listen(fd, 8) != 0) return 6;

  while (!g_stop) {
    fd_set rfds;
    FD_ZERO(&rfds);
    FD_SET(fd, &rfds);
    struct timeval tv = { 0, 50000 };
    int rc = select(fd + 1, &rfds, NULL, NULL, &tv);
    if (rc > 0 && FD_ISSET(fd, &rfds)) {
      int cfd = accept(fd, NULL, NULL);
      if (cfd >= 0) {
        char buf[4096];
        while (read(cfd, buf, sizeof(buf)) > 0) {}
        close(cfd);
      }
    }
  }
  close(fd);
  unlink(sock_path);
  return 0;
}
`

const ACCEPT_FAKE_APP_C = String.raw`
#include <limits.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int sig) { (void)sig; g_stop = 1; }

static void parent_dir(char *path) {
  char *slash = strrchr(path, '/');
  if (slash && slash != path) *slash = '\0';
}

static void json_escape(FILE *f, const char *s) {
  fputc('"', f);
  for (; *s; s++) {
    if (*s == '"' || *s == '\\') fputc('\\', f);
    fputc(*s, f);
  }
  fputc('"', f);
}

int main(int argc, char **argv) {
  const char *profile_dir = NULL;
  const char *project_path = NULL;
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--profile") == 0 && i + 1 < argc) {
      profile_dir = argv[++i];
    } else if (strcmp(argv[i], "--project") == 0 && i + 1 < argc) {
      project_path = argv[++i];
    } else if (strncmp(argv[i], "--", 2) == 0) {
      fprintf(stderr, "Unknown option: %s\n", argv[i]);
      return 1;
    }
  }
  if (!profile_dir) return 0;

  char raw_exec[PATH_MAX];
  uint32_t size = sizeof(raw_exec);
  if (_NSGetExecutablePath(raw_exec, &size) != 0) return 10;
  char exec_path[PATH_MAX];
  if (!realpath(raw_exec, exec_path)) strncpy(exec_path, raw_exec, sizeof(exec_path) - 1);

  char bundle_path[PATH_MAX];
  strncpy(bundle_path, exec_path, sizeof(bundle_path) - 1);
  bundle_path[sizeof(bundle_path) - 1] = '\0';
  parent_dir(bundle_path);
  parent_dir(bundle_path);
  parent_dir(bundle_path);

  mkdir(profile_dir, 0700);
  char resolved_profile[PATH_MAX];
  if (!realpath(profile_dir, resolved_profile)) strncpy(resolved_profile, profile_dir, sizeof(resolved_profile) - 1);

  char home_dir[PATH_MAX];
  snprintf(home_dir, sizeof(home_dir), "%s/home", resolved_profile);
  mkdir(home_dir, 0700);

  char monitor_dir[PATH_MAX];
  snprintf(monitor_dir, sizeof(monitor_dir), "%s/agent-monitor", resolved_profile);
  mkdir(monitor_dir, 0700);

  char host_script[PATH_MAX];
  snprintf(host_script, sizeof(host_script), "%s/agentdeck-monitor-host.mjs", monitor_dir);
  FILE *hf = fopen(host_script, "w");
  if (hf) { fputs("// synced host\n", hf); fclose(hf); }

  char run_dir[PATH_MAX];
  char sock_path[PATH_MAX];
  snprintf(run_dir, sizeof(run_dir), "/tmp/ad-accept-%d", (int)getpid());
  mkdir(run_dir, 0700);
  chmod(run_dir, 0700);
  snprintf(sock_path, sizeof(sock_path), "%s/ingest.sock", run_dir);

  char bundled_node[PATH_MAX];
  snprintf(bundled_node, sizeof(bundled_node), "%s/Contents/Resources/agent-monitor/runtime/bin/node", bundle_path);

  pid_t child_pid = fork();
  if (child_pid == 0) {
    char *child_argv[] = { bundled_node, host_script, (char *)"daemon", (char *)"--socket", sock_path, NULL };
    execv(bundled_node, child_argv);
    _exit(127);
  }

  char instance_path[PATH_MAX];
  snprintf(instance_path, sizeof(instance_path), "%s/instance.json", resolved_profile);
  char tmp_instance[PATH_MAX];
  snprintf(tmp_instance, sizeof(tmp_instance), "%s/instance.json.tmp", resolved_profile);

  FILE *f = fopen(tmp_instance, "w");
  if (!f) return 11;
  fprintf(f, "{\n");
  fprintf(f, "  \"schemaVersion\": 1,\n");
  fprintf(f, "  \"runID\": \"accept-run-%d\",\n", (int)getpid());
  fprintf(f, "  \"pid\": %d,\n", (int)getpid());
  fprintf(f, "  \"processStartTimestamp\": %ld,\n", (long)time(NULL));
  fprintf(f, "  \"bundlePath\": "); json_escape(f, bundle_path); fprintf(f, ",\n");
  fprintf(f, "  \"executablePath\": "); json_escape(f, exec_path); fprintf(f, ",\n");
  fprintf(f, "  \"profileDirectory\": "); json_escape(f, resolved_profile); fprintf(f, ",\n");
  if (project_path) {
    fprintf(f, "  \"projectPath\": "); json_escape(f, project_path); fprintf(f, ",\n");
  }
  fprintf(f, "  \"socketPath\": "); json_escape(f, sock_path); fprintf(f, ",\n");
  fprintf(f, "  \"monitorRuntimeDirectory\": "); json_escape(f, monitor_dir); fprintf(f, ",\n");
  fprintf(f, "  \"monitorHomeDirectory\": "); json_escape(f, home_dir); fprintf(f, ",\n");
  fprintf(f, "  \"userDefaultsSuiteName\": \"org.agentdeck.profile.accept-%d\",\n", (int)getpid());
  fprintf(f, "  \"monitorChildPID\": %d,\n", (int)child_pid);
  fprintf(f, "  \"monitorChildExecutablePath\": "); json_escape(f, bundled_node); fprintf(f, ",\n");
  fprintf(f, "  \"createdResources\": {\n");
  fprintf(f, "    \"socketFile\": "); json_escape(f, sock_path); fprintf(f, ",\n");
  fprintf(f, "    \"temporaryDirectories\": ["); json_escape(f, run_dir); fprintf(f, "],\n");
  fprintf(f, "    \"instanceFile\": "); json_escape(f, instance_path); fprintf(f, "\n");
  fprintf(f, "  },\n");
  fprintf(f, "  \"startedAt\": \"2027-01-01T00:00:00Z\"\n");
  fprintf(f, "}\n");
  fclose(f);
  rename(tmp_instance, instance_path);

  signal(SIGTERM, on_sig);
  signal(SIGINT, on_sig);
  while (!g_stop) usleep(20000);

  if (child_pid > 0) {
    kill(child_pid, SIGTERM);
    waitpid(child_pid, NULL, 0);
  }
  unlink(sock_path);
  rmdir(run_dir);
  unlink(instance_path);
  return 0;
}
`

async function buildSignedCandidateZipFixture(baseDir) {
  const buildDir = join(baseDir, 'fixture-build')
  const appDir = join(buildDir, 'AgentDeck.app')
  const contentsDir = join(appDir, 'Contents')
  const macosDir = join(contentsDir, 'MacOS')
  const resourcesDir = join(contentsDir, 'Resources')
  const monitorDir = join(resourcesDir, 'agent-monitor')
  const nodeDir = join(monitorDir, 'runtime/bin')

  await mkdir(macosDir, { recursive: true })
  await mkdir(nodeDir, { recursive: true })

  const appSrc = join(buildDir, 'app.c')
  const nodeSrc = join(buildDir, 'node.c')
  const appOut = join(macosDir, 'AgentDeck')
  const nodeOut = join(nodeDir, 'node')
  await writeFile(appSrc, ACCEPT_FAKE_APP_C, 'utf8')
  await writeFile(nodeSrc, ACCEPT_FAKE_NODE_C, 'utf8')

  const ccApp = spawnSync('/usr/bin/cc', ['-O1', appSrc, '-o', appOut], { encoding: 'utf8' })
  assert.equal(ccApp.status, 0, `cc app failed: ${ccApp.stderr}`)
  const ccNode = spawnSync('/usr/bin/cc', ['-O1', `-DFAKE_NODE_VERSION="${process.version}"`, nodeSrc, '-o', nodeOut], { encoding: 'utf8' })
  assert.equal(ccNode.status, 0, `cc node failed: ${ccNode.stderr}`)
  await chmod(appOut, 0o755)
  await chmod(nodeOut, 0o755)

  const plist = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>AgentDeck</string>
  <key>CFBundleIconFile</key><string>AgentDeck.icns</string>
  <key>CFBundleIdentifier</key><string>org.agentdeck.t3control</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.8.0</string>
  <key>CFBundleVersion</key><string>300</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
`
  await writeFile(join(contentsDir, 'Info.plist'), plist, 'utf8')
  await writeFile(join(resourcesDir, 'AgentDeck.icns'), Buffer.from('icns-fixture'))

  for (const rel of REQUIRED_MONITOR_FILES) {
    const full = join(monitorDir, rel)
    await mkdir(dirname(full), { recursive: true })
    await writeFile(full, `// fixture ${rel}\n`, 'utf8')
    if (rel === 'agentdeck-monitor-host.mjs' || rel === 'bin/agent-monitor.js') {
      await chmod(full, 0o755)
    }
  }

  const signNode = spawnSync('/usr/bin/codesign', ['--force', '--sign', '-', nodeOut], { encoding: 'utf8' })
  assert.equal(signNode.status, 0, `codesign node failed: ${signNode.stderr}`)
  const signApp = spawnSync('/usr/bin/codesign', ['--force', '--deep', '--sign', '-', appDir], { encoding: 'utf8' })
  assert.equal(signApp.status, 0, `codesign app failed: ${signApp.stderr}`)

  const zipPath = join(baseDir, 'AgentDeck-v0.8.0-macos-arm64.zip')
  const zipRes = spawnSync('/usr/bin/ditto', ['-c', '-k', '--sequesterRsrc', '--keepParent', appDir, zipPath], { encoding: 'utf8' })
  assert.equal(zipRes.status, 0, `ditto zip failed: ${zipRes.stderr}`)

  const sha256 = createHash('sha256').update(await readFile(zipPath)).digest('hex')
  const shaFile = join(baseDir, 'SHA256SUMS.txt')
  await writeFile(shaFile, `${sha256}  AgentDeck-v0.8.0-macos-arm64.zip\n`, 'utf8')
  return { zipPath, shaFile, sha256 }
}

test('end-to-end local bounded safe-task run verifies real signed ZIP, isolated process/socket, 4-way correlation, sanitized reports, and scoped cleanup without touching personal files', async () => {
  const fixtureDir = await mkdtemp(join(tmpdir(), 'agentdeck-e2e-accept-'))
  const dailyDir = join(fixtureDir, 'simulated-daily-home')
  const dailyPrefs = join(dailyDir, 'preferences.json')
  const reportOut = join(fixtureDir, 'out', 'acceptance-report.json')
  const htmlOut = join(fixtureDir, 'out', 'acceptance-report.html')
  await mkdir(dailyDir, { recursive: true })
  await writeFile(dailyPrefs, JSON.stringify({ dailyUserSetting: 'preserve-me' }), 'utf8')

  try {
    const { zipPath, shaFile, sha256 } = await buildSignedCandidateZipFixture(fixtureDir)

    const result = await runRealAcceptance({
      releaseRunId: 'gh-release-2027-01',
      taskId: 'local-safe-e2e',
      zipPath,
      sha256File: shaFile,
      commit: '5fbffe6705babdd49e63a4aea18387cd741df3c3',
      source: 'local-dry-run',
      expectedSource: 'local-dry-run',
      expectedVersion: '0.8.0',
      expectedBuild: '300',
      explicitReleaseAcceptance: true,
      allowRealModels: false,
      harnesses: [LOCAL_SAFE_HARNESS],
      budget: {
        allowedTasks: ['safe-roundtrip'],
        maxInvocations: 1,
        maxCostUsd: 0,
        maxDurationMs: 20000,
        perTaskTimeoutMs: 10000,
      },
      tasks: [
        {
          id: 'safe-roundtrip',
          harness: LOCAL_SAFE_HARNESS,
          entryKind: 'hook',
          invokesRealModel: false,
          expectedMonitorState: 'completed',
          expectedUiStatus: 'pending_review',
          expectedOutcome: 'completed',
        },
      ],
      personalPathsToGuard: [dailyPrefs],
      reportOut,
      htmlOut,
    })

    assert.equal(result.exitCode, ACCEPTANCE_EXIT_CODES.PASSED)
    assert.equal(result.report.overallStatus, OUTCOME_STATES.PASSED)
    assert.equal(result.report.authorization.realModelInvocationsCount, 0)
    assert.equal(result.report.candidate.zipSha256, sha256)
    assert.equal(result.report.candidate.version, '0.8.0')
    assert.equal(result.report.candidate.build, '300')
    assert.equal(result.report.candidate.commit, '5fbffe6705babdd49e63a4aea18387cd741df3c3')
    assert.equal(result.report.items[0].status, OUTCOME_STATES.PASSED)
    assert.equal(result.report.items[0].correlation.matched, true)
    assert.equal(result.report.cleanup.ok, true)
    assert.equal(result.report.cleanup.dailyDataUntouched, true)
    assert.deepEqual(result.report.cleanup.leftoverPids, [])
    assert.deepEqual(result.report.cleanup.leftoverPaths, [])

    // Verify isolated processes are dead and socket was removed
    const launchedPid = result.report.instance.pid
    const monitorPid = result.report.instance.monitorChildPID
    assert.ok(Number.isInteger(launchedPid) && launchedPid > 0)
    assert.throws(() => process.kill(launchedPid, 0))
    if (monitorPid) {
      assert.throws(() => process.kill(monitorPid, 0))
    }

    // Verify daily file untouched
    assert.equal(await readFile(dailyPrefs, 'utf8'), JSON.stringify({ dailyUserSetting: 'preserve-me' }))

    // Verify written JSON & HTML reports exist and contain zero personal /Users/ paths
    const writtenJson = await readFile(reportOut, 'utf8')
    const writtenHtml = await readFile(htmlOut, 'utf8')
    assert.equal(writtenJson.includes('/Users/'), false)
    assert.equal(writtenHtml.includes('/Users/'), false)
    assert.ok(writtenHtml.includes(sha256))
  } finally {
    await rm(fixtureDir, { recursive: true, force: true })
  }
})

test('run-real-acceptance CLI enforces --help, invalid args, unauthorized real-model rejection, and --safe-self-check execution', async () => {
  const fixtureDir = await mkdtemp(join(tmpdir(), 'agentdeck-cli-accept-'))
  try {
    const helpRes = spawnSync(process.execPath, [realAcceptanceCliPath, '--help'], { encoding: 'utf8' })
    assert.equal(helpRes.status, 0)
    assert.match(helpRes.stdout, /--allow-real-models/)
    assert.match(helpRes.stdout, /--safe-self-check/)

    const badArgRes = spawnSync(process.execPath, [realAcceptanceCliPath, '--unknown-flag'], { encoding: 'utf8' })
    assert.equal(badArgRes.status, ACCEPTANCE_EXIT_CODES.INVALID_USAGE)

    const { zipPath, shaFile, sha256 } = await buildSignedCandidateZipFixture(fixtureDir)
    const reportOut = join(fixtureDir, 'cli-report.json')
    const htmlOut = join(fixtureDir, 'cli-report.html')

    // Attempting real harness without --allow-real-models is blocked (exit 3 / not_run, 0 real model calls)
    const unauthEnv = { ...process.env }
    delete unauthEnv.AGENTDECK_DISALLOW_REAL_MODELS
    delete unauthEnv.NODE_TEST_CONTEXT
    const unauthCli = spawnSync(
      process.execPath,
      [
        realAcceptanceCliPath,
        '--zip', zipPath,
        '--sha256-file', shaFile,
        '--harness', 'claude',
        '--allowed-task', 'claude-hook',
        '--json',
      ],
      { encoding: 'utf8', env: unauthEnv },
    )
    assert.equal(unauthCli.status, ACCEPTANCE_EXIT_CODES.NOT_RUN)
    const unauthReport = JSON.parse(unauthCli.stdout)
    assert.equal(unauthReport.overallStatus, OUTCOME_STATES.NOT_RUN)
    assert.equal(unauthReport.budget.stoppedReason.code, 'unauthorized_real_model_invocation')
    assert.equal(unauthReport.authorization.realModelInvocationsCount, 0)

    // Safe zero-cost self-check runs end-to-end against real signed ZIP and exits 0
    const safeCli = spawnSync(
      process.execPath,
      [
        realAcceptanceCliPath,
        '--zip', zipPath,
        '--sha256-file', shaFile,
        '--commit', '5fbffe6',
        '--source', 'local-dry-run',
        '--expected-version', '0.8.0',
        '--expected-build', '300',
        '--release-run-id', 'cli-run-1',
        '--task-id', 'cli-task-1',
        '--safe-self-check',
        '--report-out', reportOut,
        '--html-out', htmlOut,
        '--json',
      ],
      { encoding: 'utf8', env: unauthEnv },
    )
    assert.equal(safeCli.status, ACCEPTANCE_EXIT_CODES.PASSED, `CLI stderr: ${safeCli.stderr}`)
    const safeReport = JSON.parse(safeCli.stdout)
    assert.equal(safeReport.overallStatus, OUTCOME_STATES.PASSED)
    assert.equal(safeReport.candidate.zipSha256, sha256)
    assert.equal(safeReport.authorization.realModelInvocationsCount, 0)
    assert.equal(safeReport.cleanup.ok, true)
    assert.equal(await pathExists(reportOut), true)
    assert.equal(await pathExists(htmlOut), true)
  } finally {
    await rm(fixtureDir, { recursive: true, force: true })
  }
})

test('runRealAcceptance preserves all 4 distinct outcomes in mixed runs and reaps driver child processes on abort/timeout', async () => {
  const mixedWork = await mkdtemp(join(tmpdir(), 'agentdeck-mixed-'))
  let spawnedChildPid = null

  const res = await runRealAcceptance(
    {
      releaseRunId: 'rel-mixed',
      taskId: 'mixed-4-states',
      zipPath: '/tmp/fake.zip',
      explicitReleaseAcceptance: true,
      allowRealModels: true,
      env: {},
      harnesses: ['claude', 'codex', 'hermes'],
      budget: {
        allowedTasks: ['t-pass', 't-fail-timeout', 't-env-blocked', 't-not-run'],
        maxInvocations: 2,
        maxCostUsd: 1,
        maxDurationMs: 10000,
        perTaskTimeoutMs: 120,
      },
      tasks: [
        { id: 't-pass', harness: 'claude', entryKind: 'hook', invokesRealModel: true },
        { id: 't-env-blocked', harness: 'hermes', entryKind: 'plugin', invokesRealModel: true },
        { id: 't-fail-timeout', harness: 'codex', entryKind: 'hook', invokesRealModel: true },
        { id: 't-not-run', harness: 'claude', entryKind: 'scan', invokesRealModel: true },
      ],
      drivers: {
        claude: async ({ task, projectDir }) => {
          const artifact = join(projectDir, 'pass.txt')
          await writeFile(artifact, 'passed', 'utf8')
          const now = Date.now()
          return {
            invocations: 1,
            costUsd: 0.01,
            evidence: {
              toolSignal: { harness: 'claude', entryKind: task.entryKind, sessionId: 's-1', turnId: 'r-1', eventType: 'turn.completed', state: 'completed', projectPath: projectDir, timestamp: now },
              monitorSession: { harness: 'claude', sourceKind: task.entryKind, sessionId: 's-1', turnId: 'r-1', state: 'completed', projectPath: projectDir, observedAt: now + 5 },
              uiState: { sessionId: 's-1', turnId: 'r-1', visible: true, status: 'pending_review', observedAt: now + 10 },
              taskResult: { sessionId: 's-1', turnId: 'r-1', verified: true, outcome: 'completed', projectPath: projectDir, artifacts: [artifact] },
            },
          }
        },
        codex: async ({ registerChildPid, signal }) => {
          const child = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' })
          spawnedChildPid = child.pid
          registerChildPid(child.pid)
          await new Promise((_, rejectPromise) => {
            signal.addEventListener('abort', () => rejectPromise(signal.reason ?? new Error('timeout')), { once: true })
          })
        },
        hermes: async () => {
          throw new Error('blocked harness must not be invoked')
        },
      },
      personalPathsToGuard: [],
    },
    {
      verifyPackage: async () => makeFakeVerifyResult(mixedWork),
      launchIsolatedInstance: makeFakeInstanceLauncher(),
      probeTool: async harness => ({
        harness,
        available: true,
        authenticated: harness !== 'hermes',
        version: `${harness}-1.0.0`,
        reason: harness === 'hermes' ? 'Hermes credentials missing' : null,
      }),
    },
  )

  assert.equal(res.report.overallStatus, OUTCOME_STATES.FUNCTIONAL_FAILURE)
  assert.equal(res.exitCode, ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE)
  assert.deepEqual(res.report.summary, {
    total: 4,
    passed: 1,
    functional_failure: 1,
    environment_blocked: 1,
    not_run: 1,
  })
  assert.equal(res.report.cleanup.ok, true)
  assert.equal(await pathExists(mixedWork), false)
  assert.ok(Number.isInteger(spawnedChildPid) && spawnedChildPid > 0)
  assert.throws(() => process.kill(spawnedChildPid, 0), 'timed-out driver child process must be reaped')
})
