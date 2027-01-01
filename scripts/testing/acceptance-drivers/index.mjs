import { readFile } from 'node:fs/promises'
import { homedir } from 'node:os'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { defaultProbeToolAvailability } from '../real-acceptance-runner.mjs'
import {
  ANTIGRAVITY_HARNESS,
  buildAntigravityAcceptanceTasks,
  createAntigravityAcceptanceDriver,
  probeAntigravityAvailability,
} from './antigravity.mjs'
import {
  CLAUDE_HARNESS_ID,
  createClaudeCodeAcceptanceDriver,
  createClaudeDefaultTasks,
  probeClaudeCodeAvailability,
} from './claude-code.mjs'
import {
  CODEX_HARNESS,
  buildCodexAcceptanceTaskPlan,
  createCodexAcceptanceDriver,
  probeCodexAvailability,
} from './codex.mjs'
import {
  DSH_ENTRY_POINTS,
  createDshAcceptanceDriver,
} from './dsh.mjs'
import {
  HERMES_ENTRY_POINT,
  createHermesAcceptanceDriver,
  createHermesAcceptanceTasks,
} from './hermes.mjs'
import {
  OPENCLAW_HARNESS,
  createOpenClawAcceptanceDriver,
  createOpenClawAcceptanceTasks,
  probeOpenClawEnvironment,
} from './openclaw.mjs'
import {
  PI_HARNESS,
  createPiAcceptanceDriver,
  createPiAcceptanceTasks,
} from './pi.mjs'

const REPO_ROOT = fileURLToPath(new URL('../../..', import.meta.url))

export const SUPPORTED_HARNESSES_MANIFEST_PATH = resolve(
  REPO_ROOT,
  'docs/testing/supported-harnesses.json',
)

export const MANIFEST_TO_RUNNER_HARNESS = Object.freeze({
  claude: CLAUDE_HARNESS_ID,
  codex: CODEX_HARNESS,
  agy: ANTIGRAVITY_HARNESS,
  pi: PI_HARNESS,
  dsh: DSH_ENTRY_POINTS.WEB.harness,
  'dsh-desktop': DSH_ENTRY_POINTS.DESKTOP.harness,
  openclaw: OPENCLAW_HARNESS,
  hermes: HERMES_ENTRY_POINT.harness,
})

export const RUNNER_TO_MANIFEST_HARNESS = Object.freeze({
  [CLAUDE_HARNESS_ID]: 'claude',
  [CODEX_HARNESS]: 'codex',
  [ANTIGRAVITY_HARNESS]: 'agy',
  [PI_HARNESS]: 'pi',
  [DSH_ENTRY_POINTS.WEB.harness]: 'dsh',
  [DSH_ENTRY_POINTS.DESKTOP.harness]: 'dsh-desktop',
  [OPENCLAW_HARNESS]: 'openclaw',
  [HERMES_ENTRY_POINT.harness]: 'hermes',
})

export const DRIVER_MODULE_BY_HARNESS = Object.freeze({
  claude: 'scripts/testing/acceptance-drivers/claude-code.mjs',
  codex: 'scripts/testing/acceptance-drivers/codex.mjs',
  antigravity: 'scripts/testing/acceptance-drivers/antigravity.mjs',
  pi: 'scripts/testing/acceptance-drivers/pi.mjs',
  'dsh-web': 'scripts/testing/acceptance-drivers/dsh.mjs',
  'dsh-desktop': 'scripts/testing/acceptance-drivers/dsh.mjs',
  openclaw: 'scripts/testing/acceptance-drivers/openclaw.mjs',
  hermes: 'scripts/testing/acceptance-drivers/hermes.mjs',
})

export const CORE_LIFECYCLE_REQUIREMENTS = Object.freeze([
  'start',
  'work',
  'finish',
  'cancel',
  'restart_recovery',
])

export const DELEGATED_TO_ISOLATED_REPLAY = Object.freeze([
  'millisecond_out_of_order',
  'corrupted_db',
  'ttl_24h_expiry',
  'malformed_protocol_payload',
])

