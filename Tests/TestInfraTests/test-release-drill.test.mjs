import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtemp, readFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { assertSanitizedPayloadClean } from '../../scripts/testing/github-release-acceptance.mjs'
import {
  BRANCH_PROTECTION_EXIT_CODES,
  DEFAULT_BRANCH_PROTECTION_CONFIG_PATH,
  buildGitHubApiPlan,
  diffLiveAgainstDesired,
  executeBranchProtection,
  loadBranchProtectionConfig,
  validateBranchProtectionConfig,
  validateHumanConfirmationActor,
} from '../../scripts/testing/configure-branch-protection.mjs'
import {
  DRILL_DECISION_PATHS,
  FIVE_COVERAGE_CATEGORY_IDS,
  RELEASE_DRILL_EXIT_CODES,
  auditFiveCoverageCategories,
  auditLanguageBusinessCoverage,
  renderReleaseDrillHtml,
  runFullReleaseDrill,
  runReleaseDecisionDrills,
} from '../../scripts/testing/release-drill.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const configureBranchProtectionCliPath = join(repoRoot, 'scripts/testing/configure-branch-protection.mjs')
const runReleaseDrillCliPath = join(repoRoot, 'scripts/testing/run-release-drill.mjs')

test('Slice 1: runReleaseDecisionDrills verifies all 4 decision paths (pass, wait, manual_skip, and every reject path) across local and GitHub gates without publishing or pushing tags', async () => {
  const result = await runReleaseDecisionDrills({ cwd: repoRoot })

  assert.equal(result.ok, true, `Expected all decision drills to pass, failures: ${JSON.stringify(result.failures)}`)
  assert.equal(result.exitCode, RELEASE_DRILL_EXIT_CODES.PASSED)

  // Strict non-publishing safety invariants
  assert.equal(result.safetyInvariants.publicReleasesCreated, 0)
  assert.equal(result.safetyInvariants.tagsPushed, 0)
  assert.equal(result.safetyInvariants.realModelCalls, 0)
  assert.equal(result.safetyInvariants.personalDataTouched, false)
  assert.equal(result.safetyInvariants.githubSettingsMutated, false)

  // All 4 paths covered and passed
  for (const pathName of DRILL_DECISION_PATHS) {
    assert.ok(result.byPath[pathName], `Missing drill path summary for "${pathName}"`)
    assert.ok(result.byPath[pathName].total >= 1, `Expected >= 1 scenario in path "${pathName}"`)
    assert.equal(result.byPath[pathName].passed, result.byPath[pathName].total, `Path "${pathName}" has failing scenarios`)
  }

  const byId = new Map(result.scenarios.map(s => [s.id, s]))

  // 1. Pass path (GitHub + Local)
  const ghPass = byId.get('github_pass_matched_candidate')
  assert.equal(ghPass?.passed, true)
  assert.equal(ghPass?.decision, 'accepted')
  assert.equal(ghPass?.canPublish, true)
  assert.equal(ghPass?.published, false)
  assert.equal(ghPass?.details.zipSha256Matched, true)
  assert.equal(ghPass?.details.tagTargetMatchesTestedCommit, true)
  assert.equal(ghPass?.details.approvalBypassed, true)

  const localPass = byId.get('local_pass_matched_candidate')
  assert.equal(localPass?.passed, true)
  assert.equal(localPass?.decision, 'eligible')
  assert.equal(localPass?.canPublish, true)
  assert.equal(localPass?.published, false)
  assert.equal(localPass?.details.zipSha256Matched, true)
  assert.equal(localPass?.details.tagTargetMatchesTestedCommit, true)
  assert.equal(localPass?.details.signatureAndVersionVerified, true)

  // 2. Wait path (not_run, environment_blocked, timeout never auto-continues)
  const waitNotRun = byId.get('github_wait_not_run')
  assert.equal(waitNotRun?.passed, true)
  assert.equal(waitNotRun?.decision, 'waiting_for_acceptance')
  assert.equal(waitNotRun?.canPublish, false)

  const waitBlocked = byId.get('github_wait_environment_blocked')
  assert.equal(waitBlocked?.passed, true)
  assert.equal(waitBlocked?.decision, 'waiting_for_acceptance')
  assert.equal(waitBlocked?.canPublish, false)

  const waitTimeout = byId.get('github_wait_timeout_no_auto_continue')
  assert.equal(waitTimeout?.passed, true)
  assert.equal(waitTimeout?.decision, 'waiting_for_acceptance')
  assert.equal(waitTimeout?.canPublish, false)
  assert.equal(waitTimeout?.details.timedOut, true)

  // 3. Manual skip path (GitHub-only valid human approval + passedCount unchanged + local rejects it)
  const ghManualSkip = byId.get('github_manual_skip_valid_human_approval')
  assert.equal(ghManualSkip?.passed, true)
  assert.equal(ghManualSkip?.decision, 'manual_skip')
  assert.equal(ghManualSkip?.canPublish, true)
  assert.equal(ghManualSkip?.published, false)
  assert.equal(ghManualSkip?.details.passedCountPreserved, true)
  assert.equal(ghManualSkip?.details.passedCountIncludesManualSkip, false)
  assert.ok(ghManualSkip?.details.manualSkipCount > 0)

  const localRejectSkip = byId.get('local_reject_github_manual_skip')
  assert.equal(localRejectSkip?.passed, true)
  assert.equal(localRejectSkip?.canPublish, false)
  assert.ok(localRejectSkip?.details.blockedCodes.includes('github_manual_skip_forbidden_locally'))

  // 4. Reject paths (every single required failure scenario verified individually)
  const requiredRejectIds = [
    'reject_wrong_or_swapped_zip_sha256',
    'reject_other_commit_or_task_report',
    'reject_stale_approval_other_zip_commit_task',
    'reject_automated_bot_or_agent_approval',
    'reject_timeout_auto_continue',
    'reject_confirmed_functional_failure_and_retry_hide_approval',
    'reject_local_formal_skip_tests',
    'reject_non_skippable_prerequisite_failure',
  ]
  for (const id of requiredRejectIds) {
    const scenario = byId.get(id)
    assert.ok(scenario, `Missing required reject drill scenario "${id}"`)
    assert.equal(scenario.passed, true, `Reject drill "${id}" failed: ${JSON.stringify(scenario)}`)
    assert.equal(scenario.canPublish, false, `Reject drill "${id}" must NEVER allow publishing`)
    assert.equal(scenario.published, false)
  }

  // Deep check on confirmed functional failure resilience (delete report + rerun + human approval still blocked!)
  const defectScenario = byId.get('reject_confirmed_functional_failure_and_retry_hide_approval')
  assert.equal(defectScenario.details.initialReportRejected, true)
  assert.equal(defectScenario.details.blockedAfterDeletingReportAndRerun, true)
  assert.equal(defectScenario.details.blockedEvenWithHumanApproval, true)
  assert.equal(defectScenario.details.blockedOnPublishVerification, true)
  assert.equal(defectScenario.details.blockedOnLocalRelease, true)

  // Deep check on local formal --skip-tests rejection
  const skipTestsScenario = byId.get('reject_local_formal_skip_tests')
  assert.equal(skipTestsScenario.details.formalSkipTestsBlocked, true)
  assert.equal(skipTestsScenario.details.drillSkipTestsBlocked, true)
  assert.equal(skipTestsScenario.details.dryRunSkipTestsAllowedByPolicy, true)

  // Drill result itself must be completely sanitized
  const cleanCheck = assertSanitizedPayloadClean(result)
  assert.equal(cleanCheck.clean, true, `Leak found in drill result: ${JSON.stringify(cleanCheck.violations)}`)
})

