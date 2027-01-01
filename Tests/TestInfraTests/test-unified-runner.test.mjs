import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { runUnifiedTests } from '../../scripts/testing/runner.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const cliPath = fileURLToPath(new URL('../../scripts/testing/test-cli.mjs', import.meta.url))
const hookDir = join(repoRoot, 'Tests/AgentDeckTestObserverHook')
const observerSwiftPath = join(repoRoot, 'Tests/AgentDeckTestSupport/XCTestEventObserver.swift')

async function createSwiftAndNodeFixture(dir, { swiftFails, nodeFails }) {
  await cp(hookDir, join(dir, 'Tests/AgentDeckTestObserverHook'), { recursive: true })
  await mkdir(join(dir, 'Tests/FixtureSwiftTests'), { recursive: true })
  await mkdir(join(dir, 'Tests/FixtureNodeTests'), { recursive: true })
  await cp(observerSwiftPath, join(dir, 'Tests/FixtureSwiftTests/XCTestEventObserver.swift'))

  await writeFile(join(dir, 'Package.swift'), `// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "UnifiedFixture",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "AgentDeckTestObserverHook",
            path: "Tests/AgentDeckTestObserverHook"
        ),
        .testTarget(
            name: "FixtureSwiftTests",
            dependencies: ["AgentDeckTestObserverHook"],
            path: "Tests/FixtureSwiftTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
`, 'utf8')

  await writeFile(join(dir, 'Tests/FixtureSwiftTests/FixtureTests.swift'), `import XCTest

final class FixtureTests: XCTestCase {
    func testSwiftPass() {
        XCTAssertEqual(1, 1)
    }

    func testSwiftSkipWithReason() throws {
        throw XCTSkip("Optional screen fixture unavailable")
    }

    func testSwiftRuleCheck() {
        ${swiftFails ? 'XCTAssertEqual("broken", "expected-ok", "Deliberate Swift assertion failure")' : 'XCTAssertEqual("expected-ok", "expected-ok")'}
    }
}
`, 'utf8')

  await writeFile(join(dir, 'Tests/FixtureNodeTests/sample.test.mjs'), `
import assert from 'node:assert/strict'
import { test } from 'node:test'

for (const mode of ['web', 'desktop']) {
  test('DSH ' + mode + ' check', () => {
    assert.ok(mode)
  })
}

test('node rule check', () => {
  ${nodeFails ? "assert.strictEqual('node-actual', 'node-expected')" : "assert.strictEqual('ok', 'ok')"}
})
`, 'utf8')
}

test('Swift assertion failure still runs Node suite, writes consistent JSON & HTML reports, and exits non-zero', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-unified-swiftfail-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  await createSwiftAndNodeFixture(dir, { swiftFails: true, nodeFails: false })

  const manifestOut = join(dir, 'out/manifest.json')
  const jsonOut = join(dir, 'out/run-summary.json')
  const htmlOut = join(dir, 'out/report.html')

  const result = await runUnifiedTests({
    cwd: dir,
    suites: ['all'],
    nodeSuites: [{ id: 'node:fixture', target: 'Tests/FixtureNodeTests' }],
    manifestOut,
    runOut: jsonOut,
    htmlOut,
    quiet: true,
    commit: 'fixture-swiftfail',
  })

  assert.notEqual(result.exitCode, 0)
  const report = JSON.parse(await readFile(jsonOut, 'utf8'))
  const html = await readFile(htmlOut, 'utf8')

  // Swift ran and recorded pass + skip + fail; Node ALSO ran and passed all 3 cases (including 2 parameterized)
  assert.equal(report.overallStatus, 'failed')
  assert.equal(report.summary.total, 6)
  assert.equal(report.summary.passed, 4) // 1 Swift pass + 3 Node passes
  assert.equal(report.summary.failed, 1) // 1 Swift assertion fail
  assert.equal(report.summary.skipped, 1) // 1 Swift XCTSkip (NOT counted as passed!)

  const nodeSuite = report.suites.find(s => s.id === 'node:fixture')
  assert.equal(nodeSuite.status, 'passed')
  assert.equal(nodeSuite.counts.passed, 3)

  const swiftFail = report.cases.find(c => c.name === 'testSwiftRuleCheck')
  assert.equal(swiftFail.status, 'failed')
  assert.equal(swiftFail.expected, 'expected-ok')
  assert.equal(swiftFail.actual, 'broken')
  assert.match(swiftFail.reproduceCommand, /\.\/test\.sh --suite swift:FixtureSwiftTests --filter/)

  const swiftSkip = report.cases.find(c => c.name === 'testSwiftSkipWithReason')
  assert.equal(swiftSkip.status, 'skipped')
  assert.match(swiftSkip.skipReason, /Optional screen fixture unavailable/)

  // HTML consistency with JSON
  assert.match(html, /data-overall-status="failed"/)
  assert.match(html, /data-total="6"/)
  assert.match(html, /data-passed="4"/)
  assert.match(html, /data-failed="1"/)
  assert.match(html, /data-skipped="1"/)
  assert.match(html, /Optional screen fixture unavailable/)
})

