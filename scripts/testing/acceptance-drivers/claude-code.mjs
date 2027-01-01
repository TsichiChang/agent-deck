import { spawnSync } from 'node:child_process'
import { lstat, mkdir, writeFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { join, resolve } from 'node:path'
import { buildIsolatedAppEnv } from '../release-package-verifier.mjs'
import { sanitizeText } from '../sanitize.mjs'

export const CLAUDE_HARNESS_ID = 'claude'

export const CLAUDE_ENTRY_KINDS = Object.freeze({
  HOOK: 'hook',
  INDEPENDENT_SCAN: 'independent_scan',
})

export const CLAUDE_TASK_KINDS = Object.freeze({
  HOOK_LIFECYCLE: 'hook_lifecycle',
  SCAN_LIFECYCLE: 'scan_lifecycle',
  HOOK_CANCEL: 'hook_cancel',
  HOOK_EXIT_RESTART_RECOVERY: 'hook_exit_restart_recovery',
  HOOK_SAFE_ERROR: 'hook_safe_error',
  INTERACTIVE_QUESTION: 'interactive_question',
  INTERACTIVE_CONCURRENT_APPROVALS: 'interactive_concurrent_approvals',
  INTERACTIVE_SUBAGENT_DELEGATION: 'interactive_subagent_delegation',
})

export const CLAUDE_ACCEPTANCE_ENTRIES = Object.freeze([
  Object.freeze({
    entryId: CLAUDE_ENTRY_KINDS.HOOK,
    displayName: 'Claude Code Hook',
    sourceKind: 'hook',
    independent: true,
    blindSpots: Object.freeze(['transient_retry', 'background_tasks', 'process_liveness']),
  }),
  Object.freeze({
    entryId: CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN,
    displayName: 'Claude Code Independent Scan',
    sourceKind: 'poller',
    independent: true,
    blindSpots: Object.freeze([
      'approval_state',
      'subagent_topology',
      'transient_retry',
      'turn_boundary',
      'background_tasks',
    ]),
  }),
])

const AUTH_ENV_VARS = Object.freeze(['ANTHROPIC_API_KEY', 'CLAUDE_CODE_OAUTH_TOKEN'])
const AUTH_FILES = Object.freeze(['.claude.json', '.claude/.credentials.json'])

export const CLAUDE_HOOK_EVENTS = Object.freeze([
  'SessionStart',
  'UserPromptSubmit',
  'Stop',
  'StopFailure',
  'Interrupt',
  'SessionEnd',
  'PreToolUse',
  'PermissionRequest',
  'PermissionDenied',
  'PostToolUse',
  'PostToolUseFailure',
  'PostToolBatch',
  'Elicitation',
  'ElicitationResult',
  'PreCompact',
  'PostCompact',
  'SubagentStart',
  'SubagentStop',
  'TeammateIdle',
])

const SYNC_HOOK_EVENTS = new Set(['SessionStart', 'UserPromptSubmit', 'Stop', 'SessionEnd'])

function safeTaskSlug(taskId) {
  return String(taskId || 'task')
    .replace(/[^A-Za-z0-9_.-]+/g, '-')
    .replace(/^-+|-+$/g, '')
    .slice(0, 64) || 'task'
}

export function buildClaudeIsolatedEnv({
  projectDir,
  claudeConfigDir,
  socketPath,
  baseEnv = process.env,
} = {}) {
  const clean = buildIsolatedAppEnv(baseEnv)
  delete clean.AGENTDECK_PROFILE
  delete clean.AGENTDECK_PROJECT
  delete clean.AGENTDECK_TEST_SCENARIO
  if (claudeConfigDir) {
    clean.CLAUDE_CONFIG_DIR = resolve(claudeConfigDir)
  }
  if (socketPath) {
    clean.AGENT_MONITOR_SOCKET = resolve(socketPath)
  }
  if (projectDir) {
    clean.PWD = resolve(projectDir)
  }
  return clean
}

export async function prepareClaudeTaskConfigDir({
  profileDir,
  taskId,
  entryKind = CLAUDE_ENTRY_KINDS.HOOK,
  socketPath = null,
  monitorHookCommand = null,
  registerTempPath = null,
} = {}) {
  if (!profileDir) {
    throw new Error('prepareClaudeTaskConfigDir requires an isolated profileDir.')
  }
  const slug = safeTaskSlug(taskId)
  const claudeConfigDir = join(resolve(profileDir), 'claude-config', `${entryKind}-${slug}`)
  await mkdir(claudeConfigDir, { recursive: true, mode: 0o700 })
  if (typeof registerTempPath === 'function') {
    registerTempPath(claudeConfigDir)
  }

  let hooks = {}
  if (entryKind === CLAUDE_ENTRY_KINDS.HOOK) {
    const baseCommand = nonEmptyString(monitorHookCommand) ?? 'agent-monitor hook claude'
    const envPrefix = socketPath ? `AGENT_MONITOR_SOCKET=${JSON.stringify(resolve(socketPath))} ` : ''
    hooks = Object.fromEntries(
      CLAUDE_HOOK_EVENTS.map(eventName => {
        const syncFlag = SYNC_HOOK_EVENTS.has(eventName) ? ' --sync' : ''
        const hookObj = {
          type: 'command',
          command: `${envPrefix}${baseCommand}${syncFlag}`,
        }
        if (!SYNC_HOOK_EVENTS.has(eventName)) {
          hookObj.async = true
        }
        return [eventName, [{ hooks: [hookObj] }]]
      }),
    )
  }

  const settingsPath = join(claudeConfigDir, 'settings.json')
  await writeFile(settingsPath, JSON.stringify({ hooks }, null, 2) + '\n', 'utf8')

  return {
    claudeConfigDir,
    settingsPath,
    entryKind,
    hooksEnabled: entryKind === CLAUDE_ENTRY_KINDS.HOOK,
  }
}

function isValidEntryEvidence(record, acceptedSourceKinds, expectedEntryKind, expectedSessionId, expectedTurnId) {
  if (!record || typeof record !== 'object') return { valid: false, reason: 'missing_record' }
  if (Number.isInteger(record.frameCount) && record.frameCount <= 0) {
    return { valid: false, reason: 'zero_frames' }
  }
  const toolSignal = record.toolSignal && typeof record.toolSignal === 'object' ? record.toolSignal : null
  const monitorSession = record.monitorSession && typeof record.monitorSession === 'object' ? record.monitorSession : null
  if (!toolSignal || !monitorSession) {
    return { valid: false, reason: 'incomplete_signal_or_monitor' }
  }
  if (nonEmptyString(toolSignal.entryKind) !== expectedEntryKind) {
    return { valid: false, reason: 'tool_entry_kind_mismatch' }
  }
  const monitorKind = nonEmptyString(monitorSession.sourceKind) ?? nonEmptyString(monitorSession.entryKind)
  if (!monitorKind || !acceptedSourceKinds.has(monitorKind)) {
    return { valid: false, reason: 'monitor_source_kind_mismatch' }
  }
  if (expectedSessionId) {
    if (nonEmptyString(toolSignal.sessionId) !== expectedSessionId || nonEmptyString(monitorSession.sessionId) !== expectedSessionId) {
      return { valid: false, reason: 'session_id_mismatch' }
    }
  }
  if (expectedTurnId) {
    const toolTurn = nonEmptyString(toolSignal.turnId) ?? nonEmptyString(toolSignal.runId)
    const monitorTurn = nonEmptyString(monitorSession.turnId) ?? nonEmptyString(monitorSession.runId)
    if (toolTurn !== expectedTurnId || monitorTurn !== expectedTurnId) {
      return { valid: false, reason: 'turn_id_mismatch' }
    }
  }
  return { valid: true, reason: null }
}

const HOOK_SOURCE_KINDS = new Set(['hook'])
const SCAN_SOURCE_KINDS = new Set(['independent_scan', 'poller'])

export function verifyClaudeEntryEvidence({
  entryKind,
  hookEvidence = null,
  scanEvidence = null,
  expectedSessionId = null,
  expectedTurnId = null,
} = {}) {
  const hookCheck = isValidEntryEvidence(
    hookEvidence,
    HOOK_SOURCE_KINDS,
    CLAUDE_ENTRY_KINDS.HOOK,
    expectedSessionId,
    expectedTurnId,
  )
  const scanCheck = isValidEntryEvidence(
    scanEvidence,
    SCAN_SOURCE_KINDS,
    CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN,
    expectedSessionId,
    expectedTurnId,
  )

  const hookObserved = hookCheck.valid
  const scanObserved = scanCheck.valid

  if (entryKind === CLAUDE_ENTRY_KINDS.HOOK) {
    if (!hookObserved) {
      return {
        ok: false,
        status: 'functional_failure',
        entryKind,
        code: 'missing_hook_evidence',
        reason: scanObserved
          ? `Hook evidence missing (${hookCheck.reason}); independent_scan discovered the session but cannot mask missing Hook reporting.`
          : `Hook evidence missing or invalid (${hookCheck.reason}).`,
        hookObserved,
        scanObserved,
        scanMaskedHook: scanObserved,
        hookMaskedScan: false,
      }
    }
    return {
      ok: true,
      status: 'passed',
      entryKind,
      code: null,
      reason: null,
      hookObserved,
      scanObserved,
      scanMaskedHook: false,
      hookMaskedScan: false,
    }
  }

  if (entryKind === CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN) {
    if (!scanObserved) {
      return {
        ok: false,
        status: 'functional_failure',
        entryKind,
        code: 'missing_scan_evidence',
        reason: hookObserved
          ? `Independent scan evidence missing (${scanCheck.reason}); Hook observed the session but cannot mask missing independent_scan.`
          : `Independent scan evidence missing or invalid (${scanCheck.reason}).`,
        hookObserved,
        scanObserved,
        scanMaskedHook: false,
        hookMaskedScan: hookObserved,
      }
    }
    return {
      ok: true,
      status: 'passed',
      entryKind,
      code: null,
      reason: null,
      hookObserved,
      scanObserved,
      scanMaskedHook: false,
      hookMaskedScan: false,
    }
  }

  return {
    ok: false,
    status: 'functional_failure',
    entryKind,
    code: 'unsupported_entry_kind',
    reason: `Unsupported Claude Code entryKind: ${entryKind}`,
    hookObserved,
    scanObserved,
    scanMaskedHook: false,
    hookMaskedScan: false,
  }
}

export function verifyConcurrentApprovalsSequence({
  stages = [],
  expectedSessionId = null,
  expectedTurnId = null,
} = {}) {
  const problems = []
  if (!Array.isArray(stages) || stages.length < 3) {
    return {
      ok: false,
      remainingProgression: Array.isArray(stages) ? stages.map(s => s?.pendingCount ?? null) : [],
      problems: [{ code: 'incomplete_approval_stages', message: 'Expected at least 3 stages covering 2 -> 1 -> 0 concurrent approvals.' }],
    }
  }

  const byName = new Map(stages.map(s => [s?.stage, s]))
  const requestedTwo = byName.get('requested_two') ?? stages[0]
  const resolvedOne = byName.get('resolved_one') ?? stages[1]
  const resolvedAll = byName.get('resolved_all') ?? stages[stages.length - 1]
  const ordered = [requestedTwo, resolvedOne, resolvedAll]
  const remainingProgression = ordered.map(s => s?.pendingCount ?? null)

  if (remainingProgression[0] !== 2 || remainingProgression[1] !== 1 || remainingProgression[2] !== 0) {
    problems.push({
      code: 'invalid_pending_progression',
      message: `Expected concurrent approval remaining counts [2, 1, 0], observed [${remainingProgression.join(', ')}].`,
    })
  }

  if (requestedTwo?.state !== 'waiting_input') {
    problems.push({
      code: 'expected_waiting_input',
      message: `Stage requested_two state (${requestedTwo?.state}) must be waiting_input.`,
    })
  }
  if (resolvedOne?.state !== 'waiting_input') {
    problems.push({
      code: 'expected_waiting_input_while_pending',
      message: `Stage resolved_one state (${resolvedOne?.state}) must remain waiting_input while 1 approval is still pending.`,
    })
  }
  if (resolvedAll?.state === 'waiting_input') {
    problems.push({
      code: 'stuck_waiting_input',
      message: 'Stage resolved_all must clear waiting_input once all approvals are resolved.',
    })
  }

  const baseNotificationCount = Number.isInteger(requestedTwo?.notificationCount) ? requestedTwo.notificationCount : 1
  if (baseNotificationCount > 1) {
    problems.push({
      code: 'duplicate_notification',
      message: `Expected single waiting notification when two approvals arrive concurrently, observed ${baseNotificationCount}.`,
    })
  }

  for (const stage of ordered) {
    if (!stage || typeof stage !== 'object') continue
    if (expectedSessionId && stage.sessionId && stage.sessionId !== expectedSessionId) {
      problems.push({
        code: 'session_id_mismatch',
        message: `Stage ${stage.stage} sessionId (${stage.sessionId}) != expected (${expectedSessionId}).`,
      })
    }
    if (expectedTurnId && stage.turnId && stage.turnId !== expectedTurnId) {
      problems.push({
        code: 'turn_id_mismatch',
        message: `Stage ${stage.stage} turnId (${stage.turnId}) != expected (${expectedTurnId}).`,
      })
    }
    if (Number.isInteger(stage.sessionCount) && stage.sessionCount > 1) {
      problems.push({
        code: 'extra_session_created',
        message: `Stage ${stage.stage} created extra session(s): sessionCount=${stage.sessionCount}.`,
      })
    }
    if (Array.isArray(stage.extraSessionIds) && stage.extraSessionIds.length > 0) {
      problems.push({
        code: 'extra_session_created',
        message: `Stage ${stage.stage} reported extra session IDs: ${stage.extraSessionIds.join(', ')}.`,
      })
    }
    if (Number.isInteger(stage.queueEntryCount) && stage.queueEntryCount > 1) {
      problems.push({
        code: 'duplicate_queue_entry',
        message: `Stage ${stage.stage} created duplicate Attention Queue entries: queueEntryCount=${stage.queueEntryCount}.`,
      })
    }
    if (stage.stage === 'resolved_one' && Number.isInteger(stage.notificationCount) && stage.notificationCount > baseNotificationCount) {
      problems.push({
        code: 'duplicate_notification',
        message: `Resolving first of two approvals emitted duplicate waiting notification (${baseNotificationCount} -> ${stage.notificationCount}).`,
      })
    }
    if (Number.isInteger(stage.duplicateNotificationCount) && stage.duplicateNotificationCount > 0) {
      problems.push({
        code: 'duplicate_notification',
        message: `Stage ${stage.stage} reported duplicateNotificationCount=${stage.duplicateNotificationCount}.`,
      })
    }
  }

  return {
    ok: problems.length === 0,
    remainingProgression,
    problems,
  }
}

export function verifySubagentDelegation({
  delegation = null,
  expectedSessionId = null,
  expectedTurnId = null,
} = {}) {
  const problems = []
  if (!delegation || typeof delegation !== 'object') {
    return {
      ok: false,
      problems: [{ code: 'missing_subagent_evidence', message: 'Missing subagent delegation evidence.' }],
    }
  }

  if (expectedSessionId && delegation.parentSessionId !== expectedSessionId) {
    problems.push({
      code: 'parent_session_mismatch',
      message: `Subagent parentSessionId (${delegation.parentSessionId}) != expected (${expectedSessionId}).`,
    })
  }
  if (expectedTurnId && delegation.turnId !== expectedTurnId) {
    problems.push({
      code: 'turn_id_mismatch',
      message: `Subagent turnId (${delegation.turnId}) != expected (${expectedTurnId}).`,
    })
  }
  if (!nonEmptyString(delegation.subagentId)) {
    problems.push({
      code: 'missing_subagent_id',
      message: 'Subagent delegation evidence is missing subagentId.',
    })
  }
  if (delegation.spawned !== true) {
    problems.push({
      code: 'subagent_not_spawned',
      message: 'Subagent spawn was not observed.',
    })
  }
  if (delegation.completed !== true) {
    problems.push({
      code: 'subagent_not_completed',
      message: 'Subagent completion was not observed before turn end.',
    })
  }
  if (Array.isArray(delegation.topLevelSessionIds)) {
    const distinctTop = [...new Set(delegation.topLevelSessionIds.filter(Boolean))]
    if (distinctTop.length !== 1 || (expectedSessionId && distinctTop[0] !== expectedSessionId)) {
      problems.push({
        code: 'subagent_leaked_top_level_session',
        message: `Expected single owning top-level session [${expectedSessionId}], observed [${distinctTop.join(', ')}].`,
      })
    }
  } else {
    problems.push({
      code: 'missing_top_level_sessions',
      message: 'Missing topLevelSessionIds observation for ADR-0007 aggregation check.',
    })
  }

  return {
    ok: problems.length === 0,
    problems,
  }
}

function nonEmptyString(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  return trimmed.length > 0 ? trimmed : null
}

function defaultExec(command, args, options = {}) {
  const res = spawnSync(command, args, {
    cwd: options.cwd,
    env: options.env,
    input: options.input,
    encoding: 'utf8',
    timeout: options.timeoutMs ?? 5000,
    maxBuffer: 8 * 1024 * 1024,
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

export async function probeClaudeCodeAvailability({
  exec = defaultExec,
  env = process.env,
  homeDir = homedir(),
  command = 'claude',
  claudeConfigDir = null,
} = {}) {
  const versionRes = exec(command, ['--version'], { env, timeoutMs: 5000 })
  if (versionRes.error || versionRes.status !== 0) {
    const code = versionRes.error?.code ?? `exit ${versionRes.status}`
    return {
      harness: CLAUDE_HARNESS_ID,
      available: false,
      authenticated: false,
      version: null,
      authSource: null,
      reason: sanitizeText(`Tool "${command}" is unavailable in PATH (${code}).`, { homeDir }),
    }
  }

  const rawVersion = (versionRes.stdout || versionRes.stderr || '').trim().split(/\r?\n/)[0]?.trim() || 'detected'
  const version = sanitizeText(rawVersion, { homeDir })

  let authSource = null
  for (const key of AUTH_ENV_VARS) {
    if (nonEmptyString(env[key]) !== null) {
      authSource = `env:${key}`
      break
    }
  }

  if (!authSource && claudeConfigDir) {
    for (const rel of ['.credentials.json', 'credentials.json']) {
      if (await pathExists(join(claudeConfigDir, rel))) {
        authSource = `config:${rel}`
        break
      }
    }
  }

  if (!authSource) {
    for (const relPath of AUTH_FILES) {
      if (await pathExists(join(homeDir, relPath))) {
        authSource = `file:${relPath}`
        break
      }
    }
  }

  const authenticated = authSource !== null
  return {
    harness: CLAUDE_HARNESS_ID,
    available: true,
    authenticated,
    version,
    authSource,
    reason: authenticated
      ? null
      : 'No read-only Claude Code auth/config detected under current user account.',
  }
}

export function createClaudeDefaultTasks(options = {}) {
  const invokesRealModel = options.invokesRealModel !== undefined ? Boolean(options.invokesRealModel) : true
  return [
    {
      id: 'claude-hook-lifecycle',
      harness: CLAUDE_HARNESS_ID,
      entryKind: CLAUDE_ENTRY_KINDS.HOOK,
      taskKind: CLAUDE_TASK_KINDS.HOOK_LIFECYCLE,
      invokesRealModel,
      estimatedCostUsd: 0.02,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'claude-scan-lifecycle',
      harness: CLAUDE_HARNESS_ID,
      entryKind: CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN,
      taskKind: CLAUDE_TASK_KINDS.SCAN_LIFECYCLE,
      invokesRealModel,
      estimatedCostUsd: 0.02,
      plannedInvocations: 1,
      expectedMonitorState: 'idle',
      expectedUiStatus: 'idle',
      expectedOutcome: 'completed',
    },
    {
      id: 'claude-hook-cancel',
      harness: CLAUDE_HARNESS_ID,
      entryKind: CLAUDE_ENTRY_KINDS.HOOK,
      taskKind: CLAUDE_TASK_KINDS.HOOK_CANCEL,
      invokesRealModel,
      estimatedCostUsd: 0.01,
      plannedInvocations: 1,
      expectedMonitorState: 'cancelled',
      expectedUiStatus: 'cancelled',
      expectedOutcome: 'cancelled',
    },
    {
      id: 'claude-hook-exit-restart-recovery',
      harness: CLAUDE_HARNESS_ID,
      entryKind: CLAUDE_ENTRY_KINDS.HOOK,
      taskKind: CLAUDE_TASK_KINDS.HOOK_EXIT_RESTART_RECOVERY,
      invokesRealModel,
      estimatedCostUsd: 0.03,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'claude-hook-safe-error',
      harness: CLAUDE_HARNESS_ID,
      entryKind: CLAUDE_ENTRY_KINDS.HOOK,
      taskKind: CLAUDE_TASK_KINDS.HOOK_SAFE_ERROR,
      invokesRealModel,
      estimatedCostUsd: 0.01,
      plannedInvocations: 1,
      expectedMonitorState: 'error',
      expectedUiStatus: 'error',
      expectedOutcome: 'error',
    },
    {
      id: 'claude-interactive-question',
      harness: CLAUDE_HARNESS_ID,
      entryKind: CLAUDE_ENTRY_KINDS.HOOK,
      taskKind: CLAUDE_TASK_KINDS.INTERACTIVE_QUESTION,
      invokesRealModel,
      estimatedCostUsd: 0.02,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'claude-interactive-concurrent-approvals',
      harness: CLAUDE_HARNESS_ID,
      entryKind: CLAUDE_ENTRY_KINDS.HOOK,
      taskKind: CLAUDE_TASK_KINDS.INTERACTIVE_CONCURRENT_APPROVALS,
      invokesRealModel,
      estimatedCostUsd: 0.03,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'claude-interactive-subagent-delegation',
      harness: CLAUDE_HARNESS_ID,
      entryKind: CLAUDE_ENTRY_KINDS.HOOK,
      taskKind: CLAUDE_TASK_KINDS.INTERACTIVE_SUBAGENT_DELEGATION,
      invokesRealModel,
      estimatedCostUsd: 0.03,
      plannedInvocations: 1,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
  ]
}

function hasStructurallyValidEntry(record, acceptedSourceKinds, expectedEntryKind) {
  if (!record || typeof record !== 'object') return false
  if (Number.isInteger(record.frameCount) && record.frameCount <= 0) return false
  const toolSignal = record.toolSignal && typeof record.toolSignal === 'object' ? record.toolSignal : null
  const monitorSession = record.monitorSession && typeof record.monitorSession === 'object' ? record.monitorSession : null
  if (!toolSignal || !monitorSession) return false
  if (nonEmptyString(toolSignal.entryKind) !== expectedEntryKind) return false
  const monitorKind = nonEmptyString(monitorSession.sourceKind) ?? nonEmptyString(monitorSession.entryKind)
  if (!monitorKind || !acceptedSourceKinds.has(monitorKind)) return false
  return true
}

function verifyClaudeLifecycle({ task, turnResult }) {
  const problems = []
  const phases = Array.isArray(turnResult?.phases) ? turnResult.phases : []
  const phaseSet = new Set(phases)

  switch (task.taskKind) {
    case CLAUDE_TASK_KINDS.HOOK_LIFECYCLE:
    case CLAUDE_TASK_KINDS.SCAN_LIFECYCLE:
      if (phases.length > 0) {
        if (!phaseSet.has('created')) {
          problems.push({ code: 'missing_created_phase', message: 'Lifecycle did not record created phase.' })
        }
        if (!phaseSet.has('working')) {
          problems.push({ code: 'missing_working_phase', message: 'Lifecycle did not record working phase.' })
        }
        if (!phaseSet.has('finished') && !phaseSet.has('completed')) {
          problems.push({ code: 'missing_finished_phase', message: 'Lifecycle did not record finished phase.' })
        }
      }
      break
    case CLAUDE_TASK_KINDS.HOOK_CANCEL:
      if (turnResult?.outcome !== 'cancelled') {
        problems.push({ code: 'expected_cancelled_outcome', message: `Expected cancelled outcome, observed ${turnResult?.outcome}.` })
      }
      if (phases.length > 0 && !phaseSet.has('cancelled')) {
        problems.push({ code: 'missing_cancelled_phase', message: 'Cancel lifecycle did not record cancelled phase.' })
      }
      break
    case CLAUDE_TASK_KINDS.HOOK_EXIT_RESTART_RECOVERY:
      if (turnResult?.restarted !== true) {
        problems.push({ code: 'missing_restart', message: 'Exit/restart/recovery task did not confirm restart.' })
      }
      if (turnResult?.recovered !== true) {
        problems.push({ code: 'missing_recovery', message: 'Exit/restart/recovery task did not confirm recovery.' })
      }
      if (phases.length > 0) {
        for (const req of ['exited', 'restarted', 'recovered']) {
          if (!phaseSet.has(req)) {
            problems.push({ code: `missing_${req}_phase`, message: `Exit/restart/recovery task missing "${req}" phase.` })
          }
        }
      }
      break
    case CLAUDE_TASK_KINDS.HOOK_SAFE_ERROR:
      if (turnResult?.outcome !== 'error') {
        problems.push({ code: 'expected_error_outcome', message: `Expected error outcome, observed ${turnResult?.outcome}.` })
      }
      if (phases.length > 0 && !phaseSet.has('error')) {
        problems.push({ code: 'missing_error_phase', message: 'Safe error task did not record error phase.' })
      }
      break
    default:
      break
  }

  return {
    ok: problems.length === 0,
    phases,
    problems,
  }
}

function verifyQuestionFlow({ questionFlow }) {
  const problems = []
  if (!questionFlow || typeof questionFlow !== 'object') {
    return {
      ok: false,
      problems: [{ code: 'missing_question_flow', message: 'Missing interactive question flow evidence.' }],
    }
  }
  if (questionFlow.prompted !== true) {
    problems.push({ code: 'question_not_prompted', message: 'Interactive question was not prompted.' })
  }
  if (questionFlow.answered !== true) {
    problems.push({ code: 'question_not_answered', message: 'Interactive question was not answered.' })
  }
  if (Number.isInteger(questionFlow.sessionCount) && questionFlow.sessionCount > 1) {
    problems.push({ code: 'extra_session_created', message: `Interactive question created extra session(s): ${questionFlow.sessionCount}.` })
  }
  if (Number.isInteger(questionFlow.duplicateNotificationCount) && questionFlow.duplicateNotificationCount > 0) {
    problems.push({ code: 'duplicate_notification', message: `Interactive question emitted duplicateNotificationCount=${questionFlow.duplicateNotificationCount}.` })
  }
  return {
    ok: problems.length === 0,
    problems,
  }
}

export function createClaudeCodeAcceptanceDriver(options = {}) {
  const driver = async function claudeCodeAcceptanceDriver({
    task,
    instance,
    projectDir,
    profileDir,
    signal,
    registerChildPid,
    registerTempPath,
  } = {}) {
    if (signal?.aborted) {
      throw signal.reason ?? new Error('aborted')
    }

    const entryKind = nonEmptyString(task?.entryKind) ?? CLAUDE_ENTRY_KINDS.HOOK
    const socketPath = nonEmptyString(instance?.socketPath)
    const monitorHookCommand =
      nonEmptyString(options.monitorHookCommand) ??
      (nonEmptyString(instance?.bundlePath)
        ? `${JSON.stringify(join(instance.bundlePath, 'Contents/Resources/agent-monitor/bin/agent-monitor'))} hook claude`
        : 'agent-monitor hook claude')

    const config = await prepareClaudeTaskConfigDir({
      profileDir,
      taskId: task?.id ?? 'claude-task',
      entryKind,
      socketPath,
      monitorHookCommand,
      registerTempPath,
    })

    const isolatedEnv = buildClaudeIsolatedEnv({
      projectDir,
      claudeConfigDir: config.claudeConfigDir,
      socketPath,
      baseEnv: options.env ?? process.env,
    })

    if (typeof options.runClaudeTurn !== 'function') {
      return {
        environmentBlocked: true,
        invocations: 0,
        costUsd: 0,
        reason: 'Claude Code task execution bridge (runClaudeTurn) is not configured for this environment.',
        evidence: {
          harness: CLAUDE_HARNESS_ID,
          entryKind,
          taskKind: task?.taskKind ?? null,
        },
      }
    }

    const turnResult = await options.runClaudeTurn({
      task,
      instance,
      projectDir,
      profileDir,
      claudeConfigDir: config.claudeConfigDir,
      settingsPath: config.settingsPath,
      socketPath,
      env: isolatedEnv,
      signal,
      registerChildPid,
      registerTempPath,
    })

    if (signal?.aborted) {
      throw signal.reason ?? new Error('aborted')
    }

    const invocations = Number.isInteger(turnResult?.invocations) && turnResult.invocations >= 0
      ? turnResult.invocations
      : 1
    const costUsd = Number.isFinite(turnResult?.costUsd) && turnResult.costUsd >= 0
      ? turnResult.costUsd
      : 0
    const sanitizedToolVersion = nonEmptyString(turnResult?.toolVersion)
      ? sanitizeText(turnResult.toolVersion, { homeDir: options.homeDir })
      : null

    if (turnResult?.environmentBlocked) {
      return {
        environmentBlocked: true,
        invocations,
        costUsd,
        reason: sanitizeText(
          turnResult.reason ?? `Task "${task?.id ?? 'claude'}" is environment-blocked.`,
          { homeDir: options.homeDir },
        ),
        evidence: {
          harness: CLAUDE_HARNESS_ID,
          entryKind,
          taskKind: task?.taskKind ?? null,
          toolVersion: sanitizedToolVersion,
        },
      }
    }

    const sessionId = nonEmptyString(turnResult?.sessionId)
    const turnId = nonEmptyString(turnResult?.turnId) ?? nonEmptyString(turnResult?.runId)

    const monitorObs = typeof options.observeMonitor === 'function'
      ? await options.observeMonitor({
          task,
          instance,
          projectDir,
          profileDir,
          claudeConfigDir: config.claudeConfigDir,
          socketPath,
          sessionId,
          turnId,
          turnResult,
          signal,
        })
      : null

    const uiState = typeof options.observeUI === 'function'
      ? await options.observeUI({
          task,
          instance,
          projectDir,
          profileDir,
          sessionId,
          turnId,
          turnResult,
          monitorObservation: monitorObs,
          signal,
        })
      : null

    const hookObs = monitorObs?.hook ?? null
    const scanObs = monitorObs?.independent_scan ?? monitorObs?.scan ?? null

    const entryVerification = verifyClaudeEntryEvidence({
      entryKind,
      hookEvidence: hookObs,
      scanEvidence: scanObs,
      expectedSessionId: sessionId,
      expectedTurnId: turnId,
    })

    const primaryObs = entryKind === CLAUDE_ENTRY_KINDS.HOOK
      ? hookObs
      : (entryKind === CLAUDE_ENTRY_KINDS.INDEPENDENT_SCAN ? scanObs : null)
    const primarySourceKinds = entryKind === CLAUDE_ENTRY_KINDS.HOOK
      ? HOOK_SOURCE_KINDS
      : SCAN_SOURCE_KINDS

    let toolSignal = null
    let monitorSession = null
    if (hasStructurallyValidEntry(primaryObs, primarySourceKinds, entryKind)) {
      toolSignal = { ...primaryObs.toolSignal }
      monitorSession = {
        ...primaryObs.monitorSession,
        sourceKind: entryKind,
        entryKind,
        rawSourceKind: nonEmptyString(primaryObs.monitorSession.sourceKind) ?? entryKind,
      }
    }

    const artifacts = Array.isArray(turnResult?.artifacts) ? [...turnResult.artifacts] : []
    let artifactsVerified = true
    for (const artifactPath of artifacts) {
      if (!(await pathExists(artifactPath))) {
        artifactsVerified = false
        break
      }
    }

    const lifecycleVerification = verifyClaudeLifecycle({ task, turnResult })

    const questionVerification = task?.taskKind === CLAUDE_TASK_KINDS.INTERACTIVE_QUESTION
      ? verifyQuestionFlow({ questionFlow: turnResult?.questionFlow })
      : null

    const approvalVerification = task?.taskKind === CLAUDE_TASK_KINDS.INTERACTIVE_CONCURRENT_APPROVALS
      ? verifyConcurrentApprovalsSequence({
          stages: turnResult?.approvalStages,
          expectedSessionId: sessionId,
          expectedTurnId: turnId,
        })
      : null

    const subagentVerification = task?.taskKind === CLAUDE_TASK_KINDS.INTERACTIVE_SUBAGENT_DELEGATION
      ? verifySubagentDelegation({
          delegation: turnResult?.subagentDelegation,
          expectedSessionId: sessionId,
          expectedTurnId: turnId,
        })
      : null

    const taskResultVerified =
      entryVerification.ok &&
      artifactsVerified &&
      lifecycleVerification.ok &&
      (questionVerification ? questionVerification.ok : true) &&
      (approvalVerification ? approvalVerification.ok : true) &&
      (subagentVerification ? subagentVerification.ok : true)

    const evidence = {
      harness: CLAUDE_HARNESS_ID,
      entryKind,
      taskKind: task?.taskKind ?? null,
      toolVersion: sanitizedToolVersion,
      toolSignal,
      monitorSession,
      uiState,
      taskResult: {
        sessionId,
        turnId,
        verified: taskResultVerified,
        outcome: nonEmptyString(turnResult?.outcome) ?? task?.expectedOutcome ?? null,
        projectPath: projectDir,
        artifacts,
        phases: lifecycleVerification.phases,
      },
      entryEvidence: {
        hook: hookObs,
        independent_scan: scanObs,
      },
      entryVerification,
      lifecycleVerification,
      ...(questionVerification ? { questionVerification } : {}),
      ...(approvalVerification ? { approvalVerification } : {}),
      ...(subagentVerification ? { subagentVerification } : {}),
    }

    return {
      invocations,
      costUsd,
      evidence,
    }
  }

  driver.harness = CLAUDE_HARNESS_ID
  driver.entries = CLAUDE_ACCEPTANCE_ENTRIES
  driver.probe = (probeOpts = {}) =>
    probeClaudeCodeAvailability({
      ...probeOpts,
      exec: options.exec ?? probeOpts.exec,
      env: options.env ?? probeOpts.env,
      homeDir: options.homeDir ?? probeOpts.homeDir,
      command: options.command ?? probeOpts.command,
    })
  driver.createDefaultTasks = createClaudeDefaultTasks

  return driver
}
