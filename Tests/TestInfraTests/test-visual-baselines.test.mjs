import assert from 'node:assert/strict'
import { execFile } from 'node:child_process'
import { createHash } from 'node:crypto'
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'

import { renderHtmlReport } from '../../scripts/testing/html-report.mjs'
import { reconcileRun } from '../../scripts/testing/reconcile.mjs'
import { sanitizeReport } from '../../scripts/testing/sanitize.mjs'

const execFileAsync = promisify(execFile)
const repoRoot = fileURLToPath(new URL('../../', import.meta.url))
const promoteScriptPath = join(repoRoot, 'scripts/testing/promote-visual-baselines.mjs')

function sha256(buf) {
  return createHash('sha256').update(buf).digest('hex')
}

test('reconcileRun + sanitizeReport + renderHtmlReport link visual baseline, actual, diff images and reproduce command without personal paths', async () => {
  const manifest = {
    schemaVersion: 1,
    commit: 'abc1234',
    status: 'ok',
    selection: { suites: ['swift:AgentDeckComponentTests'], layers: ['L3'], filter: null },
    suites: [
      {
        id: 'swift:AgentDeckComponentTests',
        runner: 'swift',
        target: 'AgentDeckComponentTests',
        status: 'ok',
        discoveredCount: 1,
        selectedCount: 1,
      },
    ],
    cases: [
      {
        id: 'swift:AgentDeckComponentTests:VisualBaselineComponentTests/testDashboardVisualBaselinesLightAndDark',
        suite: 'swift:AgentDeckComponentTests',
        runner: 'swift',
        target: 'AgentDeckComponentTests',
        container: 'VisualBaselineComponentTests',
        name: 'testDashboardVisualBaselinesLightAndDark',
        swiftIdentifier: 'AgentDeckComponentTests.VisualBaselineComponentTests/testDashboardVisualBaselinesLightAndDark',
      },
    ],
  }

  const suiteExecutions = [
    {
      id: 'swift:AgentDeckComponentTests',
      runner: 'swift',
      exitCode: 1,
      signal: null,
      spawnError: null,
      stdout: '',
      stderr: '',
      events: [
        {
          type: 'case_start',
          timestamp: '2026-12-21T07:00:00.000Z',
          swiftIdentifier: 'AgentDeckComponentTests.VisualBaselineComponentTests/testDashboardVisualBaselinesLightAndDark',
        },
        {
          type: 'case_visual_diff',
          timestamp: '2026-12-21T07:00:01.000Z',
          swiftIdentifier: 'AgentDeckComponentTests.VisualBaselineComponentTests/testDashboardVisualBaselinesLightAndDark',
          snapshotName: 'dashboard.light',
          status: 'mismatch',
          baselinePath: '.build/test-results/visual-diffs/dashboard.light/baseline.png',
          actualPath: '.build/test-results/visual-diffs/dashboard.light/actual.png',
          diffPath: '.build/test-results/visual-diffs/dashboard.light/diff.png',
          changedPixels: 1420,
          totalPixels: 1539200,
          reproduceCommand: "./test.sh --layer L3 --filter 'VisualBaselineComponentTests/testDashboardVisualBaselinesLightAndDark'",
        },
        {
          type: 'case_issue',
          timestamp: '2026-12-21T07:00:01.100Z',
          swiftIdentifier: 'AgentDeckComponentTests.VisualBaselineComponentTests/testDashboardVisualBaselinesLightAndDark',
          issueType: 'assertionFailure',
          isFailure: true,
          compactDescription: 'Visual mismatch for dashboard.light at /Users/alice/secret/repo/.build/test-results/visual-diffs/dashboard.light/diff.png',
        },
        {
          type: 'case_finish',
          timestamp: '2026-12-21T07:00:01.200Z',
          swiftIdentifier: 'AgentDeckComponentTests.VisualBaselineComponentTests/testDashboardVisualBaselinesLightAndDark',
          outcome: 'failed',
          durationMs: 1200,
        },
      ],
    },
  ]

  const rawReport = reconcileRun({ manifest, suiteExecutions })
  const sanitized = sanitizeReport(rawReport, { cwd: '/Users/alice/secret/repo', homeDir: '/Users/alice' })
  const failedCase = sanitized.cases[0]

  assert.equal(failedCase.status, 'failed')
  assert.ok(Array.isArray(failedCase.visualDiffs), 'reconciled case must expose visualDiffs array')
  assert.equal(failedCase.visualDiffs.length, 1)
  assert.equal(failedCase.visualDiffs[0].snapshotName, 'dashboard.light')
  assert.equal(failedCase.visualDiffs[0].baselinePath, '.build/test-results/visual-diffs/dashboard.light/baseline.png')
  assert.equal(failedCase.visualDiffs[0].actualPath, '.build/test-results/visual-diffs/dashboard.light/actual.png')
  assert.equal(failedCase.visualDiffs[0].diffPath, '.build/test-results/visual-diffs/dashboard.light/diff.png')
  assert.equal(failedCase.visualDiffs[0].changedPixels, 1420)

  const html = renderHtmlReport(sanitized)
  assert.ok(!html.includes('/Users/alice'), 'HTML report must not leak personal user paths')
  assert.ok(html.includes('data-visual-diff="dashboard.light"'), 'HTML report must render visual diff comparison section')
  assert.ok(html.includes('baseline.png'))
  assert.ok(html.includes('actual.png'))
  assert.ok(html.includes('diff.png'))
  assert.ok(html.includes('1420'))
})

