#!/usr/bin/env node
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { appendFileSync } from 'node:fs'
import { mkdir, readFile, writeFile } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  RELEASE_ACCEPTANCE_STATUSES,
  createConfirmedDefectRecord,
  extractHandoffRecordsFromComments,
  mergeDefectLedger,
  verifyCandidateManifestIntegrity,
} from './github-release-acceptance.mjs'

export const HUMAN_SKIP_ENVIRONMENT = 'release-acceptance-skip-approval'

export const HUMAN_SKIP_DECISIONS = Object.freeze({
  ACCEPTED: 'accepted',
  MANUAL_SKIP: 'manual_skip',
  WAITING: 'waiting_for_approval',
  REJECTED: 'rejected',
})

export const HUMAN_SKIP_LABELS = Object.freeze({
  ACCEPTED: '验收通过',
  MANUAL_SKIP: '人工跳过',
  WAITING: '等待审批',
  REJECTED: '已拒绝',
})

export const HUMAN_SKIP_EXIT_CODES = Object.freeze({
  APPROVED: 0,
  REJECTED: 1,
  INVALID_USAGE: 2,
  WAITING: 3,
})

export const REQUIRED_GITHUB_ENVIRONMENT_CONFIG = Object.freeze({
  name: HUMAN_SKIP_ENVIRONMENT,
  wait_timer: 0,
  prevent_self_review: false,
  deployment_branch_policy: Object.freeze({
    protected_branches: false,
    custom_branch_policies: true,
    allowed_branches: Object.freeze(['main']),
  }),
  reviewer_policy: Object.freeze({
    human_reviewers_only: true,
    allow_self_approval_by_releaser: true,
    disallow_bots_and_apps: true,
  }),
})

const SHA256_HEX_RE = /^[0-9a-f]{64}$/
const COMMIT_SHA_RE = /^[0-9a-f]{7,40}$/

const AUTOMATION_LOGIN_EXACT = new Set([
  'github-actions',
  'github-actions[bot]',
  'dependabot',
  'dependabot[bot]',
  'renovate',
  'renovate[bot]',
  'mergify',
  'mergify[bot]',
  'copilot',
  'copilot[bot]',
  'github-copilot',
  'claude',
  'codex',
  'devin',
  'cursor',
  'anthropic',
  'openai',
])

const AUTOMATION_LOGIN_TOKEN_RE =
  /(?:^|[-_.])(bot|ci|automation|agent|actions|github-actions|dependabot|renovate|service-account|workflow|copilot|auto-release)(?:$|[-_.])/i

const WORKFLOW_BYPASS_INPUT_RE =
  /(?:skip|bypass|approve|override|force).*(?:acceptance|approval|skip|gate)|^(?:manual_skip|skip_acceptance|approve_skip|force_publish)$/i

function nonEmptyString(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  return trimmed.length > 0 ? trimmed : null
}

function normalizeIdString(value) {
  if (value === null || value === undefined) return null
  const trimmed = String(value).trim()
  return trimmed.length > 0 ? trimmed : null
}

function normalizeVersion(raw) {
  const s = nonEmptyString(raw)
  return s ? s.replace(/^v/, '') : null
}

function normalizeSha256(raw) {
  const s = nonEmptyString(raw)
  if (!s) return null
  const lower = s.toLowerCase()
  return SHA256_HEX_RE.test(lower) ? lower : null
}

function normalizeCommit(raw) {
  const s = nonEmptyString(raw)
  if (!s) return null
  const lower = s.toLowerCase()
  return COMMIT_SHA_RE.test(lower) ? lower : null
}

function computeApprovalRecordSha256(record) {
  const canonical = JSON.stringify({
    schemaVersion: record.schemaVersion,
    kind: record.kind,
    decision: record.decision,
    decisionLabel: record.decisionLabel,
    environment: record.environment,
    approver: record.approver,
    approverId: record.approverId,
    selfApproved: record.selfApproved,
    approvedAt: record.approvedAt,
    comment: record.comment,
    candidate: record.candidate,
    metrics: record.metrics,
  })
  return createHash('sha256').update(canonical, 'utf8').digest('hex')
}

export function classifyApprovalActor(user) {
  if (!user || typeof user !== 'object') {
    return {
      isHuman: false,
      login: null,
      id: null,
      type: null,
      code: 'missing_approver_identity',
      reason: 'Deployment approval record is missing user identity.',
    }
  }

  const login = nonEmptyString(user.login)
  const type = nonEmptyString(user.type)
  const id = user.id ?? null

  if (!login) {
    return {
      isHuman: false,
      login: null,
      id,
      type,
      code: 'missing_approver_login',
      reason: 'Deployment approval user has an empty login.',
    }
  }

  if (type !== 'User') {
    return {
      isHuman: false,
      login,
      id,
      type,
      code: 'non_human_actor_type',
      reason: `Approver "${login}" has GitHub actor type "${type ?? 'unknown'}" (only human "User" accounts may approve).`,
    }
  }

  const lower = login.toLowerCase()
  if (/\[bot\]$/i.test(lower) || AUTOMATION_LOGIN_EXACT.has(lower) || AUTOMATION_LOGIN_TOKEN_RE.test(lower)) {
    return {
      isHuman: false,
      login,
      id,
      type,
      code: 'automation_or_agent_actor',
      reason: `Approver "${login}" matches a bot, CI, automation, or engineering agent identity and cannot approve release skip.`,
    }
  }

  return {
    isHuman: true,
    login,
    id,
    type,
    code: 'human_user',
    reason: `Verified human GitHub User "${login}".`,
  }
}

