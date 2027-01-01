import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  CANONICAL_P0_L4_WORKFLOWS,
  evaluatePrGate,
  formatPrGateMarkdownSummary,
  renderPrGateHtmlReport,
  runPrGate,
  verifyP0InteractiveChecklist,
} from '../../scripts/testing/pr-gate.mjs'
import { runUnifiedTests } from '../../scripts/testing/runner.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))

function runGit(cwd, args) {
  const res = spawnSync('git', args, {
    cwd,
    encoding: 'utf8',
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: 'Test',
      GIT_AUTHOR_EMAIL: 'test@example.com',
      GIT_COMMITTER_NAME: 'Test',
      GIT_COMMITTER_EMAIL: 'test@example.com',
    },
  })
  assert.equal(res.status, 0, `git ${args.join(' ')} failed: ${res.stderr}`)
  return res.stdout.trim()
}

async function createMiniPrGateFixture(dir, {
  betaFails = false,
  betaSkips = false,
  betaInterrupts = false,
  missingHarnessEntryDeclaration = false,
  secretInFailureLog = false,
} = {}) {
  await mkdir(join(dir, 'src'), { recursive: true })
  await mkdir(join(dir, 'Tests/AlphaTests'), { recursive: true })
  await mkdir(join(dir, 'Tests/BetaTests'), { recursive: true })
  await mkdir(join(dir, 'Tests/Scenarios/declarations'), { recursive: true })
  await mkdir(join(dir, 'Vendor/agent-monitor/src'), { recursive: true })
  await mkdir(join(dir, 'docs/testing'), { recursive: true })
  await mkdir(join(dir, 'UITests/AgentDeckUITests.xcodeproj'), { recursive: true })
  await mkdir(join(dir, 'UITests/AgentDeckUITests'), { recursive: true })

  await writeFile(join(dir, 'src/alpha.mjs'), 'export const alpha = () => "v1"\n', 'utf8')
  await writeFile(join(dir, 'src/beta.mjs'), 'export const beta = () => "ok"\n', 'utf8')

  await writeFile(join(dir, 'Tests/AlphaTests/alpha.test.mjs'), `import assert from 'node:assert/strict'
import { test } from 'node:test'
import { alpha } from '../../src/alpha.mjs'

test('alpha normal state check', () => {
  assert.equal(process.env.AGENTDECK_DISALLOW_REAL_MODELS, '1')
  assert.ok(alpha())
})
`, 'utf8')

  let betaBody = `assert.equal(beta(), 'ok')`
  if (betaFails) {
    const secretTail = secretInFailureLog
      ? ' leak=/Users/alice/private/session.jsonl token=sk-live-secret1234567890abcd'
      : ''
    betaBody = `assert.strictEqual('broken-beta', 'ok', 'Deliberate beta regression failure${secretTail}')`
  } else if (betaSkips) {
    betaBody = `t.skip('Required beta check skipped')`
  } else if (betaInterrupts) {
    betaBody = `process.kill(process.pid, 'SIGKILL')`
  }

  await writeFile(join(dir, 'Tests/BetaTests/beta.test.mjs'), `import assert from 'node:assert/strict'
import { test } from 'node:test'
import { beta } from '../../src/beta.mjs'

test('beta boundary regression check', (t) => {
  ${betaBody}
})
`, 'utf8')

  await writeFile(join(dir, 'docs/testing/affected-map.json'), JSON.stringify({
    schemaVersion: 1,
    fullDailyScope: { layers: ['node'], suites: ['all'] },
    l4Workflows: {},
    fallbackRules: [],
    rules: [
      {
        id: 'alpha-only',
        description: 'Changes to src/alpha.mjs only select node:alpha',
        patterns: ['src/alpha.mjs'],
        layers: ['node'],
        suites: ['node:alpha'],
        suiteFilters: {
          'node:alpha': { fullSuite: true },
        },
        recommendedL4: [],
      },
    ],
  }, null, 2), 'utf8')

  await writeFile(join(dir, 'Vendor/agent-monitor/src/harnesses.json'), JSON.stringify({
    claude: { name: 'Claude Code' },
  }, null, 2), 'utf8')

  await writeFile(join(dir, 'docs/testing/supported-harnesses.json'), JSON.stringify({
    schemaVersion: 1,
    vendorHarnessesPath: 'Vendor/agent-monitor/src/harnesses.json',
    harnesses: [
      {
        harness: 'claude',
        displayName: 'Claude Code',
        declarationFile: 'claude-code.json',
        entries: [
          {
            entryId: 'hook',
            displayName: 'Claude Code Hook',
            entryMethod: 'hook',
            requiresNativeCoverage: true,
            requiredObservableStates: ['working'],
            requiredUnobservableSignals: ['process_liveness'],
          },
          {
            entryId: 'independent_scan',
            displayName: 'Claude Code Independent Scan',
            entryMethod: 'independent_scan',
            requiresNativeCoverage: true,
            requiredObservableStates: ['working'],
            requiredUnobservableSignals: ['approval_state'],
          },
        ],
      },
    ],
    crossHarnessDeclarations: [],
  }, null, 2), 'utf8')

  await writeFile(join(dir, 'Tests/Scenarios/claude-hook-mini.json'), JSON.stringify({
    schemaVersion: 1,
    scenarioId: 'claude-hook-mini',
    title: 'Mini Claude hook scenario',
    harness: 'claude',
    entryMethod: 'hook',
    countsTowardNativeCoverage: true,
    host: { kind: 'vscode', workspacePath: '/tmp/mini', supportsJump: true },
    monitorProtocolVersion: '1.0',
    vendorMonitorCommit: '3df06e970eecd981a85c44679e4353ae334a83a5',
    checkLocations: ['adapter_translation', 'protocol_reduction'],
    baseTime: '2026-12-21T09:00:00.000Z',
    initialSessions: [{ sessionId: 'claude:mini-1', instanceId: 'claude:mini-1', harness: 'claude' }],
    turns: [],
    steps: [
      {
        stepId: 'step-working',
        checkLocation: 'adapter_translation',
        description: 'Hook reports working',
        advanceMs: 0,
        expect: {},
      },
      {
        stepId: 'step-boundary',
        checkLocation: 'adapter_translation',
        description: 'Boundary check',
        advanceMs: 1000,
        expect: {},
      },
    ],
    linkedCases: [
      'node:alpha:Tests/AlphaTests/alpha.test.mjs::alpha normal state check',
      'node:beta:Tests/BetaTests/beta.test.mjs::beta boundary regression check',
    ],
  }, null, 2), 'utf8')

  await writeFile(join(dir, 'Tests/Scenarios/claude-scan-mini.json'), JSON.stringify({
    schemaVersion: 1,
    scenarioId: 'claude-scan-mini',
    title: 'Mini Claude scan scenario',
    harness: 'claude',
    entryMethod: 'independent_scan',
    countsTowardNativeCoverage: true,
    host: { kind: 'vscode', workspacePath: '/tmp/mini', supportsJump: true },
    monitorProtocolVersion: '1.0',
    vendorMonitorCommit: '3df06e970eecd981a85c44679e4353ae334a83a5',
    checkLocations: ['adapter_translation', 'protocol_reduction'],
    baseTime: '2026-12-21T09:00:00.000Z',
    initialSessions: [{ sessionId: 'claude:mini-scan-1', instanceId: 'claude:mini-scan-1', harness: 'claude' }],
    turns: [],
    steps: [
      {
        stepId: 'scan-working',
        checkLocation: 'adapter_translation',
        description: 'Scan reports working',
        advanceMs: 0,
        expect: {},
      },
    ],
    linkedCases: [
      'node:alpha:Tests/AlphaTests/alpha.test.mjs::alpha normal state check',
      'node:beta:Tests/BetaTests/beta.test.mjs::beta boundary regression check',
    ],
  }, null, 2), 'utf8')

  const entries = [
    {
      entryId: 'hook',
      entryMethod: 'hook',
      countsTowardNativeCoverage: true,
      scenarioIds: ['claude-hook-mini'],
      observableStates: {
        working: {
          scenarioIds: ['claude-hook-mini'],
          stepIds: ['step-working'],
          explicitCaseIds: ['node:alpha:Tests/AlphaTests/alpha.test.mjs::alpha normal state check'],
        },
      },
      keyBoundaries: [
        {
          id: 'beta-boundary',
          description: 'Beta key boundary',
          scenarioIds: ['claude-hook-mini'],
          stepIds: ['step-boundary'],
          explicitCaseIds: ['node:beta:Tests/BetaTests/beta.test.mjs::beta boundary regression check'],
        },
      ],
      unobservableSignals: [
        {
          id: 'process_liveness',
          blindSpot: 'process_liveness',
          scenarioIds: ['claude-hook-mini'],
          stepIds: ['step-boundary'],
          explicitCaseIds: ['node:beta:Tests/BetaTests/beta.test.mjs::beta boundary regression check'],
        },
      ],
    },
  ]

  if (!missingHarnessEntryDeclaration) {
    entries.push({
      entryId: 'independent_scan',
      entryMethod: 'independent_scan',
      countsTowardNativeCoverage: true,
      scenarioIds: ['claude-scan-mini'],
      observableStates: {
        working: {
          scenarioIds: ['claude-scan-mini'],
          stepIds: ['scan-working'],
          explicitCaseIds: ['node:alpha:Tests/AlphaTests/alpha.test.mjs::alpha normal state check'],
        },
      },
      keyBoundaries: [
        {
          id: 'scan-boundary',
          description: 'Scan boundary',
          scenarioIds: ['claude-scan-mini'],
          stepIds: ['scan-working'],
          explicitCaseIds: ['node:beta:Tests/BetaTests/beta.test.mjs::beta boundary regression check'],
        },
      ],
      unobservableSignals: [
        {
          id: 'approval_state',
          blindSpot: 'approval_state',
          scenarioIds: ['claude-scan-mini'],
          stepIds: ['scan-working'],
          explicitCaseIds: ['node:beta:Tests/BetaTests/beta.test.mjs::beta boundary regression check'],
        },
      ],
    })
  }

  await writeFile(join(dir, 'Tests/Scenarios/declarations/claude-code.json'), JSON.stringify({
    schemaVersion: 1,
    harness: 'claude',
    entries,
  }, null, 2), 'utf8')

  await writeFile(join(dir, 'docs/testing/migration-ledger.json'), JSON.stringify({
    schemaVersion: 1,
    legacyTargetRemoved: true,
    legacyBaseline: {
      totalCases: 2,
      cases: [
        'swift:AgentDeckTests.Legacy/testAlpha',
        'swift:AgentDeckTests.Legacy/testBetaRegression',
      ],
    },
    batches: [
      {
        batchId: 'mini-batch',
        ticket: 86,
        status: 'verified',
        entries: [
          {
            scenarioId: 'alpha-normal',
            status: 'migrated',
            disposition: 'kept',
            rationale: 'Preserved alpha normal test',
            legacyCaseId: 'swift:AgentDeckTests.Legacy/testAlpha',
            newCases: [
              {
                id: 'node:alpha:Tests/AlphaTests/alpha.test.mjs::alpha normal state check',
                layer: 'node',
                target: 'Tests/AlphaTests',
              },
            ],
            unexpectedSkips: 0,
          },
          {
            scenarioId: 'beta-regression',
            status: 'migrated',
            disposition: 'kept',
            rationale: 'Preserved beta fixed-defect regression test',
            legacyCaseId: 'swift:AgentDeckTests.Legacy/testBetaRegression',
            newCases: [
              {
                id: 'node:beta:Tests/BetaTests/beta.test.mjs::beta boundary regression check',
                layer: 'node',
                target: 'Tests/BetaTests',
              },
            ],
            unexpectedSkips: 0,
          },
        ],
      },
    ],
  }, null, 2), 'utf8')

  // Minimal valid L4 XCUITest project + all 4 P0 workflow declarations
  await writeFile(join(dir, 'UITests/AgentDeckUITests.xcodeproj/project.pbxproj'), '// mini pbxproj\n', 'utf8')
  const p0Stubs = [
    ['FirstLaunchOnboardingUITests.swift', 'FirstLaunchOnboardingUITests', 'testFirstLaunch'],
    ['QuickSwitcherKeyboardUITests.swift', 'QuickSwitcherKeyboardUITests', 'testQuickSwitcher'],
    ['DraftsAndSendUITests.swift', 'DraftsAndSendUITests', 'testDraftsAndSend'],
    ['SettingsModifyRestartUITests.swift', 'SettingsModifyRestartUITests', 'testSettingsRestart'],
  ]
  for (const [fileName, cls, fn] of p0Stubs) {
    await writeFile(
      join(dir, 'UITests/AgentDeckUITests', fileName),
      `import XCTest\nfinal class ${cls}: L4UITestCase {\n  func ${fn}() {}\n}\n`,
      'utf8',
    )
  }

  // Initialize git repo so `affected` mode has a real base ref
  runGit(dir, ['init', '-b', 'main'])
  runGit(dir, ['add', '.'])
  runGit(dir, ['commit', '-m', 'initial'])

  // Modify ONLY src/alpha.mjs on a feature change (so `affected` selects only node:alpha!)
  await writeFile(join(dir, 'src/alpha.mjs'), 'export const alpha = () => "v2"\n', 'utf8')

  return {
    nodeSuites: [
      { id: 'node:alpha', target: 'Tests/AlphaTests' },
      { id: 'node:beta', target: 'Tests/BetaTests' },
    ],
    requiredSuites: ['node:alpha', 'node:beta'],
  }
}

