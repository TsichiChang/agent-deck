import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { chmod, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  OPTIONAL_P1_WORKFLOWS,
  REQUIRED_P0_WORKFLOWS,
  collectHostEnvironment,
  evaluateL4ReleaseGate,
  formatL4ReleaseGateText,
  renderL4ReleaseGateHtml,
  runL4ReleaseGate,
} from '../../scripts/testing/l4-release-gate.mjs'

const cliPath = fileURLToPath(new URL('../../scripts/testing/run-l4-release-gate.mjs', import.meta.url))
const workflowPath = fileURLToPath(new URL('../../.github/workflows/l4-ui-automation.yml', import.meta.url))

function makeCase({
  container,
  name = 'testFlow',
  status = 'passed',
  failureKind = null,
  step = null,
  expected = null,
  actual = null,
  xcresultPath = '.build/test-results/xcresults/l4-run1.xcresult',
  screenshots = ['.build/test-results/l4-artifacts/screenshots/window.png'],
  attempts = null,
  sanitizedLog = '',
}) {
  const ident = `AgentDeckUITests/${container}/${name}`
  return {
    id: `xcuitest:${ident}`,
    suite: 'xcuitest:AgentDeckUITests',
    runner: 'xcuitest',
    layer: 'L4',
    target: 'AgentDeckUITests',
    container,
    name,
    xcuitestIdentifier: ident,
    status,
    failureKind,
    step,
    expected,
    actual,
    xcresultPath,
    screenshots,
    reproduceCommand: `./test.sh --layer L4 --filter '^xcuitest:${ident}$'`,
    sanitizedLog,
    attempts: attempts ?? [
      {
        attempt: 1,
        status: status === 'flaky' ? 'failed' : status,
        failureKind,
        step,
        xcresultPath,
        screenshots,
        sanitizedLog,
      },
    ],
  }
}

function makeRunReport({
  cases,
  suiteStatus = 'ok',
  suiteReason = null,
  xcresultPaths = ['.build/test-results/xcresults/l4-run1.xcresult'],
  runIndex = 1,
}) {
  return {
    runIndex,
    p0Report: {
      overallStatus: suiteStatus === 'environment_error' ? 'environment_error' : 'passed',
      suites: [
        {
          id: 'xcuitest:AgentDeckUITests',
          runner: 'xcuitest',
          layer: 'L4',
          status: suiteStatus,
          reason: suiteReason,
          xcresultPath: xcresultPaths[0] ?? null,
          xcresultPaths,
        },
      ],
      cases,
      artifacts: {
        xcresultPaths,
      },
    },
    p1Report: null,
  }
}

const ALL_3_P0_PASSING = [
  makeCase({ container: 'FirstLaunchOnboardingUITests', name: 'testFirstLaunchSkipWelcomeAndPerformDashboardOperation' }),
  makeCase({ container: 'QuickSwitcherKeyboardUITests', name: 'testQuickSwitcherKeyboardFilterArrowSelectFailThenRetryClearsOnlyTargetTurn' }),
  makeCase({ container: 'SettingsModifyRestartUITests', name: 'testSettingsSearchModifyAndPersistAcrossRestart' }),
]

const SAMPLE_ENV = {
  macosVersion: '15.3.1',
  xcodeVersion: 'Xcode 16.2 (16C5032a)',
  runnerKind: 'github-hosted',
  devToolsSecurityStatus: 'enabled',
  repeatRuns: 1,
}

test('separates exact 3 mandatory P0 workflows from 2 non-mandatory P1 workflows; P1 failure/omission never blocks P0 gate', () => {
  assert.deepEqual(
    REQUIRED_P0_WORKFLOWS.map(w => w.container),
    [
      'FirstLaunchOnboardingUITests',
      'QuickSwitcherKeyboardUITests',
      'SettingsModifyRestartUITests',
    ],
  )
  assert.equal(REQUIRED_P0_WORKFLOWS.every(w => w.priority === 'P0' && w.mandatory === true), true)

  assert.deepEqual(
    OPTIONAL_P1_WORKFLOWS.map(w => w.container),
    [
      'MenuBarPopoverToDashboardUITests',
      'LightingPresetRestoreUITests',
    ],
  )
  assert.equal(OPTIONAL_P1_WORKFLOWS.every(w => w.priority === 'P1' && w.mandatory === false), true)
  assert.equal(
    OPTIONAL_P1_WORKFLOWS.find(w => w.container === 'MenuBarPopoverToDashboardUITests').environmentProbe,
    true,
  )
  assert.equal(
    OPTIONAL_P1_WORKFLOWS.find(w => w.container === 'LightingPresetRestoreUITests').environmentProbe,
    false,
  )

  // 1. All 3 P0 passed, P1 completely omitted -> canPassReleaseGate = true
  const p1Omitted = evaluateL4ReleaseGate({
    runs: [makeRunReport({ cases: ALL_3_P0_PASSING })],
    environment: SAMPLE_ENV,
  })
  assert.equal(p1Omitted.canPassReleaseGate, true)
  assert.equal(p1Omitted.overallStatus, 'passed')
  assert.equal(p1Omitted.requiredP0Workflows.length, 3)
  assert.equal(p1Omitted.requiredP0Workflows.every(w => w.status === 'passed'), true)
  assert.equal('windowSwitchingAndSend' in p1Omitted.environmentProbe.capabilities, false)
  assert.equal(p1Omitted.optionalP1Workflows.length, 2)
  assert.equal(p1Omitted.optionalP1Workflows.every(w => w.status === 'not_run' && w.mandatory === false), true)
  assert.equal(p1Omitted.fallback.personalMacPersistentRunnerRequired, false)

  // 2. All 3 P0 passed, BOTH P1 workflows failed -> STILL passes P0 release gate!
  const p1FailedRun = {
    ...makeRunReport({ cases: ALL_3_P0_PASSING }),
    p1Report: {
      overallStatus: 'failed',
      suites: [{ id: 'xcuitest:AgentDeckUITests', status: 'failed', xcresultPaths: ['.build/test-results/xcresults/p1.xcresult'] }],
      cases: [
        makeCase({
          container: 'MenuBarPopoverToDashboardUITests',
          name: 'testMenuBarPopoverSelectNonDefaultSameTitleSessionOpensDashboardAndSwitchesCleanly',
          status: 'failed',
          failureKind: 'assertion',
          step: 'open-menubar-popover',
        }),
        makeCase({
          container: 'LightingPresetRestoreUITests',
          name: 'testSwitchLightingPresetPreviewAndRestoreDefaultsPersists',
          status: 'failed',
          failureKind: 'assertion',
          step: 'restore-defaults',
        }),
      ],
      artifacts: { xcresultPaths: ['.build/test-results/xcresults/p1.xcresult'] },
    },
  }
  const withP1Failed = evaluateL4ReleaseGate({
    runs: [p1FailedRun],
    environment: SAMPLE_ENV,
  })
  assert.equal(withP1Failed.canPassReleaseGate, true)
  assert.equal(withP1Failed.overallStatus, 'passed')
  assert.equal(withP1Failed.environmentProbe.menuBarPopover.status, 'failed')
  assert.equal(withP1Failed.optionalP1Workflows.find(w => w.container === 'LightingPresetRestoreUITests').status, 'failed')
})

