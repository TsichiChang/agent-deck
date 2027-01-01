import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { renderHtmlReport } from '../../scripts/testing/html-report.mjs'
import { buildManifest } from '../../scripts/testing/inventory.mjs'
import { reconcileRun } from '../../scripts/testing/reconcile.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))

function makeMockSwiftExec(identifiers) {
  return (command, args, options = {}) => {
    if (command === 'git') {
      return { status: 0, signal: null, stdout: 'deadbeef\n', stderr: '', error: null }
    }
    if (command === 'swift' && args[0] === 'build') {
      return { status: 0, signal: null, stdout: '', stderr: '', error: null }
    }
    if (command === 'swift' && args[0] === 'test' && args[1] === 'list') {
      return { status: 0, signal: null, stdout: identifiers.join('\n') + '\n', stderr: '', error: null }
    }
    const res = spawnSync(command, args, {
      cwd: options.cwd,
      encoding: 'utf8',
      maxBuffer: 64 * 1024 * 1024,
      env: options.env ?? process.env,
    })
    return {
      status: res.status,
      signal: res.signal,
      stdout: res.stdout ?? '',
      stderr: res.stderr ?? '',
      error: res.error ?? null,
    }
  }
}

test('buildManifest resolves JSON scenario across BOTH Node and Swift layers and supports independent --layer slicing', async () => {
  const exec = makeMockSwiftExec([
    'AgentDeckIntegrationTests.ScenarioReplayIntegrationTests/testScenario_crossTurnDelayedReceipt',
    'AgentDeckIntegrationTests.ScenarioReplayIntegrationTests/testScenario_coreLifecycleTransitions',
    'AgentDeckIntegrationTests.DashboardStatusSummaryIntegrationTests/testSnapshotAggregation',
  ])

  const both = await buildManifest({
    cwd: repoRoot,
    scenario: 'cross-turn-delayed-receipt',
    exec,
  })
  assert.equal(both.status, 'ok')
  assert.equal(both.selection.scenario, 'cross-turn-delayed-receipt')
  assert.ok(both.scenarioMetadata, 'Expected scenarioMetadata on manifest for JSON scenario')
  assert.equal(both.scenarioMetadata.scenarioId, 'cross-turn-delayed-receipt')
  assert.equal(both.scenarioMetadata.countsTowardNativeCoverage, false)
  assert.deepEqual(both.scenarioMetadata.checkLocations, ['protocol_reduction', 'host_action'])

  const runners = new Set(both.cases.map(c => c.runner))
  assert.ok(runners.has('node'), `Expected Node case in ${JSON.stringify(both.cases.map(c => c.id))}`)
  assert.ok(runners.has('swift'), `Expected Swift case in ${JSON.stringify(both.cases.map(c => c.id))}`)

  const nodeOnly = await buildManifest({
    cwd: repoRoot,
    scenario: 'cross-turn-delayed-receipt',
    layers: ['node'],
    exec,
  })
  assert.equal(nodeOnly.status, 'ok')
  assert.ok(nodeOnly.cases.length > 0)
  assert.ok(nodeOnly.cases.every(c => c.runner === 'node'))

  const l2Only = await buildManifest({
    cwd: repoRoot,
    scenario: 'cross-turn-delayed-receipt',
    layers: ['L2'],
    exec,
  })
  assert.equal(l2Only.status, 'ok')
  assert.ok(l2Only.cases.length > 0)
  assert.ok(l2Only.cases.every(c => c.runner === 'swift' && c.layer === 'L2'))
})

