import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { chmod, copyFile, mkdir, mkdtemp, readFile, rm, symlink, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'
import { loadSupportedAcceptanceMatrix } from '../../scripts/testing/acceptance-drivers/index.mjs'
import { REQUIRED_P0_WORKFLOWS } from '../../scripts/testing/l4-release-gate.mjs'
import {
  LOCAL_RELEASE_EXIT_CODES,
  REQUIRED_PACKAGE_VERIFICATION_STEPS,
  validateLocalReleaseOptions,
  verifyLocalReleaseEligibility,
} from '../../scripts/testing/local-release-gate.mjs'
import { DEFAULT_PR_REQUIRED_SUITES } from '../../scripts/testing/pr-gate.mjs'

const localReleaseGateCli = fileURLToPath(new URL('../../scripts/testing/local-release-gate.mjs', import.meta.url))
const worktreeRoot = dirname(dirname(dirname(localReleaseGateCli)))
const realReleaseScript = join(worktreeRoot, 'scripts/release.sh')
const realTestingDir = join(worktreeRoot, 'scripts/testing')

function sha256Of(buf) {
  return createHash('sha256').update(buf).digest('hex')
}

async function createPassingFixtureSet(overrides = {}) {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-local-release-'))
  const commit = overrides.commit ?? '1111111111111111111111111111111111111111'
  const version = overrides.version ?? '0.2.1'
  const build = overrides.build ?? '240'
  const releaseTaskId = overrides.releaseTaskId ?? 'local-release-v0.2.1-1111111'
  const bundledNodeVersion = overrides.bundledNodeVersion ?? '22.22.2'
  const runnerNodeVersion = overrides.runnerNodeVersion ?? bundledNodeVersion
  const zipFilename = overrides.zipFilename ?? `AgentDeck-v${version}-macos-arm64.zip`
  const zipPath = join(workDir, zipFilename)
  const zipBytes = overrides.zipBytes ?? Buffer.from(`PK\x03\x04fake-signed-zip-${version}-${build}`)
  await writeFile(zipPath, zipBytes)
  const zipSha256 = sha256Of(zipBytes)

  const sha256FilePath = join(workDir, 'SHA256SUMS.txt')
  await writeFile(sha256FilePath, `${overrides.sha256SumsDigest ?? zipSha256}  ${zipFilename}\n`, 'utf8')

  const matrix = await loadSupportedAcceptanceMatrix()

  const prGateReport = overrides.prGateReport ?? {
    schemaVersion: 1,
    kind: 'pr_full_l1_l3_gate',
    commit,
    overallStatus: 'passed',
    exitCode: 0,
    selection: {
      mode: 'pr_full_l1_l3',
      layers: ['L1', 'L2', 'L3', 'node'],
      requiredSuites: [...DEFAULT_PR_REQUIRED_SUITES],
      isPartial: false,
      fullPassProof: true,
      l4ExecutedInPr: false,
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
  }

  const l4GateReport = overrides.l4GateReport ?? {
    schemaVersion: '1.0',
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
      requestedRepeats: 1,
      completedRepeats: 1,
      allRepeatsPassed: true,
    },
    failures: [],
    flakyCases: [],
    environmentErrors: [],
    skippedOrIncomplete: [],
  }

  const packageReport = overrides.packageReport ?? {
    schemaVersion: 1,
    ok: true,
    failedStep: null,
    candidate: {
      commit,
      source: 'local-release',
      zipPath,
      zipFilename,
      zipSha256,
      expectedSha256: zipSha256,
      expectedVersion: version,
      expectedBuild: build,
      actualVersion: version,
      actualBuild: build,
      actualBundleId: 'org.agentdeck.t3control',
      runnerNodeVersion,
      bundledNodeVersion,
    },
    steps: REQUIRED_PACKAGE_VERIFICATION_STEPS.map(id => ({
      id,
      status: 'passed',
    })),
  }

  const acceptanceReport = overrides.acceptanceReport ?? {
    schemaVersion: 1,
    kind: 'multi-agent-release-acceptance',
    releaseTaskId,
    taskId: releaseTaskId,
    overallStatus: 'passed',
    exitCode: 0,
    candidate: {
      commit,
      version,
      build,
      bundleId: 'org.agentdeck.t3control',
      zipSha256,
      source: 'local-release',
      zipFilename,
      bundledNodeVersion,
    },
    preflight: { status: 'passed', checks: [] },
    requiredEntriesCount: matrix.entries.length,
    observedEntriesCount: matrix.entries.length,
    allRequiredEntriesPassed: true,
    missingEntries: [],
    entries: matrix.entries.map(e => ({
      entryKey: e.entryKey,
      manifestHarness: e.manifestHarness,
      runnerHarness: e.runnerHarness,
      entryId: e.entryId,
      status: 'passed',
    })),
    multiAgentConcurrency: { status: 'passed', violations: [] },
    cleanup: { ok: true, dailyDataUntouched: true, leftoverPaths: [], leftoverPids: [], mutatedPersonalPaths: [] },
    budget: { withinLimits: true },
    releaseDecision: {
      canRelease: true,
      blocksRelease: false,
      manualSkipAllowed: false,
      reasons: [],
    },
  }

  return {
    workDir,
    cleanup: () => rm(workDir, { recursive: true, force: true }),
    inputs: {
      mode: overrides.mode ?? 'formal',
      skipTests: overrides.skipTests ?? false,
      manualSkipApproval: overrides.manualSkipApproval ?? null,
      releaseTaskId,
      commit,
      gitHeadCommit: overrides.gitHeadCommit ?? commit,
      version,
      build,
      uploadZipPath: overrides.uploadZipPath ?? zipPath,
      expectedZipSha256: overrides.expectedZipSha256 ?? zipSha256,
      sha256FilePath: overrides.sha256FilePath ?? sha256FilePath,
      buildCountAfterVerification: overrides.buildCountAfterVerification ?? 0,
      prGateReport,
      l4GateReport,
      packageReport,
      acceptanceReport,
    },
  }
}

test('policy: formal and drill releases reject --skip-tests while dry-run allows it', () => {
  const formalSkip = validateLocalReleaseOptions({
    mode: 'formal',
    skipTests: true,
  })
  assert.equal(formalSkip.ok, false)
  assert.ok(
    formalSkip.reasons.some(r => r.code === 'skip_tests_forbidden_for_formal_release'),
    `expected skip_tests_forbidden_for_formal_release, got: ${JSON.stringify(formalSkip.reasons)}`,
  )

  const drillSkip = validateLocalReleaseOptions({
    mode: 'drill',
    skipTests: true,
  })
  assert.equal(drillSkip.ok, false)
  assert.ok(
    drillSkip.reasons.some(r => r.code === 'skip_tests_forbidden_for_formal_release'),
    `expected skip_tests_forbidden_for_formal_release on drill, got: ${JSON.stringify(drillSkip.reasons)}`,
  )

  const dryRunSkip = validateLocalReleaseOptions({
    mode: 'dry-run',
    skipTests: true,
  })
  assert.equal(dryRunSkip.ok, true)
  assert.deepEqual(dryRunSkip.reasons, [])
  assert.equal(LOCAL_RELEASE_EXIT_CODES.ELIGIBLE, 0)
  assert.equal(LOCAL_RELEASE_EXIT_CODES.BLOCKED, 1)
  assert.equal(LOCAL_RELEASE_EXIT_CODES.INVALID_USAGE, 2)
})

test('policy: GitHub human-skip approvals are always rejected for local releases', () => {
  for (const mode of ['formal', 'drill', 'dry-run']) {
    const res = validateLocalReleaseOptions({
      mode,
      skipTests: false,
      manualSkipApproval: { approvedBy: 'release-manager', environment: 'release-manual-skip' },
    })
    assert.equal(res.ok, false, `mode=${mode} must reject GitHub manual-skip approval`)
    assert.ok(
      res.reasons.some(r => r.code === 'github_manual_skip_forbidden_locally'),
      `expected github_manual_skip_forbidden_locally, got: ${JSON.stringify(res.reasons)}`,
    )
  }
})

test('eligibility: happy path verifies all bindings and confirms upload ZIP SHA-256 equals verified ZIP', async () => {
  const fixture = await createPassingFixtureSet()
  try {
    const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
    assert.equal(verdict.eligible, true, JSON.stringify(verdict.blockedReasons))
    assert.equal(verdict.exitCode, LOCAL_RELEASE_EXIT_CODES.ELIGIBLE)
    assert.deepEqual(verdict.blockedReasons, [])
    assert.equal(verdict.candidate.actualUploadZipSha256, fixture.inputs.expectedZipSha256)
    assert.equal(verdict.candidate.sha256SumsDigest, fixture.inputs.expectedZipSha256)
    assert.equal(verdict.candidate.commit, fixture.inputs.commit)
    assert.equal(verdict.candidate.gitHeadCommit, fixture.inputs.commit)
    assert.equal(verdict.checks.prGate.ok, true)
    assert.equal(verdict.checks.l4Gate.ok, true)
    assert.equal(verdict.checks.packageVerification.ok, true)
    assert.equal(verdict.checks.realAgentAcceptance.ok, true)
  } finally {
    await fixture.cleanup()
  }
})

test('eligibility: swapped upload ZIP, repackaged ZIP, or rebuild between verification and publish blocks release', async () => {
  // 1. Upload ZIP bytes swapped after verification
  {
    const fixture = await createPassingFixtureSet()
    try {
      await writeFile(fixture.inputs.uploadZipPath, Buffer.from('PK\x03\x04tampered-after-verification'))
      const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
      assert.equal(verdict.eligible, false)
      assert.equal(verdict.exitCode, LOCAL_RELEASE_EXIT_CODES.BLOCKED)
      assert.notEqual(verdict.candidate.actualUploadZipSha256, fixture.inputs.expectedZipSha256)
      assert.ok(
        verdict.blockedReasons.some(r => r.code === 'upload_zip_sha256_mismatch'),
        JSON.stringify(verdict.blockedReasons),
      )
    } finally {
      await fixture.cleanup()
    }
  }

  // 2. Repackaged ZIP invalidates older package/acceptance records even if SHA256SUMS.txt was refreshed
  {
    const fixture = await createPassingFixtureSet()
    try {
      const oldSha = fixture.inputs.expectedZipSha256
      const repackagedBytes = Buffer.from('PK\x03\x04repackaged-candidate-zip')
      const newSha = sha256Of(repackagedBytes)
      await writeFile(fixture.inputs.uploadZipPath, repackagedBytes)
      await writeFile(
        fixture.inputs.sha256FilePath,
        `${newSha}  ${fixture.inputs.packageReport.candidate.zipFilename}\n`,
        'utf8',
      )
      fixture.inputs.expectedZipSha256 = newSha
      assert.notEqual(newSha, oldSha)

      const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
      assert.equal(verdict.eligible, false)
      assert.ok(
        verdict.blockedReasons.some(r => r.code === 'package_report_zip_sha256_mismatch'),
        JSON.stringify(verdict.blockedReasons),
      )
      assert.ok(
        verdict.blockedReasons.some(r => r.code === 'acceptance_report_zip_sha256_mismatch'),
        JSON.stringify(verdict.blockedReasons),
      )
    } finally {
      await fixture.cleanup()
    }
  }

  // 3. Rebuilding after verification is explicitly forbidden
  {
    const fixture = await createPassingFixtureSet({ buildCountAfterVerification: 1 })
    try {
      const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
      assert.equal(verdict.eligible, false)
      assert.ok(
        verdict.blockedReasons.some(r => r.code === 'rebuilt_after_verification'),
        JSON.stringify(verdict.blockedReasons),
      )
    } finally {
      await fixture.cleanup()
    }
  }
})

test('eligibility: post-test commit, mismatched commit/version/build/taskId, or mismatched bundled Node blocks release', async () => {
  // 1. Post-test commit (e.g. mutating Info.plist after tests) makes gitHeadCommit != tested commit
  {
    const fixture = await createPassingFixtureSet({
      gitHeadCommit: '2222222222222222222222222222222222222222',
    })
    try {
      const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
      assert.equal(verdict.eligible, false)
      assert.ok(
        verdict.blockedReasons.some(r => r.code === 'git_head_commit_mismatch'),
        JSON.stringify(verdict.blockedReasons),
      )
    } finally {
      await fixture.cleanup()
    }
  }

  // 2. Acceptance report from a different commit / version / build / releaseTaskId
  {
    const fixture = await createPassingFixtureSet()
    try {
      fixture.inputs.acceptanceReport.candidate.commit = '3333333333333333333333333333333333333333'
      fixture.inputs.acceptanceReport.candidate.version = '0.2.0'
      fixture.inputs.acceptanceReport.candidate.build = '239'
      fixture.inputs.acceptanceReport.releaseTaskId = 'stale-task-id'
      fixture.inputs.acceptanceReport.taskId = 'stale-task-id'

      const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
      assert.equal(verdict.eligible, false)
      const codes = new Set(verdict.blockedReasons.map(r => r.code))
      assert.ok(codes.has('acceptance_report_commit_mismatch'), JSON.stringify([...codes]))
      assert.ok(codes.has('acceptance_report_version_mismatch'), JSON.stringify([...codes]))
      assert.ok(codes.has('acceptance_report_build_mismatch'), JSON.stringify([...codes]))
      assert.ok(codes.has('acceptance_report_task_id_mismatch'), JSON.stringify([...codes]))
    } finally {
      await fixture.cleanup()
    }
  }

  // 3. Bundled Node version differs from release verification runner Node version
  {
    const fixture = await createPassingFixtureSet({
      bundledNodeVersion: '22.22.2',
      runnerNodeVersion: '22.15.0',
    })
    try {
      const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
      assert.equal(verdict.eligible, false)
      assert.ok(
        verdict.blockedReasons.some(r => r.code === 'bundled_node_version_mismatch'),
        JSON.stringify(verdict.blockedReasons),
      )
    } finally {
      await fixture.cleanup()
    }
  }
})

test('eligibility: missing/partial L1-L3, flaky/incomplete L4, incomplete package check, and blocked/flaky/failed/manual-skip real acceptance ALL block release', async () => {
  // 1. Partial PR gate (affected mode) or missing PR gate report
  {
    const fixture = await createPassingFixtureSet()
    try {
      fixture.inputs.prGateReport.selection.mode = 'affected'
      fixture.inputs.prGateReport.selection.isPartial = true
      fixture.inputs.prGateReport.selection.fullPassProof = false
      const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
      assert.equal(verdict.eligible, false)
      assert.ok(verdict.blockedReasons.some(r => r.code === 'pr_gate_partial_selection_forbidden'))
    } finally {
      await fixture.cleanup()
    }
  }
  {
    const fixture = await createPassingFixtureSet()
    try {
      fixture.inputs.prGateReport = null
      const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
      assert.equal(verdict.eligible, false)
      assert.ok(verdict.blockedReasons.some(r => r.code === 'missing_pr_gate_report'))
    } finally {
      await fixture.cleanup()
    }
  }

  // 2. Flaky L4 gate or missing required P0 workflow
  {
    const fixture = await createPassingFixtureSet()
    try {
      fixture.inputs.l4GateReport.overallStatus = 'flaky'
      fixture.inputs.l4GateReport.canPassReleaseGate = false
      fixture.inputs.l4GateReport.exitCode = 1
      fixture.inputs.l4GateReport.flakyCases = [{ caseId: 'xcuitest:AgentDeckUITests/SettingsModifyRestartUITests/testSettingsSearchModifyAndPersistAcrossRestart' }]
      fixture.inputs.l4GateReport.requiredP0Workflows[2].status = 'flaky'
      fixture.inputs.l4GateReport.requiredP0Workflows[2].stable = false

      const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
      assert.equal(verdict.eligible, false)
      assert.ok(verdict.blockedReasons.some(r => r.code === 'l4_gate_flaky'))
    } finally {
      await fixture.cleanup()
    }
  }

  // 3. Package verification skipped runtime steps (missing verify_clean_shutdown)
  {
    const fixture = await createPassingFixtureSet()
    try {
      fixture.inputs.packageReport.steps = fixture.inputs.packageReport.steps.filter(s => s.id !== 'verify_clean_shutdown')
      const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
      assert.equal(verdict.eligible, false)
      assert.ok(verdict.blockedReasons.some(r => r.code === 'package_verification_missing_step'))
    } finally {
      await fixture.cleanup()
    }
  }

  // 4. Real-agent acceptance: environment_blocked (even if manualSkipAllowed=true!), flaky, functional_failure, missing entry, or manual_skip
  for (const scenario of [
    {
      name: 'environment_blocked',
      mutate: acc => {
        acc.overallStatus = 'environment_blocked'
        acc.exitCode = 4
        acc.allRequiredEntriesPassed = false
        acc.entries[0].status = 'environment_blocked'
        acc.releaseDecision = { canRelease: false, blocksRelease: false, manualSkipAllowed: true, reasons: ['quota'] }
      },
      expectedCode: 'acceptance_environment_blocked',
    },
    {
      name: 'flaky',
      mutate: acc => {
        acc.overallStatus = 'flaky'
        acc.exitCode = 1
        acc.allRequiredEntriesPassed = false
        acc.entries[1].status = 'flaky'
        acc.releaseDecision = { canRelease: false, blocksRelease: true, manualSkipAllowed: false, reasons: ['flaky'] }
      },
      expectedCode: 'acceptance_flaky',
    },
    {
      name: 'functional_failure',
      mutate: acc => {
        acc.overallStatus = 'functional_failure'
        acc.exitCode = 1
        acc.allRequiredEntriesPassed = false
        acc.entries[2].status = 'functional_failure'
        acc.releaseDecision = { canRelease: false, blocksRelease: true, manualSkipAllowed: false, reasons: ['defect'] }
      },
      expectedCode: 'acceptance_functional_failure',
    },
    {
      name: 'missing_entry',
      mutate: acc => {
        acc.entries = acc.entries.slice(0, 14)
        acc.allRequiredEntriesPassed = false
      },
      expectedCode: 'acceptance_missing_required_entry',
    },
    {
      name: 'github_manual_skip_in_report',
      mutate: acc => {
        acc.overallStatus = 'manual_skip'
        acc.manualSkip = true
        acc.manualSkipApproval = { approvedBy: 'human', environment: 'release-manual-skip' }
        acc.releaseDecision = { canRelease: true, blocksRelease: false, decision: 'manual_skip', reasons: ['approved in GitHub'] }
      },
      expectedCode: 'github_manual_skip_forbidden_locally',
    },
  ]) {
    const fixture = await createPassingFixtureSet()
    try {
      scenario.mutate(fixture.inputs.acceptanceReport)
      const verdict = await verifyLocalReleaseEligibility(fixture.inputs)
      assert.equal(verdict.eligible, false, `scenario=${scenario.name} must block local release`)
      assert.ok(
        verdict.blockedReasons.some(r => r.code === scenario.expectedCode),
        `scenario=${scenario.name} expected ${scenario.expectedCode}, got ${JSON.stringify(verdict.blockedReasons)}`,
      )
    } finally {
      await fixture.cleanup()
    }
  }
})

test('CLI: local-release-gate.mjs validates JSON report files, writes verdict JSON, and returns exit 0/1', async () => {
  const fixture = await createPassingFixtureSet({ mode: 'drill' })
  try {
    const prPath = join(fixture.workDir, 'pr-gate.json')
    const l4Path = join(fixture.workDir, 'l4-gate.json')
    const pkgPath = join(fixture.workDir, 'pkg-verify.json')
    const accPath = join(fixture.workDir, 'acceptance.json')
    const verdictOut = join(fixture.workDir, 'verdict.json')

    await writeFile(prPath, JSON.stringify(fixture.inputs.prGateReport), 'utf8')
    await writeFile(l4Path, JSON.stringify(fixture.inputs.l4GateReport), 'utf8')
    await writeFile(pkgPath, JSON.stringify(fixture.inputs.packageReport), 'utf8')
    await writeFile(accPath, JSON.stringify(fixture.inputs.acceptanceReport), 'utf8')

    const passRun = spawnSync(process.execPath, [
      localReleaseGateCli,
      '--mode', 'drill',
      '--release-task-id', fixture.inputs.releaseTaskId,
      '--commit', fixture.inputs.commit,
      '--git-head', fixture.inputs.commit,
      '--version', fixture.inputs.version,
      '--build', fixture.inputs.build,
      '--zip', fixture.inputs.uploadZipPath,
      '--expected-sha256', fixture.inputs.expectedZipSha256,
      '--sha256-file', fixture.inputs.sha256FilePath,
      '--pr-report', prPath,
      '--l4-report', l4Path,
      '--package-report', pkgPath,
      '--acceptance-report', accPath,
      '--verdict-out', verdictOut,
      '--json',
    ], { encoding: 'utf8' })

    assert.equal(passRun.status, 0, passRun.stderr + passRun.stdout)
    const written = JSON.parse(await readFile(verdictOut, 'utf8'))
    assert.equal(written.eligible, true)
    assert.equal(written.candidate.actualUploadZipSha256, fixture.inputs.expectedZipSha256)

    // Swap ZIP and re-run CLI -> must exit 1 and record upload_zip_sha256_mismatch
    await writeFile(fixture.inputs.uploadZipPath, Buffer.from('PK\x03\x04swapped-zip'))
    const failRun = spawnSync(process.execPath, [
      localReleaseGateCli,
      '--mode', 'drill',
      '--release-task-id', fixture.inputs.releaseTaskId,
      '--commit', fixture.inputs.commit,
      '--git-head', fixture.inputs.commit,
      '--version', fixture.inputs.version,
      '--build', fixture.inputs.build,
      '--zip', fixture.inputs.uploadZipPath,
      '--expected-sha256', fixture.inputs.expectedZipSha256,
      '--sha256-file', fixture.inputs.sha256FilePath,
      '--pr-report', prPath,
      '--l4-report', l4Path,
      '--package-report', pkgPath,
      '--acceptance-report', accPath,
      '--verdict-out', verdictOut,
      '--json',
    ], { encoding: 'utf8' })

    assert.equal(failRun.status, 1, failRun.stderr + failRun.stdout)
    const failedVerdict = JSON.parse(await readFile(verdictOut, 'utf8'))
    assert.equal(failedVerdict.eligible, false)
    assert.ok(failedVerdict.blockedReasons.some(r => r.code === 'upload_zip_sha256_mismatch'))
  } finally {
    await fixture.cleanup()
  }
})

function gitIn(cwd, args) {
  const res = spawnSync('git', args, { cwd, encoding: 'utf8' })
  if (res.status !== 0) {
    throw new Error(`git ${args.join(' ')} failed: ${res.stderr || res.stdout}`)
  }
  return res.stdout.trim()
}

async function createIsolatedReleaseRepo(options = {}) {
  const sandbox = await mkdtemp(join(tmpdir(), 'agentdeck-release-sh-drill-'))
  const originDir = join(sandbox, 'origin.git')
  const repoDir = join(sandbox, 'repo')
  const stubsDir = join(sandbox, 'stubs')
  await mkdir(originDir, { recursive: true })
  await mkdir(join(repoDir, 'scripts'), { recursive: true })
  await mkdir(stubsDir, { recursive: true })

  gitIn(originDir, ['init', '--bare', '--initial-branch=main'])
  gitIn(repoDir, ['init', '--initial-branch=main'])
  gitIn(repoDir, ['config', 'user.email', 'test-drill@example.com'])
  gitIn(repoDir, ['config', 'user.name', 'Release Drill Bot'])
  gitIn(repoDir, ['remote', 'add', 'origin', originDir])

  await writeFile(join(repoDir, '.gitignore'), 'dist/\n.build/\nscripts/testing\n', 'utf8')
  const minimalPlist = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>org.agentdeck.t3control</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
</dict>
</plist>
`
  await writeFile(join(repoDir, 'Info.plist'), minimalPlist, 'utf8')
  await copyFile(realReleaseScript, join(repoDir, 'scripts/release.sh'))
  await chmod(join(repoDir, 'scripts/release.sh'), 0o755)
  await symlink(realTestingDir, join(repoDir, 'scripts/testing'))
  await symlink(join(worktreeRoot, 'docs'), join(repoDir, 'docs'))
  await writeFile(join(repoDir, '.gitignore'), 'dist/\n.build/\nscripts/testing\ndocs\n', 'utf8')

  gitIn(repoDir, ['add', '.gitignore', 'Info.plist', 'scripts/release.sh'])
  gitIn(repoDir, ['commit', '-m', 'chore: initial baseline commit'])
  gitIn(repoDir, ['push', '-u', 'origin', 'main'])

  const headCommit = gitIn(repoDir, ['rev-parse', 'HEAD'])
  const commitCount = gitIn(repoDir, ['rev-list', '--count', 'HEAD'])

  const buildLogPath = join(stubsDir, 'build-invocations.log')
  const ghLogPath = join(stubsDir, 'gh-invocations.log')
  const nodeRunLogPath = join(stubsDir, 'node-runner-versions.log')

  // Fake build.sh that injects --version and --build into dist/AgentDeck.app ONLY (never mutates repo Info.plist)
  const fakeBuildPath = join(stubsDir, 'fake-build.sh')
  await writeFile(fakeBuildPath, `#!/bin/bash
set -euo pipefail
echo "build:$*" >> "${buildLogPath}"
VER=""
BLD=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --version) VER="$2"; shift 2 ;;
    --build) BLD="$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [ -z "$VER" ] || [ -z "$BLD" ]; then
  echo "fake-build.sh requires --version and --build" >&2
  exit 1
