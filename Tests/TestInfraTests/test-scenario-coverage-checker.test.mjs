import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { cp, mkdir, mkdtemp, readFile, rm, unlink, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { renderHtmlReport } from '../../scripts/testing/html-report.mjs'
import { runUnifiedTests } from '../../scripts/testing/runner.mjs'
import {
  DEFAULT_SUPPORTED_HARNESSES_PATH,
  checkScenarioCoverage,
  discoverExecutableCases,
} from '../../scripts/testing/scenario-coverage-checker.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))

let cachedDiscoveredCases = null
async function getRepoExecutableCases() {
  if (!cachedDiscoveredCases) {
    const discovered = await discoverExecutableCases({ cwd: repoRoot })
    cachedDiscoveredCases = discovered.cases
  }
  return cachedDiscoveredCases
}

async function createIsolatedFixtureCopy(t) {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-scenario-cov-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  await mkdir(join(dir, 'docs/testing'), { recursive: true })
  await cp(
    join(repoRoot, 'docs/testing/supported-harnesses.json'),
    join(dir, 'docs/testing/supported-harnesses.json'),
  )

  await mkdir(join(dir, 'Vendor/agent-monitor/src'), { recursive: true })
  await cp(
    join(repoRoot, 'Vendor/agent-monitor/src/harnesses.json'),
    join(dir, 'Vendor/agent-monitor/src/harnesses.json'),
  )

  await cp(join(repoRoot, 'Tests/Scenarios'), join(dir, 'Tests/Scenarios'), { recursive: true })
  return dir
}

async function writeJson(filePath, data) {
  await mkdir(dirname(filePath), { recursive: true })
  await writeFile(filePath, JSON.stringify(data, null, 2) + '\n', 'utf8')
}

async function readJson(filePath) {
  return JSON.parse(await readFile(filePath, 'utf8'))
}

test('real repository passes 100% scenario coverage across all 8 harnesses/hosts, 15 independent entries, observable states, key boundaries, unobservable no-guessing signals, and cross-harness declarations', async () => {
  assert.equal(DEFAULT_SUPPORTED_HARNESSES_PATH, 'docs/testing/supported-harnesses.json')

  const result = await checkScenarioCoverage({ cwd: repoRoot })

  assert.equal(
    result.status,
    'passed',
    `Expected real repository coverage check to pass, got failures:\n${JSON.stringify(result.failures, null, 2)}`,
  )
  assert.equal(result.coverageComplete, true)
  assert.deepEqual(result.failures, [])

  // All 8 harnesses/hosts must be present with DSH Web & DSH Desktop counted independently
  const harnessIds = result.harnesses.map(h => h.harness)
  assert.deepEqual(harnessIds, [
    'claude',
    'codex',
    'agy',
    'pi',
    'dsh',
    'dsh-desktop',
    'openclaw',
    'hermes',
  ])
  assert.equal(result.summary.harnessesTotal, 8)
  assert.equal(result.summary.harnessesCovered, 8)

  // All 15 independent monitoring entry points must be counted independently
  const entryKeys = result.entryPoints.map(e => `${e.harness}/${e.entryId}`)
  assert.deepEqual(entryKeys, [
    'claude/hook',
    'claude/independent_scan',
    'codex/hook',
    'codex/disk_scan',
    'codex/t3_host_correlation',
    'agy/hook',
    'agy/status_bar',
    'agy/standalone_client_scan',
    'agy/t3_profile_dir_scan',
    'pi/extension',
    'dsh/dsh_web_plugin',
    'dsh-desktop/dsh_desktop_plugin',
    'openclaw/local_interactive_plugin',
    'openclaw/gateway_subscription',
    'hermes/interactive_terminal_plugin',
  ])
  assert.equal(result.summary.entryPoints.total, 15)
  assert.equal(result.summary.entryPoints.covered, 15)
  assert.equal(result.summary.entryPoints.coveragePct, 100)

  // 100% coverage across observable states, key boundaries, unobservable signals, and cross-harness boundaries
  assert.ok(result.summary.observableStates.total > 0)
  assert.equal(result.summary.observableStates.covered, result.summary.observableStates.total)
  assert.equal(result.summary.observableStates.coveragePct, 100)

  assert.ok(result.summary.keyBoundaries.total > 0)
  assert.equal(result.summary.keyBoundaries.covered, result.summary.keyBoundaries.total)
  assert.equal(result.summary.keyBoundaries.coveragePct, 100)

  assert.ok(result.summary.unobservableSignals.total > 0)
  assert.equal(result.summary.unobservableSignals.covered, result.summary.unobservableSignals.total)
  assert.equal(result.summary.unobservableSignals.coveragePct, 100)

  assert.equal(result.crossHarness.length, 2)
  assert.ok(result.summary.crossHarnessBoundaries.total > 0)
  assert.equal(
    result.summary.crossHarnessBoundaries.covered,
    result.summary.crossHarnessBoundaries.total,
  )
  assert.equal(result.summary.crossHarnessBoundaries.coveragePct, 100)

  // Without an attached run report, selectedInRun and passedInRun must stay 0 (distinct from covered!)
  assert.equal(result.runAttached, false)
  assert.equal(result.summary.entryPoints.selectedInRun, 0)
  assert.equal(result.summary.entryPoints.passedInRun, 0)

  // Every independent entry point must have native adapter scenarios and real executable cases
  for (const entry of result.entryPoints) {
    assert.equal(entry.covered, true, `Entry ${entry.harness}/${entry.entryId} should be covered`)
    assert.ok(
      entry.nativeScenarioIds.length > 0,
      `Entry ${entry.harness}/${entry.entryId} must have native scenario(s)`,
    )
    assert.ok(
      entry.linkedCaseIds.length > 0,
      `Entry ${entry.harness}/${entry.entryId} must have executable case(s)`,
    )
  }
})

test('adding an undeclared entry point to supported-harnesses.json or an unmapped vendor harness FAILS pinpointing harness and entry', async t => {
  const dir = await createIsolatedFixtureCopy(t)
  const executableCases = await getRepoExecutableCases()

  // 1. Add an undeclared entry point to Claude Code in supported-harnesses.json
  const supportPath = join(dir, 'docs/testing/supported-harnesses.json')
  const support = await readJson(supportPath)
  const claude = support.harnesses.find(h => h.harness === 'claude')
  claude.entries.push({
    entryId: 'transcript_tail_watcher',
    displayName: 'Claude Code Transcript Tail Watcher',
    entryMethod: 'disk_scan',
    requiresNativeCoverage: true,
    requiredObservableStates: ['idle', 'working'],
    requiredUnobservableSignals: ['approval_state'],
  })
  await writeJson(supportPath, support)

  const res = await checkScenarioCoverage({ cwd: dir, executableCases })
  assert.equal(res.status, 'failed')
  assert.equal(res.coverageComplete, false)
  const failure = res.failures.find(
    f => f.code === 'undeclared_entry_point' && f.harness === 'claude' && f.entryId === 'transcript_tail_watcher',
  )
  assert.ok(
    failure,
    `Expected undeclared_entry_point for claude/transcript_tail_watcher, got: ${JSON.stringify(res.failures, null, 2)}`,
  )
  assert.match(failure.message, /Claude Code/i)
  assert.match(failure.message, /transcript_tail_watcher/)

  // 2. Also verify adding a brand-new harness to Vendor/agent-monitor/src/harnesses.json fails
  const vendorPath = join(dir, 'Vendor/agent-monitor/src/harnesses.json')
  const vendor = await readJson(vendorPath)
  vendor.push({ id: 'cursor-agent', displayName: 'Cursor Agent', setup: true })
  await writeJson(vendorPath, vendor)

  const res2 = await checkScenarioCoverage({ cwd: dir, executableCases })
  assert.equal(res2.status, 'failed')
  const vendorFailure = res2.failures.find(
    f => f.code === 'unmapped_vendor_harness' && f.harness === 'cursor-agent',
  )
  assert.ok(vendorFailure, `Expected unmapped_vendor_harness for cursor-agent`)
})

test('deleting a declaration file or removing DSH Desktop entry FAILS pinpointing harness, entry, and missing declaration without DSH Web masking it', async t => {
  const dir = await createIsolatedFixtureCopy(t)
  const executableCases = await getRepoExecutableCases()

  // 1. Delete hermes.json entirely
  await unlink(join(dir, 'Tests/Scenarios/declarations/hermes.json'))
  const resMissingFile = await checkScenarioCoverage({ cwd: dir, executableCases })
  assert.equal(resMissingFile.status, 'failed')
  assert.ok(
    resMissingFile.failures.some(
      f => f.code === 'missing_declaration' && f.harness === 'hermes' && /hermes\.json/.test(f.missingItem),
    ),
    `Expected missing_declaration for hermes.json, got: ${JSON.stringify(resMissingFile.failures, null, 2)}`,
  )
  assert.ok(
    resMissingFile.failures.some(
      f => f.harness === 'hermes' && f.entryId === 'interactive_terminal_plugin',
    ),
  )

  // 2. Restore hermes.json and remove ONLY dsh_desktop_plugin from dsh.json -> DSH Web stays covered, DSH Desktop fails independently!
  await cp(
    join(repoRoot, 'Tests/Scenarios/declarations/hermes.json'),
    join(dir, 'Tests/Scenarios/declarations/hermes.json'),
  )
  const dshPath = join(dir, 'Tests/Scenarios/declarations/dsh.json')
  const dshDecl = await readJson(dshPath)
  dshDecl.entryPoints = dshDecl.entryPoints.filter(e => e.entryPointId !== 'dsh_desktop_plugin')
  await writeJson(dshPath, dshDecl)

  const resDsh = await checkScenarioCoverage({ cwd: dir, executableCases })
  assert.equal(resDsh.status, 'failed')
  const webEntry = resDsh.entryPoints.find(e => e.harness === 'dsh' && e.entryId === 'dsh_web_plugin')
  const desktopEntry = resDsh.entryPoints.find(
    e => e.harness === 'dsh-desktop' && e.entryId === 'dsh_desktop_plugin',
  )
  assert.equal(webEntry.covered, true, 'DSH Web should remain independently covered')
  assert.equal(desktopEntry.covered, false, 'DSH Desktop must fail independently when removed')
  assert.ok(
    resDsh.failures.some(
      f => f.code === 'undeclared_entry_point' && f.harness === 'dsh-desktop' && f.entryId === 'dsh_desktop_plugin',
    ),
  )
})

test('removing an observable state or deleting a scenario file FAILS pinpointing harness, entry, state, and missing scenario', async t => {
  const dir = await createIsolatedFixtureCopy(t)
  const executableCases = await getRepoExecutableCases()

  // 1. Remove waiting_input from Antigravity status_bar declaration
  const agyPath = join(dir, 'Tests/Scenarios/declarations/antigravity.json')
  const agyDecl = await readJson(agyPath)
  const statusBar = agyDecl.entryPoints.find(e => e.entryId === 'status_bar')
  statusBar.observableStates = statusBar.observableStates.filter(s => s.state !== 'waiting_input')
  await writeJson(agyPath, agyDecl)

  const resMissingState = await checkScenarioCoverage({ cwd: dir, executableCases })
  assert.equal(resMissingState.status, 'failed')
  const stateFailure = resMissingState.failures.find(
    f =>
      f.code === 'missing_observable_state' &&
      f.harness === 'agy' &&
      f.entryId === 'status_bar' &&
      f.state === 'waiting_input',
  )
  assert.ok(
    stateFailure,
    `Expected missing_observable_state for agy/status_bar/waiting_input, got: ${JSON.stringify(resMissingState.failures, null, 2)}`,
  )

  // 2. Restore antigravity.json and delete a native scenario JSON file (openclaw-gateway-approvals-native.json)
  await cp(
    join(repoRoot, 'Tests/Scenarios/declarations/antigravity.json'),
    agyPath,
  )
  await unlink(join(dir, 'Tests/Scenarios/openclaw-gateway-approvals-native.json'))

  const resMissingScenario = await checkScenarioCoverage({ cwd: dir, executableCases })
  assert.equal(resMissingScenario.status, 'failed')
  const scenarioFailure = resMissingScenario.failures.find(
    f =>
      f.code === 'missing_scenario' &&
      f.harness === 'openclaw' &&
      f.entryId === 'gateway_subscription' &&
      f.missingItem === 'openclaw-gateway-approvals-native',
  )
  assert.ok(
    scenarioFailure,
    `Expected missing_scenario for openclaw/gateway_subscription, got: ${JSON.stringify(resMissingScenario.failures, null, 2)}`,
  )

  // 3. Restoring the deleted scenario restores 100% pass
  await cp(
    join(repoRoot, 'Tests/Scenarios/openclaw-gateway-approvals-native.json'),
    join(dir, 'Tests/Scenarios/openclaw-gateway-approvals-native.json'),
  )
  const resRestored = await checkScenarioCoverage({ cwd: dir, executableCases })
  assert.equal(resRestored.status, 'passed')
  assert.deepEqual(resRestored.failures, [])

  // 4. Substituting another entry's native scenario (entryMethod mismatch) FAILS and marks entry.covered=false
  const claudePath = join(dir, 'Tests/Scenarios/declarations/claude-code.json')
  const claudeDecl = await readJson(claudePath)
  claudeDecl.entries[0].scenarioIds = ['claude-code-scan-native']
  const resMismatch = await (async () => {
    await writeJson(claudePath, claudeDecl)
    return checkScenarioCoverage({ cwd: dir, executableCases })
  })()
  assert.equal(resMismatch.status, 'failed')
  assert.ok(
    resMismatch.failures.some(
      f => f.code === 'entry_method_mismatch' && f.harness === 'claude' && f.entryId === 'hook',
    ),
    `Expected entry_method_mismatch for claude/hook, got: ${JSON.stringify(resMismatch.failures, null, 2)}`,
  )
  const claudeHookEntry = resMismatch.entryPoints.find(e => e.harness === 'claude' && e.entryId === 'hook')
  assert.equal(claudeHookEntry.covered, false, 'entry_method_mismatch must mark entry.covered=false')
})

test('referencing a non-existent executable test case ID in a declaration or scenario FAILS pinpointing the broken case ID', async t => {
  const dir = await createIsolatedFixtureCopy(t)
  const executableCases = await getRepoExecutableCases()

  // 1. Add a ghost case ID to claude-code.json hook entry
  const claudePath = join(dir, 'Tests/Scenarios/declarations/claude-code.json')
  const claudeDecl = await readJson(claudePath)
  const ghostCaseId = 'swift:AgentDeckIntegrationTests.ClaudeCodeReplayIntegrationTests/testScenario_doesNotExist'
  claudeDecl.entries[0].executableCases.push(ghostCaseId)
  await writeJson(claudePath, claudeDecl)

  const resDecl = await checkScenarioCoverage({ cwd: dir, executableCases })
  assert.equal(resDecl.status, 'failed')
  const brokenDeclCase = resDecl.failures.find(
    f =>
      f.code === 'missing_executable_case' &&
      f.harness === 'claude' &&
      f.entryId === 'hook' &&
      f.missingItem === ghostCaseId,
  )
  assert.ok(
    brokenDeclCase,
    `Expected missing_executable_case for ${ghostCaseId}, got: ${JSON.stringify(resDecl.failures, null, 2)}`,
  )

  // 2. Restore claude-code.json and inject a ghost case ID into a scenario's linkedCases
  await cp(
    join(repoRoot, 'Tests/Scenarios/declarations/claude-code.json'),
    claudePath,
  )
  const scenarioPath = join(dir, 'Tests/Scenarios/hermes-terminal-plugin-native.json')
  const hermesScenario = await readJson(scenarioPath)
  const ghostNodeCase = 'node:agent-monitor:Tests/AgentMonitorTests/replay-hermes.test.mjs::ghost case that does not exist'
  hermesScenario.linkedCases = [ghostNodeCase]
  await writeJson(scenarioPath, hermesScenario)

  const resScenario = await checkScenarioCoverage({ cwd: dir, executableCases })
  assert.equal(resScenario.status, 'failed')
  const brokenScenarioCase = resScenario.failures.find(
    f =>
      f.code === 'missing_executable_case' &&
      f.harness === 'hermes' &&
      f.entryId === 'interactive_terminal_plugin' &&
      f.missingItem === ghostNodeCase,
  )
  assert.ok(
    brokenScenarioCase,
    `Expected missing_executable_case for ${ghostNodeCase}, got: ${JSON.stringify(resScenario.failures, null, 2)}`,
  )
})

test('substituting a ui_preset or countsTowardNativeCoverage=false scenario for a native entry FAILS and never fills a native event gap', async t => {
  const dir = await createIsolatedFixtureCopy(t)
  const executableCases = await getRepoExecutableCases()

  // Create a valid ui_preset scenario (countsTowardNativeCoverage=false, host_action only)
  const uiPresetScenarioId = 'hermes-ui-preset-simulated'
  const uiPresetScenario = {
    schemaVersion: 1,
    scenarioId: uiPresetScenarioId,
    title: 'Simulated Hermes UI preset (NOT native)',
    harness: 'hermes',
    entryMethod: 'ui_preset',
    countsTowardNativeCoverage: false,
    host: { kind: 'kitty', workspacePath: '/Users/dev/project' },
    monitorProtocolVersion: '1.0',
    vendorMonitorCommit: '3df06e970eecd981a85c44679e4353ae334a83a5',
    checkLocations: ['host_action'],
    baseTime: '2026-12-21T07:00:00.000Z',
    initialSessions: [
      { sessionId: 'hermes:ui-1', instanceId: 'hermes:ui-1', harness: 'hermes' },
    ],
    turns: [{ turnId: 'turn-1', sessionId: 'hermes:ui-1', turnGeneration: 1 }],
    steps: [
      {
        stepId: 'ui-step-1',
        turnId: 'turn-1',
        checkLocation: 'host_action',
        description: 'Inject simulated UI state directly into view model',
      },
    ],
  }
  await writeJson(join(dir, `Tests/Scenarios/${uiPresetScenarioId}.json`), uiPresetScenario)

  // Point Hermes interactive_terminal_plugin at the simulated ui_preset scenario
  const hermesDeclPath = join(dir, 'Tests/Scenarios/declarations/hermes.json')
  const hermesDecl = await readJson(hermesDeclPath)
  const entry = hermesDecl.entryPoints[0]
  entry.scenarioIds = [uiPresetScenarioId]
  for (const st of Object.values(entry.observableStates)) {
    st.scenarioIds = [uiPresetScenarioId]
    st.verifiedSteps = ['ui-step-1']
  }
  for (const b of Object.values(entry.keyBoundaries)) {
    b.scenarioIds = [uiPresetScenarioId]
    b.verifiedSteps = ['ui-step-1']
  }
  for (const u of Object.values(entry.unobservableSignals)) {
    u.scenarioIds = [uiPresetScenarioId]
    u.verifiedSteps = ['ui-step-1']
  }
  await writeJson(hermesDeclPath, hermesDecl)

  const augmentedCases = [
    ...executableCases,
    {
      id: `node:agent-monitor:Tests/AgentMonitorTests/ui-preset.test.mjs::scenario[${uiPresetScenarioId}] simulated UI`,
      runner: 'node',
      name: `scenario[${uiPresetScenarioId}] simulated UI`,
      container: 'Tests/AgentMonitorTests/ui-preset.test.mjs',
    },
  ]

  const res = await checkScenarioCoverage({ cwd: dir, executableCases: augmentedCases })
  assert.equal(res.status, 'failed')
  assert.equal(res.coverageComplete, false)
  const hermesEntry = res.entryPoints.find(
    e => e.harness === 'hermes' && e.entryId === 'interactive_terminal_plugin',
  )
  assert.equal(hermesEntry.covered, false, 'Simulated ui_preset must NEVER mark a native entry covered')
  assert.ok(
    res.failures.some(
      f =>
        f.code === 'non_native_scenario_substitution' &&
        f.harness === 'hermes' &&
        f.entryId === 'interactive_terminal_plugin' &&
        f.missingItem === uiPresetScenarioId,
    ),
    `Expected non_native_scenario_substitution for ${uiPresetScenarioId}, got: ${JSON.stringify(res.failures, null, 2)}`,
  )

  // Also test forging countsTowardNativeCoverage: true on ui_preset — must STILL fail with non_native_scenario_substitution!
  uiPresetScenario.countsTowardNativeCoverage = true
  await writeJson(join(dir, `Tests/Scenarios/${uiPresetScenarioId}.json`), uiPresetScenario)
  const resForged = await checkScenarioCoverage({ cwd: dir, executableCases: augmentedCases })
  assert.equal(resForged.status, 'failed')
  assert.ok(
    resForged.failures.some(
      f =>
        f.code === 'non_native_scenario_substitution' &&
        f.harness === 'hermes' &&
        f.missingItem === uiPresetScenarioId,
    ),
    `Forged ui_preset must still emit non_native_scenario_substitution, got: ${JSON.stringify(resForged.failures, null, 2)}`,
  )
})

test('run results separate covered, selectedInRun, and passedInRun; skipped, interrupted, and not_started cases NEVER count as passedInRun; fixing them restores pass', async () => {
  const executableCases = await getRepoExecutableCases()

  // First obtain all linked case IDs from a static pass
  const baseline = await checkScenarioCoverage({ cwd: repoRoot, executableCases })
  assert.equal(baseline.status, 'passed')

  const hermesEntryBase = baseline.entryPoints.find(
    e => e.harness === 'hermes' && e.entryId === 'interactive_terminal_plugin',
  )
  const piEntryBase = baseline.entryPoints.find(
    e => e.harness === 'pi' && e.entryId === 'extension',
  )
  const claudeHookBase = baseline.entryPoints.find(
    e => e.harness === 'claude' && e.entryId === 'hook',
  )
  assert.ok(hermesEntryBase.linkedCaseIds.length > 0)
  assert.ok(piEntryBase.linkedCaseIds.length > 0)
  assert.ok(claudeHookBase.linkedCaseIds.length > 0)

  const skippedCaseId = hermesEntryBase.linkedCaseIds.find(id => id.includes('hermes-terminal-plugin-native'))
  const interruptedCaseId = piEntryBase.linkedCaseIds.find(id => id.includes('drives real Pi extension adapter'))
  const notStartedCaseId = claudeHookBase.linkedCaseIds.find(id => id.includes('native hook adapter replay'))
  assert.ok(skippedCaseId && interruptedCaseId && notStartedCaseId)

  const allCases = executableCases.map(c => {
    if (c.id === skippedCaseId) return { id: c.id, status: 'skipped' }
    if (c.id === interruptedCaseId) return { id: c.id, status: 'interrupted' }
    if (c.id === notStartedCaseId) return { id: c.id, status: 'not_started' }
    return { id: c.id, status: 'passed' }
  })

  const brokenRunReport = {
    manifest: { cases: executableCases },
    cases: allCases,
  }

  const withBrokenRun = await checkScenarioCoverage({
    cwd: repoRoot,
    executableCases,
    runReport: brokenRunReport,
    requireRunPass: true,
  })

  // Static coverage is still 100%, selectedInRun is 100%, but passedInRun is NOT 100% -> check FAILS!
  assert.equal(withBrokenRun.runAttached, true)
  assert.equal(withBrokenRun.coverageComplete, true)
  assert.equal(withBrokenRun.runAllPassed, false)
  assert.equal(withBrokenRun.status, 'failed')
  assert.equal(withBrokenRun.summary.entryPoints.covered, 15)
  assert.equal(withBrokenRun.summary.entryPoints.selectedInRun, 15)
  assert.equal(withBrokenRun.summary.entryPoints.passedInRun, 12)

  const hermesEntry = withBrokenRun.entryPoints.find(e => e.harness === 'hermes')
  const piEntry = withBrokenRun.entryPoints.find(e => e.harness === 'pi')
  const claudeHook = withBrokenRun.entryPoints.find(e => e.harness === 'claude' && e.entryId === 'hook')

  assert.equal(hermesEntry.covered, true)
  assert.equal(hermesEntry.selectedInRun, true)
  assert.equal(hermesEntry.passedInRun, false)
  assert.equal(hermesEntry.runStatus, 'skipped')

  assert.equal(piEntry.covered, true)
  assert.equal(piEntry.selectedInRun, true)
  assert.equal(piEntry.passedInRun, false)
  assert.equal(piEntry.runStatus, 'interrupted')

  assert.equal(claudeHook.covered, true)
  assert.equal(claudeHook.selectedInRun, true)
  assert.equal(claudeHook.passedInRun, false)
  assert.equal(claudeHook.runStatus, 'not_started')

  // Fixing all three cases to 'passed' restores 100% pass!
  const fixedRunReport = {
    manifest: { cases: executableCases },
    cases: executableCases.map(c => ({ id: c.id, status: 'passed' })),
  }

  const withFixedRun = await checkScenarioCoverage({
    cwd: repoRoot,
    executableCases,
    runReport: fixedRunReport,
    requireRunPass: true,
  })
  assert.equal(withFixedRun.status, 'passed')
  assert.equal(withFixedRun.coverageComplete, true)
  assert.equal(withFixedRun.runAllPassed, true)
  assert.equal(withFixedRun.summary.entryPoints.covered, 15)
  assert.equal(withFixedRun.summary.entryPoints.selectedInRun, 15)
  assert.equal(withFixedRun.summary.entryPoints.passedInRun, 15)
  assert.equal(withFixedRun.summary.harnessesPassedInRun, 8)
  assert.deepEqual(withFixedRun.failures, [])
})

test('removing unobservable signal no-guessing boundary test FAILS pinpointing harness, entry, and signal', async t => {
  const dir = await createIsolatedFixtureCopy(t)
  const executableCases = await getRepoExecutableCases()

  const openclawPath = join(dir, 'Tests/Scenarios/declarations/openclaw.json')
  const openclawDecl = await readJson(openclawPath)
  const localPlugin = openclawDecl.entryPoints.find(e => e.id === 'local_interactive_plugin')
  localPlugin.unobservableSignals = []
  await writeJson(openclawPath, openclawDecl)

  const res = await checkScenarioCoverage({ cwd: dir, executableCases })
  assert.equal(res.status, 'failed')
  assert.ok(
    res.failures.some(
      f =>
        f.code === 'missing_unobservable_no_guessing' &&
        f.harness === 'openclaw' &&
        f.entryId === 'local_interactive_plugin' &&
        f.state === 'approval_state',
    ),
    `Expected missing_unobservable_no_guessing for openclaw/local_interactive_plugin/approval_state, got: ${JSON.stringify(res.failures, null, 2)}`,
  )
})

test('renderHtmlReport renders scenarioCoverage section with separate Covered, Selected in Run, and Passed in Run metrics', async () => {
  const executableCases = await getRepoExecutableCases()
  const baseline = await checkScenarioCoverage({ cwd: repoRoot, executableCases })
  const hermesCase = baseline.entryPoints
    .find(e => e.harness === 'hermes')
    .linkedCaseIds.find(id => id.includes('hermes-terminal-plugin-native'))

  const scenarioCoverage = await checkScenarioCoverage({
    cwd: repoRoot,
    executableCases,
    runReport: {
      manifest: { cases: executableCases },
      cases: executableCases.map(c => ({
        id: c.id,
        status: c.id === hermesCase ? 'skipped' : 'passed',
      })),
    },
    requireRunPass: true,
  })

  const html = renderHtmlReport({
    overallStatus: 'passed',
    exitCode: 0,
    commit: 'deadbeef',
    selection: { mode: 'full', suites: ['all'], filter: null },
    redacted: true,
    generatedAt: '2027-01-01T00:00:00.000Z',
    summary: {
      total: 1,
      passed: 1,
      failed: 0,
      skipped: 0,
      not_started: 0,
      interrupted: 0,
      environment_error: 0,
      flaky: 0,
      suitesTotal: 1,
      suitesPassed: 1,
      suitesFailed: 0,
      suitesMissing: 0,
    },
    suites: [],
    cases: [],
    scenarioCoverage,
  })

  assert.match(html, /id="scenario-coverage"/)
  assert.match(html, /<th>Covered<\/th>/)
  assert.match(html, /<th>Selected in Run<\/th>/)
  assert.match(html, /<th>Passed in Run<\/th>/)
  assert.match(html, /data-harness="dsh" data-entry-id="dsh_web_plugin"/)
  assert.match(html, /data-harness="dsh-desktop" data-entry-id="dsh_desktop_plugin"/)
  assert.match(
    html,
    /data-harness="hermes" data-entry-id="interactive_terminal_plugin" data-covered="true" data-selected-in-run="true" data-passed-in-run="false"/,
  )
})

test('standalone CLI check-scenario-coverage.mjs and test-cli.mjs --check-scenario-coverage pass on repo and fail on broken isolated copy', async t => {
  // 1. Standalone CLI on real repo (including --skip-build alias) -> exit 0
  const cliPass = spawnSync(
    process.execPath,
    ['scripts/testing/check-scenario-coverage.mjs', '--skip-build', '--json'],
    { cwd: repoRoot, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 },
  )
  assert.equal(cliPass.status, 0, `Expected exit 0, got ${cliPass.status}\nstderr: ${cliPass.stderr}`)
  const passJson = JSON.parse(cliPass.stdout)
  assert.equal(passJson.status, 'passed')
  assert.equal(passJson.summary.harnessesCovered, 8)
  assert.equal(passJson.summary.entryPoints.covered, 15)

  // 2. Standalone CLI on broken isolated copy (missing declaration) -> exit 1 with pinpointed failure
  const brokenDir = await createIsolatedFixtureCopy(t)
  await unlink(join(brokenDir, 'Tests/Scenarios/declarations/pi.json'))
  const outPath = join(brokenDir, 'out/coverage.json')
  const cliFail = spawnSync(
    process.execPath,
    [
      join(repoRoot, 'scripts/testing/check-scenario-coverage.mjs'),
      '--cwd',
      brokenDir,
      '--out',
      outPath,
      '--json',
    ],
    { cwd: repoRoot, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 },
  )
  assert.equal(cliFail.status, 1, `Expected exit 1 on broken copy, got ${cliFail.status}`)
  const failJson = JSON.parse(cliFail.stdout)
  assert.equal(failJson.status, 'failed')
  assert.ok(failJson.failures.some(f => f.harness === 'pi' && f.code === 'missing_declaration'))
  const writtenOut = JSON.parse(await readFile(outPath, 'utf8'))
  assert.equal(writtenOut.status, 'failed')

  // 3. ./test.sh --check-scenario-coverage --json -> exit 0
  const testCliPass = spawnSync(
    process.execPath,
    ['scripts/testing/test-cli.mjs', '--check-scenario-coverage', '--json'],
    { cwd: repoRoot, encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 },
  )
  assert.equal(testCliPass.status, 0, `Expected exit 0 from test-cli --check-scenario-coverage, stderr: ${testCliPass.stderr}`)
  const testCliJson = JSON.parse(testCliPass.stdout)
  assert.equal(testCliJson.status, 'passed')
  assert.equal(testCliJson.summary.entryPoints.covered, 15)
})

test('runUnifiedTests attaches scenarioCoverage into unified JSON & HTML reports separating covered, selectedInRun, and passedInRun', async t => {
  const outDir = await mkdtemp(join(tmpdir(), 'agentdeck-unified-scen-cov-'))
  t.after(() => rm(outDir, { recursive: true, force: true }))

  const runOut = join(outDir, 'run-summary.json')
  const htmlOut = join(outDir, 'report.html')
  const manifestOut = join(outDir, 'manifest.json')

  const result = await runUnifiedTests({
    cwd: repoRoot,
    layers: ['node'],
    filter: 'scenario\\[hermes-terminal-plugin-native\\]',
    skipBuild: true,
    manifestOut,
    runOut,
    htmlOut,
    quiet: true,
  })

  assert.equal(result.exitCode, 0)
  assert.ok(result.report.scenarioCoverage, 'Expected scenarioCoverage attached to unified JSON report')
  const sc = result.report.scenarioCoverage
  assert.equal(sc.coverageComplete, true)
  assert.equal(sc.runAttached, true)
  assert.equal(sc.summary.entryPoints.covered, 15)
  // Only Hermes terminal plugin Node case was selected in this filtered run; Swift case wasn't selected -> selectedInRun=1, passedInRun=0!
  assert.equal(sc.summary.entryPoints.selectedInRun, 1)
  assert.equal(sc.summary.entryPoints.passedInRun, 0)

  const hermesEntry = sc.entryPoints.find(e => e.harness === 'hermes')
  assert.equal(hermesEntry.covered, true)
  assert.equal(hermesEntry.selectedInRun, true)
  assert.equal(hermesEntry.passedInRun, false)

  const html = await readFile(htmlOut, 'utf8')
  assert.match(html, /id="scenario-coverage"/)
  assert.match(html, /data-harness="hermes" data-entry-id="interactive_terminal_plugin" data-covered="true" data-selected-in-run="true" data-passed-in-run="false"/)
})
