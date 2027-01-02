import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { lstat, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  DELEGATED_TO_ISOLATED_REPLAY,
  createAcceptanceDriverRegistry,
  loadSupportedAcceptanceMatrix,
  normalizeHarnessId,
  toManifestHarnessId,
} from '../../scripts/testing/acceptance-drivers/index.mjs'
import {
  ENVIRONMENT_BLOCK_REASONS,
  MULTI_AGENT_STATUSES,
  buildMultiAgentAcceptanceReport,
  classifyEnvironmentBlockReason,
  evaluateMatrixCompleteness,
  formatMultiAgentAcceptanceSummaryText,
  renderMultiAgentAcceptanceHtmlReport,
  runConcurrentMultiAgentCheck,
  runMultiAgentReleaseAcceptance,
  verifyConcurrentInterleaving,
} from '../../scripts/testing/multi-agent-acceptance.mjs'

const EXPECTED_15_ENTRIES = [
  { manifestHarness: 'claude', runnerHarness: 'claude', entryId: 'hook' },
  { manifestHarness: 'claude', runnerHarness: 'claude', entryId: 'independent_scan' },
  { manifestHarness: 'codex', runnerHarness: 'codex', entryId: 'hook' },
  { manifestHarness: 'codex', runnerHarness: 'codex', entryId: 'disk_scan' },
  { manifestHarness: 'codex', runnerHarness: 'codex', entryId: 't3_host_correlation' },
  { manifestHarness: 'agy', runnerHarness: 'antigravity', entryId: 'hook' },
  { manifestHarness: 'agy', runnerHarness: 'antigravity', entryId: 'status_bar' },
  { manifestHarness: 'agy', runnerHarness: 'antigravity', entryId: 'standalone_client_scan' },
  { manifestHarness: 'agy', runnerHarness: 'antigravity', entryId: 't3_profile_dir_scan' },
  { manifestHarness: 'pi', runnerHarness: 'pi', entryId: 'extension' },
  { manifestHarness: 'dsh', runnerHarness: 'dsh-web', entryId: 'dsh_web_plugin' },
  { manifestHarness: 'dsh-desktop', runnerHarness: 'dsh-desktop', entryId: 'dsh_desktop_plugin' },
  { manifestHarness: 'openclaw', runnerHarness: 'openclaw', entryId: 'local_interactive_plugin' },
  { manifestHarness: 'openclaw', runnerHarness: 'openclaw', entryId: 'gateway_subscription' },
  { manifestHarness: 'hermes', runnerHarness: 'hermes', entryId: 'interactive_terminal_plugin' },
]

test('loadSupportedAcceptanceMatrix expands all 8 harnesses and all 15 independent entries from supported-harnesses.json', async () => {
  const matrix = await loadSupportedAcceptanceMatrix()

  assert.equal(matrix.harnesses.length, 8)
  assert.equal(matrix.entries.length, 15)

  const actualPairs = matrix.entries.map(e => ({
    manifestHarness: e.manifestHarness,
    runnerHarness: e.runnerHarness,
    entryId: e.entryId,
  }))
  assert.deepEqual(actualPairs, EXPECTED_15_ENTRIES)

  assert.equal(normalizeHarnessId('agy'), 'antigravity')
  assert.equal(normalizeHarnessId('dsh'), 'dsh-web')
  assert.equal(toManifestHarnessId('antigravity'), 'agy')
  assert.equal(toManifestHarnessId('dsh-web'), 'dsh')

  for (const entry of matrix.entries) {
    assert.equal(entry.entryKey, `${entry.manifestHarness}:${entry.entryId}`)
    assert.ok(Array.isArray(entry.lifecycleRequirements))
    assert.ok(entry.lifecycleRequirements.includes('start'))
    assert.ok(entry.lifecycleRequirements.includes('work'))
    assert.ok(entry.lifecycleRequirements.includes('finish'))
    assert.ok(entry.lifecycleRequirements.includes('cancel'))
    assert.ok(entry.lifecycleRequirements.includes('restart_recovery'))
  }

  assert.ok(DELEGATED_TO_ISOLATED_REPLAY.includes('millisecond_out_of_order'))
  assert.ok(DELEGATED_TO_ISOLATED_REPLAY.includes('corrupted_db'))
  assert.ok(DELEGATED_TO_ISOLATED_REPLAY.includes('ttl_24h_expiry'))
})

test('createAcceptanceDriverRegistry wires all 7 driver modules across all 8 runner harnesses and builds full 15-entry lifecycle task plan', async () => {
  const registry = createAcceptanceDriverRegistry({
    homeDir: '/tmp/isolated-test-home',
  })

  assert.deepEqual(registry.harnesses, [
    'claude',
    'codex',
    'antigravity',
    'pi',
    'dsh-web',
    'dsh-desktop',
    'openclaw',
    'hermes',
  ])

  for (const harness of registry.harnesses) {
    assert.equal(typeof registry.drivers[harness], 'function', `driver missing for ${harness}`)
    assert.equal(typeof registry.probes[harness], 'function', `probe missing for ${harness}`)
  }

  const plan = await registry.buildFullTaskPlan({ invokesRealModel: false })
  assert.ok(plan.tasks.length >= 15)

  const coveredEntryKeys = new Set(plan.tasks.map(t => t.entryKey))
  for (const expected of EXPECTED_15_ENTRIES) {
    const key = `${expected.manifestHarness}:${expected.entryId}`
    assert.ok(coveredEntryKeys.has(key), `Full task plan missing required entryKey ${key}`)
  }
  assert.equal(coveredEntryKeys.size, 15)
})

