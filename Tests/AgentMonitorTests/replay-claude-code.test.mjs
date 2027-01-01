import assert from 'node:assert/strict'
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  createDarwinHarnessProbe,
  createFastClaudeScanner,
} from '../../Vendor/agent-monitor/agentdeck-fast-scanners.mjs'
import * as claudeAdapter from '../../Vendor/agent-monitor/src/adapters/claude.js'
import {
  CURRENT_MONITOR_PROTOCOL_VERSION,
  CURRENT_VENDOR_MONITOR_COMMIT,
  findScenarioById,
  validateScenario,
} from '../../scripts/testing/scenario-registry.mjs'
import {
  assertClaudeCodeScenarioReplay,
  replayClaudeCodeScenario,
} from './claude-code-replay.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const declarationPath = join(repoRoot, 'Tests/Scenarios/declarations/claude-code.json')

const REQUIRED_STATES = [
  'idle',
  'working',
  'waiting_input',
  'finished',
  'error',
  'observation_lost',
]

test('declaration[claude-code] declares both independent entry points (hook, independent_scan) with states, boundaries, unobservable signals, and valid native scenarios', async () => {
  const declaration = JSON.parse(readFileSync(declarationPath, 'utf8'))

  assert.equal(declaration.schemaVersion, 1)
  assert.equal(declaration.harness, 'claude')
  assert.equal(declaration.displayName, 'Claude Code')
  assert.equal(declaration.monitorProtocolVersion, CURRENT_MONITOR_PROTOCOL_VERSION)
  assert.equal(declaration.vendorMonitorCommit, CURRENT_VENDOR_MONITOR_COMMIT)
  assert.ok(Array.isArray(declaration.entries), 'entries must be an array')

  const entryIds = declaration.entries.map(e => e.entryId)
  assert.deepEqual(entryIds, ['hook', 'independent_scan'])

  for (const entry of declaration.entries) {
    assert.equal(entry.countsTowardNativeCoverage, true, `${entry.entryId} must count toward native coverage`)
    assert.ok(Array.isArray(entry.scenarioIds) && entry.scenarioIds.length > 0, `${entry.entryId} must declare scenarioIds`)
    assert.ok(Array.isArray(entry.keyBoundaries) && entry.keyBoundaries.length >= 3, `${entry.entryId} must declare keyBoundaries`)
    assert.ok(Array.isArray(entry.unobservableSignals) && entry.unobservableSignals.length >= 3, `${entry.entryId} must declare unobservableSignals`)

    for (const state of REQUIRED_STATES) {
      const stateSpec = entry.observableStates?.[state]
      assert.ok(stateSpec, `${entry.entryId} missing observableStates.${state}`)
      assert.ok(Array.isArray(stateSpec.scenarioIds) && stateSpec.scenarioIds.length > 0, `${entry.entryId}.${state} missing scenarioIds`)
      assert.ok(Array.isArray(stateSpec.steps) && stateSpec.steps.length > 0, `${entry.entryId}.${state} missing steps`)
      for (const sid of stateSpec.scenarioIds) {
        assert.ok(entry.scenarioIds.includes(sid), `${entry.entryId}.${state} references undeclared scenario ${sid}`)
      }
    }

    for (const signal of entry.unobservableSignals) {
      assert.ok(signal.id && signal.reason, `${entry.entryId} unobservableSignal needs id and reason`)
      assert.ok(signal.noGuessingScenarioId, `${entry.entryId}.${signal.id} needs noGuessingScenarioId`)
      assert.ok(signal.boundaryTest, `${entry.entryId}.${signal.id} needs boundaryTest`)
      assert.ok(entry.scenarioIds.includes(signal.noGuessingScenarioId), `${entry.entryId}.${signal.id} scenarioId must be in entry.scenarioIds`)
    }

    for (const scenarioId of entry.scenarioIds) {
      const scenario = await findScenarioById({ cwd: repoRoot, scenarioId })
      assert.ok(scenario, `Missing scenario JSON for ${entry.entryId} -> ${scenarioId}`)
      assert.deepEqual(validateScenario(scenario), [], `Scenario ${scenarioId} failed schema validation`)
      assert.equal(scenario.harness, 'claude')
      assert.equal(scenario.countsTowardNativeCoverage, true)
      assert.ok(scenario.checkLocations.includes('adapter_translation'), `${scenarioId} must include adapter_translation`)
      assert.ok(scenario.checkLocations.includes('protocol_reduction'), `${scenarioId} must include protocol_reduction`)
      assert.ok(scenario.checkLocations.includes('host_action'), `${scenarioId} must include host_action`)
    }
  }
})