test('missing, failed, flaky, skipped, or environment_error P0 ALWAYS blocks release gate', () => {
  // Missing 1 P0 workflow (only 2 of 3 present)
  const missingP0 = evaluateL4ReleaseGate({
    runs: [makeRunReport({ cases: ALL_3_P0_PASSING.slice(0, 2) })],
    environment: SAMPLE_ENV,
  })
  assert.equal(missingP0.canPassReleaseGate, false)
  assert.equal(missingP0.overallStatus, 'failed')
  assert.equal(
    missingP0.requiredP0Workflows.find(w => w.container === 'SettingsModifyRestartUITests').status,
    'missing',
  )

  // Flaky P0 workflow (UI timeout retried once and passed) -> blocks release gate!
  const flakyCases = [
    ...ALL_3_P0_PASSING.slice(0, 1),
    makeCase({
      container: 'QuickSwitcherKeyboardUITests',
      name: 'testQuickSwitcherKeyboardFilterArrowSelectFailThenRetryClearsOnlyTargetTurn',
      status: 'flaky',
      failureKind: 'ui_timeout',
      step: 'wait-quick-switcher-panel',
      expected: 'QuickSwitcher search field focused within 5s',
      actual: 'UI_TIMEOUT waiting for focus',
      attempts: [
        { attempt: 1, status: 'failed', failureKind: 'ui_timeout', step: 'wait-quick-switcher-panel' },
        { attempt: 2, status: 'passed', failureKind: null, step: 'retry-2' },
      ],
    }),
    ...ALL_3_P0_PASSING.slice(2),
  ]
  const flakyGate = evaluateL4ReleaseGate({
    runs: [makeRunReport({ cases: flakyCases })],
    environment: SAMPLE_ENV,
  })
  assert.equal(flakyGate.canPassReleaseGate, false)
  assert.equal(flakyGate.overallStatus, 'flaky')
  assert.equal(flakyGate.flakyCases.length, 1)
  assert.equal(flakyGate.flakyCases[0].step, 'wait-quick-switcher-panel')
  assert.equal(flakyGate.failures.length, 0)
  assert.equal(flakyGate.environmentErrors.length, 0)

  // Business assertion failure -> failed (separate from flaky & environment_error)
  const failedCases = [
    ...ALL_3_P0_PASSING.slice(0, 2),
    makeCase({
      container: 'SettingsModifyRestartUITests',
      name: 'testSettingsSearchModifyAndPersistAcrossRestart',
      status: 'failed',
      failureKind: 'assertion',
      step: 'verify-persisted-setting-after-restart',
      expected: '1',
      actual: '2',
    }),
  ]
  const failedGate = evaluateL4ReleaseGate({
    runs: [makeRunReport({ cases: failedCases })],
    environment: SAMPLE_ENV,
  })
  assert.equal(failedGate.canPassReleaseGate, false)
  assert.equal(failedGate.overallStatus, 'failed')
  assert.equal(failedGate.failures.length, 1)
  assert.equal(failedGate.failures[0].step, 'verify-persisted-setting-after-restart')
  assert.equal(failedGate.failures[0].expected, '1')
  assert.equal(failedGate.failures[0].actual, '2')
  assert.equal(failedGate.environmentErrors.length, 0)

  // Skipped P0 -> blocks release gate
  const skippedCases = [
    ...ALL_3_P0_PASSING.slice(0, 2),
    makeCase({
      container: 'SettingsModifyRestartUITests',
      name: 'testSettingsSearchModifyAndPersistAcrossRestart',
      status: 'skipped',
    }),
  ]
  const skippedGate = evaluateL4ReleaseGate({
    runs: [makeRunReport({ cases: skippedCases })],
    environment: SAMPLE_ENV,
  })
  assert.equal(skippedGate.canPassReleaseGate, false)
  assert.equal(skippedGate.overallStatus, 'failed')

  // Environment error on github-hosted runner -> environment_error + recommends dedicated-mac fallback
  const envBlockedGate = evaluateL4ReleaseGate({
    runs: [makeRunReport({
      cases: [],
      suiteStatus: 'environment_error',
      suiteReason: 'macOS UI Testing Automation Mode is not authorized on this host',
    })],
    environment: SAMPLE_ENV,
  })
  assert.equal(envBlockedGate.canPassReleaseGate, false)
  assert.equal(envBlockedGate.overallStatus, 'environment_error')
  assert.equal(envBlockedGate.environmentErrors.length >= 1, true)
  assert.equal(envBlockedGate.fallback.recommended, true)
  assert.equal(envBlockedGate.fallback.targetRunnerKind, 'dedicated-mac')
  assert.equal(envBlockedGate.fallback.personalMacPersistentRunnerRequired, false)
  assert.match(envBlockedGate.fallback.localExplicitCommand, /run-l4-release-gate\.mjs/)
})

