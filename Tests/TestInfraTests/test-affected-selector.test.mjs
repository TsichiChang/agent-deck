import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdir, mkdtemp, readFile, rename, rm, unlink, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  collectGitChanges,
  formatAffectedRationaleText,
  selectAffectedTests,
} from '../../scripts/testing/affected.mjs'
import { buildManifest } from '../../scripts/testing/inventory.mjs'
import { discoverL4Suite } from '../../scripts/testing/l4-discovery.mjs'
import { runUnifiedTests } from '../../scripts/testing/runner.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const cliPath = fileURLToPath(new URL('../../scripts/testing/test-cli.mjs', import.meta.url))

function git(cwd, args) {
  const res = spawnSync('git', args, {
    cwd,
    encoding: 'utf8',
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: 'AgentDeck Test',
      GIT_AUTHOR_EMAIL: 'test@agentdeck.local',
      GIT_COMMITTER_NAME: 'AgentDeck Test',
      GIT_COMMITTER_EMAIL: 'test@agentdeck.local',
    },
  })
  assert.equal(res.status, 0, `git ${args.join(' ')} failed: ${res.stderr}\n${res.stdout}`)
  return res.stdout.trim()
}

async function writeRepoFile(repoDir, relPath, content) {
  const full = join(repoDir, relPath)
  await mkdir(dirname(full), { recursive: true })
  await writeFile(full, content, 'utf8')
}

async function initSampleGitRepo(t, initialFiles) {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-affected-git-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  git(dir, ['init', '-b', 'main'])
  for (const [relPath, content] of Object.entries(initialFiles)) {
    await writeRepoFile(dir, relPath, content)
  }
  git(dir, ['add', '-A'])
  git(dir, ['commit', '-m', 'initial commit on main'])
  return dir
}