function recordMatchesEnvironment(record, expectedEnvironment) {
  if (!record || typeof record !== 'object') return false
  if (nonEmptyString(record.environment) === expectedEnvironment) return true
  if (Array.isArray(record.environments)) {
    return record.environments.some(env => nonEmptyString(env?.name) === expectedEnvironment)
  }
  return false
}

function detectWorkflowInputBypassAttempt(workflowInputs) {
  if (!workflowInputs || typeof workflowInputs !== 'object') return []
  const flagged = []
  for (const [key, rawValue] of Object.entries(workflowInputs)) {
    if (!WORKFLOW_BYPASS_INPUT_RE.test(key)) continue
    const truthy =
      rawValue === true ||
      rawValue === 1 ||
      (typeof rawValue === 'string' && /^(?:true|1|yes|skip|approve|manual_skip)$/i.test(rawValue.trim()))
    if (truthy) {
      flagged.push(key)
    }
  }
  return flagged
}

function verifyOptionalRecordCandidateBindings(record, manifest) {
  if (!record || !manifest) return []
  const mismatches = []
  const candidate = record.candidate && typeof record.candidate === 'object' ? record.candidate : {}

  const recTaskId = nonEmptyString(record.releaseTaskId ?? candidate.releaseTaskId)
  if (recTaskId && recTaskId !== manifest.releaseTaskId) {
    mismatches.push({
      code: 'stale_approval_task_id_mismatch',
      field: 'releaseTaskId',
      message: `Approval record releaseTaskId "${recTaskId}" does not match current candidate "${manifest.releaseTaskId}".`,
    })
  }

  const recCommit = normalizeCommit(record.commit ?? candidate.commit)
  if ((record.commit !== undefined || candidate.commit !== undefined) && recCommit !== manifest.commit) {
    mismatches.push({
      code: 'stale_approval_commit_mismatch',
      field: 'commit',
      message: `Approval record commit "${record.commit ?? candidate.commit}" does not match current candidate "${manifest.commit}".`,
    })
  }

  const recVersion = normalizeVersion(record.version ?? candidate.version)
  if ((record.version !== undefined || candidate.version !== undefined) && recVersion !== manifest.version) {
    mismatches.push({
      code: 'stale_approval_version_mismatch',
      field: 'version',
      message: `Approval record version "${record.version ?? candidate.version}" does not match current candidate "${manifest.version}".`,
    })
  }

  const recBuild = normalizeIdString(record.build ?? candidate.build)
  if ((record.build !== undefined || candidate.build !== undefined) && recBuild !== manifest.build) {
    mismatches.push({
      code: 'stale_approval_build_mismatch',
      field: 'build',
      message: `Approval record build "${record.build ?? candidate.build}" does not match current candidate "${manifest.build}".`,
    })
  }

  const recZipSha = normalizeSha256(record.zipSha256 ?? candidate.zipSha256)
  if ((record.zipSha256 !== undefined || candidate.zipSha256 !== undefined) && recZipSha !== manifest.zipSha256) {
    mismatches.push({
      code: 'stale_approval_zip_sha256_mismatch',
      field: 'zipSha256',
      message: `Approval record zipSha256 "${record.zipSha256 ?? candidate.zipSha256}" does not match current candidate "${manifest.zipSha256}".`,
    })
  }

  return mismatches
}

