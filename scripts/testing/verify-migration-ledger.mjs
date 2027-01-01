#!/usr/bin/env node
import { readFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  DEFAULT_MIGRATION_LEDGER_PATH,
  buildManifest,
  classifyLayer,
  compareStrings,
} from './inventory.mjs'

export const VALID_DISPOSITIONS = ['kept', 'renamed', 'split', 'merged', 'removed']
const VALID_NON_LEGACY_DISPOSITIONS = ['added']
const VALID_TARGET_LAYERS = new Set(['L1', 'L2', 'L3', 'L4', 'node'])

function isNonEmptyString(val) {
  return typeof val === 'string' && val.trim().length > 0
}

/**
 * Audit a consolidated migration ledger against:
 *  - baselineLegacyIds (every legacy swift:AgentDeckTests case from implementation baseline)
 *  - liveManifest (discovered active test manifest; must have zero AgentDeckTests/legacy refs)
 *  - optional runReport (post-run summary JSON; checks zero unexplained skips / missing required cases)
 */
export function auditMigrationLedger({
  ledger,
  baselineLegacyIds = null,
  liveManifest,
  runReport = null,
} = {}) {
  const errors = []
  const warnings = []

  if (!ledger || typeof ledger !== 'object') {
    errors.push({ code: 'invalid_ledger', message: 'Migration ledger must be a JSON object.' })
    return { ok: false, summary: null, errors, warnings }
  }

  if (ledger.schemaVersion !== 1) {
    errors.push({
      code: 'invalid_schema_version',
      message: `Expected ledger schemaVersion === 1, got ${JSON.stringify(ledger.schemaVersion)}`,
    })
  }

  const resolvedBaselineIds = Array.isArray(baselineLegacyIds)
    ? baselineLegacyIds
    : Array.isArray(ledger?.legacyBaseline?.cases)
      ? ledger.legacyBaseline.cases
      : null

  if (!Array.isArray(resolvedBaselineIds) || resolvedBaselineIds.length === 0) {
    errors.push({
      code: 'missing_baseline_ids',
      message: 'Legacy baseline case IDs list is missing or empty (ledger.legacyBaseline.cases).',
    })
    return { ok: false, summary: null, errors, warnings }
  }

  if (!liveManifest || liveManifest.status !== 'ok' || !Array.isArray(liveManifest.cases)) {
    errors.push({
      code: 'invalid_manifest',
      message: `Live manifest is not ok (status=${liveManifest?.status ?? 'missing'}).`,
    })
    return { ok: false, summary: null, errors, warnings }
  }

  // 1. Verify zero legacy target / legacy layer references remain in live manifest
  let legacyTargetSuiteCount = 0
  let legacyTargetCaseCount = 0
  for (const suite of liveManifest.suites ?? []) {
    const layer = suite.layer ?? classifyLayer(suite)
    if (suite.id === 'swift:AgentDeckTests' || suite.target === 'AgentDeckTests' || layer === 'legacy') {
      legacyTargetSuiteCount += 1
      errors.push({
        code: 'legacy_target_still_present',
        suiteId: suite.id,
        message: `Legacy test suite still present in live manifest: ${suite.id}`,
      })
    }
  }
  for (const c of liveManifest.cases ?? []) {
    const layer = c.layer ?? classifyLayer(c)
    if (
      c.suite === 'swift:AgentDeckTests' ||
      c.target === 'AgentDeckTests' ||
      (typeof c.id === 'string' && c.id.startsWith('swift:AgentDeckTests.')) ||
      layer === 'legacy'
    ) {
      legacyTargetCaseCount += 1
      errors.push({
        code: 'legacy_target_still_present',
        caseId: c.id,
        message: `Legacy test case still present in live manifest: ${c.id}`,
      })
    }
  }

  const liveCaseById = new Map()
  for (const c of liveManifest.cases ?? []) {
    liveCaseById.set(c.id, c)
  }

  const baselineSet = new Set(resolvedBaselineIds)
  if (baselineSet.size !== resolvedBaselineIds.length) {
    errors.push({
      code: 'duplicate_baseline_ids',
      message: `Baseline legacy case list contains duplicates (${resolvedBaselineIds.length} entries, ${baselineSet.size} unique).`,
    })
  }

  const seenLegacyIds = new Map()
  const activeTargetCaseIds = new Set()
  const byDisposition = {
    kept: 0,
    renamed: 0,
    split: 0,
    merged: 0,
    removed: 0,
    added: 0,
  }
  const targetCasesByLayer = { L1: 0, L2: 0, L3: 0, L4: 0, node: 0 }
  const uniqueTargetCasesByLayer = { L1: new Set(), L2: new Set(), L3: new Set(), L4: new Set(), node: new Set() }

  let missingTargetCount = 0
  let unexpectedSkipsTotal = 0
  let totalEntries = 0

  if (!Array.isArray(ledger.batches) || ledger.batches.length === 0) {
    errors.push({ code: 'missing_batches', message: 'Ledger batches array is missing or empty.' })
  }

  for (const batch of ledger.batches ?? []) {
    const batchId = batch?.batchId ?? '<unnamed-batch>'
    if (!isNonEmptyString(batch?.batchId) || !Number.isInteger(batch?.ticket)) {
      errors.push({
        code: 'invalid_batch_metadata',
        batchId,
        message: `Batch ${batchId} must have string batchId and integer ticket.`,
      })
    }

    for (const entry of batch?.entries ?? []) {
      totalEntries += 1
      const hasLegacyId = isNonEmptyString(entry?.legacyCaseId)
      const disposition = entry?.disposition

      if (hasLegacyId) {
        const legacyId = entry.legacyCaseId
        if (!baselineSet.has(legacyId)) {
          errors.push({
            code: 'unknown_legacy_case',
            batchId,
            caseId: legacyId,
            message: `Legacy case ID in ${batchId} is not in implementation baseline: ${legacyId}`,
          })
        }
        if (seenLegacyIds.has(legacyId)) {
          errors.push({
            code: 'duplicate_legacy_case',
            batchId,
            caseId: legacyId,
            firstBatchId: seenLegacyIds.get(legacyId),
            message: `Duplicate legacy case mapping for ${legacyId} (in ${seenLegacyIds.get(legacyId)} and ${batchId})`,
          })
        } else {
          seenLegacyIds.set(legacyId, batchId)
        }

        if (!VALID_DISPOSITIONS.includes(disposition)) {
          errors.push({
            code: 'invalid_disposition',
            batchId,
            caseId: legacyId,
            disposition: disposition ?? null,
            message: `Invalid disposition ${JSON.stringify(disposition)} for ${legacyId} (expected one of ${VALID_DISPOSITIONS.join(', ')})`,
          })
        } else {
          byDisposition[disposition] += 1
        }
      } else {
        if (!VALID_NON_LEGACY_DISPOSITIONS.includes(disposition)) {
          errors.push({
            code: 'invalid_disposition',
            batchId,
            scenarioId: entry?.scenarioId ?? null,
            disposition: disposition ?? null,
            message: `Entry without legacyCaseId in ${batchId} must have disposition "added", got ${JSON.stringify(disposition)}`,
          })
        } else {
          byDisposition.added += 1
        }
      }

      if (!isNonEmptyString(entry?.rationale)) {
        errors.push({
          code: 'missing_rationale',
          batchId,
          caseId: entry?.legacyCaseId ?? entry?.scenarioId ?? null,
          message: `Missing non-empty rationale for ${entry?.legacyCaseId ?? entry?.scenarioId ?? 'entry'} in ${batchId}`,
        })
      }

      const skips = entry?.unexpectedSkips ?? 0
      if (!Number.isInteger(skips) || skips !== 0) {
        unexpectedSkipsTotal += typeof skips === 'number' ? skips : 1
        errors.push({
          code: 'unexpected_skip_recorded',
          batchId,
          caseId: entry?.legacyCaseId ?? entry?.scenarioId ?? null,
          unexpectedSkips: skips,
          message: `Entry ${entry?.legacyCaseId ?? entry?.scenarioId} recorded non-zero unexpectedSkips=${skips}`,
        })
      }

      const newCases = Array.isArray(entry?.newCases) ? entry.newCases : []
      if (disposition !== 'removed' && newCases.length === 0) {
        errors.push({
          code: 'missing_target_cases',
          batchId,
          caseId: entry?.legacyCaseId ?? entry?.scenarioId ?? null,
          message: `Entry ${entry?.legacyCaseId ?? entry?.scenarioId} with disposition "${disposition}" has 0 target newCases.`,
        })
      }
      if (disposition === 'split' && newCases.length < 2) {
        errors.push({
          code: 'invalid_split_count',
          batchId,
          caseId: entry?.legacyCaseId ?? null,
          message: `Split entry ${entry?.legacyCaseId} must map to at least 2 target cases, got ${newCases.length}.`,
        })
      }

      for (const nc of newCases) {
        const targetId = nc?.id
        if (!isNonEmptyString(targetId)) {
          missingTargetCount += 1
          errors.push({
            code: 'missing_target_case',
            batchId,
            caseId: entry?.legacyCaseId ?? null,
            targetId: null,
            message: `Empty target case id in ${batchId} for ${entry?.legacyCaseId ?? entry?.scenarioId}`,
          })
          continue
        }
        const liveCase = liveCaseById.get(targetId)
        if (!liveCase) {
          missingTargetCount += 1
          errors.push({
            code: 'missing_target_case',
            batchId,
            caseId: entry?.legacyCaseId ?? null,
            targetId,
            message: `Mapped target test ID does not exist in live manifest: ${targetId}`,
          })
          continue
        }
        const liveLayer = liveCase.layer ?? classifyLayer(liveCase)
        if (!VALID_TARGET_LAYERS.has(nc.layer) || nc.layer !== liveLayer) {
          errors.push({
            code: 'layer_mismatch',
            batchId,
            caseId: entry?.legacyCaseId ?? null,
            targetId,
            expectedLayer: nc.layer ?? null,
            actualLayer: liveLayer,
            message: `Layer mismatch for ${targetId}: ledger says ${nc.layer}, live manifest says ${liveLayer}`,
          })
        } else {
          targetCasesByLayer[liveLayer] += 1
          uniqueTargetCasesByLayer[liveLayer].add(targetId)
        }
        activeTargetCaseIds.add(targetId)
      }

      for (const removed of entry?.removedRedundantAssertions ?? []) {
        if (
          !isNonEmptyString(removed?.legacyLines) ||
          !isNonEmptyString(removed?.removedAssertion) ||
          !isNonEmptyString(removed?.rationale)
        ) {
          errors.push({
            code: 'invalid_removed_assertion_record',
            batchId,
            caseId: entry?.legacyCaseId ?? null,
            message: `Incomplete removedRedundantAssertions record for ${entry?.legacyCaseId}`,
          })
        }
        const coverIds = Array.isArray(removed?.coveredByCaseIds) ? removed.coveredByCaseIds : []
        if (coverIds.length === 0) {
          errors.push({
            code: 'missing_covering_case_ids',
            batchId,
            caseId: entry?.legacyCaseId ?? null,
            message: `removedRedundantAssertions for ${entry?.legacyCaseId} has no coveredByCaseIds.`,
          })
        }
        for (const coverId of coverIds) {
          if (!liveCaseById.has(coverId)) {
            missingTargetCount += 1
            errors.push({
              code: 'missing_covering_case',
              batchId,
              caseId: entry?.legacyCaseId ?? null,
              targetId: coverId,
              message: `Covering case ID for removed assertion missing from live manifest: ${coverId}`,
            })
          }
        }
      }
    }
  }

  // 2. Verify 100% of baseline legacy IDs are mapped
  const unmappedLegacyIds = [...baselineSet]
    .filter(id => !seenLegacyIds.has(id))
    .sort(compareStrings)

  for (const id of unmappedLegacyIds) {
    errors.push({
      code: 'unmapped_legacy_case',
      caseId: id,
      message: `Baseline legacy test case has no migration disposition: ${id}`,
    })
  }

  // 3. Optional runReport verification: zero unexplained skips & zero missing/failed required cases
  let runCasesChecked = 0
  if (runReport) {
    const runCasesById = new Map()
    for (const c of runReport.cases ?? []) {
      runCasesById.set(c.id, c)
    }

    for (const targetId of [...activeTargetCaseIds].sort(compareStrings)) {
      const ran = runCasesById.get(targetId)
      if (!ran) {
        errors.push({
          code: 'required_case_missing_from_run',
          targetId,
          message: `Required migrated test case missing from run report: ${targetId}`,
        })
        continue
      }
      runCasesChecked += 1
      if (ran.status === 'skipped') {
        if (!isNonEmptyString(ran.skipReason)) {
          errors.push({
            code: 'unexplained_skip',
            targetId,
            message: `Migrated test case was skipped without explanation: ${targetId}`,
          })
        } else {
          warnings.push({
            code: 'explained_skip',
            targetId,
            skipReason: ran.skipReason,
          })
        }
      } else if (ran.status !== 'passed') {
        errors.push({
          code: 'required_case_not_passed',
          targetId,
          status: ran.status,
          message: `Required migrated test case did not pass (status=${ran.status}): ${targetId}`,
        })
      }
    }
  }

  const summary = {
    baselineLegacyTotal: baselineSet.size,
    mappedLegacyTotal: seenLegacyIds.size,
    unmappedLegacyCount: unmappedLegacyIds.length,
    totalEntries,
    uniqueTargetCaseCount: activeTargetCaseIds.size,
    missingTargetCount,
    legacyTargetSuiteCount,
    legacyTargetCaseCount,
    unexpectedSkipsTotal,
    byDisposition,
    uniqueTargetsByLayer: {
      L1: uniqueTargetCasesByLayer.L1.size,
      L2: uniqueTargetCasesByLayer.L2.size,
      L3: uniqueTargetCasesByLayer.L3.size,
      L4: uniqueTargetCasesByLayer.L4.size,
      node: uniqueTargetCasesByLayer.node.size,
    },
    ...(runReport ? { runCasesChecked } : {}),
  }

  return {
    ok: errors.length === 0,
    summary,
    errors,
    warnings,
  }
}