test('P0 interactive workflow checklist verifies all 4 P0 L4 workflows statically without launching L4 or real models', async t => {
  const realChecklist = await verifyP0InteractiveChecklist({ cwd: repoRoot })

  assert.equal(realChecklist.ok, true)
  assert.equal(realChecklist.status, 'passed')
  assert.equal(realChecklist.total, 4)
  assert.equal(realChecklist.covered, 4)
  assert.equal(realChecklist.coveragePct, 100)
  // PR gate NEVER runs L4 desktop app or real models — passedInRun stays 0 with explicit not_run_in_pr status
  assert.equal(realChecklist.passedInRun, 0)
  assert.equal(realChecklist.executedInPr, false)
  assert.equal(realChecklist.desktopAppLaunched, false)
  assert.equal(realChecklist.realModelsInvoked, false)
  assert.equal(CANONICAL_P0_L4_WORKFLOWS.length, 4)

  const workflowIds = realChecklist.workflows.map(w => w.id)
  assert.deepEqual(workflowIds, [
    'first-launch-onboarding',
    'quick-switcher-jump-retry',
    'command-draft-confirm-cancel',
    'settings-modify-restart',
  ])
  for (const wf of realChecklist.workflows) {
    assert.equal(wf.covered, true, `expected ${wf.id} to be covered`)
    assert.equal(wf.passedInRun, false)
    assert.equal(wf.runStatus, 'not_run_in_pr')
    assert.ok(wf.discoveredCaseIds.length >= 1, `expected at least 1 L4 case for ${wf.id}`)
  }

  // Negative check: removing one P0 L4 test file causes checklist failure
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-pr-p0-missing-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await cp(join(repoRoot, 'UITests/AgentDeckUITests.xcodeproj'), join(dir, 'UITests/AgentDeckUITests.xcodeproj'), { recursive: true })
  await cp(join(repoRoot, 'UITests/AgentDeckUITests'), join(dir, 'UITests/AgentDeckUITests'), { recursive: true })
  await rm(join(dir, 'UITests/AgentDeckUITests/DraftsAndSendUITests.swift'))

  const missingChecklist = await verifyP0InteractiveChecklist({ cwd: dir })
  assert.equal(missingChecklist.ok, false)
  assert.equal(missingChecklist.status, 'failed')
  assert.equal(missingChecklist.total, 4)
  assert.equal(missingChecklist.covered, 3)
  assert.equal(missingChecklist.coveragePct, 75)
  assert.equal(missingChecklist.desktopAppLaunched, false)
  assert.ok(
    missingChecklist.failures.some(
      f => f.code === 'p0_workflow_missing' && f.workflowId === 'command-draft-confirm-cancel',
    ),
    'expected failure specifically naming missing command-draft-confirm-cancel P0 workflow',
  )
})

