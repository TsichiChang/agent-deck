import assert from 'node:assert/strict'
import { test } from 'node:test'
import { renderHtmlReport } from '../../scripts/testing/html-report.mjs'
import {
  CASE_STATUSES,
  classifyLayer,
  isRetryableUITimeout,
  reconcileRun,
} from '../../scripts/testing/reconcile.mjs'
import { sanitizeReport } from '../../scripts/testing/sanitize.mjs'

function makeBaseManifest() {
  return {
    schemaVersion: 1,
    commit: 'abc1234',
    selection: { suites: ['all'], filter: null },
    status: 'ok',
    reason: null,
    suites: [
      { id: 'swift:AgentDeckUnitTests', runner: 'swift', target: 'AgentDeckUnitTests', status: 'ok', discoveredCount: 2, selectedCount: 2 },
      { id: 'swift:AgentDeckComponentTests', runner: 'swift', target: 'AgentDeckComponentTests', status: 'ok', discoveredCount: 2, selectedCount: 2 },
      { id: 'swift:AgentDeckIntegrationTests', runner: 'swift', target: 'AgentDeckIntegrationTests', status: 'ok', discoveredCount: 2, selectedCount: 2 },
      { id: 'node:agent-monitor', runner: 'node', target: 'Tests/AgentMonitorTests', status: 'ok', discoveredCount: 3, selectedCount: 3 },
      { id: 'node:missing-suite', runner: 'node', target: 'Tests/MissingSuite', status: 'ok', discoveredCount: 1, selectedCount: 1 },
    ],
    cases: [
      {
        id: 'swift:AgentDeckUnitTests.RuleTests/testPasses',
        suite: 'swift:AgentDeckUnitTests',
        runner: 'swift',
        target: 'AgentDeckUnitTests',
        container: 'RuleTests',
        name: 'testPasses',
        swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testPasses',
      },
      {
        id: 'swift:AgentDeckUnitTests.RuleTests/testAssertionFails',
        suite: 'swift:AgentDeckUnitTests',
        runner: 'swift',
        target: 'AgentDeckUnitTests',
        container: 'RuleTests',
        name: 'testAssertionFails',
        swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testAssertionFails',
      },
      {
        id: 'swift:AgentDeckComponentTests.PopoverTests/testSkippedOnOldOS',
        suite: 'swift:AgentDeckComponentTests',
        runner: 'swift',
        target: 'AgentDeckComponentTests',
        container: 'PopoverTests',
        name: 'testSkippedOnOldOS',
        swiftIdentifier: 'AgentDeckComponentTests.PopoverTests/testSkippedOnOldOS',
      },
      {
        id: 'swift:AgentDeckComponentTests.PopoverTests/testUiTimeoutFlaky',
        suite: 'swift:AgentDeckComponentTests',
        runner: 'swift',
        target: 'AgentDeckComponentTests',
        container: 'PopoverTests',
        name: 'testUiTimeoutFlaky',
        swiftIdentifier: 'AgentDeckComponentTests.PopoverTests/testUiTimeoutFlaky',
      },
      {
        id: 'swift:AgentDeckIntegrationTests.HostTests/testEnvFailure',
        suite: 'swift:AgentDeckIntegrationTests',
        runner: 'swift',
        target: 'AgentDeckIntegrationTests',
        container: 'HostTests',
        name: 'testEnvFailure',
        swiftIdentifier: 'AgentDeckIntegrationTests.HostTests/testEnvFailure',
      },
      {
        id: 'swift:AgentDeckIntegrationTests.HostTests/testNeverStarted',
        suite: 'swift:AgentDeckIntegrationTests',
        runner: 'swift',
        target: 'AgentDeckIntegrationTests',
        container: 'HostTests',
        name: 'testNeverStarted',
        swiftIdentifier: 'AgentDeckIntegrationTests.HostTests/testNeverStarted',
      },
      {
        id: 'node:agent-monitor:Tests/AgentMonitorTests/monitor.test.mjs::DSH web reports without scanning',
        suite: 'node:agent-monitor',
        runner: 'node',
        file: 'Tests/AgentMonitorTests/monitor.test.mjs',
        container: 'Tests/AgentMonitorTests/monitor.test.mjs',
        suitePath: [],
        name: 'DSH web reports without scanning',
      },
      {
        id: 'node:agent-monitor:Tests/AgentMonitorTests/monitor.test.mjs::DSH desktop reports without scanning',
        suite: 'node:agent-monitor',
        runner: 'node',
        file: 'Tests/AgentMonitorTests/monitor.test.mjs',
        container: 'Tests/AgentMonitorTests/monitor.test.mjs',
        suitePath: [],
        name: 'DSH desktop reports without scanning',
      },
      {
        id: 'node:agent-monitor:Tests/AgentMonitorTests/monitor.test.mjs::never runs after interrupt',
        suite: 'node:agent-monitor',
        runner: 'node',
        file: 'Tests/AgentMonitorTests/monitor.test.mjs',
        container: 'Tests/AgentMonitorTests/monitor.test.mjs',
        suitePath: [],
        name: 'never runs after interrupt',
      },
      {
        id: 'node:missing-suite:Tests/MissingSuite/a.test.mjs::required check',
        suite: 'node:missing-suite',
        runner: 'node',
        file: 'Tests/MissingSuite/a.test.mjs',
        container: 'Tests/MissingSuite/a.test.mjs',
        suitePath: [],
        name: 'required check',
      },
    ],
  }
}