test('collectGitChanges detects committed, staged, unstaged, added, deleted, renamed, and untracked files without silent drops', async t => {
  const dir = await initSampleGitRepo(t, {
    'Vendor/agent-monitor/src/adapters/codex.js': 'export const v = 1\n',
    'Sources/AgentDeckUI/SettingsView.swift': 'struct SettingsView {}\n',
    'Sources/AgentDeckUI/DashboardView.swift': 'struct DashboardView {}\n',
    'Sources/AgentDeckUI/OldPopover.swift': 'struct OldPopover {}\n',
    'Sources/AgentDeckUI/DeletedCommitted.swift': 'struct DeletedCommitted {}\n',
    'Sources/AgentDeckUI/DeletedUnstaged.swift': 'struct DeletedUnstaged {}\n',
    'Sources/AgentDeckUI/StagedRenameOld.swift': 'struct StagedRenameOld { let x = 1; let y = 2 }\n',
  })

  git(dir, ['checkout', '-b', 'feature/test-changes'])

  // 1. Committed changes: modify, add, delete, rename
  await writeRepoFile(dir, 'Vendor/agent-monitor/src/adapters/codex.js', 'export const v = 2\n')
  await writeRepoFile(dir, 'Sources/AgentDeckUI/AddedCommitted.swift', 'struct AddedCommitted {}\n')
  await unlink(join(dir, 'Sources/AgentDeckUI/DeletedCommitted.swift'))
  await rename(
    join(dir, 'Sources/AgentDeckUI/OldPopover.swift'),
    join(dir, 'Sources/AgentDeckUI/MenuBarPopoverView.swift'),
  )
  git(dir, ['add', '-A'])
  git(dir, ['commit', '-m', 'committed changes'])

  // 2. Staged changes: modify, add, rename
  await writeRepoFile(dir, 'Sources/AgentDeckUI/SettingsView.swift', 'struct SettingsView { let staged = true }\n')
  await writeRepoFile(dir, 'Sources/AgentDeckUI/AddedStaged.swift', 'struct AddedStaged {}\n')
  await rename(
    join(dir, 'Sources/AgentDeckUI/StagedRenameOld.swift'),
    join(dir, 'Sources/AgentDeckUI/StagedRenameNew.swift'),
  )
  git(dir, ['add', '-A'])

  // 3. Unstaged changes: modify, delete
  await writeRepoFile(dir, 'Sources/AgentDeckUI/DashboardView.swift', 'struct DashboardView { let unstaged = true }\n')
  await unlink(join(dir, 'Sources/AgentDeckUI/DeletedUnstaged.swift'))

  // 4. Untracked new file
  await writeRepoFile(dir, 'Sources/AgentDeckUI/UntrackedBrandNew.swift', 'struct UntrackedBrandNew {}\n')

  const result = collectGitChanges({ cwd: dir, baseRef: 'main' })
  assert.equal(result.ok, true, result.fallbackReason ?? 'expected ok git diff')
  assert.equal(result.baseRef, 'main')
  assert.ok(result.mergeBase && result.mergeBase.length >= 7)

  const byPath = new Map(result.changes.map(c => [c.path, c]))

  // Committed modify
  assert.ok(byPath.has('Vendor/agent-monitor/src/adapters/codex.js'))
  assert.ok(byPath.get('Vendor/agent-monitor/src/adapters/codex.js').sources.includes('committed'))
  assert.ok(byPath.get('Vendor/agent-monitor/src/adapters/codex.js').statuses.includes('M'))

  // Committed add
  assert.ok(byPath.has('Sources/AgentDeckUI/AddedCommitted.swift'))
  assert.ok(byPath.get('Sources/AgentDeckUI/AddedCommitted.swift').sources.includes('committed'))
  assert.ok(byPath.get('Sources/AgentDeckUI/AddedCommitted.swift').statuses.includes('A'))

  // Committed delete
  assert.ok(byPath.has('Sources/AgentDeckUI/DeletedCommitted.swift'))
  assert.ok(byPath.get('Sources/AgentDeckUI/DeletedCommitted.swift').sources.includes('committed'))
  assert.ok(byPath.get('Sources/AgentDeckUI/DeletedCommitted.swift').statuses.includes('D'))

  // Committed rename (captures BOTH new path and oldPath!)
  const committedRename = byPath.get('Sources/AgentDeckUI/MenuBarPopoverView.swift')
  assert.ok(committedRename, 'committed rename target missing')
  assert.equal(committedRename.oldPath, 'Sources/AgentDeckUI/OldPopover.swift')
  assert.ok(committedRename.statuses.includes('R'))
  assert.ok(committedRename.sources.includes('committed'))

  // Staged modify
  assert.ok(byPath.has('Sources/AgentDeckUI/SettingsView.swift'))
  assert.ok(byPath.get('Sources/AgentDeckUI/SettingsView.swift').sources.includes('staged'))

  // Staged add
  assert.ok(byPath.has('Sources/AgentDeckUI/AddedStaged.swift'))
  assert.ok(byPath.get('Sources/AgentDeckUI/AddedStaged.swift').sources.includes('staged'))
  assert.ok(byPath.get('Sources/AgentDeckUI/AddedStaged.swift').statuses.includes('A'))

  // Staged rename (captures BOTH new path and oldPath!)
  const stagedRename = byPath.get('Sources/AgentDeckUI/StagedRenameNew.swift')
  assert.ok(stagedRename, 'staged rename target missing')
  assert.equal(stagedRename.oldPath, 'Sources/AgentDeckUI/StagedRenameOld.swift')
  assert.ok(stagedRename.statuses.includes('R'))
  assert.ok(stagedRename.sources.includes('staged'))

  // Unstaged modify
  assert.ok(byPath.has('Sources/AgentDeckUI/DashboardView.swift'))
  assert.ok(byPath.get('Sources/AgentDeckUI/DashboardView.swift').sources.includes('unstaged'))
  assert.ok(byPath.get('Sources/AgentDeckUI/DashboardView.swift').statuses.includes('M'))

  // Unstaged delete
  assert.ok(byPath.has('Sources/AgentDeckUI/DeletedUnstaged.swift'))
  assert.ok(byPath.get('Sources/AgentDeckUI/DeletedUnstaged.swift').sources.includes('unstaged'))
  assert.ok(byPath.get('Sources/AgentDeckUI/DeletedUnstaged.swift').statuses.includes('D'))

  // Untracked new file
  assert.ok(byPath.has('Sources/AgentDeckUI/UntrackedBrandNew.swift'))
  assert.ok(byPath.get('Sources/AgentDeckUI/UntrackedBrandNew.swift').sources.includes('untracked'))
  assert.ok(byPath.get('Sources/AgentDeckUI/UntrackedBrandNew.swift').statuses.includes('??'))
})

test('collectGitChanges reports explicit fallback reason when baseRef is missing or cwd is not a git repo', async t => {
  const dir = await initSampleGitRepo(t, { 'README.md': '# hi\n' })

  const missingBase = collectGitChanges({ cwd: dir, baseRef: 'refs/heads/does-not-exist' })
  assert.equal(missingBase.ok, false)
  assert.match(missingBase.fallbackReason, /does-not-exist/i)

  const nonGitDir = await mkdtemp(join(tmpdir(), 'agentdeck-affected-nogit-'))
  t.after(() => rm(nonGitDir, { recursive: true, force: true }))
  const nonGit = collectGitChanges({ cwd: nonGitDir })
  assert.equal(nonGit.ok, false)
  assert.match(nonGit.fallbackReason, /git/i)
})

