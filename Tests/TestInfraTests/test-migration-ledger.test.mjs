import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  VALID_DISPOSITIONS,
  auditMigrationLedger,
  loadAndAuditMigrationLedger,
} from '../../scripts/testing/verify-migration-ledger.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const scriptPath = fileURLToPath(new URL('../../scripts/testing/verify-migration-ledger.mjs', import.meta.url))

function makeSyntheticFixtures() {
  const baselineLegacyIds = [
    'swift:AgentDeckTests.AlphaTests/testKeptRule',
    'swift:AgentDeckTests.AlphaTests/testRenamedRule',
    'swift:AgentDeckTests.AlphaTests/testSplitScenario',
    'swift:AgentDeckTests.BetaTests/testMergedOne',
    'swift:AgentDeckTests.BetaTests/testMergedTwo',
    'swift:AgentDeckTests.GammaTests/testRemovedRedundant',
  ]

  const ledger = {
    schemaVersion: 1,
    legacyTargetRemoved: true,
    legacyBaseline: {
      totalCases: baselineLegacyIds.length,
      cases: baselineLegacyIds,
    },
    batches: [
      {
        batchId: 'batch-sample',
        ticket: 86,
        status: 'verified',
        entries: [
          {
            scenarioId: 'alpha-kept',
            status: 'migrated',
            disposition: 'kept',
            rationale: 'Preserved exact assertion in L1 unit target.',
            legacyCaseId: 'swift:AgentDeckTests.AlphaTests/testKeptRule',
            newCases: [
              {
                id: 'swift:AgentDeckUnitTests.AlphaUnitTests/testKeptRule',
                layer: 'L1',
                target: 'AgentDeckUnitTests',
              },
            ],
            unexpectedSkips: 0,
          },
          {
            scenarioId: 'alpha-renamed',
            status: 'migrated',
            disposition: 'renamed',
            rationale: 'Renamed to reflect domain terminology in L2 integration target.',
            legacyCaseId: 'swift:AgentDeckTests.AlphaTests/testRenamedRule',
            newCases: [
              {
                id: 'swift:AgentDeckIntegrationTests.AlphaIntegrationTests/testClarifiedRuleName',
                layer: 'L2',
                target: 'AgentDeckIntegrationTests',
              },
            ],
            unexpectedSkips: 0,
          },
          {
            scenarioId: 'alpha-split',
            status: 'migrated',
            disposition: 'split',
            rationale: 'Split into L1 rule check and L3 component interaction check.',
            legacyCaseId: 'swift:AgentDeckTests.AlphaTests/testSplitScenario',
            newCases: [
              {
                id: 'swift:AgentDeckUnitTests.AlphaUnitTests/testSplitRule',
                layer: 'L1',
                target: 'AgentDeckUnitTests',
              },
              {
                id: 'swift:AgentDeckComponentTests.AlphaComponentTests/testSplitInteraction',
                layer: 'L3',
                target: 'AgentDeckComponentTests',
              },
            ],
            unexpectedSkips: 0,
          },
          {
            scenarioId: 'beta-merged-1',
            status: 'migrated',
            disposition: 'merged',
            rationale: 'Consolidated overlapping assertion into unified settings search test.',
            legacyCaseId: 'swift:AgentDeckTests.BetaTests/testMergedOne',
            newCases: [
              {
                id: 'swift:AgentDeckUnitTests.BetaUnitTests/testMergedUnified',
                layer: 'L1',
                target: 'AgentDeckUnitTests',
              },
            ],
            unexpectedSkips: 0,
          },
          {
            scenarioId: 'beta-merged-2',
            status: 'migrated',
            disposition: 'merged',
            rationale: 'Consolidated overlapping assertion into unified settings search test.',
            legacyCaseId: 'swift:AgentDeckTests.BetaTests/testMergedTwo',
            newCases: [
              {
                id: 'swift:AgentDeckUnitTests.BetaUnitTests/testMergedUnified',
                layer: 'L1',
                target: 'AgentDeckUnitTests',
              },
            ],
            unexpectedSkips: 0,
          },
          {
            scenarioId: 'gamma-removed',
            status: 'removed',
            disposition: 'removed',
            rationale: 'Strictly redundant with testKeptRule exact equality assertion.',
            legacyCaseId: 'swift:AgentDeckTests.GammaTests/testRemovedRedundant',
            newCases: [],
            unexpectedSkips: 0,
          },
          {
            scenarioId: 'new-regression',
            status: 'added',
            disposition: 'added',
            rationale: 'Added new regression guard during migration.',
            legacyCaseId: null,
            newCases: [
              {
                id: 'swift:AgentDeckComponentTests.AlphaComponentTests/testNewRegressionGuard',
                layer: 'L3',
                target: 'AgentDeckComponentTests',
              },
            ],
            unexpectedSkips: 0,
          },
        ],
      },
    ],
  }

  const liveManifest = {
    status: 'ok',
    suites: [
      { id: 'swift:AgentDeckUnitTests', runner: 'swift', target: 'AgentDeckUnitTests', layer: 'L1' },
      { id: 'swift:AgentDeckIntegrationTests', runner: 'swift', target: 'AgentDeckIntegrationTests', layer: 'L2' },
      { id: 'swift:AgentDeckComponentTests', runner: 'swift', target: 'AgentDeckComponentTests', layer: 'L3' },
      { id: 'node:agent-monitor', runner: 'node', target: 'Tests/AgentMonitorTests', layer: 'node' },
    ],
    cases: [
      { id: 'swift:AgentDeckUnitTests.AlphaUnitTests/testKeptRule', suite: 'swift:AgentDeckUnitTests', layer: 'L1' },
      { id: 'swift:AgentDeckIntegrationTests.AlphaIntegrationTests/testClarifiedRuleName', suite: 'swift:AgentDeckIntegrationTests', layer: 'L2' },
      { id: 'swift:AgentDeckUnitTests.AlphaUnitTests/testSplitRule', suite: 'swift:AgentDeckUnitTests', layer: 'L1' },
      { id: 'swift:AgentDeckComponentTests.AlphaComponentTests/testSplitInteraction', suite: 'swift:AgentDeckComponentTests', layer: 'L3' },
      { id: 'swift:AgentDeckUnitTests.BetaUnitTests/testMergedUnified', suite: 'swift:AgentDeckUnitTests', layer: 'L1' },
      { id: 'swift:AgentDeckComponentTests.AlphaComponentTests/testNewRegressionGuard', suite: 'swift:AgentDeckComponentTests', layer: 'L3' },
    ],
  }

  const runReport = {
    overallStatus: 'passed',
    cases: liveManifest.cases.map(c => ({ id: c.id, status: 'passed', skipReason: null })),
  }

  return { baselineLegacyIds, ledger, liveManifest, runReport }
}

