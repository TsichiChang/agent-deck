import { randomUUID } from 'node:crypto'
import { lstat, mkdir, mkdtemp, realpath, rm, writeFile } from 'node:fs/promises'
import { homedir, tmpdir } from 'node:os'
import { dirname, join, relative, resolve } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import {
  DELEGATED_TO_ISOLATED_REPLAY,
  createAcceptanceDriverRegistry,
  loadSupportedAcceptanceMatrix,
  makeEntryKey,
  normalizeHarnessId,
  toManifestHarnessId,
} from './acceptance-drivers/index.mjs'
import {
  ACCEPTANCE_EXIT_CODES,
  correlateTurnEvidence,
  createBudgetGuard,
  defaultLaunchIsolatedInstance,
  evaluateRealModelAuthorization,
  sanitizeAcceptanceReport,
  verifyInstanceFiveTuple,
} from './real-acceptance-runner.mjs'
import { verifyReleasePackage } from './release-package-verifier.mjs'
import { sanitizeText } from './sanitize.mjs'

export const MULTI_AGENT_STATUSES = Object.freeze({
  PASSED: 'passed',
  ENVIRONMENT_BLOCKED: 'environment_blocked',
  NOT_RUN: 'not_run',
  MISSING_EVIDENCE: 'missing_evidence',
  FUNCTIONAL_FAILURE: 'functional_failure',
})

export const ENVIRONMENT_BLOCK_REASONS = Object.freeze({
  MISSING_TOOL: 'missing_tool',
  AUTH_EXPIRED: 'auth_expired',
  QUOTA_EXHAUSTED: 'quota_exhausted',
  PREREQUISITE_UNAVAILABLE: 'prerequisite_unavailable',
})

export const ATTENTION_QUEUE_PRIORITY = Object.freeze({
  waiting_input: 0,
  approval: 0,
  question: 0,
  error: 1,
  pending_review: 2,
  finished: 2,
  completed: 2,
})

export function classifyEnvironmentBlockReason(reasonText) {
  const text = String(reasonText ?? '').toLowerCase()
  if (
    /\b(quota|rate\s*limit|billing|credit|insufficient_quota|429|usage\s+limit|budget\s+exhausted)\b/.test(text) ||
    text.includes('额度不足')
  ) {
    return ENVIRONMENT_BLOCK_REASONS.QUOTA_EXHAUSTED
  }
  if (
    /\b(auth|login|unauthenticated|expired|oauth|credential|sign[\s-]*in|token\s+expired|unauthorized|401|403)\b/.test(text) ||
    text.includes('登录失效') ||
    text.includes('未登录')
  ) {
    return ENVIRONMENT_BLOCK_REASONS.AUTH_EXPIRED
  }
  if (
    /\b(enoent|not\s+installed|not\s+found|unavailable\s+in\s+path|missing\s+binary|missing\s+tool|app\s+not\s+found|cli\s+is\s+unavailable)\b/.test(text) ||
    text.includes('缺少工具')
  ) {
    return ENVIRONMENT_BLOCK_REASONS.MISSING_TOOL
  }
  return ENVIRONMENT_BLOCK_REASONS.PREREQUISITE_UNAVAILABLE
}

function resolveItemEntryKey(item) {
  if (!item || typeof item !== 'object') return null
  if (typeof item.entryKey === 'string' && item.entryKey.includes(':')) {
    const [h, e] = item.entryKey.split(':')
    return makeEntryKey(h, e)
  }
  const harness = item.manifestHarness ?? item.harness
  const entryId = item.entryId ?? item.entryKind
  if (!harness || !entryId) return null
  return makeEntryKey(harness, entryId)
}

function rollupEntryStatus(matchingItems) {
  if (!matchingItems || matchingItems.length === 0) {
    return MULTI_AGENT_STATUSES.MISSING_EVIDENCE
  }
  if (matchingItems.some(i => i.status === MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE)) {
    return MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE
  }
  if (matchingItems.some(i => i.status === MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED)) {
    return MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED
  }
  if (matchingItems.some(i => i.status === MULTI_AGENT_STATUSES.MISSING_EVIDENCE)) {
    return MULTI_AGENT_STATUSES.MISSING_EVIDENCE
  }
  if (matchingItems.some(i => i.status === MULTI_AGENT_STATUSES.NOT_RUN)) {
    return MULTI_AGENT_STATUSES.NOT_RUN
  }
  if (matchingItems.every(i => i.status === MULTI_AGENT_STATUSES.PASSED)) {
    return MULTI_AGENT_STATUSES.PASSED
  }
  return MULTI_AGENT_STATUSES.MISSING_EVIDENCE
}

export function evaluateMatrixCompleteness({
  matrix,
  items = [],
  preflightStatus = MULTI_AGENT_STATUSES.PASSED,
  concurrencyStatus = MULTI_AGENT_STATUSES.PASSED,
  cleanupOk = true,
  budgetWithinLimits = true,
} = {}) {
  if (!matrix || !Array.isArray(matrix.entries) || matrix.entries.length === 0) {
    throw new Error('evaluateMatrixCompleteness requires a valid matrix loaded from supported-harnesses.json.')
  }

  const itemsByEntryKey = new Map()
  for (const item of items) {
    const key = resolveItemEntryKey(item)
    if (!key) continue
    if (!itemsByEntryKey.has(key)) itemsByEntryKey.set(key, [])
    itemsByEntryKey.get(key).push(item)
  }

  const entries = []
  const buckets = {
    passed: [],
    environment_blocked: [],
    not_run: [],
    missing_evidence: [],
    functional_failure: [],
  }

  for (const spec of matrix.entries) {
    const matched = itemsByEntryKey.get(spec.entryKey) ?? []
    const status = rollupEntryStatus(matched)

    const primaryReasonItem =
      matched.find(i => i.status === status) ??
      matched[0] ??
      null

    const reason =
      primaryReasonItem?.reason ??
      (status === MULTI_AGENT_STATUSES.MISSING_EVIDENCE
        ? `No acceptance result recorded for required entry "${spec.entryKey}".`
        : status === MULTI_AGENT_STATUSES.NOT_RUN
          ? `Required entry "${spec.entryKey}" was not executed.`
          : 'All required checks passed.')

    const blockReason = status === MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED
      ? (primaryReasonItem?.blockReason ?? classifyEnvironmentBlockReason(reason))
      : null

    const entryRecord = {
      entryKey: spec.entryKey,
      manifestHarness: spec.manifestHarness,
      runnerHarness: spec.runnerHarness,
      harness: spec.runnerHarness,
      harnessDisplayName: spec.harnessDisplayName,
      entryId: spec.entryId,
      entryDisplayName: spec.entryDisplayName,
      entryMethod: spec.entryMethod,
      driverModule: spec.driverModule,
      status,
      blockReason,
      reason,
      taskIds: matched.map(i => i.id),
      taskCount: matched.length,
      passedTaskCount: matched.filter(i => i.status === MULTI_AGENT_STATUSES.PASSED).length,
      lifecycleRequirements: spec.lifecycleRequirements,
      observableInteractiveFlows: spec.observableInteractiveFlows,
      invocations: matched.reduce((sum, i) => sum + (Number.isFinite(i.invocations) ? i.invocations : 0), 0),
      costUsd: Number(
        matched.reduce((sum, i) => sum + (Number.isFinite(i.costUsd) ? i.costUsd : 0), 0).toFixed(6),
      ),
      durationMs: matched.reduce((sum, i) => sum + (Number.isFinite(i.durationMs) ? i.durationMs : 0), 0),
      evidence: matched.map(i => ({
        taskId: i.id,
        status: i.status,
        correlation: i.correlation ?? null,
        evidence: i.evidence ?? null,
      })),
    }

    entries.push(entryRecord)
    buckets[status].push({
      entryKey: entryRecord.entryKey,
      manifestHarness: entryRecord.manifestHarness,
      runnerHarness: entryRecord.runnerHarness,
      harness: entryRecord.harness,
      entryId: entryRecord.entryId,
      entryDisplayName: entryRecord.entryDisplayName,
      status: entryRecord.status,
      blockReason: entryRecord.blockReason,
      reason: entryRecord.reason,
      taskIds: entryRecord.taskIds,
      taskCount: entryRecord.taskCount,
      passedTaskCount: entryRecord.passedTaskCount,
    })
  }

  const hasFunctionalFailure =
    buckets.functional_failure.length > 0 ||
    preflightStatus === 'failed' ||
    preflightStatus === MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE ||
    concurrencyStatus === MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE ||
    cleanupOk === false

  const hasEnvironmentBlocked =
    buckets.environment_blocked.length > 0 ||
    preflightStatus === MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED ||
    concurrencyStatus === MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED

  const hasMissingEvidence =
    buckets.missing_evidence.length > 0 ||
    concurrencyStatus === MULTI_AGENT_STATUSES.MISSING_EVIDENCE

  const hasNotRun =
    buckets.not_run.length > 0 ||
    preflightStatus === MULTI_AGENT_STATUSES.NOT_RUN ||
    concurrencyStatus === MULTI_AGENT_STATUSES.NOT_RUN

  const allRequiredEntriesPassed =
    entries.length === matrix.entries.length &&
    buckets.passed.length === matrix.entries.length &&
    buckets.functional_failure.length === 0 &&
    buckets.environment_blocked.length === 0 &&
    buckets.missing_evidence.length === 0 &&
    buckets.not_run.length === 0

  let overallStatus
  if (hasFunctionalFailure) {
    overallStatus = MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE
  } else if (hasEnvironmentBlocked) {
    overallStatus = MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED
  } else if (hasMissingEvidence) {
    overallStatus = MULTI_AGENT_STATUSES.MISSING_EVIDENCE
  } else if (hasNotRun) {
    overallStatus = MULTI_AGENT_STATUSES.NOT_RUN
  } else if (allRequiredEntriesPassed && budgetWithinLimits) {
    overallStatus = MULTI_AGENT_STATUSES.PASSED
  } else {
    overallStatus = MULTI_AGENT_STATUSES.NOT_RUN
  }

  const decisionReasons = []
  if (buckets.functional_failure.length > 0) {
    decisionReasons.push(
      `Confirmed functional failure(s) in ${buckets.functional_failure.map(e => e.entryKey).join(', ')} block release.`,
    )
  }
  if (preflightStatus === 'failed' || preflightStatus === MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE) {
    decisionReasons.push('Candidate package or isolated instance preflight failed.')
  }
  if (concurrencyStatus === MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE) {
    decisionReasons.push('Concurrent multi-agent interleaving verification detected a functional defect.')
  }
  if (cleanupOk === false) {
    decisionReasons.push('Scoped cleanup detected leftover run resources or mutated personal paths.')
  }
  if (buckets.environment_blocked.length > 0) {
    decisionReasons.push(
      `Environment-blocked entries (${buckets.environment_blocked.length}): ${buckets.environment_blocked.map(e => `${e.entryKey}[${e.blockReason}]`).join(', ')}.`,
    )
  }
  if (buckets.missing_evidence.length > 0) {
    decisionReasons.push(
      `Missing required evidence for ${buckets.missing_evidence.length} entry/entries: ${buckets.missing_evidence.map(e => e.entryKey).join(', ')}.`,
    )
  }
  if (buckets.not_run.length > 0) {
    decisionReasons.push(
      `Not executed entries (${buckets.not_run.length}): ${buckets.not_run.map(e => e.entryKey).join(', ')}.`,
    )
  }
  if (!budgetWithinLimits) {
    decisionReasons.push('Run exceeded configured invocation, cost, or duration budget limits.')
  }

  const canRelease = overallStatus === MULTI_AGENT_STATUSES.PASSED
  const blocksRelease = hasFunctionalFailure
  const manualSkipAllowed = !canRelease && !blocksRelease

  const summary = {
    requiredEntries: matrix.entries.length,
    observedEntries: entries.filter(e => e.taskCount > 0).length,
    total: entries.length,
    passed: buckets.passed.length,
    environment_blocked: buckets.environment_blocked.length,
    not_run: buckets.not_run.length,
    missing_evidence: buckets.missing_evidence.length,
    functional_failure: buckets.functional_failure.length,
  }

  return {
    overallStatus,
    allRequiredEntriesPassed,
    requiredEntriesCount: matrix.entries.length,
    observedEntriesCount: summary.observedEntries,
    entries,
    buckets,
    summary,
    missingEntries: buckets.missing_evidence.map(e => e.entryKey),
    releaseDecision: {
      canRelease,
      blocksRelease,
      manualSkipAllowed,
      reasons: decisionReasons,
    },
  }
}

