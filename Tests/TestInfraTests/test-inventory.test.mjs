import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  buildManifest,
  diffManifests,
  discoverNodeSuite,
  discoverSwiftSuites,
  recordCrossCommitChange,
} from '../../scripts/testing/inventory.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))

test('discoverNodeSuite expands dynamic loops without executing test bodies', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-inv-node-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const markerFile = join(dir, 'executed.txt')
  const testFile = join(dir, 'dynamic.test.mjs')
  await writeFile(testFile, `
import { writeFileSync } from 'node:fs'
import { describe, it, test } from 'node:test'

for (const profile of ['web', 'desktop']) {
  test('DSH ' + profile + ' reports without scanning', () => {
    writeFileSync(${JSON.stringify(markerFile)}, 'ran')
    throw new Error('test body must not execute during discovery')
  })
}

describe('monitor modes', () => {
  for (const mode of ['serve', 'daemon']) {
    it(mode + ' publishes snapshots', () => {
      throw new Error('nested test body must not execute during discovery')
    })
  }
})

test.skip('explicitly skipped case', () => {
  throw new Error('skipped body must not execute')
})
`, 'utf8')

  const result = await discoverNodeSuite({
    id: 'node:sample',
    cwd: dir,
    target: '.',
    files: ['dynamic.test.mjs'],
  })

  assert.equal(result.suite.id, 'node:sample')
  assert.equal(result.suite.runner, 'node')
  assert.equal(result.suite.status, 'ok')
  assert.equal(result.suite.reason, null)
  assert.equal(result.suite.discoveredCount, 5)
  assert.deepEqual(
    result.cases.map(c => c.id),
    [
      'node:sample:dynamic.test.mjs::DSH desktop reports without scanning',
      'node:sample:dynamic.test.mjs::DSH web reports without scanning',
      'node:sample:dynamic.test.mjs::explicitly skipped case',
      'node:sample:dynamic.test.mjs::monitor modes > daemon publishes snapshots',
      'node:sample:dynamic.test.mjs::monitor modes > serve publishes snapshots',
    ],
  )
  assert.equal(
    result.cases.find(c => c.name === 'explicitly skipped case').declaredSkip,
    true,
  )
  assert.equal(
    result.cases.find(c => c.name === 'DSH web reports without scanning').declaredSkip,
    false,
  )
  await assert.rejects(() => import('node:fs/promises').then(fs => fs.stat(markerFile)), { code: 'ENOENT' })
})

test('discoverNodeSuite discovers real AgentMonitorTests with DSH and monitor modes expanded', async () => {
  const result = await discoverNodeSuite({
    id: 'node:agent-monitor',
    cwd: repoRoot,
    target: 'Tests/AgentMonitorTests',
  })

  assert.equal(result.suite.status, 'ok')
  assert.ok(result.cases.length >= 33, `Expected at least 33 agent-monitor cases, got ${result.cases.length}`)
  const names = new Set(result.cases.map(c => c.name))
  assert.ok(names.has('DSH web reports without scanning'))
  assert.ok(names.has('DSH desktop reports without scanning'))
  assert.ok(names.has('serve publishes a scan together and keeps live turn transitions separate'))
  assert.ok(names.has('daemon publishes a scan together and keeps live turn transitions separate'))
})

test('discoverNodeSuite distinguishes empty suite from discovery failure', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-inv-node-err-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  await writeFile(join(dir, 'empty.test.mjs'), `import { test } from 'node:test'\n// no tests registered\n`, 'utf8')
  await writeFile(join(dir, 'broken.test.mjs'), `import { test } from 'node:test'\nconst x = (\n`, 'utf8')

  const emptyResult = await discoverNodeSuite({
    id: 'node:empty-file',
    cwd: dir,
    target: '.',
    files: ['empty.test.mjs'],
  })
  assert.equal(emptyResult.suite.status, 'empty_suite')
  assert.equal(emptyResult.cases.length, 0)
  assert.match(emptyResult.suite.reason, /0 test cases/i)

  const noFilesResult = await discoverNodeSuite({
    id: 'node:no-files',
    cwd: dir,
    target: 'missing-dir',
    files: [],
  })
  assert.equal(noFilesResult.suite.status, 'empty_suite')
  assert.equal(noFilesResult.cases.length, 0)

  const brokenResult = await discoverNodeSuite({
    id: 'node:broken',
    cwd: dir,
    target: '.',
    files: ['broken.test.mjs'],
  })
  assert.equal(brokenResult.suite.status, 'discovery_failure')
  assert.equal(brokenResult.cases.length, 0)
  assert.match(brokenResult.suite.reason, /SyntaxError|broken\.test\.mjs/)
})

