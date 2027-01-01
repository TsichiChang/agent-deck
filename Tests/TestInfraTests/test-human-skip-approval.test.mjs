import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { loadSupportedAcceptanceMatrix } from '../../scripts/testing/acceptance-drivers/index.mjs'
import { REQUIRED_P0_WORKFLOWS } from '../../scripts/testing/l4-release-gate.mjs'
import {
  REQUIRED_PACKAGE_VERIFICATION_STEPS,
  verifyLocalReleaseEligibility,
} from '../../scripts/testing/local-release-gate.mjs'
import { buildMultiAgentAcceptanceReport } from '../../scripts/testing/multi-agent-acceptance.mjs'
import { DEFAULT_PR_REQUIRED_SUITES } from '../../scripts/testing/pr-gate.mjs'
import {
  HUMAN_SKIP_DECISIONS,
  HUMAN_SKIP_ENVIRONMENT,
  HUMAN_SKIP_EXIT_CODES,
  HUMAN_SKIP_LABELS,
  classifyApprovalActor,
  evaluateHumanSkipApproval,
  verifyDeploymentApprovalAudit,
  verifyHumanSkipApprovalRecord,
} from '../../scripts/testing/human-skip-approval.mjs'
import {
  RELEASE_ACCEPTANCE_STATUSES,
  createCandidateManifest,
  createConfirmedDefectRecord,
  evaluateGithubReleaseAcceptance,
  formatReportCommentBody,
  mergeDefectLedger,
  verifyPublishArtifactIntegrity,
} from '../../scripts/testing/github-release-acceptance.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const githubAcceptanceCliPath = join(repoRoot, 'scripts/testing/github-release-acceptance.mjs')
const humanSkipCliPath = join(repoRoot, 'scripts/testing/human-skip-approval.mjs')
const releaseWorkflowPath = join(repoRoot, '.github/workflows/release.yml')
const envSetupDocPath = join(repoRoot, 'docs/testing/github-environment-setup.md')

const SAMPLE_COMMIT = 'a1b2c3d4e5f60718293a4b5c6d7e8f9012345678'
const OTHER_COMMIT = 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef'
const SAMPLE_ZIP_SHA256 = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
const OTHER_ZIP_SHA256 = 'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210'

function makeSampleManifest(overrides = {}) {
  return createCandidateManifest({
    releaseTaskId: 'release-v0.3.0-run-9501-attempt-1',
    workflowRunId: '9501',
    workflowRunAttempt: '1',
    repository: 'TsichiChang/agent-deck',
    commit: SAMPLE_COMMIT,
    version: '0.3.0',
    build: '320',
    zipFilename: 'AgentDeck-v0.3.0-macos-arm64.zip',
    zipSha256: SAMPLE_ZIP_SHA256,
    artifactName: 'release-candidate-release-v0.3.0-run-9501-attempt-1',
    source: 'github-actions-run:9501',
    bundledNodeVersion: 'v22.14.0',
    dryRun: true,
    ...overrides,
  })
}

function makeGithubApprovalRecord({
  login = 'TsichiChang',
  id = 1001,
  type = 'User',
  state = 'approved',
  environment = HUMAN_SKIP_ENVIRONMENT,
  comment = 'Local Mac unavailable; all automated gates passed.',
  workflowRunId = undefined,
  extra = {},
} = {}) {
  return {
    environments: [{ id: 5001, name: environment }],
    state,
    user: { login, id, type },
    comment,
    ...(workflowRunId !== undefined ? { workflowRunId } : {}),
    ...extra,
  }
}

test('Slice 1a: actor identity separation accepts human reviewers (including self-review) and rejects bots, apps, CI, and engineering agents', () => {
  assert.equal(HUMAN_SKIP_ENVIRONMENT, 'release-acceptance-skip-approval')

  // Valid human accounts
  for (const login of ['TsichiChang', 'alice', 'bob-maintainer', 'release_owner']) {
    const res = classifyApprovalActor({ login, id: 42, type: 'User' })
    assert.equal(res.isHuman, true, `Expected human login "${login}" to be accepted`)
    assert.equal(res.login, login)
  }

  // Bot / App / Automation / Agent actors must ALL be rejected
  const nonHumanCases = [
    { login: 'github-actions[bot]', id: 41898282, type: 'Bot' },
    { login: 'github-actions[bot]', id: 41898282, type: 'User' },
    { login: 'dependabot[bot]', id: 49699333, type: 'Bot' },
    { login: 'renovate[bot]', id: 29139614, type: 'Bot' },
    { login: 'agent-deck-bot', id: 9001, type: 'User' },
    { login: 'engineering-agent', id: 9002, type: 'User' },
    { login: 'claude-agent', id: 9003, type: 'User' },
    { login: 'codex-agent', id: 9004, type: 'User' },
    { login: 'ci-runner', id: 9005, type: 'User' },
    { login: 'automation-release', id: 9006, type: 'User' },
    { login: 'copilot', id: 9007, type: 'User' },
    { login: 'TsichiChang', id: 1001, type: 'Bot' },
    { login: 'TsichiChang', id: 1001, type: 'App' },
    { login: '', id: 1001, type: 'User' },
    null,
  ]

  for (const actor of nonHumanCases) {
    const res = classifyApprovalActor(actor)
    assert.equal(
      res.isHuman,
      false,
      `Expected non-human actor ${JSON.stringify(actor)} to be rejected`,
    )
    assert.ok(res.reason, 'Rejected actor must include an explanatory reason')
  }
})

