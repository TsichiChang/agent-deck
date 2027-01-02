import { spawnSync } from 'node:child_process'
import { lstat, rm } from 'node:fs/promises'
import { createConnection } from 'node:net'
import { homedir } from 'node:os'
import { join, relative, resolve } from 'node:path'
import {
  OUTCOME_STATES,
  correlateTurnEvidence,
  sanitizeAcceptanceReport,
} from '../real-acceptance-runner.mjs'
import { sanitizeText } from '../sanitize.mjs'

export const OPENCLAW_HARNESS = 'openclaw'

export const OPENCLAW_ENTRY_POINTS = Object.freeze({
  LOCAL_INTERACTIVE_PLUGIN: Object.freeze({
    id: 'local_interactive_plugin',
    displayName: 'OpenClaw Local Interactive Plugin',
    entryMethod: 'plugin',
    adapterSourceKind: 'extension',
    supportsApprovalObservation: false,
    blindSpots: Object.freeze(['approval_state']),
  }),
  GATEWAY_SUBSCRIPTION: Object.freeze({
    id: 'gateway_subscription',
    displayName: 'OpenClaw Gateway Subscription',
    entryMethod: 'gateway',
    adapterSourceKind: 'daemon',
    supportsApprovalObservation: true,
    blindSpots: Object.freeze([]),
  }),
})

export const OPENCLAW_REQUIRED_ENTRY_POINT_IDS = Object.freeze([
  OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.id,
  OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id,
])

export const OPENCLAW_EXCLUDED_NON_INTERACTIVE_SOURCES = Object.freeze([
  'cron',
  'heartbeat',
  'webchat',
  'telegram',
  'channel',
  'background',
  'non_tty_cli',
])

export const OPENCLAW_TASK_KINDS = Object.freeze({
  LOCAL_LIFECYCLE: 'local-lifecycle',
  LOCAL_NO_GUESSED_APPROVAL: 'local-no-guessed-approval',
  GATEWAY_LIFECYCLE: 'gateway-lifecycle',
  GATEWAY_APPROVAL: 'gateway-approval',
  DUAL_PATH_MERGE: 'dual-path-merge',
  CANCEL: 'cancel',
  RESTART_RECOVERY: 'restart-recovery',
  NON_INTERACTIVE_EXCLUSION: 'non-interactive-exclusion',
  GATEWAY_RECONNECT_DEDUP: 'gateway-reconnect-dedup',
  SAFE_ERROR: 'safe-error',
})

