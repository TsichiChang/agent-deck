import assert from 'node:assert/strict'
import { chmod, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { spawnSync } from 'node:child_process'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { runUnifiedTests } from '../../scripts/testing/runner.mjs'
import { buildManifest } from '../../scripts/testing/inventory.mjs'
import { parseXcresultTestResults, runL4Suite } from '../../scripts/testing/l4-runner.mjs'
import { reconcileRun } from '../../scripts/testing/reconcile.mjs'

const cliPath = fileURLToPath(new URL('../../scripts/testing/test-cli.mjs', import.meta.url))

async function createMinimalL4Fixture(dir, { fakeXcodebuildBody }) {
  await mkdir(join(dir, 'UITests/AgentDeckUITests.xcodeproj'), { recursive: true })
  await writeFile(join(dir, 'UITests/AgentDeckUITests.xcodeproj/project.pbxproj'), '// fake pbxproj\n', 'utf8')
  await mkdir(join(dir, 'UITests/AgentDeckUITests'), { recursive: true })
  await writeFile(join(dir, 'UITests/AgentDeckUITests/FirstLaunchOnboardingUITests.swift'), `import XCTest

final class FirstLaunchOnboardingUITests: XCTestCase {
    func testFirstLaunchSkipWelcomeAndPerformDashboardOperation() {
    }

    func testControlledTimeoutDiagnostic() {
    }

    func testBusinessAssertionFailure() {
    }
}
`, 'utf8')

  await mkdir(join(dir, 'Tests/FixtureNodeTests'), { recursive: true })
  await writeFile(join(dir, 'Tests/FixtureNodeTests/daily.test.mjs'), `
import assert from 'node:assert/strict'
import { test } from 'node:test'

test('daily node check', () => {
  assert.strictEqual(1, 1)
})
`, 'utf8')

  const fakeXcodebuild = join(dir, 'fake-xcodebuild.mjs')
  await writeFile(fakeXcodebuild, `#!/usr/bin/env node\n${fakeXcodebuildBody}\n`, 'utf8')
  await chmod(fakeXcodebuild, 0o755)
  return fakeXcodebuild
}

test('daily default selection never discovers or runs L4; --layer L4 runs only L4; --all-layers runs daily + L4', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-l4-layers-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const markerFile = join(dir, 'xcodebuild-invoked.txt')
  const fakeXcodebuild = await createMinimalL4Fixture(dir, {
    fakeXcodebuildBody: `
import { mkdirSync, appendFileSync, writeFileSync } from 'node:fs'
import { dirname } from 'node:path'
appendFileSync(${JSON.stringify(markerFile)}, process.argv.slice(2).join(' ') + '\\n')
const args = process.argv.slice(2)
const rbIdx = args.indexOf('-resultBundlePath')
if (rbIdx >= 0 && args[rbIdx + 1]) {
  mkdirSync(args[rbIdx + 1], { recursive: true })
  writeFileSync(args[rbIdx + 1] + '/Info.plist', '<plist/>')
}
const eventsPath = process.env.TEST_RUNNER_AGENTDECK_L4_EVENTS_PATH || process.env.AGENTDECK_L4_EVENTS_PATH
const cases = [
  'AgentDeckUITests/FirstLaunchOnboardingUITests/testFirstLaunchSkipWelcomeAndPerformDashboardOperation',
  'AgentDeckUITests/FirstLaunchOnboardingUITests/testControlledTimeoutDiagnostic',
  'AgentDeckUITests/FirstLaunchOnboardingUITests/testBusinessAssertionFailure',
]
const onlyIdx = args.findIndex(a => a.startsWith('-only-testing:'))
const selected = onlyIdx >= 0 ? [args[onlyIdx].slice('-only-testing:'.length)] : cases
mkdirSync(dirname(eventsPath), { recursive: true })
for (const ident of selected) {
  const [, container, name] = ident.split('/')
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_start',
    timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests',
    target: 'AgentDeckUITests',
    container,
    name,
    xcuitestIdentifier: ident,
  }) + '\\n')
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_finish',
    timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests',
    target: 'AgentDeckUITests',
    container,
    name,
    xcuitestIdentifier: ident,
    outcome: 'passed',
    durationMs: 120,
  }) + '\\n')
}
process.exit(0)
`,
  })

  // 1. Daily default manifest (node only to skip SwiftPM build) MUST NOT include L4
  const dailyManifest = await buildManifest({
    cwd: dir,
    suites: ['node'],
    nodeSuites: [{ id: 'node:fixture', target: 'Tests/FixtureNodeTests' }],
    commit: 'l4-test',
  })
  assert.equal(dailyManifest.status, 'ok')
  assert.equal(dailyManifest.suites.some(s => s.runner === 'xcuitest' || s.layer === 'L4'), false)

  // 2. Explicit --layer L4 runs ONLY L4 and passes
  const l4Result = await runUnifiedTests({
    cwd: dir,
    layers: ['L4'],
    nodeSuites: [{ id: 'node:fixture', target: 'Tests/FixtureNodeTests' }],
    xcodebuildBin: fakeXcodebuild,
    manifestOut: join(dir, 'out-l4/manifest.json'),
    runOut: join(dir, 'out-l4/run-summary.json'),
    htmlOut: join(dir, 'out-l4/report.html'),
    xcresultDir: join(dir, 'out-l4/xcresults'),
    l4ArtifactsDir: join(dir, 'out-l4/l4-artifacts'),
    quiet: true,
    commit: 'l4-only',
  })
  assert.equal(l4Result.exitCode, 0)
  assert.equal(l4Result.report.overallStatus, 'passed')
  assert.equal(l4Result.report.suites.length, 1)
  assert.equal(l4Result.report.suites[0].id, 'xcuitest:AgentDeckUITests')
  assert.equal(l4Result.report.suites[0].layer, 'L4')
  assert.ok(l4Result.report.suites[0].xcresultPath, 'L4 suite must retain xcresultPath')
  assert.ok(l4Result.report.artifacts.xcresultPaths.length >= 1, 'report.artifacts must include xcresultPaths')

  // 3. Explicit --all-layers with node suite includes BOTH daily node suite and L4
  const allResult = await runUnifiedTests({
    cwd: dir,
    suites: ['node'],
    allLayers: true,
    nodeSuites: [{ id: 'node:fixture', target: 'Tests/FixtureNodeTests' }],
    xcodebuildBin: fakeXcodebuild,
    manifestOut: join(dir, 'out-all/manifest.json'),
    runOut: join(dir, 'out-all/run-summary.json'),
    htmlOut: join(dir, 'out-all/report.html'),
    xcresultDir: join(dir, 'out-all/xcresults'),
    l4ArtifactsDir: join(dir, 'out-all/l4-artifacts'),
    quiet: true,
    commit: 'all-layers',
  })
  assert.equal(allResult.exitCode, 0)
  assert.deepEqual(
    allResult.report.suites.map(s => s.id).sort(),
    ['node:fixture', 'xcuitest:AgentDeckUITests'],
  )
})