test('full PR gate catches a fault missed by a partial affected run and rejects partial affected reports', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-pr-affected-contrast-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { nodeSuites, requiredSuites } = await createMiniPrGateFixture(dir, { betaFails: true })

  // 1. Local `affected` run only executes node:alpha -> PASSES while missing the fault in node:beta!
  const affectedRun = await runUnifiedTests({
    cwd: dir,
    affected: true,
    affectedBase: 'main',
    nodeSuites,
    includeScenarioCoverage: false,
    manifestOut: join(dir, 'out-affected/manifest.json'),
    runOut: join(dir, 'out-affected/run-summary.json'),
    htmlOut: join(dir, 'out-affected/report.html'),
    quiet: true,
  })
  assert.equal(affectedRun.exitCode, 0, 'partial affected run passes because node:beta was not selected')
  assert.equal(affectedRun.report.selection.mode, 'affected')
  assert.equal(affectedRun.report.selection.isPartial, true)
  assert.equal(affectedRun.report.selection.fullPassProof, false)

  // Evaluating that passing partial affected run through evaluatePrGate MUST still reject it!
  const rejectedPartial = evaluatePrGate({
    manifest: affectedRun.manifest,
    runReport: affectedRun.report,
    requiredSuites,
  })
  assert.equal(rejectedPartial.overallStatus, 'failed')
  assert.notEqual(rejectedPartial.exitCode, 0)
  assert.ok(
    rejectedPartial.failures.some(f => f.code === 'partial_scope_not_allowed'),
    'PR gate must explicitly reject partial/affected run reports',
  )

  // 2. Full PR gate ignores local affected selection, runs BOTH node:alpha and node:beta, and catches the fault!
  const prOutDir = join(dir, 'out-pr')
  const prResult = await runPrGate({
    cwd: dir,
    outDir: prOutDir,
    nodeSuites,
    requiredSuites,
    runSwiftSuites: false,
    coverage: 'none',
    quiet: true,
  })

  assert.equal(prResult.report.selection.mode, 'pr_full_l1_l3')
  assert.equal(prResult.report.selection.isPartial, false)
  assert.equal(prResult.report.overallStatus, 'failed')
  assert.notEqual(prResult.exitCode, 0)

  // Independent suite execution: node:alpha still executed & passed even though node:beta failed!
  const alphaSuite = prResult.report.suites.find(s => s.id === 'node:alpha')
  const betaSuite = prResult.report.suites.find(s => s.id === 'node:beta')
  assert.equal(alphaSuite?.status, 'passed')
  assert.equal(betaSuite?.status, 'failed')

  // Sanitized JSON + HTML artifacts written and reproduce command retained
  const jsonOnDisk = JSON.parse(await readFile(join(prOutDir, 'pr-gate-report.json'), 'utf8'))
  const htmlOnDisk = await readFile(join(prOutDir, 'pr-gate-report.html'), 'utf8')
  assert.equal(jsonOnDisk.overallStatus, 'failed')
  assert.equal(jsonOnDisk.redacted, true)
  assert.ok(jsonOnDisk.reproduceCommand.includes('run-pr-gate.mjs'))
  assert.match(htmlOnDisk, /node:beta/)
  assert.match(htmlOnDisk, /Deliberate beta regression failure/)
})