export function verifyDeploymentApprovalAudit({
  approvals = [],
  environment = HUMAN_SKIP_ENVIRONMENT,
  workflowRunId = null,
  manifest = null,
  triggeringActor = null,
  triggerContext = {},
} = {}) {
  const expectedEnv = nonEmptyString(environment) ?? HUMAN_SKIP_ENVIRONMENT
  const expectedRunId =
    normalizeIdString(workflowRunId) ?? normalizeIdString(manifest?.workflowRunId)
  const normalizedTriggerActor = nonEmptyString(triggeringActor)
  const list = Array.isArray(approvals) ? approvals : []

  const bypassInputs = detectWorkflowInputBypassAttempt(triggerContext?.workflowInputs)
  const matchingEnvRecords = list.filter(record => recordMatchesEnvironment(record, expectedEnv))

  if (matchingEnvRecords.length === 0) {
    const codes = []
    const reasons = []

    if (bypassInputs.length > 0) {
      codes.push('workflow_input_cannot_approve')
      reasons.push(
        `Workflow input(s) (${bypassInputs.join(', ')}) cannot substitute for an explicit human GitHub Environment approval in "${expectedEnv}".`,
      )
    }
    if (triggerContext?.isAutoRetry === true) {
      codes.push('auto_retry_cannot_approve')
      reasons.push(
        `Automatic workflow retry cannot substitute for an explicit human GitHub Environment approval in "${expectedEnv}".`,
      )
    }
    if (triggerContext?.manualWorkflowTrigger === true) {
      codes.push('manual_trigger_cannot_approve')
      reasons.push(
        `Manually starting the release workflow does not grant human-skip approval; an explicit deployment approval in "${expectedEnv}" is required.`,
      )
    }
    if (triggerContext?.waitTimedOut === true) {
      codes.push('wait_timeout_cannot_approve')
      reasons.push(
        `Acceptance wait timeout cannot auto-approve; an explicit human deployment approval in "${expectedEnv}" is required.`,
      )
    }

    if (codes.length === 0) {
      codes.push('missing_environment_approval')
      reasons.push(`No GitHub Environment deployment approval record found for "${expectedEnv}".`)
    }

    const hardReject =
      codes.includes('workflow_input_cannot_approve') || codes.includes('auto_retry_cannot_approve')

    return {
      ok: false,
      status: hardReject ? 'rejected' : 'waiting',
      environment: expectedEnv,
      approver: null,
      approverId: null,
      selfApproved: false,
      approvedAt: null,
      comment: null,
      codes,
      reasons,
    }
  }

  const latest = matchingEnvRecords[matchingEnvRecords.length - 1]
  const state = nonEmptyString(latest?.state)?.toLowerCase() ?? null

  if (state === 'rejected') {
    return {
      ok: false,
      status: 'rejected',
      environment: expectedEnv,
      approver: nonEmptyString(latest?.user?.login),
      approverId: latest?.user?.id ?? null,
      selfApproved: false,
      approvedAt: nonEmptyString(latest?.approvedAt ?? latest?.created_at ?? latest?.updated_at),
      comment: nonEmptyString(latest?.comment),
      codes: ['approval_rejected_by_reviewer'],
      reasons: [
        `Human reviewer "${nonEmptyString(latest?.user?.login) ?? 'unknown'}" rejected skip approval in "${expectedEnv}".`,
      ],
    }
  }

  if (state !== 'approved') {
    return {
      ok: false,
      status: 'rejected',
      environment: expectedEnv,
      approver: nonEmptyString(latest?.user?.login),
      approverId: latest?.user?.id ?? null,
      selfApproved: false,
      approvedAt: null,
      comment: nonEmptyString(latest?.comment),
      codes: ['approval_state_not_approved'],
      reasons: [`Expected deployment approval state "approved", got "${state ?? 'missing'}".`],
    }
  }

  const actorCheck = classifyApprovalActor(latest?.user)
  if (!actorCheck.isHuman) {
    return {
      ok: false,
      status: 'rejected',
      environment: expectedEnv,
      approver: actorCheck.login,
      approverId: actorCheck.id,
      selfApproved: false,
      approvedAt: null,
      comment: nonEmptyString(latest?.comment),
      codes: ['non_human_approver', actorCheck.code],
      reasons: [actorCheck.reason],
    }
  }

  const recordRunId = normalizeIdString(latest?.workflowRunId ?? latest?.workflow_run_id)
  if (recordRunId && expectedRunId && recordRunId !== expectedRunId) {
    return {
      ok: false,
      status: 'rejected',
      environment: expectedEnv,
      approver: actorCheck.login,
      approverId: actorCheck.id,
      selfApproved: false,
      approvedAt: null,
      comment: nonEmptyString(latest?.comment),
      codes: ['workflow_run_id_mismatch'],
      reasons: [
        `Approval record belongs to workflowRunId "${recordRunId}", which does not match current release run "${expectedRunId}".`,
      ],
    }
  }

  const candidateMismatches = verifyOptionalRecordCandidateBindings(latest, manifest)
  if (candidateMismatches.length > 0) {
    return {
      ok: false,
      status: 'rejected',
      environment: expectedEnv,
      approver: actorCheck.login,
      approverId: actorCheck.id,
      selfApproved: false,
      approvedAt: null,
      comment: nonEmptyString(latest?.comment),
      codes: candidateMismatches.map(m => m.code),
      reasons: candidateMismatches.map(m => m.message),
    }
  }

  const selfApproved = Boolean(
    normalizedTriggerActor &&
      actorCheck.login.toLowerCase() === normalizedTriggerActor.toLowerCase(),
  )

  return {
    ok: true,
    status: 'approved',
    environment: expectedEnv,
    approver: actorCheck.login,
    approverId: actorCheck.id,
    selfApproved,
    approvedAt: nonEmptyString(latest?.approvedAt ?? latest?.created_at ?? latest?.updated_at),
    comment: nonEmptyString(latest?.comment),
    codes: ['approved'],
    reasons: [
      selfApproved
        ? `Verified human self-approval by releaser "${actorCheck.login}" in "${expectedEnv}".`
        : `Verified human approval by "${actorCheck.login}" in "${expectedEnv}".`,
    ],
  }
}

function buildMetrics(evaluation, { manualSkipped = false } = {}) {
  const requiredCount = Number(evaluation?.entrySummary?.required ?? 15)
  const passedCount = Number(evaluation?.entrySummary?.passed ?? 0)
  const manualSkipCount = manualSkipped ? Math.max(0, requiredCount - passedCount) : 0
  return {
    requiredCount,
    passedCount,
    manualSkipCount,
    passedCountIncludesManualSkip: false,
  }
}

function extractCandidateBinding(manifest) {
  return {
    releaseTaskId: manifest.releaseTaskId,
    workflowRunId: String(manifest.workflowRunId),
    commit: manifest.commit,
    version: manifest.version,
    build: manifest.build,
    tag: manifest.tag,
    zipFilename: manifest.zipFilename,
    zipSha256: manifest.zipSha256,
    source: manifest.source,
  }
}

function collectConfirmedDefectsForCandidate({ manifest, evaluation, defectLedger = [], priorReports = [] }) {
  const combinedLedger = mergeDefectLedger(
    mergeDefectLedger(evaluation?.defectLedger ?? [], defectLedger),
    evaluation?.confirmedDefects ?? [],
  )

  const derivedFromPrior = []
  for (const r of Array.isArray(priorReports) ? priorReports : []) {
    if (normalizeSha256(r?.candidate?.zipSha256) === manifest.zipSha256) {
      const rec = createConfirmedDefectRecord({ manifest, report: r })
      if (rec) derivedFromPrior.push(rec)
    }
  }

  const finalLedger = mergeDefectLedger(combinedLedger, derivedFromPrior)
  const matchingDefects = finalLedger.filter(
    d => normalizeSha256(d?.zipSha256) === manifest.zipSha256,
  )

  const flaggedOnEvaluation =
    evaluation?.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE ||
    evaluation?.hasConfirmedFunctionalFailure === true ||
    Number(evaluation?.entrySummary?.functional_failure ?? 0) > 0

  return {
    hasDefect: flaggedOnEvaluation || matchingDefects.length > 0,
    defects: matchingDefects,
    defectLedger: finalLedger,
  }
}