export async function loadAndAuditMigrationLedger({
  cwd = process.cwd(),
  ledgerPath = DEFAULT_MIGRATION_LEDGER_PATH,
  manifest = null,
  manifestPath = null,
  runReport = null,
  runReportPath = null,
  skipBuild = false,
} = {}) {
  const resolvedLedgerPath = resolve(cwd, ledgerPath)
  const ledger = JSON.parse(await readFile(resolvedLedgerPath, 'utf8'))

  let liveManifest = manifest
  if (!liveManifest) {
    if (manifestPath) {
      liveManifest = JSON.parse(await readFile(resolve(cwd, manifestPath), 'utf8'))
    } else {
      liveManifest = await buildManifest({ cwd, suites: ['all'], skipBuild })
    }
  }

  let resolvedRunReport = runReport
  if (!resolvedRunReport && runReportPath) {
    resolvedRunReport = JSON.parse(await readFile(resolve(cwd, runReportPath), 'utf8'))
  }

  return auditMigrationLedger({
    ledger,
    liveManifest,
    runReport: resolvedRunReport,
  })
}

function parseCliArgs(argv) {
  const opts = {
    cwd: process.cwd(),
    ledgerPath: DEFAULT_MIGRATION_LEDGER_PATH,
    manifestPath: null,
    runReportPath: null,
    skipBuild: false,
    json: false,
  }
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === '--cwd') opts.cwd = argv[++i]
    else if (arg === '--ledger') opts.ledgerPath = argv[++i]
    else if (arg === '--manifest') opts.manifestPath = argv[++i]
    else if (arg === '--run-report') opts.runReportPath = argv[++i]
    else if (arg === '--skip-build') opts.skipBuild = true
    else if (arg === '--json') opts.json = true
    else if (arg === '-h' || arg === '--help') {
      process.stdout.write(
        'Usage: node scripts/testing/verify-migration-ledger.mjs [--cwd <dir>] [--ledger <path>] [--manifest <path>] [--run-report <path>] [--skip-build] [--json]\n',
      )
      process.exit(0)
    } else {
      throw new Error(`Unknown option: ${arg}`)
    }
  }
  return opts
}