test('promote-visual-baselines rejects missing or automated approver and promotes only verified candidates with explicit human approval', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-promote-visual-'))
  try {
    const candidatesDir = join(workDir, 'candidates')
    const baselinesDir = join(workDir, 'baselines')
    await mkdir(candidatesDir, { recursive: true })
    await mkdir(baselinesDir, { recursive: true })

    const oldBaseline = Buffer.from('OLD-PNG-BYTES')
    const newCandidate = Buffer.from('NEW-CANDIDATE-PNG-BYTES')
    await writeFile(join(baselinesDir, 'dashboard.light.png'), oldBaseline)
    await writeFile(join(candidatesDir, 'dashboard.light.png'), newCandidate)

    const candidatesManifest = {
      schemaVersion: 1,
      generatedAt: '2026-12-21T07:00:00.000Z',
      environment: {
        osName: 'macOS',
        osMajorVersion: 27,
        architecture: 'arm64',
        backingScale: 2,
        colorSpace: 'sRGB',
        localeIdentifier: 'zh_CN',
        timeZoneIdentifier: 'UTC',
        referenceTimestamp: '2026-12-21T07:00:00.000Z',
        animationsDisabled: true,
      },
      promoteCommand: 'node scripts/testing/promote-visual-baselines.mjs --approved-by <your-name>',
      candidates: [
        {
          id: 'dashboard.light',
          surface: 'dashboard',
          variant: 'light',
          status: 'changed',
          candidateFile: 'dashboard.light.png',
          baselineFile: 'dashboard.light.png',
          diffFile: null,
          logicalWidth: 1040,
          logicalHeight: 740,
          pixelWidth: 2080,
          pixelHeight: 1480,
          backingScale: 2,
          appearance: 'light',
          candidateSha256: sha256(newCandidate),
          baselineSha256: sha256(oldBaseline),
          changedPixels: 120,
          totalPixels: 2080 * 1480,
          description: 'Dashboard light mode',
        },
      ],
    }
    await writeFile(join(candidatesDir, 'candidates-manifest.json'), JSON.stringify(candidatesManifest, null, 2))

    // 1. Missing --approved-by MUST fail and leave baseline untouched
    await assert.rejects(
      execFileAsync(process.execPath, [
        promoteScriptPath,
        '--candidates-dir', candidatesDir,
        '--baselines-dir', baselinesDir,
      ]),
      /approved-by/i,
    )
    assert.deepEqual(await readFile(join(baselinesDir, 'dashboard.light.png')), oldBaseline)

    // 2. Automated placeholder approver ("agent", "bot", "ci") MUST be rejected
    await assert.rejects(
      execFileAsync(process.execPath, [
        promoteScriptPath,
        '--candidates-dir', candidatesDir,
        '--baselines-dir', baselinesDir,
        '--approved-by', 'agent',
      ]),
      /human reviewer/i,
    )
    assert.deepEqual(await readFile(join(baselinesDir, 'dashboard.light.png')), oldBaseline)

    // 3. --dry-run MUST preview without mutating baseline
    const dryRes = await execFileAsync(process.execPath, [
      promoteScriptPath,
      '--candidates-dir', candidatesDir,
      '--baselines-dir', baselinesDir,
      '--approved-by', 'Zeki',
      '--dry-run',
      '--json',
    ])
    const dryPayload = JSON.parse(dryRes.stdout)
    assert.equal(dryPayload.dryRun, true)
    assert.equal(dryPayload.promoted.length, 1)
    assert.deepEqual(await readFile(join(baselinesDir, 'dashboard.light.png')), oldBaseline)

    // 4. Explicit human approval promotes candidate, updates manifest.json, and writes approval-log.json
    const promoteRes = await execFileAsync(process.execPath, [
      promoteScriptPath,
      '--candidates-dir', candidatesDir,
      '--baselines-dir', baselinesDir,
      '--approved-by', 'Zeki',
      '--note', 'Reviewed light dashboard baseline',
      '--json',
    ])
    const promotedPayload = JSON.parse(promoteRes.stdout)
    assert.equal(promotedPayload.dryRun, false)
    assert.equal(promotedPayload.approvedBy, 'Zeki')
    assert.deepEqual(await readFile(join(baselinesDir, 'dashboard.light.png')), newCandidate)

    const manifest = JSON.parse(await readFile(join(baselinesDir, 'manifest.json'), 'utf8'))
    assert.equal(manifest.approvedBy, 'Zeki')
    assert.equal(manifest.baselines.length, 1)
    assert.equal(manifest.baselines[0].sha256, sha256(newCandidate))

    const log = JSON.parse(await readFile(join(baselinesDir, 'approval-log.json'), 'utf8'))
    assert.equal(log.entries.length, 1)
    assert.equal(log.entries[0].approvedBy, 'Zeki')
    assert.equal(log.entries[0].note, 'Reviewed light dashboard baseline')

    // 5. Tampered candidate PNG fails SHA-256 integrity check and leaves baseline untouched
    await writeFile(join(candidatesDir, 'dashboard.light.png'), Buffer.from('CORRUPTED-PNG'))
    await assert.rejects(
      execFileAsync(process.execPath, [
        promoteScriptPath,
        '--candidates-dir', candidatesDir,
        '--baselines-dir', baselinesDir,
        '--approved-by', 'Zeki',
      ]),
      /SHA-256 mismatch/i,
    )
    assert.deepEqual(await readFile(join(baselinesDir, 'dashboard.light.png')), newCandidate)
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})