test('repeat-run stability aggregation tracks per-run results and blocks gate if any repeat run is flaky or env-blocked', () => {
  const casesWithXcresult = xcresultPath => ALL_3_P0_PASSING.map(c => ({
    ...c,
    xcresultPath,
    attempts: c.attempts.map(a => ({ ...a, xcresultPath })),
  }))

  // All 3 repeat runs pass -> stable & canPassReleaseGate = true
  const stableReport = evaluateL4ReleaseGate({
    runs: [
      makeRunReport({ cases: casesWithXcresult('.build/test-results/xcresults/r1.xcresult'), runIndex: 1, xcresultPaths: ['.build/test-results/xcresults/r1.xcresult'] }),
      makeRunReport({ cases: casesWithXcresult('.build/test-results/xcresults/r2.xcresult'), runIndex: 2, xcresultPaths: ['.build/test-results/xcresults/r2.xcresult'] }),
      makeRunReport({ cases: casesWithXcresult('.build/test-results/xcresults/r3.xcresult'), runIndex: 3, xcresultPaths: ['.build/test-results/xcresults/r3.xcresult'] }),
    ],
    environment: { ...SAMPLE_ENV, repeatRuns: 3 },
  })
  assert.equal(stableReport.canPassReleaseGate, true)
  assert.equal(stableReport.stability.requestedRepeats, 3)
  assert.equal(stableReport.stability.completedRepeats, 3)
  assert.equal(stableReport.stability.allRepeatsPassed, true)
  assert.equal(stableReport.artifacts.xcresultPaths.length, 3)
  assert.equal(stableReport.fallback.recommended, false)

  // Run 1 passes, Run 2 has a flaky P0, Run 3 passes -> blocks gate & recommends dedicated-mac fallback on github-hosted
  const flakyRun2Cases = [
    ...ALL_3_P0_PASSING.slice(0, 1),
    makeCase({
      container: 'QuickSwitcherKeyboardUITests',
      name: 'testQuickSwitcherKeyboardFilterArrowSelectFailThenRetryClearsOnlyTargetTurn',
      status: 'flaky',
      failureKind: 'ui_timeout',
      step: 'press-return-retry',
      sanitizedLog: 'UI_TIMEOUT at /Users/alice-secret/private ghp_abcdef1234567890abcdef123456',
    }),
    ...ALL_3_P0_PASSING.slice(2),
  ]
  const unstableReport = evaluateL4ReleaseGate({
    runs: [
      makeRunReport({ cases: ALL_3_P0_PASSING, runIndex: 1 }),
      makeRunReport({ cases: flakyRun2Cases, runIndex: 2 }),
      makeRunReport({ cases: ALL_3_P0_PASSING, runIndex: 3 }),
    ],
    environment: { ...SAMPLE_ENV, runnerKind: 'github-hosted', repeatRuns: 3 },
  })
  assert.equal(unstableReport.canPassReleaseGate, false)
  assert.equal(unstableReport.overallStatus, 'flaky')
  assert.equal(unstableReport.stability.allRepeatsPassed, false)
  assert.deepEqual(
    unstableReport.stability.perRunSummary.map(r => r.status),
    ['passed', 'flaky', 'passed'],
  )
  assert.equal(unstableReport.fallback.recommended, true)
  assert.equal(unstableReport.fallback.targetRunnerKind, 'dedicated-mac')
  assert.match(unstableReport.fallback.workflowDispatchExample, /runner=dedicated-mac/)

  // Sanitization check in JSON, HTML, and text outputs
  const serialized = JSON.stringify(unstableReport)
  assert.equal(serialized.includes('/Users/alice-secret'), false)
  assert.equal(serialized.includes('ghp_abcdef1234567890abcdef123456'), false)

  const html = renderL4ReleaseGateHtml(unstableReport)
  assert.equal(html.includes('/Users/alice-secret'), false)
  assert.equal(html.includes('ghp_abcdef1234567890abcdef123456'), false)
  assert.match(html, /Required P0 Release Gates \(3\)/)
  assert.match(html, /FirstLaunchOnboardingUITests/)
  assert.match(html, /MenuBarPopoverToDashboardUITests/)
  assert.match(html, /dedicated-mac/)
  assert.match(html, /xcresult/)

  const text = formatL4ReleaseGateText(unstableReport)
  assert.equal(text.includes('/Users/alice-secret'), false)
  assert.match(text, /Required P0 Release Gates \(3\):/)
  assert.match(text, /canPassReleaseGate:\s*false/)
  assert.match(text, /dedicated-mac/)
})