fi
rm -rf dist/AgentDeck.app
mkdir -p dist/AgentDeck.app/Contents/MacOS dist/AgentDeck.app/Contents/Resources/agent-monitor/runtime/bin
cat <<'BIN' > dist/AgentDeck.app/Contents/MacOS/AgentDeck
#!/bin/sh
exit 0
BIN
chmod +x dist/AgentDeck.app/Contents/MacOS/AgentDeck
cp Info.plist dist/AgentDeck.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString \${VER#v}" dist/AgentDeck.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion \${BLD}" dist/AgentDeck.app/Contents/Info.plist
ln -sf "${process.execPath}" dist/AgentDeck.app/Contents/Resources/agent-monitor/runtime/bin/node
`, 'utf8')
  await chmod(fakeBuildPath, 0o755)

  const fakeCodesignPath = join(stubsDir, 'fake-codesign')
  await writeFile(fakeCodesignPath, `#!/bin/sh\nexit 0\n`, 'utf8')
  await chmod(fakeCodesignPath, 0o755)

  const fakeGhPath = join(stubsDir, 'fake-gh')
  await writeFile(fakeGhPath, `#!/bin/bash
echo "gh:$*" >> "${ghLogPath}"
exit 0
`, 'utf8')
  await chmod(fakeGhPath, 0o755)

  const matrix = await loadSupportedAcceptanceMatrix()
  const matrixEntriesJson = JSON.stringify(matrix.entries.map(e => ({
    entryKey: e.entryKey,
    manifestHarness: e.manifestHarness,
    runnerHarness: e.runnerHarness,
    entryId: e.entryId,
    status: 'passed',
  })))

  const prMode = options.prMode ?? 'pass'
  const fakePrGatePath = join(stubsDir, 'fake-pr-gate.mjs')
  await writeFile(fakePrGatePath, `#!/usr/bin/env node
import { execFileSync } from 'node:child_process'
import { mkdir, writeFile } from 'node:fs/promises'
import { dirname } from 'node:path'

const args = process.argv.slice(2)
const jsonOutIdx = args.indexOf('--json-out')
const outPath = jsonOutIdx >= 0 ? args[jsonOutIdx + 1] : '.build/test-results/pr-gate/pr-gate-report.json'
const commit = execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).trim()
const mode = ${JSON.stringify(prMode)}
const passed = mode === 'pass'
const report = {
  schemaVersion: 1,
  kind: 'pr_full_l1_l3_gate',
  commit,
  overallStatus: passed ? 'passed' : 'failed',
  exitCode: passed ? 0 : 1,
  selection: {
    mode: mode === 'partial' ? 'affected' : 'pr_full_l1_l3',
    layers: ['L1', 'L2', 'L3', 'node'],
    requiredSuites: ${JSON.stringify(DEFAULT_PR_REQUIRED_SUITES)},
    isPartial: mode === 'partial',
    fullPassProof: passed,
    l4ExecutedInPr: false,
  },
  summary: {
    total: 5, passed: passed ? 5 : 4, failed: passed ? 0 : 1,
    skipped: 0, not_started: 0, interrupted: 0, environment_error: 0, flaky: 0,
    suitesTotal: 5, suitesPassed: passed ? 5 : 4, suitesFailed: passed ? 0 : 1, suitesMissing: 0,
  },
  suites: ${JSON.stringify(DEFAULT_PR_REQUIRED_SUITES)}.map((id, i) => ({
    id, status: !passed && i === 0 ? 'failed' : 'passed',
  })),
  cases: ${JSON.stringify(DEFAULT_PR_REQUIRED_SUITES)}.map((id, i) => ({
    id: id + ':case', suite: id, status: !passed && i === 0 ? 'failed' : 'passed',
  })),
  failures: passed ? [] : [{ code: 'suite_failed', message: 'simulated PR gate failure' }],
}
await mkdir(dirname(outPath), { recursive: true })
await writeFile(outPath, JSON.stringify(report, null, 2) + '\\n', 'utf8')
process.exit(passed ? 0 : 1)
`, 'utf8')
  await chmod(fakePrGatePath, 0o755)

  const l4Mode = options.l4Mode ?? 'pass'
  const fakeL4GatePath = join(stubsDir, 'fake-l4-gate.mjs')
  await writeFile(fakeL4GatePath, `#!/usr/bin/env node
import { execFileSync } from 'node:child_process'
import { mkdir, writeFile } from 'node:fs/promises'
import { dirname } from 'node:path'

const args = process.argv.slice(2)
const outIdx = args.indexOf('--report-out')
const outPath = outIdx >= 0 ? args[outIdx + 1] : '.build/test-results/l4-release-gate.json'
const commitIdx = args.indexOf('--commit')
const commit = commitIdx >= 0 ? args[commitIdx + 1] : execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).trim()
const mode = ${JSON.stringify(l4Mode)}
const passed = mode === 'pass'
const report = {
  schemaVersion: '1.0',
  kind: 'l4-release-gate',
  commit,
  overallStatus: mode === 'flaky' ? 'flaky' : (passed ? 'passed' : 'failed'),
  canPassReleaseGate: passed,
  exitCode: passed ? 0 : 1,
  requiredP0Workflows: ${JSON.stringify(REQUIRED_P0_WORKFLOWS.map(w => ({ id: w.id, container: w.container })))}.map((w, i) => ({
    ...w,
    status: mode === 'flaky' && i === 0 ? 'flaky' : (passed ? 'passed' : 'failed'),
    stable: passed,
  })),
  stability: { requestedRepeats: 1, completedRepeats: 1, allRepeatsPassed: passed },
  failures: passed || mode === 'flaky' ? [] : [{ caseId: 'p0:fail' }],
  flakyCases: mode === 'flaky' ? [{ caseId: 'p0:flaky' }] : [],
  environmentErrors: [],
  skippedOrIncomplete: [],
}
await mkdir(dirname(outPath), { recursive: true })
await writeFile(outPath, JSON.stringify(report, null, 2) + '\\n', 'utf8')
process.exit(passed ? 0 : 1)
`, 'utf8')
  await chmod(fakeL4GatePath, 0o755)

  const fakePkgVerifyPath = join(stubsDir, 'fake-package-verify.mjs')
  await writeFile(fakePkgVerifyPath, `#!/usr/bin/env node
import { createHash } from 'node:crypto'
import { appendFile, mkdir, readFile, writeFile } from 'node:fs/promises'
import { basename, dirname } from 'node:path'

const args = process.argv.slice(2)
const getArg = flag => {
  const i = args.indexOf(flag)
  return i >= 0 ? args[i + 1] : null
}
const zipPath = getArg('--zip')
const commit = getArg('--commit')
const version = getArg('--expected-version')
const build = getArg('--expected-build')
const expectedSha = getArg('--expected-sha256')
const reportOut = getArg('--report-out')
const expectedNodeVersion = (getArg('--expected-node-version') || process.version).replace(/^v/, '')
const runnerNodeVersion = process.version.replace(/^v/, '')
await appendFile(${JSON.stringify(nodeRunLogPath)}, 'pkg:' + runnerNodeVersion + '\\n', 'utf8')

const zipSha256 = createHash('sha256').update(await readFile(zipPath)).digest('hex')
const nodeMatches = runnerNodeVersion === expectedNodeVersion
const ok = nodeMatches && (!expectedSha || zipSha256 === expectedSha)
const report = {
  schemaVersion: 1,
  ok,
  failedStep: ok ? null : (nodeMatches ? 'source_and_sha256' : 'verify_bundled_node'),
  candidate: {
    commit,
    source: getArg('--source') || 'local-release',
    zipPath,
    zipFilename: basename(zipPath),
    zipSha256,
    expectedSha256: expectedSha,
    expectedVersion: version,
    expectedBuild: build,
    actualVersion: version,
    actualBuild: build,
    actualBundleId: 'org.agentdeck.t3control',
    runnerNodeVersion,
    bundledNodeVersion: expectedNodeVersion,
  },
  steps: ${JSON.stringify(REQUIRED_PACKAGE_VERIFICATION_STEPS)}.map(id => ({
    id,
    status: !ok && id === (nodeMatches ? 'source_and_sha256' : 'verify_bundled_node') ? 'failed' : 'passed',
  })),
}
if (reportOut) {
  await mkdir(dirname(reportOut), { recursive: true })
  await writeFile(reportOut, JSON.stringify(report, null, 2) + '\\n', 'utf8')
}
process.exit(ok ? 0 : 1)
`, 'utf8')
  await chmod(fakePkgVerifyPath, 0o755)

  const accMode = options.accMode ?? 'pass'
  const swapZipAfterAcceptance = Boolean(options.swapZipAfterAcceptance)
  const fakeAcceptancePath = join(stubsDir, 'fake-acceptance.mjs')
  await writeFile(fakeAcceptancePath, `#!/usr/bin/env node
import { createHash } from 'node:crypto'
import { appendFile, mkdir, readFile, writeFile } from 'node:fs/promises'
import { basename, dirname } from 'node:path'

const args = process.argv.slice(2)
const getArg = flag => {
  const i = args.indexOf(flag)
  return i >= 0 ? args[i + 1] : null
}
const zipPath = getArg('--zip')
const releaseTaskId = getArg('--release-task-id')
const commit = getArg('--commit')
const version = getArg('--expected-version')
const build = getArg('--expected-build')
const reportOut = getArg('--report-out')
const runnerNodeVersion = process.version.replace(/^v/, '')
await appendFile(${JSON.stringify(nodeRunLogPath)}, 'acc:' + runnerNodeVersion + '\\n', 'utf8')

const zipSha256 = createHash('sha256').update(await readFile(zipPath)).digest('hex')
const mode = ${JSON.stringify(accMode)}
const entries = ${matrixEntriesJson}
let overallStatus = 'passed'
let exitCode = 0
if (mode === 'environment_blocked') {
  overallStatus = 'environment_blocked'
  exitCode = 4
  entries[0].status = 'environment_blocked'
} else if (mode === 'functional_failure') {
  overallStatus = 'functional_failure'
  exitCode = 1
  entries[0].status = 'functional_failure'
} else if (mode === 'manual_skip') {
  overallStatus = 'manual_skip'
  exitCode = 0
}
const passed = overallStatus === 'passed'
const report = {
  schemaVersion: 1,
  kind: 'multi-agent-release-acceptance',
  releaseTaskId,
  taskId: releaseTaskId,
  overallStatus,
  exitCode,
  manualSkip: mode === 'manual_skip',
  candidate: {
    commit,
    version,
    build,
    bundleId: 'org.agentdeck.t3control',
    zipSha256,
    source: getArg('--source') || 'local-release',
    zipFilename: basename(zipPath),
    bundledNodeVersion: runnerNodeVersion,
  },
  preflight: { status: 'passed', checks: [] },
  requiredEntriesCount: entries.length,
  observedEntriesCount: entries.length,
  allRequiredEntriesPassed: passed,
  missingEntries: [],
  entries,
  multiAgentConcurrency: { status: 'passed', violations: [] },
  cleanup: { ok: true, dailyDataUntouched: true, leftoverPaths: [], leftoverPids: [], mutatedPersonalPaths: [] },
  budget: { withinLimits: true },
  releaseDecision: {
    canRelease: passed,
    blocksRelease: mode === 'functional_failure',
    manualSkipAllowed: mode === 'environment_blocked',
    reasons: passed ? [] : [mode],
  },
}
if (reportOut) {
  await mkdir(dirname(reportOut), { recursive: true })
  await writeFile(reportOut, JSON.stringify(report, null, 2) + '\\n', 'utf8')
}
if (${JSON.stringify(swapZipAfterAcceptance)}) {
  await writeFile(zipPath, Buffer.from('PK\\x03\\x04swapped-zip-right-before-publish'))
}
process.exit(exitCode)
`, 'utf8')
  await chmod(fakeAcceptancePath, 0o755)

  const baseEnv = {
    ...process.env,
    AGENTDECK_BUILD_CMD: fakeBuildPath,
    AGENTDECK_CODESIGN_BIN: fakeCodesignPath,
    AGENTDECK_GH_BIN: fakeGhPath,
    AGENTDECK_PR_GATE_SCRIPT: fakePrGatePath,
    AGENTDECK_L4_GATE_SCRIPT: fakeL4GatePath,
    AGENTDECK_PACKAGE_VERIFY_SCRIPT: fakePkgVerifyPath,
    AGENTDECK_ACCEPTANCE_SCRIPT: fakeAcceptancePath,
  }

  return {
    sandbox,
    originDir,
    repoDir,
    stubsDir,
    headCommit,
    commitCount,
    buildLogPath,
    ghLogPath,
    nodeRunLogPath,
    baseEnv,
    runRelease(args, extraEnv = {}) {
      return spawnSync('bash', ['scripts/release.sh', ...args], {
        cwd: repoDir,
        env: { ...baseEnv, ...extraEnv },
        encoding: 'utf8',
      })
    },
    originTags() {
      return gitIn(originDir, ['tag', '-l']).split('\n').filter(Boolean)
    },
    async readLog(path) {
      try {
        return (await readFile(path, 'utf8')).trim().split('\n').filter(Boolean)
      } catch {
        return []
      }
    },
    cleanup: () => rm(sandbox, { recursive: true, force: true }),
  }
}