test('L4 controlled UI timeout retries once -> flaky (never passed); business assertion fails without retry; report is sanitized with screenshot + xcresult', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-l4-retry-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const attemptCounterFile = join(dir, 'attempts.json')
  const fakeXcodebuild = await createMinimalL4Fixture(dir, {
    fakeXcodebuildBody: `
import { mkdirSync, appendFileSync, writeFileSync, readFileSync, existsSync } from 'node:fs'
import { dirname, join } from 'node:path'

const counterPath = ${JSON.stringify(attemptCounterFile)}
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

const cases = [
  'AgentDeckUITests/FirstLaunchOnboardingUITests/testFirstLaunchSkipWelcomeAndPerformDashboardOperation',
  'AgentDeckUITests/FirstLaunchOnboardingUITests/testControlledTimeoutDiagnostic',
  'AgentDeckUITests/FirstLaunchOnboardingUITests/testBusinessAssertionFailure',
]
const onlyIdx = args.findIndex(a => a.startsWith('-only-testing:'))
const selected = onlyIdx >= 0 ? [args[onlyIdx].slice('-only-testing:'.length)] : cases

let anyFailed = false
for (const ident of selected) {
  counts[ident] = (counts[ident] || 0) + 1
  const attempt = counts[ident]
  const [, container, name] = ident.split('/')
  const shotPath = join(artifactsDir, 'screenshots', name + '-attempt-' + attempt + '.png')
  writeFileSync(shotPath, Buffer.from([0x89, 0x50, 0x4e, 0x47]))

  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_start',
    timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests',
    target: 'AgentDeckUITests',
    container,
    name,
    xcuitestIdentifier: ident,
  }) + '\\n')

  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_screenshot',
    timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests',
    target: 'AgentDeckUITests',
    container,
    name,
    xcuitestIdentifier: ident,
    step: 'window-capture',
    path: shotPath,
    scope: 'test_window_only',
  }) + '\\n')

  if (name === 'testControlledTimeoutDiagnostic' && attempt === 1) {
    anyFailed = true
    const issue = {
      type: 'case_issue',
      timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests',
      target: 'AgentDeckUITests',
      container,
      name,
      xcuitestIdentifier: ident,
      issueType: 'uiTimeout',
      isFailure: true,
      compactDescription: '[scenario: first-launch-timeout] [step: wait-dashboard] UI_TIMEOUT: Timed out waiting for dashboard toolbar for /Users/secret-tester/private token=ghp_1234567890abcdefghijklmno',
      expected: 'dashboard.toolbar.appearanceButton exists within 5s',
      actual: 'element did not appear within 5s',
    }
    appendFileSync(eventsPath, JSON.stringify(issue) + '\\n')
    appendFileSync(eventsPath, JSON.stringify({
      type: 'case_finish',
      timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests',
      target: 'AgentDeckUITests',
      container,
      name,
      xcuitestIdentifier: ident,
      outcome: 'failed',
      durationMs: 500,
      issues: [issue],
    }) + '\\n')
  } else if (name === 'testBusinessAssertionFailure') {
    anyFailed = true
    const issue = {
      type: 'case_issue',
      timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests',
      target: 'AgentDeckUITests',
      container,
      name,
      xcuitestIdentifier: ident,
      issueType: 'assertionFailure',
      isFailure: true,
      compactDescription: '[scenario: first-launch-assert] [step: verify-appearance-label] XCTAssertEqual failed: ("浅色") is not equal to ("深色") in /Users/secret-tester/work',
    }
    appendFileSync(eventsPath, JSON.stringify(issue) + '\\n')
    appendFileSync(eventsPath, JSON.stringify({
      type: 'case_finish',
      timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests',
      target: 'AgentDeckUITests',
      container,
      name,
      xcuitestIdentifier: ident,
      outcome: 'failed',
      durationMs: 200,
      issues: [issue],
    }) + '\\n')
  } else {
    appendFileSync(eventsPath, JSON.stringify({
      type: 'case_finish',
      timestamp: new Date().toISOString(),
      suite: 'xcuitest:AgentDeckUITests',
      target: 'AgentDeckUITests',
      container,
      name,
      xcuitestIdentifier: ident,
      outcome: 'passed',
      durationMs: 180,
    }) + '\\n')
  }
}

writeFileSync(counterPath, JSON.stringify(counts, null, 2))
process.exit(anyFailed ? 1 : 0)
`,
  })

  const jsonOut = join(dir, 'out/run-summary.json')
  const htmlOut = join(dir, 'out/report.html')
  const result = await runUnifiedTests({
    cwd: dir,
    layers: ['L4'],
    xcodebuildBin: fakeXcodebuild,
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: jsonOut,
    htmlOut,
    xcresultDir: join(dir, 'out/xcresults'),
    l4ArtifactsDir: join(dir, 'out/l4-artifacts'),
    maxUiRetries: 1,
    quiet: true,
    commit: 'l4-retry-check',
  })

  assert.equal(result.exitCode, 1)
  const report = JSON.parse(await readFile(jsonOut, 'utf8'))
  const html = await readFile(htmlOut, 'utf8')
  const counts = JSON.parse(await readFile(attemptCounterFile, 'utf8'))

  const passedCase = report.cases.find(c => c.name === 'testFirstLaunchSkipWelcomeAndPerformDashboardOperation')
  const timeoutCase = report.cases.find(c => c.name === 'testControlledTimeoutDiagnostic')
  const assertCase = report.cases.find(c => c.name === 'testBusinessAssertionFailure')

  assert.equal(passedCase.status, 'passed')
  assert.equal(counts[passedCase.xcuitestIdentifier], 1)

  // Timeout retried ONCE -> marked FLAKY (NEVER passed!)
  assert.equal(timeoutCase.status, 'flaky')
  assert.equal(counts[timeoutCase.xcuitestIdentifier], 2)
  assert.equal(timeoutCase.attempts.length, 2)
  assert.equal(timeoutCase.step, 'wait-dashboard')
  assert.ok(timeoutCase.expected.includes('dashboard.toolbar.appearanceButton'))
  assert.ok(timeoutCase.actual.includes('did not appear'))
  assert.ok(timeoutCase.xcresultPath, 'timeout case must retain xcresultPath')
  assert.ok(Array.isArray(timeoutCase.screenshots) && timeoutCase.screenshots.length >= 1)
  assert.ok(timeoutCase.reproduceCommand.includes('--layer L4'))

  // Business assertion NEVER retried -> remains FAILED!
  assert.equal(assertCase.status, 'failed')
  assert.equal(counts[assertCase.xcuitestIdentifier], 1)
  assert.equal(assertCase.attempts.length, 1)
  assert.equal(assertCase.step, 'verify-appearance-label')
  assert.equal(assertCase.expected, '深色')
  assert.equal(assertCase.actual, '浅色')
  assert.ok(assertCase.xcresultPath)
  assert.ok(assertCase.screenshots.length >= 1)

  // Sanitization: ZERO personal paths or secrets in JSON or HTML!
  const rawJson = await readFile(jsonOut, 'utf8')
  assert.equal(rawJson.includes('/Users/secret-tester'), false)
  assert.equal(rawJson.includes('ghp_1234567890abcdefghijklmno'), false)
  assert.equal(html.includes('/Users/secret-tester'), false)
  assert.equal(html.includes('ghp_1234567890abcdefghijklmno'), false)
  assert.ok(html.includes('xcresult'), 'HTML report should display xcresult bundle reference')
  assert.ok(html.includes('testControlledTimeoutDiagnostic-attempt-1.png'), 'HTML report should reference test-window screenshot')
})