test('classifyLayer maps L1/L2/L3/L4/node consistently and returns unknown for removed legacy target', () => {
  assert.equal(classifyLayer({ suite: 'swift:AgentDeckUnitTests', runner: 'swift' }), 'L1')
  assert.equal(classifyLayer({ suite: 'swift:AgentDeckIntegrationTests', runner: 'swift' }), 'L2')
  assert.equal(classifyLayer({ suite: 'swift:AgentDeckComponentTests', runner: 'swift' }), 'L3')
  assert.equal(classifyLayer({ suite: 'swift:AgentDeckUITests', runner: 'swift' }), 'L4')
  assert.equal(classifyLayer({ suite: 'swift:AgentDeckTests', runner: 'swift' }), 'unknown')
  assert.equal(classifyLayer({ suite: 'node:agent-monitor', runner: 'node' }), 'node')
})

test('isRetryableUITimeout allows UI wait timeouts and NEVER allows business assertion failures', () => {
  assert.equal(
    isRetryableUITimeout({
      status: 'failed',
      failureKind: 'ui_timeout',
      actual: 'Timed out waiting for QuickSwitcher window focus',
    }),
    true,
  )
  assert.equal(
    isRetryableUITimeout({
      status: 'failed',
      failureKind: 'assertion',
      actual: 'XCTAssertEqual failed: ("1") is not equal to ("2") - Timed out waiting for condition',
    }),
    false,
  )
  assert.equal(
    isRetryableUITimeout({
      status: 'failed',
      failureKind: 'runtime_error',
      actual: 'UI wait timed out after 5.0s waiting for popover button',
    }),
    true,
  )
  assert.equal(
    isRetryableUITimeout({
      status: 'failed',
      failureKind: 'runtime_error',
      actual: 'AssertionError [ERR_ASSERTION]: 1 !== 2',
    }),
    false,
  )
})

