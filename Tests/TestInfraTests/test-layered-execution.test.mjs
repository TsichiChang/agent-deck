import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { buildManifest, classifyLayer } from '../../scripts/testing/inventory.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const cliPath = fileURLToPath(new URL('../../scripts/testing/test-cli.mjs', import.meta.url))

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

test('inventory classifies multi-target Swift suites and Node suites into L1/L2/L3/legacy/node layers', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-layer-inv-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await mkdir(join(dir, 'Tests/NodeSample'), { recursive: true })
  await writeFile(join(dir, 'Tests/NodeSample/sample.test.mjs'), `
import { test } from 'node:test'
test('node smoke', () => {})
`, 'utf8')

  const exec = makeMockSwiftExec([
    'AgentDeckUnitTests.DashboardStatusSummaryUnitTests/testSingleWaitingSessionDisplaysBlockerCount',
    'AgentDeckIntegrationTests.DashboardStatusSummaryIntegrationTests/testSnapshotAggregationCounts',
    'AgentDeckComponentTests.DashboardStatusSummaryComponentTests/testTopBarClicksNavigate',
    'AgentDeckTests.LegacySuiteTests/testUnmigratedCase',
  ])

  const manifest = await buildManifest({
    cwd: dir,
    suites: ['all'],
    nodeSuites: [{ id: 'node:sample', target: 'Tests/NodeSample' }],
    exec,
  })

  assert.equal(manifest.status, 'ok')
  const suiteLayerById = Object.fromEntries(manifest.suites.map(s => [s.id, s.layer]))
  assert.deepEqual(suiteLayerById, {
    'swift:AgentDeckComponentTests': 'L3',
    'swift:AgentDeckIntegrationTests': 'L2',
    'swift:AgentDeckTests': 'legacy',
    'swift:AgentDeckUnitTests': 'L1',
    'node:sample': 'node',
  })

  for (const c of manifest.cases) {
    assert.equal(c.layer, suiteLayerById[c.suite])
  }
  assert.equal(classifyLayer({ target: 'AgentDeckUnitTests', runner: 'swift' }), 'L1')
  assert.equal(classifyLayer({ target: 'AgentDeckIntegrationTests', runner: 'swift' }), 'L2')
  assert.equal(classifyLayer({ target: 'AgentDeckComponentTests', runner: 'swift' }), 'L3')
  assert.equal(classifyLayer({ target: 'AgentDeckTests', runner: 'swift' }), 'legacy')
  assert.equal(classifyLayer({ suite: 'node:agent-monitor', runner: 'node' }), 'node')
})

test('buildManifest supports independent --layer selection (L1, L2, L3, legacy, node) and rejects unknown layers', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-layer-select-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await mkdir(join(dir, 'Tests/NodeSample'), { recursive: true })
  await writeFile(join(dir, 'Tests/NodeSample/sample.test.mjs'), `
import { test } from 'node:test'
test('node smoke', () => {})
`, 'utf8')

  const exec = makeMockSwiftExec([
    'AgentDeckUnitTests.DashboardStatusSummaryUnitTests/testUnit',
    'AgentDeckIntegrationTests.DashboardStatusSummaryIntegrationTests/testIntegration',
    'AgentDeckComponentTests.DashboardStatusSummaryComponentTests/testComponent',
    'AgentDeckTests.LegacyTests/testLegacy',
  ])
  const nodeSuites = [{ id: 'node:sample', target: 'Tests/NodeSample' }]

  const l1 = await buildManifest({ cwd: dir, layers: ['l1'], nodeSuites, exec })
  assert.equal(l1.status, 'ok')
  assert.deepEqual(l1.suites.map(s => s.id), ['swift:AgentDeckUnitTests'])
  assert.deepEqual(l1.cases.map(c => c.name), ['testUnit'])
  assert.deepEqual(l1.selection.layers, ['L1'])

  const l2 = await buildManifest({ cwd: dir, layers: ['L2'], nodeSuites, exec })
  assert.equal(l2.status, 'ok')
  assert.deepEqual(l2.suites.map(s => s.id), ['swift:AgentDeckIntegrationTests'])
  assert.deepEqual(l2.cases.map(c => c.name), ['testIntegration'])

  const l3 = await buildManifest({ cwd: dir, layers: ['L3'], nodeSuites, exec })
  assert.equal(l3.status, 'ok')
  assert.deepEqual(l3.suites.map(s => s.id), ['swift:AgentDeckComponentTests'])
  assert.deepEqual(l3.cases.map(c => c.name), ['testComponent'])

  const legacy = await buildManifest({ cwd: dir, layers: ['legacy'], nodeSuites, exec })
  assert.equal(legacy.status, 'ok')
  assert.deepEqual(legacy.suites.map(s => s.id), ['swift:AgentDeckTests'])
  assert.deepEqual(legacy.cases.map(c => c.name), ['testLegacy'])

  const nodeOnly = await buildManifest({ cwd: dir, layers: ['node'], nodeSuites, exec })
  assert.equal(nodeOnly.status, 'ok')
  assert.deepEqual(nodeOnly.suites.map(s => s.id), ['node:sample'])
  assert.deepEqual(nodeOnly.cases.map(c => c.name), ['node smoke'])

  const invalid = await buildManifest({ cwd: dir, layers: ['L99'], nodeSuites, exec })
  assert.equal(invalid.status, 'discovery_failure')
  assert.match(invalid.reason, /Unknown layer/i)
})