test('Slice 1b: deployment approval audit verifies explicit human GitHub Environment approval (including releaser self-approval) and rejects substitutes', () => {
  const manifest = makeSampleManifest()

  // 1. Valid human approval where releaser approves their own release (prevent_self_review: false)
  const selfApproval = verifyDeploymentApprovalAudit({
    approvals: [makeGithubApprovalRecord({ login: 'TsichiChang', state: 'approved' })],
    environment: HUMAN_SKIP_ENVIRONMENT,
    workflowRunId: manifest.workflowRunId,
    manifest,
    triggeringActor: 'TsichiChang',
  })
  assert.equal(selfApproval.ok, true)
  assert.equal(selfApproval.status, 'approved')
  assert.equal(selfApproval.approver, 'TsichiChang')
  assert.equal(selfApproval.selfApproved, true)

  // 2. Manual workflow trigger by human WITHOUT an actual Environment deployment approval record -> NOT approved
  const manualTriggerNoApproval = verifyDeploymentApprovalAudit({
    approvals: [],
    environment: HUMAN_SKIP_ENVIRONMENT,
    workflowRunId: manifest.workflowRunId,
    manifest,
    triggeringActor: 'TsichiChang',
    triggerContext: { manualWorkflowTrigger: true },
  })
  assert.equal(manualTriggerNoApproval.ok, false)
  assert.notEqual(manualTriggerNoApproval.status, 'approved')

  // 3. Workflow dispatch input attempting to skip acceptance -> REJECTED
  const workflowInputBypass = verifyDeploymentApprovalAudit({
    approvals: [],
    environment: HUMAN_SKIP_ENVIRONMENT,
    workflowRunId: manifest.workflowRunId,
    manifest,
    triggeringActor: 'TsichiChang',
    triggerContext: { workflowInputs: { skip_acceptance: true } },
  })
  assert.equal(workflowInputBypass.ok, false)
  assert.equal(workflowInputBypass.status, 'rejected')
  assert.ok(workflowInputBypass.codes.includes('workflow_input_cannot_approve'))

  // 4. Automatic retry or wait timeout without approval -> REJECTED / NOT approved
  const autoRetryAttempt = verifyDeploymentApprovalAudit({
    approvals: [],
    environment: HUMAN_SKIP_ENVIRONMENT,
    workflowRunId: manifest.workflowRunId,
    manifest,
    triggerContext: { isAutoRetry: true },
  })
  assert.equal(autoRetryAttempt.ok, false)
  assert.equal(autoRetryAttempt.status, 'rejected')
  assert.ok(autoRetryAttempt.codes.includes('auto_retry_cannot_approve'))

  const timeoutAttempt = verifyDeploymentApprovalAudit({
    approvals: [],
    environment: HUMAN_SKIP_ENVIRONMENT,
    workflowRunId: manifest.workflowRunId,
    manifest,
    triggerContext: { waitTimedOut: true },
  })
  assert.equal(timeoutAttempt.ok, false)
  assert.notEqual(timeoutAttempt.status, 'approved')

  // 5. Bot approval record in the right environment -> REJECTED
  const botApproval = verifyDeploymentApprovalAudit({
    approvals: [makeGithubApprovalRecord({ login: 'github-actions[bot]', type: 'Bot', state: 'approved' })],
    environment: HUMAN_SKIP_ENVIRONMENT,
    workflowRunId: manifest.workflowRunId,
    manifest,
  })
  assert.equal(botApproval.ok, false)
  assert.equal(botApproval.status, 'rejected')
  assert.ok(botApproval.codes.includes('non_human_approver'))

  // 6. Approval in a different GitHub Environment -> NOT valid
  const wrongEnvApproval = verifyDeploymentApprovalAudit({
    approvals: [makeGithubApprovalRecord({ environment: 'production', state: 'approved' })],
    environment: HUMAN_SKIP_ENVIRONMENT,
    workflowRunId: manifest.workflowRunId,
    manifest,
  })
  assert.equal(wrongEnvApproval.ok, false)

  // 7. Explicit rejection by human reviewer -> REJECTED
  const rejectedByHuman = verifyDeploymentApprovalAudit({
    approvals: [makeGithubApprovalRecord({ login: 'TsichiChang', state: 'rejected', comment: 'Wait for local Mac' })],
    environment: HUMAN_SKIP_ENVIRONMENT,
    workflowRunId: manifest.workflowRunId,
    manifest,
  })
  assert.equal(rejectedByHuman.ok, false)
  assert.equal(rejectedByHuman.status, 'rejected')
  assert.ok(rejectedByHuman.codes.includes('approval_rejected_by_reviewer'))

  // 8. Approval belonging to a different workflowRunId -> REJECTED
  const staleRunApproval = verifyDeploymentApprovalAudit({
    approvals: [makeGithubApprovalRecord({ login: 'TsichiChang', state: 'approved', workflowRunId: '8888' })],
    environment: HUMAN_SKIP_ENVIRONMENT,
    workflowRunId: manifest.workflowRunId,
    manifest,
  })
  assert.equal(staleRunApproval.ok, false)
  assert.equal(staleRunApproval.status, 'rejected')
  assert.ok(staleRunApproval.codes.includes('workflow_run_id_mismatch'))
})