test('selectAffectedTests maps monitor adapter changes to Node native event tests and L2 integration tests without L4', async t => {
  const dir = await initSampleGitRepo(t, {
    'Vendor/agent-monitor/src/adapters/codex.js': 'export const v = 1\n',
  })
  await writeRepoFile(dir, 'Vendor/agent-monitor/src/adapters/codex.js', 'export const v = 2\n')

  const plan = await selectAffectedTests({ cwd: dir, baseRef: 'main' })
  assert.equal(plan.mode, 'affected')
  assert.equal(plan.fallback, false)
  assert.equal(plan.isPartial, true)
  assert.equal(plan.fullPassProof, false)
  assert.ok(plan.layers.includes('node'), `expected node layer, got ${JSON.stringify(plan.layers)}`)
  assert.ok(plan.layers.includes('L2'), `expected L2 layer, got ${JSON.stringify(plan.layers)}`)
  assert.ok(!plan.layers.includes('L4'), 'affected mode must never auto-select L4')
  assert.ok(plan.suites.includes('node:agent-monitor'))
  assert.ok(plan.suites.includes('swift:AgentDeckIntegrationTests'))
  assert.ok(!plan.suites.includes('xcuitest:AgentDeckUITests'))
  assert.ok(plan.matchedRules.some(r => r.id === 'monitor-adapters'))
  assert.deepEqual(plan.unmappedFiles, [])

  const rationale = formatAffectedRationaleText(plan)
  assert.match(rationale, /Vendor\/agent-monitor\/src\/adapters\/codex\.js/)
  assert.match(rationale, /monitor-adapters/)
  assert.match(rationale, /fullPassProof:\s*false|NOT a full-suite pass proof/i)
})

test('selectAffectedTests maps Settings UI changes to L3 component tests and recommends settings-modify-restart L4 without launching L4', async t => {
  const dir = await initSampleGitRepo(t, {
    'Sources/AgentDeckUI/SettingsView.swift': 'struct SettingsView {}\n',
  })
  await writeRepoFile(dir, 'Sources/AgentDeckUI/SettingsView.swift', 'struct SettingsView { var x = 1 }\n')

  const plan = await selectAffectedTests({ cwd: dir, baseRef: 'main' })
  assert.equal(plan.mode, 'affected')
  assert.equal(plan.fallback, false)
  assert.equal(plan.isPartial, true)
  assert.equal(plan.fullPassProof, false)
  assert.ok(plan.layers.includes('L3'), `expected L3 layer, got ${JSON.stringify(plan.layers)}`)
  assert.ok(!plan.layers.includes('L4'), 'Settings UI change must NOT auto-select L4')
  assert.ok(plan.suites.includes('swift:AgentDeckComponentTests'))
  assert.ok(!plan.suites.includes('xcuitest:AgentDeckUITests'))
  assert.ok(plan.matchedRules.some(r => r.id === 'settings-ui'))

  const settingsL4 = plan.recommendedL4.find(w => w.id === 'settings-modify-restart')
  assert.ok(settingsL4, `expected settings-modify-restart in recommendedL4, got ${JSON.stringify(plan.recommendedL4)}`)
  assert.equal(settingsL4.autoLaunched, false)
  assert.match(settingsL4.command, /\.\/test\.sh --layer L4/)

  const rationale = formatAffectedRationaleText(plan)
  assert.match(rationale, /settings-modify-restart/)
  assert.match(rationale, /not auto-launched|explicit/i)
})

test('selectAffectedTests merges and deduplicates multi-file changes across layers, suites, filters, and L4 recommendations', async t => {
  const dir = await initSampleGitRepo(t, {
    'Vendor/agent-monitor/src/adapters/codex.js': 'export const a = 1\n',
    'Sources/AgentDeckUI/SettingsView.swift': 'struct SettingsView {}\n',
    'Sources/AgentDeckUI/SettingsGeneralPane.swift': 'struct SettingsGeneralPane {}\n',
    'Sources/AgentDeckUI/DashboardView.swift': 'struct DashboardView {}\n',
    'Sources/AgentDeckUI/MenuBarPopoverView.swift': 'struct MenuBarPopoverView {}\n',
  })

  await writeRepoFile(dir, 'Vendor/agent-monitor/src/adapters/codex.js', 'export const a = 2\n')
  await writeRepoFile(dir, 'Sources/AgentDeckUI/SettingsView.swift', 'struct SettingsView { let x = 1 }\n')
  await writeRepoFile(dir, 'Sources/AgentDeckUI/SettingsGeneralPane.swift', 'struct SettingsGeneralPane { let x = 2 }\n')
  await writeRepoFile(dir, 'Sources/AgentDeckUI/DashboardView.swift', 'struct DashboardView { let x = 3 }\n')
  await writeRepoFile(dir, 'Sources/AgentDeckUI/MenuBarPopoverView.swift', 'struct MenuBarPopoverView { let x = 4 }\n')

  const plan = await selectAffectedTests({ cwd: dir, baseRef: 'main' })
  assert.equal(plan.fallback, false)
  assert.equal(plan.isPartial, true)
  assert.equal(plan.fullPassProof, false)

  // Deduplicated layers & suites (never includes L4)
  assert.equal(new Set(plan.layers).size, plan.layers.length)
  assert.equal(new Set(plan.suites).size, plan.suites.length)
  assert.equal(new Set(plan.filters).size, plan.filters.length)
  assert.equal(new Set(plan.recommendedL4.map(w => w.id)).size, plan.recommendedL4.length)
  assert.ok(!plan.layers.includes('L4'))

  assert.deepEqual(plan.layers, ['L1', 'L2', 'L3', 'node'])
  assert.ok(plan.suites.includes('node:agent-monitor'))
  assert.ok(plan.suites.includes('swift:AgentDeckUnitTests'))
  assert.ok(plan.suites.includes('swift:AgentDeckIntegrationTests'))
  assert.ok(plan.suites.includes('swift:AgentDeckComponentTests'))

  // Both settings-ui files grouped into one rule entry without duplicating settings-modify-restart
  const settingsRule = plan.matchedRules.find(r => r.id === 'settings-ui')
  assert.ok(settingsRule)
  assert.deepEqual(settingsRule.files, [
    'Sources/AgentDeckUI/SettingsGeneralPane.swift',
    'Sources/AgentDeckUI/SettingsView.swift',
  ])

  // Dashboard + Popover both recommend menubar-popover-to-dashboard -> deduplicated once with both rules credited
  const popoverL4 = plan.recommendedL4.find(w => w.id === 'menubar-popover-to-dashboard')
  assert.ok(popoverL4)
  assert.deepEqual([...popoverL4.matchedByRules].sort(), ['dashboard-ui', 'popover-ui'])
  assert.ok(plan.recommendedL4.some(w => w.id === 'settings-modify-restart'))
  assert.ok(plan.recommendedL4.some(w => w.id === 'first-launch-onboarding'))
})

