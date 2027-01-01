import { spawnSync } from 'node:child_process'
import { lstat, mkdir } from 'node:fs/promises'
import { homedir } from 'node:os'
import { join, relative, resolve } from 'node:path'
import {
  OUTCOME_STATES,
  correlateTurnEvidence,
  evaluateRealModelAuthorization,
  sanitizeAcceptanceReport,
} from '../real-acceptance-runner.mjs'

export const CODEX_HARNESS = 'codex'

export const CODEX_ENTRY_POINTS = Object.freeze({
  hook: Object.freeze({
    entryKind: 'hook',
    displayName: 'Codex Hook',
    adapterSourceKind: 'hook',
    adapterModule: 'Vendor/agent-monitor/src/adapters/codex.js#hook',
    independentEvidenceRequired: true,
    supportedFlows: Object.freeze([
      'lifecycle_create',
      'lifecycle_work',
      'lifecycle_finish',
      'lifecycle_cancel',
      'subagent',
    ]),
    blindSpots: Object.freeze([
      'approval_state',
      'user_question',
      'turn_boundary',
      'transient_retry',
      'background_tasks',
      'process_liveness',
    ]),
  }),
  disk_scan: Object.freeze({
    entryKind: 'disk_scan',
    displayName: 'Codex Disk Scan',
    adapterSourceKind: 'poller',
    adapterModule: 'Vendor/agent-monitor/agentdeck-fast-scanners.mjs#createFastCodexScanner',
    independentEvidenceRequired: true,
    supportedFlows: Object.freeze([
      'lifecycle_create',
      'lifecycle_work',
      'lifecycle_finish',
      'lifecycle_cancel',
      'exit_restart_recovery',
      'safe_error',
    ]),
    blindSpots: Object.freeze([
      'approval_state',
      'user_question',
      'transient_retry',
    ]),
  }),
  t3_host_correlation: Object.freeze({
    entryKind: 't3_host_correlation',
    displayName: 'Codex T3 Host Correlation',
    adapterSourceKind: 'daemon',
    adapterModule: 'Vendor/agent-monitor/src/adapters/codex/daemon.js#createDaemonObserver + Sources/AgentDeckRuntime/T3HostAdapter.swift',
    independentEvidenceRequired: true,
    verifiesNativeToAgentDeckSessionCorrelation: true,
    exactWindowJumpVerification: 'manual_audit_only',
    supportedFlows: Object.freeze([
      'lifecycle_create',
      'lifecycle_work',
      'lifecycle_finish',
      'lifecycle_cancel',
      'exit_restart_recovery',
      'safe_error',
      'auto_retry',
      'question',
      'approval',
      'subagent',
      't3_question_turn_retention',
    ]),
    blindSpots: Object.freeze([
      'background_tasks',
      'process_liveness',
    ]),
  }),
})