export function verifyConcurrentInterleaving({
  expectedOwners = {},
  snapshot = null,
  postResolve = null,
} = {}) {
  const violations = []
  const sessions = Array.isArray(snapshot?.sessions) ? snapshot.sessions : []
  const attentionQueue = Array.isArray(snapshot?.attentionQueue) ? snapshot.attentionQueue : []
  const groupCounts = snapshot?.groupCounts && typeof snapshot.groupCounts === 'object' ? snapshot.groupCounts : null
  const notifications = Array.isArray(snapshot?.notifications) ? snapshot.notifications : []

  // 1. Session ownership + ADR-0007 subagent folding
  const ownershipViolations = []
  const observedBySessionId = new Map()
  for (const s of sessions) {
    if (!s || typeof s !== 'object' || !s.sessionId) {
      ownershipViolations.push({ code: 'missing_session_id', message: 'Observed session is missing sessionId.' })
      continue
    }
    if (s.isSubagent === true || s.parentSessionId) {
      ownershipViolations.push({
        code: 'leaked_subagent_session',
        sessionId: s.sessionId,
        message: `Subagent "${s.sessionId}" appeared as a standalone top-level session instead of folding into its owning session.`,
      })
      continue
    }
    if (observedBySessionId.has(s.sessionId)) {
      ownershipViolations.push({
        code: 'duplicate_top_level_session',
        sessionId: s.sessionId,
        message: `Duplicate top-level session entry observed for "${s.sessionId}".`,
      })
    }
    observedBySessionId.set(s.sessionId, s)

    const expected = expectedOwners[s.sessionId]
    if (expected) {
      const actualHarness = normalizeHarnessId(s.harness)
      const expectedHarness = normalizeHarnessId(expected.harness)
      if (expectedHarness && actualHarness !== expectedHarness) {
        ownershipViolations.push({
          code: 'session_ownership_mismatch',
          sessionId: s.sessionId,
          message: `Session "${s.sessionId}" attributed to "${s.harness}" instead of expected "${expected.harness}".`,
        })
      }
      if (expected.entryKind && s.entryKind && s.entryKind !== expected.entryKind) {
        ownershipViolations.push({
          code: 'entry_ownership_mismatch',
          sessionId: s.sessionId,
          message: `Session "${s.sessionId}" entryKind "${s.entryKind}" != expected "${expected.entryKind}".`,
        })
      }
    }
  }
  for (const [expectedSid, expected] of Object.entries(expectedOwners)) {
    if (!observedBySessionId.has(expectedSid)) {
      ownershipViolations.push({
        code: 'missing_expected_session',
        sessionId: expectedSid,
        message: `Expected concurrent session "${expectedSid}" (${expected?.harness ?? 'unknown'}) missing from observed snapshot.`,
      })
    }
  }
  violations.push(...ownershipViolations)

  // 2. Attention Queue ordering & uniqueness
  const queueViolations = []
  const seenQueueIds = new Set()
  let lastRank = -1
  for (const item of attentionQueue) {
    const sid = item?.sessionId
    if (!sid) {
      queueViolations.push({ code: 'queue_missing_session_id', message: 'Attention Queue item missing sessionId.' })
      continue
    }
    if (seenQueueIds.has(sid)) {
      queueViolations.push({
        code: 'duplicate_queue_item',
        sessionId: sid,
        message: `Session "${sid}" appeared more than once in Attention Queue.`,
      })
    }
    seenQueueIds.add(sid)

    if (item.isSubagent === true || item.parentSessionId) {
      queueViolations.push({
        code: 'subagent_in_attention_queue',
        sessionId: sid,
        message: `Subagent "${sid}" must not appear independently in Attention Queue.`,
      })
    }

    const rank = ATTENTION_QUEUE_PRIORITY[item.status]
    if (rank === undefined) {
      queueViolations.push({
        code: 'non_attention_status_in_queue',
        sessionId: sid,
        message: `Attention Queue item "${sid}" has non-attention status "${item.status}".`,
      })
    } else if (rank < lastRank) {
      queueViolations.push({
        code: 'attention_queue_order_violation',
        sessionId: sid,
        message: `Attention Queue out of order: "${sid}" (${item.status}, priority ${rank}) appeared after lower-urgency priority ${lastRank}.`,
      })
    } else {
      lastRank = rank
    }
  }
  violations.push(...queueViolations)

  // 3. Group counts consistency
  const groupCountViolations = []
  const topLevelSessions = [...observedBySessionId.values()]
  const computedCounts = {
    waiting_input: topLevelSessions.filter(s => s.status === 'waiting_input' || s.status === 'question' || s.status === 'approval').length,
    error: topLevelSessions.filter(s => s.status === 'error').length,
    pending_review: topLevelSessions.filter(s => s.status === 'pending_review' || s.status === 'finished').length,
    working: topLevelSessions.filter(s => s.status === 'working').length,
  }
  computedCounts.totalPending = computedCounts.waiting_input + computedCounts.error + computedCounts.pending_review

  if (!groupCounts) {
    groupCountViolations.push({ code: 'missing_group_counts', message: 'Snapshot is missing groupCounts.' })
  } else {
    for (const key of ['waiting_input', 'error', 'pending_review', 'working', 'totalPending']) {
      if (groupCounts[key] !== undefined && groupCounts[key] !== computedCounts[key]) {
        groupCountViolations.push({
          code: 'group_count_mismatch',
          field: key,
          message: `groupCounts.${key} (${groupCounts[key]}) != actual (${computedCounts[key]}).`,
        })
      }
    }
  }
  violations.push(...groupCountViolations)

  // 4. Notification deduplication
  const dedupViolations = []
  const seenNotifKeys = new Set()
  for (const n of notifications) {
    const key = `${n?.sessionId ?? ''}::${n?.turnId ?? ''}::${n?.kind ?? n?.status ?? ''}`
    if (seenNotifKeys.has(key)) {
      dedupViolations.push({
        code: 'duplicate_notification',
        sessionId: n?.sessionId ?? null,
        message: `Duplicate notification emitted for key "${key}".`,
      })
    }
    seenNotifKeys.add(key)
  }
  violations.push(...dedupViolations)

  // 5. Remaining pending items after resolving one item
  const postResolveViolations = []
  if (postResolve) {
    const resolvedSid = postResolve.resolvedSessionId
    const postQueue = Array.isArray(postResolve.attentionQueue) ? postResolve.attentionQueue : []
    const postQueueIds = new Set(postQueue.map(i => i.sessionId))

    if (resolvedSid && postQueueIds.has(resolvedSid)) {
      postResolveViolations.push({
        code: 'resolved_item_still_pending',
        sessionId: resolvedSid,
        message: `Resolved session "${resolvedSid}" remained in Attention Queue after resolution.`,
      })
    }

    const expectedRemainingIds = [...seenQueueIds].filter(id => id !== resolvedSid)
    for (const sid of expectedRemainingIds) {
      if (!postQueueIds.has(sid)) {
        postResolveViolations.push({
          code: 'sibling_pending_item_dropped',
          sessionId: sid,
          message: `Resolving "${resolvedSid}" unexpectedly dropped sibling pending session "${sid}" from Attention Queue.`,
        })
      }
    }

    if (postResolve.unresolvedApprovalArtifactsPresent === true) {
      postResolveViolations.push({
        code: 'premature_unapproved_side_effect',
        message: 'An artifact or side effect from an unresolved approval request appeared prior to user approval.',
      })
    }
  }
  violations.push(...postResolveViolations)

  const ok = violations.length === 0
  return {
    ok,
    status: ok ? MULTI_AGENT_STATUSES.PASSED : MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE,
    checks: {
      sessionOwnership: { ok: ownershipViolations.length === 0, violations: ownershipViolations },
      attentionQueueOrder: { ok: queueViolations.length === 0, violations: queueViolations },
      groupCounts: { ok: groupCountViolations.length === 0, computed: computedCounts, reported: groupCounts, violations: groupCountViolations },
      notificationDedup: { ok: dedupViolations.length === 0, uniqueNotifications: seenNotifKeys.size, totalNotifications: notifications.length, violations: dedupViolations },
      remainingPendingAfterResolve: { ok: postResolveViolations.length === 0, violations: postResolveViolations },
    },
    violations,
  }
}