test('clean PR gate passes all 5 coverage categories separately (covered vs passedInRun) with full isolation', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-pr-clean-pass-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const { nodeSuites, requiredSuites } = await createMiniPrGateFixture(dir)
  const outDir = join(dir, 'out-pr')

  const result = await runPrGate({
    cwd: dir,
    outDir,
    nodeSuites,
    requiredSuites,
    runSwiftSuites: false,
    coverage: 'none',
    quiet: true,
  })

  assert.equal(result.exitCode, 0, `expected clean PR gate pass, got failures: ${JSON.stringify(result.report.failures, null, 2)}`)
  assert.equal(result.report.overallStatus, 'passed')
  assert.equal(result.report.selection.mode, 'pr_full_l1_l3')
  assert.equal(result.report.selection.isPartial, false)
  assert.equal(result.report.selection.fullPassProof, true)
  assert.equal(result.report.selection.l4ExecutedInPr, false)
  assert.equal(result.report.environmentIsolation.disallowRealModels, true)
  assert.equal(result.report.environmentIsolation.stealsForegroundFocus, false)
  assert.equal(result.report.environmentIsolation.desktopL4Launched, false)

  const cats = result.report.coverageCategories
  // 1. Supported harness normal states
  assert.equal(cats.supportedHarnessNormalStates.total, 2)
  assert.equal(cats.supportedHarnessNormalStates.covered, 2)
  assert.equal(cats.supportedHarnessNormalStates.passedInRun, 2)
  // 2. Declared key boundaries (2 keyBoundaries + 2 unobservableSignals)
  assert.equal(cats.declaredKeyBoundaries.total, 4)
  assert.equal(cats.declaredKeyBoundaries.covered, 4)
  assert.equal(cats.declaredKeyBoundaries.passedInRun, 4)
  // 3. Independent monitoring entries
  assert.equal(cats.independentMonitoringEntries.total, 2)
  assert.equal(cats.independentMonitoringEntries.covered, 2)
  assert.equal(cats.independentMonitoringEntries.passedInRun, 2)
  // 4. P0 interactive workflows (statically verified, NOT run in PR!)
  assert.equal(cats.p0InteractiveWorkflows.total, 4)
  assert.equal(cats.p0InteractiveWorkflows.covered, 4)
  assert.equal(cats.p0InteractiveWorkflows.passedInRun, 0)
  assert.equal(cats.p0InteractiveWorkflows.executedInPr, false)
  assert.equal(cats.p0InteractiveWorkflows.desktopAppLaunched, false)
  // 5. Fixed-defect regressions (migration ledger)
  assert.equal(cats.fixedDefectRegressions.total, 2)
  assert.equal(cats.fixedDefectRegressions.covered, 2)
  assert.equal(cats.fixedDefectRegressions.passedInRun, 2)
  assert.equal(cats.fixedDefectRegressions.ok, true)
})