const OBSERVABLE_INTERACTIVE_BY_ENTRY = Object.freeze({
  'claude:hook': Object.freeze(['question', 'approval', 'subagent', 'safe_error']),
  'claude:independent_scan': Object.freeze(['safe_error']),
  'codex:hook': Object.freeze(['subagent']),
  'codex:disk_scan': Object.freeze(['safe_error']),
  'codex:t3_host_correlation': Object.freeze(['question', 'approval', 'subagent', 'safe_error']),
  'agy:hook': Object.freeze(['question', 'safe_error']),
  'agy:status_bar': Object.freeze(['approval']),
  'agy:standalone_client_scan': Object.freeze(['subagent']),
  'agy:t3_profile_dir_scan': Object.freeze(['subagent']),
  'pi:extension': Object.freeze(['question', 'approval', 'safe_error']),
  'dsh:dsh_web_plugin': Object.freeze(['approval', 'safe_error']),
  'dsh-desktop:dsh_desktop_plugin': Object.freeze(['question', 'safe_error']),
  'openclaw:local_interactive_plugin': Object.freeze(['safe_error']),
  'openclaw:gateway_subscription': Object.freeze(['approval', 'safe_error']),
  'hermes:interactive_terminal_plugin': Object.freeze(['question', 'subagent', 'safe_error']),
})

export function normalizeHarnessId(harness) {
  if (typeof harness !== 'string') return null
  const trimmed = harness.trim()
  if (!trimmed) return null
  return MANIFEST_TO_RUNNER_HARNESS[trimmed] ?? trimmed
}

export function toManifestHarnessId(harness) {
  if (typeof harness !== 'string') return null
  const trimmed = harness.trim()
  if (!trimmed) return null
  return RUNNER_TO_MANIFEST_HARNESS[trimmed] ?? trimmed
}

export function makeEntryKey(harness, entryId) {
  const manifestHarness = toManifestHarnessId(harness)
  return `${manifestHarness}:${entryId}`
}

export async function loadSupportedAcceptanceMatrix(options = {}) {
  const manifestPath = options.manifestPath ?? SUPPORTED_HARNESSES_MANIFEST_PATH
  const manifest = options.manifest ?? JSON.parse(await readFile(manifestPath, 'utf8'))

  if (!manifest || !Array.isArray(manifest.harnesses) || manifest.harnesses.length === 0) {
    throw new Error(`Invalid supported-harnesses manifest at ${manifestPath}: missing harnesses array.`)
  }

  const harnesses = []
  const entries = []
  const seenHarnesses = new Set()
  const seenEntryKeys = new Set()

  for (const h of manifest.harnesses) {
    const manifestHarness = h.harness
    const runnerHarness = normalizeHarnessId(manifestHarness)
    if (!manifestHarness || !runnerHarness) {
      throw new Error(`Manifest harness entry is missing harness identifier.`)
    }
    if (seenHarnesses.has(manifestHarness)) {
      throw new Error(`Duplicate harness "${manifestHarness}" in supported-harnesses manifest.`)
    }
    seenHarnesses.add(manifestHarness)

    if (!Array.isArray(h.entries) || h.entries.length === 0) {
      throw new Error(`Manifest harness "${manifestHarness}" has no declared entries.`)
    }

    const harnessEntries = []
    for (const entry of h.entries) {
      const entryId = entry.entryId
      if (!entryId) {
        throw new Error(`Manifest harness "${manifestHarness}" contains an entry without entryId.`)
      }
      const entryKey = `${manifestHarness}:${entryId}`
      if (seenEntryKeys.has(entryKey)) {
        throw new Error(`Duplicate entryKey "${entryKey}" in supported-harnesses manifest.`)
      }
      seenEntryKeys.add(entryKey)

      const expanded = Object.freeze({
        entryKey,
        manifestHarness,
        runnerHarness,
        harnessDisplayName: h.displayName ?? manifestHarness,
        entryId,
        entryDisplayName: entry.displayName ?? entryId,
        entryMethod: entry.entryMethod ?? 'unknown',
        driverModule: DRIVER_MODULE_BY_HARNESS[runnerHarness] ?? null,
        requiresNativeCoverage: Boolean(entry.requiresNativeCoverage),
        requiredObservableStates: Object.freeze([...(entry.requiredObservableStates ?? [])]),
        requiredUnobservableSignals: Object.freeze([...(entry.requiredUnobservableSignals ?? [])]),
        lifecycleRequirements: CORE_LIFECYCLE_REQUIREMENTS,
        observableInteractiveFlows: OBSERVABLE_INTERACTIVE_BY_ENTRY[entryKey] ?? Object.freeze([]),
        delegatedToIsolatedReplay: DELEGATED_TO_ISOLATED_REPLAY,
      })

      harnessEntries.push(expanded)
      entries.push(expanded)
    }

    harnesses.push(
      Object.freeze({
        manifestHarness,
        runnerHarness,
        displayName: h.displayName ?? manifestHarness,
        declarationFile: h.declarationFile ?? null,
        driverModule: DRIVER_MODULE_BY_HARNESS[runnerHarness] ?? null,
        entries: Object.freeze(harnessEntries),
      }),
    )
  }

  return Object.freeze({
    schemaVersion: manifest.schemaVersion ?? 1,
    manifestPath,
    harnesses: Object.freeze(harnesses),
    entries: Object.freeze(entries),
    entryByKey: Object.freeze(Object.fromEntries(entries.map(e => [e.entryKey, e]))),
    delegatedToIsolatedReplay: DELEGATED_TO_ISOLATED_REPLAY,
  })
}