test('Slice 2: auditFiveCoverageCategories verifies 100% coverage across all 5 Spec #70 categories and reports covered vs passedInRun separately', async () => {
  const auditNoRun = await auditFiveCoverageCategories({
    cwd: repoRoot,
    skipBuild: true,
  })

  assert.equal(auditNoRun.ok, true, `Expected all 5 categories 100% covered, failures: ${JSON.stringify(auditNoRun.failures)}`)
  assert.equal(auditNoRun.allCategories100PctCovered, true)
  assert.deepEqual(Object.keys(auditNoRun.categories), [...FIVE_COVERAGE_CATEGORY_IDS])

  for (const id of FIVE_COVERAGE_CATEGORY_IDS) {
    const cat = auditNoRun.categories[id]
    assert.ok(cat, `Missing coverage category "${id}"`)
    assert.ok(cat.total > 0, `Category "${id}" must have total > 0`)
    assert.equal(cat.covered, cat.total, `Category "${id}" must be 100% covered (${cat.covered}/${cat.total})`)
    assert.equal(cat.coveragePct, 100)
    assert.equal(cat.meets100PctCoverage, true)
    // Without a runSummary/l4Report, passedInRun must stay 0 (separate from covered!)
    assert.equal(cat.passedInRun, 0, `Category "${id}" must report passedInRun=0 separately when no run report was supplied`)
    assert.equal(cat.passedPct, 0)
    assert.ok(typeof cat.reproduceCommand === 'string' && cat.reproduceCommand.length > 0)
  }

  // With an L4 report containing 3 passed + 1 failed P0 workflow, p0InteractiveWorkflows reports covered=4 (100%) and passedInRun=3 (75%) separately!
  const auditWithPartialL4 = await auditFiveCoverageCategories({
    cwd: repoRoot,
    skipBuild: true,
    l4Report: {
      requiredP0Workflows: [
        { id: 'first-launch-onboarding', status: 'passed', stable: true },
        { id: 'quick-switcher-keyboard', status: 'passed', stable: true },
        { id: 'drafts-and-send', status: 'passed', stable: true },
        { id: 'settings-modify-restart', status: 'failed', stable: false },
      ],
    },
  })
  const p0 = auditWithPartialL4.categories.p0InteractiveWorkflows
  assert.equal(p0.total, 4)
  assert.equal(p0.covered, 4)
  assert.equal(p0.coveragePct, 100)
  assert.equal(p0.passedInRun, 3)
  assert.equal(p0.passedPct, 75)
})

