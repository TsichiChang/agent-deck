import { spawnSync } from 'node:child_process'
import { mkdir, writeFile } from 'node:fs/promises'
import { dirname, join, posix, relative, resolve, sep } from 'node:path'
import {
  DEFAULT_L4_ARTIFACTS_DIR,
  DEFAULT_L4_DERIVED_DATA_DIR,
  DEFAULT_L4_XCRESULT_DIR,
  discoverL4Suite,
} from './l4-runner.mjs'
import { runUnifiedTests } from './runner.mjs'
import { sanitizeReport, sanitizeText } from './sanitize.mjs'

export const DEFAULT_L4_GATE_REPORT_OUT = '.build/test-results/l4-release-gate.json'
export const DEFAULT_L4_GATE_HTML_OUT = '.build/test-results/l4-release-gate.html'

export const L4_GATE_EXIT_CODES = Object.freeze({
  PASSED: 0,
  FAILED: 1,
  INVALID_USAGE: 2,
  ENVIRONMENT_ERROR: 5,
})

export const VALID_RUNNER_KINDS = Object.freeze([
  'github-hosted',
  'dedicated-mac',
  'local',
])

export const REQUIRED_P0_WORKFLOWS = Object.freeze([
  Object.freeze({
    id: 'first-launch-onboarding',
    container: 'FirstLaunchOnboardingUITests',
    title: 'First-launch onboarding skip to dashboard',
    priority: 'P0',
    mandatory: true,
    environmentProbe: false,
    capabilities: Object.freeze(['clean_launch', 'window_activation', 'screenshot']),
  }),
  Object.freeze({
    id: 'quick-switcher-keyboard',
    container: 'QuickSwitcherKeyboardUITests',
    title: 'Quick Switcher no-click keyboard filter, failure and retry',
    priority: 'P0',
    mandatory: true,
    environmentProbe: false,
    capabilities: Object.freeze(['keyboard_input_without_click', 'window_switching', 'screenshot']),
  }),
  Object.freeze({
    id: 'drafts-and-send',
    container: 'DraftsAndSendUITests',
    title: 'Cross-session drafts, cancel, dedup confirm and fail retry',
    priority: 'P0',
    mandatory: true,
    environmentProbe: false,
    capabilities: Object.freeze(['keyboard_input', 'window_switching', 'screenshot']),
  }),
  Object.freeze({
    id: 'settings-modify-restart',
    container: 'SettingsModifyRestartUITests',
    title: 'Settings search, modify and restart persistence',
    priority: 'P0',
    mandatory: true,
    environmentProbe: false,
    capabilities: Object.freeze(['keyboard_input', 'window_switching', 'restart_persistence', 'screenshot']),
  }),
])

export const OPTIONAL_P1_WORKFLOWS = Object.freeze([
  Object.freeze({
    id: 'menubar-popover-to-dashboard',
    container: 'MenuBarPopoverToDashboardUITests',
    title: 'Menu bar popover to dashboard selection and state preservation',
    priority: 'P1',
    mandatory: false,
    environmentProbe: true,
    capabilities: Object.freeze(['menubar_popover', 'window_switching', 'screenshot']),
  }),
  Object.freeze({
    id: 'lighting-preset-restore',
    container: 'LightingPresetRestoreUITests',
    title: 'Lighting preset preview and restore defaults persistence',
    priority: 'P1',
    mandatory: false,
    environmentProbe: false,
    capabilities: Object.freeze(['settings_preview', 'screenshot']),
  }),
])

function uniqueStrings(list) {
  const seen = new Set()
  const out = []
  for (const item of list) {
    if (!item || typeof item !== 'string') continue
    if (!seen.has(item)) {
      seen.add(item)
      out.push(item)
    }
  }
  return out
}

function collectCaseScreenshots(c) {
  const shots = []
  if (Array.isArray(c.screenshots)) shots.push(...c.screenshots)
  if (c.screenshotPath) shots.push(c.screenshotPath)
  if (Array.isArray(c.attempts)) {
    for (const a of c.attempts) {
      if (Array.isArray(a.screenshots)) shots.push(...a.screenshots)
    }
  }
  return uniqueStrings(shots)
}

function collectCaseXcresults(c, suiteFallbackXcresult = null) {
  const paths = []
  if (c.xcresultPath) paths.push(c.xcresultPath)
  if (Array.isArray(c.attempts)) {
    for (const a of c.attempts) {
      if (a.xcresultPath) paths.push(a.xcresultPath)
    }
  }
  if (paths.length === 0 && suiteFallbackXcresult) {
    paths.push(suiteFallbackXcresult)
  }
  return uniqueStrings(paths)
}

function findL4Suite(report) {
  if (!report || !Array.isArray(report.suites)) return null
  return report.suites.find(s => s.runner === 'xcuitest' || s.layer === 'L4') ?? report.suites[0] ?? null
}

function isSuiteEnvError(report) {
  if (!report) return false
  if (report.overallStatus === 'environment_error') return true
  const suite = findL4Suite(report)
  return suite?.status === 'environment_error'
}

function getSuiteEnvErrorReason(report) {
  const suite = findL4Suite(report)
  return suite?.reason ?? report?.environmentError ?? 'L4 UI testing environment error'
}