test('CLI --help documents --layer L4 and --all-layers and rejects invalid layer names', () => {
  const help = spawnSync(process.execPath, [cliPath, '--help'], { encoding: 'utf8' })
  assert.equal(help.status, 0)
  assert.match(help.stdout, /--layer/)
  assert.match(help.stdout, /--all-layers/)

  const bad = spawnSync(process.execPath, [cliPath, '--layer', 'L99'], { encoding: 'utf8' })
  assert.equal(bad.status, 2)
})

test('L4 runner classifies macOS UI Testing Automation Mode / LocalAuthentication block as environment_error (exit 5)', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-l4-enverr-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const fakeXcodebuild = await createMinimalL4Fixture(dir, {
    fakeXcodebuildBody: `
import { mkdirSync, writeFileSync } from 'node:fs'
const args = process.argv.slice(2)
const rbIdx = args.indexOf('-resultBundlePath')
if (rbIdx >= 0 && args[rbIdx + 1]) {
  mkdirSync(args[rbIdx + 1], { recursive: true })
  writeFileSync(args[rbIdx + 1] + '/Info.plist', '<plist/>')
}
process.stderr.write('Failed to initialize for UI testing: Error Domain=com.apple.LocalAuthentication Code=-4 "System authentication is running."\\n')
process.exit(65)
`,
  })

  const result = await runUnifiedTests({
    cwd: dir,
    layers: ['L4'],
    xcodebuildBin: fakeXcodebuild,
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: join(dir, 'out/run-summary.json'),
    htmlOut: join(dir, 'out/report.html'),
    xcresultDir: join(dir, 'out/xcresults'),
    l4ArtifactsDir: join(dir, 'out/l4-artifacts'),
    quiet: true,
    commit: 'l4-enverr',
  })

  assert.equal(result.exitCode, 5)
  assert.equal(result.report.overallStatus, 'environment_error')
  assert.equal(result.report.suites[0].status, 'environment_error')
  assert.match(result.report.suites[0].reason, /Automation Mode|UI testing/i)
  assert.ok(result.report.suites[0].xcresultPath)
})