async function makeFullAcceptanceReport({
  manifest,
  entryOverrides = {},
  concurrencyStatus = 'passed',
  extraFields = {},
} = {}) {
  const matrix = await loadSupportedAcceptanceMatrix()
  const knownKeys = new Set(matrix.entries.map(e => e.entryKey))
  for (const key of Object.keys(entryOverrides)) {
    if (!knownKeys.has(key)) {
      throw new Error(`Unknown acceptance entryKey in test override: "${key}"`)
    }
  }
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
      reason:
        override.reason ??
        (status === 'passed' ? 'All 4 turn correlation pillars verified.' : `Override status: ${status}`),
      correlation: status === 'passed' ? { matched: true, mismatches: [] } : null,
      evidence: null,
    }
  })

  return buildMultiAgentAcceptanceReport({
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
    toolVersions: {
      claude: '1.0.55',
      codex: '0.28.0',
      antigravity: '0.9.1',
      pi: '0.14.2',
      'dsh-web': '2.4.0',
      'dsh-desktop': '2.4.0',
      openclaw: '1.3.1',
      hermes: '0.7.4',
    },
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
}

test('Slice 2a: matched 15/15 passing acceptance bypasses approval completely (zero extra approval needed)', async () => {
  const manifest = makeSampleManifest()
  const report = await makeFullAcceptanceReport({ manifest })
  const evaluation = evaluateGithubReleaseAcceptance({ manifest, report })

  const verdict = evaluateHumanSkipApproval({
    manifest,
    evaluation,
    approvals: [],
    workflowRunId: manifest.workflowRunId,
    triggeringActor: 'TsichiChang',
  })

  assert.equal(verdict.decision, HUMAN_SKIP_DECISIONS.ACCEPTED)
  assert.equal(verdict.decisionLabel, HUMAN_SKIP_LABELS.ACCEPTED)
  assert.equal(verdict.canPublish, true)
  assert.equal(verdict.requiresApproval, false)
  assert.equal(verdict.approvalBypassed, true)
  assert.equal(verdict.exitCode, HUMAN_SKIP_EXIT_CODES.APPROVED)
  assert.equal(verdict.metrics.requiredCount, 15)
  assert.equal(verdict.metrics.passedCount, 15)
  assert.equal(verdict.metrics.manualSkipCount, 0)
  assert.equal(verdict.metrics.passedCountIncludesManualSkip, false)
})

test('Slice 2b: not_run and environment_blocked wait by default, unlock with human Environment approval (including self-approval), bind strictly to candidate, and NEVER inflate passedCount', async () => {
  const manifest = makeSampleManifest()

  // 1. Missing report (local Mac unavailable) without approval -> waits, canPublish=false
  const missingEval = evaluateGithubReleaseAcceptance({ manifest, report: null, timedOut: true })
  const waitingVerdict = evaluateHumanSkipApproval({
    manifest,
    evaluation: missingEval,
    approvals: [],
    workflowRunId: manifest.workflowRunId,
    triggeringActor: 'TsichiChang',
  })
  assert.equal(waitingVerdict.decision, HUMAN_SKIP_DECISIONS.WAITING)
  assert.equal(waitingVerdict.canPublish, false)
  assert.equal(waitingVerdict.exitCode, HUMAN_SKIP_EXIT_CODES.WAITING)
  assert.equal(waitingVerdict.metrics.passedCount, 0)
  assert.equal(waitingVerdict.metrics.manualSkipCount, 0)

  // 2. Missing report WITH valid human self-approval -> manual_skip (人工跳过), passedCount stays 0!
  const missingApproved = evaluateHumanSkipApproval({
    manifest,
    evaluation: missingEval,
    approvals: [makeGithubApprovalRecord({ login: 'TsichiChang', state: 'approved', comment: 'Local Mac offline' })],
    workflowRunId: manifest.workflowRunId,
    triggeringActor: 'TsichiChang',
  })
  assert.equal(missingApproved.decision, HUMAN_SKIP_DECISIONS.MANUAL_SKIP)
  assert.equal(missingApproved.decisionLabel, HUMAN_SKIP_LABELS.MANUAL_SKIP)
  assert.equal(missingApproved.decisionLabel, '人工跳过')
  assert.equal(missingApproved.canPublish, true)
  assert.equal(missingApproved.exitCode, HUMAN_SKIP_EXIT_CODES.APPROVED)
  assert.equal(missingApproved.approver, 'TsichiChang')
  assert.equal(missingApproved.selfApproved, true)
  assert.equal(missingApproved.environment, HUMAN_SKIP_ENVIRONMENT)
  assert.equal(missingApproved.candidate.releaseTaskId, manifest.releaseTaskId)
  assert.equal(missingApproved.candidate.workflowRunId, manifest.workflowRunId)
  assert.equal(missingApproved.candidate.commit, manifest.commit)
  assert.equal(missingApproved.candidate.version, manifest.version)
  assert.equal(missingApproved.candidate.build, manifest.build)
  assert.equal(missingApproved.candidate.zipSha256, manifest.zipSha256)
  assert.match(missingApproved.approvalSha256, /^[0-9a-f]{64}$/)
  // Critical: manual_skip MUST NOT count toward test pass count!
  assert.equal(missingApproved.metrics.requiredCount, 15)
  assert.equal(missingApproved.metrics.passedCount, 0)
  assert.equal(missingApproved.metrics.manualSkipCount, 15)
  assert.equal(missingApproved.metrics.passedCountIncludesManualSkip, false)

  // 3. environment_blocked (login expired + quota exhausted on 2 entries, 13 passed) WITH human approval -> passedCount stays 13, manualSkipCount is 2!
  const envBlockedReport = await makeFullAcceptanceReport({
    manifest,
    entryOverrides: {
      'claude:hook': {
        status: 'environment_blocked',
        blockReason: 'auth_expired',
        reason: 'Claude Code login expired on local Mac.',
      },
      'codex:hook': {
        status: 'environment_blocked',
        blockReason: 'quota_exhausted',
        reason: 'Codex model quota exhausted.',
      },
    },
  })
  const envEval = evaluateGithubReleaseAcceptance({ manifest, report: envBlockedReport })
  const envApproved = evaluateHumanSkipApproval({
    manifest,
    evaluation: envEval,
    approvals: [makeGithubApprovalRecord({ login: 'alice', state: 'approved', comment: 'Quota exhausted; all automated gates passed.' })],
    workflowRunId: manifest.workflowRunId,
    triggeringActor: 'TsichiChang',
  })
  assert.equal(envApproved.decision, HUMAN_SKIP_DECISIONS.MANUAL_SKIP)
  assert.equal(envApproved.decisionLabel, '人工跳过')
  assert.equal(envApproved.canPublish, true)
  assert.equal(envApproved.approver, 'alice')
  assert.equal(envApproved.selfApproved, false)
  assert.equal(envApproved.metrics.requiredCount, 15)
  assert.equal(envApproved.metrics.passedCount, 13)
  assert.equal(envApproved.metrics.manualSkipCount, 2)
  assert.equal(envApproved.metrics.passedCountIncludesManualSkip, false)
})

test('Slice 2c: stale approval bound to another releaseTaskId, workflowRunId, commit, version, build, or repackaged zipSha256 is REJECTED', () => {
  const manifest = makeSampleManifest()
  const missingEval = evaluateGithubReleaseAcceptance({ manifest, report: null })

  const staleBindings = [
    { label: 'releaseTaskId', extra: { releaseTaskId: 'release-v0.3.0-run-9000-attempt-1' } },
    { label: 'workflowRunId', workflowRunId: '9000' },
    { label: 'commit', extra: { commit: OTHER_COMMIT } },
    { label: 'version', extra: { version: '0.2.9' } },
    { label: 'build', extra: { build: '319' } },
    { label: 'zipSha256', extra: { zipSha256: OTHER_ZIP_SHA256 } },
  ]

  for (const tc of staleBindings) {
    const verdict = evaluateHumanSkipApproval({
      manifest,
      evaluation: missingEval,
      approvals: [
        makeGithubApprovalRecord({
          login: 'TsichiChang',
          state: 'approved',
          workflowRunId: tc.workflowRunId,
          extra: tc.extra ?? {},
        }),
      ],
      workflowRunId: manifest.workflowRunId,
      triggeringActor: 'TsichiChang',
    })
    assert.equal(verdict.canPublish, false, `Expected stale ${tc.label} approval to be rejected`)
    assert.equal(verdict.decision, HUMAN_SKIP_DECISIONS.REJECTED, `Expected decision=rejected for stale ${tc.label}`)
    assert.equal(verdict.exitCode, HUMAN_SKIP_EXIT_CODES.REJECTED)
  }

  // Also reject when invoked workflowRunId does not match manifest.workflowRunId
  const wrongRunVerdict = evaluateHumanSkipApproval({
    manifest,
    evaluation: missingEval,
    approvals: [makeGithubApprovalRecord({ login: 'TsichiChang', state: 'approved' })],
    workflowRunId: '9999',
    triggeringActor: 'TsichiChang',
  })
  assert.equal(wrongRunVerdict.canPublish, false)
  assert.equal(wrongRunVerdict.decision, HUMAN_SKIP_DECISIONS.REJECTED)
})

test('Slice 3a: confirmed functional_failure ALWAYS blocks release — even if report deleted, rerun passed, AND valid human approval submitted', async () => {
  const manifest = makeSampleManifest()
  const validHumanApproval = [
    makeGithubApprovalRecord({
      login: 'TsichiChang',
      state: 'approved',
      comment: 'Attempting to override confirmed defect',
    }),
  ]

  // 1. Current evaluation has confirmed functional failure (wrong session delivery)
  const failingReport = await makeFullAcceptanceReport({
    manifest,
    entryOverrides: {
      'codex:t3_host_correlation': {
        status: 'functional_failure',
        reason: 'Message delivered to wrong Codex session.',
      },
    },
  })
  const failingEval = evaluateGithubReleaseAcceptance({ manifest, report: failingReport })
  const directBlock = evaluateHumanSkipApproval({
    manifest,
    evaluation: failingEval,
    approvals: validHumanApproval,
    workflowRunId: manifest.workflowRunId,
    triggeringActor: 'TsichiChang',
  })
  assert.equal(directBlock.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE)
  assert.equal(directBlock.decision, HUMAN_SKIP_DECISIONS.REJECTED)
  assert.equal(directBlock.canPublish, false)
  assert.equal(directBlock.manualSkipAllowed, false)
  assert.equal(directBlock.hasConfirmedFunctionalFailure, true)
  assert.equal(directBlock.exitCode, HUMAN_SKIP_EXIT_CODES.REJECTED)

  // 2. Report deleted (evaluation says waiting_for_acceptance with report=null), BUT persisted defectLedger for this zipSha256 records the defect -> STILL BLOCKED even with human approval!
  const defectRecord = createConfirmedDefectRecord({ manifest, report: failingReport })
  const ledger = mergeDefectLedger([], [defectRecord])
  const deletedReportEval = evaluateGithubReleaseAcceptance({ manifest, report: null })
  assert.equal(deletedReportEval.status, RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE)

  const deletedWithLedgerBlock = evaluateHumanSkipApproval({
    manifest,
    evaluation: deletedReportEval,
    defectLedger: ledger,
    approvals: validHumanApproval,
    workflowRunId: manifest.workflowRunId,
    triggeringActor: 'TsichiChang',
  })
  assert.equal(deletedWithLedgerBlock.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE)
  assert.equal(deletedWithLedgerBlock.decision, HUMAN_SKIP_DECISIONS.REJECTED)
  assert.equal(deletedWithLedgerBlock.canPublish, false)
  assert.equal(deletedWithLedgerBlock.manualSkipAllowed, false)
  assert.equal(deletedWithLedgerBlock.hasConfirmedFunctionalFailure, true)

  // 3. Even if rerun produced a passing evaluation object, priorReports / defectLedger for this SAME zipSha256 STILL BLOCKS!
  const rerunPassingReport = await makeFullAcceptanceReport({ manifest })
  const rerunPassingEval = evaluateGithubReleaseAcceptance({ manifest, report: rerunPassingReport })
  const rerunWithPriorBlock = evaluateHumanSkipApproval({
    manifest,
    evaluation: rerunPassingEval,
    priorReports: [failingReport],
    approvals: validHumanApproval,
    workflowRunId: manifest.workflowRunId,
    triggeringActor: 'TsichiChang',
  })
  assert.equal(rerunWithPriorBlock.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE)
  assert.equal(rerunWithPriorBlock.decision, HUMAN_SKIP_DECISIONS.REJECTED)
  assert.equal(rerunWithPriorBlock.canPublish, false)
  assert.equal(rerunWithPriorBlock.hasConfirmedFunctionalFailure, true)
})

test('Slice 3b: full L1-L3, core P0 L4, formal package verification, and rejected mismatch reports are NEVER skippable even with human approval', async () => {
  const validHumanApproval = [makeGithubApprovalRecord({ login: 'TsichiChang', state: 'approved' })]

  for (const prereqOverride of [
    { label: 'prGatePassed=false', manifestOverrides: { prGatePassed: false }, evalOverrides: { prGatePassed: false } },
    { label: 'l4GatePassed=false', manifestOverrides: { l4GatePassed: false }, evalOverrides: { l4GatePassed: false } },
    {
      label: 'packageVerificationPassed=false',
      manifestOverrides: { packageVerificationPassed: false },
      evalOverrides: { packageVerificationPassed: false },
    },
  ]) {
    const manifest = makeSampleManifest(prereqOverride.manifestOverrides)
    const missingEval = evaluateGithubReleaseAcceptance({ manifest, report: null })
    const blocked = evaluateHumanSkipApproval({
      manifest,
      evaluation: missingEval,
      approvals: validHumanApproval,
      workflowRunId: manifest.workflowRunId,
      triggeringActor: 'TsichiChang',
      ...prereqOverride.evalOverrides,
    })
    assert.equal(
      blocked.status,
      RELEASE_ACCEPTANCE_STATUSES.REJECTED_PREREQUISITE_FAILED,
      `Expected prerequisite block for ${prereqOverride.label}`,
    )
    assert.equal(blocked.decision, HUMAN_SKIP_DECISIONS.REJECTED)
    assert.equal(blocked.canPublish, false)
    assert.equal(blocked.manualSkipAllowed, false)
    assert.equal(blocked.exitCode, HUMAN_SKIP_EXIT_CODES.REJECTED)
  }

  // Also test when manifest flags were true, but runtime prGatePassed/l4GatePassed/packageVerificationPassed override is false
  const cleanManifest = makeSampleManifest()
  const waitingEval = evaluateGithubReleaseAcceptance({ manifest: cleanManifest, report: null })
  const runtimePrBlocked = evaluateHumanSkipApproval({
    manifest: cleanManifest,
    evaluation: waitingEval,
    approvals: validHumanApproval,
    workflowRunId: cleanManifest.workflowRunId,
    prGatePassed: false,
  })
  assert.equal(runtimePrBlocked.status, RELEASE_ACCEPTANCE_STATUSES.REJECTED_PREREQUISITE_FAILED)
  assert.equal(runtimePrBlocked.canPublish, false)

  // Mismatched report (e.g. wrong ZIP SHA) cannot be skipped via human approval
  const wrongZipReport = await makeFullAcceptanceReport({
    manifest: cleanManifest,
    extraFields: { zipSha256: OTHER_ZIP_SHA256 },
  })
  const mismatchEval = evaluateGithubReleaseAcceptance({ manifest: cleanManifest, report: wrongZipReport })
  const mismatchBlocked = evaluateHumanSkipApproval({
    manifest: cleanManifest,
    evaluation: mismatchEval,
    approvals: validHumanApproval,
    workflowRunId: cleanManifest.workflowRunId,
  })
  assert.equal(mismatchBlocked.decision, HUMAN_SKIP_DECISIONS.REJECTED)
  assert.equal(mismatchBlocked.canPublish, false)
  assert.equal(mismatchBlocked.manualSkipAllowed, false)
})

test('Slice 4a: verifyHumanSkipApprovalRecord & verifyPublishArtifactIntegrity validate integrity, binding, and reject repackaged ZIP or forged records', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-human-skip-publish-'))
  try {
    const zipBytes = Buffer.from('PK\x03\x04original-verified-candidate-zip')
    const zipPath = join(workDir, 'AgentDeck-v0.3.0-macos-arm64.zip')
    await writeFile(zipPath, zipBytes)
    const exactSha = createHash('sha256').update(zipBytes).digest('hex')

    const manifest = makeSampleManifest({ zipSha256: exactSha })
    const envReport = await makeFullAcceptanceReport({
      manifest,
      entryOverrides: {
        'claude:hook': {
          status: 'environment_blocked',
          blockReason: 'auth_expired',
          reason: 'Claude login expired',
        },
      },
    })
    const waitingEval = evaluateGithubReleaseAcceptance({ manifest, report: envReport })
    const validApproval = evaluateHumanSkipApproval({
      manifest,
      evaluation: waitingEval,
      approvals: [makeGithubApprovalRecord({ login: 'TsichiChang', state: 'approved' })],
      workflowRunId: manifest.workflowRunId,
      triggeringActor: 'TsichiChang',
    })
    assert.equal(validApproval.canPublish, true)

    // 1. Valid record passes verifyHumanSkipApprovalRecord
    const checkOk = verifyHumanSkipApprovalRecord({
      approval: validApproval,
      manifest,
      evaluation: waitingEval,
    })
    assert.equal(checkOk.ok, true)

    // 2. Tampered approval fields (hash mismatch, bot approver, inflated passedCount) fail verification
    const tamperedHash = { ...validApproval, approver: 'someone-else' }
    assert.equal(
      verifyHumanSkipApprovalRecord({ approval: tamperedHash, manifest, evaluation: waitingEval }).ok,
      false,
    )

    const forgedPassedCount = {
      ...validApproval,
      metrics: { ...validApproval.metrics, passedCount: 15, manualSkipCount: 0 },
    }
    assert.equal(
      verifyHumanSkipApprovalRecord({ approval: forgedPassedCount, manifest, evaluation: waitingEval }).ok,
      false,
    )

    // 3. Reusing valid approval on a repackaged ZIP manifest -> REJECTED!
    const repackagedZipBytes = Buffer.from('PK\x03\x04repackaged-candidate-zip-different-bytes')
    const repackagedZipPath = join(workDir, 'AgentDeck-v0.3.0-repackaged.zip')
    await writeFile(repackagedZipPath, repackagedZipBytes)
    const repackagedSha = createHash('sha256').update(repackagedZipBytes).digest('hex')
    const repackagedManifest = makeSampleManifest({ zipSha256: repackagedSha })
    assert.equal(
      verifyHumanSkipApprovalRecord({
        approval: validApproval,
        manifest: repackagedManifest,
        evaluation: evaluateGithubReleaseAcceptance({ manifest: repackagedManifest, report: null }),
      }).ok,
      false,
    )

    // 4. verifyPublishArtifactIntegrity with valid manualSkipApproval succeeds in dry-run drill & records manual_skip + approver without inflating passedCount
    const publishOk = await verifyPublishArtifactIntegrity({
      manifest,
      evaluation: waitingEval,
      manualSkipApproval: validApproval,
      zipPath,
      targetCommit: manifest.commit,
      dryRun: true,
    })
    assert.equal(publishOk.ok, true)
    assert.equal(publishOk.dryRun, true)
    assert.equal(publishOk.published, false)
    assert.equal(publishOk.releaseDecision, HUMAN_SKIP_DECISIONS.MANUAL_SKIP)
    assert.equal(publishOk.decisionLabel, HUMAN_SKIP_LABELS.MANUAL_SKIP)
    assert.equal(publishOk.approver, 'TsichiChang')
    assert.equal(publishOk.verifiedZipSha256, exactSha)
    assert.equal(publishOk.metrics.passedCount, 14)
    assert.equal(publishOk.metrics.manualSkipCount, 1)

    // 5. verifyPublishArtifactIntegrity blocks when on-disk ZIP was swapped after approval
    const swappedPublish = await verifyPublishArtifactIntegrity({
      manifest,
      evaluation: waitingEval,
      manualSkipApproval: validApproval,
      zipPath: repackagedZipPath,
      targetCommit: manifest.commit,
      dryRun: true,
    })
    assert.equal(swappedPublish.ok, false)
    assert.equal(swappedPublish.reason, 'zip_sha256_mismatch_before_publish')

    // 6. verifyPublishArtifactIntegrity blocks when a confirmed functional failure appears in defectLedger for this zipSha256
    const defectReport = await makeFullAcceptanceReport({
      manifest,
      entryOverrides: {
        'codex:t3_host_correlation': { status: 'functional_failure', reason: 'Wrong approval card state' },
      },
    })
    const defectLedger = mergeDefectLedger([], [createConfirmedDefectRecord({ manifest, report: defectReport })])
    const defectPublish = await verifyPublishArtifactIntegrity({
      manifest,
      evaluation: waitingEval,
      manualSkipApproval: validApproval,
      defectLedger,
      zipPath,
      targetCommit: manifest.commit,
      dryRun: true,
    })
    assert.equal(defectPublish.ok, false)
    assert.equal(defectPublish.reason, 'manual_skip_approval_invalid')
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('Slice 4b: end-to-end non-publishing CLI drill (create-manifest -> wait-and-evaluate -> human-skip-approval verify -> verify-publish --approval --dry-run)', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-human-skip-cli-'))
  try {
    const zipBytes = Buffer.from('PK\x03\x04cli-drill-candidate-zip')
    const zipPath = join(workDir, 'AgentDeck-v0.3.0-macos-arm64.zip')
    await writeFile(zipPath, zipBytes)
    const exactSha = createHash('sha256').update(zipBytes).digest('hex')

    const manifestPath = join(workDir, 'candidate-manifest.json')
    const createRes = spawnSync(
      process.execPath,
      [
        githubAcceptanceCliPath,
        'create-manifest',
        '--zip', zipPath,
        '--commit', SAMPLE_COMMIT,
        '--version', '0.3.0',
        '--build', '320',
        '--run-id', '9601',
        '--attempt', '1',
        '--repo', 'TsichiChang/agent-deck',
        '--bundled-node-version', 'v22.14.0',
        '--dry-run',
        '--out', manifestPath,
      ],
      { encoding: 'utf8' },
    )
    assert.equal(createRes.status, 0, `create-manifest failed: ${createRes.stderr}`)
    const manifest = JSON.parse(await readFile(manifestPath, 'utf8'))

    // Local acceptance reports environment_blocked (login expired) -> exits 3 (waiting_for_acceptance)
    const envReport = await makeFullAcceptanceReport({
      manifest,
      entryOverrides: {
        'claude:hook': { status: 'environment_blocked', blockReason: 'auth_expired', reason: 'Login expired' },
      },
    })
    const commentsPath = join(workDir, 'comments.json')
    await writeFile(
      commentsPath,
      JSON.stringify([{ body: formatReportCommentBody({ manifest, report: envReport }) }], null, 2),
      'utf8',
    )
    const evalPath = join(workDir, 'evaluation.json')
    const ledgerPath = join(workDir, 'defect-ledger.json')
    const waitRes = spawnSync(
      process.execPath,
      [
        githubAcceptanceCliPath,
        'wait-and-evaluate',
        '--manifest', manifestPath,
        '--comments-json', commentsPath,
        '--timeout-ms', '0',
        '--out', evalPath,
        '--defect-ledger-out', ledgerPath,
      ],
      { encoding: 'utf8' },
    )
    assert.equal(waitRes.status, 3, `Expected waiting exit 3, got ${waitRes.status}: ${waitRes.stderr}`)

    // 1. Bot approval via CLI -> exits 1 (rejected)
    const botApprovalsPath = join(workDir, 'bot-approvals.json')
    await writeFile(
      botApprovalsPath,
      JSON.stringify([makeGithubApprovalRecord({ login: 'github-actions[bot]', type: 'Bot', state: 'approved' })]),
      'utf8',
    )
    const botOutPath = join(workDir, 'bot-approval-out.json')
    const botRun = spawnSync(
      process.execPath,
      [
        humanSkipCliPath,
        'verify',
        '--manifest', manifestPath,
        '--evaluation', evalPath,
        '--defect-ledger', ledgerPath,
        '--approvals-json', botApprovalsPath,
        '--run-id', '9601',
        '--triggering-actor', 'TsichiChang',
        '--out', botOutPath,
      ],
      { encoding: 'utf8' },
    )
    assert.equal(botRun.status, 1, `Expected bot approval to fail with exit 1, got ${botRun.status}`)

    // 2. Valid human self-approval via CLI -> exits 0, records 人工跳过 & approver, writes GITHUB_OUTPUT & summary
    const humanApprovalsPath = join(workDir, 'human-approvals.json')
    await writeFile(
      humanApprovalsPath,
      JSON.stringify([makeGithubApprovalRecord({ login: 'TsichiChang', type: 'User', state: 'approved' })]),
      'utf8',
    )
    const approvalOutPath = join(workDir, 'human-skip-approval.json')
    const ghOutputPath = join(workDir, 'github-output.txt')
    const ghSummaryPath = join(workDir, 'github-summary.md')
    await writeFile(ghOutputPath, '', 'utf8')
    await writeFile(ghSummaryPath, '', 'utf8')

    const humanRun = spawnSync(
      process.execPath,
      [
        humanSkipCliPath,
        'verify',
        '--manifest', manifestPath,
        '--evaluation', evalPath,
        '--defect-ledger', ledgerPath,
        '--approvals-json', humanApprovalsPath,
        '--run-id', '9601',
        '--triggering-actor', 'TsichiChang',
        '--out', approvalOutPath,
      ],
      {
        encoding: 'utf8',
        env: {
          ...process.env,
          GITHUB_OUTPUT: ghOutputPath,
          GITHUB_STEP_SUMMARY: ghSummaryPath,
        },
      },
    )
    assert.equal(humanRun.status, 0, `human-skip-approval verify failed: ${humanRun.stderr}`)
    const approvalArtifact = JSON.parse(await readFile(approvalOutPath, 'utf8'))
    assert.equal(approvalArtifact.decision, 'manual_skip')
    assert.equal(approvalArtifact.decisionLabel, '人工跳过')
    assert.equal(approvalArtifact.approver, 'TsichiChang')
    assert.equal(approvalArtifact.metrics.passedCount, 14)
    assert.equal(approvalArtifact.metrics.manualSkipCount, 1)

    const ghOutputText = await readFile(ghOutputPath, 'utf8')
    assert.match(ghOutputText, /decision=manual_skip/)
    assert.match(ghOutputText, /can_publish=true/)
    assert.match(ghOutputText, /approver=TsichiChang/)
    assert.match(ghOutputText, /passed_count=14/)
    assert.match(ghOutputText, /manual_skip_count=1/)

    const ghSummaryText = await readFile(ghSummaryPath, 'utf8')
    assert.match(ghSummaryText, /人工跳过/)
    assert.match(ghSummaryText, /TsichiChang/)

    // 3. verify-publish --approval ... --dry-run succeeds cleanly without creating a GitHub release
    const publishOutPath = join(workDir, 'publish-verify.json')
    const publishRun = spawnSync(
      process.execPath,
      [
        githubAcceptanceCliPath,
        'verify-publish',
        '--manifest', manifestPath,
        '--evaluation', evalPath,
        '--approval', approvalOutPath,
        '--defect-ledger', ledgerPath,
        '--zip', zipPath,
        '--target-commit', SAMPLE_COMMIT,
        '--dry-run',
        '--out', publishOutPath,
      ],
      { encoding: 'utf8' },
    )
    assert.equal(publishRun.status, 0, `verify-publish with approval failed: ${publishRun.stderr}`)
    const publishResult = JSON.parse(await readFile(publishOutPath, 'utf8'))
    assert.equal(publishResult.ok, true)
    assert.equal(publishResult.dryRun, true)
    assert.equal(publishResult.published, false)
    assert.equal(publishResult.releaseDecision, 'manual_skip')
    assert.equal(publishResult.decisionLabel, '人工跳过')
    assert.equal(publishResult.approver, 'TsichiChang')
    assert.equal(publishResult.verifiedZipSha256, exactSha)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('Slice 5: local formal release (verifyLocalReleaseEligibility) ALWAYS rejects a valid GitHub human-skip approval', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-local-reject-skip-'))
  try {
    const zipBytes = Buffer.from('PK\x03\x04local-formal-candidate-zip')
    const zipFilename = 'AgentDeck-v0.3.0-macos-arm64.zip'
    const zipPath = join(workDir, zipFilename)
    await writeFile(zipPath, zipBytes)
    const zipSha256 = createHash('sha256').update(zipBytes).digest('hex')
    const sha256FilePath = join(workDir, 'SHA256SUMS.txt')
    await writeFile(sha256FilePath, `${zipSha256}  ${zipFilename}\n`, 'utf8')

    const manifest = makeSampleManifest({ zipSha256 })
    const envReport = await makeFullAcceptanceReport({
      manifest,
      entryOverrides: {
        'claude:hook': { status: 'environment_blocked', blockReason: 'auth_expired', reason: 'Login expired' },
      },
    })
    const waitingEval = evaluateGithubReleaseAcceptance({ manifest, report: envReport })
    const validGithubApproval = evaluateHumanSkipApproval({
      manifest,
      evaluation: waitingEval,
      approvals: [makeGithubApprovalRecord({ login: 'TsichiChang', state: 'approved' })],
      workflowRunId: manifest.workflowRunId,
      triggeringActor: 'TsichiChang',
    })
    assert.equal(validGithubApproval.canPublish, true)

    const passingReport = await makeFullAcceptanceReport({ manifest })
    const baseLocalInputs = {
      mode: 'formal',
      releaseTaskId: manifest.releaseTaskId,
      commit: manifest.commit,
      gitHeadCommit: manifest.commit,
      version: manifest.version,
      build: manifest.build,
      uploadZipPath: zipPath,
      expectedZipSha256: zipSha256,
      sha256FilePath,
      prGateReport: {
        schemaVersion: 1,
        kind: 'pr_full_l1_l3_gate',
        commit: manifest.commit,
        overallStatus: 'passed',
        exitCode: 0,
        selection: {
          mode: 'pr_full_l1_l3',
          layers: ['L1', 'L2', 'L3', 'node'],
          requiredSuites: [...DEFAULT_PR_REQUIRED_SUITES],
          isPartial: false,
          fullPassProof: true,
        },
        summary: {
          total: 10,
          passed: 10,
          failed: 0,
          skipped: 0,
          not_started: 0,
          interrupted: 0,
          environment_error: 0,
          flaky: 0,
          suitesTotal: DEFAULT_PR_REQUIRED_SUITES.length,
          suitesPassed: DEFAULT_PR_REQUIRED_SUITES.length,
          suitesFailed: 0,
          suitesMissing: 0,
        },
        suites: DEFAULT_PR_REQUIRED_SUITES.map(id => ({ id, status: 'passed', passed: 2, failed: 0 })),
        cases: DEFAULT_PR_REQUIRED_SUITES.map(id => ({ id: `${id}:case1`, suite: id, status: 'passed' })),
        failures: [],
      },
      l4GateReport: {
        schemaVersion: '1.0',
        kind: 'l4-release-gate',
        commit: manifest.commit,
        overallStatus: 'passed',
        canPassReleaseGate: true,
        exitCode: 0,
        requiredP0Workflows: REQUIRED_P0_WORKFLOWS.map(wf => ({
          id: wf.id,
          container: wf.container,
          status: 'passed',
          stable: true,
        })),
        stability: { requestedRepeats: 1, completedRepeats: 1, allRepeatsPassed: true },
        failures: [],
        flakyCases: [],
        environmentErrors: [],
        skippedOrIncomplete: [],
      },
      packageReport: {
        schemaVersion: 1,
        ok: true,
        failedStep: null,
        candidate: {
          commit: manifest.commit,
          source: 'local-release',
          zipPath,
          zipFilename,
          zipSha256,
          expectedSha256: zipSha256,
          expectedVersion: manifest.version,
          expectedBuild: manifest.build,
          actualVersion: manifest.version,
          actualBuild: manifest.build,
          actualBundleId: 'org.agentdeck.t3control',
          runnerNodeVersion: '22.14.0',
          bundledNodeVersion: '22.14.0',
        },
        steps: REQUIRED_PACKAGE_VERIFICATION_STEPS.map(id => ({ id, status: 'passed' })),
      },
    }

    // 1. Baseline: local formal release with full passing acceptance & NO skip approval -> eligible=true
    const baseline = await verifyLocalReleaseEligibility({
      ...baseLocalInputs,
      acceptanceReport: passingReport,
    })
    assert.equal(baseline.eligible, true, `Baseline local release should be eligible: ${JSON.stringify(baseline.blockedReasons)}`)

    // 2. Passing valid GitHub human-skip approval via manualSkipApproval (with environment_blocked report) -> REJECTED!
    const viaPolicyFlag = await verifyLocalReleaseEligibility({
      ...baseLocalInputs,
      manualSkipApproval: validGithubApproval,
      acceptanceReport: envReport,
    })
    assert.equal(viaPolicyFlag.eligible, false)
    assert.ok(
      viaPolicyFlag.blockedReasons.some(r => r.code === 'github_manual_skip_forbidden_locally'),
      'Local formal release must reject manualSkipApproval with github_manual_skip_forbidden_locally',
    )

    // 3. Passing valid GitHub human-skip approval object DIRECTLY as acceptanceReport -> REJECTED with explicit code!
    const directApprovalAsReport = await verifyLocalReleaseEligibility({
      ...baseLocalInputs,
      acceptanceReport: validGithubApproval,
    })
    assert.equal(directApprovalAsReport.eligible, false)
    assert.ok(
      directApprovalAsReport.blockedReasons.some(r => r.code === 'github_manual_skip_forbidden_locally'),
      'Local formal release must explicitly reject github-release-human-skip-approval objects passed as acceptance reports',
    )
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('Slice 6: .github/workflows/release.yml wires dedicated human-skip approval Environment safely and docs/testing/github-environment-setup.md documents setup', async () => {
  const yamlText = await readFile(releaseWorkflowPath, 'utf8')

  // 1. Valid YAML via Ruby stdlib
  const rubyCheck = spawnSync(
    'ruby',
    ['-ryaml', '-rjson', '-e', 'doc = YAML.load_file(ARGV[0]); puts JSON.generate(doc)', releaseWorkflowPath],
    { encoding: 'utf8' },
  )
  assert.equal(rubyCheck.status, 0, `release.yml YAML parse failed: ${rubyCheck.stderr}`)
  const workflow = JSON.parse(rubyCheck.stdout)

  // 2. Workflow dispatch inputs MUST NOT include any skip/approve bypass parameter
  const onSection = workflow.on ?? workflow.true ?? {}
  const dispatchInputs = onSection?.workflow_dispatch?.inputs ?? {}
  for (const inputName of Object.keys(dispatchInputs)) {
    assert.equal(
      /(?:skip|bypass|approve|manual_skip)/i.test(inputName),
      false,
      `workflow_dispatch input "${inputName}" must NOT exist as an approval/skip substitute`,
    )
  }

  // 3. Dedicated approve-acceptance-skip job with environment: release-acceptance-skip-approval
  const jobs = workflow.jobs ?? {}
  const approveJob = jobs['approve-acceptance-skip']
  assert.ok(approveJob, 'release.yml must define approve-acceptance-skip job')
  const envName =
    typeof approveJob.environment === 'string' ? approveJob.environment : approveJob.environment?.name
  assert.equal(
    envName,
    HUMAN_SKIP_ENVIRONMENT,
    `approve-acceptance-skip must target GitHub Environment "${HUMAN_SKIP_ENVIRONMENT}"`,
  )

  const approveIf = String(approveJob.if ?? '')
  assert.match(approveIf, /acceptance_status == 'waiting_for_acceptance'/)
  assert.match(approveIf, /manual_skip_eligible == 'true'/)
  assert.match(approveIf, /has_confirmed_functional_failure != 'true'/)

  for (const outKey of ['decision', 'decision_label', 'can_publish', 'approver', 'approval_sha256', 'passed_count', 'manual_skip_count']) {
    assert.ok(
      approveJob.outputs && Object.prototype.hasOwnProperty.call(approveJob.outputs, outKey),
      `approve-acceptance-skip must expose output "${outKey}"`,
    )
  }

  assert.match(yamlText, /scripts\/testing\/human-skip-approval\.mjs\s+verify/)
  assert.match(yamlText, /human-skip-approval\.json/)

  // 4. publish-release depends on both wait-and-evaluate-acceptance and approve-acceptance-skip,
  // allows either accepted (with approval bypassed/skipped) or verified manual_skip,
  // ALWAYS blocks confirmed functional failures, and passes --approval to verify-publish
  const publishJob = jobs['publish-release']
  assert.ok(publishJob, 'release.yml must define publish-release job')
  const publishNeeds = Array.isArray(publishJob.needs) ? publishJob.needs : [publishJob.needs]
  assert.ok(publishNeeds.includes('wait-and-evaluate-acceptance'))
  assert.ok(publishNeeds.includes('approve-acceptance-skip'))

  const publishIf = String(publishJob.if ?? '')
  assert.match(publishIf, /has_confirmed_functional_failure != 'true'/)
  assert.match(publishIf, /acceptance_status == 'accepted'/)
  assert.match(publishIf, /can_publish == 'true'/)
  assert.match(publishIf, /approve-acceptance-skip\.result == 'success'/)
  assert.match(publishIf, /decision == 'manual_skip'/)
  assert.match(yamlText, /--approval/)
  assert.match(yamlText, /--defect-ledger/)

  // 5. Declarative GitHub Environment setup documentation exists and specifies required settings
  const docText = await readFile(envSetupDocPath, 'utf8')
  assert.match(docText, /release-acceptance-skip-approval/)
  assert.match(docText, /prevent_self_review.*false/i)
  assert.match(docText, /main/)
  assert.match(docText, /github-actions\[bot\]/)
  assert.match(docText, /gh api/)
})