test('auditMigrationLedger passes when 100% of baseline legacy cases map to live layered cases with zero legacy refs or skips', () => {
  assert.deepEqual(VALID_DISPOSITIONS, ['kept', 'renamed', 'split', 'merged', 'removed'])
  const { baselineLegacyIds, ledger, liveManifest, runReport } = makeSyntheticFixtures()
  const result = auditMigrationLedger({ ledger, baselineLegacyIds, liveManifest, runReport })

  assert.equal(result.ok, true, JSON.stringify(result.errors, null, 2))
  assert.deepEqual(result.errors, [])
  assert.equal(result.summary.baselineLegacyTotal, 6)
  assert.equal(result.summary.mappedLegacyTotal, 6)
  assert.equal(result.summary.unmappedLegacyCount, 0)
  assert.equal(result.summary.missingTargetCount, 0)
  assert.equal(result.summary.legacyTargetCaseCount, 0)
  assert.deepEqual(result.summary.byDisposition, {
    kept: 1,
    renamed: 1,
    split: 1,
    merged: 2,
    removed: 1,
    added: 1,
  })
})

test('deliberate fault: removing a legacy baseline entry causes audit to FAIL with exact missing legacy ID', () => {
  const { baselineLegacyIds, ledger, liveManifest } = makeSyntheticFixtures()
  const removedId = 'swift:AgentDeckTests.AlphaTests/testRenamedRule'
  ledger.batches[0].entries = ledger.batches[0].entries.filter(e => e.legacyCaseId !== removedId)

  const result = auditMigrationLedger({ ledger, baselineLegacyIds, liveManifest })
  assert.equal(result.ok, false)
  assert.equal(result.summary.unmappedLegacyCount, 1)
  const unmappedErr = result.errors.find(e => e.code === 'unmapped_legacy_case')
  assert.ok(unmappedErr, `expected unmapped_legacy_case error, got ${JSON.stringify(result.errors)}`)
  assert.equal(unmappedErr.caseId, removedId)
})

test('deliberate fault: breaking a mapped target test ID causes audit to FAIL with exact broken target ID', () => {
  const { baselineLegacyIds, ledger, liveManifest } = makeSyntheticFixtures()
  const brokenId = 'swift:AgentDeckUnitTests.AlphaUnitTests/testDoesNotExistInLiveManifest'
  ledger.batches[0].entries[0].newCases[0].id = brokenId

  const result = auditMigrationLedger({ ledger, baselineLegacyIds, liveManifest })
  assert.equal(result.ok, false)
  assert.equal(result.summary.missingTargetCount, 1)
  const missingErr = result.errors.find(e => e.code === 'missing_target_case')
  assert.ok(missingErr, `expected missing_target_case error, got ${JSON.stringify(result.errors)}`)
  assert.equal(missingErr.targetId, brokenId)
})