function nonEmptyString(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  return trimmed.length > 0 ? trimmed : null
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

function isPathInsideOrEqual(candidatePath, baseDir) {
  if (!candidatePath || !baseDir) return false
  const resolvedBase = resolve(baseDir)
  const resolvedCandidate = resolve(candidatePath)
  if (resolvedCandidate === resolvedBase) return true
  const rel = relative(resolvedBase, resolvedCandidate)
  return rel !== '' && !rel.startsWith('..') && !rel.startsWith('/')
}

const STRIPPED_CODEX_TEST_ENV_VARS = Object.freeze([
  'AGENTDECK_SCENARIO_FILE',
  'AGENTDECK_TEST_MODE',
  'AGENTDECK_MOCK_HOST',
  'AGENTDECK_SNAPSHOT_MODE',
  'AGENT_MONITOR_SOCKET',
  'CODEX_HOME',
  'T3CODE_HOME',
])

export async function buildCodexIsolatedEnv({
  profileDir,
  projectDir,
  instance,
  baseEnv = process.env,
  homeDir = homedir(),
  registerTempPath = null,
} = {}) {
  const resolvedProfile = nonEmptyString(profileDir) ? resolve(profileDir) : null
  if (!resolvedProfile) {
    throw new Error('buildCodexIsolatedEnv requires a non-empty isolated profileDir.')
  }

  const dailyCodexDir = resolve(homeDir, '.codex')
  const dailyT3Dir = resolve(homeDir, '.t3')
  const dailySocket = resolve(homeDir, '.agent-monitor', 'ingest.sock')
  const dailyAppSupport = resolve(homeDir, 'Library', 'Application Support', 'AgentDeck')

  for (const forbidden of [dailyCodexDir, dailyT3Dir, dailyAppSupport]) {
    if (isPathInsideOrEqual(resolvedProfile, forbidden)) {
      throw new Error(`Isolated profileDir (${resolvedProfile}) must not point into personal directory (${forbidden}).`)
    }
    if (projectDir && isPathInsideOrEqual(resolve(projectDir), forbidden)) {
      throw new Error(`Isolated projectDir (${projectDir}) must not point into personal directory (${forbidden}).`)
    }
  }

  const socketPath = nonEmptyString(instance?.socketPath)
  if (!socketPath) {
    throw new Error('buildCodexIsolatedEnv requires an isolated instance.socketPath.')
  }
  const resolvedSocket = resolve(socketPath)
  if (resolvedSocket === dailySocket || isPathInsideOrEqual(resolvedSocket, dailyAppSupport)) {
    throw new Error(`Refusing to bind Codex acceptance driver to daily monitor socket (${resolvedSocket}).`)
  }

  const codexHome = join(resolvedProfile, 'codex-home')
  const t3Home = join(resolvedProfile, 't3-home')
  await mkdir(codexHome, { recursive: true, mode: 0o700 })
  await mkdir(t3Home, { recursive: true, mode: 0o700 })

  if (typeof registerTempPath === 'function') {
    registerTempPath(codexHome)
    registerTempPath(t3Home)
  }

  const env = { ...baseEnv }
  for (const key of STRIPPED_CODEX_TEST_ENV_VARS) {
    delete env[key]
  }
  env.CODEX_HOME = codexHome
  env.T3CODE_HOME = t3Home
  env.AGENT_MONITOR_SOCKET = resolvedSocket
  env.AGENTDECK_ACCEPTANCE_PROFILE_DIR = resolvedProfile
  if (projectDir) {
    env.AGENTDECK_ACCEPTANCE_PROJECT_DIR = resolve(projectDir)
  }

  return {
    env,
    codexHome,
    t3Home,
    socketPath: resolvedSocket,
    profileDir: resolvedProfile,
    projectDir: projectDir ? resolve(projectDir) : null,
  }
}

function defaultExec(command, args, options = {}) {
  const res = spawnSync(command, args, {
    cwd: options.cwd,
    env: options.env,
    input: options.input,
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

export function buildCodexAcceptanceTaskPlan(options = {}) {
  const includeSafeError = options.includeSafeError !== false
  const estimatedCostUsd = Number.isFinite(options.estimatedCostUsd) ? options.estimatedCostUsd : 0.02
  const invokesRealModel = options.invokesRealModel !== undefined ? Boolean(options.invokesRealModel) : true

  const tasks = [
    {
      id: 'codex-hook-create',
      harness: CODEX_HARNESS,
      entryKind: 'hook',
      taskKind: 'lifecycle_create',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'idle',
      expectedUiStatus: 'idle',
      expectedOutcome: 'created',
    },
    {
      id: 'codex-hook-work',
      harness: CODEX_HARNESS,
      entryKind: 'hook',
      taskKind: 'lifecycle_work',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'working',
      expectedUiStatus: 'working',
      expectedOutcome: 'working',
    },
    {
      id: 'codex-hook-finish',
      harness: CODEX_HARNESS,
      entryKind: 'hook',
      taskKind: 'lifecycle_finish',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'codex-hook-cancel',
      harness: CODEX_HARNESS,
      entryKind: 'hook',
      taskKind: 'lifecycle_cancel',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'cancelled',
      expectedUiStatus: 'cancelled',
      expectedOutcome: 'cancelled',
    },
    {
      id: 'codex-hook-subagent',
      harness: CODEX_HARNESS,
      entryKind: 'hook',
      taskKind: 'subagent',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'codex-disk-scan-finish',
      harness: CODEX_HARNESS,
      entryKind: 'disk_scan',
      taskKind: 'lifecycle_finish',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'codex-disk-scan-cancel',
      harness: CODEX_HARNESS,
      entryKind: 'disk_scan',
      taskKind: 'lifecycle_cancel',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'cancelled',
      expectedUiStatus: 'cancelled',
      expectedOutcome: 'cancelled',
    },
    {
      id: 'codex-disk-scan-exit-restart-recovery',
      harness: CODEX_HARNESS,
      entryKind: 'disk_scan',
      taskKind: 'exit_restart_recovery',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'recovered',
    },
    {
      id: 'codex-t3-finish',
      harness: CODEX_HARNESS,
      entryKind: 't3_host_correlation',
      taskKind: 'lifecycle_finish',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'codex-t3-auto-retry',
      harness: CODEX_HARNESS,
      entryKind: 't3_host_correlation',
      taskKind: 'auto_retry',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'codex-t3-question',
      harness: CODEX_HARNESS,
      entryKind: 't3_host_correlation',
      taskKind: 'question',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'codex-t3-approval',
      harness: CODEX_HARNESS,
      entryKind: 't3_host_correlation',
      taskKind: 'approval',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'codex-t3-subagent',
      harness: CODEX_HARNESS,
      entryKind: 't3_host_correlation',
      taskKind: 'subagent',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
    {
      id: 'codex-t3-question-turn-retention',
      harness: CODEX_HARNESS,
      entryKind: 't3_host_correlation',
      taskKind: 't3_question_turn_retention',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'finished',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
    },
  ]

  if (includeSafeError) {
    tasks.push({
      id: 'codex-disk-scan-safe-error',
      harness: CODEX_HARNESS,
      entryKind: 'disk_scan',
      taskKind: 'safe_error',
      invokesRealModel,
      estimatedCostUsd,
      expectedMonitorState: 'error',
      expectedUiStatus: 'error',
      expectedOutcome: 'error',
    })
  }

  if (Array.isArray(options.entries) && options.entries.length > 0) {
    const allowedEntries = new Set(options.entries)
    return tasks.filter(t => allowedEntries.has(t.entryKind))
  }
  return tasks
}

export async function probeCodexAvailability({
  exec = defaultExec,
  env = process.env,
  homeDir = homedir(),
  codexBin = 'codex',
  t3Bin = 't3',
} = {}) {
  const versionResult = exec(codexBin, ['--version'], { env, timeoutMs: 5000 })
  if (versionResult.error || versionResult.status !== 0) {
    const reason = `Codex CLI "${codexBin}" is unavailable (${versionResult.error?.code ?? `exit ${versionResult.status}`}).`
    return {
      harness: CODEX_HARNESS,
      available: false,
      authenticated: false,
      status: OUTCOME_STATES.ENVIRONMENT_BLOCKED,
      version: null,
      reason,
      t3Host: { available: false, version: null, stateDbFound: false },
      entries: {
        hook: { ready: false, reason },
        disk_scan: { ready: false, reason },
        t3_host_correlation: { ready: false, reason },
      },
    }
  }

  const versionLine = (versionResult.stdout || versionResult.stderr || '').trim().split(/\r?\n/)[0]?.trim() || 'detected'

  const hasApiKey = nonEmptyString(env.OPENAI_API_KEY) !== null || nonEmptyString(env.CODEX_API_KEY) !== null
  const customCodexHome = nonEmptyString(env.CODEX_HOME)
  const authCandidates = [
    customCodexHome ? join(customCodexHome, 'auth.json') : null,
    join(homeDir, '.codex', 'auth.json'),
  ].filter(Boolean)

  let hasAuthFile = false
  for (const candidate of authCandidates) {
    if (await pathExists(candidate)) {
      hasAuthFile = true
      break
    }
  }
  const authenticated = hasApiKey || hasAuthFile

  const t3VersionRes = exec(t3Bin, ['--version'], { env, timeoutMs: 5000 })
  const t3CliAvailable = !t3VersionRes.error && t3VersionRes.status === 0
  const t3Version = t3CliAvailable
    ? ((t3VersionRes.stdout || t3VersionRes.stderr || '').trim().split(/\r?\n/)[0]?.trim() || 'detected')
    : null

  const customT3Home = nonEmptyString(env.T3CODE_HOME)
  const t3DbCandidates = [
    customT3Home ? join(customT3Home, 'userdata', 'statev2.sqlite') : null,
    customT3Home ? join(customT3Home, 'statev2.sqlite') : null,
    join(homeDir, '.t3', 'userdata', 'statev2.sqlite'),
  ].filter(Boolean)
  let t3StateDbFound = false
  for (const candidate of t3DbCandidates) {
    if (await pathExists(candidate)) {
      t3StateDbFound = true
      break
    }
  }
  const t3Available = t3CliAvailable || t3StateDbFound

  const authReason = authenticated
    ? null
    : 'No Codex authentication detected (checked OPENAI_API_KEY / CODEX_API_KEY and .codex/auth.json).'
  const t3Reason = !authenticated
    ? authReason
    : (t3Available ? null : 'T3 host CLI or statev2.sqlite not detected for t3_host_correlation.')

  return {
    harness: CODEX_HARNESS,
    available: true,
    authenticated,
    status: authenticated ? OUTCOME_STATES.PASSED : OUTCOME_STATES.ENVIRONMENT_BLOCKED,
    version: versionLine,
    reason: authReason,
    t3Host: {
      available: t3Available,
      version: t3Version,
      stateDbFound: t3StateDbFound,
    },
    entries: {
      hook: { ready: authenticated, reason: authReason },
      disk_scan: { ready: authenticated, reason: authReason },
      t3_host_correlation: { ready: authenticated && t3Available, reason: t3Reason },
    },
  }
}

const ENTRY_ALLOWED_SOURCE_KINDS = Object.freeze({
  hook: Object.freeze(['hook']),
  disk_scan: Object.freeze(['poller', 'disk_scan']),
  t3_host_correlation: Object.freeze(['daemon', 't3_host_correlation']),
})

function extractCodexNativeThreadId(sessionId) {
  const s = nonEmptyString(sessionId)
  if (!s) return null
  return s.startsWith('codex:') ? s.slice('codex:'.length) : s
}

function normalizeEntryObservation(entryKey, raw) {
  if (!raw || typeof raw !== 'object' || raw.observed !== true) {
    return {
      entryKind: entryKey,
      observed: false,
      sourceKind: nonEmptyString(raw?.sourceKind),
      adapterId: nonEmptyString(raw?.adapterId),
      signalType: nonEmptyString(raw?.signalType),
      sessionId: nonEmptyString(raw?.sessionId),
      turnId: nonEmptyString(raw?.turnId),
      observedAt: Number.isFinite(raw?.observedAt) ? raw.observedAt : null,
    }
  }
  return {
    entryKind: entryKey,
    observed: true,
    sourceKind: nonEmptyString(raw.sourceKind),
    adapterId: nonEmptyString(raw.adapterId),
    signalType: nonEmptyString(raw.signalType),
    sessionId: nonEmptyString(raw.sessionId),
    turnId: nonEmptyString(raw.turnId),
    observedAt: Number.isFinite(raw.observedAt) ? raw.observedAt : null,
  }
}

export function verifyIndependentEntryEvidence({
  entryKind,
  observations = {},
  expectedSessionId = null,
  expectedTurnId = null,
  t3Correlation = null,
} = {}) {
  const mismatches = []
  const spec = CODEX_ENTRY_POINTS[entryKind]
  if (!spec) {
    return {
      ok: false,
      status: OUTCOME_STATES.FUNCTIONAL_FAILURE,
      entryKind: entryKind ?? null,
      provenance: null,
      mismatches: [
        {
          code: 'unknown_entry_kind',
          message: `Unknown Codex entry kind "${entryKind}". Expected one of: ${Object.keys(CODEX_ENTRY_POINTS).join(', ')}.`,
        },
      ],
    }
  }

  const byEntry = {
    hook: normalizeEntryObservation('hook', observations?.hook),
    disk_scan: normalizeEntryObservation('disk_scan', observations?.disk_scan),
    t3_host_correlation: normalizeEntryObservation('t3_host_correlation', observations?.t3_host_correlation),
  }

  const target = byEntry[entryKind]
  const otherEntriesObserved = Object.keys(byEntry).filter(
    key => key !== entryKind && byEntry[key].observed === true,
  )

  if (!target.observed) {
    mismatches.push({
      code: 'missing_independent_entry_evidence',
      entryKind,
      maskedByOtherEntries: otherEntriesObserved,
      message: otherEntriesObserved.length > 0
        ? `Missing independent "${entryKind}" provenance evidence; discovery by [${otherEntriesObserved.join(', ')}] cannot substitute for "${entryKind}".`
        : `Missing independent "${entryKind}" provenance evidence.`,
    })
  } else {
    const allowedKinds = ENTRY_ALLOWED_SOURCE_KINDS[entryKind]
    if (!target.sourceKind || !allowedKinds.includes(target.sourceKind)) {
      mismatches.push({
        code: 'entry_source_kind_mismatch',
        entryKind,
        message: `Entry "${entryKind}" recorded sourceKind "${target.sourceKind ?? 'missing'}", expected one of [${allowedKinds.join(', ')}].`,
      })
    }
    if (!target.sessionId) {
      mismatches.push({
        code: 'missing_entry_session_id',
        entryKind,
        message: `Entry "${entryKind}" evidence is missing sessionId.`,
      })
    } else if (expectedSessionId && target.sessionId !== expectedSessionId) {
      mismatches.push({
        code: 'entry_session_id_mismatch',
        entryKind,
        message: `Entry "${entryKind}" sessionId (${target.sessionId}) != expected (${expectedSessionId}).`,
      })
    }

    if (!target.turnId) {
      mismatches.push({
        code: 'missing_entry_turn_id',
        entryKind,
        message: `Entry "${entryKind}" evidence is missing turnId.`,
      })
    } else if (expectedTurnId && target.turnId !== expectedTurnId) {
      mismatches.push({
        code: 'entry_turn_id_mismatch',
        entryKind,
        message: `Entry "${entryKind}" turnId (${target.turnId}) != expected (${expectedTurnId}).`,
      })
    }
  }

  let normalizedT3Correlation = null
  if (entryKind === 't3_host_correlation') {
    const t3ThreadId = nonEmptyString(t3Correlation?.t3ThreadId)
    const nativeThreadRef = nonEmptyString(t3Correlation?.nativeThreadRef)
    const agentDeckSessionId = nonEmptyString(t3Correlation?.agentDeckSessionId)
    const expectedCanonicalAgentDeckId = t3ThreadId ? `t3:${t3ThreadId}` : null
    const expectedNativeId = extractCodexNativeThreadId(expectedSessionId ?? target.sessionId)

    const refMatchesNative = Boolean(
      nativeThreadRef && (!expectedNativeId || nativeThreadRef === expectedNativeId || `codex:${nativeThreadRef}` === expectedSessionId),
    )
    const sessionMatchesT3 = Boolean(
      agentDeckSessionId && expectedCanonicalAgentDeckId && agentDeckSessionId === expectedCanonicalAgentDeckId,
    )
    const correlationMatched = Boolean(
      t3Correlation?.matched === true &&
      t3Correlation?.siblingLeakDetected !== true &&
      t3ThreadId &&
      refMatchesNative &&
      sessionMatchesT3,
    )

    normalizedT3Correlation = {
      t3ThreadId,
      nativeThreadRef,
      agentDeckSessionId,
      matched: correlationMatched,
      siblingLeakDetected: Boolean(t3Correlation?.siblingLeakDetected),
    }

    if (!correlationMatched) {
      mismatches.push({
        code: 't3_session_correlation_mismatch',
        entryKind,
        message: `T3 native session (${t3ThreadId ?? 'missing'} / ref=${nativeThreadRef ?? 'missing'}) failed correlation with AgentDeck session (${agentDeckSessionId ?? 'missing'}).`,
      })
    }
  }

  const ok = mismatches.length === 0
  return {
    ok,
    status: ok ? OUTCOME_STATES.PASSED : OUTCOME_STATES.FUNCTIONAL_FAILURE,
    entryKind,
    provenance: {
      requiredEntry: entryKind,
      independentEvidencePresent: target.observed,
      maskedByOtherEntries: target.observed ? [] : otherEntriesObserved,
      otherEntriesObserved,
      byEntry,
      t3Correlation: normalizedT3Correlation,
      exactWindowJumpVerification: entryKind === 't3_host_correlation'
        ? { deferredToManualAudit: true, verifiedHere: false }
        : null,
    },
    mismatches,
  }
}

const SUCCESS_UI_STATUSES = new Set(['pending_review', 'completed', 'accepted'])
const SUCCESS_MONITOR_STATES = new Set(['finished', 'completed'])
const SUCCESS_OUTCOMES = new Set(['completed', 'passed', 'succeeded', 'recovered'])

export function evaluateCodexLifecycleSemantics({
  taskKind,
  entryKind = null,
  cancelled = false,
  monitorDisconnected = false,
  toolExitedWithoutCompletion = false,
  toolSignal = null,
  monitorSession = null,
  uiState = null,
  taskResult = null,
  recovery = null,
  safeError = null,
  retries = null,
  notifications = null,
  interactive = null,
} = {}) {
  const mismatches = []
  const monitorState = nonEmptyString(monitorSession?.state)?.toLowerCase() ?? ''
  const monitorReason = nonEmptyString(monitorSession?.reason)?.toLowerCase() ?? ''
  const uiStatus = nonEmptyString(uiState?.status)?.toLowerCase() ?? ''
  const resultOutcome = nonEmptyString(taskResult?.outcome)?.toLowerCase() ?? ''
  const completionNotifications = Number.isInteger(notifications?.completionCount)
    ? notifications.completionCount
    : null
  const prematureNotifications = Number.isInteger(notifications?.prematureCompletionCount)
    ? notifications.prematureCompletionCount
    : 0

  const isCancelSignal = cancelled === true ||
    monitorState === 'cancelled' ||
    monitorReason === 'user_interrupted' ||
    monitorReason === 'cancelled' ||
    nonEmptyString(toolSignal?.eventType) === 'Interrupt'

  const isDisconnectOrExitSignal = monitorDisconnected === true ||
    toolExitedWithoutCompletion === true ||
    monitorState === 'stale' ||
    monitorState === 'ended' ||
    monitorReason === 'process_lost' ||
    monitorReason === 'monitor_disconnected' ||
    monitorReason === 'exited'

  // Rule: Cancelled task MUST NEVER be marked as success/completed/pending_review or emit completion notifications
  if (taskKind === 'lifecycle_cancel' || isCancelSignal) {
    const falselyMarkedSuccess =
      SUCCESS_UI_STATUSES.has(uiStatus) ||
      SUCCESS_MONITOR_STATES.has(monitorState) ||
      SUCCESS_OUTCOMES.has(resultOutcome) ||
      (completionNotifications !== null && completionNotifications > 0)

    if (falselyMarkedSuccess) {
      mismatches.push({
        code: 'cancel_falsely_marked_success',
        message: `Cancelled Codex task was falsely marked as success (monitorState=${monitorState}, uiStatus=${uiStatus}, outcome=${resultOutcome}, completionNotifications=${completionNotifications}).`,
      })
    }

    if (taskKind === 'lifecycle_cancel') {
      if (uiStatus !== 'cancelled') {
        mismatches.push({
          code: 'cancel_ui_state_mismatch',
          message: `Expected cancelled UI status, observed "${uiStatus || 'missing'}".`,
        })
      }
      if (resultOutcome !== 'cancelled') {
        mismatches.push({
          code: 'cancel_outcome_mismatch',
          message: `Expected cancelled task outcome, observed "${resultOutcome || 'missing'}".`,
        })
      }
    }
  }

  // Rule: Monitor disconnect or tool exit without authoritative completion MUST NEVER be marked success
  if (isDisconnectOrExitSignal) {
    const claimsSuccess =
      SUCCESS_UI_STATUSES.has(uiStatus) ||
      SUCCESS_OUTCOMES.has(resultOutcome) ||
      (taskKind !== 'exit_restart_recovery' && SUCCESS_MONITOR_STATES.has(monitorState))
    if (claimsSuccess) {
      mismatches.push({
        code: 'disconnect_or_exit_falsely_marked_success',
        message: `Monitor disconnect or tool exit without authoritative completion was falsely marked as success (monitorState=${monitorState}, uiStatus=${uiStatus}, outcome=${resultOutcome}).`,
      })
    }
  }

  // Rule: Exit/restart & recovery
  if (taskKind === 'exit_restart_recovery') {
    if (!recovery || recovery.restarted !== true) {
      mismatches.push({
        code: 'recovery_restart_unverified',
        message: 'exit_restart_recovery task must verify actual process/monitor restart.',
      })
    }
    if (recovery?.confirmedTurnPreserved !== true) {
      mismatches.push({
        code: 'recovery_confirmed_turn_lost',
        message: 'Confirmed pre-exit Turn 1 pending acceptance was not preserved across restart.',
      })
    }
    const lostStatus = nonEmptyString(recovery?.inProgressLostTurnStatus)?.toLowerCase()
    if (lostStatus && SUCCESS_UI_STATUSES.has(lostStatus)) {
      mismatches.push({
        code: 'disconnect_or_exit_falsely_marked_success',
        message: `In-progress turn that lost monitoring during exit/restart was falsely marked "${lostStatus}" instead of unknown/stale.`,
      })
    }
  }

  // Rule: Safe error
  if (taskKind === 'safe_error') {
    if (safeError && safeError.safe === false) {
      mismatches.push({
        code: 'unsafe_error_trigger',
        message: 'Error trigger was not confirmed safe inside isolated project.',
      })
    }
    if (SUCCESS_UI_STATUSES.has(uiStatus) || SUCCESS_OUTCOMES.has(resultOutcome)) {
      mismatches.push({
        code: 'error_falsely_marked_success',
        message: `Safe error task was falsely marked as success (uiStatus=${uiStatus}, outcome=${resultOutcome}).`,
      })
    }
    if (completionNotifications !== null && completionNotifications > 0) {
      mismatches.push({
        code: 'error_emitted_completion_notification',
        message: `Safe error task must emit 0 completion notifications, observed ${completionNotifications}.`,
      })
    }
  }

  // Rule: Premature completion notifications are never allowed
  if (prematureNotifications > 0) {
    mismatches.push({
      code: 'premature_completion_notification',
      message: `Observed ${prematureNotifications} premature completion notification(s) before terminal turn result.`,
    })
  }

  // Rule: Duplicate completion notifications are never allowed on a single turn
  if (completionNotifications !== null && completionNotifications > 1) {
    mismatches.push({
      code: 'duplicate_completion_notification',
      message: `Single turn emitted ${completionNotifications} completion notifications; expected at most 1.`,
    })
  }

  // Rule: Entry capability boundary — never guess blind-spot flows on unsupported entries
  if (entryKind && CODEX_ENTRY_POINTS[entryKind]) {
    const supported = CODEX_ENTRY_POINTS[entryKind].supportedFlows
    if (taskKind && !supported.includes(taskKind) && !taskKind.startsWith('custom_')) {
      const knownTasks = new Set([
        'lifecycle_create',
        'lifecycle_work',
        'lifecycle_finish',
        'lifecycle_cancel',
        'exit_restart_recovery',
        'safe_error',
        'auto_retry',
        'question',
        'approval',
        'subagent',
        't3_question_turn_retention',
      ])
      if (knownTasks.has(taskKind)) {
        mismatches.push({
          code: 'unsupported_entry_capability',
          message: `Codex entry "${entryKind}" does not natively observe "${taskKind}" (blind spots: ${CODEX_ENTRY_POINTS[entryKind].blindSpots.join(', ')}); refusing to guess state.`,
        })
      }
    }
  }

  // Rule: Auto-retry final result & single-notification check
  if (taskKind === 'auto_retry') {
    const attempts = Number.isInteger(retries?.attempts) ? retries.attempts : 0
    if (attempts < 1 || retries?.observedTransientRetryState !== true) {
      mismatches.push({
        code: 'auto_retry_not_observed',
        message: `auto_retry task must observe at least one transient retry state (attempts=${attempts}, observedTransientRetryState=${Boolean(retries?.observedTransientRetryState)}).`,
      })
    }
    const retryFinalOutcome = nonEmptyString(retries?.finalOutcome)?.toLowerCase()
    if (!retryFinalOutcome || (resultOutcome && retryFinalOutcome !== resultOutcome)) {
      mismatches.push({
        code: 'auto_retry_final_result_mismatch',
        message: `auto_retry finalOutcome (${retryFinalOutcome ?? 'missing'}) does not match taskResult.outcome (${resultOutcome || 'missing'}).`,
      })
    }
    if (resultOutcome === 'completed' && completionNotifications !== 1) {
      mismatches.push({
        code: completionNotifications > 1 ? 'duplicate_completion_notification' : 'missing_completion_notification',
        message: `Completed auto_retry turn must emit exactly 1 completion notification, observed ${completionNotifications ?? 'missing'}.`,
      })
    }
    if (resultOutcome !== 'completed' && completionNotifications !== null && completionNotifications > 0) {
      mismatches.push({
        code: 'non_completed_retry_emitted_notification',
        message: `Non-completed auto_retry turn (${resultOutcome}) emitted ${completionNotifications} completion notifications.`,
      })
    }
  }

  const WAITING_STATUSES = new Set([
    'waiting',
    'waiting_input',
    'waiting_approval',
    'needs_input',
    'needs_approval',
    'question',
    'approval',
  ])

  // Rule: Interactive question flow
  if (taskKind === 'question') {
    if (interactive?.questionObserved !== true) {
      mismatches.push({
        code: 'question_state_not_observed',
        message: 'Question task must observe waiting-for-question state before resolution.',
      })
    }
    const waitingStatus = nonEmptyString(interactive?.questionWaitingStatus)?.toLowerCase()
    if (waitingStatus && !WAITING_STATUSES.has(waitingStatus)) {
      mismatches.push({
        code: 'question_waiting_status_mismatch',
        message: `Question task observed non-waiting status "${waitingStatus}" while awaiting user answer.`,
      })
    }
    if (interactive?.prematureCompletionWhileWaiting === true) {
      mismatches.push({
        code: 'premature_completion_while_waiting',
        message: 'Question task was prematurely marked completed while waiting for user answer.',
      })
    }
    if (interactive?.questionAnswered !== true) {
      mismatches.push({
        code: 'question_answer_not_verified',
        message: 'Question task must verify user answer before confirming turn completion.',
      })
    }
  }

  // Rule: Interactive approval flow
  if (taskKind === 'approval') {
    if (interactive?.approvalObserved !== true) {
      mismatches.push({
        code: 'approval_state_not_observed',
        message: 'Approval task must observe waiting-for-approval state before resolution.',
      })
    }
    const waitingStatus = nonEmptyString(interactive?.approvalWaitingStatus)?.toLowerCase()
    if (waitingStatus && !WAITING_STATUSES.has(waitingStatus)) {
      mismatches.push({
        code: 'approval_waiting_status_mismatch',
        message: `Approval task observed non-waiting status "${waitingStatus}" while awaiting decision.`,
      })
    }
    if (interactive?.sideEffectBeforeApproval === true) {
      mismatches.push({
        code: 'side_effect_before_approval',
        message: 'Side effect occurred before user approval was granted.',
      })
    }
    if (interactive?.approvalResolved !== true) {
      mismatches.push({
        code: 'approval_resolution_not_verified',
        message: 'Approval task must verify approval decision resolution.',
      })
    }
    const decision = nonEmptyString(interactive?.approvalDecision)?.toLowerCase()
    if (decision === 'denied' || decision === 'rejected' || decision === 'cancelled') {
      if (SUCCESS_UI_STATUSES.has(uiStatus) || SUCCESS_OUTCOMES.has(resultOutcome)) {
        mismatches.push({
          code: 'approval_denied_falsely_marked_success',
          message: `Denied approval task was falsely marked as success (uiStatus=${uiStatus}, outcome=${resultOutcome}).`,
        })
      }
    }
  }

  // Rule: Subagent flow (ADR-0007: aggregated into owning top-level session, never independent)
  if (taskKind === 'subagent') {
    if (interactive?.subagentObserved !== true) {
      mismatches.push({
        code: 'subagent_not_observed',
        message: 'Subagent task must observe delegated subagent activity.',
      })
    }
    if (interactive?.displayedAsIndependentSession === true) {
      mismatches.push({
        code: 'subagent_leaked_as_top_level_session',
        message: 'Subagent was displayed as an independent top-level session instead of being aggregated into its owning session.',
      })
    }
    if (interactive?.aggregatedIntoParentSession !== true) {
      mismatches.push({
        code: 'subagent_not_aggregated',
        message: 'Subagent activity was not aggregated into its owning top-level session.',
      })
    }
    const parentSessionId = nonEmptyString(interactive?.parentSessionId)
    const signalSessionId = nonEmptyString(toolSignal?.sessionId) ?? nonEmptyString(monitorSession?.sessionId)
    if (parentSessionId && signalSessionId && parentSessionId !== signalSessionId) {
      mismatches.push({
        code: 'subagent_parent_session_mismatch',
        message: `Subagent parentSessionId (${parentSessionId}) != owning sessionId (${signalSessionId}).`,
      })
    }
  }

  // Rule: T3 question + Turn 1 retention + Turn 2 non-overwrite (#110 / ADR-0008 / ADR-0010)
  if (taskKind === 't3_question_turn_retention') {
    const turn1TurnId = nonEmptyString(interactive?.turn1TurnId)
    const turn2TurnId = nonEmptyString(interactive?.turn2TurnId)
    const statusWhileQuestionOpen = nonEmptyString(interactive?.statusWhileQuestionOpen)?.toLowerCase() ?? ''
    const restoredTurnId = nonEmptyString(interactive?.restoredTurnIdAfterAnswer)
    const restoredStatus = nonEmptyString(interactive?.restoredStatusAfterAnswer)?.toLowerCase() ?? ''
    const turn2Outcome = nonEmptyString(interactive?.turn2Outcome)?.toLowerCase()
    const finalTurnId = nonEmptyString(interactive?.finalTurnId) ?? nonEmptyString(uiState?.turnId) ?? nonEmptyString(taskResult?.turnId)
    const finalOutcome = nonEmptyString(interactive?.finalOutcome)?.toLowerCase() ?? resultOutcome

    if (
      interactive?.turn1FinishedWhileT3QuestionOpen !== true ||
      !WAITING_STATUSES.has(statusWhileQuestionOpen)
    ) {
      mismatches.push({
        code: 't3_question_not_retained',
        message: `When Turn 1 finishes while T3 still has an unanswered question, status must retain waiting state (observed "${statusWhileQuestionOpen || 'missing'}").`,
      })
    }

    if (
      Number.isInteger(interactive?.queueEntryCountWhileQuestionOpen) &&
      interactive.queueEntryCountWhileQuestionOpen !== 1
    ) {
      mismatches.push({
        code: 't3_question_duplicate_queue_entry',
        message: `Session must appear once in Attention Queue while T3 question is open, observed ${interactive.queueEntryCountWhileQuestionOpen} entries.`,
      })
    }

    if (
      interactive?.turn1RestoredAfterQuestionAnswered !== true ||
      !turn1TurnId ||
      restoredTurnId !== turn1TurnId ||
      restoredStatus !== 'pending_review'
    ) {
      mismatches.push({
        code: 'turn1_result_not_restored_after_answer',
        message: `After answering the T3 question, Turn 1 (${turn1TurnId ?? 'missing'}) pending_review result was not restored (restoredTurnId=${restoredTurnId ?? 'missing'}, restoredStatus=${restoredStatus || 'missing'}).`,
      })
    }

    const turn2Overwritten =
      interactive?.turn2OverwrittenByTurn1 === true ||
      !turn2TurnId ||
      (turn1TurnId && turn2TurnId === turn1TurnId) ||
      !finalTurnId ||
      finalTurnId !== turn2TurnId ||
      (turn2Outcome && finalOutcome !== turn2Outcome)
    if (turn2Overwritten) {
      mismatches.push({
        code: 'turn2_overwritten_by_turn1',
        message: `Turn 2 (${turn2TurnId ?? 'missing'}, outcome=${turn2Outcome ?? 'missing'}) was overwritten by Turn 1 (${turn1TurnId ?? 'missing'}) or mismatched final result (finalTurnId=${finalTurnId ?? 'missing'}, finalOutcome=${finalOutcome || 'missing'}).`,
      })
    }
  }

  const ok = mismatches.length === 0
  return {
    ok,
    status: ok ? OUTCOME_STATES.PASSED : OUTCOME_STATES.FUNCTIONAL_FAILURE,
    mismatches,
  }
}

async function defaultRealCodexExecutor({ task, env, codexHome, t3Home, projectDir }) {
  const authCheck = evaluateRealModelAuthorization(
    {
      explicitReleaseAcceptance: env.AGENTDECK_EXPLICIT_RELEASE_ACCEPTANCE === '1',
      allowRealModels: env.AGENTDECK_ALLOW_REAL_MODELS === '1',
    },
    env,
  )
  if (!authCheck.authorized) {
    throw new Error(
      `Refusing to execute live Codex model task "${task.id}": ${authCheck.reason}`,
    )
  }
  return {
    environmentBlocked: true,
    invocations: 0,
    costUsd: 0,
    reason: `Live Codex interactive executor requires explicit local runner wiring for entry "${task.entryKind}" (codexHome=${codexHome}, t3Home=${t3Home}, projectDir=${projectDir}).`,
  }
}

const MISSING_EVIDENCE_CODES = new Set([
  'missing_independent_entry_evidence',
  'missing_entry_session_id',
  'missing_entry_turn_id',
  'missing_tool_signal',
  'missing_monitor_session',
  'missing_ui_state',
  'missing_task_result',
])

function classifyCodexFailureCategory({ environmentBlocked = false, ok = false, failureCodes = [] } = {}) {
  if (environmentBlocked) return 'environment_blocked'
  if (ok) return null
  if (failureCodes.some(code => MISSING_EVIDENCE_CODES.has(code))) {
    return 'missing_evidence'
  }
  return 'functional_failure'
}

export function createCodexAcceptanceDriver(options = {}) {
  const exec = options.exec ?? defaultExec
  const executeTask = options.executeTask ?? defaultRealCodexExecutor
  const probeFn = options.probe ?? (probeOpts => probeCodexAvailability({ exec, ...probeOpts }))
  const observeEntries = options.observeEntries ?? null
  const observeUI = options.observeUI ?? null
  const observeT3 = options.observeT3 ?? null
  const now = typeof options.now === 'function' ? options.now : () => Date.now()

  async function codexAcceptanceDriver({
    task,
    instance,
    projectDir,
    profileDir,
    registerChildPid = null,
    registerTempPath = null,
    signal = null,
  } = {}) {
    if (signal?.aborted) {
      throw signal.reason ?? new Error('Codex acceptance task aborted')
    }

    const entryKind = nonEmptyString(task?.entryKind) ?? 'hook'
    const taskKind = nonEmptyString(task?.taskKind) ?? nonEmptyString(task?.id) ?? 'lifecycle_finish'
    const entrySpec = CODEX_ENTRY_POINTS[entryKind]
    const taskStartedAtMs = now()
    const homeDir = options.homeDir ?? homedir()
    const baseEnv = options.baseEnv ?? process.env

    const probeResult = await probeFn({
      exec,
      env: baseEnv,
      homeDir,
      instance,
    })
    const toolVersion = probeResult?.version ?? null

    const entryReadiness = probeResult?.entries?.[entryKind]
    if (!probeResult?.available || !probeResult?.authenticated || entryReadiness?.ready === false) {
      const rawReason = entryReadiness?.reason ?? probeResult?.reason ?? `Codex entry "${entryKind}" is environment-blocked.`
      const sanitizedReason = sanitizeAcceptanceReport({ reason: rawReason }, { homeDir }).reason
      return {
        ok: false,
        status: OUTCOME_STATES.ENVIRONMENT_BLOCKED,
        failureCategory: 'environment_blocked',
        environmentBlocked: true,
        invocations: 0,
        costUsd: 0,
        entryKind,
        taskKind,
        toolVersion,
        reason: sanitizedReason,
        failureCodes: ['environment_blocked'],
        provenance: null,
        semanticChecks: null,
        correlation: null,
        evidence: null,
      }
    }

    if (!entrySpec) {
      return {
        ok: false,
        status: OUTCOME_STATES.FUNCTIONAL_FAILURE,
        failureCategory: 'functional_failure',
        environmentBlocked: false,
        invocations: 0,
        costUsd: 0,
        entryKind,
        taskKind,
        toolVersion,
        reason: `Unsupported Codex entryKind "${entryKind}".`,
        failureCodes: ['unknown_entry_kind'],
        provenance: null,
        semanticChecks: null,
        correlation: null,
        evidence: {
          toolSignal: null,
          monitorSession: null,
          uiState: null,
          taskResult: { verified: false, outcome: 'failed' },
          failureCategory: 'functional_failure',
        },
      }
    }

    const scopedEnv = await buildCodexIsolatedEnv({
      profileDir,
      projectDir,
      instance,
      baseEnv,
      homeDir,
      registerTempPath,
    })

    const raw = await executeTask({
      task,
      entryKind,
      taskKind,
      env: scopedEnv.env,
      codexHome: scopedEnv.codexHome,
      t3Home: scopedEnv.t3Home,
      socketPath: scopedEnv.socketPath,
      projectDir: scopedEnv.projectDir,
      profileDir: scopedEnv.profileDir,
      instance,
      signal,
      registerChildPid,
      registerTempPath,
    })

    if (raw?.environmentBlocked) {
      const rawReason = raw.reason ?? `Codex task "${task?.id}" blocked by environment.`
      const sanitizedReason = sanitizeAcceptanceReport({ reason: rawReason }, { homeDir }).reason
      return {
        ok: false,
        status: OUTCOME_STATES.ENVIRONMENT_BLOCKED,
        failureCategory: 'environment_blocked',
        environmentBlocked: true,
        invocations: Number.isInteger(raw.invocations) ? raw.invocations : 0,
        costUsd: Number.isFinite(raw.costUsd) ? raw.costUsd : 0,
        entryKind,
        taskKind,
        toolVersion,
        reason: sanitizedReason,
        failureCodes: ['environment_blocked'],
        provenance: null,
        semanticChecks: null,
        correlation: null,
        evidence: null,
      }
    }

    const observations = typeof observeEntries === 'function'
      ? await observeEntries({ task, raw, scopedEnv, instance, projectDir })
      : (raw?.observations ?? {})

    const t3Correlation = typeof observeT3 === 'function'
      ? await observeT3({ task, raw, scopedEnv, instance, projectDir })
      : (raw?.t3Correlation ?? null)

    const sessionId = nonEmptyString(raw?.sessionId) ?? nonEmptyString(raw?.toolSignal?.sessionId)
    const turnId = nonEmptyString(raw?.turnId) ?? nonEmptyString(raw?.toolSignal?.turnId)

    const entryVerdict = verifyIndependentEntryEvidence({
      entryKind,
      observations,
      expectedSessionId: sessionId,
      expectedTurnId: turnId,
      t3Correlation,
    })

    const observedUiState = typeof observeUI === 'function'
      ? await observeUI({ task, raw, sessionId, turnId, instance, projectDir })
      : (raw?.uiState ?? null)

    const semanticVerdict = evaluateCodexLifecycleSemantics({
      taskKind,
      entryKind,
      cancelled: Boolean(raw?.cancelled),
      monitorDisconnected: Boolean(raw?.monitorDisconnected),
      toolExitedWithoutCompletion: Boolean(raw?.toolExitedWithoutCompletion),
      toolSignal: raw?.toolSignal ?? null,
      monitorSession: raw?.monitorSession ?? null,
      uiState: observedUiState,
      taskResult: raw?.taskResult ?? null,
      recovery: raw?.recovery ?? null,
      safeError: raw?.safeError ?? null,
      retries: raw?.retries ?? null,
      notifications: raw?.notifications ?? null,
      interactive: raw?.interactive ?? null,
    })

    const allMismatches = [...entryVerdict.mismatches, ...semanticVerdict.mismatches]
    const allChecksPassed = allMismatches.length === 0

    // Never fabricate missing entry evidence for 4-way correlation
    const finalToolSignal = entryVerdict.provenance?.independentEvidencePresent
      ? (raw?.toolSignal ?? null)
      : null

    let finalMonitorSession = raw?.monitorSession ?? null
    if (!entryVerdict.provenance?.independentEvidencePresent && finalMonitorSession) {
      const maskingEntry = entryVerdict.provenance?.maskedByOtherEntries?.[0] ?? 'missing'
      finalMonitorSession = {
        ...finalMonitorSession,
        sourceKind: maskingEntry,
      }
    }

    const baseTaskResult = raw?.taskResult && typeof raw.taskResult === 'object'
      ? { ...raw.taskResult }
      : {
          sessionId,
          turnId,
          verified: false,
          outcome: 'missing',
          projectPath: scopedEnv.projectDir,
          artifacts: [],
        }

    if (!allChecksPassed) {
      baseTaskResult.verified = false
    }

    const evidence = {
      toolSignal: finalToolSignal,
      monitorSession: finalMonitorSession,
      uiState: observedUiState,
      taskResult: baseTaskResult,
      entryProvenance: entryVerdict.provenance,
      toolVersion,
      semanticFailureCodes: allMismatches.map(m => m.code),
      semanticFailures: allMismatches,
    }

    const correlation = correlateTurnEvidence(evidence, {
      harness: CODEX_HARNESS,
      entryKind,
      expectedMonitorState: task?.expectedMonitorState,
      expectedUiStatus: task?.expectedUiStatus,
      expectedOutcome: task?.expectedOutcome,
      projectDir: scopedEnv.projectDir,
      taskStartedAtMs,
    })

    const ok = allChecksPassed && correlation.matched
    const failureCodes = [
      ...new Set([
        ...allMismatches.map(m => m.code),
        ...correlation.mismatches.map(m => m.code),
      ]),
    ]
    const failureCategory = classifyCodexFailureCategory({
      environmentBlocked: false,
      ok,
      failureCodes,
    })
    evidence.failureCategory = failureCategory
    const reason = ok
      ? `Codex ${entryKind}/${taskKind} verified across independent provenance, lifecycle semantics, and 4-way correlation.`
      : [
          ...allMismatches.map(m => `${m.code}: ${m.message}`),
          ...correlation.mismatches.map(m => `${m.code}: ${m.message}`),
        ].join('; ')

    const sanitizedSummary = sanitizeAcceptanceReport(
      {
        entryKind,
        taskKind,
        toolVersion,
        reason,
        provenance: entryVerdict.provenance,
        failureCodes,
        failureCategory,
      },
      { homeDir },
    )

    return {
      ok,
      status: ok ? OUTCOME_STATES.PASSED : OUTCOME_STATES.FUNCTIONAL_FAILURE,
      failureCategory,
      environmentBlocked: false,
      invocations: Number.isInteger(raw?.invocations) && raw.invocations >= 0 ? raw.invocations : 1,
      costUsd: Number.isFinite(raw?.costUsd) && raw.costUsd >= 0 ? raw.costUsd : 0,
      entryKind,
      taskKind,
      toolVersion,
      reason: sanitizedSummary.reason,
      failureCodes,
      provenance: sanitizedSummary.provenance,
      semanticChecks: semanticVerdict,
      correlation,
      evidence,
      scopedPaths: [scopedEnv.codexHome, scopedEnv.t3Home],
    }
  }

  codexAcceptanceDriver.harness = CODEX_HARNESS
  codexAcceptanceDriver.entryPoints = CODEX_ENTRY_POINTS
  codexAcceptanceDriver.probe = probeOpts => probeFn({ exec, ...probeOpts })
  codexAcceptanceDriver.buildTaskPlan = buildCodexAcceptanceTaskPlan
  return codexAcceptanceDriver
}
