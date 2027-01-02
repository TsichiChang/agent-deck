#!/usr/bin/env node
import { realpathSync } from 'node:fs'
import { mkdir, readFile, stat, writeFile } from 'node:fs/promises'
import { basename, dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { loadSupportedAcceptanceMatrix } from './acceptance-drivers/index.mjs'
import { REQUIRED_P0_WORKFLOWS } from './l4-release-gate.mjs'
import { DEFAULT_PR_REQUIRED_SUITES } from './pr-gate.mjs'
import {
  computeFileSha256,
  isMinimumNodeVersion,
  normalizeVersion,
  parseSemver,
  parseSha256SumsFile,
} from './release-package-verifier.mjs'
import { sanitizeReport } from './sanitize.mjs'

export const LOCAL_RELEASE_EXIT_CODES = Object.freeze({
  ELIGIBLE: 0,
  BLOCKED: 1,
  INVALID_USAGE: 2,
})

export const VALID_LOCAL_RELEASE_MODES = Object.freeze(['formal', 'drill', 'dry-run'])

export const REQUIRED_PACKAGE_VERIFICATION_STEPS = Object.freeze([
  'source_and_sha256',
  'extract_zip',
  'verify_codesign',
  'verify_info_plist',
  'verify_bundle_resources',
  'verify_bundled_node',
  'verify_no_test_hooks',
  'launch_isolated_app',
  'verify_process_origin',
  'verify_ui_health',
  'verify_bundled_monitor',
  'verify_clean_shutdown',
])

const HEX_SHA256_RE = /^[0-9a-f]{64}$/

function normalizeSha256(raw) {
  if (raw === null || raw === undefined) return null
  const trimmed = String(raw).trim().toLowerCase()
  return trimmed || null
}

function normalizeText(raw) {
  if (raw === null || raw === undefined) return null
  const trimmed = String(raw).trim()
  return trimmed || null
}

function pushReason(list, code, check, message) {
  list.push({ code, check, message })
}

async function loadJsonIfPath(inlineObj, filePath, label) {
  if (inlineObj !== undefined && inlineObj !== null) {
    return { ok: true, data: inlineObj, error: null }
  }
  if (!filePath) {
    return { ok: false, data: null, error: `Missing ${label} report.` }
  }
  try {
    const raw = await readFile(resolve(String(filePath)), 'utf8')
    return { ok: true, data: JSON.parse(raw), error: null }
  } catch (error) {
    return { ok: false, data: null, error: `Failed to read ${label} report (${filePath}): ${error.message}` }
  }
}

export function validateLocalReleaseOptions(options = {}) {
  const mode = options.mode ?? 'formal'
  const skipTests = Boolean(options.skipTests)
  const manualSkipApproval = options.manualSkipApproval ?? null
  const reasons = []

  if (!VALID_LOCAL_RELEASE_MODES.includes(mode)) {
    pushReason(
      reasons,
      'invalid_release_mode',
      'policy',
      `Invalid local release mode "${mode}". Expected one of: ${VALID_LOCAL_RELEASE_MODES.join(', ')}.`,
    )
  }

  if (skipTests && mode !== 'dry-run') {
    pushReason(
      reasons,
      'skip_tests_forbidden_for_formal_release',
      'policy',
      `--skip-tests is only permitted with --dry-run (local trial builds); rejected for mode "${mode}".`,
    )
  }

  if (manualSkipApproval) {
    pushReason(
      reasons,
      'github_manual_skip_forbidden_locally',
      'policy',
      'GitHub human-skip approval cannot unlock local formal releases; local multi-agent real acceptance must pass completely.',
    )
  }

  return {
    ok: reasons.length === 0,
    mode,
    reasons,
  }
}

function verifyPrGateReport(report, { commit, requiredSuites }) {
  const reasons = []
  if (!report || typeof report !== 'object') {
    pushReason(reasons, 'missing_pr_gate_report', 'prGate', 'Missing full L1-L3 PR gate report.')
    return { ok: false, status: 'missing', commit: null, reasons }
  }

  const reportCommit = normalizeText(report.commit)
  if (!reportCommit || reportCommit !== commit) {
    pushReason(
      reasons,
      'pr_gate_commit_mismatch',
      'prGate',
      `PR gate report commit (${reportCommit ?? 'none'}) does not match tested commit (${commit}).`,
    )
  }

  if (report.overallStatus !== 'passed' || report.exitCode !== 0) {
    pushReason(
      reasons,
      'pr_gate_not_passed',
      'prGate',
      `Full L1-L3 PR gate did not pass (status=${report.overallStatus ?? 'unknown'}, exitCode=${report.exitCode ?? 'unknown'}).`,
    )
  }

  const sel = report.selection ?? {}
  if (sel.isPartial === true || sel.mode === 'affected' || sel.fullPassProof !== true) {
    pushReason(
      reasons,
      'pr_gate_partial_selection_forbidden',
      'prGate',
      `PR gate report is partial or lacks fullPassProof (mode=${sel.mode ?? 'unknown'}, isPartial=${String(sel.isPartial)}, fullPassProof=${String(sel.fullPassProof)}).`,
    )
  }

  const summary = report.summary ?? {}
  for (const field of ['failed', 'skipped', 'not_started', 'interrupted', 'environment_error', 'flaky', 'suitesFailed', 'suitesMissing']) {
    if (Number(summary[field] ?? 0) > 0) {
      pushReason(
        reasons,
        `pr_gate_summary_${field}`,
        'prGate',
        `PR gate summary has non-zero ${field}=${summary[field]}.`,
      )
    }
  }

  const suites = Array.isArray(report.suites) ? report.suites : []
  const suiteById = new Map(suites.map(s => [s?.id, s]))
  for (const reqSuite of requiredSuites) {
    const found = suiteById.get(reqSuite)
    if (!found) {
      pushReason(reasons, 'pr_gate_missing_required_suite', 'prGate', `PR gate report is missing required suite "${reqSuite}".`)
    } else if (found.status !== 'passed') {
      pushReason(
        reasons,
        'pr_gate_suite_not_passed',
        'prGate',
        `PR gate required suite "${reqSuite}" status is "${found.status}" (expected "passed").`,
      )
    }
  }
  for (const suite of suites) {
    if (suite && suite.status !== 'passed' && !requiredSuites.includes(suite.id)) {
      pushReason(
        reasons,
        'pr_gate_suite_not_passed',
        'prGate',
        `PR gate suite "${suite.id}" status is "${suite.status}" (expected "passed").`,
      )
    }
  }

  if (Array.isArray(report.cases)) {
    const badCases = report.cases.filter(c => c && c.status !== 'passed')
    if (badCases.length > 0) {
      pushReason(
        reasons,
        'pr_gate_case_not_passed',
        'prGate',
        `PR gate contains ${badCases.length} non-passing case(s): ${badCases.slice(0, 5).map(c => `${c.id}(${c.status})`).join(', ')}.`,
      )
    }
  }

  if (Array.isArray(report.failures) && report.failures.length > 0) {
    pushReason(
      reasons,
      'pr_gate_has_failures',
      'prGate',
      `PR gate report recorded ${report.failures.length} failure(s).`,
    )
  }

  return {
    ok: reasons.length === 0,
    status: report.overallStatus ?? 'unknown',
    commit: reportCommit,
    reasons,
  }
}

function verifyL4GateReport(report, { commit }) {
  const reasons = []
  const requiredTotal = REQUIRED_P0_WORKFLOWS.length
  if (!report || typeof report !== 'object') {
    pushReason(reasons, 'missing_l4_gate_report', 'l4Gate', 'Missing core P0 L4 release gate report.')
    return { ok: false, status: 'missing', commit: null, p0PassedCount: 0, p0TotalCount: requiredTotal, reasons }
  }

  const reportCommit = normalizeText(report.commit)
  if (!reportCommit || reportCommit !== commit) {
    pushReason(
      reasons,
      'l4_gate_commit_mismatch',
      'l4Gate',
      `L4 gate report commit (${reportCommit ?? 'none'}) does not match tested commit (${commit}).`,
    )
  }

  if (report.overallStatus === 'flaky' || (Array.isArray(report.flakyCases) && report.flakyCases.length > 0)) {
    pushReason(
      reasons,
      'l4_gate_flaky',
      'l4Gate',
      `Core P0 L4 gate is flaky (overallStatus=${report.overallStatus ?? 'unknown'}, flakyCases=${report.flakyCases?.length ?? 0}); flaky L4 blocks release.`,
    )
  }

  if (report.overallStatus !== 'passed' || report.canPassReleaseGate !== true || report.exitCode !== 0) {
    pushReason(
      reasons,
      'l4_gate_not_passed',
      'l4Gate',
      `Core P0 L4 release gate did not pass (overallStatus=${report.overallStatus ?? 'unknown'}, canPassReleaseGate=${String(report.canPassReleaseGate)}, exitCode=${report.exitCode ?? 'unknown'}).`,
    )
  }

  const workflows = Array.isArray(report.requiredP0Workflows) ? report.requiredP0Workflows : []
  const wfById = new Map(workflows.map(w => [w?.id, w]))
  let passedCount = 0
  for (const reqWf of REQUIRED_P0_WORKFLOWS) {
    const found = wfById.get(reqWf.id)
    if (!found) {
      pushReason(
        reasons,
        'l4_gate_missing_p0_workflow',
        'l4Gate',
        `L4 gate report is missing required P0 workflow "${reqWf.id}".`,
      )
    } else if (found.status !== 'passed' || found.stable === false) {
      pushReason(
        reasons,
        found.status === 'flaky' || found.stable === false ? 'l4_gate_p0_workflow_flaky' : 'l4_gate_p0_workflow_not_passed',
        'l4Gate',
        `L4 required P0 workflow "${reqWf.id}" did not stably pass (status=${found.status ?? 'unknown'}, stable=${String(found.stable)}).`,
      )
    } else {
      passedCount += 1
    }
  }

  if (report.stability && report.stability.allRepeatsPassed !== true) {
    pushReason(
      reasons,
      'l4_gate_repeats_not_passed',
      'l4Gate',
      'L4 gate stability.allRepeatsPassed is not true.',
    )
  }

  for (const field of ['failures', 'environmentErrors', 'skippedOrIncomplete']) {
    if (Array.isArray(report[field]) && report[field].length > 0) {
      pushReason(
        reasons,
        `l4_gate_has_${field}`,
        'l4Gate',
        `L4 gate report contains ${report[field].length} item(s) in ${field}.`,
      )
    }
  }

  return {
    ok: reasons.length === 0,
    status: report.overallStatus ?? 'unknown',
    commit: reportCommit,
    p0PassedCount: passedCount,
    p0TotalCount: requiredTotal,
    reasons,
  }
}

function verifyPackageReport(report, { commit, version, build, expectedZipSha256, expectedZipFilename }) {
  const reasons = []
  if (!report || typeof report !== 'object') {
    pushReason(reasons, 'missing_package_report', 'packageVerification', 'Missing release package verification report.')
    return {
      ok: false,
      status: 'missing',
      commit: null,
      zipSha256: null,
      bundledNodeVersion: null,
      runnerNodeVersion: null,
      reasons,
    }
  }

  const cand = report.candidate ?? {}
  const reportCommit = normalizeText(cand.commit)
  const reportSha = normalizeSha256(cand.zipSha256)
  const actualVersion = normalizeVersion(cand.actualVersion)
  const expectedVerInReport = normalizeVersion(cand.expectedVersion)
  const actualBuild = normalizeText(cand.actualBuild)
  const expectedBuildInReport = normalizeText(cand.expectedBuild)
  const bundledNodeVersion = normalizeVersion(cand.bundledNodeVersion)
  const runnerNodeVersion = normalizeVersion(cand.runnerNodeVersion)

  if (report.ok !== true || report.failedStep !== null) {
    pushReason(
      reasons,
      'package_verification_failed',
      'packageVerification',
      `Release package verification failed (ok=${String(report.ok)}, failedStep=${report.failedStep ?? 'none'}).`,
    )
  }

  if (!reportCommit || reportCommit !== commit) {
    pushReason(
      reasons,
      'package_report_commit_mismatch',
      'packageVerification',
      `Package report commit (${reportCommit ?? 'none'}) does not match tested commit (${commit}).`,
    )
  }

  if (!reportSha || reportSha !== expectedZipSha256) {
    pushReason(
      reasons,
      'package_report_zip_sha256_mismatch',
      'packageVerification',
      `Package report ZIP SHA-256 (${reportSha ?? 'none'}) does not match candidate ZIP SHA-256 (${expectedZipSha256}).`,
    )
  }

  if (expectedZipFilename && cand.zipFilename && cand.zipFilename !== expectedZipFilename) {
    pushReason(
      reasons,
      'package_report_zip_filename_mismatch',
      'packageVerification',
      `Package report ZIP filename (${cand.zipFilename}) does not match upload ZIP (${expectedZipFilename}).`,
    )
  }

  if (actualVersion !== version || expectedVerInReport !== version) {
    pushReason(
      reasons,
      'package_report_version_mismatch',
      'packageVerification',
      `Package report version (actual=${actualVersion ?? 'none'}, expected=${expectedVerInReport ?? 'none'}) does not match release version (${version}).`,
    )
  }

  if (actualBuild !== build || expectedBuildInReport !== build) {
    pushReason(
      reasons,
      'package_report_build_mismatch',
      'packageVerification',
      `Package report build (actual=${actualBuild ?? 'none'}, expected=${expectedBuildInReport ?? 'none'}) does not match release build (${build}).`,
    )
  }

  const parsedBundledNode = parseSemver(bundledNodeVersion)
  const parsedRunnerNode = parseSemver(runnerNodeVersion)
  if (!parsedBundledNode || !isMinimumNodeVersion(parsedBundledNode)) {
    pushReason(
      reasons,
      'bundled_node_version_invalid',
      'packageVerification',
      `Package report bundledNodeVersion (${bundledNodeVersion ?? 'none'}) is missing or below minimum 22.5.0.`,
    )
  }
  if (!parsedRunnerNode || !parsedBundledNode || parsedBundledNode.normalized !== parsedRunnerNode.normalized) {
    pushReason(
      reasons,
      'bundled_node_version_mismatch',
      'packageVerification',
      `Release package verification runner Node (${runnerNodeVersion ?? 'none'}) does not match bundled Node (${bundledNodeVersion ?? 'none'}).`,
    )
  }

  const steps = Array.isArray(report.steps) ? report.steps : []
  const stepById = new Map(steps.map(s => [s?.id, s]))
  for (const stepId of REQUIRED_PACKAGE_VERIFICATION_STEPS) {
    const step = stepById.get(stepId)
    if (!step) {
      pushReason(
        reasons,
        'package_verification_missing_step',
        'packageVerification',
        `Release package verification report is missing required step "${stepId}".`,
      )
    } else if (step.status !== 'passed') {
      pushReason(
        reasons,
        'package_verification_step_not_passed',
        'packageVerification',
        `Release package verification step "${stepId}" status is "${step.status}" (expected "passed").`,
      )
    }
  }
  for (const step of steps) {
    if (step && step.status !== 'passed' && !REQUIRED_PACKAGE_VERIFICATION_STEPS.includes(step.id)) {
      pushReason(
        reasons,
        'package_verification_step_not_passed',
        'packageVerification',
        `Release package verification step "${step.id}" status is "${step.status}".`,
      )
    }
  }

  return {
    ok: reasons.length === 0,
    status: report.ok === true ? 'passed' : 'failed',
    commit: reportCommit,
    zipSha256: reportSha,
    bundledNodeVersion,
    runnerNodeVersion,
    reasons,
  }
}

function verifyAcceptanceReport(report, {
  releaseTaskId,
  commit,
  version,
  build,
  expectedZipSha256,
  bundledNodeVersion,
  requiredEntries,
}) {
  const reasons = []
  const requiredCount = requiredEntries.length
  if (!report || typeof report !== 'object') {
    pushReason(
      reasons,
      'missing_acceptance_report',
      'realAgentAcceptance',
      'Missing local multi-agent real acceptance report.',
    )
    return {
      ok: false,
      status: 'missing',
      releaseTaskId: null,
      commit: null,
      zipSha256: null,
      passedEntriesCount: 0,
      requiredEntriesCount: requiredCount,
      reasons,
    }
  }

  // Explicitly block any GitHub human-skip / manual_skip marker on local formal releases.
  if (
    report.kind === 'github-release-human-skip-approval' ||
    report.decision === 'manual_skip' ||
    report.overallStatus === 'manual_skip' ||
    report.manualSkip === true ||
    report.manualSkipApproval ||
    report.humanSkipApproval ||
    report.releaseDecision?.decision === 'manual_skip'
  ) {
    pushReason(
      reasons,
      'github_manual_skip_forbidden_locally',
      'realAgentAcceptance',
      'Local formal release rejects manual_skip / GitHub human-skip acceptance approvals.',
    )
  }

  const reportTaskId = normalizeText(report.releaseTaskId ?? report.taskId)
  if (!reportTaskId || reportTaskId !== releaseTaskId) {
    pushReason(
      reasons,
      'acceptance_report_task_id_mismatch',
      'realAgentAcceptance',
      `Acceptance report releaseTaskId (${reportTaskId ?? 'none'}) does not match release task (${releaseTaskId}).`,
    )
  }

  const cand = report.candidate ?? {}
  const reportCommit = normalizeText(cand.commit)
  const reportVersion = normalizeVersion(cand.version)
  const reportBuild = normalizeText(cand.build)
  const reportSha = normalizeSha256(cand.zipSha256)
  const reportNodeVersion = normalizeVersion(cand.bundledNodeVersion)

  if (!reportCommit || reportCommit !== commit) {
    pushReason(
      reasons,
      'acceptance_report_commit_mismatch',
      'realAgentAcceptance',
      `Acceptance report commit (${reportCommit ?? 'none'}) does not match tested commit (${commit}).`,
    )
  }

  if (!reportVersion || reportVersion !== version) {
    pushReason(
      reasons,
      'acceptance_report_version_mismatch',
      'realAgentAcceptance',
      `Acceptance report version (${reportVersion ?? 'none'}) does not match release version (${version}).`,
    )
  }

  if (!reportBuild || reportBuild !== build) {
    pushReason(
      reasons,
      'acceptance_report_build_mismatch',
      'realAgentAcceptance',
      `Acceptance report build (${reportBuild ?? 'none'}) does not match release build (${build}).`,
    )
  }

  if (!reportSha || reportSha !== expectedZipSha256) {
    pushReason(
      reasons,
      'acceptance_report_zip_sha256_mismatch',
      'realAgentAcceptance',
      `Acceptance report ZIP SHA-256 (${reportSha ?? 'none'}) does not match candidate ZIP SHA-256 (${expectedZipSha256}).`,
    )
  }

  if (bundledNodeVersion && reportNodeVersion && reportNodeVersion !== bundledNodeVersion) {
    pushReason(
      reasons,
      'acceptance_report_node_version_mismatch',
      'realAgentAcceptance',
      `Acceptance report bundledNodeVersion (${reportNodeVersion}) does not match package bundledNodeVersion (${bundledNodeVersion}).`,
    )
  }

  const status = normalizeText(report.overallStatus) ?? 'unknown'
  if (status !== 'passed') {
    const codeByStatus = {
      environment_blocked: 'acceptance_environment_blocked',
      functional_failure: 'acceptance_functional_failure',
      flaky: 'acceptance_flaky',
      missing_evidence: 'acceptance_missing_evidence',
      not_run: 'acceptance_not_run',
    }
    pushReason(
      reasons,
      codeByStatus[status] ?? 'acceptance_not_passed',
      'realAgentAcceptance',
      `Local multi-agent real acceptance did not pass (overallStatus=${status}, exitCode=${report.exitCode ?? 'unknown'}).`,
    )
  }

  if (report.exitCode !== 0) {
    pushReason(
      reasons,
      'acceptance_nonzero_exit_code',
      'realAgentAcceptance',
      `Acceptance report exitCode is ${report.exitCode ?? 'unknown'} (expected 0).`,
    )
  }

  if (report.allRequiredEntriesPassed !== true) {
    pushReason(
      reasons,
      'acceptance_incomplete_required_entries',
      'realAgentAcceptance',
      'Acceptance report allRequiredEntriesPassed is not true.',
    )
  }

  if (report.releaseDecision && (report.releaseDecision.canRelease !== true || report.releaseDecision.blocksRelease === true)) {
    pushReason(
      reasons,
      'acceptance_release_decision_blocked',
      'realAgentAcceptance',
      `Acceptance releaseDecision blocks release (canRelease=${String(report.releaseDecision.canRelease)}, blocksRelease=${String(report.releaseDecision.blocksRelease)}).`,
    )
  }

  if (Array.isArray(report.missingEntries) && report.missingEntries.length > 0) {
    pushReason(
      reasons,
      'acceptance_missing_entries',
      'realAgentAcceptance',
      `Acceptance report lists missing entries: ${report.missingEntries.join(', ')}.`,
    )
  }

  const entries = Array.isArray(report.entries) ? report.entries : []
  const entryByKey = new Map(entries.map(e => [e?.entryKey, e]))
  let passedEntriesCount = 0
  for (const reqEntry of requiredEntries) {
    const key = typeof reqEntry === 'string' ? reqEntry : reqEntry.entryKey
    const found = entryByKey.get(key)
    if (!found) {
      pushReason(
        reasons,
        'acceptance_missing_required_entry',
        'realAgentAcceptance',
        `Acceptance report is missing required harness entry "${key}".`,
      )
    } else if (found.status !== 'passed') {
      pushReason(
        reasons,
        found.status === 'flaky'
          ? 'acceptance_entry_flaky'
          : found.status === 'environment_blocked'
            ? 'acceptance_entry_environment_blocked'
            : found.status === 'functional_failure'
              ? 'acceptance_entry_functional_failure'
              : 'acceptance_entry_not_passed',
        'realAgentAcceptance',
        `Acceptance entry "${key}" status is "${found.status}" (expected "passed").`,
      )
    } else {
      passedEntriesCount += 1
    }
  }

  if (report.preflight && report.preflight.status !== 'passed') {
    pushReason(
      reasons,
      'acceptance_preflight_not_passed',
      'realAgentAcceptance',
      `Acceptance preflight status is "${report.preflight.status}" (expected "passed").`,
    )
  }

  if (!report.multiAgentConcurrency || report.multiAgentConcurrency.status !== 'passed') {
    pushReason(
      reasons,
      'acceptance_concurrency_not_passed',
      'realAgentAcceptance',
      `Multi-agent concurrency check status is "${report.multiAgentConcurrency?.status ?? 'missing'}" (expected "passed").`,
    )
  } else if (Array.isArray(report.multiAgentConcurrency.violations) && report.multiAgentConcurrency.violations.length > 0) {
    pushReason(
      reasons,
      'acceptance_concurrency_violations',
      'realAgentAcceptance',
      `Multi-agent concurrency check recorded ${report.multiAgentConcurrency.violations.length} violation(s).`,
    )
  }

  if (!report.cleanup || report.cleanup.ok !== true || report.cleanup.dailyDataUntouched !== true) {
    pushReason(
      reasons,
      'acceptance_cleanup_failed',
      'realAgentAcceptance',
      `Acceptance scoped cleanup failed (ok=${String(report.cleanup?.ok)}, dailyDataUntouched=${String(report.cleanup?.dailyDataUntouched)}).`,
    )
  }

  if (report.budget && report.budget.withinLimits === false) {
    pushReason(
      reasons,
      'acceptance_budget_exceeded',
      'realAgentAcceptance',
      'Acceptance run exceeded configured safety budget limits.',
    )
  }

  return {
    ok: reasons.length === 0,
    status,
    releaseTaskId: reportTaskId,
    commit: reportCommit,
    zipSha256: reportSha,
    passedEntriesCount,
    requiredEntriesCount: requiredCount,
    reasons,
  }
}

export async function verifyLocalReleaseEligibility(inputs = {}) {
  const mode = inputs.mode ?? 'formal'
  const skipTests = Boolean(inputs.skipTests)
  const manualSkipApproval = inputs.manualSkipApproval ?? null
  const releaseTaskId = normalizeText(inputs.releaseTaskId)
  const commit = normalizeText(inputs.commit)
  const gitHeadCommit = normalizeText(inputs.gitHeadCommit ?? inputs.commit)
  const version = normalizeVersion(inputs.version)
  const build = normalizeText(inputs.build)
  const expectedZipSha256 = normalizeSha256(inputs.expectedZipSha256)
  const uploadZipPath = inputs.uploadZipPath ? resolve(String(inputs.uploadZipPath)) : null
  const zipFilename = uploadZipPath ? basename(uploadZipPath) : normalizeText(inputs.zipFilename)
  const buildCountAfterVerification = Number(inputs.buildCountAfterVerification ?? 0)
  const requiredSuites = Array.isArray(inputs.requiredSuites) && inputs.requiredSuites.length > 0
    ? inputs.requiredSuites
    : DEFAULT_PR_REQUIRED_SUITES
  const requiredEntries = Array.isArray(inputs.requiredEntries)
    ? inputs.requiredEntries
    : (await loadSupportedAcceptanceMatrix()).entries

  const policyCheck = validateLocalReleaseOptions({ mode, skipTests, manualSkipApproval })

  const commitReasons = []
  if (!releaseTaskId) {
    pushReason(commitReasons, 'missing_release_task_id', 'commitIntegrity', 'Missing required releaseTaskId.')
  }
  if (!commit) {
    pushReason(commitReasons, 'missing_tested_commit', 'commitIntegrity', 'Missing required tested commit SHA.')
  }
  if (!version || !/^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$/.test(version)) {
    pushReason(commitReasons, 'invalid_release_version', 'commitIntegrity', `Invalid SemVer release version "${inputs.version ?? ''}".`)
  }
  if (!build || !/^[0-9]+$/.test(build)) {
    pushReason(commitReasons, 'invalid_release_build', 'commitIntegrity', `Invalid numeric build number "${inputs.build ?? ''}".`)
  }
  if (commit && gitHeadCommit && gitHeadCommit !== commit) {
    pushReason(
      commitReasons,
      'git_head_commit_mismatch',
      'commitIntegrity',
      `Current git HEAD (${gitHeadCommit}) differs from tested commit (${commit}); post-test Info.plist or extra commits are forbidden.`,
    )
  }

  const artifactReasons = []
  if (buildCountAfterVerification > 0) {
    pushReason(
      artifactReasons,
      'rebuilt_after_verification',
      'artifactIntegrity',
      `Detected ${buildCountAfterVerification} build/repackage invocation(s) after verification; releasing requires uploading the exact verified ZIP without rebuilding.`,
    )
  }

  if (!expectedZipSha256 || !HEX_SHA256_RE.test(expectedZipSha256)) {
    pushReason(
      artifactReasons,
      'invalid_expected_zip_sha256',
      'artifactIntegrity',
      `Expected candidate ZIP SHA-256 is missing or malformed (${expectedZipSha256 ?? 'none'}).`,
    )
  }

  let actualUploadZipSha256 = null
  if (!uploadZipPath) {
    pushReason(artifactReasons, 'missing_upload_zip_path', 'artifactIntegrity', 'Missing upload ZIP path.')
  } else {
    try {
      const st = await stat(uploadZipPath)
      if (!st.isFile()) {
        pushReason(artifactReasons, 'upload_zip_not_regular_file', 'artifactIntegrity', `Upload ZIP is not a regular file: ${uploadZipPath}`)
      } else {
        actualUploadZipSha256 = await computeFileSha256(uploadZipPath)
        if (expectedZipSha256 && actualUploadZipSha256 !== expectedZipSha256) {
          pushReason(
            artifactReasons,
            'upload_zip_sha256_mismatch',
            'artifactIntegrity',
            `Upload ZIP SHA-256 (${actualUploadZipSha256}) does not match verified candidate ZIP SHA-256 (${expectedZipSha256}); refusing to upload swapped or repackaged archive.`,
          )
        }
      }
    } catch (error) {
      pushReason(
        artifactReasons,
        'upload_zip_unreadable',
        'artifactIntegrity',
        `Upload ZIP is missing or unreadable (${uploadZipPath}): ${error.message}`,
      )
    }
  }

  let sha256SumsDigest = null
  if (inputs.sha256SumsContent !== undefined && inputs.sha256SumsContent !== null) {
    sha256SumsDigest = parseSha256SumsFile(String(inputs.sha256SumsContent), zipFilename)
  } else if (inputs.sha256FilePath) {
    try {
      const raw = await readFile(resolve(String(inputs.sha256FilePath)), 'utf8')
      sha256SumsDigest = parseSha256SumsFile(raw, zipFilename)
    } catch (error) {
      pushReason(
        artifactReasons,
        'sha256_file_unreadable',
        'artifactIntegrity',
        `SHA256SUMS.txt is unreadable (${inputs.sha256FilePath}): ${error.message}`,
      )
    }
  } else {
    pushReason(artifactReasons, 'missing_sha256_file', 'artifactIntegrity', 'Missing SHA256SUMS.txt checksum manifest.')
  }

  if (!sha256SumsDigest) {
    if (!artifactReasons.some(r => r.code === 'sha256_file_unreadable' || r.code === 'missing_sha256_file')) {
      pushReason(
        artifactReasons,
        'sha256_file_missing_entry',
        'artifactIntegrity',
        `SHA256SUMS.txt does not contain a valid SHA-256 entry for "${zipFilename ?? 'candidate zip'}".`,
      )
    }
  } else if (expectedZipSha256 && sha256SumsDigest !== expectedZipSha256) {
    pushReason(
      artifactReasons,
      'sha256_file_digest_mismatch',
      'artifactIntegrity',
      `SHA256SUMS.txt digest (${sha256SumsDigest}) does not match verified candidate ZIP SHA-256 (${expectedZipSha256}).`,
    )
  } else if (actualUploadZipSha256 && sha256SumsDigest !== actualUploadZipSha256) {
    pushReason(
      artifactReasons,
      'sha256_file_upload_mismatch',
      'artifactIntegrity',
      `SHA256SUMS.txt digest (${sha256SumsDigest}) does not match actual upload ZIP SHA-256 (${actualUploadZipSha256}).`,
    )
  }

  const prLoaded = await loadJsonIfPath(inputs.prGateReport, inputs.prGateReportPath, 'PR gate')
  const l4Loaded = await loadJsonIfPath(inputs.l4GateReport, inputs.l4GateReportPath, 'L4 gate')
  const pkgLoaded = await loadJsonIfPath(inputs.packageReport, inputs.packageReportPath, 'release package verification')
  const accLoaded = await loadJsonIfPath(inputs.acceptanceReport, inputs.acceptanceReportPath, 'real-agent acceptance')

  const prGate = prLoaded.ok
    ? verifyPrGateReport(prLoaded.data, { commit, requiredSuites })
    : {
        ok: false,
        status: 'missing',
        commit: null,
        reasons: [{ code: 'missing_pr_gate_report', check: 'prGate', message: prLoaded.error }],
      }

  const l4Gate = l4Loaded.ok
    ? verifyL4GateReport(l4Loaded.data, { commit })
    : {
        ok: false,
        status: 'missing',
        commit: null,
        p0PassedCount: 0,
        p0TotalCount: REQUIRED_P0_WORKFLOWS.length,
        reasons: [{ code: 'missing_l4_gate_report', check: 'l4Gate', message: l4Loaded.error }],
      }

  const packageVerification = pkgLoaded.ok
    ? verifyPackageReport(pkgLoaded.data, {
        commit,
        version,
        build,
        expectedZipSha256,
        expectedZipFilename: zipFilename,
      })
    : {
        ok: false,
        status: 'missing',
        commit: null,
        zipSha256: null,
        bundledNodeVersion: null,
        runnerNodeVersion: null,
        reasons: [{ code: 'missing_package_report', check: 'packageVerification', message: pkgLoaded.error }],
      }

  const realAgentAcceptance = accLoaded.ok
    ? verifyAcceptanceReport(accLoaded.data, {
        releaseTaskId,
        commit,
        version,
        build,
        expectedZipSha256,
        bundledNodeVersion: packageVerification.bundledNodeVersion,
        requiredEntries,
      })
    : {
        ok: false,
        status: 'missing',
        releaseTaskId: null,
        commit: null,
        zipSha256: null,
        passedEntriesCount: 0,
        requiredEntriesCount: requiredEntries.length,
        reasons: [{ code: 'missing_acceptance_report', check: 'realAgentAcceptance', message: accLoaded.error }],
      }

  const blockedReasons = [
    ...policyCheck.reasons,
    ...commitReasons,
    ...artifactReasons,
    ...prGate.reasons,
    ...l4Gate.reasons,
    ...packageVerification.reasons,
    ...realAgentAcceptance.reasons,
  ]

  const eligible = blockedReasons.length === 0
  const rawVerdict = {
    schemaVersion: 1,
    kind: 'local-release-eligibility',
    generatedAt: new Date().toISOString(),
    mode,
    eligible,
    exitCode: eligible ? LOCAL_RELEASE_EXIT_CODES.ELIGIBLE : LOCAL_RELEASE_EXIT_CODES.BLOCKED,
    published: false,
    tagPushed: false,
    candidate: {
      releaseTaskId,
      commit,
      gitHeadCommit,
      version,
      build,
      zipFilename,
      expectedZipSha256,
      actualUploadZipSha256,
      sha256SumsDigest,
      bundledNodeVersion: packageVerification.bundledNodeVersion,
      runnerNodeVersion: packageVerification.runnerNodeVersion,
    },
    checks: {
      policy: { ok: policyCheck.ok, reasons: policyCheck.reasons },
      commitIntegrity: { ok: commitReasons.length === 0, reasons: commitReasons },
      artifactIntegrity: { ok: artifactReasons.length === 0, reasons: artifactReasons },
      prGate,
      l4Gate,
      packageVerification,
      realAgentAcceptance,
    },
    blockedReasons,
  }

  return sanitizeReport(rawVerdict, { cwd: inputs.cwd ?? process.cwd() })
}

export function formatLocalReleaseVerdictText(verdict) {
  const lines = [
    `AgentDeck Local Release Eligibility (${verdict.mode}): ${verdict.eligible ? 'ELIGIBLE' : 'BLOCKED'}`,
    `  Task:    ${verdict.candidate?.releaseTaskId ?? 'none'}`,
    `  Commit:  ${verdict.candidate?.commit ?? 'none'} (HEAD: ${verdict.candidate?.gitHeadCommit ?? 'none'})`,
    `  Version: ${verdict.candidate?.version ?? 'none'} (build ${verdict.candidate?.build ?? 'none'})`,
    `  ZIP:     ${verdict.candidate?.zipFilename ?? 'none'}`,
    `  SHA-256: actual=${verdict.candidate?.actualUploadZipSha256 ?? 'none'} expected=${verdict.candidate?.expectedZipSha256 ?? 'none'}`,
    `  Node:    bundled=${verdict.candidate?.bundledNodeVersion ?? 'none'} runner=${verdict.candidate?.runnerNodeVersion ?? 'none'}`,
  ]
  if (verdict.blockedReasons?.length > 0) {
    lines.push('  Blocked reasons:')
    for (const reason of verdict.blockedReasons) {
      lines.push(`    - [${reason.check}:${reason.code}] ${reason.message}`)
    }
  }
  return `${lines.join('\n')}\n`
}

function requireCliValue(argv, idx, flag) {
  if (idx >= argv.length || argv[idx] === undefined || argv[idx].startsWith('--')) {
    throw new Error(`Missing value for ${flag}`)
  }
  return argv[idx]
}

export function parseLocalReleaseGateArgs(argv) {
  const opts = {
    mode: 'formal',
    skipTests: false,
    manualSkipApproval: null,
    releaseTaskId: null,
    commit: null,
    gitHeadCommit: null,
    version: null,
    build: null,
    uploadZipPath: null,
    expectedZipSha256: null,
    sha256FilePath: null,
    buildCountAfterVerification: 0,
    prGateReportPath: null,
    l4GateReportPath: null,
    packageReportPath: null,
    acceptanceReportPath: null,
    verdictOut: null,
    checkPolicyOnly: false,
    json: false,
    help: false,
  }

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    switch (arg) {
      case '-h':
      case '--help':
        opts.help = true
        break
      case '--mode':
        opts.mode = requireCliValue(argv, ++i, '--mode')
        break
      case '--skip-tests':
        opts.skipTests = true
        break
      case '--manual-skip-approval':
        opts.manualSkipApproval = requireCliValue(argv, ++i, '--manual-skip-approval')
        break
      case '--release-task-id':
        opts.releaseTaskId = requireCliValue(argv, ++i, '--release-task-id')
        break
      case '--commit':
        opts.commit = requireCliValue(argv, ++i, '--commit')
        break
      case '--git-head':
        opts.gitHeadCommit = requireCliValue(argv, ++i, '--git-head')
        break
      case '--version':
        opts.version = requireCliValue(argv, ++i, '--version')
        break
      case '--build':
        opts.build = requireCliValue(argv, ++i, '--build')
        break
      case '--zip':
        opts.uploadZipPath = requireCliValue(argv, ++i, '--zip')
        break
      case '--expected-sha256':
        opts.expectedZipSha256 = requireCliValue(argv, ++i, '--expected-sha256')
        break
      case '--sha256-file':
        opts.sha256FilePath = requireCliValue(argv, ++i, '--sha256-file')
        break
      case '--build-count-after-verify': {
        const raw = requireCliValue(argv, ++i, '--build-count-after-verify')
        if (!/^\d+$/.test(raw)) {
          throw new Error(`Invalid integer for --build-count-after-verify: ${raw}`)
        }
        opts.buildCountAfterVerification = Number.parseInt(raw, 10)
        break
      }
      case '--pr-report':
        opts.prGateReportPath = requireCliValue(argv, ++i, '--pr-report')
        break
      case '--l4-report':
        opts.l4GateReportPath = requireCliValue(argv, ++i, '--l4-report')
        break
      case '--package-report':
        opts.packageReportPath = requireCliValue(argv, ++i, '--package-report')
        break
      case '--acceptance-report':
        opts.acceptanceReportPath = requireCliValue(argv, ++i, '--acceptance-report')
        break
      case '--verdict-out':
        opts.verdictOut = requireCliValue(argv, ++i, '--verdict-out')
        break
      case '--check-policy-only':
        opts.checkPolicyOnly = true
        break
      case '--json':
        opts.json = true
        break
      default:
        throw new Error(`Unknown option: ${arg}`)
    }
  }
  return opts
}

