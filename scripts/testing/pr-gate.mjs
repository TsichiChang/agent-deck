import { access, mkdir, readFile, writeFile } from 'node:fs/promises'
import { dirname, join, posix, relative, resolve, sep } from 'node:path'
import {
  DEFAULT_MIGRATION_LEDGER_PATH,
  DEFAULT_NODE_SUITES,
  EXIT_CODES,
} from './inventory.mjs'
import { discoverL4Suite } from './l4-discovery.mjs'
import { runUnifiedTests } from './runner.mjs'
import { sanitizeReport } from './sanitize.mjs'
import {
  DEFAULT_DECLARATIONS_DIR,
  DEFAULT_SUPPORTED_HARNESSES_PATH,
  DEFAULT_VENDOR_HARNESSES_PATH,
  checkScenarioCoverage,
  renderScenarioCoverageHtmlSection,
} from './scenario-coverage-checker.mjs'
import { DEFAULT_SCENARIOS_DIR } from './scenario-registry.mjs'
import { renderSwiftCoverageHtmlSection } from './swift-coverage.mjs'
import { auditMigrationLedger } from './verify-migration-ledger.mjs'

export const DEFAULT_PR_GATE_OUT_DIR = '.build/test-results/pr-gate'
export const DEFAULT_SWIFT_BASELINE_PATH = 'docs/testing/swift-coverage-baseline.json'
export const DEFAULT_NODE_BASELINE_PATH = 'docs/testing/node-coverage-baseline.json'

export const DEFAULT_PR_REQUIRED_SUITES = [
  'swift:AgentDeckUnitTests',
  'swift:AgentDeckIntegrationTests',
  'swift:AgentDeckComponentTests',
  'node:agent-monitor',
  'node:test-infra',
]

export const VALID_COVERAGE_STAGES = ['observe', 'enforce_new', 'enforce_all']

export const CANONICAL_P0_L4_WORKFLOWS = [
  {
    id: 'first-launch-onboarding',
    priority: 'P0',
    title: 'First launch welcome onboarding to interactive Dashboard',
    classNames: ['FirstLaunchOnboardingUITests'],
    command: './test.sh --layer L4 --filter FirstLaunchOnboardingUITests',
  },
  {
    id: 'quick-switcher-jump-retry',
    priority: 'P0',
    title: 'Quick Switcher keyboard search, jump failure, and retry',
    classNames: ['QuickSwitcherKeyboardUITests'],
    command: './test.sh --layer L4 --filter QuickSwitcherKeyboardUITests',
  },
  {
    id: 'command-draft-confirm-cancel',
    priority: 'P0',
    title: 'Cross-session command draft persistence and confirm/cancel send',
    classNames: ['DraftsAndSendUITests'],
    command: './test.sh --layer L4 --filter DraftsAndSendUITests',
  },
  {
    id: 'settings-modify-restart',
    priority: 'P0',
    title: 'Modify settings and verify persistence across isolated app restart',
    classNames: ['SettingsModifyRestartUITests'],
    command: './test.sh --layer L4 --filter SettingsModifyRestartUITests',
  },
]

const CORE_TARGET_PCT = 90
const NEW_TARGET_PCT = 85

function pct(numerator, denominator) {
  if (!denominator || denominator <= 0) return 0
  return Number(((numerator / denominator) * 100).toFixed(2))
}

function round2(num) {
  if (num === null || num === undefined || !Number.isFinite(num)) return null
  return Number(Number(num).toFixed(2))
}

function portablePath(cwd, absPath) {
  if (!absPath) return null
  const rel = relative(cwd, absPath)
  if (!rel.startsWith('..') && !rel.startsWith('/')) {
    return rel.split(sep).join(posix.sep)
  }
  return absPath
}

async function pathExists(absPath) {
  try {
    await access(absPath)
    return true
  } catch {
    return false
  }
}

async function readJsonIfExists(absPath) {
  try {
    return JSON.parse(await readFile(absPath, 'utf8'))
  } catch (error) {
    if (error?.code === 'ENOENT') return null
    throw error
  }
}

async function writeJsonFile(filePath, data) {
  await mkdir(dirname(filePath), { recursive: true })
  await writeFile(filePath, JSON.stringify(data, null, 2) + '\n', 'utf8')
}