test('buildManifest selects tests by --scenario via migration ledger and combines with --layer', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-scenario-select-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await mkdir(join(dir, 'docs/testing'), { recursive: true })
  await mkdir(join(dir, 'Tests/NodeSample'), { recursive: true })
  await writeFile(join(dir, 'Tests/NodeSample/sample.test.mjs'), `
import { test } from 'node:test'
test('unrelated node case', () => {})
`, 'utf8')

  await writeFile(join(dir, 'docs/testing/migration-ledger.json'), JSON.stringify({
    schemaVersion: 1,
    batches: [
      {
        batchId: 'pilot-81',
        ticket: 81,
        entries: [
          {
            scenarioId: 'dashboard-status-summary',
            legacyCaseId: 'swift:AgentDeckTests.DashboardConsistencyAndLayoutTests/testOld',
            newCases: [
              { id: 'swift:AgentDeckUnitTests.DashboardStatusSummaryUnitTests/testUnit', layer: 'L1' },
              { id: 'swift:AgentDeckIntegrationTests.DashboardStatusSummaryIntegrationTests/testIntegration', layer: 'L2' },
              { id: 'swift:AgentDeckComponentTests.DashboardStatusSummaryComponentTests/testComponent', layer: 'L3' },
            ],
          },
        ],
      },
    ],
  }, null, 2), 'utf8')

  const exec = makeMockSwiftExec([
    'AgentDeckUnitTests.DashboardStatusSummaryUnitTests/testUnit',
    'AgentDeckUnitTests.OtherUnitTests/testUnrelated',
    'AgentDeckIntegrationTests.DashboardStatusSummaryIntegrationTests/testIntegration',
    'AgentDeckComponentTests.DashboardStatusSummaryComponentTests/testComponent',
    'AgentDeckTests.LegacyTests/testLegacy',
  ])
  const nodeSuites = [{ id: 'node:sample', target: 'Tests/NodeSample' }]

  const fullScenario = await buildManifest({
    cwd: dir,
    scenario: 'dashboard-status-summary',
    nodeSuites,
    exec,
  })
  assert.equal(fullScenario.status, 'ok')
  assert.deepEqual(fullScenario.cases.map(c => c.id), [
    'swift:AgentDeckComponentTests.DashboardStatusSummaryComponentTests/testComponent',
    'swift:AgentDeckIntegrationTests.DashboardStatusSummaryIntegrationTests/testIntegration',
    'swift:AgentDeckUnitTests.DashboardStatusSummaryUnitTests/testUnit',
  ])
  assert.equal(fullScenario.selection.scenario, 'dashboard-status-summary')

  const l2Scenario = await buildManifest({
    cwd: dir,
    layers: ['L2'],
    scenario: 'dashboard-status-summary',
    nodeSuites,
    exec,
  })
  assert.equal(l2Scenario.status, 'ok')
  assert.deepEqual(l2Scenario.cases.map(c => c.id), [
    'swift:AgentDeckIntegrationTests.DashboardStatusSummaryIntegrationTests/testIntegration',
  ])

  const missingScenario = await buildManifest({
    cwd: dir,
    scenario: 'non-existent-scenario-id',
    nodeSuites,
    exec,
  })
  assert.equal(missingScenario.status, 'filtered_out')
})

