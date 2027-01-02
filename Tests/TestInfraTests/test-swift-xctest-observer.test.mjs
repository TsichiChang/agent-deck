import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { reconcileRun } from '../../scripts/testing/reconcile.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const hookDir = join(repoRoot, 'Tests/AgentDeckTestObserverHook')
const observerSwiftPath = join(repoRoot, 'Tests/AgentDeckTestSupport/XCTestEventObserver.swift')

function parseNdjson(raw) {
  return raw
    .split(/\r?\n/)
    .map(line => line.trim())
    .filter(Boolean)
    .map(line => JSON.parse(line))
}

test('AgentDeckUnitTests auto-registers XCTestEventObserver and emits NDJSON events matching swiftIdentifier without modifying existing tests', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-swift-obs-live-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const eventsPath = join(dir, 'xctest-events.ndjson')
  const res = spawnSync(
    'swift',
    ['test', '--skip-build', '--filter', '^AgentDeckUnitTests\\.DisplayCopyUnitTests/'],
    {
      cwd: repoRoot,
      env: { ...process.env, AGENTDECK_XCTEST_EVENTS_PATH: eventsPath },
      encoding: 'utf8',
      maxBuffer: 64 * 1024 * 1024,
    },
  )

  assert.equal(res.status, 0, res.stderr + res.stdout)
  const events = parseNdjson(await readFile(eventsPath, 'utf8'))

  assert.ok(events.some(e => e.type === 'bundle_start'), 'expected bundle_start event')
  const starts = events.filter(e => e.type === 'case_start')
  const finishes = events.filter(e => e.type === 'case_finish')
  assert.ok(starts.length > 0, 'expected case_start events from DisplayCopyUnitTests')
  assert.equal(starts.length, finishes.length)
  assert.ok(
    finishes.every(f => f.swiftIdentifier.startsWith('AgentDeckUnitTests.DisplayCopyUnitTests/') && f.outcome === 'passed'),
    `unexpected finishes: ${JSON.stringify(finishes)}`,
  )
})