function printHelp() {
  process.stdout.write(`Usage: node scripts/testing/local-release-gate.mjs [options]

Verify local formal release eligibility by strictly binding releaseTaskId, tested commit,
git HEAD, version, build number, live upload ZIP SHA-256, SHA256SUMS.txt, bundled Node version,
and full per-item results across L1-L3 PR gate, core P0 L4 gate, release package verification,
and 15-entry local multi-agent real acceptance.

Options:
  --mode <formal|drill|dry-run>    Release execution mode (default: formal)
  --skip-tests                     Only allowed with --mode dry-run
  --manual-skip-approval <val>     Rejected for all local releases
  --check-policy-only              Validate policy flags only and exit
  --release-task-id <id>           Release task identifier
  --commit <sha>                   Tested git commit SHA
  --git-head <sha>                 Live git HEAD SHA at pre-publish verification time
  --version <semver>               Release SemVer version
  --build <num>                    Release numeric build number
  --zip <path>                     Exact candidate ZIP file to be uploaded
  --expected-sha256 <hex>          SHA-256 recorded immediately after packaging
  --sha256-file <path>             Path to SHA256SUMS.txt
  --build-count-after-verify <n>   Must be 0 (rebuilding after verification is forbidden)
  --pr-report <path>               Path to run-pr-gate.mjs JSON report
  --l4-report <path>               Path to run-l4-release-gate.mjs JSON report
  --package-report <path>          Path to verify-release-package.mjs JSON report
  --acceptance-report <path>       Path to run-multi-agent-acceptance.mjs JSON report
  --verdict-out <path>             Write sanitized JSON verdict to <path>
  --json                           Print sanitized JSON verdict to stdout
  -h, --help                       Show this help message
`)
}