export function evaluateHumanSkipApproval({
  manifest,
  evaluation,
  defectLedger = [],
  priorReports = [],
  approvals = [],
  environment = HUMAN_SKIP_ENVIRONMENT,
  workflowRunId = null,
  triggeringActor = null,
  workflowInputs = {},
  isAutoRetry = false,
  prGatePassed,
  l4GatePassed,
  packageVerificationPassed,
  approvedAt = null,
} = {}) {
  const expectedEnv = nonEmptyString(environment) ?? HUMAN_SKIP_ENVIRONMENT
  const manifestCheck = verifyCandidateManifestIntegrity(manifest)
  if (!manifestCheck.ok) {
    return {
      schemaVersion: 1,
      kind: 'github-release-human-skip-approval',
      status: RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH,
      decision: HUMAN_SKIP_DECISIONS.REJECTED,
      decisionLabel: HUMAN_SKIP_LABELS.REJECTED,
      exitCode: HUMAN_SKIP_EXIT_CODES.REJECTED,
      canPublish: false,
      requiresApproval: false,
      approvalBypassed: false,
      manualSkipAllowed: false,
      hasConfirmedFunctionalFailure: false,
      environment: expectedEnv,
      approver: null,
      approverId: null,
      selfApproved: false,
      approvedAt: null,
      comment: null,
      candidate: null,
      metrics: buildMetrics(evaluation, { manualSkipped: false }),
      codes: ['invalid_candidate_manifest'],
      reasons: manifestCheck.problems,
      approvalSha256: null,
    }
  }

  const candidate = extractCandidateBinding(manifest)
  const expectedRunId = normalizeIdString(manifest.workflowRunId)
  const effectiveRunId = normalizeIdString(workflowRunId) ?? expectedRunId

  // 1. Mandatory prerequisites (L1-L3, core P0 L4, formal package check) are NEVER skippable.
  const effectivePrPassed = prGatePassed ?? manifest.prGatePassed
  const effectiveL4Passed = l4GatePassed ?? manifest.l4GatePassed
  const effectivePkgPassed = packageVerificationPassed ?? manifest.packageVerificationPassed
  if (
    !effectivePrPassed ||
    !effectiveL4Passed ||
    !effectivePkgPassed ||
    evaluation?.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_PREREQUISITE_FAILED
  ) {
    const reasons = []
    if (!effectivePrPassed) reasons.push('Mandatory full L1-L3 + Node gate did not pass (never skippable).')
    if (!effectiveL4Passed) reasons.push('Mandatory core P0 L4 UI automation gate did not pass (never skippable).')
    if (!effectivePkgPassed) reasons.push('Mandatory formal release package verification did not pass (never skippable).')
    if (reasons.length === 0) {
      reasons.push('Prerequisite release gates did not pass (never skippable by human approval).')
    }
    return {
      schemaVersion: 1,
      kind: 'github-release-human-skip-approval',
      status: RELEASE_ACCEPTANCE_STATUSES.REJECTED_PREREQUISITE_FAILED,
      decision: HUMAN_SKIP_DECISIONS.REJECTED,
      decisionLabel: HUMAN_SKIP_LABELS.REJECTED,
      exitCode: HUMAN_SKIP_EXIT_CODES.REJECTED,
      canPublish: false,
      requiresApproval: false,
      approvalBypassed: false,
      manualSkipAllowed: false,
      hasConfirmedFunctionalFailure: false,
      environment: expectedEnv,
      approver: null,
      approverId: null,
      selfApproved: false,
      approvedAt: null,
      comment: null,
      candidate,
      metrics: buildMetrics(evaluation, { manualSkipped: false }),
      codes: ['prerequisite_gate_failed'],
      reasons,
      approvalSha256: null,
    }
  }

  // 2. Confirmed functional failure for this candidate ZIP ALWAYS blocks release —
  // deleting reports, rerunning, or submitting human approval can NEVER override it.
  const defectScan = collectConfirmedDefectsForCandidate({
    manifest,
    evaluation,
    defectLedger,
    priorReports,
  })
  if (defectScan.hasDefect) {
    const defectDetails = defectScan.defects.flatMap(d =>
      (d.failedEntries ?? []).map(f => `${f.entryKey}: ${f.reason}`),
    )
    return {
      schemaVersion: 1,
      kind: 'github-release-human-skip-approval',
      status: RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE,
      decision: HUMAN_SKIP_DECISIONS.REJECTED,
      decisionLabel: HUMAN_SKIP_LABELS.REJECTED,
      exitCode: HUMAN_SKIP_EXIT_CODES.REJECTED,
      canPublish: false,
      requiresApproval: false,
      approvalBypassed: false,
      manualSkipAllowed: false,
      hasConfirmedFunctionalFailure: true,
      confirmedDefects: defectScan.defects,
      defectLedger: defectScan.defectLedger,
      environment: expectedEnv,
      approver: null,
      approverId: null,
      selfApproved: false,
      approvedAt: null,
      comment: null,
      candidate,
      metrics: buildMetrics(evaluation, { manualSkipped: false }),
      codes: ['confirmed_functional_failure_blocks_skip'],
      reasons: [
        `Confirmed functional failure recorded for candidate ZIP ${manifest.zipSha256}; human-skip approval cannot override confirmed defects.`,
        ...defectDetails,
      ],
      approvalSha256: null,
    }
  }

  if (effectiveRunId !== expectedRunId) {
    return {
      schemaVersion: 1,
      kind: 'github-release-human-skip-approval',
      status: RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH,
      decision: HUMAN_SKIP_DECISIONS.REJECTED,
      decisionLabel: HUMAN_SKIP_LABELS.REJECTED,
      exitCode: HUMAN_SKIP_EXIT_CODES.REJECTED,
      canPublish: false,
      requiresApproval: false,
      approvalBypassed: false,
      manualSkipAllowed: false,
      hasConfirmedFunctionalFailure: false,
      environment: expectedEnv,
      approver: null,
      approverId: null,
      selfApproved: false,
      approvedAt: null,
      comment: null,
      candidate,
      metrics: buildMetrics(evaluation, { manualSkipped: false }),
      codes: ['workflow_run_id_mismatch'],
      reasons: [
        `Current workflowRunId "${effectiveRunId}" does not match candidate manifest workflowRunId "${expectedRunId}".`,
      ],
      approvalSha256: null,
    }
  }

  // 3. Matched, fully passed real-agent acceptance bypasses approval cleanly!
  if (
    evaluation?.status === RELEASE_ACCEPTANCE_STATUSES.ACCEPTED &&
    evaluation?.canPublish === true &&
    evaluation?.hasConfirmedFunctionalFailure !== true
  ) {
    return {
      schemaVersion: 1,
      kind: 'github-release-human-skip-approval',
      status: RELEASE_ACCEPTANCE_STATUSES.ACCEPTED,
      decision: HUMAN_SKIP_DECISIONS.ACCEPTED,
      decisionLabel: HUMAN_SKIP_LABELS.ACCEPTED,
      exitCode: HUMAN_SKIP_EXIT_CODES.APPROVED,
      canPublish: true,
      requiresApproval: false,
      approvalBypassed: true,
      manualSkipAllowed: false,
      hasConfirmedFunctionalFailure: false,
      environment: expectedEnv,
      approver: null,
      approverId: null,
      selfApproved: false,
      approvedAt: null,
      comment: null,
      candidate,
      metrics: buildMetrics(evaluation, { manualSkipped: false }),
      codes: ['acceptance_passed_no_approval_needed'],
      reasons: [
        'Matching real-agent acceptance passed all required entries; release proceeds automatically without human-skip approval.',
      ],
      approvalSha256: null,
    }
  }

  // 4. Only waiting_for_acceptance (not_run / missing / timeout / environment_blocked) with manualSkipEligible=true is eligible!
  if (
    !evaluation ||
    evaluation.status !== RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE ||
    evaluation.manualSkipEligible !== true
  ) {
    return {
      schemaVersion: 1,
      kind: 'github-release-human-skip-approval',
      status: evaluation?.status ?? RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH,
      decision: HUMAN_SKIP_DECISIONS.REJECTED,
      decisionLabel: HUMAN_SKIP_LABELS.REJECTED,
      exitCode: HUMAN_SKIP_EXIT_CODES.REJECTED,
      canPublish: false,
      requiresApproval: false,
      approvalBypassed: false,
      manualSkipAllowed: false,
      hasConfirmedFunctionalFailure: false,
      environment: expectedEnv,
      approver: null,
      approverId: null,
      selfApproved: false,
      approvedAt: null,
      comment: null,
      candidate,
      metrics: buildMetrics(evaluation, { manualSkipped: false }),
      codes: ['evaluation_not_eligible_for_manual_skip'],
      reasons: [
        `Acceptance evaluation status "${evaluation?.status ?? 'missing'}" (manualSkipEligible=${Boolean(evaluation?.manualSkipEligible)}) is not eligible for human-skip approval.`,
      ],
      approvalSha256: null,
    }
  }

  const audit = verifyDeploymentApprovalAudit({
    approvals,
    environment: expectedEnv,
    workflowRunId: effectiveRunId,
    manifest,
    triggeringActor,
    triggerContext: {
      workflowInputs,
      isAutoRetry,
      waitTimedOut: Boolean(evaluation?.timedOut),
    },
  })

  if (!audit.ok) {
    const isWaiting = audit.status === 'waiting'
    return {
      schemaVersion: 1,
      kind: 'github-release-human-skip-approval',
      status: isWaiting
        ? RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE
        : RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH,
      decision: isWaiting ? HUMAN_SKIP_DECISIONS.WAITING : HUMAN_SKIP_DECISIONS.REJECTED,
      decisionLabel: isWaiting ? HUMAN_SKIP_LABELS.WAITING : HUMAN_SKIP_LABELS.REJECTED,
      exitCode: isWaiting ? HUMAN_SKIP_EXIT_CODES.WAITING : HUMAN_SKIP_EXIT_CODES.REJECTED,
      canPublish: false,
      requiresApproval: isWaiting,
      approvalBypassed: false,
      manualSkipAllowed: isWaiting,
      hasConfirmedFunctionalFailure: false,
      environment: expectedEnv,
      approver: audit.approver,
      approverId: audit.approverId,
      selfApproved: false,
      approvedAt: audit.approvedAt,
      comment: audit.comment,
      candidate,
      metrics: buildMetrics(evaluation, { manualSkipped: false }),
      codes: audit.codes,
      reasons: audit.reasons,
      approvalSha256: null,
    }
  }

  const metrics = buildMetrics(evaluation, { manualSkipped: true })
  const baseRecord = {
    schemaVersion: 1,
    kind: 'github-release-human-skip-approval',
    status: HUMAN_SKIP_DECISIONS.MANUAL_SKIP,
    decision: HUMAN_SKIP_DECISIONS.MANUAL_SKIP,
    decisionLabel: HUMAN_SKIP_LABELS.MANUAL_SKIP,
    exitCode: HUMAN_SKIP_EXIT_CODES.APPROVED,
    canPublish: true,
    requiresApproval: false,
    approvalBypassed: false,
    manualSkipAllowed: true,
    hasConfirmedFunctionalFailure: false,
    environment: expectedEnv,
    approver: audit.approver,
    approverId: audit.approverId,
    selfApproved: audit.selfApproved,
    approvedAt: nonEmptyString(approvedAt) ?? audit.approvedAt ?? new Date().toISOString(),
    comment: audit.comment,
    waitReason: evaluation?.waitReason ?? null,
    candidate,
    metrics,
    codes: ['manual_skip_approved'],
    reasons: [
      ...audit.reasons,
      `Recorded as ${HUMAN_SKIP_LABELS.MANUAL_SKIP} (manual_skip) for ${candidate.releaseTaskId} / ${candidate.zipSha256}; passedCount remains ${metrics.passedCount}/${metrics.requiredCount} (${metrics.manualSkipCount} skipped).`,
    ],
  }

  return {
    ...baseRecord,
    approvalSha256: computeApprovalRecordSha256(baseRecord),
  }
}