test('all 5 fault modes fail PR gate while independent suites continue and sanitized JSON/HTML + reproduce commands are retained', async t => {
  // Fault 1: Assertion failure + secret/personal path sanitization
  {
    const dir = await mkdtemp(join(tmpdir(), 'agentdeck-pr-fault-assert-'))
    t.after(() => rm(dir, { recursive: true, force: true }))
    const { nodeSuites, requiredSuites } = await createMiniPrGateFixture(dir, {
      betaFails: true,
      secretInFailureLog: true,
    })
    const outDir = join(dir, 'out')
    const res = await runPrGate({
      cwd: dir,
      outDir,
      nodeSuites,
      requiredSuites,
      runSwiftSuites: false,
      coverage: 'none',
      quiet: true,
    })

    assert.notEqual(res.exitCode, 0)
    assert.equal(res.report.overallStatus, 'failed')
    assert.equal(res.report.suites.find(s => s.id === 'node:alpha')?.status, 'passed', 'independent suite alpha must still pass')
    assert.ok(res.report.failures.some(f => f.code === 'test_case_failed'))

    const rawJson = await readFile(join(outDir, 'pr-gate-report.json'), 'utf8')
    const rawHtml = await readFile(join(outDir, 'pr-gate-report.html'), 'utf8')
    assert.doesNotMatch(rawJson, /\/Users\/alice/, 'personal path must be redacted in JSON')
    assert.doesNotMatch(rawJson, /sk-live-secret/, 'API token must be redacted in JSON')
    assert.doesNotMatch(rawHtml, /\/Users\/alice/, 'personal path must be redacted in HTML')
    assert.doesNotMatch(rawHtml, /sk-live-secret/, 'API token must be redacted in HTML')
    assert.match(rawJson, /run-pr-gate\.mjs/)
    assert.match(rawHtml, /run-pr-gate\.mjs/)
  }

  // Fault 2: Required case skipped
  {
    const dir = await mkdtemp(join(tmpdir(), 'agentdeck-pr-fault-skip-'))
    t.after(() => rm(dir, { recursive: true, force: true }))
    const { nodeSuites, requiredSuites } = await createMiniPrGateFixture(dir, { betaSkips: true })
    const outDir = join(dir, 'out')
    const res = await runPrGate({
      cwd: dir,
      outDir,
      nodeSuites,
      requiredSuites,
      runSwiftSuites: false,
      coverage: 'none',
      quiet: true,
    })

    assert.notEqual(res.exitCode, 0)
    assert.equal(res.report.overallStatus, 'failed')
    assert.equal(res.report.suites.find(s => s.id === 'node:alpha')?.status, 'passed')
    assert.ok(res.report.failures.some(f => f.code === 'required_case_skipped'))
    assert.ok(await readFile(join(outDir, 'pr-gate-report.json'), 'utf8'))
    assert.ok(await readFile(join(outDir, 'pr-gate-report.html'), 'utf8'))
  }

  // Fault 3: Process interruption (SIGKILL)
  {
    const dir = await mkdtemp(join(tmpdir(), 'agentdeck-pr-fault-interrupt-'))
    t.after(() => rm(dir, { recursive: true, force: true }))
    const { nodeSuites, requiredSuites } = await createMiniPrGateFixture(dir, { betaInterrupts: true })
    const outDir = join(dir, 'out')
    const res = await runPrGate({
      cwd: dir,
      outDir,
      nodeSuites,
      requiredSuites,
      runSwiftSuites: false,
      coverage: 'none',
      quiet: true,
    })

    assert.notEqual(res.exitCode, 0)
    assert.equal(res.report.overallStatus, 'failed')
    assert.equal(res.report.suites.find(s => s.id === 'node:alpha')?.status, 'passed')
    assert.ok(
      res.report.failures.some(f => f.code === 'process_interrupted' || f.code === 'case_not_started'),
      `expected process_interrupted/case_not_started failure, got: ${JSON.stringify(res.report.failures.map(f => f.code))}`,
    )
    assert.ok(await readFile(join(outDir, 'pr-gate-report.html'), 'utf8'))
  }

  // Fault 4: Missing required suite
  {
    const dir = await mkdtemp(join(tmpdir(), 'agentdeck-pr-fault-missing-suite-'))
    t.after(() => rm(dir, { recursive: true, force: true }))
    const { nodeSuites } = await createMiniPrGateFixture(dir)
    const outDir = join(dir, 'out')
    const res = await runPrGate({
      cwd: dir,
      outDir,
      nodeSuites,
      requiredSuites: ['node:alpha', 'node:beta', 'node:missing-required'],
      runSwiftSuites: false,
      coverage: 'none',
      quiet: true,
    })

    assert.notEqual(res.exitCode, 0)
    assert.equal(res.report.overallStatus, 'failed')
    assert.equal(res.report.suites.find(s => s.id === 'node:alpha')?.status, 'passed')
    assert.equal(res.report.suites.find(s => s.id === 'node:beta')?.status, 'passed')
    assert.ok(
      res.report.failures.some(f => f.code === 'required_suite_missing' && f.suiteId === 'node:missing-required'),
    )
  }

  // Fault 5: Missing harness entry declaration
  {
    const dir = await mkdtemp(join(tmpdir(), 'agentdeck-pr-fault-missing-entry-'))
    t.after(() => rm(dir, { recursive: true, force: true }))
    const { nodeSuites, requiredSuites } = await createMiniPrGateFixture(dir, {
      missingHarnessEntryDeclaration: true,
    })
    const outDir = join(dir, 'out')
    const res = await runPrGate({
      cwd: dir,
      outDir,
      nodeSuites,
      requiredSuites,
      runSwiftSuites: false,
      coverage: 'none',
      quiet: true,
    })

    assert.notEqual(res.exitCode, 0)
    assert.equal(res.report.overallStatus, 'failed')
    assert.equal(res.report.suites.find(s => s.id === 'node:alpha')?.status, 'passed')
    assert.equal(res.report.suites.find(s => s.id === 'node:beta')?.status, 'passed')
    assert.ok(
      res.report.failures.some(
        f => f.category === 'scenario_coverage' && f.entryId === 'independent_scan',
      ),
      `expected scenario coverage failure for missing independent_scan entry, got: ${JSON.stringify(res.report.failures)}`,
    )
    assert.equal(res.report.coverageCategories.independentMonitoringEntries.covered, 1)
    assert.equal(res.report.coverageCategories.independentMonitoringEntries.total, 2)
  }
})

