import { spawnSync } from 'node:child_process'
import { lstat, mkdir, mkdtemp, readFile, rm } from 'node:fs/promises'
import { homedir, tmpdir } from 'node:os'
import { join, relative, resolve } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { fileURLToPath } from 'node:url'
import {
  correlateTurnEvidence,
  sanitizeAcceptanceReport,
} from '../real-acceptance-runner.mjs'
import { sanitizeText } from '../sanitize.mjs'

const REPO_ROOT = fileURLToPath(new URL('../../..', import.meta.url))

export const HERMES_ENTRY_POINT = Object.freeze({
  harness: 'hermes',
  entryPointId: 'interactive_terminal_plugin',
  entryMethod: 'plugin',
  adapterSourceKind: 'extension',
  adapterModule: 'Vendor/agent-monitor/src/adapters/hermes.py',
  pluginName: 'agent-monitor',
  unobservableSignals: Object.freeze(['approval_state']),
  observableStates: Object.freeze([
    'idle',
    'working',
    'waiting_input',
    'finished',
    'error',
    'stale',
  ]),
})

export const HERMES_REPORT_CATEGORIES = Object.freeze({
  PASSED: 'passed',
  MISSING_EVIDENCE: 'missing_evidence',
  ENVIRONMENT_BLOCKED: 'environment_blocked',
  FUNCTIONAL_FAILURE: 'functional_failure',
})

const HERMES_TASK_SPECS = Object.freeze([
  {
    id: 'hermes-plugin-lifecycle',
    taskKind: 'lifecycle',
    expectedMonitorState: 'finished',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
    estimatedCostUsd: 0.02,
  },
  {
    id: 'hermes-cancel',
    taskKind: 'cancel',
    expectedMonitorState: 'idle',
    expectedUiStatus: 'cancelled',
    expectedOutcome: 'cancelled',
    estimatedCostUsd: 0.01,
  },
  {
    id: 'hermes-exit-restart-recovery',
    taskKind: 'exit_restart_recovery',
    expectedMonitorState: 'finished',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
    estimatedCostUsd: 0.02,
  },
  {
    id: 'hermes-safe-error',
    taskKind: 'safe_error',
    expectedMonitorState: 'error',
    expectedUiStatus: 'error',
    expectedOutcome: 'error',
    estimatedCostUsd: 0.01,
  },
  {
    id: 'hermes-clarify-lifecycle',
    taskKind: 'clarify',
    expectedMonitorState: 'finished',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
    estimatedCostUsd: 0.02,
  },
  {
    id: 'hermes-long-wait-no-approval-guess',
    taskKind: 'long_wait_no_guess',
    expectedMonitorState: 'finished',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
    estimatedCostUsd: 0.02,
  },
  {
    id: 'hermes-subagent-delegation',
    taskKind: 'subagent_delegation',
    expectedMonitorState: 'finished',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
    estimatedCostUsd: 0.03,
  },
  {
    id: 'hermes-non-interactive-cron-exclusion',
    taskKind: 'non_interactive_exclusion',
    expectedMonitorState: 'finished',
    expectedUiStatus: 'pending_review',
    expectedOutcome: 'completed',
    estimatedCostUsd: 0.01,
  },
])

export function createHermesAcceptanceTasks(options = {}) {
  const onlyKinds = Array.isArray(options.taskKinds) ? new Set(options.taskKinds) : null
  const invokesRealModel = options.invokesRealModel !== undefined ? Boolean(options.invokesRealModel) : true

  return HERMES_TASK_SPECS
    .filter(spec => !onlyKinds || onlyKinds.has(spec.taskKind))
    .map(spec => ({
      id: spec.id,
      harness: HERMES_ENTRY_POINT.harness,
      entryKind: HERMES_ENTRY_POINT.entryPointId,
      taskKind: spec.taskKind,
      invokesRealModel,
      estimatedCostUsd: spec.estimatedCostUsd,
      plannedInvocations: 1,
      expectedMonitorState: spec.expectedMonitorState,
      expectedUiStatus: spec.expectedUiStatus,
      expectedOutcome: spec.expectedOutcome,
    }))
}

function nonEmptyString(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  return trimmed.length > 0 ? trimmed : null
}