export function verifyHumanSkipApprovalRecord({
  approval,
  manifest,
  evaluation = null,
  defectLedger = [],
  priorReports = [],
  environment = HUMAN_SKIP_ENVIRONMENT,
} = {}) {
  const problems = []
  const expectedEnv = nonEmptyString(environment) ?? HUMAN_SKIP_ENVIRONMENT

  const manifestCheck = verifyCandidateManifestIntegrity(manifest)
  if (!manifestCheck.ok) {
    return {
      ok: false,
      problems: manifestCheck.problems,
      codes: ['invalid_candidate_manifest'],
    }
  }

  if (!approval || typeof approval !== 'object') {
    return {
      ok: false,
      problems: ['Human-skip approval record is missing or not an object.'],
      codes: ['missing_approval_record'],
    }
  }

  if (approval.kind !== 'github-release-human-skip-approval') {
    problems.push(`Unexpected approval record kind "${approval.kind}".`)
  }
  if (approval.decision !== HUMAN_SKIP_DECISIONS.MANUAL_SKIP || approval.canPublish !== true) {
    problems.push(
      `Approval record does not authorize manual_skip (decision=${approval.decision}, canPublish=${Boolean(approval.canPublish)}).`,
    )
  }
  if (approval.decisionLabel !== HUMAN_SKIP_LABELS.MANUAL_SKIP) {
    problems.push(
      `Approval record decisionLabel must be "${HUMAN_SKIP_LABELS.MANUAL_SKIP}" (got "${approval.decisionLabel}").`,
    )
  }
  if (nonEmptyString(approval.environment) !== expectedEnv) {
    problems.push(
      `Approval record environment "${approval.environment}" does not match required "${expectedEnv}".`,
    )
  }

  // Re-verify integrity hash before trusting any fields.
  const expectedHash = computeApprovalRecordSha256(approval)
  if (!approval.approvalSha256 || String(approval.approvalSha256).toLowerCase() !== expectedHash) {
    problems.push(
      `Approval record integrity hash mismatch (expected ${expectedHash}, actual ${approval.approvalSha256 ?? 'missing'}).`,
    )
  }

  // Re-verify human actor separation on stored record.
  const actorCheck = classifyApprovalActor({
    login: approval.approver,
    id: approval.approverId,
    type: 'User',
  })
  if (!actorCheck.isHuman) {
    problems.push(actorCheck.reason)
  }

  // Re-verify strict candidate binding across task, run, commit, version, build, and ZIP SHA-256.
  const cand = approval.candidate ?? {}
  if (nonEmptyString(cand.releaseTaskId) !== manifest.releaseTaskId) {
    problems.push(
      `Approval releaseTaskId "${cand.releaseTaskId ?? 'missing'}" does not match candidate "${manifest.releaseTaskId}".`,
    )
  }
  if (normalizeIdString(cand.workflowRunId) !== normalizeIdString(manifest.workflowRunId)) {
    problems.push(
      `Approval workflowRunId "${cand.workflowRunId ?? 'missing'}" does not match candidate "${manifest.workflowRunId}".`,
    )
  }
  if (normalizeCommit(cand.commit) !== manifest.commit) {
    problems.push(
      `Approval commit "${cand.commit ?? 'missing'}" does not match candidate "${manifest.commit}".`,
    )
  }
  if (normalizeVersion(cand.version) !== manifest.version) {
    problems.push(
      `Approval version "${cand.version ?? 'missing'}" does not match candidate "${manifest.version}".`,
    )
  }
  if (normalizeIdString(cand.build) !== normalizeIdString(manifest.build)) {
    problems.push(
      `Approval build "${cand.build ?? 'missing'}" does not match candidate "${manifest.build}".`,
    )
  }
  if (normalizeSha256(cand.zipSha256) !== manifest.zipSha256) {
    problems.push(
      `Approval zipSha256 "${cand.zipSha256 ?? 'missing'}" does not match candidate "${manifest.zipSha256}".`,
    )
  }

  // Non-skippable prerequisites check.
  if (!manifest.prGatePassed || !manifest.l4GatePassed || !manifest.packageVerificationPassed) {
    problems.push('Mandatory prerequisite gates (L1-L3, L4 P0, formal package check) must all pass.')
  }

  // Re-verify confirmed functional failure ledger — can NEVER be overridden!
  const defectScan = collectConfirmedDefectsForCandidate({
    manifest,
    evaluation,
    defectLedger,
    priorReports,
  })
  if (defectScan.hasDefect) {
    problems.push(
      `Confirmed functional failure recorded for candidate ZIP ${manifest.zipSha256}; approval record is invalidated.`,
    )
  }

  // Re-verify passedCount is not inflated by manual_skip.
  const metrics = approval.metrics ?? {}
  if (metrics.passedCountIncludesManualSkip !== false) {
    problems.push('Approval record must declare passedCountIncludesManualSkip=false.')
  }
  if (evaluation?.entrySummary) {
    const expectedPassed = Number(evaluation.entrySummary.passed ?? 0)
    const expectedRequired = Number(evaluation.entrySummary.required ?? 15)
    const expectedSkipped = Math.max(0, expectedRequired - expectedPassed)
    if (Number(metrics.passedCount) !== expectedPassed) {
      problems.push(
        `Approval record passedCount (${metrics.passedCount}) does not match real passed entry count (${expectedPassed}); manual_skip must never inflate pass counts.`,
      )
    }
    if (Number(metrics.manualSkipCount) !== expectedSkipped) {
      problems.push(
        `Approval record manualSkipCount (${metrics.manualSkipCount}) does not match skipped entry count (${expectedSkipped}).`,
      )
    }
  }

  return {
    ok: problems.length === 0,
    problems,
    codes: problems.length === 0 ? ['valid_human_skip_approval'] : ['invalid_human_skip_approval'],
  }
}

