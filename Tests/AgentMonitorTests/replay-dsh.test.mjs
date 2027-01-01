import assert from 'node:assert/strict'
import { mkdtemp, readFile, rm, writeFile, mkdir } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  applyPlan,
  inspectAll,
  planSetup,
  planUninstall,
} from '../../Vendor/agent-monitor/src/setup/engine.js'
import {
  assertDshNativeScenarioReplay,
  replayDshNativeScenario,
} from './dsh-native-replay.mjs'
import { validateScenario } from '../../scripts/testing/scenario-registry.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const vendorRoot = join(repoRoot, 'Vendor/agent-monitor')
const scenariosDir = join(repoRoot, 'Tests/Scenarios')
const declarationPath = join(repoRoot, 'Tests/Scenarios/declarations/dsh.json')

const REQUIRED_STATES = [
  'idle',
  'working',
  'waiting_input',
  'finished',
  'error',
  'observation_lost',
]

function validateDshDeclaration(declaration) {
  const errors = []
  if (!declaration || typeof declaration !== 'object') {
    return ['Declaration must be a JSON object']
  }
  if (declaration.schemaVersion !== 1) {
    errors.push(`schemaVersion must be 1, got ${JSON.stringify(declaration.schemaVersion)}`)
  }
  if (declaration.harnessFamily !== 'dsh') {
    errors.push(`harnessFamily must be "dsh", got ${JSON.stringify(declaration.harnessFamily)}`)
  }
  const entryPoints = Array.isArray(declaration.entryPoints) ? declaration.entryPoints : []
  const byId = new Map(entryPoints.map(ep => [ep.entryPointId, ep]))

  for (const requiredId of ['dsh_web_plugin', 'dsh_desktop_plugin']) {
    const ep = byId.get(requiredId)
    if (!ep) {
      errors.push(`Missing independent entry point declaration: ${requiredId}`)
      continue
    }
    if (ep.countsTowardNativeCoverage !== true) {
      errors.push(`${requiredId}: countsTowardNativeCoverage must be true`)
    }
    if (ep.independentCounting !== true) {
      errors.push(`${requiredId}: independentCounting must be true`)
    }
    if (!Array.isArray(ep.scenarioIds) || ep.scenarioIds.length === 0) {
      errors.push(`${requiredId}: must declare non-empty scenarioIds`)
    }
    const states = ep.observableStates ?? {}
    for (const stateName of REQUIRED_STATES) {
      const stateSpec = states[stateName]
      if (!stateSpec || typeof stateSpec !== 'object') {
        errors.push(`${requiredId}: missing observable state declaration ${stateName}`)
        continue
      }
      if (stateSpec.applicable !== true) {
        errors.push(`${requiredId}: state ${stateName} must be applicable=true`)
      }
      if (!Array.isArray(stateSpec.scenarioIds) || stateSpec.scenarioIds.length === 0) {
        errors.push(`${requiredId}: state ${stateName} must list covering scenarioIds`)
      }
    }
    if (!Array.isArray(ep.keyBoundaries) || ep.keyBoundaries.length < 3) {
      errors.push(`${requiredId}: must declare keyBoundaries`)
    }
    if (!Array.isArray(ep.unobservableSignals) || ep.unobservableSignals.length < 3) {
      errors.push(`${requiredId}: must declare unobservableSignals with no-guessing tests`)
    } else {
      for (const sig of ep.unobservableSignals) {
        if (sig.mustNotGuess !== true) {
          errors.push(`${requiredId}: unobservable signal ${sig.signal} must set mustNotGuess=true`)
        }
        if (!Array.isArray(sig.boundaryScenarioIds) || sig.boundaryScenarioIds.length === 0) {
          errors.push(`${requiredId}: unobservable signal ${sig.signal} must reference boundaryScenarioIds`)
        }
      }
    }
  }

  return errors
}