test('collectHostEnvironment captures macOS version, Xcode version, runnerKind, DevToolsSecurity status, and repeatRuns', () => {
  const fakeExec = (cmd, args) => {
    if (cmd === 'sw_vers' && args[0] === '-productVersion') return { status: 0, stdout: '15.4.1\n', stderr: '' }
    if (cmd === 'sw_vers' && args[0] === '-buildVersion') return { status: 0, stdout: '24E263\n', stderr: '' }
    if (cmd === 'xcodebuild' && args[0] === '-version') return { status: 0, stdout: 'Xcode 16.3\nBuild version 16E140\n', stderr: '' }
    if (cmd === 'DevToolsSecurity' && args[0] === '-status') return { status: 0, stdout: 'Developer mode is currently enabled.\n', stderr: '' }
    return { status: 1, stdout: '', stderr: 'not found' }
  }

  const env = collectHostEnvironment({
    runnerKind: 'github-hosted',
    repeatRuns: 2,
    exec: fakeExec,
  })
  assert.equal(env.macosVersion, '15.4.1')
  assert.equal(env.macosBuild, '24E263')
  assert.equal(env.xcodeVersion, 'Xcode 16.3 (16E140)')
  assert.equal(env.runnerKind, 'github-hosted')
  assert.equal(env.devToolsSecurityStatus, 'enabled')
  assert.equal(env.repeatRuns, 2)

  // Disabled DevToolsSecurity detection
  const disabledEnv = collectHostEnvironment({
    runnerKind: 'dedicated-mac',
    repeatRuns: 1,
    exec: (cmd, args) => {
      if (cmd === 'DevToolsSecurity') return { status: 0, stdout: 'Developer mode is currently disabled.\n', stderr: '' }
      return fakeExec(cmd, args)
    },
  })
  assert.equal(disabledEnv.runnerKind, 'dedicated-mac')
  assert.equal(disabledEnv.devToolsSecurityStatus, 'disabled')
})

async function createFullL4Workspace(dir, { fakeXcodebuildBody, includeP1Files = true }) {
  await mkdir(join(dir, 'UITests/AgentDeckUITests.xcodeproj'), { recursive: true })
  await writeFile(join(dir, 'UITests/AgentDeckUITests.xcodeproj/project.pbxproj'), '// fake pbxproj\n', 'utf8')
  await mkdir(join(dir, 'UITests/AgentDeckUITests'), { recursive: true })

  const p0Fixtures = [
    ['FirstLaunchOnboardingUITests', 'testFirstLaunchSkipWelcomeAndPerformDashboardOperation'],
    ['QuickSwitcherKeyboardUITests', 'testQuickSwitcherKeyboardFilterArrowSelectFailThenRetryClearsOnlyTargetTurn'],
    ['SettingsModifyRestartUITests', 'testSettingsSearchModifyAndPersistAcrossRestart'],
  ]
  const p1Fixtures = [
    ['MenuBarPopoverToDashboardUITests', 'testMenuBarPopoverSelectNonDefaultSameTitleSessionOpensDashboardAndSwitchesCleanly'],
    ['LightingPresetRestoreUITests', 'testSwitchLightingPresetPreviewAndRestoreDefaultsPersists'],
  ]

  for (const [cls, method] of [...p0Fixtures, ...(includeP1Files ? p1Fixtures : [])]) {
    await writeFile(
      join(dir, `UITests/AgentDeckUITests/${cls}.swift`),
      `import XCTest\n\nfinal class ${cls}: XCTestCase {\n    func ${method}() {}\n}\n`,
      'utf8',
    )
  }

  const fakeXcodebuild = join(dir, 'fake-xcodebuild.mjs')
  await writeFile(fakeXcodebuild, `#!/usr/bin/env node\n${fakeXcodebuildBody}\n`, 'utf8')
  await chmod(fakeXcodebuild, 0o755)
  return fakeXcodebuild
}

const FAKE_HOST_EXEC = (cmd, args) => {
  if (cmd === 'sw_vers' && args[0] === '-productVersion') return { status: 0, stdout: '15.3.1\n', stderr: '' }
  if (cmd === 'sw_vers' && args[0] === '-buildVersion') return { status: 0, stdout: '24D70\n', stderr: '' }
  if (cmd === 'xcodebuild' && args[0] === '-version') return { status: 0, stdout: 'Xcode 16.2\nBuild version 16C5032a\n', stderr: '' }
  if (cmd === 'DevToolsSecurity' && args[0] === '-status') return { status: 0, stdout: 'Developer mode is currently enabled.\n', stderr: '' }
  return { status: 1, stdout: '', stderr: '' }
}