test('scenario[claude-code-hook-native] native hook adapter replay', async () => {
  const scenario = await findScenarioById({ cwd: repoRoot, scenarioId: 'claude-code-hook-native' })
  assert.ok(scenario)
  const result = await assertClaudeCodeScenarioReplay(scenario)
  assert.equal(result.scenarioId, 'claude-code-hook-native')
  assert.equal(result.failures.length, 0)
  assert.equal(result.steps.length, scenario.steps.length)
  assert.ok(result.provenance.hook.frameCount > 0, 'Expected accepted hook frames')
  assert.equal(result.provenance.independent_scan.frameCount, 0, 'Hook-only replay must have 0 scan frames')
  assert.deepEqual(result.provenance.hook.sessionIds, ['claude:cc-hook-1'])
  assert.deepEqual(result.provenance.independent_scan.sessionIds, [])
})

test('scenario[claude-code-scan-native] native independent_scan adapter replay', async () => {
  const scenario = await findScenarioById({ cwd: repoRoot, scenarioId: 'claude-code-scan-native' })
  assert.ok(scenario)
  const result = await assertClaudeCodeScenarioReplay(scenario)
  assert.equal(result.scenarioId, 'claude-code-scan-native')
  assert.equal(result.failures.length, 0)
  assert.equal(result.steps.length, scenario.steps.length)
  assert.equal(result.provenance.hook.frameCount, 0, 'Scan-only replay must have 0 hook frames')
  assert.ok(result.provenance.independent_scan.frameCount > 0, 'Expected accepted scan frames')
  assert.ok(result.provenance.independent_scan.sessionIds.includes('claude:cc-scan-1'))
  assert.deepEqual(result.provenance.hook.sessionIds, [])
})

test('scenario[claude-code-combined-approvals] combined hook and independent_scan replay with concurrent approvals', async () => {
  const scenario = await findScenarioById({ cwd: repoRoot, scenarioId: 'claude-code-combined-approvals' })
  assert.ok(scenario)
  const result = await assertClaudeCodeScenarioReplay(scenario)
  assert.equal(result.scenarioId, 'claude-code-combined-approvals')
  assert.equal(result.failures.length, 0)
  assert.ok(result.provenance.hook.frameCount > 0)
  assert.ok(result.provenance.independent_scan.frameCount > 0)
  assert.deepEqual(result.provenance.hook.sessionIds, ['claude:cc-combined-1'])
  assert.deepEqual(result.provenance.independent_scan.sessionIds, ['claude:cc-combined-1'])
})

test('scenario[claude-code-combined-approvals] disabling hook input fails hook check even when independent_scan discovers session', async () => {
  const scenario = await findScenarioById({ cwd: repoRoot, scenarioId: 'claude-code-combined-approvals' })
  assert.ok(scenario)

  const result = await replayClaudeCodeScenario(scenario, { disableHookInput: true })

  // Independent scan STILL discovers the session!
  assert.equal(result.provenance.independent_scan.sessionIds.includes('claude:cc-combined-1'), true)
  assert.equal(result.provenance.hook.frameCount, 0)
  assert.deepEqual(result.provenance.hook.sessionIds, [])

  const firstStep = result.steps.find(s => s.stepId === 'combined-scan-discovers-session')
  assert.ok(firstStep)
  assert.equal(firstStep.snapshot.sessions.length, 1)
  assert.equal(firstStep.snapshot.sessions[0].session_id, 'claude:cc-combined-1')

  // Yet Hook verification MUST FAIL and pinpoint entry, scenario, and step!
  assert.ok(result.failures.length > 0, 'Disabling hook input must cause hook check to fail even though scan discovered the session')
  const hookProvenanceFailure = result.failures.find(
    f => f.stepId === 'combined-hook-starts-turn-1' && f.field === 'provenance.requiredEntries',
  )
  assert.ok(
    hookProvenanceFailure,
    `Expected hook provenance failure on combined-hook-starts-turn-1, got: ${result.failures.map(f => f.message).join('\n')}`,
  )
  assert.match(hookProvenanceFailure.message, /\[entry:\s*hook\]/)
  assert.match(hookProvenanceFailure.message, /\[scenario:\s*claude-code-combined-approvals\]/)
  assert.match(hookProvenanceFailure.message, /\[step:\s*combined-hook-starts-turn-1\]/)
})

test('scenario[claude-code-hook-native] and scenario[claude-code-scan-native] replays are deterministic across repeated runs', async () => {
  for (const scenarioId of ['claude-code-hook-native', 'claude-code-scan-native']) {
    const scenario = await findScenarioById({ cwd: repoRoot, scenarioId })
    assert.ok(scenario)
    const first = await replayClaudeCodeScenario(scenario)
    const second = await replayClaudeCodeScenario(scenario)
    assert.deepEqual(first.failures, [])
    assert.deepEqual(second.failures, [])
    assert.deepEqual(first.steps, second.steps)
    assert.deepEqual(first.provenance, second.provenance)
  }
})