test('Slice 3: auditLanguageBusinessCoverage reports Swift and Node separately against 90%/85% targets and explicitly lists uncollected modules', async () => {
  const baselineAudit = await auditLanguageBusinessCoverage({ cwd: repoRoot })

  assert.equal(baselineAudit.languagesSeparated, true)
  assert.deepEqual(baselineAudit.targets, { coreBusinessPct: 90, newBusinessPct: 85 })

  // Swift baseline check
  assert.equal(baselineAudit.swift.language, 'swift')
  assert.equal(baselineAudit.swift.source, 'committed_baseline')
  assert.equal(baselineAudit.swift.coreBusiness.targetPct, 90)
  assert.equal(baselineAudit.swift.newBusinessLines.targetPct, 85)
  assert.equal(typeof baselineAudit.swift.coreBusiness.lineCoveragePct, 'number')
  // Committed Swift baseline has explicit uncollected AgentDeck startup files — must be listed explicitly!
  assert.equal(baselineAudit.swift.hasUncollectedGaps, true)
  assert.ok(baselineAudit.swift.uncollectedModules.includes('AgentDeck'))
  assert.ok(baselineAudit.swift.uncollectedFiles.length >= 1)

  // Node baseline check (separate from Swift!)
  assert.equal(baselineAudit.node.language, 'node')
  assert.equal(baselineAudit.node.source, 'committed_baseline')
  assert.equal(baselineAudit.node.coreBusiness.targetPct, 90)
  assert.equal(baselineAudit.node.newBusinessLines.targetPct, 85)
  assert.equal(typeof baselineAudit.node.coreBusiness.lineCoveragePct, 'number')
  assert.equal(baselineAudit.node.coreBusiness.meetsTarget, true)
  assert.ok(Array.isArray(baselineAudit.node.uncollectedModules))

  // Fresh run override takes precedence over committed baselines & handles uncollected modules explicitly
  const freshAudit = await auditLanguageBusinessCoverage({
    cwd: repoRoot,
    swiftCoverage: {
      language: 'swift',
      coreBusiness: {
        status: 'collected',
        hasUncollectedGaps: false,
        coveredLines: 950,
        executableLines: 1000,
        uncoveredLines: 50,
        lineCoveragePct: 95,
        targetPct: 90,
        gapToTargetPct: 0,
        meetsTarget: true,
        uncollectedModules: [],
        uncollectedFiles: [],
      },
      newBusinessLines: {
        status: 'measured',
        coveredLines: 88,
        executableLines: 100,
        uncoveredLines: 12,
        lineCoveragePct: 88,
        targetPct: 85,
        gapToTargetPct: 0,
        meetsTarget: true,
      },
    },
    nodeCoverage: {
      language: 'node',
      status: 'incomplete',
      summary: {
        business: {
          status: 'incomplete',
          coveredLines: 180,
          executableLines: 200,
          uncoveredLines: 20,
          lineCoveragePct: 90,
          targetPct: 90,
          gapToTargetPct: 0,
          meetsTarget: false,
          uncollectedCount: 1,
          uncollectedModules: ['Vendor/agent-monitor/agentdeck-fast-scanners.mjs'],
        },
      },
      newBusinessLines: {
        status: 'no_changes',
        coveredLines: 0,
        executableLines: 0,
        uncoveredLines: 0,
        lineCoveragePct: null,
        targetPct: 85,
        meetsTarget: null,
      },
    },
  })

  assert.equal(freshAudit.swift.source, 'fresh_run')
  assert.equal(freshAudit.swift.coreBusiness.meetsTarget, true)
  assert.equal(freshAudit.swift.hasUncollectedGaps, false)
  assert.equal(freshAudit.node.source, 'fresh_run')
  assert.equal(freshAudit.node.hasUncollectedGaps, true)
  assert.deepEqual(freshAudit.node.uncollectedModules, ['Vendor/agent-monitor/agentdeck-fast-scanners.mjs'])
  assert.ok(freshAudit.uncollectedSummary.totalUncollectedModules >= 1)
})