function makePassedEntryItem(entry) {
  return {
    id: `${entry.manifestHarness}-${entry.entryId}-lifecycle`,
    harness: entry.runnerHarness,
    manifestHarness: entry.manifestHarness,
    entryKind: entry.entryId,
    entryKey: entry.entryKey,
    status: MULTI_AGENT_STATUSES.PASSED,
    durationMs: 120,
    invocations: 1,
    costUsd: 0.01,
    reason: 'All 4 turn correlation pillars verified.',
    correlation: { matched: true, status: 'passed', mismatches: [] },
    evidence: {
      toolSignal: { harness: entry.runnerHarness, entryKind: entry.entryId, sessionId: `s-${entry.entryKey}`, turnId: 't-1' },
      monitorSession: { harness: entry.runnerHarness, sourceKind: entry.entryId, sessionId: `s-${entry.entryKey}`, turnId: 't-1' },
      uiState: { sessionId: `s-${entry.entryKey}`, turnId: 't-1', visible: true, status: 'pending_review' },
      taskResult: { sessionId: `s-${entry.entryKey}`, turnId: 't-1', verified: true, outcome: 'completed' },
    },
  }
}

test('evaluateMatrixCompleteness rejects overall passed if ANY of the 15 required entries is missing', async () => {
  const matrix = await loadSupportedAcceptanceMatrix()
  const all15Items = matrix.entries.map(makePassedEntryItem)

  const complete = evaluateMatrixCompleteness({ matrix, items: all15Items })
  assert.equal(complete.overallStatus, MULTI_AGENT_STATUSES.PASSED)
  assert.equal(complete.allRequiredEntriesPassed, true)
  assert.equal(complete.requiredEntriesCount, 15)
  assert.equal(complete.buckets.passed.length, 15)
  assert.equal(complete.buckets.missing_evidence.length, 0)
  assert.equal(complete.releaseDecision.canRelease, true)
  assert.equal(complete.releaseDecision.blocksRelease, false)

  // Drop 1 required entry (e.g. codex:t3_host_correlation)
  const only14Items = all15Items.filter(item => item.entryKey !== 'codex:t3_host_correlation')
  const incomplete = evaluateMatrixCompleteness({ matrix, items: only14Items })
  assert.notEqual(incomplete.overallStatus, MULTI_AGENT_STATUSES.PASSED)
  assert.equal(incomplete.overallStatus, MULTI_AGENT_STATUSES.MISSING_EVIDENCE)
  assert.equal(incomplete.allRequiredEntriesPassed, false)
  assert.equal(incomplete.buckets.passed.length, 14)
  assert.equal(incomplete.buckets.missing_evidence.length, 1)
  assert.equal(incomplete.buckets.missing_evidence[0].entryKey, 'codex:t3_host_correlation')
  assert.equal(incomplete.releaseDecision.canRelease, false)
  assert.equal(incomplete.releaseDecision.blocksRelease, false)
  assert.equal(incomplete.releaseDecision.manualSkipAllowed, true)
})

test('evaluateMatrixCompleteness classifies environment blocks distinctly and ALWAYS retains functional_failure to block release', async () => {
  assert.equal(classifyEnvironmentBlockReason('Tool "hermes" is unavailable in PATH (ENOENT)'), ENVIRONMENT_BLOCK_REASONS.MISSING_TOOL)
  assert.equal(classifyEnvironmentBlockReason('OAuth session token expired, please login again'), ENVIRONMENT_BLOCK_REASONS.AUTH_EXPIRED)
  assert.equal(classifyEnvironmentBlockReason('API quota exceeded / rate limit billing exhausted'), ENVIRONMENT_BLOCK_REASONS.QUOTA_EXHAUSTED)

  const matrix = await loadSupportedAcceptanceMatrix()
  const items = matrix.entries.map(makePassedEntryItem)

  // Mixed env-blocked only (no functional failure)
  const envBlockedOnly = items.map(item => {
    if (item.entryKey === 'hermes:interactive_terminal_plugin') {
      return { ...item, status: MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED, reason: 'Tool "hermes" is not installed (ENOENT)' }
    }
    if (item.entryKey === 'openclaw:gateway_subscription') {
      return { ...item, status: MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED, reason: 'OpenClaw auth token expired' }
    }
    if (item.entryKey === 'pi:extension') {
      return { ...item, status: MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED, reason: 'Model quota exhausted (429)' }
    }
    return item
  })

  const envEval = evaluateMatrixCompleteness({ matrix, items: envBlockedOnly })
  assert.equal(envEval.overallStatus, MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED)
  assert.equal(envEval.buckets.passed.length, 12)
  assert.equal(envEval.buckets.environment_blocked.length, 3)
  assert.equal(envEval.buckets.functional_failure.length, 0)
  assert.equal(
    envEval.buckets.environment_blocked.find(e => e.entryKey === 'hermes:interactive_terminal_plugin').blockReason,
    ENVIRONMENT_BLOCK_REASONS.MISSING_TOOL,
  )
  assert.equal(
    envEval.buckets.environment_blocked.find(e => e.entryKey === 'openclaw:gateway_subscription').blockReason,
    ENVIRONMENT_BLOCK_REASONS.AUTH_EXPIRED,
  )
  assert.equal(
    envEval.buckets.environment_blocked.find(e => e.entryKey === 'pi:extension').blockReason,
    ENVIRONMENT_BLOCK_REASONS.QUOTA_EXHAUSTED,
  )
  assert.equal(envEval.releaseDecision.canRelease, false)
  assert.equal(envEval.releaseDecision.blocksRelease, false)
  assert.equal(envEval.releaseDecision.manualSkipAllowed, true)

  // Add a confirmed functional failure alongside environment_blocked — functional_failure MUST win and forbid manual skip
  const withDefect = envBlockedOnly.map(item =>
    item.entryKey === 'dsh:dsh_web_plugin'
      ? {
          ...item,
          status: MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE,
          reason: 'session_id_mismatch: UI routed DSH Web message to DSH Desktop session',
        }
      : item,
  )

  const defectEval = evaluateMatrixCompleteness({ matrix, items: withDefect })
  assert.equal(defectEval.overallStatus, MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE)
  assert.equal(defectEval.buckets.functional_failure.length, 1)
  assert.equal(defectEval.buckets.functional_failure[0].entryKey, 'dsh:dsh_web_plugin')
  assert.equal(defectEval.buckets.environment_blocked.length, 3)
  assert.equal(defectEval.releaseDecision.canRelease, false)
  assert.equal(defectEval.releaseDecision.blocksRelease, true)
  assert.equal(defectEval.releaseDecision.manualSkipAllowed, false)
})

