import { spawnSync } from 'node:child_process'
import { lstat, mkdir } from 'node:fs/promises'
import { homedir } from 'node:os'
import { join, relative, resolve } from 'node:path'
import {
  OUTCOME_STATES,
  evaluateRealModelAuthorization,
  sanitizeAcceptanceReport,
} from '../real-acceptance-runner.mjs'
import { buildIsolatedAppEnv } from '../release-package-verifier.mjs'

export const ANTIGRAVITY_HARNESS = 'antigravity'

const DEFAULT_AGY_AUTH_PATHS = Object.freeze([
  '.gemini/antigravity',
  '.gemini/antigravity-cli',
  '.gemini/antigravity-ide',
])

const DEFAULT_AGY_AUTH_ENV_VARS = Object.freeze([
  'ANTIGRAVITY_API_KEY',
  'GEMINI_API_KEY',
  'GOOGLE_API_KEY',
])

function nonEmptyString(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  return trimmed.length > 0 ? trimmed : null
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

export async function probeAntigravityAvailability({
  executable = 'agy',
  exec = defaultExec,
  env = process.env,
  homeDir = homedir(),
  authPaths = DEFAULT_AGY_AUTH_PATHS,
  authEnvVars = DEFAULT_AGY_AUTH_ENV_VARS,
  checkAuth = null,
} = {}) {
  const verRes = exec(executable, ['--version'], { env, timeoutMs: 5000 })
  if (verRes.error || verRes.status !== 0) {
    return {
      harness: ANTIGRAVITY_HARNESS,
      available: false,
      authenticated: false,
      version: null,
      t3ProfileDirAvailable: false,
      reason: `Antigravity CLI "${executable}" is unavailable (${verRes.error?.code ?? `exit ${verRes.status}`}).`,
    }
  }

  const version = (verRes.stdout || verRes.stderr || '').trim().split(/\r?\n/)[0]?.trim() || 'detected'

  let authenticated = authEnvVars.some(key => nonEmptyString(env[key]) !== null)
  if (!authenticated) {
    for (const relPath of authPaths) {
      if (await pathExists(join(homeDir, relPath))) {
        authenticated = true
        break
      }
    }
  }
  if (!authenticated && typeof checkAuth === 'function') {
    authenticated = Boolean(await checkAuth({ executable, exec, env, homeDir }))
  }

  const t3Base = nonEmptyString(env.T3CODE_HOME) ?? join(homeDir, '.t3')
  const t3ProfileDirAvailable = await pathExists(join(t3Base, 'userdata', 'providers', 'antigravity'))

  return {
    harness: ANTIGRAVITY_HARNESS,
    available: true,
    authenticated,
    version,
    t3ProfileDirAvailable,
    reason: authenticated
      ? null
      : 'No read-only Antigravity auth/config detected under current user account.',
  }
}

export function buildAntigravityIsolatedEnv({
  profileDir,
  projectDir,
  instance = null,
  baseEnv = process.env,
  homeDir = homedir(),
} = {}) {
  if (!nonEmptyString(profileDir)) {
    throw new Error('Isolated profileDir is required for Antigravity acceptance environment scoping.')
  }
  const resolvedProfileDir = resolve(profileDir)
  const resolvedHomeDir = resolve(homeDir)

  const forbiddenPersonalRoots = [
    resolve(resolvedHomeDir, '.gemini'),
    resolve(resolvedHomeDir, '.t3'),
    resolve(resolvedHomeDir, '.agent-monitor'),
    resolve(resolvedHomeDir, 'Library', 'Application Support', 'AgentDeck'),
  ]

  for (const forbidden of forbiddenPersonalRoots) {
    if (isPathInsideDir(resolvedProfileDir, forbidden)) {
      throw new Error(`Isolated profileDir (${resolvedProfileDir}) must not reside inside daily personal directory (${forbidden}).`)
    }
  }

  const socketPath = nonEmptyString(instance?.socketPath)
  const dailySocket = resolve(resolvedHomeDir, '.agent-monitor', 'ingest.sock')
  if (socketPath) {
    const resolvedSocket = resolve(socketPath)
    if (resolvedSocket === dailySocket || isPathInsideDir(resolvedSocket, resolve(resolvedHomeDir, '.agent-monitor'))) {
      throw new Error(`Refusing to attach AGENT_MONITOR_SOCKET to daily personal socket (${dailySocket}); an isolated run socket is required.`)
    }
  }

  const agyDataDir = join(resolvedProfileDir, 'agy-data')
  const t3HomeDir = join(resolvedProfileDir, 't3-home')
  const t3ProvidersDir = join(t3HomeDir, 'userdata', 'providers', 'antigravity')
  const isolatedBase = buildIsolatedAppEnv(baseEnv)

  const env = {
    ...isolatedBase,
    AGENT_MONITOR_AGY_DATA_DIR: agyDataDir,
    T3CODE_HOME: t3HomeDir,
    AGENTDECK_PROFILE_DIR: resolvedProfileDir,
    AGENT_MONITOR_PROFILE_DIR: resolvedProfileDir,
    NO_COLOR: '1',
  }

  if (socketPath) {
    env.AGENT_MONITOR_SOCKET = resolve(socketPath)
  } else {
    delete env.AGENT_MONITOR_SOCKET
  }

  if (nonEmptyString(projectDir)) {
    env.AGENTDECK_ACCEPTANCE_PROJECT_DIR = resolve(projectDir)
  }

  return {
    env,
    agyDataDir,
    t3HomeDir,
    t3ProvidersDir,
    socketPath: env.AGENT_MONITOR_SOCKET ?? null,
    createdDirectories: [agyDataDir, t3HomeDir, t3ProvidersDir],
  }
}

export const ANTIGRAVITY_ENTRY_POINTS = Object.freeze([
  Object.freeze({
    entryId: 'hook',
    displayName: 'Antigravity Hook',
    entryMethod: 'hook',
    protocolSourceKind: 'hook',
    adapterIdPrefix: 'agy-hook',
    hostKind: 'standalone',
    interactiveCapabilities: Object.freeze(['question']),
  }),
  Object.freeze({
    entryId: 'status_bar',
    displayName: 'Antigravity Status Bar',
    entryMethod: 'status_bar',
    protocolSourceKind: 'poller',
    adapterIdPrefix: 'agy-statusline',
    hostKind: 'standalone',
    interactiveCapabilities: Object.freeze(['approval']),
  }),
  Object.freeze({
    entryId: 'standalone_client_scan',
    displayName: 'Antigravity Standalone Client Scan',
    entryMethod: 'disk_scan',
    protocolSourceKind: 'poller',
    adapterIdPrefix: 'agy-watch-standalone',
    hostKind: 'standalone',
    interactiveCapabilities: Object.freeze(['subagent']),
  }),
  Object.freeze({
    entryId: 't3_profile_dir_scan',
    displayName: 'Antigravity T3 Dedicated Profile Dir Scan',
    entryMethod: 't3_sqlite',
    protocolSourceKind: 'poller',
    adapterIdPrefix: 'agy-watch-t3',
    hostKind: 't3',
    interactiveCapabilities: Object.freeze(['subagent']),
  }),
])

export const ANTIGRAVITY_LIFECYCLE_STEPS = Object.freeze([
  'create',
  'work',
  'complete',
  'cancel',
  'restart_recover',
  'error',
])

const ENTRY_BY_ID = Object.freeze(
  Object.fromEntries(ANTIGRAVITY_ENTRY_POINTS.map(entry => [entry.entryId, entry])),
)

export function verifyAntigravityEntryProvenance({
  entryKind,
  interactiveFlow = null,
  evidence = null,
} = {}) {
  const spec = ENTRY_BY_ID[entryKind]
  const issues = []
  if (!spec) {
    return {
      ok: false,
      entryKind: entryKind ?? null,
      issues: [{ code: 'unknown_entry_kind', message: `Unsupported Antigravity entryKind "${entryKind}".` }],
    }
  }

  const toolSignal = evidence?.toolSignal && typeof evidence.toolSignal === 'object' ? evidence.toolSignal : null
  const monitorSession = evidence?.monitorSession && typeof evidence.monitorSession === 'object' ? evidence.monitorSession : null

  if (!toolSignal) {
    issues.push({
      code: 'missing_entry_evidence',
      message: `Entry "${entryKind}" is missing toolSignal evidence.`,
    })
  } else if (toolSignal.entryKind !== entryKind) {
    issues.push({
      code: 'entry_provenance_mismatch',
      message: `toolSignal.entryKind (${toolSignal.entryKind}) != expected entry "${entryKind}".`,
    })
  }

  if (!monitorSession) {
    issues.push({
      code: 'missing_entry_evidence',
      message: `Entry "${entryKind}" is missing monitorSession evidence.`,
    })
  } else {
    const adapterId = nonEmptyString(monitorSession.adapterId)
    const protocolSourceKind = nonEmptyString(monitorSession.protocolSourceKind)
    if (!adapterId || !adapterId.startsWith(spec.adapterIdPrefix)) {
      issues.push({
        code: 'entry_provenance_mismatch',
        message: `Entry "${entryKind}" requires adapterId starting with "${spec.adapterIdPrefix}" (observed "${adapterId ?? 'missing'}"); another entry cannot mask a missing entry.`,
      })
    }
    if (!protocolSourceKind || protocolSourceKind !== spec.protocolSourceKind) {
      issues.push({
        code: 'entry_provenance_mismatch',
        message: `Entry "${entryKind}" requires protocolSourceKind="${spec.protocolSourceKind}" (observed "${protocolSourceKind ?? 'missing'}").`,
      })
    }

    const obs = monitorSession.interactiveObservations ?? {}
    if (interactiveFlow === 'question') {
      if (obs.questionPromptObserved !== true || obs.questionClearedObserved !== true) {
        issues.push({
          code: 'missing_interactive_question_evidence',
          message: `Entry "${entryKind}" interactive question flow requires both questionPromptObserved and questionClearedObserved.`,
        })
      }
    } else if (interactiveFlow === 'approval') {
      if (obs.approvalPendingObserved !== true || obs.approvalClearedObserved !== true) {
        issues.push({
          code: 'missing_interactive_approval_evidence',
          message: `Entry "${entryKind}" interactive approval flow requires both approvalPendingObserved and approvalClearedObserved.`,
        })
      }
    } else if (interactiveFlow === 'subagent') {
      if (obs.subagentLinkedObserved !== true) {
        issues.push({
          code: 'missing_interactive_subagent_evidence',
          message: `Entry "${entryKind}" interactive subagent flow requires subagentLinkedObserved=true.`,
        })
      }
      if (monitorSession.subagentRenderedIndependently === true || obs.subagentRenderedIndependently === true) {
        issues.push({
          code: 'subagent_leaked_as_independent_session',
          message: `Subagent under "${entryKind}" must aggregate into its owning Session and never render independently.`,
        })
      }
    }
  }

  return {
    ok: issues.length === 0,
    entryKind,
    issues,
  }
}

export function verifyHostAndSessionOwnership({
  entryKind,
  evidence = null,
  scopedPaths = null,
  peerHostSessionIds = null,
} = {}) {
  const spec = ENTRY_BY_ID[entryKind]
  const issues = []
  if (!spec) {
    return {
      ok: false,
      issues: [{ code: 'unknown_entry_kind', message: `Unsupported Antigravity entryKind "${entryKind}".` }],
    }
  }

  const monitorSession = evidence?.monitorSession && typeof evidence.monitorSession === 'object' ? evidence.monitorSession : null
  const uiState = evidence?.uiState && typeof evidence.uiState === 'object' ? evidence.uiState : null
  const expectedHost = spec.hostKind

  if (!monitorSession) {
    issues.push({
      code: 'missing_host_ownership_evidence',
      message: `Cannot verify host ownership for "${entryKind}" without monitorSession.`,
    })
    return { ok: false, issues }
  }

  const observedMonitorHost = nonEmptyString(monitorSession.hostKind)
  if (observedMonitorHost !== expectedHost) {
    issues.push({
      code: 'host_ownership_mismatch',
      message: `Entry "${entryKind}" expected monitorSession.hostKind="${expectedHost}", observed "${observedMonitorHost ?? 'missing'}".`,
    })
  }

  const observedUiHost = nonEmptyString(uiState?.hostKind)
  if (uiState) {
    if (!observedUiHost) {
      issues.push({
        code: 'missing_host_ownership_evidence',
        message: `Entry "${entryKind}" uiState is missing hostKind (expected "${expectedHost}").`,
      })
    } else if (observedUiHost !== expectedHost) {
      issues.push({
        code: 'ui_host_ownership_mismatch',
        message: `Entry "${entryKind}" expected uiState.hostKind="${expectedHost}", observed "${observedUiHost}".`,
      })
    }
  }

  const sessionId = nonEmptyString(monitorSession.sessionId)
  if (sessionId && peerHostSessionIds && typeof peerHostSessionIds.has === 'function' && peerHostSessionIds.has(sessionId)) {
    issues.push({
      code: 'cross_host_session_collision',
      message: `Session "${sessionId}" on "${entryKind}" (${expectedHost}) collided with a session owned by the opposite host.`,
    })
  }

  if (monitorSession.subagentRenderedIndependently === true) {
    issues.push({
      code: 'subagent_leaked_as_independent_session',
      message: `Subagent under "${entryKind}" rendered independently instead of aggregating into owning Session "${sessionId ?? 'unknown'}".`,
    })
  }

  const dataRoot = nonEmptyString(monitorSession.dataRoot)
  if (entryKind === 'standalone_client_scan') {
    if (scopedPaths && !dataRoot) {
      issues.push({
        code: 'missing_host_ownership_evidence',
        message: 'Standalone client scan requires monitorSession.dataRoot to verify isolated data directory ownership.',
      })
    }
    if (scopedPaths?.t3HomeDir && dataRoot && isPathInsideDir(dataRoot, scopedPaths.t3HomeDir)) {
      issues.push({
        code: 'cross_host_data_root_leak',
        message: `Standalone client scan dataRoot (${dataRoot}) leaked into T3CODE_HOME (${scopedPaths.t3HomeDir}).`,
      })
    }
    if (scopedPaths?.agyDataDir && dataRoot && !isPathInsideDir(dataRoot, scopedPaths.agyDataDir)) {
      issues.push({
        code: 'data_root_outside_isolated_scope',
        message: `Standalone client scan dataRoot (${dataRoot}) is outside isolated AGENT_MONITOR_AGY_DATA_DIR (${scopedPaths.agyDataDir}).`,
      })
    }
  } else if (entryKind === 't3_profile_dir_scan') {
    if (scopedPaths && !dataRoot) {
      issues.push({
        code: 'missing_host_ownership_evidence',
        message: 'T3 profile dir scan requires monitorSession.dataRoot to verify isolated T3 providers directory ownership.',
      })
    }
    if (scopedPaths?.agyDataDir && dataRoot && isPathInsideDir(dataRoot, scopedPaths.agyDataDir)) {
      issues.push({
        code: 'cross_host_data_root_leak',
        message: `T3 profile dir scan dataRoot (${dataRoot}) leaked into standalone AGENT_MONITOR_AGY_DATA_DIR (${scopedPaths.agyDataDir}).`,
      })
    }
    if (scopedPaths?.t3ProvidersDir && dataRoot && !isPathInsideDir(dataRoot, scopedPaths.t3ProvidersDir)) {
      issues.push({
        code: 'data_root_outside_isolated_scope',
        message: `T3 profile dir scan dataRoot (${dataRoot}) is outside isolated T3 providers dir (${scopedPaths.t3ProvidersDir}).`,
      })
    }
    if (monitorSession.sameProcessVerified !== true) {
      issues.push({
        code: 't3_same_process_unverified',
        message: 'T3 profile dir scan requires sameProcessVerified=true (same antigravity/agy process holding index and conversation DB).',
      })
    }
  }

  return {
    ok: issues.length === 0,
    expectedHost,
    observedHost: observedMonitorHost,
    issues,
  }
}

export function verifyStopSignalActiveTasksGuard(
  timeline = [],
  { expectedSessionId = null, expectedTurnId = null, expectedOutcome = 'completed' } = {},
) {
  const issues = []
  if (!Array.isArray(timeline) || timeline.length === 0) {
    return {
      ok: false,
      sawStopWhileActiveTasks: false,
      totalCompletionReminders: 0,
      issues: [{ code: 'missing_stop_guard_timeline', message: 'Missing lifecycle timeline to verify stop-signal-while-active-tasks guard.' }],
    }
  }

  let sawStopWhileActiveTasks = false
  let totalCompletionReminders = 0

  for (const entry of timeline) {
    const activeTasksCount = Number.isFinite(entry.activeTasksCount) ? entry.activeTasksCount : 0
    const stillActive = entry.fullyIdle === false || entry.notFullyIdle === true || activeTasksCount > 0
    const reminderFired = entry.completionReminderEmitted === true

    if (entry.stopSignalReceived === true && stillActive) {
      sawStopWhileActiveTasks = true
      if (reminderFired || entry.observedState === 'finished') {
        issues.push({
          code: 'premature_completion_while_active_tasks',
          message: `Step "${entry.step ?? 'unknown'}" emitted premature completion/reminder while active tasks remained (fullyIdle=${entry.fullyIdle}, activeTasksCount=${activeTasksCount}).`,
        })
      }
    }

    if (reminderFired) {
      totalCompletionReminders += 1
      if (stillActive) {
        issues.push({
          code: 'premature_completion_while_active_tasks',
          message: `Step "${entry.step ?? 'unknown'}" emitted completion reminder while active tasks remained.`,
        })
      }
      if (expectedSessionId) {
        const reminderSessionId = nonEmptyString(entry.reminderSessionId)
        if (!reminderSessionId) {
          issues.push({
            code: 'missing_reminder_session_id',
            message: `Step "${entry.step ?? 'unknown'}" emitted a completion reminder without reminderSessionId (expected "${expectedSessionId}").`,
          })
        } else if (reminderSessionId !== expectedSessionId) {
          issues.push({
            code: 'reminder_session_mismatch',
            message: `Completion reminder sessionId (${reminderSessionId}) != expected (${expectedSessionId}).`,
          })
        }
      }
      if (expectedTurnId) {
        const reminderTurnId = nonEmptyString(entry.reminderTurnId)
        if (!reminderTurnId) {
          issues.push({
            code: 'missing_reminder_turn_id',
            message: `Step "${entry.step ?? 'unknown'}" emitted a completion reminder without reminderTurnId (expected "${expectedTurnId}").`,
          })
        } else if (reminderTurnId !== expectedTurnId) {
          issues.push({
            code: 'reminder_turn_mismatch',
            message: `Completion reminder turnId (${reminderTurnId}) != expected (${expectedTurnId}).`,
          })
        }
      }
    }
  }

  if (expectedOutcome === 'cancelled') {
    if (totalCompletionReminders > 0) {
      issues.push({
        code: 'unexpected_reminder_on_cancel',
        message: `Cancelled turn must emit 0 completion reminders, observed ${totalCompletionReminders}.`,
      })
    }
  } else if (expectedOutcome === 'completed') {
    if (!sawStopWhileActiveTasks) {
      issues.push({
        code: 'missing_stop_while_active_observation',
        message: 'Timeline did not observe a stop signal arriving while active tasks remained.',
      })
    }
    if (totalCompletionReminders === 0) {
      issues.push({
        code: 'missing_completion_reminder',
        message: 'Expected exactly 1 completion reminder once all tasks ended, observed 0.',
      })
    } else if (totalCompletionReminders > 1) {
      issues.push({
        code: 'duplicate_completion_reminder',
        message: `Expected exactly 1 completion reminder once all tasks ended, observed ${totalCompletionReminders}.`,
      })
    }
  }

  return {
    ok: issues.length === 0,
    sawStopWhileActiveTasks,
    totalCompletionReminders,
    issues,
  }
}

export function buildAntigravityAcceptanceTasks({
  entries = ANTIGRAVITY_ENTRY_POINTS.map(e => e.entryId),
  includeSafeError = false,
  invokesRealModel = true,
  estimatedCostUsd = invokesRealModel ? 0.02 : 0,
} = {}) {
  const selected = new Set(entries)
  const tasks = []

  if (selected.has('hook')) {
    tasks.push({
      id: 'agy-hook-lifecycle',
      harness: ANTIGRAVITY_HARNESS,
      entryKind: 'hook',
      taskKind: 'lifecycle_complete',
      hostKind: 'standalone',
      lifecycleSteps: ['create', 'work', 'complete'],
      verifiesStopSignalActiveTasksGuard: true,
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    })
    tasks.push({
      id: 'agy-hook-question',
      harness: ANTIGRAVITY_HARNESS,
      entryKind: 'hook',
      taskKind: 'interactive_question',
      hostKind: 'standalone',
      interactiveFlow: 'question',
      lifecycleSteps: ['work', 'complete'],
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    })
    tasks.push({
      id: 'agy-hook-cancel',
      harness: ANTIGRAVITY_HARNESS,
      entryKind: 'hook',
      taskKind: 'lifecycle_cancel',
      hostKind: 'standalone',
      lifecycleSteps: ['create', 'work', 'cancel'],
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'idle',
      expectedUiStatus: 'cancelled',
      expectedOutcome: 'cancelled',
    })
    if (includeSafeError) {
      tasks.push({
        id: 'agy-hook-safe-error',
        harness: ANTIGRAVITY_HARNESS,
        entryKind: 'hook',
        taskKind: 'lifecycle_error',
        hostKind: 'standalone',
        lifecycleSteps: ['work', 'error'],
        invokesRealModel,
        estimatedCostUsd,
        expectedMonitorState: 'error',
        expectedUiStatus: 'error',
        expectedOutcome: 'error',
      })
    }
  }

  if (selected.has('status_bar')) {
    tasks.push({
      id: 'agy-status-bar-approval',
      harness: ANTIGRAVITY_HARNESS,
      entryKind: 'status_bar',
      taskKind: 'interactive_approval',
      hostKind: 'standalone',
      interactiveFlow: 'approval',
      lifecycleSteps: ['work', 'restart_recover'],
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'working',
      expectedUiStatus: 'working',
      expectedOutcome: 'completed',
    })
  }

  if (selected.has('standalone_client_scan')) {
    tasks.push({
      id: 'agy-standalone-scan-subagent',
      harness: ANTIGRAVITY_HARNESS,
      entryKind: 'standalone_client_scan',
      taskKind: 'standalone_host_subagent',
      hostKind: 'standalone',
      interactiveFlow: 'subagent',
      lifecycleSteps: ['create', 'work', 'complete', 'restart_recover'],
      verifiesStopSignalActiveTasksGuard: true,
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    })
  }

  if (selected.has('t3_profile_dir_scan')) {
    tasks.push({
      id: 'agy-t3-profile-scan-subagent',
      harness: ANTIGRAVITY_HARNESS,
      entryKind: 't3_profile_dir_scan',
      taskKind: 't3_host_subagent',
      hostKind: 't3',
      interactiveFlow: 'subagent',
      lifecycleSteps: ['create', 'work', 'complete', 'restart_recover'],
      verifiesStopSignalActiveTasksGuard: true,
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    })
  }

  return tasks
}

const MISSING_EVIDENCE_CODES = new Set([
  'missing_tool_signal',
  'missing_monitor_session',
  'missing_ui_state',
  'missing_task_result',
  'missing_session_id',
  'missing_turn_id',
  'missing_entry_evidence',
  'missing_required_entry',
  'missing_interactive_question_evidence',
  'missing_interactive_approval_evidence',
  'missing_interactive_subagent_evidence',
  'missing_host_ownership_evidence',
  'missing_stop_guard_timeline',
  'missing_stop_while_active_observation',
  'missing_reminder_session_id',
  'missing_reminder_turn_id',
])

function collectItemCheckIssues(item) {
  const issues = []
  const checks = item?.evidence?.antigravityChecks
  if (checks && typeof checks === 'object') {
    for (const check of [checks.provenance, checks.ownership, checks.stopGuard]) {
      if (check && Array.isArray(check.issues)) {
        for (const issue of check.issues) {
          issues.push(issue)
        }
      }
    }
  }
  const forcedFail = checks?.forcedCorrelationFail === true
  const mismatches = Array.isArray(item?.correlation?.mismatches) ? item.correlation.mismatches : []
  for (const m of mismatches) {
    if (forcedFail && m.code === 'task_result_unverified') continue
    issues.push(m)
  }
  if (item?.stopReason?.code && item.status === OUTCOME_STATES.FUNCTIONAL_FAILURE) {
    issues.push({
      code: item.stopReason.code,
      message: item.stopReason.message ?? item.reason ?? 'Functional failure.',
    })
  }
  return issues
}

export function evaluateAntigravityAcceptanceReport(report, options = {}) {
  const agyItems = Array.isArray(report?.items)
    ? report.items.filter(item => item?.harness === ANTIGRAVITY_HARNESS)
    : []

  const missingEvidence = []
  const environmentBlocked = []
  const functionalFailures = []
  const entryCoverage = {}
  const missingEntries = []

  // Include preflight functional failures and environment blocks if present
  for (const check of report?.preflight?.checks ?? []) {
    if (check.status === 'failed' || check.status === OUTCOME_STATES.FUNCTIONAL_FAILURE) {
      functionalFailures.push({
        itemId: `preflight:${check.id}`,
        entryKind: 'all',
        codes: [check.id ?? 'preflight_failed'],
        message: check.message ?? `Preflight check "${check.id}" failed.`,
      })
    } else if (check.status === OUTCOME_STATES.ENVIRONMENT_BLOCKED) {
      if (check.id === 'tool_and_account_availability') {
        if (check.diagnostics?.[ANTIGRAVITY_HARNESS]) {
          environmentBlocked.push({
            itemId: 'preflight:tool_and_account_availability',
            entryKind: 'all',
            code: 'tool_unavailable_or_unauthenticated',
            message: check.diagnostics[ANTIGRAVITY_HARNESS],
          })
        }
      } else {
        environmentBlocked.push({
          itemId: `preflight:${check.id}`,
          entryKind: 'all',
          code: check.id ?? 'preflight_environment_blocked',
          message: check.message ?? `Preflight check "${check.id}" blocked by environment.`,
        })
      }
    }
  }

  for (const spec of ANTIGRAVITY_ENTRY_POINTS) {
    const entryItems = agyItems.filter(i => i.entryKind === spec.entryId)
    const entryMissingReasons = []
    const entryBlockedReasons = []
    const entryFunctionalReasons = []
    let hasAuthenticPassedItem = false

    if (entryItems.length === 0) {
      const msg = `Required Antigravity entry "${spec.entryId}" (${spec.displayName}) is missing from the acceptance report; other entries cannot mask it.`
      entryMissingReasons.push(msg)
      missingEntries.push(spec.entryId)
      missingEvidence.push({
        itemId: null,
        entryKind: spec.entryId,
        code: 'missing_required_entry',
        message: msg,
      })
      entryCoverage[spec.entryId] = {
        entryId: spec.entryId,
        displayName: spec.displayName,
        entryMethod: spec.entryMethod,
        hostKind: spec.hostKind,
        adapterIdPrefix: spec.adapterIdPrefix,
        present: false,
        missing: true,
        status: 'missing_evidence',
        observedItemIds: [],
        missingReasons: entryMissingReasons,
        environmentBlockedReasons: entryBlockedReasons,
        functionalFailureReasons: entryFunctionalReasons,
      }
      continue
    }

    for (const item of entryItems) {
      if (item.status === OUTCOME_STATES.PASSED) {
        const provenanceCheck = item.evidence?.antigravityChecks?.provenance
        if (!provenanceCheck || provenanceCheck.ok === true) {
          hasAuthenticPassedItem = true
        }
        continue
      }

      if (item.status === OUTCOME_STATES.ENVIRONMENT_BLOCKED) {
        const msg = item.reason ?? item.stopReason?.message ?? `Entry "${spec.entryId}" blocked by environment.`
        entryBlockedReasons.push(msg)
        environmentBlocked.push({
          itemId: item.id,
          entryKind: spec.entryId,
          code: item.stopReason?.code ?? 'environment_blocked',
          message: msg,
        })
        continue
      }

      if (item.status === OUTCOME_STATES.NOT_RUN) {
        const msg = item.reason ?? item.stopReason?.message ?? `Entry "${spec.entryId}" was not run.`
        entryMissingReasons.push(msg)
        missingEvidence.push({
          itemId: item.id,
          entryKind: spec.entryId,
          code: 'not_run',
          message: msg,
        })
        continue
      }

      // Functional failure or missing evidence pillar
      const issues = collectItemCheckIssues(item)
      const missingIssues = issues.filter(issue => MISSING_EVIDENCE_CODES.has(issue.code))
      const functionalIssues = issues.filter(issue => !MISSING_EVIDENCE_CODES.has(issue.code))

      if (missingIssues.length > 0) {
        const msg = missingIssues.map(i => `${i.code}: ${i.message}`).join('; ')
        entryMissingReasons.push(msg)
        missingEvidence.push({
          itemId: item.id,
          entryKind: spec.entryId,
          codes: [...new Set(missingIssues.map(i => i.code))],
          message: msg,
        })
      }

      if (functionalIssues.length > 0 || missingIssues.length === 0) {
        const codes = functionalIssues.length > 0
          ? [...new Set(functionalIssues.map(i => i.code))]
          : ['functional_failure']
        const msg = functionalIssues.length > 0
          ? functionalIssues.map(i => `${i.code}: ${i.message}`).join('; ')
          : (item.reason ?? 'Functional failure.')
        entryFunctionalReasons.push(msg)
        functionalFailures.push({
          itemId: item.id,
          entryKind: spec.entryId,
          codes,
          message: msg,
        })
      }
    }

    let entryStatus
    let isMissing = false
    if (entryFunctionalReasons.length > 0) {
      entryStatus = OUTCOME_STATES.FUNCTIONAL_FAILURE
    } else if (entryMissingReasons.length > 0) {
      entryStatus = 'missing_evidence'
      isMissing = !hasAuthenticPassedItem
      if (isMissing) missingEntries.push(spec.entryId)
    } else if (entryBlockedReasons.length > 0) {
      entryStatus = OUTCOME_STATES.ENVIRONMENT_BLOCKED
    } else if (hasAuthenticPassedItem) {
      entryStatus = OUTCOME_STATES.PASSED
    } else {
      entryStatus = 'missing_evidence'
      isMissing = true
      missingEntries.push(spec.entryId)
    }

    entryCoverage[spec.entryId] = {
      entryId: spec.entryId,
      displayName: spec.displayName,
      entryMethod: spec.entryMethod,
      hostKind: spec.hostKind,
      adapterIdPrefix: spec.adapterIdPrefix,
      present: true,
      missing: isMissing,
      status: entryStatus,
      observedItemIds: entryItems.map(i => i.id),
      missingReasons: entryMissingReasons,
      environmentBlockedReasons: entryBlockedReasons,
      functionalFailureReasons: entryFunctionalReasons,
    }
  }

  const allFourEntriesVerified = ANTIGRAVITY_ENTRY_POINTS.every(
    e => entryCoverage[e.entryId]?.status === OUTCOME_STATES.PASSED && entryCoverage[e.entryId]?.missing === false,
  ) && functionalFailures.length === 0 && missingEvidence.length === 0 && environmentBlocked.length === 0

  let overallStatus = OUTCOME_STATES.PASSED
  if (functionalFailures.length > 0) {
    overallStatus = OUTCOME_STATES.FUNCTIONAL_FAILURE
  } else if (environmentBlocked.length > 0) {
    overallStatus = OUTCOME_STATES.ENVIRONMENT_BLOCKED
  } else if (!allFourEntriesVerified || missingEvidence.length > 0 || missingEntries.length > 0) {
    overallStatus = 'missing_evidence'
  }

  const rawSummary = {
    schemaVersion: 1,
    harness: ANTIGRAVITY_HARNESS,
    toolVersion: report?.toolVersions?.[ANTIGRAVITY_HARNESS] ?? null,
    overallStatus,
    allFourEntriesVerified,
    declaredEntries: ANTIGRAVITY_ENTRY_POINTS.map(e => e.entryId),
    missingEntries,
    entryCoverage,
    categories: {
      missingEvidence,
      environmentBlocked,
      functionalFailures,
    },
    candidate: report?.candidate ?? null,
    cleanup: report?.cleanup ?? null,
    items: agyItems,
  }

  return sanitizeAcceptanceReport(rawSummary, options)
}

function buildDefaultLiveExecutor({ exec = defaultExec, executable = 'agy', allowRealModels = false, env = process.env } = {}) {
  return async ({ task, projectDir, scopedEnv }) => {
    const auth = evaluateRealModelAuthorization(
      { explicitReleaseAcceptance: true, allowRealModels },
      env,
    )
    if (!auth.authorized) {
      return {
        environmentBlocked: true,
        invocations: 0,
        costUsd: 0,
        reason: `Refused live Antigravity model invocation (${auth.code}): ${auth.reason}`,
      }
    }

    const probe = await probeAntigravityAvailability({ executable, exec, env: scopedEnv.env })
    if (!probe.available || !probe.authenticated) {
      return {
        environmentBlocked: true,
        invocations: 0,
        costUsd: 0,
        reason: probe.reason ?? 'Antigravity CLI unavailable or unauthenticated.',
      }
    }

    return {
      environmentBlocked: true,
      invocations: 0,
      costUsd: 0,
      reason: `Live Antigravity task "${task.id}" (${task.entryKind}) in ${projectDir} requires interactive desktop/CLI session adapter binding.`,
    }
  }
}

function resolveInteractiveFlow(task) {
  if (nonEmptyString(task?.interactiveFlow)) return task.interactiveFlow
  switch (task?.taskKind) {
    case 'interactive_question':
      return 'question'
    case 'interactive_approval':
      return 'approval'
    case 'standalone_host_subagent':
    case 't3_host_subagent':
    case 'interactive_subagent':
      return 'subagent'
    default:
      return null
  }
}

function shouldVerifyStopGuardForTask(task, rawResult) {
  if (task?.verifiesStopSignalActiveTasksGuard === true) return true
  if (Array.isArray(rawResult?.stopGuardTimeline)) return true
  return (
    task?.taskKind === 'lifecycle_complete' ||
    task?.taskKind === 'standalone_host_subagent' ||
    task?.taskKind === 't3_host_subagent'
  )
}

export function createAntigravityAcceptanceDriver(options = {}) {
  const configuredExec = typeof options.exec === 'function' ? options.exec : null
  const exec = configuredExec ?? defaultExec
  const executable = options.executable ?? 'agy'
  const baseEnv = options.env ?? process.env
  const homeDir = options.homeDir ?? homedir()
  const standaloneSessionIds = new Set()
  const t3SessionIds = new Set()

  const fallbackExecutor = buildDefaultLiveExecutor({
    exec,
    executable,
    allowRealModels: Boolean(options.allowRealModels),
    env: baseEnv,
  })

  async function antigravityAcceptanceDriver(context = {}) {
    const {
      task,
      instance = null,
      projectDir,
      profileDir,
      registerChildPid = null,
      registerTempPath = null,
      signal = null,
    } = context

    if (signal?.aborted) {
      throw signal.reason ?? new Error('Antigravity acceptance task aborted.')
    }

    const scopedEnv = buildAntigravityIsolatedEnv({
      profileDir,
      projectDir,
      instance,
      baseEnv,
      homeDir,
    })

    for (const dirPath of scopedEnv.createdDirectories) {
      await mkdir(dirPath, { recursive: true, mode: 0o700 })
      if (typeof registerTempPath === 'function') {
        registerTempPath(dirPath)
      }
    }

    const resolvedInteractiveFlow = resolveInteractiveFlow(task)
    const enrichedTask = {
      ...task,
      interactiveFlow: resolvedInteractiveFlow,
      verifiesStopSignalActiveTasksGuard: shouldVerifyStopGuardForTask(task, null),
    }

    const executor = options.executors?.[task?.entryKind] ?? options.executeTask ?? fallbackExecutor
    const rawResult = await executor({
      task: enrichedTask,
      instance,
      projectDir,
      profileDir,
      scopedEnv,
      registerChildPid,
      registerTempPath,
      signal,
    })

    if (!rawResult || rawResult.environmentBlocked) {
      return {
        environmentBlocked: true,
        invocations: rawResult?.invocations ?? 0,
        costUsd: rawResult?.costUsd ?? 0,
        reason: rawResult?.reason ?? 'Antigravity acceptance task blocked by environment.',
        evidence: null,
      }
    }

    const evidence = rawResult.evidence && typeof rawResult.evidence === 'object'
      ? {
          ...rawResult.evidence,
          toolSignal: rawResult.evidence.toolSignal ? { ...rawResult.evidence.toolSignal } : null,
          monitorSession: rawResult.evidence.monitorSession ? { ...rawResult.evidence.monitorSession } : null,
          uiState: rawResult.evidence.uiState ? { ...rawResult.evidence.uiState } : null,
          taskResult: rawResult.evidence.taskResult ? { ...rawResult.evidence.taskResult } : null,
        }
      : { toolSignal: null, monitorSession: null, uiState: null, taskResult: null }

    const entryKind = task?.entryKind
    const entryHostKind = ENTRY_BY_ID[entryKind]?.hostKind ?? null
    const peerHostSessionIds = entryHostKind === 't3'
      ? standaloneSessionIds
      : (entryHostKind === 'standalone' ? t3SessionIds : null)

    const provenance = verifyAntigravityEntryProvenance({
      entryKind,
      interactiveFlow: resolvedInteractiveFlow,
      evidence,
    })

    const ownership = verifyHostAndSessionOwnership({
      entryKind,
      evidence,
      scopedPaths: scopedEnv,
      peerHostSessionIds,
    })

    const shouldVerifyStopGuard = shouldVerifyStopGuardForTask(task, rawResult)
    const stopGuard = shouldVerifyStopGuard
      ? verifyStopSignalActiveTasksGuard(rawResult.stopGuardTimeline ?? [], {
          expectedSessionId: evidence.toolSignal?.sessionId ?? evidence.monitorSession?.sessionId ?? null,
          expectedTurnId: evidence.toolSignal?.turnId ?? evidence.monitorSession?.turnId ?? null,
          expectedOutcome: task?.expectedOutcome ?? 'completed',
        })
      : { ok: true, skipped: true, issues: [] }

    // Record session ownership for cross-host collision tracking across tasks
    const sessionId = nonEmptyString(evidence.monitorSession?.sessionId)
    if (sessionId) {
      if (entryHostKind === 't3') t3SessionIds.add(sessionId)
      else if (entryHostKind === 'standalone') standaloneSessionIds.add(sessionId)
    }

    const checksFailed = !provenance.ok || !ownership.ok || !stopGuard.ok
    let forcedCorrelationFail = false
    if (checksFailed && evidence.taskResult && evidence.taskResult.verified === true) {
      evidence.taskResult.verified = false
      forcedCorrelationFail = true
    }

    evidence.antigravityChecks = {
      provenance,
      ownership,
      stopGuard,
      forcedCorrelationFail,
    }

    return {
      invocations: rawResult.invocations ?? 1,
      costUsd: rawResult.costUsd ?? 0,
      evidence,
    }
  }

  antigravityAcceptanceDriver.harness = ANTIGRAVITY_HARNESS
  antigravityAcceptanceDriver.entries = ANTIGRAVITY_ENTRY_POINTS
  antigravityAcceptanceDriver.buildTasks = buildAntigravityAcceptanceTasks
  antigravityAcceptanceDriver.probe = (probeOpts = {}) => probeAntigravityAvailability({
    ...probeOpts,
    executable: probeOpts.executable ?? executable,
    exec: configuredExec ?? probeOpts.exec ?? defaultExec,
    authPaths: probeOpts.authPaths ?? options.authPaths,
    authEnvVars: probeOpts.authEnvVars ?? options.authEnvVars,
    checkAuth: probeOpts.checkAuth ?? options.checkAuth,
  })
  antigravityAcceptanceDriver.buildScopedEnv = buildAntigravityIsolatedEnv
  antigravityAcceptanceDriver.evaluateReport = evaluateAntigravityAcceptanceReport

  return antigravityAcceptanceDriver
}