test('reconcileRun and renderHtmlReport extract scenario, step, turnId, and checkLocation from Swift and Node failures', () => {
  const manifest = {
    schemaVersion: 1,
    commit: 'deadbeef',
    selection: { suites: ['all'], scenario: 'cross-turn-delayed-receipt', filter: null },
    status: 'ok',
    reason: null,
    scenarioMetadata: {
      scenarioId: 'cross-turn-delayed-receipt',
      harness: 'codex',
      entryMethod: 'protocol',
      countsTowardNativeCoverage: false,
      monitorProtocolVersion: '1.0',
      vendorMonitorCommit: '3df06e970eecd981a85c44679e4353ae334a83a5',
      checkLocations: ['protocol_reduction', 'host_action'],
    },
    suites: [
      { id: 'swift:AgentDeckIntegrationTests', runner: 'swift', target: 'AgentDeckIntegrationTests', layer: 'L2', status: 'ok', discoveredCount: 1, selectedCount: 1 },
      { id: 'node:agent-monitor', runner: 'node', target: 'Tests/AgentMonitorTests', layer: 'node', status: 'ok', discoveredCount: 1, selectedCount: 1 },
    ],
    cases: [
      {
        id: 'swift:AgentDeckIntegrationTests.ScenarioReplayIntegrationTests/testScenario_crossTurnDelayedReceipt',
        suite: 'swift:AgentDeckIntegrationTests',
        runner: 'swift',
        target: 'AgentDeckIntegrationTests',
        layer: 'L2',
        container: 'ScenarioReplayIntegrationTests',
        name: 'testScenario_crossTurnDelayedReceipt',
        swiftIdentifier: 'AgentDeckIntegrationTests.ScenarioReplayIntegrationTests/testScenario_crossTurnDelayedReceipt',
      },
      {
        id: 'node:agent-monitor:Tests/AgentMonitorTests/scenario-replay.test.mjs::scenario[cross-turn-delayed-receipt] protocol_reduction',
        suite: 'node:agent-monitor',
        runner: 'node',
        layer: 'node',
        file: 'Tests/AgentMonitorTests/scenario-replay.test.mjs',
        container: 'Tests/AgentMonitorTests/scenario-replay.test.mjs',
        suitePath: [],
        name: 'scenario[cross-turn-delayed-receipt] protocol_reduction',
      },
    ],
  }

  const report = reconcileRun({
    manifest,
    suiteExecutions: [
      {
        id: 'swift:AgentDeckIntegrationTests',
        runner: 'swift',
        exitCode: 1,
        signal: null,
        events: [
          {
            type: 'case_start',
            swiftIdentifier: 'AgentDeckIntegrationTests.ScenarioReplayIntegrationTests/testScenario_crossTurnDelayedReceipt',
            timestamp: '2026-12-21T07:00:00.000Z',
          },
          {
            type: 'case_issue',
            swiftIdentifier: 'AgentDeckIntegrationTests.ScenarioReplayIntegrationTests/testScenario_crossTurnDelayedReceipt',
            compactDescription: 'XCTAssertEqual failed: [scenario: cross-turn-delayed-receipt] [step: turn-1-delayed-receipt-arrives] [turn: turn-1] [checkLocation: host_action] store.hasUnseenFinished mismatch: expected true, actual false',
            issueType: 'assertionFailure',
            isFailure: true,
          },
          {
            type: 'case_finish',
            swiftIdentifier: 'AgentDeckIntegrationTests.ScenarioReplayIntegrationTests/testScenario_crossTurnDelayedReceipt',
            outcome: 'failed',
            durationMs: 120,
            timestamp: '2026-12-21T07:00:00.120Z',
          },
        ],
      },
      {
        id: 'node:agent-monitor',
        runner: 'node',
        exitCode: 1,
        signal: null,
        events: [
          {
            type: 'case_start',
            file: 'Tests/AgentMonitorTests/scenario-replay.test.mjs',
            suitePath: [],
            name: 'scenario[cross-turn-delayed-receipt] protocol_reduction',
            timestamp: '2026-12-21T07:00:00.000Z',
          },
          {
            type: 'case_finish',
            file: 'Tests/AgentMonitorTests/scenario-replay.test.mjs',
            suitePath: [],
            name: 'scenario[cross-turn-delayed-receipt] protocol_reduction',
            outcome: 'failed',
            durationMs: 42,
            error: {
              name: 'AssertionError',
              code: 'ERR_ASSERTION',
              message: '[scenario: cross-turn-delayed-receipt] [step: turn-2-complete] [turn: turn-2] [checkLocation: protocol_reduction] protocol.aggregatedState mismatch: expected "error", actual "finished"',
            },
          },
        ],
      },
    ],
  })

  const swiftCase = report.cases.find(c => c.runner === 'swift')
  assert.equal(swiftCase.scenario, 'cross-turn-delayed-receipt')
  assert.equal(swiftCase.step, 'turn-1-delayed-receipt-arrives')
  assert.equal(swiftCase.turnId, 'turn-1')
  assert.equal(swiftCase.checkLocation, 'host_action')

  const nodeCase = report.cases.find(c => c.runner === 'node')
  assert.equal(nodeCase.scenario, 'cross-turn-delayed-receipt')
  assert.equal(nodeCase.step, 'turn-2-complete')
  assert.equal(nodeCase.turnId, 'turn-2')
  assert.equal(nodeCase.checkLocation, 'protocol_reduction')

  const html = renderHtmlReport(report)
  assert.match(html, /Turn:.*turn-1/i)
  assert.match(html, /Check Location:.*host_action/i)
  assert.match(html, /Check Location:.*protocol_reduction/i)
  assert.match(html, /Native Adapter Coverage:.*no/i)
  assert.match(html, /Monitor Protocol:.*v1\.0/i)
})