test('Swift and Node coverage are reported strictly separately with uncollected gaps visible and staged 90%/85% target checks (never merged)', () => {
  const baseRunReport = {
    commit: 'abc1234',
    selection: { mode: 'full', isPartial: false, fullPassProof: true },
    summary: { total: 2, passed: 2, failed: 0, skipped: 0, not_started: 0, interrupted: 0, environment_error: 0, flaky: 0, suitesTotal: 2, suitesPassed: 2, suitesFailed: 0, suitesMissing: 0 },
    suites: [
      { id: 'swift:AgentDeckUnitTests', layer: 'L1', status: 'passed', expectedCases: 1, counts: { passed: 1 } },
      { id: 'node:agent-monitor', layer: 'node', status: 'passed', expectedCases: 1, counts: { passed: 1 } },
    ],
    cases: [
      { id: 'swift:AgentDeckUnitTests.A/test1', suite: 'swift:AgentDeckUnitTests', layer: 'L1', status: 'passed' },
      { id: 'node:agent-monitor:a.test.mjs::t1', suite: 'node:agent-monitor', layer: 'node', status: 'passed' },
    ],
  }

  // Swift has 95% on 10,000 lines (with 1 uncollected module); Node has 60% on 100 lines (with 1 uncollected module).
  // A merged number would be ~94.6% and hide Node's 60% gap — strictly forbidden!
  const swiftCoverage = {
    language: 'swift',
    coreBusiness: {
      status: 'incomplete',
      hasUncollectedGaps: true,
      coveredLines: 9500,
      executableLines: 10000,
      uncoveredLines: 500,
      lineCoveragePct: 95,
      targetPct: 90,
      gapToTargetPct: 0,
      meetsTarget: false,
      uncollectedModules: ['AgentDeck'],
      uncollectedFiles: ['Sources/AgentDeck/AgentDeckMain.swift'],
    },
    modules: [
      { id: 'AgentDeckDomain', name: 'AgentDeckDomain', status: 'collected', coveredLines: 9500, executableLines: 10000, uncoveredLines: 500, lineCoveragePct: 95, targetPct: 90, gapToTargetPct: 0, meetsTarget: true, uncollectedFileCount: 0, uncollectedFiles: [] },
      { id: 'AgentDeck', name: 'AgentDeck', status: 'uncollected', coveredLines: 0, executableLines: 0, uncoveredLines: 0, lineCoveragePct: null, targetPct: 90, gapToTargetPct: 90, meetsTarget: false, uncollectedFileCount: 1, uncollectedFiles: ['Sources/AgentDeck/AgentDeckMain.swift'] },
    ],
    newBusinessLines: {
      status: 'applicable',
      baseRef: 'origin/main',
      coveredLines: 70,
      executableLines: 100,
      uncoveredLines: 30,
      lineCoveragePct: 70,
      targetPct: 85,
      gapToTargetPct: 15,
      meetsTarget: false,
    },
  }

  const nodeCoverage = {
    language: 'node',
    status: 'incomplete',
    summary: {
      business: {
        status: 'incomplete',
        moduleCount: 3,
        collectedCount: 2,
        uncollectedCount: 1,
        uncollectedModules: ['Vendor/agent-monitor/agentdeck-fast-scanners.mjs'],
        coveredLines: 60,
        executableLines: 100,
        uncoveredLines: 40,
        lineCoveragePct: 60,
        targetPct: 90,
        gapToTargetPct: 30,
        meetsTarget: false,
      },
      byRole: {},
    },
    newBusinessLines: {
      status: 'measured',
      baseRef: 'origin/main',
      coveredLines: 18,
      executableLines: 20,
      uncoveredLines: 2,
      lineCoveragePct: 90,
      targetPct: 85,
      gapToTargetPct: 0,
      meetsTarget: true,
    },
    modules: [
      { path: 'Vendor/agent-monitor/agentdeck-fast-scanners.mjs', role: 'scanner', roleLabel: 'Scanners', status: 'uncollected', coveredLines: 0, executableLines: 40, uncoveredLines: 40, lineCoveragePct: null, targetPct: 90, gapToTargetPct: 90, meetsTarget: false },
    ],
  }

  const swiftBaseline = { coreBusiness: { lineCoveragePct: 88.8 }, metadata: { commit: 'base1' } }
  const nodeBaseline = { summary: { business: { lineCoveragePct: 90.53 } }, commit: 'base1' }

  // Stage 1: observe — gate passes test execution, while exposing separate Swift & Node gaps + baselines
  const observeReport = evaluatePrGate({
    runReport: baseRunReport,
    requiredSuites: ['swift:AgentDeckUnitTests', 'node:agent-monitor'],
    requireScenarioCoverage: false,
    requireP0Checklist: false,
    swiftCoverage,
    nodeCoverage,
    swiftBaseline,
    nodeBaseline,
    coverageStage: 'observe',
  })

  assert.equal(observeReport.overallStatus, 'passed')
  assert.equal(observeReport.coverage.combinedCoverageForbidden, true)
  assert.equal(observeReport.coverage.combinedLineCoveragePct, undefined)
  assert.equal(observeReport.coverage.totalLineCoveragePct, undefined)

  // Swift & Node metrics strictly separate
  assert.equal(observeReport.coverage.languages.swift.coreBusiness.lineCoveragePct, 95)
  assert.deepEqual(observeReport.coverage.languages.swift.uncollectedModules, ['AgentDeck'])
  assert.equal(observeReport.coverage.languages.swift.baselineComparison.baselinePct, 88.8)
  assert.equal(observeReport.coverage.languages.swift.baselineComparison.deltaFromBaselinePct, 6.2)
  assert.equal(observeReport.coverage.languages.swift.newBusinessLines.lineCoveragePct, 70)

  assert.equal(observeReport.coverage.languages.node.coreBusiness.lineCoveragePct, 60)
  assert.deepEqual(observeReport.coverage.languages.node.uncollectedModules, ['Vendor/agent-monitor/agentdeck-fast-scanners.mjs'])
  assert.equal(observeReport.coverage.languages.node.baselineComparison.baselinePct, 90.53)
  assert.equal(observeReport.coverage.languages.node.baselineComparison.deltaFromBaselinePct, -30.53)
  assert.equal(observeReport.coverage.languages.node.newBusinessLines.lineCoveragePct, 90)

  const html = renderPrGateHtmlReport(observeReport)
  assert.match(html, /data-combined-coverage-forbidden="true"/)
  assert.match(html, /id="swift-coverage"/)
  assert.match(html, /id="node-coverage"/)
  assert.match(html, /AgentDeckMain\.swift|AgentDeck/)
  assert.match(html, /agentdeck-fast-scanners\.mjs/)
  const md = formatPrGateMarkdownSummary(observeReport)
  assert.match(md, /\*\*Swift\*\*/)
  assert.match(md, /\*\*Node\*\*/)

  // Stage 2: enforce_new — fails Swift's 70% new business lines (<85%), while Node's 90% passes
  const enforceNewReport = evaluatePrGate({
    runReport: baseRunReport,
    requiredSuites: ['swift:AgentDeckUnitTests', 'node:agent-monitor'],
    requireScenarioCoverage: false,
    requireP0Checklist: false,
    swiftCoverage,
    nodeCoverage,
    coverageStage: 'enforce_new',
  })
  assert.equal(enforceNewReport.overallStatus, 'failed')
  assert.ok(enforceNewReport.failures.some(f => f.code === 'swift_new_coverage_below_target'))
  assert.ok(!enforceNewReport.failures.some(f => f.code === 'node_new_coverage_below_target'))

  // Stage 3: enforce_all — Swift's 95% CANNOT mask Node's 60% or Swift's uncollected AgentDeck gap!
  const enforceAllReport = evaluatePrGate({
    runReport: baseRunReport,
    requiredSuites: ['swift:AgentDeckUnitTests', 'node:agent-monitor'],
    requireScenarioCoverage: false,
    requireP0Checklist: false,
    swiftCoverage,
    nodeCoverage,
    coverageStage: 'enforce_all',
  })
  assert.equal(enforceAllReport.overallStatus, 'failed')
  assert.ok(enforceAllReport.failures.some(f => f.code === 'swift_core_coverage_below_target'))
  assert.ok(enforceAllReport.failures.some(f => f.code === 'node_core_coverage_below_target'))
})