function evaluateWorkflowInRun(workflow, report, { mandatory }) {
  if (!report) {
    return {
      status: mandatory ? 'missing' : 'not_run',
      cases: [],
      passedCount: 0,
      failedCount: 0,
      flakyCount: 0,
      skippedCount: 0,
      incompleteCount: 0,
      environmentErrorCount: 0,
      screenshots: [],
      xcresultPaths: [],
      reason: mandatory ? `Required P0 workflow ${workflow.container} did not execute` : null,
    }
  }

  const suite = findL4Suite(report)
  const suiteXcresults = uniqueStrings([
    ...(suite?.xcresultPaths ?? []),
    ...(suite?.xcresultPath ? [suite.xcresultPath] : []),
    ...(report.artifacts?.xcresultPaths ?? []),
  ])
  const allCases = Array.isArray(report.cases) ? report.cases : []
  const matched = allCases.filter(c => c.container === workflow.container)

  const screenshots = uniqueStrings(matched.flatMap(collectCaseScreenshots))
  const xcresultPaths = uniqueStrings([
    ...matched.flatMap(c => collectCaseXcresults(c, suiteXcresults[0] ?? null)),
    ...(matched.length === 0 ? suiteXcresults : []),
  ])

  if (isSuiteEnvError(report)) {
    return {
      status: 'environment_error',
      cases: matched,
      passedCount: 0,
      failedCount: 0,
      flakyCount: 0,
      skippedCount: 0,
      incompleteCount: 0,
      environmentErrorCount: Math.max(1, matched.length),
      screenshots,
      xcresultPaths,
      reason: getSuiteEnvErrorReason(report),
    }
  }

  if (matched.length === 0) {
    return {
      status: mandatory ? 'missing' : 'not_run',
      cases: [],
      passedCount: 0,
      failedCount: 0,
      flakyCount: 0,
      skippedCount: 0,
      incompleteCount: 0,
      environmentErrorCount: 0,
      screenshots: [],
      xcresultPaths: [],
      reason: mandatory ? `Required P0 workflow ${workflow.container} discovered 0 cases` : null,
    }
  }

  let passedCount = 0
  let failedCount = 0
  let flakyCount = 0
  let skippedCount = 0
  let incompleteCount = 0
  let environmentErrorCount = 0

  for (const c of matched) {
    switch (c.status) {
      case 'passed':
        passedCount += 1
        break
      case 'failed':
        failedCount += 1
        break
      case 'flaky':
        flakyCount += 1
        break
      case 'skipped':
        skippedCount += 1
        break
      case 'environment_error':
        environmentErrorCount += 1
        break
      default:
        incompleteCount += 1
        break
    }
  }

  let status = 'passed'
  let reason = null
  if (environmentErrorCount > 0) {
    status = 'environment_error'
    reason = `${workflow.container} encountered environment error`
  } else if (failedCount > 0) {
    status = 'failed'
    reason = `${workflow.container} had ${failedCount} failing case(s)`
  } else if (flakyCount > 0) {
    status = 'flaky'
    reason = `${workflow.container} had ${flakyCount} flaky case(s) (passed only on retry)`
  } else if (incompleteCount > 0) {
    status = 'incomplete'
    reason = `${workflow.container} had ${incompleteCount} incomplete/interrupted case(s)`
  } else if (skippedCount > 0) {
    status = 'skipped'
    reason = `${workflow.container} had ${skippedCount} skipped case(s)`
  }

  return {
    status,
    cases: matched,
    passedCount,
    failedCount,
    flakyCount,
    skippedCount,
    incompleteCount,
    environmentErrorCount,
    screenshots,
    xcresultPaths,
    reason,
  }
}

function aggregateWorkflowRuns(workflow, perRunResults, { mandatory }) {
  const counts = {
    totalRuns: perRunResults.length,
    passedRuns: 0,
    failedRuns: 0,
    flakyRuns: 0,
    skippedRuns: 0,
    incompleteRuns: 0,
    missingRuns: 0,
    environmentErrorRuns: 0,
    notRunRuns: 0,
  }

  const screenshots = []
  const xcresultPaths = []

  for (const r of perRunResults) {
    screenshots.push(...r.screenshots)
    xcresultPaths.push(...r.xcresultPaths)
    switch (r.status) {
      case 'passed':
        counts.passedRuns += 1
        break
      case 'failed':
        counts.failedRuns += 1
        break
      case 'flaky':
        counts.flakyRuns += 1
        break
      case 'skipped':
        counts.skippedRuns += 1
        break
      case 'incomplete':
        counts.incompleteRuns += 1
        break
      case 'missing':
        counts.missingRuns += 1
        break
      case 'environment_error':
        counts.environmentErrorRuns += 1
        break
      case 'not_run':
        counts.notRunRuns += 1
        break
      default:
        counts.incompleteRuns += 1
        break
    }
  }

  let status
  if (perRunResults.length === 0) {
    status = mandatory ? 'missing' : 'not_run'
  } else if (counts.environmentErrorRuns > 0) {
    status = 'environment_error'
  } else if (counts.failedRuns > 0) {
    status = 'failed'
  } else if (counts.flakyRuns > 0) {
    status = 'flaky'
  } else if (counts.missingRuns > 0) {
    status = 'missing'
  } else if (counts.incompleteRuns > 0) {
    status = 'incomplete'
  } else if (counts.skippedRuns > 0) {
    status = 'skipped'
  } else if (counts.notRunRuns === perRunResults.length) {
    status = mandatory ? 'missing' : 'not_run'
  } else if (counts.passedRuns === perRunResults.length) {
    status = 'passed'
  } else if (!mandatory && counts.passedRuns > 0 && counts.passedRuns + counts.notRunRuns === perRunResults.length) {
    status = 'passed'
  } else {
    status = 'incomplete'
  }

  const executedRuns = perRunResults.length - counts.notRunRuns
  const stable = executedRuns > 0 && counts.passedRuns === executedRuns && status === 'passed'

  return {
    id: workflow.id,
    container: workflow.container,
    title: workflow.title,
    priority: workflow.priority,
    mandatory: workflow.mandatory,
    environmentProbe: workflow.environmentProbe,
    capabilities: [...workflow.capabilities],
    status,
    stable,
    counts,
    screenshots: uniqueStrings(screenshots),
    xcresultPaths: uniqueStrings(xcresultPaths),
    runs: perRunResults.map((r, idx) => ({
      runIndex: idx + 1,
      status: r.status,
      passedCount: r.passedCount,
      failedCount: r.failedCount,
      flakyCount: r.flakyCount,
      skippedCount: r.skippedCount,
      incompleteCount: r.incompleteCount,
      environmentErrorCount: r.environmentErrorCount,
      reason: r.reason,
      screenshots: r.screenshots,
      xcresultPaths: r.xcresultPaths,
    })),
  }
}