test('L4 runner forwards -only-testing for ONLY selected cases when run with --layer L4 --scenario (without --filter)', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-l4-scenario-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const capturedArgsFile = join(dir, 'captured-xcodebuild-args.json')
  const fakeXcodebuild = await createMinimalL4Fixture(dir, {
    fakeXcodebuildBody: `
import { mkdirSync, appendFileSync, writeFileSync } from 'node:fs'
import { dirname } from 'node:path'
const args = process.argv.slice(2)
writeFileSync(${JSON.stringify(capturedArgsFile)}, JSON.stringify(args, null, 2))
const rbIdx = args.indexOf('-resultBundlePath')
if (rbIdx >= 0 && args[rbIdx + 1]) {
  mkdirSync(args[rbIdx + 1], { recursive: true })
  writeFileSync(args[rbIdx + 1] + '/Info.plist', '<plist/>')
}
const eventsPath = process.env.TEST_RUNNER_AGENTDECK_L4_EVENTS_PATH || process.env.AGENTDECK_L4_EVENTS_PATH
const allCases = [
  'AgentDeckUITests/FirstLaunchOnboardingUITests/testFirstLaunchSkipWelcomeAndPerformDashboardOperation',
  'AgentDeckUITests/FirstLaunchOnboardingUITests/testControlledTimeoutDiagnostic',
  'AgentDeckUITests/FirstLaunchOnboardingUITests/testBusinessAssertionFailure',
]
const onlyTesting = args.filter(a => a.startsWith('-only-testing:')).map(a => a.slice('-only-testing:'.length))
const selected = onlyTesting.length > 0 ? onlyTesting : allCases
mkdirSync(dirname(eventsPath), { recursive: true })
for (const ident of selected) {
  const [, container, name] = ident.split('/')
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_start',
    timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests',
    target: 'AgentDeckUITests',
    container,
    name,
    xcuitestIdentifier: ident,
  }) + '\\n')
  appendFileSync(eventsPath, JSON.stringify({
    type: 'case_finish',
    timestamp: new Date().toISOString(),
    suite: 'xcuitest:AgentDeckUITests',
    target: 'AgentDeckUITests',
    container,
    name,
    xcuitestIdentifier: ident,
    outcome: 'passed',
    durationMs: 40,
  }) + '\\n')
}
process.exit(0)
`,
  })

  const result = await runUnifiedTests({
    cwd: dir,
    layers: ['L4'],
    scenario: 'first-launch-skip-welcome',
    xcodebuildBin: fakeXcodebuild,
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: join(dir, 'out/run-summary.json'),
    htmlOut: join(dir, 'out/report.html'),
    xcresultDir: join(dir, 'out/xcresults'),
    l4ArtifactsDir: join(dir, 'out/l4-artifacts'),
    quiet: true,
    commit: 'l4-scenario-only',
  })

  assert.equal(result.exitCode, 0)
  assert.equal(result.report.cases.length, 1)
  const capturedArgs = JSON.parse(await readFile(capturedArgsFile, 'utf8'))
  const onlyTestingArgs = capturedArgs.filter(a => a.startsWith('-only-testing:'))
  assert.deepEqual(onlyTestingArgs, [
    '-only-testing:AgentDeckUITests/FirstLaunchOnboardingUITests/testFirstLaunchSkipWelcomeAndPerformDashboardOperation',
  ])
})