test('Slice 4: configure-branch-protection validates declarative config, supports --dry-run and --verify-only without mutating live GitHub, and refuses automated/agent --apply', async () => {
  const config = await loadBranchProtectionConfig(join(repoRoot, DEFAULT_BRANCH_PROTECTION_CONFIG_PATH))
  const validation = await validateBranchProtectionConfig(config, { cwd: repoRoot })
  assert.equal(validation.ok, true, `Branch protection config validation failed: ${JSON.stringify(validation.errors)}`)

  // Verify exact required status check matches pr-tests.yml job name
  assert.equal(config.branch, 'main')
  assert.deepEqual(config.branchProtection.required_status_checks.contexts, ['Full L1-L3 & Node Gate'])
  assert.equal(config.branchProtection.required_status_checks.strict, true)
  assert.equal(config.branchProtection.enforce_admins, true)
  assert.equal(config.branchProtection.allow_force_pushes, false)
  assert.equal(config.branchProtection.allow_deletions, false)
  assert.equal(config.releaseEnvironment.name, 'release-acceptance-skip-approval')
  assert.equal(config.releaseEnvironment.prevent_self_review, false)
  assert.equal(config.releaseEnvironment.wait_timer, 0)

  // Verify CLI --dry-run succeeds and emits planned API calls without mutating anything
  const dryRunProc = spawnSync(
    process.execPath,
    [configureBranchProtectionCliPath, '--dry-run', '--json'],
    { cwd: repoRoot, encoding: 'utf8' },
  )
  assert.equal(dryRunProc.status, BRANCH_PROTECTION_EXIT_CODES.OK, `dry-run failed: ${dryRunProc.stderr}`)
  const dryRunJson = JSON.parse(dryRunProc.stdout)
  assert.equal(dryRunJson.mode, 'dry-run')
  assert.equal(dryRunJson.mutated, false)
  assert.equal(dryRunJson.configValid, true)
  assert.ok(Array.isArray(dryRunJson.apiPlan) && dryRunJson.apiPlan.length >= 3)
  assert.equal(dryRunJson.apiPlan[0].method, 'PUT')
  assert.equal(dryRunJson.apiPlan[0].endpoint, 'repos/TsichiChang/agent-deck/branches/main/protection')
  assert.equal(dryRunJson.apiPlan[1].endpoint, 'repos/TsichiChang/agent-deck/environments/release-acceptance-skip-approval')
  assert.equal(
    dryRunJson.apiPlan[2].endpoint,
    'repos/TsichiChang/agent-deck/environments/release-acceptance-skip-approval/deployment-branch-policies',
  )

  // Verify --verify-only diff engine detects both compliant and drifted live states
  const plan = buildGitHubApiPlan(config, { reviewerIds: [{ login: 'TsichiChang', id: 1001, type: 'User' }] })
  const compliantLive = {
    branchProtection: {
      required_status_checks: { strict: true, contexts: ['Full L1-L3 & Node Gate'] },
      enforce_admins: { enabled: true },
      allow_force_pushes: { enabled: false },
      allow_deletions: { enabled: false },
    },
    environment: {
      name: 'release-acceptance-skip-approval',
      protection_rules: [
        { type: 'required_reviewers', prevent_self_review: false, reviewers: [{ type: 'User', reviewer: { login: 'TsichiChang', id: 1001, type: 'User' } }] },
      ],
      deployment_branch_policy: { protected_branches: false, custom_branch_policies: true },
    },
    deploymentBranchPolicies: {
      branch_policies: [{ name: 'main', type: 'branch' }],
    },
  }
  const compliantDiff = diffLiveAgainstDesired(config, compliantLive)
  assert.equal(compliantDiff.inSync, true, `Expected compliant diff, got: ${JSON.stringify(compliantDiff.drifts)}`)

  const driftedLive = {
    branchProtection: {
      required_status_checks: { strict: false, contexts: [] },
      enforce_admins: { enabled: false },
      allow_force_pushes: { enabled: true },
      allow_deletions: { enabled: false },
    },
    environment: {
      name: 'release-acceptance-skip-approval',
      protection_rules: [
        { type: 'required_reviewers', prevent_self_review: true, reviewers: [{ type: 'User', reviewer: { login: 'github-actions[bot]', id: 99, type: 'Bot' } }] },
      ],
      deployment_branch_policy: { protected_branches: false, custom_branch_policies: false },
    },
    deploymentBranchPolicies: { branch_policies: [] },
  }
  const driftedDiff = diffLiveAgainstDesired(config, driftedLive)
  assert.equal(driftedDiff.inSync, false)
  assert.ok(driftedDiff.drifts.length >= 5)

  // Verify --apply rejects missing --confirmed-by and automated/bot/agent actors
  const missingActorProc = spawnSync(
    process.execPath,
    [configureBranchProtectionCliPath, '--apply', '--json'],
    { cwd: repoRoot, encoding: 'utf8' },
  )
  assert.equal(missingActorProc.status, BRANCH_PROTECTION_EXIT_CODES.REJECTED)

  for (const forbiddenActor of ['github-actions[bot]', 'codex-agent', 'claude', 'ci-runner', 'automation-bot']) {
    const check = validateHumanConfirmationActor(forbiddenActor)
    assert.equal(check.ok, false, `Expected actor "${forbiddenActor}" to be rejected`)

    const proc = spawnSync(
      process.execPath,
      [configureBranchProtectionCliPath, '--apply', '--confirmed-by', forbiddenActor, '--json'],
      { cwd: repoRoot, encoding: 'utf8' },
    )
    assert.equal(proc.status, BRANCH_PROTECTION_EXIT_CODES.REJECTED, `Expected --apply to reject "${forbiddenActor}"`)
    const parsed = JSON.parse(proc.stdout)
    assert.equal(parsed.mutated, false)
  }

  // Verify --apply refuses even human login when running inside CI / GitHub Actions
  const ciProc = spawnSync(
    process.execPath,
    [configureBranchProtectionCliPath, '--apply', '--confirmed-by', 'TsichiChang', '--json'],
    { cwd: repoRoot, encoding: 'utf8', env: { ...process.env, CI: 'true', GITHUB_ACTIONS: 'true' } },
  )
  assert.equal(ciProc.status, BRANCH_PROTECTION_EXIT_CODES.REJECTED)
  assert.equal(JSON.parse(ciProc.stdout).mutated, false)

  // Verify injected mock apply executes exact planned requests when explicitly confirmed by human outside CI
  const appliedRequests = []
  const mockApplyResult = await executeBranchProtection({
    cwd: repoRoot,
    mode: 'apply',
    confirmedBy: 'TsichiChang',
    env: {},
    resolveReviewers: async () => [{ login: 'TsichiChang', id: 1001, type: 'User' }],
    applyApiRequest: async req => {
      appliedRequests.push(req)
      return { ok: true }
    },
  })
  assert.equal(mockApplyResult.ok, true)
  assert.equal(mockApplyResult.mutated, true)
  assert.equal(mockApplyResult.confirmedBy, 'TsichiChang')
  assert.equal(appliedRequests.length, plan.length)
})