function requireCliValue(argv, idx, flag) {
  if (idx >= argv.length || argv[idx] === undefined || argv[idx].startsWith('--')) {
    throw new Error(`Missing value for ${flag}`)
  }
  return argv[idx]
}

async function readOptionalJsonFile(filePath, fallback = null) {
  if (!filePath) return fallback
  try {
    return JSON.parse(await readFile(resolve(filePath), 'utf8'))
  } catch {
    return fallback
  }
}

async function writeJsonFile(filePath, data) {
  if (!filePath) return
  const abs = resolve(filePath)
  await mkdir(dirname(abs), { recursive: true })
  await writeFile(abs, JSON.stringify(data, null, 2) + '\n', 'utf8')
}

function writeGithubOutput(pairs) {
  if (!process.env.GITHUB_OUTPUT) return
  const lines = Object.entries(pairs).map(([k, v]) => `${k}=${v ?? ''}`)
  appendFileSync(process.env.GITHUB_OUTPUT, lines.join('\n') + '\n', 'utf8')
}

function appendGithubSummary(lines) {
  if (!process.env.GITHUB_STEP_SUMMARY) return
  appendFileSync(process.env.GITHUB_STEP_SUMMARY, lines.join('\n') + '\n', 'utf8')
}

function fetchWorkflowRunApprovalsViaGh({ runId, repo = null, ghBin = 'gh' }) {
  if (!runId) {
    throw new Error('Cannot fetch GitHub deployment approvals without a workflow run ID.')
  }
  const targetRepo = repo ?? process.env.GITHUB_REPOSITORY ?? null
  const apiPath = targetRepo
    ? `repos/${targetRepo}/actions/runs/${runId}/approvals`
    : `repos/{owner}/{repo}/actions/runs/${runId}/approvals`
  const res = spawnSync(ghBin, ['api', '--paginate', apiPath], { encoding: 'utf8' })
  if (res.status !== 0) {
    throw new Error(
      `Failed to fetch GitHub workflow run approvals via gh api (${res.status}): ${(res.stderr || res.stdout || '').trim()}`,
    )
  }
  const stdout = (res.stdout || '').trim()
  if (!stdout) return []
  const parsed = JSON.parse(stdout)
  return Array.isArray(parsed) ? parsed : []
}