test('DSH coverage declaration independently declares both dsh_web_plugin and dsh_desktop_plugin', async () => {
  const raw = await readFile(declarationPath, 'utf8')
  const declaration = JSON.parse(raw)
  assert.deepEqual(validateDshDeclaration(declaration), [])

  const web = declaration.entryPoints.find(ep => ep.entryPointId === 'dsh_web_plugin')
  const desktop = declaration.entryPoints.find(ep => ep.entryPointId === 'dsh_desktop_plugin')
  assert.equal(web.harness, 'dsh')
  assert.equal(web.profile, 'web')
  assert.equal(web.sessionIdPrefix, 'dsh:')
  assert.equal(desktop.harness, 'dsh-desktop')
  assert.equal(desktop.profile, 'desktop')
  assert.equal(desktop.sessionIdPrefix, 'dsh-desktop:')

  // Independent counting: dropping either entry point must fail validation (one cannot satisfy the other).
  const missingDesktop = {
    ...declaration,
    entryPoints: declaration.entryPoints.filter(ep => ep.entryPointId !== 'dsh_desktop_plugin'),
  }
  assert.ok(
    validateDshDeclaration(missingDesktop).some(e => e.includes('dsh_desktop_plugin')),
    'Removing dsh_desktop_plugin must fail validation',
  )
  const missingWeb = {
    ...declaration,
    entryPoints: declaration.entryPoints.filter(ep => ep.entryPointId !== 'dsh_web_plugin'),
  }
  assert.ok(
    validateDshDeclaration(missingWeb).some(e => e.includes('dsh_web_plugin')),
    'Removing dsh_web_plugin must fail validation',
  )
})

test('DSH Web and Desktop setup configs are verified independently and never substitute for each other', async t => {
  const home = await mkdtemp(join(tmpdir(), 'dsh-setup-iso-'))
  t.after(() => rm(home, { recursive: true, force: true }))
  const dshHome = join(home, 'custom-dsh-home')
  const env = { HOME: home, DSH_HOME: dshHome, PATH: '/usr/bin:/bin' }
  const opts = { homeDir: home, repoDir: vendorRoot, env, harnesses: ['dsh', 'dsh-desktop'] }

  // Initially neither profile is installed.
  const before = await inspectAll(opts)
  assert.equal(before.harnesses.find(h => h.harness === 'dsh').status, 'not_installed')
  assert.equal(before.harnesses.find(h => h.harness === 'dsh-desktop').status, 'not_installed')

  // Install ONLY Web: Desktop must remain not_installed (Web never satisfies Desktop).
  const webPlan = await planSetup({ ...opts, harnesses: ['dsh'] })
  assert.equal(webPlan.hasChanges, true)
  assert.equal(webPlan.files[0].path, join(dshHome, 'profiles/web/cordis.patch.yml'))
  await applyPlan(webPlan)

  const afterWeb = await inspectAll(opts)
  assert.equal(afterWeb.harnesses.find(h => h.harness === 'dsh').status, 'installed')
  assert.equal(afterWeb.harnesses.find(h => h.harness === 'dsh-desktop').status, 'not_installed')

  // Install Desktop independently with an existing custom Desktop preference.
  const desktopPatch = join(dshHome, 'profiles/desktop/cordis.patch.yml')
  await mkdir(join(dshHome, 'profiles/desktop'), { recursive: true })
  await writeFile(desktopPatch, '- id: custom-desktop-plugin\n  enabled: true\n', { mode: 0o600 })

  const desktopPlan = await planSetup({ ...opts, harnesses: ['dsh-desktop'] })
  assert.equal(desktopPlan.hasChanges, true)
  assert.equal(desktopPlan.files[0].path, desktopPatch)
  await applyPlan(desktopPlan)

  const afterBoth = await inspectAll(opts)
  assert.equal(afterBoth.harnesses.find(h => h.harness === 'dsh').status, 'installed')
  assert.equal(afterBoth.harnesses.find(h => h.harness === 'dsh-desktop').status, 'installed')

  // Uninstall ONLY Web: Desktop stays installed and untouched.
  const uninstallWeb = await planUninstall({ ...opts, harnesses: ['dsh'] })
  await applyPlan(uninstallWeb)

  const afterUninstallWeb = await inspectAll(opts)
  assert.equal(afterUninstallWeb.harnesses.find(h => h.harness === 'dsh').status, 'not_installed')
  assert.equal(afterUninstallWeb.harnesses.find(h => h.harness === 'dsh-desktop').status, 'installed')
  assert.match(await readFile(desktopPatch, 'utf8'), /custom-desktop-plugin/)
})

test('scenario[dsh-web-plugin-native] drives real bundled DSH Web adapter independently', async () => {
  const scenario = JSON.parse(await readFile(join(scenariosDir, 'dsh-web-plugin-native.json'), 'utf8'))
  const result = await assertDshNativeScenarioReplay(scenario)
  assert.equal(result.scenarioId, 'dsh-web-plugin-native')
  assert.equal(result.entryPoint, 'dsh_web_plugin')
  assert.deepEqual(result.failures, [])
  assert.equal(result.steps.length, scenario.steps.length)
})