test('discoverSwiftSuites builds tests before listing and groups cases by SwiftPM target', () => {
  const calls = []
  const fakeExec = (cmd, args) => {
    calls.push([cmd, ...args])
    if (args[0] === 'build') {
      return { status: 0, signal: null, stdout: 'Build complete!\n', stderr: '', error: null }
    }
    if (args[0] === 'test' && args[1] === 'list') {
      return {
        status: 0,
        signal: null,
        stdout: [
          'AgentDeckUnitTests.SessionTests/testB',
          'AgentDeckTests.DisplayCopyTests/testAlpha',
          'AgentDeckUnitTests.SessionTests/testA',
          '',
        ].join('\n'),
        stderr: '',
        error: null,
      }
    }
    throw new Error('Unexpected command: ' + cmd + ' ' + args.join(' '))
  }

  const result = discoverSwiftSuites({ cwd: repoRoot, exec: fakeExec })
  assert.deepEqual(calls, [
    ['swift', 'build', '--build-tests'],
    ['swift', 'test', 'list', '--skip-build'],
  ])
  assert.deepEqual(result.suites.map(s => [s.id, s.status, s.discoveredCount]), [
    ['swift:AgentDeckTests', 'ok', 1],
    ['swift:AgentDeckUnitTests', 'ok', 2],
  ])
  assert.deepEqual(result.cases.map(c => c.id), [
    'swift:AgentDeckTests.DisplayCopyTests/testAlpha',
    'swift:AgentDeckUnitTests.SessionTests/testA',
    'swift:AgentDeckUnitTests.SessionTests/testB',
  ])
  assert.equal(result.cases[0].swiftIdentifier, 'AgentDeckTests.DisplayCopyTests/testAlpha')
  assert.equal(result.cases[0].container, 'DisplayCopyTests')
  assert.equal(result.cases[0].name, 'testAlpha')
})

test('discoverSwiftSuites distinguishes build/list failure from empty Swift test target', () => {
  const buildFailed = discoverSwiftSuites({
    cwd: repoRoot,
    exec: (cmd, args) => {
      if (args[0] === 'build') {
        return { status: 1, signal: null, stdout: '', stderr: 'error: cannot compile Foo.swift\n', error: null }
      }
      throw new Error('should not list when build fails')
    },
  })
  assert.equal(buildFailed.suites.length, 1)
  assert.equal(buildFailed.suites[0].status, 'discovery_failure')
  assert.match(buildFailed.suites[0].reason, /cannot compile Foo\.swift/)
  assert.equal(buildFailed.cases.length, 0)

  const buildFailedWithSplitStreams = discoverSwiftSuites({
    cwd: repoRoot,
    exec: (cmd, args) => {
      if (args[0] === 'build') {
        return {
          status: 1,
          signal: null,
          stdout: 'Tests/AgentDeckTestSupport/XCTestEventObserver.swift:112:32: error: value of type \'XCTIssue\' has no member \'isFailure\'\n',
          stderr: 'Fetching https://github.com/example/pkg.git\nWorking copy resolved at 1.0.0\n',
          error: null,
        }
      }
      throw new Error('should not list when build fails')
    },
  })
  assert.equal(buildFailedWithSplitStreams.suites.length, 1)
  assert.equal(buildFailedWithSplitStreams.suites[0].status, 'discovery_failure')
  assert.match(buildFailedWithSplitStreams.suites[0].reason, /value of type 'XCTIssue' has no member 'isFailure'/)

  const emptyList = discoverSwiftSuites({
    cwd: repoRoot,
    skipBuild: true,
    exec: () => ({ status: 0, signal: null, stdout: '\n', stderr: '', error: null }),
  })
  assert.equal(emptyList.suites.length, 1)
  assert.equal(emptyList.suites[0].status, 'empty_suite')
  assert.equal(emptyList.cases.length, 0)
})