export async function runConcurrentMultiAgentCheck(options = {}) {
  const startMs = Date.now()
  const participants = Array.isArray(options.participants) ? options.participants : []
  const signal = options.signal ?? null
  const budgetGuard = options.budgetGuard ?? null

  if (participants.length < 2) {
    return {
      status: MULTI_AGENT_STATUSES.NOT_RUN,
      reason: 'Concurrent multi-agent check requires at least 2 active harness participants.',
      participantResults: {},
      checks: {
        sessionOwnership: { ok: false, violations: [] },
        attentionQueueOrder: { ok: false, violations: [] },
        groupCounts: { ok: false, violations: [] },
        notificationDedup: { ok: false, violations: [] },
        remainingPendingAfterResolve: { ok: false, violations: [] },
        failureIsolation: { ok: true, isolatedFailures: [], preservedPeers: [] },
      },
      violations: [],
      invocations: 0,
      costUsd: 0,
      durationMs: Math.max(0, Date.now() - startMs),
    }
  }

  const settled = await Promise.allSettled(
    participants.map(async participant => {
      const pStart = Date.now()
      const res = await participant.run({
        projectDir: options.projectDir,
        profileDir: options.profileDir,
        instance: options.instance,
        signal,
        registerChildPid: options.registerChildPid,
        registerTempPath: options.registerTempPath,
      })
      return {
        participant,
        res,
        durationMs: Math.max(0, Date.now() - pStart),
      }
    }),
  )

  const participantResults = {}
  const expectedOwners = {}
  const isolatedFailures = []
  const preservedPeers = []
  let totalInvocations = 0
  let totalCostUsd = 0

  for (let i = 0; i < participants.length; i += 1) {
    const p = participants[i]
    const key = normalizeHarnessId(p.harness) ?? `participant-${i + 1}`
    const outcome = settled[i]

    if (outcome.status === 'rejected') {
      const message = outcome.reason instanceof Error ? outcome.reason.message : String(outcome.reason)
      participantResults[key] = {
        harness: key,
        entryKind: p.entryKind ?? 'default',
        sessionId: p.sessionId ?? null,
        turnId: p.turnId ?? null,
        status: MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE,
        reason: message,
        invocations: 1,
        costUsd: 0,
      }
      totalInvocations += 1
      isolatedFailures.push({ harness: key, reason: message })
      continue
    }

    const { res, durationMs } = outcome.value
    const inv = Number.isInteger(res?.invocations) && res.invocations >= 0 ? res.invocations : 1
    const cost = Number.isFinite(res?.costUsd) && res.costUsd >= 0 ? res.costUsd : 0
    totalInvocations += inv
    totalCostUsd = Number((totalCostUsd + cost).toFixed(6))

    if (res?.environmentBlocked) {
      participantResults[key] = {
        harness: key,
        entryKind: p.entryKind ?? res.entryKind ?? 'default',
        sessionId: res.sessionId ?? p.sessionId ?? null,
        turnId: res.turnId ?? p.turnId ?? null,
        status: MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED,
        blockReason: classifyEnvironmentBlockReason(res.reason),
        reason: res.reason ?? 'Environment blocked during concurrent run.',
        invocations: inv,
        costUsd: cost,
        durationMs,
      }
    } else if (res?.status === MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE || res?.ok === false) {
      const reason = res.reason ?? `Concurrent participant "${key}" reported functional failure.`
      participantResults[key] = {
        harness: key,
        entryKind: p.entryKind ?? res.entryKind ?? 'default',
        sessionId: res.sessionId ?? p.sessionId ?? null,
        turnId: res.turnId ?? p.turnId ?? null,
        status: MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE,
        reason,
        invocations: inv,
        costUsd: cost,
        durationMs,
      }
      isolatedFailures.push({ harness: key, reason })
    } else {
      const sid = res?.sessionId ?? p.sessionId ?? null
      const tid = res?.turnId ?? p.turnId ?? null
      participantResults[key] = {
        harness: key,
        entryKind: p.entryKind ?? res?.entryKind ?? 'default',
        sessionId: sid,
        turnId: tid,
        status: MULTI_AGENT_STATUSES.PASSED,
        reason: 'Concurrent participant executed cleanly.',
        invocations: inv,
        costUsd: cost,
        durationMs,
      }
      preservedPeers.push(key)
      if (sid) {
        expectedOwners[sid] = {
          harness: key,
          entryKind: p.entryKind ?? res?.entryKind ?? null,
        }
      }
    }
  }

  if (budgetGuard && typeof budgetGuard.recordUsage === 'function') {
    budgetGuard.recordUsage({ invocations: totalInvocations, costUsd: totalCostUsd })
  }

  const snapshot = typeof options.observeSnapshot === 'function'
    ? await options.observeSnapshot({ participantResults, expectedOwners })
    : null

  let resolveMeta = null
  if (typeof options.resolveInterleaved === 'function') {
    resolveMeta = await options.resolveInterleaved({ participantResults, snapshot })
  }

  const rawPostResolve = typeof options.observePostResolve === 'function'
    ? await options.observePostResolve({ participantResults, snapshot, resolveMeta })
    : null

  const postResolve = rawPostResolve
    ? {
        ...rawPostResolve,
        resolvedSessionId: rawPostResolve.resolvedSessionId ?? resolveMeta?.resolvedSessionId ?? null,
        unresolvedApprovalArtifactsPresent:
          rawPostResolve.unresolvedApprovalArtifactsPresent ??
          resolveMeta?.unresolvedApprovalArtifactsPresent ??
          false,
      }
    : null

  const interleaving = snapshot
    ? verifyConcurrentInterleaving({ expectedOwners, snapshot, postResolve })
    : {
        ok: false,
        status: MULTI_AGENT_STATUSES.MISSING_EVIDENCE,
        checks: {
          sessionOwnership: { ok: false, violations: [{ code: 'missing_snapshot', message: 'No concurrent snapshot observed.' }] },
          attentionQueueOrder: { ok: false, violations: [] },
          groupCounts: { ok: false, violations: [] },
          notificationDedup: { ok: false, violations: [] },
          remainingPendingAfterResolve: { ok: false, violations: [] },
        },
        violations: [{ code: 'missing_snapshot', message: 'No concurrent snapshot observed.' }],
      }

  const failureIsolationOk = Object.keys(participantResults).length === participants.length
  const hasParticipantFailure = isolatedFailures.length > 0
  const hasEnvBlocked = Object.values(participantResults).some(r => r.status === MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED)

  let overallStatus
  if (hasParticipantFailure || !interleaving.ok || !failureIsolationOk) {
    overallStatus = interleaving.status === MULTI_AGENT_STATUSES.MISSING_EVIDENCE && !hasParticipantFailure
      ? MULTI_AGENT_STATUSES.MISSING_EVIDENCE
      : MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE
  } else if (hasEnvBlocked) {
    overallStatus = MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED
  } else {
    overallStatus = MULTI_AGENT_STATUSES.PASSED
  }

  return {
    status: overallStatus,
    participantResults,
    checks: {
      ...interleaving.checks,
      failureIsolation: {
        ok: failureIsolationOk,
        isolatedFailures,
        preservedPeers,
      },
    },
    violations: [
      ...interleaving.violations,
      ...isolatedFailures.map(f => ({
        code: 'participant_execution_failure',
        harness: f.harness,
        message: f.reason,
      })),
    ],
    invocations: totalInvocations,
    costUsd: totalCostUsd,
    durationMs: Math.max(0, Date.now() - startMs),
  }
}