async function writeTextFile(filePath, text) {
  await mkdir(dirname(filePath), { recursive: true })
  await writeFile(filePath, text, 'utf8')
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

export async function verifyP0InteractiveChecklist({
  cwd = process.cwd(),
  l4Config = null,
  workflows = CANONICAL_P0_L4_WORKFLOWS,
} = {}) {
  const discovery = await discoverL4Suite({
    cwd,
    ...(l4Config ?? {}),
  })

  const discoveredCases = Array.isArray(discovery?.cases) ? discovery.cases : []
  const failures = []

  if (discovery?.suite?.status !== 'ok') {
    failures.push({
      code: 'l4_discovery_failed',
      category: 'p0_interactive_workflows',
      workflowId: null,
      message: `Static L4 P0 workflow discovery failed (${discovery?.suite?.status ?? 'unknown'}): ${discovery?.suite?.reason ?? 'unknown reason'}`,
      reproduceCommand: './test.sh --list --layer L4',
    })
  }

  const workflowResults = workflows.map(wf => {
    const classSet = new Set(wf.classNames ?? [])
    const matchedCases = discoveredCases.filter(c => classSet.has(c.container))
    const covered = discovery?.suite?.status === 'ok' && matchedCases.length > 0
    if (!covered) {
      failures.push({
        code: 'p0_workflow_missing',
        category: 'p0_interactive_workflows',
        workflowId: wf.id,
        title: wf.title,
        expectedClasses: wf.classNames ?? [],
        message: `Required P0 L4 interactive workflow "${wf.id}" (${(wf.classNames ?? []).join(', ')}) has 0 declared XCUITest cases`,
        reproduceCommand: wf.command ?? './test.sh --list --layer L4',
      })
    }
    return {
      id: wf.id,
      priority: wf.priority ?? 'P0',
      title: wf.title,
      expectedClasses: wf.classNames ?? [],
      covered,
      passedInRun: false,
      runStatus: 'not_run_in_pr',
      discoveredCaseCount: matchedCases.length,
      discoveredCaseIds: matchedCases.map(c => c.id),
      explicitL4Command: wf.command ?? null,
    }
  })

  const total = workflowResults.length
  const covered = workflowResults.filter(w => w.covered).length
  const ok = failures.length === 0 && total > 0 && covered === total

  return {
    schemaVersion: 1,
    status: ok ? 'passed' : 'failed',
    ok,
    total,
    covered,
    coveragePct: pct(covered, total),
    passedInRun: 0,
    passedPct: 0,
    executedInPr: false,
    desktopAppLaunched: false,
    realModelsInvoked: false,
    runNote: 'PR gate verifies P0 L4 workflow declarations statically via l4-discovery.mjs without launching AgentDeckTestApp or invoking real models; L4 execution runs in release gates.',
    l4SuiteStatus: discovery?.suite?.status ?? 'unknown',
    l4DiscoveredCaseCount: discoveredCases.length,
    workflows: workflowResults,
    failures,
    reproduceCommand: './test.sh --list --layer L4',
  }
}

function buildFixedDefectRegressionsSummary(migrationAudit, runReport) {
  if (!migrationAudit) {
    return {
      status: 'not_configured',
      ok: true,
      total: 0,
      covered: 0,
      coveragePct: 0,
      passedInRun: 0,
      passedPct: 0,
      baselineLegacyTotal: 0,
      mappedLegacyTotal: 0,
      unmappedLegacyCount: 0,
      legacyTargetCaseCount: 0,
      unexpectedSkipsTotal: 0,
      errors: [],
      warnings: [],
      reproduceCommand: 'node scripts/testing/verify-migration-ledger.mjs --skip-build',
    }
  }

  const s = migrationAudit.summary ?? {
    baselineLegacyTotal: 0,
    mappedLegacyTotal: 0,
    unmappedLegacyCount: 0,
    uniqueTargetCaseCount: 0,
    missingTargetCount: 0,
    legacyTargetCaseCount: 0,
    unexpectedSkipsTotal: 0,
    runCasesChecked: 0,
  }

  const totalTargets = s.uniqueTargetCaseCount ?? 0
  const coveredTargets = Math.max(0, totalTargets - (s.missingTargetCount ?? 0))
  const nonPassedErrors = (migrationAudit.errors ?? []).filter(
    e => e.code === 'required_case_not_passed' || e.code === 'required_case_missing_from_run' || e.code === 'unexplained_skip',
  )
  const explainedSkipCount = (migrationAudit.warnings ?? []).filter(w => w.code === 'explained_skip').length
  const passedTargets = runReport
    ? Math.max(0, totalTargets - nonPassedErrors.length - explainedSkipCount)
    : 0

  // Also check if any migrated target case had an explained skip (still not passed in PR!)
  const hasAnyNonPassed = nonPassedErrors.length > 0 || explainedSkipCount > 0
  const ok = Boolean(migrationAudit.ok) && !hasAnyNonPassed

  return {
    status: ok ? 'passed' : 'failed',
    ok,
    total: totalTargets,
    covered: coveredTargets,
    coveragePct: totalTargets > 0 ? pct(coveredTargets, totalTargets) : 0,
    passedInRun: passedTargets,
    passedPct: totalTargets > 0 ? pct(passedTargets, totalTargets) : 0,
    baselineLegacyTotal: s.baselineLegacyTotal ?? 0,
    mappedLegacyTotal: s.mappedLegacyTotal ?? 0,
    unmappedLegacyCount: s.unmappedLegacyCount ?? 0,
    legacyTargetCaseCount: s.legacyTargetCaseCount ?? 0,
    unexpectedSkipsTotal: s.unexpectedSkipsTotal ?? 0,
    errors: migrationAudit.errors ?? [],
    warnings: migrationAudit.warnings ?? [],
    reproduceCommand: 'node scripts/testing/verify-migration-ledger.mjs --skip-build',
  }
}

function buildFiveCoverageCategories({ scenarioCoverage, p0Checklist, migrationAudit, runReport }) {
  const emptyMetric = {
    status: 'not_evaluated',
    total: 0,
    covered: 0,
    coveragePct: 0,
    selectedInRun: 0,
    passedInRun: 0,
    passedPct: 0,
  }

  const scSummary = scenarioCoverage?.summary ?? null

  const normalStates = scSummary?.observableStates
    ? {
        status: scSummary.observableStates.covered === scSummary.observableStates.total &&
          scSummary.observableStates.passedInRun === scSummary.observableStates.total
          ? 'passed'
          : 'failed',
        ...scSummary.observableStates,
      }
    : emptyMetric

  const entryPoints = scSummary?.entryPoints
    ? {
        status: scSummary.entryPoints.covered === scSummary.entryPoints.total &&
          scSummary.entryPoints.passedInRun === scSummary.entryPoints.total
          ? 'passed'
          : 'failed',
        ...scSummary.entryPoints,
      }
    : emptyMetric

  let declaredKeyBoundaries = emptyMetric
  if (scSummary) {
    const kb = scSummary.keyBoundaries ?? { total: 0, covered: 0, selectedInRun: 0, passedInRun: 0 }
    const unobs = scSummary.unobservableSignals ?? { total: 0, covered: 0, selectedInRun: 0, passedInRun: 0 }
    const cross = scSummary.crossHarnessBoundaries ?? { total: 0, covered: 0, selectedInRun: 0, passedInRun: 0 }
    const total = (kb.total ?? 0) + (unobs.total ?? 0) + (cross.total ?? 0)
    const covered = (kb.covered ?? 0) + (unobs.covered ?? 0) + (cross.covered ?? 0)
    const selectedInRun = (kb.selectedInRun ?? 0) + (unobs.selectedInRun ?? 0) + (cross.selectedInRun ?? 0)
    const passedInRun = (kb.passedInRun ?? 0) + (unobs.passedInRun ?? 0) + (cross.passedInRun ?? 0)
    declaredKeyBoundaries = {
      status: total > 0 && covered === total && passedInRun === total ? 'passed' : 'failed',
      total,
      covered,
      coveragePct: total > 0 ? pct(covered, total) : 0,
      selectedInRun,
      selectedPct: total > 0 ? pct(selectedInRun, total) : 0,
      passedInRun,
      passedPct: total > 0 ? pct(passedInRun, total) : 0,
      breakdown: {
        entryKeyBoundaries: kb,
        unobservableSignals: unobs,
        crossHarnessBoundaries: cross,
      },
    }
  }

  const p0InteractiveWorkflows = p0Checklist
    ? {
        status: p0Checklist.status,
        ok: p0Checklist.ok,
        total: p0Checklist.total,
        covered: p0Checklist.covered,
        coveragePct: p0Checklist.coveragePct,
        selectedInRun: 0,
        passedInRun: p0Checklist.passedInRun,
        passedPct: p0Checklist.passedPct,
        executedInPr: false,
        desktopAppLaunched: false,
        realModelsInvoked: false,
        runNote: p0Checklist.runNote,
        workflows: p0Checklist.workflows,
      }
    : {
        ...emptyMetric,
        ok: false,
        executedInPr: false,
        desktopAppLaunched: false,
        realModelsInvoked: false,
        workflows: [],
      }

  const fixedDefectRegressions = buildFixedDefectRegressionsSummary(migrationAudit, runReport)

  return {
    supportedHarnessNormalStates: normalStates,
    declaredKeyBoundaries,
    independentMonitoringEntries: entryPoints,
    p0InteractiveWorkflows,
    fixedDefectRegressions,
  }
}

function evaluateSwiftLanguageCoverage({ swiftCoverage, swiftBaseline, coverageStage }) {
  const enforceCore = coverageStage === 'enforce_all'
  const enforceNew = coverageStage === 'enforce_new' || coverageStage === 'enforce_all'

  if (!swiftCoverage) {
    return {
      language: 'swift',
      collected: false,
      status: 'uncollected',
      coreBusiness: {
        status: 'uncollected',
        coveredLines: 0,
        executableLines: 0,
        uncoveredLines: 0,
        lineCoveragePct: null,
        targetPct: CORE_TARGET_PCT,
        gapToTargetPct: CORE_TARGET_PCT,
        meetsTarget: false,
        hasUncollectedGaps: true,
        uncollectedModules: [],
        uncollectedFiles: [],
        enforced: enforceCore,
      },
      newBusinessLines: {
        status: 'uncollected',
        baseRef: null,
        coveredLines: 0,
        executableLines: 0,
        uncoveredLines: 0,
        lineCoveragePct: null,
        targetPct: NEW_TARGET_PCT,
        gapToTargetPct: null,
        meetsTarget: null,
        enforced: enforceNew,
      },
      baselineComparison: swiftBaseline?.coreBusiness
        ? {
            baselinePct: swiftBaseline.coreBusiness.lineCoveragePct ?? null,
            baselineCommit: swiftBaseline.metadata?.commit ?? null,
            deltaFromBaselinePct: null,
          }
        : null,
      modules: [],
      uncollectedModules: [],
      uncollectedFiles: [],
      hasUncollectedGaps: true,
      stagedEvaluation: {
        stage: coverageStage,
        coreTargetPct: CORE_TARGET_PCT,
        newTargetPct: NEW_TARGET_PCT,
        coreEnforced: enforceCore,
        newEnforced: enforceNew,
        coreGatePassed: !enforceCore,
        newGatePassed: !enforceNew,
      },
      raw: null,
    }
  }

  const cb = swiftCoverage.coreBusiness ?? {}
  const nb = swiftCoverage.newBusinessLines ?? {}
  const baselinePct = swiftBaseline?.coreBusiness?.lineCoveragePct ?? null
  const deltaFromBaselinePct =
    baselinePct !== null && cb.lineCoveragePct !== null && cb.lineCoveragePct !== undefined
      ? round2(cb.lineCoveragePct - baselinePct)
      : null

  const newApplicable = nb.status === 'applicable' || nb.status === 'measured' || nb.status === 'incomplete'
  const coreGatePassed = !enforceCore || (cb.meetsTarget === true && !cb.hasUncollectedGaps)
  const newGatePassed = !enforceNew || !newApplicable || nb.meetsTarget === true

  return {
    language: 'swift',
    collected: cb.status !== 'uncollected',
    status: cb.status ?? 'uncollected',
    coreBusiness: {
      status: cb.status ?? 'uncollected',
      coveredLines: cb.coveredLines ?? 0,
      executableLines: cb.executableLines ?? 0,
      uncoveredLines: cb.uncoveredLines ?? 0,
      lineCoveragePct: cb.lineCoveragePct ?? null,
      targetPct: cb.targetPct ?? CORE_TARGET_PCT,
      gapToTargetPct: cb.gapToTargetPct ?? null,
      meetsTarget: Boolean(cb.meetsTarget),
      hasUncollectedGaps: Boolean(cb.hasUncollectedGaps),
      uncollectedModules: cb.uncollectedModules ?? [],
      uncollectedFiles: cb.uncollectedFiles ?? [],
      completenessNote: cb.completenessNote ?? null,
      enforced: enforceCore,
    },
    newBusinessLines: {
      status: nb.status ?? 'unavailable',
      baseRef: nb.baseRef ?? swiftCoverage.metadata?.baseRef ?? null,
      baseCommit: nb.baseCommit ?? swiftCoverage.metadata?.baseCommit ?? null,
      coveredLines: nb.coveredLines ?? 0,
      executableLines: nb.executableLines ?? 0,
      uncoveredLines: nb.uncoveredLines ?? 0,
      lineCoveragePct: nb.lineCoveragePct ?? null,
      targetPct: nb.targetPct ?? NEW_TARGET_PCT,
      gapToTargetPct: nb.gapToTargetPct ?? null,
      meetsTarget: nb.meetsTarget ?? null,
      completenessNote: nb.completenessNote ?? null,
      enforced: enforceNew,
    },
    baselineComparison: baselinePct !== null
      ? {
          baselinePct,
          baselineCommit: swiftBaseline?.metadata?.commit ?? null,
          deltaFromBaselinePct,
        }
      : null,
    modules: (swiftCoverage.modules ?? []).map(m => ({
      id: m.id,
      name: m.name,
      status: m.status,
      coveredLines: m.coveredLines,
      executableLines: m.executableLines,
      uncoveredLines: m.uncoveredLines,
      lineCoveragePct: m.lineCoveragePct,
      targetPct: m.targetPct ?? CORE_TARGET_PCT,
      gapToTargetPct: m.gapToTargetPct,
      meetsTarget: Boolean(m.meetsTarget),
      uncollectedFileCount: m.uncollectedFileCount ?? 0,
      uncollectedFiles: m.uncollectedFiles ?? [],
    })),
    uncollectedModules: cb.uncollectedModules ?? [],
    uncollectedFiles: cb.uncollectedFiles ?? [],
    hasUncollectedGaps: Boolean(cb.hasUncollectedGaps),
    stagedEvaluation: {
      stage: coverageStage,
      coreTargetPct: CORE_TARGET_PCT,
      newTargetPct: NEW_TARGET_PCT,
      coreEnforced: enforceCore,
      newEnforced: enforceNew,
      coreGatePassed,
      newGatePassed,
    },
    raw: swiftCoverage,
  }
}

function evaluateNodeLanguageCoverage({ nodeCoverage, nodeBaseline, coverageStage }) {
  const enforceCore = coverageStage === 'enforce_all'
  const enforceNew = coverageStage === 'enforce_new' || coverageStage === 'enforce_all'

  if (!nodeCoverage) {
    return {
      language: 'node',
      collected: false,
      status: 'uncollected',
      coreBusiness: {
        status: 'uncollected',
        coveredLines: 0,
        executableLines: 0,
        uncoveredLines: 0,
        lineCoveragePct: null,
        targetPct: CORE_TARGET_PCT,
        gapToTargetPct: CORE_TARGET_PCT,
        meetsTarget: false,
        hasUncollectedGaps: true,
        uncollectedModules: [],
        enforced: enforceCore,
      },
      newBusinessLines: {
        status: 'uncollected',
        baseRef: null,
        coveredLines: 0,
        executableLines: 0,
        uncoveredLines: 0,
        lineCoveragePct: null,
        targetPct: NEW_TARGET_PCT,
        gapToTargetPct: null,
        meetsTarget: null,
        enforced: enforceNew,
      },
      baselineComparison: nodeBaseline?.summary?.business
        ? {
            baselinePct: nodeBaseline.summary.business.lineCoveragePct ?? null,
            baselineCommit: nodeBaseline.commit ?? null,
            deltaFromBaselinePct: null,
          }
        : null,
      byRole: {},
      modules: [],
      uncollectedModules: [],
      hasUncollectedGaps: true,
      stagedEvaluation: {
        stage: coverageStage,
        coreTargetPct: CORE_TARGET_PCT,
        newTargetPct: NEW_TARGET_PCT,
        coreEnforced: enforceCore,
        newEnforced: enforceNew,
        coreGatePassed: !enforceCore,
        newGatePassed: !enforceNew,
      },
      raw: null,
    }
  }

  const biz = nodeCoverage.summary?.business ?? {}
  const nb = nodeCoverage.newBusinessLines ?? {}
  const uncollectedModules = biz.uncollectedModules ?? []
  const hasUncollectedGaps = (biz.uncollectedCount ?? uncollectedModules.length) > 0 || biz.status !== 'collected'
  const baselinePct = nodeBaseline?.summary?.business?.lineCoveragePct ?? null
  const deltaFromBaselinePct =
    baselinePct !== null && biz.lineCoveragePct !== null && biz.lineCoveragePct !== undefined
      ? round2(biz.lineCoveragePct - baselinePct)
      : null

  const newApplicable = nb.status === 'measured' || nb.status === 'incomplete'
  const coreGatePassed = !enforceCore || (biz.meetsTarget === true && !hasUncollectedGaps)
  const newGatePassed = !enforceNew || !newApplicable || nb.meetsTarget === true

  return {
    language: 'node',
    collected: nodeCoverage.status !== 'uncollected',
    status: nodeCoverage.status ?? biz.status ?? 'uncollected',
    coreBusiness: {
      status: biz.status ?? 'uncollected',
      coveredLines: biz.coveredLines ?? 0,
      executableLines: biz.executableLines ?? 0,
      uncoveredLines: biz.uncoveredLines ?? 0,
      lineCoveragePct: biz.lineCoveragePct ?? null,
      targetPct: biz.targetPct ?? CORE_TARGET_PCT,
      gapToTargetPct: biz.gapToTargetPct ?? null,
      meetsTarget: Boolean(biz.meetsTarget) && !hasUncollectedGaps,
      hasUncollectedGaps,
      uncollectedModules,
      enforced: enforceCore,
    },
    newBusinessLines: {
      status: nb.status ?? 'unavailable',
      baseRef: nb.baseRef ?? null,
      baseCommit: nb.baseCommit ?? null,
      coveredLines: nb.coveredLines ?? 0,
      executableLines: nb.executableLines ?? 0,
      uncoveredLines: nb.uncoveredLines ?? 0,
      lineCoveragePct: nb.lineCoveragePct ?? null,
      targetPct: nb.targetPct ?? NEW_TARGET_PCT,
      gapToTargetPct: nb.gapToTargetPct ?? null,
      meetsTarget: nb.meetsTarget ?? null,
      reason: nb.reason ?? null,
      enforced: enforceNew,
    },
    baselineComparison: baselinePct !== null
      ? {
          baselinePct,
          baselineCommit: nodeBaseline?.commit ?? null,
          deltaFromBaselinePct,
        }
      : null,
    byRole: nodeCoverage.summary?.byRole ?? {},
    modules: (nodeCoverage.modules ?? []).map(m => ({
      path: m.path,
      role: m.role,
      roleLabel: m.roleLabel,
      status: m.status,
      coveredLines: m.coveredLines,
      executableLines: m.executableLines,
      uncoveredLines: m.uncoveredLines,
      lineCoveragePct: m.lineCoveragePct,
      targetPct: m.targetPct ?? CORE_TARGET_PCT,
      gapToTargetPct: m.gapToTargetPct,
      meetsTarget: Boolean(m.meetsTarget),
      uncollectedReason: m.uncollectedReason ?? null,
    })),
    uncollectedModules,
    hasUncollectedGaps,
    stagedEvaluation: {
      stage: coverageStage,
      coreTargetPct: CORE_TARGET_PCT,
      newTargetPct: NEW_TARGET_PCT,
      coreEnforced: enforceCore,
      newEnforced: enforceNew,
      coreGatePassed,
      newGatePassed,
    },
    raw: nodeCoverage,
  }
}

export function evaluatePrGate({
  manifest = null,
  runReport,
  scenarioCoverage = null,
  p0Checklist = null,
  migrationAudit = null,
  swiftCoverage = null,
  nodeCoverage = null,
  swiftBaseline = null,
  nodeBaseline = null,
  requiredSuites = DEFAULT_PR_REQUIRED_SUITES,
  coverageStage = 'observe',
  requireScenarioCoverage = true,
  requireP0Checklist = true,
  requireMigrationAudit = false,
  reproduceCommand = 'node scripts/testing/run-pr-gate.mjs',
  artifacts = {},
  generatedAt = new Date().toISOString(),
} = {}) {
  if (!VALID_COVERAGE_STAGES.includes(coverageStage)) {
    throw new Error(`Invalid coverageStage ${JSON.stringify(coverageStage)}; expected one of ${VALID_COVERAGE_STAGES.join(', ')}`)
  }

  const failures = []
  const resolvedSwiftCov = swiftCoverage ?? runReport?.coverage?.swift ?? null
  const resolvedNodeCov = nodeCoverage ?? runReport?.coverage?.node ?? null

  // 1. Strict full-manifest check: NEVER allow partial or affected scope to count as a PR pass
  const rawSelection = runReport?.selection ?? manifest?.selection ?? {}
  if (
    rawSelection.mode === 'affected' ||
    rawSelection.isPartial === true ||
    rawSelection.fullPassProof === false
  ) {
    failures.push({
      code: 'partial_scope_not_allowed',
      category: 'scope',
      message: `PR gate requires the complete current-commit L1-L3 + Node manifest; received partial/affected scope (mode=${rawSelection.mode ?? 'unknown'}, isPartial=${String(rawSelection.isPartial)}, fullPassProof=${String(rawSelection.fullPassProof)}).`,
      reproduceCommand,
    })
  }

  // 2. Verify all required suites are present and passed
  const suites = Array.isArray(runReport?.suites) ? runReport.suites : []
  const suiteById = new Map(suites.map(s => [s.id, s]))

  for (const reqId of requiredSuites ?? []) {
    const found = suiteById.get(reqId)
    if (!found) {
      failures.push({
        code: 'required_suite_missing',
        category: 'suite',
        suiteId: reqId,
        message: `Required PR test suite "${reqId}" is missing from the executed manifest.`,
        reproduceCommand,
      })
    } else if (found.status === 'suite_missing' || found.status === 'discovery_failure' || found.status === 'empty_suite') {
      failures.push({
        code: 'required_suite_missing',
        category: 'suite',
        suiteId: reqId,
        status: found.status,
        message: `Required PR test suite "${reqId}" did not run cleanly (status=${found.status}${found.reason ? `: ${found.reason}` : ''}).`,
        reproduceCommand,
      })
    } else if (found.status !== 'passed') {
      failures.push({
        code: 'suite_failed',
        category: 'suite',
        suiteId: reqId,
        status: found.status,
        exitCode: found.exitCode ?? null,
        signal: found.signal ?? null,
        message: `Required PR test suite "${reqId}" finished with status=${found.status}${found.signal ? ` (signal=${found.signal})` : ''}${found.reason ? `: ${found.reason}` : ''}.`,
        reproduceCommand,
      })
    }
  }

  // Also flag any unexpected non-required suite failure/missing
  for (const s of suites) {
    if ((requiredSuites ?? []).includes(s.id)) continue
    if (s.status !== 'passed') {
      failures.push({
        code: s.status === 'suite_missing' ? 'required_suite_missing' : 'suite_failed',
        category: 'suite',
        suiteId: s.id,
        status: s.status,
        message: `Test suite "${s.id}" finished with status=${s.status}${s.reason ? `: ${s.reason}` : ''}.`,
        reproduceCommand,
      })
    }
  }

  // 3. Verify every executed case: assertion failure, required case skipped, process interruption, not_started, flaky, environment_error ALL fail PR gate
  const cases = Array.isArray(runReport?.cases) ? runReport.cases : []
  for (const c of cases) {
    if (c.status === 'passed') continue
    if (c.status === 'failed') {
      failures.push({
        code: 'test_case_failed',
        category: 'case',
        caseId: c.id,
        suiteId: c.suite,
        layer: c.layer,
        expected: c.expected ?? null,
        actual: c.actual ?? null,
        message: `Test case failed: ${c.id}${c.actual ? ` — ${c.actual}` : ''}`,
        reproduceCommand: c.reproduceCommand ?? reproduceCommand,
      })
    } else if (c.status === 'skipped') {
      failures.push({
        code: 'required_case_skipped',
        category: 'case',
        caseId: c.id,
        suiteId: c.suite,
        layer: c.layer,
        skipReason: c.skipReason ?? null,
        message: `Required test case was skipped (skips never count as pass in PR gate): ${c.id}${c.skipReason ? ` (${c.skipReason})` : ''}`,
        reproduceCommand: c.reproduceCommand ?? reproduceCommand,
      })
    } else if (c.status === 'interrupted') {
      failures.push({
        code: 'process_interrupted',
        category: 'case',
        caseId: c.id,
        suiteId: c.suite,
        layer: c.layer,
        interruptionEvidence: c.interruptionEvidence ?? null,
        message: `Test case process was interrupted before completion: ${c.id}`,
        reproduceCommand: c.reproduceCommand ?? reproduceCommand,
      })
    } else if (c.status === 'not_started') {
      failures.push({
        code: 'case_not_started',
        category: 'case',
        caseId: c.id,
        suiteId: c.suite,
        layer: c.layer,
        message: `Scheduled test case never started (suite aborted or truncated): ${c.id}`,
        reproduceCommand: c.reproduceCommand ?? reproduceCommand,
      })
    } else if (c.status === 'flaky') {
      failures.push({
        code: 'case_flaky',
        category: 'case',
        caseId: c.id,
        suiteId: c.suite,
        layer: c.layer,
        message: `Test case was flaky (initial attempt failed): ${c.id}`,
        reproduceCommand: c.reproduceCommand ?? reproduceCommand,
      })
    } else if (c.status === 'environment_error') {
      failures.push({
        code: 'environment_error',
        category: 'case',
        caseId: c.id,
        suiteId: c.suite,
        layer: c.layer,
        message: `Test case hit environment error: ${c.id}`,
        reproduceCommand: c.reproduceCommand ?? reproduceCommand,
      })
    }
  }

  // 4. Scenario coverage completeness (normal states, key boundaries, unobservable no-guessing, independent monitoring entries)
  if (requireScenarioCoverage) {
    if (!scenarioCoverage) {
      failures.push({
        code: 'scenario_coverage_missing',
        category: 'scenario_coverage',
        message: 'Agent scenario coverage completeness check did not run.',
        reproduceCommand: 'node scripts/testing/check-scenario-coverage.mjs',
      })
    } else {
      if (scenarioCoverage.status !== 'passed' || !scenarioCoverage.coverageComplete || scenarioCoverage.runAllPassed === false) {
        const scFailures = Array.isArray(scenarioCoverage.failures) ? scenarioCoverage.failures : []
        if (scFailures.length > 0) {
          for (const f of scFailures) {
            failures.push({
              code: f.code ?? 'scenario_coverage_failed',
              category: 'scenario_coverage',
              harness: f.harness ?? null,
              entryId: f.entryId ?? null,
              missingItem: f.missingItem ?? null,
              message: f.message ?? 'Scenario coverage completeness check failed.',
              reproduceCommand: scenarioCoverage.reproduceCommand ?? 'node scripts/testing/check-scenario-coverage.mjs',
            })
          }
        } else {
          failures.push({
            code: 'scenario_coverage_failed',
            category: 'scenario_coverage',
            message: `Scenario coverage completeness check failed (status=${scenarioCoverage.status}, coverageComplete=${String(scenarioCoverage.coverageComplete)}, runAllPassed=${String(scenarioCoverage.runAllPassed)}).`,
            reproduceCommand: scenarioCoverage.reproduceCommand ?? 'node scripts/testing/check-scenario-coverage.mjs',
          })
        }
      }
    }
  }

  // 5. P0 interactive workflow checklist (static declaration check only — never launches desktop app)
  if (requireP0Checklist) {
    if (!p0Checklist) {
      failures.push({
        code: 'p0_checklist_missing',
        category: 'p0_interactive_workflows',
        message: 'P0 interactive workflow checklist verification did not run.',
        reproduceCommand: './test.sh --list --layer L4',
      })
    } else if (!p0Checklist.ok) {
      for (const f of p0Checklist.failures ?? []) {
        failures.push(f)
      }
      if ((p0Checklist.failures ?? []).length === 0) {
        failures.push({
          code: 'p0_workflow_missing',
          category: 'p0_interactive_workflows',
          message: `P0 interactive workflow checklist incomplete (${p0Checklist.covered}/${p0Checklist.total}).`,
          reproduceCommand: './test.sh --list --layer L4',
        })
      }
    }
  }

  // 6. Fixed-defect regressions & migration ledger audit
  const coverageCategories = buildFiveCoverageCategories({
    scenarioCoverage,
    p0Checklist,
    migrationAudit,
    runReport,
  })

  if (requireMigrationAudit && !migrationAudit) {
    failures.push({
      code: 'migration_ledger_missing',
      category: 'fixed_defect_regressions',
      message: 'Migration ledger / fixed-defect regression audit is required but was not provided.',
      reproduceCommand: 'node scripts/testing/verify-migration-ledger.mjs --skip-build',
    })
  } else if (migrationAudit && !coverageCategories.fixedDefectRegressions.ok) {
    for (const err of migrationAudit.errors ?? []) {
      failures.push({
        code: `fixed_defect_regression_${err.code ?? 'error'}`,
        category: 'fixed_defect_regressions',
        targetId: err.targetId ?? err.caseId ?? null,
        message: err.message ?? 'Fixed-defect regression audit error.',
        reproduceCommand: 'node scripts/testing/verify-migration-ledger.mjs --skip-build',
      })
    }
    for (const warn of migrationAudit.warnings ?? []) {
      if (warn.code === 'explained_skip') {
        failures.push({
          code: 'fixed_defect_regression_skipped',
          category: 'fixed_defect_regressions',
          targetId: warn.targetId ?? null,
          message: `Fixed-defect regression case was skipped in PR gate: ${warn.targetId} (${warn.skipReason})`,
          reproduceCommand: 'node scripts/testing/verify-migration-ledger.mjs --skip-build',
        })
      }
    }
  }

  // 7. Strictly separate Swift & Node coverage evaluation (NEVER combined!)
  const swiftEval = evaluateSwiftLanguageCoverage({
    swiftCoverage: resolvedSwiftCov,
    swiftBaseline,
    coverageStage,
  })
  const nodeEval = evaluateNodeLanguageCoverage({
    nodeCoverage: resolvedNodeCov,
    nodeBaseline,
    coverageStage,
  })

  if (!swiftEval.stagedEvaluation.coreGatePassed) {
    failures.push({
      code: 'swift_core_coverage_below_target',
      category: 'coverage_swift',
      language: 'swift',
      actualPct: swiftEval.coreBusiness.lineCoveragePct,
      targetPct: CORE_TARGET_PCT,
      uncollectedModules: swiftEval.uncollectedModules,
      message: `Swift core business coverage (${swiftEval.coreBusiness.lineCoveragePct ?? 'uncollected'}%) failed enforced ${CORE_TARGET_PCT}% target${swiftEval.hasUncollectedGaps ? ` (uncollected modules: ${swiftEval.uncollectedModules.join(', ')})` : ''}.`,
      reproduceCommand,
    })
  }
  if (!swiftEval.stagedEvaluation.newGatePassed) {
    failures.push({
      code: 'swift_new_coverage_below_target',
      category: 'coverage_swift',
      language: 'swift',
      actualPct: swiftEval.newBusinessLines.lineCoveragePct,
      targetPct: NEW_TARGET_PCT,
      message: `Swift new business lines coverage (${swiftEval.newBusinessLines.lineCoveragePct ?? 'uncollected'}%) failed enforced ${NEW_TARGET_PCT}% target.`,
      reproduceCommand,
    })
  }
  if (!nodeEval.stagedEvaluation.coreGatePassed) {
    failures.push({
      code: 'node_core_coverage_below_target',
      category: 'coverage_node',
      language: 'node',
      actualPct: nodeEval.coreBusiness.lineCoveragePct,
      targetPct: CORE_TARGET_PCT,
      uncollectedModules: nodeEval.uncollectedModules,
      message: `Node core business coverage (${nodeEval.coreBusiness.lineCoveragePct ?? 'uncollected'}%) failed enforced ${CORE_TARGET_PCT}% target${nodeEval.hasUncollectedGaps ? ` (uncollected modules: ${nodeEval.uncollectedModules.join(', ')})` : ''}.`,
      reproduceCommand,
    })
  }
  if (!nodeEval.stagedEvaluation.newGatePassed) {
    failures.push({
      code: 'node_new_coverage_below_target',
      category: 'coverage_node',
      language: 'node',
      actualPct: nodeEval.newBusinessLines.lineCoveragePct,
      targetPct: NEW_TARGET_PCT,
      message: `Node new business lines coverage (${nodeEval.newBusinessLines.lineCoveragePct ?? 'uncollected'}%) failed enforced ${NEW_TARGET_PCT}% target.`,
      reproduceCommand,
    })
  }

  const passed = failures.length === 0
  const hasEnvError = failures.some(f => f.code === 'environment_error')
  const exitCode = passed
    ? EXIT_CODES.OK
    : (hasEnvError && failures.every(f => f.code === 'environment_error' || f.code === 'suite_failed')
        ? EXIT_CODES.ENVIRONMENT_ERROR
        : EXIT_CODES.TEST_FAILURE)

  const isPartialInput =
    rawSelection.mode === 'affected' ||
    rawSelection.isPartial === true ||
    rawSelection.fullPassProof === false

  return {
    schemaVersion: 1,
    kind: 'pr_full_l1_l3_gate',
    generatedAt,
    redacted: false,
    commit: runReport?.commit ?? manifest?.commit ?? 'unknown',
    overallStatus: passed ? 'passed' : 'failed',
    exitCode,
    reproduceCommand,
    selection: {
      mode: isPartialInput ? (rawSelection.mode ?? 'partial') : 'pr_full_l1_l3',
      layers: ['L1', 'L2', 'L3', 'node'],
      requiredSuites: [...(requiredSuites ?? [])],
      isPartial: isPartialInput,
      fullPassProof: !isPartialInput && passed,
      l4ExecutedInPr: false,
    },
    environmentIsolation: {
      disallowRealModels: true,
      envVar: 'AGENTDECK_DISALLOW_REAL_MODELS=1',
      stealsForegroundFocus: false,
      usesPersonalSessions: false,
      usesRealHosts: false,
      usesPhysicalHardware: false,
      desktopL4Launched: false,
    },
    summary: runReport?.summary ?? {
      total: 0,
      passed: 0,
      failed: 0,
      skipped: 0,
      not_started: 0,
      interrupted: 0,
      environment_error: 0,
      flaky: 0,
      suitesTotal: suites.length,
      suitesPassed: suites.filter(s => s.status === 'passed').length,
      suitesFailed: suites.filter(s => s.status !== 'passed' && s.status !== 'suite_missing').length,
      suitesMissing: suites.filter(s => s.status === 'suite_missing').length,
    },
    suites,
    cases,
    coverageCategories,
    coverage: {
      combinedCoverageForbidden: true,
      stage: coverageStage,
      targets: {
        coreBusinessPct: CORE_TARGET_PCT,
        newBusinessPct: NEW_TARGET_PCT,
      },
      languages: {
        swift: swiftEval,
        node: nodeEval,
      },
    },
    scenarioCoverage,
    p0InteractiveChecklist: p0Checklist,
    migrationAudit,
    failures,
    artifacts,
  }
}

function formatPctText(val) {
  if (val === null || val === undefined) return 'uncollected'
  return `${val}%`
}

export function formatPrGateSummaryText(report) {
  const s = report.summary ?? {}
  const cats = report.coverageCategories ?? {}
  const swift = report.coverage?.languages?.swift
  const node = report.coverage?.languages?.node
  const lines = [
    '',
    `=== AgentDeck PR Full L1-L3 Gate (${report.overallStatus}) ===`,
    `Commit: ${report.commit} | Mode: ${report.selection?.mode} | isPartial=${String(report.selection?.isPartial)} | fullPassProof=${String(report.selection?.fullPassProof)}`,
    `Isolation: AGENTDECK_DISALLOW_REAL_MODELS=1 | focusStealing=false | desktopL4Launched=false`,
    `Cases: total=${s.total ?? 0} passed=${s.passed ?? 0} failed=${s.failed ?? 0} skipped=${s.skipped ?? 0} not_started=${s.not_started ?? 0} interrupted=${s.interrupted ?? 0} flaky=${s.flaky ?? 0}`,
    'Coverage Categories (Covered vs Passed in Run):',
    `  1. Supported Harness Normal States:  ${cats.supportedHarnessNormalStates?.covered ?? 0}/${cats.supportedHarnessNormalStates?.total ?? 0} covered | ${cats.supportedHarnessNormalStates?.passedInRun ?? 0}/${cats.supportedHarnessNormalStates?.total ?? 0} passed`,
    `  2. Declared Key Boundaries:          ${cats.declaredKeyBoundaries?.covered ?? 0}/${cats.declaredKeyBoundaries?.total ?? 0} covered | ${cats.declaredKeyBoundaries?.passedInRun ?? 0}/${cats.declaredKeyBoundaries?.total ?? 0} passed`,
    `  3. Independent Monitoring Entries:   ${cats.independentMonitoringEntries?.covered ?? 0}/${cats.independentMonitoringEntries?.total ?? 0} covered | ${cats.independentMonitoringEntries?.passedInRun ?? 0}/${cats.independentMonitoringEntries?.total ?? 0} passed`,
    `  4. P0 Interactive Workflows (L4):    ${cats.p0InteractiveWorkflows?.covered ?? 0}/${cats.p0InteractiveWorkflows?.total ?? 0} covered | 0/${cats.p0InteractiveWorkflows?.total ?? 0} passed (not_run_in_pr; static declaration verified)`,
    `  5. Fixed-Defect Regressions:         ${cats.fixedDefectRegressions?.covered ?? 0}/${cats.fixedDefectRegressions?.total ?? 0} covered | ${cats.fixedDefectRegressions?.passedInRun ?? 0}/${cats.fixedDefectRegressions?.total ?? 0} passed`,
    `Code Coverage (Stage: ${report.coverage?.stage ?? 'observe'} — Swift & Node strictly separate, NEVER merged):`,
    `  Swift: core=${formatPctText(swift?.coreBusiness?.lineCoveragePct)} (target ${CORE_TARGET_PCT}%, uncollected=[${(swift?.uncollectedModules ?? []).join(', ')}]) | new=${swift?.newBusinessLines?.status === 'not_applicable' ? 'not_applicable' : formatPctText(swift?.newBusinessLines?.lineCoveragePct)} (target ${NEW_TARGET_PCT}%)`,
    `  Node:  core=${formatPctText(node?.coreBusiness?.lineCoveragePct)} (target ${CORE_TARGET_PCT}%, uncollected=[${(node?.uncollectedModules ?? []).join(', ')}]) | new=${node?.newBusinessLines?.status === 'not_applicable' ? 'not_applicable' : formatPctText(node?.newBusinessLines?.lineCoveragePct)} (target ${NEW_TARGET_PCT}%)`,
  ]
  if ((report.failures ?? []).length > 0) {
    lines.push(`PR Gate Failures (${report.failures.length}):`)
    for (const f of report.failures.slice(0, 30)) {
      lines.push(`  - [${f.code}] ${f.message}`)
    }
    if (report.failures.length > 30) {
      lines.push(`  ... and ${report.failures.length - 30} more failure(s)`)
    }
  }
  lines.push(`Reproduce: ${report.reproduceCommand}`)
  if (report.artifacts?.prGateJsonPath) {
    lines.push(`JSON Report: ${report.artifacts.prGateJsonPath}`)
  }
  if (report.artifacts?.prGateHtmlPath) {
    lines.push(`HTML Report: ${report.artifacts.prGateHtmlPath}`)
  }
  return lines.join('\n') + '\n'
}

export function formatPrGateMarkdownSummary(report) {
  const s = report.summary ?? {}
  const cats = report.coverageCategories ?? {}
  const swift = report.coverage?.languages?.swift
  const node = report.coverage?.languages?.node
  const statusIcon = report.overallStatus === 'passed' ? 'PASS' : 'FAIL'

  const lines = [
    `## AgentDeck PR Full L1–L3 Gate: **${statusIcon}**`,
    '',
    `- **Commit**: \`${report.commit}\``,
    `- **Scope**: \`${report.selection?.mode}\` (\`isPartial=${String(report.selection?.isPartial)}\`, \`fullPassProof=${String(report.selection?.fullPassProof)}\`)`,
    `- **Isolation**: \`AGENTDECK_DISALLOW_REAL_MODELS=1\`, zero foreground focus stealing, zero L4 desktop app launch, zero personal data/hosts/hardware`,
    `- **Cases**: total=${s.total ?? 0}, passed=${s.passed ?? 0}, failed=${s.failed ?? 0}, skipped=${s.skipped ?? 0}, not_started=${s.not_started ?? 0}, interrupted=${s.interrupted ?? 0}, flaky=${s.flaky ?? 0}`,
    '',
    '### Five Required Coverage Categories (Covered vs Passed in Run)',
    '',
    '| Category | Covered | Passed in Run | Status |',
    '| --- | --- | --- | --- |',
    `| 1. Supported Harness Normal States | ${cats.supportedHarnessNormalStates?.covered ?? 0}/${cats.supportedHarnessNormalStates?.total ?? 0} (${cats.supportedHarnessNormalStates?.coveragePct ?? 0}%) | ${cats.supportedHarnessNormalStates?.passedInRun ?? 0}/${cats.supportedHarnessNormalStates?.total ?? 0} (${cats.supportedHarnessNormalStates?.passedPct ?? 0}%) | \`${cats.supportedHarnessNormalStates?.status ?? 'n/a'}\` |`,
    `| 2. Declared Key Boundaries | ${cats.declaredKeyBoundaries?.covered ?? 0}/${cats.declaredKeyBoundaries?.total ?? 0} (${cats.declaredKeyBoundaries?.coveragePct ?? 0}%) | ${cats.declaredKeyBoundaries?.passedInRun ?? 0}/${cats.declaredKeyBoundaries?.total ?? 0} (${cats.declaredKeyBoundaries?.passedPct ?? 0}%) | \`${cats.declaredKeyBoundaries?.status ?? 'n/a'}\` |`,
    `| 3. Independent Monitoring Entries | ${cats.independentMonitoringEntries?.covered ?? 0}/${cats.independentMonitoringEntries?.total ?? 0} (${cats.independentMonitoringEntries?.coveragePct ?? 0}%) | ${cats.independentMonitoringEntries?.passedInRun ?? 0}/${cats.independentMonitoringEntries?.total ?? 0} (${cats.independentMonitoringEntries?.passedPct ?? 0}%) | \`${cats.independentMonitoringEntries?.status ?? 'n/a'}\` |`,
    `| 4. P0 Interactive Workflows (L4 static check) | ${cats.p0InteractiveWorkflows?.covered ?? 0}/${cats.p0InteractiveWorkflows?.total ?? 0} (${cats.p0InteractiveWorkflows?.coveragePct ?? 0}%) | 0/${cats.p0InteractiveWorkflows?.total ?? 0} (\`not_run_in_pr\`) | \`${cats.p0InteractiveWorkflows?.status ?? 'n/a'}\` |`,
    `| 5. Fixed-Defect Regressions | ${cats.fixedDefectRegressions?.covered ?? 0}/${cats.fixedDefectRegressions?.total ?? 0} (${cats.fixedDefectRegressions?.coveragePct ?? 0}%) | ${cats.fixedDefectRegressions?.passedInRun ?? 0}/${cats.fixedDefectRegressions?.total ?? 0} (${cats.fixedDefectRegressions?.passedPct ?? 0}%) | \`${cats.fixedDefectRegressions?.status ?? 'n/a'}\` |`,
    '',
    `### Per-Language Business Coverage (Stage: \`${report.coverage?.stage ?? 'observe'}\` — Strictly Separate, Never Merged)`,
    '',
    '| Language | Core Business (Target ≥ 90%) | Uncollected Modules | New Business Lines (Target ≥ 85%) | Baseline Delta |',
    '| --- | --- | --- | --- | --- |',
    `| **Swift** | ${formatPctText(swift?.coreBusiness?.lineCoveragePct)} (${swift?.coreBusiness?.coveredLines ?? 0}/${swift?.coreBusiness?.executableLines ?? 0}) | ${(swift?.uncollectedModules ?? []).length > 0 ? swift.uncollectedModules.map(m => `\`${m}\``).join(', ') : 'none'} | ${swift?.newBusinessLines?.status === 'not_applicable' ? 'not_applicable' : formatPctText(swift?.newBusinessLines?.lineCoveragePct)} | ${swift?.baselineComparison?.deltaFromBaselinePct !== null && swift?.baselineComparison?.deltaFromBaselinePct !== undefined ? `${swift.baselineComparison.deltaFromBaselinePct >= 0 ? '+' : ''}${swift.baselineComparison.deltaFromBaselinePct}%` : '—'} |`,
    `| **Node** | ${formatPctText(node?.coreBusiness?.lineCoveragePct)} (${node?.coreBusiness?.coveredLines ?? 0}/${node?.coreBusiness?.executableLines ?? 0}) | ${(node?.uncollectedModules ?? []).length > 0 ? node.uncollectedModules.map(m => `\`${m}\``).join(', ') : 'none'} | ${node?.newBusinessLines?.status === 'not_applicable' ? 'not_applicable' : formatPctText(node?.newBusinessLines?.lineCoveragePct)} | ${node?.baselineComparison?.deltaFromBaselinePct !== null && node?.baselineComparison?.deltaFromBaselinePct !== undefined ? `${node.baselineComparison.deltaFromBaselinePct >= 0 ? '+' : ''}${node.baselineComparison.deltaFromBaselinePct}%` : '—'} |`,
    '',
  ]

  if ((report.failures ?? []).length > 0) {
    lines.push(`### Failures (${report.failures.length})`, '')
    for (const f of report.failures.slice(0, 30)) {
      lines.push(`- \`[${f.code}]\` ${f.message} — Reproduce: \`${f.reproduceCommand ?? report.reproduceCommand}\``)
    }
    lines.push('')
  }

  lines.push(`**Reproduce locally**: \`${report.reproduceCommand}\``, '')
  return lines.join('\n')
}