test('discoverSwiftSuites matches live swift test list 1:1 on this commit', () => {
  const raw = spawnSync('swift', ['test', 'list', '--skip-build'], {
    cwd: repoRoot,
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
  })
  assert.equal(raw.status, 0, raw.stderr)
  const expectedIdentifiers = raw.stdout
    .split(/\r?\n/)
    .map(line => line.trim())
    .filter(Boolean)
    .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0))

  const result = discoverSwiftSuites({ cwd: repoRoot, skipBuild: true })
  assert.equal(result.suites.every(s => s.status === 'ok'), true)
  const actualIdentifiers = result.cases.map(c => c.swiftIdentifier)
  assert.deepEqual(actualIdentifiers, expectedIdentifiers)
  assert.ok(actualIdentifiers.length > 0)
})

test('buildManifest is byte-for-byte deterministic on repeated runs and records commit, selection, suites, and stable IDs', async () => {
  const first = await buildManifest({
    cwd: repoRoot,
    suites: ['node:agent-monitor'],
    commit: 'd7adfe4497eb0b3c673e7bf5347fe7e25f39f33a',
  })
  const second = await buildManifest({
    cwd: repoRoot,
    suites: ['node:agent-monitor'],
    commit: 'd7adfe4497eb0b3c673e7bf5347fe7e25f39f33a',
  })

  assert.equal(first.schemaVersion, 1)
  assert.equal(first.commit, 'd7adfe4497eb0b3c673e7bf5347fe7e25f39f33a')
  assert.deepEqual(first.selection, { suites: ['node:agent-monitor'], filter: null })
  assert.equal(first.status, 'ok')
  assert.ok(first.summary.discoveredCases >= 33, `Expected at least 33 discovered cases, got ${first.summary.discoveredCases}`)
  assert.equal(first.summary.selectedCases, first.summary.discoveredCases)
  assert.equal(JSON.stringify(first, null, 2), JSON.stringify(second, null, 2))
})

test('buildManifest distinguishes empty_suite, filtered_out, and discovery_failure', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-inv-status-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  await writeFile(join(dir, 'ok.test.mjs'), `import { test } from 'node:test'\ntest('case alpha', () => {})\n`, 'utf8')
  await writeFile(join(dir, 'empty.test.mjs'), `import { test } from 'node:test'\n`, 'utf8')
  await writeFile(join(dir, 'broken.test.mjs'), `import { test } from 'node:test'\nthrow new Error('boom during load')\n`, 'utf8')

  const filteredOut = await buildManifest({
    cwd: dir,
    commit: 'abc1234',
    suites: ['node:ok'],
    filter: 'does-not-match-anything',
    nodeSuites: [{ id: 'node:ok', target: '.', files: ['ok.test.mjs'] }],
  })
  assert.equal(filteredOut.status, 'filtered_out')
  assert.equal(filteredOut.summary.discoveredCases, 1)
  assert.equal(filteredOut.summary.selectedCases, 0)
  assert.equal(filteredOut.suites[0].status, 'filtered_out')
  assert.match(filteredOut.reason, /matched 0/i)

  const emptySuite = await buildManifest({
    cwd: dir,
    commit: 'abc1234',
    suites: ['node:empty'],
    nodeSuites: [{ id: 'node:empty', target: '.', files: ['empty.test.mjs'] }],
  })
  assert.equal(emptySuite.status, 'empty_suite')
  assert.equal(emptySuite.summary.discoveredCases, 0)
  assert.equal(emptySuite.summary.selectedCases, 0)
  assert.equal(emptySuite.suites[0].status, 'empty_suite')

  const discoveryFailure = await buildManifest({
    cwd: dir,
    commit: 'abc1234',
    suites: ['node:broken'],
    nodeSuites: [{ id: 'node:broken', target: '.', files: ['broken.test.mjs'] }],
  })
  assert.equal(discoveryFailure.status, 'discovery_failure')
  assert.equal(discoveryFailure.suites[0].status, 'discovery_failure')
  assert.match(discoveryFailure.reason, /boom during load/)

  const unknownSuite = await buildManifest({
    cwd: dir,
    commit: 'abc1234',
    suites: ['node:nonexistent'],
    nodeSuites: [{ id: 'node:ok', target: '.', files: ['ok.test.mjs'] }],
  })
  assert.equal(unknownSuite.status, 'discovery_failure')
  assert.match(unknownSuite.reason, /Unknown suite selector/i)

  const invalidRegex = await buildManifest({
    cwd: dir,
    commit: 'abc1234',
    suites: ['node:ok'],
    filter: '[unclosed',
    nodeSuites: [{ id: 'node:ok', target: '.', files: ['ok.test.mjs'] }],
  })
  assert.equal(invalidRegex.status, 'discovery_failure')
  assert.match(invalidRegex.reason, /Invalid filter/i)
})