export function exitCodeForMultiAgentStatus(status) {
  switch (status) {
    case MULTI_AGENT_STATUSES.PASSED:
      return ACCEPTANCE_EXIT_CODES.PASSED
    case MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE:
      return ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE
    case MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED:
      return ACCEPTANCE_EXIT_CODES.ENVIRONMENT_BLOCKED
    case MULTI_AGENT_STATUSES.MISSING_EVIDENCE:
    case MULTI_AGENT_STATUSES.NOT_RUN:
    default:
      return ACCEPTANCE_EXIT_CODES.NOT_RUN
  }
}

function escapeHtml(value) {
  if (value === null || value === undefined) return ''
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

const STATUS_BADGE_COLORS = {
  passed: '#15803d',
  functional_failure: '#b91c1c',
  environment_blocked: '#7e22ce',
  missing_evidence: '#b45309',
  not_run: '#6b7280',
  failed: '#b91c1c',
}

function renderStatusBadge(status) {
  const color = STATUS_BADGE_COLORS[status] ?? '#374151'
  return `<span class="badge" style="background:${color}">${escapeHtml(status)}</span>`
}

export function buildMultiAgentAcceptanceReport(inputs = {}, sanitizeOptions = {}) {
  const matrix = inputs.matrix
  const items = Array.isArray(inputs.items) ? inputs.items : []
  const preflight = inputs.preflight ?? { status: MULTI_AGENT_STATUSES.PASSED, checks: [] }
  const multiAgentConcurrency = inputs.multiAgentConcurrency ?? {
    status: MULTI_AGENT_STATUSES.NOT_RUN,
    checks: {},
    participantResults: {},
    violations: [],
  }
  const cleanup = inputs.cleanup ?? {
    ok: true,
    dailyDataUntouched: true,
    removedPaths: [],
    terminatedPids: [],
    leftoverPaths: [],
    leftoverPids: [],
    mutatedPersonalPaths: [],
  }

  const budgetLimits = inputs.budgetLimits ?? inputs.budget?.limits ?? {
    maxInvocations: 50,
    maxCostUsd: 3.0,
    maxDurationMs: 600000,
    perTaskTimeoutMs: 60000,
  }
  const budgetActualUsage = inputs.budgetActualUsage ?? inputs.budget?.usage ?? {
    invocations: items.reduce((s, i) => s + (Number.isFinite(i.invocations) ? i.invocations : 0), 0),
    costUsd: Number(items.reduce((s, i) => s + (Number.isFinite(i.costUsd) ? i.costUsd : 0), 0).toFixed(6)),
    durationMs: Number.isFinite(inputs.durationMs) ? inputs.durationMs : 0,
  }

  const budgetWithinLimits =
    (budgetLimits.maxInvocations == null || budgetActualUsage.invocations <= budgetLimits.maxInvocations) &&
    (budgetLimits.maxCostUsd == null || budgetActualUsage.costUsd <= budgetLimits.maxCostUsd + 1e-9) &&
    (budgetLimits.maxDurationMs == null || budgetActualUsage.durationMs <= budgetLimits.maxDurationMs)

  const matrixEval = evaluateMatrixCompleteness({
    matrix,
    items,
    preflightStatus: preflight.status ?? MULTI_AGENT_STATUSES.PASSED,
    concurrencyStatus: multiAgentConcurrency.status ?? MULTI_AGENT_STATUSES.PASSED,
    cleanupOk: cleanup.ok !== false && cleanup.dailyDataUntouched !== false,
    budgetWithinLimits,
  })

  const exitCode = exitCodeForMultiAgentStatus(matrixEval.overallStatus)
  const candidate = {
    commit: inputs.candidate?.commit ?? null,
    version: inputs.candidate?.version ?? null,
    build: inputs.candidate?.build ?? null,
    bundleId: inputs.candidate?.bundleId ?? 'org.agentdeck.t3control',
    zipSha256: inputs.candidate?.zipSha256 ?? null,
    source: inputs.candidate?.source ?? null,
    zipFilename: inputs.candidate?.zipFilename ?? null,
    bundledNodeVersion: inputs.candidate?.bundledNodeVersion ?? null,
  }

  const rawReport = {
    schemaVersion: 1,
    kind: 'multi-agent-release-acceptance',
    releaseTaskId: inputs.releaseTaskId ?? inputs.taskId ?? null,
    releaseRunId: inputs.releaseRunId ?? null,
    taskId: inputs.taskId ?? inputs.releaseTaskId ?? null,
    startedAt: inputs.startedAt ?? new Date().toISOString(),
    finishedAt: inputs.finishedAt ?? new Date().toISOString(),
    durationMs: Number.isFinite(inputs.durationMs) ? inputs.durationMs : budgetActualUsage.durationMs,
    overallStatus: matrixEval.overallStatus,
    exitCode,
    candidate,
    instance: inputs.instance ?? null,
    toolVersions: inputs.toolVersions ?? {},
    authorization: inputs.authorization ?? {
      explicitReleaseAcceptance: false,
      allowRealModels: false,
      realModelInvocationsCount: 0,
    },
    budgetLimits,
    budgetActualUsage,
    budget: {
      limits: budgetLimits,
      usage: budgetActualUsage,
      withinLimits: budgetWithinLimits,
      stoppedReason: inputs.stoppedReason ?? inputs.budget?.stoppedReason ?? null,
    },
    preflight,
    requiredEntriesCount: matrixEval.requiredEntriesCount,
    observedEntriesCount: matrixEval.observedEntriesCount,
    allRequiredEntriesPassed: matrixEval.allRequiredEntriesPassed,
    missingEntries: matrixEval.missingEntries,
    summary: matrixEval.summary,
    buckets: matrixEval.buckets,
    entries: matrixEval.entries,
    items,
    multiAgentConcurrency,
    delegatedToIsolatedReplay: matrix?.delegatedToIsolatedReplay ?? DELEGATED_TO_ISOLATED_REPLAY,
    cleanup,
    releaseDecision: matrixEval.releaseDecision,
  }

  return sanitizeAcceptanceReport(rawReport, sanitizeOptions)
}

export function renderMultiAgentAcceptanceHtmlReport(report, options = {}) {
  const sanitized = report?.redacted ? report : sanitizeAcceptanceReport(report, options)
  const summary = sanitized.summary ?? {
    requiredEntries: 0,
    passed: 0,
    environment_blocked: 0,
    not_run: 0,
    missing_evidence: 0,
    functional_failure: 0,
  }
  const candidate = sanitized.candidate ?? {}
  const budgetLimits = sanitized.budgetLimits ?? sanitized.budget?.limits ?? {}
  const budgetActualUsage = sanitized.budgetActualUsage ?? sanitized.budget?.usage ?? {}
  const decision = sanitized.releaseDecision ?? { canRelease: false, blocksRelease: false, manualSkipAllowed: false, reasons: [] }

  const entryRows = (sanitized.entries ?? [])
    .map(entry => `<tr data-entry-key="${escapeHtml(entry.entryKey)}" data-entry-status="${escapeHtml(entry.status)}">
  <td><code>${escapeHtml(entry.entryKey)}</code></td>
  <td>${escapeHtml(entry.harnessDisplayName ?? entry.harness)}</td>
  <td>${escapeHtml(entry.entryDisplayName ?? entry.entryId)}</td>
  <td>${renderStatusBadge(entry.status)}${entry.blockReason ? ` <small>(${escapeHtml(entry.blockReason)})</small>` : ''}</td>
  <td>${escapeHtml(entry.passedTaskCount ?? 0)}/${escapeHtml(entry.taskCount ?? 0)}</td>
  <td>${escapeHtml(entry.reason ?? '')}</td>
</tr>`)
    .join('\n')

  const toolRows = Object.entries(sanitized.toolVersions ?? {})
    .map(([tool, version]) => `<tr><td><code>${escapeHtml(tool)}</code></td><td><code>${escapeHtml(version ?? 'unavailable')}</code></td></tr>`)
    .join('\n')

  const concurrencyChecks = sanitized.multiAgentConcurrency?.checks ?? {}
  const concurrencyRows = Object.entries(concurrencyChecks)
    .map(([name, detail]) => `<tr><td><code>${escapeHtml(name)}</code></td><td>${renderStatusBadge(detail?.ok ? 'passed' : 'functional_failure')}</td><td>${escapeHtml(detail?.violations?.map(v => v.message).join('; ') || 'ok')}</td></tr>`)
    .join('\n')

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>AgentDeck Multi-Agent Release Acceptance — ${escapeHtml(sanitized.overallStatus)}</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; margin: 24px; color: #111827; background: #f9fafb; }
  .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(140px, 1fr)); gap: 12px; margin: 16px 0; }
  .card { background: #fff; border: 1px solid #e5e7eb; border-radius: 8px; padding: 12px; }
  .label { font-size: 12px; color: #6b7280; text-transform: uppercase; }
  .value { font-size: 22px; font-weight: 700; margin-top: 4px; }
  .badge { display: inline-block; color: #fff; font-size: 12px; font-weight: 600; padding: 2px 8px; border-radius: 999px; }
  table { width: 100%; border-collapse: collapse; background: #fff; border: 1px solid #e5e7eb; margin: 12px 0; font-size: 13px; }
  th, td { text-align: left; padding: 8px 10px; border-bottom: 1px solid #e5e7eb; }
  th { background: #f3f4f6; }
</style>
</head>
<body data-overall-status="${escapeHtml(sanitized.overallStatus)}" data-can-release="${escapeHtml(String(Boolean(decision.canRelease)))}" data-blocks-release="${escapeHtml(String(Boolean(decision.blocksRelease)))}" data-redacted="${escapeHtml(String(Boolean(sanitized.redacted)))}">
  <h1>AgentDeck Multi-Agent Release Acceptance ${renderStatusBadge(sanitized.overallStatus)}</h1>
  <p>
    Release Task: <code>${escapeHtml(sanitized.releaseTaskId ?? 'local')}</code> ·
    Release Run: <code>${escapeHtml(sanitized.releaseRunId ?? 'local')}</code> ·
    Commit: <code>${escapeHtml(candidate.commit ?? 'unknown')}</code> ·
    Version: <code>${escapeHtml(candidate.version ?? 'unknown')}</code> (build <code>${escapeHtml(candidate.build ?? '?')}</code>) ·
    ZIP SHA-256: <code>${escapeHtml(candidate.zipSha256 ?? 'uncomputed')}</code> ·
    Source: <code>${escapeHtml(candidate.source ?? 'unknown')}</code>
  </p>
  <p>
    Release Decision: <strong>canRelease=${escapeHtml(String(Boolean(decision.canRelease)))}</strong> ·
    blocksRelease=<code>${escapeHtml(String(Boolean(decision.blocksRelease)))}</code> ·
    manualSkipAllowed=<code>${escapeHtml(String(Boolean(decision.manualSkipAllowed)))}</code>
  </p>
  <section class="grid">
    <div class="card"><div class="label">Required Entries</div><div class="value">${escapeHtml(summary.requiredEntries ?? 15)}</div></div>
    <div class="card"><div class="label">passed</div><div class="value">${escapeHtml(summary.passed)}</div></div>
    <div class="card"><div class="label">functional_failure</div><div class="value">${escapeHtml(summary.functional_failure)}</div></div>
    <div class="card"><div class="label">environment_blocked</div><div class="value">${escapeHtml(summary.environment_blocked)}</div></div>
    <div class="card"><div class="label">missing_evidence</div><div class="value">${escapeHtml(summary.missing_evidence)}</div></div>
    <div class="card"><div class="label">not_run</div><div class="value">${escapeHtml(summary.not_run)}</div></div>
  </section>
  <p>
    Budget: invocations=${escapeHtml(budgetActualUsage.invocations ?? 0)}/${escapeHtml(budgetLimits.maxInvocations ?? '?')} ·
    cost=$${escapeHtml(budgetActualUsage.costUsd ?? 0)}/$${escapeHtml(budgetLimits.maxCostUsd ?? '?')} ·
    duration=${escapeHtml(budgetActualUsage.durationMs ?? 0)}ms/${escapeHtml(budgetLimits.maxDurationMs ?? '?')}ms
  </p>
  <h2>15 Required Entry Points</h2>
  <table>
    <thead><tr><th>Entry Key</th><th>Harness</th><th>Entry Point</th><th>Status</th><th>Tasks</th><th>Detail</th></tr></thead>
    <tbody>${entryRows}</tbody>
  </table>
  <h2>Concurrent Multi-Agent Interleaving</h2>
  <p>Status: ${renderStatusBadge(sanitized.multiAgentConcurrency?.status ?? 'not_run')}</p>
  <table>
    <thead><tr><th>Check</th><th>Status</th><th>Detail</th></tr></thead>
    <tbody>${concurrencyRows}</tbody>
  </table>
  <h2>Tool Versions</h2>
  <table>
    <thead><tr><th>Harness</th><th>Version</th></tr></thead>
    <tbody>${toolRows}</tbody>
  </table>
</body>
</html>
`
  return sanitizeText(html, options)
}

export function formatMultiAgentAcceptanceSummaryText(report, options = {}) {
  const sanitized = report?.redacted ? report : sanitizeAcceptanceReport(report, options)
  const s = sanitized.summary ?? {}
  const c = sanitized.candidate ?? {}
  const d = sanitized.releaseDecision ?? {}
  const bl = sanitized.budgetLimits ?? sanitized.budget?.limits ?? {}
  const bu = sanitized.budgetActualUsage ?? sanitized.budget?.usage ?? {}
  const lines = [
    `AgentDeck Multi-Agent Release Acceptance: ${sanitized.overallStatus}`,
    `  Release Task / Run: ${sanitized.releaseTaskId ?? 'local'} / ${sanitized.releaseRunId ?? 'local'}`,
    `  Commit / Version:   ${c.commit ?? 'unknown'} / ${c.version ?? 'unknown'} (build ${c.build ?? '?'})`,
    `  ZIP SHA-256:        ${c.zipSha256 ?? 'uncomputed'}`,
    `  Source:             ${c.source ?? 'unknown'}`,
    `  Release Decision:   canRelease=${Boolean(d.canRelease)} blocksRelease=${Boolean(d.blocksRelease)} manualSkipAllowed=${Boolean(d.manualSkipAllowed)}`,
    `  Entries (15 req):   passed=${s.passed ?? 0} functional_failure=${s.functional_failure ?? 0} environment_blocked=${s.environment_blocked ?? 0} missing_evidence=${s.missing_evidence ?? 0} not_run=${s.not_run ?? 0}`,
    `  Concurrency Check:  ${sanitized.multiAgentConcurrency?.status ?? 'not_run'}`,
    `  Budget:             invocations=${bu.invocations ?? 0}/${bl.maxInvocations ?? '?'} cost=$${bu.costUsd ?? 0}/$${bl.maxCostUsd ?? '?'} duration=${bu.durationMs ?? 0}ms/${bl.maxDurationMs ?? '?'}ms`,
  ]
  if (Array.isArray(d.reasons) && d.reasons.length > 0) {
    lines.push('  Decision Reasons:')
    for (const r of d.reasons) {
      lines.push(`    - ${r}`)
    }
  }
  return sanitizeText(lines.join('\n') + '\n', options)
}

function isPathInsideDir(candidatePath, baseDir) {
  if (!candidatePath || !baseDir) return false
  const resolvedBase = resolve(baseDir)
  const resolvedCandidate = resolve(candidatePath)
  if (resolvedCandidate === resolvedBase) return true
  const rel = relative(resolvedBase, resolvedCandidate)
  return rel !== '' && !rel.startsWith('..') && !rel.startsWith('/')
}

async function pathExists(targetPath) {
  if (!targetPath) return false
  try {
    await lstat(targetPath)
    return true
  } catch {
    return false
  }
}

function isProcessAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false
  try {
    process.kill(pid, 0)
    return true
  } catch (error) {
    return error?.code === 'EPERM'
  }
}

async function reapProcess(pid, graceMs = 1000) {
  if (!Number.isInteger(pid) || pid <= 0 || pid === process.pid || !isProcessAlive(pid)) {
    return false
  }
  try {
    process.kill(pid, 'SIGTERM')
  } catch {
    return false
  }
  const deadline = Date.now() + graceMs
  while (Date.now() < deadline && isProcessAlive(pid)) {
    await delay(30)
  }
  if (isProcessAlive(pid)) {
    try {
      process.kill(pid, 'SIGKILL')
    } catch {
      // Already exited
    }
    const killDeadline = Date.now() + 400
    while (Date.now() < killDeadline && isProcessAlive(pid)) {
      await delay(25)
    }
  }
  return !isProcessAlive(pid)
}

async function snapshotPersonalPaths(paths) {
  const map = new Map()
  for (const p of paths) {
    try {
      const st = await lstat(p)
      map.set(p, { exists: true, ino: st.ino, size: st.size, mtimeMs: st.mtimeMs })
    } catch {
      map.set(p, { exists: false, ino: null, size: null, mtimeMs: null })
    }
  }
  return map
}

async function detectMutatedPersonalPaths(beforeMap) {
  const mutated = []
  for (const [p, before] of beforeMap.entries()) {
    let after
    try {
      const st = await lstat(p)
      after = { exists: true, ino: st.ino, size: st.size, mtimeMs: st.mtimeMs }
    } catch {
      after = { exists: false, ino: null, size: null, mtimeMs: null }
    }
    if (
      before.exists !== after.exists ||
      before.ino !== after.ino ||
      before.size !== after.size ||
      before.mtimeMs !== after.mtimeMs
    ) {
      mutated.push({ path: p, before, after })
    }
  }
  return mutated
}

async function runDriverTaskWithSignal(driverFn, context, { externalSignal, taskTimeoutMs, remainingRunMs }) {
  const taskController = new AbortController()
  let abortReasonCode = null
  let abortReasonMessage = null

  const onExternalAbort = () => {
    abortReasonCode = 'manual_abort'
    abortReasonMessage = externalSignal?.reason instanceof Error
      ? externalSignal.reason.message
      : (externalSignal?.reason ? String(externalSignal.reason) : 'Aborted by caller or signal')
    taskController.abort(new Error(abortReasonMessage))
  }

  if (externalSignal) {
    if (externalSignal.aborted) {
      onExternalAbort()
    } else {
      externalSignal.addEventListener('abort', onExternalAbort, { once: true })
    }
  }

  const effectiveMs = Math.max(1, Math.min(taskTimeoutMs, remainingRunMs))
  const isRunBudgetTimeout = remainingRunMs < taskTimeoutMs
  let timer = null

  const timeoutOrAbortPromise = new Promise((_, rejectPromise) => {
    if (taskController.signal.aborted) {
      rejectPromise(new Error(abortReasonMessage ?? 'aborted'))
      return
    }
    taskController.signal.addEventListener(
      'abort',
      () => rejectPromise(new Error(abortReasonMessage ?? 'aborted')),
      { once: true },
    )
    timer = setTimeout(() => {
      abortReasonCode = isRunBudgetTimeout ? 'max_duration_exceeded' : 'task_timeout'
      abortReasonMessage = isRunBudgetTimeout
        ? `Total run duration budget exceeded while executing "${context.task.id}".`
        : `Task "${context.task.id}" timed out after ${taskTimeoutMs}ms.`
      taskController.abort(new Error(abortReasonMessage))
    }, effectiveMs)
  })

  try {
    const result = await Promise.race([
      Promise.resolve().then(() => driverFn({ ...context, signal: taskController.signal })),
      timeoutOrAbortPromise,
    ])
    return { ok: true, result, abortReasonCode: null, abortReasonMessage: null }
  } catch (error) {
    return {
      ok: false,
      error,
      abortReasonCode: abortReasonCode ?? (taskController.signal.aborted ? 'manual_abort' : null),
      abortReasonMessage: abortReasonMessage ?? (error instanceof Error ? error.message : String(error)),
    }
  } finally {
    if (timer) clearTimeout(timer)
    if (externalSignal) externalSignal.removeEventListener('abort', onExternalAbort)
  }
}

export async function runMultiAgentReleaseAcceptance(options = {}, deps = {}) {
  const verifyPackage = deps.verifyPackage ?? verifyReleasePackage
  const launchIsolatedInstance = deps.launchIsolatedInstance ?? defaultLaunchIsolatedInstance

  const startedAt = new Date().toISOString()
  const startMs = Date.now()
  const cwd = options.cwd ?? process.cwd()
  const homeDir = options.homeDir ?? homedir()
  const env = options.env ?? process.env
  const releaseTaskId = options.releaseTaskId ?? options.taskId ?? `release-accept-${randomUUID().slice(0, 8)}`
  const releaseRunId = options.releaseRunId ?? `local-${randomUUID().slice(0, 8)}`
  const taskId = options.taskId ?? releaseTaskId
  const explicitReleaseAcceptance = Boolean(options.explicitReleaseAcceptance)
  const allowRealModels = Boolean(options.allowRealModels)
  const externalSignal = options.signal ?? null

  const matrix = await loadSupportedAcceptanceMatrix({
    manifestPath: options.manifestPath,
    manifest: options.manifest,
  })

  const registry = options.registry ?? createAcceptanceDriverRegistry({
    homeDir,
    env,
    cwd,
    ...(options.driverOptions ?? {}),
  })

  const driversMap = new Map(Object.entries(registry.drivers))
  if (options.drivers instanceof Map) {
    for (const [k, v] of options.drivers.entries()) driversMap.set(normalizeHarnessId(k) ?? k, v)
  } else if (options.drivers && typeof options.drivers === 'object') {
    for (const [k, v] of Object.entries(options.drivers)) driversMap.set(normalizeHarnessId(k) ?? k, v)
  }

  const probeTool = deps.probeTool ?? (async (harness, probeCtx) => {
    const runnerHarness = normalizeHarnessId(harness) ?? harness
    const fn = registry.probes[runnerHarness]
    if (typeof fn === 'function') {
      return fn(probeCtx)
    }
    return { harness: runnerHarness, available: false, authenticated: false, version: null, reason: `No probe for "${runnerHarness}".` }
  })

  let rawTasks = Array.isArray(options.tasks) ? options.tasks : null
  if (!rawTasks) {
    const plan = await registry.buildFullTaskPlan({
      manifest: options.manifest,
      manifestPath: options.manifestPath,
      harnesses: options.harnesses,
      invokesRealModel: options.invokesRealModel !== undefined ? Boolean(options.invokesRealModel) : true,
      includeSafeError: options.includeSafeError !== false,
    })
    rawTasks = plan.tasks
  }

  const normalizedTasks = rawTasks.map((t, idx) => {
    const runnerHarness = normalizeHarnessId(t.harness ?? t.manifestHarness) ?? 'unknown'
    const manifestHarness = toManifestHarnessId(runnerHarness)
    const entryKind = t.entryKind ?? t.entryId ?? 'default'
    const entryKey = t.entryKey ?? makeEntryKey(manifestHarness, entryKind)
    return {
      ...t,
      id: t.id ?? `task-${idx + 1}`,
      harness: runnerHarness,
      manifestHarness,
      entryKind,
      entryKey,
      taskKind: t.taskKind ?? t.id ?? `task-${idx + 1}`,
      invokesRealModel: t.invokesRealModel !== undefined ? Boolean(t.invokesRealModel) : true,
      estimatedCostUsd: Number.isFinite(t.estimatedCostUsd) ? t.estimatedCostUsd : 0,
      plannedInvocations: Number.isInteger(t.plannedInvocations) && t.plannedInvocations > 0 ? t.plannedInvocations : 1,
      expectedMonitorState: t.expectedMonitorState ?? 'completed',
      expectedUiStatus: t.expectedUiStatus ?? 'pending_review',
      expectedOutcome: t.expectedOutcome ?? 'completed',
    }
  })

  const targetHarnesses = Array.isArray(options.harnesses) && options.harnesses.length > 0
    ? [...new Set(options.harnesses.map(normalizeHarnessId))]
    : [...new Set(matrix.harnesses.map(h => h.runnerHarness))]

  const budgetOpts = options.budget ?? {}
  const budgetGuard = createBudgetGuard({
    allowedTasks: budgetOpts.allowedTasks ?? null,
    allowedHarnesses: budgetOpts.allowedHarnesses ?? null,
    maxInvocations: budgetOpts.maxInvocations ?? options.maxInvocations ?? 60,
    maxCostUsd: budgetOpts.maxCostUsd ?? options.maxCostUsd ?? 3.0,
    maxDurationMs: budgetOpts.maxDurationMs ?? options.maxDurationMs ?? 600000,
    perTaskTimeoutMs: budgetOpts.perTaskTimeoutMs ?? options.perTaskTimeoutMs ?? 60000,
    signal: externalSignal,
  })

  const defaultPersonalGuards = [
    join(homeDir, 'Library/Application Support/AgentDeck/preferences.json'),
    join(homeDir, '.agent-monitor/ingest.sock'),
  ]
  const personalPathsToGuard = Array.isArray(options.personalPathsToGuard)
    ? options.personalPathsToGuard
    : defaultPersonalGuards
  const personalBefore = await snapshotPersonalPaths(personalPathsToGuard)

  const preflightChecks = []
  const toolVersions = {}
  const items = []
  let stoppedReason = null
  let realModelInvocationsCount = 0
  let candidateMeta = {
    commit: options.commit ?? null,
    version: options.expectedVersion ?? null,
    build: options.expectedBuild ?? null,
    bundleId: options.expectedBundleId ?? 'org.agentdeck.t3control',
    zipSha256: options.expectedSha256 ?? null,
    source: options.source ?? null,
    zipFilename: options.zipPath ? options.zipPath.split('/').pop() : null,
    bundledNodeVersion: null,
  }
  let instanceMeta = null
  let multiAgentConcurrency = {
    status: MULTI_AGENT_STATUSES.NOT_RUN,
    reason: 'Concurrent multi-agent check did not run.',
    participantResults: {},
    checks: {},
    violations: [],
    invocations: 0,
    costUsd: 0,
    durationMs: 0,
  }

  const runPathsToRemove = new Set()
  const runPidsToReap = new Set()
  const allowedCleanupRoots = []
  let activeInstanceHandle = null
  let runWorkDir = null
  let profileDir = null
  let tempProjectDir = null

  const registerOwnedRoot = dirPath => {
    if (!dirPath) return
    const resolved = resolve(dirPath)
    allowedCleanupRoots.push(resolved)
    runPathsToRemove.add(resolved)
  }

  const safeRegisterTempPath = targetPath => {
    if (!targetPath) return
    const resolved = resolve(targetPath)
    if (allowedCleanupRoots.some(root => isPathInsideDir(resolved, root))) {
      runPathsToRemove.add(resolved)
    }
  }

  const registerChildPid = pid => {
    if (Number.isInteger(pid) && pid > 0 && pid !== process.pid) {
      runPidsToReap.add(pid)
    }
  }

  const markRemainingNotRun = (fromIndex, reasonObj) => {
    for (let i = fromIndex; i < normalizedTasks.length; i += 1) {
      const t = normalizedTasks[i]
      if (items.some(existing => existing.id === t.id)) continue
      items.push({
        id: t.id,
        harness: t.harness,
        manifestHarness: t.manifestHarness,
        entryKind: t.entryKind,
        entryKey: t.entryKey,
        taskKind: t.taskKind,
        status: MULTI_AGENT_STATUSES.NOT_RUN,
        durationMs: 0,
        invocations: 0,
        costUsd: 0,
        reason: reasonObj?.message ?? 'Not executed.',
        stopReason: reasonObj ?? null,
        correlation: null,
        evidence: null,
      })
    }
  }

  let cleanupSummary = null
  try {
    runWorkDir = await mkdtemp(join(tmpdir(), 'agentdeck-ma-accept-'))
    runWorkDir = await realpath(runWorkDir)
    registerOwnedRoot(runWorkDir)
    profileDir = join(runWorkDir, 'profile')
    tempProjectDir = join(runWorkDir, 'project')
    await mkdir(profileDir, { recursive: true, mode: 0o700 })
    await mkdir(tempProjectDir, { recursive: true, mode: 0o700 })
    profileDir = await realpath(profileDir)
    tempProjectDir = await realpath(tempProjectDir)

    // Preflight 1: Real model authorization gate
    const requiresRealModels = normalizedTasks.some(t => t.invokesRealModel)
    if (requiresRealModels) {
      const auth = evaluateRealModelAuthorization({ explicitReleaseAcceptance, allowRealModels }, env)
      if (!auth.authorized) {
        stoppedReason = {
          code: 'unauthorized_real_model_invocation',
          subcode: auth.code,
          message: auth.reason,
        }
        preflightChecks.push({
          id: 'authorization_gate',
          status: MULTI_AGENT_STATUSES.NOT_RUN,
          message: auth.reason,
          diagnostics: { code: auth.code },
        })
        markRemainingNotRun(0, stoppedReason)
      } else {
        preflightChecks.push({
          id: 'authorization_gate',
          status: MULTI_AGENT_STATUSES.PASSED,
          message: 'Explicit release-acceptance real-model opt-in verified.',
        })
      }
    } else {
      preflightChecks.push({
        id: 'authorization_gate',
        status: MULTI_AGENT_STATUSES.PASSED,
        message: 'Zero real-model invocation mode verified.',
      })
    }

    // Preflight 2: Candidate ZIP verification
    let extractedAppPath = null
    if (!stoppedReason) {
      const verifyResult = await verifyPackage({
        zipPath: options.zipPath,
        sha256File: options.sha256File,
        expectedSha256: options.expectedSha256,
        commit: options.commit,
        source: options.source,
        expectedSource: options.expectedSource,
        expectedVersion: options.expectedVersion,
        expectedBuild: options.expectedBuild,
        expectedBundleId: options.expectedBundleId,
        expectedNodeVersion: options.expectedNodeVersion,
        skipRuntime: true,
        keepTemp: true,
      })
      if (verifyResult?.workDir) {
        registerOwnedRoot(verifyResult.workDir)
      }
      if (verifyResult?.candidate) {
        candidateMeta = {
          commit: verifyResult.candidate.commit ?? candidateMeta.commit,
          version: verifyResult.candidate.actualVersion ?? verifyResult.candidate.expectedVersion ?? candidateMeta.version,
          build: verifyResult.candidate.actualBuild ?? verifyResult.candidate.expectedBuild ?? candidateMeta.build,
          bundleId: verifyResult.candidate.actualBundleId ?? verifyResult.candidate.expectedBundleId ?? candidateMeta.bundleId,
          zipSha256: verifyResult.candidate.zipSha256 ?? candidateMeta.zipSha256,
          source: verifyResult.candidate.source ?? candidateMeta.source,
          zipFilename: verifyResult.candidate.zipFilename ?? candidateMeta.zipFilename,
          bundledNodeVersion: verifyResult.candidate.bundledNodeVersion ?? null,
        }
      }

      if (!verifyResult?.ok) {
        const failedStepObj = (verifyResult?.steps ?? []).find(s => s.status !== 'passed')
        const isMissingZip = verifyResult?.failedStep === 'source_and_sha256' &&
          failedStepObj?.actual?.exists === false
        const status = isMissingZip ? MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED : MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE
        stoppedReason = {
          code: isMissingZip ? 'missing_candidate_zip' : 'candidate_package_verification_failed',
          failedStep: verifyResult?.failedStep ?? 'unknown',
          message: failedStepObj?.message ?? `Candidate package verification failed at ${verifyResult?.failedStep ?? 'unknown'}.`,
        }
        preflightChecks.push({
          id: 'package_source_and_verification',
          status,
          message: stoppedReason.message,
        })
        markRemainingNotRun(0, stoppedReason)
      } else {
        extractedAppPath = join(verifyResult.workDir, 'extracted', 'AgentDeck.app')
        preflightChecks.push({
          id: 'package_source_and_verification',
          status: MULTI_AGENT_STATUSES.PASSED,
          message: `Verified candidate ZIP (${candidateMeta.version} build ${candidateMeta.build}).`,
        })
      }
    }

    // Preflight 3: Launch isolated release AgentDeck instance & verify 5-tuple identity
    if (!stoppedReason && extractedAppPath) {
      const launched = await launchIsolatedInstance({
        appPath: extractedAppPath,
        profileDir,
        projectDir: tempProjectDir,
        startupTimeoutMs: options.startupTimeoutMs ?? 15000,
        shutdownTimeoutMs: options.shutdownTimeoutMs ?? 8000,
      })
      activeInstanceHandle = launched
      if (launched?.appPid) registerChildPid(launched.appPid)
      if (launched?.identity?.monitorChildPID) registerChildPid(launched.identity.monitorChildPID)
      if (launched?.identity?.socketPath) safeRegisterTempPath(launched.identity.socketPath)

      if (!launched?.ok) {
        stoppedReason = {
          code: 'instance_launch_failed',
          message: launched?.reason ?? 'Failed to launch isolated release AgentDeck instance.',
        }
        preflightChecks.push({
          id: 'running_instance_verification',
          status: MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE,
          message: stoppedReason.message,
        })
        markRemainingNotRun(0, stoppedReason)
      } else {
        const fiveTuple = await verifyInstanceFiveTuple({
          identity: launched.identity,
          expectedAppPath: extractedAppPath,
          expectedProfileDir: profileDir,
          osExecutablePath: launched.osExecutablePath ?? null,
          monitorOsExecutablePath: launched.monitorOsExecutablePath ?? null,
          homeDir,
        })
        instanceMeta = {
          runID: launched.identity.runID,
          pid: launched.identity.pid,
          bundlePath: launched.identity.bundlePath,
          executablePath: launched.identity.executablePath,
          profileDirectory: launched.identity.profileDirectory,
          socketPath: launched.identity.socketPath,
          monitorChildPID: launched.identity.monitorChildPID ?? null,
        }
        if (!fiveTuple.ok) {
          stoppedReason = {
            code: 'instance_identity_mismatch',
            message: `Running instance failed 5-tuple verification: ${fiveTuple.problems.join('; ')}`,
          }
          preflightChecks.push({
            id: 'running_instance_verification',
            status: MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE,
            message: stoppedReason.message,
          })
          markRemainingNotRun(0, stoppedReason)
        } else {
          preflightChecks.push({
            id: 'running_instance_verification',
            status: MULTI_AGENT_STATUSES.PASSED,
            message: `Verified isolated instance 5-tuple identity (runID=${launched.identity.runID}).`,
          })
        }
      }
    }

    // Preflight 4: Read-only tool version & availability probes across all 8 harnesses
    const blockedHarnesses = new Map()
    if (!stoppedReason) {
      for (const harness of targetHarnesses) {
        const probe = await probeTool(harness, { env, homeDir, instance: activeInstanceHandle?.identity })
        toolVersions[harness] = probe?.version ?? null
        if (!probe?.available || !probe?.authenticated) {
          const reason = probe?.reason ?? `Harness "${harness}" is unavailable or unauthenticated.`
          blockedHarnesses.set(harness, {
            reason,
            blockReason: classifyEnvironmentBlockReason(reason),
          })
        }
      }
      preflightChecks.push({
        id: 'tool_and_account_availability',
        status: blockedHarnesses.size > 0 ? MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED : MULTI_AGENT_STATUSES.PASSED,
        message: blockedHarnesses.size > 0
          ? `Blocked harness(es): ${[...blockedHarnesses.entries()].map(([h, info]) => `${h}[${info.blockReason}]`).join(', ')}`
          : `All ${targetHarnesses.length} target harnesses passed read-only availability probes.`,
      })
    }

    // Phase 1: Per-entry bounded lifecycle execution across all tasks
    if (!stoppedReason) {
      for (let i = 0; i < normalizedTasks.length; i += 1) {
        const task = normalizedTasks[i]

        if (blockedHarnesses.has(task.harness)) {
          const blockInfo = blockedHarnesses.get(task.harness)
          items.push({
            id: task.id,
            harness: task.harness,
            manifestHarness: task.manifestHarness,
            entryKind: task.entryKind,
            entryKey: task.entryKey,
            taskKind: task.taskKind,
            status: MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED,
            blockReason: blockInfo.blockReason,
            durationMs: 0,
            invocations: 0,
            costUsd: 0,
            reason: blockInfo.reason,
            stopReason: { code: 'environment_blocked', message: blockInfo.reason },
            correlation: null,
            evidence: null,
          })
          continue
        }

        const preCheck = budgetGuard.checkBeforeTask(task)
        if (!preCheck.allowed) {
          stoppedReason = {
            code: preCheck.code,
            message: preCheck.message,
            taskId: task.id,
            limit: preCheck.limit,
            observed: preCheck.observed,
          }
          markRemainingNotRun(i, stoppedReason)
          break
        }

        const driver = driversMap.get(task.harness)
        if (typeof driver !== 'function') {
          items.push({
            id: task.id,
            harness: task.harness,
            manifestHarness: task.manifestHarness,
            entryKind: task.entryKind,
            entryKey: task.entryKey,
            taskKind: task.taskKind,
            status: MULTI_AGENT_STATUSES.NOT_RUN,
            durationMs: 0,
            invocations: 0,
            costUsd: 0,
            reason: `No acceptance driver registered for harness "${task.harness}".`,
            stopReason: { code: 'missing_driver', message: `No driver registered for "${task.harness}".` },
            correlation: null,
            evidence: null,
          })
          continue
        }

        const taskStartedAtMs = Date.now()
        const taskPids = new Set()
        const trackTaskPid = pid => {
          if (Number.isInteger(pid) && pid > 0 && pid !== process.pid) {
            taskPids.add(pid)
            registerChildPid(pid)
          }
        }

        const runOutcome = await runDriverTaskWithSignal(
          driver,
          {
            task,
            instance: activeInstanceHandle?.identity ?? null,
            projectDir: tempProjectDir,
            profileDir,
            registerChildPid: trackTaskPid,
            registerTempPath: safeRegisterTempPath,
          },
          {
            externalSignal,
            taskTimeoutMs: preCheck.effectiveTaskTimeoutMs,
            remainingRunMs: budgetGuard.getRemainingDurationMs(),
          },
        )
        const taskDurationMs = Math.max(0, Date.now() - taskStartedAtMs)

        if (!runOutcome.ok) {
          for (const pid of taskPids) {
            await reapProcess(pid, 800)
          }

          if (runOutcome.abortReasonCode === 'manual_abort' || runOutcome.abortReasonCode === 'max_duration_exceeded') {
            stoppedReason = {
              code: runOutcome.abortReasonCode,
              message: runOutcome.abortReasonMessage,
              taskId: task.id,
            }
            items.push({
              id: task.id,
              harness: task.harness,
              manifestHarness: task.manifestHarness,
              entryKind: task.entryKind,
              entryKey: task.entryKey,
              taskKind: task.taskKind,
              status: MULTI_AGENT_STATUSES.NOT_RUN,
              durationMs: taskDurationMs,
              invocations: 0,
              costUsd: 0,
              reason: stoppedReason.message,
              stopReason: stoppedReason,
              correlation: null,
              evidence: null,
            })
            markRemainingNotRun(i + 1, stoppedReason)
            break
          }

          // Functional failure in one harness does NOT abort other harnesses
          items.push({
            id: task.id,
            harness: task.harness,
            manifestHarness: task.manifestHarness,
            entryKind: task.entryKind,
            entryKey: task.entryKey,
            taskKind: task.taskKind,
            status: MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE,
            durationMs: taskDurationMs,
            invocations: 1,
            costUsd: 0,
            reason: runOutcome.abortReasonMessage,
            stopReason: { code: runOutcome.abortReasonCode ?? 'driver_execution_error', message: runOutcome.abortReasonMessage },
            correlation: null,
            evidence: null,
          })
          budgetGuard.recordUsage({ invocations: 1, costUsd: 0 })
          if (task.invokesRealModel) realModelInvocationsCount += 1
          continue
        }

        const driverRes = runOutcome.result ?? {}
        const usedInvocations = Number.isInteger(driverRes.invocations) && driverRes.invocations >= 0 ? driverRes.invocations : 1
        const usedCostUsd = Number.isFinite(driverRes.costUsd) && driverRes.costUsd >= 0 ? driverRes.costUsd : 0
        if (task.invokesRealModel) realModelInvocationsCount += usedInvocations
        const postUsage = budgetGuard.recordUsage({ invocations: usedInvocations, costUsd: usedCostUsd })

        if (driverRes.environmentBlocked) {
          const reason = driverRes.reason ?? 'Environment blocked during execution.'
          items.push({
            id: task.id,
            harness: task.harness,
            manifestHarness: task.manifestHarness,
            entryKind: task.entryKind,
            entryKey: task.entryKey,
            taskKind: task.taskKind,
            status: MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED,
            blockReason: classifyEnvironmentBlockReason(reason),
            durationMs: taskDurationMs,
            invocations: usedInvocations,
            costUsd: usedCostUsd,
            reason,
            stopReason: { code: 'environment_blocked', message: reason },
            correlation: null,
            evidence: driverRes.evidence ?? null,
          })
        } else {
          const correlation = correlateTurnEvidence(driverRes.evidence, {
            harness: task.harness,
            entryKind: task.entryKind,
            expectedMonitorState: task.expectedMonitorState,
            expectedUiStatus: task.expectedUiStatus,
            expectedOutcome: task.expectedOutcome,
            projectDir: tempProjectDir,
            taskStartedAtMs,
          })
          items.push({
            id: task.id,
            harness: task.harness,
            manifestHarness: task.manifestHarness,
            entryKind: task.entryKind,
            entryKey: task.entryKey,
            taskKind: task.taskKind,
            status: correlation.matched ? MULTI_AGENT_STATUSES.PASSED : MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE,
            durationMs: taskDurationMs,
            invocations: usedInvocations,
            costUsd: usedCostUsd,
            reason: correlation.matched
              ? 'All 4 turn correlation pillars verified.'
              : correlation.mismatches.map(m => `${m.code}: ${m.message}`).join('; '),
            stopReason: null,
            correlation,
            evidence: driverRes.evidence ?? null,
          })
        }

        if (postUsage.exceeded) {
          stoppedReason = {
            code: postUsage.code,
            message: postUsage.message,
            taskId: task.id,
            limit: postUsage.limit,
            observed: postUsage.observed,
          }
          markRemainingNotRun(i + 1, stoppedReason)
          break
        }
      }
    }

    // Phase 2: Concurrent multi-agent interleaving check
    if (!stoppedReason && options.concurrencyCheck) {
      multiAgentConcurrency = await runConcurrentMultiAgentCheck({
        ...options.concurrencyCheck,
        projectDir: tempProjectDir,
        profileDir,
        instance: activeInstanceHandle?.identity ?? null,
        signal: externalSignal,
        budgetGuard,
        registerChildPid,
        registerTempPath: safeRegisterTempPath,
      })
    }
  } finally {
    if (activeInstanceHandle?.stop) {
      try {
        await activeInstanceHandle.stop()
      } catch {
        // Fallback PID reaping below
      }
    }

    const terminatedPids = []
    const leftoverPids = []
    for (const pid of runPidsToReap) {
      if (isProcessAlive(pid)) {
        const reaped = await reapProcess(pid, 1000)
        if (reaped) terminatedPids.push(pid)
        else leftoverPids.push(pid)
      }
    }

    const removedPaths = []
    const leftoverPaths = []
    // Delete deepest paths first, then owned root dirs
    const sortedPaths = [...runPathsToRemove].sort((a, b) => b.length - a.length)
    for (const p of sortedPaths) {
      if (await pathExists(p)) {
        await rm(p, { recursive: true, force: true }).catch(() => {})
        if (await pathExists(p)) leftoverPaths.push(p)
        else removedPaths.push(p)
      }
    }

    const mutatedPersonalPaths = await detectMutatedPersonalPaths(personalBefore)
    cleanupSummary = {
      ok: leftoverPids.length === 0 && leftoverPaths.length === 0 && mutatedPersonalPaths.length === 0,
      removedPaths,
      terminatedPids,
      leftoverPaths,
      leftoverPids,
      dailyDataUntouched: mutatedPersonalPaths.length === 0,
      mutatedPersonalPaths,
    }
  }

  const budgetSnapshot = budgetGuard.snapshot()
  const preflightStatus = preflightChecks.some(c => c.status === MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE || c.status === 'failed')
    ? MULTI_AGENT_STATUSES.FUNCTIONAL_FAILURE
    : (preflightChecks.some(c => c.status === MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED)
        ? MULTI_AGENT_STATUSES.ENVIRONMENT_BLOCKED
        : (preflightChecks.some(c => c.status === MULTI_AGENT_STATUSES.NOT_RUN)
            ? MULTI_AGENT_STATUSES.NOT_RUN
            : MULTI_AGENT_STATUSES.PASSED))

  const report = buildMultiAgentAcceptanceReport(
    {
      releaseTaskId,
      releaseRunId,
      taskId,
      startedAt,
      finishedAt: new Date().toISOString(),
      durationMs: Math.max(0, Date.now() - startMs),
      candidate: candidateMeta,
      instance: instanceMeta,
      toolVersions,
      authorization: {
        explicitReleaseAcceptance,
        allowRealModels,
        realModelInvocationsCount,
      },
      budgetLimits: budgetSnapshot.limits,
      budgetActualUsage: budgetSnapshot.usage,
      stoppedReason,
      preflight: {
        status: preflightStatus,
        checks: preflightChecks,
      },
      matrix,
      items,
      multiAgentConcurrency,
      cleanup: cleanupSummary,
    },
    { cwd, homeDir },
  )

  const html = renderMultiAgentAcceptanceHtmlReport(report, { cwd, homeDir })

  if (options.reportOut) {
    const absJson = resolve(cwd, options.reportOut)
    await mkdir(dirname(absJson), { recursive: true })
    await writeFile(absJson, JSON.stringify(report, null, 2) + '\n', 'utf8')
  }
  if (options.htmlOut) {
    const absHtml = resolve(cwd, options.htmlOut)
    await mkdir(dirname(absHtml), { recursive: true })
    await writeFile(absHtml, html, 'utf8')
  }

  return {
    report,
    html,
    exitCode: report.exitCode,
  }
}

export { normalizeHarnessId, toManifestHarnessId }