test('release.sh: formal release rejects --skip-tests and GitHub manual-skip; --dry-run allows --skip-tests without mutating Info.plist', async () => {
  const env = await createIsolatedReleaseRepo()
  try {
    // 1. Formal release with --skip-tests -> explicitly rejected
    const formalSkip = env.runRelease(['0.2.1', '--skip-tests'])
    assert.notEqual(formalSkip.status, 0, 'formal release must reject --skip-tests')
    assert.match(formalSkip.stderr + formalSkip.stdout, /skip-tests|dry-run/i)
    assert.deepEqual(await env.readLog(env.buildLogPath), [])
    assert.deepEqual(env.originTags(), [])
    assert.deepEqual(await env.readLog(env.ghLogPath), [])

    // 2. Drill mode with --skip-tests -> explicitly rejected
    const drillSkip = env.runRelease(['0.2.1', '--drill', '--skip-tests'])
    assert.notEqual(drillSkip.status, 0, 'drill mode must reject --skip-tests')
    assert.deepEqual(await env.readLog(env.buildLogPath), [])

    // 3. Formal release with GitHub manual-skip flag or env -> explicitly rejected
    const manualSkipFlag = env.runRelease(['0.2.1', '--manual-skip'])
    assert.notEqual(manualSkipFlag.status, 0, 'formal release must reject --manual-skip')
    assert.match(manualSkipFlag.stderr + manualSkipFlag.stdout, /manual.?skip|GitHub/i)

    const manualSkipEnv = env.runRelease(['0.2.1', '--drill'], { AGENTDECK_MANUAL_SKIP_APPROVAL: 'approved-in-github' })
    assert.notEqual(manualSkipEnv.status, 0, 'formal/drill release must reject AGENTDECK_MANUAL_SKIP_APPROVAL')
    assert.deepEqual(env.originTags(), [])

    // 4. --dry-run --skip-tests -> allowed for local trial build, never mutates repo Info.plist or pushes
    const dryRunSkip = env.runRelease(['0.2.1', '--dry-run', '--skip-tests'])
    assert.equal(dryRunSkip.status, 0, dryRunSkip.stderr + dryRunSkip.stdout)
    assert.equal(gitIn(env.repoDir, ['rev-parse', 'HEAD']), env.headCommit)
    assert.equal(gitIn(env.repoDir, ['status', '--porcelain']), '')
    assert.deepEqual(env.originTags(), [])
    assert.deepEqual(await env.readLog(env.ghLogPath), [])
  } finally {
    await env.cleanup()
  }
})