test('runConcurrentMultiAgentCheck executes multiple harnesses concurrently, verifies ownership/queue/counts/dedup/remaining-pending, and isolates failures', async () => {
  const startedOrder = []
  let activeCount = 0
  let maxConcurrent = 0

  const makeParticipant = (harness, entryKind, sessionId, turnId, status, delayMs, { shouldFail = false } = {}) => ({
    harness,
    entryKind,
    sessionId,
    turnId,
    run: async () => {
      startedOrder.push(harness)
      activeCount += 1
      maxConcurrent = Math.max(maxConcurrent, activeCount)
      await new Promise(r => setTimeout(r, delayMs))
      activeCount -= 1
      if (shouldFail) {
        throw new Error(`Simulated functional crash in ${harness}`)
      }
      return {
        invocations: 1,
        costUsd: 0.02,
        sessionId,
        turnId,
        harness,
        entryKind,
        status,
      }
    },
  })

  // Happy path: 3 harnesses run concurrently (Claude waiting_input question, DSH Web waiting_input approval, Codex pending_review)
  const happyResult = await runConcurrentMultiAgentCheck({
    participants: [
      makeParticipant('claude', 'hook', 'sess-claude-1', 'turn-c1', 'waiting_input', 20),
      makeParticipant('dsh-web', 'dsh_web_plugin', 'sess-dsh-web-1', 'turn-d1', 'waiting_input', 25),
      makeParticipant('codex', 't3_host_correlation', 'sess-codex-1', 'turn-x1', 'pending_review', 15),
    ],
    observeSnapshot: async () => ({
      sessions: [
        { sessionId: 'sess-claude-1', turnId: 'turn-c1', harness: 'claude', entryKind: 'hook', status: 'waiting_input', kind: 'question' },
        { sessionId: 'sess-dsh-web-1', turnId: 'turn-d1', harness: 'dsh-web', entryKind: 'dsh_web_plugin', status: 'waiting_input', kind: 'approval' },
        { sessionId: 'sess-codex-1', turnId: 'turn-x1', harness: 'codex', entryKind: 't3_host_correlation', status: 'pending_review', kind: 'finished' },
      ],
      attentionQueue: [
        { sessionId: 'sess-claude-1', turnId: 'turn-c1', harness: 'claude', status: 'waiting_input' },
        { sessionId: 'sess-dsh-web-1', turnId: 'turn-d1', harness: 'dsh-web', status: 'waiting_input' },
        { sessionId: 'sess-codex-1', turnId: 'turn-x1', harness: 'codex', status: 'pending_review' },
      ],
      groupCounts: { waiting_input: 2, error: 0, pending_review: 1, working: 0, totalPending: 3 },
      notifications: [
        { sessionId: 'sess-claude-1', turnId: 'turn-c1', kind: 'waiting_input' },
        { sessionId: 'sess-dsh-web-1', turnId: 'turn-d1', kind: 'waiting_input' },
        { sessionId: 'sess-codex-1', turnId: 'turn-x1', kind: 'pending_review' },
      ],
    }),
    resolveInterleaved: async () => ({
      resolvedSessionId: 'sess-claude-1',
      unresolvedApprovalArtifactsPresent: false,
    }),
    observePostResolve: async () => ({
      resolvedSessionId: 'sess-claude-1',
      sessions: [
        { sessionId: 'sess-claude-1', turnId: 'turn-c1', harness: 'claude', entryKind: 'hook', status: 'working' },
        { sessionId: 'sess-dsh-web-1', turnId: 'turn-d1', harness: 'dsh-web', entryKind: 'dsh_web_plugin', status: 'waiting_input' },
        { sessionId: 'sess-codex-1', turnId: 'turn-x1', harness: 'codex', entryKind: 't3_host_correlation', status: 'pending_review' },
      ],
      attentionQueue: [
        { sessionId: 'sess-dsh-web-1', turnId: 'turn-d1', harness: 'dsh-web', status: 'waiting_input' },
        { sessionId: 'sess-codex-1', turnId: 'turn-x1', harness: 'codex', status: 'pending_review' },
      ],
      groupCounts: { waiting_input: 1, error: 0, pending_review: 1, working: 1, totalPending: 2 },
    }),
  })

  assert.ok(maxConcurrent >= 2, `Expected concurrent execution, got maxConcurrent=${maxConcurrent}`)
  assert.equal(happyResult.status, MULTI_AGENT_STATUSES.PASSED)
  assert.equal(happyResult.checks.sessionOwnership.ok, true)
  assert.equal(happyResult.checks.attentionQueueOrder.ok, true)
  assert.equal(happyResult.checks.groupCounts.ok, true)
  assert.equal(happyResult.checks.notificationDedup.ok, true)
  assert.equal(happyResult.checks.remainingPendingAfterResolve.ok, true)
  assert.equal(happyResult.checks.failureIsolation.ok, true)
  assert.equal(happyResult.invocations, 3)
  assert.equal(happyResult.costUsd, 0.06)

  // Failure isolation: one harness throws, sibling harnesses' results MUST be preserved intact!
  const isolatedFailureResult = await runConcurrentMultiAgentCheck({
    participants: [
      makeParticipant('claude', 'hook', 'sess-claude-2', 'turn-c2', 'waiting_input', 15),
      makeParticipant('hermes', 'interactive_terminal_plugin', 'sess-hermes-2', 'turn-h2', 'error', 10, { shouldFail: true }),
      makeParticipant('pi', 'extension', 'sess-pi-2', 'turn-p2', 'pending_review', 15),
    ],
    observeSnapshot: async () => ({
      sessions: [
        { sessionId: 'sess-claude-2', turnId: 'turn-c2', harness: 'claude', entryKind: 'hook', status: 'waiting_input' },
        { sessionId: 'sess-pi-2', turnId: 'turn-p2', harness: 'pi', entryKind: 'extension', status: 'pending_review' },
      ],
      attentionQueue: [
        { sessionId: 'sess-claude-2', turnId: 'turn-c2', harness: 'claude', status: 'waiting_input' },
        { sessionId: 'sess-pi-2', turnId: 'turn-p2', harness: 'pi', status: 'pending_review' },
      ],
      groupCounts: { waiting_input: 1, error: 0, pending_review: 1, working: 0, totalPending: 2 },
      notifications: [
        { sessionId: 'sess-claude-2', turnId: 'turn-c2', kind: 'waiting_input' },
        { sessionId: 'sess-pi-2', turnId: 'turn-p2', kind: 'pending_review' },
      ],
    }),
    resolveInterleaved: async () => ({ resolvedSessionId: 'sess-claude-2', unresolvedApprovalArtifactsPresent: false }),
    observePostResolve: async () => ({
      resolvedSessionId: 'sess-claude-2',
      attentionQueue: [
        { sessionId: 'sess-pi-2', turnId: 'turn-p2', harness: 'pi', status: 'pending_review' },
      ],
      groupCounts: { waiting_input: 0, error: 0, pending_review: 1, working: 1, totalPending: 1 },
    }),
  })

  assert.equal(isolatedFailureResult.status, MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE)
  assert.equal(isolatedFailureResult.checks.failureIsolation.ok, true)
  assert.equal(isolatedFailureResult.participantResults.claude.status, MULTI_AGENT_STATUSES.PASSED)
  assert.equal(isolatedFailureResult.participantResults.pi.status, MULTI_AGENT_STATUSES.PASSED)
  assert.equal(isolatedFailureResult.participantResults.hermes.status, MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE)
})