export function renderPrGateHtmlReport(report) {
  const s = report.summary ?? {}
  const cats = report.coverageCategories ?? {}
  const swift = report.coverage?.languages?.swift
  const node = report.coverage?.languages?.node

  const badge = (label, ok) =>
    `<span class="badge" style="background:${ok ? '#15803d' : '#b91c1c'}">${escapeHtml(label)}</span>`
  const neutralBadge = (label, color = '#4b5563') =>
    `<span class="badge" style="background:${color}">${escapeHtml(label)}</span>`

  const categoryRows = [
    {
      key: 'supportedHarnessNormalStates',
      label: '1. Supported Harness Normal States',
      data: cats.supportedHarnessNormalStates,
      passNote: null,
    },
    {
      key: 'declaredKeyBoundaries',
      label: '2. Declared Key Boundaries (Entry + Unobservable No-Guess + Cross-Harness)',
      data: cats.declaredKeyBoundaries,
      passNote: null,
    },
    {
      key: 'independentMonitoringEntries',
      label: '3. Independent Monitoring Entry Points',
      data: cats.independentMonitoringEntries,
      passNote: null,
    },
    {
      key: 'p0InteractiveWorkflows',
      label: '4. P0 Interactive Workflows (L4 Declaration Checklist)',
      data: cats.p0InteractiveWorkflows,
      passNote: 'not_run_in_pr (no desktop app or real models launched)',
    },
    {
      key: 'fixedDefectRegressions',
      label: '5. Fixed-Defect Regressions (Migration Ledger)',
      data: cats.fixedDefectRegressions,
      passNote: null,
    },
  ].map(row => {
    const d = row.data ?? { total: 0, covered: 0, coveragePct: 0, passedInRun: 0, passedPct: 0, status: 'not_evaluated' }
    const passCell = row.passNote
      ? `0 / ${escapeHtml(d.total ?? 0)} <span class="muted">(${escapeHtml(row.passNote)})</span>`
      : `${escapeHtml(d.passedInRun ?? 0)} / ${escapeHtml(d.total ?? 0)} (${escapeHtml(d.passedPct ?? 0)}%)`
    return `<tr data-pr-coverage-category="${escapeHtml(row.key)}" data-category-status="${escapeHtml(d.status ?? 'unknown')}">
  <td><strong>${escapeHtml(row.label)}</strong></td>
  <td>${escapeHtml(d.covered ?? 0)} / ${escapeHtml(d.total ?? 0)} (${escapeHtml(d.coveragePct ?? 0)}%)</td>
  <td>${passCell}</td>
  <td>${badge(d.status ?? 'unknown', d.status === 'passed')}</td>
</tr>`
  }).join('\n')

  const p0Rows = (cats.p0InteractiveWorkflows?.workflows ?? []).map(wf => `<tr data-p0-workflow="${escapeHtml(wf.id)}">
  <td><code>${escapeHtml(wf.id)}</code></td>
  <td>${escapeHtml(wf.title)}</td>
  <td>${badge(wf.covered ? 'covered' : 'missing', wf.covered)}</td>
  <td>${neutralBadge(wf.runStatus ?? 'not_run_in_pr', '#6b7280')}</td>
  <td>${escapeHtml(wf.discoveredCaseCount ?? 0)}</td>
  <td><code>${escapeHtml(wf.explicitL4Command ?? '')}</code></td>
</tr>`).join('\n')

  const suiteRows = (report.suites ?? []).map(suite => `<tr data-suite-id="${escapeHtml(suite.id)}" data-suite-status="${escapeHtml(suite.status)}">
  <td><code>${escapeHtml(suite.id)}</code></td>
  <td>${escapeHtml(suite.layer)}</td>
  <td>${badge(suite.status, suite.status === 'passed')}</td>
  <td>${escapeHtml(suite.expectedCases ?? 0)}</td>
  <td>${escapeHtml(suite.counts?.passed ?? 0)}</td>
  <td>${escapeHtml(suite.counts?.failed ?? 0)}</td>
  <td>${escapeHtml(suite.counts?.skipped ?? 0)}</td>
  <td>${escapeHtml(suite.counts?.not_started ?? 0)}</td>
  <td>${escapeHtml(suite.counts?.interrupted ?? 0)}</td>
  <td>${escapeHtml(suite.exitCode ?? '—')}${suite.signal ? ` (${escapeHtml(suite.signal)})` : ''}</td>
</tr>`).join('\n')

  const failureItems = (report.failures ?? []).map(f => `<li data-pr-failure-code="${escapeHtml(f.code)}">
  <code>[${escapeHtml(f.code)}]</code> <strong>${escapeHtml(f.category ?? 'gate')}</strong> — ${escapeHtml(f.message)}
  <div class="muted">Reproduce: <code class="repro">${escapeHtml(f.reproduceCommand ?? report.reproduceCommand)}</code></div>
</li>`).join('\n')

  const nonPassedCards = (report.cases ?? [])
    .filter(c => c.status !== 'passed')
    .map(c => `<article class="case-card" data-case-id="${escapeHtml(c.id)}" data-case-status="${escapeHtml(c.status)}">
  <div>${badge(c.status, false)} <code>${escapeHtml(c.id)}</code> (suite: <strong>${escapeHtml(c.suite)}</strong>)</div>
  ${c.expected !== null && c.expected !== undefined ? `<div class="kv"><strong>Expected:</strong> ${escapeHtml(c.expected)}</div>` : ''}
  ${c.actual !== null && c.actual !== undefined ? `<div class="kv"><strong>Actual:</strong> ${escapeHtml(c.actual)}</div>` : ''}
  ${c.skipReason ? `<div class="kv"><strong>Skip Reason:</strong> ${escapeHtml(c.skipReason)}</div>` : ''}
  <div class="kv"><strong>Reproduce:</strong> <code class="repro">${escapeHtml(c.reproduceCommand ?? report.reproduceCommand)}</code></div>
  ${c.sanitizedLog ? `<pre class="log">${escapeHtml(c.sanitizedLog)}</pre>` : ''}
</article>`).join('\n')

  const swiftHtmlSection = swift?.raw
    ? renderSwiftCoverageHtmlSection(swift.raw)
    : `<section id="swift-coverage" data-coverage-language="swift" data-swift-core-status="${escapeHtml(swift?.status ?? 'uncollected')}">
  <h2>Swift Business Coverage (Isolated from Node) ${badge(swift?.status ?? 'uncollected', swift?.status === 'complete')}</h2>
  <p class="muted">Core Target: &ge; ${CORE_TARGET_PCT}% · New Business Target: &ge; ${NEW_TARGET_PCT}% · Uncollected Modules: <code>${escapeHtml((swift?.uncollectedModules ?? []).join(', ') || 'none')}</code></p>
  <p>Core Business: <strong>${escapeHtml(formatPctText(swift?.coreBusiness?.lineCoveragePct))}</strong> (${escapeHtml(swift?.coreBusiness?.coveredLines ?? 0)} / ${escapeHtml(swift?.coreBusiness?.executableLines ?? 0)}) · New Business Lines: <strong>${escapeHtml(swift?.newBusinessLines?.status === 'not_applicable' ? 'not_applicable' : formatPctText(swift?.newBusinessLines?.lineCoveragePct))}</strong></p>
</section>`

  const nodeModuleRows = (node?.modules ?? []).map(m => `<tr data-node-module="${escapeHtml(m.path)}" data-node-status="${escapeHtml(m.status)}">
  <td><code>${escapeHtml(m.path)}</code></td>
  <td>${escapeHtml(m.roleLabel ?? m.role ?? '—')}</td>
  <td>${badge(m.status, m.status === 'collected')}</td>
  <td>${escapeHtml(m.coveredLines)}</td>
  <td>${escapeHtml(m.executableLines)}</td>
  <td>${escapeHtml(formatPctText(m.lineCoveragePct))}</td>
  <td>${escapeHtml(m.gapToTargetPct === null || m.gapToTargetPct === undefined ? '—' : `${m.gapToTargetPct}%`)}</td>
</tr>`).join('\n')

  const nodeHtmlSection = `<section id="node-coverage" data-coverage-language="node" data-node-core-status="${escapeHtml(node?.status ?? 'uncollected')}">
  <h2>Node Business Coverage (Isolated from Swift) ${badge(node?.status ?? 'uncollected', node?.status === 'collected')}</h2>
  <p class="muted">Core Target: &ge; ${CORE_TARGET_PCT}% · New Business Target: &ge; ${NEW_TARGET_PCT}% · Uncollected Modules: <code>${escapeHtml((node?.uncollectedModules ?? []).join(', ') || 'none')}</code></p>
  <p>Core Business: <strong>${escapeHtml(formatPctText(node?.coreBusiness?.lineCoveragePct))}</strong> (${escapeHtml(node?.coreBusiness?.coveredLines ?? 0)} / ${escapeHtml(node?.coreBusiness?.executableLines ?? 0)}) · New Business Lines: <strong>${escapeHtml(node?.newBusinessLines?.status === 'not_applicable' ? 'not_applicable' : formatPctText(node?.newBusinessLines?.lineCoveragePct))}</strong></p>
  ${nodeModuleRows ? `<table><thead><tr><th>Module</th><th>Role</th><th>Status</th><th>Covered</th><th>Executable</th><th>Coverage</th><th>Gap to ${CORE_TARGET_PCT}%</th></tr></thead><tbody>${nodeModuleRows}</tbody></table>` : ''}
</section>`

  const scenarioSection = report.scenarioCoverage
    ? renderScenarioCoverageHtmlSection(report.scenarioCoverage)
    : ''

  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>AgentDeck PR Full L1–L3 Gate — ${escapeHtml(report.overallStatus)}</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; margin: 24px; color: #111827; background: #f9fafb; }
  h1, h2, h3 { margin-top: 24px; }
  .badge { display: inline-block; color: #fff; font-size: 12px; font-weight: 600; padding: 2px 8px; border-radius: 999px; }
  .summary-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(140px, 1fr)); gap: 12px; margin: 16px 0; }
  .stat { background: #fff; border: 1px solid #e5e7eb; border-radius: 8px; padding: 12px; }
  .stat-label { font-size: 12px; color: #6b7280; text-transform: uppercase; }
  .stat-value { font-size: 22px; font-weight: 700; margin-top: 4px; }
  table { width: 100%; border-collapse: collapse; background: #fff; border: 1px solid #e5e7eb; margin: 12px 0; font-size: 13px; }
  th, td { text-align: left; padding: 8px 10px; border-bottom: 1px solid #e5e7eb; vertical-align: top; }
  th { background: #f3f4f6; font-weight: 600; }
  .case-card { background: #fff; border: 1px solid #e5e7eb; border-radius: 8px; padding: 14px; margin: 12px 0; }
  .kv { margin: 4px 0; font-size: 13px; }
  .log { background: #111827; color: #f3f4f6; padding: 10px; border-radius: 6px; overflow-x: auto; font-size: 12px; white-space: pre-wrap; word-break: break-word; }
  .repro { background: #f3f4f6; padding: 2px 6px; border-radius: 4px; }
  .muted { color: #6b7280; }
</style>
</head>
<body
  data-pr-gate-status="${escapeHtml(report.overallStatus)}"
  data-exit-code="${escapeHtml(report.exitCode)}"
  data-selection-mode="${escapeHtml(report.selection?.mode ?? 'pr_full_l1_l3')}"
  data-is-partial="${escapeHtml(String(Boolean(report.selection?.isPartial)))}"
  data-full-pass-proof="${escapeHtml(String(Boolean(report.selection?.fullPassProof)))}"
  data-combined-coverage-forbidden="true"
  data-redacted="${escapeHtml(String(Boolean(report.redacted)))}"
>
  <h1>AgentDeck PR Full L1–L3 Gate ${badge(report.overallStatus, report.overallStatus === 'passed')}</h1>
  <p class="muted">
    Commit: <code>${escapeHtml(report.commit)}</code> ·
    Scope: <code>${escapeHtml(report.selection?.mode)}</code> ·
    isPartial: <code>${escapeHtml(String(Boolean(report.selection?.isPartial)))}</code> ·
    fullPassProof: <code>${escapeHtml(String(Boolean(report.selection?.fullPassProof)))}</code> ·
    Isolation: <code>AGENTDECK_DISALLOW_REAL_MODELS=1</code>, desktopL4Launched=<code>false</code> ·
    Redacted: <strong>${escapeHtml(String(Boolean(report.redacted)))}</strong>
  </p>
  <p class="kv"><strong>Reproduce locally:</strong> <code class="repro">${escapeHtml(report.reproduceCommand)}</code></p>

  <section class="summary-grid" aria-label="Execution Summary">
    <div class="stat"><div class="stat-label">Total</div><div class="stat-value">${escapeHtml(s.total ?? 0)}</div></div>
    <div class="stat"><div class="stat-label">Passed</div><div class="stat-value">${escapeHtml(s.passed ?? 0)}</div></div>
    <div class="stat"><div class="stat-label">Failed</div><div class="stat-value">${escapeHtml(s.failed ?? 0)}</div></div>
    <div class="stat"><div class="stat-label">Skipped</div><div class="stat-value">${escapeHtml(s.skipped ?? 0)}</div></div>
    <div class="stat"><div class="stat-label">Not Started</div><div class="stat-value">${escapeHtml(s.not_started ?? 0)}</div></div>
    <div class="stat"><div class="stat-label">Interrupted</div><div class="stat-value">${escapeHtml(s.interrupted ?? 0)}</div></div>
    <div class="stat"><div class="stat-label">Gate Failures</div><div class="stat-value">${escapeHtml((report.failures ?? []).length)}</div></div>
  </section>

  <h2>Five Required Coverage Categories (Covered vs Passed in Run)</h2>
  <table id="five-coverage-categories">
    <thead>
      <tr>
        <th>Category</th>
        <th>Covered</th>
        <th>Passed in Run</th>
        <th>Status</th>
      </tr>
    </thead>
    <tbody>
      ${categoryRows}
    </tbody>
  </table>

  <h3>P0 Interactive Workflows Checklist (Static Declaration Check — No Desktop App Launched)</h3>
  <table id="p0-interactive-checklist">
    <thead>
      <tr>
        <th>Workflow</th>
        <th>Description</th>
        <th>Declaration</th>
        <th>PR Run Status</th>
        <th>Discovered L4 Cases</th>
        <th>Explicit L4 Command</th>
      </tr>
    </thead>
    <tbody>
      ${p0Rows || '<tr><td colspan="6" class="muted">No P0 workflows evaluated.</td></tr>'}
    </tbody>
  </table>

  <h2>Independent Test Suites (${escapeHtml((report.suites ?? []).length)})</h2>
  <table>
    <thead>
      <tr>
        <th>Suite</th>
        <th>Layer</th>
        <th>Status</th>
        <th>Expected</th>
        <th>Pass</th>
        <th>Fail</th>
        <th>Skip</th>
        <th>Not Started</th>
        <th>Interrupted</th>
        <th>Exit</th>
      </tr>
    </thead>
    <tbody>
      ${suiteRows}
    </tbody>
  </table>

  ${failureItems ? `<section id="pr-gate-failures"><h2>PR Gate Failures (${escapeHtml(report.failures.length)})</h2><ul>${failureItems}</ul></section>` : ''}

  ${nonPassedCards ? `<section id="non-passing-cases"><h2>Non-Passing Case Diagnostics</h2>${nonPassedCards}</section>` : ''}

  <h2>Per-Language Business Coverage (Strictly Separate — Never Combined)</h2>
  <p class="muted">Stage: <code>${escapeHtml(report.coverage?.stage ?? 'observe')}</code> · Core Business Target: &ge; ${CORE_TARGET_PCT}% · New Business Target: &ge; ${NEW_TARGET_PCT}%</p>
  ${swiftHtmlSection}
  ${nodeHtmlSection}

  ${scenarioSection}
</body>
</html>
`
}

export async function runPrGate({
  cwd = process.cwd(),
  baseRef = 'origin/main',
  outDir = DEFAULT_PR_GATE_OUT_DIR,
  jsonOut = null,
  htmlOut = null,
  swiftCoverageOut = null,
  nodeCoverageOut = null,
  manifestOut = null,
  runOut = null,
  unifiedHtmlOut = null,
  coverage = 'all',
  coverageStage = 'observe',
  skipBuild = false,
  runSwiftSuites = true,
  nodeSuites = DEFAULT_NODE_SUITES,
  requiredSuites = null,
  swiftBin = 'swift',
  nodeBin = process.execPath,
  supportManifestPath = DEFAULT_SUPPORTED_HARNESSES_PATH,
  declarationsDir = DEFAULT_DECLARATIONS_DIR,
  scenariosDir = DEFAULT_SCENARIOS_DIR,
  vendorHarnessesPath = DEFAULT_VENDOR_HARNESSES_PATH,
  migrationLedgerPath = DEFAULT_MIGRATION_LEDGER_PATH,
  swiftBaselinePath = DEFAULT_SWIFT_BASELINE_PATH,
  nodeBaselinePath = DEFAULT_NODE_BASELINE_PATH,
  swiftCoverageScope = null,
  expectedNodeBusinessModules = null,
  l4Config = null,
  p0Workflows = CANONICAL_P0_L4_WORKFLOWS,
  reproduceCommand = null,
  commit,
  quiet = false,
} = {}) {
  // Enforce zero real models & non-interactive headless isolation
  const prevDisallowRealModels = process.env.AGENTDECK_DISALLOW_REAL_MODELS
  process.env.AGENTDECK_DISALLOW_REAL_MODELS = '1'

  const resolvedOutDir = resolve(cwd, outDir)
  const resolvedJsonOut = resolve(cwd, jsonOut ?? join(resolvedOutDir, 'pr-gate-report.json'))
  const resolvedHtmlOut = resolve(cwd, htmlOut ?? join(resolvedOutDir, 'pr-gate-report.html'))
  const resolvedManifestOut = resolve(cwd, manifestOut ?? join(resolvedOutDir, 'manifest.json'))
  const resolvedRunOut = resolve(cwd, runOut ?? join(resolvedOutDir, 'run-summary.json'))
  const resolvedUnifiedHtmlOut = resolve(cwd, unifiedHtmlOut ?? join(resolvedOutDir, 'unified-report.html'))
  const resolvedSwiftCovOut = resolve(cwd, swiftCoverageOut ?? join(resolvedOutDir, 'swift-coverage.json'))
  const resolvedNodeCovOut = resolve(cwd, nodeCoverageOut ?? join(resolvedOutDir, 'node-coverage.json'))

  const effectiveRequiredSuites = requiredSuites ?? (
    runSwiftSuites
      ? DEFAULT_PR_REQUIRED_SUITES
      : (nodeSuites ?? DEFAULT_NODE_SUITES).map(s => s.id)
  )

  const resolvedReproduceCommand = reproduceCommand ?? (
    `node scripts/testing/run-pr-gate.mjs${baseRef ? ` --base ${baseRef}` : ''}${coverageStage !== 'observe' ? ` --coverage-stage ${coverageStage}` : ''}`
  )

  try {
    // 1. Always run complete current-commit L1-L3 + Node manifest (NEVER affected, NEVER L4!)
    const runResult = await runUnifiedTests({
      cwd,
      suites: runSwiftSuites ? ['all'] : ['node'],
      layers: [],
      allLayers: false,
      affected: false,
      skipBuild,
      commit,
      nodeSuites,
      swiftBin,
      nodeBin,
      manifestOut: resolvedManifestOut,
      runOut: resolvedRunOut,
      htmlOut: resolvedUnifiedHtmlOut,
      coverage,
      coverageBase: baseRef,
      swiftCoverageScope,
      swiftCoverageOut: resolvedSwiftCovOut,
      nodeCoverageOut: resolvedNodeCovOut,
      expectedNodeBusinessModules,
      reproduceCommand: resolvedReproduceCommand,
      includeScenarioCoverage: false,
      quiet,
    })

    // 2. Scenario coverage completeness check with requireRunPass=true
    let scenarioCoverage = null
    const absSupportManifest = resolve(cwd, supportManifestPath)
    if (await pathExists(absSupportManifest)) {
      scenarioCoverage = await checkScenarioCoverage({
        cwd,
        supportManifestPath,
        declarationsDir,
        scenariosDir,
        vendorHarnessesPath,
        manifest: runResult.manifest,
        runReport: runResult.report,
        requireRunPass: true,
        nodeSuites,
        swiftBuild: false,
        skipSwiftBuild: true,
        allowStaticSwiftFallback: true,
        swiftBin,
        nodeBin,
      })
    }

    // 3. Static P0 interactive workflow checklist (never launches L4 app or real models!)
    const p0Checklist = await verifyP0InteractiveChecklist({
      cwd,
      l4Config,
      workflows: p0Workflows,
    })

    // 4. Fixed-defect regressions / migration ledger audit
    let migrationAudit = null
    let hasMigrationLedger = false
    const absLedger = resolve(cwd, migrationLedgerPath)
    const ledgerData = await readJsonIfExists(absLedger)
    if (ledgerData) {
      hasMigrationLedger = true
      migrationAudit = auditMigrationLedger({
        ledger: ledgerData,
        liveManifest: runResult.manifest,
        runReport: runResult.report,
      })
    }

    // 5. Load committed Swift & Node baselines if present (strictly separate!)
    const swiftBaseline = await readJsonIfExists(resolve(cwd, swiftBaselinePath))
    const nodeBaseline = await readJsonIfExists(resolve(cwd, nodeBaselinePath))

    const artifacts = {
      prGateJsonPath: portablePath(cwd, resolvedJsonOut),
      prGateHtmlPath: portablePath(cwd, resolvedHtmlOut),
      manifestPath: portablePath(cwd, resolvedManifestOut),
      runSummaryPath: portablePath(cwd, resolvedRunOut),
      unifiedHtmlPath: portablePath(cwd, resolvedUnifiedHtmlOut),
      ...(runResult.report?.coverage?.swift ? { swiftCoveragePath: portablePath(cwd, resolvedSwiftCovOut) } : {}),
      ...(runResult.report?.coverage?.node ? { nodeCoveragePath: portablePath(cwd, resolvedNodeCovOut) } : {}),
    }

    const rawReport = evaluatePrGate({
      manifest: runResult.manifest,
      runReport: runResult.report,
      scenarioCoverage,
      p0Checklist,
      migrationAudit,
      swiftCoverage: runResult.report?.coverage?.swift ?? null,
      nodeCoverage: runResult.report?.coverage?.node ?? null,
      swiftBaseline,
      nodeBaseline,
      requiredSuites: effectiveRequiredSuites,
      coverageStage,
      requireScenarioCoverage: await pathExists(absSupportManifest),
      requireP0Checklist: true,
      requireMigrationAudit: hasMigrationLedger,
      reproduceCommand: resolvedReproduceCommand,
      artifacts,
    })

    // Sanitize all paths, tokens, secrets, and session payloads before writing JSON & HTML
    const report = sanitizeReport(rawReport, { cwd })
    const html = renderPrGateHtmlReport(report)

    await writeJsonFile(resolvedJsonOut, report)
    await writeTextFile(resolvedHtmlOut, html)

    return {
      report,
      html,
      exitCode: report.exitCode,
      runResult,
    }
  } finally {
    if (prevDisallowRealModels === undefined) {
      delete process.env.AGENTDECK_DISALLOW_REAL_MODELS
    } else {
      process.env.AGENTDECK_DISALLOW_REAL_MODELS = prevDisallowRealModels
    }
  }
}
