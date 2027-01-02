import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const cliPath = fileURLToPath(new URL('../../scripts/testing/test-cli.mjs', import.meta.url))

function runCli(args, cwd = repoRoot) {
  return spawnSync(process.execPath, [cliPath, ...args], {
    cwd,
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
  })
}

test('CLI --list writes deterministic JSON manifest without executing test bodies', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-cli-list-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const marker = join(dir, 'should-not-exist.txt')
  await writeFile(join(dir, 'sample.test.mjs'), `
import { writeFileSync } from 'node:fs'
import { test } from 'node:test'
for (const mode of ['web', 'desktop']) {
  test('mode ' + mode, () => {
    writeFileSync(${JSON.stringify(marker)}, 'executed')
  })
}
`, 'utf8')

  const out1 = join(dir, 'm1.json')
  const out2 = join(dir, 'm2.json')

  const r1 = runCli([
    '--cwd', dir,
    '--list', '--json',
    '--suite', 'node:sample',
    '--node-suite', 'node:sample=.',
    '--manifest-out', out1,
  ])
  const r2 = runCli([
    '--cwd', dir,
    '--list', '--json',
    '--suite', 'node:sample',
    '--node-suite', 'node:sample=.',
    '--manifest-out', out2,
  ])

  assert.equal(r1.status, 0, r1.stderr)
  assert.equal(r2.status, 0, r2.stderr)
  assert.equal(r1.stdout, r2.stdout)
  assert.equal(await readFile(out1, 'utf8'), await readFile(out2, 'utf8'))

  const manifest = JSON.parse(r1.stdout)
  assert.equal(manifest.status, 'ok')
  assert.equal(manifest.cases.length, 2)
  await assert.rejects(() => import('node:fs/promises').then(fs => fs.stat(marker)), { code: 'ENOENT' })
})

test('CLI execution mode records pre-run manifest BEFORE running tests and records results after', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-cli-run-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const manifestOut = join(dir, 'manifest.json')
  const runOut = join(dir, 'run-summary.json')

  // The test itself reads manifestOut during execution to prove the manifest was written BEFORE test execution!
  await writeFile(join(dir, 'verify-order.test.mjs'), `
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { test } from 'node:test'

test('manifest already exists on disk before test runs', () => {
  const manifest = JSON.parse(readFileSync(${JSON.stringify(manifestOut)}, 'utf8'))
  assert.equal(manifest.status, 'ok')
  assert.ok(manifest.commit)
  assert.deepEqual(manifest.selection, { suites: ['node:order'], filter: null })
  assert.ok(manifest.cases.some(c => c.name === 'manifest already exists on disk before test runs'))
})
`, 'utf8')

  const res = runCli([
    '--cwd', dir,
    '--suite', 'node:order',
    '--node-suite', 'node:order=.',
    '--manifest-out', manifestOut,
    '--run-out', runOut,
  ])

  assert.equal(res.status, 0, res.stderr + res.stdout)
  const runRecord = JSON.parse(await readFile(runOut, 'utf8'))
  assert.equal(runRecord.manifest.status, 'ok')
  assert.equal(runRecord.execution.status, 'passed')
  assert.equal(runRecord.execution.suites.length, 1)
  assert.equal(runRecord.execution.suites[0].id, 'node:order')
  assert.equal(runRecord.execution.suites[0].status, 'passed')
})

test('CLI returns distinct non-zero exit codes for discovery_failure, empty_suite, and filtered_out', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-cli-errors-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  await writeFile(join(dir, 'ok.test.mjs'), `import { test } from 'node:test'\ntest('real test', () => {})\n`, 'utf8')

  const emptyDir = await mkdtemp(join(tmpdir(), 'agentdeck-cli-empty-'))
  t.after(() => rm(emptyDir, { recursive: true, force: true }))

  const brokenDir = await mkdtemp(join(tmpdir(), 'agentdeck-cli-broken-'))
  t.after(() => rm(brokenDir, { recursive: true, force: true }))
  await writeFile(join(brokenDir, 'broken.test.mjs'), `import { test } from 'node:test'\nthrow new Error('load crash')\n`, 'utf8')

  const discoveryFailure = runCli([
    '--cwd', brokenDir,
    '--list', '--json',
    '--suite', 'node:broken',
    '--node-suite', 'node:broken=.',
  ])
  assert.equal(discoveryFailure.status, 2)
  assert.match(discoveryFailure.stderr, /load crash/)
  assert.equal(JSON.parse(discoveryFailure.stdout).status, 'discovery_failure')

  const emptySuite = runCli([
    '--cwd', emptyDir,
    '--list', '--json',
    '--suite', 'node:empty',
    '--node-suite', 'node:empty=.',
  ])
  assert.equal(emptySuite.status, 3)
  assert.equal(JSON.parse(emptySuite.stdout).status, 'empty_suite')

  const filteredOut = runCli([
    '--cwd', dir,
    '--list', '--json',
    '--suite', 'node:ok',
    '--node-suite', 'node:ok=.',
    '--filter', 'definitely-no-match',
  ])
  assert.equal(filteredOut.status, 4)
  assert.equal(JSON.parse(filteredOut.stdout).status, 'filtered_out')

  // Execution mode must also refuse to treat empty or filtered-out manifests as passed
  const runEmpty = runCli([
    '--cwd', emptyDir,
    '--suite', 'node:empty',
    '--node-suite', 'node:empty=.',
    '--manifest-out', join(emptyDir, 'm.json'),
    '--run-out', join(emptyDir, 'r.json'),
  ])
  assert.equal(runEmpty.status, 3)
})