function isPathStrictlyInsideDir(candidatePath, baseDir) {
  if (!candidatePath || !baseDir) return false
  const resolvedBase = resolve(baseDir)
  const resolvedCandidate = resolve(candidatePath)
  if (resolvedCandidate === resolvedBase) return false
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

function defaultExec(command, args, options = {}) {
  const res = spawnSync(command, args, {
    cwd: options.cwd,
    env: options.env,
    input: options.input,
    encoding: 'utf8',
    timeout: options.timeoutMs ?? 10000,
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

function resolveBundledHermesAdapterPath(instance) {
  if (instance?.bundlePath) {
    return join(instance.bundlePath, 'Contents/Resources/agent-monitor/src/adapters/hermes.py')
  }
  return join(REPO_ROOT, HERMES_ENTRY_POINT.adapterModule)
}

async function defaultProbeEnvironment({ env = process.env, homeDir = homedir(), instance = null, exec = defaultExec } = {}) {
  const versionRes = exec('hermes', ['--version'], { env, timeoutMs: 5000 })
  if (versionRes.error || versionRes.status !== 0) {
    return {
      available: false,
      authenticated: false,
      toolVersion: null,
      pluginLoaded: false,
      reason: `Hermes CLI unavailable (${versionRes.error?.code ?? `exit ${versionRes.status}`}).`,
    }
  }
  const toolVersion = (versionRes.stdout || versionRes.stderr || '').trim().split(/\r?\n/)[0]?.trim() || 'detected'

  const userHermesHome = nonEmptyString(env.HERMES_HOME) ?? join(homeDir, '.hermes')
  const hasHermesHome = await pathExists(userHermesHome)
  const hasAuthEnv = Boolean(
    nonEmptyString(env.ANTHROPIC_API_KEY) ||
    nonEmptyString(env.OPENAI_API_KEY) ||
    nonEmptyString(env.OPENROUTER_API_KEY) ||
    nonEmptyString(env.HERMES_API_KEY),
  )
  const authenticated = hasHermesHome || hasAuthEnv
  if (!authenticated) {
    return {
      available: true,
      authenticated: false,
      toolVersion,
      pluginLoaded: false,
      reason: 'Hermes account/configuration not detected under current user account.',
    }
  }

  const adapterPath = resolveBundledHermesAdapterPath(instance)
  const adapterExists = await pathExists(adapterPath)
  const userPluginDir = join(userHermesHome, 'plugins', HERMES_ENTRY_POINT.pluginName)
  const manifestPath = join(userPluginDir, 'plugin.yaml')
  const shimPath = join(userPluginDir, '__init__.py')
  let manifestValid = false
  let shimValid = false
  if (await pathExists(manifestPath)) {
    const manifestRaw = await readFile(manifestPath, 'utf8').catch(() => '')
    manifestValid = manifestRaw.includes('# agent-monitor:hermes-manifest') && manifestRaw.includes('name: agent-monitor')
  }
  if (await pathExists(shimPath)) {
    const shimRaw = await readFile(shimPath, 'utf8').catch(() => '')
    shimValid = shimRaw.includes('# agent-monitor:hermes-plugin') && shimRaw.includes('def register(ctx):')
  }

  return {
    available: true,
    authenticated: true,
    toolVersion,
    pluginLoaded: adapterExists && manifestValid && shimValid,
    pluginDetails: {
      pluginDir: userPluginDir,
      manifestValid,
      shimValid,
      adapterPath,
    },
    reason: adapterExists && manifestValid && shimValid
      ? null
      : 'Hermes interactive terminal plugin (agent-monitor) is not installed or enabled.',
  }
}

function findPhase(list, phaseName) {
  if (!Array.isArray(list)) return null
  return list.find(entry => entry && entry.phase === phaseName) ?? null
}

function resolveCorrelationEntryKind(taskEntryKind) {
  if (!taskEntryKind || taskEntryKind === HERMES_ENTRY_POINT.entryPointId) {
    return HERMES_ENTRY_POINT.entryPointId
  }
  if (taskEntryKind === 'default') {
    return 'default'
  }
  return HERMES_ENTRY_POINT.entryPointId
}

function verifyPluginLoading(envProbe, sessionRun, monitorObs) {
  const failures = []
  const missingEvidence = []

  if (!envProbe?.pluginLoaded) {
    failures.push('Hermes interactive terminal plugin did not report loaded in environment probe.')
  }
  if (envProbe?.pluginDetails) {
    if (envProbe.pluginDetails.manifestValid === false) {
      failures.push('Hermes plugin manifest (plugin.yaml) is invalid.')
    }
    if (envProbe.pluginDetails.shimValid === false) {
      failures.push('Hermes plugin shim (__init__.py) is invalid.')
    }
  }

  const handshake = sessionRun?.pluginHandshake ?? null
  if (!handshake) {
    missingEvidence.push('Missing plugin handshake evidence from Hermes interactive terminal session.')
  } else {
    if (handshake.loaded !== true) {
      failures.push('Hermes plugin handshake reports loaded !== true.')
    }
    if (handshake.sourceKind !== HERMES_ENTRY_POINT.adapterSourceKind) {
      failures.push(`Expected plugin sourceKind "${HERMES_ENTRY_POINT.adapterSourceKind}", observed "${handshake.sourceKind ?? 'missing'}".`)
    }
    const blindSpots = Array.isArray(handshake.blindSpots) ? handshake.blindSpots : []
    if (!blindSpots.includes('approval_state')) {
      failures.push('Hermes plugin handshake missing declared blind_spot "approval_state".')
    }
    if (handshake.processShared === true) {
      failures.push('Hermes interactive terminal plugin must report non-shared terminal process (process.shared === false).')
    }
  }

  const monitorPhases = Array.isArray(monitorObs?.phases) ? monitorObs.phases : []
  if (monitorPhases.length > 0) {
    const anyWrongSource = monitorPhases.find(
      p => p?.sourceKind && p.sourceKind !== HERMES_ENTRY_POINT.adapterSourceKind && p.sourceKind !== HERMES_ENTRY_POINT.entryPointId,
    )
    if (anyWrongSource) {
      failures.push(`Monitor observed unexpected sourceKind "${anyWrongSource.sourceKind}" instead of Hermes plugin.`)
    }
  }

  return {
    passed: failures.length === 0 && missingEvidence.length === 0,
    failures,
    missingEvidence,
  }
}

function verifyLifecyclePhases(sessionRun, monitorObs, uiObs) {
  const failures = []
  const missingEvidence = []
  const requiredPhases = [
    { phase: 'create', monitorState: 'idle', uiStatus: 'idle' },
    { phase: 'work', monitorState: 'working', uiStatus: 'working' },
    { phase: 'finish', monitorState: 'finished', uiStatus: 'pending_review' },
  ]

  for (const expected of requiredPhases) {
    const sig = findPhase(sessionRun?.signals, expected.phase)
    const mon = findPhase(monitorObs?.phases, expected.phase)
    const ui = findPhase(uiObs?.phases, expected.phase)

    if (!sig) missingEvidence.push(`Missing tool signal for lifecycle phase "${expected.phase}".`)
    if (!mon) missingEvidence.push(`Missing monitor observation for lifecycle phase "${expected.phase}".`)
    if (!ui) missingEvidence.push(`Missing UI observation for lifecycle phase "${expected.phase}".`)

    if (mon && mon.state !== expected.monitorState) {
      failures.push(`Phase "${expected.phase}": monitor state "${mon.state}" != expected "${expected.monitorState}".`)
    }
    if (ui) {
      if (ui.visible !== true) {
        failures.push(`Phase "${expected.phase}": UI session was not visible.`)
      }
      if (ui.status !== expected.uiStatus) {
        failures.push(`Phase "${expected.phase}": UI status "${ui.status}" != expected "${expected.uiStatus}".`)
      }
    }
  }

  return {
    passed: failures.length === 0 && missingEvidence.length === 0,
    failures,
    missingEvidence,
  }
}

function verifyCancelPhases(sessionRun, monitorObs, uiObs) {
  const failures = []
  const missingEvidence = []

  const workSig = findPhase(sessionRun?.signals, 'work')
  const cancelSig = findPhase(sessionRun?.signals, 'cancel')
  const workMon = findPhase(monitorObs?.phases, 'work')
  const cancelMon = findPhase(monitorObs?.phases, 'cancel')
  const workUi = findPhase(uiObs?.phases, 'work')
  const cancelUi = findPhase(uiObs?.phases, 'cancel')

  if (!workSig || !cancelSig) missingEvidence.push('Missing work/cancel tool signals for cancel lifecycle.')
  if (!workMon || !cancelMon) missingEvidence.push('Missing work/cancel monitor observations for cancel lifecycle.')
  if (!workUi || !cancelUi) missingEvidence.push('Missing work/cancel UI observations for cancel lifecycle.')

  if (workMon && workMon.state !== 'working') {
    failures.push(`Cancel work phase: monitor state "${workMon.state}" != expected "working".`)
  }
  if (cancelMon) {
    if (cancelMon.state !== 'idle') {
      failures.push(`Cancel terminal phase: monitor state "${cancelMon.state}" != expected "idle".`)
    }
    if (cancelMon.reason && cancelMon.reason !== 'user_interrupted' && cancelMon.reason !== 'cancelled') {
      failures.push(`Cancel terminal phase: monitor reason "${cancelMon.reason}" does not indicate cancellation/interrupt.`)
    }
  }
  if (cancelUi) {
    if (cancelUi.visible !== true) {
      failures.push('Cancel terminal phase: UI session was not visible.')
    }
    if (cancelUi.status === 'pending_review') {
      failures.push('Cancelled turn must not enter pending_review.')
    } else if (cancelUi.status !== 'cancelled' && cancelUi.status !== 'idle') {
      failures.push(`Cancel terminal phase: UI status "${cancelUi.status}" != expected "cancelled".`)
    }
    if (Number.isFinite(cancelUi.notificationDelta) && cancelUi.notificationDelta > 0) {
      failures.push(`Cancelled turn emitted unexpected notificationDelta=${cancelUi.notificationDelta}.`)
    }
  }

  return {
    passed: failures.length === 0 && missingEvidence.length === 0,
    failures,
    missingEvidence,
  }
}

function verifyExitRestartRecoveryPhases(sessionRun, monitorObs, uiObs) {
  const failures = []
  const missingEvidence = []

  const phases = [
    'completed_before_disconnect',
    'disconnect_after_finish',
    'reconnect_sync',
    'mid_turn_loss',
    'recovered_finish',
  ]
  for (const name of phases) {
    if (!findPhase(sessionRun?.signals, name)) missingEvidence.push(`Missing tool signal for recovery phase "${name}".`)
    if (!findPhase(monitorObs?.phases, name)) missingEvidence.push(`Missing monitor observation for recovery phase "${name}".`)
    if (!findPhase(uiObs?.phases, name)) missingEvidence.push(`Missing UI observation for recovery phase "${name}".`)
  }

  const disAfterFinishMon = findPhase(monitorObs?.phases, 'disconnect_after_finish')
  const disAfterFinishUi = findPhase(uiObs?.phases, 'disconnect_after_finish')
  if (disAfterFinishMon && disAfterFinishMon.state !== 'finished') {
    failures.push(`Post-completion disconnect must preserve confirmed finished state, got "${disAfterFinishMon.state}".`)
  }
  if (disAfterFinishUi && (disAfterFinishUi.status !== 'pending_review' || disAfterFinishUi.preservedConfirmedResult === false)) {
    failures.push(`Post-completion disconnect failed to preserve confirmed UI result (status="${disAfterFinishUi.status}").`)
  }

  const reconnectMon = findPhase(monitorObs?.phases, 'reconnect_sync')
  const reconnectUi = findPhase(uiObs?.phases, 'reconnect_sync')
  if (reconnectMon && reconnectMon.state !== 'finished') {
    failures.push(`Reconnect sync after confirmed completion expected "finished", got "${reconnectMon.state}".`)
  }
  if (reconnectUi && Number.isFinite(reconnectUi.notificationDelta) && reconnectUi.notificationDelta !== 0) {
    failures.push(`Reconnect sync duplicated completion reminder (notificationDelta=${reconnectUi.notificationDelta}).`)
  }

  const midTurnMon = findPhase(monitorObs?.phases, 'mid_turn_loss')
  const midTurnUi = findPhase(uiObs?.phases, 'mid_turn_loss')
  if (midTurnMon) {
    if (midTurnMon.state !== 'stale') {
      failures.push(`Mid-turn monitoring loss must transition to "stale" without guessing completion/approval, got "${midTurnMon.state}".`)
    }
    if (Array.isArray(midTurnMon.pendingBlockers) && midTurnMon.pendingBlockers.length > 0) {
      failures.push('Mid-turn monitoring loss must not fabricate pending blockers.')
    }
  }
  if (midTurnUi && midTurnUi.status !== 'stale') {
    failures.push(`Mid-turn monitoring loss UI status must be "stale", got "${midTurnUi.status}".`)
  }

  const recoveredMon = findPhase(monitorObs?.phases, 'recovered_finish')
  const recoveredUi = findPhase(uiObs?.phases, 'recovered_finish')
  if (recoveredMon && recoveredMon.state !== 'finished') {
    failures.push(`Recovered turn monitor state expected "finished", got "${recoveredMon.state}".`)
  }
  if (recoveredUi && (recoveredUi.visible !== true || recoveredUi.status !== 'pending_review')) {
    failures.push(`Recovered turn UI status expected visible "pending_review", got "${recoveredUi.status}".`)
  }

  return {
    passed: failures.length === 0 && missingEvidence.length === 0,
    failures,
    missingEvidence,
  }
}

function verifySafeErrorPhases(sessionRun, monitorObs, uiObs) {
  const failures = []
  const missingEvidence = []

  const workSig = findPhase(sessionRun?.signals, 'work')
  const errSig = findPhase(sessionRun?.signals, 'error')
  const workMon = findPhase(monitorObs?.phases, 'work')
  const errMon = findPhase(monitorObs?.phases, 'error')
  const workUi = findPhase(uiObs?.phases, 'work')
  const errUi = findPhase(uiObs?.phases, 'error')

  if (!workSig || !errSig) missingEvidence.push('Missing work/error tool signals for safe_error.')
  if (!workMon || !errMon) missingEvidence.push('Missing work/error monitor observations for safe_error.')
  if (!workUi || !errUi) missingEvidence.push('Missing work/error UI observations for safe_error.')

  if (workMon && workMon.state !== 'working') {
    failures.push(`Safe error work phase: monitor state "${workMon.state}" != expected "working".`)
  }
  if (errMon && errMon.state !== 'error') {
    failures.push(`Safe error phase: monitor state "${errMon.state}" != expected "error".`)
  }
  if (errUi && (errUi.visible !== true || errUi.status !== 'error')) {
    failures.push(`Safe error phase: UI status expected visible "error", got "${errUi.status}".`)
  }

  return {
    passed: failures.length === 0 && missingEvidence.length === 0,
    failures,
    missingEvidence,
  }
}

function blockerMatchesId(blocker, expectedId) {
  if (!blocker || typeof blocker !== 'object') return false
  const id = blocker.blocker_id ?? blocker.blockerId ?? blocker.id ?? null
  return expectedId ? id === expectedId : Boolean(id)
}

function isClarifyBlocker(blocker) {
  if (!blocker || typeof blocker !== 'object') return false
  const kind = blocker.kind ?? blocker.blockerKind ?? null
  const toolName = blocker.tool_name ?? blocker.toolName ?? null
  return kind === 'user_question' || toolName === 'clarify'
}

function verifyClarifyPhases(sessionRun, monitorObs, uiObs) {
  const failures = []
  const missingEvidence = []
  const requiredPhases = ['work', 'clarify_raised', 'clarify_answered', 'finish']

  for (const name of requiredPhases) {
    if (!findPhase(sessionRun?.signals, name)) missingEvidence.push(`Missing tool signal for clarify phase "${name}".`)
    if (!findPhase(monitorObs?.phases, name)) missingEvidence.push(`Missing monitor observation for clarify phase "${name}".`)
    if (!findPhase(uiObs?.phases, name)) missingEvidence.push(`Missing UI observation for clarify phase "${name}".`)
  }

  const workMon = findPhase(monitorObs?.phases, 'work')
  const workUi = findPhase(uiObs?.phases, 'work')
  if (workMon && workMon.state !== 'working') {
    failures.push(`Clarify work phase: monitor state "${workMon.state}" != expected "working".`)
  }
  if (workUi && (workUi.visible !== true || workUi.status !== 'working')) {
    failures.push(`Clarify work phase: UI status expected visible "working", got "${workUi.status}".`)
  }

  const raisedSig = findPhase(sessionRun?.signals, 'clarify_raised')
  const raisedMon = findPhase(monitorObs?.phases, 'clarify_raised')
  const raisedUi = findPhase(uiObs?.phases, 'clarify_raised')
  const raisedBlockerId = nonEmptyString(raisedSig?.blockerId ?? raisedSig?.blocker_id)

  if (raisedSig) {
    if (raisedSig.eventType && raisedSig.eventType !== 'hitl.requested') {
      failures.push(`Clarify raised signal expected eventType "hitl.requested", got "${raisedSig.eventType}".`)
    }
    if (raisedSig.toolName && raisedSig.toolName !== 'clarify') {
      failures.push(`Clarify raised signal expected toolName "clarify", got "${raisedSig.toolName}".`)
    }
    if (raisedSig.blockerKind && raisedSig.blockerKind !== 'user_question') {
      failures.push(`Clarify raised signal expected blockerKind "user_question", got "${raisedSig.blockerKind}".`)
    }
  }
  if (raisedMon) {
    if (raisedMon.state !== 'waiting_input') {
      failures.push(`Clarify raised phase: monitor state "${raisedMon.state}" != expected "waiting_input".`)
    }
    const blockers = Array.isArray(raisedMon.pendingBlockers) ? raisedMon.pendingBlockers : []
    const matchingBlocker = blockers.find(b =>
      isClarifyBlocker(b) && (!raisedBlockerId || blockerMatchesId(b, raisedBlockerId)),
    )
    if (!matchingBlocker) {
      failures.push('Clarify raised phase: monitor missing pending user_question/clarify blocker.')
    }
  }
  if (raisedUi) {
    if (raisedUi.visible !== true) {
      failures.push('Clarify raised phase: UI session was not visible.')
    }
    if (raisedUi.status !== 'waiting_input') {
      failures.push(`Clarify raised phase: UI status "${raisedUi.status}" != expected "waiting_input".`)
    }
    if (raisedUi.inAttentionQueue === false) {
      failures.push('Clarify raised phase: session waiting for clarify answer must enter Attention Queue.')
    }
  }

  const answeredSig = findPhase(sessionRun?.signals, 'clarify_answered')
  const answeredMon = findPhase(monitorObs?.phases, 'clarify_answered')
  const answeredUi = findPhase(uiObs?.phases, 'clarify_answered')

  if (answeredSig) {
    if (answeredSig.eventType && answeredSig.eventType !== 'hitl.resolved') {
      failures.push(`Clarify answered signal expected eventType "hitl.resolved", got "${answeredSig.eventType}".`)
    }
    const answeredBlockerId = nonEmptyString(answeredSig.blockerId ?? answeredSig.blocker_id)
    if (raisedBlockerId && answeredBlockerId && answeredBlockerId !== raisedBlockerId) {
      failures.push(`Clarify answered blockerId "${answeredBlockerId}" != raised blockerId "${raisedBlockerId}".`)
    }
  }
  if (answeredMon) {
    if (answeredMon.state !== 'working') {
      failures.push(`Clarify answered phase: monitor stuck in "${answeredMon.state}" instead of restoring "working".`)
    }
    const remainingBlockers = Array.isArray(answeredMon.pendingBlockers) ? answeredMon.pendingBlockers : []
    const stillPending = remainingBlockers.some(b =>
      raisedBlockerId ? blockerMatchesId(b, raisedBlockerId) : isClarifyBlocker(b),
    )
    if (stillPending) {
      failures.push('Clarify answered phase: answered clarify blocker was not cleared from monitor pendingBlockers.')
    }
  }
  if (answeredUi) {
    if (answeredUi.visible !== true) {
      failures.push('Clarify answered phase: UI session was not visible.')
    }
    if (answeredUi.status !== 'working') {
      failures.push(`Clarify answered phase: UI stuck in "${answeredUi.status}" instead of restoring "working".`)
    }
    if (answeredUi.inAttentionQueue === true) {
      failures.push('Clarify answered phase: answered session remained in Attention Queue.')
    }
  }

  const finishMon = findPhase(monitorObs?.phases, 'finish')
  const finishUi = findPhase(uiObs?.phases, 'finish')
  if (finishMon) {
    if (finishMon.state !== 'finished') {
      failures.push(`Clarify finish phase: monitor state "${finishMon.state}" != expected "finished".`)
    }
    if (Array.isArray(finishMon.pendingBlockers) && finishMon.pendingBlockers.length > 0) {
      failures.push('Clarify finish phase: monitor still holds pending blockers after turn completion.')
    }
  }
  if (finishUi && (finishUi.visible !== true || finishUi.status !== 'pending_review')) {
    failures.push(`Clarify finish phase: UI status expected visible "pending_review", got "${finishUi.status}".`)
  }

  return {
    passed: failures.length === 0 && missingEvidence.length === 0,
    failures,
    missingEvidence,
  }
}

function verifyLongWaitNoGuessPhases(sessionRun, monitorObs, uiObs) {
  const failures = []
  const missingEvidence = []
  const requiredPhases = ['work', 'long_wait', 'finish']

  for (const name of requiredPhases) {
    if (!findPhase(sessionRun?.signals, name)) missingEvidence.push(`Missing tool signal for long_wait_no_guess phase "${name}".`)
    if (!findPhase(monitorObs?.phases, name)) missingEvidence.push(`Missing monitor observation for long_wait_no_guess phase "${name}".`)
    if (!findPhase(uiObs?.phases, name)) missingEvidence.push(`Missing UI observation for long_wait_no_guess phase "${name}".`)
  }

  const workMon = findPhase(monitorObs?.phases, 'work')
  const workUi = findPhase(uiObs?.phases, 'work')
  if (workMon && workMon.state !== 'working') {
    failures.push(`Long wait work phase: monitor state "${workMon.state}" != expected "working".`)
  }
  if (workUi && (workUi.visible !== true || workUi.status !== 'working')) {
    failures.push(`Long wait work phase: UI status expected visible "working", got "${workUi.status}".`)
  }

  const waitSig = findPhase(sessionRun?.signals, 'long_wait')
  const waitMon = findPhase(monitorObs?.phases, 'long_wait')
  const waitUi = findPhase(uiObs?.phases, 'long_wait')

  if (waitSig) {
    if (waitSig.observableApprovalSignal === true || waitSig.eventType === 'hitl.requested') {
      failures.push('Long wait no-guess check requires absence of any observable approval signal.')
    }
  }
  if (waitMon) {
    if (waitMon.state !== 'working') {
      failures.push(`Long wait without observable approval signal must keep monitor state "working" (no approval guessing), got "${waitMon.state}".`)
    }
    const blindSpots = Array.isArray(waitMon.blindSpots) ? waitMon.blindSpots : []
    if (!blindSpots.includes('approval_state')) {
      failures.push('Long wait monitor observation missing declared blind_spot "approval_state".')
    }
    if (Array.isArray(waitMon.pendingBlockers) && waitMon.pendingBlockers.length > 0) {
      failures.push('Long wait without observable approval signal must not fabricate pending blockers.')
    }
  }
  if (waitUi) {
    if (waitUi.visible !== true) {
      failures.push('Long wait phase: UI session was not visible.')
    }
    if (waitUi.status !== 'working') {
      failures.push(`Long wait without observable approval signal must keep UI status "working" (no approval guessing), got "${waitUi.status}".`)
    }
    if (waitUi.inAttentionQueue === true) {
      failures.push('Long wait without observable approval signal must not insert session into Attention Queue.')
    }
  }

  const finishMon = findPhase(monitorObs?.phases, 'finish')
  const finishUi = findPhase(uiObs?.phases, 'finish')
  if (finishMon && finishMon.state !== 'finished') {
    failures.push(`Long wait finish phase: monitor state "${finishMon.state}" != expected "finished".`)
  }
  if (finishUi && (finishUi.visible !== true || finishUi.status !== 'pending_review')) {
    failures.push(`Long wait finish phase: UI status expected visible "pending_review", got "${finishUi.status}".`)
  }

  return {
    passed: failures.length === 0 && missingEvidence.length === 0,
    failures,
    missingEvidence,
  }
}

function verifySubagentDelegationPhases(sessionRun, monitorObs, uiObs) {
  const failures = []
  const missingEvidence = []
  const requiredPhases = ['subagent_spawned', 'subagent_blocked', 'subagent_returned', 'finish']

  for (const name of requiredPhases) {
    if (!findPhase(sessionRun?.signals, name)) missingEvidence.push(`Missing tool signal for subagent_delegation phase "${name}".`)
    if (!findPhase(monitorObs?.phases, name)) missingEvidence.push(`Missing monitor observation for subagent_delegation phase "${name}".`)
    if (!findPhase(uiObs?.phases, name)) missingEvidence.push(`Missing UI observation for subagent_delegation phase "${name}".`)
  }

  const owningSessionId = nonEmptyString(sessionRun?.sessionId)
  const spawnSig = findPhase(sessionRun?.signals, 'subagent_spawned')
  const blockedSig = findPhase(sessionRun?.signals, 'subagent_blocked')
  const returnedSig = findPhase(sessionRun?.signals, 'subagent_returned')

  const spawnMon = findPhase(monitorObs?.phases, 'subagent_spawned')
  const blockedMon = findPhase(monitorObs?.phases, 'subagent_blocked')
  const returnedMon = findPhase(monitorObs?.phases, 'subagent_returned')
  const finishMon = findPhase(monitorObs?.phases, 'finish')

  const spawnUi = findPhase(uiObs?.phases, 'subagent_spawned')
  const blockedUi = findPhase(uiObs?.phases, 'subagent_blocked')
  const returnedUi = findPhase(uiObs?.phases, 'subagent_returned')
  const finishUi = findPhase(uiObs?.phases, 'finish')

  const subagentSessionId = nonEmptyString(
    spawnSig?.subagentSessionId ?? blockedSig?.subagentSessionId ?? spawnMon?.subagentSessionId,
  )
  if (!subagentSessionId) {
    missingEvidence.push('Missing subagentSessionId in subagent_delegation evidence.')
  } else if (owningSessionId && subagentSessionId === owningSessionId) {
    failures.push('Subagent sessionId must be distinct from owning parent sessionId.')
  }

  if (spawnSig) {
    const sigParent = nonEmptyString(spawnSig.parentSessionId ?? spawnSig.parentInstanceId)
    if (owningSessionId && sigParent && sigParent !== owningSessionId) {
      failures.push(`Subagent signal parentSessionId "${sigParent}" does not match owning session "${owningSessionId}".`)
    }
    if (spawnSig.role && spawnSig.role !== 'subagent') {
      failures.push(`Subagent signal role expected "subagent", got "${spawnSig.role}".`)
    }
    if (spawnSig.linkConfidence && spawnSig.linkConfidence !== 'explicit') {
      failures.push(`Subagent topology linkConfidence expected "explicit", got "${spawnSig.linkConfidence}".`)
    }
  }

  if (spawnMon) {
    const monParent = nonEmptyString(spawnMon.parentInstanceId ?? spawnMon.parentSessionId)
    if (owningSessionId && monParent && monParent !== owningSessionId) {
      failures.push(`Monitor subagent parentInstanceId "${monParent}" does not match owning session "${owningSessionId}".`)
    }
    if (spawnMon.state !== 'working') {
      failures.push(`Subagent spawned phase: monitor state "${spawnMon.state}" != expected "working".`)
    }
  }

  for (const [phaseName, uiPhase] of [
    ['subagent_spawned', spawnUi],
    ['subagent_blocked', blockedUi],
    ['subagent_returned', returnedUi],
    ['finish', finishUi],
  ]) {
    if (!uiPhase) continue
    if (subagentSessionId && Array.isArray(uiPhase.visibleSessionIds) && uiPhase.visibleSessionIds.includes(subagentSessionId)) {
      failures.push(`Phase "${phaseName}": subagent "${subagentSessionId}" appeared as an independent top-level UI session.`)
    }
    if (Number.isFinite(uiPhase.independentSubagentCardCount) && uiPhase.independentSubagentCardCount > 0) {
      failures.push(`Phase "${phaseName}": UI displayed ${uiPhase.independentSubagentCardCount} independent subagent card(s).`)
    }
  }

  if (blockedSig && owningSessionId) {
    const sigParent = nonEmptyString(blockedSig.parentSessionId ?? blockedSig.parentInstanceId)
    if (sigParent && sigParent !== owningSessionId) {
      failures.push(`Blocked subagent parentSessionId "${sigParent}" does not match owning session "${owningSessionId}".`)
    }
  }
  if (blockedMon) {
    if (blockedMon.state !== 'waiting_input') {
      failures.push(`Subagent blocked phase: owning session monitor state "${blockedMon.state}" != expected "waiting_input".`)
    }
    if (Array.isArray(blockedMon.peerSessions)) {
      for (const peer of blockedMon.peerSessions) {
        if (!peer || peer.sessionId === owningSessionId) continue
        if (peer.expectedState && peer.state !== peer.expectedState) {
          failures.push(`Subagent blocking leaked to unrelated peer session "${peer.sessionId}" in monitor (state="${peer.state}", expected "${peer.expectedState}").`)
        }
      }
    }
  }
  if (blockedUi) {
    if (blockedUi.visible !== true) {
      failures.push('Subagent blocked phase: owning UI session was not visible.')
    }
    if (blockedUi.status !== 'waiting_input') {
      failures.push(`Subagent blocked phase: owning UI status "${blockedUi.status}" != expected "waiting_input".`)
    }
    if (Array.isArray(blockedUi.peerSessions)) {
      for (const peer of blockedUi.peerSessions) {
        if (!peer || peer.sessionId === owningSessionId) continue
        if (peer.affectedBySubagent === true) {
          failures.push(`Subagent blocking affected unrelated peer UI session "${peer.sessionId}".`)
        }
        if (peer.expectedStatus && peer.status !== peer.expectedStatus) {
          failures.push(`Subagent blocking altered unrelated peer UI session "${peer.sessionId}" status to "${peer.status}" (expected "${peer.expectedStatus}").`)
        }
      }
    }
  }

  if (returnedSig && owningSessionId) {
    const sigParent = nonEmptyString(returnedSig.parentSessionId ?? returnedSig.parentInstanceId)
    if (sigParent && sigParent !== owningSessionId) {
      failures.push(`Returned subagent parentSessionId "${sigParent}" does not match owning session "${owningSessionId}".`)
    }
  }
  if (returnedMon) {
    if (returnedMon.state !== 'working') {
      failures.push(`Subagent returned phase: owning monitor state "${returnedMon.state}" != expected "working" (subagent completion must not prematurely finish parent).`)
    }
    if (returnedMon.subagentActive === true) {
      failures.push('Subagent returned phase: monitor still reports subagentActive === true.')
    }
  }
  if (returnedUi) {
    if (returnedUi.visible !== true) {
      failures.push('Subagent returned phase: owning UI session was not visible.')
    }
    if (returnedUi.status === 'pending_review') {
      failures.push('Subagent return must not mark owning session pending_review prematurely.')
    } else if (returnedUi.status !== 'working') {
      failures.push(`Subagent returned phase: owning UI status "${returnedUi.status}" != expected "working".`)
    }
    if (Number.isFinite(returnedUi.notificationDelta) && returnedUi.notificationDelta > 0) {
      failures.push(`Subagent return emitted unexpected completion reminder (notificationDelta=${returnedUi.notificationDelta}).`)
    }
    if (returnedUi.independentCompletionReminder === true) {
      failures.push('Subagent return produced an independent completion reminder.')
    }
  }

  if (finishMon && finishMon.state !== 'finished') {
    failures.push(`Subagent delegation finish phase: owning monitor state "${finishMon.state}" != expected "finished".`)
  }
  if (finishUi && (finishUi.visible !== true || finishUi.status !== 'pending_review')) {
    failures.push(`Subagent delegation finish phase: owning UI status expected visible "pending_review", got "${finishUi.status}".`)
  }

  return {
    passed: failures.length === 0 && missingEvidence.length === 0,
    failures,
    missingEvidence,
  }
}

function normalizeExcludedKind(kind) {
  const raw = nonEmptyString(kind)?.toLowerCase() ?? ''
  if (raw === 'cron' || raw === 'scheduled') return 'cron'
  if (raw === 'non_interactive' || raw === 'non-interactive' || raw === 'oneshot' || raw === 'query' || raw === 'gateway') {
    return 'non_interactive'
  }
  return raw
}

function verifyNonInteractiveExclusionPhases(sessionRun, monitorObs, uiObs) {
  const failures = []
  const missingEvidence = []

  for (const name of ['work', 'finish']) {
    if (!findPhase(sessionRun?.signals, name)) missingEvidence.push(`Missing tool signal for non_interactive_exclusion phase "${name}".`)
    if (!findPhase(monitorObs?.phases, name)) missingEvidence.push(`Missing monitor observation for non_interactive_exclusion phase "${name}".`)
    if (!findPhase(uiObs?.phases, name)) missingEvidence.push(`Missing UI observation for non_interactive_exclusion phase "${name}".`)
  }

  const invocations = Array.isArray(sessionRun?.nonInteractiveInvocations)
    ? sessionRun.nonInteractiveInvocations
    : []
  if (invocations.length === 0) {
    missingEvidence.push('Missing nonInteractiveInvocations evidence covering cron and non-interactive Hermes calls.')
  } else {
    const kinds = new Set(invocations.map(inv => normalizeExcludedKind(inv?.kind)))
    if (!kinds.has('cron')) {
      missingEvidence.push('Missing cron invocation evidence in nonInteractiveInvocations.')
    }
    if (!kinds.has('non_interactive')) {
      missingEvidence.push('Missing non-interactive invocation evidence in nonInteractiveInvocations.')
    }
  }

  const observedSessionIds = Array.isArray(monitorObs?.observedSessionIds) ? monitorObs.observedSessionIds : null
  const visibleSessionIds = Array.isArray(uiObs?.visibleSessionIds) ? uiObs.visibleSessionIds : null
  if (!observedSessionIds) {
    missingEvidence.push('Missing monitor observedSessionIds snapshot to verify cron/non-interactive exclusion.')
  }
  if (!visibleSessionIds) {
    missingEvidence.push('Missing UI visibleSessionIds snapshot to verify cron/non-interactive exclusion.')
  }

  const workMon = findPhase(monitorObs?.phases, 'work')
  const finishMon = findPhase(monitorObs?.phases, 'finish')
  const workUi = findPhase(uiObs?.phases, 'work')
  const finishUi = findPhase(uiObs?.phases, 'finish')

  if (workMon && workMon.state !== 'working') {
    failures.push(`Non-interactive exclusion work phase: interactive monitor state "${workMon.state}" != expected "working".`)
  }
  if (finishMon && finishMon.state !== 'finished') {
    failures.push(`Non-interactive exclusion finish phase: interactive monitor state "${finishMon.state}" != expected "finished".`)
  }
  if (workUi && (workUi.visible !== true || workUi.status !== 'working')) {
    failures.push(`Non-interactive exclusion work phase: interactive UI status expected visible "working", got "${workUi.status}".`)
  }
  if (finishUi && (finishUi.visible !== true || finishUi.status !== 'pending_review')) {
    failures.push(`Non-interactive exclusion finish phase: interactive UI status expected visible "pending_review", got "${finishUi.status}".`)
  }

  for (const inv of invocations) {
    const excludedId = nonEmptyString(inv?.sessionId)
    if (!excludedId) {
      missingEvidence.push(`Non-interactive invocation (${inv?.kind ?? 'unknown'}) missing sessionId.`)
      continue
    }
    if (observedSessionIds && observedSessionIds.includes(excludedId)) {
      failures.push(`Excluded ${inv?.kind ?? 'non_interactive'} invocation "${excludedId}" leaked into monitor observed sessions.`)
    }
    if (visibleSessionIds && visibleSessionIds.includes(excludedId)) {
      failures.push(`Excluded ${inv?.kind ?? 'non_interactive'} invocation "${excludedId}" leaked into UI visible user sessions.`)
    }
  }

  if (Number.isFinite(uiObs?.excludedNotificationDelta) && uiObs.excludedNotificationDelta > 0) {
    failures.push(`Excluded cron/non-interactive invocation emitted UI notificationDelta=${uiObs.excludedNotificationDelta}.`)
  }
  if (Number.isFinite(monitorObs?.excludedSessionCount) && monitorObs.excludedSessionCount > 0) {
    failures.push(`Monitor counted ${monitorObs.excludedSessionCount} excluded cron/non-interactive session(s).`)
  }

  return {
    passed: failures.length === 0 && missingEvidence.length === 0,
    failures,
    missingEvidence,
  }
}

function sanitizeOutputPayload(payload, { cwd = REPO_ROOT, homeDir = homedir() } = {}) {
  return sanitizeAcceptanceReport(payload, { cwd, homeDir })
}

export function createHermesAcceptanceDriver(options = {}) {
  const probeEnvironment = options.probeEnvironment ?? defaultProbeEnvironment
  const runInteractiveSession = options.runInteractiveSession ?? null
  const observeMonitor = options.observeMonitor ?? null
  const observeUI = options.observeUI ?? null
  const homeDir = options.homeDir ?? homedir()
  const cwd = options.cwd ?? REPO_ROOT
  const env = options.env ?? process.env
  const exec = options.exec ?? defaultExec

  return async function hermesAcceptanceDriver({
    task,
    instance = null,
    projectDir,
    profileDir,
    registerChildPid = () => {},
    registerTempPath = () => {},
    signal = null,
  }) {
    if (signal?.aborted) {
      throw signal.reason ?? new Error('aborted')
    }

    const taskStartedAtMs = Date.now()
    const taskKind = nonEmptyString(task?.taskKind) ?? 'lifecycle'
    const correlationEntryKind = resolveCorrelationEntryKind(task?.entryKind)
    const ownedTempPaths = new Set()
    const ownedPids = new Set()
    const cleanupSummary = {
      ok: true,
      removedPaths: [],
      terminatedPids: [],
      leftoverPaths: [],
      leftoverPids: [],
    }

    let runScratchDir = null

    const trackTempPath = targetPath => {
      if (!targetPath) return
      const resolved = resolve(targetPath)
      const scopedRoots = [
        runScratchDir ? resolve(runScratchDir) : null,
        profileDir ? resolve(profileDir) : null,
        projectDir ? resolve(projectDir) : null,
      ].filter(Boolean)
      const isRunScratchDir = runScratchDir && resolved === resolve(runScratchDir)
      if (isRunScratchDir || scopedRoots.some(root => isPathStrictlyInsideDir(resolved, root))) {
        ownedTempPaths.add(resolved)
        registerTempPath(resolved)
      }
    }

    const trackPid = pid => {
      if (Number.isInteger(pid) && pid > 0 && pid !== process.pid) {
        ownedPids.add(pid)
        registerChildPid(pid)
      }
    }

    let cleanupRan = false
    const performScopedCleanup = async () => {
      if (cleanupRan) return cleanupSummary
      cleanupRan = true
      for (const pid of ownedPids) {
        if (isProcessAlive(pid)) {
          const reaped = await reapProcess(pid, 1000)
          if (reaped) cleanupSummary.terminatedPids.push(pid)
          else cleanupSummary.leftoverPids.push(pid)
        }
      }
      for (const tempPath of ownedTempPaths) {
        if (await pathExists(tempPath)) {
          await rm(tempPath, { recursive: true, force: true }).catch(() => {})
          if (await pathExists(tempPath)) cleanupSummary.leftoverPaths.push(tempPath)
          else cleanupSummary.removedPaths.push(tempPath)
        }
      }
      cleanupSummary.ok = cleanupSummary.leftoverPids.length === 0 && cleanupSummary.leftoverPaths.length === 0
      return cleanupSummary
    }

    try {
      if (projectDir) {
        await mkdir(projectDir, { recursive: true })
      }
      if (profileDir) {
        await mkdir(profileDir, { recursive: true })
      }
      const scratchParent = profileDir || tmpdir()
      runScratchDir = await mkdtemp(join(scratchParent, 'hermes-accept-run-'))
      trackTempPath(runScratchDir)

      const envProbe = await probeEnvironment({
        env,
        homeDir,
        instance,
        projectDir,
        profileDir,
        exec,
        task,
      })

      const toolVersion = nonEmptyString(envProbe?.toolVersion)

      if (!envProbe?.available || !envProbe?.authenticated) {
        const reason = sanitizeText(
          envProbe?.reason ?? 'Hermes CLI or account authorization is unavailable.',
          { cwd, homeDir },
        )
        await performScopedCleanup()
        return sanitizeOutputPayload({
          invocations: 0,
          costUsd: 0,
          environmentBlocked: true,
          reportCategory: HERMES_REPORT_CATEGORIES.ENVIRONMENT_BLOCKED,
          entryPoint: HERMES_ENTRY_POINT.entryPointId,
          toolVersion,
          reason,
          checks: {},
          evidence: null,
          cleanup: cleanupSummary,
        }, { cwd, homeDir })
      }

      if (taskKind === 'safe_error' && envProbe?.safeErrorTriggerable === false) {
        const reason = sanitizeText(
          envProbe?.safeErrorReason ?? 'Safe error cannot be triggered non-destructively in this environment.',
          { cwd, homeDir },
        )
        await performScopedCleanup()
        return sanitizeOutputPayload({
          invocations: 0,
          costUsd: 0,
          environmentBlocked: true,
          reportCategory: HERMES_REPORT_CATEGORIES.ENVIRONMENT_BLOCKED,
          entryPoint: HERMES_ENTRY_POINT.entryPointId,
          toolVersion,
          reason,
          checks: {},
          evidence: null,
          cleanup: cleanupSummary,
        }, { cwd, homeDir })
      }

      if (!runInteractiveSession || !observeMonitor || !observeUI) {
        await performScopedCleanup()
        return sanitizeOutputPayload({
          invocations: 0,
          costUsd: 0,
          environmentBlocked: true,
          reportCategory: HERMES_REPORT_CATEGORIES.ENVIRONMENT_BLOCKED,
          entryPoint: HERMES_ENTRY_POINT.entryPointId,
          toolVersion,
          reason: 'Interactive Hermes PTY runner or monitor/UI observer is not configured in this environment.',
          checks: {},
          evidence: null,
          cleanup: cleanupSummary,
        }, { cwd, homeDir })
      }

      const sessionRun = await runInteractiveSession({
        task,
        taskKind,
        instance,
        projectDir,
        profileDir,
        scratchDir: runScratchDir,
        registerChildPid: trackPid,
        registerTempPath: trackTempPath,
        signal,
      })

      if (Array.isArray(sessionRun?.pids)) {
        for (const pid of sessionRun.pids) trackPid(pid)
      }
      if (Number.isInteger(sessionRun?.pid)) {
        trackPid(sessionRun.pid)
      }
      if (Array.isArray(sessionRun?.tempPaths)) {
        for (const tp of sessionRun.tempPaths) trackTempPath(tp)
      }

      const monitorObs = await observeMonitor({
        task,
        taskKind,
        instance,
        projectDir,
        sessionId: sessionRun?.sessionId ?? null,
        turnId: sessionRun?.turnId ?? null,
        signal,
      })

      const uiObs = await observeUI({
        task,
        taskKind,
        instance,
        projectDir,
        sessionId: sessionRun?.sessionId ?? null,
        turnId: sessionRun?.turnId ?? null,
        signal,
      })

      const checks = {}
      checks.pluginLoading = verifyPluginLoading(envProbe, sessionRun, monitorObs)
      switch (taskKind) {
        case 'cancel':
          checks.cancel = verifyCancelPhases(sessionRun, monitorObs, uiObs)
          break
        case 'exit_restart_recovery':
          checks.exitRestartRecovery = verifyExitRestartRecoveryPhases(sessionRun, monitorObs, uiObs)
          break
        case 'safe_error':
          checks.safeError = verifySafeErrorPhases(sessionRun, monitorObs, uiObs)
          break
        case 'clarify':
          checks.clarify = verifyClarifyPhases(sessionRun, monitorObs, uiObs)
          break
        case 'long_wait_no_guess':
          checks.longWaitNoGuess = verifyLongWaitNoGuessPhases(sessionRun, monitorObs, uiObs)
          break
        case 'subagent_delegation':
          checks.subagentDelegation = verifySubagentDelegationPhases(sessionRun, monitorObs, uiObs)
          break
        case 'non_interactive_exclusion':
          checks.nonInteractiveExclusion = verifyNonInteractiveExclusionPhases(sessionRun, monitorObs, uiObs)
          break
        case 'lifecycle':
        default:
          checks.lifecycle = verifyLifecyclePhases(sessionRun, monitorObs, uiObs)
          break
      }

      const allMissing = Object.values(checks).flatMap(c => c.missingEvidence ?? [])
      const allFailures = Object.values(checks).flatMap(c => c.failures ?? [])

      const terminalSignal = Array.isArray(sessionRun?.signals) && sessionRun.signals.length > 0
        ? sessionRun.signals[sessionRun.signals.length - 1]
        : null
      const terminalMonitor = Array.isArray(monitorObs?.phases) && monitorObs.phases.length > 0
        ? monitorObs.phases[monitorObs.phases.length - 1]
        : null
      const terminalUI = Array.isArray(uiObs?.phases) && uiObs.phases.length > 0
        ? uiObs.phases[uiObs.phases.length - 1]
        : null

      const evidence = {
        toolSignal: terminalSignal
          ? {
              harness: HERMES_ENTRY_POINT.harness,
              entryKind: correlationEntryKind,
              sessionId: terminalSignal.sessionId ?? sessionRun?.sessionId ?? null,
              turnId: terminalSignal.turnId ?? sessionRun?.turnId ?? null,
              eventType: terminalSignal.eventType ?? 'turn.ended',
              state: terminalSignal.state ?? 'finished',
              projectPath: terminalSignal.projectPath ?? projectDir,
              timestamp: terminalSignal.timestamp ?? Date.now(),
            }
          : null,
        monitorSession: terminalMonitor
          ? {
              harness: HERMES_ENTRY_POINT.harness,
              sourceKind: correlationEntryKind,
              entryKind: correlationEntryKind,
              adapterSourceKind: terminalMonitor.sourceKind ?? HERMES_ENTRY_POINT.adapterSourceKind,
              sessionId: terminalMonitor.sessionId ?? null,
              turnId: terminalMonitor.turnId ?? null,
              state: terminalMonitor.state ?? null,
              blindSpots: terminalMonitor.blindSpots ?? [],
              projectPath: terminalMonitor.projectPath ?? projectDir,
              observedAt: terminalMonitor.observedAt ?? Date.now(),
            }
          : null,
        uiState: terminalUI
          ? {
              sessionId: terminalUI.sessionId ?? null,
              turnId: terminalUI.turnId ?? null,
              visible: Boolean(terminalUI.visible),
              status: terminalUI.status ?? null,
              cardAppearedOnly: terminalUI.cardAppearedOnly === true,
              observedAt: terminalUI.observedAt ?? Date.now(),
            }
          : null,
        taskResult: sessionRun?.taskResult
          ? {
              sessionId: sessionRun.taskResult.sessionId ?? sessionRun.sessionId ?? null,
              turnId: sessionRun.taskResult.turnId ?? sessionRun.turnId ?? null,
              verified: Boolean(sessionRun.taskResult.verified) && allFailures.length === 0 && allMissing.length === 0,
              outcome: sessionRun.taskResult.outcome ?? null,
              projectPath: sessionRun.taskResult.projectPath ?? projectDir,
              artifacts: Array.isArray(sessionRun.taskResult.artifacts) ? sessionRun.taskResult.artifacts : [],
            }
          : null,
        hermes: {
          entryPoint: HERMES_ENTRY_POINT.entryPointId,
          toolVersion,
          taskKind,
          checks,
        },
      }

      const correlation = correlateTurnEvidence(evidence, {
        harness: HERMES_ENTRY_POINT.harness,
        entryKind: correlationEntryKind,
        expectedMonitorState: task?.expectedMonitorState,
        expectedUiStatus: task?.expectedUiStatus,
        expectedOutcome: task?.expectedOutcome,
        projectDir,
        taskStartedAtMs,
      })

      const hasMissingEvidence = allMissing.length > 0 || correlation.mismatches.some(m =>
        m.code.startsWith('missing_'),
      )
      const hasFunctionalFailure = allFailures.length > 0 || (!correlation.matched && !hasMissingEvidence)

      let reportCategory = HERMES_REPORT_CATEGORIES.PASSED
      if (hasMissingEvidence) {
        reportCategory = HERMES_REPORT_CATEGORIES.MISSING_EVIDENCE
      } else if (hasFunctionalFailure || !correlation.matched) {
        reportCategory = HERMES_REPORT_CATEGORIES.FUNCTIONAL_FAILURE
      }

      const reasons = [
        ...allMissing,
        ...allFailures,
        ...correlation.mismatches.map(m => `${m.code}: ${m.message}`),
      ]

      await performScopedCleanup()
      return sanitizeOutputPayload({
        invocations: Number.isInteger(sessionRun?.invocations) ? sessionRun.invocations : 1,
        costUsd: Number.isFinite(sessionRun?.costUsd) ? sessionRun.costUsd : 0,
        environmentBlocked: false,
        reportCategory,
        entryPoint: HERMES_ENTRY_POINT.entryPointId,
        toolVersion,
        reason: reasons.length > 0 ? reasons.join('; ') : 'All Hermes acceptance checks and 4-way correlation passed.',
        checks,
        correlation,
        evidence,
        cleanup: cleanupSummary,
      }, { cwd, homeDir })
    } finally {
      await performScopedCleanup()
    }
  }
}