test('verifyConcurrentInterleaving detects ownership hijacking, wrong queue order, bad group counts, duplicate notifications, and dropped sibling pending items', () => {
  const result = verifyConcurrentInterleaving({
    expectedOwners: {
      'sess-a': { harness: 'claude', entryKind: 'hook' },
      'sess-b': { harness: 'codex', entryKind: 't3_host_correlation' },
    },
    snapshot: {
      sessions: [
        { sessionId: 'sess-a', turnId: 't1', harness: 'codex', entryKind: 'hook', status: 'waiting_input' }, // wrong owner!
        { sessionId: 'sess-b', turnId: 't2', harness: 'codex', entryKind: 't3_host_correlation', status: 'pending_review' },
        { sessionId: 'sub-1', turnId: 't3', harness: 'claude', isSubagent: true, parentSessionId: 'sess-a', status: 'working' }, // leaked subagent!
      ],
      attentionQueue: [
        { sessionId: 'sess-b', turnId: 't2', harness: 'codex', status: 'pending_review' }, // wrong order! pending_review before waiting_input
        { sessionId: 'sess-a', turnId: 't1', harness: 'claude', status: 'waiting_input' },
      ],
      groupCounts: { waiting_input: 5, error: 0, pending_review: 1, working: 0, totalPending: 6 }, // wrong counts!
      notifications: [
        { sessionId: 'sess-a', turnId: 't1', kind: 'waiting_input' },
        { sessionId: 'sess-a', turnId: 't1', kind: 'waiting_input' }, // duplicate notification!
      ],
    },
    postResolve: {
      resolvedSessionId: 'sess-a',
      attentionQueue: [], // dropped sibling sess-b!
      unresolvedApprovalArtifactsPresent: true, // side effect happened before approval!
    },
  })

  assert.equal(result.ok, false)
  assert.equal(result.status, MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE)
  assert.equal(result.checks.sessionOwnership.ok, false)
  assert.equal(result.checks.attentionQueueOrder.ok, false)
  assert.equal(result.checks.groupCounts.ok, false)
  assert.equal(result.checks.notificationDedup.ok, false)
  assert.equal(result.checks.remainingPendingAfterResolve.ok, false)
  assert.ok(result.violations.length >= 5)
})

