import { lstat, mkdir, writeFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { join, relative, resolve } from 'node:path'
import { correlateTurnEvidence } from '../real-acceptance-runner.mjs'
import { sanitizeText } from '../sanitize.mjs'

export const PI_HARNESS = 'pi'
export const PI_ENTRY_KIND = 'extension'

export const PI_OUTCOME_CATEGORIES = Object.freeze({
  PASSED: 'passed',
  MISSING_EVIDENCE: 'missing_evidence',
  ENVIRONMENT_BLOCKED: 'environment_blocked',
  FUNCTIONAL_FAILURE: 'functional_failure',
})

export const PI_TASK_KINDS = Object.freeze({
  LIFECYCLE_COMPLETE: 'pi-extension-lifecycle-complete',
  LIFECYCLE_CANCEL: 'pi-extension-lifecycle-cancel',
  LIFECYCLE_RESTART_RECOVERY: 'pi-extension-restart-recovery',
  LIFECYCLE_SAFE_ERROR: 'pi-extension-safe-error',
  AUTO_RETRY_SETTLE: 'pi-extension-auto-retry',
  INTERACTIVE_CHECKS: 'pi-extension-interactive',
})

export const PI_ENTRY_POINTS = Object.freeze([
  Object.freeze({
    entryKind: PI_ENTRY_KIND,
    displayName: 'Pi Extension (agent-monitor.js)',
    sourceKind: 'extension',
    adapterIdPrefix: 'pi-ext:',
    adapterRelativePath: 'Contents/Resources/agent-monitor/src/adapters/pi.js',
    requiresNativeSignal: true,
    supportedLifecycle: Object.freeze([
      'create',
      'work',
      'finish',
      'cancel',
      'restart_recovery',
      'safe_error',
    ]),
    supportedInteractions: Object.freeze(['question', 'approval', 'subagent']),
    declaredBlindSpots: Object.freeze([
      'transient_retry',
      'approval_state',
      'user_question',
      'subagent_topology',
      'background_tasks',
      'process_liveness',
      'turn_boundary',
    ]),
  }),
])

const DEFAULT_TASK_DEFINITIONS = Object.freeze([
  Object.freeze({
    id: PI_TASK_KINDS.LIFECYCLE_COMPLETE,
    taskKind: PI_TASK_KINDS.LIFECYCLE_COMPLETE,
    harness: PI_HARNESS,
    entryKind: PI_ENTRY_KIND,
    invokesRealModel: true,
    estimatedCostUsd: 0.02,
    plannedInvocations: 1,
    expectedMonitorState: 'completed',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
  }),
  Object.freeze({
    id: PI_TASK_KINDS.LIFECYCLE_CANCEL,
    taskKind: PI_TASK_KINDS.LIFECYCLE_CANCEL,
    harness: PI_HARNESS,
    entryKind: PI_ENTRY_KIND,
    invokesRealModel: true,
    estimatedCostUsd: 0.01,
    plannedInvocations: 1,
    expectedMonitorState: 'cancelled',
    expectedUiStatus: 'idle',
    expectedOutcome: 'cancelled',
  }),
  Object.freeze({
    id: PI_TASK_KINDS.LIFECYCLE_RESTART_RECOVERY,
    taskKind: PI_TASK_KINDS.LIFECYCLE_RESTART_RECOVERY,
    harness: PI_HARNESS,
    entryKind: PI_ENTRY_KIND,
    invokesRealModel: true,
    estimatedCostUsd: 0.02,
    plannedInvocations: 1,
    expectedMonitorState: 'completed',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
  }),
  Object.freeze({
    id: PI_TASK_KINDS.LIFECYCLE_SAFE_ERROR,
    taskKind: PI_TASK_KINDS.LIFECYCLE_SAFE_ERROR,
    harness: PI_HARNESS,
    entryKind: PI_ENTRY_KIND,
    invokesRealModel: true,
    estimatedCostUsd: 0.01,
    plannedInvocations: 1,
    expectedMonitorState: 'error',
    expectedUiStatus: 'error',
    expectedOutcome: 'error',
  }),
  Object.freeze({
    id: PI_TASK_KINDS.AUTO_RETRY_SETTLE,
    taskKind: PI_TASK_KINDS.AUTO_RETRY_SETTLE,
    harness: PI_HARNESS,
    entryKind: PI_ENTRY_KIND,
    invokesRealModel: true,
    estimatedCostUsd: 0.03,
    plannedInvocations: 1,
    expectedMonitorState: 'completed',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
  }),
  Object.freeze({
    id: PI_TASK_KINDS.INTERACTIVE_CHECKS,
    taskKind: PI_TASK_KINDS.INTERACTIVE_CHECKS,
    harness: PI_HARNESS,
    entryKind: PI_ENTRY_KIND,
    invokesRealModel: true,
    estimatedCostUsd: 0.03,
    plannedInvocations: 1,
    expectedMonitorState: 'completed',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
  }),
])

export function createPiAcceptanceTasks(options = {}) {
  const include = Array.isArray(options.include) && options.include.length > 0
    ? new Set(options.include)
    : null
  const invokesRealModel = options.invokesRealModel !== undefined
    ? Boolean(options.invokesRealModel)
    : true

  return DEFAULT_TASK_DEFINITIONS
    .filter(def => !include || include.has(def.id))
    .map(def => ({
      ...def,
      invokesRealModel,
    }))
}

function nonEmptyString(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  return trimmed.length > 0 ? trimmed : null
}

function quoteJsSingleString(value) {
  return `'${String(value)
    .replaceAll('\\', '\\\\')
    .replaceAll("'", "\\'")
    .replaceAll('\r', '\\r')
    .replaceAll('\n', '\\n')
    .replaceAll('\u2028', '\\u2028')
    .replaceAll('\u2029', '\\u2029')}'`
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

export async function preparePiIsolatedEnvironment({
  instance,
  task,
  profileDir,
  projectDir,
  homeDir = homedir(),
  baseEnv = process.env,
  extensionAdapterPath = null,
  registerTempPath = null,
} = {}) {
  const socketPath = nonEmptyString(instance?.socketPath)
  if (!socketPath) {
    return {
      ok: false,
      category: PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE,
      code: 'missing_isolated_socket',
      message: 'Isolated AgentDeck instance did not provide a run-scoped monitor socketPath.',
    }
  }

  const dailySocket = resolve(join(homeDir, '.agent-monitor/ingest.sock'))
  if (resolve(socketPath) === dailySocket) {
    return {
      ok: false,
      category: PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE,
      code: 'daily_socket_forbidden',
      message: `Refusing to use daily monitor socket (${dailySocket}) for isolated Pi acceptance.`,
    }
  }

  const resolvedAdapterPath = nonEmptyString(extensionAdapterPath)
    ?? (nonEmptyString(instance?.bundlePath)
      ? join(instance.bundlePath, PI_ENTRY_POINTS[0].adapterRelativePath)
      : null)

  if (!resolvedAdapterPath || !(await pathExists(resolvedAdapterPath))) {
    return {
      ok: false,
      category: PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE,
      code: 'missing_bundled_pi_adapter',
      message: `Candidate bundle Pi extension adapter not found at ${resolvedAdapterPath ?? '(none)'}.`,
    }
  }

  const safeProfileDir = nonEmptyString(profileDir)
  if (!safeProfileDir) {
    return {
      ok: false,
      category: PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE,
      code: 'missing_profile_dir',
      message: 'Isolated Pi acceptance requires a dedicated run profileDir.',
    }
  }

  const extensionDir = join(safeProfileDir, 'pi-extension')
  const extensionShimPath = join(extensionDir, 'agent-monitor.js')
  await mkdir(extensionDir, { recursive: true, mode: 0o700 })
  const shimContent = `export { default } from ${quoteJsSingleString(resolve(resolvedAdapterPath))}\n`
  await writeFile(extensionShimPath, shimContent, 'utf8')

  if (typeof registerTempPath === 'function') {
    registerTempPath(extensionDir)
  }

  const env = { ...baseEnv }
  delete env.AGENT_MONITOR_DISABLED
  env.AGENT_MONITOR_SOCKET = socketPath
  env.AGENTDECK_ACCEPTANCE_HARNESS = PI_HARNESS
  env.AGENTDECK_ACCEPTANCE_ENTRY = PI_ENTRY_KIND
  if (nonEmptyString(instance?.runID)) {
    env.AGENTDECK_ACCEPTANCE_RUN_ID = instance.runID
  }
  if (nonEmptyString(task?.id)) {
    env.AGENTDECK_ACCEPTANCE_TASK_ID = task.id
  }
  if (nonEmptyString(projectDir)) {
    env.AGENTDECK_ACCEPTANCE_PROJECT_DIR = resolve(projectDir)
  }

  return {
    ok: true,
    adapterPath: resolve(resolvedAdapterPath),
    extensionDir,
    extensionShimPath,
    socketPath,
    env,
  }
}

function isPathInsideDir(candidatePath, baseDir) {
  if (!candidatePath || !baseDir) return false
  const resolvedBase = resolve(baseDir)
  const resolvedCandidate = resolve(candidatePath)
  if (resolvedCandidate === resolvedBase) return true
  const rel = relative(resolvedBase, resolvedCandidate)
  return rel !== '' && !rel.startsWith('..') && !rel.startsWith('/')
}

function extractFrameTimestampMs(frame) {
  if (Number.isFinite(frame?.occurred_at_ms)) return frame.occurred_at_ms
  if (Number.isFinite(frame?.ts)) return frame.ts
  if (Number.isFinite(frame?.timestamp)) return frame.timestamp
  if (typeof frame?.occurred_at === 'string') {
    const parsed = Date.parse(frame.occurred_at)
    if (Number.isFinite(parsed)) return parsed
  }
  return null
}

function extractFrameSessionId(frame) {
  return nonEmptyString(frame?.instance_id)
    ?? nonEmptyString(frame?.session_id)
    ?? nonEmptyString(frame?.sessionId)
    ?? nonEmptyString(frame?.payload?.session_id)
}

function extractFrameTurnId(frame) {
  return nonEmptyString(frame?.payload?.turn_id)
    ?? nonEmptyString(frame?.turn_id)
    ?? nonEmptyString(frame?.turnId)
}

function extractFrameCwd(frame) {
  return nonEmptyString(frame?.payload?.metadata?.cwd)
    ?? nonEmptyString(frame?.payload?.cwd)
    ?? nonEmptyString(frame?.cwd)
    ?? nonEmptyString(frame?.projectPath)
}

function isGenuinePiExtensionFrame(frame) {
  if (!frame || typeof frame !== 'object') return false
  const sourceKind = nonEmptyString(frame.source_kind) ?? nonEmptyString(frame.sourceKind)
  const adapterId = nonEmptyString(frame.adapter_id) ?? nonEmptyString(frame.adapterId)
  const harness = nonEmptyString(frame.harness)
  if (sourceKind !== 'extension') return false
  if (!adapterId || !adapterId.startsWith('pi-ext:')) return false
  if (harness && harness !== PI_HARNESS) return false
  const type = nonEmptyString(frame.type)
  if (!type || type === 'process.started' || type === 'process.launched') return false
  return true
}

export function verifyPiExtensionProvenance(observation = {}, expectation = {}) {
  const frames = Array.isArray(observation?.frames) ? observation.frames : []
  const extensionFrames = frames.filter(isGenuinePiExtensionFrame)
  const problems = []

  const extensionLoaded = observation?.extensionLoaded === true || extensionFrames.length > 0
  if (!extensionLoaded || extensionFrames.length === 0) {
    const contextHints = []
    if (observation?.processDetected) contextHints.push('process detected')
    if (observation?.uiCardPresent) contextHints.push('UI session card present')
    if (frames.length > 0) {
      const nonExtKinds = [...new Set(frames.map(f => f?.source_kind ?? f?.sourceKind ?? 'unknown'))]
      contextHints.push(`only non-extension frames (${nonExtKinds.join(', ')})`)
    }
    const hintText = contextHints.length > 0 ? ` (${contextHints.join('; ')})` : ''
    const message = `Missing Pi extension evidence${hintText}: Pi extension must load and emit source_kind="extension" (pi-ext:*) events traceable to the current task and turn.`
    return {
      ok: false,
      category: PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE,
      code: 'missing_extension_evidence',
      extensionVerified: false,
      extensionFrameCount: 0,
      sessionId: null,
      turnId: null,
      adapterIds: [],
      emittedTypes: [],
      problems: [{ code: 'missing_extension_evidence', message }],
      message,
    }
  }

  const adapterIds = [...new Set(extensionFrames.map(f => nonEmptyString(f.adapter_id) ?? nonEmptyString(f.adapterId)).filter(Boolean))]
  const emittedTypes = extensionFrames.map(f => f.type)
  const sessionIds = [...new Set(extensionFrames.map(extractFrameSessionId).filter(Boolean))]
  const turnIds = [...new Set(extensionFrames.map(extractFrameTurnId).filter(Boolean))]
  const cwds = [...new Set(extensionFrames.map(extractFrameCwd).filter(Boolean))]

  const sessionId = sessionIds[0] ?? null
  const turnId = turnIds[0] ?? null

  if (!sessionId) {
    problems.push({
      code: 'missing_session_traceability',
      message: 'Pi extension emitted frames without a traceable sessionId/instance_id.',
    })
  }
  if (!turnId) {
    problems.push({
      code: 'missing_turn_traceability',
      message: 'Pi extension emitted frames without any traceable turn_id for the current task.',
    })
  }

  if (problems.length > 0) {
    return {
      ok: false,
      category: PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE,
      code: problems[0].code,
      extensionVerified: false,
      extensionFrameCount: extensionFrames.length,
      sessionId,
      turnId,
      adapterIds,
      emittedTypes,
      problems,
      message: problems.map(p => p.message).join('; '),
    }
  }

  if (expectation.expectedSessionId && !sessionIds.includes(expectation.expectedSessionId)) {
    problems.push({
      code: 'extension_session_mismatch',
      message: `Extension frames reported sessionId(s) [${sessionIds.join(', ')}], expected ${expectation.expectedSessionId}.`,
    })
  }
  if (expectation.expectedTurnId && !turnIds.includes(expectation.expectedTurnId)) {
    problems.push({
      code: 'extension_turn_mismatch',
      message: `Extension frames reported turnId(s) [${turnIds.join(', ')}], expected ${expectation.expectedTurnId}.`,
    })
  }

  if (Number.isFinite(expectation.taskStartedAtMs)) {
    const cutoff = expectation.taskStartedAtMs - 1000
    for (const frame of extensionFrames) {
      const ts = extractFrameTimestampMs(frame)
      if (Number.isFinite(ts) && ts < cutoff) {
        problems.push({
          code: 'stale_extension_evidence',
          message: `Extension frame "${frame.type}" timestamp (${ts}) predates task start (${expectation.taskStartedAtMs}).`,
        })
      }
    }
  }

  if (expectation.projectDir && cwds.length > 0) {
    for (const cwd of cwds) {
      if (!isPathInsideDir(cwd, expectation.projectDir)) {
        problems.push({
          code: 'extension_cwd_outside_temp_project',
          message: `Extension frame cwd (${cwd}) is outside the run's isolated temporary project directory.`,
        })
      }
    }
  }

  if (problems.length > 0) {
    return {
      ok: false,
      category: PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE,
      code: problems[0].code,
      extensionVerified: false,
      extensionFrameCount: extensionFrames.length,
      sessionId: expectation.expectedSessionId && sessionIds.includes(expectation.expectedSessionId)
        ? expectation.expectedSessionId
        : sessionId,
      turnId: expectation.expectedTurnId && turnIds.includes(expectation.expectedTurnId)
        ? expectation.expectedTurnId
        : turnId,
      adapterIds,
      emittedTypes,
      problems,
      message: problems.map(p => p.message).join('; '),
    }
  }

  return {
    ok: true,
    category: PI_OUTCOME_CATEGORIES.PASSED,
    code: null,
    extensionVerified: true,
    extensionFrameCount: extensionFrames.length,
    sessionId: expectation.expectedSessionId ?? sessionId,
    turnId: expectation.expectedTurnId ?? turnId,
    adapterIds,
    emittedTypes,
    problems: [],
    message: `Verified ${extensionFrames.length} native Pi extension frame(s) traceable to session ${expectation.expectedSessionId ?? sessionId}, turn ${expectation.expectedTurnId ?? turnId}.`,
  }
}

export function verifyPiAutoRetryDistinction(timeline = {}) {
  const steps = Array.isArray(timeline?.steps) ? timeline.steps : []
  const expectedOutcome = nonEmptyString(timeline?.expectedOutcome) ?? 'completed'
  const expectedTurnId = nonEmptyString(timeline?.turnId)
  const expectedTurnGeneration = Number.isInteger(timeline?.turnGeneration) ? timeline.turnGeneration : null

  const intermediateSteps = steps.filter(s => s?.kind === 'intermediate_agent_end')
  const settleSteps = steps.filter(s => s?.kind === 'agent_settled')

  if (intermediateSteps.length === 0) {
    const message = 'Missing intermediate attempt agent_end observation before retry settle.'
    return {
      ok: false,
      category: PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE,
      code: 'missing_intermediate_attempt_evidence',
      intermediateReminderCount: 0,
      finalReminderCount: 0,
      totalCompletionReminders: 0,
      totalErrorAlerts: 0,
      problems: [{ code: 'missing_intermediate_attempt_evidence', message }],
      message,
    }
  }

  if (settleSteps.length === 0) {
    const message = 'Missing final agent_settled observation for auto-retry turn.'
    return {
      ok: false,
      category: PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE,
      code: 'missing_final_settle_evidence',
      intermediateReminderCount: 0,
      finalReminderCount: 0,
      totalCompletionReminders: 0,
      totalErrorAlerts: 0,
      problems: [{ code: 'missing_final_settle_evidence', message }],
      message,
    }
  }

  const problems = []
  let intermediateReminderCount = 0
  let finalReminderCount = 0
  let totalCompletionReminders = 0
  let totalErrorAlerts = 0

  for (const step of steps) {
    const completionDelta = Number.isFinite(step?.completionReminderDelta) ? step.completionReminderDelta : 0
    const errorDelta = Number.isFinite(step?.errorAlertDelta) ? step.errorAlertDelta : 0
    totalCompletionReminders += completionDelta
    totalErrorAlerts += errorDelta

    if (expectedTurnId && nonEmptyString(step?.turnId) && step.turnId !== expectedTurnId) {
      problems.push({
        code: 'retry_split_turn_identity',
        message: `Retry step "${step.kind}" switched turnId from ${expectedTurnId} to ${step.turnId}.`,
      })
    }
    if (expectedTurnGeneration !== null && Number.isInteger(step?.turnGeneration) && step.turnGeneration !== expectedTurnGeneration) {
      problems.push({
        code: 'retry_split_turn_identity',
        message: `Retry step "${step.kind}" bumped turnGeneration from ${expectedTurnGeneration} to ${step.turnGeneration}.`,
      })
    }

    if (step?.kind === 'intermediate_agent_end' || step?.kind === 'auto_retry_start') {
      intermediateReminderCount += completionDelta + errorDelta
      if (completionDelta > 0 || errorDelta > 0) {
        problems.push({
          code: 'premature_intermediate_reminder',
          message: `Intermediate step "${step.kind}" (attempt ${step.attempt ?? '?'}) emitted premature reminder (completion=${completionDelta}, error=${errorDelta}); expected 0.`,
        })
      }
      if (step?.kind === 'intermediate_agent_end' && step.monitorState && step.monitorState !== 'working') {
        problems.push({
          code: 'premature_intermediate_settlement',
          message: `Intermediate agent_end transitioned monitor state to "${step.monitorState}" instead of staying "working".`,
        })
      }
    }

    if (step?.kind === 'agent_settled') {
      finalReminderCount += completionDelta
    }
  }

  if (expectedOutcome === 'completed') {
    if (finalReminderCount !== 1 || totalCompletionReminders !== 1) {
      const code = totalCompletionReminders > 1 ? 'duplicate_final_reminder' : 'missing_final_reminder'
      problems.push({
        code,
        message: `Expected exactly 1 final completion reminder after auto-retry settle, observed final=${finalReminderCount}, total=${totalCompletionReminders}.`,
      })
    }
    if (totalErrorAlerts !== 0) {
      problems.push({
        code: 'unexpected_error_alert',
        message: `Expected 0 error alerts on retry-recovered completed turn, observed ${totalErrorAlerts}.`,
      })
    }
  } else if (expectedOutcome === 'error') {
    if (totalCompletionReminders !== 0) {
      problems.push({
        code: 'unexpected_completion_reminder',
        message: `Expected 0 completion reminders on exhausted retry error, observed ${totalCompletionReminders}.`,
      })
    }
    if (totalErrorAlerts !== 1) {
      problems.push({
        code: totalErrorAlerts > 1 ? 'duplicate_error_alert' : 'missing_error_alert',
        message: `Expected exactly 1 error alert on exhausted retry failure, observed ${totalErrorAlerts}.`,
      })
    }
  } else if (expectedOutcome === 'cancelled') {
    if (totalCompletionReminders !== 0 || totalErrorAlerts !== 0) {
      problems.push({
        code: 'unexpected_reminder_on_cancel',
        message: `Expected 0 reminders on retry cancellation, observed completion=${totalCompletionReminders}, error=${totalErrorAlerts}.`,
      })
    }
  }

  const ok = problems.length === 0
  return {
    ok,
    category: ok ? PI_OUTCOME_CATEGORIES.PASSED : PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE,
    code: ok ? null : problems[0].code,
    intermediateReminderCount,
    finalReminderCount,
    totalCompletionReminders,
    totalErrorAlerts,
    problems,
    message: ok
      ? `Verified auto-retry distinction (${intermediateSteps.length} intermediate attempt(s) with 0 reminders; final settle outcome=${expectedOutcome}).`
      : problems.map(p => p.message).join('; '),
  }
}

function rollupCategories(statuses) {
  if (statuses.includes(PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE)) {
    return PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE
  }
  if (statuses.includes(PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE)) {
    return PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE
  }
  if (statuses.includes(PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED)) {
    return PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED
  }
  return PI_OUTCOME_CATEGORIES.PASSED
}

export function verifyPiLifecycleChecks(observation = {}) {
  const requiredPhases = Array.isArray(observation?.requiredPhases) && observation.requiredPhases.length > 0
    ? observation.requiredPhases
    : ['create', 'work', 'finish']

  const phases = {}
  const problems = []

  for (const phase of requiredPhases) {
    const data = observation?.[phase]
    if (phase === 'safe_error' && data?.safelyTriggerable === false) {
      const reason = nonEmptyString(data.reason) ?? 'Safe error cannot be triggered deterministically in this environment.'
      phases[phase] = {
        status: PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED,
        code: 'safe_error_not_triggerable',
        message: reason,
      }
      problems.push({ phase, code: 'safe_error_not_triggerable', category: PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED, message: reason })
      continue
    }

    if (!data || data.observed !== true) {
      if (data?.environmentBlocked === true) {
        const reason = nonEmptyString(data.reason) ?? `Lifecycle phase "${phase}" is blocked by environment.`
        phases[phase] = { status: PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED, code: `${phase}_environment_blocked`, message: reason }
        problems.push({ phase, code: `${phase}_environment_blocked`, category: PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED, message: reason })
      } else {
        const message = `Missing lifecycle evidence for required phase "${phase}".`
        phases[phase] = { status: PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE, code: `missing_${phase}_evidence`, message }
        problems.push({ phase, code: `missing_${phase}_evidence`, category: PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE, message })
      }
      continue
    }

    const phaseProblems = []
    if (phase === 'work') {
      if (data.monitorState && data.monitorState !== 'working') {
        phaseProblems.push({ code: 'work_monitor_state_mismatch', message: `Expected work monitorState="working", got "${data.monitorState}".` })
      }
      if (data.uiStatus && data.uiStatus !== 'working') {
        phaseProblems.push({ code: 'work_ui_state_mismatch', message: `Expected work uiStatus="working", got "${data.uiStatus}".` })
      }
    } else if (phase === 'finish') {
      if (data.monitorState && data.monitorState !== 'completed' && data.monitorState !== 'finished') {
        phaseProblems.push({ code: 'finish_monitor_state_mismatch', message: `Expected finish monitorState="completed"|"finished", got "${data.monitorState}".` })
      }
      if (data.uiStatus && data.uiStatus !== 'pending_review') {
        phaseProblems.push({ code: 'finish_ui_state_mismatch', message: `Expected finish uiStatus="pending_review", got "${data.uiStatus}".` })
      }
      if (Number.isInteger(data.completionReminders) && data.completionReminders !== 1) {
        phaseProblems.push({ code: 'finish_reminder_count_mismatch', message: `Expected 1 completion reminder on finish, got ${data.completionReminders}.` })
      }
    } else if (phase === 'cancel') {
      if (data.monitorState && data.monitorState !== 'cancelled' && data.monitorState !== 'idle') {
        phaseProblems.push({ code: 'cancel_monitor_state_mismatch', message: `Expected cancel monitorState="cancelled"|"idle", got "${data.monitorState}".` })
      }
      if (Number.isInteger(data.completionReminders) && data.completionReminders > 0) {
        phaseProblems.push({ code: 'cancel_emitted_completion_reminder', message: `Cancelled turn MUST emit 0 completion reminders, got ${data.completionReminders}.` })
      }
    } else if (phase === 'restart_recovery') {
      if (data.exitedCleanly !== true) {
        phaseProblems.push({ code: 'restart_exit_unverified', message: 'Pi session did not exit cleanly during restart/recovery check.' })
      }
      if (data.restarted !== true) {
        phaseProblems.push({ code: 'restart_unverified', message: 'Pi session restart was not observed.' })
      }
      if (data.guessedFinishedOnReload === true) {
        phaseProblems.push({ code: 'reload_guessed_finished', message: 'Reload without prior confirmed snapshot MUST NOT guess finished state.' })
      }
      if (data.recoveredSessionTracked !== true) {
        phaseProblems.push({ code: 'recovery_tracking_failed', message: 'Post-restart session was not tracked with valid extension evidence.' })
      }
    } else if (phase === 'safe_error') {
      if (data.monitorState !== 'error') {
        phaseProblems.push({ code: 'safe_error_misclassified', message: `Expected safe_error monitorState="error", got "${data.monitorState ?? 'missing'}".` })
      }
      if (data.uiStatus && data.uiStatus !== 'error') {
        phaseProblems.push({ code: 'safe_error_ui_mismatch', message: `Expected safe_error uiStatus="error", got "${data.uiStatus}".` })
      }
      if (Number.isInteger(data.completionReminders) && data.completionReminders > 0) {
        phaseProblems.push({ code: 'safe_error_emitted_completion_reminder', message: `Error turn MUST emit 0 completion reminders, got ${data.completionReminders}.` })
      }
      if (Number.isInteger(data.errorAlerts) && data.errorAlerts < 1) {
        phaseProblems.push({ code: 'safe_error_missing_alert', message: 'Expected error alert on safe error turn.' })
      }
    }

    if (phaseProblems.length > 0) {
      phases[phase] = {
        status: PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE,
        code: phaseProblems[0].code,
        message: phaseProblems.map(p => p.message).join('; '),
      }
      for (const p of phaseProblems) {
        problems.push({ phase, category: PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE, ...p })
      }
    } else {
      phases[phase] = { status: PI_OUTCOME_CATEGORIES.PASSED, code: null, message: `Lifecycle phase "${phase}" verified.` }
    }
  }

  const category = rollupCategories(Object.values(phases).map(p => p.status))
  const ok = category === PI_OUTCOME_CATEGORIES.PASSED
  return {
    ok,
    category,
    code: ok ? null : (problems[0]?.code ?? null),
    phases,
    problems,
    message: ok
      ? `Verified Pi lifecycle phases [${requiredPhases.join(', ')}].`
      : problems.map(p => p.message).join('; '),
  }
}

const QUESTION_PROMPT_KINDS = new Set(['select', 'input', 'editor'])

export function verifyPiInteractiveChecks(observation = {}) {
  const requiredChecks = Array.isArray(observation?.requiredChecks) && observation.requiredChecks.length > 0
    ? observation.requiredChecks
    : ['question', 'approval', 'subagent']

  const checks = {}
  const problems = []

  for (const checkId of requiredChecks) {
    const data = observation?.[checkId]
    if (data?.environmentBlocked === true) {
      const reason = nonEmptyString(data.reason) ?? `Interactive check "${checkId}" is blocked by current environment.`
      checks[checkId] = { status: PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED, code: `${checkId}_environment_blocked`, message: reason }
      problems.push({ checkId, code: `${checkId}_environment_blocked`, category: PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED, message: reason })
      continue
    }

    if (!data || data.observed !== true) {
      const message = `Missing interactive observation evidence for "${checkId}".`
      checks[checkId] = { status: PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE, code: `missing_${checkId}_evidence`, message }
      problems.push({ checkId, code: `missing_${checkId}_evidence`, category: PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE, message })
      continue
    }

    const checkProblems = []
    if (checkId === 'question') {
      if (data.promptKind && !QUESTION_PROMPT_KINDS.has(data.promptKind)) {
        checkProblems.push({ code: 'invalid_question_prompt_kind', message: `Expected question promptKind in [select, input, editor], got "${data.promptKind}".` })
      }
      if (data.monitorWaitingState !== 'waiting_input') {
        checkProblems.push({ code: 'question_missing_waiting_input', message: `Expected waiting_input during question prompt, got "${data.monitorWaitingState ?? 'missing'}".` })
      }
      if (data.waitingReason && data.waitingReason !== 'user_question') {
        checkProblems.push({ code: 'question_reason_mismatch', message: `Expected waitingReason="user_question", got "${data.waitingReason}".` })
      }
      if (data.resolved !== true) {
        checkProblems.push({ code: 'question_not_resolved', message: 'Question prompt did not observe ui_prompt_end / hitl.resolved.' })
      }
      if (data.resumedWorking !== true) {
        checkProblems.push({ code: 'question_did_not_resume', message: 'Session did not resume working after question resolution.' })
      }
    } else if (checkId === 'approval') {
      if (data.promptKind && data.promptKind !== 'confirm') {
        checkProblems.push({ code: 'invalid_approval_prompt_kind', message: `Expected approval promptKind="confirm", got "${data.promptKind}".` })
      }
      if (data.monitorWaitingState !== 'waiting_input') {
        checkProblems.push({ code: 'approval_missing_waiting_input', message: `Expected waiting_input during approval prompt, got "${data.monitorWaitingState ?? 'missing'}".` })
      }
      if (data.waitingReason && data.waitingReason !== 'permission_approval') {
        checkProblems.push({ code: 'approval_reason_mismatch', message: `Expected waitingReason="permission_approval", got "${data.waitingReason}".` })
      }
      if (data.executedBeforeApproval === true) {
        checkProblems.push({ code: 'side_effect_before_approval', message: 'Action executed BEFORE user approval was granted.' })
      }
      if (data.resolved !== true) {
        checkProblems.push({ code: 'approval_not_resolved', message: 'Approval prompt did not observe ui_prompt_end / hitl.resolved.' })
      }
      if (data.resumedWorking !== true) {
        checkProblems.push({ code: 'approval_did_not_resume', message: 'Session did not resume working after approval resolution.' })
      }
    } else if (checkId === 'subagent') {
      if (data.waitStarted !== true || data.waitEnded !== true) {
        checkProblems.push({ code: 'subagent_wait_incomplete', message: 'Subagent wait lifecycle (subagent_wait_start -> subagent_wait_end) was incomplete.' })
      }
      if (data.standaloneCardCreated === true) {
        checkProblems.push({ code: 'subagent_standalone_card_forbidden', message: 'Subagent MUST aggregate into its owning top-level session and never create a standalone card (ADR-0007).' })
      }
      if (data.aggregatedIntoParent !== true) {
        checkProblems.push({ code: 'subagent_not_aggregated', message: 'Subagent activity was not aggregated into the owning top-level session.' })
      }
    }

    if (checkProblems.length > 0) {
      checks[checkId] = {
        status: PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE,
        code: checkProblems[0].code,
        message: checkProblems.map(p => p.message).join('; '),
      }
      for (const p of checkProblems) {
        problems.push({ checkId, category: PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE, ...p })
      }
    } else {
      checks[checkId] = { status: PI_OUTCOME_CATEGORIES.PASSED, code: null, message: `Interactive check "${checkId}" verified.` }
    }
  }

  const category = rollupCategories(Object.values(checks).map(c => c.status))
  const ok = category === PI_OUTCOME_CATEGORIES.PASSED
  return {
    ok,
    category,
    code: ok ? null : (problems[0]?.code ?? null),
    checks,
    problems,
    message: ok
      ? `Verified Pi interactive checks [${requiredChecks.join(', ')}].`
      : problems.map(p => p.message).join('; '),
  }
}

const SENSITIVE_SESSION_KEYS = new Set([
  'prompt',
  'userprompt',
  'rawprompt',
  'transcript',
  'sessiontranscript',
  'sessioncontent',
  'rawsession',
  'messages',
  'conversation',
  'transcriptentries',
  'usermessage',
  'assistantmessage',
  'rawconversation',
  'raw_prompt',
  'session_transcript',
  'user_prompt',
  'last_assistant_excerpt',
  'lastassistantexcerpt',
])

const SENSITIVE_SECRET_KEYS = new Set([
  'apikey',
  'api_key',
  'accesstoken',
  'access_token',
  'refreshtoken',
  'refresh_token',
  'authtoken',
  'auth_token',
  'authorization',
  'cookie',
  'cookies',
  'secret',
  'clientsecret',
  'client_secret',
  'password',
  'passwd',
  'jwt',
  'bearertoken',
  'privatekey',
  'private_key',
  'credentials',
])

const PATH_PRESERVE_KEYS = new Set(['projectPath', 'artifacts'])

function sanitizeEvidenceValue(value, { homeDir, preservePaths = false } = {}) {
  if (typeof value === 'string') {
    return sanitizeText(value, { homeDir })
  }
  if (Array.isArray(value)) {
    return value.map(item => sanitizeEvidenceValue(item, { homeDir, preservePaths }))
  }
  if (value && typeof value === 'object') {
    const out = {}
    for (const [key, val] of Object.entries(value)) {
      const normalizedKey = key.toLowerCase()
      if (SENSITIVE_SESSION_KEYS.has(normalizedKey)) {
        out[key] = '<REDACTED_SESSION_PAYLOAD>'
      } else if (SENSITIVE_SECRET_KEYS.has(normalizedKey)) {
        out[key] = '<REDACTED>'
      } else if (preservePaths && PATH_PRESERVE_KEYS.has(key)) {
        out[key] = Array.isArray(val) ? [...val] : val
      } else {
        out[key] = sanitizeEvidenceValue(val, { homeDir, preservePaths: false })
      }
    }
    return out
  }
  return value
}

function defaultLifecyclePhasesForTask(taskKind) {
  switch (taskKind) {
    case PI_TASK_KINDS.LIFECYCLE_COMPLETE:
      return ['create', 'work', 'finish']
    case PI_TASK_KINDS.LIFECYCLE_CANCEL:
      return ['create', 'work', 'cancel']
    case PI_TASK_KINDS.LIFECYCLE_RESTART_RECOVERY:
      return ['create', 'work', 'restart_recovery', 'finish']
    case PI_TASK_KINDS.LIFECYCLE_SAFE_ERROR:
      return ['create', 'work', 'safe_error']
    default:
      return null
  }
}

function deriveToolSignalState(frame, task) {
  switch (frame?.type) {
    case 'turn.ended':
      return 'completed'
    case 'turn.interrupted':
      return 'cancelled'
    case 'error.occurred':
      return 'error'
    case 'turn.started':
    case 'turn.activity':
      return 'working'
    default:
      return task?.expectedMonitorState ?? 'completed'
  }
}

function buildToolSignalFromProvenance(frames, provenance, task, projectDir) {
  const extensionFrames = (Array.isArray(frames) ? frames : []).filter(isGenuinePiExtensionFrame)
  const turnFrames = extensionFrames.filter(f => extractFrameTurnId(f) === provenance.turnId)
  const lastFrame = turnFrames.at(-1) ?? extensionFrames.at(-1) ?? null
  const frameWithCwd = extensionFrames.find(f => extractFrameCwd(f) !== null) ?? null
  const timestamp = extractFrameTimestampMs(lastFrame) ?? Date.now()

  return {
    harness: PI_HARNESS,
    entryKind: PI_ENTRY_KIND,
    sessionId: provenance.sessionId,
    turnId: provenance.turnId,
    eventType: lastFrame?.type ?? 'turn.ended',
    state: deriveToolSignalState(lastFrame, task),
    projectPath: extractFrameCwd(frameWithCwd) ?? projectDir,
    timestamp,
    adapterIds: provenance.adapterIds,
    extensionFrameCount: provenance.extensionFrameCount,
  }
}

const MISSING_CORRELATION_CODES = new Set([
  'missing_tool_signal',
  'missing_monitor_session',
  'missing_ui_state',
  'missing_task_result',
  'missing_session_id',
  'missing_turn_id',
])

function verifyPiFourWayCorrelation(evidence, expectation) {
  const result = correlateTurnEvidence(evidence, expectation)
  if (result.matched) {
    return {
      ok: true,
      category: PI_OUTCOME_CATEGORIES.PASSED,
      code: null,
      mismatches: [],
      message: 'Verified 4-way session/turn correlation across signal, monitor, UI, and task result.',
    }
  }
  const functionalMismatch = result.mismatches.find(m => !MISSING_CORRELATION_CODES.has(m.code))
  if (functionalMismatch) {
    return {
      ok: false,
      category: PI_OUTCOME_CATEGORIES.FUNCTIONAL_FAILURE,
      code: functionalMismatch.code,
      mismatches: result.mismatches,
      message: result.mismatches.map(m => `${m.code}: ${m.message}`).join('; '),
    }
  }
  const missingMismatch = result.mismatches[0]
  return {
    ok: false,
    category: PI_OUTCOME_CATEGORIES.MISSING_EVIDENCE,
    code: missingMismatch?.code ?? 'missing_correlation_evidence',
    mismatches: result.mismatches,
    message: result.mismatches.map(m => `${m.code}: ${m.message}`).join('; '),
  }
}

function selectPrimaryOutcome(orderedChecks) {
  const checks = orderedChecks.filter(Boolean)
  const outcomeCategory = rollupCategories(checks.map(c => c.category))
  if (outcomeCategory === PI_OUTCOME_CATEGORIES.PASSED) {
    return {
      outcomeCategory,
      code: null,
      message: 'Verified Pi extension provenance and acceptance checks.',
    }
  }
  const primary = checks.find(c => c.category === outcomeCategory) ?? checks[0]
  return {
    outcomeCategory,
    code: primary?.code ?? null,
    message: primary?.message ?? `Pi acceptance check ended with ${outcomeCategory}.`,
  }
}

export function createPiAcceptanceDriver(options = {}) {
  const defaultHomeDir = options.homeDir ?? homedir()
  const baseEnv = options.baseEnv ?? process.env
  const extensionAdapterPath = options.extensionAdapterPath ?? null
  const executeTask = options.executeTask ?? null

  async function piAcceptanceDriver({
    task = {},
    instance = null,
    projectDir = null,
    profileDir = null,
    registerChildPid = null,
    registerTempPath = null,
    signal = null,
  } = {}) {
    if (signal?.aborted) {
      throw signal.reason ?? new Error('aborted')
    }

    const prepared = await preparePiIsolatedEnvironment({
      instance,
      task,
      profileDir,
      projectDir,
      homeDir: defaultHomeDir,
      baseEnv,
      extensionAdapterPath,
      registerTempPath,
    })

    if (!prepared.ok) {
      const safeMessage = sanitizeText(prepared.message, { homeDir: defaultHomeDir })
      return {
        invocations: 0,
        costUsd: 0,
        evidence: {
          toolSignal: null,
          monitorSession: null,
          uiState: null,
          taskResult: null,
          piAcceptance: {
            entryKind: PI_ENTRY_KIND,
            toolVersion: null,
            outcomeCategory: prepared.category,
            code: prepared.code,
            message: safeMessage,
            provenance: null,
            lifecycle: null,
            autoRetry: null,
            interactive: null,
          },
        },
      }
    }

    if (typeof executeTask !== 'function') {
      const reason = 'No Pi task executor configured for real-acceptance driver.'
      return {
        invocations: 0,
        costUsd: 0,
        environmentBlocked: true,
        reason,
        evidence: {
          piAcceptance: {
            entryKind: PI_ENTRY_KIND,
            toolVersion: null,
            outcomeCategory: PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED,
            code: 'missing_pi_executor',
            message: reason,
            provenance: null,
            lifecycle: null,
            autoRetry: null,
            interactive: null,
          },
        },
      }
    }

    const taskStartedAtMs = Date.now()
    const rawResult = (await executeTask({
      task,
      instance,
      projectDir,
      profileDir,
      adapterPath: prepared.adapterPath,
      extensionDir: prepared.extensionDir,
      extensionShimPath: prepared.extensionShimPath,
      socketPath: prepared.socketPath,
      isolatedEnv: prepared.env,
      registerChildPid: typeof registerChildPid === 'function' ? registerChildPid : () => {},
      registerTempPath: typeof registerTempPath === 'function' ? registerTempPath : () => {},
      signal,
    })) ?? {}

    const invocations = Number.isInteger(rawResult.invocations) && rawResult.invocations >= 0
      ? rawResult.invocations
      : (rawResult.environmentBlocked ? 0 : 1)
    const costUsd = Number.isFinite(rawResult.costUsd) && rawResult.costUsd >= 0
      ? rawResult.costUsd
      : 0
    const toolVersion = nonEmptyString(rawResult.toolVersion)

    if (rawResult.environmentBlocked === true) {
      const reason = sanitizeText(
        nonEmptyString(rawResult.reason) ?? 'Pi acceptance task is blocked by the current environment.',
        { homeDir: defaultHomeDir },
      )
      return {
        invocations,
        costUsd,
        environmentBlocked: true,
        reason,
        evidence: {
          piAcceptance: {
            entryKind: PI_ENTRY_KIND,
            toolVersion,
            outcomeCategory: PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED,
            code: nonEmptyString(rawResult.code) ?? 'environment_blocked',
            message: reason,
            provenance: null,
            lifecycle: null,
            autoRetry: null,
            interactive: null,
          },
        },
      }
    }

    if (
      task?.taskKind === PI_TASK_KINDS.LIFECYCLE_SAFE_ERROR &&
      rawResult.lifecycle?.safe_error?.safelyTriggerable === false &&
      (!Array.isArray(rawResult.frames) || rawResult.frames.length === 0)
    ) {
      const lifecycle = verifyPiLifecycleChecks({
        ...rawResult.lifecycle,
        requiredPhases: rawResult.lifecycle.requiredPhases ?? ['safe_error'],
      })
      const safeLifecycle = sanitizeEvidenceValue(lifecycle, { homeDir: defaultHomeDir })
      return {
        invocations,
        costUsd,
        environmentBlocked: true,
        reason: safeLifecycle.message,
        evidence: {
          piAcceptance: {
            entryKind: PI_ENTRY_KIND,
            toolVersion,
            outcomeCategory: PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED,
            code: safeLifecycle.code ?? 'safe_error_not_triggerable',
            message: safeLifecycle.message,
            provenance: null,
            lifecycle: safeLifecycle,
            autoRetry: null,
            interactive: null,
          },
        },
      }
    }

    const provenance = verifyPiExtensionProvenance(rawResult, {
      projectDir,
      taskStartedAtMs,
      expectedSessionId: nonEmptyString(rawResult.sessionId),
      expectedTurnId: nonEmptyString(rawResult.turnId),
    })

    const autoRetry = task?.taskKind === PI_TASK_KINDS.AUTO_RETRY_SETTLE
      ? verifyPiAutoRetryDistinction(rawResult.autoRetry ?? {})
      : (rawResult.autoRetry ? verifyPiAutoRetryDistinction(rawResult.autoRetry) : null)

    const defaultPhases = defaultLifecyclePhasesForTask(task?.taskKind)
    const lifecycle = rawResult.lifecycle
      ? verifyPiLifecycleChecks(rawResult.lifecycle)
      : (defaultPhases ? verifyPiLifecycleChecks({ requiredPhases: defaultPhases }) : null)

    const interactive = task?.taskKind === PI_TASK_KINDS.INTERACTIVE_CHECKS
      ? verifyPiInteractiveChecks(rawResult.interactive ?? {})
      : (rawResult.interactive ? verifyPiInteractiveChecks(rawResult.interactive) : null)

    const toolSignal = provenance.ok
      ? buildToolSignalFromProvenance(rawResult.frames, provenance, task, projectDir)
      : null
    const monitorSession = rawResult.monitorSession && typeof rawResult.monitorSession === 'object'
      ? sanitizeEvidenceValue(rawResult.monitorSession, { homeDir: defaultHomeDir, preservePaths: true })
      : null
    const uiState = rawResult.uiState && typeof rawResult.uiState === 'object'
      ? sanitizeEvidenceValue(rawResult.uiState, { homeDir: defaultHomeDir, preservePaths: false })
      : null
    const taskResult = rawResult.taskResult && typeof rawResult.taskResult === 'object'
      ? sanitizeEvidenceValue(rawResult.taskResult, { homeDir: defaultHomeDir, preservePaths: true })
      : null

    const correlationCheck = provenance.ok
      ? verifyPiFourWayCorrelation(
          { toolSignal, monitorSession, uiState, taskResult },
          {
            harness: PI_HARNESS,
            entryKind: PI_ENTRY_KIND,
            expectedMonitorState: task?.expectedMonitorState,
            expectedUiStatus: task?.expectedUiStatus,
            expectedOutcome: task?.expectedOutcome,
            projectDir,
            taskStartedAtMs,
          },
        )
      : null

    const primary = selectPrimaryOutcome([provenance, autoRetry, lifecycle, interactive, correlationCheck])

    const piAcceptance = sanitizeEvidenceValue(
      {
        entryKind: PI_ENTRY_KIND,
        toolVersion,
        outcomeCategory: primary.outcomeCategory,
        code: primary.code,
        message: primary.message,
        provenance,
        lifecycle,
        autoRetry,
        interactive,
      },
      { homeDir: defaultHomeDir },
    )

    if (primary.outcomeCategory === PI_OUTCOME_CATEGORIES.ENVIRONMENT_BLOCKED) {
      return {
        invocations,
        costUsd,
        environmentBlocked: true,
        reason: piAcceptance.message,
        evidence: {
          piAcceptance,
        },
      }
    }

    if (primary.outcomeCategory !== PI_OUTCOME_CATEGORIES.PASSED && taskResult) {
      taskResult.verified = false
    }

    return {
      invocations,
      costUsd,
      evidence: {
        toolSignal,
        monitorSession,
        uiState,
        taskResult,
        piAcceptance,
      },
    }
  }

  piAcceptanceDriver.metadata = Object.freeze({
    harness: PI_HARNESS,
    entryKind: PI_ENTRY_KIND,
    entryPoints: PI_ENTRY_POINTS,
    taskKinds: PI_TASK_KINDS,
  })

  return piAcceptanceDriver
}