test('CLI --diff compares two manifests and can record cross-commit changes', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-cli-diff-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const basePath = join(dir, 'base.json')
  const headPath = join(dir, 'head.json')
  const changelogPath = join(dir, 'changelog.json')

  const baseManifest = {
    schemaVersion: 1,
    commit: '1111111',
    selection: { suites: ['all'], filter: null },
    status: 'ok',
    suites: [{ id: 'node:sample', runner: 'node', selectedCount: 1 }],
    cases: [{
      id: 'node:sample:a.test.mjs::case one',
      suite: 'node:sample',
      runner: 'node',
      container: 'a.test.mjs',
      name: 'case one',
    }],
  }
  const headManifest = {
    schemaVersion: 1,
    commit: '2222222',
    selection: { suites: ['all'], filter: null },
    status: 'ok',
    suites: [{ id: 'node:sample', runner: 'node', selectedCount: 2 }],
    cases: [
      {
        id: 'node:sample:a.test.mjs::case one',
        suite: 'node:sample',
        runner: 'node',
        container: 'a.test.mjs',
        name: 'case one',
      },
      {
        id: 'node:sample:a.test.mjs::case two',
        suite: 'node:sample',
        runner: 'node',
        container: 'a.test.mjs',
        name: 'case two',
      },
    ],
  }
  await writeFile(basePath, JSON.stringify(baseManifest, null, 2), 'utf8')
  await writeFile(headPath, JSON.stringify(headManifest, null, 2), 'utf8')

  const res = runCli([
    '--diff', basePath, headPath,
    '--json',
    '--record-changelog', changelogPath,
    '--note', 'added case two',
  ])
  assert.equal(res.status, 0, res.stderr)
  const diff = JSON.parse(res.stdout)
  assert.equal(diff.summary.added, 1)
  assert.equal(diff.summary.unchanged, 1)
  assert.equal(diff.base.commit, '1111111')
  assert.equal(diff.head.commit, '2222222')

  const changelog = JSON.parse(await readFile(changelogPath, 'utf8'))
  assert.equal(changelog.entries.length, 1)
  assert.equal(changelog.entries[0].note, 'added case two')
  assert.deepEqual(changelog.entries[0].addedIds, ['node:sample:a.test.mjs::case two'])
})

test('CLI --filter executes only matching nested describe/it cases', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-cli-filter-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const ranPath = join(dir, 'ran.txt')
  await writeFile(join(dir, 'nested.test.mjs'), `
import { appendFileSync } from 'node:fs'
import { describe, it } from 'node:test'

describe('outer group', () => {
  it('keep target case', () => {
    appendFileSync(${JSON.stringify(ranPath)}, 'kept\\n')
  })
  it('other case', () => {
    appendFileSync(${JSON.stringify(ranPath)}, 'other\\n')
  })
})
`, 'utf8')

  const res = runCli([
    '--cwd', dir,
    '--suite', 'node:nested',
    '--node-suite', 'node:nested=.',
    '--filter', 'keep target case',
    '--manifest-out', join(dir, 'm.json'),
    '--run-out', join(dir, 'r.json'),
  ])

  assert.equal(res.status, 0, res.stderr + res.stdout)
  const ran = (await readFile(ranPath, 'utf8')).trim().split('\n')
  assert.deepEqual(ran, ['kept'])
})

test('CLI --list --json flushes piped stdout completely when manifest exceeds 64KB pipe buffer', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-cli-large-json-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  // Generate 300 parameterized cases so the pretty-printed JSON manifest comfortably exceeds 64KB
  await writeFile(join(dir, 'many.test.mjs'), `
import { test } from 'node:test'
for (let i = 0; i < 300; i += 1) {
  test('large manifest flush regression case number ' + String(i).padStart(4, '0') + ' with padding payload', () => {})
}
`, 'utf8')

  const res = runCli([
    '--cwd', dir,
    '--list', '--json',
    '--suite', 'node:many',
    '--node-suite', 'node:many=.',
  ])
  assert.equal(res.status, 0, res.stderr)
  assert.ok(Buffer.byteLength(res.stdout, 'utf8') > 65536, `expected >64KB output, got ${Buffer.byteLength(res.stdout, 'utf8')}`)
  const manifest = JSON.parse(res.stdout)
  assert.equal(manifest.status, 'ok')
  assert.equal(manifest.cases.length, 300)
})
