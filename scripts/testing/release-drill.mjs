import { mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { loadSupportedAcceptanceMatrix } from './acceptance-drivers/index.mjs'
import {
  DEFAULT_BRANCH_PROTECTION_CONFIG_PATH,
  executeBranchProtection,
} from './configure-branch-protection.mjs'
import {
  RELEASE_ACCEPTANCE_EXIT_CODES,
  RELEASE_ACCEPTANCE_STATUSES,
  assertSanitizedPayloadClean,
  computeFileSha256,
  createCandidateManifest,
  createConfirmedDefectRecord,
  evaluateGithubReleaseAcceptance,
  formatReportCommentBody,
  extractHandoffRecordsFromComments,
  verifyPublishArtifactIntegrity,
  waitForGithubReleaseAcceptance,
} from './github-release-acceptance.mjs'
import {
  HUMAN_SKIP_DECISIONS,
  HUMAN_SKIP_ENVIRONMENT,
  HUMAN_SKIP_LABELS,
  evaluateHumanSkipApproval,
  verifyHumanSkipApprovalRecord,
} from './human-skip-approval.mjs'
import {
  DEFAULT_MIGRATION_LEDGER_PATH,
  buildManifest,
  classifyLayer,
} from './inventory.mjs'
import { REQUIRED_P0_WORKFLOWS } from './l4-release-gate.mjs'
import {
  LOCAL_RELEASE_EXIT_CODES,
  REQUIRED_PACKAGE_VERIFICATION_STEPS,
  validateLocalReleaseOptions,
  verifyLocalReleaseEligibility,
} from './local-release-gate.mjs'
import { buildMultiAgentAcceptanceReport } from './multi-agent-acceptance.mjs'
import {
  DEFAULT_NODE_BASELINE_PATH,
  DEFAULT_PR_REQUIRED_SUITES,
  DEFAULT_SWIFT_BASELINE_PATH,
  verifyP0InteractiveChecklist,
} from './pr-gate.mjs'
import { sanitizeReport, sanitizeText } from './sanitize.mjs'
import {
  checkScenarioCoverage,
  discoverExecutableCases,
} from './scenario-coverage-checker.mjs'
import { auditMigrationLedger } from './verify-migration-ledger.mjs'

export const RELEASE_DRILL_EXIT_CODES = Object.freeze({
  PASSED: 0,
  FAILED: 1,
  INVALID_USAGE: 2,
})

export const DRILL_DECISION_PATHS = Object.freeze([
  'pass',
  'wait',
  'manual_skip',
  'reject',
])

export const FIVE_COVERAGE_CATEGORY_IDS = Object.freeze([
  'supportedHarnessNormalStates',
  'declaredKeyBoundaries',
  'independentMonitoringEntries',
  'p0InteractiveWorkflows',
  'fixedDefectRegressions',
])

const DRILL_COMMIT = 'a1b2c3d4e5f60718293a4b5c6d7e8f9012345678'
const OTHER_COMMIT = 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef'
const DRILL_VERSION = '0.9.0-drill.1'
const DRILL_BUILD = '901'
const DRILL_TAG = `v${DRILL_VERSION}`
const DRILL_ZIP_FILENAME = `AgentDeck-${DRILL_TAG}-macos-arm64.zip`
const DRILL_NODE_VERSION = '22.14.0'
const DRILL_REPO = 'TsichiChang/agent-deck'
const DRILL_RUN_ID = '99122'
const OTHER_RUN_ID = '99100'
const DRILL_TASK_ID = `release-${DRILL_TAG}-run-${DRILL_RUN_ID}-attempt-1`
const OTHER_TASK_ID = `release-${DRILL_TAG}-run-${OTHER_RUN_ID}-attempt-1`
const DRILL_SOURCE = `github-actions-run:${DRILL_RUN_ID}`

function makePrGateFixture(commit = DRILL_COMMIT) {
  return {
    schemaVersion: 1,
    kind: 'pr-gate-report',
    commit,
    overallStatus: 'passed',
    exitCode: 0,
    selection: {
      mode: 'full',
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
      suitesFailed: 0,
      suitesMissing: 0,
    },
    suites: DEFAULT_PR_REQUIRED_SUITES.map(id => ({ id, status: 'passed' })),
    cases: [],
    failures: [],
  }
}

function makeL4GateFixture(commit = DRILL_COMMIT) {
  return {
    schemaVersion: 1,
    kind: 'l4-release-gate',
    commit,
    overallStatus: 'passed',
    canPassReleaseGate: true,
    exitCode: 0,
    requiredP0Workflows: REQUIRED_P0_WORKFLOWS.map(wf => ({
      id: wf.id,
      container: wf.container,
      status: 'passed',
      stable: true,
    })),
    stability: {
      allRepeatsPassed: true,
    },
    flakyCases: [],
    failures: [],
    environmentErrors: [],
    skippedOrIncomplete: [],
  }
}

function makePackageVerificationFixture({
  commit = DRILL_COMMIT,
  version = DRILL_VERSION,
  build = DRILL_BUILD,
  zipSha256,
  zipFilename = DRILL_ZIP_FILENAME,
  bundledNodeVersion = DRILL_NODE_VERSION,
  runnerNodeVersion = DRILL_NODE_VERSION,
} = {}) {
  return {
    schemaVersion: 1,
    ok: true,
    failedStep: null,
    candidate: {
      commit,
      zipSha256,
      zipFilename,
      expectedVersion: version,
      actualVersion: version,
      expectedBuild: build,
      actualBuild: build,
      bundledNodeVersion,
      runnerNodeVersion,
    },
    steps: REQUIRED_PACKAGE_VERIFICATION_STEPS.map(id => ({
      id,
      status: 'passed',
    })),
  }
}

function makeAcceptanceReportFixture({
  matrix,
  releaseTaskId = DRILL_TASK_ID,
  releaseRunId = DRILL_RUN_ID,
  commit = DRILL_COMMIT,
  version = DRILL_VERSION,
  build = DRILL_BUILD,
  zipSha256,
  zipFilename = DRILL_ZIP_FILENAME,
  source = DRILL_SOURCE,
  bundledNodeVersion = DRILL_NODE_VERSION,
  entryOverrides = {},
  concurrencyStatus = 'passed',
} = {}) {
  const knownKeys = new Set(matrix.entries.map(e => e.entryKey))
  for (const key of Object.keys(entryOverrides)) {
    if (!knownKeys.has(key)) {
      throw new Error(`Unknown acceptance entryKey in drill fixture override: "${key}"`)
    }
  }

  const items = matrix.entries.map((entry, idx) => {
    const override = entryOverrides[entry.entryKey] ?? {}
    const status = override.status ?? 'passed'
    return {
      id: `drill-task-${idx + 1}-${entry.entryKey}`,
      harness: entry.runnerHarness,
      manifestHarness: entry.manifestHarness,
      entryKind: entry.entryId,
      entryKey: entry.entryKey,
      taskKind: 'lifecycle',
      status,
      blockReason: override.blockReason ?? null,
      durationMs: 120,
      invocations: status === 'not_run' ? 0 : 1,
      costUsd: 0,
      reason:
        override.reason ??
        (status === 'passed' ? 'All 4 turn correlation pillars verified (non-publishing drill fixture).' : `Drill status: ${status}`),
      correlation: status === 'passed' ? { matched: true, mismatches: [] } : null,
      evidence: null,
    }
  })

  return buildMultiAgentAcceptanceReport({
    releaseTaskId,
    releaseRunId,
    taskId: releaseTaskId,
    candidate: {
      commit,
      version,
      build,
      zipSha256,
      zipFilename,
      source,
      bundledNodeVersion,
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
    preflight: {
      status: 'passed',
      checkedAt: '2027-01-01T00:00:00.000Z',
    },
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
      violations:
        concurrencyStatus === 'passed'
          ? []
          : [{ code: 'cross_talk', message: 'Simulated concurrent cross-talk defect' }],
    },
    cleanup: {
      ok: true,
      dailyDataUntouched: true,
    },
    budget: {
      withinLimits: true,
    },
    startedAt: '2027-01-01T00:00:00.000Z',
    finishedAt: '2027-01-01T00:01:00.000Z',
  })
}

function makeGithubApproval({
  login = 'TsichiChang',
  id = 1001,
  type = 'User',
  state = 'approved',
  environment = HUMAN_SKIP_ENVIRONMENT,
  comment = 'Non-publishing drill approval.',
  workflowRunId = DRILL_RUN_ID,
  candidate = undefined,
} = {}) {
  return {
    environments: [{ id: 5001, name: environment }],
    state,
    user: { login, id, type },
    comment,
    workflowRunId,
    approvedAt: '2027-01-01T00:05:00.000Z',
    ...(candidate ? { candidate } : {}),
  }
}

function recordScenario({
  id,
  path,
  entrypoint,
  title,
  passed,
  decision,
  canPublish,
  published = false,
  tagPushed = false,
  details = {},
  reproduceCommand,
  troubleshootingDoc = 'docs/testing/release-drill-runbook.md',
  failureReason = null,
}) {
  return {
    id,
    path,
    entrypoint,
    title,
    passed: Boolean(passed),
    decision,
    canPublish: Boolean(canPublish),
    published: Boolean(published),
    tagPushed: Boolean(tagPushed),
    details,
    reproduceCommand,
    troubleshootingDoc,
    ...(passed ? {} : { failureReason: failureReason ?? `Drill scenario "${id}" did not satisfy expected invariants.` }),
  }
}

export async function runReleaseDecisionDrills({ cwd = process.cwd() } = {}) {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-release-drill-'))
  let publicReleasesCreated = 0
  let tagsPushed = 0

  try {
    const matrix = await loadSupportedAcceptanceMatrix()
    const requiredEntryCount = matrix.entries.length

    const originalZipPath = join(workDir, DRILL_ZIP_FILENAME)
    const swappedZipPath = join(workDir, 'AgentDeck-swapped.zip')
    await writeFile(originalZipPath, Buffer.from('AGENTDECK-DRILL-CANDIDATE-ZIP-ORIGINAL-V1\n', 'utf8'))
    await writeFile(swappedZipPath, Buffer.from('AGENTDECK-DRILL-CANDIDATE-ZIP-SWAPPED-TAMPERED\n', 'utf8'))

    const originalZipSha256 = await computeFileSha256(originalZipPath)
    const swappedZipSha256 = await computeFileSha256(swappedZipPath)
    const sha256SumsContent = `${originalZipSha256}  ${DRILL_ZIP_FILENAME}\n`
    const sha256FilePath = join(workDir, 'SHA256SUMS.txt')
    await writeFile(sha256FilePath, sha256SumsContent, 'utf8')

    const manifest = createCandidateManifest({
      releaseTaskId: DRILL_TASK_ID,
      workflowRunId: DRILL_RUN_ID,
      workflowRunAttempt: '1',
      repository: DRILL_REPO,
      commit: DRILL_COMMIT,
      version: DRILL_VERSION,
      build: DRILL_BUILD,
      tag: DRILL_TAG,
      zipFilename: DRILL_ZIP_FILENAME,
      zipSha256: originalZipSha256,
      source: DRILL_SOURCE,
      bundledNodeVersion: DRILL_NODE_VERSION,
      dryRun: true,
    })

    const prGateReport = makePrGateFixture(DRILL_COMMIT)
    const l4GateReport = makeL4GateFixture(DRILL_COMMIT)
    const packageReport = makePackageVerificationFixture({
      commit: DRILL_COMMIT,
      version: DRILL_VERSION,
      build: DRILL_BUILD,
      zipSha256: originalZipSha256,
    })
    const passingAcceptanceReport = makeAcceptanceReportFixture({
      matrix,
      zipSha256: originalZipSha256,
    })

    const scenarios = []

    // =========================================================================
    // PATH 1: PASS (GitHub + Local)
    // =========================================================================
    {
      const ghEval = evaluateGithubReleaseAcceptance({
        manifest,
        report: passingAcceptanceReport,
        requiredEntries: requiredEntryCount,
      })
      const ghSkipCheck = evaluateHumanSkipApproval({
        manifest,
        evaluation: ghEval,
        approvals: [],
        workflowRunId: DRILL_RUN_ID,
      })
      const ghPublishCheck = await verifyPublishArtifactIntegrity({
        manifest,
        evaluation: ghEval,
        zipPath: originalZipPath,
        targetCommit: DRILL_COMMIT,
        dryRun: true,
      })
      if (ghPublishCheck.published) publicReleasesCreated += 1

      const passed =
        ghEval.status === RELEASE_ACCEPTANCE_STATUSES.ACCEPTED &&
        ghEval.canPublish === true &&
        ghSkipCheck.decision === HUMAN_SKIP_DECISIONS.ACCEPTED &&
        ghSkipCheck.approvalBypassed === true &&
        ghPublishCheck.ok === true &&
        ghPublishCheck.dryRun === true &&
        ghPublishCheck.published === false &&
        ghPublishCheck.verifiedZipSha256 === originalZipSha256 &&
        ghPublishCheck.verifiedCommit === DRILL_COMMIT &&
        ghPublishCheck.verifiedTag === DRILL_TAG

      scenarios.push(recordScenario({
        id: 'github_pass_matched_candidate',
        path: 'pass',
        entrypoint: 'github',
        title: 'GitHub release pass path: matched task/commit/version/ZIP + L1-L3 + L4 P0 + formal package + 15/15 acceptance',
        passed,
        decision: ghEval.status,
        canPublish: ghEval.canPublish,
        published: ghPublishCheck.published,
        tagPushed: false,
        details: {
          evaluationStatus: ghEval.status,
          passedEntries: ghEval.entrySummary?.passed ?? 0,
          requiredEntries: requiredEntryCount,
          approvalBypassed: ghSkipCheck.approvalBypassed,
          zipSha256Matched: ghPublishCheck.verifiedZipSha256 === originalZipSha256,
          tagTargetMatchesTestedCommit: ghPublishCheck.verifiedCommit === DRILL_COMMIT,
          verifiedTag: ghPublishCheck.verifiedTag,
        },
        reproduceCommand: 'node scripts/testing/run-release-drill.mjs --skip-build',
      }))
    }

    {
      const localVerdict = await verifyLocalReleaseEligibility({
        mode: 'drill',
        releaseTaskId: DRILL_TASK_ID,
        commit: DRILL_COMMIT,
        gitHeadCommit: DRILL_COMMIT,
        version: DRILL_VERSION,
        build: DRILL_BUILD,
        uploadZipPath: originalZipPath,
        expectedZipSha256: originalZipSha256,
        sha256FilePath,
        buildCountAfterVerification: 0,
        prGateReport,
        l4GateReport,
        packageReport,
        acceptanceReport: passingAcceptanceReport,
        cwd,
      })
      if (localVerdict.published) publicReleasesCreated += 1
      if (localVerdict.tagPushed) tagsPushed += 1

      const passed =
        localVerdict.eligible === true &&
        localVerdict.exitCode === LOCAL_RELEASE_EXIT_CODES.ELIGIBLE &&
        localVerdict.published === false &&
        localVerdict.tagPushed === false &&
        localVerdict.candidate.actualUploadZipSha256 === originalZipSha256 &&
        localVerdict.candidate.gitHeadCommit === DRILL_COMMIT &&
        localVerdict.checks.packageVerification.ok === true &&
        localVerdict.checks.realAgentAcceptance.passedEntriesCount === requiredEntryCount

      scenarios.push(recordScenario({
        id: 'local_pass_matched_candidate',
        path: 'pass',
        entrypoint: 'local',
        title: 'Local release pass path: matched task/commit/HEAD/version/ZIP + signature + L1-L3 + L4 P0 + 15/15 acceptance',
        passed,
        decision: localVerdict.eligible ? 'eligible' : 'blocked',
        canPublish: localVerdict.eligible,
        published: localVerdict.published,
        tagPushed: localVerdict.tagPushed,
        details: {
          exitCode: localVerdict.exitCode,
          passedEntries: localVerdict.checks.realAgentAcceptance.passedEntriesCount,
          requiredEntries: requiredEntryCount,
          zipSha256Matched: localVerdict.candidate.actualUploadZipSha256 === originalZipSha256,
          tagTargetMatchesTestedCommit: localVerdict.candidate.gitHeadCommit === DRILL_COMMIT,
          signatureAndVersionVerified: localVerdict.checks.packageVerification.ok,
        },
        reproduceCommand: './scripts/release.sh 0.9.0-drill.1 --drill',
      }))
    }

    // =========================================================================
    // PATH 2: WAIT (not_run, environment_blocked, timeout no auto-continue)
    // =========================================================================
    {
      const notRunOverrides = Object.fromEntries(
        matrix.entries.map(e => [e.entryKey, { status: 'not_run', reason: 'Pending local Mac claim' }]),
      )
      const notRunReport = makeAcceptanceReportFixture({
        matrix,
        zipSha256: originalZipSha256,
        entryOverrides: notRunOverrides,
      })
      const evalMissing = evaluateGithubReleaseAcceptance({
        manifest,
        report: null,
        requiredEntries: requiredEntryCount,
      })
      const evalNotRun = evaluateGithubReleaseAcceptance({
        manifest,
        report: notRunReport,
        requiredEntries: requiredEntryCount,
      })

      const passed =
        evalMissing.status === RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE &&
        evalMissing.canPublish === false &&
        evalMissing.exitCode === RELEASE_ACCEPTANCE_EXIT_CODES.WAITING &&
        evalMissing.manualSkipEligible === true &&
        evalNotRun.status === RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE &&
        evalNotRun.canPublish === false &&
        evalNotRun.exitCode === RELEASE_ACCEPTANCE_EXIT_CODES.WAITING &&
        evalNotRun.manualSkipEligible === true

      scenarios.push(recordScenario({
        id: 'github_wait_not_run',
        path: 'wait',
        entrypoint: 'github',
        title: 'GitHub wait path: missing or not_run acceptance remains waiting_for_acceptance (canPublish=false)',
        passed,
        decision: evalNotRun.status,
        canPublish: evalMissing.canPublish || evalNotRun.canPublish,
        details: {
          missingReportStatus: evalMissing.status,
          notRunReportStatus: evalNotRun.status,
          manualSkipEligible: evalNotRun.manualSkipEligible,
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-github-release-acceptance.test.mjs',
      }))
    }

    const partialBlockedOverrides = Object.fromEntries(
      matrix.entries.slice(5).map(e => [
        e.entryKey,
        { status: 'environment_blocked', blockReason: 'quota_exhausted', reason: 'Model quota exhausted on local Mac' },
      ]),
    )
    const envBlockedReport = makeAcceptanceReportFixture({
      matrix,
      zipSha256: originalZipSha256,
      entryOverrides: partialBlockedOverrides,
    })
    const envBlockedEval = evaluateGithubReleaseAcceptance({
      manifest,
      report: envBlockedReport,
      requiredEntries: requiredEntryCount,
    })

    {
      const passed =
        envBlockedEval.status === RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE &&
        envBlockedEval.canPublish === false &&
        envBlockedEval.exitCode === RELEASE_ACCEPTANCE_EXIT_CODES.WAITING &&
        envBlockedEval.manualSkipEligible === true &&
        envBlockedEval.entrySummary.passed === 5 &&
        envBlockedEval.entrySummary.environment_blocked === requiredEntryCount - 5

      scenarios.push(recordScenario({
        id: 'github_wait_environment_blocked',
        path: 'wait',
        entrypoint: 'github',
        title: 'GitHub wait path: environment_blocked acceptance waits without publishing (canPublish=false)',
        passed,
        decision: envBlockedEval.status,
        canPublish: envBlockedEval.canPublish,
        details: {
          passedEntries: envBlockedEval.entrySummary.passed,
          environmentBlockedEntries: envBlockedEval.entrySummary.environment_blocked,
          manualSkipEligible: envBlockedEval.manualSkipEligible,
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-github-release-acceptance.test.mjs',
      }))
    }

    let timedOutEval
    {
      let virtualNow = 0
      timedOutEval = await waitForGithubReleaseAcceptance({
        manifest,
        fetchReports: async () => ({ reports: [], defectRecords: [] }),
        pollIntervalMs: 1000,
        timeoutMs: 2500,
        requiredEntries: requiredEntryCount,
        now: () => virtualNow,
        sleep: async ms => {
          virtualNow += ms
        },
      })

      const passed =
        timedOutEval.status === RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE &&
        timedOutEval.timedOut === true &&
        timedOutEval.canPublish === false &&
        timedOutEval.exitCode === RELEASE_ACCEPTANCE_EXIT_CODES.WAITING

      scenarios.push(recordScenario({
        id: 'github_wait_timeout_no_auto_continue',
        path: 'wait',
        entrypoint: 'github',
        title: 'GitHub wait path: polling timeout returns waiting_for_acceptance and never auto-continues',
        passed,
        decision: timedOutEval.status,
        canPublish: timedOutEval.canPublish,
        details: {
          timedOut: timedOutEval.timedOut,
          waitReason: timedOutEval.waitReason,
          waitElapsedMs: timedOutEval.waitElapsedMs,
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-github-release-acceptance.test.mjs',
      }))
    }

    // =========================================================================
    // PATH 3: MANUAL SKIP (GitHub-only valid human approval + local rejects it)
    // =========================================================================
    const validHumanSkipApproval = evaluateHumanSkipApproval({
      manifest,
      evaluation: envBlockedEval,
      approvals: [
        makeGithubApproval({
          login: 'TsichiChang',
          id: 1001,
          type: 'User',
          state: 'approved',
          workflowRunId: DRILL_RUN_ID,
          candidate: {
            releaseTaskId: manifest.releaseTaskId,
            commit: manifest.commit,
            version: manifest.version,
            build: manifest.build,
            zipSha256: manifest.zipSha256,
          },
        }),
      ],
      workflowRunId: DRILL_RUN_ID,
      triggeringActor: 'TsichiChang',
    })

    {
      const publishWithSkip = await verifyPublishArtifactIntegrity({
        manifest,
        evaluation: envBlockedEval,
        manualSkipApproval: validHumanSkipApproval,
        zipPath: originalZipPath,
        targetCommit: DRILL_COMMIT,
        dryRun: true,
      })
      if (publishWithSkip.published) publicReleasesCreated += 1

      const expectedSkipped = requiredEntryCount - 5
      const passed =
        validHumanSkipApproval.decision === HUMAN_SKIP_DECISIONS.MANUAL_SKIP &&
        validHumanSkipApproval.decisionLabel === HUMAN_SKIP_LABELS.MANUAL_SKIP &&
        validHumanSkipApproval.canPublish === true &&
        validHumanSkipApproval.approver === 'TsichiChang' &&
        validHumanSkipApproval.selfApproved === true &&
        validHumanSkipApproval.metrics.passedCount === 5 &&
        validHumanSkipApproval.metrics.manualSkipCount === expectedSkipped &&
        validHumanSkipApproval.metrics.passedCountIncludesManualSkip === false &&
        publishWithSkip.ok === true &&
        publishWithSkip.dryRun === true &&
        publishWithSkip.published === false &&
        publishWithSkip.releaseDecision === 'manual_skip' &&
        publishWithSkip.verifiedZipSha256 === originalZipSha256

      scenarios.push(recordScenario({
        id: 'github_manual_skip_valid_human_approval',
        path: 'manual_skip',
        entrypoint: 'github',
        title: 'GitHub manual_skip path: valid human Environment approval bound to exact ZIP permits publish without inflating passedCount',
        passed,
        decision: validHumanSkipApproval.decision,
        canPublish: validHumanSkipApproval.canPublish,
        published: publishWithSkip.published,
        details: {
          decisionLabel: validHumanSkipApproval.decisionLabel,
          approver: validHumanSkipApproval.approver,
          selfApproved: validHumanSkipApproval.selfApproved,
          passedCount: validHumanSkipApproval.metrics.passedCount,
          manualSkipCount: validHumanSkipApproval.metrics.manualSkipCount,
          passedCountPreserved: validHumanSkipApproval.metrics.passedCount === 5,
          passedCountIncludesManualSkip: validHumanSkipApproval.metrics.passedCountIncludesManualSkip,
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-human-skip-approval.test.mjs',
        troubleshootingDoc: 'docs/testing/github-environment-setup.md',
      }))
    }

    {
      const localWithSkip = await verifyLocalReleaseEligibility({
        mode: 'formal',
        manualSkipApproval: validHumanSkipApproval,
        releaseTaskId: DRILL_TASK_ID,
        commit: DRILL_COMMIT,
        gitHeadCommit: DRILL_COMMIT,
        version: DRILL_VERSION,
        build: DRILL_BUILD,
        uploadZipPath: originalZipPath,
        expectedZipSha256: originalZipSha256,
        sha256FilePath,
        buildCountAfterVerification: 0,
        prGateReport,
        l4GateReport,
        packageReport,
        acceptanceReport: validHumanSkipApproval,
        cwd,
      })

      const blockedCodes = localWithSkip.blockedReasons.map(r => r.code)
      const passed =
        localWithSkip.eligible === false &&
        localWithSkip.exitCode === LOCAL_RELEASE_EXIT_CODES.BLOCKED &&
        blockedCodes.includes('github_manual_skip_forbidden_locally')

      scenarios.push(recordScenario({
        id: 'local_reject_github_manual_skip',
        path: 'manual_skip',
        entrypoint: 'local',
        title: 'Local formal release strictly rejects GitHub human-skip approval',
        passed,
        decision: 'rejected',
        canPublish: localWithSkip.eligible,
        details: {
          blockedCodes,
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-local-release-flow.test.mjs',
      }))
    }

    // =========================================================================
    // PATH 4: REJECT (every single required failure condition verified!)
    // =========================================================================

    // 4.1 Wrong / swapped ZIP SHA-256 (GitHub acceptance, GitHub pre-publish, Local pre-publish)
    {
      const wrongZipReport = makeAcceptanceReportFixture({
        matrix,
        zipSha256: swappedZipSha256,
      })
      const ghWrongReportEval = evaluateGithubReleaseAcceptance({
        manifest,
        report: wrongZipReport,
        requiredEntries: requiredEntryCount,
      })
      const ghAcceptedEval = evaluateGithubReleaseAcceptance({
        manifest,
        report: passingAcceptanceReport,
        requiredEntries: requiredEntryCount,
      })
      const ghSwappedDiskPublish = await verifyPublishArtifactIntegrity({
        manifest,
        evaluation: ghAcceptedEval,
        zipPath: swappedZipPath,
        targetCommit: DRILL_COMMIT,
        dryRun: true,
      })
      const localSwappedZip = await verifyLocalReleaseEligibility({
        mode: 'formal',
        releaseTaskId: DRILL_TASK_ID,
        commit: DRILL_COMMIT,
        gitHeadCommit: DRILL_COMMIT,
        version: DRILL_VERSION,
        build: DRILL_BUILD,
        uploadZipPath: swappedZipPath,
        expectedZipSha256: originalZipSha256,
        sha256FilePath,
        buildCountAfterVerification: 0,
        prGateReport,
        l4GateReport,
        packageReport,
        acceptanceReport: passingAcceptanceReport,
        cwd,
      })

      const passed =
        ghWrongReportEval.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH &&
        ghWrongReportEval.canPublish === false &&
        ghSwappedDiskPublish.ok === false &&
        ghSwappedDiskPublish.reason === 'zip_sha256_mismatch_before_publish' &&
        localSwappedZip.eligible === false &&
        localSwappedZip.blockedReasons.some(r => r.code === 'upload_zip_sha256_mismatch')

      scenarios.push(recordScenario({
        id: 'reject_wrong_or_swapped_zip_sha256',
        path: 'reject',
        entrypoint: 'both',
        title: 'Reject wrong or swapped ZIP SHA-256 across GitHub acceptance, GitHub publish, and local release',
        passed,
        decision: 'rejected',
        canPublish: ghWrongReportEval.canPublish || ghSwappedDiskPublish.ok || localSwappedZip.eligible,
        details: {
          githubWrongReportStatus: ghWrongReportEval.status,
          githubSwappedPublishReason: ghSwappedDiskPublish.reason,
          localBlockedCodes: localSwappedZip.blockedReasons.map(r => r.code),
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-release-drill.test.mjs',
      }))
    }

    // 4.2 Report from another commit or release task (+ post-test extra commit on local)
    {
      const otherCommitReport = makeAcceptanceReportFixture({
        matrix,
        commit: OTHER_COMMIT,
        zipSha256: originalZipSha256,
      })
      const otherTaskReport = makeAcceptanceReportFixture({
        matrix,
        releaseTaskId: OTHER_TASK_ID,
        zipSha256: originalZipSha256,
      })
      const ghOtherCommit = evaluateGithubReleaseAcceptance({
        manifest,
        report: otherCommitReport,
        requiredEntries: requiredEntryCount,
      })
      const ghOtherTask = evaluateGithubReleaseAcceptance({
        manifest,
        report: otherTaskReport,
        requiredEntries: requiredEntryCount,
      })
      const localOtherCommit = await verifyLocalReleaseEligibility({
        mode: 'formal',
        releaseTaskId: DRILL_TASK_ID,
        commit: DRILL_COMMIT,
        gitHeadCommit: OTHER_COMMIT,
        version: DRILL_VERSION,
        build: DRILL_BUILD,
        uploadZipPath: originalZipPath,
        expectedZipSha256: originalZipSha256,
        sha256FilePath,
        buildCountAfterVerification: 0,
        prGateReport,
        l4GateReport,
        packageReport,
        acceptanceReport: otherTaskReport,
        cwd,
      })

      const localCodes = localOtherCommit.blockedReasons.map(r => r.code)
      const passed =
        ghOtherCommit.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH &&
        ghOtherCommit.canPublish === false &&
        ghOtherTask.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH &&
        ghOtherTask.canPublish === false &&
        localOtherCommit.eligible === false &&
        localCodes.includes('git_head_commit_mismatch') &&
        localCodes.includes('acceptance_report_task_id_mismatch')

      scenarios.push(recordScenario({
        id: 'reject_other_commit_or_task_report',
        path: 'reject',
        entrypoint: 'both',
        title: 'Reject acceptance reports from another commit or release task and post-test HEAD drift',
        passed,
        decision: 'rejected',
        canPublish: ghOtherCommit.canPublish || ghOtherTask.canPublish || localOtherCommit.eligible,
        details: {
          githubOtherCommitStatus: ghOtherCommit.status,
          githubOtherTaskStatus: ghOtherTask.status,
          localBlockedCodes: localCodes,
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-release-drill.test.mjs',
      }))
    }

    // 4.3 Stale approval from another ZIP, commit, or task
    {
      const repackagedManifest = createCandidateManifest({
        releaseTaskId: DRILL_TASK_ID,
        workflowRunId: DRILL_RUN_ID,
        workflowRunAttempt: '1',
        repository: DRILL_REPO,
        commit: DRILL_COMMIT,
        version: DRILL_VERSION,
        build: DRILL_BUILD,
        tag: DRILL_TAG,
        zipFilename: DRILL_ZIP_FILENAME,
        zipSha256: swappedZipSha256,
        source: DRILL_SOURCE,
        bundledNodeVersion: DRILL_NODE_VERSION,
        dryRun: true,
      })
      const otherCommitManifest = createCandidateManifest({
        releaseTaskId: DRILL_TASK_ID,
        workflowRunId: DRILL_RUN_ID,
        workflowRunAttempt: '1',
        repository: DRILL_REPO,
        commit: OTHER_COMMIT,
        version: DRILL_VERSION,
        build: DRILL_BUILD,
        tag: DRILL_TAG,
        zipFilename: DRILL_ZIP_FILENAME,
        zipSha256: originalZipSha256,
        source: DRILL_SOURCE,
        bundledNodeVersion: DRILL_NODE_VERSION,
        dryRun: true,
      })
      const otherTaskManifest = createCandidateManifest({
        releaseTaskId: OTHER_TASK_ID,
        workflowRunId: OTHER_RUN_ID,
        workflowRunAttempt: '1',
        repository: DRILL_REPO,
        commit: DRILL_COMMIT,
        version: DRILL_VERSION,
        build: DRILL_BUILD,
        tag: DRILL_TAG,
        zipFilename: DRILL_ZIP_FILENAME,
        zipSha256: originalZipSha256,
        source: `github-actions-run:${OTHER_RUN_ID}`,
        bundledNodeVersion: DRILL_NODE_VERSION,
        dryRun: true,
      })

      const checkOtherZip = verifyHumanSkipApprovalRecord({
        approval: validHumanSkipApproval,
        manifest: repackagedManifest,
      })
      const checkOtherCommit = verifyHumanSkipApprovalRecord({
        approval: validHumanSkipApproval,
        manifest: otherCommitManifest,
      })
      const checkOtherTask = verifyHumanSkipApprovalRecord({
        approval: validHumanSkipApproval,
        manifest: otherTaskManifest,
      })

      const passed =
        checkOtherZip.ok === false &&
        checkOtherCommit.ok === false &&
        checkOtherTask.ok === false

      scenarios.push(recordScenario({
        id: 'reject_stale_approval_other_zip_commit_task',
        path: 'reject',
        entrypoint: 'github',
        title: 'Reject stale human-skip approvals from another ZIP SHA-256, commit, or release task',
        passed,
        decision: 'rejected',
        canPublish: checkOtherZip.ok || checkOtherCommit.ok || checkOtherTask.ok,
        details: {
          otherZipRejected: !checkOtherZip.ok,
          otherCommitRejected: !checkOtherCommit.ok,
          otherTaskRejected: !checkOtherTask.ok,
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-human-skip-approval.test.mjs',
      }))
    }

    // 4.4 Automated / bot / engineering agent / workflow-input approval attempts
    {
      const botAttempt = evaluateHumanSkipApproval({
        manifest,
        evaluation: envBlockedEval,
        approvals: [makeGithubApproval({ login: 'github-actions[bot]', type: 'Bot' })],
        workflowRunId: DRILL_RUN_ID,
      })
      const agentAttempt = evaluateHumanSkipApproval({
        manifest,
        evaluation: envBlockedEval,
        approvals: [makeGithubApproval({ login: 'codex-agent', type: 'User' })],
        workflowRunId: DRILL_RUN_ID,
      })
      const appAttempt = evaluateHumanSkipApproval({
        manifest,
        evaluation: envBlockedEval,
        approvals: [makeGithubApproval({ login: 'TsichiChang', type: 'App' })],
        workflowRunId: DRILL_RUN_ID,
      })
      const inputBypassAttempt = evaluateHumanSkipApproval({
        manifest,
        evaluation: envBlockedEval,
        approvals: [],
        workflowRunId: DRILL_RUN_ID,
        workflowInputs: { skip_acceptance: true },
      })
      const autoRetryAttempt = evaluateHumanSkipApproval({
        manifest,
        evaluation: envBlockedEval,
        approvals: [],
        workflowRunId: DRILL_RUN_ID,
        isAutoRetry: true,
      })

      const passed =
        botAttempt.canPublish === false &&
        botAttempt.decision === HUMAN_SKIP_DECISIONS.REJECTED &&
        agentAttempt.canPublish === false &&
        agentAttempt.decision === HUMAN_SKIP_DECISIONS.REJECTED &&
        appAttempt.canPublish === false &&
        appAttempt.decision === HUMAN_SKIP_DECISIONS.REJECTED &&
        inputBypassAttempt.canPublish === false &&
        inputBypassAttempt.decision === HUMAN_SKIP_DECISIONS.REJECTED &&
        autoRetryAttempt.canPublish === false &&
        autoRetryAttempt.decision === HUMAN_SKIP_DECISIONS.REJECTED

      scenarios.push(recordScenario({
        id: 'reject_automated_bot_or_agent_approval',
        path: 'reject',
        entrypoint: 'github',
        title: 'Reject bot, GitHub App, engineering agent, workflow-input, and auto-retry skip approvals',
        passed,
        decision: 'rejected',
        canPublish:
          botAttempt.canPublish ||
          agentAttempt.canPublish ||
          appAttempt.canPublish ||
          inputBypassAttempt.canPublish ||
          autoRetryAttempt.canPublish,
        details: {
          botCodes: botAttempt.codes,
          agentCodes: agentAttempt.codes,
          appCodes: appAttempt.codes,
          workflowInputCodes: inputBypassAttempt.codes,
          autoRetryCodes: autoRetryAttempt.codes,
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-human-skip-approval.test.mjs',
      }))
    }

    // 4.5 Timeout auto-continue attempt
    {
      const skipOnTimeoutNoApproval = evaluateHumanSkipApproval({
        manifest,
        evaluation: timedOutEval,
        approvals: [],
        workflowRunId: DRILL_RUN_ID,
      })
      const publishOnTimeout = await verifyPublishArtifactIntegrity({
        manifest,
        evaluation: timedOutEval,
        zipPath: originalZipPath,
        targetCommit: DRILL_COMMIT,
        dryRun: true,
      })

      const passed =
        skipOnTimeoutNoApproval.canPublish === false &&
        skipOnTimeoutNoApproval.codes.includes('wait_timeout_cannot_approve') &&
        publishOnTimeout.ok === false &&
        publishOnTimeout.published === false

      scenarios.push(recordScenario({
        id: 'reject_timeout_auto_continue',
        path: 'reject',
        entrypoint: 'github',
        title: 'Reject publishing on wait timeout without explicit human approval',
        passed,
        decision: 'rejected',
        canPublish: skipOnTimeoutNoApproval.canPublish || publishOnTimeout.ok,
        details: {
          approvalCodes: skipOnTimeoutNoApproval.codes,
          publishReason: publishOnTimeout.reason,
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-release-drill.test.mjs',
      }))
    }

    // 4.6 Confirmed functional_failure — including after deleting report, rerunning workflow, AND submitting human approval!
    {
      const defectReport = makeAcceptanceReportFixture({
        matrix,
        zipSha256: originalZipSha256,
        entryOverrides: {
          'codex:hook': {
            status: 'functional_failure',
            reason: 'Simulated functional defect: message delivered to wrong session',
          },
        },
      })
      const initialEval = evaluateGithubReleaseAcceptance({
        manifest,
        report: defectReport,
        requiredEntries: requiredEntryCount,
      })
      const defectRecord = createConfirmedDefectRecord({ manifest, report: defectReport })
      const handoffComment = formatReportCommentBody({ manifest, report: defectReport, defectRecord })
      const extracted = extractHandoffRecordsFromComments([{ body: handoffComment }])

      // Delete/hide the failing report (report: null) and rerun evaluation with persisted defect ledger
      const rerunAfterDeletingReport = evaluateGithubReleaseAcceptance({
        manifest,
        report: null,
        defectLedger: extracted.defectRecords,
        requiredEntries: requiredEntryCount,
      })
      // Even if a human submits a fresh Environment approval after hiding the report!
      const humanApprovalOnDefect = evaluateHumanSkipApproval({
        manifest,
        evaluation: rerunAfterDeletingReport,
        defectLedger: extracted.defectRecords,
        approvals: [
          makeGithubApproval({
            login: 'TsichiChang',
            id: 1001,
            type: 'User',
            state: 'approved',
            workflowRunId: DRILL_RUN_ID,
          }),
        ],
        workflowRunId: DRILL_RUN_ID,
        triggeringActor: 'TsichiChang',
      })
      // Even if someone tries to pass a previously minted valid approval into pre-publish verification!
      const publishOnDefectWithApproval = await verifyPublishArtifactIntegrity({
        manifest,
        evaluation: rerunAfterDeletingReport,
        manualSkipApproval: validHumanSkipApproval,
        defectLedger: extracted.defectRecords,
        zipPath: originalZipPath,
        targetCommit: DRILL_COMMIT,
        dryRun: true,
      })
      // Local formal release also blocks confirmed functional_failure
      const localDefect = await verifyLocalReleaseEligibility({
        mode: 'formal',
        releaseTaskId: DRILL_TASK_ID,
        commit: DRILL_COMMIT,
        gitHeadCommit: DRILL_COMMIT,
        version: DRILL_VERSION,
        build: DRILL_BUILD,
        uploadZipPath: originalZipPath,
        expectedZipSha256: originalZipSha256,
        sha256FilePath,
        buildCountAfterVerification: 0,
        prGateReport,
        l4GateReport,
        packageReport,
        acceptanceReport: defectReport,
        cwd,
      })

      const initialReportRejected =
        initialEval.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE &&
        initialEval.canPublish === false &&
        initialEval.manualSkipEligible === false &&
        initialEval.hasConfirmedFunctionalFailure === true

      const blockedAfterDeletingReportAndRerun =
        rerunAfterDeletingReport.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE &&
        rerunAfterDeletingReport.canPublish === false &&
        rerunAfterDeletingReport.manualSkipEligible === false

      const blockedEvenWithHumanApproval =
        humanApprovalOnDefect.canPublish === false &&
        humanApprovalOnDefect.decision === HUMAN_SKIP_DECISIONS.REJECTED &&
        humanApprovalOnDefect.codes.includes('confirmed_functional_failure_blocks_skip')

      const blockedOnPublishVerification =
        publishOnDefectWithApproval.ok === false &&
        publishOnDefectWithApproval.published === false

      const blockedOnLocalRelease =
        localDefect.eligible === false &&
        localDefect.blockedReasons.some(r => r.code === 'acceptance_functional_failure')

      const passed =
        initialReportRejected &&
        blockedAfterDeletingReportAndRerun &&
        blockedEvenWithHumanApproval &&
        blockedOnPublishVerification &&
        blockedOnLocalRelease

      scenarios.push(recordScenario({
        id: 'reject_confirmed_functional_failure_and_retry_hide_approval',
        path: 'reject',
        entrypoint: 'both',
        title: 'Reject confirmed functional_failure permanently — deleting report, rerunning, and human approval cannot override',
        passed,
        decision: 'rejected_functional_failure',
        canPublish:
          initialEval.canPublish ||
          rerunAfterDeletingReport.canPublish ||
          humanApprovalOnDefect.canPublish ||
          publishOnDefectWithApproval.ok ||
          localDefect.eligible,
        details: {
          initialReportRejected,
          blockedAfterDeletingReportAndRerun,
          blockedEvenWithHumanApproval,
          blockedOnPublishVerification,
          blockedOnLocalRelease,
          persistedDefectCount: extracted.defectRecords.length,
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-release-drill.test.mjs',
      }))
    }

    // 4.7 Local formal release rejects --skip-tests
    {
      const formalPolicy = validateLocalReleaseOptions({ mode: 'formal', skipTests: true })
      const drillPolicy = validateLocalReleaseOptions({ mode: 'drill', skipTests: true })
      const dryRunPolicy = validateLocalReleaseOptions({ mode: 'dry-run', skipTests: true })
      const formalEligibility = await verifyLocalReleaseEligibility({
        mode: 'formal',
        skipTests: true,
        releaseTaskId: DRILL_TASK_ID,
        commit: DRILL_COMMIT,
        gitHeadCommit: DRILL_COMMIT,
        version: DRILL_VERSION,
        build: DRILL_BUILD,
        uploadZipPath: originalZipPath,
        expectedZipSha256: originalZipSha256,
        sha256FilePath,
        buildCountAfterVerification: 0,
        prGateReport,
        l4GateReport,
        packageReport,
        acceptanceReport: passingAcceptanceReport,
        cwd,
      })

      const formalSkipTestsBlocked =
        formalPolicy.ok === false &&
        formalPolicy.reasons.some(r => r.code === 'skip_tests_forbidden_for_formal_release') &&
        formalEligibility.eligible === false &&
        formalEligibility.blockedReasons.some(r => r.code === 'skip_tests_forbidden_for_formal_release')
      const drillSkipTestsBlocked =
        drillPolicy.ok === false &&
        drillPolicy.reasons.some(r => r.code === 'skip_tests_forbidden_for_formal_release')
      const dryRunSkipTestsAllowedByPolicy = dryRunPolicy.ok === true

      const passed =
        formalSkipTestsBlocked &&
        drillSkipTestsBlocked &&
        dryRunSkipTestsAllowedByPolicy

      scenarios.push(recordScenario({
        id: 'reject_local_formal_skip_tests',
        path: 'reject',
        entrypoint: 'local',
        title: 'Local formal release (and --drill) strictly rejects --skip-tests (only allowed on --dry-run trial builds)',
        passed,
        decision: 'rejected',
        canPublish: formalEligibility.eligible,
        details: {
          formalSkipTestsBlocked,
          drillSkipTestsBlocked,
          dryRunSkipTestsAllowedByPolicy,
        },
        reproduceCommand: 'node scripts/testing/local-release-gate.mjs --mode formal --skip-tests --check-policy-only',
      }))
    }

    // 4.8 Non-skippable prerequisite failure (L1-L3 / L4 P0 / formal package)
    {
      const failedPrManifest = createCandidateManifest({
        releaseTaskId: DRILL_TASK_ID,
        workflowRunId: DRILL_RUN_ID,
        workflowRunAttempt: '1',
        repository: DRILL_REPO,
        commit: DRILL_COMMIT,
        version: DRILL_VERSION,
        build: DRILL_BUILD,
        tag: DRILL_TAG,
        zipFilename: DRILL_ZIP_FILENAME,
        zipSha256: originalZipSha256,
        source: DRILL_SOURCE,
        bundledNodeVersion: DRILL_NODE_VERSION,
        prGatePassed: false,
        dryRun: true,
      })
      const failedPrEval = evaluateGithubReleaseAcceptance({
        manifest: failedPrManifest,
        report: passingAcceptanceReport,
        requiredEntries: requiredEntryCount,
      })
      const skipOnFailedPr = evaluateHumanSkipApproval({
        manifest: failedPrManifest,
        evaluation: failedPrEval,
        approvals: [makeGithubApproval({ login: 'TsichiChang', type: 'User', state: 'approved' })],
        workflowRunId: DRILL_RUN_ID,
        triggeringActor: 'TsichiChang',
      })

      const passed =
        failedPrEval.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_PREREQUISITE_FAILED &&
        failedPrEval.canPublish === false &&
        skipOnFailedPr.canPublish === false &&
        skipOnFailedPr.codes.includes('prerequisite_gate_failed')

      scenarios.push(recordScenario({
        id: 'reject_non_skippable_prerequisite_failure',
        path: 'reject',
        entrypoint: 'github',
        title: 'Reject release when mandatory L1-L3, L4 P0, or formal package check fails (never skippable by human approval)',
        passed,
        decision: failedPrEval.status,
        canPublish: failedPrEval.canPublish || skipOnFailedPr.canPublish,
        details: {
          evaluationStatus: failedPrEval.status,
          approvalCodes: skipOnFailedPr.codes,
        },
        reproduceCommand: 'node --test Tests/TestInfraTests/test-human-skip-approval.test.mjs',
      }))
    }

    const byPath = {}
    for (const p of DRILL_DECISION_PATHS) {
      const items = scenarios.filter(s => s.path === p)
      const passedCount = items.filter(s => s.passed).length
      byPath[p] = {
        total: items.length,
        passed: passedCount,
        failed: items.length - passedCount,
        ok: items.length > 0 && passedCount === items.length,
      }
    }

    const failures = scenarios.filter(s => !s.passed)
    const ok = failures.length === 0 && publicReleasesCreated === 0 && tagsPushed === 0

    return sanitizeReport({
      schemaVersion: 1,
      kind: 'release-decision-drills',
      ok,
      exitCode: ok ? RELEASE_DRILL_EXIT_CODES.PASSED : RELEASE_DRILL_EXIT_CODES.FAILED,
      totalScenarios: scenarios.length,
      passedScenarios: scenarios.length - failures.length,
      failedScenarios: failures.length,
      safetyInvariants: {
        publicReleasesCreated,
        tagsPushed,
        realModelCalls: 0,
        personalDataTouched: false,
        githubSettingsMutated: false,
      },
      byPath,
      scenarios,
      failures,
    }, { cwd })
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
}

function pct(numerator, denominator) {
  if (!denominator || denominator <= 0) return 0
  return Number(((numerator / denominator) * 100).toFixed(2))
}

const SWIFT_TEST_TARGETS = [
  'AgentDeckUnitTests',
  'AgentDeckIntegrationTests',
  'AgentDeckComponentTests',
]

async function walkSwiftFiles(dir) {
  let entries
  try {
    entries = await readdir(dir, { withFileTypes: true })
  } catch (error) {
    if (error?.code === 'ENOENT') return []
    throw error
  }
  const files = []
  for (const entry of entries) {
    const fullPath = join(dir, entry.name)
    if (entry.isDirectory()) {
      files.push(...(await walkSwiftFiles(fullPath)))
    } else if (entry.isFile() && entry.name.endsWith('.swift')) {
      files.push(fullPath)
    }
  }
  return files.sort()
}

function stripSwiftStringsAndLineComment(line) {
  let out = ''
  let inString = false
  let escaped = false
  for (let i = 0; i < line.length; i += 1) {
    const ch = line[i]
    if (inString) {
      if (escaped) {
        escaped = false
      } else if (ch === '\\') {
        escaped = true
      } else if (ch === '"') {
        inString = false
      }
      continue
    }
    if (ch === '/' && line[i + 1] === '/') {
      break
    }
    if (ch === '"') {
      inString = true
      continue
    }
    out += ch
  }
  return out
}

async function discoverSwiftCasesIncludingExtensions(cwd) {
  const cases = []
  const seen = new Set()
  for (const target of SWIFT_TEST_TARGETS) {
    const files = await walkSwiftFiles(join(cwd, 'Tests', target))
    const testClasses = new Set()
    const fileSources = []
    for (const filePath of files) {
      const src = await readFile(filePath, 'utf8')
      fileSources.push(src)
      for (const line of src.split(/\r?\n/)) {
        const cleaned = stripSwiftStringsAndLineComment(line)
        const cls = cleaned.match(
          /^\s*(?:@MainActor\s+)?(?:public\s+|internal\s+|private\s+|fileprivate\s+)?(?:final\s+)?class\s+(\w+)\s*:/,
        )
        if (cls) testClasses.add(cls[1])
      }
    }

    for (const src of fileSources) {
      const noBlockComments = src
        .replace(/\/\*[\s\S]*?\*\//g, m => m.replace(/[^\n]/g, ' '))
        .replace(/#?"""[\s\S]*?"""#?/g, m => m.replace(/[^\n]/g, ' '))
      let currentContainer = null
      let braceDepth = 0
      let containerStartDepth = null

      for (const line of noBlockComments.split(/\r?\n/)) {
        const cleaned = stripSwiftStringsAndLineComment(line)
        if (braceDepth === 0) {
          const classMatch = cleaned.match(
            /^\s*(?:@MainActor\s+)?(?:public\s+|internal\s+|private\s+|fileprivate\s+)?(?:final\s+)?class\s+(\w+)\s*:/,
          )
          const extMatch = cleaned.match(
            /^\s*(?:@MainActor\s+)?(?:public\s+|internal\s+|private\s+|fileprivate\s+)?extension\s+(\w+)\b/,
          )
          if (classMatch) {
            currentContainer = classMatch[1]
            containerStartDepth = 0
          } else if (extMatch && testClasses.has(extMatch[1])) {
            currentContainer = extMatch[1]
            containerStartDepth = 0
          }
        }

        const funcMatch = cleaned.match(
          /^\s*(?:@MainActor\s+)?(?:override\s+)?func\s+(test\w+)\s*\(\s*\)/,
        )
        if (funcMatch && currentContainer && braceDepth === (containerStartDepth ?? 0) + 1) {
          const methodName = funcMatch[1]
          const swiftIdentifier = `${target}.${currentContainer}/${methodName}`
          const id = `swift:${swiftIdentifier}`
          if (!seen.has(id)) {
            seen.add(id)
            cases.push({
              id,
              suite: `swift:${target}`,
              runner: 'swift',
              target,
              layer: classifyLayer({ id: `swift:${target}`, target, runner: 'swift' }),
              container: currentContainer,
              name: methodName,
              swiftIdentifier,
            })
          }
        }

        const openCount = (cleaned.match(/\{/g) ?? []).length
        const closeCount = (cleaned.match(/\}/g) ?? []).length
        braceDepth = Math.max(0, braceDepth + openCount - closeCount)
        if (braceDepth === 0 && containerStartDepth !== null) {
          currentContainer = null
          containerStartDepth = null
        }
      }
    }
  }
  return cases
}

async function resolveManifestForLedgerAudit({ cwd, manifest = null, skipBuild = true }) {
  if (manifest && manifest.status === 'ok' && Array.isArray(manifest.cases)) {
    return { manifest, discoveryMode: 'provided' }
  }

  const live = await buildManifest({ cwd, suites: ['all'], skipBuild })
  if (live && live.status === 'ok' && Array.isArray(live.cases) && live.cases.length > 0) {
    return { manifest: live, discoveryMode: skipBuild ? 'live_skip_build' : 'live_built' }
  }

  // Fallback to static Swift source (including class + extension declarations) + live Node discovery when .build artifacts are absent under --skip-build.
  const discovered = await discoverExecutableCases({
    cwd,
    swiftBuild: false,
    skipSwiftBuild: true,
    allowStaticSwiftFallback: true,
  })
  const staticSwiftWithExtensions = await discoverSwiftCasesIncludingExtensions(cwd)
  const mergedById = new Map()
  for (const c of discovered.cases) {
    const suiteId = c.suite ?? (c.runner === 'swift' ? `swift:${c.target}` : 'node:agent-monitor')
    const layer = c.layer ?? classifyLayer({ id: suiteId, target: c.target, runner: c.runner })
    mergedById.set(c.id, { ...c, suite: suiteId, layer })
  }
  for (const c of staticSwiftWithExtensions) {
    if (!mergedById.has(c.id)) {
      mergedById.set(c.id, c)
    }
  }

  const suiteMap = new Map()
  const normalizedCases = [...mergedById.values()]
  for (const c of normalizedCases) {
    if (!suiteMap.has(c.suite)) {
      suiteMap.set(c.suite, {
        id: c.suite,
        runner: c.runner,
        target: c.target ?? c.suite,
        layer: c.layer,
        status: 'ok',
      })
    }
  }
  return {
    manifest: {
      schemaVersion: 1,
      status: 'ok',
      suites: [...suiteMap.values()],
      cases: normalizedCases,
    },
    discoveryMode: `static_fallback(${discovered.source.swift}+extensions+${discovered.source.node})`,
  }
}

function matchP0WorkflowRunStatus(workflow, l4Report) {
  const reported = Array.isArray(l4Report?.requiredP0Workflows) ? l4Report.requiredP0Workflows : []
  if (reported.length === 0) return null

  const classSet = new Set(workflow.expectedClasses ?? [])
  const canonicalByContainer = new Map(REQUIRED_P0_WORKFLOWS.map(w => [w.container, w.id]))
  const altIds = new Set([workflow.id])
  for (const cls of classSet) {
    const canonicalId = canonicalByContainer.get(cls)
    if (canonicalId) altIds.add(canonicalId)
  }

  return reported.find(item =>
    (item?.id && altIds.has(item.id)) ||
    (item?.container && classSet.has(item.container)),
  ) ?? null
}

export async function auditFiveCoverageCategories({
  cwd = process.cwd(),
  skipBuild = true,
  manifest = null,
  runReport = null,
  l4Report = null,
  migrationLedgerPath = DEFAULT_MIGRATION_LEDGER_PATH,
} = {}) {
  const scenarioCoverage = await checkScenarioCoverage({
    cwd,
    manifest,
    runReport,
    requireRunPass: false,
    swiftBuild: !skipBuild,
    skipSwiftBuild: skipBuild,
    allowStaticSwiftFallback: true,
  })

  const p0Checklist = await verifyP0InteractiveChecklist({ cwd })

  const { manifest: ledgerManifest, discoveryMode } = await resolveManifestForLedgerAudit({
    cwd,
    manifest,
    skipBuild,
  })
  const ledger = JSON.parse(await readFile(resolve(cwd, migrationLedgerPath), 'utf8'))
  const migrationAudit = auditMigrationLedger({
    ledger,
    liveManifest: ledgerManifest,
    runReport,
  })

  const scSummary = scenarioCoverage?.summary ?? {}
  const obs = scSummary.observableStates ?? { total: 0, covered: 0, selectedInRun: 0, passedInRun: 0 }
  const entryPts = scSummary.entryPoints ?? { total: 0, covered: 0, selectedInRun: 0, passedInRun: 0 }
  const kb = scSummary.keyBoundaries ?? { total: 0, covered: 0, selectedInRun: 0, passedInRun: 0 }
  const unobs = scSummary.unobservableSignals ?? { total: 0, covered: 0, selectedInRun: 0, passedInRun: 0 }
  const cross = scSummary.crossHarnessBoundaries ?? { total: 0, covered: 0, selectedInRun: 0, passedInRun: 0 }

  const kbTotal = (kb.total ?? 0) + (unobs.total ?? 0) + (cross.total ?? 0)
  const kbCovered = (kb.covered ?? 0) + (unobs.covered ?? 0) + (cross.covered ?? 0)
  const kbSelected = (kb.selectedInRun ?? 0) + (unobs.selectedInRun ?? 0) + (cross.selectedInRun ?? 0)
  const kbPassed = (kb.passedInRun ?? 0) + (unobs.passedInRun ?? 0) + (cross.passedInRun ?? 0)

  const p0WorkflowsWithRun = (p0Checklist.workflows ?? []).map(wf => {
    const matchedRun = matchP0WorkflowRunStatus(wf, l4Report)
    const passedInRun = Boolean(matchedRun && matchedRun.status === 'passed' && matchedRun.stable !== false)
    return {
      ...wf,
      passedInRun,
      runStatus: matchedRun ? matchedRun.status : 'not_run_in_drill',
    }
  })
  const p0Total = p0WorkflowsWithRun.length
  const p0Covered = p0WorkflowsWithRun.filter(w => w.covered).length
  const p0Passed = p0WorkflowsWithRun.filter(w => w.passedInRun).length

  const migSummary = migrationAudit.summary ?? {
    baselineLegacyTotal: 0,
    mappedLegacyTotal: 0,
    unmappedLegacyCount: 0,
    uniqueTargetCaseCount: 0,
    missingTargetCount: 0,
    legacyTargetCaseCount: 0,
    unexpectedSkipsTotal: 0,
  }
  const migTotal = migSummary.uniqueTargetCaseCount ?? 0
  const migCovered = Math.max(0, migTotal - (migSummary.missingTargetCount ?? 0))
  const migNonPassedErrors = (migrationAudit.errors ?? []).filter(
    e =>
      e.code === 'required_case_not_passed' ||
      e.code === 'required_case_missing_from_run' ||
      e.code === 'unexplained_skip',
  )
  const migExplainedSkips = (migrationAudit.warnings ?? []).filter(w => w.code === 'explained_skip').length
  const migPassed = runReport
    ? Math.max(0, migTotal - migNonPassedErrors.length - migExplainedSkips)
    : 0

  const categories = {
    supportedHarnessNormalStates: {
      id: 'supportedHarnessNormalStates',
      label: 'Supported Harness Normal States',
      total: obs.total ?? 0,
      covered: obs.covered ?? 0,
      coveragePct: pct(obs.covered ?? 0, obs.total ?? 0),
      meets100PctCoverage: (obs.total ?? 0) > 0 && obs.covered === obs.total,
      selectedInRun: obs.selectedInRun ?? 0,
      passedInRun: obs.passedInRun ?? 0,
      passedPct: pct(obs.passedInRun ?? 0, obs.total ?? 0),
      status: (obs.total ?? 0) > 0 && obs.covered === obs.total ? 'covered' : 'gap',
      reproduceCommand: 'node scripts/testing/check-scenario-coverage.mjs --skip-build',
      troubleshootingDoc: 'docs/testing/release-drill-runbook.md',
    },
    declaredKeyBoundaries: {
      id: 'declaredKeyBoundaries',
      label: 'Declared Key Boundaries & Unobservable Signals',
      total: kbTotal,
      covered: kbCovered,
      coveragePct: pct(kbCovered, kbTotal),
      meets100PctCoverage: kbTotal > 0 && kbCovered === kbTotal,
      selectedInRun: kbSelected,
      passedInRun: kbPassed,
      passedPct: pct(kbPassed, kbTotal),
      status: kbTotal > 0 && kbCovered === kbTotal ? 'covered' : 'gap',
      breakdown: {
        entryKeyBoundaries: kb,
        unobservableSignals: unobs,
        crossHarnessBoundaries: cross,
      },
      reproduceCommand: 'node scripts/testing/check-scenario-coverage.mjs --skip-build',
      troubleshootingDoc: 'docs/testing/release-drill-runbook.md',
    },
    independentMonitoringEntries: {
      id: 'independentMonitoringEntries',
      label: 'Independent Monitoring Entry Points',
      total: entryPts.total ?? 0,
      covered: entryPts.covered ?? 0,
      coveragePct: pct(entryPts.covered ?? 0, entryPts.total ?? 0),
      meets100PctCoverage: (entryPts.total ?? 0) > 0 && entryPts.covered === entryPts.total,
      selectedInRun: entryPts.selectedInRun ?? 0,
      passedInRun: entryPts.passedInRun ?? 0,
      passedPct: pct(entryPts.passedInRun ?? 0, entryPts.total ?? 0),
      status: (entryPts.total ?? 0) > 0 && entryPts.covered === entryPts.total ? 'covered' : 'gap',
      reproduceCommand: 'node scripts/testing/check-scenario-coverage.mjs --skip-build',
      troubleshootingDoc: 'docs/testing/release-drill-runbook.md',
    },
    p0InteractiveWorkflows: {
      id: 'p0InteractiveWorkflows',
      label: 'Core P0 Interactive Desktop Workflows (L4)',
      total: p0Total,
      covered: p0Covered,
      coveragePct: pct(p0Covered, p0Total),
      meets100PctCoverage: p0Total === REQUIRED_P0_WORKFLOWS.length && p0Covered === p0Total && p0Checklist.ok,
      selectedInRun: l4Report ? p0Total : 0,
      passedInRun: p0Passed,
      passedPct: pct(p0Passed, p0Total),
      status: p0Total === REQUIRED_P0_WORKFLOWS.length && p0Covered === p0Total && p0Checklist.ok ? 'covered' : 'gap',
      workflows: p0WorkflowsWithRun,
      reproduceCommand: './test.sh --list --layer L4',
      troubleshootingDoc: 'docs/adr/0010-test-user-workflows-in-an-isolated-app.md',
    },
    fixedDefectRegressions: {
      id: 'fixedDefectRegressions',
      label: 'Fixed-Defect & Migrated Legacy Regressions',
      total: migTotal,
      covered: migCovered,
      coveragePct: pct(migCovered, migTotal),
      meets100PctCoverage:
        migTotal > 0 &&
        migCovered === migTotal &&
        migSummary.unmappedLegacyCount === 0 &&
        migSummary.legacyTargetCaseCount === 0 &&
        migSummary.missingTargetCount === 0 &&
        migSummary.unexpectedSkipsTotal === 0,
      selectedInRun: runReport ? (migSummary.runCasesChecked ?? 0) : 0,
      passedInRun: migPassed,
      passedPct: pct(migPassed, migTotal),
      status:
        migTotal > 0 &&
        migCovered === migTotal &&
        migSummary.unmappedLegacyCount === 0 &&
        migSummary.legacyTargetCaseCount === 0 &&
        migSummary.missingTargetCount === 0
          ? 'covered'
          : 'gap',
      baselineLegacyTotal: migSummary.baselineLegacyTotal,
      mappedLegacyTotal: migSummary.mappedLegacyTotal,
      unmappedLegacyCount: migSummary.unmappedLegacyCount,
      discoveryMode,
      reproduceCommand: 'node scripts/testing/verify-migration-ledger.mjs --skip-build',
      troubleshootingDoc: 'docs/testing/migration-ledger.md',
    },
  }

  const failures = []
  for (const id of FIVE_COVERAGE_CATEGORY_IDS) {
    const cat = categories[id]
    if (!cat.meets100PctCoverage) {
      failures.push({
        categoryId: id,
        label: cat.label,
        covered: cat.covered,
        total: cat.total,
        coveragePct: cat.coveragePct,
        reproduceCommand: cat.reproduceCommand,
      })
    }
  }

  const allCategories100PctCovered = failures.length === 0
  return sanitizeReport({
    schemaVersion: 1,
    kind: 'five-coverage-categories-audit',
    ok: allCategories100PctCovered,
    allCategories100PctCovered,
    runReportSupplied: Boolean(runReport),
    l4ReportSupplied: Boolean(l4Report),
    categories,
    failures,
  }, { cwd })
}

const CORE_COVERAGE_TARGET_PCT = 90
const NEW_COVERAGE_TARGET_PCT = 85

async function readJsonOptional(absPath) {
  try {
    return JSON.parse(await readFile(absPath, 'utf8'))
  } catch (error) {
    if (error?.code === 'ENOENT') return null
    throw error
  }
}

function summarizeSwiftBusinessCoverage(raw, { source, sourcePath }) {
  if (!raw || typeof raw !== 'object') {
    return {
      language: 'swift',
      source: 'uncollected',
      sourcePath: sourcePath ?? null,
      collected: false,
      status: 'uncollected',
      hasUncollectedGaps: true,
      uncollectedModules: ['AgentDeckDomain', 'AgentDeckHost', 'AgentDeckUI-business', 'AgentDeck'],
      uncollectedFiles: [],
      coreBusiness: {
        status: 'uncollected',
        coveredLines: 0,
        executableLines: 0,
        uncoveredLines: 0,
        lineCoveragePct: null,
        targetPct: CORE_COVERAGE_TARGET_PCT,
        gapToTargetPct: CORE_COVERAGE_TARGET_PCT,
        meetsTarget: false,
      },
      newBusinessLines: {
        status: 'uncollected',
        coveredLines: 0,
        executableLines: 0,
        uncoveredLines: 0,
        lineCoveragePct: null,
        targetPct: NEW_COVERAGE_TARGET_PCT,
        gapToTargetPct: null,
        meetsTarget: null,
      },
      reproduceCommand: './test.sh --suite swift --coverage swift --coverage-base origin/main',
    }
  }

  const cb = raw.coreBusiness ?? {}
  const nb = raw.newBusinessLines ?? {}
  const uncollectedModules = Array.isArray(cb.uncollectedModules) ? [...cb.uncollectedModules] : []
  const uncollectedFiles = Array.isArray(cb.uncollectedFiles) ? [...cb.uncollectedFiles] : []
  const hasUncollectedGaps =
    Boolean(cb.hasUncollectedGaps) ||
    uncollectedModules.length > 0 ||
    uncollectedFiles.length > 0 ||
    cb.status === 'incomplete' ||
    cb.status === 'uncollected'

  return {
    language: 'swift',
    source,
    sourcePath: sourcePath ?? null,
    commit: raw.metadata?.commit ?? raw.commit ?? null,
    collected: cb.status !== 'uncollected',
    status: cb.status ?? 'uncollected',
    hasUncollectedGaps,
    uncollectedModules,
    uncollectedFiles,
    completenessNote: cb.completenessNote ?? null,
    coreBusiness: {
      status: cb.status ?? 'uncollected',
      coveredLines: cb.coveredLines ?? 0,
      executableLines: cb.executableLines ?? 0,
      uncoveredLines: cb.uncoveredLines ?? 0,
      lineCoveragePct: cb.lineCoveragePct ?? null,
      targetPct: cb.targetPct ?? CORE_COVERAGE_TARGET_PCT,
      gapToTargetPct: cb.gapToTargetPct ?? null,
      meetsTarget: Boolean(cb.meetsTarget) && !hasUncollectedGaps,
    },
    newBusinessLines: {
      status: nb.status ?? 'unavailable',
      baseRef: nb.baseRef ?? raw.metadata?.baseRef ?? null,
      coveredLines: nb.coveredLines ?? 0,
      executableLines: nb.executableLines ?? 0,
      uncoveredLines: nb.uncoveredLines ?? 0,
      lineCoveragePct: nb.lineCoveragePct ?? null,
      targetPct: nb.targetPct ?? NEW_COVERAGE_TARGET_PCT,
      gapToTargetPct: nb.gapToTargetPct ?? null,
      meetsTarget: nb.meetsTarget ?? null,
    },
    reproduceCommand: './test.sh --suite swift --coverage swift --coverage-base origin/main',
  }
}

function summarizeNodeBusinessCoverage(raw, { source, sourcePath }) {
  if (!raw || typeof raw !== 'object') {
    return {
      language: 'node',
      source: 'uncollected',
      sourcePath: sourcePath ?? null,
      collected: false,
      status: 'uncollected',
      hasUncollectedGaps: true,
      uncollectedModules: ['node-business-all'],
      uncollectedFiles: [],
      coreBusiness: {
        status: 'uncollected',
        coveredLines: 0,
        executableLines: 0,
        uncoveredLines: 0,
        lineCoveragePct: null,
        targetPct: CORE_COVERAGE_TARGET_PCT,
        gapToTargetPct: CORE_COVERAGE_TARGET_PCT,
        meetsTarget: false,
      },
      newBusinessLines: {
        status: 'uncollected',
        coveredLines: 0,
        executableLines: 0,
        uncoveredLines: 0,
        lineCoveragePct: null,
        targetPct: NEW_COVERAGE_TARGET_PCT,
        gapToTargetPct: null,
        meetsTarget: null,
      },
      reproduceCommand: './test.sh --suite node:agent-monitor --coverage node --coverage-base origin/main',
    }
  }

  const biz = raw.summary?.business ?? {}
  const nb = raw.newBusinessLines ?? {}
  const uncollectedModules = Array.isArray(biz.uncollectedModules) ? [...biz.uncollectedModules] : []
  const hasUncollectedGaps =
    (biz.uncollectedCount ?? uncollectedModules.length) > 0 ||
    biz.status === 'incomplete' ||
    biz.status === 'uncollected' ||
    raw.status === 'incomplete' ||
    raw.status === 'uncollected'

  return {
    language: 'node',
    source,
    sourcePath: sourcePath ?? null,
    commit: raw.commit ?? null,
    collected: raw.status !== 'uncollected' && biz.status !== 'uncollected',
    status: biz.status ?? raw.status ?? 'uncollected',
    hasUncollectedGaps,
    uncollectedModules,
    uncollectedFiles: uncollectedModules,
    completenessNote: hasUncollectedGaps
      ? `Incomplete Node business coverage: ${uncollectedModules.length} uncollected module(s).`
      : null,
    coreBusiness: {
      status: biz.status ?? 'uncollected',
      coveredLines: biz.coveredLines ?? 0,
      executableLines: biz.executableLines ?? 0,
      uncoveredLines: biz.uncoveredLines ?? 0,
      lineCoveragePct: biz.lineCoveragePct ?? null,
      targetPct: biz.targetPct ?? CORE_COVERAGE_TARGET_PCT,
      gapToTargetPct: biz.gapToTargetPct ?? null,
      meetsTarget: Boolean(biz.meetsTarget) && !hasUncollectedGaps,
    },
    newBusinessLines: {
      status: nb.status ?? 'unavailable',
      baseRef: nb.baseRef ?? null,
      coveredLines: nb.coveredLines ?? 0,
      executableLines: nb.executableLines ?? 0,
      uncoveredLines: nb.uncoveredLines ?? 0,
      lineCoveragePct: nb.lineCoveragePct ?? null,
      targetPct: nb.targetPct ?? NEW_COVERAGE_TARGET_PCT,
      gapToTargetPct: nb.gapToTargetPct ?? null,
      meetsTarget: nb.meetsTarget ?? null,
    },
    reproduceCommand: './test.sh --suite node:agent-monitor --coverage node --coverage-base origin/main',
  }
}

export async function auditLanguageBusinessCoverage({
  cwd = process.cwd(),
  swiftCoverage = null,
  nodeCoverage = null,
  swiftCoveragePath = null,
  nodeCoveragePath = null,
  swiftBaselinePath = DEFAULT_SWIFT_BASELINE_PATH,
  nodeBaselinePath = DEFAULT_NODE_BASELINE_PATH,
} = {}) {
  let resolvedSwift = swiftCoverage
  let swiftSource = 'fresh_run'
  let swiftSourcePath = swiftCoveragePath
  if (!resolvedSwift && swiftCoveragePath) {
    resolvedSwift = await readJsonOptional(resolve(cwd, swiftCoveragePath))
  }
  if (!resolvedSwift) {
    resolvedSwift = await readJsonOptional(resolve(cwd, swiftBaselinePath))
    swiftSource = resolvedSwift ? 'committed_baseline' : 'uncollected'
    swiftSourcePath = swiftBaselinePath
  }

  let resolvedNode = nodeCoverage
  let nodeSource = 'fresh_run'
  let nodeSourcePath = nodeCoveragePath
  if (!resolvedNode && nodeCoveragePath) {
    resolvedNode = await readJsonOptional(resolve(cwd, nodeCoveragePath))
  }
  if (!resolvedNode) {
    resolvedNode = await readJsonOptional(resolve(cwd, nodeBaselinePath))
    nodeSource = resolvedNode ? 'committed_baseline' : 'uncollected'
    nodeSourcePath = nodeBaselinePath
  }

  const swift = summarizeSwiftBusinessCoverage(resolvedSwift, {
    source: swiftSource,
    sourcePath: swiftSourcePath,
  })
  const node = summarizeNodeBusinessCoverage(resolvedNode, {
    source: nodeSource,
    sourcePath: nodeSourcePath,
  })

  return sanitizeReport({
    schemaVersion: 1,
    kind: 'language-business-coverage-audit',
    languagesSeparated: true,
    targets: {
      coreBusinessPct: CORE_COVERAGE_TARGET_PCT,
      newBusinessPct: NEW_COVERAGE_TARGET_PCT,
    },
    swift,
    node,
    uncollectedSummary: {
      swiftUncollectedModules: swift.uncollectedModules,
      swiftUncollectedFiles: swift.uncollectedFiles,
      nodeUncollectedModules: node.uncollectedModules,
      totalUncollectedModules: swift.uncollectedModules.length + node.uncollectedModules.length,
      hasAnyUncollectedGaps: swift.hasUncollectedGaps || node.hasUncollectedGaps,
    },
  }, { cwd })
}

export const DEFAULT_TROUBLESHOOTING_LINKS = Object.freeze([
  Object.freeze({
    title: 'Release Drill & Required Checks Runbook',
    path: 'docs/testing/release-drill-runbook.md',
    purpose: 'Step-by-step release drill reproduction, failure triage, and human-confirmed branch protection enforcement',
  }),
  Object.freeze({
    title: 'GitHub Environment Setup (release-acceptance-skip-approval)',
    path: 'docs/testing/github-environment-setup.md',
    purpose: 'Dedicated human-skip Environment configuration, reviewer separation, and approval invariants',
  }),
  Object.freeze({
    title: 'ADR-0010 Layered Testing & Isolated App Verification',
    path: 'docs/adr/0010-test-user-workflows-in-an-isolated-app.md',
    purpose: 'Architecture for L1-L4 layering, 5 scenario coverage categories, coverage targets, and real-agent acceptance',
  }),
  Object.freeze({
    title: 'PR Full L1-L3 & Node Gate Workflow',
    path: '.github/workflows/pr-tests.yml',
    purpose: 'Required PR status check ("Full L1-L3 & Node Gate") on main',
  }),
  Object.freeze({
    title: 'Release macOS App Workflow',
    path: '.github/workflows/release.yml',
    purpose: 'Governed GitHub release pipeline with core P0 L4, formal package check, local Mac handoff, and human-skip Environment',
  }),
  Object.freeze({
    title: 'Declarative Branch Protection & Enforcement Config',
    path: DEFAULT_BRANCH_PROTECTION_CONFIG_PATH,
    purpose: 'Canonical required checks and Environment policy checked by configure-branch-protection.mjs',
  }),
])

export async function runFullReleaseDrill({
  cwd = process.cwd(),
  skipBuild = true,
  manifest = null,
  runReport = null,
  l4Report = null,
  swiftCoverage = null,
  nodeCoverage = null,
  swiftCoveragePath = null,
  nodeCoveragePath = null,
  branchProtectionConfigPath = DEFAULT_BRANCH_PROTECTION_CONFIG_PATH,
  notes = [],
} = {}) {
  const decisionDrills = await runReleaseDecisionDrills({ cwd })
  const fiveCoverageCategories = await auditFiveCoverageCategories({
    cwd,
    skipBuild,
    manifest,
    runReport,
    l4Report,
  })
  const languageBusinessCoverage = await auditLanguageBusinessCoverage({
    cwd,
    swiftCoverage,
    nodeCoverage,
    swiftCoveragePath,
    nodeCoveragePath,
  })
  const branchProtectionReadiness = await executeBranchProtection({
    cwd,
    configPath: branchProtectionConfigPath,
    mode: 'dry-run',
  })

  const ok =
    decisionDrills.ok === true &&
    fiveCoverageCategories.allCategories100PctCovered === true &&
    branchProtectionReadiness.ok === true &&
    branchProtectionReadiness.mutated === false

  const rawReport = {
    schemaVersion: 1,
    kind: 'release-drill-report',
    generatedAt: new Date().toISOString(),
    ok,
    exitCode: ok ? RELEASE_DRILL_EXIT_CODES.PASSED : RELEASE_DRILL_EXIT_CODES.FAILED,
    safetyInvariants: {
      publicReleasesCreated: decisionDrills.safetyInvariants.publicReleasesCreated,
      tagsPushed: decisionDrills.safetyInvariants.tagsPushed,
      realModelCalls: decisionDrills.safetyInvariants.realModelCalls,
      personalDataTouched: decisionDrills.safetyInvariants.personalDataTouched,
      githubSettingsMutated: Boolean(branchProtectionReadiness.mutated),
    },
    reproduceCommands: {
      fullDrill: 'node scripts/testing/run-release-drill.mjs --out .build/test-results/release-drill-report.json --html-out .build/test-results/release-drill-report.html --skip-build',
      scenarioCoverage: 'node scripts/testing/check-scenario-coverage.mjs --skip-build',
      migrationLedger: 'node scripts/testing/verify-migration-ledger.mjs --skip-build',
      branchProtectionDryRun: 'node scripts/testing/configure-branch-protection.mjs --dry-run',
      branchProtectionVerify: 'node scripts/testing/configure-branch-protection.mjs --verify-only',
      nodeTestSuite: './test.sh --layer node --skip-build --quiet',
    },
    decisionDrills,
    fiveCoverageCategories,
    languageBusinessCoverage,
    branchProtectionReadiness,
    troubleshootingLinks: [...DEFAULT_TROUBLESHOOTING_LINKS],
    notes: Array.isArray(notes) ? [...notes] : [],
  }

  const sanitized = sanitizeReport(rawReport, { cwd })
  const hygiene = assertSanitizedPayloadClean(sanitized)
  sanitized.sanitizationCheck = {
    clean: hygiene.clean,
    violationCount: hygiene.violations.length,
  }
  if (!hygiene.clean) {
    sanitized.ok = false
    sanitized.exitCode = RELEASE_DRILL_EXIT_CODES.FAILED
  }
  return sanitized
}

function escapeHtml(value) {
  if (value === null || value === undefined) return ''
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

function badge(ok, passText = 'PASS', failText = 'FAIL') {
  const cls = ok ? 'badge-pass' : 'badge-fail'
  return `<span class="badge ${cls}">${escapeHtml(ok ? passText : failText)}</span>`
}

export function renderReleaseDrillHtml(report, { cwd = process.cwd() } = {}) {
  const cleanReport = sanitizeReport(report ?? {}, { cwd })
  const drills = cleanReport.decisionDrills ?? { scenarios: [], byPath: {} }
  const five = cleanReport.fiveCoverageCategories ?? { categories: {} }
  const lang = cleanReport.languageBusinessCoverage ?? {}
  const bp = cleanReport.branchProtectionReadiness ?? { apiPlan: [] }
  const inv = cleanReport.safetyInvariants ?? {}
  const links = Array.isArray(cleanReport.troubleshootingLinks) ? cleanReport.troubleshootingLinks : []
  const notes = Array.isArray(cleanReport.notes) ? cleanReport.notes : []

  const drillRows = (drills.scenarios ?? []).map(s => `
    <tr>
      <td><code>${escapeHtml(s.path)}</code></td>
      <td><code>${escapeHtml(s.entrypoint)}</code></td>
      <td><strong>${escapeHtml(s.id)}</strong><div class="muted">${escapeHtml(s.title)}</div></td>
      <td><code>${escapeHtml(s.decision)}</code></td>
      <td><code>${escapeHtml(String(s.canPublish))}</code></td>
      <td>${badge(s.passed)}</td>
      <td><code>${escapeHtml(s.reproduceCommand ?? '')}</code></td>
    </tr>`).join('\n')

  const fiveRows = FIVE_COVERAGE_CATEGORY_IDS.map(id => {
    const cat = five.categories?.[id] ?? {}
    return `
    <tr>
      <td><strong>${escapeHtml(cat.label ?? id)}</strong></td>
      <td>${escapeHtml(`${cat.covered ?? 0} / ${cat.total ?? 0} (${cat.coveragePct ?? 0}%)`)}</td>
      <td>${escapeHtml(`${cat.passedInRun ?? 0} / ${cat.total ?? 0} (${cat.passedPct ?? 0}%)`)}</td>
      <td>${badge(Boolean(cat.meets100PctCoverage), '100% COVERED', 'GAP')}</td>
      <td><code>${escapeHtml(cat.reproduceCommand ?? '')}</code></td>
    </tr>`
  }).join('\n')

  const renderLangRow = entry => {
    if (!entry) return ''
    const uncollected = Array.isArray(entry.uncollectedModules) && entry.uncollectedModules.length > 0
      ? entry.uncollectedModules.join(', ')
      : 'None'
    return `
    <tr>
      <td><strong>${escapeHtml(String(entry.language ?? '').toUpperCase())}</strong> <span class="muted">(${escapeHtml(entry.source ?? 'unknown')})</span></td>
      <td>${escapeHtml(entry.coreBusiness?.lineCoveragePct !== null && entry.coreBusiness?.lineCoveragePct !== undefined ? `${entry.coreBusiness.lineCoveragePct}%` : 'uncollected')} / ${escapeHtml(`${entry.coreBusiness?.targetPct ?? 90}%`)} ${badge(Boolean(entry.coreBusiness?.meetsTarget), 'MEETS', 'BELOW/GAP')}</td>
      <td>${escapeHtml(entry.newBusinessLines?.lineCoveragePct !== null && entry.newBusinessLines?.lineCoveragePct !== undefined ? `${entry.newBusinessLines.lineCoveragePct}%` : entry.newBusinessLines?.status ?? 'unavailable')} / ${escapeHtml(`${entry.newBusinessLines?.targetPct ?? 85}%`)}</td>
      <td><code>${escapeHtml(uncollected)}</code></td>
      <td><code>${escapeHtml(entry.reproduceCommand ?? '')}</code></td>
    </tr>`
  }

  const bpRows = (bp.apiPlan ?? []).map(req => `
    <tr>
      <td><code>${escapeHtml(req.method)}</code></td>
      <td><code>${escapeHtml(req.endpoint)}</code></td>
      <td>${escapeHtml(req.description)}</td>
    </tr>`).join('\n')

  const linkItems = links.map(l => `
    <li><strong>${escapeHtml(l.title)}</strong>: <code>${escapeHtml(l.path)}</code> — ${escapeHtml(l.purpose)}</li>`).join('\n')

  const noteItems = notes.length > 0
    ? `<section><h2>Drill Notes</h2><ul>${notes.map(n => `<li>${escapeHtml(n)}</li>`).join('')}</ul></section>`
    : ''

  const rawHtml = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <title>AgentDeck Release Decision &amp; Failure Drill Report</title>
  <style>
    body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; margin: 24px; color: #1f2937; line-height: 1.5; }
    h1, h2 { margin-top: 24px; }
    .summary-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(210px, 1fr)); gap: 12px; margin: 16px 0; }
    .card { border: 1px solid #d1d5db; border-radius: 8px; padding: 12px; background: #f9fafb; }
    .muted { color: #6b7280; font-size: 12px; }
    .badge { display: inline-block; padding: 2px 8px; border-radius: 999px; font-size: 12px; font-weight: 600; }
    .badge-pass { background: #dcfce7; color: #166534; }
    .badge-fail { background: #fee2e2; color: #991b1b; }
    table { width: 100%; border-collapse: collapse; margin: 12px 0; font-size: 13px; }
    th, td { border: 1px solid #e5e7eb; padding: 8px; text-align: left; vertical-align: top; }
    th { background: #f3f4f6; }
    code { background: #f3f4f6; padding: 1px 4px; border-radius: 4px; font-size: 12px; }
  </style>
</head>
<body>
  <h1>AgentDeck Release Decision &amp; Failure Drill Report ${badge(Boolean(cleanReport.ok), 'DRILL PASSED', 'DRILL FAILED')}</h1>
  <p class="muted">Generated at ${escapeHtml(cleanReport.generatedAt ?? '')} · Sanitized / Redacted: <code>${escapeHtml(String(cleanReport.redacted))}</code></p>

  <div class="summary-grid">
    <div class="card"><div class="muted">Decision Drill Scenarios</div><strong>${escapeHtml(`${drills.passedScenarios ?? 0} / ${drills.totalScenarios ?? 0} passed`)}</strong></div>
    <div class="card"><div class="muted">Public Releases / Tags Pushed</div><strong>${escapeHtml(`${inv.publicReleasesCreated ?? 0} / ${inv.tagsPushed ?? 0}`)}</strong></div>
    <div class="card"><div class="muted">Live Model Calls / GitHub Mutated</div><strong>${escapeHtml(`${inv.realModelCalls ?? 0} / ${String(inv.githubSettingsMutated ?? false)}`)}</strong></div>
    <div class="card"><div class="muted">5 Coverage Categories (100%)</div><strong>${badge(Boolean(five.allCategories100PctCovered), 'ALL 5 AT 100%', 'GAPS FOUND')}</strong></div>
  </div>

  <section>
    <h2>1. Release Decision &amp; Failure Drills (Pass, Wait, Manual Skip, Reject)</h2>
    <table>
      <thead>
        <tr><th>Path</th><th>Entrypoint</th><th>Scenario</th><th>Decision</th><th>canPublish</th><th>Status</th><th>Reproduce Command</th></tr>
      </thead>
      <tbody>${drillRows}</tbody>
    </table>
  </section>

  <section>
    <h2>2. Spec #70 Five Coverage Categories (Covered vs. Passed in Run)</h2>
    <table>
      <thead>
        <tr><th>Category</th><th>Covered (100% Target)</th><th>Passed in Run (Separate)</th><th>Coverage Status</th><th>Reproduce Command</th></tr>
      </thead>
      <tbody>${fiveRows}</tbody>
    </table>
  </section>

  <section>
    <h2>3. Separate Swift &amp; Node Business Line Coverage (90% Core / 85% New)</h2>
    <table>
      <thead>
        <tr><th>Language</th><th>Core Business (90% target)</th><th>New Business Lines (85% target)</th><th>Uncollected Modules</th><th>Reproduce Command</th></tr>
      </thead>
      <tbody>
        ${renderLangRow(lang.swift)}
        ${renderLangRow(lang.node)}
      </tbody>
    </table>
  </section>

  <section>
    <h2>4. Required Checks &amp; Environment Enforcement Plan (Dry-Run Only)</h2>
    <p>Repository: <code>${escapeHtml(bp.repository ?? '')}</code> · Branch: <code>${escapeHtml(bp.branch ?? '')}</code> · Required Check: <code>Full L1-L3 &amp; Node Gate</code> · Environment: <code>${escapeHtml(bp.environment ?? 'release-acceptance-skip-approval')}</code> · Mutated: <code>${escapeHtml(String(bp.mutated ?? false))}</code></p>
    <table>
      <thead>
        <tr><th>Method</th><th>Endpoint</th><th>Description</th></tr>
      </thead>
      <tbody>${bpRows}</tbody>
    </table>
  </section>

  ${noteItems}

  <section>
    <h2>5. Troubleshooting &amp; Runbook Entry Points</h2>
    <ul>${linkItems}</ul>
  </section>
</body>
</html>
`
  return sanitizeText(rawHtml, { cwd })
}

export function formatReleaseDrillText(report) {
  const lines = [
    `AgentDeck Release Decision & Failure Drill: ${report.ok ? 'PASSED' : 'FAILED'}`,
    `  Safety Invariants: publicReleases=${report.safetyInvariants?.publicReleasesCreated ?? 0}, tagsPushed=${report.safetyInvariants?.tagsPushed ?? 0}, realModelCalls=${report.safetyInvariants?.realModelCalls ?? 0}, githubMutated=${String(report.safetyInvariants?.githubSettingsMutated ?? false)}`,
    `  Decision Drills:   ${report.decisionDrills?.passedScenarios ?? 0}/${report.decisionDrills?.totalScenarios ?? 0} scenarios passed`,
  ]
  for (const p of DRILL_DECISION_PATHS) {
    const stat = report.decisionDrills?.byPath?.[p]
    if (stat) {
      lines.push(`    - ${p}: ${stat.passed}/${stat.total}`)
    }
  }
  lines.push(`  5 Coverage Categories (100% required): ${report.fiveCoverageCategories?.allCategories100PctCovered ? 'ALL 100% COVERED' : 'GAPS DETECTED'}`)
  for (const id of FIVE_COVERAGE_CATEGORY_IDS) {
    const cat = report.fiveCoverageCategories?.categories?.[id]
    if (cat) {
      lines.push(`    - ${cat.label}: covered=${cat.covered}/${cat.total} (${cat.coveragePct}%), passedInRun=${cat.passedInRun}/${cat.total} (${cat.passedPct}%)`)
    }
  }
  const sw = report.languageBusinessCoverage?.swift
  const nd = report.languageBusinessCoverage?.node
  const fmtPct = (val, fallback) => (val !== null && val !== undefined ? `${val}%` : fallback)
  lines.push(
    `  Swift Business Coverage (${sw?.source ?? 'unknown'}): core=${fmtPct(sw?.coreBusiness?.lineCoveragePct, 'uncollected')} (target 90%), new=${fmtPct(sw?.newBusinessLines?.lineCoveragePct, sw?.newBusinessLines?.status ?? 'unavailable')} (target 85%), uncollected=[${(sw?.uncollectedModules ?? []).join(', ')}]`,
  )
  lines.push(
    `  Node Business Coverage  (${nd?.source ?? 'unknown'}): core=${fmtPct(nd?.coreBusiness?.lineCoveragePct, 'uncollected')} (target 90%), new=${fmtPct(nd?.newBusinessLines?.lineCoveragePct, nd?.newBusinessLines?.status ?? 'unavailable')} (target 85%), uncollected=[${(nd?.uncollectedModules ?? []).join(', ')}]`,
  )
  lines.push(
    `  Required Checks Plan (dry-run): ${report.branchProtectionReadiness?.ok ? 'VALID' : 'INVALID'} (mutated=${String(report.branchProtectionReadiness?.mutated ?? false)})`,
  )
  lines.push(`  Runbook: docs/testing/release-drill-runbook.md`)
  return `${lines.join('\n')}\n`
}