test('runL4ReleaseGate enforces AGENTDECK_DISALLOW_REAL_MODELS=1, runs repeat stability + P1 menubar probe without promoting P1 to mandatory', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-l4-gate-pass-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const envAuditPath = join(dir, 'env-audit.ndjson')
  const fakeXcodebuild = await createFullL4Workspace(dir, {
    fakeXcodebuildBody: `
import { mkdirSync, appendFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'

appendFileSync(${JSON.stringify(envAuditPath)}, JSON.stringify({
  disallow: process.env.AGENTDECK_DISALLOW_REAL_MODELS ?? null,
  testRunnerDisallow: process.env.TEST_RUNNER_AGENTDECK_DISALLOW_REAL_MODELS ?? null,
  args: process.argv.slice(2),
}) + '\\n')

const args = process.argv.slice(2)
const rbIdx = args.indexOf('-resultBundlePath')
if (rbIdx >= 0 && args[rbIdx + 1]) {
  mkdirSync(args[rbIdx + 1], { recursive: true })
  writeFileSync(args[rbIdx + 1] + '/Info.plist', '<plist/>')
}
const eventsPath = process.env.TEST_RUNNER_AGENTDECK_L4_EVENTS_PATH || process.env.AGENTDECK_L4_EVENTS_PATH
const artifactsDir = process.env.TEST_RUNNER_AGENTDECK_L4_ARTIFACTS_DIR || process.env.AGENTDECK_L4_ARTIFACTS_DIR
mkdirSync(dirname(eventsPath), { recursive: true })
mkdirSync(join(artifactsDir, 'screenshots'), { recursive: true })

const selected = args.filter(a => a.startsWith('-only-testing:')).map(a => a.slice('-only-testing:'.length))
let anyFailed = false
for (const ident of selected) {
  const [, container, name] = ident.split('/')
  const shot = join(artifactsDir, 'screenshots', container + '.png')
  writeFileSync(shot, Buffer.from([0x89, 0x50, 0x4e, 0x47]))
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_start', timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
  }) + '\\n')
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_screenshot', timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
    step: 'window-capture', path: shot, scope: 'test_window_only',
  }) + '\\n')
  if (container === 'MenuBarPopoverToDashboardUITests') {
    anyFailed = true
    const issue = {
      type: 'case_issue', timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
      issueType: 'assertionFailure', isFailure: true,
      compactDescription: '[step: open-menubar] XCTAssertTrue failed: status item unavailable in headless CI',
    }
    appendFileSync(eventsPath, JSON.stringify(issue) + '\\n')
    appendFileSync(eventsPath, JSON.stringify({
      type: 'case_finish', timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
      outcome: 'failed', durationMs: 90, issues: [issue],
    }) + '\\n')
  } else {
    appendFileSync(eventsPath, JSON.stringify({
      type: 'case_finish', timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
      outcome: 'passed', durationMs: 110,
    }) + '\\n')
  }
}
process.exit(anyFailed ? 1 : 0)
`,
  })

  const reportOut = join(dir, 'out/l4-release-gate.json')
  const htmlOut = join(dir, 'out/l4-release-gate.html')
  const res = await runL4ReleaseGate({
    cwd: dir,
    runnerKind: 'github-hosted',
    repeat: 2,
    probeMenubar: true,
    includeP1: false,
    xcodebuildBin: fakeXcodebuild,
    exec: FAKE_HOST_EXEC,
    reportOut,
    htmlOut,
    xcresultDir: join(dir, 'out/xcresults'),
    l4ArtifactsDir: join(dir, 'out/l4-artifacts'),
    quiet: true,
    commit: 'abc1234',
  })

  // Even though MenuBarPopoverToDashboardUITests (P1 env probe) failed, ALL 3 P0 passed across 2 repeats!
  assert.equal(res.exitCode, 0)
  assert.equal(res.report.canPassReleaseGate, true)
  assert.equal(res.report.overallStatus, 'passed')
  assert.equal(res.report.stability.completedRepeats, 2)
  assert.equal(res.report.stability.allRepeatsPassed, true)
  assert.equal(res.report.environmentProbe.menuBarPopover.status, 'failed')
  assert.equal(res.report.optionalP1Workflows.find(w => w.container === 'LightingPresetRestoreUITests').status, 'not_run')
  assert.ok(res.report.artifacts.xcresultPaths.length >= 2)
  assert.ok(res.report.artifacts.screenshots.length >= 3)

  // Verify EVERY xcodebuild invocation enforced AGENTDECK_DISALLOW_REAL_MODELS=1
  const auditLines = (await readFile(envAuditPath, 'utf8')).trim().split('\n').map(l => JSON.parse(l))
  assert.ok(auditLines.length >= 3, 'Expected 2 P0 repeat runs + at least 1 P1 menubar probe run')
  for (const entry of auditLines) {
    assert.equal(entry.disallow, '1')
    assert.equal(entry.testRunnerDisallow, '1')
  }

  // Verify LightingPresetRestoreUITests was never passed to xcodebuild when includeP1=false
  assert.equal(
    auditLines.some(e => e.args.some(a => a.includes('LightingPresetRestoreUITests'))),
    false,
  )

  const diskJson = JSON.parse(await readFile(reportOut, 'utf8'))
  assert.equal(diskJson.canPassReleaseGate, true)
  assert.equal(diskJson.redacted, true)
  const diskHtml = await readFile(htmlOut, 'utf8')
  assert.match(diskHtml, /AGENTDECK_DISALLOW_REAL_MODELS=1/)
})