test('Reverse failure: Node assertion failure preserves passing Swift suite result and exits non-zero', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-unified-nodefail-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  await createSwiftAndNodeFixture(dir, { swiftFails: false, nodeFails: true })

  const jsonOut = join(dir, 'out/run-summary.json')
  const htmlOut = join(dir, 'out/report.html')

  const result = await runUnifiedTests({
    cwd: dir,
    suites: ['all'],
    nodeSuites: [{ id: 'node:fixture', target: 'Tests/FixtureNodeTests' }],
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: jsonOut,
    htmlOut,
    quiet: true,
    commit: 'fixture-nodefail',
  })

  assert.notEqual(result.exitCode, 0)
  const report = JSON.parse(await readFile(jsonOut, 'utf8'))

  const swiftSuite = report.suites.find(s => s.id === 'swift:FixtureSwiftTests')
  assert.equal(swiftSuite.status, 'passed')
  assert.equal(swiftSuite.counts.passed, 2)
  assert.equal(swiftSuite.counts.skipped, 1)

  const nodeSuite = report.suites.find(s => s.id === 'node:fixture')
  assert.equal(nodeSuite.status, 'failed')
  const failedNodeCase = report.cases.find(c => c.name === 'node rule check')
  assert.equal(failedNodeCase.status, 'failed')
  assert.equal(failedNodeCase.expected, 'node-expected')
  assert.equal(failedNodeCase.actual, 'node-actual')
})