test('buildMultiAgentAcceptanceReport binds candidate metadata, toolVersions, budgets, 15-entry buckets, concurrency evidence, and sanitizes JSON and HTML reports', async () => {
  const matrix = await loadSupportedAcceptanceMatrix()
  const items = matrix.entries.map(entry => {
    const base = makePassedEntryItem(entry)
    if (entry.entryKey === 'claude:hook') {
      return {
        ...base,
        evidence: {
          ...base.evidence,
          prompt: 'SECRET_USER_PROMPT_SHOULD_NOT_APPEAR',
          transcript: 'SESSION_TRANSCRIPT_BEGIN private chat SESSION_TRANSCRIPT_END',
          debugNote: 'Token sk-ant-api03-secretvalue1234567890 at /Users/alice/private/project',
        },
      }
    }
    if (entry.entryKey === 'hermes:interactive_terminal_plugin') {
      return {
        ...base,
        status: MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED,
        reason: 'OAuth token expired for /Users/alice/.hermes/auth.json Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signature123456',
      }
    }
    if (entry.entryKey === 'openclaw:gateway_subscription') {
      return {
        ...base,
        status: MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE,
        reason: 'Approval modal dropped for session in /Users/alice/work/repo',
      }
    }
    return base
  })

  const report = buildMultiAgentAcceptanceReport(
    {
      releaseTaskId: 'rel-task-2027-01',
      releaseRunId: 'gh-run-998877',
      taskId: 'multi-agent-full',
      candidate: {
        commit: 'abc123def456',
        version: '1.2.3',
        build: '456',
        bundleId: 'org.agentdeck.t3control',
        zipSha256: '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
        source: 'github-actions-run:998877',
      },
      toolVersions: {
        claude: '2.1.0',
        codex: '0.99.0',
        antigravity: '1.4.2',
        pi: '0.45.0',
        'dsh-web': '1.0.8',
        'dsh-desktop': '1.0.8',
        openclaw: '0.7.1',
        hermes: null,
      },
      matrix,
      items,
      budgetLimits: { maxInvocations: 40, maxCostUsd: 2.5, maxDurationMs: 300000, perTaskTimeoutMs: 60000 },
      budgetActualUsage: { invocations: 18, costUsd: 0.34, durationMs: 42000 },
      multiAgentConcurrency: {
        status: MULTI_AGENT_STATUSES.PASSED,
        checks: {
          sessionOwnership: { ok: true, violations: [] },
          attentionQueueOrder: { ok: true, violations: [] },
          groupCounts: { ok: true, violations: [] },
          notificationDedup: { ok: true, violations: [] },
          remainingPendingAfterResolve: { ok: true, violations: [] },
          failureIsolation: { ok: true, isolatedFailures: [], preservedPeers: ['claude', 'codex'] },
        },
        violations: [],
      },
      cleanup: { ok: true, dailyDataUntouched: true, removedPaths: ['/tmp/run-1'], leftoverPaths: [], leftoverPids: [] },
    },
    { homeDir: '/Users/alice' },
  )

  assert.equal(report.kind, 'multi-agent-release-acceptance')
  assert.equal(report.redacted, true)
  assert.equal(report.releaseTaskId, 'rel-task-2027-01')
  assert.equal(report.candidate.commit, 'abc123def456')
  assert.equal(report.candidate.version, '1.2.3')
  assert.equal(report.candidate.build, '456')
  assert.equal(report.candidate.zipSha256, '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef')
  assert.equal(report.candidate.source, 'github-actions-run:998877')
  assert.equal(report.toolVersions.claude, '2.1.0')
  assert.equal(report.toolVersions.hermes, null)
  assert.equal(report.budgetLimits.maxInvocations, 40)
  assert.equal(report.budgetActualUsage.invocations, 18)
  assert.equal(report.entries.length, 15)
  assert.equal(report.buckets.passed.length, 13)
  assert.equal(report.buckets.environment_blocked.length, 1)
  assert.equal(report.buckets.functional_failure.length, 1)
  assert.equal(report.overallStatus, MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE)
  assert.equal(report.releaseDecision.canRelease, false)
  assert.equal(report.releaseDecision.blocksRelease, true)
  assert.equal(report.releaseDecision.manualSkipAllowed, false)

  const jsonSerialized = JSON.stringify(report)
  const html = renderMultiAgentAcceptanceHtmlReport(report, { homeDir: '/Users/alice' })
  const text = formatMultiAgentAcceptanceSummaryText(report, { homeDir: '/Users/alice' })

  for (const output of [jsonSerialized, html, text]) {
    assert.ok(!output.includes('/Users/alice'), 'Personal path leaked into sanitized output')
    assert.ok(!output.includes('sk-ant-api03-secretvalue1234567890'), 'API key leaked into sanitized output')
    assert.ok(!output.includes('eyJhbGciOiJIUzI1NiJ9'), 'JWT leaked into sanitized output')
    assert.ok(!output.includes('SECRET_USER_PROMPT_SHOULD_NOT_APPEAR'), 'Raw prompt leaked into sanitized output')
    assert.ok(!output.includes('private chat'), 'Raw session transcript leaked into sanitized output')
  }

  assert.ok(html.includes('rel-task-2027-01'))
  assert.ok(html.includes('0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'))
  assert.ok(html.includes('functional_failure'))
  assert.ok(html.includes('environment_blocked'))
})

async function createFakeCandidateFixture() {
  const baseDir = await mkdtemp(join(tmpdir(), 'agentdeck-ma-fixture-'))
  const fakeHome = join(baseDir, 'fake-home')
  const personalPrefsDir = join(fakeHome, 'Library/Application Support/AgentDeck')
  const personalMonitorDir = join(fakeHome, '.agent-monitor')
  await mkdir(personalPrefsDir, { recursive: true })
  await mkdir(personalMonitorDir, { recursive: true })
  const personalPrefsPath = join(personalPrefsDir, 'preferences.json')
  const personalSockPath = join(personalMonitorDir, 'ingest.sock')
  await writeFile(personalPrefsPath, JSON.stringify({ theme: 'daily-untouched' }) + '\n', 'utf8')
  await writeFile(personalSockPath, 'daily-socket-sentinel\n', 'utf8')

  const extractedWorkDir = join(baseDir, 'verified-zip-work')
  const appPath = join(extractedWorkDir, 'extracted', 'AgentDeck.app')
  const appExecPath = join(appPath, 'Contents/MacOS/AgentDeck')
  const bundledNodePath = join(appPath, 'Contents/Resources/agent-monitor/runtime/bin/node')
  await mkdir(join(appPath, 'Contents/MacOS'), { recursive: true })
  await mkdir(join(appPath, 'Contents/Resources/agent-monitor/runtime/bin'), { recursive: true })
  await writeFile(appExecPath, '#!/bin/sh\n', 'utf8')
  await writeFile(bundledNodePath, '#!/bin/sh\n', 'utf8')

  const zipPath = join(baseDir, 'AgentDeck-1.2.3.zip')
  await writeFile(zipPath, 'fake-zip-bytes', 'utf8')

  return {
    baseDir,
    fakeHome,
    personalPrefsPath,
    personalSockPath,
    extractedWorkDir,
    appPath,
    appExecPath,
    bundledNodePath,
    zipPath,
    cleanup: () => rm(baseDir, { recursive: true, force: true }),
  }
}