function attachEntryMetadata(tasks, manifestHarness) {
  const runnerHarness = normalizeHarnessId(manifestHarness)
  return tasks.map(task => {
    const entryId = task.entryKind ?? task.entryId
    const entryKey = `${manifestHarness}:${entryId}`
    return {
      ...task,
      harness: runnerHarness,
      manifestHarness,
      entryKind: entryId,
      entryKey,
    }
  })
}

export function createAcceptanceDriverRegistry(options = {}) {
  const homeDir = options.homeDir ?? homedir()
  const env = options.env ?? process.env
  const exec = options.exec
  const cwd = options.cwd ?? REPO_ROOT

  const sharedOpts = {
    homeDir,
    env,
    ...(exec ? { exec } : {}),
    cwd,
  }

  const claudeDriver = createClaudeCodeAcceptanceDriver({
    ...sharedOpts,
    ...(options.claude ?? {}),
  })
  const codexDriver = createCodexAcceptanceDriver({
    ...sharedOpts,
    baseEnv: env,
    ...(options.codex ?? {}),
  })
  const antigravityDriver = createAntigravityAcceptanceDriver({
    ...sharedOpts,
    ...(options.antigravity ?? options.agy ?? {}),
  })
  const piDriver = createPiAcceptanceDriver({
    ...sharedOpts,
    baseEnv: env,
    ...(options.pi ?? {}),
  })
  const dshDriver = createDshAcceptanceDriver({
    ...sharedOpts,
    ...(options.dsh ?? {}),
  })
  const openclawDriver = createOpenClawAcceptanceDriver({
    ...sharedOpts,
    ...(options.openclaw ?? {}),
  })
  const hermesDriver = createHermesAcceptanceDriver({
    ...sharedOpts,
    ...(options.hermes ?? {}),
  })

  const drivers = Object.freeze({
    claude: claudeDriver,
    codex: codexDriver,
    antigravity: antigravityDriver,
    pi: piDriver,
    'dsh-web': dshDriver.drivers['dsh-web'],
    'dsh-desktop': dshDriver.drivers['dsh-desktop'],
    openclaw: openclawDriver,
    hermes: hermesDriver,
  })

  const probes = Object.freeze({
    claude: probeOpts =>
      probeClaudeCodeAvailability({ ...sharedOpts, ...(options.claude ?? {}), ...(probeOpts ?? {}) }),
    codex: probeOpts =>
      probeCodexAvailability({ ...sharedOpts, ...(options.codex ?? {}), ...(probeOpts ?? {}) }),
    antigravity: probeOpts =>
      probeAntigravityAvailability({ ...sharedOpts, ...(options.antigravity ?? options.agy ?? {}), ...(probeOpts ?? {}) }),
    pi: probeOpts =>
      defaultProbeToolAvailability('pi', { ...sharedOpts, ...(probeOpts ?? {}) }),
    'dsh-web': probeOpts =>
      dshDriver.probeTool('dsh-web', { ...sharedOpts, ...(probeOpts ?? {}) }),
    'dsh-desktop': probeOpts =>
      dshDriver.probeTool('dsh-desktop', { ...sharedOpts, ...(probeOpts ?? {}) }),
    openclaw: probeOpts =>
      probeOpenClawEnvironment({ ...sharedOpts, ...(options.openclaw ?? {}), ...(probeOpts ?? {}) }),
    hermes: probeOpts =>
      defaultProbeToolAvailability('hermes', { ...sharedOpts, ...(probeOpts ?? {}) }),
  })

  const harnesses = Object.freeze([
    'claude',
    'codex',
    'antigravity',
    'pi',
    'dsh-web',
    'dsh-desktop',
    'openclaw',
    'hermes',
  ])

  function buildTasksForHarness(harness, taskOpts = {}) {
    const runnerHarness = normalizeHarnessId(harness)
    const invokesRealModel = taskOpts.invokesRealModel !== undefined ? Boolean(taskOpts.invokesRealModel) : true
    const includeSafeError = taskOpts.includeSafeError !== false

    switch (runnerHarness) {
      case 'claude':
        return attachEntryMetadata(createClaudeDefaultTasks({ invokesRealModel, ...taskOpts }), 'claude')
      case 'codex':
        return attachEntryMetadata(
          buildCodexAcceptanceTaskPlan({ invokesRealModel, includeSafeError, ...taskOpts }),
          'codex',
        )
      case 'antigravity':
        return attachEntryMetadata(
          buildAntigravityAcceptanceTasks({ invokesRealModel, includeSafeError, ...taskOpts }),
          'agy',
        )
      case 'pi':
        return attachEntryMetadata(createPiAcceptanceTasks({ invokesRealModel, ...taskOpts }), 'pi')
      case 'dsh-web': {
        const dshTasks = dshDriver
          .createTasks({ invokesRealModel, includeConcurrent: taskOpts.includeDshConcurrent !== false })
          .filter(t => t.harness === 'dsh-web')
        return attachEntryMetadata(dshTasks, 'dsh')
      }
      case 'dsh-desktop': {
        const dshTasks = dshDriver
          .createTasks({ invokesRealModel, includeConcurrent: taskOpts.includeDshConcurrent !== false })
          .filter(t => t.harness === 'dsh-desktop')
        return attachEntryMetadata(dshTasks, 'dsh-desktop')
      }
      case 'openclaw':
        return attachEntryMetadata(createOpenClawAcceptanceTasks({ invokesRealModel, ...taskOpts }), 'openclaw')
      case 'hermes':
        return attachEntryMetadata(createHermesAcceptanceTasks({ invokesRealModel, ...taskOpts }), 'hermes')
      default:
        throw new Error(`Unsupported acceptance harness "${harness}".`)
    }
  }

  async function buildFullTaskPlan(taskOpts = {}) {
    const matrix = await loadSupportedAcceptanceMatrix({
      manifestPath: taskOpts.manifestPath,
      manifest: taskOpts.manifest,
    })

    const requestedHarnesses = Array.isArray(taskOpts.harnesses) && taskOpts.harnesses.length > 0
      ? new Set(taskOpts.harnesses.map(normalizeHarnessId))
      : null

    const tasks = []
    for (const harnessSpec of matrix.harnesses) {
      if (requestedHarnesses && !requestedHarnesses.has(harnessSpec.runnerHarness)) {
        continue
      }
      const harnessTasks = buildTasksForHarness(harnessSpec.runnerHarness, taskOpts)
      tasks.push(...harnessTasks)
    }

    return {
      matrix,
      tasks,
      requiredEntryKeys: matrix.entries.map(e => e.entryKey),
      delegatedToIsolatedReplay: DELEGATED_TO_ISOLATED_REPLAY,
    }
  }

  function getDriverMeta(harness) {
    const runnerHarness = normalizeHarnessId(harness)
    const manifestHarness = toManifestHarnessId(runnerHarness)
    return {
      runnerHarness,
      manifestHarness,
      driverModule: DRIVER_MODULE_BY_HARNESS[runnerHarness] ?? null,
      registered: typeof drivers[runnerHarness] === 'function',
    }
  }

  return Object.freeze({
    harnesses,
    drivers,
    probes,
    dshDriver,
    buildTasksForHarness,
    buildFullTaskPlan,
    getDriverMeta,
  })
}