function buildCaseDiagnostic(workflow, c, runIndex, suiteXcresult = null) {
  const screenshots = collectCaseScreenshots(c)
  const xcresultPaths = collectCaseXcresults(c, suiteXcresult)
  return {
    runIndex,
    workflowId: workflow.id,
    container: workflow.container,
    priority: workflow.priority,
    mandatory: workflow.mandatory,
    caseId: c.id,
    name: c.name,
    status: c.status,
    failureKind: c.failureKind ?? null,
    step: c.step ?? c.attempts?.[0]?.step ?? null,
    expected: c.expected ?? null,
    actual: c.actual ?? null,
    attempts: Array.isArray(c.attempts) ? c.attempts : [],
    screenshots,
    xcresultPath: xcresultPaths[0] ?? null,
    xcresultPaths,
    reproduceCommand: c.reproduceCommand ?? `./test.sh --layer L4 --filter '^${c.id}$'`,
    sanitizedLog: c.sanitizedLog ?? '',
  }
}

export function evaluateL4ReleaseGate({
  runs = [],
  environment = {},
  commit = null,
  cwd = null,
  homeDir = null,
} = {}) {
  const normalizedRuns = Array.isArray(runs) ? runs : []
  const repeatRuns = Number.isInteger(environment.repeatRuns) && environment.repeatRuns > 0
    ? environment.repeatRuns
    : Math.max(1, normalizedRuns.length)

  const runnerKind = VALID_RUNNER_KINDS.includes(environment.runnerKind)
    ? environment.runnerKind
    : 'local'

  const normalizedEnv = {
    macosVersion: environment.macosVersion ?? 'unknown',
    macosBuild: environment.macosBuild ?? null,
    xcodeVersion: environment.xcodeVersion ?? 'unknown',
    runnerKind,
    devToolsSecurityStatus: environment.devToolsSecurityStatus ?? 'unknown',
    automationModeStatus: environment.automationModeStatus ?? 'unknown',
    repeatRuns,
    arch: environment.arch ?? process.arch,
    nodeVersion: environment.nodeVersion ?? process.version,
  }

  const p0PerRun = new Map(REQUIRED_P0_WORKFLOWS.map(w => [w.container, []]))
  const p1PerRun = new Map(OPTIONAL_P1_WORKFLOWS.map(w => [w.container, []]))

  const failures = []
  const flakyCases = []
  const environmentErrors = []
  const skippedOrIncomplete = []
  const optionalDiagnostics = []
  const allXcresultPaths = []
  const allScreenshots = []

  for (let i = 0; i < normalizedRuns.length; i += 1) {
    const run = normalizedRuns[i]
    const runIndex = run.runIndex ?? (i + 1)
    const p0Report = run.p0Report ?? null
    const p1Report = run.p1Report ?? null

    const p0Suite = findL4Suite(p0Report)
    const p0SuiteXcresult = p0Suite?.xcresultPath ?? p0Report?.artifacts?.xcresultPaths?.[0] ?? null
    if (p0Report?.artifacts?.xcresultPaths) {
      allXcresultPaths.push(...p0Report.artifacts.xcresultPaths)
    }
    if (p0Suite?.xcresultPaths) {
      allXcresultPaths.push(...p0Suite.xcresultPaths)
    }

    if (isSuiteEnvError(p0Report)) {
      environmentErrors.push({
        runIndex,
        scope: 'suite',
        priority: 'P0',
        mandatory: true,
        reason: getSuiteEnvErrorReason(p0Report),
        xcresultPath: p0SuiteXcresult,
        screenshots: [],
        reproduceCommand: 'node scripts/testing/run-l4-release-gate.mjs --runner-kind local --repeat 1',
      })
    }

    for (const wf of REQUIRED_P0_WORKFLOWS) {
      const res = evaluateWorkflowInRun(wf, p0Report, { mandatory: true })
      p0PerRun.get(wf.container).push(res)
      allScreenshots.push(...res.screenshots)
      allXcresultPaths.push(...res.xcresultPaths)

      if (res.status === 'missing') {
        failures.push({
          runIndex,
          workflowId: wf.id,
          container: wf.container,
          priority: 'P0',
          mandatory: true,
          caseId: null,
          name: null,
          status: 'missing',
          failureKind: 'missing_required_workflow',
          step: 'discovery',
          expected: `>= 1 passing case in ${wf.container}`,
          actual: '0 cases discovered/executed',
          attempts: [],
          screenshots: [],
          xcresultPath: p0SuiteXcresult,
          xcresultPaths: p0SuiteXcresult ? [p0SuiteXcresult] : [],
          reproduceCommand: `./test.sh --layer L4 --filter '${wf.container}'`,
          sanitizedLog: res.reason ?? '',
        })
        continue
      }

      for (const c of res.cases) {
        if (c.status === 'passed') continue
        const diag = buildCaseDiagnostic(wf, c, runIndex, p0SuiteXcresult)
        if (c.status === 'environment_error') {
          environmentErrors.push(diag)
        } else if (c.status === 'flaky') {
          flakyCases.push(diag)
        } else if (c.status === 'failed') {
          failures.push(diag)
        } else {
          skippedOrIncomplete.push(diag)
        }
      }
    }

    // Evaluate optional P1 workflows from p1Report (or fallback to p0Report if run combined)
    const effectiveP1Report = p1Report ?? (
      p0Report && Array.isArray(p0Report.cases) && p0Report.cases.some(
        c => OPTIONAL_P1_WORKFLOWS.some(w => w.container === c.container),
      )
        ? p0Report
        : null
    )
    const p1Suite = findL4Suite(effectiveP1Report)
    const p1SuiteXcresult = p1Suite?.xcresultPath ?? effectiveP1Report?.artifacts?.xcresultPaths?.[0] ?? null
    if (effectiveP1Report?.artifacts?.xcresultPaths) {
      allXcresultPaths.push(...effectiveP1Report.artifacts.xcresultPaths)
    }
    if (p1Suite?.xcresultPaths) {
      allXcresultPaths.push(...p1Suite.xcresultPaths)
    }

    for (const wf of OPTIONAL_P1_WORKFLOWS) {
      const res = evaluateWorkflowInRun(wf, effectiveP1Report, { mandatory: false })
      p1PerRun.get(wf.container).push(res)
      allScreenshots.push(...res.screenshots)
      allXcresultPaths.push(...res.xcresultPaths)
      for (const c of res.cases) {
        if (c.status !== 'passed') {
          optionalDiagnostics.push(buildCaseDiagnostic(wf, c, runIndex, p1SuiteXcresult))
        }
      }
    }
  }

  const requiredP0Workflows = REQUIRED_P0_WORKFLOWS.map(wf =>
    aggregateWorkflowRuns(wf, p0PerRun.get(wf.container), { mandatory: true }),
  )
  const optionalP1Workflows = OPTIONAL_P1_WORKFLOWS.map(wf =>
    aggregateWorkflowRuns(wf, p1PerRun.get(wf.container), { mandatory: false }),
  )

  const p0HasEnvError = requiredP0Workflows.some(w => w.status === 'environment_error') || environmentErrors.length > 0
  const p0HasFailed = requiredP0Workflows.some(
    w => w.status === 'failed' || w.status === 'missing' || w.status === 'incomplete' || w.status === 'skipped',
  )
  const p0HasFlaky = requiredP0Workflows.some(w => w.status === 'flaky')
  const all4P0Passed = normalizedRuns.length > 0
    && requiredP0Workflows.length === 4
    && requiredP0Workflows.every(w => w.status === 'passed' && w.stable === true)
    && failures.length === 0
    && flakyCases.length === 0
    && environmentErrors.length === 0
    && skippedOrIncomplete.length === 0

  let overallStatus
  if (p0HasEnvError) {
    overallStatus = 'environment_error'
  } else if (p0HasFailed) {
    overallStatus = 'failed'
  } else if (p0HasFlaky) {
    overallStatus = 'flaky'
  } else if (all4P0Passed) {
    overallStatus = 'passed'
  } else {
    overallStatus = 'failed'
  }

  const canPassReleaseGate = overallStatus === 'passed' && all4P0Passed
  const exitCode = overallStatus === 'passed'
    ? L4_GATE_EXIT_CODES.PASSED
    : overallStatus === 'environment_error'
      ? L4_GATE_EXIT_CODES.ENVIRONMENT_ERROR
      : L4_GATE_EXIT_CODES.FAILED

  const menuBarProbe = optionalP1Workflows.find(w => w.container === 'MenuBarPopoverToDashboardUITests')
  const environmentProbe = {
    menuBarPopover: {
      workflowId: menuBarProbe.id,
      container: menuBarProbe.container,
      mandatory: false,
      status: menuBarProbe.status,
      stable: menuBarProbe.stable,
      counts: menuBarProbe.counts,
      screenshots: menuBarProbe.screenshots,
      xcresultPaths: menuBarProbe.xcresultPaths,
    },
    capabilities: {
      cleanLaunchAndWindowActivation: requiredP0Workflows.find(w => w.id === 'first-launch-onboarding')?.status ?? 'missing',
      keyboardInputWithoutClick: requiredP0Workflows.find(w => w.id === 'quick-switcher-keyboard')?.status ?? 'missing',
      windowSwitchingAndSend: requiredP0Workflows.find(w => w.id === 'drafts-and-send')?.status ?? 'missing',
      settingsRestartPersistence: requiredP0Workflows.find(w => w.id === 'settings-modify-restart')?.status ?? 'missing',
      menuBarPopover: menuBarProbe.status,
      windowScreenshots: allScreenshots.length > 0 ? 'captured' : 'none',
    },
  }

  const fallbackRecommended = runnerKind === 'github-hosted' && !canPassReleaseGate
  const fallbackReason = fallbackRecommended
    ? (overallStatus === 'environment_error'
      ? 'GitHub-hosted macOS runner blocked UI automation (Automation Mode / DevToolsSecurity / GUI session unavailable). Switch to a dedicated Mac runner label or run the explicit local entrypoint.'
      : overallStatus === 'flaky'
        ? 'GitHub-hosted macOS runner showed UI timing flakiness across required P0 workflows. Re-verify stability on a dedicated Mac runner or explicit local entrypoint.'
        : 'GitHub-hosted macOS runner failed required P0 L4 workflows. Inspect evidence and verify on a dedicated Mac runner or explicit local entrypoint.')
    : null

  const fallback = {
    recommended: fallbackRecommended,
    reason: fallbackReason,
    targetRunnerKind: fallbackRecommended ? 'dedicated-mac' : null,
    workflowDispatchExample: fallbackRecommended
      ? `gh workflow run l4-ui-automation.yml -f runner=dedicated-mac -f repeat=${repeatRuns}`
      : null,
    localExplicitCommand: `node scripts/testing/run-l4-release-gate.mjs --runner-kind local --repeat ${repeatRuns}`,
    personalMacPersistentRunnerRequired: false,
    evidence: fallbackRecommended
      ? [
          ...environmentErrors.map(e => ({ kind: 'environment_error', reason: e.reason ?? e.sanitizedLog, xcresultPath: e.xcresultPath ?? null })),
          ...flakyCases.map(f => ({ kind: 'flaky', caseId: f.caseId, step: f.step, xcresultPath: f.xcresultPath, screenshots: f.screenshots })),
          ...failures.map(f => ({ kind: 'failed', caseId: f.caseId, step: f.step, xcresultPath: f.xcresultPath, screenshots: f.screenshots })),
        ]
      : [],
  }

  const stability = {
    requestedRepeats: repeatRuns,
    completedRepeats: normalizedRuns.length,
    allRepeatsPassed: canPassReleaseGate && normalizedRuns.length >= repeatRuns,
    perRunSummary: normalizedRuns.map((run, idx) => {
      const runIdx = run.runIndex ?? (idx + 1)
      const p0Statuses = requiredP0Workflows.map(w => w.runs[idx]?.status ?? 'missing')
      let status = 'passed'
      if (p0Statuses.includes('environment_error')) status = 'environment_error'
      else if (p0Statuses.some(s => s === 'failed' || s === 'missing' || s === 'incomplete' || s === 'skipped')) status = 'failed'
      else if (p0Statuses.includes('flaky')) status = 'flaky'
      return {
        runIndex: runIdx,
        status,
        p0PassedCount: p0Statuses.filter(s => s === 'passed').length,
        p0TotalCount: REQUIRED_P0_WORKFLOWS.length,
      }
    }),
  }

  const rawReport = {
    schemaVersion: '1.0',
    kind: 'l4-release-gate',
    generatedAt: new Date().toISOString(),
    commit,
    overallStatus,
    canPassReleaseGate,
    exitCode,
    environment: normalizedEnv,
    isolation: {
      disallowRealModels: true,
      disallowRealModelsEnv: 'AGENTDECK_DISALLOW_REAL_MODELS=1',
      touchesPersonalSessions: false,
      touchesRealModels: false,
      appBundleId: 'com.agentdeck.testapp',
    },
    requiredP0Workflows,
    optionalP1Workflows,
    environmentProbe,
    stability,
    failures,
    flakyCases,
    environmentErrors,
    skippedOrIncomplete,
    optionalDiagnostics,
    fallback,
    artifacts: {
      reportJsonPath: null,
      reportHtmlPath: null,
      xcresultPaths: uniqueStrings(allXcresultPaths),
      screenshots: uniqueStrings(allScreenshots),
    },
  }

  return sanitizeReport(rawReport, { cwd, homeDir })
}