test('CLI exposes --layer and --scenario flags and returns non-zero on invalid layer or empty scenario', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-cli-layer-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await writeFile(join(dir, 'ok.test.mjs'), `
import { test } from 'node:test'
test('node layer check', () => {})
`, 'utf8')

  const nodeOk = spawnSync(process.execPath, [
    cliPath,
    '--cwd', dir,
    '--list', '--json',
    '--layer', 'node',
    '--node-suite', 'node:ok=.',
  ], { encoding: 'utf8' })
  assert.equal(nodeOk.status, 0, nodeOk.stderr)
  const manifest = JSON.parse(nodeOk.stdout)
  assert.deepEqual(manifest.selection.layers, ['node'])
  assert.equal(manifest.cases.length, 1)
  assert.equal(manifest.cases[0].layer, 'node')

  const invalidLayer = spawnSync(process.execPath, [
    cliPath,
    '--cwd', dir,
    '--list', '--json',
    '--layer', 'bogus',
    '--node-suite', 'node:ok=.',
  ], { encoding: 'utf8' })
  assert.equal(invalidLayer.status, 2)

  const missingScenario = spawnSync(process.execPath, [
    cliPath,
    '--cwd', dir,
    '--list', '--json',
    '--layer', 'node',
    '--scenario', 'does-not-exist',
    '--node-suite', 'node:ok=.',
  ], { encoding: 'utf8' })
  assert.equal(missingScenario.status, 4)
})

test('live migration ledger matches discovered SwiftPM layered targets with zero dangling or duplicate legacy IDs', async () => {
  const ledgerPath = join(repoRoot, 'docs/testing/migration-ledger.json')
  const ledger = JSON.parse(await readFile(ledgerPath, 'utf8'))
  assert.equal(ledger.schemaVersion, 1)
  assert.ok(Array.isArray(ledger.batches) && ledger.batches.length >= 1)

  const manifest = await buildManifest({
    cwd: repoRoot,
    suites: ['swift'],
    skipBuild: true,
  })
  assert.equal(manifest.status, 'ok', manifest.reason ?? 'swift manifest discovery failed')

  const caseById = new Map(manifest.cases.map(c => [c.id, c]))
  const suiteLayers = Object.fromEntries(manifest.suites.map(s => [s.id, s.layer]))
  assert.equal(suiteLayers['swift:AgentDeckUnitTests'], 'L1')
  assert.equal(suiteLayers['swift:AgentDeckIntegrationTests'], 'L2')
  assert.equal(suiteLayers['swift:AgentDeckComponentTests'], 'L3')
  assert.equal(suiteLayers['swift:AgentDeckTests'], 'legacy')

  for (const batch of ledger.batches) {
    assert.ok(batch.batchId && Number.isInteger(batch.ticket))
    for (const entry of batch.entries) {
      assert.ok(entry.scenarioId)
      if (entry.status === 'migrated') {
        assert.equal(
          caseById.has(entry.legacyCaseId),
          false,
          `Migrated legacy test still exists in AgentDeckTests: ${entry.legacyCaseId}`,
        )
      }
      assert.ok(Array.isArray(entry.newCases) && entry.newCases.length > 0)
      for (const nc of entry.newCases) {
        const discovered = caseById.get(nc.id)
        assert.ok(discovered, `Ledger new case missing from live manifest: ${nc.id}`)
        assert.equal(discovered.layer, nc.layer, `Layer mismatch for ${nc.id}`)
      }
      for (const removed of entry.removedRedundantAssertions ?? []) {
        assert.ok(removed.legacyLines && removed.removedAssertion && removed.rationale)
        assert.ok(Array.isArray(removed.coveredByCaseIds) && removed.coveredByCaseIds.length > 0)
        for (const coverId of removed.coveredByCaseIds) {
          assert.ok(caseById.has(coverId), `Covering case missing from live manifest: ${coverId}`)
        }
      }
    }
  }
})