test('UI wait timeout retries once and marks flaky (preserving both attempts), while assertion failure is NEVER retried or masked', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-unified-retry-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const uiCounterPath = join(dir, 'ui-count.txt')
  const assertCounterPath = join(dir, 'assert-count.txt')
  await writeFile(join(dir, 'retry.test.mjs'), `
import assert from 'node:assert/strict'
import { existsSync, readFileSync, writeFileSync } from 'node:fs'
import { test } from 'node:test'

function bump(path) {
  const n = existsSync(path) ? Number(readFileSync(path, 'utf8')) + 1 : 1
  writeFileSync(path, String(n), 'utf8')
  return n
}

test('ui wait timeout recovers on diagnostic retry', () => {
  const attempt = bump(${JSON.stringify(uiCounterPath)})
  if (attempt === 1) {
    throw new Error('UI wait timed out after 500ms waiting for QuickSwitcher panel')
  }
  assert.equal(attempt, 2)
})

test('business assertion failure must not retry', () => {
  bump(${JSON.stringify(assertCounterPath)})
  assert.strictEqual('wrong-state', 'expected-state')
})
`, 'utf8')

  const jsonOut = join(dir, 'out/run-summary.json')
  const htmlOut = join(dir, 'out/report.html')

  const result = await runUnifiedTests({
    cwd: dir,
    suites: ['node:retry'],
    nodeSuites: [{ id: 'node:retry', target: '.' }],
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: jsonOut,
    htmlOut,
    maxUiRetries: 1,
    quiet: true,
    commit: 'fixture-retry',
  })

  assert.notEqual(result.exitCode, 0)
  assert.equal(Number(await readFile(uiCounterPath, 'utf8')), 2, 'UI timeout case should run 1 diagnostic retry')
  assert.equal(Number(await readFile(assertCounterPath, 'utf8')), 1, 'Business assertion failure MUST NOT be retried')

  const report = JSON.parse(await readFile(jsonOut, 'utf8'))
  const flakyCase = report.cases.find(c => c.name === 'ui wait timeout recovers on diagnostic retry')
  assert.equal(flakyCase.status, 'flaky')
  assert.equal(flakyCase.attempts.length, 2)
  assert.equal(flakyCase.attempts[0].status, 'failed')
  assert.equal(flakyCase.attempts[0].failureKind, 'ui_timeout')
  assert.equal(flakyCase.attempts[1].status, 'passed')

  const assertCase = report.cases.find(c => c.name === 'business assertion failure must not retry')
  assert.equal(assertCase.status, 'failed')
  assert.equal(assertCase.attempts.length, 1)
  assert.equal(assertCase.attempts[0].failureKind, 'assertion')

  assert.equal(report.summary.passed, 0)
  assert.equal(report.summary.flaky, 1)
  assert.equal(report.summary.failed, 1)

  const html = await readFile(htmlOut, 'utf8')
  assert.match(html, /data-flaky="1"/)
  assert.match(html, /Attempt #1/)
  assert.match(html, /Attempt #2/)
})

test('Abrupt crash in one Node suite records interrupted + not_started while independent second suite still runs, and redacts secrets from JSON & HTML', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-unified-crash-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  await mkdir(join(dir, 'suite-a'), { recursive: true })
  await mkdir(join(dir, 'suite-b'), { recursive: true })

  await writeFile(join(dir, 'suite-a/crash.test.mjs'), `
import { test } from 'node:test'

test('passes first', () => {})

test('aborts with sensitive output', () => {
  console.error('Reading /Users/secretperson/.codex/auth.json Authorization: Bearer live_secret_token_999')
  console.error('{"prompt":"super private user session prompt"}')
  process.exit(42)
})

test('unstarted trailing case', () => {})
`, 'utf8')

  await writeFile(join(dir, 'suite-b/ok.test.mjs'), `
import { test } from 'node:test'

test('independent suite passes', () => {})

test('environment prerequisite missing', () => {
  const err = new Error('AGENTDECK_ENV_ERROR: required runtime binary missing')
  err.code = 'AGENTDECK_ENV_ERROR'
  throw err
})
`, 'utf8')

  const jsonOut = join(dir, 'out/run-summary.json')
  const htmlOut = join(dir, 'out/report.html')

  const res = spawnSync(
    process.execPath,
    [
      cliPath,
      '--cwd', dir,
      '--suite', 'node:suite-a',
      '--suite', 'node:suite-b',
      '--node-suite', 'node:suite-a=suite-a',
      '--node-suite', 'node:suite-b=suite-b',
      '--manifest-out', join(dir, 'out/manifest.json'),
      '--run-out', jsonOut,
      '--html-out', htmlOut,
      '--quiet',
    ],
    { cwd: repoRoot, encoding: 'utf8' },
  )

  assert.notEqual(res.status, 0)
  const jsonRaw = await readFile(jsonOut, 'utf8')
  const htmlRaw = await readFile(htmlOut, 'utf8')
  const report = JSON.parse(jsonRaw)

  const byName = new Map(report.cases.map(c => [c.name, c]))
  assert.equal(byName.get('passes first').status, 'passed')
  assert.equal(byName.get('aborts with sensitive output').status, 'interrupted')
  assert.equal(byName.get('aborts with sensitive output').interruptionEvidence.missingFinishEvent, true)
  assert.equal(byName.get('unstarted trailing case').status, 'not_started')
  assert.equal(byName.get('independent suite passes').status, 'passed')
  assert.equal(byName.get('environment prerequisite missing').status, 'environment_error')

  // Public report sanitization in BOTH JSON and HTML
  for (const content of [jsonRaw, htmlRaw]) {
    assert.doesNotMatch(content, /\/Users\/secretperson/)
    assert.doesNotMatch(content, /live_secret_token_999/)
    assert.doesNotMatch(content, /super private user session prompt/)
  }
})