test('parseXcresultTestResults converts xcresulttool test-results JSON into L4 case events with accurate outcomes and failure types', () => {
  const sampleXcresultJson = {
    testNodes: [
      {
        name: 'AgentDeckUITests',
        nodeType: 'Test Plan',
        result: 'Failed',
        children: [
          {
            name: 'AgentDeckUITests',
            nodeType: 'UI test bundle',
            result: 'Failed',
            children: [
              {
                name: 'FirstLaunchOnboardingUITests',
                nodeType: 'Test Suite',
                result: 'Passed',
                children: [
                  {
                    name: 'testFirstLaunchSkipWelcomeAndPerformDashboardOperation()',
                    nodeIdentifier: 'FirstLaunchOnboardingUITests/testFirstLaunchSkipWelcomeAndPerformDashboardOperation()',
                    nodeType: 'Test Case',
                    result: 'Passed',
                    durationInSeconds: 12.345,
                  },
                ],
              },
              {
                name: 'QuickSwitcherKeyboardUITests',
                nodeType: 'Test Suite',
                result: 'Failed',
                children: [
                  {
                    name: 'testQuickSwitcherKeyboardFilterArrowSelectFailThenRetryClearsOnlyTargetTurn()',
                    nodeIdentifier: 'QuickSwitcherKeyboardUITests/testQuickSwitcherKeyboardFilterArrowSelectFailThenRetryClearsOnlyTargetTurn()',
                    nodeType: 'Test Case',
                    result: 'Failed',
                    durationInSeconds: 24.2,
                    children: [
                      {
                        name: 'failed - [scenario: quick-switcher-keyboard-fail-then-retry] [step: wait-quickswitcher-panel-open] UI_TIMEOUT: Timed out waiting 10.0s.',
                        nodeType: 'Failure Message',
                        sourceLocation: {
                          filePath: '/repo/UITests/AgentDeckUITests/QuickSwitcherKeyboardUITests.swift',
                          lineNumber: 194,
                        },
                      },
                    ],
                  },
                ],
              },
              {
                name: 'SettingsModifyRestartUITests',
                nodeType: 'Test Suite',
                result: 'Failed',
                children: [
                  {
                    name: 'testSettingsSearchModifyAndPersistAcrossRestart()',
                    nodeIdentifier: 'SettingsModifyRestartUITests/testSettingsSearchModifyAndPersistAcrossRestart()',
                    nodeType: 'Test Case',
                    result: 'Failed',
                    durationInSeconds: 5.5,
                    children: [
                      {
                        name: 'XCTAssertEqual failed: ("false") is not equal to ("true")',
                        nodeType: 'Failure Message',
                        sourceLocation: {
                          filePath: '/repo/UITests/AgentDeckUITests/SettingsModifyRestartUITests.swift',
                          lineNumber: 120,
                        },
                      },
                    ],
                  },
                ],
              },
            ],
          },
        ],
      },
    ],
  }

  const events = parseXcresultTestResults(sampleXcresultJson)
  const finishes = events.filter(e => e.type === 'case_finish')
  assert.equal(finishes.length, 3)

  const passed = finishes.find(e => e.name === 'testFirstLaunchSkipWelcomeAndPerformDashboardOperation')
  assert.equal(passed.outcome, 'passed')
  assert.equal(passed.durationMs, 12345)
  assert.equal(
    passed.xcuitestIdentifier,
    'AgentDeckUITests/FirstLaunchOnboardingUITests/testFirstLaunchSkipWelcomeAndPerformDashboardOperation',
  )

  const uiTimeout = finishes.find(e => e.name === 'testQuickSwitcherKeyboardFilterArrowSelectFailThenRetryClearsOnlyTargetTurn')
  assert.equal(uiTimeout.outcome, 'failed')
  assert.equal(uiTimeout.issues.length, 1)
  assert.equal(uiTimeout.issues[0].issueType, 'uiTimeout')
  assert.equal(uiTimeout.issues[0].line, 194)

  const assertion = finishes.find(e => e.name === 'testSettingsSearchModifyAndPersistAcrossRestart')
  assert.equal(assertion.outcome, 'failed')
  assert.equal(assertion.issues[0].issueType, 'assertionFailure')
})

