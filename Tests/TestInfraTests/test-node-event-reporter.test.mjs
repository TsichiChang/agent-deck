import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'

const reporterPath = fileURLToPath(new URL('../../scripts/testing/node-event-reporter.mjs', import.meta.url))
const hookPath = fileURLToPath(new URL('../../scripts/testing/node-exec-hook.mjs', import.meta.url))

function parseNdjson(raw) {
  return raw
    .split(/\r?\n/)
    .map(line => line.trim())
    .filter(Boolean)
    .map(line => JSON.parse(line))
}

test('node-event-reporter emits per-case NDJSON for pass, fail, skip with reason, parameterized loops, and nested suites', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-node-rep-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const testFile = join(dir, 'sample.test.mjs')
  const eventsPath = join(dir, 'events.ndjson')
  await writeFile(testFile, `
import assert from 'node:assert/strict'
import { describe, it, test } from 'node:test'

for (const mode of ['web', 'desktop']) {
  test('DSH ' + mode + ' reports state', () => {
    assert.equal(mode.length > 0, true)
  })
}

test('runtime skip with explicit reason', t => {
  t.skip('macOS 15 API unavailable in test host')
})

test.skip('declared skip case', () => {
  throw new Error('must not run')
})

describe('nested group', () => {
  it('fails with assertion diff', () => {
    assert.strictEqual('actual-value', 'expected-value')
  })
})
`, 'utf8')

  const childEnv = {
    ...process.env,
    AGENTDECK_NODE_EVENTS_PATH: eventsPath,
  }
  delete childEnv.NODE_TEST_CONTEXT

  const res = spawnSync(
    process.execPath,
    [
      '--import',
      hookPath,
      '--test',
      '--test-reporter=spec',
      '--test-reporter-destination=stdout',
      `--test-reporter=${reporterPath}`,
      '--test-reporter-destination=stdout',
      'sample.test.mjs',
    ],
    {
      cwd: dir,
      env: childEnv,
      encoding: 'utf8',
    },
  )

  assert.equal(res.status, 1)
  const events = parseNdjson(await readFile(eventsPath, 'utf8'))

  const finishes = events.filter(e => e.type === 'case_finish')
  const byName = new Map(finishes.map(e => [`${e.suitePath.join(' > ')}|${e.name}`, e]))

  assert.equal(byName.get('|DSH web reports state')?.outcome, 'passed')
  assert.equal(byName.get('|DSH desktop reports state')?.outcome, 'passed')

  const runtimeSkip = byName.get('|runtime skip with explicit reason')
  assert.equal(runtimeSkip?.outcome, 'skipped')
  assert.equal(runtimeSkip?.skipReason, 'macOS 15 API unavailable in test host')

  const declaredSkip = byName.get('|declared skip case')
  assert.equal(declaredSkip?.outcome, 'skipped')

  const failed = byName.get('nested group|fails with assertion diff')
  assert.equal(failed?.outcome, 'failed')
  assert.equal(failed?.error?.expected, 'expected-value')
  assert.equal(failed?.error?.actual, 'actual-value')
  assert.equal(failed?.error?.code, 'ERR_ASSERTION')

  const starts = events.filter(e => e.type === 'case_start')
  assert.ok(starts.some(s => s.name === 'DSH web reports state'))
  assert.ok(starts.some(s => s.name === 'fails with assertion diff' && s.suitePath[0] === 'nested group'))
})

test('node-event-reporter flushes case_start before a test abruptly crashes the process', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-node-crash-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  const testFile = join(dir, 'crash.test.mjs')
  const eventsPath = join(dir, 'events.ndjson')
  await writeFile(testFile, `
import { test } from 'node:test'

test('passes before crash', () => {})

test('crashes mid execution', () => {
  process.exit(42)
})

test('never starts after crash', () => {})
`, 'utf8')

  const childEnv = {
    ...process.env,
    AGENTDECK_NODE_EVENTS_PATH: eventsPath,
  }
  delete childEnv.NODE_TEST_CONTEXT

  const res = spawnSync(
    process.execPath,
    [
      '--import',
      hookPath,
      '--test',
      '--test-reporter=spec',
      '--test-reporter-destination=stdout',
      `--test-reporter=${reporterPath}`,
      '--test-reporter-destination=stdout',
      'crash.test.mjs',
    ],
    {
      cwd: dir,
      env: childEnv,
      encoding: 'utf8',
    },
  )

  assert.notEqual(res.status, 0)
  const events = parseNdjson(await readFile(eventsPath, 'utf8'))

  const passFinish = events.find(e => e.type === 'case_finish' && e.name === 'passes before crash')
  assert.equal(passFinish?.outcome, 'passed')

  const crashStart = events.find(e => e.type === 'case_start' && e.name === 'crashes mid execution')
  assert.ok(crashStart, 'expected case_start for crashing test to be flushed')

  const crashFinish = events.find(e => e.type === 'case_finish' && e.name === 'crashes mid execution')
  assert.equal(crashFinish, undefined, 'abrupt process.exit must not emit a normal case_finish')

  const neverStart = events.find(e => e.type === 'case_start' && e.name === 'never starts after crash')
  assert.equal(neverStart, undefined, 'subsequent test must not emit case_start after crash')
})