export async function runLocalReleaseGateCli(argv = process.argv.slice(2)) {
  let opts
  try {
    opts = parseLocalReleaseGateArgs(argv)
  } catch (error) {
    process.stderr.write(`Error: ${error.message}\n\n`)
    printHelp()
    return LOCAL_RELEASE_EXIT_CODES.INVALID_USAGE
  }

  if (opts.help) {
    printHelp()
    return LOCAL_RELEASE_EXIT_CODES.ELIGIBLE
  }

  if (opts.checkPolicyOnly) {
    const policy = validateLocalReleaseOptions({
      mode: opts.mode,
      skipTests: opts.skipTests,
      manualSkipApproval: opts.manualSkipApproval,
    })
    if (opts.json) {
      process.stdout.write(`${JSON.stringify(policy, null, 2)}\n`)
    } else if (!policy.ok) {
      for (const reason of policy.reasons) {
        process.stderr.write(`Error [${reason.code}]: ${reason.message}\n`)
      }
    }
    return policy.ok ? LOCAL_RELEASE_EXIT_CODES.ELIGIBLE : LOCAL_RELEASE_EXIT_CODES.BLOCKED
  }

  const verdict = await verifyLocalReleaseEligibility({
    mode: opts.mode,
    skipTests: opts.skipTests,
    manualSkipApproval: opts.manualSkipApproval,
    releaseTaskId: opts.releaseTaskId,
    commit: opts.commit,
    gitHeadCommit: opts.gitHeadCommit ?? opts.commit,
    version: opts.version,
    build: opts.build,
    uploadZipPath: opts.uploadZipPath,
    expectedZipSha256: opts.expectedZipSha256,
    sha256FilePath: opts.sha256FilePath,
    buildCountAfterVerification: opts.buildCountAfterVerification,
    prGateReportPath: opts.prGateReportPath,
    l4GateReportPath: opts.l4GateReportPath,
    packageReportPath: opts.packageReportPath,
    acceptanceReportPath: opts.acceptanceReportPath,
  })

  if (opts.verdictOut) {
    const outPath = resolve(opts.verdictOut)
    await mkdir(dirname(outPath), { recursive: true })
    await writeFile(outPath, `${JSON.stringify(verdict, null, 2)}\n`, 'utf8')
  }

  if (opts.json) {
    process.stdout.write(`${JSON.stringify(verdict, null, 2)}\n`)
  } else {
    process.stdout.write(formatLocalReleaseVerdictText(verdict))
  }

  return verdict.exitCode
}

function resolveCanonicalPath(p) {
  try {
    return realpathSync(p)
  } catch {
    return resolve(p)
  }
}

const isMainModule =
  Boolean(process.argv[1]) &&
  resolveCanonicalPath(process.argv[1]) === resolveCanonicalPath(fileURLToPath(import.meta.url))

if (isMainModule) {
  process.exitCode = await runLocalReleaseGateCli(process.argv.slice(2))
}
