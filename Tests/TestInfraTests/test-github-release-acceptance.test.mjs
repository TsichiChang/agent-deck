import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { chmod, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { loadSupportedAcceptanceMatrix } from '../../scripts/testing/acceptance-drivers/index.mjs'
import {
  claimAndRunReleaseAcceptance,
  parseClaimArgs,
} from '../../scripts/testing/claim-release-acceptance.mjs'
import { buildMultiAgentAcceptanceReport } from '../../scripts/testing/multi-agent-acceptance.mjs'
import {
  RELEASE_ACCEPTANCE_STATUSES,
  assertSanitizedPayloadClean,
  createCandidateManifest,
  createConfirmedDefectRecord,
  evaluateGithubReleaseAcceptance,
  extractHandoffRecordsFromComments,
  fetchIssueCommentsViaGh,
  formatReportCommentBody,
  mergeDefectLedger,
  sanitizeHandoffReport,
  verifyCandidateManifestIntegrity,
  verifyPublishArtifactIntegrity,
  waitForGithubReleaseAcceptance,
} from '../../scripts/testing/github-release-acceptance.mjs'

import { fetchWorkflowRunApprovalsViaGh } from '../../scripts/testing/human-skip-approval.mjs'

const SAMPLE_COMMIT = 'a1b2c3d4e5f60718293a4b5c6d7e8f9012345678'
const SAMPLE_ZIP_SHA256 = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
const OTHER_ZIP_SHA256 = 'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210'

async function makeFullAcceptanceReport({
  manifest,
  entryOverrides = {},
  concurrencyStatus = 'passed',
  extraFields = {},
  toolVersions = {
    claude: '1.0.55',
    codex: '0.28.0',
    antigravity: '0.9.1',
    pi: '0.14.2',
    'dsh-web': '2.4.0',
    'dsh-desktop': '2.4.0',
    openclaw: '1.3.1',
    hermes: '0.7.4',
  },
} = {}) {
  const matrix = await loadSupportedAcceptanceMatrix()
  const items = matrix.entries.map((entry, idx) => {
    const override = entryOverrides[entry.entryKey] ?? {}
    const status = override.status ?? 'passed'
    return {
      id: `task-${idx + 1}-${entry.entryKey}`,
      harness: entry.runnerHarness,
      manifestHarness: entry.manifestHarness,
      entryKind: entry.entryId,
      entryKey: entry.entryKey,
      taskKind: 'lifecycle',
      status,
      blockReason: override.blockReason ?? null,
      durationMs: 120,
      invocations: status === 'not_run' ? 0 : 1,
      costUsd: status === 'not_run' ? 0 : 0.002,
      reason: override.reason ?? (status === 'passed' ? 'All 4 turn correlation pillars verified.' : `Override status: ${status}`),
      correlation: status === 'passed' ? { matched: true, mismatches: [] } : null,
      evidence: null,
    }
  })

  const report = buildMultiAgentAcceptanceReport({
    releaseTaskId: extraFields.releaseTaskId ?? manifest.releaseTaskId,
    releaseRunId: extraFields.releaseRunId ?? String(manifest.workflowRunId),
    taskId: extraFields.taskId ?? manifest.releaseTaskId,
    candidate: {
      commit: extraFields.commit ?? manifest.commit,
      version: extraFields.version ?? manifest.version,
      build: extraFields.build ?? manifest.build,
      zipSha256: extraFields.zipSha256 ?? manifest.zipSha256,
      source: extraFields.source ?? manifest.source,
      zipFilename: manifest.zipFilename,
      bundledNodeVersion: manifest.bundledNodeVersion ?? 'v22.14.0',
    },
    toolVersions,
    authorization: {
      explicitReleaseAcceptance: true,
      allowRealModels: false,
      realModelInvocationsCount: 0,
    },
    matrix,
    items,
    multiAgentConcurrency: {
      status: concurrencyStatus,
      participantResults: {},
      checks: {
        sessionOwnership: { ok: concurrencyStatus === 'passed', violations: [] },
        attentionQueueOrder: { ok: concurrencyStatus === 'passed', violations: [] },
        groupCounts: { ok: concurrencyStatus === 'passed', violations: [] },
        notificationDedup: { ok: concurrencyStatus === 'passed', violations: [] },
        remainingPendingAfterResolve: { ok: concurrencyStatus === 'passed', violations: [] },
        failureIsolation: { ok: true, isolatedFailures: [], preservedPeers: [] },
      },
      violations: concurrencyStatus === 'passed' ? [] : [{ code: 'concurrency_violation', message: 'Concurrency failed' }],
    },
    cleanup: {
      ok: true,
      dailyDataUntouched: true,
      removedPaths: [],
      terminatedPids: [],
      leftoverPaths: [],
      leftoverPids: [],
      mutatedPersonalPaths: [],
    },
  })

  return report
}

test('Slice 1: candidate manifest integrity & exact-match 15/15 passing report yields accepted with canPublish=true and no extra approval', async () => {
  const manifest = createCandidateManifest({
    releaseTaskId: 'release-v0.3.0-run-9001-attempt-1',
    workflowRunId: '9001',
    workflowRunAttempt: '1',
    repository: 'TsichiChang/agent-deck',
    commit: SAMPLE_COMMIT,
    version: '0.3.0',
    build: '310',
    zipFilename: 'AgentDeck-v0.3.0-macos-arm64.zip',
    zipSha256: SAMPLE_ZIP_SHA256,
    artifactName: 'release-candidate-release-v0.3.0-run-9001-attempt-1',
    source: 'github-actions-run:9001',
    bundledNodeVersion: 'v22.14.0',
    dryRun: true,
  })

  assert.equal(verifyCandidateManifestIntegrity(manifest).ok, true)
  assert.equal(manifest.tag, 'v0.3.0')
  assert.match(manifest.manifestSha256, /^[0-9a-f]{64}$/)

  // Tampering with manifest fields must fail integrity verification
  const tampered = { ...manifest, zipSha256: OTHER_ZIP_SHA256 }
  assert.equal(verifyCandidateManifestIntegrity(tampered).ok, false)

  const report = await makeFullAcceptanceReport({ manifest })
  const decision = evaluateGithubReleaseAcceptance({ manifest, report })

  assert.equal(decision.status, RELEASE_ACCEPTANCE_STATUSES.ACCEPTED)
  assert.equal(decision.canPublish, true)
  assert.equal(decision.requiresApproval, false)
  assert.equal(decision.manualSkipEligible, false)
  assert.equal(decision.hasConfirmedFunctionalFailure, false)
  assert.equal(decision.verifiedCandidate.zipSha256, SAMPLE_ZIP_SHA256)
  assert.equal(decision.verifiedCandidate.commit, SAMPLE_COMMIT)
  assert.equal(decision.verifiedCandidate.version, '0.3.0')
  assert.equal(decision.verifiedCandidate.build, '310')
  assert.equal(decision.verifiedCandidate.releaseTaskId, manifest.releaseTaskId)
  assert.equal(decision.entrySummary.passed, 15)
  assert.equal(decision.entrySummary.required, 15)
})

function makeSampleManifest(overrides = {}) {
  return createCandidateManifest({
    releaseTaskId: 'release-v0.3.0-run-9001-attempt-1',
    workflowRunId: '9001',
    workflowRunAttempt: '1',
    repository: 'TsichiChang/agent-deck',
    commit: SAMPLE_COMMIT,
    version: '0.3.0',
    build: '310',
    zipFilename: 'AgentDeck-v0.3.0-macos-arm64.zip',
    zipSha256: SAMPLE_ZIP_SHA256,
    artifactName: 'release-candidate-release-v0.3.0-run-9001-attempt-1',
    source: 'github-actions-run:9001',
    bundledNodeVersion: 'v22.14.0',
    dryRun: true,
    ...overrides,
  })
}

test('Slice 2a: missing report, timeout, not_run, and environment_blocked remain waiting_for_acceptance and NEVER auto-continue', async () => {
  const manifest = makeSampleManifest()

  // Missing report + timeout -> waiting_for_acceptance, canPublish=false
  const timedOutDecision = evaluateGithubReleaseAcceptance({
    manifest,
    report: null,
    timedOut: true,
    waitElapsedMs: 1800000,
  })
  assert.equal(timedOutDecision.status, RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE)
  assert.equal(timedOutDecision.canPublish, false)
  assert.equal(timedOutDecision.manualSkipEligible, true)
  assert.equal(timedOutDecision.timedOut, true)

  // environment_blocked on one entry -> waiting_for_acceptance, canPublish=false, manualSkipEligible=true
  const envBlockedReport = await makeFullAcceptanceReport({
    manifest,
    entryOverrides: {
      'claude:hook': {
        status: 'environment_blocked',
        blockReason: 'auth_expired',
        reason: 'Claude Code login expired on local Mac.',
      },
    },
  })
  const envDecision = evaluateGithubReleaseAcceptance({ manifest, report: envBlockedReport })
  assert.equal(envDecision.status, RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE)
  assert.equal(envDecision.canPublish, false)
  assert.equal(envDecision.manualSkipEligible, true)
  assert.equal(envDecision.hasConfirmedFunctionalFailure, false)

  // not_run on one entry -> waiting_for_acceptance, canPublish=false
  const notRunReport = await makeFullAcceptanceReport({
    manifest,
    entryOverrides: {
      'hermes:interactive_terminal_plugin': {
        status: 'not_run',
        reason: 'Operator aborted before running hermes.',
      },
    },
  })
  const notRunDecision = evaluateGithubReleaseAcceptance({ manifest, report: notRunReport })
  assert.equal(notRunDecision.status, RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE)
  assert.equal(notRunDecision.canPublish, false)
  assert.equal(notRunDecision.manualSkipEligible, true)
})

test('Slice 2b: mismatched releaseTaskId, commit, version, build, zipSha256, or source returns rejected_mismatch and never reuses reports', async () => {
  const manifest = makeSampleManifest()
  const mismatchCases = [
    { field: 'releaseTaskId', extraFields: { releaseTaskId: 'release-v0.3.0-run-8888-attempt-1', taskId: 'release-v0.3.0-run-8888-attempt-1' } },
    { field: 'commit', extraFields: { commit: 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef' } },
    { field: 'version', extraFields: { version: '0.2.9' } },
    { field: 'build', extraFields: { build: '309' } },
    { field: 'zipSha256', extraFields: { zipSha256: OTHER_ZIP_SHA256 } },
    { field: 'source', extraFields: { source: 'local-dry-run' } },
  ]

  for (const tc of mismatchCases) {
    const report = await makeFullAcceptanceReport({ manifest, extraFields: tc.extraFields })
    const decision = evaluateGithubReleaseAcceptance({ manifest, report })
    assert.equal(
      decision.status,
      RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH,
      `Expected rejected_mismatch for mismatched ${tc.field}`,
    )
    assert.equal(decision.canPublish, false)
    assert.equal(decision.manualSkipEligible, false)
    assert.ok(
      decision.mismatches.some(m => m.field === tc.field),
      `Expected mismatch details to identify field "${tc.field}"`,
    )
  }
})

test('Slice 2c: failed PR L1-L3, L4 P0, or package verification prerequisites block publish with manualSkipEligible=false', async () => {
  const manifest = makeSampleManifest()
  const report = await makeFullAcceptanceReport({ manifest })

  for (const override of [
    { prGatePassed: false },
    { l4GatePassed: false },
    { packageVerificationPassed: false },
  ]) {
    const decision = evaluateGithubReleaseAcceptance({ manifest, report, ...override })
    assert.equal(decision.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_PREREQUISITE_FAILED)
    assert.equal(decision.canPublish, false)
    assert.equal(decision.manualSkipEligible, false)
  }
})

test('Slice 3: confirmed functional_failure blocks release and persists across reruns or deleted reports for the same zipSha256', async () => {
  const manifest = makeSampleManifest()
  const failingReport = await makeFullAcceptanceReport({
    manifest,
    entryOverrides: {
      'codex:t3_host_correlation': {
        status: 'functional_failure',
        reason: 'Message delivered to wrong Codex session in T3 host correlation.',
      },
    },
  })

  // 1. Current report has functional failure -> rejected_functional_failure
  const initialDecision = evaluateGithubReleaseAcceptance({
    manifest,
    report: failingReport,
  })
  assert.equal(initialDecision.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE)
  assert.equal(initialDecision.canPublish, false)
  assert.equal(initialDecision.manualSkipEligible, false)
  assert.equal(initialDecision.hasConfirmedFunctionalFailure, true)
  assert.ok(initialDecision.confirmedDefects.length >= 1)
  assert.equal(initialDecision.confirmedDefects[0].zipSha256, manifest.zipSha256)

  // 2. Subsequent rerun passes 15/15 on the SAME candidate ZIP -> MUST STILL BE REJECTED via priorReports
  const rerunPassingReport = await makeFullAcceptanceReport({ manifest })
  const rerunWithPriorDecision = evaluateGithubReleaseAcceptance({
    manifest,
    report: rerunPassingReport,
    priorReports: [failingReport],
  })
  assert.equal(rerunWithPriorDecision.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE)
  assert.equal(rerunWithPriorDecision.canPublish, false)
  assert.equal(rerunWithPriorDecision.manualSkipEligible, false)
  assert.equal(rerunWithPriorDecision.hasConfirmedFunctionalFailure, true)

  // 3. Even if failing report is deleted, persisted defectLedger for zipSha256 STILL blocks rerun OR missing report
  const defectRecord = createConfirmedDefectRecord({ manifest, report: failingReport })
  const ledger = mergeDefectLedger([], [defectRecord])
  const rerunWithLedgerDecision = evaluateGithubReleaseAcceptance({
    manifest,
    report: rerunPassingReport,
    defectLedger: ledger,
  })
  assert.equal(rerunWithLedgerDecision.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE)
  assert.equal(rerunWithLedgerDecision.canPublish, false)
  assert.equal(rerunWithLedgerDecision.manualSkipEligible, false)
  assert.equal(rerunWithLedgerDecision.hasConfirmedFunctionalFailure, true)

  const deletedReportWithLedger = evaluateGithubReleaseAcceptance({
    manifest,
    report: null,
    defectLedger: ledger,
  })
  assert.equal(deletedReportWithLedger.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE)
  assert.equal(deletedReportWithLedger.canPublish, false)
  assert.equal(deletedReportWithLedger.manualSkipEligible, false)

  // 4. A rebuilt candidate ZIP with a DIFFERENT zipSha256 is NOT blocked by the old ZIP's defect ledger
  const rebuiltManifest = makeSampleManifest({
    releaseTaskId: 'release-v0.3.0-run-9002-attempt-1',
    workflowRunId: '9002',
    source: 'github-actions-run:9002',
    zipSha256: OTHER_ZIP_SHA256,
    artifactName: 'release-candidate-release-v0.3.0-run-9002-attempt-1',
  })
  const rebuiltPassingReport = await makeFullAcceptanceReport({ manifest: rebuiltManifest })
  const rebuiltDecision = evaluateGithubReleaseAcceptance({
    manifest: rebuiltManifest,
    report: rebuiltPassingReport,
    defectLedger: ledger,
  })
  assert.equal(rebuiltDecision.status, RELEASE_ACCEPTANCE_STATUSES.ACCEPTED)
  assert.equal(rebuiltDecision.canPublish, true)
  assert.equal(rebuiltDecision.hasConfirmedFunctionalFailure, false)
})

test('Slice 4: comment handoff serialization & waitForGithubReleaseAcceptance never auto-continues on timeout and honors defect history', async () => {
  const manifest = makeSampleManifest()
  const passingReport = await makeFullAcceptanceReport({ manifest })
  const commentBody = formatReportCommentBody({ manifest, report: passingReport })

  const parsed = extractHandoffRecordsFromComments([{ body: commentBody }])
  assert.equal(parsed.reports.length, 1)
  assert.equal(parsed.reports[0].releaseTaskId, manifest.releaseTaskId)
  assert.equal(parsed.defectRecords.length, 0)

  // 1. Timeout with no reports -> waiting_for_acceptance, canPublish=false, timedOut=true
  let clockMs = 0
  const timeoutRes = await waitForGithubReleaseAcceptance({
    manifest,
    pollIntervalMs: 1000,
    timeoutMs: 2500,
    now: () => clockMs,
    sleep: async ms => {
      clockMs += ms
    },
    fetchReports: async () => ({ reports: [], defectRecords: [] }),
  })
  assert.equal(timeoutRes.status, RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE)
  assert.equal(timeoutRes.canPublish, false)
  assert.equal(timeoutRes.timedOut, true)

  // 2. Arrives on poll #2 -> accepted with canPublish=true
  let pollCount = 0
  clockMs = 0
  const arrivedRes = await waitForGithubReleaseAcceptance({
    manifest,
    pollIntervalMs: 500,
    timeoutMs: 5000,
    now: () => clockMs,
    sleep: async ms => {
      clockMs += ms
    },
    fetchReports: async () => {
      pollCount += 1
      if (pollCount < 2) return { reports: [], defectRecords: [] }
      return extractHandoffRecordsFromComments([{ body: commentBody }])
    },
  })
  assert.equal(pollCount, 2)
  assert.equal(arrivedRes.status, RELEASE_ACCEPTANCE_STATUSES.ACCEPTED)
  assert.equal(arrivedRes.canPublish, true)

  // 3. Earlier comment had functional_failure + defect record, later comment has passing rerun -> rejected_functional_failure
  const failingReport = await makeFullAcceptanceReport({
    manifest,
    entryOverrides: {
      'dsh:dsh_web_plugin': {
        status: 'functional_failure',
        reason: 'DSH Web approval artifact appeared prior to user approval.',
      },
    },
  })
  const defectRecord = createConfirmedDefectRecord({ manifest, report: failingReport })
  const failingComment = formatReportCommentBody({ manifest, report: failingReport, defectRecord })
  const historyRes = await waitForGithubReleaseAcceptance({
    manifest,
    pollIntervalMs: 500,
    timeoutMs: 5000,
    now: () => 0,
    sleep: async () => {},
    fetchReports: async () =>
      extractHandoffRecordsFromComments([
        { body: failingComment },
        { body: commentBody },
      ]),
  })
  assert.equal(historyRes.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE)
  assert.equal(historyRes.canPublish, false)
  assert.equal(historyRes.hasConfirmedFunctionalFailure, true)
})

test('Slice 5a: sanitizeHandoffReport strips credentials, personal paths, and raw prompts and assertSanitizedPayloadClean catches leaks', async () => {
  const dirtyReport = {
    releaseTaskId: 'release-v0.3.0-run-9001-attempt-1',
    overallStatus: 'passed',
    debugPath: '/Users/alice/Repos/agent-deck/secret-notes.txt',
    authHeader: 'Authorization: Bearer super_secret_token_value_999',
    apiKey: 'sk-proj-1234567890abcdef123456',
    ghToken: 'ghp_1234567890abcdefghijklmnop',
    userPrompt: 'Please read my private tax return in /Users/alice/Documents',
    rawSession: [{ role: 'user', content: 'private conversation' }],
    notes: 'raw_prompt="top secret prompt" and SESSION_TRANSCRIPT_BEGIN secret transcript SESSION_TRANSCRIPT_END',
  }

  // Raw dirty report MUST fail clean check
  const dirtyCheck = assertSanitizedPayloadClean(dirtyReport)
  assert.equal(dirtyCheck.clean, false)
  assert.ok(dirtyCheck.violations.length >= 3)

  // Sanitized report MUST pass clean check and contain zero secrets/personal paths/raw prompts
  const cleaned = sanitizeHandoffReport(dirtyReport, {
    cwd: '/Users/alice/Repos/agent-deck',
    homeDir: '/Users/alice',
  })
  const cleanCheck = assertSanitizedPayloadClean(cleaned)
  assert.equal(cleanCheck.clean, true, `Unexpected sanitization leaks: ${JSON.stringify(cleanCheck.violations)}`)

  const serialized = JSON.stringify(cleaned)
  assert.equal(serialized.includes('/Users/alice'), false)
  assert.equal(serialized.includes('sk-proj-1234567890abcdef123456'), false)
  assert.equal(serialized.includes('ghp_1234567890abcdefghijklmnop'), false)
  assert.equal(serialized.includes('super_secret_token_value_999'), false)
  assert.equal(serialized.includes('private tax return'), false)
  assert.equal(serialized.includes('private conversation'), false)
  assert.equal(serialized.includes('top secret prompt'), false)
})

test('Slice 5b: non-publishing drill verifies exact original ZIP SHA-256 and tested commit tag without publishing; tampered ZIP or drifted commit blocks publish', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-publish-drill-'))
  try {
    const zipPath = join(workDir, 'AgentDeck-v0.3.0-macos-arm64.zip')
    const zipBytes = Buffer.from('PK\x03\x04exact-signed-release-candidate-bytes')
    await writeFile(zipPath, zipBytes)
    const exactSha256 = createHash('sha256').update(zipBytes).digest('hex')

    const manifest = makeSampleManifest({ zipSha256: exactSha256 })
    const report = await makeFullAcceptanceReport({ manifest })
    const evaluation = evaluateGithubReleaseAcceptance({ manifest, report })
    assert.equal(evaluation.status, RELEASE_ACCEPTANCE_STATUSES.ACCEPTED)

    let publishCalls = 0
    const publishFn = async payload => {
      publishCalls += 1
      return payload
    }

    // 1. Non-publishing drill verifies exact original ZIP SHA-256 & tested commit without publishing
    const drillRes = await verifyPublishArtifactIntegrity({
      manifest,
      evaluation,
      zipPath,
      targetCommit: SAMPLE_COMMIT,
      dryRun: true,
      publishFn,
    })
    assert.equal(drillRes.ok, true)
    assert.equal(drillRes.dryRun, true)
    assert.equal(drillRes.published, false)
    assert.equal(drillRes.verifiedZipSha256, exactSha256)
    assert.equal(drillRes.verifiedCommit, SAMPLE_COMMIT)
    assert.equal(drillRes.verifiedTag, 'v0.3.0')
    assert.equal(publishCalls, 0)

    // 2. Drifted commit (e.g. post-test Info.plist commit!) MUST block publish
    const driftedCommitRes = await verifyPublishArtifactIntegrity({
      manifest,
      evaluation,
      zipPath,
      targetCommit: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      dryRun: false,
      publishFn,
    })
    assert.equal(driftedCommitRes.ok, false)
    assert.equal(driftedCommitRes.reason, 'target_commit_mismatch_before_publish')
    assert.equal(publishCalls, 0)

    // 3. Rebuilt/swapped ZIP before upload MUST block publish
    const swappedZipPath = join(workDir, 'AgentDeck-v0.3.0-rebuilt.zip')
    await writeFile(swappedZipPath, Buffer.from('PK\x03\x04different-rebuilt-zip-bytes'))
    const swappedRes = await verifyPublishArtifactIntegrity({
      manifest,
      evaluation,
      zipPath: swappedZipPath,
      targetCommit: SAMPLE_COMMIT,
      dryRun: false,
      publishFn,
    })
    assert.equal(swappedRes.ok, false)
    assert.equal(swappedRes.reason, 'zip_sha256_mismatch_before_publish')
    assert.equal(publishCalls, 0)

    // 4. Waiting/rejected evaluation MUST block publish
    const waitingEval = evaluateGithubReleaseAcceptance({ manifest, report: null, timedOut: true })
    const blockedRes = await verifyPublishArtifactIntegrity({
      manifest,
      evaluation: waitingEval,
      zipPath,
      targetCommit: SAMPLE_COMMIT,
      dryRun: false,
      publishFn,
    })
    assert.equal(blockedRes.ok, false)
    assert.equal(blockedRes.reason, 'evaluation_not_accepted')
    assert.equal(publishCalls, 0)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

const claimCliPath = fileURLToPath(new URL('../../scripts/testing/claim-release-acceptance.mjs', import.meta.url))
const githubAcceptanceCliPath = fileURLToPath(
  new URL('../../scripts/testing/github-release-acceptance.mjs', import.meta.url),
)
const releaseWorkflowPath = fileURLToPath(new URL('../../.github/workflows/release.yml', import.meta.url))

test('Slice 6a: local claim CLI stops BEFORE launching app or invoking models when source or ZIP SHA-256 mismatches', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-claim-mismatch-'))
  try {
    const zipBytes = Buffer.from('PK\x03\x04corrupted-or-tampered-zip-payload')
    const zipPath = join(workDir, 'AgentDeck-v0.3.0-macos-arm64.zip')
    await writeFile(zipPath, zipBytes)

    // Case 1: ZIP SHA-256 mismatch
    const manifestWithOtherSha = makeSampleManifest({ zipSha256: SAMPLE_ZIP_SHA256 })
    let acceptanceCalls = 0
    let uploadCalls = 0
    const shaMismatchRes = await claimAndRunReleaseAcceptance({
      runId: '9001',
      taskId: manifestWithOtherSha.releaseTaskId,
      workDir,
      transport: {
        async fetchCandidate() {
          return { manifest: manifestWithOtherSha, zipPath }
        },
        async uploadReport() {
          uploadCalls += 1
          return { ok: true }
        },
      },
      runAcceptance: async () => {
        acceptanceCalls += 1
        throw new Error('MUST NOT launch app or invoke models when SHA-256 mismatches')
      },
    })

    assert.equal(shaMismatchRes.ok, false)
    assert.equal(shaMismatchRes.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH)
    assert.equal(shaMismatchRes.phase, 'preflight_verification')
    assert.equal(shaMismatchRes.appLaunched, false)
    assert.equal(shaMismatchRes.modelsInvoked, false)
    assert.equal(shaMismatchRes.uploaded, false)
    assert.equal(acceptanceCalls, 0)
    assert.equal(uploadCalls, 0)

    // Case 2: Source mismatch (e.g. manifest claims local-dry-run instead of github-actions-run:9001)
    const exactSha = createHash('sha256').update(zipBytes).digest('hex')
    const manifestWrongSource = makeSampleManifest({
      zipSha256: exactSha,
      source: 'local-dry-run',
    })
    const sourceMismatchRes = await claimAndRunReleaseAcceptance({
      runId: '9001',
      taskId: manifestWrongSource.releaseTaskId,
      workDir,
      transport: {
        async fetchCandidate() {
          return { manifest: manifestWrongSource, zipPath }
        },
        async uploadReport() {
          uploadCalls += 1
          return { ok: true }
        },
      },
      runAcceptance: async () => {
        acceptanceCalls += 1
        throw new Error('MUST NOT launch app or invoke models when source mismatches')
      },
    })

    assert.equal(sourceMismatchRes.ok, false)
    assert.equal(sourceMismatchRes.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH)
    assert.equal(sourceMismatchRes.phase, 'preflight_verification')
    assert.equal(sourceMismatchRes.appLaunched, false)
    assert.equal(sourceMismatchRes.modelsInvoked, false)
    assert.equal(acceptanceCalls, 0)
    assert.equal(uploadCalls, 0)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('Slice 6b: local claim CLI happy path verifies SHA-256, runs isolated acceptance, strips sensitive data, and uploads matching report', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-claim-happy-'))
  try {
    const zipBytes = Buffer.from('PK\x03\x04verified-candidate-release-zip')
    const zipPath = join(workDir, 'AgentDeck-v0.3.0-macos-arm64.zip')
    await writeFile(zipPath, zipBytes)
    const exactSha = createHash('sha256').update(zipBytes).digest('hex')
    const manifest = makeSampleManifest({ zipSha256: exactSha, handoffIssueNumber: 444 })

    let observedAcceptanceOpts = null
    let uploadedPayload = null

    const res = await claimAndRunReleaseAcceptance({
      runId: '9001',
      taskId: manifest.releaseTaskId,
      allowRealModels: false,
      cwd: '/Users/alice/Repos/agent-deck',
      homeDir: '/Users/alice',
      workDir,
      transport: {
        async fetchCandidate() {
          return { manifest, zipPath }
        },
        async uploadReport(payload) {
          uploadedPayload = payload
          return { ok: true, commentUrl: 'https://github.com/TsichiChang/agent-deck/issues/444#issuecomment-1' }
        },
      },
      runAcceptance: async opts => {
        observedAcceptanceOpts = opts
        const baseReport = await makeFullAcceptanceReport({ manifest })
        // Inject sensitive fields to prove claim CLI scrubs them BEFORE uploading!
        baseReport.debugPath = '/Users/alice/private/key.txt'
        baseReport.apiKey = 'sk-proj-secret1234567890abcdef'
        baseReport.userPrompt = 'Never upload this user prompt'
        return { report: baseReport, html: '<html>ok</html>', exitCode: 0 }
      },
    })

    assert.equal(res.ok, true)
    assert.equal(res.status, 'passed')
    assert.equal(res.exitCode, 0)
    assert.equal(res.appLaunched, true)
    assert.equal(res.uploaded, true)
    assert.equal(observedAcceptanceOpts.zipPath, zipPath)
    assert.equal(observedAcceptanceOpts.expectedSha256, exactSha)
    assert.equal(observedAcceptanceOpts.expectedSource, manifest.source)
    assert.equal(observedAcceptanceOpts.expectedVersion, manifest.version)
    assert.equal(observedAcceptanceOpts.expectedBuild, manifest.build)
    assert.equal(observedAcceptanceOpts.explicitReleaseAcceptance, true)
    assert.equal(observedAcceptanceOpts.allowRealModels, false)

    assert.ok(uploadedPayload, 'Expected sanitized report upload to transport')
    const cleanCheck = assertSanitizedPayloadClean(uploadedPayload.sanitizedReport)
    assert.equal(cleanCheck.clean, true, `Uploaded report leaked sensitive data: ${JSON.stringify(cleanCheck.violations)}`)
    assert.equal(uploadedPayload.commentBody.includes('/Users/alice'), false)
    assert.equal(uploadedPayload.commentBody.includes('sk-proj-secret'), false)
    assert.equal(uploadedPayload.commentBody.includes('Never upload this user prompt'), false)
    assert.equal(uploadedPayload.defectRecord, null)

    // End-to-end roundtrip: GitHub evaluator accepts the exact uploaded comment!
    const extracted = extractHandoffRecordsFromComments([{ body: uploadedPayload.commentBody }])
    const evaluation = evaluateGithubReleaseAcceptance({
      manifest,
      report: extracted.reports[0],
      defectLedger: extracted.defectRecords,
    })
    assert.equal(evaluation.status, RELEASE_ACCEPTANCE_STATUSES.ACCEPTED)
    assert.equal(evaluation.canPublish, true)
    assert.equal(evaluation.requiresApproval, false)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('Slice 6c: local claim CLI uploads immutable defectRecord on confirmed functional_failure and CLI parses args/help cleanly', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-claim-defect-'))
  try {
    const zipBytes = Buffer.from('PK\x03\x04defect-candidate-release-zip')
    const zipPath = join(workDir, 'AgentDeck-v0.3.0-macos-arm64.zip')
    await writeFile(zipPath, zipBytes)
    const exactSha = createHash('sha256').update(zipBytes).digest('hex')
    const manifest = makeSampleManifest({ zipSha256: exactSha, handoffIssueNumber: 445 })

    let uploadedPayload = null
    const res = await claimAndRunReleaseAcceptance({
      runId: '9001',
      taskId: manifest.releaseTaskId,
      workDir,
      transport: {
        async fetchCandidate() {
          return { manifest, zipPath }
        },
        async uploadReport(payload) {
          uploadedPayload = payload
          return { ok: true }
        },
      },
      runAcceptance: async () => {
        const report = await makeFullAcceptanceReport({
          manifest,
          entryOverrides: {
            'claude:hook': {
              status: 'functional_failure',
              reason: 'Claude Code hook state diverged from UI projection.',
            },
          },
        })
        return { report, html: '<html>fail</html>', exitCode: 1 }
      },
    })

    assert.equal(res.ok, false)
    assert.equal(res.status, 'functional_failure')
    assert.equal(res.exitCode, 1)
    assert.equal(res.uploaded, true)
    assert.ok(uploadedPayload?.defectRecord)
    assert.equal(uploadedPayload.defectRecord.zipSha256, exactSha)

    // Verify CLI --help and argument parsing
    const parsed = parseClaimArgs([
      '--run-id', '9001',
      '--task-id', 'release-v0.3.0-run-9001-attempt-1',
      '--issue', '445',
      '--allow-real-models',
      '--json',
    ])
    assert.equal(parsed.runId, '9001')
    assert.equal(parsed.taskId, 'release-v0.3.0-run-9001-attempt-1')
    assert.equal(parsed.issueNumber, 445)
    assert.equal(parsed.allowRealModels, true)
    assert.equal(parsed.json, true)

    const helpRun = spawnSync(process.execPath, [claimCliPath, '--help'], { encoding: 'utf8' })
    assert.equal(helpRun.status, 0)
    assert.match(helpRun.stdout, /claim-release-acceptance\.mjs/)

    const missingArgsRun = spawnSync(process.execPath, [claimCliPath], { encoding: 'utf8' })
    assert.equal(missingArgsRun.status, 2)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('Slice 7a: github-release-acceptance.mjs CLI executes full non-publishing drill (create-manifest -> wait-and-evaluate -> verify-publish --dry-run)', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-gh-cli-drill-'))
  try {
    const zipBytes = Buffer.from('PK\x03\x04end-to-end-drill-original-zip')
    const zipPath = join(workDir, 'AgentDeck-v0.3.0-macos-arm64.zip')
    await writeFile(zipPath, zipBytes)
    const exactSha = createHash('sha256').update(zipBytes).digest('hex')

    const manifestPath = join(workDir, 'candidate-manifest.json')
    const createRun = spawnSync(
      process.execPath,
      [
        githubAcceptanceCliPath,
        'create-manifest',
        '--zip', zipPath,
        '--commit', SAMPLE_COMMIT,
        '--version', '0.3.0',
        '--build', '310',
        '--run-id', '9123',
        '--attempt', '1',
        '--repo', 'TsichiChang/agent-deck',
        '--bundled-node-version', 'v22.14.0',
        '--dry-run',
        '--out', manifestPath,
      ],
      { encoding: 'utf8' },
    )
    assert.equal(createRun.status, 0, `create-manifest failed: ${createRun.stderr}`)
    const manifest = JSON.parse(await readFile(manifestPath, 'utf8'))
    assert.equal(manifest.zipSha256, exactSha)
    assert.equal(manifest.commit, SAMPLE_COMMIT)
    assert.equal(manifest.tag, 'v0.3.0')
    assert.equal(manifest.dryRun, true)

    // 1. Empty comments + timeout 0 -> exits 3 (waiting_for_acceptance, never auto-continues)
    const emptyCommentsPath = join(workDir, 'empty-comments.json')
    await writeFile(emptyCommentsPath, '[]\n', 'utf8')
    const waitEvalPath = join(workDir, 'wait-eval.json')
    const waitingRun = spawnSync(
      process.execPath,
      [
        githubAcceptanceCliPath,
        'wait-and-evaluate',
        '--manifest', manifestPath,
        '--comments-json', emptyCommentsPath,
        '--timeout-ms', '0',
        '--poll-interval-ms', '10',
        '--out', waitEvalPath,
      ],
      { encoding: 'utf8' },
    )
    assert.equal(waitingRun.status, 3, `Expected waiting exit code 3, got ${waitingRun.status}: ${waitingRun.stderr}`)
    const waitingEval = JSON.parse(await readFile(waitEvalPath, 'utf8'))
    assert.equal(waitingEval.status, RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE)
    assert.equal(waitingEval.canPublish, false)
    assert.equal(waitingEval.timedOut, true)

    // 2. Valid matching 15/15 passing comment -> exits 0 (accepted, canPublish=true)
    const passingReport = await makeFullAcceptanceReport({ manifest })
    const passCommentsPath = join(workDir, 'pass-comments.json')
    await writeFile(
      passCommentsPath,
      JSON.stringify([{ body: formatReportCommentBody({ manifest, report: passingReport }) }], null, 2),
      'utf8',
    )
    const passEvalPath = join(workDir, 'pass-eval.json')
    const acceptedRun = spawnSync(
      process.execPath,
      [
        githubAcceptanceCliPath,
        'wait-and-evaluate',
        '--manifest', manifestPath,
        '--comments-json', passCommentsPath,
        '--timeout-ms', '0',
        '--out', passEvalPath,
      ],
      { encoding: 'utf8' },
    )
    assert.equal(acceptedRun.status, 0, `Expected accepted exit code 0, got ${acceptedRun.status}: ${acceptedRun.stderr}`)
    const acceptedEval = JSON.parse(await readFile(passEvalPath, 'utf8'))
    assert.equal(acceptedEval.status, RELEASE_ACCEPTANCE_STATUSES.ACCEPTED)
    assert.equal(acceptedEval.canPublish, true)

    // 3. verify-publish --dry-run verifies exact original ZIP SHA-256 & tested commit
    const publishVerifyOut = join(workDir, 'publish-verify.json')
    const publishDrillRun = spawnSync(
      process.execPath,
      [
        githubAcceptanceCliPath,
        'verify-publish',
        '--manifest', manifestPath,
        '--evaluation', passEvalPath,
        '--zip', zipPath,
        '--target-commit', SAMPLE_COMMIT,
        '--dry-run',
        '--out', publishVerifyOut,
      ],
      { encoding: 'utf8' },
    )
    assert.equal(publishDrillRun.status, 0, `verify-publish failed: ${publishDrillRun.stderr}`)
    const drillPayload = JSON.parse(await readFile(publishVerifyOut, 'utf8'))
    assert.equal(drillPayload.ok, true)
    assert.equal(drillPayload.dryRun, true)
    assert.equal(drillPayload.published, false)
    assert.equal(drillPayload.verifiedZipSha256, exactSha)
    assert.equal(drillPayload.verifiedCommit, SAMPLE_COMMIT)
    assert.equal(drillPayload.verifiedTag, 'v0.3.0')
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('Slice 7b: .github/workflows/release.yml is valid YAML and enforces full L1-L3, L4 P0, build-time version injection, formal package verification, local acceptance gate, and non-publishing dry_run drill', async () => {
  const yamlText = await readFile(releaseWorkflowPath, 'utf8')

  // 1. Validate YAML syntax via ruby standard library
  const rubyCheck = spawnSync(
    'ruby',
    ['-ryaml', '-rjson', '-e', 'doc = YAML.load_file(ARGV[0]); puts JSON.generate(doc)', releaseWorkflowPath],
    { encoding: 'utf8' },
  )
  assert.equal(rubyCheck.status, 0, `release.yml YAML parse failed: ${rubyCheck.stderr}`)
  const workflow = JSON.parse(rubyCheck.stdout)

  // 2. Inputs include version, prerelease, draft, and dry_run non-publishing drill
  // Note: Ruby YAML 1.1 parses bare `on:` as boolean key `true` -> JSON `"true"`.
  const onSection = workflow.on ?? workflow.true ?? {}
  const dispatchInputs = onSection?.workflow_dispatch?.inputs ?? {}
  assert.ok(dispatchInputs.version, 'release.yml must accept version input')
  assert.ok(dispatchInputs.dry_run, 'release.yml must support non-publishing dry_run drill input')
  assert.ok(dispatchInputs.acceptance_wait_timeout_minutes, 'release.yml must expose configurable acceptance wait timeout')

  // 3. Mandatory full L1-L3 (pr-tests.yml) and core P0 L4 (l4-ui-automation.yml) gates
  const jobs = workflow.jobs ?? {}
  const jobEntries = Object.entries(jobs)
  assert.ok(
    jobEntries.some(([, j]) => j.uses === './.github/workflows/pr-tests.yml'),
    'release.yml must call ./.github/workflows/pr-tests.yml for full L1-L3 + Node gate',
  )
  assert.ok(
    jobEntries.some(([, j]) => j.uses === './.github/workflows/l4-ui-automation.yml'),
    'release.yml must call ./.github/workflows/l4-ui-automation.yml for core P0 L4 gate',
  )

  // 4. Build-time version & build injection with NO post-test Info.plist commit or push to main!
  assert.match(yamlText, /AGENTDECK_VERSION:/)
  assert.match(yamlText, /AGENTDECK_BUILD_NUMBER:/)
  assert.equal(
    /git\s+commit\s+.*release|git\s+push\s+origin\s+HEAD:main|PlistBuddy\s+-c\s+"Set\s+:CFBundleShortVersionString.*Info\.plist"/.test(
      yamlText,
    ),
    false,
    'release.yml MUST NOT commit or push Info.plist after tests; tag must point strictly to the tested commit',
  )

  // 5. Formal release package & bundled Node parity verification
  assert.match(yamlText, /scripts\/testing\/verify-release-package\.mjs/)

  // 6. Immutable candidate manifest + local acceptance wait/evaluation + publish SHA-256 re-check
  assert.match(yamlText, /scripts\/testing\/github-release-acceptance\.mjs\s+create-manifest/)
  assert.match(yamlText, /scripts\/testing\/github-release-acceptance\.mjs\s+wait-and-evaluate/)
  assert.match(yamlText, /scripts\/testing\/github-release-acceptance\.mjs\s+verify-publish/)
  assert.match(yamlText, /scripts\/testing\/claim-release-acceptance\.mjs/)

  // 7. Wait/evaluate job exposes clean outputs for downstream #121 manual skip approval
  const waitJob = jobs['wait-and-evaluate-acceptance']
  assert.ok(waitJob, 'release.yml must define wait-and-evaluate-acceptance job')
  for (const outKey of [
    'acceptance_status',
    'can_publish',
    'manual_skip_eligible',
    'has_confirmed_functional_failure',
  ]) {
    assert.ok(
      waitJob.outputs && Object.prototype.hasOwnProperty.call(waitJob.outputs, outKey),
      `wait-and-evaluate-acceptance must expose output "${outKey}"`,
    )
  }

  // 8. Publish job gates strictly on accepted & can_publish & no confirmed functional failure, and skips gh release create on dry_run
  const publishJob = jobs['publish-release']
  assert.ok(publishJob, 'release.yml must define publish-release job')
  assert.match(String(publishJob.if ?? ''), /acceptance_status == 'accepted'/)
  assert.match(String(publishJob.if ?? ''), /can_publish == 'true'/)
  assert.match(String(publishJob.if ?? ''), /has_confirmed_functional_failure != 'true'/)
  assert.match(yamlText, /--target\s+"?\$\{?TESTED_COMMIT\}?"?/)
})

test('Slice 8: evaluator rejects forged reports missing toolVersions, incomplete <15 entries, non-passed concurrency, or unredacted leaks', async () => {
  const manifest = makeSampleManifest()
  const validReport = await makeFullAcceptanceReport({ manifest })

  // 1. Forged report claiming passed with only 14 entries
  const truncatedReport = {
    ...validReport,
    entries: validReport.entries.slice(0, 14),
  }
  const truncatedDecision = evaluateGithubReleaseAcceptance({ manifest, report: truncatedReport })
  assert.equal(truncatedDecision.canPublish, false)
  assert.equal(truncatedDecision.status, RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE)

  // 2. Forged report claiming passed with empty toolVersions
  const noToolsReport = {
    ...validReport,
    toolVersions: {},
  }
  const noToolsDecision = evaluateGithubReleaseAcceptance({ manifest, report: noToolsReport })
  assert.equal(noToolsDecision.canPublish, false)

  // 3. Forged report claiming passed with non-passed multiAgentConcurrency
  const noConcurrencyReport = {
    ...validReport,
    multiAgentConcurrency: { status: 'not_run' },
  }
  const noConcurrencyDecision = evaluateGithubReleaseAcceptance({ manifest, report: noConcurrencyReport })
  assert.equal(noConcurrencyDecision.canPublish, false)

  // 4. Report containing unredacted personal path or API key cannot be accepted
  const leakyReport = {
    ...validReport,
    notes: 'leaked /Users/bob/secret and sk-proj-abcdef1234567890',
  }
  const leakyDecision = evaluateGithubReleaseAcceptance({ manifest, report: leakyReport })
  assert.equal(leakyDecision.canPublish, false)
  assert.equal(leakyDecision.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH)
})

test('fetchIssueCommentsViaGh and fetchWorkflowRunApprovalsViaGh pass --slurp and flatten multi-page gh api --paginate output', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'ad-gh-paginate-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  const fakeGh = join(dir, 'gh')
  await writeFile(
    fakeGh,
    `#!/bin/sh
has_slurp=0
for arg in "$@"; do
  if [ "$arg" = "--slurp" ]; then has_slurp=1; fi
done
if [ "$has_slurp" -eq 1 ]; then
  printf '[[{"id":1},{"id":2}],[{"id":3}]]\\n'
else
  printf '[{"id":1},{"id":2}][{"id":3}]\\n'
fi
`,
    'utf8',
  )
  await chmod(fakeGh, 0o755)

  const comments = fetchIssueCommentsViaGh({ issueNumber: 134, repo: 'TsichiChang/agent-deck', ghBin: fakeGh })
  assert.deepEqual(comments.map(c => c.id), [1, 2, 3])

  const approvals = fetchWorkflowRunApprovalsViaGh({ runId: '53301647363', repo: 'TsichiChang/agent-deck', ghBin: fakeGh })
  assert.deepEqual(approvals.map(a => a.id), [1, 2, 3])
})