test('XCTestEventObserver distinguishes pass, XCTSkip with reason, assertion fail, and crash interrupt in isolated SwiftPM package', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-swift-obs-fixture-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  // Copy the real observer hook + Swift observer into an isolated SwiftPM package
  await cp(hookDir, join(dir, 'Tests/AgentDeckTestObserverHook'), { recursive: true })
  await mkdir(join(dir, 'Tests/SampleTests'), { recursive: true })
  await cp(observerSwiftPath, join(dir, 'Tests/SampleTests/XCTestEventObserver.swift'))

  await writeFile(join(dir, 'Package.swift'), `// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ObserverSample",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "AgentDeckTestObserverHook",
            path: "Tests/AgentDeckTestObserverHook"
        ),
        .testTarget(
            name: "SampleTests",
            dependencies: ["AgentDeckTestObserverHook"],
            path: "Tests/SampleTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
`, 'utf8')

  await writeFile(join(dir, 'Tests/SampleTests/SampleOutcomeTests.swift'), `import XCTest
import Darwin

final class SampleOutcomeTests: XCTestCase {
    func testPassesCleanly() {
        XCTAssertEqual(2 + 2, 4)
    }

    func testExplicitSkipWithReason() throws {
        throw XCTSkip("Requires unsupported hardware display")
    }

    func testAssertionFailure() {
        XCTAssertEqual("actual-state", "expected-state", "Session state mismatch")
    }
}

final class SampleCrashTests: XCTestCase {
    func testACrashesMidExecution() {
        Darwin.exit(42)
    }

    func testBNeverStartsAfterCrash() {
        XCTAssertTrue(true)
    }
}
`, 'utf8')

  const build = spawnSync('swift', ['build', '--build-tests'], {
    cwd: dir,
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
  })
  assert.equal(build.status, 0, build.stderr + build.stdout)

  // 1. Run SampleOutcomeTests (pass + XCTSkip + assertion fail)
  const outcomeEventsPath = join(dir, 'outcome-events.ndjson')
  const outcomeRun = spawnSync(
    'swift',
    ['test', '--skip-build', '--filter', 'SampleOutcomeTests'],
    {
      cwd: dir,
      env: { ...process.env, AGENTDECK_XCTEST_EVENTS_PATH: outcomeEventsPath },
      encoding: 'utf8',
      maxBuffer: 64 * 1024 * 1024,
    },
  )
  assert.notEqual(outcomeRun.status, 0)
  const outcomeEvents = parseNdjson(await readFile(outcomeEventsPath, 'utf8'))

  const outcomeManifest = {
    schemaVersion: 1,
    commit: 'fixture',
    selection: { suites: ['swift:SampleTests'], filter: 'SampleOutcomeTests' },
    status: 'ok',
    reason: null,
    suites: [{ id: 'swift:SampleTests', runner: 'swift', target: 'SampleTests', status: 'ok', discoveredCount: 3, selectedCount: 3 }],
    cases: [
      { id: 'swift:SampleTests.SampleOutcomeTests/testPassesCleanly', suite: 'swift:SampleTests', runner: 'swift', target: 'SampleTests', container: 'SampleOutcomeTests', name: 'testPassesCleanly', swiftIdentifier: 'SampleTests.SampleOutcomeTests/testPassesCleanly' },
      { id: 'swift:SampleTests.SampleOutcomeTests/testExplicitSkipWithReason', suite: 'swift:SampleTests', runner: 'swift', target: 'SampleTests', container: 'SampleOutcomeTests', name: 'testExplicitSkipWithReason', swiftIdentifier: 'SampleTests.SampleOutcomeTests/testExplicitSkipWithReason' },
      { id: 'swift:SampleTests.SampleOutcomeTests/testAssertionFailure', suite: 'swift:SampleTests', runner: 'swift', target: 'SampleTests', container: 'SampleOutcomeTests', name: 'testAssertionFailure', swiftIdentifier: 'SampleTests.SampleOutcomeTests/testAssertionFailure' },
    ],
  }

  const outcomeReport = reconcileRun({
    manifest: outcomeManifest,
    suiteExecutions: [{
      id: 'swift:SampleTests',
      runner: 'swift',
      exitCode: outcomeRun.status,
      signal: outcomeRun.signal,
      spawnError: outcomeRun.error,
      stdout: outcomeRun.stdout,
      stderr: outcomeRun.stderr,
      events: outcomeEvents,
    }],
  })

  const byId = new Map(outcomeReport.cases.map(c => [c.name, c]))
  assert.equal(byId.get('testPassesCleanly').status, 'passed')
  assert.equal(byId.get('testExplicitSkipWithReason').status, 'skipped')
  assert.match(byId.get('testExplicitSkipWithReason').skipReason, /Requires unsupported hardware display/)
  assert.equal(byId.get('testAssertionFailure').status, 'failed')
  assert.equal(byId.get('testAssertionFailure').expected, 'expected-state')
  assert.equal(byId.get('testAssertionFailure').actual, 'actual-state')
  assert.equal(outcomeReport.summary.passed, 1)
  assert.equal(outcomeReport.summary.skipped, 1)
  assert.equal(outcomeReport.summary.failed, 1)

  // 2. Run SampleCrashTests (start-only interrupt + not_started)
  const crashEventsPath = join(dir, 'crash-events.ndjson')
  const crashRun = spawnSync(
    'swift',
    ['test', '--skip-build', '--filter', 'SampleCrashTests'],
    {
      cwd: dir,
      env: { ...process.env, AGENTDECK_XCTEST_EVENTS_PATH: crashEventsPath },
      encoding: 'utf8',
      maxBuffer: 64 * 1024 * 1024,
    },
  )
  assert.notEqual(crashRun.status, 0)
  const crashEvents = parseNdjson(await readFile(crashEventsPath, 'utf8'))

  const crashManifest = {
    schemaVersion: 1,
    commit: 'fixture',
    selection: { suites: ['swift:SampleTests'], filter: 'SampleCrashTests' },
    status: 'ok',
    reason: null,
    suites: [{ id: 'swift:SampleTests', runner: 'swift', target: 'SampleTests', status: 'ok', discoveredCount: 2, selectedCount: 2 }],
    cases: [
      { id: 'swift:SampleTests.SampleCrashTests/testACrashesMidExecution', suite: 'swift:SampleTests', runner: 'swift', target: 'SampleTests', container: 'SampleCrashTests', name: 'testACrashesMidExecution', swiftIdentifier: 'SampleTests.SampleCrashTests/testACrashesMidExecution' },
      { id: 'swift:SampleTests.SampleCrashTests/testBNeverStartsAfterCrash', suite: 'swift:SampleTests', runner: 'swift', target: 'SampleTests', container: 'SampleCrashTests', name: 'testBNeverStartsAfterCrash', swiftIdentifier: 'SampleTests.SampleCrashTests/testBNeverStartsAfterCrash' },
    ],
  }

  const crashReport = reconcileRun({
    manifest: crashManifest,
    suiteExecutions: [{
      id: 'swift:SampleTests',
      runner: 'swift',
      exitCode: crashRun.status,
      signal: crashRun.signal,
      spawnError: crashRun.error,
      stdout: crashRun.stdout,
      stderr: crashRun.stderr,
      events: crashEvents,
    }],
  })

  const crashById = new Map(crashReport.cases.map(c => [c.name, c]))
  assert.equal(crashById.get('testACrashesMidExecution').status, 'interrupted')
  assert.equal(crashById.get('testACrashesMidExecution').interruptionEvidence.missingFinishEvent, true)
  assert.equal(crashById.get('testBNeverStartsAfterCrash').status, 'not_started')
  assert.equal(crashReport.summary.passed, 0)
  assert.equal(crashReport.summary.interrupted, 1)
  assert.equal(crashReport.summary.not_started, 1)

  const assertionIssue = outcomeEvents.find(e => e.type === 'case_issue' && e.name === 'testAssertionFailure')
  assert.ok(assertionIssue, 'expected case_issue event for testAssertionFailure')
  assert.equal(assertionIssue.isFailure, true)
})

test('XCTestEventObserver avoids Xcode-26-only XCTIssue.isFailure property so Xcode 16 / macOS 15 builds succeed', async () => {
  const source = await readFile(observerSwiftPath, 'utf8')
  assert.doesNotMatch(
    source,
    /\bissue\.isFailure\b/,
    'XCTestEventObserver.swift must not access Xcode-26-only XCTIssue.isFailure directly; resolve via ObjC selector or fallback for Xcode 16 compatibility',
  )
})