test('CLI run-pr-gate.mjs is reusable locally & in CI, sets AGENTDECK_DISALLOW_REAL_MODELS=1, and writes JSON/HTML/Markdown reports', async t => {
  const cliPath = fileURLToPath(new URL('../../scripts/testing/run-pr-gate.mjs', import.meta.url))

  const helpRun = spawnSync(process.execPath, [cliPath, '--help'], {
    cwd: repoRoot,
    encoding: 'utf8',
  })
  assert.equal(helpRun.status, 0, `expected --help exit 0, stderr=${helpRun.stderr}`)
  assert.match(helpRun.stdout, /run-pr-gate\.mjs/)

  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-pr-cli-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await createMiniPrGateFixture(dir)

  const outDir = join(dir, 'cli-out')
  const summaryPath = join(dir, 'step-summary.md')
  const env = { ...process.env }
  delete env.AGENTDECK_DISALLOW_REAL_MODELS

  const cliRun = spawnSync(
    process.execPath,
    [
      cliPath,
      '--cwd', dir,
      '--base', 'main',
      '--no-swift',
      '--coverage', 'none',
      '--node-suite', 'node:alpha=Tests/AlphaTests',
      '--node-suite', 'node:beta=Tests/BetaTests',
      '--out-dir', outDir,
      '--step-summary', summaryPath,
      '--json',
    ],
    { cwd: repoRoot, encoding: 'utf8', env },
  )

  assert.equal(cliRun.status, 0, `CLI failed: stdout=${cliRun.stdout}\nstderr=${cliRun.stderr}`)
  const parsed = JSON.parse(cliRun.stdout)
  assert.equal(parsed.overallStatus, 'passed')
  assert.equal(parsed.environmentIsolation.disallowRealModels, true)
  assert.equal(parsed.redacted, true)

  const html = await readFile(join(outDir, 'pr-gate-report.html'), 'utf8')
  const md = await readFile(summaryPath, 'utf8')
  assert.match(html, /AgentDeck PR Full L1–L3 Gate/)
  assert.match(md, /Five Required Coverage Categories/)
  assert.match(md, /Strictly Separate, Never Merged/)
})

