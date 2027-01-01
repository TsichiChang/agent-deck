import { spawn, spawnSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { once } from 'node:events'
import { lstat, mkdir, mkdtemp, readFile, realpath, rm, writeFile } from 'node:fs/promises'
import { createConnection } from 'node:net'
import { homedir, tmpdir } from 'node:os'
import { dirname, join, relative, resolve } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { buildIsolatedAppEnv, verifyReleasePackage } from './release-package-verifier.mjs'
import { sanitizeReport, sanitizeText } from './sanitize.mjs'

export const OUTCOME_STATES = Object.freeze({
  NOT_RUN: 'not_run',
  ENVIRONMENT_BLOCKED: 'environment_blocked',
  FUNCTIONAL_FAILURE: 'functional_failure',
  PASSED: 'passed',
})

export const ACCEPTANCE_EXIT_CODES = Object.freeze({
  PASSED: 0,
  FUNCTIONAL_FAILURE: 1,
  INVALID_USAGE: 2,
  NOT_RUN: 3,
  ENVIRONMENT_BLOCKED: 4,
})

export const SUPPORTED_HARNESSES = Object.freeze([
  'claude',
  'codex',
  'antigravity',
  'pi',
  'dsh-web',
  'dsh-desktop',
  'openclaw',
  'hermes',
])

export const LOCAL_SAFE_HARNESS = 'local-safe'

export const REAL_MODEL_DISALLOWED_ENV_KEY = 'AGENTDECK_DISALLOW_REAL_MODELS'

function isTruthyEnv(value) {
  if (value === undefined || value === null) return false
  const normalized = String(value).trim().toLowerCase()
  return normalized !== '' && normalized !== '0' && normalized !== 'false' && normalized !== 'no'
}

export function evaluateRealModelAuthorization(options = {}, env = process.env) {
  if (!options.explicitReleaseAcceptance) {
    return {
      authorized: false,
      code: 'missing_explicit_entrypoint',
      reason: 'Real model invocation is only permitted through the explicit release-acceptance entrypoint.',
    }
  }

  if (!options.allowRealModels) {
    return {
      authorized: false,
      code: 'missing_real_model_opt_in',
      reason: 'Real model invocation requires explicit opt-in (--allow-real-models / allowRealModels: true).',
    }
  }

  const blockedReasons = []
  if (isTruthyEnv(env[REAL_MODEL_DISALLOWED_ENV_KEY])) {
    blockedReasons.push(`${REAL_MODEL_DISALLOWED_ENV_KEY} is set`)
  }
  if (isTruthyEnv(env.AGENTDECK_ALL_LAYERS)) {
    blockedReasons.push('AGENTDECK_ALL_LAYERS is set')
  }
  if (isTruthyEnv(env.NODE_TEST_CONTEXT)) {
    blockedReasons.push('NODE_TEST_CONTEXT is active')
  }
  if (isTruthyEnv(env.CI) || env.GITHUB_EVENT_NAME === 'pull_request' || env.GITHUB_EVENT_NAME === 'pull_request_target') {
    blockedReasons.push(`CI/PR environment detected (CI=${env.CI ?? ''}, GITHUB_EVENT_NAME=${env.GITHUB_EVENT_NAME ?? ''})`)
  }

  if (blockedReasons.length > 0) {
    return {
      authorized: false,
      code: 'blocked_in_daily_test_or_ci',
      reason: `Real model invocation is strictly prohibited during daily tests, PR checks, or all-layers runs (${blockedReasons.join('; ')}).`,
    }
  }

  return {
    authorized: true,
    code: null,
    reason: null,
  }
}

function nonEmptyString(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  return trimmed.length > 0 ? trimmed : null
}

function resolveTurnId(record) {
  if (!record || typeof record !== 'object') return null
  return nonEmptyString(record.turnId) ?? nonEmptyString(record.runId)
}

function isPathInsideDir(candidatePath, baseDir) {
  if (!candidatePath || !baseDir) return false
  const resolvedBase = resolve(baseDir)
  const resolvedCandidate = resolve(candidatePath)
  if (resolvedCandidate === resolvedBase) return true
  const rel = relative(resolvedBase, resolvedCandidate)
  return rel !== '' && !rel.startsWith('..') && !rel.startsWith('/')
}

function isProcessOnlySignal(record) {
  if (!record || typeof record !== 'object') return false
  if (record.processOnly === true) return true
  const eventType = nonEmptyString(record.eventType)?.toLowerCase() ?? ''
  const state = nonEmptyString(record.state)?.toLowerCase() ?? ''
  if (state === 'process_only' || state === 'process_started') return true
  if (eventType === 'process.started' || eventType === 'process.launched') return true
  return false
}

export function correlateTurnEvidence(evidence = {}, expectation = {}) {
  const mismatches = []
  const toolSignal = evidence?.toolSignal && typeof evidence.toolSignal === 'object' ? evidence.toolSignal : null
  const monitorSession = evidence?.monitorSession && typeof evidence.monitorSession === 'object' ? evidence.monitorSession : null
  const uiState = evidence?.uiState && typeof evidence.uiState === 'object' ? evidence.uiState : null
  const taskResult = evidence?.taskResult && typeof evidence.taskResult === 'object' ? evidence.taskResult : null

  if (!toolSignal) {
    mismatches.push({ code: 'missing_tool_signal', message: 'Missing tool-emitted signal evidence for this turn.' })
  }
  if (!monitorSession) {
    mismatches.push({ code: 'missing_monitor_session', message: 'Missing bundled agent-monitor observed session evidence.' })
  }
  if (!uiState) {
    mismatches.push({ code: 'missing_ui_state', message: 'Missing AgentDeck UI state projection evidence.' })
  }
  if (!taskResult) {
    mismatches.push({ code: 'missing_task_result', message: 'Missing task execution result evidence in temporary project.' })
  }

  const toolSessionId = nonEmptyString(toolSignal?.sessionId)
  const monitorSessionId = nonEmptyString(monitorSession?.sessionId)
  const uiSessionId = nonEmptyString(uiState?.sessionId)
  const resultSessionId = nonEmptyString(taskResult?.sessionId)

  const toolTurnId = resolveTurnId(toolSignal)
  const monitorTurnId = resolveTurnId(monitorSession)
  const uiTurnId = resolveTurnId(uiState)
  const resultTurnId = resolveTurnId(taskResult)

  if (toolSignal && !toolSessionId) {
    mismatches.push({ code: 'missing_session_id', message: 'Tool signal is missing a non-empty sessionId.' })
  }
  if (monitorSession && !monitorSessionId) {
    mismatches.push({ code: 'missing_session_id', message: 'Monitor session is missing a non-empty sessionId.' })
  }
  if (uiState && !uiSessionId) {
    mismatches.push({ code: 'missing_session_id', message: 'UI state is missing a non-empty sessionId.' })
  }

  if (toolSignal && !toolTurnId) {
    mismatches.push({ code: 'missing_turn_id', message: 'Tool signal is missing a non-empty turnId/runId.' })
  }
  if (monitorSession && !monitorTurnId) {
    mismatches.push({ code: 'missing_turn_id', message: 'Monitor session is missing a non-empty turnId/runId.' })
  }
  if (uiState && !uiTurnId) {
    mismatches.push({ code: 'missing_turn_id', message: 'UI state is missing a non-empty turnId/runId.' })
  }

  const canonicalSessionId = toolSessionId ?? monitorSessionId ?? uiSessionId ?? resultSessionId
  if (canonicalSessionId) {
    for (const [label, candidate] of [
      ['monitorSession', monitorSessionId],
      ['uiState', uiSessionId],
      ['taskResult', resultSessionId],
    ]) {
      if (candidate && candidate !== canonicalSessionId) {
        mismatches.push({
          code: 'session_id_mismatch',
          message: `${label}.sessionId (${candidate}) does not match toolSignal.sessionId (${canonicalSessionId}).`,
        })
      }
    }
  }

  const canonicalTurnId = toolTurnId ?? monitorTurnId ?? uiTurnId ?? resultTurnId
  if (canonicalTurnId) {
    for (const [label, candidate] of [
      ['monitorSession', monitorTurnId],
      ['uiState', uiTurnId],
      ['taskResult', resultTurnId],
    ]) {
      if (candidate && candidate !== canonicalTurnId) {
        mismatches.push({
          code: 'turn_id_mismatch',
          message: `${label}.turnId (${candidate}) does not match toolSignal.turnId (${canonicalTurnId}).`,
        })
      }
    }
  }

  if (isProcessOnlySignal(toolSignal) || isProcessOnlySignal(monitorSession)) {
    mismatches.push({
      code: 'process_launch_only',
      message: 'Process launch alone is insufficient; full turn lifecycle signal and monitor session observation are required.',
    })
  }

  if (expectation.harness) {
    if (toolSignal && toolSignal.harness !== expectation.harness) {
      mismatches.push({
        code: 'harness_mismatch',
        message: `toolSignal.harness (${toolSignal.harness}) != expected (${expectation.harness}).`,
      })
    }
    if (monitorSession && monitorSession.harness !== expectation.harness) {
      mismatches.push({
        code: 'harness_mismatch',
        message: `monitorSession.harness (${monitorSession.harness}) != expected (${expectation.harness}).`,
      })
    }
  }

  if (expectation.entryKind) {
    const toolEntry = nonEmptyString(toolSignal?.entryKind)
    const monitorEntry = nonEmptyString(monitorSession?.sourceKind) ?? nonEmptyString(monitorSession?.entryKind)
    if (toolSignal && toolEntry && toolEntry !== expectation.entryKind) {
      mismatches.push({
        code: 'entry_kind_mismatch',
        message: `toolSignal.entryKind (${toolEntry}) != expected (${expectation.entryKind}).`,
      })
    }
    if (monitorSession && (!monitorEntry || monitorEntry !== expectation.entryKind)) {
      mismatches.push({
        code: 'entry_kind_mismatch',
        message: `monitorSession sourceKind/entryKind (${monitorEntry ?? 'missing'}) != expected (${expectation.entryKind}).`,
      })
    }
  }

  if (expectation.expectedMonitorState && monitorSession) {
    if (monitorSession.state !== expectation.expectedMonitorState) {
      mismatches.push({
        code: 'monitor_state_mismatch',
        message: `monitorSession.state (${monitorSession.state}) != expected (${expectation.expectedMonitorState}).`,
      })
    }
  }

  if (uiState) {
    if (uiState.cardAppearedOnly === true) {
      mismatches.push({
        code: 'card_appeared_only',
        message: 'Card appearance alone cannot pass acceptance without verified expected UI state.',
      })
    }
    if (uiState.visible !== true) {
      mismatches.push({
        code: 'ui_not_visible',
        message: 'Expected AgentDeck UI projection to be visible for this session turn.',
      })
    }
    if (expectation.expectedUiStatus && uiState.status !== expectation.expectedUiStatus) {
      mismatches.push({
        code: 'ui_state_mismatch',
        message: `uiState.status (${uiState.status}) != expected (${expectation.expectedUiStatus}).`,
      })
    }
  }

  if (taskResult) {
    if (taskResult.verified !== true) {
      mismatches.push({
        code: 'task_result_unverified',
        message: 'Task result artifact/output verification did not succeed.',
      })
    }
    if (expectation.expectedOutcome && taskResult.outcome !== expectation.expectedOutcome) {
      mismatches.push({
        code: 'task_outcome_mismatch',
        message: `taskResult.outcome (${taskResult.outcome}) != expected (${expectation.expectedOutcome}).`,
      })
    }
  }

  if (expectation.projectDir) {
    for (const [label, pathValue] of [
      ['toolSignal.projectPath', toolSignal?.projectPath],
      ['monitorSession.projectPath', monitorSession?.projectPath],
      ['taskResult.projectPath', taskResult?.projectPath],
    ]) {
      if (pathValue && !isPathInsideDir(pathValue, expectation.projectDir)) {
        mismatches.push({
          code: 'project_path_outside_temp_project',
          message: `${label} (${pathValue}) is outside this run's isolated temporary project directory.`,
        })
      }
    }
    if (Array.isArray(taskResult?.artifacts)) {
      for (const artifactPath of taskResult.artifacts) {
        if (!isPathInsideDir(artifactPath, expectation.projectDir)) {
          mismatches.push({
            code: 'artifact_outside_temp_project',
            message: `Task artifact (${artifactPath}) escapes this run's isolated temporary project directory.`,
          })
        }
      }
    }
  }

  if (Number.isFinite(expectation.taskStartedAtMs)) {
    const startCutoff = expectation.taskStartedAtMs - 1000
    for (const [label, ts] of [
      ['toolSignal.timestamp', toolSignal?.timestamp],
      ['monitorSession.observedAt', monitorSession?.observedAt],
      ['uiState.observedAt', uiState?.observedAt],
    ]) {
      if (Number.isFinite(ts) && ts < startCutoff) {
        mismatches.push({
          code: 'stale_evidence',
          message: `${label} (${ts}) predates this task start (${expectation.taskStartedAtMs}); stale/pre-existing session rejected.`,
        })
      }
    }
  }

  const matched = mismatches.length === 0
  return {
    matched,
    status: matched ? OUTCOME_STATES.PASSED : OUTCOME_STATES.FUNCTIONAL_FAILURE,
    sessionId: canonicalSessionId,
    turnId: canonicalTurnId,
    pillars: {
      toolSignal: Boolean(toolSignal),
      monitorSession: Boolean(monitorSession),
      uiState: Boolean(uiState),
      taskResult: Boolean(taskResult),
    },
    mismatches,
  }
}

export function createBudgetGuard(options = {}) {
  const now = typeof options.now === 'function' ? options.now : () => Date.now()
  const startedAtMs = now()
  const allowedTasks = Array.isArray(options.allowedTasks) ? new Set(options.allowedTasks) : null
  const allowedHarnesses = Array.isArray(options.allowedHarnesses) ? new Set(options.allowedHarnesses) : null
  const maxInvocations = Number.isInteger(options.maxInvocations) && options.maxInvocations >= 0
    ? options.maxInvocations
    : 5
  const maxCostUsd = Number.isFinite(options.maxCostUsd) && options.maxCostUsd >= 0
    ? options.maxCostUsd
    : 1.0
  const maxDurationMs = Number.isFinite(options.maxDurationMs) && options.maxDurationMs > 0
    ? options.maxDurationMs
    : 180000
  const perTaskTimeoutMs = Number.isFinite(options.perTaskTimeoutMs) && options.perTaskTimeoutMs > 0
    ? options.perTaskTimeoutMs
    : 60000
  const signal = options.signal ?? null

  let invocations = 0
  let costUsd = 0

  function getElapsedMs() {
    return Math.max(0, now() - startedAtMs)
  }

  function getRemainingDurationMs() {
    return Math.max(0, maxDurationMs - getElapsedMs())
  }

  function checkBeforeTask(task = {}) {
    if (signal?.aborted) {
      const reasonText = signal.reason instanceof Error
        ? signal.reason.message
        : (signal.reason ? String(signal.reason) : 'Aborted by caller or process signal')
      return {
        allowed: false,
        code: 'manual_abort',
        message: `Execution aborted: ${reasonText}`,
        limit: null,
        observed: null,
      }
    }

    const elapsedMs = getElapsedMs()
    if (elapsedMs >= maxDurationMs) {
      return {
        allowed: false,
        code: 'max_duration_exceeded',
        message: `Total run duration ${elapsedMs}ms reached/exceeded limit ${maxDurationMs}ms.`,
        limit: maxDurationMs,
        observed: elapsedMs,
      }
    }

    const taskKey = task.taskKind ?? task.id
    if (allowedTasks && !allowedTasks.has(task.id) && !allowedTasks.has(taskKey)) {
      return {
        allowed: false,
        code: 'task_out_of_scope',
        message: `Task "${task.id}" is outside allowedTasks [${[...allowedTasks].join(', ')}].`,
        limit: [...allowedTasks],
        observed: task.id,
      }
    }

    if (allowedHarnesses && task.harness && !allowedHarnesses.has(task.harness)) {
      return {
        allowed: false,
        code: 'harness_out_of_scope',
        message: `Harness "${task.harness}" is outside allowedHarnesses [${[...allowedHarnesses].join(', ')}].`,
        limit: [...allowedHarnesses],
        observed: task.harness,
      }
    }

    const plannedInvocations = Number.isInteger(task.plannedInvocations) && task.plannedInvocations > 0
      ? task.plannedInvocations
      : 1
    if (invocations + plannedInvocations > maxInvocations) {
      return {
        allowed: false,
        code: 'max_invocations_exceeded',
        message: `Invocation limit exceeded: current ${invocations} + planned ${plannedInvocations} > maxInvocations ${maxInvocations}.`,
        limit: maxInvocations,
        observed: invocations + plannedInvocations,
      }
    }

    const estimatedCostUsd = Number.isFinite(task.estimatedCostUsd) && task.estimatedCostUsd > 0
      ? task.estimatedCostUsd
      : 0
    if (costUsd + estimatedCostUsd > maxCostUsd + 1e-9) {
      return {
        allowed: false,
        code: 'max_cost_exceeded',
        message: `Cost limit exceeded: spent $${costUsd.toFixed(4)} + estimated $${estimatedCostUsd.toFixed(4)} > maxCostUsd $${maxCostUsd.toFixed(4)}.`,
        limit: maxCostUsd,
        observed: Number((costUsd + estimatedCostUsd).toFixed(6)),
      }
    }

    const effectiveTaskTimeoutMs = Math.min(perTaskTimeoutMs, Math.max(1, getRemainingDurationMs()))
    return {
      allowed: true,
      code: null,
      message: null,
      effectiveTaskTimeoutMs,
    }
  }

  function recordUsage({ invocations: deltaInvocations = 0, costUsd: deltaCostUsd = 0 } = {}) {
    if (Number.isFinite(deltaInvocations) && deltaInvocations > 0) {
      invocations += deltaInvocations
    }
    if (Number.isFinite(deltaCostUsd) && deltaCostUsd > 0) {
      costUsd = Number((costUsd + deltaCostUsd).toFixed(6))
    }

    if (costUsd > maxCostUsd + 1e-9) {
      return {
        exceeded: true,
        code: 'max_cost_exceeded',
        message: `Actual accumulated cost $${costUsd.toFixed(4)} exceeded maxCostUsd $${maxCostUsd.toFixed(4)}.`,
        limit: maxCostUsd,
        observed: costUsd,
      }
    }
    if (invocations > maxInvocations) {
      return {
        exceeded: true,
        code: 'max_invocations_exceeded',
        message: `Actual accumulated invocations ${invocations} exceeded maxInvocations ${maxInvocations}.`,
        limit: maxInvocations,
        observed: invocations,
      }
    }
    if (getElapsedMs() >= maxDurationMs) {
      return {
        exceeded: true,
        code: 'max_duration_exceeded',
        message: `Elapsed duration ${getElapsedMs()}ms exceeded maxDurationMs ${maxDurationMs}ms.`,
        limit: maxDurationMs,
        observed: getElapsedMs(),
      }
    }
    return { exceeded: false, code: null, message: null }
  }

  function snapshot() {
    return {
      limits: {
        allowedTasks: allowedTasks ? [...allowedTasks] : null,
        allowedHarnesses: allowedHarnesses ? [...allowedHarnesses] : null,
        maxInvocations,
        maxCostUsd,
        maxDurationMs,
        perTaskTimeoutMs,
      },
      usage: {
        invocations,
        costUsd,
        durationMs: getElapsedMs(),
      },
    }
  }

  return {
    checkBeforeTask,
    recordUsage,
    getElapsedMs,
    getRemainingDurationMs,
    snapshot,
  }
}

const REDACTED_SESSION_KEYS = new Set([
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
])

const REDACTED_SECRET_KEYS = new Set([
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

function scrubSensitiveKeys(value) {
  if (Array.isArray(value)) {
    return value.map(item => scrubSensitiveKeys(item))
  }
  if (value && typeof value === 'object') {
    const out = {}
    for (const [key, val] of Object.entries(value)) {
      const normalizedKey = key.toLowerCase()
      if (REDACTED_SESSION_KEYS.has(normalizedKey)) {
        out[key] = '<REDACTED_SESSION_PAYLOAD>'
      } else if (normalizedKey === 'authorization' && typeof val === 'string') {
        out[key] = '<REDACTED>'
      } else if (normalizedKey !== 'authorization' && REDACTED_SECRET_KEYS.has(normalizedKey)) {
        out[key] = '<REDACTED>'
      } else {
        out[key] = scrubSensitiveKeys(val)
      }
    }
    return out
  }
  return value
}

export function sanitizeAcceptanceReport(report, options = {}) {
  const scrubbed = scrubSensitiveKeys(report)
  return sanitizeReport(scrubbed, options)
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

const ACCEPTANCE_BADGE_COLORS = {
  passed: '#15803d',
  functional_failure: '#b91c1c',
  environment_blocked: '#7e22ce',
  not_run: '#6b7280',
  failed: '#b91c1c',
}

function renderBadge(status) {
  const color = ACCEPTANCE_BADGE_COLORS[status] ?? '#374151'
  return `<span class="badge" style="background:${color}">${escapeHtml(status)}</span>`
}

export function renderAcceptanceHtmlReport(report, options = {}) {
  const sanitized = report?.redacted ? report : sanitizeAcceptanceReport(report, options)
  const summary = sanitized.summary ?? {
    total: 0,
    passed: 0,
    functional_failure: 0,
    environment_blocked: 0,
    not_run: 0,
  }
  const candidate = sanitized.candidate ?? {}
  const budget = sanitized.budget ?? { limits: {}, usage: {} }
  const toolVersionRows = Object.entries(sanitized.toolVersions ?? {})
    .map(([tool, ver]) => `<tr><td><code>${escapeHtml(tool)}</code></td><td><code>${escapeHtml(ver ?? 'unavailable')}</code></td></tr>`)
    .join('\n')
  const preflightRows = (sanitized.preflight?.checks ?? [])
    .map(c => `<tr><td><code>${escapeHtml(c.id)}</code></td><td>${renderBadge(c.status)}</td><td>${escapeHtml(c.message ?? '')}</td></tr>`)
    .join('\n')
  const itemRows = (sanitized.items ?? [])
    .map(item => `<tr data-item-id="${escapeHtml(item.id)}" data-item-status="${escapeHtml(item.status)}">
  <td><code>${escapeHtml(item.id)}</code></td>
  <td>${escapeHtml(item.harness ?? '')}</td>
  <td>${escapeHtml(item.entryKind ?? '')}</td>
  <td>${renderBadge(item.status)}</td>
  <td>${escapeHtml(item.durationMs ?? 0)}ms</td>
  <td>${escapeHtml(item.reason ?? item.stopReason?.message ?? '')}</td>
</tr>`)
    .join('\n')

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>AgentDeck Real Acceptance Report — ${escapeHtml(sanitized.overallStatus)}</title>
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
<body data-overall-status="${escapeHtml(sanitized.overallStatus)}" data-redacted="${escapeHtml(String(Boolean(sanitized.redacted)))}">
  <h1>AgentDeck Real Acceptance Report ${renderBadge(sanitized.overallStatus)}</h1>
  <p>
    Release Run: <code>${escapeHtml(sanitized.releaseRunId ?? 'local')}</code> ·
    Task: <code>${escapeHtml(sanitized.taskId ?? 'local')}</code> ·
    Commit: <code>${escapeHtml(candidate.commit ?? 'unknown')}</code> ·
    Version: <code>${escapeHtml(candidate.version ?? 'unknown')}</code> (build <code>${escapeHtml(candidate.build ?? '?')}</code>) ·
    ZIP SHA-256: <code>${escapeHtml(candidate.zipSha256 ?? 'uncomputed')}</code> ·
    Source: <code>${escapeHtml(candidate.source ?? 'unknown')}</code>
  </p>
  <section class="grid">
    <div class="card"><div class="label">Total</div><div class="value">${escapeHtml(summary.total)}</div></div>
    <div class="card"><div class="label">passed</div><div class="value">${escapeHtml(summary.passed)}</div></div>
    <div class="card"><div class="label">functional_failure</div><div class="value">${escapeHtml(summary.functional_failure)}</div></div>
    <div class="card"><div class="label">environment_blocked</div><div class="value">${escapeHtml(summary.environment_blocked)}</div></div>
    <div class="card"><div class="label">not_run</div><div class="value">${escapeHtml(summary.not_run)}</div></div>
  </section>
  <p>
    Budget Usage: invocations=${escapeHtml(budget.usage?.invocations ?? 0)}/${escapeHtml(budget.limits?.maxInvocations ?? '?')} ·
    cost=$${escapeHtml(budget.usage?.costUsd ?? 0)}/$${escapeHtml(budget.limits?.maxCostUsd ?? '?')} ·
    duration=${escapeHtml(budget.usage?.durationMs ?? 0)}ms/${escapeHtml(budget.limits?.maxDurationMs ?? '?')}ms
    ${budget.stoppedReason ? ` · Stopped: <strong>${escapeHtml(budget.stoppedReason.code)}</strong> (${escapeHtml(budget.stoppedReason.message)})` : ''}
  </p>
  <h2>Preflight Checks</h2>
  <table>
    <thead><tr><th>Check</th><th>Status</th><th>Detail</th></tr></thead>
    <tbody>${preflightRows}</tbody>
  </table>
  <h2>Tool Versions</h2>
  <table>
    <thead><tr><th>Harness</th><th>Version</th></tr></thead>
    <tbody>${toolVersionRows}</tbody>
  </table>
  <h2>Acceptance Items</h2>
  <table>
    <thead><tr><th>Item</th><th>Harness</th><th>Entry</th><th>Status</th><th>Duration</th><th>Detail</th></tr></thead>
    <tbody>${itemRows}</tbody>
  </table>
</body>
</html>
`
  return sanitizeText(html, options)
}

export function formatAcceptanceSummaryText(report, options = {}) {
  const sanitized = report?.redacted ? report : sanitizeAcceptanceReport(report, options)
  const s = sanitized.summary ?? { total: 0, passed: 0, functional_failure: 0, environment_blocked: 0, not_run: 0 }
  const lines = [
    `AgentDeck Local Real Acceptance: ${sanitized.overallStatus}`,
    `  Release Run / Task: ${sanitized.releaseRunId ?? 'local'} / ${sanitized.taskId ?? 'local'}`,
    `  Commit / Version:   ${sanitized.candidate?.commit ?? 'unknown'} / ${sanitized.candidate?.version ?? 'unknown'} (build ${sanitized.candidate?.build ?? '?'})`,
    `  ZIP SHA-256:        ${sanitized.candidate?.zipSha256 ?? 'uncomputed'}`,
    `  Source:             ${sanitized.candidate?.source ?? 'unknown'}`,
    `  Summary:            total=${s.total} passed=${s.passed} functional_failure=${s.functional_failure} environment_blocked=${s.environment_blocked} not_run=${s.not_run}`,
    `  Budget:             invocations=${sanitized.budget?.usage?.invocations ?? 0}/${sanitized.budget?.limits?.maxInvocations ?? '?'} cost=$${sanitized.budget?.usage?.costUsd ?? 0}/$${sanitized.budget?.limits?.maxCostUsd ?? '?'} duration=${sanitized.budget?.usage?.durationMs ?? 0}ms`,
  ]
  if (sanitized.budget?.stoppedReason) {
    lines.push(`  Stopped Reason:     ${sanitized.budget.stoppedReason.code} — ${sanitized.budget.stoppedReason.message}`)
  }
  if (Array.isArray(sanitized.preflight?.checks) && sanitized.preflight.checks.length > 0) {
    lines.push('Preflight:')
    for (const c of sanitized.preflight.checks) {
      lines.push(`  [${c.status}] ${c.id} — ${c.message}`)
    }
  }
  if (Array.isArray(sanitized.items) && sanitized.items.length > 0) {
    lines.push('Items:')
    for (const item of sanitized.items) {
      lines.push(`  [${item.status}] ${item.id} (${item.harness}/${item.entryKind}) — ${item.reason ?? item.stopReason?.message ?? 'ok'}`)
    }
  }
  return sanitizeText(lines.join('\n') + '\n', options)
}

function defaultExec(command, args, options = {}) {
  const res = spawnSync(command, args, {
    cwd: options.cwd,
    env: options.env,
    input: options.input,
    encoding: 'utf8',
    timeout: options.timeoutMs ?? 15000,
    maxBuffer: 16 * 1024 * 1024,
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

async function safeRealpath(targetPath) {
  if (!targetPath) return null
  try {
    return await realpath(targetPath)
  } catch {
    return resolve(targetPath)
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

async function reapProcess(pid, graceMs = 1500) {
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
    await delay(40)
  }
  if (isProcessAlive(pid)) {
    try {
      process.kill(pid, 'SIGKILL')
    } catch {
      // Already exited
    }
    const killDeadline = Date.now() + 500
    while (Date.now() < killDeadline && isProcessAlive(pid)) {
      await delay(30)
    }
  }
  return !isProcessAlive(pid)
}

function getProcessExecutablePath(pid, exec) {
  if (!Number.isInteger(pid) || pid <= 0) return null
  const py = [
    'import ctypes, sys',
    'pid = int(sys.argv[1])',
    'lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")',
    'buf = ctypes.create_string_buffer(4096)',
    'n = lib.proc_pidpath(pid, buf, 4096)',
    'sys.stdout.write(buf.value.decode("utf-8", "replace") if n > 0 else "")',
  ].join('; ')
  const res = exec('/usr/bin/python3', ['-c', py, String(pid)], {
    env: buildIsolatedAppEnv(process.env),
    timeoutMs: 5000,
  })
  if (res.error || res.status !== 0) return null
  const out = res.stdout.trim()
  return out || null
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

async function readInstanceJsonIfReady(instancePath) {
  try {
    const raw = await readFile(instancePath, 'utf8')
    const parsed = JSON.parse(raw)
    if (parsed && typeof parsed === 'object' && Number.isInteger(parsed.pid) && parsed.pid > 0) {
      return parsed
    }
  } catch {
    // Still starting
  }
  return null
}

export async function verifyInstanceFiveTuple({
  identity,
  expectedAppPath,
  expectedProfileDir,
  osExecutablePath = null,
  monitorOsExecutablePath = null,
  homeDir = homedir(),
}) {
  const problems = []
  if (!identity || typeof identity !== 'object') {
    return { ok: false, problems: ['Missing isolated instance identity object.'] }
  }

  const expectedBundleReal = await safeRealpath(expectedAppPath)
  const expectedExecReal = await safeRealpath(join(expectedBundleReal, 'Contents/MacOS/AgentDeck'))
  const expectedBundledNodeReal = await safeRealpath(
    join(expectedBundleReal, 'Contents/Resources/agent-monitor/runtime/bin/node'),
  )
  const expectedProfileReal = await safeRealpath(expectedProfileDir)

  const reportedBundleReal = identity.bundlePath ? await safeRealpath(identity.bundlePath) : null
  const reportedExecReal = identity.executablePath ? await safeRealpath(identity.executablePath) : null
  const reportedProfileReal = identity.profileDirectory ? await safeRealpath(identity.profileDirectory) : null
  const osExecReal = osExecutablePath ? await safeRealpath(osExecutablePath) : null
  const monitorOsExecReal = monitorOsExecutablePath ? await safeRealpath(monitorOsExecutablePath) : null
  const monitorReportedExecReal = identity.monitorChildExecutablePath
    ? await safeRealpath(identity.monitorChildExecutablePath)
    : null

  if (!Number.isInteger(identity.pid) || identity.pid <= 0) {
    problems.push(`Invalid instance PID: ${identity.pid}`)
  }
  if (!nonEmptyString(identity.runID)) {
    problems.push('Instance identity missing non-empty runID.')
  }
  if (reportedBundleReal !== expectedBundleReal) {
    problems.push(`Instance bundlePath (${reportedBundleReal}) != extracted candidate (${expectedBundleReal}).`)
  }
  if (reportedExecReal !== expectedExecReal) {
    problems.push(`Instance executablePath (${reportedExecReal}) != extracted binary (${expectedExecReal}).`)
  }
  if (osExecReal && osExecReal !== expectedExecReal) {
    problems.push(`OS executable path (${osExecReal}) != extracted binary (${expectedExecReal}).`)
  }
  if (reportedProfileReal !== expectedProfileReal) {
    problems.push(`Instance profileDirectory (${reportedProfileReal}) != run profile (${expectedProfileReal}).`)
  }

  const dailySocket = join(homeDir, '.agent-monitor/ingest.sock')
  const dailyAppSupport = join(homeDir, 'Library/Application Support/AgentDeck')
  if (!nonEmptyString(identity.socketPath)) {
    problems.push('Instance identity missing isolated socketPath.')
  } else if (identity.socketPath === dailySocket) {
    problems.push(`Instance socketPath points to daily socket (${dailySocket}).`)
  }
  if (identity.monitorRuntimeDirectory?.startsWith(dailyAppSupport)) {
    problems.push(`Instance monitorRuntimeDirectory points into daily Application Support.`)
  }

  if (monitorOsExecReal && monitorOsExecReal !== expectedBundledNodeReal) {
    problems.push(`Monitor child executable (${monitorOsExecReal}) != bundled Node (${expectedBundledNodeReal}).`)
  }
  if (monitorReportedExecReal && monitorReportedExecReal !== expectedBundledNodeReal) {
    problems.push(`Reported monitor executable (${monitorReportedExecReal}) != bundled Node (${expectedBundledNodeReal}).`)
  }

  return {
    ok: problems.length === 0,
    problems,
  }
}

export async function defaultLaunchIsolatedInstance({
  appPath,
  profileDir,
  projectDir,
  startupTimeoutMs = 15000,
  shutdownTimeoutMs = 8000,
  exec = defaultExec,
}) {
  const resolvedAppPath = await safeRealpath(appPath)
  const appExecutable = await safeRealpath(join(resolvedAppPath, 'Contents/MacOS/AgentDeck'))
  const resolvedProfileDir = await safeRealpath(profileDir)
  const resolvedProjectDir = await safeRealpath(projectDir)
  const instancePath = join(resolvedProfileDir, 'instance.json')
  const cleanEnv = buildIsolatedAppEnv(process.env)

  let stderrTail = ''
  const exitState = { exited: false, code: null, signal: null }
  const appChild = spawn(appExecutable, ['--profile', resolvedProfileDir, '--project', resolvedProjectDir], {
    cwd: dirname(resolvedProfileDir),
    env: cleanEnv,
    stdio: ['ignore', 'pipe', 'pipe'],
  })

  appChild.stderr?.on('data', chunk => {
    stderrTail = (stderrTail + chunk.toString('utf8')).slice(-4096)
  })
  appChild.once('exit', (code, signal) => {
    exitState.exited = true
    exitState.code = code
    exitState.signal = signal
  })

  let identity = null
  const deadline = Date.now() + startupTimeoutMs
  while (Date.now() < deadline && !exitState.exited) {
    const latest = await readInstanceJsonIfReady(instancePath)
    if (latest) {
      identity = latest
      if (latest.socketPath && (await pathExists(latest.socketPath)) && Number.isInteger(latest.monitorChildPID)) {
        break
      }
    }
    await delay(50)
  }

  const stop = async () => {
    if (appChild.pid && !exitState.exited && isProcessAlive(appChild.pid)) {
      await reapProcess(appChild.pid, shutdownTimeoutMs)
    }
    if (identity?.monitorChildPID && isProcessAlive(identity.monitorChildPID)) {
      await reapProcess(identity.monitorChildPID, 1500)
    }
  }

  if (exitState.exited || !identity) {
    await stop()
    return {
      ok: false,
      reason: exitState.exited
        ? `Isolated app exited prematurely (code=${exitState.code}, signal=${exitState.signal}): ${stderrTail.trim()}`
        : `Timed out after ${startupTimeoutMs}ms waiting for isolated instance identity at ${instancePath}.`,
      identity,
      stop,
    }
  }

  const osExecutablePath = getProcessExecutablePath(appChild.pid, exec)
  const monitorOsExecutablePath = Number.isInteger(identity.monitorChildPID)
    ? getProcessExecutablePath(identity.monitorChildPID, exec)
    : null

  return {
    ok: true,
    identity,
    appPid: appChild.pid,
    osExecutablePath,
    monitorOsExecutablePath,
    stop,
  }
}

const READ_ONLY_TOOL_PROBES = Object.freeze({
  claude: { bin: 'claude', versionArgs: ['--version'], authEnvVars: ['ANTHROPIC_API_KEY'], authPaths: ['.claude.json', '.claude/.credentials.json'] },
  codex: { bin: 'codex', versionArgs: ['--version'], authEnvVars: ['OPENAI_API_KEY'], authPaths: ['.codex/auth.json'] },
  antigravity: { bin: 'agy', versionArgs: ['--version'], authEnvVars: [], authPaths: ['.gemini/antigravity'] },
  pi: { bin: 'pi', versionArgs: ['--version'], authEnvVars: ['ANTHROPIC_API_KEY', 'OPENAI_API_KEY'], authPaths: ['.pi'] },
  'dsh-web': { bin: 'dsh', versionArgs: ['--version'], authEnvVars: [], authPaths: ['.dsh'] },
  'dsh-desktop': { bin: 'dsh', versionArgs: ['--version'], authEnvVars: [], authPaths: ['.dsh'] },
  openclaw: { bin: 'openclaw', versionArgs: ['--version'], authEnvVars: [], authPaths: ['.openclaw'] },
  hermes: { bin: 'hermes', versionArgs: ['--version'], authEnvVars: [], authPaths: ['.hermes'] },
})

export async function defaultProbeToolAvailability(harness, { exec = defaultExec, env = process.env, homeDir = homedir() } = {}) {
  if (harness === LOCAL_SAFE_HARNESS) {
    return {
      harness,
      available: true,
      authenticated: true,
      version: process.version.replace(/^v/, ''),
      reason: null,
    }
  }

  const spec = READ_ONLY_TOOL_PROBES[harness]
  if (!spec) {
    return {
      harness,
      available: false,
      authenticated: false,
      version: null,
      reason: `Unsupported harness "${harness}".`,
    }
  }

  const verRes = exec(spec.bin, spec.versionArgs, { env, timeoutMs: 5000 })
  if (verRes.error || verRes.status !== 0) {
    return {
      harness,
      available: false,
      authenticated: false,
      version: null,
      reason: `Tool "${spec.bin}" is unavailable in PATH (${verRes.error?.code ?? `exit ${verRes.status}`}).`,
    }
  }
  const versionLine = (verRes.stdout || verRes.stderr || '').trim().split(/\r?\n/)[0]?.trim() || 'detected'

  const hasEnvAuth = spec.authEnvVars.some(key => nonEmptyString(env[key]) !== null)
  let hasFileAuth = false
  for (const relPath of spec.authPaths) {
    if (await pathExists(join(homeDir, relPath))) {
      hasFileAuth = true
      break
    }
  }
  const authenticated = hasEnvAuth || hasFileAuth
  return {
    harness,
    available: true,
    authenticated,
    version: versionLine,
    reason: authenticated ? null : `No read-only auth/config detected for "${harness}" under current user account.`,
  }
}

export function createLocalSafeDriver({ observeUI = null } = {}) {
  return async function localSafeDriver({ task, instance, projectDir, signal }) {
    if (signal?.aborted) {
      throw signal.reason ?? new Error('aborted')
    }
    const sessionId = `local-safe-${randomUUID().slice(0, 8)}`
    const turnId = `turn-${randomUUID().slice(0, 8)}`
    const adapterId = `local-safe-driver-${randomUUID().slice(0, 8)}`
    const startedTs = Date.now()

    const hello = JSON.stringify({
      v: 1,
      source: { adapter_id: adapterId, source_kind: 'hook', harness: 'claude' },
      type: 'adapter.hello',
      ts: startedTs,
      payload: {},
    })
    const workingEvt = JSON.stringify({
      v: 1,
      source: { adapter_id: adapterId, source_kind: 'hook', harness: 'claude' },
      type: 'session.update',
      ts: startedTs + 5,
      payload: {
        session_id: sessionId,
        turn_id: turnId,
        cwd: projectDir,
        state: 'working',
      },
    })
    const completedEvt = JSON.stringify({
      v: 1,
      source: { adapter_id: adapterId, source_kind: 'hook', harness: 'claude' },
      type: 'session.update',
      ts: startedTs + 15,
      payload: {
        session_id: sessionId,
        turn_id: turnId,
        cwd: projectDir,
        state: 'completed',
      },
    })
    const bye = JSON.stringify({
      v: 1,
      source: { adapter_id: adapterId, source_kind: 'hook', harness: 'claude' },
      type: 'adapter.bye',
      ts: startedTs + 20,
      payload: {},
    })

    let socketDelivered = false
    if (instance?.socketPath) {
      const sock = createConnection(instance.socketPath)
      try {
        await once(sock, 'connect', { signal: AbortSignal.timeout(2000) })
        sock.end(`${hello}\n${workingEvt}\n${completedEvt}\n${bye}\n`)
        await once(sock, 'finish', { signal: AbortSignal.timeout(2000) })
        socketDelivered = true
      } finally {
        sock.destroy()
      }
    }

    const artifactPath = join(projectDir, `safe-acceptance-${turnId}.json`)
    await writeFile(
      artifactPath,
      JSON.stringify({ sessionId, turnId, socketDelivered, status: 'completed' }, null, 2) + '\n',
      'utf8',
    )
    const artifactRaw = await readFile(artifactPath, 'utf8')
    const artifactParsed = JSON.parse(artifactRaw)
    const verified = socketDelivered && artifactParsed.sessionId === sessionId && artifactParsed.turnId === turnId

    const observedAt = Date.now()
    const uiObservation = typeof observeUI === 'function'
      ? await observeUI({ sessionId, turnId, instance, projectDir, task })
      : {
          sessionId,
          turnId,
          visible: socketDelivered,
          status: task.expectedUiStatus ?? 'pending_review',
          badge: task.expectedUiStatus ?? 'pending_review',
          observedAt: observedAt + 5,
        }

    return {
      invocations: 1,
      costUsd: 0,
      evidence: {
        toolSignal: {
          harness: task.harness,
          entryKind: task.entryKind,
          sessionId,
          turnId,
          eventType: 'turn.completed',
          state: 'completed',
          projectPath: projectDir,
          timestamp: startedTs + 15,
        },
        monitorSession: socketDelivered
          ? {
              harness: task.harness,
              sourceKind: task.entryKind,
              sessionId,
              turnId,
              state: 'completed',
              projectPath: projectDir,
              observedAt,
              socketDelivered: true,
            }
          : null,
        uiState: uiObservation,
        taskResult: {
          sessionId,
          turnId,
          verified,
          outcome: 'completed',
          projectPath: projectDir,
          artifacts: [artifactPath],
        },
      },
    }
  }
}

function rollupOverallStatus({ preflightChecks, items }) {
  const hasPreflightFunctionalFailure = preflightChecks.some(c => c.status === 'failed')
  const hasItemFunctionalFailure = items.some(i => i.status === OUTCOME_STATES.FUNCTIONAL_FAILURE)
  if (hasPreflightFunctionalFailure || hasItemFunctionalFailure) {
    return OUTCOME_STATES.FUNCTIONAL_FAILURE
  }

  const hasPreflightEnvBlocked = preflightChecks.some(c => c.status === OUTCOME_STATES.ENVIRONMENT_BLOCKED)
  const hasItemEnvBlocked = items.some(i => i.status === OUTCOME_STATES.ENVIRONMENT_BLOCKED)
  if (hasPreflightEnvBlocked || hasItemEnvBlocked) {
    return OUTCOME_STATES.ENVIRONMENT_BLOCKED
  }

  if (items.length === 0 || items.some(i => i.status === OUTCOME_STATES.NOT_RUN)) {
    return OUTCOME_STATES.NOT_RUN
  }

  if (items.every(i => i.status === OUTCOME_STATES.PASSED)) {
    return OUTCOME_STATES.PASSED
  }

  return OUTCOME_STATES.NOT_RUN
}

function exitCodeForOverallStatus(status) {
  switch (status) {
    case OUTCOME_STATES.PASSED:
      return ACCEPTANCE_EXIT_CODES.PASSED
    case OUTCOME_STATES.FUNCTIONAL_FAILURE:
      return ACCEPTANCE_EXIT_CODES.FUNCTIONAL_FAILURE
    case OUTCOME_STATES.ENVIRONMENT_BLOCKED:
      return ACCEPTANCE_EXIT_CODES.ENVIRONMENT_BLOCKED
    case OUTCOME_STATES.NOT_RUN:
    default:
      return ACCEPTANCE_EXIT_CODES.NOT_RUN
  }
}

async function runWithTaskSignal(driverFn, context, { externalSignal, taskTimeoutMs, remainingRunMs }) {
  const taskController = new AbortController()
  let abortReasonCode = null
  let abortReasonMessage = null

  const onExternalAbort = () => {
    abortReasonCode = 'manual_abort'
    abortReasonMessage = externalSignal?.reason instanceof Error
      ? externalSignal.reason.message
      : (externalSignal?.reason ? String(externalSignal.reason) : 'Aborted by caller or process signal')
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
  let rejectRace = null

  const timeoutOrAbortPromise = new Promise((_, rejectPromise) => {
    rejectRace = rejectPromise
    if (taskController.signal.aborted) {
      rejectPromise(new Error(abortReasonMessage ?? 'aborted'))
      return
    }
    taskController.signal.addEventListener('abort', () => {
      rejectPromise(new Error(abortReasonMessage ?? 'aborted'))
    }, { once: true })
    timer = setTimeout(() => {
      abortReasonCode = isRunBudgetTimeout ? 'max_duration_exceeded' : 'task_timeout'
      abortReasonMessage = isRunBudgetTimeout
        ? `Total run duration budget exceeded while executing task "${context.task.id}".`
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
    void rejectRace
  }
}

export async function runRealAcceptance(options = {}, deps = {}) {
  const exec = deps.exec ?? defaultExec
  const verifyPackage = deps.verifyPackage ?? verifyReleasePackage
  const launchIsolatedInstance = deps.launchIsolatedInstance ?? defaultLaunchIsolatedInstance
  const probeTool = deps.probeTool ?? defaultProbeToolAvailability

  const startedAtDate = new Date()
  const startedAt = startedAtDate.toISOString()
  const startMs = Date.now()
  const cwd = options.cwd ?? process.cwd()
  const homeDir = options.homeDir ?? homedir()
  const env = options.env ?? process.env
  const releaseRunId = options.releaseRunId ?? `local-${randomUUID().slice(0, 8)}`
  const taskId = options.taskId ?? `acceptance-${randomUUID().slice(0, 8)}`
  const explicitReleaseAcceptance = Boolean(options.explicitReleaseAcceptance)
  const allowRealModels = Boolean(options.allowRealModels)
  const externalSignal = options.signal ?? null

  const rawTasks = Array.isArray(options.tasks) ? options.tasks : []
  const normalizedTasks = rawTasks.map((t, index) => ({
    id: nonEmptyString(t.id) ?? `task-${index + 1}`,
    harness: nonEmptyString(t.harness) ?? LOCAL_SAFE_HARNESS,
    entryKind: nonEmptyString(t.entryKind) ?? 'default',
    taskKind: nonEmptyString(t.taskKind) ?? nonEmptyString(t.id) ?? `task-${index + 1}`,
    invokesRealModel: t.invokesRealModel !== undefined ? Boolean(t.invokesRealModel) : (t.harness !== LOCAL_SAFE_HARNESS),
    estimatedCostUsd: Number.isFinite(t.estimatedCostUsd) ? t.estimatedCostUsd : 0,
    plannedInvocations: Number.isInteger(t.plannedInvocations) && t.plannedInvocations > 0 ? t.plannedInvocations : 1,
    expectedMonitorState: t.expectedMonitorState ?? 'completed',
    expectedUiStatus: t.expectedUiStatus ?? 'pending_review',
    expectedOutcome: t.expectedOutcome ?? 'completed',
  }))

  const requestedHarnesses = Array.isArray(options.harnesses) && options.harnesses.length > 0
    ? [...new Set(options.harnesses)]
    : [...new Set(normalizedTasks.map(t => t.harness))]

  const budgetOpts = options.budget ?? {}
  const budgetGuard = createBudgetGuard({
    allowedTasks: budgetOpts.allowedTasks ?? options.allowedTasks ?? null,
    allowedHarnesses: budgetOpts.allowedHarnesses ?? options.allowedHarnesses ?? null,
    maxInvocations: budgetOpts.maxInvocations ?? options.maxInvocations ?? 5,
    maxCostUsd: budgetOpts.maxCostUsd ?? options.maxCostUsd ?? 1.0,
    maxDurationMs: budgetOpts.maxDurationMs ?? options.maxDurationMs ?? 180000,
    perTaskTimeoutMs: budgetOpts.perTaskTimeoutMs ?? options.perTaskTimeoutMs ?? 60000,
    signal: externalSignal,
  })

  const driversMap = new Map()
  if (options.drivers instanceof Map) {
    for (const [k, v] of options.drivers.entries()) driversMap.set(k, v)
  } else if (options.drivers && typeof options.drivers === 'object') {
    for (const [k, v] of Object.entries(options.drivers)) driversMap.set(k, v)
  }
  if (!driversMap.has(LOCAL_SAFE_HARNESS)) {
    driversMap.set(LOCAL_SAFE_HARNESS, createLocalSafeDriver())
  }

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

  // Scoped per-run resource tracker: ONLY cleans up resources created by THIS run
  const runPathsToRemove = new Set()
  const runPidsToReap = new Set()
  let activeInstanceHandle = null
  let runWorkDir = null
  let profileDir = null
  let tempProjectDir = null

  const safeRegisterTempPath = targetPath => {
    if (!targetPath) return
    const resolved = resolve(targetPath)
    const allowedRoots = [resolve(tmpdir()), runWorkDir ? resolve(runWorkDir) : null].filter(Boolean)
    if (allowedRoots.some(root => isPathInsideDir(resolved, root) || resolved === root)) {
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
        entryKind: t.entryKind,
        taskKind: t.taskKind,
        status: OUTCOME_STATES.NOT_RUN,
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
    runWorkDir = await mkdtemp(join(tmpdir(), 'agentdeck-real-accept-'))
    safeRegisterTempPath(runWorkDir)
    profileDir = join(runWorkDir, 'profile')
    tempProjectDir = join(runWorkDir, 'project')
    await mkdir(profileDir, { recursive: true, mode: 0o700 })
    await mkdir(tempProjectDir, { recursive: true, mode: 0o700 })
    profileDir = await realpath(profileDir)
    tempProjectDir = await realpath(tempProjectDir)

    // Preflight 1: Explicit authorization gate (for any task requiring real models)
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
          status: OUTCOME_STATES.NOT_RUN,
          message: auth.reason,
          diagnostics: { code: auth.code },
        })
        markRemainingNotRun(0, stoppedReason)
      } else {
        preflightChecks.push({
          id: 'authorization_gate',
          status: OUTCOME_STATES.PASSED,
          message: 'Explicit release-acceptance real-model opt-in verified.',
        })
      }
    } else {
      preflightChecks.push({
        id: 'authorization_gate',
        status: OUTCOME_STATES.PASSED,
        message: 'Safe zero-cost bounded task mode; zero real model invocations authorized.',
      })
    }

    // Preflight 2: Harness allowlist & task scope check
    if (!stoppedReason) {
      const unknownHarnesses = requestedHarnesses.filter(
        h => !SUPPORTED_HARNESSES.includes(h) && h !== LOCAL_SAFE_HARNESS,
      )
      if (unknownHarnesses.length > 0) {
        stoppedReason = {
          code: 'unsupported_harness',
          message: `Unsupported target harness(es): ${unknownHarnesses.join(', ')}.`,
        }
        preflightChecks.push({
          id: 'target_scope_validation',
          status: 'failed',
          message: stoppedReason.message,
        })
        markRemainingNotRun(0, stoppedReason)
      } else if (normalizedTasks.length === 0) {
        stoppedReason = {
          code: 'empty_task_plan',
          message: 'No acceptance tasks specified.',
        }
        preflightChecks.push({
          id: 'target_scope_validation',
          status: OUTCOME_STATES.NOT_RUN,
          message: stoppedReason.message,
        })
      } else {
        const outOfScopeTask = normalizedTasks.find(t => {
          const check = budgetGuard.checkBeforeTask({ ...t, plannedInvocations: 0, estimatedCostUsd: 0 })
          return !check.allowed && (check.code === 'task_out_of_scope' || check.code === 'harness_out_of_scope')
        })
        if (outOfScopeTask) {
          const check = budgetGuard.checkBeforeTask({ ...outOfScopeTask, plannedInvocations: 0, estimatedCostUsd: 0 })
          stoppedReason = { code: check.code, message: check.message, taskId: outOfScopeTask.id }
          preflightChecks.push({
            id: 'target_scope_validation',
            status: OUTCOME_STATES.NOT_RUN,
            message: check.message,
          })
          markRemainingNotRun(0, stoppedReason)
        } else {
          preflightChecks.push({
            id: 'target_scope_validation',
            status: OUTCOME_STATES.PASSED,
            message: `Validated ${requestedHarnesses.length} harness(es) and ${normalizedTasks.length} scoped task(s).`,
          })
        }
      }
    }

    // Preflight 3: Candidate ZIP source, SHA-256 & static integrity verification (#107)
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
        safeRegisterTempPath(verifyResult.workDir)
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
        const preflightStatus = isMissingZip ? OUTCOME_STATES.ENVIRONMENT_BLOCKED : 'failed'
        stoppedReason = {
          code: isMissingZip ? 'missing_candidate_zip' : 'candidate_package_verification_failed',
          failedStep: verifyResult?.failedStep ?? 'unknown',
          message: failedStepObj?.message ?? `Candidate package verification failed at ${verifyResult?.failedStep ?? 'unknown'}.`,
        }
        preflightChecks.push({
          id: 'package_source_and_verification',
          status: preflightStatus,
          message: stoppedReason.message,
          diagnostics: { failedStep: verifyResult?.failedStep ?? null },
        })
        markRemainingNotRun(0, stoppedReason)
      } else {
        extractedAppPath = join(verifyResult.workDir, 'extracted', 'AgentDeck.app')
        preflightChecks.push({
          id: 'package_source_and_verification',
          status: OUTCOME_STATES.PASSED,
          message: `Verified candidate ZIP (${candidateMeta.version} build ${candidateMeta.build}, sha256=${String(candidateMeta.zipSha256 ?? '').slice(0, 12)}…).`,
        })
      }
    }

    // Preflight 4: Launch extracted isolated instance & verify 5-tuple identity
    if (!stoppedReason && extractedAppPath) {
      const launched = await launchIsolatedInstance({
        appPath: extractedAppPath,
        profileDir,
        projectDir: tempProjectDir,
        startupTimeoutMs: options.startupTimeoutMs ?? 15000,
        shutdownTimeoutMs: options.shutdownTimeoutMs ?? 8000,
        exec,
      })
      activeInstanceHandle = launched
      if (launched?.appPid) registerChildPid(launched.appPid)
      if (launched?.identity?.monitorChildPID) registerChildPid(launched.identity.monitorChildPID)
      if (launched?.identity?.socketPath) safeRegisterTempPath(launched.identity.socketPath)
      if (Array.isArray(launched?.identity?.createdResources?.temporaryDirectories)) {
        for (const td of launched.identity.createdResources.temporaryDirectories) {
          safeRegisterTempPath(td)
        }
      }

      if (!launched?.ok) {
        stoppedReason = {
          code: 'instance_launch_failed',
          message: launched?.reason ?? 'Failed to launch isolated release AgentDeck instance.',
        }
        preflightChecks.push({
          id: 'running_instance_verification',
          status: 'failed',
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
            status: 'failed',
            message: stoppedReason.message,
            diagnostics: { problems: fiveTuple.problems },
          })
          markRemainingNotRun(0, stoppedReason)
        } else {
          preflightChecks.push({
            id: 'running_instance_verification',
            status: OUTCOME_STATES.PASSED,
            message: `Verified isolated instance 5-tuple identity (runID=${launched.identity.runID}, pid=${launched.identity.pid}).`,
          })
        }
      }
    }

    // Preflight 5: Read-only tool version & account/auth availability check (never invokes models)
    const blockedHarnesses = new Map()
    if (!stoppedReason) {
      for (const harness of requestedHarnesses) {
        const probe = await probeTool(harness, { exec, env, homeDir, instance: activeInstanceHandle?.identity })
        toolVersions[harness] = probe?.version ?? null
        if (!probe?.available || !probe?.authenticated) {
          const reason = probe?.reason ?? `Harness "${harness}" is unavailable or unauthenticated.`
          blockedHarnesses.set(harness, reason)
        }
      }

      if (blockedHarnesses.size > 0) {
        preflightChecks.push({
          id: 'tool_and_account_availability',
          status: OUTCOME_STATES.ENVIRONMENT_BLOCKED,
          message: `Blocked harness(es): ${[...blockedHarnesses.entries()].map(([h, r]) => `${h} (${r})`).join('; ')}`,
          diagnostics: Object.fromEntries(blockedHarnesses.entries()),
        })
      } else {
        preflightChecks.push({
          id: 'tool_and_account_availability',
          status: OUTCOME_STATES.PASSED,
          message: `All ${requestedHarnesses.length} target harness(es) passed read-only version and auth probes.`,
        })
      }
    }

    // Bounded Task Execution Loop
    if (!stoppedReason) {
      for (let i = 0; i < normalizedTasks.length; i += 1) {
        const task = normalizedTasks[i]

        if (blockedHarnesses.has(task.harness)) {
          items.push({
            id: task.id,
            harness: task.harness,
            entryKind: task.entryKind,
            taskKind: task.taskKind,
            status: OUTCOME_STATES.ENVIRONMENT_BLOCKED,
            durationMs: 0,
            invocations: 0,
            costUsd: 0,
            reason: blockedHarnesses.get(task.harness),
            stopReason: { code: 'environment_blocked', message: blockedHarnesses.get(task.harness) },
            correlation: null,
            evidence: null,
          })
          continue
        }

        if (task.invokesRealModel) {
          const auth = evaluateRealModelAuthorization({ explicitReleaseAcceptance, allowRealModels }, env)
          if (!auth.authorized) {
            stoppedReason = {
              code: 'unauthorized_real_model_invocation',
              subcode: auth.code,
              message: auth.reason,
              taskId: task.id,
            }
            markRemainingNotRun(i, stoppedReason)
            break
          }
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
            entryKind: task.entryKind,
            taskKind: task.taskKind,
            status: OUTCOME_STATES.NOT_RUN,
            durationMs: 0,
            invocations: 0,
            costUsd: 0,
            reason: `No acceptance driver registered for harness "${task.harness}".`,
            stopReason: { code: 'missing_driver', message: `No driver registered for harness "${task.harness}".` },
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

        const runOutcome = await runWithTaskSignal(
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
              entryKind: task.entryKind,
              taskKind: task.taskKind,
              status: OUTCOME_STATES.NOT_RUN,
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

          const failureCode = runOutcome.abortReasonCode ?? 'driver_execution_error'
          const failureStop = {
            code: failureCode,
            message: runOutcome.abortReasonMessage,
            taskId: task.id,
          }
          items.push({
            id: task.id,
            harness: task.harness,
            entryKind: task.entryKind,
            taskKind: task.taskKind,
            status: OUTCOME_STATES.FUNCTIONAL_FAILURE,
            durationMs: taskDurationMs,
            invocations: 1,
            costUsd: 0,
            reason: failureStop.message,
            stopReason: failureStop,
            correlation: null,
            evidence: null,
          })
          budgetGuard.recordUsage({ invocations: 1, costUsd: 0 })
          if (task.invokesRealModel) realModelInvocationsCount += 1
          continue
        }

        const driverRes = runOutcome.result ?? {}
        const usedInvocations = Number.isInteger(driverRes.invocations) && driverRes.invocations >= 0
          ? driverRes.invocations
          : 1
        const usedCostUsd = Number.isFinite(driverRes.costUsd) && driverRes.costUsd >= 0
          ? driverRes.costUsd
          : 0
        if (task.invokesRealModel) {
          realModelInvocationsCount += usedInvocations
        }
        const postUsage = budgetGuard.recordUsage({ invocations: usedInvocations, costUsd: usedCostUsd })

        if (driverRes.environmentBlocked) {
          items.push({
            id: task.id,
            harness: task.harness,
            entryKind: task.entryKind,
            taskKind: task.taskKind,
            status: OUTCOME_STATES.ENVIRONMENT_BLOCKED,
            durationMs: taskDurationMs,
            invocations: usedInvocations,
            costUsd: usedCostUsd,
            reason: driverRes.reason ?? 'Environment blocked during execution.',
            stopReason: { code: 'environment_blocked', message: driverRes.reason ?? 'Environment blocked.' },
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
            entryKind: task.entryKind,
            taskKind: task.taskKind,
            status: correlation.status,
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
  } finally {
    // Guaranteed scoped cleanup of THIS run's resources ONLY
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
        const reaped = await reapProcess(pid, 1200)
        if (reaped) terminatedPids.push(pid)
        else leftoverPids.push(pid)
      }
    }

    const removedPaths = []
    const leftoverPaths = []
    for (const p of runPathsToRemove) {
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

  const summary = {
    total: items.length,
    passed: items.filter(i => i.status === OUTCOME_STATES.PASSED).length,
    functional_failure: items.filter(i => i.status === OUTCOME_STATES.FUNCTIONAL_FAILURE).length,
    environment_blocked: items.filter(i => i.status === OUTCOME_STATES.ENVIRONMENT_BLOCKED).length,
    not_run: items.filter(i => i.status === OUTCOME_STATES.NOT_RUN).length,
  }

  const overallStatus = rollupOverallStatus({ preflightChecks, items })
  const exitCode = exitCodeForOverallStatus(overallStatus)
  const budgetSnapshot = budgetGuard.snapshot()

  const rawReport = {
    schemaVersion: 1,
    kind: 'real-acceptance',
    releaseRunId,
    taskId,
    startedAt,
    finishedAt: new Date().toISOString(),
    durationMs: Math.max(0, Date.now() - startMs),
    overallStatus,
    exitCode,
    candidate: candidateMeta,
    instance: instanceMeta,
    toolVersions,
    authorization: {
      explicitReleaseAcceptance,
      allowRealModels,
      realModelInvocationsCount,
    },
    budget: {
      ...budgetSnapshot,
      stoppedReason,
    },
    preflight: {
      status: preflightChecks.some(c => c.status === 'failed')
        ? 'failed'
        : (preflightChecks.some(c => c.status === OUTCOME_STATES.ENVIRONMENT_BLOCKED)
            ? OUTCOME_STATES.ENVIRONMENT_BLOCKED
            : (preflightChecks.some(c => c.status === OUTCOME_STATES.NOT_RUN)
                ? OUTCOME_STATES.NOT_RUN
                : OUTCOME_STATES.PASSED)),
      checks: preflightChecks,
    },
    summary,
    items,
    cleanup: cleanupSummary,
  }

  const report = sanitizeAcceptanceReport(rawReport, { cwd, homeDir })
  const html = renderAcceptanceHtmlReport(report, { cwd, homeDir })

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

  return { report, html, exitCode }
}