test('Missing Swift binary still executes independent Node suite and exits non-zero', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-unified-env-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  await writeFile(join(dir, 'ok.test.mjs'), `
import { test } from 'node:test'
test('node still runs when swift is missing', () => {})
`, 'utf8')

  const jsonOut = join(dir, 'out/run-summary.json')
  const htmlOut = join(dir, 'out/report.html')

  const result = await runUnifiedTests({
    cwd: dir,
    suites: ['all'],
    nodeSuites: [{ id: 'node:ok', target: '.' }],
    swiftBin: '/nonexistent/agentdeck-missing-swift',
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: jsonOut,
    htmlOut,
    quiet: true,
    commit: 'fixture-env',
  })

  assert.notEqual(result.exitCode, 0)
  const report = JSON.parse(await readFile(jsonOut, 'utf8'))
  const nodeSuite = report.suites.find(s => s.id === 'node:ok')
  assert.equal(nodeSuite.status, 'passed')
  assert.equal(nodeSuite.counts.passed, 1)
  const swiftSuite = report.suites.find(s => s.runner === 'swift')
  assert.ok(swiftSuite)
  assert.notEqual(swiftSuite.status, 'passed')
})

test('Emitted reproduceCommand executes cleanly and targets only the specific Swift or Node case', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-repro-cmd-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  // Generate report for a real Swift case and a real Node case in the repo
  const jsonOut = join(dir, 'run-summary.json')
  const htmlOut = join(dir, 'report.html')
  const runResult = await runUnifiedTests({
    cwd: repoRoot,
    suites: ['swift:AgentDeckTests', 'node:agent-monitor'],
    filter: 'testBadgeTextAndColorForAllStates|DSH web reports without scanning',
    skipBuild: true,
    manifestOut: join(dir, 'manifest.json'),
    runOut: jsonOut,
    htmlOut,
    quiet: true,
  })

  // Check at least the Node case matched and has a working reproduceCommand
  const nodeCase = runResult.report.cases.find(c => c.name === 'DSH web reports without scanning')
  assert.ok(nodeCase, 'expected DSH web case in report')
  assert.match(nodeCase.reproduceCommand, /^\.\/test\.sh --suite node:agent-monitor --filter /)

  // Actually execute the emitted reproduceCommand via /bin/sh with --list --json!
  const reproCheck = spawnSync('/bin/sh', ['-c', `${nodeCase.reproduceCommand} --list --json`], {
    cwd: repoRoot,
    encoding: 'utf8',
  })
  assert.equal(reproCheck.status, 0, reproCheck.stderr + reproCheck.stdout)
  const reproManifest = JSON.parse(reproCheck.stdout)
  assert.equal(reproManifest.cases.length, 1)
  assert.equal(reproManifest.cases[0].id, nodeCase.id)

  // Also test a real Swift reproduceCommand via /bin/sh with --list --skip-build --json!
  const swiftList = spawnSync(process.execPath, [cliPath, '--list', '--json', '--skip-build', '--suite', 'swift:AgentDeckUnitTests', '--filter', 'DisplayCopyUnitTests/'], {
    cwd: repoRoot,
    encoding: 'utf8',
  })
  assert.equal(swiftList.status, 0, swiftList.stderr)
  const firstSwiftCase = JSON.parse(swiftList.stdout).cases[0]
  assert.ok(firstSwiftCase)
  const swiftRun = await runUnifiedTests({
    cwd: repoRoot,
    suites: ['swift:AgentDeckUnitTests'],
    filter: firstSwiftCase.swiftIdentifier,
    skipBuild: true,
    manifestOut: join(dir, 'swift-manifest.json'),
    runOut: join(dir, 'swift-run.json'),
    htmlOut: join(dir, 'swift-report.html'),
    quiet: true,
  })
  assert.equal(swiftRun.exitCode, 0)
  const swiftCase = swiftRun.report.cases[0]
  const swiftReproCheck = spawnSync('/bin/sh', ['-c', `${swiftCase.reproduceCommand} --list --skip-build --json`], {
    cwd: repoRoot,
    encoding: 'utf8',
  })
  assert.equal(swiftReproCheck.status, 0, swiftReproCheck.stderr + swiftReproCheck.stdout)
  const swiftReproManifest = JSON.parse(swiftReproCheck.stdout)
  assert.equal(swiftReproManifest.cases.length, 1)
  assert.equal(swiftReproManifest.cases[0].id, swiftCase.id)
})