test('release.sh: happy-path --drill verifies exact tested commit (zero Info.plist commit), single build, bundled-Node match, and exact upload ZIP SHA-256 without publishing', async () => {
  const env = await createIsolatedReleaseRepo()
  try {
    const verdictPath = join(env.sandbox, 'happy-verdict.json')
    const run = env.runRelease(['0.2.1', '--drill', '--verdict-out', verdictPath])
    assert.equal(run.status, 0, run.stderr + run.stdout)

    // Exact tested commit preserved — zero post-test Info.plist commit!
    assert.equal(gitIn(env.repoDir, ['rev-parse', 'HEAD']), env.headCommit)
    assert.equal(gitIn(env.repoDir, ['status', '--porcelain']), '')
    const repoPlist = await readFile(join(env.repoDir, 'Info.plist'), 'utf8')
    assert.match(repoPlist, /<string>0\.1\.0<\/string>/, 'repo Info.plist must remain untouched')

    // Built ONCE with --version and --build (zero rebuild before publish!)
    const builds = await env.readLog(env.buildLogPath)
    assert.equal(builds.length, 1, `expected exactly 1 build invocation, got ${JSON.stringify(builds)}`)
    assert.match(builds[0], /--version 0\.2\.1/)
    assert.match(builds[0], new RegExp(`--build ${env.commitCount}`))

    // Package check & real-agent acceptance ran with bundled Node version
    const nodeLogs = await env.readLog(env.nodeRunLogPath)
    const expectedVer = process.version.replace(/^v/, '')
    assert.ok(nodeLogs.includes(`pkg:${expectedVer}`), `expected pkg:${expectedVer} in ${JSON.stringify(nodeLogs)}`)
    assert.ok(nodeLogs.includes(`acc:${expectedVer}`), `expected acc:${expectedVer} in ${JSON.stringify(nodeLogs)}`)

    // Structured verdict proves upload ZIP SHA-256 == verified ZIP SHA-256 and nothing was published
    const verdict = JSON.parse(await readFile(verdictPath, 'utf8'))
    assert.equal(verdict.eligible, true)
    assert.equal(verdict.published, false)
    assert.equal(verdict.tagPushed, false)
    assert.equal(verdict.candidate.commit, env.headCommit)
    assert.equal(verdict.candidate.gitHeadCommit, env.headCommit)
    assert.equal(verdict.candidate.version, '0.2.1')
    assert.equal(verdict.candidate.build, env.commitCount)
    assert.equal(verdict.candidate.actualUploadZipSha256, verdict.candidate.expectedZipSha256)
    assert.equal(verdict.candidate.sha256SumsDigest, verdict.candidate.actualUploadZipSha256)

    // Zero tags pushed, zero GitHub release created
    assert.deepEqual(env.originTags(), [])
    const ghCalls = await env.readLog(env.ghLogPath)
    assert.equal(ghCalls.some(c => c.includes('release create')), false, JSON.stringify(ghCalls))
  } finally {
    await env.cleanup()
  }
})