test('deliberate fault: lingering swift:AgentDeckTests target or legacy layer in manifest causes audit to FAIL', () => {
  const { baselineLegacyIds, ledger, liveManifest } = makeSyntheticFixtures()
  liveManifest.suites.push({
    id: 'swift:AgentDeckTests',
    runner: 'swift',
    target: 'AgentDeckTests',
    layer: 'legacy',
  })
  liveManifest.cases.push({
    id: 'swift:AgentDeckTests.StubTests/testStub',
    suite: 'swift:AgentDeckTests',
    layer: 'legacy',
  })

  const result = auditMigrationLedger({ ledger, baselineLegacyIds, liveManifest })
  assert.equal(result.ok, false)
  assert.ok(result.errors.some(e => e.code === 'legacy_target_still_present'))
})

test('deliberate fault: unexplained skip, missing required case in runReport, or invalid disposition causes audit to FAIL', () => {
  // 1. Unexplained skip in runReport
  const fx1 = makeSyntheticFixtures()
  fx1.runReport.cases[0] = {
    id: fx1.runReport.cases[0].id,
    status: 'skipped',
    skipReason: '',
  }
  const r1 = auditMigrationLedger(fx1)
  assert.equal(r1.ok, false)
  assert.ok(r1.errors.some(e => e.code === 'unexplained_skip' && e.targetId === fx1.runReport.cases[0].id))

  // 2. Required case missing from runReport
  const fx2 = makeSyntheticFixtures()
  const omittedId = fx2.runReport.cases.pop().id
  const r2 = auditMigrationLedger(fx2)
  assert.equal(r2.ok, false)
  assert.ok(r2.errors.some(e => e.code === 'required_case_missing_from_run' && e.targetId === omittedId))

  // 3. Invalid disposition / missing rationale
  const fx3 = makeSyntheticFixtures()
  fx3.ledger.batches[0].entries[0].disposition = 'unknown_state'
  fx3.ledger.batches[0].entries[0].rationale = ''
  const r3 = auditMigrationLedger(fx3)
  assert.equal(r3.ok, false)
  assert.ok(r3.errors.some(e => e.code === 'invalid_disposition'))
  assert.ok(r3.errors.some(e => e.code === 'missing_rationale'))

  // 4. Duplicate legacyCaseId
  const fx4 = makeSyntheticFixtures()
  fx4.ledger.batches[0].entries.push({ ...fx4.ledger.batches[0].entries[0] })
  const r4 = auditMigrationLedger(fx4)
  assert.equal(r4.ok, false)
  assert.ok(r4.errors.some(e => e.code === 'duplicate_legacy_case'))
})

test('CLI verify-migration-ledger.mjs exits 0 on valid fixture and 1 with exact broken ID on faulted fixture', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-ledger-cli-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { ledger, liveManifest, runReport } = makeSyntheticFixtures()
  const ledgerPath = join(dir, 'ledger.json')
  const manifestPath = join(dir, 'manifest.json')
  const reportPath = join(dir, 'run-report.json')

  await writeFile(ledgerPath, JSON.stringify(ledger, null, 2), 'utf8')
  await writeFile(manifestPath, JSON.stringify(liveManifest, null, 2), 'utf8')
  await writeFile(reportPath, JSON.stringify(runReport, null, 2), 'utf8')

  const okRes = spawnSync(process.execPath, [
    scriptPath,
    '--ledger', ledgerPath,
    '--manifest', manifestPath,
    '--run-report', reportPath,
    '--json',
  ], { encoding: 'utf8' })
  assert.equal(okRes.status, 0, okRes.stderr + okRes.stdout)
  const okPayload = JSON.parse(okRes.stdout)
  assert.equal(okPayload.ok, true)

  // Break a target ID and verify exit 1 with exact broken ID reported
  const brokenId = 'swift:AgentDeckUnitTests.AlphaUnitTests/testBrokenTargetId'
  ledger.batches[0].entries[0].newCases[0].id = brokenId
  await writeFile(ledgerPath, JSON.stringify(ledger, null, 2), 'utf8')

  const failRes = spawnSync(process.execPath, [
    scriptPath,
    '--ledger', ledgerPath,
    '--manifest', manifestPath,
    '--json',
  ], { encoding: 'utf8' })
  assert.equal(failRes.status, 1)
  const failPayload = JSON.parse(failRes.stdout)
  assert.equal(failPayload.ok, false)
  assert.ok(failPayload.errors.some(e => e.code === 'missing_target_case' && e.targetId === brokenId))
})

test('live repository migration ledger traces all 703 baseline legacy cases to live L1/L2/L3 targets with zero legacy target references', async () => {
  const result = await loadAndAuditMigrationLedger({
    cwd: repoRoot,
    skipBuild: true,
  })
  assert.equal(result.ok, true, JSON.stringify(result.errors.slice(0, 20), null, 2))
  assert.equal(result.summary.baselineLegacyTotal, 703)
  assert.equal(result.summary.mappedLegacyTotal, 703)
  assert.equal(result.summary.unmappedLegacyCount, 0)
  assert.equal(result.summary.missingTargetCount, 0)
  assert.equal(result.summary.legacyTargetCaseCount, 0)
  assert.equal(result.summary.unexpectedSkipsTotal, 0)
})