test('scenario[dsh-desktop-plugin-native] drives real bundled DSH Desktop adapter independently', async () => {
  const scenario = JSON.parse(await readFile(join(scenariosDir, 'dsh-desktop-plugin-native.json'), 'utf8'))
  const result = await assertDshNativeScenarioReplay(scenario)
  assert.equal(result.scenarioId, 'dsh-desktop-plugin-native')
  assert.equal(result.entryPoint, 'dsh_desktop_plugin')
  assert.deepEqual(result.failures, [])
  assert.equal(result.steps.length, scenario.steps.length)
})

test('scenario[dsh-dual-host-concurrent] isolates same native session ID across Web & Desktop during concurrent question, approval, rejection, and restart', async () => {
  const scenario = JSON.parse(await readFile(join(scenariosDir, 'dsh-dual-host-concurrent.json'), 'utf8'))
  const result = await assertDshNativeScenarioReplay(scenario)
  assert.equal(result.scenarioId, 'dsh-dual-host-concurrent')
  assert.deepEqual(result.failures, [])
  assert.equal(result.steps.length, scenario.steps.length)
})

test('DSH coverage declaration cross-references valid native scenarios and existing step IDs', async () => {
  const declaration = JSON.parse(await readFile(declarationPath, 'utf8'))
  const scenarioCache = new Map()
  async function loadScenarioSpec(id) {
    if (!scenarioCache.has(id)) {
      const spec = JSON.parse(await readFile(join(scenariosDir, `${id}.json`), 'utf8'))
      assert.deepEqual(validateScenario(spec), [], `Scenario ${id} must pass schema validation`)
      assert.equal(spec.countsTowardNativeCoverage, true, `Scenario ${id} must count toward native coverage`)
      scenarioCache.set(id, spec)
    }
    return scenarioCache.get(id)
  }

  for (const ep of declaration.entryPoints) {
    const allStepIds = new Set()
    for (const id of ep.scenarioIds) {
      const spec = await loadScenarioSpec(id)
      for (const step of spec.steps) allStepIds.add(step.stepId)
    }
    for (const [stateName, stateSpec] of Object.entries(ep.observableStates)) {
      for (const id of stateSpec.scenarioIds) await loadScenarioSpec(id)
      for (const stepId of stateSpec.stepIds ?? []) {
        assert.ok(allStepIds.has(stepId), `${ep.entryPointId}.${stateName} references missing stepId ${stepId}`)
      }
    }
    for (const sig of ep.unobservableSignals) {
      for (const id of sig.boundaryScenarioIds) await loadScenarioSpec(id)
      for (const stepId of sig.boundarySteps ?? []) {
        assert.ok(allStepIds.has(stepId), `${ep.entryPointId}.${sig.signal} references missing boundary stepId ${stepId}`)
      }
    }
  }
})

test('DSH single-side native events never substitute for the missing side even with identical native session ID', async () => {
  for (const [profile, presentId, missingId, harness] of [
    ['web', 'dsh:shared-sess-01', 'dsh-desktop:shared-sess-01', 'dsh'],
    ['desktop', 'dsh-desktop:shared-sess-01', 'dsh:shared-sess-01', 'dsh-desktop'],
  ]) {
    const singleSideScenario = {
      schemaVersion: 1,
      scenarioId: `dsh-single-${profile}-only`,
      title: `Single side ${profile} only`,
      harness,
      entryMethod: 'plugin',
      entryPoint: profile === 'web' ? 'dsh_web_plugin' : 'dsh_desktop_plugin',
      dshProfiles: [profile],
      countsTowardNativeCoverage: true,
      host: { kind: 'statusOnly', workspacePath: '/workspace/dsh-shared', supportsJump: false },
      monitorProtocolVersion: '1.0',
      vendorMonitorCommit: '3df06e970eecd981a85c44679e4353ae334a83a5',
      checkLocations: ['adapter_translation'],
      baseTime: '2026-12-21T11:00:00.000Z',
      initialSessions: [
        { sessionId: presentId, instanceId: presentId, harness, cwd: '/workspace/dsh-shared', sourceKind: 'extension' },
      ],
      turns: [{ turnId: 't1', sessionId: presentId, turnGeneration: 1 }],
      steps: [
        {
          stepId: 'only-one-side-active',
          turnId: 't1',
          checkLocation: 'adapter_translation',
          description: `Only ${profile} emits events for shared-sess-01`,
          advanceMs: 0,
          dshEvents: [
            { profile, kind: 'agent_created', sessionId: 'shared-sess-01', status: 'running', header: { cwd: '/workspace/dsh-shared' } },
          ],
          expect: {
            protocol: {
              sessionCount: 1,
              absentSessionIds: [missingId],
              sessionId: presentId,
              harness,
              aggregatedState: 'working',
            },
          },
        },
      ],
    }

    const result = await assertDshNativeScenarioReplay(singleSideScenario)
    assert.deepEqual(result.failures, [])
  }
})