test('release.sh: drills block release without pushing tags on swapped ZIP, failed L1-L3, flaky L4, blocked/failed/stale acceptance, or Node mismatch', async () => {
  // 1. Swapped ZIP right before publish
  {
    const env = await createIsolatedReleaseRepo({ swapZipAfterAcceptance: true })
    try {
      const verdictPath = join(env.sandbox, 'swapped-verdict.json')
      const run = env.runRelease(['0.2.1', '--drill', '--verdict-out', verdictPath])
      assert.notEqual(run.status, 0, 'swapped ZIP must fail drill')
      const verdict = JSON.parse(await readFile(verdictPath, 'utf8'))
      assert.equal(verdict.eligible, false)
      assert.ok(verdict.blockedReasons.some(r => r.code === 'upload_zip_sha256_mismatch'))
      assert.deepEqual(env.originTags(), [])
      assert.deepEqual(await env.readLog(env.ghLogPath), [])
    } finally {
      await env.cleanup()
    }
  }

  // 2. Failed PR gate (L1-L3) blocks BEFORE building/packaging
  {
    const env = await createIsolatedReleaseRepo({ prMode: 'fail' })
    try {
      const run = env.runRelease(['0.2.1', '--drill'])
      assert.notEqual(run.status, 0, 'failed L1-L3 must block release')
      assert.deepEqual(await env.readLog(env.buildLogPath), [], 'must not build when L1-L3 fails')
      assert.deepEqual(env.originTags(), [])
    } finally {
      await env.cleanup()
    }
  }

  // 3. Flaky L4 gate blocks BEFORE building/packaging
  {
    const env = await createIsolatedReleaseRepo({ l4Mode: 'flaky' })
    try {
      const run = env.runRelease(['0.2.1', '--drill'])
      assert.notEqual(run.status, 0, 'flaky L4 must block release')
      assert.deepEqual(await env.readLog(env.buildLogPath), [], 'must not build when L4 is flaky')
      assert.deepEqual(env.originTags(), [])
    } finally {
      await env.cleanup()
    }
  }

  // 4. Environment-blocked real-agent acceptance blocks local formal drill
  {
    const env = await createIsolatedReleaseRepo({ accMode: 'environment_blocked' })
    try {
      const verdictPath = join(env.sandbox, 'blocked-acc-verdict.json')
      const run = env.runRelease(['0.2.1', '--drill', '--verdict-out', verdictPath])
      assert.notEqual(run.status, 0, 'environment_blocked acceptance must block local formal release')
      assert.deepEqual(env.originTags(), [])
      assert.deepEqual(await env.readLog(env.ghLogPath), [])
    } finally {
      await env.cleanup()
    }
  }

  // 5. Stale --acceptance-report from a different ZIP/commit is rejected at final eligibility gate
  {
    const env = await createIsolatedReleaseRepo()
    try {
      const staleReportPath = join(env.sandbox, 'stale-acceptance.json')
      const matrix = await loadSupportedAcceptanceMatrix()
      await writeFile(staleReportPath, JSON.stringify({
        schemaVersion: 1,
        kind: 'multi-agent-release-acceptance',
        releaseTaskId: 'stale-task-000',
        overallStatus: 'passed',
        exitCode: 0,
        candidate: {
          commit: 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef',
          version: '0.2.1',
          build: env.commitCount,
          zipSha256: '0'.repeat(64),
          bundledNodeVersion: process.version.replace(/^v/, ''),
        },
        preflight: { status: 'passed' },
        allRequiredEntriesPassed: true,
        missingEntries: [],
        entries: matrix.entries.map(e => ({ entryKey: e.entryKey, status: 'passed' })),
        multiAgentConcurrency: { status: 'passed', violations: [] },
        cleanup: { ok: true, dailyDataUntouched: true },
        budget: { withinLimits: true },
        releaseDecision: { canRelease: true, blocksRelease: false },
      }), 'utf8')

      const verdictPath = join(env.sandbox, 'stale-verdict.json')
      const run = env.runRelease(['0.2.1', '--drill', '--acceptance-report', staleReportPath, '--verdict-out', verdictPath])
      assert.notEqual(run.status, 0, 'stale acceptance report must block drill')
      const verdict = JSON.parse(await readFile(verdictPath, 'utf8'))
      assert.equal(verdict.eligible, false)
      assert.ok(verdict.blockedReasons.some(r => r.code === 'acceptance_report_zip_sha256_mismatch'))
      assert.ok(verdict.blockedReasons.some(r => r.code === 'acceptance_report_commit_mismatch'))
      assert.deepEqual(env.originTags(), [])
      assert.deepEqual(await env.readLog(env.ghLogPath), [])
    } finally {
      await env.cleanup()
    }
  }

  // 6. Mismatched runner Node vs bundled Node inside ZIP blocks drill
  {
    const env = await createIsolatedReleaseRepo()
    try {
      const fakeMismatchedNode = join(env.stubsDir, 'fake-wrong-node')
      await writeFile(fakeMismatchedNode, `#!/bin/sh
if [ "$1" = "--version" ] || [ "$1" = "-v" ]; then
  echo "v22.99.99"
  exit 0
fi
exec "${process.execPath}" "$@"
`, 'utf8')
      await chmod(fakeMismatchedNode, 0o755)

      const run = env.runRelease(['0.2.1', '--drill'], { AGENTDECK_RELEASE_NODE: fakeMismatchedNode })
      assert.notEqual(run.status, 0, 'mismatched Node version must block release')
      assert.match(run.stderr + run.stdout, /node|version|mismatch/i)
      assert.deepEqual(env.originTags(), [])
      assert.deepEqual(await env.readLog(env.ghLogPath), [])
    } finally {
      await env.cleanup()
    }
  }

  // 7. Even in formal mode (not --drill), swapped ZIP or manual_skip acceptance blocks BEFORE git push/tag or gh release create
  for (const formalCase of [
    { name: 'swapped_zip_formal', opts: { swapZipAfterAcceptance: true }, expectedCode: 'upload_zip_sha256_mismatch' },
    { name: 'manual_skip_formal', opts: { accMode: 'manual_skip' }, expectedCode: 'github_manual_skip_forbidden_locally' },
    { name: 'functional_failure_formal', opts: { accMode: 'functional_failure' }, expectedCode: 'acceptance_functional_failure' },
  ]) {
    const env = await createIsolatedReleaseRepo(formalCase.opts)
    try {
      const verdictPath = join(env.sandbox, `${formalCase.name}-verdict.json`)
      const run = env.runRelease(['0.2.1', '--verdict-out', verdictPath])
      assert.notEqual(run.status, 0, `${formalCase.name} must block formal release`)
      const verdict = JSON.parse(await readFile(verdictPath, 'utf8'))
      assert.equal(verdict.eligible, false)
      assert.ok(
        verdict.blockedReasons.some(r => r.code === formalCase.expectedCode),
        `${formalCase.name} expected ${formalCase.expectedCode}, got ${JSON.stringify(verdict.blockedReasons)}`,
      )
      assert.equal(gitIn(env.repoDir, ['rev-parse', 'HEAD']), env.headCommit)
      assert.deepEqual(env.originTags(), [], `${formalCase.name} must never push tag`)
      const ghCalls = await env.readLog(env.ghLogPath)
      assert.equal(ghCalls.some(c => c.includes('release create')), false, `${formalCase.name} must never publish`)
    } finally {
      await env.cleanup()
    }
  }
})