test('XCTestEventObserver auto-registers and emits per-case NDJSON across L1, L2, L3, and legacy Swift targets', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-multitarget-obs-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const targets = [
    {
      layer: 'L1',
      target: 'AgentDeckUnitTests',
      filter: '^AgentDeckUnitTests\\.DashboardStatusSummaryUnitTests/testTopBarTelemetryLabelsAndTooltipsMatchEachStatus$',
      expectedId: 'AgentDeckUnitTests.DashboardStatusSummaryUnitTests/testTopBarTelemetryLabelsAndTooltipsMatchEachStatus',
    },
    {
      layer: 'L2',
      target: 'AgentDeckIntegrationTests',
      filter: '^AgentDeckIntegrationTests\\.DashboardStatusSummaryIntegrationTests/',
      expectedId: 'AgentDeckIntegrationTests.DashboardStatusSummaryIntegrationTests/testSnapshotAggregationKeepsBothApprovalsOnSingleCodexSessionAndDistinguishesTopBarFromAttentionQueue',
    },
    {
      layer: 'L3',
      target: 'AgentDeckComponentTests',
      filter: '^AgentDeckComponentTests\\.DashboardStatusSummaryComponentTests/',
      expectedId: 'AgentDeckComponentTests.DashboardStatusSummaryComponentTests/testTopBarStatusButtonsNavigateToMatchingSessionsAndPreviewErrorWithoutClearingUnreadCount',
    },
    {
      layer: 'legacy',
      target: 'AgentDeckTests',
      filter: '^AgentDeckTests\\.SettingsConsolidationAndFocusTests/testLegacyTargetPendingRemovalInTicket86$',
      expectedId: 'AgentDeckTests.SettingsConsolidationAndFocusTests/testLegacyTargetPendingRemovalInTicket86',
    },
  ]

  for (const item of targets) {
    const eventsPath = join(dir, `${item.target}.ndjson`)
    const res = spawnSync('swift', ['test', '--skip-build', '--filter', item.filter], {
      cwd: repoRoot,
      env: { ...process.env, AGENTDECK_XCTEST_EVENTS_PATH: eventsPath },
      encoding: 'utf8',
      maxBuffer: 64 * 1024 * 1024,
    })
    assert.equal(res.status, 0, `${item.target} failed: ${res.stderr}\n${res.stdout}`)

    const raw = await readFile(eventsPath, 'utf8')
    const events = raw.split(/\r?\n/).map(l => l.trim()).filter(Boolean).map(l => JSON.parse(l))
    const finishes = events.filter(e => e.type === 'case_finish')
    assert.ok(finishes.length > 0, `expected case_finish events for ${item.target}`)
    assert.ok(
      finishes.every(f => f.target === item.target && f.outcome === 'passed'),
      `unexpected finishes for ${item.target}: ${JSON.stringify(finishes)}`,
    )
    if (item.expectedId) {
      assert.ok(
        finishes.some(f => f.swiftIdentifier === item.expectedId),
        `expected ${item.expectedId} in ${item.target} events`,
      )
    } else if (item.expectedPrefix) {
      assert.ok(
        finishes.every(f => f.swiftIdentifier.startsWith(item.expectedPrefix)),
        `expected prefix ${item.expectedPrefix} in ${item.target} events`,
      )
    }
  }
})

test('CLI --scenario dashboard-status-summary executes L1, L2, and L3 cleanly with zero skips', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-pilot-scenario-run-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const manifestOut = join(dir, 'manifest.json')
  const runOut = join(dir, 'run-summary.json')
  const htmlOut = join(dir, 'report.html')

  const res = spawnSync(process.execPath, [
    cliPath,
    '--cwd', repoRoot,
    '--skip-build',
    '--scenario', 'dashboard-status-summary',
    '--manifest-out', manifestOut,
    '--run-out', runOut,
    '--html-out', htmlOut,
    '--json',
  ], {
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
  })

  assert.equal(res.status, 0, res.stderr + res.stdout)
  const report = JSON.parse(await readFile(runOut, 'utf8'))
  assert.equal(report.overallStatus, 'passed')
  assert.equal(report.summary.total, 4)
  assert.equal(report.summary.passed, 4)
  assert.equal(report.summary.failed, 0)
  assert.equal(report.summary.skipped, 0)
  assert.equal(report.summary.not_started, 0)

  const layerCounts = Object.fromEntries(report.layers.map(l => [l.layer, l.counts.passed]))
  assert.deepEqual(layerCounts, { L1: 2, L2: 1, L3: 1 })
})