async function main() {
  const opts = parseCliArgs(process.argv.slice(2))
  const result = await loadAndAuditMigrationLedger(opts)
  if (opts.json) {
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`)
  } else {
    const s = result.summary
    if (s) {
      process.stdout.write(
        `Migration Ledger Audit: ${result.ok ? 'PASSED' : 'FAILED'}\n` +
        `  Baseline legacy cases: ${s.mappedLegacyTotal}/${s.baselineLegacyTotal} mapped (unmapped: ${s.unmappedLegacyCount})\n` +
        `  Dispositions: kept=${s.byDisposition.kept}, renamed=${s.byDisposition.renamed}, split=${s.byDisposition.split}, merged=${s.byDisposition.merged}, removed=${s.byDisposition.removed}, added=${s.byDisposition.added}\n` +
        `  Active targets: ${s.uniqueTargetCaseCount} (L1=${s.uniqueTargetsByLayer.L1}, L2=${s.uniqueTargetsByLayer.L2}, L3=${s.uniqueTargetsByLayer.L3}, node=${s.uniqueTargetsByLayer.node})\n` +
        `  Missing targets: ${s.missingTargetCount}, Legacy target cases: ${s.legacyTargetCaseCount}, Unexpected skips: ${s.unexpectedSkipsTotal}\n`,
      )
    }
    if (!result.ok) {
      process.stderr.write(`Audit errors (${result.errors.length}):\n`)
      for (const err of result.errors.slice(0, 50)) {
        process.stderr.write(`  - [${err.code}] ${err.message}\n`)
      }
      if (result.errors.length > 50) {
        process.stderr.write(`  ... and ${result.errors.length - 50} more errors\n`)
      }
    }
  }
  process.exitCode = result.ok ? 0 : 1
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch(error => {
    process.stderr.write(`verify-migration-ledger failed: ${error.message}\n`)
    process.exitCode = 1
  })
}