test('claude-code failure diagnostics pinpoint entry point, scenario, step, turnId, and checkLocation for both hook and independent_scan', async () => {
  const hookScenario = await findScenarioById({ cwd: repoRoot, scenarioId: 'claude-code-hook-native' })
  const mutatedHook = structuredClone(hookScenario)
  mutatedHook.steps.find(s => s.stepId === 'hook-turn-1-finished').expect.protocol.aggregatedState = 'error'

  await assert.rejects(
    () => assertClaudeCodeScenarioReplay(mutatedHook),
    error => {
      assert.match(error.message, /\[entry:\s*hook\]/)
      assert.match(error.message, /\[scenario:\s*claude-code-hook-native\]/)
      assert.match(error.message, /\[step:\s*hook-turn-1-finished\]/)
      assert.match(error.message, /\[turn:\s*turn-1\]/)
      assert.match(error.message, /\[checkLocation:\s*adapter_translation\]/)
      return true
    },
  )

  const scanScenario = await findScenarioById({ cwd: repoRoot, scenarioId: 'claude-code-scan-native' })
  const mutatedScan = structuredClone(scanScenario)
  mutatedScan.steps.find(s => s.stepId === 'scan-session-waiting-unknown-no-guess').expect.protocol.rootReason = 'permission_approval'

  await assert.rejects(
    () => assertClaudeCodeScenarioReplay(mutatedScan),
    error => {
      assert.match(error.message, /\[entry:\s*independent_scan\]/)
      assert.match(error.message, /\[scenario:\s*claude-code-scan-native\]/)
      assert.match(error.message, /\[step:\s*scan-session-waiting-unknown-no-guess\]/)
      assert.match(error.message, /\[checkLocation:\s*adapter_translation\]/)
      return true
    },
  )
})

test('scenario[claude-code-scan-native] createFastClaudeScanner wraps real bundled claude/scan.js without touching real CLI or personal ~/.claude', async t => {
  const dir = realpathSync(mkdtempSync(join(tmpdir(), 'agentdeck-claude-fast-scan-')))
  t.after(() => rmSync(dir, { recursive: true, force: true }))

  const sessionsDir = join(dir, 'sessions')
  mkdirSync(sessionsDir, { recursive: true })
  const rowsPath = join(dir, 'rows.json')
  const mockCliPath = join(dir, 'mock-claude')
  writeFileSync(rowsPath, '[]', 'utf8')
  writeFileSync(mockCliPath, `#!/bin/sh\ncat "${rowsPath}"\n`, { mode: 0o700 })

  let clock = Date.parse('2026-12-21T09:10:00.000Z')
  let lsofStdout = ''
  const probe = createDarwinHarnessProbe({
    ttlMs: 0,
    now: () => clock,
    runLsof: async () => lsofStdout,
  })

  const scanner = createFastClaudeScanner({
    probe,
    configDir: dir,
    backstopMs: 60_000,
    now: () => clock,
    loadAdapter: async () => claudeAdapter,
  })

  const scanOptions = {
    command: mockCliPath,
    configDir: dir,
    now: () => clock,
    fingerprint: async pid => ({ pid, started_at: '2026-12-21T09:05:00.000Z' }),
  }

  // Bootstrap empty scan via real claudeAdapter.scan
  const empty1 = await scanner.scan(scanOptions)
  assert.deepEqual(empty1, { snapshots: [], scope: 'full' })

  // Active Claude session appears in mock CLI + process in lsof
  lsofStdout = 'p41009\ncclaude\n'
  writeFileSync(
    rowsPath,
    JSON.stringify([
      {
        kind: 'interactive',
        sessionId: 'cc-fast-1',
        status: 'busy',
        pid: 41009,
        cwd: '/Users/dev/agent-deck',
        name: 'Fast Scanner Live Row',
        statusUpdatedAt: '2026-12-21T09:10:05.000Z',
      },
    ]),
    'utf8',
  )
  clock += 5000
  const active = await scanner.scan({ ...scanOptions, previousSnapshots: [] })
  assert.equal(active.scope, 'full')
  assert.equal(active.snapshots.length, 1)
  assert.equal(active.snapshots[0].instance_id, 'claude:cc-fast-1')
  assert.equal(active.snapshots[0].payload.primary_state, 'working')
  assert.equal(active.snapshots[0].payload.process?.pid, 41009)
})
