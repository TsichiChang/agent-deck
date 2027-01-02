#!/usr/bin/env node
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { appendFileSync, createReadStream } from 'node:fs'
import { mkdir, readFile, writeFile } from 'node:fs/promises'
import { basename, dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { sanitizeAcceptanceReport } from './real-acceptance-runner.mjs'
import { sanitizeReport } from './sanitize.mjs'

export const RELEASE_ACCEPTANCE_STATUSES = Object.freeze({
  ACCEPTED: 'accepted',
  WAITING_FOR_ACCEPTANCE: 'waiting_for_acceptance',
  REJECTED_FUNCTIONAL_FAILURE: 'rejected_functional_failure',
  REJECTED_MISMATCH: 'rejected_mismatch',
  REJECTED_PREREQUISITE_FAILED: 'rejected_prerequisite_failed',
})

export const RELEASE_ACCEPTANCE_EXIT_CODES = Object.freeze({
  ACCEPTED: 0,
  REJECTED: 1,
  INVALID_USAGE: 2,
  WAITING: 3,
})

export const REPORT_BEGIN_MARKER = '<!-- AGENTDECK_ACCEPTANCE_REPORT_BEGIN -->'
export const REPORT_END_MARKER = '<!-- AGENTDECK_ACCEPTANCE_REPORT_END -->'
export const DEFECT_LEDGER_BEGIN_MARKER = '<!-- AGENTDECK_CONFIRMED_DEFECT_BEGIN -->'
export const DEFECT_LEDGER_END_MARKER = '<!-- AGENTDECK_CONFIRMED_DEFECT_END -->'

const SHA256_HEX_RE = /^[0-9a-f]{64}$/
const SEMVER_RE = /^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$/
const COMMIT_SHA_RE = /^[0-9a-f]{7,40}$/

function nonEmptyString(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  return trimmed.length > 0 ? trimmed : null
}

function normalizeVersion(raw) {
  const s = nonEmptyString(raw)
  if (!s) return null
  return s.replace(/^v/, '')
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

function canonicalManifestPayload(manifest) {
  return {
    schemaVersion: manifest.schemaVersion,
    kind: manifest.kind,
    releaseTaskId: manifest.releaseTaskId,
    workflowRunId: manifest.workflowRunId,
    workflowRunAttempt: manifest.workflowRunAttempt,
    repository: manifest.repository,
    commit: manifest.commit,
    version: manifest.version,
    build: manifest.build,
    tag: manifest.tag,
    zipFilename: manifest.zipFilename,
    zipSha256: manifest.zipSha256,
    artifactName: manifest.artifactName,
    source: manifest.source,
    bundledNodeVersion: manifest.bundledNodeVersion,
    handoffIssueNumber: manifest.handoffIssueNumber,
    prGatePassed: manifest.prGatePassed,
    l4GatePassed: manifest.l4GatePassed,
    packageVerificationPassed: manifest.packageVerificationPassed,
    dryRun: manifest.dryRun,
    createdAt: manifest.createdAt,
  }
}

function computeCanonicalManifestSha256(manifest) {
  const canonical = JSON.stringify(canonicalManifestPayload(manifest))
  return createHash('sha256').update(canonical, 'utf8').digest('hex')
}

export async function computeFileSha256(filePath) {
  const hash = createHash('sha256')
  await new Promise((resolvePromise, rejectPromise) => {
    const stream = createReadStream(filePath)
    stream.on('data', chunk => hash.update(chunk))
    stream.on('error', rejectPromise)
    stream.on('end', resolvePromise)
  })
  return hash.digest('hex')
}

export function createCandidateManifest(input = {}) {
  const version = normalizeVersion(input.version)
  if (!version || !SEMVER_RE.test(version)) {
    throw new Error(`Invalid candidate SemVer version: ${input.version}`)
  }

  const build = nonEmptyString(String(input.build ?? ''))
  if (!build) {
    throw new Error('Candidate manifest requires a non-empty build number.')
  }

  const commit = normalizeCommit(input.commit)
  if (!commit) {
    throw new Error(`Invalid candidate commit SHA: ${input.commit}`)
  }

  const zipSha256 = normalizeSha256(input.zipSha256)
  if (!zipSha256) {
    throw new Error(`Invalid candidate ZIP SHA-256 digest: ${input.zipSha256}`)
  }

  const workflowRunId = nonEmptyString(String(input.workflowRunId ?? ''))
  if (!workflowRunId) {
    throw new Error('Candidate manifest requires a non-empty workflowRunId.')
  }

  const workflowRunAttempt = nonEmptyString(String(input.workflowRunAttempt ?? '1')) ?? '1'
  const releaseTaskId =
    nonEmptyString(input.releaseTaskId) ??
    `release-v${version}-run-${workflowRunId}-attempt-${workflowRunAttempt}`
  const tag = nonEmptyString(input.tag) ?? `v${version}`
  const zipFilename = nonEmptyString(input.zipFilename) ?? `AgentDeck-${tag}-macos-arm64.zip`
  const artifactName = nonEmptyString(input.artifactName) ?? `release-candidate-${releaseTaskId}`
  const source = nonEmptyString(input.source) ?? `github-actions-run:${workflowRunId}`
  const repository = nonEmptyString(input.repository) ?? null
  const bundledNodeVersion = nonEmptyString(input.bundledNodeVersion) ?? null
  const handoffIssueNumber =
    input.handoffIssueNumber !== undefined && input.handoffIssueNumber !== null && String(input.handoffIssueNumber).trim() !== ''
      ? Number.parseInt(String(input.handoffIssueNumber), 10)
      : null

  const base = {
    schemaVersion: 1,
    kind: 'github-release-candidate-manifest',
    releaseTaskId,
    workflowRunId,
    workflowRunAttempt,
    repository,
    commit,
    version,
    build,
    tag,
    zipFilename,
    zipSha256,
    artifactName,
    source,
    bundledNodeVersion,
    handoffIssueNumber: Number.isInteger(handoffIssueNumber) && handoffIssueNumber > 0 ? handoffIssueNumber : null,
    prGatePassed: input.prGatePassed !== false,
    l4GatePassed: input.l4GatePassed !== false,
    packageVerificationPassed: input.packageVerificationPassed !== false,
    dryRun: Boolean(input.dryRun),
    createdAt: nonEmptyString(input.createdAt) ?? new Date().toISOString(),
  }

  return {
    ...base,
    manifestSha256: computeCanonicalManifestSha256(base),
  }
}

export function verifyCandidateManifestIntegrity(manifest) {
  const problems = []
  if (!manifest || typeof manifest !== 'object') {
    return { ok: false, problems: ['Manifest must be a non-null object.'] }
  }
  if (manifest.kind !== 'github-release-candidate-manifest') {
    problems.push(`Unexpected manifest kind: ${manifest.kind}`)
  }
  if (!nonEmptyString(manifest.releaseTaskId)) {
    problems.push('Manifest is missing releaseTaskId.')
  }
  if (!nonEmptyString(String(manifest.workflowRunId ?? ''))) {
    problems.push('Manifest is missing workflowRunId.')
  }
  if (!normalizeCommit(manifest.commit)) {
    problems.push('Manifest has invalid commit SHA.')
  }
  const version = normalizeVersion(manifest.version)
  if (!version || !SEMVER_RE.test(version)) {
    problems.push('Manifest has invalid SemVer version.')
  }
  if (!nonEmptyString(String(manifest.build ?? ''))) {
    problems.push('Manifest is missing build number.')
  }
  if (!normalizeSha256(manifest.zipSha256)) {
    problems.push('Manifest has invalid zipSha256 digest.')
  }
  if (!nonEmptyString(manifest.source)) {
    problems.push('Manifest is missing source.')
  }
  if (!nonEmptyString(manifest.artifactName)) {
    problems.push('Manifest is missing artifactName.')
  }

  if (manifest.manifestSha256) {
    const expected = computeCanonicalManifestSha256(manifest)
    if (String(manifest.manifestSha256).toLowerCase() !== expected) {
      problems.push(`Manifest integrity hash mismatch (expected ${expected}, actual ${manifest.manifestSha256}).`)
    }
  } else {
    problems.push('Manifest is missing manifestSha256 integrity hash.')
  }

  return {
    ok: problems.length === 0,
    problems,
  }
}

function reportHasConfirmedFunctionalFailure(report) {
  if (!report || typeof report !== 'object') return false
  if (report.overallStatus === 'functional_failure') return true
  if (Array.isArray(report.entries) && report.entries.some(e => e?.status === 'functional_failure')) {
    return true
  }
  if (Array.isArray(report.buckets?.functional_failure) && report.buckets.functional_failure.length > 0) {
    return true
  }
  if (Array.isArray(report.items) && report.items.some(i => i?.status === 'functional_failure')) {
    return true
  }
  if (report.multiAgentConcurrency?.status === 'functional_failure') return true
  return false
}

function extractFailedEntriesFromReport(report) {
  const failed = []
  if (Array.isArray(report?.entries)) {
    for (const e of report.entries) {
      if (e?.status === 'functional_failure') {
        failed.push({
          entryKey: e.entryKey ?? `${e.harness ?? 'unknown'}:${e.entryId ?? 'unknown'}`,
          reason: e.reason ?? 'Confirmed functional failure.',
        })
      }
    }
  }
  if (failed.length === 0 && Array.isArray(report?.items)) {
    for (const i of report.items) {
      if (i?.status === 'functional_failure') {
        failed.push({
          entryKey: i.entryKey ?? `${i.harness ?? 'unknown'}:${i.entryKind ?? 'unknown'}`,
          reason: i.reason ?? 'Confirmed functional failure.',
        })
      }
    }
  }
  if (failed.length === 0 && report?.multiAgentConcurrency?.status === 'functional_failure') {
    failed.push({
      entryKey: 'multi_agent_concurrency',
      reason:
        report.multiAgentConcurrency.violations?.map(v => v.message).join('; ') ||
        'Concurrent multi-agent verification reported a functional failure.',
    })
  }
  if (failed.length === 0 && reportHasConfirmedFunctionalFailure(report)) {
    failed.push({
      entryKey: 'overall',
      reason: 'Acceptance report recorded overallStatus=functional_failure.',
    })
  }
  return failed
}

export function createConfirmedDefectRecord({ manifest = null, report, recordedAt = null } = {}) {
  if (!reportHasConfirmedFunctionalFailure(report)) {
    return null
  }
  const zipSha256 =
    normalizeSha256(report?.candidate?.zipSha256) ??
    normalizeSha256(manifest?.zipSha256)
  if (!zipSha256) {
    throw new Error('Cannot create confirmed defect record without a valid candidate zipSha256.')
  }
  const failedEntries = extractFailedEntriesFromReport(report)
  const record = {
    schemaVersion: 1,
    kind: 'confirmed-candidate-defect',
    zipSha256,
    releaseTaskId: nonEmptyString(report?.releaseTaskId) ?? nonEmptyString(report?.taskId) ?? nonEmptyString(manifest?.releaseTaskId),
    commit: normalizeCommit(report?.candidate?.commit) ?? normalizeCommit(manifest?.commit),
    version: normalizeVersion(report?.candidate?.version) ?? normalizeVersion(manifest?.version),
    build: nonEmptyString(String(report?.candidate?.build ?? manifest?.build ?? '')),
    failedEntries,
    recordedAt: nonEmptyString(recordedAt) ?? nonEmptyString(report?.finishedAt) ?? new Date().toISOString(),
  }
  const fingerprint = createHash('sha256')
    .update(JSON.stringify({ zipSha256: record.zipSha256, releaseTaskId: record.releaseTaskId, failedEntries: record.failedEntries }), 'utf8')
    .digest('hex')
  return {
    ...record,
    defectId: `defect-${fingerprint.slice(0, 16)}`,
  }
}

export function mergeDefectLedger(existingLedger = [], incomingRecords = []) {
  const byId = new Map()
  const addRecord = rec => {
    if (!rec || typeof rec !== 'object') return
    const zipSha256 = normalizeSha256(rec.zipSha256)
    if (!zipSha256) return
    const id =
      nonEmptyString(rec.defectId) ??
      `defect-${createHash('sha256').update(JSON.stringify({ zipSha256, failedEntries: rec.failedEntries ?? [] }), 'utf8').digest('hex').slice(0, 16)}`
    if (!byId.has(id)) {
      byId.set(id, {
        ...rec,
        zipSha256,
        defectId: id,
      })
    }
  }
  for (const r of Array.isArray(existingLedger) ? existingLedger : []) addRecord(r)
  for (const r of Array.isArray(incomingRecords) ? incomingRecords : []) addRecord(r)
  return [...byId.values()]
}

function summarizeReportEntries(report, requiredEntries) {
  const entries = Array.isArray(report?.entries) ? report.entries : []
  const passed = entries.filter(e => e?.status === 'passed').length
  const functionalFailure = entries.filter(e => e?.status === 'functional_failure').length
  const environmentBlocked = entries.filter(e => e?.status === 'environment_blocked').length
  const notRun = entries.filter(e => e?.status === 'not_run').length
  const missingEvidence = entries.filter(e => e?.status === 'missing_evidence').length
  return {
    required: requiredEntries,
    observed: entries.length,
    passed,
    functional_failure: functionalFailure,
    environment_blocked: environmentBlocked,
    not_run: notRun,
    missing_evidence: missingEvidence,
  }
}

function compareCandidateBinding(manifest, report) {
  const mismatches = []
  const reportTaskId = nonEmptyString(report?.releaseTaskId) ?? nonEmptyString(report?.taskId)
  if (reportTaskId !== manifest.releaseTaskId) {
    mismatches.push({
      field: 'releaseTaskId',
      expected: manifest.releaseTaskId,
      actual: reportTaskId,
      message: `Report releaseTaskId (${reportTaskId ?? 'missing'}) does not match candidate manifest (${manifest.releaseTaskId}).`,
    })
  }

  const reportCommit = normalizeCommit(report?.candidate?.commit)
  if (reportCommit !== manifest.commit) {
    mismatches.push({
      field: 'commit',
      expected: manifest.commit,
      actual: report?.candidate?.commit ?? null,
      message: `Report commit (${report?.candidate?.commit ?? 'missing'}) does not match candidate manifest (${manifest.commit}).`,
    })
  }

  const reportVersion = normalizeVersion(report?.candidate?.version)
  if (reportVersion !== manifest.version) {
    mismatches.push({
      field: 'version',
      expected: manifest.version,
      actual: report?.candidate?.version ?? null,
      message: `Report version (${report?.candidate?.version ?? 'missing'}) does not match candidate manifest (${manifest.version}).`,
    })
  }

  const reportBuild = nonEmptyString(String(report?.candidate?.build ?? ''))
  if (reportBuild !== manifest.build) {
    mismatches.push({
      field: 'build',
      expected: manifest.build,
      actual: reportBuild,
      message: `Report build (${reportBuild ?? 'missing'}) does not match candidate manifest (${manifest.build}).`,
    })
  }

  const reportZipSha256 = normalizeSha256(report?.candidate?.zipSha256)
  if (reportZipSha256 !== manifest.zipSha256) {
    mismatches.push({
      field: 'zipSha256',
      expected: manifest.zipSha256,
      actual: report?.candidate?.zipSha256 ?? null,
      message: `Report zipSha256 (${report?.candidate?.zipSha256 ?? 'missing'}) does not match candidate manifest (${manifest.zipSha256}).`,
    })
  }

  const reportSource = nonEmptyString(report?.candidate?.source)
  if (reportSource !== manifest.source) {
    mismatches.push({
      field: 'source',
      expected: manifest.source,
      actual: reportSource,
      message: `Report source (${reportSource ?? 'missing'}) does not match candidate manifest (${manifest.source}).`,
    })
  }

  return mismatches
}

export function evaluateGithubReleaseAcceptance({
  manifest,
  report = null,
  priorReports = [],
  defectLedger = [],
  requiredEntries = 15,
  timedOut = false,
  waitElapsedMs = 0,
  prGatePassed,
  l4GatePassed,
  packageVerificationPassed,
} = {}) {
  const integrity = verifyCandidateManifestIntegrity(manifest)
  if (!integrity.ok) {
    return {
      schemaVersion: 1,
      kind: 'github-release-acceptance-evaluation',
      status: RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH,
      exitCode: RELEASE_ACCEPTANCE_EXIT_CODES.REJECTED,
      canPublish: false,
      requiresApproval: false,
      manualSkipEligible: false,
      hasConfirmedFunctionalFailure: false,
      timedOut: Boolean(timedOut),
      waitElapsedMs,
      reasons: integrity.problems,
      mismatches: integrity.problems.map(message => ({ field: 'manifest', message })),
      confirmedDefects: [],
      verifiedCandidate: null,
      entrySummary: summarizeReportEntries(report, requiredEntries),
      defectLedger: Array.isArray(defectLedger) ? defectLedger : [],
    }
  }

  const effectivePrPassed = prGatePassed ?? manifest.prGatePassed
  const effectiveL4Passed = l4GatePassed ?? manifest.l4GatePassed
  const effectivePkgPassed = packageVerificationPassed ?? manifest.packageVerificationPassed
  if (!effectivePrPassed || !effectiveL4Passed || !effectivePkgPassed) {
    const reasons = []
    if (!effectivePrPassed) reasons.push('Mandatory PR L1-L3 + Node gate did not pass.')
    if (!effectiveL4Passed) reasons.push('Mandatory L4 P0 UI automation gate did not pass.')
    if (!effectivePkgPassed) reasons.push('Mandatory release package verification did not pass.')
    return {
      schemaVersion: 1,
      kind: 'github-release-acceptance-evaluation',
      status: RELEASE_ACCEPTANCE_STATUSES.REJECTED_PREREQUISITE_FAILED,
      exitCode: RELEASE_ACCEPTANCE_EXIT_CODES.REJECTED,
      canPublish: false,
      requiresApproval: false,
      manualSkipEligible: false,
      hasConfirmedFunctionalFailure: false,
      timedOut: Boolean(timedOut),
      waitElapsedMs,
      reasons,
      mismatches: [],
      confirmedDefects: [],
      verifiedCandidate: null,
      entrySummary: summarizeReportEntries(report, requiredEntries),
      defectLedger: Array.isArray(defectLedger) ? defectLedger : [],
    }
  }

  const entrySummary = summarizeReportEntries(report, requiredEntries)

  // Check persistent defect history for THIS exact candidate zipSha256 across:
  // 1) persisted defectLedger records
  // 2) priorReports for this exact zipSha256
  // 3) current report (when its zipSha256 matches this candidate ZIP)
  const candidateReportsToScan = [
    ...(Array.isArray(priorReports) ? priorReports : []),
    ...(report ? [report] : []),
  ].filter(r => normalizeSha256(r?.candidate?.zipSha256) === manifest.zipSha256)

  const derivedDefects = []
  for (const r of candidateReportsToScan) {
    const defect = createConfirmedDefectRecord({ manifest, report: r })
    if (defect) derivedDefects.push(defect)
  }

  const updatedDefectLedger = mergeDefectLedger(defectLedger, derivedDefects)
  const confirmedDefectsForCandidate = updatedDefectLedger.filter(
    d => normalizeSha256(d?.zipSha256) === manifest.zipSha256,
  )

  if (confirmedDefectsForCandidate.length > 0) {
    const defectSummaries = confirmedDefectsForCandidate.flatMap(d =>
      (d.failedEntries ?? []).map(f => `${f.entryKey}: ${f.reason}`),
    )
    return {
      schemaVersion: 1,
      kind: 'github-release-acceptance-evaluation',
      status: RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE,
      exitCode: RELEASE_ACCEPTANCE_EXIT_CODES.REJECTED,
      canPublish: false,
      requiresApproval: false,
      manualSkipEligible: false,
      hasConfirmedFunctionalFailure: true,
      timedOut: Boolean(timedOut),
      waitElapsedMs,
      reasons: [
        `Confirmed functional failure recorded for candidate ZIP ${manifest.zipSha256} (rerunning or deleting reports cannot clear a confirmed defect on the same candidate ZIP).`,
        ...defectSummaries,
      ],
      mismatches: [],
      confirmedDefects: confirmedDefectsForCandidate,
      verifiedCandidate: null,
      entrySummary,
      defectLedger: updatedDefectLedger,
    }
  }

  if (!report) {
    return {
      schemaVersion: 1,
      kind: 'github-release-acceptance-evaluation',
      status: RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE,
      exitCode: RELEASE_ACCEPTANCE_EXIT_CODES.WAITING,
      canPublish: false,
      requiresApproval: true,
      manualSkipEligible: true,
      hasConfirmedFunctionalFailure: false,
      timedOut: Boolean(timedOut),
      waitElapsedMs,
      waitReason: timedOut ? 'timeout' : 'missing_report',
      reasons: [
        timedOut
          ? 'Timed out waiting for a matching local real-agent acceptance report; release does not auto-continue.'
          : 'Waiting for local real-agent acceptance report matching this candidate ZIP.',
      ],
      mismatches: [],
      confirmedDefects: [],
      verifiedCandidate: null,
      entrySummary,
      defectLedger: updatedDefectLedger,
    }
  }

  const mismatches = compareCandidateBinding(manifest, report)
  if (mismatches.length > 0) {
    return {
      schemaVersion: 1,
      kind: 'github-release-acceptance-evaluation',
      status: RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH,
      exitCode: RELEASE_ACCEPTANCE_EXIT_CODES.REJECTED,
      canPublish: false,
      requiresApproval: false,
      manualSkipEligible: false,
      hasConfirmedFunctionalFailure: false,
      timedOut: Boolean(timedOut),
      waitElapsedMs,
      reasons: mismatches.map(m => m.message),
      mismatches,
      confirmedDefects: [],
      verifiedCandidate: null,
      entrySummary,
      defectLedger: updatedDefectLedger,
    }
  }

  const cleanCheck = assertSanitizedPayloadClean(report)
  if (!cleanCheck.clean) {
    return {
      schemaVersion: 1,
      kind: 'github-release-acceptance-evaluation',
      status: RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH,
      exitCode: RELEASE_ACCEPTANCE_EXIT_CODES.REJECTED,
      canPublish: false,
      requiresApproval: false,
      manualSkipEligible: false,
      hasConfirmedFunctionalFailure: false,
      timedOut: Boolean(timedOut),
      waitElapsedMs,
      reasons: [
        'Acceptance report failed sanitization hygiene verification (contains unredacted credentials, personal paths, or raw session data).',
        ...cleanCheck.violations.map(v => v.message),
      ],
      mismatches: cleanCheck.violations.map(v => ({ field: 'sanitization', message: v.message })),
      confirmedDefects: [],
      verifiedCandidate: null,
      entrySummary,
      defectLedger: updatedDefectLedger,
    }
  }

  const reportEntries = Array.isArray(report?.entries) ? report.entries : []
  const hasToolVersions =
    Boolean(report?.toolVersions) &&
    typeof report.toolVersions === 'object' &&
    !Array.isArray(report.toolVersions) &&
    Object.keys(report.toolVersions).length > 0
  const concurrencyPassed =
    !report?.multiAgentConcurrency || report.multiAgentConcurrency.status === 'passed'
  const allEntriesPassed =
    report?.overallStatus === 'passed' &&
    report?.allRequiredEntriesPassed === true &&
    hasToolVersions &&
    concurrencyPassed &&
    reportEntries.length >= requiredEntries &&
    reportEntries.every(e => e?.status === 'passed') &&
    report?.cleanup?.ok !== false &&
    report?.releaseDecision?.canRelease !== false

  if (allEntriesPassed) {
    return {
      schemaVersion: 1,
      kind: 'github-release-acceptance-evaluation',
      status: RELEASE_ACCEPTANCE_STATUSES.ACCEPTED,
      exitCode: RELEASE_ACCEPTANCE_EXIT_CODES.ACCEPTED,
      canPublish: true,
      requiresApproval: false,
      manualSkipEligible: false,
      hasConfirmedFunctionalFailure: false,
      timedOut: false,
      waitElapsedMs,
      reasons: ['All required real-agent acceptance entries passed and matched the exact candidate manifest.'],
      mismatches: [],
      confirmedDefects: [],
      verifiedCandidate: {
        releaseTaskId: manifest.releaseTaskId,
        workflowRunId: manifest.workflowRunId,
        commit: manifest.commit,
        version: manifest.version,
        build: manifest.build,
        tag: manifest.tag,
        zipFilename: manifest.zipFilename,
        zipSha256: manifest.zipSha256,
        source: manifest.source,
        artifactName: manifest.artifactName,
      },
      toolVersions: report.toolVersions ?? {},
      entrySummary,
      defectLedger: updatedDefectLedger,
    }
  }

  return {
    schemaVersion: 1,
    kind: 'github-release-acceptance-evaluation',
    status: RELEASE_ACCEPTANCE_STATUSES.WAITING_FOR_ACCEPTANCE,
    exitCode: RELEASE_ACCEPTANCE_EXIT_CODES.WAITING,
    canPublish: false,
    requiresApproval: true,
    manualSkipEligible: true,
    hasConfirmedFunctionalFailure: false,
    timedOut: Boolean(timedOut),
    waitElapsedMs,
    waitReason: report.overallStatus ?? 'incomplete',
    reasons: [`Local acceptance report is not complete (${report.overallStatus ?? 'incomplete'}); release remains waiting.`],
    mismatches: [],
    confirmedDefects: [],
    verifiedCandidate: null,
    entrySummary,
    defectLedger: updatedDefectLedger,
  }
}

export function formatReportCommentBody({ manifest, report, defectRecord = null } = {}) {
  const status = report?.overallStatus ?? 'unknown'
  const taskId = report?.releaseTaskId ?? report?.taskId ?? manifest?.releaseTaskId ?? 'unknown'
  const version = report?.candidate?.version ?? manifest?.version ?? 'unknown'
  const build = report?.candidate?.build ?? manifest?.build ?? 'unknown'
  const commit = report?.candidate?.commit ?? manifest?.commit ?? 'unknown'
  const zipSha256 = report?.candidate?.zipSha256 ?? manifest?.zipSha256 ?? 'unknown'
  const summary = report?.summary ?? {}

  const lines = [
    `### AgentDeck Local Real-Agent Acceptance Report (\`${status}\`)`,
    '',
    `- **Release Task**: \`${taskId}\``,
    `- **Version / Build**: \`${version}\` (build \`${build}\`)`,
    `- **Commit**: \`${commit}\``,
    `- **Candidate ZIP SHA-256**: \`${zipSha256}\``,
    `- **Entries**: passed=${summary.passed ?? 0}/${summary.requiredEntries ?? 15}, functional_failure=${summary.functional_failure ?? 0}, environment_blocked=${summary.environment_blocked ?? 0}, not_run=${summary.not_run ?? 0}`,
    '',
    '<details>',
    '<summary>Sanitized Acceptance Report JSON</summary>',
    '',
    REPORT_BEGIN_MARKER,
    '```json',
    JSON.stringify(report, null, 2),
    '```',
    REPORT_END_MARKER,
    '',
    '</details>',
  ]

  if (defectRecord) {
    lines.push(
      '',
      '<details>',
      '<summary>Confirmed Candidate Defect Record (Immutable per ZIP SHA-256)</summary>',
      '',
      DEFECT_LEDGER_BEGIN_MARKER,
      '```json',
      JSON.stringify(defectRecord, null, 2),
      '```',
      DEFECT_LEDGER_END_MARKER,
      '',
      '</details>',
    )
  }

  return lines.join('\n') + '\n'
}

function extractMarkedJsonBlocks(text, beginMarker, endMarker) {
  if (typeof text !== 'string' || text.length === 0) return []
  const results = []
  let searchFrom = 0
  while (searchFrom < text.length) {
    const startIdx = text.indexOf(beginMarker, searchFrom)
    if (startIdx === -1) break
    const bodyStart = startIdx + beginMarker.length
    const endIdx = text.indexOf(endMarker, bodyStart)
    if (endIdx === -1) break
    let raw = text.slice(bodyStart, endIdx).trim()
    raw = raw.replace(/^```(?:json)?\s*/i, '').replace(/\s*```$/, '').trim()
    if (raw.length > 0) {
      try {
        results.push(JSON.parse(raw))
      } catch {
        // Ignore malformed JSON blocks safely
      }
    }
    searchFrom = endIdx + endMarker.length
  }
  return results
}

export function extractHandoffRecordsFromComments(comments = []) {
  const reports = []
  const defectRecords = []
  for (const comment of Array.isArray(comments) ? comments : []) {
    const body = typeof comment === 'string' ? comment : comment?.body ?? ''
    for (const r of extractMarkedJsonBlocks(body, REPORT_BEGIN_MARKER, REPORT_END_MARKER)) {
      if (r && typeof r === 'object') reports.push(r)
    }
    for (const d of extractMarkedJsonBlocks(body, DEFECT_LEDGER_BEGIN_MARKER, DEFECT_LEDGER_END_MARKER)) {
      if (d && typeof d === 'object') defectRecords.push(d)
    }
  }
  return { reports, defectRecords }
}

function selectRelevantReportsForManifest(manifest, reports = []) {
  const list = Array.isArray(reports) ? reports : []
  const sameZip = list.filter(r => normalizeSha256(r?.candidate?.zipSha256) === manifest.zipSha256)
  const sameTask = list.filter(
    r => (nonEmptyString(r?.releaseTaskId) ?? nonEmptyString(r?.taskId)) === manifest.releaseTaskId,
  )

  const latestReport =
    sameTask.length > 0
      ? sameTask[sameTask.length - 1]
      : sameZip.length > 0
        ? sameZip[sameZip.length - 1]
        : null

  const priorReports = list.filter(r => r !== latestReport)
  return { latestReport, priorReports }
}

export async function waitForGithubReleaseAcceptance({
  manifest,
  fetchReports,
  defectLedger = [],
  pollIntervalMs = 15000,
  timeoutMs = 1800000,
  requiredEntries = 15,
  prGatePassed,
  l4GatePassed,
  packageVerificationPassed,
  now = () => Date.now(),
  sleep = ms => new Promise(resolvePromise => setTimeout(resolvePromise, ms)),
} = {}) {
  if (typeof fetchReports !== 'function') {
    throw new Error('waitForGithubReleaseAcceptance requires a fetchReports function.')
  }

  const startMs = now()
  let latestDecision = null
  let currentLedger = Array.isArray(defectLedger) ? [...defectLedger] : []

  while (true) {
    const fetched = await fetchReports({ manifest })
    const reports = Array.isArray(fetched?.reports) ? fetched.reports : []
    const defectRecords = Array.isArray(fetched?.defectRecords) ? fetched.defectRecords : []
    currentLedger = mergeDefectLedger(currentLedger, defectRecords)

    const { latestReport, priorReports } = selectRelevantReportsForManifest(manifest, reports)
    const elapsedMs = Math.max(0, now() - startMs)
    const decision = evaluateGithubReleaseAcceptance({
      manifest,
      report: latestReport,
      priorReports,
      defectLedger: currentLedger,
      requiredEntries,
      timedOut: false,
      waitElapsedMs: elapsedMs,
      prGatePassed,
      l4GatePassed,
      packageVerificationPassed,
    })

    latestDecision = decision
    currentLedger = decision.defectLedger ?? currentLedger

    if (
      decision.status === RELEASE_ACCEPTANCE_STATUSES.ACCEPTED ||
      decision.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE ||
      decision.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_PREREQUISITE_FAILED ||
      decision.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_MISMATCH
    ) {
      return decision
    }

    if (elapsedMs >= timeoutMs) {
      return evaluateGithubReleaseAcceptance({
        manifest,
        report: latestReport,
        priorReports,
        defectLedger: currentLedger,
        requiredEntries,
        timedOut: true,
        waitElapsedMs: elapsedMs,
        prGatePassed,
        l4GatePassed,
        packageVerificationPassed,
      })
    }

    const remainingMs = Math.max(0, timeoutMs - elapsedMs)
    const waitStep = Math.min(pollIntervalMs, remainingMs)
    if (waitStep <= 0) {
      return evaluateGithubReleaseAcceptance({
        manifest,
        report: latestReport,
        priorReports,
        defectLedger: currentLedger,
        requiredEntries,
        timedOut: true,
        waitElapsedMs: Math.max(0, now() - startMs),
        prGatePassed,
        l4GatePassed,
        packageVerificationPassed,
      })
    }
    await sleep(waitStep)
  }
}

const FORBIDDEN_RAW_KEY_PATTERNS = [
  /^(?:user_?prompt|raw_?prompt|prompt|transcript|session_?transcript|raw_?session|conversation|messages|assistant_?message|user_?message|session_?content)$/i,
  /(?:api_?key|access_?token|refresh_?token|auth_?token|gh_?token|github_?token|client_?secret|password|passwd|secret_?key|jwt|cookie|auth_?header)$/i,
]

function isCredentialHeaderField(key, value) {
  return /^authorization$/i.test(key) && typeof value === 'string'
}

function scrubHandoffObject(value) {
  if (Array.isArray(value)) {
    return value.map(item => scrubHandoffObject(item))
  }
  if (value && typeof value === 'object') {
    const out = {}
    for (const [k, v] of Object.entries(value)) {
      if (FORBIDDEN_RAW_KEY_PATTERNS[0].test(k)) {
        out[k] = '<REDACTED_SESSION_PAYLOAD>'
      } else if (FORBIDDEN_RAW_KEY_PATTERNS[1].test(k) || isCredentialHeaderField(k, v)) {
        out[k] = '<REDACTED>'
      } else {
        out[k] = scrubHandoffObject(v)
      }
    }
    return out
  }
  return value
}

export function sanitizeHandoffReport(report, options = {}) {
  const preScrubbed = scrubHandoffObject(report)
  const acceptanceSanitized = sanitizeAcceptanceReport(preScrubbed, options)
  return sanitizeReport(acceptanceSanitized, options)
}

const LEAK_RULES = [
  { code: 'personal_macos_path', re: /\/Users\/[^/\s"'`<>)}\]]+/ },
  { code: 'personal_linux_path', re: /\/home\/[^/\s"'`<>)}\]]+/ },
  { code: 'openai_or_anthropic_key', re: /\bsk-(?:proj-|ant-api\d+-|live-|test-)?[A-Za-z0-9_-]{12,}\b/ },
  { code: 'github_token', re: /\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b/ },
  { code: 'aws_access_key', re: /\bAKIA[0-9A-Z]{16}\b/ },
  { code: 'slack_token', re: /\bxox[baprs]-[A-Za-z0-9-]{10,}\b/ },
  { code: 'jwt_token', re: /\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/ },
  { code: 'bearer_or_basic_auth', re: /\b(?:Bearer|Basic)\s+(?!<REDACTED>)[A-Za-z0-9._~+/=-]{8,}/ },
  { code: 'session_transcript_marker', re: /SESSION_TRANSCRIPT_BEGIN/ },
  {
    code: 'raw_prompt_assignment',
    re: /\b(?:raw_prompt|session_transcript|user_prompt)\s*[:=]\s*(?!<REDACTED_SESSION_PAYLOAD>)[^\s,}]+/i,
  },
]

function scanObjectForForbiddenRawFields(value, path = '$', violations = []) {
  if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i += 1) {
      scanObjectForForbiddenRawFields(value[i], `${path}[${i}]`, violations)
    }
    return violations
  }
  if (value && typeof value === 'object') {
    for (const [k, v] of Object.entries(value)) {
      const childPath = `${path}.${k}`
      if (FORBIDDEN_RAW_KEY_PATTERNS[0].test(k)) {
        if (v !== '<REDACTED_SESSION_PAYLOAD>' && v !== null && v !== undefined) {
          violations.push({
            code: 'unredacted_session_field',
            path: childPath,
            message: `Raw prompt/session field "${childPath}" is not redacted.`,
          })
        }
        continue
      }
      if (FORBIDDEN_RAW_KEY_PATTERNS[1].test(k) || isCredentialHeaderField(k, v)) {
        if (v !== '<REDACTED>' && v !== null && v !== undefined) {
          violations.push({
            code: 'unredacted_credential_field',
            path: childPath,
            message: `Credential field "${childPath}" is not redacted.`,
          })
        }
        continue
      }
      scanObjectForForbiddenRawFields(v, childPath, violations)
    }
  }
  return violations
}

export function assertSanitizedPayloadClean(payload) {
  const violations = []
  if (payload && typeof payload === 'object') {
    scanObjectForForbiddenRawFields(payload, '$', violations)
  }
  const serialized = typeof payload === 'string' ? payload : JSON.stringify(payload ?? '')
  for (const rule of LEAK_RULES) {
    if (rule.re.test(serialized)) {
      violations.push({
        code: rule.code,
        message: `Payload contains forbidden unredacted content matching rule "${rule.code}".`,
      })
    }
  }
  return {
    clean: violations.length === 0,
    violations,
  }
}

export async function verifyPublishArtifactIntegrity({
  manifest,
  evaluation,
  manualSkipApproval = null,
  defectLedger = [],
  zipPath,
  targetCommit,
  dryRun = false,
  publishFn = null,
} = {}) {
  const manifestCheck = verifyCandidateManifestIntegrity(manifest)
  if (!manifestCheck.ok) {
    return {
      ok: false,
      dryRun: Boolean(dryRun),
      published: false,
      reason: 'invalid_candidate_manifest',
      details: manifestCheck.problems,
    }
  }

  const combinedDefects = mergeDefectLedger(
    mergeDefectLedger(evaluation?.defectLedger ?? [], defectLedger),
    evaluation?.confirmedDefects ?? [],
  )
  const hasCandidateDefect =
    evaluation?.status === RELEASE_ACCEPTANCE_STATUSES.REJECTED_FUNCTIONAL_FAILURE ||
    evaluation?.hasConfirmedFunctionalFailure === true ||
    combinedDefects.some(d => normalizeSha256(d?.zipSha256) === manifest.zipSha256)

  let releaseDecision = null
  let decisionLabel = null
  let approver = null
  let approvalMetrics = null

  const acceptedDirectly =
    !hasCandidateDefect &&
    evaluation &&
    evaluation.status === RELEASE_ACCEPTANCE_STATUSES.ACCEPTED &&
    evaluation.canPublish === true

  if (acceptedDirectly) {
    releaseDecision = 'accepted'
    decisionLabel = '验收通过'
    approver = null
    approvalMetrics = {
      requiredCount: Number(evaluation.entrySummary?.required ?? 15),
      passedCount: Number(evaluation.entrySummary?.passed ?? 0),
      manualSkipCount: 0,
      passedCountIncludesManualSkip: false,
    }
  } else if (manualSkipApproval) {
    const { verifyHumanSkipApprovalRecord } = await import('./human-skip-approval.mjs')
    const approvalCheck = verifyHumanSkipApprovalRecord({
      approval: manualSkipApproval,
      manifest,
      evaluation,
      defectLedger: combinedDefects,
    })
    if (!approvalCheck.ok) {
      return {
        ok: false,
        dryRun: Boolean(dryRun),
        published: false,
        reason: 'manual_skip_approval_invalid',
        details: approvalCheck.problems,
      }
    }
    releaseDecision = 'manual_skip'
    decisionLabel = '人工跳过'
    approver = manualSkipApproval.approver ?? null
    approvalMetrics = manualSkipApproval.metrics ?? null
  } else {
    return {
      ok: false,
      dryRun: Boolean(dryRun),
      published: false,
      reason: 'evaluation_not_accepted',
      details: [
        `Publish blocked because acceptance evaluation status is "${evaluation?.status ?? 'missing'}" (canPublish=${Boolean(evaluation?.canPublish)}).`,
      ],
    }
  }

  const normalizedTargetCommit = normalizeCommit(targetCommit)
  if (!normalizedTargetCommit || normalizedTargetCommit !== manifest.commit) {
    return {
      ok: false,
      dryRun: Boolean(dryRun),
      published: false,
      reason: 'target_commit_mismatch_before_publish',
      details: [
        `Publish target commit (${targetCommit ?? 'missing'}) does not match tested candidate commit (${manifest.commit}).`,
      ],
    }
  }

  let actualZipSha256
  try {
    actualZipSha256 = await computeFileSha256(zipPath)
  } catch (error) {
    return {
      ok: false,
      dryRun: Boolean(dryRun),
      published: false,
      reason: 'candidate_zip_unreadable',
      details: [`Failed to hash candidate ZIP at ${zipPath}: ${error.message}`],
    }
  }

  const evalZipSha256 = normalizeSha256(evaluation?.verifiedCandidate?.zipSha256)
  if (actualZipSha256 !== manifest.zipSha256 || (evalZipSha256 && actualZipSha256 !== evalZipSha256)) {
    return {
      ok: false,
      dryRun: Boolean(dryRun),
      published: false,
      reason: 'zip_sha256_mismatch_before_publish',
      details: [
        `Candidate ZIP SHA-256 on disk (${actualZipSha256}) does not match verified manifest (${manifest.zipSha256}).`,
      ],
      actualZipSha256,
      expectedZipSha256: manifest.zipSha256,
    }
  }

  if (dryRun) {
    return {
      ok: true,
      dryRun: true,
      published: false,
      reason: 'dry_run_verified',
      releaseDecision,
      decisionLabel,
      approver,
      metrics: approvalMetrics,
      verifiedZipSha256: actualZipSha256,
      verifiedCommit: manifest.commit,
      verifiedTag: manifest.tag,
      verifiedVersion: manifest.version,
      verifiedBuild: manifest.build,
      zipPath,
    }
  }

  let publishResult = null
  if (typeof publishFn === 'function') {
    publishResult = await publishFn({
      tag: manifest.tag,
      targetCommit: manifest.commit,
      zipPath,
      zipSha256: actualZipSha256,
      manifest,
      evaluation,
      manualSkipApproval,
      releaseDecision,
      decisionLabel,
      approver,
    })
  }

  return {
    ok: true,
    dryRun: false,
    published: true,
    reason: 'published',
    releaseDecision,
    decisionLabel,
    approver,
    metrics: approvalMetrics,
    verifiedZipSha256: actualZipSha256,
    verifiedCommit: manifest.commit,
    verifiedTag: manifest.tag,
    verifiedVersion: manifest.version,
    verifiedBuild: manifest.build,
    zipPath,
    publishResult,
  }
}

function requireCliValue(argv, idx, flag) {
  if (idx >= argv.length || argv[idx] === undefined || argv[idx].startsWith('--')) {
    throw new Error(`Missing value for ${flag}`)
  }
  return argv[idx]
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

async function writeJsonFile(filePath, data) {
  if (!filePath) return
  const abs = resolve(filePath)
  await mkdir(dirname(abs), { recursive: true })
  await writeFile(abs, JSON.stringify(data, null, 2) + '\n', 'utf8')
}

async function readOptionalJsonFile(filePath, fallback = null) {
  if (!filePath) return fallback
  try {
    return JSON.parse(await readFile(resolve(filePath), 'utf8'))
  } catch {
    return fallback
  }
}

export function parsePaginatedGhJson(stdout) {
  const trimmed = String(stdout ?? '').trim()
  if (!trimmed) return []
  const parsed = JSON.parse(trimmed)
  if (!Array.isArray(parsed)) return []
  return parsed.every(item => Array.isArray(item)) ? parsed.flat() : parsed
}

export function fetchIssueCommentsViaGh({ issueNumber, repo = null, ghBin = 'gh' }) {
  if (!issueNumber) return []
  const targetRepo = repo ?? process.env.GITHUB_REPOSITORY ?? null
  const apiPath = targetRepo
    ? `repos/${targetRepo}/issues/${issueNumber}/comments`
    : `repos/{owner}/{repo}/issues/${issueNumber}/comments`
  const res = spawnSync(ghBin, ['api', '--paginate', '--slurp', apiPath], { encoding: 'utf8' })
  if (res.status !== 0) {
    throw new Error(
      `Failed to fetch handoff issue #${issueNumber} comments via gh api (${res.status}): ${(res.stderr || res.stdout || '').trim()}`,
    )
  }
  return parsePaginatedGhJson(res.stdout)
}

function printCliHelp() {
  process.stdout.write(`Usage: node scripts/testing/github-release-acceptance.mjs <subcommand> [options]

Subcommands:
  create-manifest    Create an immutable signed candidate manifest JSON for a verified candidate ZIP
  evaluate           Evaluate a local acceptance report JSON against a candidate manifest & defect ledger
  wait-and-evaluate  Poll GitHub issue comments (or --comments-json) until accepted, rejected, or timed out (never auto-continues)
  verify-publish     Re-verify exact candidate ZIP SHA-256 and tested commit before publishing (supports --dry-run)
`)
}

async function runCli(argv) {
  const [subcommand, ...rest] = argv
  if (!subcommand || subcommand === '-h' || subcommand === '--help') {
    printCliHelp()
    return 0
  }

  if (subcommand === 'create-manifest') {
    const opts = {
      zipPath: null,
      zipSha256: null,
      commit: null,
      version: null,
      build: null,
      runId: null,
      attempt: '1',
      taskId: null,
      repo: null,
      artifactName: null,
      source: null,
      bundledNodeVersion: null,
      handoffIssueNumber: null,
      dryRun: false,
      out: null,
    }
    for (let i = 0; i < rest.length; i += 1) {
      const arg = rest[i]
      switch (arg) {
        case '--zip':
          opts.zipPath = requireCliValue(rest, ++i, '--zip')
          break
        case '--zip-sha256':
          opts.zipSha256 = requireCliValue(rest, ++i, '--zip-sha256')
          break
        case '--commit':
          opts.commit = requireCliValue(rest, ++i, '--commit')
          break
        case '--version':
          opts.version = requireCliValue(rest, ++i, '--version')
          break
        case '--build':
          opts.build = requireCliValue(rest, ++i, '--build')
          break
        case '--run-id':
          opts.runId = requireCliValue(rest, ++i, '--run-id')
          break
        case '--attempt':
          opts.attempt = requireCliValue(rest, ++i, '--attempt')
          break
        case '--task-id':
        case '--release-task-id':
          opts.taskId = requireCliValue(rest, ++i, arg)
          break
        case '--repo':
          opts.repo = requireCliValue(rest, ++i, '--repo')
          break
        case '--artifact-name':
          opts.artifactName = requireCliValue(rest, ++i, '--artifact-name')
          break
        case '--source':
          opts.source = requireCliValue(rest, ++i, '--source')
          break
        case '--bundled-node-version':
          opts.bundledNodeVersion = requireCliValue(rest, ++i, '--bundled-node-version')
          break
        case '--issue':
        case '--handoff-issue':
          opts.handoffIssueNumber = requireCliValue(rest, ++i, arg)
          break
        case '--dry-run':
          opts.dryRun = true
          break
        case '--out':
          opts.out = requireCliValue(rest, ++i, '--out')
          break
        default:
          throw new Error(`Unknown create-manifest option: ${arg}`)
      }
    }

    const computedSha = opts.zipPath ? await computeFileSha256(resolve(opts.zipPath)) : opts.zipSha256
    const manifest = createCandidateManifest({
      releaseTaskId: opts.taskId,
      workflowRunId: opts.runId,
      workflowRunAttempt: opts.attempt,
      repository: opts.repo,
      commit: opts.commit,
      version: opts.version,
      build: opts.build,
      zipFilename: opts.zipPath ? basename(opts.zipPath) : undefined,
      zipSha256: computedSha,
      artifactName: opts.artifactName,
      source: opts.source,
      bundledNodeVersion: opts.bundledNodeVersion,
      handoffIssueNumber: opts.handoffIssueNumber,
      dryRun: opts.dryRun,
    })

    await writeJsonFile(opts.out, manifest)
    writeGithubOutput({
      release_task_id: manifest.releaseTaskId,
      artifact_name: manifest.artifactName,
      zip_filename: manifest.zipFilename,
      zip_sha256: manifest.zipSha256,
      manifest_sha256: manifest.manifestSha256,
      source: manifest.source,
      tag: manifest.tag,
    })
    process.stdout.write(JSON.stringify(manifest, null, 2) + '\n')
    return 0
  }

  if (subcommand === 'evaluate' || subcommand === 'wait-and-evaluate') {
    const opts = {
      manifestPath: null,
      reportPath: null,
      priorReportPaths: [],
      defectLedgerPath: null,
      commentsJsonPath: null,
      issueNumber: null,
      repo: null,
      timeoutMs: subcommand === 'wait-and-evaluate' ? 1800000 : 0,
      pollIntervalMs: 15000,
      requiredEntries: 15,
      out: null,
      defectLedgerOut: null,
    }
    for (let i = 0; i < rest.length; i += 1) {
      const arg = rest[i]
      switch (arg) {
        case '--manifest':
          opts.manifestPath = requireCliValue(rest, ++i, '--manifest')
          break
        case '--report':
          opts.reportPath = requireCliValue(rest, ++i, '--report')
          break
        case '--prior-report':
          opts.priorReportPaths.push(requireCliValue(rest, ++i, '--prior-report'))
          break
        case '--defect-ledger':
          opts.defectLedgerPath = requireCliValue(rest, ++i, '--defect-ledger')
          break
        case '--defect-ledger-out':
          opts.defectLedgerOut = requireCliValue(rest, ++i, '--defect-ledger-out')
          break
        case '--comments-json':
          opts.commentsJsonPath = requireCliValue(rest, ++i, '--comments-json')
          break
        case '--issue':
          opts.issueNumber = Number.parseInt(requireCliValue(rest, ++i, '--issue'), 10)
          break
        case '--repo':
          opts.repo = requireCliValue(rest, ++i, '--repo')
          break
        case '--timeout-ms':
          opts.timeoutMs = Number.parseInt(requireCliValue(rest, ++i, '--timeout-ms'), 10)
          break
        case '--poll-interval-ms':
          opts.pollIntervalMs = Number.parseInt(requireCliValue(rest, ++i, '--poll-interval-ms'), 10)
          break
        case '--required-entries':
          opts.requiredEntries = Number.parseInt(requireCliValue(rest, ++i, '--required-entries'), 10)
          break
        case '--out':
          opts.out = requireCliValue(rest, ++i, '--out')
          break
        default:
          throw new Error(`Unknown ${subcommand} option: ${arg}`)
      }
    }

    if (!opts.manifestPath) {
      throw new Error(`Missing required --manifest <path> for ${subcommand}`)
    }

    const manifest = JSON.parse(await readFile(resolve(opts.manifestPath), 'utf8'))
    const initialLedger = await readOptionalJsonFile(opts.defectLedgerPath, [])

    let evaluation
    if (subcommand === 'evaluate') {
      const report = await readOptionalJsonFile(opts.reportPath, null)
      const priorReports = []
      for (const p of opts.priorReportPaths) {
        const parsed = await readOptionalJsonFile(p, null)
        if (parsed) priorReports.push(parsed)
      }
      evaluation = evaluateGithubReleaseAcceptance({
        manifest,
        report,
        priorReports,
        defectLedger: initialLedger,
        requiredEntries: opts.requiredEntries,
      })
    } else {
      const effectiveIssue =
        Number.isInteger(opts.issueNumber) && opts.issueNumber > 0
          ? opts.issueNumber
          : manifest.handoffIssueNumber
      evaluation = await waitForGithubReleaseAcceptance({
        manifest,
        defectLedger: initialLedger,
        timeoutMs: Number.isFinite(opts.timeoutMs) && opts.timeoutMs >= 0 ? opts.timeoutMs : 0,
        pollIntervalMs: Number.isFinite(opts.pollIntervalMs) && opts.pollIntervalMs > 0 ? opts.pollIntervalMs : 15000,
        requiredEntries: opts.requiredEntries,
        fetchReports: async () => {
          if (opts.commentsJsonPath) {
            const comments = await readOptionalJsonFile(opts.commentsJsonPath, [])
            return extractHandoffRecordsFromComments(comments)
          }
          if (opts.reportPath) {
            const directReport = await readOptionalJsonFile(opts.reportPath, null)
            return { reports: directReport ? [directReport] : [], defectRecords: [] }
          }
          if (effectiveIssue) {
            const comments = fetchIssueCommentsViaGh({
              issueNumber: effectiveIssue,
              repo: opts.repo ?? manifest.repository,
            })
            return extractHandoffRecordsFromComments(comments)
          }
          return { reports: [], defectRecords: [] }
        },
      })
    }

    await writeJsonFile(opts.out, evaluation)
    if (opts.defectLedgerOut) {
      await writeJsonFile(opts.defectLedgerOut, evaluation.defectLedger ?? [])
    }

    writeGithubOutput({
      acceptance_status: evaluation.status,
      can_publish: evaluation.canPublish ? 'true' : 'false',
      requires_approval: evaluation.requiresApproval ? 'true' : 'false',
      manual_skip_eligible: evaluation.manualSkipEligible ? 'true' : 'false',
      has_confirmed_functional_failure: evaluation.hasConfirmedFunctionalFailure ? 'true' : 'false',
      timed_out: evaluation.timedOut ? 'true' : 'false',
    })

    appendGithubSummary([
      '## GitHub Release Local Acceptance Evaluation',
      '',
      `- **Status**: \`${evaluation.status}\``,
      `- **canPublish**: \`${evaluation.canPublish}\``,
      `- **manualSkipEligible**: \`${evaluation.manualSkipEligible}\``,
      `- **hasConfirmedFunctionalFailure**: \`${evaluation.hasConfirmedFunctionalFailure}\``,
      `- **Candidate**: \`${manifest.version}\` (build \`${manifest.build}\`), commit \`${manifest.commit}\`, ZIP SHA-256 \`${manifest.zipSha256}\``,
      ...(evaluation.reasons ?? []).map(r => `- ${r}`),
    ])

    process.stdout.write(JSON.stringify(evaluation, null, 2) + '\n')
    return evaluation.exitCode
  }

  if (subcommand === 'verify-publish') {
    const opts = {
      manifestPath: null,
      evaluationPath: null,
      approvalPath: null,
      defectLedgerPath: null,
      zipPath: null,
      targetCommit: null,
      dryRun: false,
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
        case '--approval':
          opts.approvalPath = requireCliValue(rest, ++i, '--approval')
          break
        case '--defect-ledger':
          opts.defectLedgerPath = requireCliValue(rest, ++i, '--defect-ledger')
          break
        case '--zip':
          opts.zipPath = requireCliValue(rest, ++i, '--zip')
          break
        case '--target-commit':
          opts.targetCommit = requireCliValue(rest, ++i, '--target-commit')
          break
        case '--dry-run':
          opts.dryRun = true
          break
        case '--out':
          opts.out = requireCliValue(rest, ++i, '--out')
          break
        default:
          throw new Error(`Unknown verify-publish option: ${arg}`)
      }
    }
    if (!opts.manifestPath || !opts.evaluationPath || !opts.zipPath || !opts.targetCommit) {
      throw new Error('verify-publish requires --manifest, --evaluation, --zip, and --target-commit.')
    }

    const manifest = JSON.parse(await readFile(resolve(opts.manifestPath), 'utf8'))
    const evaluation = JSON.parse(await readFile(resolve(opts.evaluationPath), 'utf8'))
    const manualSkipApproval = await readOptionalJsonFile(opts.approvalPath, null)
    const defectLedger = await readOptionalJsonFile(opts.defectLedgerPath, [])
    const result = await verifyPublishArtifactIntegrity({
      manifest,
      evaluation,
      manualSkipApproval,
      defectLedger,
      zipPath: resolve(opts.zipPath),
      targetCommit: opts.targetCommit,
      dryRun: opts.dryRun,
    })

    await writeJsonFile(opts.out, result)
    appendGithubSummary([
      '## GitHub Release Pre-Publish Verification',
      '',
      `- **Verified**: \`${result.ok}\``,
      `- **Decision**: \`${result.releaseDecision ?? 'blocked'}\`${result.decisionLabel ? ` (**${result.decisionLabel}**)` : ''}`,
      `- **Approver**: \`${result.approver ?? 'none'}\``,
      `- **Dry Run**: \`${result.dryRun}\``,
      `- **Candidate**: \`${manifest.version}\` (build \`${manifest.build}\`), commit \`${manifest.commit}\`, ZIP SHA-256 \`${manifest.zipSha256}\``,
      ...(result.metrics
        ? [
            `- **Acceptance Counts**: passed=\`${result.metrics.passedCount}/${result.metrics.requiredCount}\`, manual_skip=\`${result.metrics.manualSkipCount}\``,
          ]
        : []),
    ])
    process.stdout.write(JSON.stringify(result, null, 2) + '\n')
    return result.ok ? 0 : 1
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
      process.exitCode = RELEASE_ACCEPTANCE_EXIT_CODES.INVALID_USAGE
    })
}