test('selectAffectedTests conservatively falls back to full L1-L3 + Node on unknown file, cross-module change, or missing git base', async t => {
  // 1. Unknown untracked file alongside a mapped Settings UI change
  const unknownRepo = await initSampleGitRepo(t, {
    'Sources/AgentDeckUI/SettingsView.swift': 'struct SettingsView {}\n',
  })
  await writeRepoFile(unknownRepo, 'Sources/AgentDeckUI/SettingsView.swift', 'struct SettingsView { let v = 2 }\n')
  await writeRepoFile(unknownRepo, 'CustomStuff/UnmappedWidget.swift', 'struct UnmappedWidget {}\n')

  const unknownPlan = await selectAffectedTests({ cwd: unknownRepo, baseRef: 'main' })
  assert.equal(unknownPlan.fallback, true)
  assert.equal(unknownPlan.fullPassProof, false)
  assert.deepEqual(unknownPlan.layers, ['L1', 'L2', 'L3', 'node'])
  assert.deepEqual(unknownPlan.suites, ['all'])
  assert.deepEqual(unknownPlan.unmappedFiles, ['CustomStuff/UnmappedWidget.swift'])
  assert.match(unknownPlan.fallbackReason, /CustomStuff\/UnmappedWidget\.swift/)
  assert.ok(unknownPlan.recommendedL4.some(w => w.id === 'settings-modify-restart'))

  // 2. Cross-module / shared config change (Package.swift, scripts/testing, Tests/AgentDeckTestSupport, shared Models.swift)
  for (const crossPath of [
    'Package.swift',
    'scripts/testing/runner.mjs',
    'Tests/AgentDeckTestSupport/LayeredTestDoubles.swift',
    'Sources/AgentDeckDomain/Models.swift',
    'Sources/AgentDeckRuntime/DeckStore.swift',
  ]) {
    const crossRepo = await initSampleGitRepo(t, { [crossPath]: '// v1\n' })
    await writeRepoFile(crossRepo, crossPath, '// v2\n')
    const crossPlan = await selectAffectedTests({ cwd: crossRepo, baseRef: 'main' })
    assert.equal(crossPlan.fallback, true, `expected fallback for ${crossPath}`)
    assert.equal(crossPlan.fullPassProof, false)
    assert.deepEqual(crossPlan.layers, ['L1', 'L2', 'L3', 'node'])
    assert.deepEqual(crossPlan.suites, ['all'])
    assert.match(crossPlan.fallbackReason, new RegExp(crossPath.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')))
  }

  // 3. Missing git base ref
  const missingBaseRepo = await initSampleGitRepo(t, {
    'Sources/AgentDeckUI/SettingsView.swift': 'struct SettingsView {}\n',
  })
  const missingBasePlan = await selectAffectedTests({ cwd: missingBaseRepo, baseRef: 'nonexistent-branch-xyz' })
  assert.equal(missingBasePlan.fallback, true)
  assert.equal(missingBasePlan.fullPassProof, false)
  assert.deepEqual(missingBasePlan.layers, ['L1', 'L2', 'L3', 'node'])
  assert.deepEqual(missingBasePlan.suites, ['all'])
  assert.match(missingBasePlan.fallbackReason, /nonexistent-branch-xyz/)
})

test('selectAffectedTests evaluates deleted files and BOTH old and new paths of renames', async t => {
  // Deleted mapped file -> still selects its rule
  const delRepo = await initSampleGitRepo(t, {
    'Sources/AgentDeckUI/SettingsSessionColors.swift': 'struct SettingsSessionColors {}\n',
  })
  await unlink(join(delRepo, 'Sources/AgentDeckUI/SettingsSessionColors.swift'))
  const delPlan = await selectAffectedTests({ cwd: delRepo, baseRef: 'main' })
  assert.equal(delPlan.fallback, false)
  assert.ok(delPlan.matchedRules.some(r => r.id === 'settings-ui'))
  assert.ok(delPlan.recommendedL4.some(w => w.id === 'settings-modify-restart'))

  // Rename from cross-module oldPath -> mapped newPath MUST still trigger fallback via oldPath!
  const renameRepo = await initSampleGitRepo(t, {
    'Sources/AgentDeckDomain/Models.swift': 'struct Session { let id: String; let title: String }\n',
  })
  await mkdir(join(renameRepo, 'Sources/AgentDeckUI'), { recursive: true })
  await rename(
    join(renameRepo, 'Sources/AgentDeckDomain/Models.swift'),
    join(renameRepo, 'Sources/AgentDeckUI/SettingsModels.swift'),
  )
  git(renameRepo, ['add', '-A'])
  const renamePlan = await selectAffectedTests({ cwd: renameRepo, baseRef: 'main' })
  assert.equal(renamePlan.fallback, true)
  assert.match(renamePlan.fallbackReason, /Sources\/AgentDeckDomain\/Models\.swift/)
})

function makeMockSwiftExec(identifiers, gitCwd = null) {
  return (command, args, options = {}) => {
    if (command === 'git') {
      const res = spawnSync(command, args, {
        cwd: gitCwd ?? options.cwd,
        encoding: 'utf8',
        maxBuffer: 64 * 1024 * 1024,
      })
      return {
        status: res.status,
        signal: res.signal,
        stdout: res.stdout ?? '',
        stderr: res.stderr ?? '',
        error: res.error ?? null,
      }
    }
    if (command === 'swift' && args[0] === 'build') {
      return { status: 0, signal: null, stdout: '', stderr: '', error: null }
    }
    if (command === 'swift' && args[0] === 'test' && args[1] === 'list') {
      return { status: 0, signal: null, stdout: identifiers.join('\n') + '\n', stderr: '', error: null }
    }
    const res = spawnSync(command, args, {
      cwd: options.cwd,
      encoding: 'utf8',
      maxBuffer: 64 * 1024 * 1024,
      env: options.env ?? process.env,
    })
    return {
      status: res.status,
      signal: res.signal,
      stdout: res.stdout ?? '',
      stderr: res.stderr ?? '',
      error: res.error ?? null,
    }
  }
}

test('buildManifest with affectedPlan narrows suites/cases for monitor and settings changes, never includes L4, and marks fullPassProof false', async t => {
  const dir = await initSampleGitRepo(t, {
    'Vendor/agent-monitor/src/adapters/codex.js': 'export const v = 1\n',
    'Sources/AgentDeckUI/SettingsView.swift': 'struct SettingsView {}\n',
    'Tests/AgentMonitorTests/codex.test.mjs': "import { test } from 'node:test'\ntest('codex native event parse', () => {})\n",
    'Tests/TestInfraTests/infra.test.mjs': "import { test } from 'node:test'\ntest('infra smoke', () => {})\n",
  })

  const mockSwiftIdentifiers = [
    'AgentDeckUnitTests.DashboardStatusSummaryUnitTests/testTopBar',
    'AgentDeckUnitTests.SettingsSearchUnitTests/testSettingsSearch',
    'AgentDeckIntegrationTests.MonitorAdapterIntegrationTests/testCodexEvent',
    'AgentDeckIntegrationTests.SettingsIntegrationTests/testSettingsPersistence',
    'AgentDeckIntegrationTests.AppUpdaterIntegrationTests/testUpdaterCheck',
    'AgentDeckComponentTests.SettingsComponentTests/testSettingsPaneToggle',
    'AgentDeckComponentTests.DashboardStatusSummaryComponentTests/testTopBarClick',
  ]
  const nodeSuites = [
    { id: 'node:agent-monitor', target: 'Tests/AgentMonitorTests' },
    { id: 'node:test-infra', target: 'Tests/TestInfraTests' },
  ]
  const exec = makeMockSwiftExec(mockSwiftIdentifiers, dir)

  // 1. Monitor adapter change -> node:agent-monitor + L2 MonitorAdapterIntegrationTests (no Settings, no Updater, no L4)
  await writeRepoFile(dir, 'Vendor/agent-monitor/src/adapters/codex.js', 'export const v = 2\n')
  const monitorPlan = await selectAffectedTests({ cwd: dir, baseRef: 'main' })
  const monitorManifest = await buildManifest({
    cwd: dir,
    affectedPlan: monitorPlan,
    nodeSuites,
    exec,
  })
  assert.equal(monitorManifest.status, 'ok')
  assert.equal(monitorManifest.selection.mode, 'affected')
  assert.equal(monitorManifest.selection.isPartial, true)
  assert.equal(monitorManifest.selection.fullPassProof, false)
  assert.ok(monitorManifest.selection.rationale)
  assert.deepEqual(monitorManifest.selection.recommendedL4, [])
  assert.ok(monitorManifest.cases.some(c => c.suite === 'node:agent-monitor'))
  assert.ok(monitorManifest.cases.some(c => c.id === 'swift:AgentDeckIntegrationTests.MonitorAdapterIntegrationTests/testCodexEvent'))
  assert.ok(!monitorManifest.cases.some(c => c.id.includes('SettingsComponentTests')))
  assert.ok(!monitorManifest.cases.some(c => c.id.includes('AppUpdaterIntegrationTests')))
  assert.ok(!monitorManifest.cases.some(c => c.layer === 'L4'))

  // Reset monitor change, edit SettingsView.swift -> L1/L2/L3 Settings tests + recommendedL4 settings-modify-restart (no L4 executed)
  await writeRepoFile(dir, 'Vendor/agent-monitor/src/adapters/codex.js', 'export const v = 1\n')
  await writeRepoFile(dir, 'Sources/AgentDeckUI/SettingsView.swift', 'struct SettingsView { let edited = true }\n')
  const settingsPlan = await selectAffectedTests({ cwd: dir, baseRef: 'main' })
  const settingsManifest = await buildManifest({
    cwd: dir,
    affectedPlan: settingsPlan,
    nodeSuites,
    exec,
  })
  assert.equal(settingsManifest.status, 'ok')
  assert.equal(settingsManifest.selection.mode, 'affected')
  assert.equal(settingsManifest.selection.isPartial, true)
  assert.equal(settingsManifest.selection.fullPassProof, false)
  assert.deepEqual(
    settingsManifest.cases.map(c => c.id),
    [
      'swift:AgentDeckComponentTests.SettingsComponentTests/testSettingsPaneToggle',
      'swift:AgentDeckIntegrationTests.SettingsIntegrationTests/testSettingsPersistence',
      'swift:AgentDeckUnitTests.SettingsSearchUnitTests/testSettingsSearch',
    ],
  )
  assert.ok(settingsManifest.selection.recommendedL4.some(w => w.id === 'settings-modify-restart'))
  assert.ok(!settingsManifest.suites.some(s => s.layer === 'L4'))
})

test('runUnifiedTests in affected mode executes only selected tests, records partial scope & fullPassProof=false in manifest, JSON report, and HTML report', async t => {
  const dir = await initSampleGitRepo(t, {
    'Tests/AgentMonitorTests/native.test.mjs': "import { test } from 'node:test'\ntest('native monitor event', () => {})\n",
    'Tests/TestInfraTests/unrelated.test.mjs': "import { writeFileSync } from 'node:fs'\nimport { test } from 'node:test'\ntest('should not execute', () => { writeFileSync('UNRELATED_RAN.txt', 'bad') })\n",
    'Vendor/agent-monitor/src/adapters/claude.js': 'export const claude = 1\n',
  })
  await writeRepoFile(dir, 'Vendor/agent-monitor/src/adapters/claude.js', 'export const claude = 2\n')

  // Custom impact map pointing monitor change only to node:agent-monitor (so test executes real node runner fast without swift)
  const customMap = {
    schemaVersion: 1,
    fullDailyScope: { layers: ['node'], suites: ['node'] },
    l4Workflows: {
      'settings-modify-restart': {
        id: 'settings-modify-restart',
        priority: 'P0',
        title: 'Settings modify and restart',
        command: './test.sh --layer L4 --filter Settings',
      },
    },
    fallbackRules: [],
    rules: [
      {
        id: 'monitor-adapters',
        description: 'Monitor adapter native events',
        patterns: ['Vendor/agent-monitor/**'],
        layers: ['node'],
        suites: ['node:agent-monitor'],
        suiteFilters: { 'node:agent-monitor': { fullSuite: true } },
        recommendedL4: ['settings-modify-restart'],
      },
    ],
  }

  let preRunPlan = null
  const manifestOut = join(dir, '.out/manifest.json')
  const runOut = join(dir, '.out/run-summary.json')
  const htmlOut = join(dir, '.out/report.html')

  const result = await runUnifiedTests({
    cwd: dir,
    affected: true,
    affectedBase: 'main',
    affectedImpactMap: customMap,
    nodeSuites: [
      { id: 'node:agent-monitor', target: 'Tests/AgentMonitorTests' },
      { id: 'node:test-infra', target: 'Tests/TestInfraTests' },
    ],
    manifestOut,
    runOut,
    htmlOut,
    quiet: true,
    onAffectedPlan: plan => {
      preRunPlan = plan
    },
  })

  assert.equal(result.exitCode, 0)
  assert.ok(preRunPlan, 'onAffectedPlan callback should be invoked before execution')
  assert.equal(preRunPlan.mode, 'affected')
  assert.equal(result.report.overallStatus, 'passed')
  assert.equal(result.report.summary.total, 1)
  assert.equal(result.report.summary.passed, 1)

  // Verify unrelated test never ran
  await assert.rejects(() => readFile(join(dir, 'UNRELATED_RAN.txt'), 'utf8'), { code: 'ENOENT' })

  // Verify manifest on disk
  const savedManifest = JSON.parse(await readFile(manifestOut, 'utf8'))
  assert.equal(savedManifest.selection.mode, 'affected')
  assert.equal(savedManifest.selection.isPartial, true)
  assert.equal(savedManifest.selection.fullPassProof, false)
  assert.ok(savedManifest.selection.rationale)
  assert.equal(savedManifest.selection.recommendedL4[0].id, 'settings-modify-restart')

  // Verify JSON report on disk
  const savedReport = JSON.parse(await readFile(runOut, 'utf8'))
  assert.equal(savedReport.selection.mode, 'affected')
  assert.equal(savedReport.selection.isPartial, true)
  assert.equal(savedReport.selection.fullPassProof, false)
  assert.ok(savedReport.selection.rationale)
  assert.equal(savedReport.selection.recommendedL4[0].id, 'settings-modify-restart')

  // Verify HTML report explicitly marks partial affected scope & non-full-proof & L4 recommendation
  const savedHtml = await readFile(htmlOut, 'utf8')
  assert.match(savedHtml, /data-selection-mode="affected"/)
  assert.match(savedHtml, /data-is-partial="true"/)
  assert.match(savedHtml, /data-full-pass-proof="false"/)
  assert.match(savedHtml, /id="affected-selection"/)
  assert.match(savedHtml, /settings-modify-restart/)
  assert.match(savedHtml, /\.\/test\.sh --layer L4 --filter Settings/)
})

test('CLI ./test.sh affected and --affected support --base, --dry-run/--list, print rationale BEFORE execution, and keep default/release entrypoints complete', async t => {
  const dir = await initSampleGitRepo(t, {
    'Vendor/agent-monitor/src/adapters/dsh.js': 'export const dsh = 1\n',
    'Tests/AgentMonitorTests/dsh.test.mjs': "import { test } from 'node:test'\ntest('dsh native event', () => { console.log('EXEC_MARKER_DSH_TEST') })\n",
    'Tests/TestInfraTests/other.test.mjs': "import { test } from 'node:test'\ntest('unrelated test', () => { console.log('EXEC_MARKER_UNRELATED') })\n",
  })

  // Write a custom affected map in the temp repo targeting node suites so CLI test executes real node tests quickly
  const mapPath = join(dir, 'custom-affected-map.json')
  await writeFile(mapPath, JSON.stringify({
    schemaVersion: 1,
    fullDailyScope: { layers: ['node'], suites: ['node'] },
    l4Workflows: {
      'settings-modify-restart': {
        id: 'settings-modify-restart',
        priority: 'P0',
        title: 'Settings modify & restart',
        command: './test.sh --layer L4 --filter Settings',
      },
    },
    fallbackRules: [],
    rules: [
      {
        id: 'monitor-adapters',
        description: 'Monitor adapter native events',
        patterns: ['Vendor/agent-monitor/**'],
        layers: ['node'],
        suites: ['node:agent-monitor'],
        suiteFilters: { 'node:agent-monitor': { fullSuite: true } },
        recommendedL4: ['settings-modify-restart'],
      },
    ],
  }, null, 2), 'utf8')
  git(dir, ['add', 'custom-affected-map.json'])
  git(dir, ['commit', '-m', 'add custom map'])
  git(dir, ['branch', 'base-for-cli'])

  await writeRepoFile(dir, 'Vendor/agent-monitor/src/adapters/dsh.js', 'export const dsh = 2\n')

  // 1. Subcommand `./test.sh affected --base base-for-cli --dry-run` prints rationale and does NOT run test bodies
  const dryRun = spawnSync(process.execPath, [
    cliPath,
    'affected',
    '--cwd', dir,
    '--base', 'base-for-cli',
    '--affected-map', mapPath,
    '--dry-run',
    '--node-suite', 'node:agent-monitor=Tests/AgentMonitorTests',
    '--node-suite', 'node:test-infra=Tests/TestInfraTests',
  ], { encoding: 'utf8' })
  assert.equal(dryRun.status, 0, dryRun.stderr + dryRun.stdout)
  assert.match(dryRun.stdout, /Affected Test Selection/i)
  assert.match(dryRun.stdout, /Vendor\/agent-monitor\/src\/adapters\/dsh\.js/)
  assert.match(dryRun.stdout, /settings-modify-restart/)
  assert.doesNotMatch(dryRun.stdout, /EXEC_MARKER_DSH_TEST/)

  // 2. Flag `./test.sh --affected --base base-for-cli` prints rationale BEFORE test execution, runs only affected test, writes manifest/JSON/HTML with fullPassProof: false
  const manifestOut = join(dir, '.out/cli-manifest.json')
  const runOut = join(dir, '.out/cli-run.json')
  const htmlOut = join(dir, '.out/cli-report.html')

  const execRun = spawnSync(process.execPath, [
    cliPath,
    '--affected',
    '--cwd', dir,
    '--base', 'base-for-cli',
    '--affected-map', mapPath,
    '--node-suite', 'node:agent-monitor=Tests/AgentMonitorTests',
    '--node-suite', 'node:test-infra=Tests/TestInfraTests',
    '--manifest-out', manifestOut,
    '--run-out', runOut,
    '--html-out', htmlOut,
  ], { encoding: 'utf8' })
  assert.equal(execRun.status, 0, execRun.stderr + execRun.stdout)

  const rationaleIdx = execRun.stdout.indexOf('=== Affected Test Selection')
  const execMarkerIdx = execRun.stdout.indexOf('EXEC_MARKER_DSH_TEST')
  assert.ok(rationaleIdx >= 0, 'rationale banner missing from CLI stdout')
  assert.ok(execMarkerIdx > rationaleIdx, 'selection rationale must be printed BEFORE test execution')
  assert.doesNotMatch(execRun.stdout, /EXEC_MARKER_UNRELATED/)

  const report = JSON.parse(await readFile(runOut, 'utf8'))
  assert.equal(report.overallStatus, 'passed')
  assert.equal(report.selection.mode, 'affected')
  assert.equal(report.selection.isPartial, true)
  assert.equal(report.selection.fullPassProof, false)
  assert.equal(report.summary.total, 1)

  // 3. Missing git base falls back to full suites (runs BOTH node:agent-monitor and node:test-infra!)
  const fallbackRun = spawnSync(process.execPath, [
    cliPath,
    'affected',
    '--cwd', dir,
    '--base', 'missing-ref-for-fallback',
    '--affected-map', mapPath,
    '--node-suite', 'node:agent-monitor=Tests/AgentMonitorTests',
    '--node-suite', 'node:test-infra=Tests/TestInfraTests',
    '--json',
  ], { encoding: 'utf8' })
  assert.equal(fallbackRun.status, 0, fallbackRun.stderr + fallbackRun.stdout)
  const fallbackReport = JSON.parse(fallbackRun.stdout)
  assert.equal(fallbackReport.selection.mode, 'affected')
  assert.equal(fallbackReport.selection.fallback, true)
  assert.equal(fallbackReport.selection.fullPassProof, false)
  assert.match(fallbackReport.selection.fallbackReason, /missing-ref-for-fallback/)
  assert.equal(fallbackReport.summary.total, 2)

  // 4. Verify release entrypoints stay complete (never invoke affected mode)
  const releaseScript = await readFile(join(repoRoot, 'scripts/release.sh'), 'utf8')
  const releaseWorkflow = await readFile(join(repoRoot, '.github/workflows/release.yml'), 'utf8')
  assert.doesNotMatch(releaseScript, /test\.sh\s+(--)?affected/)
  assert.doesNotMatch(releaseWorkflow, /test\.sh\s+(--)?affected/)
})

test('every recommendedL4 workflow filter in docs/testing/affected-map.json matches >= 1 real discovered L4 case', async () => {
  const affectedMap = JSON.parse(await readFile(join(repoRoot, 'docs/testing/affected-map.json'), 'utf8'))
  const discovery = await discoverL4Suite({ cwd: repoRoot })
  assert.equal(discovery.suite.status, 'ok', `L4 discovery failed: ${discovery.suite.reason}`)
  assert.ok(discovery.cases.length > 0, 'Expected discovered L4 cases in UITests/AgentDeckUITests')

  const discoveredContainers = new Set(discovery.cases.map(c => c.container))
  assert.equal(discoveredContainers.has('DraftsAndSendUITests'), false, 'DraftsAndSendUITests must be removed from L4 suite')

  const workflows = Object.values(affectedMap.l4Workflows ?? {})
  assert.ok(workflows.length > 0, 'Expected l4Workflows in affected-map.json')
  assert.equal('command-draft-confirm-cancel' in (affectedMap.l4Workflows ?? {}), false, 'removed command-draft-confirm-cancel must not remain in l4Workflows')
  assert.equal(
    (affectedMap.rules ?? []).some(r => r.id === 'commands-and-confirmation'),
    false,
    'removed commands-and-confirmation rule must not remain in affected-map.json',
  )
  for (const rule of [...(affectedMap.fallbackRules ?? []), ...(affectedMap.rules ?? [])]) {
    for (const refId of rule.recommendedL4 ?? []) {
      assert.ok(
        refId in (affectedMap.l4Workflows ?? {}),
        `Rule '${rule.id}' references unknown recommendedL4 '${refId}'`,
      )
    }
  }

  for (const workflow of workflows) {
    assert.ok(workflow.filter, `l4Workflow ${workflow.id} missing filter`)
    const rx = new RegExp(workflow.filter, 'i')
    const matched = discovery.cases.filter(c =>
      rx.test(c.id) || rx.test(c.container) || rx.test(c.name) || rx.test(c.xcuitestIdentifier ?? ''),
    )
    assert.ok(
      matched.length >= 1,
      `l4Workflow '${workflow.id}' filter '${workflow.filter}' matched 0 discovered L4 cases (available containers: ${[...discoveredContainers].join(', ')})`,
    )
    assert.ok(
      workflow.command.includes(`--filter ${workflow.filter}`),
      `l4Workflow '${workflow.id}' command '${workflow.command}' must match its filter '${workflow.filter}'`,
    )
  }
})