test('test-cli --help advertises --generate-visual-candidates option', async () => {
  const { stdout } = await execFileAsync(process.execPath, [
    join(repoRoot, 'scripts/testing/test-cli.mjs'),
    '--help',
  ])
  assert.ok(stdout.includes('--generate-visual-candidates'))
})

test('promote-visual-baselines maintains OS-keyed profiles so macos-27 and macos-15 coexist without colliding', async () => {
  const workDir = await mkdtemp(join(tmpdir(), 'agentdeck-promote-per-os-'))
  try {
    const candidates27Dir = join(workDir, 'candidates-27')
    const candidates15Dir = join(workDir, 'candidates-15')
    const baselinesDir = join(workDir, 'baselines')
    await mkdir(candidates27Dir, { recursive: true })
    await mkdir(candidates15Dir, { recursive: true })
    await mkdir(baselinesDir, { recursive: true })

    const png27 = Buffer.from('MACOS-27-DASHBOARD-LIGHT-PNG')
    const png15 = Buffer.from('MACOS-15-DASHBOARD-LIGHT-PNG')
    await writeFile(join(candidates27Dir, 'dashboard.light.png'), png27)
    await writeFile(join(candidates15Dir, 'dashboard.light.png'), png15)

    const makeManifest = (osMajorVersion, png) => ({
      schemaVersion: 1,
      generatedAt: '2026-12-21T07:00:00.000Z',
      environment: {
        osName: 'macOS',
        osMajorVersion,
        architecture: 'arm64',
        backingScale: 2,
        colorSpace: 'sRGB',
        localeIdentifier: 'zh_CN',
        timeZoneIdentifier: 'UTC',
        referenceTimestamp: '2026-12-21T07:00:00.000Z',
        animationsDisabled: true,
      },
      promoteCommand: 'node scripts/testing/promote-visual-baselines.mjs --approved-by <your-name>',
      candidates: [
        {
          id: 'dashboard.light',
          surface: 'dashboard',
          variant: 'light',
          status: 'new',
          candidateFile: 'dashboard.light.png',
          baselineFile: 'dashboard.light.png',
          diffFile: null,
          logicalWidth: 1040,
          logicalHeight: 740,
          pixelWidth: 2080,
          pixelHeight: 1480,
          backingScale: 2,
          appearance: 'light',
          candidateSha256: sha256(png),
          baselineSha256: null,
          changedPixels: 0,
          totalPixels: 2080 * 1480,
          description: 'Dashboard light mode',
        },
      ],
    })

    await writeFile(join(candidates27Dir, 'candidates-manifest.json'), JSON.stringify(makeManifest(27, png27), null, 2))
    await writeFile(join(candidates15Dir, 'candidates-manifest.json'), JSON.stringify(makeManifest(15, png15), null, 2))

    // 1. Promote macOS 27 first -> lands at root "." and registers environments["27"]
    await execFileAsync(process.execPath, [
      promoteScriptPath,
      '--candidates-dir', candidates27Dir,
      '--baselines-dir', baselinesDir,
      '--approved-by', 'ReviewerA',
      '--note', 'Approve macOS 27',
    ])
    assert.deepEqual(await readFile(join(baselinesDir, 'dashboard.light.png')), png27)

    // 2. Promote macOS 15 second -> lands in macos-15/ and registers environments["15"] WITHOUT clobbering macOS 27!
    await execFileAsync(process.execPath, [
      promoteScriptPath,
      '--candidates-dir', candidates15Dir,
      '--baselines-dir', baselinesDir,
      '--approved-by', 'ReviewerB',
      '--note', 'Approve macOS 15 CI',
    ])

    // Both PNG files coexist cleanly without colliding
    assert.deepEqual(await readFile(join(baselinesDir, 'dashboard.light.png')), png27)
    assert.deepEqual(await readFile(join(baselinesDir, 'macos-15', 'dashboard.light.png')), png15)

    const manifest = JSON.parse(await readFile(join(baselinesDir, 'manifest.json'), 'utf8'))
    assert.ok(manifest.environments && typeof manifest.environments === 'object', 'manifest must contain OS-keyed environments map')
    assert.equal(manifest.environments['27'].environment.osMajorVersion, 27)
    assert.equal(manifest.environments['27'].directory, '.')
    assert.equal(manifest.environments['27'].approvedBy, 'ReviewerA')
    assert.equal(manifest.environments['27'].baselines[0].sha256, sha256(png27))

    assert.equal(manifest.environments['15'].environment.osMajorVersion, 15)
    assert.equal(manifest.environments['15'].directory, 'macos-15')
    assert.equal(manifest.environments['15'].approvedBy, 'ReviewerB')
    assert.equal(manifest.environments['15'].baselines[0].sha256, sha256(png15))

    // Backwards-compatible top-level fields remain intact for primary root profile
    assert.equal(manifest.environment.osMajorVersion, 27)
    assert.equal(manifest.baselines[0].sha256, sha256(png27))
  } finally {
    await rm(workDir, { recursive: true, force: true })
  }
})