function fetchIssueCommentsViaGh({ issueNumber, repo = null, ghBin = 'gh' }) {
  if (!issueNumber) return []
  const targetRepo = repo ?? process.env.GITHUB_REPOSITORY ?? null
  const apiPath = targetRepo
    ? `repos/${targetRepo}/issues/${issueNumber}/comments`
    : `repos/{owner}/{repo}/issues/${issueNumber}/comments`
  const res = spawnSync(ghBin, ['api', '--paginate', apiPath], { encoding: 'utf8' })
  if (res.status !== 0) {
    throw new Error(
      `Failed to fetch handoff issue #${issueNumber} comments via gh api (${res.status}): ${(res.stderr || res.stdout || '').trim()}`,
    )
  }
  const stdout = (res.stdout || '').trim()
  if (!stdout) return []
  const parsed = JSON.parse(stdout)
  return Array.isArray(parsed) ? parsed : []
}

function printCliHelp() {
  process.stdout.write(`Usage: node scripts/testing/human-skip-approval.mjs <subcommand> [options]

Subcommands:
  verify         Verify a human GitHub Environment deployment approval for skipping local real-agent acceptance
  env-config     Print the declarative GitHub Environment specification (${HUMAN_SKIP_ENVIRONMENT})
`)
}

async function runCli(argv) {
  const [subcommand, ...rest] = argv
  if (!subcommand || subcommand === '-h' || subcommand === '--help') {
    printCliHelp()
    return 0
  }

  if (subcommand === 'env-config') {
    process.stdout.write(JSON.stringify(REQUIRED_GITHUB_ENVIRONMENT_CONFIG, null, 2) + '\n')
    return 0
  }

  if (subcommand === 'verify') {
    const opts = {
      manifestPath: null,
      evaluationPath: null,
      defectLedgerPath: null,
      priorReportPaths: [],
      approvalsJsonPath: null,
      environment: HUMAN_SKIP_ENVIRONMENT,
      runId: process.env.GITHUB_RUN_ID ?? null,
      repo: process.env.GITHUB_REPOSITORY ?? null,
      triggeringActor: process.env.GITHUB_TRIGGERING_ACTOR ?? process.env.GITHUB_ACTOR ?? null,
      issueNumber: null,
      out: null,
    }

    for (let i = 0; i < rest.length; i += 1) {
      const arg = rest[i]
      switch (arg) {
        case '--manifest':
          opts.manifestPath = requireCliValue(rest, ++i, '--manifest')
          break
        case '--evaluation':
          opts.evaluationPath = requireCliValue(rest, ++i, '--evaluation')
          break
        case '--defect-ledger':
          opts.defectLedgerPath = requireCliValue(rest, ++i, '--defect-ledger')
          break
        case '--prior-report':
          opts.priorReportPaths.push(requireCliValue(rest, ++i, '--prior-report'))
          break
        case '--approvals-json':
          opts.approvalsJsonPath = requireCliValue(rest, ++i, '--approvals-json')
          break
        case '--environment':
          opts.environment = requireCliValue(rest, ++i, '--environment')
          break
        case '--run-id':
          opts.runId = requireCliValue(rest, ++i, '--run-id')
          break
        case '--repo':
          opts.repo = requireCliValue(rest, ++i, '--repo')
          break
        case '--triggering-actor':
          opts.triggeringActor = requireCliValue(rest, ++i, '--triggering-actor')
          break
        case '--issue':
          opts.issueNumber = Number.parseInt(requireCliValue(rest, ++i, '--issue'), 10)
          break
        case '--out':
          opts.out = requireCliValue(rest, ++i, '--out')
          break
        default:
          throw new Error(`Unknown verify option: ${arg}`)
      }
    }

    if (!opts.manifestPath || !opts.evaluationPath) {
      throw new Error('verify requires --manifest <path> and --evaluation <path>.')
    }

    const manifest = JSON.parse(await readFile(resolve(opts.manifestPath), 'utf8'))
    const evaluation = JSON.parse(await readFile(resolve(opts.evaluationPath), 'utf8'))
    let defectLedger = await readOptionalJsonFile(opts.defectLedgerPath, [])
    const priorReports = []
    for (const p of opts.priorReportPaths) {
      const parsed = await readOptionalJsonFile(p, null)
      if (parsed) priorReports.push(parsed)
    }

    // Re-check live handoff issue comments for any late confirmed functional failure.
    const effectiveIssue =
      Number.isInteger(opts.issueNumber) && opts.issueNumber > 0
        ? opts.issueNumber
        : manifest.handoffIssueNumber
    if (!opts.approvalsJsonPath && effectiveIssue) {
      const comments = fetchIssueCommentsViaGh({
        issueNumber: effectiveIssue,
        repo: opts.repo ?? manifest.repository,
      })
      const extracted = extractHandoffRecordsFromComments(comments)
      defectLedger = mergeDefectLedger(defectLedger, extracted.defectRecords)
      priorReports.push(...extracted.reports)
    }

    const effectiveRunId = opts.runId ?? manifest.workflowRunId
    const approvals = opts.approvalsJsonPath
      ? await readOptionalJsonFile(opts.approvalsJsonPath, [])
      : fetchWorkflowRunApprovalsViaGh({
          runId: effectiveRunId,
          repo: opts.repo ?? manifest.repository,
        })

    const verdict = evaluateHumanSkipApproval({
      manifest,
      evaluation,
      defectLedger,
      priorReports,
      approvals,
      environment: opts.environment,
      workflowRunId: effectiveRunId,
      triggeringActor: opts.triggeringActor,
    })

    await writeJsonFile(opts.out, verdict)

    writeGithubOutput({
      decision: verdict.decision,
      decision_label: verdict.decisionLabel,
      can_publish: verdict.canPublish ? 'true' : 'false',
      approver: verdict.approver ?? '',
      self_approved: verdict.selfApproved ? 'true' : 'false',
      approval_sha256: verdict.approvalSha256 ?? '',
      passed_count: String(verdict.metrics?.passedCount ?? 0),
      manual_skip_count: String(verdict.metrics?.manualSkipCount ?? 0),
      has_confirmed_functional_failure: verdict.hasConfirmedFunctionalFailure ? 'true' : 'false',
    })

    appendGithubSummary([
      '## GitHub Release Human-Skip Approval Audit',
      '',
      `- **Decision**: \`${verdict.decision}\` (**${verdict.decisionLabel}**)`,
      `- **canPublish**: \`${verdict.canPublish}\``,
      `- **Environment**: \`${verdict.environment}\``,
      `- **Approver**: \`${verdict.approver ?? 'none'}\`${verdict.selfApproved ? ' (releaser self-approval)' : ''}`,
      `- **Release Task**: \`${manifest.releaseTaskId}\``,
      `- **Candidate**: \`${manifest.version}\` (build \`${manifest.build}\`), commit \`${manifest.commit}\`, ZIP SHA-256 \`${manifest.zipSha256}\``,
      `- **Acceptance Metrics**: passed=\`${verdict.metrics?.passedCount ?? 0}/${verdict.metrics?.requiredCount ?? 15}\`, manual_skip=\`${verdict.metrics?.manualSkipCount ?? 0}\` (人工跳过不计入测试通过数)`,
      ...(verdict.reasons ?? []).map(r => `- ${r}`),
    ])

    process.stdout.write(JSON.stringify(verdict, null, 2) + '\n')
    return verdict.exitCode
  }

  throw new Error(`Unknown subcommand: ${subcommand}`)
}

const isMain = process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)
if (isMain) {
  runCli(process.argv.slice(2))
    .then(code => {
      process.exitCode = code
    })
    .catch(error => {
      process.stderr.write(`Error: ${error.message}\n`)
      process.exitCode = HUMAN_SKIP_EXIT_CODES.INVALID_USAGE
    })
}
