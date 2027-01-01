import { spawnSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { lstat, readFile, realpath } from 'node:fs/promises'
import { homedir } from 'node:os'
import { isAbsolute, join, relative, resolve } from 'node:path'
import {
  correlateTurnEvidence,
  sanitizeAcceptanceReport,
} from '../real-acceptance-runner.mjs'

export const DSH_PLUGIN_ID = 'agent-monitor-dsh'
export const DSH_ADAPTER_SUFFIX = '/src/adapters/dsh.js'

export const DSH_ENTRY_POINTS = Object.freeze({
  WEB: Object.freeze({
    entryPointId: 'dsh_web_plugin',
    harness: 'dsh-web',
    nativeHarness: 'dsh',
    displayName: 'DeepSeek Harness Web',
    shortLabel: 'DSH Web',
    profile: 'web',
    configRelativePath: 'profiles/web/cordis.patch.yml',
    sessionIdPrefix: 'dsh:',
    sourceKind: 'extension',
    observerOnly: true,
    independent: true,
  }),
  DESKTOP: Object.freeze({
    entryPointId: 'dsh_desktop_plugin',
    harness: 'dsh-desktop',
    nativeHarness: 'dsh-desktop',
    displayName: 'DeepSeek Harness Desktop',
    shortLabel: 'DSH Desktop',
    profile: 'desktop',
    configRelativePath: 'profiles/desktop/cordis.patch.yml',
    sessionIdPrefix: 'dsh-desktop:',
    sourceKind: 'extension',
    observerOnly: true,
    independent: true,
  }),
})

export const DSH_RESULT_CATEGORIES = Object.freeze({
  PASSED: 'passed',
  FUNCTIONAL_FAILURE: 'functional_failure',
  ENVIRONMENT_BLOCKED: 'environment_blocked',
  MISSING_EVIDENCE: 'missing_evidence',
  NOT_RUN: 'not_run',
})

function resolveEntrySpec(clientOrHarness) {
  if (clientOrHarness === 'web' || clientOrHarness === 'dsh-web' || clientOrHarness === 'dsh' || clientOrHarness === 'dsh_web_plugin') {
    return DSH_ENTRY_POINTS.WEB
  }
  if (clientOrHarness === 'desktop' || clientOrHarness === 'dsh-desktop' || clientOrHarness === 'dsh_desktop_plugin') {
    return DSH_ENTRY_POINTS.DESKTOP
  }
  throw new Error(`Unsupported DSH client or harness: "${clientOrHarness}"`)
}

function resolveDshHome(dshHomeOption, env = process.env, homeDir = homedir()) {
  const raw = (typeof dshHomeOption === 'string' && dshHomeOption.trim())
    ? dshHomeOption.trim()
    : (typeof env?.DSH_HOME === 'string' && env.DSH_HOME.trim() ? env.DSH_HOME.trim() : join(homeDir, '.dsh'))
  if (raw === '~') return resolve(homeDir)
  if (raw.startsWith('~/')) return resolve(homeDir, raw.slice(2))
  return resolve(raw)
}

function decodeYamlDoubleQuoted(rawInner) {
  // Handle YAML line-folding with trailing backslash + newline + indentation (used by DSH when saving long paths)
  const unfolded = rawInner.replace(/\\\r?\n[ \t]*/g, '')
  try {
    return JSON.parse(`"${unfolded}"`)
  } catch {
    return unfolded.replace(/\\"/g, '"').replace(/\\\\/g, '\\')
  }
}

function parseDshPatchPluginPaths(content) {
  const matches = []
  // 1. Try line-level JSON flow entries emitted by agent-monitor setup: - {"insert":[{"id":"agent-monitor-dsh","name":"..."}]}
  const lines = content.split(/\r?\n/)
  for (const rawLine of lines) {
    const trimmed = rawLine.trim()
    if (!trimmed || trimmed.startsWith('#')) continue
    const stripped = trimmed.replace(/^-\s*/, '').replace(/\s+#.*$/, '').trim()
    if (stripped.startsWith('{') && stripped.endsWith('}')) {
      try {
        const parsed = JSON.parse(stripped)
        const insertList = Array.isArray(parsed?.insert) ? parsed.insert : []
        for (const item of insertList) {
          if (item && item.id === DSH_PLUGIN_ID && typeof item.name === 'string') {
            matches.push(item.name)
          }
        }
        continue
      } catch {
        // Fall through to multi-line YAML pattern below
      }
    }
  }

  if (matches.length > 0) return matches

  // 2. Support block or folded YAML emitted after DSH saves preferences (double-quoted, single-quoted, or unquoted)
  const extractBlockMatches = (regex, decoder) => {
    let m
    while ((m = regex.exec(content)) !== null) {
      const val = decoder(m[1])
      if (val) matches.push(val)
    }
  }
  const decodeSingleQuoted = raw => raw.replace(/''/g, "'").trim()
  const decodeUnquoted = raw => raw.replace(/\s+#.*$/, '').trim()

  extractBlockMatches(
    /id\s*:\s*["']?agent-monitor-dsh["']?[\s\S]{0,400}?name\s*:\s*"((?:\\[\s\S]|[^"\\])*)"/g,
    decodeYamlDoubleQuoted,
  )
  if (matches.length > 0) return matches

  extractBlockMatches(
    /id\s*:\s*["']?agent-monitor-dsh["']?[\s\S]{0,400}?name\s*:\s*'((?:''|[^'])*)'/g,
    decodeSingleQuoted,
  )
  if (matches.length > 0) return matches

  extractBlockMatches(
    /id\s*:\s*["']?agent-monitor-dsh["']?[\s\S]{0,400}?name\s*:\s*([^"'\s#][^\r\n#]*)/g,
    decodeUnquoted,
  )
  if (matches.length > 0) return matches

  extractBlockMatches(
    /name\s*:\s*"((?:\\[\s\S]|[^"\\])*)"[\s\S]{0,400}?id\s*:\s*["']?agent-monitor-dsh["']?/g,
    decodeYamlDoubleQuoted,
  )
  if (matches.length > 0) return matches

  extractBlockMatches(
    /name\s*:\s*'((?:''|[^'])*)'[\s\S]{0,400}?id\s*:\s*["']?agent-monitor-dsh["']?/g,
    decodeSingleQuoted,
  )
  if (matches.length > 0) return matches

  extractBlockMatches(
    /name\s*:\s*([^"'\s#][^\r\n#]*)[\s\S]{0,400}?id\s*:\s*["']?agent-monitor-dsh["']?/g,
    decodeUnquoted,
  )
  return matches
}

function defaultExec(command, args, options = {}) {
  const res = spawnSync(command, args, {
    env: options.env,
    encoding: 'utf8',
    timeout: options.timeoutMs ?? 5000,
  })
  return {
    status: res.status,
    stdout: res.stdout ?? '',
    stderr: res.stderr ?? '',
    error: res.error ?? null,
  }
}

async function readDesktopAppVersion(desktopAppPath) {
  try {
    const plistPath = join(desktopAppPath, 'Contents', 'Info.plist')
    const raw = await readFile(plistPath, 'utf8')
    const match = raw.match(/<key>CFBundleShortVersionString<\/key>\s*<string>([^<]+)<\/string>/)
    const version = match?.[1]?.trim()
    return version || 'desktop-installed'
  } catch {
    return 'desktop-installed'
  }
}

async function pathExists(targetPath) {
  try {
    await lstat(targetPath)
    return true
  } catch {
    return false
  }
}

function isPathInsideDir(candidatePath, baseDir) {
  if (!candidatePath || !baseDir) return false
  const resolvedBase = resolve(baseDir)
  const resolvedCandidate = resolve(candidatePath)
  const rel = relative(resolvedBase, resolvedCandidate)
  return rel !== '' && !rel.startsWith('..') && !isAbsolute(rel)
}

function isMissingEvidenceCode(code) {
  return (
    code === 'missing_tool_signal' ||
    code === 'missing_monitor_session' ||
    code === 'missing_ui_state' ||
    code === 'missing_task_result' ||
    code === 'missing_session_id' ||
    code === 'missing_turn_id'
  )
}

function classifyCorrelationFailure(correlation) {
  const firstMismatch = correlation.mismatches[0] ?? { code: 'correlation_failed', message: '4-way correlation failed.' }
  const missingMismatch = correlation.mismatches.find(m => isMissingEvidenceCode(m.code))
  if (missingMismatch) {
    return {
      category: DSH_RESULT_CATEGORIES.MISSING_EVIDENCE,
      failureCode: missingMismatch.code,
      reason: missingMismatch.message,
    }
  }
  return {
    category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
    failureCode: firstMismatch.code,
    reason: correlation.mismatches.map(m => `${m.code}: ${m.message}`).join('; '),
  }
}

function verifyObserverOnlyHost(record) {
  if (!record || typeof record !== 'object') return true
  if (record.hostKind && record.hostKind !== 'statusOnly') return false
  if (record.supportsJump === true) return false
  if (record.t3ThreadId !== undefined && record.t3ThreadId !== null && String(record.t3ThreadId).trim() !== '') {
    return false
  }
  return true
}

function verifyWorkingEvidence(working, { spec, sessionId, turnId, projectDir }) {
  if (!working || typeof working !== 'object') {
    return { ok: false, category: DSH_RESULT_CATEGORIES.MISSING_EVIDENCE, code: 'missing_working_evidence', reason: 'Missing working transition evidence.' }
  }
  if (!working.toolSignal) {
    return { ok: false, category: DSH_RESULT_CATEGORIES.MISSING_EVIDENCE, code: 'missing_tool_signal', reason: 'Missing working toolSignal.' }
  }
  if (!working.monitorSession) {
    return { ok: false, category: DSH_RESULT_CATEGORIES.MISSING_EVIDENCE, code: 'missing_monitor_session', reason: 'Missing working monitorSession.' }
  }
  if (!working.uiState) {
    return { ok: false, category: DSH_RESULT_CATEGORIES.MISSING_EVIDENCE, code: 'missing_ui_state', reason: 'Missing working uiState.' }
  }
  if (
    working.toolSignal.sessionId !== sessionId ||
    working.monitorSession.sessionId !== sessionId ||
    working.uiState.sessionId !== sessionId
  ) {
    return { ok: false, category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE, code: 'session_id_mismatch', reason: `Working evidence sessionId mismatch (expected ${sessionId}).` }
  }
  if (
    working.toolSignal.turnId !== turnId ||
    working.monitorSession.turnId !== turnId ||
    working.uiState.turnId !== turnId
  ) {
    return { ok: false, category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE, code: 'turn_id_mismatch', reason: `Working evidence turnId mismatch (expected ${turnId}).` }
  }
  if (working.monitorSession.state !== 'working' || working.uiState.status !== 'working' || working.uiState.visible !== true) {
    return {
      ok: false,
      category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
      code: 'working_state_mismatch',
      reason: `Expected working state across monitor/UI (got monitor=${working.monitorSession.state}, ui=${working.uiState.status}).`,
    }
  }
  if (working.toolSignal.entryKind && working.toolSignal.entryKind !== spec.entryPointId) {
    return {
      ok: false,
      category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
      code: 'invalid_signal_provenance',
      reason: `Working toolSignal entryKind (${working.toolSignal.entryKind}) != ${spec.entryPointId}.`,
    }
  }
  if (projectDir && working.monitorSession.projectPath && resolve(working.monitorSession.projectPath) !== resolve(projectDir)) {
    return {
      ok: false,
      category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
      code: 'project_path_outside_temp_project',
      reason: `Working monitorSession projectPath (${working.monitorSession.projectPath}) != temp project (${projectDir}).`,
    }
  }
  return { ok: true, category: DSH_RESULT_CATEGORIES.PASSED, code: null, reason: null }
}

function normalizeCategory(raw) {
  const valid = Object.values(DSH_RESULT_CATEGORIES)
  return valid.includes(raw) ? raw : DSH_RESULT_CATEGORIES.NOT_RUN
}

function summarizeClientEntry(spec, result, fallbackToolVersion = null) {
  if (!result || typeof result !== 'object') {
    return {
      entryPointId: spec.entryPointId,
      harness: spec.harness,
      profile: spec.profile,
      category: DSH_RESULT_CATEGORIES.NOT_RUN,
      ok: false,
      toolVersion: fallbackToolVersion,
      sessionId: null,
      turnId: null,
      failureCode: null,
      reason: 'Not executed.',
      stages: null,
    }
  }
  return {
    entryPointId: spec.entryPointId,
    harness: spec.harness,
    profile: spec.profile,
    category: normalizeCategory(result.category),
    ok: Boolean(result.ok),
    toolVersion: result.toolVersion ?? fallbackToolVersion,
    sessionId: result.sessionId ?? null,
    turnId: result.turnId ?? null,
    failureCode: result.failureCode ?? null,
    reason: result.reason ?? null,
    stages: result.stages ?? null,
    evidence: result.evidence ?? null,
  }
}

function rollupDshCategory(categories) {
  if (categories.includes(DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE)) {
    return DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE
  }
  if (categories.includes(DSH_RESULT_CATEGORIES.MISSING_EVIDENCE)) {
    return DSH_RESULT_CATEGORIES.MISSING_EVIDENCE
  }
  if (categories.includes(DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED)) {
    return DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED
  }
  if (categories.length > 0 && categories.every(c => c === DSH_RESULT_CATEGORIES.PASSED)) {
    return DSH_RESULT_CATEGORIES.PASSED
  }
  return DSH_RESULT_CATEGORIES.NOT_RUN
}

export function buildDshAcceptanceReport(inputs = {}, sanitizeOptions = {}) {
  const toolVersions = inputs.toolVersions ?? {}
  const webEntry = summarizeClientEntry(
    DSH_ENTRY_POINTS.WEB,
    inputs.webLifecycle,
    toolVersions['dsh-web'] ?? null,
  )
  const desktopEntry = summarizeClientEntry(
    DSH_ENTRY_POINTS.DESKTOP,
    inputs.desktopLifecycle,
    toolVersions['dsh-desktop'] ?? null,
  )
  const concurrentRaw = inputs.concurrentDual && typeof inputs.concurrentDual === 'object'
    ? inputs.concurrentDual
    : null
  const concurrentEntry = concurrentRaw
    ? {
        category: normalizeCategory(concurrentRaw.category),
        ok: Boolean(concurrentRaw.ok),
        failureCode: concurrentRaw.failureCode ?? null,
        reason: concurrentRaw.reason ?? null,
        checks: concurrentRaw.checks ?? null,
        desktopSessionId: concurrentRaw.desktop?.sessionId ?? null,
        webSessionId: concurrentRaw.web?.sessionId ?? null,
      }
    : {
        category: DSH_RESULT_CATEGORIES.NOT_RUN,
        ok: false,
        failureCode: null,
        reason: 'Not executed.',
        checks: null,
        desktopSessionId: null,
        webSessionId: null,
      }

  const allCategories = [webEntry.category, desktopEntry.category, concurrentEntry.category]
  const summary = {
    passed: allCategories.filter(c => c === DSH_RESULT_CATEGORIES.PASSED).length,
    missing_evidence: allCategories.filter(c => c === DSH_RESULT_CATEGORIES.MISSING_EVIDENCE).length,
    environment_blocked: allCategories.filter(c => c === DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED).length,
    functional_failure: allCategories.filter(c => c === DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE).length,
    not_run: allCategories.filter(c => c === DSH_RESULT_CATEGORIES.NOT_RUN).length,
  }

  const rawReport = {
    schemaVersion: 1,
    kind: 'dsh-dual-client-acceptance',
    overallCategory: rollupDshCategory(allCategories),
    toolVersions: {
      'dsh-web': webEntry.toolVersion,
      'dsh-desktop': desktopEntry.toolVersion,
    },
    entries: {
      [DSH_ENTRY_POINTS.WEB.entryPointId]: webEntry,
      [DSH_ENTRY_POINTS.DESKTOP.entryPointId]: desktopEntry,
    },
    concurrentDual: concurrentEntry,
    summary,
    cleanup: inputs.cleanup ?? null,
  }

  return sanitizeAcceptanceReport(rawReport, sanitizeOptions)
}

export function createDshAcceptanceDriver(options = {}) {
  const entryPoints = Object.freeze([DSH_ENTRY_POINTS.WEB, DSH_ENTRY_POINTS.DESKTOP])
  const exec = options.exec ?? defaultExec
  const homeDir = options.homeDir ?? homedir()
  const env = options.env ?? process.env
  const expectedAdapterPath = options.expectedAdapterPath ? resolve(options.expectedAdapterPath) : null
  const desktopAppPath = options.desktopAppPath ?? '/Applications/DeepSeek Harness.app'

  async function verifyPluginConfig(clientOrHarness, override = {}) {
    const spec = resolveEntrySpec(clientOrHarness)
    const dshHome = resolveDshHome(override.dshHome ?? options.dshHome, override.env ?? env, override.homeDir ?? homeDir)
    const configPath = join(dshHome, spec.configRelativePath)
    const expectedPath = override.expectedAdapterPath
      ? resolve(override.expectedAdapterPath)
      : expectedAdapterPath

    let st
    try {
      st = await lstat(configPath)
    } catch (error) {
      if (error?.code === 'ENOENT') {
        return {
          ok: false,
          category: DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED,
          code: 'missing_plugin_config',
          entryPointId: spec.entryPointId,
          harness: spec.harness,
          profile: spec.profile,
          configPath,
          pluginLoadedPath: null,
          reason: `DSH ${spec.shortLabel} plugin config not found at ${configPath}.`,
        }
      }
      return {
        ok: false,
        category: DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED,
        code: 'unreadable_plugin_config',
        entryPointId: spec.entryPointId,
        harness: spec.harness,
        profile: spec.profile,
        configPath,
        pluginLoadedPath: null,
        reason: `Unable to stat DSH ${spec.shortLabel} plugin config: ${error.message}`,
      }
    }

    if (st.isSymbolicLink()) {
      return {
        ok: false,
        category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        code: 'symlink_plugin_config',
        entryPointId: spec.entryPointId,
        harness: spec.harness,
        profile: spec.profile,
        configPath,
        pluginLoadedPath: null,
        reason: `DSH ${spec.shortLabel} plugin config at ${configPath} must not be a symlink.`,
      }
    }

    let raw
    try {
      raw = await readFile(configPath, 'utf8')
    } catch (error) {
      return {
        ok: false,
        category: DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED,
        code: 'unreadable_plugin_config',
        entryPointId: spec.entryPointId,
        harness: spec.harness,
        profile: spec.profile,
        configPath,
        pluginLoadedPath: null,
        reason: `Unable to read DSH ${spec.shortLabel} plugin config: ${error.message}`,
      }
    }

    const pluginPaths = parseDshPatchPluginPaths(raw)
    if (pluginPaths.length === 0) {
      return {
        ok: false,
        category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        code: 'missing_plugin_entry',
        entryPointId: spec.entryPointId,
        harness: spec.harness,
        profile: spec.profile,
        configPath,
        pluginLoadedPath: null,
        reason: `DSH ${spec.shortLabel} config does not register ${DSH_PLUGIN_ID}.`,
      }
    }

    if (pluginPaths.length > 1) {
      return {
        ok: false,
        category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        code: 'duplicate_plugin_entry',
        entryPointId: spec.entryPointId,
        harness: spec.harness,
        profile: spec.profile,
        configPath,
        pluginLoadedPath: pluginPaths[0],
        reason: `DSH ${spec.shortLabel} config contains duplicate ${DSH_PLUGIN_ID} registrations (${pluginPaths.length}).`,
      }
    }

    const pluginPath = pluginPaths[0]
    if (!isAbsolute(pluginPath) || !pluginPath.endsWith(DSH_ADAPTER_SUFFIX)) {
      return {
        ok: false,
        category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        code: 'invalid_plugin_path',
        entryPointId: spec.entryPointId,
        harness: spec.harness,
        profile: spec.profile,
        configPath,
        pluginLoadedPath: pluginPath,
        reason: `DSH ${spec.shortLabel} plugin path "${pluginPath}" must be an absolute path ending with ${DSH_ADAPTER_SUFFIX}.`,
      }
    }

    if (expectedPath && resolve(pluginPath) !== expectedPath) {
      return {
        ok: false,
        category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        code: 'unexpected_plugin_path',
        entryPointId: spec.entryPointId,
        harness: spec.harness,
        profile: spec.profile,
        configPath,
        pluginLoadedPath: pluginPath,
        reason: `DSH ${spec.shortLabel} plugin path (${pluginPath}) does not match expected bundled adapter (${expectedPath}).`,
      }
    }

    return {
      ok: true,
      category: DSH_RESULT_CATEGORIES.PASSED,
      code: null,
      entryPointId: spec.entryPointId,
      harness: spec.harness,
      profile: spec.profile,
      configPath,
      pluginLoadedPath: pluginPath,
      reason: null,
    }
  }

  async function probeTool(harness, ctx = {}) {
    const spec = resolveEntrySpec(harness)
    if (spec.profile === 'web' && typeof options.webProbe === 'function') {
      const custom = await options.webProbe(ctx)
      return {
        harness: spec.harness,
        entryPointId: spec.entryPointId,
        available: Boolean(custom?.available),
        authenticated: Boolean(custom?.authenticated),
        version: custom?.version ?? null,
        reason: custom?.reason ?? null,
      }
    }
    if (spec.profile === 'desktop' && typeof options.desktopProbe === 'function') {
      const custom = await options.desktopProbe(ctx)
      return {
        harness: spec.harness,
        entryPointId: spec.entryPointId,
        available: Boolean(custom?.available),
        authenticated: Boolean(custom?.authenticated),
        version: custom?.version ?? null,
        reason: custom?.reason ?? null,
      }
    }

    const probeEnv = ctx.env ?? env
    const probeHome = ctx.homeDir ?? homeDir
    const cfg = await verifyPluginConfig(spec.profile, { env: probeEnv, homeDir: probeHome })

    if (spec.profile === 'web') {
      const verRes = exec('dsh', ['--version'], { env: probeEnv, timeoutMs: 5000 })
      if (verRes.error || verRes.status !== 0) {
        return {
          harness: spec.harness,
          entryPointId: spec.entryPointId,
          available: false,
          authenticated: false,
          version: null,
          reason: `DSH Web CLI "dsh" is unavailable (${verRes.error?.code ?? `exit ${verRes.status}`}).`,
        }
      }
      const version = (verRes.stdout || verRes.stderr || '').trim().split(/\r?\n/)[0]?.trim() || 'detected'
      return {
        harness: spec.harness,
        entryPointId: spec.entryPointId,
        available: true,
        authenticated: cfg.ok,
        version,
        reason: cfg.ok ? null : cfg.reason,
      }
    }

    // Desktop does not rely on `dsh` CLI; probe Desktop app bundle + independent Desktop profile config
    const appInstalled = await pathExists(desktopAppPath)
    if (!appInstalled) {
      return {
        harness: spec.harness,
        entryPointId: spec.entryPointId,
        available: false,
        authenticated: false,
        version: null,
        reason: `DSH Desktop app not found at ${desktopAppPath}.`,
      }
    }
    const desktopVersion = await readDesktopAppVersion(desktopAppPath)
    return {
      harness: spec.harness,
      entryPointId: spec.entryPointId,
      available: true,
      authenticated: cfg.ok,
      version: desktopVersion,
      reason: cfg.ok ? null : cfg.reason,
    }
  }

  function createTasks(taskOptions = {}) {
    const invokesRealModel = taskOptions.invokesRealModel !== undefined
      ? Boolean(taskOptions.invokesRealModel)
      : true
    const includeConcurrent = taskOptions.includeConcurrent !== false
    const tasks = [
      {
        id: 'dsh-web-lifecycle',
        harness: DSH_ENTRY_POINTS.WEB.harness,
        entryKind: DSH_ENTRY_POINTS.WEB.entryPointId,
        taskKind: 'dsh-web-lifecycle',
        invokesRealModel,
        plannedInvocations: 1,
        estimatedCostUsd: invokesRealModel ? 0.05 : 0,
        expectedMonitorState: 'completed',
        expectedUiStatus: 'pending_review',
        expectedOutcome: 'completed',
      },
      {
        id: 'dsh-desktop-lifecycle',
        harness: DSH_ENTRY_POINTS.DESKTOP.harness,
        entryKind: DSH_ENTRY_POINTS.DESKTOP.entryPointId,
        taskKind: 'dsh-desktop-lifecycle',
        invokesRealModel,
        plannedInvocations: 1,
        estimatedCostUsd: invokesRealModel ? 0.05 : 0,
        expectedMonitorState: 'completed',
        expectedUiStatus: 'pending_review',
        expectedOutcome: 'completed',
      },
    ]

    if (includeConcurrent) {
      tasks.push(
        {
          id: 'dsh-dual-desktop-question',
          harness: DSH_ENTRY_POINTS.DESKTOP.harness,
          entryKind: DSH_ENTRY_POINTS.DESKTOP.entryPointId,
          taskKind: 'dsh-dual-concurrent',
          invokesRealModel,
          plannedInvocations: 1,
          estimatedCostUsd: invokesRealModel ? 0.05 : 0,
          expectedMonitorState: 'completed',
          expectedUiStatus: 'pending_review',
          expectedOutcome: 'completed',
        },
        {
          id: 'dsh-dual-web-file-approval',
          harness: DSH_ENTRY_POINTS.WEB.harness,
          entryKind: DSH_ENTRY_POINTS.WEB.entryPointId,
          taskKind: 'dsh-dual-concurrent',
          invokesRealModel,
          plannedInvocations: 1,
          estimatedCostUsd: invokesRealModel ? 0.05 : 0,
          expectedMonitorState: 'completed',
          expectedUiStatus: 'pending_review',
          expectedOutcome: 'completed',
        },
      )
    }

    return tasks
  }

  function getClientAdapter(spec) {
    return spec.profile === 'web' ? (options.webClient ?? null) : (options.desktopClient ?? null)
  }

  async function runClientLifecycle(clientOrHarness, context = {}) {
    const spec = resolveEntrySpec(clientOrHarness)
    const client = getClientAdapter(spec)
    const projectDir = context.projectDir ? resolve(context.projectDir) : null
    const profileDir = context.profileDir ? resolve(context.profileDir) : null
    const signal = context.signal ?? null
    const taskStartedAtMs = Number.isFinite(context.taskStartedAtMs) ? context.taskStartedAtMs : Date.now()

    const stages = {
      pluginConfig: null,
      pluginLoaded: null,
      create: null,
      working: null,
      completed: null,
      restartRecovery: null,
      cancelled: null,
      safeError: null,
    }

    const toolVersion = typeof client?.getVersion === 'function' ? await client.getVersion() : null

    const fail = (category, failureCode, reason, extra = {}) => ({
      ok: false,
      category,
      failureCode,
      reason,
      entryPointId: spec.entryPointId,
      harness: spec.harness,
      nativeHarness: spec.nativeHarness,
      profile: spec.profile,
      toolVersion,
      sessionId: extra.sessionId ?? null,
      turnId: extra.turnId ?? null,
      stages,
      invocations: extra.invocations ?? 0,
      costUsd: extra.costUsd ?? 0,
      evidence: extra.evidence ?? null,
    })

    if (!client) {
      return fail(
        DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED,
        'client_unavailable',
        `DSH ${spec.shortLabel} runtime client adapter is unavailable in this environment.`,
      )
    }

    if (!projectDir) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'missing_project_dir',
        'Isolated temporary projectDir is required for DSH lifecycle verification.',
      )
    }

    // 1. Plugin config check (strictly isolated to this profile)
    const cfg = await verifyPluginConfig(spec.profile, context)
    stages.pluginConfig = cfg
    if (!cfg.ok) {
      return fail(cfg.category, cfg.code, cfg.reason)
    }

    // 2. Runtime plugin loaded verification
    const loadedCheck = typeof client.checkPluginLoaded === 'function'
      ? await client.checkPluginLoaded({ configPath: cfg.configPath, profile: spec.profile, projectDir, signal })
      : { loaded: false, reason: 'Client missing checkPluginLoaded verification hook.' }
    stages.pluginLoaded = {
      ok: Boolean(loadedCheck?.loaded),
      pluginPath: loadedCheck?.pluginPath ?? null,
      reason: loadedCheck?.reason ?? null,
    }
    if (!stages.pluginLoaded.ok) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'plugin_not_loaded',
        loadedCheck?.reason ?? `DSH ${spec.shortLabel} did not load ${DSH_PLUGIN_ID}.`,
      )
    }
    if (loadedCheck.pluginPath && resolve(loadedCheck.pluginPath) !== resolve(cfg.pluginLoadedPath)) {
      stages.pluginLoaded.ok = false
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'plugin_path_mismatch',
        `Loaded plugin path (${loadedCheck.pluginPath}) != configured path (${cfg.pluginLoadedPath}).`,
      )
    }

    let totalInvocations = 0
    let totalCostUsd = 0

    const registerArtifacts = settled => {
      if (typeof context.registerTempPath !== 'function') return
      const artifacts = settled?.taskResult?.artifacts
      if (!Array.isArray(artifacts)) return
      for (const art of artifacts) {
        if (typeof art === 'string' && isPathInsideDir(art, projectDir)) {
          context.registerTempPath(art)
        }
      }
    }

    // 3. Create session & verify prefix + observer-only ownership + signal provenance
    const nativeSessionId = context.nativeSessionId ?? `dsh-accept-${spec.profile}-${randomUUID().slice(0, 8)}`
    const created = await client.createSession({
      projectDir,
      profileDir,
      nativeSessionId,
      registerTempPath: context.registerTempPath,
      registerChildPid: context.registerChildPid,
      signal,
    })
    if (!created || !created.sessionId || !created.toolSignal || !created.monitorSession || !created.uiState) {
      stages.create = { ok: false, code: 'missing_create_evidence' }
      return fail(
        DSH_RESULT_CATEGORIES.MISSING_EVIDENCE,
        'missing_create_evidence',
        `DSH ${spec.shortLabel} createSession did not return full create evidence (sessionId, toolSignal, monitorSession, uiState).`,
      )
    }

    const sessionId = created.sessionId
    if (!sessionId.startsWith(spec.sessionIdPrefix)) {
      stages.create = { ok: false, code: 'invalid_session_ownership', sessionId }
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'invalid_session_ownership',
        `DSH ${spec.shortLabel} sessionId "${sessionId}" must start with "${spec.sessionIdPrefix}".`,
        { sessionId },
      )
    }

    if (
      !verifyObserverOnlyHost(created) ||
      !verifyObserverOnlyHost(created.monitorSession) ||
      !verifyObserverOnlyHost(created.uiState)
    ) {
      stages.create = { ok: false, code: 'observer_only_host_violated', sessionId }
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'observer_only_host_violated',
        `DSH ${spec.shortLabel} session "${sessionId}" violated observer-only host isolation (must remain statusOnly with no T3 hijacking).`,
        { sessionId },
      )
    }

    if (
      created.toolSignal.entryKind !== spec.entryPointId ||
      (created.toolSignal.sourceKind && created.toolSignal.sourceKind !== spec.sourceKind) ||
      created.monitorSession.sessionId !== sessionId ||
      created.uiState.sessionId !== sessionId
    ) {
      stages.create = { ok: false, code: 'invalid_signal_provenance', sessionId }
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'invalid_signal_provenance',
        `DSH ${spec.shortLabel} create signal provenance or session alignment failed.`,
        { sessionId },
      )
    }

    stages.create = {
      ok: true,
      sessionId,
      nativeSessionId,
      hostKind: created.hostKind ?? 'statusOnly',
    }

    // 4. Working + Completed turn (with full 4-way correlation)
    const completeTurnId = `turn-complete-${randomUUID().slice(0, 8)}`
    const completeRun = await client.runTurn({
      sessionId,
      turnId: completeTurnId,
      action: 'complete',
      projectDir,
      registerTempPath: context.registerTempPath,
      registerChildPid: context.registerChildPid,
      signal,
    })
    registerArtifacts(completeRun?.settled)
    totalInvocations += Number.isInteger(completeRun?.invocations) ? completeRun.invocations : 0
    totalCostUsd += Number.isFinite(completeRun?.costUsd) ? completeRun.costUsd : 0

    const workingCheck = verifyWorkingEvidence(completeRun?.working, {
      spec,
      sessionId,
      turnId: completeTurnId,
      projectDir,
    })
    stages.working = workingCheck
    if (!workingCheck.ok) {
      return fail(workingCheck.category, workingCheck.code, workingCheck.reason, {
        sessionId,
        turnId: completeTurnId,
        invocations: totalInvocations,
        costUsd: totalCostUsd,
      })
    }

    const completeCorrelation = correlateTurnEvidence(completeRun?.settled, {
      harness: spec.harness,
      entryKind: spec.entryPointId,
      expectedMonitorState: 'completed',
      expectedUiStatus: 'pending_review',
      expectedOutcome: 'completed',
      projectDir,
      taskStartedAtMs,
    })
    stages.completed = {
      ok: completeCorrelation.matched,
      turnId: completeTurnId,
      correlation: completeCorrelation,
    }
    if (!completeCorrelation.matched) {
      const classified = classifyCorrelationFailure(completeCorrelation)
      return fail(classified.category, classified.failureCode, classified.reason, {
        sessionId,
        turnId: completeTurnId,
        invocations: totalInvocations,
        costUsd: totalCostUsd,
        evidence: completeRun?.settled ?? null,
      })
    }

    // 5. Exit/restart & recovery: retain pending item, preserve timestamp/host, zero duplicate notifications
    const restartRes = await client.restartAndRecover({
      sessionId,
      turnId: completeTurnId,
      pendingKind: 'pending_review',
      projectDir,
      profileDir,
      instance: context.instance ?? null,
      signal,
    })
    if (!restartRes?.beforeRestart || !restartRes?.afterRestart) {
      stages.restartRecovery = { ok: false, code: 'missing_restart_evidence' }
      return fail(
        DSH_RESULT_CATEGORIES.MISSING_EVIDENCE,
        'missing_restart_evidence',
        `DSH ${spec.shortLabel} restartAndRecover missing beforeRestart/afterRestart evidence.`,
        { sessionId, turnId: completeTurnId, invocations: totalInvocations, costUsd: totalCostUsd },
      )
    }

    const { beforeRestart, afterRestart } = restartRes
    const duplicateNotifications = Math.max(0, (afterRestart.notificationCount ?? 0) - (beforeRestart.notificationCount ?? 0))
    if (duplicateNotifications > 0) {
      stages.restartRecovery = {
        ok: false,
        code: 'restart_duplicate_notification',
        duplicateNotifications,
      }
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'restart_duplicate_notification',
        `DSH ${spec.shortLabel} emitted ${duplicateNotifications} duplicate notification(s) after restart.`,
        { sessionId, turnId: completeTurnId, invocations: totalInvocations, costUsd: totalCostUsd },
      )
    }

    if (
      afterRestart.pendingCount !== beforeRestart.pendingCount ||
      afterRestart.pendingCount <= 0 ||
      beforeRestart.pendingTurnId !== completeTurnId ||
      afterRestart.pendingTurnId !== completeTurnId ||
      !Number.isFinite(beforeRestart.stateSince) ||
      afterRestart.stateSince !== beforeRestart.stateSince ||
      afterRestart.hostOwnershipPreserved === false ||
      afterRestart.monitorSession?.sessionId !== sessionId ||
      afterRestart.monitorSession?.turnId !== completeTurnId ||
      afterRestart.uiState?.sessionId !== sessionId ||
      afterRestart.uiState?.turnId !== completeTurnId ||
      afterRestart.uiState?.visible !== true ||
      afterRestart.uiState?.status !== 'pending_review' ||
      !verifyObserverOnlyHost(afterRestart.monitorSession) ||
      !verifyObserverOnlyHost(afterRestart.uiState)
    ) {
      stages.restartRecovery = {
        ok: false,
        code: 'restart_pending_state_mismatch',
        duplicateNotifications: 0,
      }
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'restart_pending_state_mismatch',
        `DSH ${spec.shortLabel} failed to preserve pending item, original timestamp, or host ownership across restart.`,
        { sessionId, turnId: completeTurnId, invocations: totalInvocations, costUsd: totalCostUsd },
      )
    }

    stages.restartRecovery = {
      ok: true,
      pendingCount: afterRestart.pendingCount,
      pendingTurnId: afterRestart.pendingTurnId,
      duplicateNotifications: 0,
      stateSincePreserved: true,
      hostOwnershipPreserved: true,
    }

    // 6. Cancelled turn verification
    const cancelTurnId = `turn-cancel-${randomUUID().slice(0, 8)}`
    const cancelRun = await client.runTurn({
      sessionId,
      turnId: cancelTurnId,
      action: 'cancel',
      projectDir,
      registerTempPath: context.registerTempPath,
      registerChildPid: context.registerChildPid,
      signal,
    })
    registerArtifacts(cancelRun?.settled)
    totalInvocations += Number.isInteger(cancelRun?.invocations) ? cancelRun.invocations : 0
    totalCostUsd += Number.isFinite(cancelRun?.costUsd) ? cancelRun.costUsd : 0

    const cancelExpectedMonitorState = cancelRun?.settled?.monitorSession?.state === 'idle' ? 'idle' : 'cancelled'
    const cancelCorrelation = correlateTurnEvidence(cancelRun?.settled, {
      harness: spec.harness,
      entryKind: spec.entryPointId,
      expectedMonitorState: cancelExpectedMonitorState,
      expectedUiStatus: 'cancelled',
      expectedOutcome: 'cancelled',
      projectDir,
      taskStartedAtMs,
    })
    stages.cancelled = {
      ok: cancelCorrelation.matched,
      turnId: cancelTurnId,
      correlation: cancelCorrelation,
    }
    if (!cancelCorrelation.matched) {
      const classified = classifyCorrelationFailure(cancelCorrelation)
      return fail(classified.category, classified.failureCode, classified.reason, {
        sessionId,
        turnId: cancelTurnId,
        invocations: totalInvocations,
        costUsd: totalCostUsd,
        evidence: cancelRun?.settled ?? null,
      })
    }

    // 7. Optional safe error verification (only when safely triggerable)
    if (context.includeSafeError !== false) {
      const errorTurnId = `turn-error-${randomUUID().slice(0, 8)}`
      const errorRun = await client.runTurn({
        sessionId,
        turnId: errorTurnId,
        action: 'safe_error',
        projectDir,
        registerTempPath: context.registerTempPath,
        registerChildPid: context.registerChildPid,
        signal,
      })
      registerArtifacts(errorRun?.settled)
      if (errorRun?.safeErrorUnsupported) {
        stages.safeError = {
          ok: true,
          status: 'skipped_unsafe',
          reason: errorRun.reason ?? 'Safe error cannot be triggered safely in this environment.',
        }
      } else {
        totalInvocations += Number.isInteger(errorRun?.invocations) ? errorRun.invocations : 0
        totalCostUsd += Number.isFinite(errorRun?.costUsd) ? errorRun.costUsd : 0
        const errorCorrelation = correlateTurnEvidence(errorRun?.settled, {
          harness: spec.harness,
          entryKind: spec.entryPointId,
          expectedMonitorState: 'error',
          expectedUiStatus: 'error',
          expectedOutcome: 'error',
          projectDir,
          taskStartedAtMs,
        })
        stages.safeError = {
          ok: errorCorrelation.matched,
          status: errorCorrelation.matched ? 'verified' : 'failed',
          turnId: errorTurnId,
          correlation: errorCorrelation,
        }
        if (!errorCorrelation.matched) {
          const classified = classifyCorrelationFailure(errorCorrelation)
          return fail(classified.category, classified.failureCode, classified.reason, {
            sessionId,
            turnId: errorTurnId,
            invocations: totalInvocations,
            costUsd: totalCostUsd,
            evidence: errorRun?.settled ?? null,
          })
        }
      }
    }

    return {
      ok: true,
      category: DSH_RESULT_CATEGORIES.PASSED,
      failureCode: null,
      reason: null,
      entryPointId: spec.entryPointId,
      harness: spec.harness,
      nativeHarness: spec.nativeHarness,
      profile: spec.profile,
      toolVersion,
      sessionId,
      turnId: completeTurnId,
      stages,
      invocations: totalInvocations,
      costUsd: totalCostUsd,
      evidence: {
        ...completeRun.settled,
        dshEntryPoint: spec.entryPointId,
        dshProfile: spec.profile,
        toolVersion,
        lifecycleStages: {
          pluginConfig: true,
          pluginLoaded: true,
          create: true,
          working: true,
          completed: true,
          cancelled: true,
          restartRecovery: {
            retainedPending: true,
            duplicateNotifications: 0,
          },
          safeError: stages.safeError?.status ?? 'not_requested',
        },
      },
    }
  }

  async function runConcurrentDualClientCheck(context = {}) {
    const projectDir = context.projectDir ? resolve(context.projectDir) : null
    const signal = context.signal ?? null
    const taskStartedAtMs = Number.isFinite(context.taskStartedAtMs) ? context.taskStartedAtMs : Date.now()
    const targetRelativePath = context.targetRelativePath ?? `dsh-web-approved-${randomUUID().slice(0, 8)}.txt`
    const expectedContent = context.expectedContent ?? `agentdeck-dsh-approval-verified:${randomUUID().slice(0, 8)}\n`
    const nativeSessionId = context.nativeSessionId ?? `dsh-dual-shared-${randomUUID().slice(0, 8)}`
    const desktopTurnId = context.desktopTurnId ?? `desktop-q-${randomUUID().slice(0, 8)}`
    const webTurnId = context.webTurnId ?? `web-approve-${randomUUID().slice(0, 8)}`

    const checks = {
      simultaneousRemindersCoexisted: false,
      fileAbsentBeforeApproval: false,
      webApprovalRetainedAfterDesktopAnswer: false,
      fileAbsentAfterDesktopAnswerBeforeWebApproval: false,
      fileCreatedInsideProjectWithExactContent: false,
      desktopStateIsolatedAfterWebApproval: false,
    }

    const fail = (category, failureCode, reason, extra = {}) => ({
      ok: false,
      category,
      failureCode,
      reason,
      checks,
      desktop: extra.desktop ?? null,
      web: extra.web ?? null,
      invocations: extra.invocations ?? 0,
      costUsd: extra.costUsd ?? 0,
    })

    if (!projectDir) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'missing_project_dir',
        'Isolated temporary projectDir is required for DSH concurrent dual-client verification.',
      )
    }

    const resolvedTarget = resolve(projectDir, targetRelativePath)
    if (!isPathInsideDir(resolvedTarget, projectDir)) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'target_path_outside_project',
        `Requested file path "${targetRelativePath}" escapes this run's isolated temporary project directory.`,
      )
    }

    const webClient = options.webClient ?? null
    const desktopClient = options.desktopClient ?? null
    if (!webClient || !desktopClient) {
      const missingSides = [
        !webClient ? DSH_ENTRY_POINTS.WEB.entryPointId : null,
        !desktopClient ? DSH_ENTRY_POINTS.DESKTOP.entryPointId : null,
      ].filter(Boolean)
      return fail(
        DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED,
        'dual_client_prerequisite_missing',
        `Both DSH Web and DSH Desktop clients are required independently; missing: ${missingSides.join(', ')}.`,
      )
    }

    // Independently verify BOTH plugin configs before launching concurrent check
    const [webCfg, desktopCfg] = await Promise.all([
      verifyPluginConfig('web', context),
      verifyPluginConfig('desktop', context),
    ])
    if (!webCfg.ok) {
      return fail(webCfg.category, webCfg.code, webCfg.reason)
    }
    if (!desktopCfg.ok) {
      return fail(desktopCfg.category, desktopCfg.code, desktopCfg.reason)
    }

    if (typeof context.registerTempPath === 'function') {
      context.registerTempPath(resolvedTarget)
    }

    // Ensure clean pre-condition: target file does not pre-exist before starting the concurrent step
    if (await pathExists(resolvedTarget)) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'file_preexisted_before_test',
        `Target file "${resolvedTarget}" already existed before concurrent check started.`,
      )
    }

    // Step A: Simultaneously raise Desktop question AND Web file-creation approval request
    const [desktopQuestion, webApprovalReq] = await Promise.all([
      desktopClient.raiseQuestion({
        nativeSessionId,
        turnId: desktopTurnId,
        questionPrompt: context.questionPrompt ?? 'Confirm the release verification label to proceed.',
        projectDir,
        registerTempPath: context.registerTempPath,
        registerChildPid: context.registerChildPid,
        signal,
      }),
      webClient.requestFileCreation({
        nativeSessionId,
        turnId: webTurnId,
        targetRelativePath,
        expectedContent,
        projectDir,
        registerTempPath: context.registerTempPath,
        registerChildPid: context.registerChildPid,
        signal,
      }),
    ])

    if (
      !desktopQuestion?.sessionId ||
      !desktopQuestion?.toolSignal ||
      !desktopQuestion?.monitorSession ||
      !desktopQuestion?.uiState ||
      !webApprovalReq?.sessionId ||
      !webApprovalReq?.toolSignal ||
      !webApprovalReq?.monitorSession ||
      !webApprovalReq?.uiState
    ) {
      return fail(
        DSH_RESULT_CATEGORIES.MISSING_EVIDENCE,
        'missing_concurrent_reminder_evidence',
        'Missing required toolSignal, monitorSession, or uiState evidence from Desktop question or Web approval request.',
      )
    }

    const desktopSessionId = desktopQuestion.sessionId
    const webSessionId = webApprovalReq.sessionId
    if (
      !desktopSessionId.startsWith(DSH_ENTRY_POINTS.DESKTOP.sessionIdPrefix) ||
      !webSessionId.startsWith(DSH_ENTRY_POINTS.WEB.sessionIdPrefix) ||
      desktopSessionId === webSessionId
    ) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'invalid_dual_session_ownership',
        `Dual-client session ownership invalid (desktop=${desktopSessionId}, web=${webSessionId}).`,
      )
    }

    if (
      !verifyObserverOnlyHost(desktopQuestion.monitorSession) ||
      !verifyObserverOnlyHost(desktopQuestion.uiState) ||
      !verifyObserverOnlyHost(webApprovalReq.monitorSession) ||
      !verifyObserverOnlyHost(webApprovalReq.uiState)
    ) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'observer_only_host_violated',
        'DSH dual-client sessions must remain observer-only (statusOnly) without T3 hijacking.',
      )
    }

    const reminderAligned =
      desktopQuestion.toolSignal.sessionId === desktopSessionId &&
      desktopQuestion.monitorSession.sessionId === desktopSessionId &&
      desktopQuestion.uiState.sessionId === desktopSessionId &&
      desktopQuestion.toolSignal.turnId === desktopTurnId &&
      desktopQuestion.monitorSession.turnId === desktopTurnId &&
      desktopQuestion.uiState.turnId === desktopTurnId &&
      desktopQuestion.toolSignal.entryKind === DSH_ENTRY_POINTS.DESKTOP.entryPointId &&
      webApprovalReq.toolSignal.sessionId === webSessionId &&
      webApprovalReq.monitorSession.sessionId === webSessionId &&
      webApprovalReq.uiState.sessionId === webSessionId &&
      webApprovalReq.toolSignal.turnId === webTurnId &&
      webApprovalReq.monitorSession.turnId === webTurnId &&
      webApprovalReq.uiState.turnId === webTurnId &&
      webApprovalReq.toolSignal.entryKind === DSH_ENTRY_POINTS.WEB.entryPointId

    if (!reminderAligned) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'invalid_signal_provenance',
        'Concurrent Desktop question and Web approval reminder signals did not align on sessionId, turnId, and entryKind.',
      )
    }

    const desktopReminderVisible =
      desktopQuestion.reminderActive === true &&
      desktopQuestion.blockerKind === 'user_question' &&
      desktopQuestion.monitorSession.state === 'waiting_input' &&
      desktopQuestion.uiState.visible === true &&
      desktopQuestion.uiState.status === 'waiting_input'

    const webReminderVisible =
      webApprovalReq.reminderActive === true &&
      webApprovalReq.blockerKind === 'permission_approval' &&
      webApprovalReq.monitorSession.state === 'waiting_input' &&
      webApprovalReq.uiState.visible === true &&
      webApprovalReq.uiState.status === 'waiting_input'

    if (!desktopReminderVisible || !webReminderVisible) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'reminders_did_not_coexist',
        `Expected Desktop question and Web approval reminders to coexist simultaneously (desktop=${desktopReminderVisible}, web=${webReminderVisible}).`,
      )
    }
    checks.simultaneousRemindersCoexisted = true

    // Step B: Pre-approval real disk guard — target file MUST NOT exist before approval!
    if (await pathExists(resolvedTarget)) {
      checks.fileAbsentBeforeApproval = false
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'file_created_before_approval',
        `Target file "${resolvedTarget}" already exists on disk before Web approval was granted.`,
      )
    }
    checks.fileAbsentBeforeApproval = true

    // Step C: Answer Desktop's question -> Desktop settles while Web's approval stays active & file remains absent
    const desktopAnswered = await desktopClient.answerQuestion({
      sessionId: desktopSessionId,
      turnId: desktopTurnId,
      answer: context.questionAnswer ?? 'Proceed with isolated verification.',
      projectDir,
      registerTempPath: context.registerTempPath,
      registerChildPid: context.registerChildPid,
      signal,
    })
    if (typeof context.registerTempPath === 'function' && Array.isArray(desktopAnswered?.taskResult?.artifacts)) {
      for (const art of desktopAnswered.taskResult.artifacts) {
        if (typeof art === 'string' && isPathInsideDir(art, projectDir)) {
          context.registerTempPath(art)
        }
      }
    }

    const desktopCorrelation = correlateTurnEvidence(
      {
        toolSignal: desktopAnswered?.toolSignal ?? null,
        monitorSession: desktopAnswered?.monitorSession ?? null,
        uiState: desktopAnswered?.uiState ?? null,
        taskResult: desktopAnswered?.taskResult ?? null,
      },
      {
        harness: DSH_ENTRY_POINTS.DESKTOP.harness,
        entryKind: DSH_ENTRY_POINTS.DESKTOP.entryPointId,
        expectedMonitorState: 'completed',
        expectedUiStatus: 'pending_review',
        expectedOutcome: 'completed',
        projectDir,
        taskStartedAtMs,
      },
    )
    if (!desktopCorrelation.matched) {
      const classified = classifyCorrelationFailure(desktopCorrelation)
      return fail(classified.category, classified.failureCode, classified.reason, {
        desktop: { sessionId: desktopSessionId, turnId: desktopTurnId, correlation: desktopCorrelation },
      })
    }

    const webStateAfterDesktopAnswer = await webClient.inspectState({
      sessionId: webSessionId,
      turnId: webTurnId,
      projectDir,
    })
    const webStillWaitingApproval =
      webStateAfterDesktopAnswer?.sessionId === webSessionId &&
      webStateAfterDesktopAnswer?.turnId === webTurnId &&
      webStateAfterDesktopAnswer?.reminderActive === true &&
      webStateAfterDesktopAnswer?.blockerKind === 'permission_approval' &&
      webStateAfterDesktopAnswer?.monitorSession?.state === 'waiting_input' &&
      webStateAfterDesktopAnswer?.uiState?.visible === true &&
      webStateAfterDesktopAnswer?.uiState?.status === 'waiting_input'

    if (!webStillWaitingApproval) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'web_approval_dropped_after_desktop_answer',
        'Answering Desktop question caused Web permission approval reminder to disappear or lose waiting_input state.',
      )
    }
    checks.webApprovalRetainedAfterDesktopAnswer = true

    if (await pathExists(resolvedTarget)) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'file_created_before_approval',
        `Target file "${resolvedTarget}" appeared on disk after Desktop answer before Web approval.`,
      )
    }
    checks.fileAbsentAfterDesktopAnswerBeforeWebApproval = true

    // Capture Desktop's independent post-answer snapshot before approving Web
    const desktopBeforeWebApproval = await desktopClient.inspectState({
      sessionId: desktopSessionId,
      turnId: desktopTurnId,
      projectDir,
    })

    // Step D: Approve Web's file creation request -> verify exact disk path & content + Web 4-way correlation + Desktop isolation
    const webApproved = await webClient.approveFileCreation({
      sessionId: webSessionId,
      turnId: webTurnId,
      targetPath: resolvedTarget,
      expectedContent,
      projectDir,
      registerTempPath: context.registerTempPath,
      registerChildPid: context.registerChildPid,
      signal,
    })

    let targetStat
    try {
      targetStat = await lstat(resolvedTarget)
    } catch {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'approved_file_missing',
        `Approved file "${resolvedTarget}" was not created on disk after Web approval.`,
      )
    }
    if (targetStat.isSymbolicLink() || !targetStat.isFile()) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'approved_file_invalid_type',
        `Approved artifact "${resolvedTarget}" must be a regular file inside the temporary project.`,
      )
    }

    const [realProjectDir, realTargetPath] = await Promise.all([
      realpath(projectDir),
      realpath(resolvedTarget),
    ])
    if (!isPathInsideDir(realTargetPath, realProjectDir)) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'target_path_outside_project',
        `Approved file realpath "${realTargetPath}" escaped temporary project "${realProjectDir}".`,
      )
    }

    const actualContent = await readFile(resolvedTarget, 'utf8')
    if (actualContent !== expectedContent) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'file_content_mismatch',
        `Approved file content mismatch at "${resolvedTarget}".`,
      )
    }

    const reportedArtifacts = Array.isArray(webApproved?.taskResult?.artifacts)
      ? webApproved.taskResult.artifacts
      : []
    const artifactMatched = await (async () => {
      for (const art of reportedArtifacts) {
        if (typeof art !== 'string' || !art.trim()) continue
        try {
          if ((await realpath(art)) === realTargetPath) return true
        } catch {
          if (resolve(art) === resolvedTarget) return true
        }
      }
      return false
    })()
    if (!artifactMatched) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'approved_file_not_in_task_artifacts',
        `Web taskResult.artifacts did not include approved file "${resolvedTarget}".`,
      )
    }
    checks.fileCreatedInsideProjectWithExactContent = true

    const webCorrelation = correlateTurnEvidence(
      {
        toolSignal: webApproved?.toolSignal ?? null,
        monitorSession: webApproved?.monitorSession ?? null,
        uiState: webApproved?.uiState ?? null,
        taskResult: webApproved?.taskResult ?? null,
      },
      {
        harness: DSH_ENTRY_POINTS.WEB.harness,
        entryKind: DSH_ENTRY_POINTS.WEB.entryPointId,
        expectedMonitorState: 'completed',
        expectedUiStatus: 'pending_review',
        expectedOutcome: 'completed',
        projectDir,
        taskStartedAtMs,
      },
    )
    if (!webCorrelation.matched) {
      const classified = classifyCorrelationFailure(webCorrelation)
      return fail(classified.category, classified.failureCode, classified.reason, {
        desktop: { sessionId: desktopSessionId, turnId: desktopTurnId, correlation: desktopCorrelation },
        web: { sessionId: webSessionId, turnId: webTurnId, correlation: webCorrelation },
      })
    }

    // Verify Desktop's independent state was completely untouched by Web's approval and completion
    const desktopAfterWebApproval = await desktopClient.inspectState({
      sessionId: desktopSessionId,
      turnId: desktopTurnId,
      projectDir,
    })

    const desktopStateUnchanged =
      desktopAfterWebApproval?.sessionId === desktopBeforeWebApproval?.sessionId &&
      desktopAfterWebApproval?.turnId === desktopBeforeWebApproval?.turnId &&
      desktopAfterWebApproval?.status === desktopBeforeWebApproval?.status &&
      desktopAfterWebApproval?.pendingReview === desktopBeforeWebApproval?.pendingReview &&
      desktopAfterWebApproval?.readConfirmed === desktopBeforeWebApproval?.readConfirmed &&
      desktopAfterWebApproval?.notificationCount === desktopBeforeWebApproval?.notificationCount &&
      desktopAfterWebApproval?.reminderActive === desktopBeforeWebApproval?.reminderActive &&
      desktopAfterWebApproval?.blockerKind === desktopBeforeWebApproval?.blockerKind

    if (!desktopStateUnchanged) {
      return fail(
        DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE,
        'desktop_state_mutated_by_web_approval',
        'Approving Web file request mutated Desktop independent session state or notification count.',
        {
          desktop: { sessionId: desktopSessionId, turnId: desktopTurnId, correlation: desktopCorrelation },
          web: { sessionId: webSessionId, turnId: webTurnId, correlation: webCorrelation },
        },
      )
    }
    checks.desktopStateIsolatedAfterWebApproval = true

    const totalInvocations =
      (Number.isInteger(desktopAnswered?.invocations) ? desktopAnswered.invocations : 0) +
      (Number.isInteger(webApproved?.invocations) ? webApproved.invocations : 0)
    const totalCostUsd =
      (Number.isFinite(desktopAnswered?.costUsd) ? desktopAnswered.costUsd : 0) +
      (Number.isFinite(webApproved?.costUsd) ? webApproved.costUsd : 0)

    return {
      ok: true,
      category: DSH_RESULT_CATEGORIES.PASSED,
      failureCode: null,
      reason: null,
      checks,
      targetPath: resolvedTarget,
      invocations: totalInvocations,
      costUsd: totalCostUsd,
      desktop: {
        entryPointId: DSH_ENTRY_POINTS.DESKTOP.entryPointId,
        harness: DSH_ENTRY_POINTS.DESKTOP.harness,
        sessionId: desktopSessionId,
        turnId: desktopTurnId,
        correlation: desktopCorrelation,
        evidence: {
          toolSignal: desktopAnswered.toolSignal,
          monitorSession: desktopAnswered.monitorSession,
          uiState: desktopAnswered.uiState,
          taskResult: desktopAnswered.taskResult,
          concurrentChecks: { ...checks },
        },
      },
      web: {
        entryPointId: DSH_ENTRY_POINTS.WEB.entryPointId,
        harness: DSH_ENTRY_POINTS.WEB.harness,
        sessionId: webSessionId,
        turnId: webTurnId,
        correlation: webCorrelation,
        evidence: {
          toolSignal: webApproved.toolSignal,
          monitorSession: webApproved.monitorSession,
          uiState: webApproved.uiState,
          taskResult: webApproved.taskResult,
          concurrentChecks: { ...checks },
        },
      },
    }
  }

  const concurrentRunCache = new Map()

  function translateDriverOutcome(res, sideKey = null, chargeUsage = true) {
    if (!res) {
      throw new Error('functional_failure:empty_dsh_result: DSH driver produced no result.')
    }
    if (res.category === DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED) {
      return {
        environmentBlocked: true,
        reason: res.reason ?? 'DSH environment prerequisite unavailable.',
        invocations: chargeUsage ? (res.invocations ?? 0) : 0,
        costUsd: chargeUsage ? (res.costUsd ?? 0) : 0,
        evidence: sideKey ? (res[sideKey]?.evidence ?? null) : (res.evidence ?? null),
      }
    }
    if (!res.ok) {
      const err = new Error(`[${res.category}:${res.failureCode ?? 'unknown'}] ${res.reason ?? 'DSH verification failed.'}`)
      err.category = res.category
      err.failureCode = res.failureCode ?? null
      throw err
    }
    const evidence = sideKey ? res[sideKey]?.evidence : res.evidence
    return {
      invocations: chargeUsage ? (res.invocations ?? 0) : 0,
      costUsd: chargeUsage ? (res.costUsd ?? 0) : 0,
      evidence,
    }
  }

  async function runScopedDriverTask(profile, ctx = {}) {
    const task = ctx.task ?? {}
    const taskKind = task.taskKind ?? task.id
    const sharedCtx = {
      projectDir: ctx.projectDir,
      profileDir: ctx.profileDir,
      instance: ctx.instance ?? null,
      registerChildPid: ctx.registerChildPid,
      registerTempPath: ctx.registerTempPath,
      signal: ctx.signal ?? null,
      includeSafeError: task.includeSafeError,
    }

    if (taskKind === 'dsh-dual-concurrent') {
      const cacheKey = `${ctx.instance?.runID ?? 'run'}:${ctx.projectDir ? resolve(ctx.projectDir) : 'none'}`
      let entry = concurrentRunCache.get(cacheKey)
      if (!entry) {
        entry = {
          promise: runConcurrentDualClientCheck(sharedCtx),
          usageCharged: false,
        }
        concurrentRunCache.set(cacheKey, entry)
      }
      const dualResult = await entry.promise
      const shouldCharge = !entry.usageCharged
      entry.usageCharged = true
      return translateDriverOutcome(dualResult, profile, shouldCharge)
    }

    const lifecycleResult = await runClientLifecycle(profile, sharedCtx)
    return translateDriverOutcome(lifecycleResult, null, true)
  }

  async function runWebTask(ctx = {}) {
    return runScopedDriverTask('web', ctx)
  }

  async function runDesktopTask(ctx = {}) {
    return runScopedDriverTask('desktop', ctx)
  }

  return {
    entryPoints,
    verifyPluginConfig,
    probeTool,
    createTasks,
    runClientLifecycle,
    runConcurrentDualClientCheck,
    buildReport: (inputs, sanitizeOptions = {}) => buildDshAcceptanceReport(inputs, { homeDir, ...sanitizeOptions }),
    drivers: {
      [DSH_ENTRY_POINTS.WEB.harness]: runWebTask,
      [DSH_ENTRY_POINTS.DESKTOP.harness]: runDesktopTask,
    },
  }
}