test('DSH dual-host swapped event order, duplicate request replay, and monitor restart preserve exact blocker counts and host ownership', async () => {
  const baseScenario = JSON.parse(await readFile(join(scenariosDir, 'dsh-dual-host-concurrent.json'), 'utf8'))

  // 1) Swap cross-host arrival order (Web-first instead of Desktop-first) + replay duplicate gateway requests
  const swappedArrival = structuredClone(baseScenario)
  swappedArrival.scenarioId = 'dsh-dual-host-arrival-swapped'

  const createStep = swappedArrival.steps.find(s => s.stepId === 'dual-sessions-created-same-native-id')
  createStep.dshEvents.reverse()

  const requestStep = swappedArrival.steps.find(s => s.stepId === 'dual-simultaneous-question-and-approval')
  const turnStarts = requestStep.dshEvents.filter(e => e.kind === 'turn_start').reverse()
  const gatewayPolls = requestStep.dshEvents
    .filter(e => e.kind === 'gateway_pending')
    .reverse()
    .map(ev => ({ ...ev, events: [...ev.events, ...ev.events] }))
  // Also replay a second identical gateway poll right after to prove duplicate replay emits 0 extra blockers
  const duplicateReplayPolls = gatewayPolls.map(ev => ({ ...ev, expectedFrames: 0 }))
  requestStep.dshEvents = [...turnStarts, ...gatewayPolls, ...duplicateReplayPolls]

  const arrivalResult = await assertDshNativeScenarioReplay(swappedArrival)
  assert.deepEqual(arrivalResult.failures, [])

  const waitStep = arrivalResult.steps.find(s => s.stepId === 'dual-simultaneous-question-and-approval')
  assert.equal(waitStep.snapshot.sessions.length, 2)
  const webSess = waitStep.snapshot.sessions.find(s => s.session_id === 'dsh:shared-sess-01')
  const desktopSess = waitStep.snapshot.sessions.find(s => s.session_id === 'dsh-desktop:shared-sess-01')
  assert.equal(webSess.harness, 'dsh')
  assert.equal(desktopSess.harness, 'dsh-desktop')
  assert.equal(webSess.instances[0].pending_blockers.length, 1)
  assert.equal(desktopSess.instances[0].pending_blockers.length, 1)

  // 2) Swap resolution order: Web resolves approval FIRST while Desktop's question stays intact, then restart monitor
  const swappedResolution = {
    schemaVersion: 1,
    scenarioId: 'dsh-dual-host-resolution-swapped',
    title: 'Web resolves first while Desktop question stays intact across duplicate replay and monitor restart',
    harness: 'multi',
    entryMethod: 'plugin',
    entryPoint: 'dsh_web_plugin+dsh_desktop_plugin',
    dshProfiles: ['web', 'desktop'],
    countsTowardNativeCoverage: true,
    host: { kind: 'statusOnly', workspacePath: '/workspace/dsh-shared', supportsJump: false },
    monitorProtocolVersion: '1.0',
    vendorMonitorCommit: '3df06e970eecd981a85c44679e4353ae334a83a5',
    checkLocations: ['adapter_translation'],
    baseTime: '2026-12-21T12:00:00.000Z',
    initialSessions: baseScenario.initialSessions,
    turns: [
      { turnId: 'web-t1', sessionId: 'dsh:shared-sess-01', turnGeneration: 1 },
      { turnId: 'desktop-t1', sessionId: 'dsh-desktop:shared-sess-01', turnGeneration: 1 },
    ],
    steps: [
      {
        stepId: 'both-wait-web-first',
        turnId: 'web-t1',
        checkLocation: 'adapter_translation',
        description: 'Web and Desktop both open shared-sess-01 and enter waiting_input with duplicate gateway polls',
        advanceMs: 0,
        dshEvents: [
          { profile: 'web', kind: 'agent_created', sessionId: 'shared-sess-01', status: 'idle', header: { cwd: '/workspace/dsh-shared' } },
          { profile: 'desktop', kind: 'agent_created', sessionId: 'shared-sess-01', status: 'idle', header: { cwd: '/workspace/dsh-shared' } },
          { profile: 'web', kind: 'turn_start', sessionId: 'shared-sess-01', seq: 1, turn: 1 },
          { profile: 'desktop', kind: 'turn_start', sessionId: 'shared-sess-01', seq: 1, turn: 1 },
          {
            profile: 'web',
            kind: 'gateway_pending',
            events: [
              { agentId: 'shared-sess-01', event: 'approval/request' },
              { agentId: 'shared-sess-01', event: 'approval/request' },
            ],
            expectedFrames: 1,
          },
          {
            profile: 'desktop',
            kind: 'gateway_pending',
            events: [
              { agentId: 'shared-sess-01', event: 'user-questions/request' },
              { agentId: 'shared-sess-01', event: 'user-questions/request' },
            ],
            expectedFrames: 1,
          },
        ],
        expect: {
          protocol: {
            sessionCount: 2,
            sessions: [
              { sessionId: 'dsh:shared-sess-01', harness: 'dsh', aggregatedState: 'waiting_input', pendingBlockerCount: 1, pendingBlockerKinds: ['permission_approval'] },
              { sessionId: 'dsh-desktop:shared-sess-01', harness: 'dsh-desktop', aggregatedState: 'waiting_input', pendingBlockerCount: 1, pendingBlockerKinds: ['user_question'] },
            ],
          },
        },
      },
      {
        stepId: 'web-resolves-first-desktop-question-intact',
        turnId: 'web-t1',
        checkLocation: 'adapter_translation',
        description: 'Web approves and finishes turn 1 FIRST; Desktop user_question remains completely intact',
        advanceMs: 2000,
        dshEvents: [
          { profile: 'web', kind: 'gateway_pending', events: [], expectedFrames: 1 },
          { profile: 'web', kind: 'turn_end', sessionId: 'shared-sess-01', seq: 2, turn: 1, reasonKind: 'completed' },
        ],
        expect: {
          protocol: {
            sessionCount: 2,
            sessions: [
              { sessionId: 'dsh:shared-sess-01', harness: 'dsh', aggregatedState: 'finished', pendingBlockerCount: 0 },
              { sessionId: 'dsh-desktop:shared-sess-01', harness: 'dsh-desktop', aggregatedState: 'waiting_input', rootReason: 'user_question', pendingBlockerCount: 1 },
            ],
          },
        },
      },
      {
        stepId: 'monitor-restart-preserves-mixed-state',
        turnId: 'desktop-t1',
        checkLocation: 'adapter_translation',
        description: 'Restarting MonitorCore preserves Web finished state and Desktop pending question with exact original timestamps',
        advanceMs: 1000,
        dshEvents: [{ kind: 'monitor_restart' }],
        expect: {
          protocol: {
            sessionCount: 2,
            sessions: [
              { sessionId: 'dsh:shared-sess-01', harness: 'dsh', aggregatedState: 'finished', pendingBlockerCount: 0, stateSinceMatchesStep: 'web-resolves-first-desktop-question-intact' },
              { sessionId: 'dsh-desktop:shared-sess-01', harness: 'dsh-desktop', aggregatedState: 'waiting_input', rootReason: 'user_question', pendingBlockerCount: 1, stateSinceMatchesStep: 'both-wait-web-first' },
            ],
          },
        },
      },
    ],
  }

  const resolutionResult = await assertDshNativeScenarioReplay(swappedResolution)
  assert.deepEqual(resolutionResult.failures, [])
})

test('DSH native replay failure diagnostics pinpoint entryPoint, scenario, step, turn, and checkLocation', async () => {
  const scenario = JSON.parse(await readFile(join(scenariosDir, 'dsh-desktop-plugin-native.json'), 'utf8'))
  const mutated = structuredClone(scenario)
  const step = mutated.steps.find(s => s.stepId === 'desktop-question-requested')
  assert.ok(step)
  step.expect.protocol.aggregatedState = 'finished'

  await assert.rejects(
    () => assertDshNativeScenarioReplay(mutated),
    error => {
      assert.match(error.message, /\[entryPoint:\s*dsh_desktop_plugin\]/)
      assert.match(error.message, /\[scenario:\s*dsh-desktop-plugin-native\]/)
      assert.match(error.message, /\[step:\s*desktop-question-requested\]/)
      assert.match(error.message, /\[turn:\s*desktop-turn-1\]/)
      assert.match(error.message, /\[checkLocation:\s*adapter_translation\]/)
      assert.match(error.message, /expected.*"finished"/i)
      assert.match(error.message, /actual.*"waiting_input"/i)
      return true
    },
  )
})