function makeStubDeps(fixture) {
  let stoppedCalled = false
  return {
    wasStopped: () => stoppedCalled,
    verifyPackage: async () => ({
      ok: true,
      workDir: fixture.extractedWorkDir,
      candidate: {
        commit: 'deadbeef1234',
        actualVersion: '1.2.3',
        actualBuild: '456',
        actualBundleId: 'org.agentdeck.t3control',
        zipSha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        source: 'local-candidate-test',
        zipFilename: 'AgentDeck-1.2.3.zip',
        bundledNodeVersion: '22.22.2',
      },
      steps: [],
    }),
    launchIsolatedInstance: async ({ appPath, profileDir }) => ({
      ok: true,
      appPid: null,
      osExecutablePath: join(appPath, 'Contents/MacOS/AgentDeck'),
      monitorOsExecutablePath: join(appPath, 'Contents/Resources/agent-monitor/runtime/bin/node'),
      identity: {
        runID: 'run-ma-test-01',
        pid: process.pid,
        bundlePath: appPath,
        executablePath: join(appPath, 'Contents/MacOS/AgentDeck'),
        profileDirectory: profileDir,
        socketPath: join(profileDir, 'ingest.sock'),
        monitorChildPID: null,
        createdResources: { temporaryDirectories: [] },
      },
      stop: async () => {
        stoppedCalled = true
      },
    }),
    probeTool: async harness => ({
      harness,
      available: true,
      authenticated: true,
      version: `1.0.0-${harness}`,
      reason: null,
    }),
  }
}

function makePassingDriverForHarness(harness) {
  return async ({ task, projectDir, registerTempPath }) => {
    const now = Date.now()
    const sessionId = `sess-${harness}-${task.entryKind}`
    const turnId = `turn-${task.id}`
    const artifactPath = join(projectDir, `${task.id}.txt`)
    await writeFile(artifactPath, `ok:${sessionId}:${turnId}\n`, 'utf8')
    registerTempPath?.(artifactPath)
    return {
      invocations: 1,
      costUsd: 0.01,
      evidence: {
        toolSignal: {
          harness,
          entryKind: task.entryKind,
          sessionId,
          turnId,
          eventType: 'turn.completed',
          state: task.expectedMonitorState ?? 'completed',
          projectPath: projectDir,
          timestamp: now + 5,
        },
        monitorSession: {
          harness,
          sourceKind: task.entryKind,
          sessionId,
          turnId,
          state: task.expectedMonitorState ?? 'completed',
          projectPath: projectDir,
          observedAt: now + 10,
        },
        uiState: {
          sessionId,
          turnId,
          visible: true,
          status: task.expectedUiStatus ?? 'pending_review',
          observedAt: now + 15,
        },
        taskResult: {
          sessionId,
          turnId,
          verified: true,
          outcome: task.expectedOutcome ?? 'completed',
          projectPath: projectDir,
          artifacts: [artifactPath],
        },
      },
    }
  }
}

test('runMultiAgentReleaseAcceptance runs all 15 entries + concurrent interleaving, verifies budget & scoped cleanup, and emits sanitized JSON/HTML reports', async () => {
  const fixture = await createFakeCandidateFixture()
  const reportOut = join(fixture.baseDir, 'out/report.json')
  const htmlOut = join(fixture.baseDir, 'out/report.html')

  try {
    const deps = makeStubDeps(fixture)
    const matrix = await loadSupportedAcceptanceMatrix()
    const tasks = matrix.entries.map(e => ({
      id: `${e.manifestHarness}-${e.entryId}-full`,
      harness: e.runnerHarness,
      manifestHarness: e.manifestHarness,
      entryKind: e.entryId,
      entryKey: e.entryKey,
      taskKind: 'lifecycle',
      invokesRealModel: false,
      estimatedCostUsd: 0.01,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    }))

    const drivers = Object.fromEntries(
      ['claude', 'codex', 'antigravity', 'pi', 'dsh-web', 'dsh-desktop', 'openclaw', 'hermes'].map(h => [
        h,
        makePassingDriverForHarness(h),
      ]),
    )

    const result = await runMultiAgentReleaseAcceptance(
      {
        zipPath: fixture.zipPath,
        releaseTaskId: 'rel-task-full-15',
        releaseRunId: 'gh-run-1001',
        commit: 'deadbeef1234',
        source: 'local-candidate-test',
        explicitReleaseAcceptance: true,
        allowRealModels: false,
        homeDir: fixture.fakeHome,
        env: {},
        tasks,
        drivers,
        budget: {
          maxInvocations: 30,
          maxCostUsd: 1.0,
          maxDurationMs: 60000,
          perTaskTimeoutMs: 10000,
        },
        concurrencyCheck: {
          participants: [
            {
              harness: 'claude',
              entryKind: 'hook',
              sessionId: 'conc-claude',
              turnId: 'conc-t1',
              run: async () => ({ invocations: 1, costUsd: 0.01, sessionId: 'conc-claude', turnId: 'conc-t1', status: 'waiting_input' }),
            },
            {
              harness: 'dsh-web',
              entryKind: 'dsh_web_plugin',
              sessionId: 'conc-dsh-web',
              turnId: 'conc-t2',
              run: async () => ({ invocations: 1, costUsd: 0.01, sessionId: 'conc-dsh-web', turnId: 'conc-t2', status: 'pending_review' }),
            },
          ],
          observeSnapshot: async () => ({
            sessions: [
              { sessionId: 'conc-claude', turnId: 'conc-t1', harness: 'claude', entryKind: 'hook', status: 'waiting_input' },
              { sessionId: 'conc-dsh-web', turnId: 'conc-t2', harness: 'dsh-web', entryKind: 'dsh_web_plugin', status: 'pending_review' },
            ],
            attentionQueue: [
              { sessionId: 'conc-claude', turnId: 'conc-t1', harness: 'claude', status: 'waiting_input' },
              { sessionId: 'conc-dsh-web', turnId: 'conc-t2', harness: 'dsh-web', status: 'pending_review' },
            ],
            groupCounts: { waiting_input: 1, error: 0, pending_review: 1, working: 0, totalPending: 2 },
            notifications: [
              { sessionId: 'conc-claude', turnId: 'conc-t1', kind: 'waiting_input' },
              { sessionId: 'conc-dsh-web', turnId: 'conc-t2', kind: 'pending_review' },
            ],
          }),
          resolveInterleaved: async () => ({ resolvedSessionId: 'conc-claude', unresolvedApprovalArtifactsPresent: false }),
          observePostResolve: async () => ({
            resolvedSessionId: 'conc-claude',
            attentionQueue: [
              { sessionId: 'conc-dsh-web', turnId: 'conc-t2', harness: 'dsh-web', status: 'pending_review' },
            ],
          }),
        },
        reportOut,
        htmlOut,
      },
      deps,
    )

    assert.equal(result.exitCode, 0)
    assert.equal(result.report.overallStatus, MULTI_AGENT_STATUSES.PASSED)
    assert.equal(result.report.releaseDecision.canRelease, true)
    assert.equal(result.report.releaseDecision.blocksRelease, false)
    assert.equal(result.report.entries.length, 15)
    assert.equal(result.report.buckets.passed.length, 15)
    assert.equal(result.report.multiAgentConcurrency.status, MULTI_AGENT_STATUSES.PASSED)
    assert.equal(result.report.budgetActualUsage.invocations, 17) // 15 entries + 2 concurrent
    assert.equal(result.report.budgetActualUsage.costUsd, 0.17)
    assert.equal(result.report.cleanup.ok, true)
    assert.equal(result.report.cleanup.dailyDataUntouched, true)
    assert.equal(deps.wasStopped(), true)

    // Verify files written and sanitized
    const writtenJson = JSON.parse(await readFile(reportOut, 'utf8'))
    const writtenHtml = await readFile(htmlOut, 'utf8')
    assert.equal(writtenJson.releaseTaskId, 'rel-task-full-15')
    assert.equal(writtenJson.redacted, true)
    assert.ok(writtenHtml.includes('rel-task-full-15'))
    assert.ok(!writtenHtml.includes(fixture.fakeHome))

    // Personal files remain untouched
    const prefsAfter = await readFile(fixture.personalPrefsPath, 'utf8')
    assert.ok(prefsAfter.includes('daily-untouched'))
  } finally {
    await fixture.cleanup()
  }
})