test('reconcileRun accurately classifies all 7 case states plus suite_missing and populates full failure diagnostics', () => {
  const manifest = makeBaseManifest()
  const suiteExecutions = [
    {
      id: 'swift:AgentDeckUnitTests',
      runner: 'swift',
      exitCode: 1,
      signal: null,
      spawnError: null,
      stdout: '',
      stderr: '',
      events: [
        { type: 'case_start', timestamp: '2027-01-01T00:00:01Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testPasses' },
        { type: 'case_finish', timestamp: '2027-01-01T00:00:02Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testPasses', outcome: 'passed', durationMs: 12 },
        { type: 'case_start', timestamp: '2027-01-01T00:00:02Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testAssertionFails' },
        {
          type: 'case_issue',
          timestamp: '2027-01-01T00:00:03Z',
          swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testAssertionFails',
          issueType: 'assertionFailure',
          isFailure: true,
          compactDescription: 'XCTAssertEqual failed: ("2") is not equal to ("1") - Top bar must count sessions not blockers',
          file: '/Users/alice/Repos/agent-deck/Tests/AgentDeckUnitTests/RuleTests.swift',
          line: 88,
        },
        {
          type: 'case_finish',
          timestamp: '2027-01-01T00:00:03Z',
          swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testAssertionFails',
          outcome: 'failed',
          durationMs: 25,
          failureCount: 1,
        },
      ],
    },
    {
      id: 'swift:AgentDeckComponentTests',
      runner: 'swift',
      exitCode: 1,
      signal: null,
      spawnError: null,
      stdout: '',
      stderr: '',
      events: [
        { type: 'case_start', timestamp: '2027-01-01T00:00:04Z', swiftIdentifier: 'AgentDeckComponentTests.PopoverTests/testSkippedOnOldOS' },
        {
          type: 'case_finish',
          timestamp: '2027-01-01T00:00:04Z',
          swiftIdentifier: 'AgentDeckComponentTests.PopoverTests/testSkippedOnOldOS',
          outcome: 'skipped',
          skipReason: 'Requires macOS 15 Text.Layout.isTruncated',
          durationMs: 1,
        },
        { type: 'case_start', timestamp: '2027-01-01T00:00:05Z', swiftIdentifier: 'AgentDeckComponentTests.PopoverTests/testUiTimeoutFlaky' },
        {
          type: 'case_issue',
          timestamp: '2027-01-01T00:00:10Z',
          swiftIdentifier: 'AgentDeckComponentTests.PopoverTests/testUiTimeoutFlaky',
          issueType: 'thrownError',
          isFailure: true,
          compactDescription: 'UI wait timed out after 5.0s waiting for QuickSwitcher search field',
          file: '/Users/alice/Repos/agent-deck/Tests/AgentDeckComponentTests/PopoverTests.swift',
          line: 42,
        },
        {
          type: 'case_finish',
          timestamp: '2027-01-01T00:00:10Z',
          swiftIdentifier: 'AgentDeckComponentTests.PopoverTests/testUiTimeoutFlaky',
          outcome: 'failed',
          durationMs: 5002,
          failureCount: 1,
        },
      ],
      retriesByCaseId: {
        'swift:AgentDeckComponentTests.PopoverTests/testUiTimeoutFlaky': [
          {
            attempt: 2,
            status: 'passed',
            failureKind: null,
            durationMs: 180,
            startedAt: '2027-01-01T00:00:11Z',
            finishedAt: '2027-01-01T00:00:11.180Z',
            expected: null,
            actual: null,
            step: 'retry-2',
            sanitizedLog: 'Retry 2 passed cleanly',
          },
        ],
      },
    },
    {
      id: 'swift:AgentDeckIntegrationTests',
      runner: 'swift',
      exitCode: null,
      signal: null,
      spawnError: { code: 'ENOENT', message: 'spawn swift ENOENT' },
      environmentError: 'swift toolchain missing (ENOENT)',
      stdout: '',
      stderr: 'swift: command not found\nAuthorization: Bearer secret_token_12345',
      events: [],
    },
    {
      id: 'node:agent-monitor',
      runner: 'node',
      exitCode: 1,
      signal: 'SIGABRT',
      spawnError: null,
      stdout: 'Running DSH monitor tests\n{"prompt":"private user prompt"}',
      stderr: 'Aborted during DSH desktop test',
      events: [
        {
          type: 'case_start',
          source: 'worker',
          timestamp: '2027-01-01T00:00:12Z',
          file: 'Tests/AgentMonitorTests/monitor.test.mjs',
          suitePath: [],
          name: 'DSH web reports without scanning',
        },
        {
          type: 'case_finish',
          source: 'reporter',
          timestamp: '2027-01-01T00:00:12.100Z',
          file: 'Tests/AgentMonitorTests/monitor.test.mjs',
          suitePath: [],
          name: 'DSH web reports without scanning',
          outcome: 'passed',
          durationMs: 100,
        },
        {
          type: 'case_start',
          source: 'worker',
          timestamp: '2027-01-01T00:00:12.200Z',
          file: 'Tests/AgentMonitorTests/monitor.test.mjs',
          suitePath: [],
          name: 'DSH desktop reports without scanning',
        },
        // Missing case_finish -> interrupted!
        // Third case never emitted case_start -> not_started!
      ],
    },
    // Note: node:missing-suite intentionally omitted from suiteExecutions -> suite_missing!
  ]

  const rawReport = reconcileRun({ manifest, suiteExecutions })
  const report = sanitizeReport(rawReport, {
    cwd: '/Users/alice/Repos/agent-deck',
    homeDir: '/Users/alice',
  })

  // Check all 7 statuses exist in enum
  assert.deepEqual(CASE_STATUSES, [
    'passed',
    'failed',
    'skipped',
    'not_started',
    'interrupted',
    'environment_error',
    'flaky',
  ])

  const byId = new Map(report.cases.map(c => [c.id, c]))

  // 1. passed
  assert.equal(byId.get('swift:AgentDeckUnitTests.RuleTests/testPasses').status, 'passed')
  assert.equal(byId.get('node:agent-monitor:Tests/AgentMonitorTests/monitor.test.mjs::DSH web reports without scanning').status, 'passed')

  // 2. failed (assertion failure)
  const failedCase = byId.get('swift:AgentDeckUnitTests.RuleTests/testAssertionFails')
  assert.equal(failedCase.status, 'failed')
  assert.equal(failedCase.suite, 'swift:AgentDeckUnitTests')
  assert.equal(failedCase.layer, 'L1')
  assert.ok(failedCase.scenario)
  assert.match(failedCase.step, /RuleTests\.swift:88/)
  assert.equal(failedCase.expected, '1')
  assert.equal(failedCase.actual, '2')
  assert.match(failedCase.reproduceCommand, /\.\/test\.sh --suite swift:AgentDeckUnitTests --filter/)
  assert.doesNotMatch(failedCase.sanitizedLog, /\/Users\/alice/)

  // 3. skipped (with reason, never counted as passed)
  const skippedCase = byId.get('swift:AgentDeckComponentTests.PopoverTests/testSkippedOnOldOS')
  assert.equal(skippedCase.status, 'skipped')
  assert.equal(skippedCase.skipReason, 'Requires macOS 15 Text.Layout.isTruncated')

  // 4. flaky (UI timeout attempt 1 + retry attempt 2 pass; preserves both attempts; NOT counted as passed)
  const flakyCase = byId.get('swift:AgentDeckComponentTests.PopoverTests/testUiTimeoutFlaky')
  assert.equal(flakyCase.status, 'flaky')
  assert.equal(flakyCase.layer, 'L3')
  assert.equal(flakyCase.attempts.length, 2)
  assert.equal(flakyCase.attempts[0].status, 'failed')
  assert.equal(flakyCase.attempts[0].failureKind, 'ui_timeout')
  assert.equal(flakyCase.attempts[1].status, 'passed')

  // 5. environment_error
  const envCase = byId.get('swift:AgentDeckIntegrationTests.HostTests/testEnvFailure')
  assert.equal(envCase.status, 'environment_error')
  assert.doesNotMatch(envCase.sanitizedLog, /secret_token_12345/)

  // 6. interrupted (start-only event with interruptionEvidence)
  const interruptedCase = byId.get('node:agent-monitor:Tests/AgentMonitorTests/monitor.test.mjs::DSH desktop reports without scanning')
  assert.equal(interruptedCase.status, 'interrupted')
  assert.equal(interruptedCase.interruptionEvidence.missingFinishEvent, true)
  assert.equal(interruptedCase.interruptionEvidence.startedAt, '2027-01-01T00:00:12.200Z')
  assert.equal(interruptedCase.interruptionEvidence.processSignal, 'SIGABRT')

  // 7. not_started (after crash and in missing suite)
  const notStartedAfterCrash = byId.get('node:agent-monitor:Tests/AgentMonitorTests/monitor.test.mjs::never runs after interrupt')
  assert.equal(notStartedAfterCrash.status, 'not_started')
  const missingSuiteCase = byId.get('node:missing-suite:Tests/MissingSuite/a.test.mjs::required check')
  assert.equal(missingSuiteCase.status, 'not_started')

  // suite_missing detected on suite level
  const missingSuite = report.suites.find(s => s.id === 'node:missing-suite')
  assert.equal(missingSuite.status, 'suite_missing')

  // Summary counts add up exactly and never treat skipped/flaky/missing/interrupted/env_error as passed
  assert.deepEqual(report.summary, {
    total: 10,
    passed: 2,
    failed: 1,
    skipped: 1,
    not_started: 2,
    interrupted: 1,
    environment_error: 2,
    flaky: 1,
    suitesTotal: 5,
    suitesPassed: 0,
    suitesFailed: 4,
    suitesMissing: 1,
  })
  assert.equal(report.overallStatus, 'failed')
  assert.notEqual(report.exitCode, 0)

  // HTML report consistency & redaction
  const html = renderHtmlReport(report)
  assert.match(html, /data-overall-status="failed"/)
  assert.match(html, /data-total="10"/)
  assert.match(html, /data-passed="2"/)
  assert.match(html, /data-failed="1"/)
  assert.match(html, /data-skipped="1"/)
  assert.match(html, /data-not-started="2"/)
  assert.match(html, /data-interrupted="1"/)
  assert.match(html, /data-environment-error="2"/)
  assert.match(html, /data-flaky="1"/)
  assert.match(html, /suite_missing/)
  assert.match(html, /Requires macOS 15 Text\.Layout\.isTruncated/)
  assert.match(html, /RuleTests\.swift:88/)
  assert.match(html, /Attempt #1/)
  assert.match(html, /Attempt #2/)
  assert.match(html, /\.\/test\.sh --suite swift:AgentDeckUnitTests --filter/)
  // Zero personal paths, credentials, or raw session payloads in HTML or JSON!
  assert.doesNotMatch(html, /\/Users\/alice/)
  assert.doesNotMatch(html, /secret_token_12345/)
  assert.doesNotMatch(html, /private user prompt/)
  const jsonText = JSON.stringify(report)
  assert.doesNotMatch(jsonText, /\/Users\/alice/)
  assert.doesNotMatch(jsonText, /secret_token_12345/)
  assert.doesNotMatch(jsonText, /private user prompt/)
})

test('reconcileRun NEVER masks a business assertion failure even if a subsequent retry attempt passed', () => {
  const manifest = {
    schemaVersion: 1,
    commit: 'abc1234',
    selection: { suites: ['swift:AgentDeckUnitTests'], filter: null },
    status: 'ok',
    reason: null,
    suites: [
      { id: 'swift:AgentDeckUnitTests', runner: 'swift', target: 'AgentDeckUnitTests', status: 'ok', discoveredCount: 1, selectedCount: 1 },
    ],
    cases: [
      {
        id: 'swift:AgentDeckUnitTests.RuleTests/testBusinessAssertion',
        suite: 'swift:AgentDeckUnitTests',
        runner: 'swift',
        target: 'AgentDeckUnitTests',
        container: 'RuleTests',
        name: 'testBusinessAssertion',
        swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testBusinessAssertion',
      },
    ],
  }

  const report = reconcileRun({
    manifest,
    suiteExecutions: [
      {
        id: 'swift:AgentDeckUnitTests',
        runner: 'swift',
        exitCode: 1,
        signal: null,
        spawnError: null,
        stdout: '',
        stderr: '',
        events: [
          { type: 'case_start', timestamp: '2027-01-01T00:00:01Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testBusinessAssertion' },
          {
            type: 'case_issue',
            timestamp: '2027-01-01T00:00:02Z',
            swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testBusinessAssertion',
            issueType: 'assertionFailure',
            isFailure: true,
            compactDescription: 'XCTAssertEqual failed: ("wrong") is not equal to ("right")',
          },
          { type: 'case_finish', timestamp: '2027-01-01T00:00:02Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testBusinessAssertion', outcome: 'failed', durationMs: 10 },
        ],
        retriesByCaseId: {
          'swift:AgentDeckUnitTests.RuleTests/testBusinessAssertion': [
            { attempt: 2, status: 'passed', failureKind: null, durationMs: 5 },
          ],
        },
      },
    ],
  })

  const c = report.cases[0]
  assert.equal(c.status, 'failed')
  assert.equal(c.attempts.length, 2)
  assert.equal(report.summary.failed, 1)
  assert.equal(report.summary.flaky, 0)
  assert.equal(report.summary.passed, 0)
  assert.equal(report.overallStatus, 'failed')
  assert.notEqual(report.exitCode, 0)
})

test('reconcileRun marks suite and run incomplete with non-zero exitCode when any required case is skipped, while preserving skipReason', () => {
  const manifest = {
    schemaVersion: 1,
    commit: 'abc1234',
    selection: { suites: ['swift:AgentDeckUnitTests'], filter: null },
    status: 'ok',
    reason: null,
    suites: [
      { id: 'swift:AgentDeckUnitTests', runner: 'swift', target: 'AgentDeckUnitTests', status: 'ok', discoveredCount: 2, selectedCount: 2 },
    ],
    cases: [
      {
        id: 'swift:AgentDeckUnitTests.RuleTests/testPasses',
        suite: 'swift:AgentDeckUnitTests',
        runner: 'swift',
        target: 'AgentDeckUnitTests',
        container: 'RuleTests',
        name: 'testPasses',
        swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testPasses',
      },
      {
        id: 'swift:AgentDeckUnitTests.RuleTests/testRequiredSkipped',
        suite: 'swift:AgentDeckUnitTests',
        runner: 'swift',
        target: 'AgentDeckUnitTests',
        container: 'RuleTests',
        name: 'testRequiredSkipped',
        swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testRequiredSkipped',
      },
    ],
  }

  const report = reconcileRun({
    manifest,
    suiteExecutions: [
      {
        id: 'swift:AgentDeckUnitTests',
        runner: 'swift',
        exitCode: 0,
        signal: null,
        spawnError: null,
        stdout: '',
        stderr: '',
        events: [
          { type: 'case_start', timestamp: '2027-01-01T00:00:01Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testPasses' },
          { type: 'case_finish', timestamp: '2027-01-01T00:00:02Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testPasses', outcome: 'passed', durationMs: 5 },
          { type: 'case_start', timestamp: '2027-01-01T00:00:02Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testRequiredSkipped' },
          { type: 'case_finish', timestamp: '2027-01-01T00:00:02Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testRequiredSkipped', outcome: 'skipped', skipReason: 'Missing required capability', durationMs: 1 },
        ],
      },
    ],
  })

  assert.equal(report.suites[0].status, 'incomplete')
  assert.equal(report.overallStatus, 'incomplete')
  assert.notEqual(report.exitCode, 0)
  assert.equal(report.summary.passed, 1)
  assert.equal(report.summary.skipped, 1)
  assert.equal(report.summary.failed, 0)
  const skippedCase = report.cases.find(c => c.name === 'testRequiredSkipped')
  assert.equal(skippedCase.status, 'skipped')
  assert.equal(skippedCase.skipReason, 'Missing required capability')
})

test('reconcileRun allows explicitly optional (required: false) skipped cases to pass while still counting them as skipped', () => {
  const manifest = {
    schemaVersion: 1,
    commit: 'abc1234',
    selection: { suites: ['swift:AgentDeckUnitTests'], filter: null },
    status: 'ok',
    reason: null,
    suites: [
      { id: 'swift:AgentDeckUnitTests', runner: 'swift', target: 'AgentDeckUnitTests', status: 'ok', discoveredCount: 2, selectedCount: 2 },
    ],
    cases: [
      {
        id: 'swift:AgentDeckUnitTests.RuleTests/testPasses',
        suite: 'swift:AgentDeckUnitTests',
        runner: 'swift',
        target: 'AgentDeckUnitTests',
        container: 'RuleTests',
        name: 'testPasses',
        swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testPasses',
      },
      {
        id: 'swift:AgentDeckUnitTests.RuleTests/testOptionalSkipped',
        suite: 'swift:AgentDeckUnitTests',
        runner: 'swift',
        target: 'AgentDeckUnitTests',
        container: 'RuleTests',
        name: 'testOptionalSkipped',
        swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testOptionalSkipped',
        required: false,
      },
    ],
  }

  const report = reconcileRun({
    manifest,
    suiteExecutions: [
      {
        id: 'swift:AgentDeckUnitTests',
        runner: 'swift',
        exitCode: 0,
        signal: null,
        spawnError: null,
        stdout: '',
        stderr: '',
        events: [
          { type: 'case_start', timestamp: '2027-01-01T00:00:01Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testPasses' },
          { type: 'case_finish', timestamp: '2027-01-01T00:00:02Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testPasses', outcome: 'passed', durationMs: 5 },
          { type: 'case_start', timestamp: '2027-01-01T00:00:02Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testOptionalSkipped' },
          { type: 'case_finish', timestamp: '2027-01-01T00:00:02Z', swiftIdentifier: 'AgentDeckUnitTests.RuleTests/testOptionalSkipped', outcome: 'skipped', skipReason: 'Optional platform check', durationMs: 1 },
        ],
      },
    ],
  })

  assert.equal(report.suites[0].status, 'passed')
  assert.equal(report.overallStatus, 'passed')
  assert.equal(report.exitCode, 0)
  assert.equal(report.summary.passed, 1)
  assert.equal(report.summary.skipped, 1)
  assert.equal(report.summary.failed, 0)
})