test('runL4ReleaseGate marks controlled timeout retried once as flaky (blocks gate), never retries business assertion, and scrubs secrets/paths', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-l4-gate-flaky-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const counterPath = join(dir, 'attempts.json')
  const fakeXcodebuild = await createFullL4Workspace(dir, {
    includeP1Files: false,
    fakeXcodebuildBody: `
import { mkdirSync, appendFileSync, writeFileSync, readFileSync, existsSync } from 'node:fs'
import { dirname, join } from 'node:path'

const counterPath = ${JSON.stringify(counterPath)}
const counts = existsSync(counterPath) ? JSON.parse(readFileSync(counterPath, 'utf8')) : {}
const args = process.argv.slice(2)
const rbIdx = args.indexOf('-resultBundlePath')
if (rbIdx >= 0 && args[rbIdx + 1]) {
  mkdirSync(args[rbIdx + 1], { recursive: true })
  writeFileSync(args[rbIdx + 1] + '/Info.plist', '<plist/>')
}
const eventsPath = process.env.TEST_RUNNER_AGENTDECK_L4_EVENTS_PATH || process.env.AGENTDECK_L4_EVENTS_PATH
const artifactsDir = process.env.TEST_RUNNER_AGENTDECK_L4_ARTIFACTS_DIR || process.env.AGENTDECK_L4_ARTIFACTS_DIR
mkdirSync(dirname(eventsPath), { recursive: true })
mkdirSync(join(artifactsDir, 'screenshots'), { recursive: true })

const selected = args.filter(a => a.startsWith('-only-testing:')).map(a => a.slice('-only-testing:'.length))
let anyFailed = false
for (const ident of selected) {
  counts[ident] = (counts[ident] || 0) + 1
  const attempt = counts[ident]
  const [, container, name] = ident.split('/')
  const shot = join(artifactsDir, 'screenshots', container + '-a' + attempt + '.png')
  writeFileSync(shot, Buffer.from([0x89, 0x50, 0x4e, 0x47]))
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_start', timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
  }) + '\\n')
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_screenshot', timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
    step: 'window-capture', path: shot, scope: 'test_window_only',
  }) + '\\n')

  if (container === 'QuickSwitcherKeyboardUITests' && attempt === 1) {
    anyFailed = true
    const issue = {
      type: 'case_issue', timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
      issueType: 'uiTimeout', isFailure: true,
      compactDescription: '[step: wait-quick-switcher] UI_TIMEOUT waiting for focus in /Users/bob-personal/dev sk-live-secret1234567890abcdef',
      expected: 'QuickSwitcher focused within 5s',
      actual: 'timed out after 5s',
    }
    appendFileSync(eventsPath, JSON.stringify(issue) + '\\n')
    appendFileSync(eventsPath, JSON.stringify({
      type: 'case_finish', timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
      outcome: 'failed', durationMs: 500, issues: [issue],
    }) + '\\n')
  } else {
    appendFileSync(eventsPath, JSON.stringify({
      type: 'case_finish', timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
      outcome: 'passed', durationMs: 120,
    }) + '\\n')
  }
}
writeFileSync(counterPath, JSON.stringify(counts, null, 2))
process.exit(anyFailed ? 1 : 0)
`,
  })

  // Reject maxUiRetries > 1
  await assert.rejects(
    () => runL4ReleaseGate({ cwd: dir, maxUiRetries: 2, xcodebuildBin: fakeXcodebuild, exec: FAKE_HOST_EXEC, quiet: true }),
    /maxUiRetries/i,
  )

  const reportOut = join(dir, 'out/flaky.json')
  const htmlOut = join(dir, 'out/flaky.html')
  const res = await runL4ReleaseGate({
    cwd: dir,
    runnerKind: 'github-hosted',
    repeat: 1,
    probeMenubar: true,
    maxUiRetries: 1,
    xcodebuildBin: fakeXcodebuild,
    exec: FAKE_HOST_EXEC,
    reportOut,
    htmlOut,
    xcresultDir: join(dir, 'out/xcresults'),
    l4ArtifactsDir: join(dir, 'out/l4-artifacts'),
    quiet: true,
  })

  const counts = JSON.parse(await readFile(counterPath, 'utf8'))
  const qsId = 'AgentDeckUITests/QuickSwitcherKeyboardUITests/testQuickSwitcherKeyboardFilterArrowSelectFailThenRetryClearsOnlyTargetTurn'
  assert.equal(counts[qsId], 2, 'Controlled UI timeout must retry AT MOST ONCE')
  assert.equal(res.exitCode, 1)
  assert.equal(res.report.overallStatus, 'flaky')
  assert.equal(res.report.canPassReleaseGate, false)
  assert.equal(res.report.flakyCases.length, 1)
  assert.equal(res.report.flakyCases[0].step, 'wait-quick-switcher')
  assert.ok(res.report.flakyCases[0].xcresultPath)
  assert.ok(res.report.flakyCases[0].screenshots.length >= 1)

  const rawJson = await readFile(reportOut, 'utf8')
  const rawHtml = await readFile(htmlOut, 'utf8')
  assert.equal(rawJson.includes('/Users/bob-personal'), false)
  assert.equal(rawJson.includes('sk-live-secret1234567890abcdef'), false)
  assert.equal(rawHtml.includes('/Users/bob-personal'), false)
  assert.equal(rawHtml.includes('sk-live-secret1234567890abcdef'), false)
})

test('runL4ReleaseGate reports hosted macOS Automation Mode block as environment_error (exit 5) with dedicated-mac fallback evidence', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-l4-gate-envblock-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const fakeXcodebuild = await createFullL4Workspace(dir, {
    fakeXcodebuildBody: `
import { mkdirSync, writeFileSync } from 'node:fs'
const args = process.argv.slice(2)
const rbIdx = args.indexOf('-resultBundlePath')
if (rbIdx >= 0 && args[rbIdx + 1]) {
  mkdirSync(args[rbIdx + 1], { recursive: true })
  writeFileSync(args[rbIdx + 1] + '/Info.plist', '<plist/>')
}
process.stderr.write('Failed to initialize for UI testing: Error Domain=com.apple.LocalAuthentication Code=-4 "Automation Mode is disabled"\\n')
process.exit(65)
`,
  })

  const res = await runL4ReleaseGate({
    cwd: dir,
    runnerKind: 'github-hosted',
    repeat: 2,
    probeMenubar: true,
    xcodebuildBin: fakeXcodebuild,
    exec: (cmd, args) => {
      if (cmd === 'DevToolsSecurity') return { status: 0, stdout: 'Developer mode is currently disabled.\n', stderr: '' }
      return FAKE_HOST_EXEC(cmd, args)
    },
    reportOut: join(dir, 'out/env-error.json'),
    htmlOut: join(dir, 'out/env-error.html'),
    xcresultDir: join(dir, 'out/xcresults'),
    l4ArtifactsDir: join(dir, 'out/l4-artifacts'),
    quiet: true,
  })

  assert.equal(res.exitCode, 5)
  assert.equal(res.report.overallStatus, 'environment_error')
  assert.equal(res.report.canPassReleaseGate, false)
  assert.equal(res.report.environment.devToolsSecurityStatus, 'disabled')
  assert.equal(res.report.fallback.recommended, true)
  assert.equal(res.report.fallback.targetRunnerKind, 'dedicated-mac')
  assert.equal(res.report.fallback.personalMacPersistentRunnerRequired, false)
  assert.ok(res.report.artifacts.xcresultPaths.length >= 1)
})