test('runMultiAgentReleaseAcceptance enforces real-model auth gate, budget ceiling, and guaranteed scoped cleanup on abort while preserving personal files', async () => {
  const fixture = await createFakeCandidateFixture()
  try {
    const deps = makeStubDeps(fixture)
    const matrix = await loadSupportedAcceptanceMatrix()

    // 1. Real-model gate blocks execution when allowRealModels is false (0 invocations)
    const unauthTasks = matrix.entries.map(e => ({
      id: `${e.manifestHarness}-${e.entryId}-real`,
      harness: e.runnerHarness,
      manifestHarness: e.manifestHarness,
      entryKind: e.entryId,
      entryKey: e.entryKey,
      invokesRealModel: true,
    }))
    let driverCalled = false
    const unauthResult = await runMultiAgentReleaseAcceptance(
      {
        zipPath: fixture.zipPath,
        releaseTaskId: 'rel-unauth',
        explicitReleaseAcceptance: true,
        allowRealModels: false,
        homeDir: fixture.fakeHome,
        env: {},
        tasks: unauthTasks,
        drivers: {
          claude: async () => {
            driverCalled = true
            return { invocations: 1, costUsd: 0 }
          },
        },
      },
      deps,
    )
    assert.equal(driverCalled, false)
    assert.equal(unauthResult.report.overallStatus, MULTI_AGENT_STATUSES.NOT_RUN)
    assert.equal(unauthResult.report.budgetActualUsage.invocations, 0)
    assert.equal(unauthResult.report.releaseDecision.canRelease, false)
    assert.equal(unauthResult.report.cleanup.dailyDataUntouched, true)

    // 2. Abort mid-run with a spawned child process + run-created scratch file: verifies scoped cleanup reaps ONLY run resources
    const abortController = new AbortController()
    let spawnedPid = null
    let scratchFilePath = null

    const abortTasks = matrix.entries.slice(0, 3).map(e => ({
      id: `${e.manifestHarness}-${e.entryId}-abort`,
      harness: e.runnerHarness,
      manifestHarness: e.manifestHarness,
      entryKind: e.entryId,
      entryKey: e.entryKey,
      invokesRealModel: false,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    }))

    const abortDrivers = {
      claude: async ({ task, projectDir, registerChildPid, registerTempPath, signal }) => {
        if (task.entryKind === 'hook') {
          return makePassingDriverForHarness('claude')({ task, projectDir, registerTempPath })
        }
        // Spawn a short-lived dummy sleep process owned by this run and abort mid-task
        const child = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' })
        spawnedPid = child.pid
        registerChildPid(child.pid)
        scratchFilePath = join(projectDir, 'run-owned-scratch.tmp')
        await writeFile(scratchFilePath, 'scratch', 'utf8')
        registerTempPath(scratchFilePath)
        setTimeout(() => abortController.abort(new Error('Operator pressed Ctrl+C')), 40)
        await new Promise((_, reject) => {
          signal.addEventListener('abort', () => reject(signal.reason ?? new Error('aborted')), { once: true })
        })
      },
      codex: makePassingDriverForHarness('codex'),
    }

    const abortResult = await runMultiAgentReleaseAcceptance(
      {
        zipPath: fixture.zipPath,
        releaseTaskId: 'rel-abort-cleanup',
        explicitReleaseAcceptance: true,
        allowRealModels: false,
        homeDir: fixture.fakeHome,
        env: {},
        signal: abortController.signal,
        tasks: abortTasks,
        drivers: abortDrivers,
      },
      deps,
    )

    assert.equal(abortResult.report.overallStatus, MULTI_AGENT_STATUSES.MISSING_EVIDENCE)
    assert.equal(abortResult.report.budget.stoppedReason.code, 'manual_abort')
    assert.equal(abortResult.report.cleanup.ok, true)
    assert.equal(abortResult.report.cleanup.dailyDataUntouched, true)
    assert.equal(abortResult.report.cleanup.leftoverPids.length, 0)
    assert.equal(abortResult.report.cleanup.leftoverPaths.length, 0)

    // Verify run-owned child PID was terminated and scratch path was removed
    assert.ok(spawnedPid > 0)
    let pidAlive = false
    try {
      process.kill(spawnedPid, 0)
      pidAlive = true
    } catch {
      pidAlive = false
    }
    assert.equal(pidAlive, false, 'Run-owned child process should be terminated by scoped cleanup')

    let scratchExists = true
    try {
      await lstat(scratchFilePath)
    } catch {
      scratchExists = false
    }
    assert.equal(scratchExists, false, 'Run-owned scratch file should be removed by scoped cleanup')

    // Verify already-completed claude:hook result was preserved!
    const hookEntry = abortResult.report.entries.find(e => e.entryKey === 'claude:hook')
    assert.equal(hookEntry.status, MULTI_AGENT_STATUSES.PASSED)

    // Verify personal files remained completely untouched!
    assert.equal(await readFile(fixture.personalSockPath, 'utf8'), 'daily-socket-sentinel\n')
  } finally {
    await fixture.cleanup()
  }
})