test('runL4Suite falls back to xcresulttool when macOS xcodebuild strips NDJSON event env vars and preserves passed/flaky/failed outcomes', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-l4-xcresult-fallback-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const fakeXcodebuild = await createMinimalL4Fixture(dir, {
    // Deliberately does NOT write to eventsPath (simulating macOS xcodebuild stripping TEST_RUNNER_* env vars).
    fakeXcodebuildBody: `
import { mkdirSync, writeFileSync } from 'node:fs'
const args = process.argv.slice(2)
const rbIdx = args.indexOf('-resultBundlePath')
const rbPath = rbIdx >= 0 ? args[rbIdx + 1] : null
const onlyTesting = args.filter(a => a.startsWith('-only-testing:')).map(a => a.slice('-only-testing:'.length))
if (rbPath) {
  mkdirSync(rbPath, { recursive: true })
  writeFileSync(rbPath + '/Info.plist', '<plist/>')
  const isRetry = onlyTesting.length === 1 && onlyTesting[0].endsWith('testControlledTimeoutDiagnostic')
  const payload = isRetry
    ? {
        testNodes: [{
          name: 'AgentDeckUITests',
          nodeType: 'UI test bundle',
          children: [{
            name: 'FirstLaunchOnboardingUITests',
            nodeType: 'Test Suite',
            children: [{
              name: 'testControlledTimeoutDiagnostic()',
              nodeIdentifier: 'FirstLaunchOnboardingUITests/testControlledTimeoutDiagnostic()',
              nodeType: 'Test Case',
              result: 'Passed',
              durationInSeconds: 1.5,
            }],
          }],
        }],
      }
    : {
        testNodes: [{
          name: 'AgentDeckUITests',
          nodeType: 'UI test bundle',
          children: [{
            name: 'FirstLaunchOnboardingUITests',
            nodeType: 'Test Suite',
            children: [
              {
                name: 'testFirstLaunchSkipWelcomeAndPerformDashboardOperation()',
                nodeIdentifier: 'FirstLaunchOnboardingUITests/testFirstLaunchSkipWelcomeAndPerformDashboardOperation()',
                nodeType: 'Test Case',
                result: 'Passed',
                durationInSeconds: 2.0,
              },
              {
                name: 'testControlledTimeoutDiagnostic()',
                nodeIdentifier: 'FirstLaunchOnboardingUITests/testControlledTimeoutDiagnostic()',
                nodeType: 'Test Case',
                result: 'Failed',
                durationInSeconds: 10.0,
                children: [{
                  name: 'failed - [scenario: timeout-test] [step: wait-panel] UI_TIMEOUT: Timed out waiting 10.0s.',
                  nodeType: 'Failure Message',
                }],
              },
              {
                name: 'testBusinessAssertionFailure()',
                nodeIdentifier: 'FirstLaunchOnboardingUITests/testBusinessAssertionFailure()',
                nodeType: 'Test Case',
                result: 'Failed',
                durationInSeconds: 0.4,
                children: [{
                  name: 'XCTAssertEqual failed: ("A") is not equal to ("B")',
                  nodeType: 'Failure Message',
                }],
              },
            ],
          }],
        }],
      }
  writeFileSync(rbPath + '/mock-tests.json', JSON.stringify(payload))
  process.exit(isRetry ? 0 : 65)
}
process.exit(65)
`,
  })

  const fakeXcrun = join(dir, 'fake-xcrun.mjs')
  await writeFile(fakeXcrun, `#!/usr/bin/env node
import { readFileSync } from 'node:fs'
const args = process.argv.slice(2)
const pathIdx = args.indexOf('--path')
const rbPath = pathIdx >= 0 ? args[pathIdx + 1] : null
if (args[0] === 'xcresulttool' && args[1] === 'get' && args[2] === 'test-results' && args[3] === 'tests' && rbPath) {
  process.stdout.write(readFileSync(rbPath + '/mock-tests.json', 'utf8'))
  process.exit(0)
}
process.exit(1)
`, 'utf8')
  await chmod(fakeXcrun, 0o755)

  const manifest = await buildManifest({
    cwd: dir,
    layers: ['L4'],
    includeL4: true,
    nodeSuites: [],
    commit: 'l4-xcresult-fallback',
  })
  const l4Suite = manifest.suites.find(s => s.runner === 'xcuitest')
  assert.ok(l4Suite)

  const eventsDir = join(dir, 'events')
  await mkdir(eventsDir, { recursive: true })
  const suiteExec = await runL4Suite({
    suite: l4Suite,
    manifest,
    cwd: dir,
    xcodebuildBin: fakeXcodebuild,
    xcrunBin: fakeXcrun,
    quiet: true,
    maxUiRetries: 1,
    xcresultDir: join(dir, 'xcresults'),
    l4ArtifactsDir: join(dir, 'l4-artifacts'),
    derivedDataDir: join(dir, 'derived'),
    eventsDir,
  })

  const report = reconcileRun({ manifest, suiteExecutions: [suiteExec] })
  const byName = new Map(report.cases.map(c => [c.name, c]))
  assert.equal(byName.get('testFirstLaunchSkipWelcomeAndPerformDashboardOperation')?.status, 'passed')
  assert.equal(byName.get('testControlledTimeoutDiagnostic')?.status, 'flaky')
  assert.equal(byName.get('testBusinessAssertionFailure')?.status, 'failed')
  assert.equal(byName.get('testBusinessAssertionFailure')?.attempts?.[0]?.failureKind, 'assertion')
})