test('run-l4-release-gate CLI validates flags, supports explicit local execution, and returns exact exit codes (0/1/2/5)', async t => {
  const help = spawnSync(process.execPath, [cliPath, '--help'], { encoding: 'utf8' })
  assert.equal(help.status, 0)
  assert.match(help.stdout, /--runner-kind/)
  assert.match(help.stdout, /--repeat/)
  assert.match(help.stdout, /--probe-menubar/)
  assert.match(help.stdout, /--include-p1/)

  const badRunner = spawnSync(process.execPath, [cliPath, '--runner-kind', 'personal-persistent'], { encoding: 'utf8' })
  assert.equal(badRunner.status, 2)

  const badRetries = spawnSync(process.execPath, [cliPath, '--max-ui-retries', '2'], { encoding: 'utf8' })
  assert.equal(badRetries.status, 2)

  const badRepeat = spawnSync(process.execPath, [cliPath, '--repeat', '0'], { encoding: 'utf8' })
  assert.equal(badRepeat.status, 2)

  // End-to-end CLI run with a P0 business assertion failure (never retried -> exit 1)
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-l4-cli-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const counterPath = join(dir, 'cli-attempts.json')
  const fakeXcodebuild = await createFullL4Workspace(dir, {
    includeP1Files: false,
    fakeXcodebuildBody: `
import { mkdirSync, appendFileSync, writeFileSync, readFileSync, existsSync } from 'node:fs'
import { dirname, join } from 'node:path'

const counterPath = ${JSON.stringify(counterPath)}
const counts = existsSync(counterPath) ? JSON.parse(readFileSync(counterPath, 'utf8')) : {}
const args = process.argv.slice(2)
const rbIdx = args.indexOf('-resultBundlePath')
if (rbIdx >= 0 && args[rbIdx + 1]) {
  mkdirSync(args[rbIdx + 1], { recursive: true })
  writeFileSync(args[rbIdx + 1] + '/Info.plist', '<plist/>')
}
const eventsPath = process.env.TEST_RUNNER_AGENTDECK_L4_EVENTS_PATH || process.env.AGENTDECK_L4_EVENTS_PATH
const artifactsDir = process.env.TEST_RUNNER_AGENTDECK_L4_ARTIFACTS_DIR || process.env.AGENTDECK_L4_ARTIFACTS_DIR
mkdirSync(dirname(eventsPath), { recursive: true })
mkdirSync(join(artifactsDir, 'screenshots'), { recursive: true })

const selected = args.filter(a => a.startsWith('-only-testing:')).map(a => a.slice('-only-testing:'.length))
let anyFailed = false
for (const ident of selected) {
  counts[ident] = (counts[ident] || 0) + 1
  const [, container, name] = ident.split('/')
  const shot = join(artifactsDir, 'screenshots', container + '.png')
  writeFileSync(shot, Buffer.from([0x89, 0x50, 0x4e, 0x47]))
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_start', timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
  }) + '\\n')
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_screenshot', timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
    step: 'window-capture', path: shot, scope: 'test_window_only',
  }) + '\\n')
  if (container === 'SettingsModifyRestartUITests') {
    anyFailed = true
    const issue = {
      type: 'case_issue', timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
      issueType: 'assertionFailure', isFailure: true,
      compactDescription: '[step: verify-persisted-setting-after-restart] XCTAssertEqual failed: ("2") is not equal to ("1")',
    }
    appendFileSync(eventsPath, JSON.stringify(issue) + '\\n')
    appendFileSync(eventsPath, JSON.stringify({
      type: 'case_finish', timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
      outcome: 'failed', durationMs: 140, issues: [issue],
    }) + '\\n')
  } else {
    appendFileSync(eventsPath, JSON.stringify({
      type: 'case_finish', timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
      outcome: 'passed', durationMs: 100,
    }) + '\\n')
  }
}
writeFileSync(counterPath, JSON.stringify(counts, null, 2))
process.exit(anyFailed ? 1 : 0)
`,
  })

  const reportOut = join(dir, 'cli-out/gate.json')
  const htmlOut = join(dir, 'cli-out/gate.html')
  const run = spawnSync(
    process.execPath,
    [
      cliPath,
      '--cwd', dir,
      '--runner-kind', 'local',
      '--repeat', '1',
      '--no-probe-menubar',
      '--xcodebuild-bin', fakeXcodebuild,
      '--report-out', reportOut,
      '--html-out', htmlOut,
      '--xcresult-dir', join(dir, 'cli-out/xcresults'),
      '--l4-artifacts-dir', join(dir, 'cli-out/artifacts'),
      '--json',
      '--quiet',
    ],
    { encoding: 'utf8' },
  )

  assert.equal(run.status, 1)
  const parsed = JSON.parse(run.stdout)
  assert.equal(parsed.overallStatus, 'failed')
  assert.equal(parsed.canPassReleaseGate, false)
  assert.equal(parsed.failures.length, 1)
  assert.equal(parsed.failures[0].step, 'verify-persisted-setting-after-restart')
  assert.equal(parsed.failures[0].expected, '1')
  assert.equal(parsed.failures[0].actual, '2')
  assert.equal(parsed.flakyCases.length, 0)
  assert.equal(parsed.environmentErrors.length, 0)

  const counts = JSON.parse(await readFile(counterPath, 'utf8'))
  const settingsId = 'AgentDeckUITests/SettingsModifyRestartUITests/testSettingsSearchModifyAndPersistAcrossRestart'
  assert.equal(counts[settingsId], 1, 'Business assertion failure must NEVER be retried')

  // Verify CLI exit code 0 (all 3 P0 pass) and exit code 5 (environment_error)
  const passXcodebuild = await createFullL4Workspace(dir, {
    includeP1Files: false,
    fakeXcodebuildBody: `
import { mkdirSync, appendFileSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
const args = process.argv.slice(2)
const rbIdx = args.indexOf('-resultBundlePath')
if (rbIdx >= 0 && args[rbIdx + 1]) {
  mkdirSync(args[rbIdx + 1], { recursive: true })
  writeFileSync(args[rbIdx + 1] + '/Info.plist', '<plist/>')
}
const eventsPath = process.env.TEST_RUNNER_AGENTDECK_L4_EVENTS_PATH || process.env.AGENTDECK_L4_EVENTS_PATH
const artifactsDir = process.env.TEST_RUNNER_AGENTDECK_L4_ARTIFACTS_DIR || process.env.AGENTDECK_L4_ARTIFACTS_DIR
mkdirSync(dirname(eventsPath), { recursive: true })
mkdirSync(join(artifactsDir, 'screenshots'), { recursive: true })
for (const ident of args.filter(a => a.startsWith('-only-testing:')).map(a => a.slice('-only-testing:'.length))) {
  const [, container, name] = ident.split('/')
  const shot = join(artifactsDir, 'screenshots', container + '.png')
  writeFileSync(shot, Buffer.from([0x89, 0x50, 0x4e, 0x47]))
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_start', timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
  }) + '\\n')
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_screenshot', timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
    step: 'window-capture', path: shot, scope: 'test_window_only',
  }) + '\\n')
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_finish', timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests', target: 'AgentDeckUITests', container, name, xcuitestIdentifier: ident,
    outcome: 'passed', durationMs: 80,
  }) + '\\n')
}
process.exit(0)
`,
  })
  const passRun = spawnSync(
    process.execPath,
    [
      cliPath,
      '--cwd', dir,
      '--runner-kind', 'local',
      '--repeat', '1',
      '--no-probe-menubar',
      '--xcodebuild-bin', passXcodebuild,
      '--report-out', join(dir, 'cli-pass/gate.json'),
      '--html-out', join(dir, 'cli-pass/gate.html'),
      '--xcresult-dir', join(dir, 'cli-pass/xcresults'),
      '--l4-artifacts-dir', join(dir, 'cli-pass/artifacts'),
      '--json',
      '--quiet',
    ],
    { encoding: 'utf8' },
  )
  assert.equal(passRun.status, 0)
  const passParsed = JSON.parse(passRun.stdout)
  assert.equal(passParsed.canPassReleaseGate, true)
  assert.equal(passParsed.overallStatus, 'passed')
  assert.equal(passParsed.isolation.appBundleId, 'com.agentdeck.testapp')
  assert.equal(passParsed.isolation.disallowRealModels, true)

  const envErrXcodebuild = await createFullL4Workspace(dir, {
    includeP1Files: false,
    fakeXcodebuildBody: `
process.stderr.write('Failed to initialize for UI testing: Automation Mode is disabled\\n')
process.exit(65)
`,
  })
  const envErrRun = spawnSync(
    process.execPath,
    [
      cliPath,
      '--cwd', dir,
      '--runner-kind', 'github-hosted',
      '--repeat', '1',
      '--no-probe-menubar',
      '--xcodebuild-bin', envErrXcodebuild,
      '--report-out', join(dir, 'cli-env/gate.json'),
      '--html-out', join(dir, 'cli-env/gate.html'),
      '--xcresult-dir', join(dir, 'cli-env/xcresults'),
      '--l4-artifacts-dir', join(dir, 'cli-env/artifacts'),
      '--json',
      '--quiet',
    ],
    { encoding: 'utf8' },
  )
  assert.equal(envErrRun.status, 5)
  const envErrParsed = JSON.parse(envErrRun.stdout)
  assert.equal(envErrParsed.canPassReleaseGate, false)
  assert.equal(envErrParsed.overallStatus, 'environment_error')
  assert.equal(envErrParsed.fallback.recommended, true)
  assert.equal(envErrParsed.fallback.targetRunnerKind, 'dedicated-mac')
})