test('runMultiAgentReleaseAcceptance enforces maxInvocations and maxCostUsd ceilings mid-run and still performs scoped cleanup', async () => {
  const fixture = await createFakeCandidateFixture()
  try {
    const deps = makeStubDeps(fixture)
    const matrix = await loadSupportedAcceptanceMatrix()
    const tasks = matrix.entries.map(e => ({
      id: `${e.manifestHarness}-${e.entryId}-budget`,
      harness: e.runnerHarness,
      manifestHarness: e.manifestHarness,
      entryKind: e.entryId,
      entryKey: e.entryKey,
      invokesRealModel: false,
      plannedInvocations: 1,
      estimatedCostUsd: 0.05,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    }))

    const drivers = Object.fromEntries(
      ['claude', 'codex', 'antigravity', 'pi', 'dsh-web', 'dsh-desktop', 'openclaw', 'hermes'].map(h => [
        h,
        async ctx => {
          const res = await makePassingDriverForHarness(h)(ctx)
          return { ...res, invocations: 1, costUsd: 0.05 }
        },
      ]),
    )

    const result = await runMultiAgentReleaseAcceptance(
      {
        zipPath: fixture.zipPath,
        releaseTaskId: 'rel-budget-cap',
        explicitReleaseAcceptance: true,
        allowRealModels: false,
        homeDir: fixture.fakeHome,
        env: {},
        tasks,
        drivers,
        budget: {
          maxInvocations: 2,
          maxCostUsd: 0.5,
          maxDurationMs: 60000,
          perTaskTimeoutMs: 10000,
        },
      },
      deps,
    )

    assert.equal(result.report.budget.stoppedReason.code, 'max_invocations_exceeded')
    assert.equal(result.report.budgetActualUsage.invocations, 2)
    assert.equal(result.report.buckets.passed.length, 2)
    assert.equal(result.report.buckets.not_run.length, 13)
    assert.equal(result.report.overallStatus, MULTI_AGENT_STATUSES.NOT_RUN)
    assert.equal(result.report.releaseDecision.canRelease, false)
    assert.equal(result.report.cleanup.ok, true)
    assert.equal(result.report.cleanup.dailyDataUntouched, true)
  } finally {
    await fixture.cleanup()
  }
})

test('run-multi-agent-acceptance CLI supports --help, --dry-run-plan, invalid-arg exit 2, and refuses real models without --allow-real-models', async () => {
  const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
  const cliPath = resolve(repoRoot, 'scripts/testing/run-multi-agent-acceptance.mjs')

  const helpRes = spawnSync(process.execPath, [cliPath, '--help'], { encoding: 'utf8' })
  assert.equal(helpRes.status, 0, helpRes.stderr)
  assert.ok(helpRes.stdout.includes('--allow-real-models'))
  assert.ok(helpRes.stdout.includes('--dry-run-plan'))
  assert.ok(helpRes.stdout.includes('--release-task-id'))

  const missingZipRes = spawnSync(process.execPath, [cliPath], { encoding: 'utf8' })
  assert.equal(missingZipRes.status, 2)

  const dryRunRes = spawnSync(process.execPath, [cliPath, '--dry-run-plan', '--json'], { encoding: 'utf8' })
  assert.equal(dryRunRes.status, 0, dryRunRes.stderr)
  const dryPlan = JSON.parse(dryRunRes.stdout)
  assert.equal(dryPlan.harnesses.length, 8)
  assert.equal(dryPlan.requiredEntries.length, 15)
  assert.ok(dryPlan.delegatedToIsolatedReplay.includes('ttl_24h_expiry'))

  const fixture = await createFakeCandidateFixture()
  const reportOut = join(fixture.baseDir, 'cli-report.json')
  const htmlOut = join(fixture.baseDir, 'cli-report.html')
  try {
    const blockedRes = spawnSync(
      process.execPath,
      [
        cliPath,
        '--zip', fixture.zipPath,
        '--release-task-id', 'cli-unauth-check',
        '--commit', 'cafebabe',
        '--report-out', reportOut,
        '--html-out', htmlOut,
        '--json',
      ],
      {
        encoding: 'utf8',
        env: { ...process.env, HOME: fixture.fakeHome },
      },
    )
    assert.equal(blockedRes.status, 3, blockedRes.stderr)
    const report = JSON.parse(blockedRes.stdout)
    assert.equal(report.releaseTaskId, 'cli-unauth-check')
    assert.equal(report.overallStatus, MULTI_AGENT_STATUSES.NOT_RUN)
    assert.equal(report.budgetActualUsage.invocations, 0)
    assert.equal(report.entries.length, 15)
    assert.equal(report.releaseDecision.canRelease, false)
    assert.equal(report.redacted, true)

    const diskJson = JSON.parse(await readFile(reportOut, 'utf8'))
    const diskHtml = await readFile(htmlOut, 'utf8')
    assert.equal(diskJson.releaseTaskId, 'cli-unauth-check')
    assert.ok(diskHtml.includes('cli-unauth-check'))
  } finally {
    await fixture.cleanup()
  }
})