test('.github/workflows/pr-tests.yml is valid YAML with pull_request + workflow_dispatch + workflow_call triggers and sanitized artifact upload', async () => {
  const workflowPath = join(repoRoot, '.github/workflows/pr-tests.yml')
  const rawYaml = await readFile(workflowPath, 'utf8')

  const parseRes = spawnSync(
    '/usr/bin/ruby',
    ['-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.safe_load(File.read(ARGV[0])))', workflowPath],
    { encoding: 'utf8' },
  )
  assert.equal(parseRes.status, 0, `YAML parse failed: ${parseRes.stderr}`)
  const parsed = JSON.parse(parseRes.stdout)

  // YAML 1.1 parsers may parse bare `on:` as boolean true or string "on"
  const triggers = parsed.on ?? parsed['true'] ?? parsed[true]
  assert.ok(triggers && typeof triggers === 'object', 'workflow must define triggers')
  assert.ok('pull_request' in triggers, 'workflow must trigger on pull_request')
  assert.ok('workflow_dispatch' in triggers, 'workflow must support workflow_dispatch')
  assert.ok('workflow_call' in triggers, 'workflow must be reusable via workflow_call')

  const jobs = parsed.jobs ?? {}
  const jobEntries = Object.values(jobs)
  assert.ok(jobEntries.length >= 1, 'workflow must define at least one job')
  const gateJob = jobEntries[0]
  assert.match(String(gateJob['runs-on']), /macos/, 'PR gate job must run on macOS')

  const steps = gateJob.steps ?? []
  const checkoutStep = steps.find(s => String(s.uses ?? '').startsWith('actions/checkout@'))
  assert.ok(checkoutStep, 'workflow must checkout repo')
  assert.equal(checkoutStep.with?.['fetch-depth'], 0, 'checkout must use fetch-depth: 0 for base diff coverage')

  const runGateStep = steps.find(s => String(s.run ?? '').includes('scripts/testing/run-pr-gate.mjs'))
  assert.ok(runGateStep, 'workflow must invoke scripts/testing/run-pr-gate.mjs')
  const combinedEnv = { ...(parsed.env ?? {}), ...(gateJob.env ?? {}), ...(runGateStep.env ?? {}) }
  assert.equal(String(combinedEnv.AGENTDECK_DISALLOW_REAL_MODELS), '1', 'workflow must enforce AGENTDECK_DISALLOW_REAL_MODELS=1')

  const uploadStep = steps.find(s => String(s.uses ?? '').startsWith('actions/upload-artifact@'))
  assert.ok(uploadStep, 'workflow must upload sanitized report artifacts')
  assert.equal(uploadStep.if, 'always()', 'artifact upload must run with if: always() so failure reports are retained')
  const uploadPath = String(uploadStep.with?.path ?? '')
  assert.match(uploadPath, /pr-gate/, 'artifact upload must include pr-gate JSON/HTML reports')

  // Must NOT launch L4 desktop UI tests or alter branch protection in PR workflow
  assert.doesNotMatch(rawYaml, /--layer\s+L4|--all-layers|xcodebuild/i, 'PR workflow must never launch L4 desktop tests')
  assert.doesNotMatch(rawYaml, /branch-protection|branches\/.*\/protection/i, 'PR workflow must not configure branch protection (deferred to #122)')
})