test('.github/workflows/l4-ui-automation.yml defines reusable GitHub-hosted macos-15 L4 gate with dedicated-mac fallback, isolation, and artifact uploads', async () => {
  const yml = await readFile(workflowPath, 'utf8')

  // Reusable workflow_call + manual workflow_dispatch
  assert.match(yml, /^\s*workflow_call:/m)
  assert.match(yml, /^\s*workflow_dispatch:/m)

  // Default GitHub-hosted macos-26 with clean dedicated-mac fallback (no persistent personal Mac runner required)
  assert.match(yml, /macos-26/)
  assert.match(yml, /github-hosted/)
  assert.match(yml, /dedicated-mac/)
  assert.match(yml, /dedicated_mac_labels/)
  assert.match(yml, /runs-on:\s*\$\{\{/)

  // Reusable outputs so release workflow only passes when core L4 P0 actually passed
  assert.match(yml, /can_pass_release_gate:/)
  assert.match(yml, /overall_status:/)
  assert.match(yml, /runner_kind:/)
  assert.match(yml, /report_artifact_name:/)

  // Strict model/personal-data isolation & single diagnostic UI timeout retry
  assert.match(yml, /AGENTDECK_DISALLOW_REAL_MODELS:\s*['"]?1['"]?/)
  assert.match(yml, /scripts\/testing\/run-l4-release-gate\.mjs/)
  assert.match(yml, /--max-ui-retries\s+1/)
  assert.match(yml, /all 3 required P0 workflows stable/)
  assert.doesNotMatch(yml, /all 4 (?:mandatory|required) P0/)

  // P1 probes configurable and NOT promoted to mandatory by default
  assert.match(yml, /probe_menubar:/)
  assert.match(yml, /include_p1:/)
  assert.match(yml, /include_p1:[\s\S]*?default:\s*false/)

  // Always uploads sanitized JSON/HTML reports, test-window screenshots, and .xcresult bundles
  assert.match(yml, /if:\s*always\(\)/)
  assert.match(yml, /actions\/upload-artifact@v4/)
  assert.match(yml, /\.build\/test-results\/l4-release-gate\.json/)
  assert.match(yml, /\.build\/test-results\/l4-release-gate\.html/)
  assert.match(yml, /\.build\/test-results\/l4-artifacts/)
  assert.match(yml, /\.build\/test-results\/xcresults/)

  // Enforces release gate after artifact upload so failures/flaky/env errors never pass silently
  assert.match(yml, /canPassReleaseGate/)
})