function defaultExecSync(command, args) {
  const res = spawnSync(command, args, { encoding: 'utf8' })
  return {
    status: res.status ?? (res.error ? 1 : 0),
    stdout: res.stdout ?? '',
    stderr: res.stderr ?? '',
    error: res.error ?? null,
  }
}

export function detectRunnerKind(env = process.env) {
  const explicit = env.AGENTDECK_L4_RUNNER_KIND?.trim()
  if (explicit && VALID_RUNNER_KINDS.includes(explicit)) {
    return explicit
  }
  if (env.GITHUB_ACTIONS === 'true') {
    const runnerName = `${env.RUNNER_NAME ?? ''} ${env.RUNNER_ENVIRONMENT ?? ''}`.toLowerCase()
    if (runnerName.includes('self-hosted') || runnerName.includes('dedicated')) {
      return 'dedicated-mac'
    }
    return 'github-hosted'
  }
  return 'local'
}

export function collectHostEnvironment({
  runnerKind = null,
  repeatRuns = 1,
  exec = defaultExecSync,
  env = process.env,
  cwd = null,
  homeDir = null,
} = {}) {
  const resolvedRunnerKind = runnerKind && VALID_RUNNER_KINDS.includes(runnerKind)
    ? runnerKind
    : detectRunnerKind(env)

  const prodVer = exec('sw_vers', ['-productVersion'])
  const buildVer = exec('sw_vers', ['-buildVersion'])
  const xcodeRes = exec('xcodebuild', ['-version'])
  const devToolsRes = exec('DevToolsSecurity', ['-status'])

  const macosVersion = prodVer.status === 0 && prodVer.stdout.trim()
    ? prodVer.stdout.trim()
    : 'unknown'
  const macosBuild = buildVer.status === 0 && buildVer.stdout.trim()
    ? buildVer.stdout.trim()
    : null

  let xcodeVersion = 'unknown'
  if (xcodeRes.status === 0 && xcodeRes.stdout.trim()) {
    const lines = xcodeRes.stdout.trim().split(/\r?\n/).map(l => l.trim()).filter(Boolean)
    const verLine = lines[0] ?? 'Xcode'
    const buildLine = lines.find(l => /^Build version\s+/i.test(l))
    const buildToken = buildLine ? buildLine.replace(/^Build version\s+/i, '').trim() : null
    xcodeVersion = buildToken ? `${verLine} (${buildToken})` : verLine
  }

  let devToolsSecurityStatus = 'unknown'
  const devToolsOut = `${devToolsRes.stdout ?? ''} ${devToolsRes.stderr ?? ''}`.trim()
  if (/currently enabled/i.test(devToolsOut)) {
    devToolsSecurityStatus = 'enabled'
  } else if (/currently disabled/i.test(devToolsOut)) {
    devToolsSecurityStatus = 'disabled'
  }

  const telemetry = {
    macosVersion,
    macosBuild,
    xcodeVersion,
    runnerKind: resolvedRunnerKind,
    devToolsSecurityStatus,
    automationModeStatus: devToolsSecurityStatus === 'disabled' ? 'disabled' : 'unknown',
    repeatRuns: Number.isInteger(repeatRuns) && repeatRuns > 0 ? repeatRuns : 1,
    arch: process.arch,
    nodeVersion: process.version,
  }

  return sanitizeReport(telemetry, { cwd, homeDir })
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

const STATUS_COLORS = {
  passed: '#15803d',
  failed: '#b91c1c',
  flaky: '#b45309',
  environment_error: '#7e22ce',
  missing: '#991b1b',
  skipped: '#a16207',
  incomplete: '#9a3412',
  not_run: '#6b7280',
}

function renderBadge(status) {
  const color = STATUS_COLORS[status] ?? '#374151'
  return `<span class="badge" style="background:${color}">${escapeHtml(status)}</span>`
}

export function renderL4ReleaseGateHtml(report, options = {}) {
  const safe = sanitizeReport(report, options)

  const renderWorkflowRows = workflows => workflows.map(w => `
    <tr data-workflow="${escapeHtml(w.container)}" data-priority="${escapeHtml(w.priority)}" data-status="${escapeHtml(w.status)}">
      <td><strong>${escapeHtml(w.priority)}</strong>${w.mandatory ? ' (Required)' : (w.environmentProbe ? ' (Env Probe)' : ' (Optional)')}</td>
      <td><code>${escapeHtml(w.container)}</code><div class="muted">${escapeHtml(w.title)}</div></td>
      <td>${renderBadge(w.status)}</td>
      <td>${escapeHtml(w.counts.passedRuns)} / ${escapeHtml(w.counts.totalRuns)}</td>
      <td>${w.xcresultPaths.map(p => `<code>${escapeHtml(p)}</code>`).join('<br>') || '—'}</td>
      <td>${w.screenshots.map(p => `<code>${escapeHtml(p)}</code>`).join('<br>') || '—'}</td>
    </tr>`).join('\n')

  const renderDiagnosticList = (title, items) => {
    if (!Array.isArray(items) || items.length === 0) return ''
    const cards = items.map(item => `
      <article class="diag-card">
        <div><strong>${escapeHtml(item.container ?? item.scope ?? 'L4')}</strong> ${item.name ? `<code>${escapeHtml(item.name)}</code>` : ''} ${renderBadge(item.status ?? 'environment_error')}</div>
        ${item.step ? `<div><strong>Step:</strong> <code>${escapeHtml(item.step)}</code></div>` : ''}
        ${item.expected ? `<div><strong>Expected:</strong> <code>${escapeHtml(item.expected)}</code></div>` : ''}
        ${item.actual ? `<div><strong>Actual:</strong> <code>${escapeHtml(item.actual)}</code></div>` : ''}
        ${item.reason ? `<div><strong>Reason:</strong> ${escapeHtml(item.reason)}</div>` : ''}
        ${item.xcresultPath ? `<div><strong>Xcode Result Bundle:</strong> <code>${escapeHtml(item.xcresultPath)}</code></div>` : ''}
        ${Array.isArray(item.screenshots) && item.screenshots.length > 0 ? `<div><strong>Test Window Screenshots:</strong> ${item.screenshots.map(s => `<code>${escapeHtml(s)}</code>`).join(' · ')}</div>` : ''}
        ${item.reproduceCommand ? `<div><strong>Reproduce:</strong> <code>${escapeHtml(item.reproduceCommand)}</code></div>` : ''}
        ${item.sanitizedLog ? `<pre class="log">${escapeHtml(item.sanitizedLog)}</pre>` : ''}
      </article>`).join('\n')
    return `<section><h2>${escapeHtml(title)} (${items.length})</h2>${cards}</section>`
  }

  const fallbackHtml = safe.fallback?.recommended
    ? `<section class="fallback">
        <h2>Dedicated Mac Fallback Recommended</h2>
        <p>${escapeHtml(safe.fallback.reason)}</p>
        <div><strong>Target Runner:</strong> <code>${escapeHtml(safe.fallback.targetRunnerKind)}</code> (Personal Mac persistent runner required: <strong>${escapeHtml(String(safe.fallback.personalMacPersistentRunnerRequired))}</strong>)</div>
        ${safe.fallback.workflowDispatchExample ? `<div><strong>GitHub Fallback Command:</strong> <code>${escapeHtml(safe.fallback.workflowDispatchExample)}</code></div>` : ''}
        <div><strong>Explicit Local Entrypoint:</strong> <code>${escapeHtml(safe.fallback.localExplicitCommand)}</code></div>
      </section>`
    : ''

  const html = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>AgentDeck L4 Release Gate Report</title>
  <style>
    body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; margin: 24px; color: #111827; background: #f9fafb; }
    h1, h2 { margin-top: 24px; }
    .summary { display: grid; grid-template-columns: repeat(auto-fit, minmax(200px, 1fr)); gap: 12px; margin: 16px 0; }
    .card { background: #fff; border: 1px solid #e5e7eb; border-radius: 8px; padding: 12px 16px; }
    .badge { display: inline-block; padding: 2px 8px; border-radius: 999px; color: #fff; font-size: 12px; font-weight: 600; }
    table { width: 100%; border-collapse: collapse; background: #fff; border: 1px solid #e5e7eb; }
    th, td { text-align: left; padding: 10px 12px; border-bottom: 1px solid #e5e7eb; vertical-align: top; }
    code { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; }
    .muted { color: #6b7280; font-size: 12px; }
    .diag-card { background: #fff; border: 1px solid #e5e7eb; border-radius: 8px; padding: 12px; margin-bottom: 10px; }
    .fallback { background: #fef3c7; border: 1px solid #f59e0b; border-radius: 8px; padding: 14px; margin: 16px 0; }
    pre.log { background: #111827; color: #f9fafb; padding: 10px; border-radius: 6px; overflow-x: auto; font-size: 12px; }
  </style>
</head>
<body>
  <h1>AgentDeck L4 Release Gate Report ${renderBadge(safe.overallStatus)}</h1>
  <div class="summary">
    <div class="card"><div class="muted">Release Gate</div><strong>${safe.canPassReleaseGate ? 'PASS (canPassReleaseGate=true)' : 'BLOCKED (canPassReleaseGate=false)'}</strong></div>
    <div class="card"><div class="muted">Runner Kind</div><strong>${escapeHtml(safe.environment.runnerKind)}</strong></div>
    <div class="card"><div class="muted">macOS / Xcode</div><strong>${escapeHtml(safe.environment.macosVersion)} · ${escapeHtml(safe.environment.xcodeVersion)}</strong></div>
    <div class="card"><div class="muted">DevToolsSecurity</div><strong>${escapeHtml(safe.environment.devToolsSecurityStatus)}</strong></div>
    <div class="card"><div class="muted">Repeat Stability</div><strong>${escapeHtml(safe.stability.completedRepeats)} / ${escapeHtml(safe.stability.requestedRepeats)} (allPassed=${escapeHtml(String(safe.stability.allRepeatsPassed))})</strong></div>
    <div class="card"><div class="muted">Model Isolation</div><strong>${escapeHtml(safe.isolation.disallowRealModelsEnv)}</strong></div>
  </div>
  ${fallbackHtml}
  <h2>Required P0 Release Gates (4)</h2>
  <table>
    <thead><tr><th>Priority</th><th>Workflow</th><th>Status</th><th>Passed Runs</th><th>.xcresult</th><th>Window Screenshots</th></tr></thead>
    <tbody>${renderWorkflowRows(safe.requiredP0Workflows)}</tbody>
  </table>
  <h2>Optional P1 &amp; Environment Probe Workflows (2 — Never Mandatory)</h2>
  <table>
    <thead><tr><th>Priority</th><th>Workflow</th><th>Status</th><th>Passed Runs</th><th>.xcresult</th><th>Window Screenshots</th></tr></thead>
    <tbody>${renderWorkflowRows(safe.optionalP1Workflows)}</tbody>
  </table>
  ${renderDiagnosticList('Environment Errors', safe.environmentErrors)}
  ${renderDiagnosticList('Business / Required P0 Failures', safe.failures)}
  ${renderDiagnosticList('Flaky P0 Cases (Timeout Retried Once — Blocks Release)', safe.flakyCases)}
  ${renderDiagnosticList('Optional P1 Diagnostics (Non-Blocking)', safe.optionalDiagnostics)}
</body>
</html>
`
  return sanitizeText(html, options)
}

export function formatL4ReleaseGateText(report, options = {}) {
  const safe = sanitizeReport(report, options)
  const lines = [
    `AgentDeck L4 Release Gate`,
    `overallStatus: ${safe.overallStatus}`,
    `canPassReleaseGate: ${safe.canPassReleaseGate}`,
    `runnerKind: ${safe.environment.runnerKind}`,
    `macosVersion: ${safe.environment.macosVersion}${safe.environment.macosBuild ? ` (${safe.environment.macosBuild})` : ''}`,
    `xcodeVersion: ${safe.environment.xcodeVersion}`,
    `devToolsSecurityStatus: ${safe.environment.devToolsSecurityStatus}`,
    `repeatRuns: ${safe.stability.completedRepeats}/${safe.stability.requestedRepeats} (allRepeatsPassed=${safe.stability.allRepeatsPassed})`,
    `isolation: ${safe.isolation.disallowRealModelsEnv}, personalSessions=false, realModels=false`,
    '',
    'Required P0 Release Gates (4):',
    ...safe.requiredP0Workflows.map(
      w => `  - [P0 REQUIRED] ${w.container}: ${w.status} (${w.counts.passedRuns}/${w.counts.totalRuns} runs)`,
    ),
    '',
    'Optional P1 & Environment Probe Workflows (2, non-mandatory):',
    ...safe.optionalP1Workflows.map(
      w => `  - [P1 ${w.environmentProbe ? 'ENV PROBE' : 'OPTIONAL'}] ${w.container}: ${w.status} (${w.counts.passedRuns}/${w.counts.totalRuns} runs)`,
    ),
  ]

  if (safe.environmentErrors.length > 0) {
    lines.push('', `Environment Errors (${safe.environmentErrors.length}):`)
    for (const e of safe.environmentErrors) {
      lines.push(`  - run #${e.runIndex}: ${e.reason ?? e.sanitizedLog}`)
    }
  }
  if (safe.failures.length > 0) {
    lines.push('', `Failures (${safe.failures.length}):`)
    for (const f of safe.failures) {
      lines.push(`  - run #${f.runIndex} ${f.container}/${f.name ?? 'missing'} [step=${f.step ?? 'unknown'}]: expected=${f.expected ?? 'n/a'} actual=${f.actual ?? 'n/a'}`)
    }
  }
  if (safe.flakyCases.length > 0) {
    lines.push('', `Flaky Cases (${safe.flakyCases.length}, blocks release gate):`)
    for (const f of safe.flakyCases) {
      lines.push(`  - run #${f.runIndex} ${f.container}/${f.name} [step=${f.step ?? 'unknown'}]`)
    }
  }
  if (safe.fallback?.recommended) {
    lines.push(
      '',
      'Dedicated Mac Fallback Recommended:',
      `  reason: ${safe.fallback.reason}`,
      `  targetRunnerKind: ${safe.fallback.targetRunnerKind}`,
      `  workflowDispatch: ${safe.fallback.workflowDispatchExample}`,
      `  localExplicitCommand: ${safe.fallback.localExplicitCommand}`,
      `  personalMacPersistentRunnerRequired: ${safe.fallback.personalMacPersistentRunnerRequired}`,
    )
  }

  return sanitizeText(lines.join('\n') + '\n', options)
}

function toPortablePath(cwd, absPath) {
  if (!absPath) return null
  const rel = relative(cwd, absPath)
  if (!rel.startsWith('..') && !rel.startsWith('/')) {
    return rel.split(sep).join(posix.sep).replace(/^\.\//, '')
  }
  return absPath
}

function buildContainerFilterRegex(containers) {
  if (!Array.isArray(containers) || containers.length === 0) return null
  return `xcuitest:AgentDeckUITests/(${containers.join('|')})/`
}

export async function runL4ReleaseGate({
  cwd = process.cwd(),
  runnerKind = null,
  repeat = 1,
  probeMenubar = true,
  includeP1 = false,
  maxUiRetries = 1,
  xcodebuildBin = 'xcodebuild',
  reportOut = DEFAULT_L4_GATE_REPORT_OUT,
  htmlOut = DEFAULT_L4_GATE_HTML_OUT,
  xcresultDir = DEFAULT_L4_XCRESULT_DIR,
  l4ArtifactsDir = DEFAULT_L4_ARTIFACTS_DIR,
  derivedDataDir = DEFAULT_L4_DERIVED_DATA_DIR,
  quiet = false,
  commit = null,
  exec = defaultExecSync,
  env = process.env,
  l4Config = null,
} = {}) {
  if (!Number.isInteger(repeat) || repeat < 1) {
    throw new Error(`Invalid repeat count: ${repeat} (expected positive integer >= 1)`)
  }
  if (!Number.isInteger(maxUiRetries) || maxUiRetries < 0 || maxUiRetries > 1) {
    throw new Error(`Invalid maxUiRetries: ${maxUiRetries} (controlled UI timeouts may retry AT MOST ONCE: 0 or 1)`)
  }
  if (runnerKind !== null && !VALID_RUNNER_KINDS.includes(runnerKind)) {
    throw new Error(`Invalid runnerKind: ${runnerKind} (expected one of ${VALID_RUNNER_KINDS.join(', ')})`)
  }

  const environment = collectHostEnvironment({
    runnerKind,
    repeatRuns: repeat,
    exec,
    env,
    cwd,
  })

  const discovery = await discoverL4Suite({ cwd, ...(l4Config ?? {}) })
  const discoveredContainers = new Set(discovery.cases.map(c => c.container))

  const p0Containers = REQUIRED_P0_WORKFLOWS.map(w => w.container)
  const p0Filter = buildContainerFilterRegex(p0Containers)

  const requestedP1Containers = includeP1
    ? OPTIONAL_P1_WORKFLOWS.map(w => w.container)
    : (probeMenubar ? ['MenuBarPopoverToDashboardUITests'] : [])
  const availableP1Containers = requestedP1Containers.filter(c => discoveredContainers.has(c))
  const p1Filter = buildContainerFilterRegex(availableP1Containers)

  const reportOutAbs = reportOut ? resolve(cwd, reportOut) : null
  const htmlOutAbs = htmlOut ? resolve(cwd, htmlOut) : null
  const xcresultRootAbs = resolve(cwd, xcresultDir)
  const artifactsRootAbs = resolve(cwd, l4ArtifactsDir)
  const runsScratchRoot = resolve(dirname(reportOutAbs ?? resolve(cwd, DEFAULT_L4_GATE_REPORT_OUT)), 'l4-gate-runs')

  const runs = []
  for (let runIndex = 1; runIndex <= repeat; runIndex += 1) {
    const runTag = `run-${runIndex}`
    const p0OutDir = join(runsScratchRoot, runTag, 'p0')
    const p0Result = await runUnifiedTests({
      cwd,
      layers: ['L4'],
      filter: p0Filter,
      l4Config,
      xcodebuildBin,
      maxUiRetries,
      manifestOut: join(p0OutDir, 'manifest.json'),
      runOut: join(p0OutDir, 'run-summary.json'),
      htmlOut: join(p0OutDir, 'report.html'),
      xcresultDir: join(xcresultRootAbs, runTag, 'p0'),
      l4ArtifactsDir: join(artifactsRootAbs, runTag, 'p0'),
      derivedDataDir,
      l4Env: {
        AGENTDECK_DISALLOW_REAL_MODELS: '1',
      },
      quiet,
      commit,
    })

    let p1Report = null
    const hitHostEnvError = p0Result.report?.overallStatus === 'environment_error'
    if (!hitHostEnvError && p1Filter) {
      const p1OutDir = join(runsScratchRoot, runTag, 'p1')
      const p1Result = await runUnifiedTests({
        cwd,
        layers: ['L4'],
        filter: p1Filter,
        l4Config,
        xcodebuildBin,
        maxUiRetries,
        manifestOut: join(p1OutDir, 'manifest.json'),
        runOut: join(p1OutDir, 'run-summary.json'),
        htmlOut: join(p1OutDir, 'report.html'),
        xcresultDir: join(xcresultRootAbs, runTag, 'p1'),
        l4ArtifactsDir: join(artifactsRootAbs, runTag, 'p1'),
        derivedDataDir,
        l4Env: {
          AGENTDECK_DISALLOW_REAL_MODELS: '1',
        },
        quiet,
        commit,
      })
      p1Report = p1Result.report
    }

    runs.push({
      runIndex,
      p0Report: p0Result.report,
      p1Report,
    })

    if (hitHostEnvError) {
      break
    }
  }

  const report = evaluateL4ReleaseGate({
    runs,
    environment,
    commit: commit ?? runs[0]?.p0Report?.commit ?? null,
    cwd,
  })

  if (reportOutAbs) {
    report.artifacts.reportJsonPath = toPortablePath(cwd, reportOutAbs)
  }
  if (htmlOutAbs) {
    report.artifacts.reportHtmlPath = toPortablePath(cwd, htmlOutAbs)
  }

  const sanitized = sanitizeReport(report, { cwd })

  if (reportOutAbs) {
    await mkdir(dirname(reportOutAbs), { recursive: true })
    await writeFile(reportOutAbs, JSON.stringify(sanitized, null, 2) + '\n', 'utf8')
  }
  if (htmlOutAbs) {
    await mkdir(dirname(htmlOutAbs), { recursive: true })
    await writeFile(htmlOutAbs, renderL4ReleaseGateHtml(sanitized, { cwd }), 'utf8')
  }

  return {
    exitCode: sanitized.exitCode,
    report: sanitized,
  }
}