export function createOpenClawAcceptanceTasks(options = {}) {
  const invokesRealModel = options.invokesRealModel !== undefined ? Boolean(options.invokesRealModel) : true
  const defaultEstimatedCostUsd = Number.isFinite(options.estimatedCostUsdPerTask)
    ? options.estimatedCostUsdPerTask
    : 0.05

  const tasks = [
    {
      id: 'openclaw-local-lifecycle',
      harness: OPENCLAW_HARNESS,
      entryKind: OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.id,
      taskKind: OPENCLAW_TASK_KINDS.LOCAL_LIFECYCLE,
      invokesRealModel,
      estimatedCostUsd: defaultEstimatedCostUsd,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'openclaw-local-no-guessed-approval',
      harness: OPENCLAW_HARNESS,
      entryKind: OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.id,
      taskKind: OPENCLAW_TASK_KINDS.LOCAL_NO_GUESSED_APPROVAL,
      invokesRealModel,
      estimatedCostUsd: defaultEstimatedCostUsd,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'openclaw-gateway-lifecycle',
      harness: OPENCLAW_HARNESS,
      entryKind: OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id,
      taskKind: OPENCLAW_TASK_KINDS.GATEWAY_LIFECYCLE,
      invokesRealModel,
      estimatedCostUsd: defaultEstimatedCostUsd,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'openclaw-gateway-approval',
      harness: OPENCLAW_HARNESS,
      entryKind: OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id,
      taskKind: OPENCLAW_TASK_KINDS.GATEWAY_APPROVAL,
      invokesRealModel,
      estimatedCostUsd: defaultEstimatedCostUsd,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'openclaw-dual-path-merge',
      harness: OPENCLAW_HARNESS,
      entryKind: OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id,
      taskKind: OPENCLAW_TASK_KINDS.DUAL_PATH_MERGE,
      invokesRealModel,
      estimatedCostUsd: defaultEstimatedCostUsd,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'openclaw-cancel',
      harness: OPENCLAW_HARNESS,
      entryKind: OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id,
      taskKind: OPENCLAW_TASK_KINDS.CANCEL,
      invokesRealModel,
      estimatedCostUsd: defaultEstimatedCostUsd,
      plannedInvocations: 1,
      expectedMonitorState: 'cancelled',
      expectedUiStatus: 'cancelled',
      expectedOutcome: 'cancelled',
    },
    {
      id: 'openclaw-restart-recovery',
      harness: OPENCLAW_HARNESS,
      entryKind: OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id,
      taskKind: OPENCLAW_TASK_KINDS.RESTART_RECOVERY,
      invokesRealModel,
      estimatedCostUsd: defaultEstimatedCostUsd,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'openclaw-non-interactive-exclusion',
      harness: OPENCLAW_HARNESS,
      entryKind: OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id,
      taskKind: OPENCLAW_TASK_KINDS.NON_INTERACTIVE_EXCLUSION,
      invokesRealModel,
      estimatedCostUsd: 0,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'openclaw-gateway-reconnect-dedup',
      harness: OPENCLAW_HARNESS,
      entryKind: OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id,
      taskKind: OPENCLAW_TASK_KINDS.GATEWAY_RECONNECT_DEDUP,
      invokesRealModel,
      estimatedCostUsd: defaultEstimatedCostUsd,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
  ]

  if (options.includeSafeError === true) {
    tasks.push({
      id: 'openclaw-safe-error',
      harness: OPENCLAW_HARNESS,
      entryKind: OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id,
      taskKind: OPENCLAW_TASK_KINDS.SAFE_ERROR,
      invokesRealModel,
      estimatedCostUsd: defaultEstimatedCostUsd,
      plannedInvocations: 1,
      expectedMonitorState: 'error',
      expectedUiStatus: 'error',
      expectedOutcome: 'error',
    })
  }

  return tasks
}

function nonEmptyString(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  return trimmed.length > 0 ? trimmed : null
}

export function verifyOpenClawEntryCoverage(observations = [], options = {}) {
  const requiredEntries = Array.isArray(options.requiredEntries) && options.requiredEntries.length > 0
    ? [...new Set(options.requiredEntries)]
    : [...OPENCLAW_REQUIRED_ENTRY_POINT_IDS]

  const records = Array.isArray(observations) ? observations : []
  const verifiedSet = new Set()
  const blockedSet = new Set()
  const failedSet = new Set()
  const violations = []

  for (const obs of records) {
    if (!obs || typeof obs !== 'object') continue
    const entryKind = nonEmptyString(obs.entryKind)
    if (!entryKind || !requiredEntries.includes(entryKind)) continue

    if (obs.status === OUTCOME_STATES.ENVIRONMENT_BLOCKED) {
      blockedSet.add(entryKind)
      continue
    }

    if (obs.status === OUTCOME_STATES.FUNCTIONAL_FAILURE) {
      failedSet.add(entryKind)
      violations.push({
        code: 'entry_verification_failed',
        entryKind,
        message: obs.reason ?? `OpenClaw entry "${entryKind}" reported a functional failure.`,
      })
      continue
    }

    if (obs.status === OUTCOME_STATES.PASSED) {
      const hasSession = nonEmptyString(obs.sessionId) !== null
      const hasTurn = nonEmptyString(obs.turnId) !== null
      const isProcessOnly = obs.processOnly === true
      const hasRealTaskSignal = obs.hasRealTaskSignal !== false && !isProcessOnly && hasSession && hasTurn
      if (hasRealTaskSignal) {
        verifiedSet.add(entryKind)
      } else {
        violations.push({
          code: isProcessOnly ? 'process_launch_only_entry_evidence' : 'incomplete_entry_evidence',
          entryKind,
          message: `OpenClaw entry "${entryKind}" lacked verified real-task signal evidence (sessionId/turnId/non-process-only).`,
        })
      }
    }
  }

  const verifiedEntries = requiredEntries.filter(id => verifiedSet.has(id))
  const blockedEntries = requiredEntries.filter(id => !verifiedSet.has(id) && blockedSet.has(id))
  const failedEntries = requiredEntries.filter(id => !verifiedSet.has(id) && !blockedSet.has(id) && failedSet.has(id))
  const missingEntries = requiredEntries.filter(
    id => !verifiedSet.has(id) && !blockedSet.has(id) && !failedSet.has(id),
  )

  for (const missing of missingEntries) {
    violations.push({
      code: 'missing_required_entry_evidence',
      entryKind: missing,
      message: `Required OpenClaw entry "${missing}" was never independently verified with real task signals.`,
    })
  }

  let status = OUTCOME_STATES.PASSED
  if (failedEntries.length > 0 || missingEntries.length > 0 || violations.length > 0) {
    status = OUTCOME_STATES.FUNCTIONAL_FAILURE
  } else if (blockedEntries.length > 0) {
    status = OUTCOME_STATES.ENVIRONMENT_BLOCKED
  }

  let classification = 'passed'
  if (failedEntries.length > 0) {
    classification = 'functional_failure'
  } else if (missingEntries.length > 0 || violations.length > 0) {
    classification = 'missing_evidence'
  } else if (blockedEntries.length > 0) {
    classification = 'environment_blocked'
  }

  return {
    ok: status === OUTCOME_STATES.PASSED,
    status,
    classification,
    requiredEntries,
    verifiedEntries,
    blockedEntries,
    failedEntries,
    missingEntries,
    violations,
  }
}

function canonicalOpenClawSessionId(sessionKeyOrId) {
  const clean = nonEmptyString(sessionKeyOrId)
  if (!clean) return null
  return clean.startsWith('openclaw:') ? clean : `openclaw:${clean}`
}

export function evaluateOpenClawLifecycle(observation = {}) {
  const violations = []
  const missingViolations = []
  const entryKind = nonEmptyString(observation.entryKind)
  const expectedSessionId = canonicalOpenClawSessionId(observation.sessionId ?? observation.sessionKey)
  const expectedTurnId = nonEmptyString(observation.turnId)
  const phases = observation.phases && typeof observation.phases === 'object' ? observation.phases : null

  if (!entryKind || !OPENCLAW_REQUIRED_ENTRY_POINT_IDS.includes(entryKind)) {
    violations.push({
      code: 'invalid_entry_kind',
      message: `Unsupported OpenClaw entryKind "${entryKind ?? 'missing'}" for lifecycle evaluation.`,
    })
  }

  if (!phases) {
    missingViolations.push({
      code: 'missing_lifecycle_phase',
      phase: 'all',
      message: 'Lifecycle verification requires observed phase records.',
    })
  } else {
    const requiredCorePhases = Array.isArray(observation.requiredPhases) && observation.requiredPhases.length > 0
      ? observation.requiredPhases
      : ['created', 'working', 'completed']

    const checkSessionContinuity = (phaseName, phaseObj) => {
      const phaseSession = canonicalOpenClawSessionId(phaseObj?.sessionId ?? phaseObj?.sessionKey)
      if (expectedSessionId && phaseSession && phaseSession !== expectedSessionId) {
        violations.push({
          code: 'lifecycle_session_mismatch',
          phase: phaseName,
          message: `Phase "${phaseName}" sessionId (${phaseSession}) != expected (${expectedSessionId}).`,
        })
      }
    }

    for (const corePhase of requiredCorePhases) {
      const p = phases[corePhase]
      if (!p || p.observed !== true) {
        missingViolations.push({
          code: 'missing_lifecycle_phase',
          phase: corePhase,
          message: `Required lifecycle phase "${corePhase}" was not observed.`,
        })
        continue
      }
      checkSessionContinuity(corePhase, p)
      if (corePhase === 'working' && p.state && p.state !== 'working') {
        violations.push({
          code: 'lifecycle_state_mismatch',
          phase: 'working',
          message: `Expected working phase state "working", observed "${p.state}".`,
        })
      }
      if (corePhase === 'completed') {
        const turnMatch = expectedTurnId && nonEmptyString(p.turnId) && nonEmptyString(p.turnId) !== expectedTurnId
        if (turnMatch) {
          violations.push({
            code: 'lifecycle_turn_mismatch',
            phase: 'completed',
            message: `Completed phase turnId (${p.turnId}) != expected (${expectedTurnId}).`,
          })
        }
        if (p.state && p.state !== 'completed' && p.state !== 'finished') {
          violations.push({
            code: 'lifecycle_state_mismatch',
            phase: 'completed',
            message: `Expected completed phase state "completed" or "finished", observed "${p.state}".`,
          })
        }
      }
    }

    if (phases.cancelled) {
      const c = phases.cancelled
      if (c.observed !== true) {
        missingViolations.push({
          code: 'missing_lifecycle_phase',
          phase: 'cancelled',
          message: 'Cancel lifecycle phase was declared but not observed.',
        })
      } else {
        checkSessionContinuity('cancelled', c)
        if (
          c.leakedPendingReview === true ||
          c.uiStatus === 'pending_review' ||
          (c.state && c.state !== 'cancelled' && c.state !== 'idle')
        ) {
          violations.push({
            code: 'cancel_leaked_pending_review',
            phase: 'cancelled',
            message: `Cancelled turn must not enter pending_review or completed (state=${c.state}, uiStatus=${c.uiStatus}, leakedPendingReview=${c.leakedPendingReview}).`,
          })
        }
      }
    }

    if (phases.restartRecovery) {
      const r = phases.restartRecovery
      if (r.observed !== true) {
        missingViolations.push({
          code: 'missing_lifecycle_phase',
          phase: 'restartRecovery',
          message: 'Exit/restart recovery phase was declared but not observed.',
        })
      } else {
        const recSession = canonicalOpenClawSessionId(r.sessionId ?? r.sessionKey)
        const sessionMismatch = Boolean(expectedSessionId && recSession && recSession !== expectedSessionId)
        const lostConfirmed = !nonEmptyString(r.confirmedTurnIdPreserved)
        const badState = r.recoveredState === 'unknown' || r.recoveredState === 'lost'
        if (sessionMismatch || lostConfirmed || badState || r.crossTurnLeak === true) {
          violations.push({
            code: 'restart_recovery_failed',
            phase: 'restartRecovery',
            message: `Exit/restart recovery failed (session=${recSession}, confirmedTurnIdPreserved=${r.confirmedTurnIdPreserved}, recoveredState=${r.recoveredState}, crossTurnLeak=${Boolean(r.crossTurnLeak)}).`,
          })
        }
      }
    }
  }

  let safeErrorStatus = 'not_requested'
  if (phases?.safeError) {
    const se = phases.safeError
    if (se.triggerable === false) {
      safeErrorStatus = 'skipped_not_safely_triggerable'
    } else if (se.observed !== true) {
      safeErrorStatus = 'missing_evidence'
      missingViolations.push({
        code: 'missing_lifecycle_phase',
        phase: 'safeError',
        message: 'Safe error phase was triggerable but not observed.',
      })
    } else {
      const seSession = canonicalOpenClawSessionId(se.sessionId ?? se.sessionKey)
      if (expectedSessionId && seSession && seSession !== expectedSessionId) {
        violations.push({
          code: 'lifecycle_session_mismatch',
          phase: 'safeError',
          message: `Safe error phase sessionId (${seSession}) != expected (${expectedSessionId}).`,
        })
      }
      if (se.state !== 'error' || (se.uiStatus && se.uiStatus !== 'error')) {
        violations.push({
          code: 'safe_error_not_observed',
          phase: 'safeError',
          message: `Safe error did not transition to error state (state=${se.state}, uiStatus=${se.uiStatus}).`,
        })
        safeErrorStatus = 'failed'
      } else {
        safeErrorStatus = 'verified'
      }
    }
  }

  const allViolations = [...violations, ...missingViolations]
  const ok = allViolations.length === 0
  let classification = 'passed'
  if (violations.length > 0) {
    classification = 'functional_failure'
  } else if (missingViolations.length > 0) {
    classification = 'missing_evidence'
  }

  return {
    ok,
    status: ok ? OUTCOME_STATES.PASSED : OUTCOME_STATES.FUNCTIONAL_FAILURE,
    classification,
    entryKind,
    sessionId: expectedSessionId,
    turnId: expectedTurnId,
    safeErrorStatus,
    violations: allViolations,
  }
}

export function evaluateDualPathSessionMerge(observation = {}) {
  const violations = []
  const expectedSessionId = canonicalOpenClawSessionId(observation.sessionKey ?? observation.sessionId)
  const expectedTurnId = nonEmptyString(observation.turnId)
  const localSignal = observation.localSignal && typeof observation.localSignal === 'object' ? observation.localSignal : null
  const gatewaySignal = observation.gatewaySignal && typeof observation.gatewaySignal === 'object' ? observation.gatewaySignal : null

  if (!localSignal || localSignal.entryKind !== OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.id) {
    violations.push({
      code: 'missing_dual_path_signal',
      entryKind: OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.id,
      message: 'Dual-path merge requires verified signal evidence from local_interactive_plugin.',
    })
  }
  if (!gatewaySignal || gatewaySignal.entryKind !== OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id) {
    violations.push({
      code: 'missing_dual_path_signal',
      entryKind: OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id,
      message: 'Dual-path merge requires verified signal evidence from gateway_subscription.',
    })
  }

  const localSessionId = canonicalOpenClawSessionId(localSignal?.sessionId ?? localSignal?.sessionKey)
  const gatewaySessionId = canonicalOpenClawSessionId(gatewaySignal?.sessionId ?? gatewaySignal?.sessionKey)
  const mergedSessionId = expectedSessionId ?? localSessionId ?? gatewaySessionId

  if (localSessionId && gatewaySessionId && localSessionId !== gatewaySessionId) {
    violations.push({
      code: 'dual_path_session_id_mismatch',
      message: `Local sessionId (${localSessionId}) != Gateway sessionId (${gatewaySessionId}).`,
    })
  }
  if (expectedTurnId) {
    const localTurn = nonEmptyString(localSignal?.turnId)
    const gwTurn = nonEmptyString(gatewaySignal?.turnId)
    if (localTurn && localTurn !== expectedTurnId) {
      violations.push({
        code: 'dual_path_turn_id_mismatch',
        message: `Local turnId (${localTurn}) != expected turnId (${expectedTurnId}).`,
      })
    }
    if (gwTurn && gwTurn !== expectedTurnId) {
      violations.push({
        code: 'dual_path_turn_id_mismatch',
        message: `Gateway turnId (${gwTurn}) != expected turnId (${expectedTurnId}).`,
      })
    }
  }

  const monitorSessions = Array.isArray(observation.monitorSessionsForTask) ? observation.monitorSessionsForTask : []
  const distinctMonitorIds = [...new Set(monitorSessions.map(s => canonicalOpenClawSessionId(s?.sessionId)).filter(Boolean))]
  if (monitorSessions.length !== 1 || distinctMonitorIds.length !== 1) {
    violations.push({
      code: 'dual_path_duplicate_session',
      message: `Expected exactly 1 merged monitor Session for shared task, observed ${monitorSessions.length} session(s) [${distinctMonitorIds.join(', ')}].`,
    })
  } else if (mergedSessionId && distinctMonitorIds[0] !== mergedSessionId) {
    violations.push({
      code: 'dual_path_session_id_mismatch',
      message: `Merged monitor sessionId (${distinctMonitorIds[0]}) != canonical (${mergedSessionId}).`,
    })
  }

  if (Number.isInteger(observation.uiSessionCountForTask) && observation.uiSessionCountForTask !== 1) {
    violations.push({
      code: 'dual_path_duplicate_session',
      message: `Expected exactly 1 UI Session card for merged task, observed ${observation.uiSessionCountForTask}.`,
    })
  }

  const completionNotifications = Number.isFinite(observation.completionNotificationCount)
    ? observation.completionNotificationCount
    : 0
  const dupDelta = Number.isFinite(observation.duplicatePathNotificationDelta)
    ? observation.duplicatePathNotificationDelta
    : 0
  if (completionNotifications > 1 || dupDelta > 0) {
    violations.push({
      code: 'dual_path_duplicate_notification',
      message: `Dual-path merge emitted duplicate reminders (completionNotificationCount=${completionNotifications}, duplicatePathNotificationDelta=${dupDelta}).`,
    })
  }

  if (gatewaySignal?.observedApproval === true && observation.gatewayApprovalPreservedAfterLocalActivity === false) {
    violations.push({
      code: 'local_clobbered_gateway_approval',
      message: 'Local interactive plugin activity clobbered active Gateway approval state on the merged Session.',
    })
  }

  const ok = violations.length === 0
  return {
    ok,
    status: ok ? OUTCOME_STATES.PASSED : OUTCOME_STATES.FUNCTIONAL_FAILURE,
    mergedSessionId,
    turnId: expectedTurnId ?? nonEmptyString(localSignal?.turnId) ?? nonEmptyString(gatewaySignal?.turnId),
    observedEntries: [
      localSignal ? OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.id : null,
      gatewaySignal ? OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id : null,
    ].filter(Boolean),
    violations,
  }
}

const VALID_GATEWAY_APPROVAL_REQUEST_EVENTS = new Set([
  'exec.approval.requested',
  'plugin.approval.requested',
])
const VALID_GATEWAY_APPROVAL_RESOLVE_EVENTS = new Set([
  'exec.approval.resolved',
  'plugin.approval.resolved',
])

export function evaluateApprovalVisibility(observation = {}) {
  const violations = []
  const entryKind = nonEmptyString(observation.entryKind)
  const capabilities = {}

  if (entryKind === OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id) {
    const approval = observation.approval && typeof observation.approval === 'object' ? observation.approval : null
    if (!approval) {
      violations.push({
        code: 'missing_gateway_approval_evidence',
        message: 'Gateway approval visibility check requires explicit approval request and resolution evidence.',
      })
    } else {
      const reqEvents = Array.isArray(approval.requestEvents) ? approval.requestEvents : []
      const resEvents = Array.isArray(approval.resolvedEvents) ? approval.resolvedEvents : []
      const hasValidRequestEvent = reqEvents.some(e => VALID_GATEWAY_APPROVAL_REQUEST_EVENTS.has(e))
      const hasValidResolveEvent = resEvents.some(e => VALID_GATEWAY_APPROVAL_RESOLVE_EVENTS.has(e))

      if (!hasValidRequestEvent) {
        violations.push({
          code: 'missing_gateway_approval_request_signal',
          message: 'Expected explicit Gateway approval request event (exec.approval.requested or plugin.approval.requested).',
        })
      }
      if (
        approval.observedWaitingState !== 'waiting_input' ||
        approval.observedWaitingReason !== 'permission_approval' ||
        approval.uiWaitingStatus !== 'waiting_input' ||
        !(Number.isInteger(approval.pendingBlockerCountWhileWaiting) && approval.pendingBlockerCountWhileWaiting >= 1)
      ) {
        violations.push({
          code: 'gateway_approval_waiting_not_observed',
          message: `Gateway approval waiting state was not faithfully observed (monitor=${approval.observedWaitingState}/${approval.observedWaitingReason}, ui=${approval.uiWaitingStatus}, pendingBlockers=${approval.pendingBlockerCountWhileWaiting}).`,
        })
      }
      if (approval.effectObservedBeforeApproval === true) {
        violations.push({
          code: 'effect_occurred_before_approval',
          message: 'Protected task artifact or side effect appeared before permission approval was granted.',
        })
      }
      if (approval.selectiveResolutionChecked === true) {
        const expectedRemaining = Math.max(0, (approval.pendingBlockerCountWhileWaiting ?? 0) - 1)
        if (approval.remainingBlockerCountAfterFirstResolve !== expectedRemaining) {
          violations.push({
            code: 'selective_approval_resolution_failed',
            message: `Resolving first approval left ${approval.remainingBlockerCountAfterFirstResolve} blocker(s); expected ${expectedRemaining}.`,
          })
        }
      }
      if (!hasValidResolveEvent) {
        violations.push({
          code: 'missing_gateway_approval_resolve_signal',
          message: 'Expected explicit Gateway approval resolution event (exec.approval.resolved or plugin.approval.resolved).',
        })
      }
      if (
        approval.observedStateAfterAllResolved === 'waiting_input' ||
        (Number.isInteger(approval.pendingBlockerCountAfterAllResolved) && approval.pendingBlockerCountAfterAllResolved !== 0)
      ) {
        violations.push({
          code: 'gateway_approval_not_cleared',
          message: `Approval wait failed to clear after resolution (state=${approval.observedStateAfterAllResolved}, pendingBlockers=${approval.pendingBlockerCountAfterAllResolved}).`,
        })
      }
    }
  } else if (entryKind === OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.id) {
    const localObs = observation.localObservation && typeof observation.localObservation === 'object'
      ? observation.localObservation
      : null
    if (!localObs) {
      violations.push({
        code: 'missing_local_no_guess_evidence',
        message: 'Local interactive plugin approval-boundary check requires localObservation evidence.',
      })
    } else {
      const blindSpots = Array.isArray(localObs.blindSpots) ? localObs.blindSpots : []
      if (!blindSpots.includes('approval_state')) {
        violations.push({
          code: 'missing_approval_blind_spot',
          message: 'Local interactive plugin MUST declare approval_state in blind_spots.',
        })
      }
      const states = Array.isArray(localObs.observedStatesDuringWait) ? localObs.observedStatesDuringWait : []
      const reasons = Array.isArray(localObs.observedReasonsDuringWait) ? localObs.observedReasonsDuringWait : []
      const uiStatuses = Array.isArray(localObs.uiStatusesDuringWait) ? localObs.uiStatusesDuringWait : []
      const synthesized =
        localObs.synthesizedApproval === true ||
        states.includes('waiting_input') ||
        reasons.includes('permission_approval') ||
        uiStatuses.includes('waiting_input') ||
        (Number.isInteger(localObs.pendingBlockerCountDuringWait) && localObs.pendingBlockerCountDuringWait > 0)
      if (synthesized) {
        violations.push({
          code: 'local_guessed_approval',
          message: 'Local-only OpenClaw plugin signals MUST NEVER synthesize waiting_input / permission_approval.',
        })
      }
    }
  } else {
    violations.push({
      code: 'invalid_entry_kind',
      message: `Unsupported OpenClaw entryKind "${entryKind ?? 'missing'}" for approval visibility evaluation.`,
    })
  }

  if (observation.subagent && typeof observation.subagent === 'object') {
    if (observation.subagent.supported === true) {
      capabilities.subagent = 'supported'
      const standaloneCount = Number.isInteger(observation.subagent.standaloneSubagentSessionCount)
        ? observation.subagent.standaloneSubagentSessionCount
        : 0
      if (standaloneCount > 0 || observation.subagent.aggregatedIntoParent === false) {
        violations.push({
          code: 'subagent_leaked_as_standalone_session',
          message: `OpenClaw subagent must aggregate into parent Session ${observation.subagent.parentSessionId ?? 'unknown'} without creating standalone top-level sessions (standaloneCount=${standaloneCount}).`,
        })
      }
    } else {
      capabilities.subagent = 'unsupported_by_harness'
    }
  }

  if (observation.userQuestion && typeof observation.userQuestion === 'object') {
    if (observation.userQuestion.supported === true) {
      capabilities.userQuestion = 'supported'
      if (observation.userQuestion.waitingObserved !== true || observation.userQuestion.resolvedObserved !== true) {
        violations.push({
          code: 'user_question_lifecycle_incomplete',
          message: 'Supported user_question prompt did not verify both waiting and resolution.',
        })
      }
    } else {
      capabilities.userQuestion = 'unsupported_by_harness'
    }
  }

  const ok = violations.length === 0
  return {
    ok,
    status: ok ? OUTCOME_STATES.PASSED : OUTCOME_STATES.FUNCTIONAL_FAILURE,
    entryKind,
    capabilities,
    violations,
  }
}

export function evaluateNonInteractiveExclusion(observation = {}) {
  const violations = []
  const probes = Array.isArray(observation.probes) ? observation.probes : []
  if (probes.length === 0) {
    violations.push({
      code: 'missing_non_interactive_probes',
      message: 'Non-interactive exclusion check requires at least one non-interactive/background probe.',
    })
  }

  const probeSessionIds = new Set(
    probes
      .map(p => canonicalOpenClawSessionId(p?.sessionId ?? p?.sessionKey))
      .filter(Boolean),
  )

  const monitorIds = Array.isArray(observation.observedMonitorSessionIds)
    ? observation.observedMonitorSessionIds.map(canonicalOpenClawSessionId).filter(Boolean)
    : []
  const uiIds = Array.isArray(observation.observedUiSessionIds)
    ? observation.observedUiSessionIds.map(canonicalOpenClawSessionId).filter(Boolean)
    : []

  const leakedSet = new Set()
  for (const id of [...monitorIds, ...uiIds]) {
    if (probeSessionIds.has(id)) {
      leakedSet.add(id)
    }
  }
  const leakedSessionIds = [...leakedSet]
  if (leakedSessionIds.length > 0) {
    violations.push({
      code: 'non_interactive_session_leaked',
      leakedSessionIds,
      message: `Non-interactive background task(s) leaked into user Sessions: [${leakedSessionIds.join(', ')}].`,
    })
  }

  const attentionDelta = Number.isFinite(observation.attentionQueueDelta) ? observation.attentionQueueDelta : 0
  const notifDelta = Number.isFinite(observation.notificationDelta) ? observation.notificationDelta : 0
  if (attentionDelta > 0 || notifDelta > 0) {
    violations.push({
      code: 'non_interactive_reminder_leaked',
      message: `Non-interactive background task(s) emitted user reminders (attentionQueueDelta=${attentionDelta}, notificationDelta=${notifDelta}).`,
    })
  }

  const ok = violations.length === 0
  return {
    ok,
    status: ok ? OUTCOME_STATES.PASSED : OUTCOME_STATES.FUNCTIONAL_FAILURE,
    probedSources: [...new Set(probes.map(p => nonEmptyString(p?.source)).filter(Boolean))],
    leakedSessionIds,
    violations,
  }
}

export function evaluateGatewayReconnectIntegrity(observation = {}) {
  const violations = []
  const expectedSessionId = canonicalOpenClawSessionId(observation.sessionId ?? observation.sessionKey)
  const preTurnId = nonEmptyString(observation.preDisconnectTurnId)
  const reconnectedSessionId = canonicalOpenClawSessionId(observation.reconnectedSessionId)
  const reconnectedTurnId = nonEmptyString(observation.reconnectedTurnId)

  if (!expectedSessionId || !preTurnId) {
    violations.push({
      code: 'missing_reconnect_baseline',
      message: 'Gateway reconnect verification requires baseline sessionId and preDisconnectTurnId.',
    })
  }

  if (observation.disconnectObservedState !== 'stale') {
    violations.push({
      code: 'gateway_disconnect_not_observed_stale',
      message: `Expected Gateway disconnect to observe stale state before reconnect, observed "${observation.disconnectObservedState ?? 'missing'}".`,
    })
  }

  const disconnectNotif = Number.isFinite(observation.disconnectNotificationDelta)
    ? observation.disconnectNotificationDelta
    : 0
  if (disconnectNotif > 0) {
    violations.push({
      code: 'gateway_disconnect_spurious_notification',
      message: `Gateway disconnect emitted spurious notification delta (${disconnectNotif}).`,
    })
  }

  const reconnectNotif = Number.isFinite(observation.reconnectNotificationDelta)
    ? observation.reconnectNotificationDelta
    : 0
  if (reconnectNotif > 0) {
    violations.push({
      code: 'gateway_reconnect_duplicate_notification',
      message: `Gateway reconnect replay emitted duplicate notification delta (${reconnectNotif}).`,
    })
  }

  if (expectedSessionId && reconnectedSessionId && reconnectedSessionId !== expectedSessionId) {
    violations.push({
      code: 'gateway_reconnect_session_mismatch',
      message: `Reconnected sessionId (${reconnectedSessionId}) != pre-disconnect sessionId (${expectedSessionId}).`,
    })
  }

  const nextTurnId = nonEmptyString(observation.nextTurnId)
  const nextTurnSessionId = canonicalOpenClawSessionId(observation.nextTurnObservedSessionId)
  if (expectedSessionId && nextTurnSessionId && nextTurnSessionId !== expectedSessionId) {
    violations.push({
      code: 'gateway_reconnect_session_mismatch',
      message: `Post-reconnect next-turn sessionId (${nextTurnSessionId}) != pre-disconnect sessionId (${expectedSessionId}).`,
    })
  }

  const hasCrossTurnMismatch =
    (preTurnId && reconnectedTurnId && reconnectedTurnId !== preTurnId) ||
    (preTurnId && nextTurnId && nextTurnId === preTurnId) ||
    observation.nextTurnLeakedFromPreviousTurn === true ||
    (Number.isFinite(observation.lateReplayCrossTurnCount) && observation.lateReplayCrossTurnCount > 0)

  if (hasCrossTurnMismatch) {
    violations.push({
      code: 'gateway_reconnect_cross_turn_leak',
      message: `Gateway reconnect leaked state across turns (preDisconnectTurnId=${preTurnId}, reconnectedTurnId=${reconnectedTurnId}, nextTurnId=${nextTurnId}, nextTurnLeaked=${Boolean(observation.nextTurnLeakedFromPreviousTurn)}, lateReplayCrossTurnCount=${observation.lateReplayCrossTurnCount ?? 0}).`,
    })
  }

  if (Array.isArray(observation.pendingBlockerIdsBefore) && Array.isArray(observation.pendingBlockerIdsAfter)) {
    const beforeSorted = [...observation.pendingBlockerIdsBefore].sort()
    const afterSorted = [...observation.pendingBlockerIdsAfter].sort()
    if (
      beforeSorted.length !== afterSorted.length ||
      beforeSorted.some((id, idx) => id !== afterSorted[idx])
    ) {
      violations.push({
        code: 'gateway_reconnect_blocker_drift',
        message: `Pending blockers drifted across Gateway reconnect (before=[${beforeSorted.join(', ')}], after=[${afterSorted.join(', ')}]).`,
      })
    }
  }

  const ok = violations.length === 0
  return {
    ok,
    status: ok ? OUTCOME_STATES.PASSED : OUTCOME_STATES.FUNCTIONAL_FAILURE,
    sessionId: expectedSessionId,
    preDisconnectTurnId: preTurnId,
    reconnectedTurnId,
    violations,
  }
}

const OPENCLAW_SECRET_KEYS = new Set([
  'gatewaytoken',
  'gateway_token',
  'devicetoken',
  'device_token',
  'pairingtoken',
  'pairing_token',
  'wstoken',
  'ws_token',
  'token',
])

function scrubOpenClawSecrets(value, options = {}) {
  if (typeof value === 'string') {
    const cleaned = value.replace(
      /\b((?:gateway|device|pairing|ws|auth)?[_-]?token)\s*([:=])\s*(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s,;}"']+)/gi,
      '$1$2<REDACTED>',
    )
    return sanitizeText(cleaned, options)
  }
  if (Array.isArray(value)) {
    return value.map(item => scrubOpenClawSecrets(item, options))
  }
  if (value && typeof value === 'object') {
    const out = {}
    for (const [k, v] of Object.entries(value)) {
      if (OPENCLAW_SECRET_KEYS.has(k.toLowerCase())) {
        out[k] = '<REDACTED>'
      } else {
        out[k] = scrubOpenClawSecrets(v, options)
      }
    }
    return out
  }
  return value
}

export function sanitizeOpenClawEvidence(payload, options = {}) {
  const scrubbed = scrubOpenClawSecrets(payload, options)
  return sanitizeAcceptanceReport(scrubbed, options)
}

function defaultExec(command, args, options = {}) {
  const res = spawnSync(command, args, {
    cwd: options.cwd,
    env: options.env,
    encoding: 'utf8',
    timeout: options.timeoutMs ?? 5000,
    maxBuffer: 4 * 1024 * 1024,
  })
  return {
    status: res.status,
    signal: res.signal,
    stdout: res.stdout ?? '',
    stderr: res.stderr ?? '',
    error: res.error ?? null,
  }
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

async function defaultProbeGatewayReachability(gatewayUrl = 'ws://127.0.0.1:18789', timeoutMs = 1200) {
  let host = '127.0.0.1'
  let port = 18789
  try {
    const parsed = new URL(gatewayUrl)
    host = parsed.hostname || '127.0.0.1'
    port = Number.parseInt(parsed.port, 10) || (parsed.protocol === 'wss:' ? 443 : 18789)
  } catch {
    return {
      reachable: false,
      authenticated: false,
      pairingRequired: false,
      reason: `Invalid OpenClaw Gateway URL: ${gatewayUrl}`,
    }
  }

  return await new Promise(resolveProbe => {
    const sock = createConnection({ host, port })
    let settled = false
    const finish = result => {
      if (settled) return
      settled = true
      sock.destroy()
      resolveProbe(result)
    }
    const timer = setTimeout(() => {
      finish({
        reachable: false,
        authenticated: false,
        pairingRequired: false,
        reason: `OpenClaw Gateway did not respond at ${host}:${port} within ${timeoutMs}ms.`,
      })
    }, timeoutMs)

    sock.once('connect', () => {
      clearTimeout(timer)
      finish({
        reachable: true,
        authenticated: true,
        pairingRequired: false,
        reason: null,
      })
    })
    sock.once('error', error => {
      clearTimeout(timer)
      finish({
        reachable: false,
        authenticated: false,
        pairingRequired: false,
        reason: `OpenClaw Gateway unreachable at ${host}:${port} (${error?.code ?? error?.message ?? 'connection_error'}).`,
      })
    })
  })
}

export async function probeOpenClawEnvironment(options = {}) {
  const exec = typeof options.exec === 'function' ? options.exec : defaultExec
  const env = options.env ?? process.env
  const homeDir = options.homeDir ?? homedir()
  const openclawBin = nonEmptyString(options.openclawBin) ?? 'openclaw'
  const gatewayUrl = nonEmptyString(options.gatewayUrl) ?? 'ws://127.0.0.1:18789'

  const verRes = exec(openclawBin, ['--version'], { env, timeoutMs: 5000 })
  if (verRes.error || verRes.status !== 0) {
    const reason = `OpenClaw CLI "${openclawBin}" is unavailable (${verRes.error?.code ?? `exit ${verRes.status}`}).`
    return {
      harness: OPENCLAW_HARNESS,
      available: false,
      authenticated: false,
      version: null,
      entries: {
        [OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.id]: {
          available: false,
          ready: false,
          reason,
        },
        [OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id]: {
          available: false,
          ready: false,
          pairingRequired: false,
          reason,
        },
      },
      reason: sanitizeText(reason, { homeDir }),
    }
  }

  const version = (verRes.stdout || verRes.stderr || '').trim().split(/\r?\n/)[0]?.trim() || 'detected'
  const hasConfigDir = await pathExists(join(homeDir, '.openclaw'))
  const hasConfigFile = await pathExists(join(homeDir, '.openclaw/openclaw.json'))
  const localReady = hasConfigDir || hasConfigFile || Boolean(options.pluginPath)
  const localReason = localReady
    ? null
    : 'No read-only OpenClaw configuration detected under current user account for local_interactive_plugin.'

  const gatewayProbeFn = typeof options.gatewayProbe === 'function'
    ? options.gatewayProbe
    : () => defaultProbeGatewayReachability(gatewayUrl, options.gatewayTimeoutMs ?? 1200)
  const gwStatus = await gatewayProbeFn({ gatewayUrl, env, homeDir })
  const gwReady = Boolean(gwStatus?.reachable) && gwStatus?.authenticated !== false && gwStatus?.pairingRequired !== true
  const gwReason = gwReady
    ? null
    : sanitizeText(
        gwStatus?.reason ??
          (gwStatus?.pairingRequired
            ? 'OpenClaw Gateway pairing required (run `openclaw devices approve`).'
            : 'OpenClaw Gateway subscription is unavailable or unauthenticated.'),
        { homeDir },
      )

  const authenticated = localReady || gwReady
  const blockReasons = [localReason, gwReason].filter(Boolean)

  return {
    harness: OPENCLAW_HARNESS,
    available: true,
    authenticated,
    version,
    entries: {
      [OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.id]: {
        available: true,
        ready: localReady,
        reason: localReason ? sanitizeText(localReason, { homeDir }) : null,
      },
      [OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id]: {
        available: Boolean(gwStatus?.reachable),
        ready: gwReady,
        pairingRequired: Boolean(gwStatus?.pairingRequired),
        reason: gwReason,
      },
    },
    reason: blockReasons.length > 0 ? sanitizeText(blockReasons.join('; '), { homeDir }) : null,
  }
}

const MISSING_EVIDENCE_CODES = new Set([
  'missing_tool_signal',
  'missing_monitor_session',
  'missing_ui_state',
  'missing_task_result',
  'missing_session_id',
  'missing_turn_id',
  'process_launch_only',
  'missing_domain_observation',
  'missing_lifecycle_phase',
  'missing_dual_path_signal',
  'missing_gateway_approval_evidence',
  'missing_gateway_approval_request_signal',
  'missing_gateway_approval_resolve_signal',
  'missing_local_no_guess_evidence',
  'missing_non_interactive_probes',
  'missing_reconnect_baseline',
  'missing_required_entry_evidence',
  'incomplete_entry_evidence',
  'process_launch_only_entry_evidence',
])

function isPathWithinRoots(candidatePath, roots = []) {
  if (!nonEmptyString(candidatePath)) return false
  const resolvedCandidate = resolve(candidatePath)
  for (const root of roots) {
    if (!nonEmptyString(root)) continue
    const resolvedRoot = resolve(root)
    if (resolvedCandidate === resolvedRoot) continue
    const rel = relative(resolvedRoot, resolvedCandidate)
    if (rel !== '' && !rel.startsWith('..') && !rel.startsWith('/')) {
      return true
    }
  }
  return false
}

function requiredEntriesForTask(task = {}) {
  if (task.taskKind === OPENCLAW_TASK_KINDS.DUAL_PATH_MERGE) {
    return [...OPENCLAW_REQUIRED_ENTRY_POINT_IDS]
  }
  const entryKind = nonEmptyString(task.entryKind)
  if (entryKind && OPENCLAW_REQUIRED_ENTRY_POINT_IDS.includes(entryKind)) {
    return [entryKind]
  }
  if (
    task.taskKind === OPENCLAW_TASK_KINDS.LOCAL_LIFECYCLE ||
    task.taskKind === OPENCLAW_TASK_KINDS.LOCAL_NO_GUESSED_APPROVAL
  ) {
    return [OPENCLAW_ENTRY_POINTS.LOCAL_INTERACTIVE_PLUGIN.id]
  }
  return [OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id]
}

function evaluateTaskDomain(task, domainObservation) {
  const taskKind = task?.taskKind
  if (!taskKind) return null
  if (!domainObservation || typeof domainObservation !== 'object') {
    return {
      ok: false,
      status: OUTCOME_STATES.FUNCTIONAL_FAILURE,
      classification: 'missing_evidence',
      violations: [
        {
          code: 'missing_domain_observation',
          message: `OpenClaw task "${taskKind}" did not provide domain observation evidence.`,
        },
      ],
    }
  }

  switch (taskKind) {
    case OPENCLAW_TASK_KINDS.LOCAL_LIFECYCLE:
    case OPENCLAW_TASK_KINDS.GATEWAY_LIFECYCLE:
    case OPENCLAW_TASK_KINDS.CANCEL:
    case OPENCLAW_TASK_KINDS.RESTART_RECOVERY:
    case OPENCLAW_TASK_KINDS.SAFE_ERROR:
      return evaluateOpenClawLifecycle(domainObservation)
    case OPENCLAW_TASK_KINDS.LOCAL_NO_GUESSED_APPROVAL:
    case OPENCLAW_TASK_KINDS.GATEWAY_APPROVAL:
      return evaluateApprovalVisibility(domainObservation)
    case OPENCLAW_TASK_KINDS.DUAL_PATH_MERGE:
      return evaluateDualPathSessionMerge(domainObservation)
    case OPENCLAW_TASK_KINDS.NON_INTERACTIVE_EXCLUSION:
      return evaluateNonInteractiveExclusion(domainObservation)
    case OPENCLAW_TASK_KINDS.GATEWAY_RECONNECT_DEDUP:
      return evaluateGatewayReconnectIntegrity(domainObservation)
    default:
      return null
  }
}

function classifyViolations(violations = []) {
  if (!Array.isArray(violations) || violations.length === 0) {
    return 'passed'
  }
  const hasFunctional = violations.some(v => !MISSING_EVIDENCE_CODES.has(v?.code))
  return hasFunctional ? 'functional_failure' : 'missing_evidence'
}

function reapScopedPid(pid) {
  if (!Number.isInteger(pid) || pid <= 0 || pid === process.pid) return false
  try {
    process.kill(pid, 0)
  } catch {
    return false
  }
  try {
    process.kill(pid, 'SIGTERM')
    return true
  } catch {
    return false
  }
}

export function createOpenClawAcceptanceDriver(options = {}) {
  const probeEnvironmentFn = typeof options.probeEnvironment === 'function'
    ? options.probeEnvironment
    : probeOpts => probeOpenClawEnvironment({ ...options, ...probeOpts })
  const executeTaskFn = typeof options.executeTask === 'function' ? options.executeTask : null

  async function openClawAcceptanceDriver(context = {}) {
    const task = context.task ?? {}
    const entryKind = nonEmptyString(task.entryKind) ?? OPENCLAW_ENTRY_POINTS.GATEWAY_SUBSCRIPTION.id
    const homeDir = options.homeDir ?? context.homeDir ?? homedir()
    const env = options.env ?? context.env ?? process.env
    const signal = context.signal ?? null

    if (signal?.aborted) {
      throw new Error(signal.reason instanceof Error ? signal.reason.message : 'OpenClaw task aborted before start.')
    }

    const envProbe = await probeEnvironmentFn({ homeDir, env, task, context })
    const toolVersion = envProbe?.version ?? null
    const requiredEntries = requiredEntriesForTask(task)

    if (!envProbe?.available) {
      const reason = sanitizeText(envProbe?.reason ?? 'OpenClaw CLI is unavailable in current environment.', { homeDir })
      return {
        environmentBlocked: true,
        invocations: 0,
        costUsd: 0,
        reason,
        evidence: sanitizeOpenClawEvidence(
          {
            entryKind,
            toolVersion,
            classification: 'environment_blocked',
            reason,
            entries: envProbe?.entries ?? null,
          },
          { homeDir },
        ),
      }
    }

    const unreadyEntries = requiredEntries
      .map(id => ({ id, info: envProbe?.entries?.[id] ?? null }))
      .filter(({ info }) => !info?.ready)

    if (unreadyEntries.length > 0) {
      const rawReason = unreadyEntries
        .map(({ id, info }) => info?.reason ?? `OpenClaw entry "${id}" is not ready.`)
        .join('; ')
      const reason = sanitizeText(rawReason, { homeDir })
      return {
        environmentBlocked: true,
        invocations: 0,
        costUsd: 0,
        reason,
        evidence: sanitizeOpenClawEvidence(
          {
            entryKind,
            toolVersion,
            classification: 'environment_blocked',
            reason,
            blockedEntries: unreadyEntries.map(e => e.id),
            entries: envProbe?.entries ?? null,
          },
          { homeDir },
        ),
      }
    }

    if (!executeTaskFn) {
      const reason = 'OpenClaw live task executor is not attached; explicit release acceptance runner must supply an authorized executor.'
      return {
        environmentBlocked: true,
        invocations: 0,
        costUsd: 0,
        reason,
        evidence: sanitizeOpenClawEvidence(
          {
            entryKind,
            toolVersion,
            classification: 'environment_blocked',
            reason,
          },
          { homeDir },
        ),
      }
    }

    const allowedCleanupRoots = [context.projectDir, context.profileDir].filter(Boolean)
    const taskTempPaths = new Set()
    const taskPids = new Set()
    const rejectedCleanupPaths = []
    let taskCleanupHook = null

    const registerTaskTempPath = targetPath => {
      if (!nonEmptyString(targetPath)) return false
      if (!isPathWithinRoots(targetPath, allowedCleanupRoots)) {
        rejectedCleanupPaths.push(targetPath)
        return false
      }
      const resolved = resolve(targetPath)
      taskTempPaths.add(resolved)
      if (typeof context.registerTempPath === 'function') {
        context.registerTempPath(resolved)
      }
      return true
    }

    const registerTaskPid = pid => {
      if (!Number.isInteger(pid) || pid <= 0 || pid === process.pid) return false
      taskPids.add(pid)
      if (typeof context.registerChildPid === 'function') {
        context.registerChildPid(pid)
      }
      return true
    }

    let execResult = null
    let removedTaskPaths = []
    let reapedTaskPids = []

    try {
      if (signal?.aborted) {
        throw new Error(signal.reason instanceof Error ? signal.reason.message : 'OpenClaw task aborted.')
      }

      execResult = await executeTaskFn({
        ...context,
        task,
        envProbe,
        toolVersion,
        registerTempPath: registerTaskTempPath,
        registerChildPid: registerTaskPid,
        registerCleanup: fn => {
          if (typeof fn === 'function') taskCleanupHook = fn
        },
      })

      if (signal?.aborted) {
        throw new Error(signal.reason instanceof Error ? signal.reason.message : 'OpenClaw task aborted after execution.')
      }
    } finally {
      if (taskCleanupHook) {
        try {
          await taskCleanupHook()
        } catch {
          // Best-effort task cleanup
        }
      }
      for (const pid of taskPids) {
        if (reapScopedPid(pid)) {
          reapedTaskPids.push(pid)
        }
      }
      for (const tempPath of taskTempPaths) {
        if (isPathWithinRoots(tempPath, allowedCleanupRoots) && (await pathExists(tempPath))) {
          await rm(tempPath, { recursive: true, force: true }).catch(() => {})
          if (!(await pathExists(tempPath))) {
            removedTaskPaths.push(tempPath)
          }
        }
      }
    }

    if (execResult?.environmentBlocked) {
      const reason = sanitizeText(execResult.reason ?? 'OpenClaw environment blocked during execution.', { homeDir })
      return {
        environmentBlocked: true,
        invocations: Number.isInteger(execResult.invocations) && execResult.invocations >= 0 ? execResult.invocations : 0,
        costUsd: Number.isFinite(execResult.costUsd) && execResult.costUsd >= 0 ? execResult.costUsd : 0,
        reason,
        evidence: sanitizeOpenClawEvidence(
          {
            ...(execResult.evidence ?? {}),
            entryKind,
            toolVersion,
            classification: 'environment_blocked',
            reason,
          },
          { homeDir },
        ),
      }
    }

    const rawEvidence = execResult?.evidence && typeof execResult.evidence === 'object'
      ? { ...execResult.evidence }
      : {}

    const correlation = correlateTurnEvidence(rawEvidence, {
      harness: OPENCLAW_HARNESS,
      entryKind,
      expectedMonitorState: task.expectedMonitorState,
      expectedUiStatus: task.expectedUiStatus,
      expectedOutcome: task.expectedOutcome,
      projectDir: context.projectDir,
    })

    const domainEvaluation = evaluateTaskDomain(task, execResult?.domainObservation)
    const combinedViolations = [
      ...(correlation.mismatches ?? []),
      ...(domainEvaluation?.violations ?? []),
    ]
    const classification = classifyViolations(combinedViolations)

    if (classification !== 'passed' && rawEvidence.taskResult && typeof rawEvidence.taskResult === 'object') {
      rawEvidence.taskResult = {
        ...rawEvidence.taskResult,
        verified: false,
      }
    }

    const sanitizedEvidence = sanitizeOpenClawEvidence(
      {
        ...rawEvidence,
        entryKind,
        toolVersion,
        classification,
        domainEvaluation,
        violations: combinedViolations,
        scopedCleanup: {
          removedTaskPathsCount: removedTaskPaths.length,
          reapedTaskPidsCount: reapedTaskPids.length,
          rejectedOutOfScopePathsCount: rejectedCleanupPaths.length,
        },
      },
      { homeDir },
    )

    return {
      environmentBlocked: false,
      invocations: Number.isInteger(execResult?.invocations) && execResult.invocations >= 0 ? execResult.invocations : 1,
      costUsd: Number.isFinite(execResult?.costUsd) && execResult.costUsd >= 0 ? execResult.costUsd : 0,
      classification,
      evidence: sanitizedEvidence,
    }
  }

  openClawAcceptanceDriver.harness = OPENCLAW_HARNESS
  openClawAcceptanceDriver.entryPoints = [...OPENCLAW_REQUIRED_ENTRY_POINT_IDS]
  return openClawAcceptanceDriver
}

export function summarizeOpenClawAcceptanceRun(items = [], options = {}) {
  const list = Array.isArray(items) ? items : []
  const homeDir = options.homeDir ?? homedir()
  const counts = {
    total: list.length,
    passed: 0,
    missing_evidence: 0,
    environment_blocked: 0,
    functional_failure: 0,
    not_run: 0,
  }

  let detectedVersion = nonEmptyString(options.toolVersion)
  const coverageObs = []
  const conclusions = []

  for (const item of list) {
    if (!item || typeof item !== 'object') continue
    const evidence = item.evidence && typeof item.evidence === 'object' ? item.evidence : null
    if (!detectedVersion && nonEmptyString(evidence?.toolVersion)) {
      detectedVersion = nonEmptyString(evidence.toolVersion)
    }

    const entryKind = nonEmptyString(item.entryKind) ?? nonEmptyString(evidence?.entryKind)
    const explicitClass = nonEmptyString(evidence?.classification)
    let itemClass = explicitClass
    if (!itemClass) {
      if (item.status === OUTCOME_STATES.PASSED) itemClass = 'passed'
      else if (item.status === OUTCOME_STATES.ENVIRONMENT_BLOCKED) itemClass = 'environment_blocked'
      else if (item.status === OUTCOME_STATES.NOT_RUN) itemClass = 'not_run'
      else itemClass = 'functional_failure'
    }

    if (itemClass === 'passed') counts.passed += 1
    else if (itemClass === 'missing_evidence') counts.missing_evidence += 1
    else if (itemClass === 'environment_blocked') counts.environment_blocked += 1
    else if (itemClass === 'not_run') counts.not_run += 1
    else counts.functional_failure += 1

    const sessionId =
      nonEmptyString(evidence?.toolSignal?.sessionId) ??
      nonEmptyString(evidence?.monitorSession?.sessionId) ??
      nonEmptyString(item.correlation?.sessionId)
    const turnId =
      nonEmptyString(evidence?.toolSignal?.turnId) ??
      nonEmptyString(evidence?.monitorSession?.turnId) ??
      nonEmptyString(item.correlation?.turnId)

    coverageObs.push({
      entryKind,
      status: item.status,
      sessionId,
      turnId,
      hasRealTaskSignal: Boolean(sessionId && turnId && evidence?.toolSignal?.processOnly !== true),
      reason: item.reason ?? evidence?.reason ?? null,
    })

    conclusions.push({
      id: item.id ?? null,
      entryKind,
      status: item.status ?? OUTCOME_STATES.NOT_RUN,
      classification: itemClass,
      reason: item.reason ?? evidence?.reason ?? null,
    })
  }

  const entryCoverage = verifyOpenClawEntryCoverage(coverageObs, {
    requiredEntries: options.requiredEntries,
  })

  let overallClassification = 'passed'
  let overallStatus = OUTCOME_STATES.PASSED
  if (counts.functional_failure > 0 || entryCoverage.classification === 'functional_failure') {
    overallClassification = 'functional_failure'
    overallStatus = OUTCOME_STATES.FUNCTIONAL_FAILURE
  } else if (counts.missing_evidence > 0 || entryCoverage.classification === 'missing_evidence') {
    overallClassification = 'missing_evidence'
    overallStatus = OUTCOME_STATES.FUNCTIONAL_FAILURE
  } else if (counts.environment_blocked > 0 || entryCoverage.classification === 'environment_blocked') {
    overallClassification = 'environment_blocked'
    overallStatus = OUTCOME_STATES.ENVIRONMENT_BLOCKED
  } else if (counts.total === 0 || counts.not_run > 0) {
    overallClassification = 'not_run'
    overallStatus = OUTCOME_STATES.NOT_RUN
  }

  return sanitizeOpenClawEvidence(
    {
      harness: OPENCLAW_HARNESS,
      toolVersion: detectedVersion,
      overallStatus,
      classification: overallClassification,
      counts,
      entryCoverage,
      conclusions,
    },
    { homeDir },
  )
}