test('Slice 5: run-release-drill CLI produces sanitized JSON + HTML evidence reports with all 4 decision paths, 5 coverage categories, separate Swift/Node coverage, branch protection readiness, and troubleshooting links', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-drill-cli-test-'))
  try {
    const outJsonPath = join(workDir, 'release-drill-report.json')
    const outHtmlPath = join(workDir, 'release-drill-report.html')

    const proc = spawnSync(
      process.execPath,
      [
        runReleaseDrillCliPath,
        '--cwd', repoRoot,
        '--out', outJsonPath,
        '--html-out', outHtmlPath,
        '--skip-build',
      ],
      { cwd: repoRoot, encoding: 'utf8' },
    )
    assert.equal(proc.status, RELEASE_DRILL_EXIT_CODES.PASSED, `run-release-drill CLI failed: ${proc.stderr}\n${proc.stdout}`)

    const jsonRaw = await readFile(outJsonPath, 'utf8')
    const htmlRaw = await readFile(outHtmlPath, 'utf8')
    const report = JSON.parse(jsonRaw)

    assert.equal(report.ok, true)
    assert.equal(report.redacted, true)
    assert.equal(report.safetyInvariants.publicReleasesCreated, 0)
    assert.equal(report.safetyInvariants.tagsPushed, 0)
    assert.equal(report.safetyInvariants.realModelCalls, 0)
    assert.equal(report.safetyInvariants.githubSettingsMutated, false)
    assert.equal(report.decisionDrills.ok, true)
    assert.equal(report.fiveCoverageCategories.allCategories100PctCovered, true)
    assert.equal(report.languageBusinessCoverage.languagesSeparated, true)
    assert.equal(report.branchProtectionReadiness.ok, true)
    assert.equal(report.branchProtectionReadiness.mutated, false)
    assert.ok(Array.isArray(report.troubleshootingLinks) && report.troubleshootingLinks.length >= 3)
    assert.ok(report.troubleshootingLinks.some(l => l.path === 'docs/testing/release-drill-runbook.md'))

    // Verify zero personal paths, secrets, or raw prompts in BOTH JSON and HTML outputs!
    const jsonClean = assertSanitizedPayloadClean(report)
    assert.equal(jsonClean.clean, true, `JSON report leaked sensitive data: ${JSON.stringify(jsonClean.violations)}`)
    const jsonTextClean = assertSanitizedPayloadClean(jsonRaw)
    assert.equal(jsonTextClean.clean, true, `Raw JSON text leaked sensitive data: ${JSON.stringify(jsonTextClean.violations)}`)
    const htmlClean = assertSanitizedPayloadClean(htmlRaw)
    assert.equal(htmlClean.clean, true, `HTML report leaked sensitive data: ${JSON.stringify(htmlClean.violations)}`)

    // Verify HTML renders all key sections cleanly
    assert.match(htmlRaw, /AgentDeck Release Decision &amp; Failure Drill Report/)
    assert.match(htmlRaw, /Full L1-L3 &amp; Node Gate/)
    assert.match(htmlRaw, /release-acceptance-skip-approval/)
    assert.match(htmlRaw, /docs\/testing\/release-drill-runbook\.md/)

    // Verify renderReleaseDrillHtml sanitizes any synthetic personal path / token passed in
    const poisonedReport = {
      ...report,
      notes: ['Sensitive leak /Users/alice/secret with token ghp_1234567890abcdefghij1234567890 and raw_prompt=topsecret'],
    }
    const sanitizedHtml = renderReleaseDrillHtml(poisonedReport, { cwd: repoRoot })
    const poisonedHtmlClean = assertSanitizedPayloadClean(sanitizedHtml)
    assert.equal(poisonedHtmlClean.clean, true, `HTML sanitizer failed: ${JSON.stringify(poisonedHtmlClean.violations)}`)
    assert.ok(!sanitizedHtml.includes('/Users/alice'))
    assert.ok(!sanitizedHtml.includes('ghp_1234567890abcdefghij1234567890'))

    // Verify runbook exists on disk
    const runbookText = await readFile(join(repoRoot, 'docs/testing/release-drill-runbook.md'), 'utf8')
    assert.match(runbookText, /run-release-drill\.mjs/)
    assert.match(runbookText, /configure-branch-protection\.mjs/)
    assert.match(runbookText, /--confirmed-by/)

    // Verify programmatic runFullReleaseDrill also works cleanly
    const directReport = await runFullReleaseDrill({ cwd: repoRoot, skipBuild: true })
    assert.equal(directReport.ok, true)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})