test('diffManifests reports zero diff for identical manifests on the same commit', () => {
  const manifest = {
    schemaVersion: 1,
    commit: 'aaa1111',
    selection: { suites: ['all'], filter: null },
    status: 'ok',
    suites: [{ id: 'swift:AgentDeckTests', runner: 'swift', selectedCount: 1 }],
    cases: [{
      id: 'swift:AgentDeckTests.FooTests/testOne',
      suite: 'swift:AgentDeckTests',
      runner: 'swift',
      container: 'FooTests',
      name: 'testOne',
    }],
  }

  const diff = diffManifests(manifest, structuredClone(manifest))
  assert.equal(diff.sameCommit, true)
  assert.equal(diff.hasChanges, false)
  assert.deepEqual(diff.summary, { unchanged: 1, added: 0, removed: 0, renamed: 0 })
  assert.deepEqual(diff.added, [])
  assert.deepEqual(diff.removed, [])
  assert.deepEqual(diff.renamed, [])
})

test('diffManifests identifies added, removed, moved, explicit renames, and similar renames without false positives', () => {
  const base = {
    schemaVersion: 1,
    commit: 'aaa1111',
    selection: { suites: ['all'], filter: null },
    status: 'ok',
    suites: [
      { id: 'swift:AgentDeckTests', runner: 'swift', selectedCount: 5 },
      { id: 'node:agent-monitor', runner: 'node', selectedCount: 1 },
    ],
    cases: [
      {
        id: 'swift:AgentDeckTests.KeepTests/testUnchanged',
        suite: 'swift:AgentDeckTests',
        runner: 'swift',
        container: 'KeepTests',
        name: 'testUnchanged',
      },
      {
        id: 'swift:AgentDeckTests.MoveTests/testRelocatedRule',
        suite: 'swift:AgentDeckTests',
        runner: 'swift',
        container: 'MoveTests',
        name: 'testRelocatedRule',
      },
      {
        id: 'swift:AgentDeckTests.CopyTests/testStatusTerminologyLegacy',
        suite: 'swift:AgentDeckTests',
        runner: 'swift',
        container: 'CopyTests',
        name: 'testStatusTerminologyLegacy',
      },
      {
        id: 'swift:AgentDeckTests.ExplicitTests/testOldIdentifier',
        suite: 'swift:AgentDeckTests',
        runner: 'swift',
        container: 'ExplicitTests',
        name: 'testOldIdentifier',
      },
      {
        id: 'swift:AgentDeckTests.MiscTests/testDeletedAlpha',
        suite: 'swift:AgentDeckTests',
        runner: 'swift',
        container: 'MiscTests',
        name: 'testDeletedAlpha',
      },
      {
        id: 'node:agent-monitor:Tests/AgentMonitorTests/monitor.test.mjs::DSH web reports without scanning',
        suite: 'node:agent-monitor',
        runner: 'node',
        container: 'Tests/AgentMonitorTests/monitor.test.mjs',
        name: 'DSH web reports without scanning',
      },
    ],
  }

  const head = {
    schemaVersion: 1,
    commit: 'bbb2222',
    selection: { suites: ['all'], filter: null },
    status: 'ok',
    suites: [
      { id: 'swift:AgentDeckTests', runner: 'swift', selectedCount: 4 },
      { id: 'swift:AgentDeckUnitTests', runner: 'swift', selectedCount: 1 },
      { id: 'node:agent-monitor', runner: 'node', selectedCount: 2 },
    ],
    cases: [
      {
        id: 'swift:AgentDeckTests.KeepTests/testUnchanged',
        suite: 'swift:AgentDeckTests',
        runner: 'swift',
        container: 'KeepTests',
        name: 'testUnchanged',
      },
      {
        id: 'swift:AgentDeckUnitTests.MoveTests/testRelocatedRule',
        suite: 'swift:AgentDeckUnitTests',
        runner: 'swift',
        container: 'MoveTests',
        name: 'testRelocatedRule',
      },
      {
        id: 'swift:AgentDeckTests.CopyTests/testStatusTerminologyUpdated',
        suite: 'swift:AgentDeckTests',
        runner: 'swift',
        container: 'CopyTests',
        name: 'testStatusTerminologyUpdated',
      },
      {
        id: 'swift:AgentDeckTests.ExplicitTests/testCompletelyDifferentName',
        suite: 'swift:AgentDeckTests',
        runner: 'swift',
        container: 'ExplicitTests',
        name: 'testCompletelyDifferentName',
      },
      {
        id: 'swift:AgentDeckTests.MiscTests/testBrandNewZebra',
        suite: 'swift:AgentDeckTests',
        runner: 'swift',
        container: 'MiscTests',
        name: 'testBrandNewZebra',
      },
      {
        id: 'node:agent-monitor:Tests/AgentMonitorTests/monitor.test.mjs::DSH web reports without scanning',
        suite: 'node:agent-monitor',
        runner: 'node',
        container: 'Tests/AgentMonitorTests/monitor.test.mjs',
        name: 'DSH web reports without scanning',
      },
      {
        id: 'node:agent-monitor:Tests/AgentMonitorTests/monitor.test.mjs::DSH desktop reports without scanning',
        suite: 'node:agent-monitor',
        runner: 'node',
        container: 'Tests/AgentMonitorTests/monitor.test.mjs',
        name: 'DSH desktop reports without scanning',
      },
    ],
  }

  const diff = diffManifests(base, head, {
    renameMap: {
      'swift:AgentDeckTests.ExplicitTests/testOldIdentifier':
        'swift:AgentDeckTests.ExplicitTests/testCompletelyDifferentName',
    },
  })

  assert.equal(diff.sameCommit, false)
  assert.equal(diff.hasChanges, true)
  assert.equal(diff.base.commit, 'aaa1111')
  assert.equal(diff.head.commit, 'bbb2222')
  assert.deepEqual(diff.summary, { unchanged: 2, added: 2, removed: 1, renamed: 3 })
  assert.deepEqual(diff.added.map(c => c.id), [
    'node:agent-monitor:Tests/AgentMonitorTests/monitor.test.mjs::DSH desktop reports without scanning',
    'swift:AgentDeckTests.MiscTests/testBrandNewZebra',
  ])
  assert.deepEqual(diff.removed.map(c => c.id), [
    'swift:AgentDeckTests.MiscTests/testDeletedAlpha',
  ])
  assert.deepEqual(
    diff.renamed.map(r => [r.from.id, r.to.id, r.reason]),
    [
      [
        'swift:AgentDeckTests.CopyTests/testStatusTerminologyLegacy',
        'swift:AgentDeckTests.CopyTests/testStatusTerminologyUpdated',
        'similar-name',
      ],
      [
        'swift:AgentDeckTests.ExplicitTests/testOldIdentifier',
        'swift:AgentDeckTests.ExplicitTests/testCompletelyDifferentName',
        'explicit',
      ],
      [
        'swift:AgentDeckTests.MoveTests/testRelocatedRule',
        'swift:AgentDeckUnitTests.MoveTests/testRelocatedRule',
        'moved',
      ],
    ],
  )

  const changelog = recordCrossCommitChange({ schemaVersion: 1, entries: [] }, diff)
  assert.equal(changelog.entries.length, 1)
  assert.equal(changelog.entries[0].baseCommit, 'aaa1111')
  assert.equal(changelog.entries[0].headCommit, 'bbb2222')
  assert.deepEqual(changelog.entries[0].summary, diff.summary)

  // Re-recording the same commit transition replaces rather than duplicating
  const changelogAgain = recordCrossCommitChange(changelog, diff)
  assert.equal(changelogAgain.entries.length, 1)
})
