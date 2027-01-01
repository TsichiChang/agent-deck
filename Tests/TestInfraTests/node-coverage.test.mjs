import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { analyzeNodeCoverage } from '../../scripts/testing/node-coverage.mjs'
import { runUnifiedTests } from '../../scripts/testing/runner.mjs'

const cliPath = fileURLToPath(new URL('../../scripts/testing/test-cli.mjs', import.meta.url))

async function createNodeCoverageFixture(dir) {
  await mkdir(join(dir, 'Vendor/agent-monitor/src'), { recursive: true })
  await mkdir(join(dir, 'Vendor/agent-monitor/bin'), { recursive: true })
  await mkdir(join(dir, 'Tests/FixtureMonitorTests'), { recursive: true })

  // AgentDeck-owned host module with a branch executed ONLY inside spawned child processes
  await writeFile(join(dir, 'Vendor/agent-monitor/agentdeck-monitor-host.mjs'), `#!/usr/bin/env node
// Host module comment
export function dispatchHostMode(mode) {
  if (mode === 'child-only-branch') {
    const tag = 'executed-in-subprocess'
    return tag.toUpperCase()
  }
  if (mode === 'never-taken-branch') {
    const dead = 'unreachable-in-test'
    return dead
  }
  return 'default'
}

const [mode] = process.argv.slice(2)
if (mode) {
  process.stdout.write(dispatchHostMode(mode) + '\\n')
}
`, 'utf8')

  // AgentDeck-owned scanner module
  await writeFile(join(dir, 'Vendor/agent-monitor/agentdeck-fast-scanners.mjs'), `export function scanFast(flag) {
  if (flag) {
    return ['fast-hit']
  }
  return []
}
`, 'utf8')

  // AgentDeck-owned T3 AGY scanner module
  await writeFile(join(dir, 'Vendor/agent-monitor/agentdeck-t3-agy.mjs'), `export function scanT3Agy(active) {
  if (active) {
    return { scope: 'full', count: 1 }
  }
  return { scope: 'full', count: 0 }
}
`, 'utf8')

  // Upstream vendored file
  await writeFile(join(dir, 'Vendor/agent-monitor/src/host.js'), `export function upstreamHelper(x) {
  if (x) {
    return x + 1
  }
  return 0
}
`, 'utf8')

  // Generated file (Ajv-style validator)
  await writeFile(join(dir, 'Vendor/agent-monitor/src/validators.cjs'), `"use strict";
exports.validFrame = function validFrame(v) {
  return Boolean(v)
}
`, 'utf8')

  // Test that spawns agentdeck-monitor-host.mjs with a REBUILT clean environment (no process.env spread!)
  await writeFile(join(dir, 'Tests/FixtureMonitorTests/subprocess.test.mjs'), `
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { scanFast } from '../../Vendor/agent-monitor/agentdeck-fast-scanners.mjs'
import { scanT3Agy } from '../../Vendor/agent-monitor/agentdeck-t3-agy.mjs'
import { upstreamHelper } from '../../Vendor/agent-monitor/src/host.js'

const hostPath = fileURLToPath(new URL('../../Vendor/agent-monitor/agentdeck-monitor-host.mjs', import.meta.url))

test('spawns monitor host with rebuilt clean env and hits child-only branch', () => {
  const res = spawnSync(process.execPath, [hostPath, 'child-only-branch'], {
    env: { HOME: '/tmp', PATH: '' },
    encoding: 'utf8',
  })
  assert.equal(res.status, 0, res.stderr)
  assert.equal(res.stdout.trim(), 'EXECUTED-IN-SUBPROCESS')
})

test('exercises fast scanner, t3 scanner, and upstream helper', () => {
  assert.deepEqual(scanFast(true), ['fast-hit'])
  assert.deepEqual(scanT3Agy(true), { scope: 'full', count: 1 })
  assert.equal(upstreamHelper(1), 2)
})
`, 'utf8')
}

test('real spawn path with rebuilt clean env collects coverage for branch executed only in child process', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-node-cov-spawn-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await createNodeCoverageFixture(dir)

  const result = await runUnifiedTests({
    cwd: dir,
    suites: ['node'],
    nodeSuites: [{ id: 'node:fixture', target: 'Tests/FixtureMonitorTests' }],
    coverage: 'node',
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: join(dir, 'out/run-summary.json'),
    htmlOut: join(dir, 'out/report.html'),
    quiet: true,
    commit: 'fixture-spawn',
  })

  assert.equal(result.exitCode, 0)
  const nodeCov = result.report.coverage?.node
  assert.ok(nodeCov, 'Expected report.coverage.node to be populated when coverage="node"')
  assert.equal(nodeCov.status, 'collected')

  const hostMod = nodeCov.modules.find(m => m.path === 'Vendor/agent-monitor/agentdeck-monitor-host.mjs')
  assert.ok(hostMod, 'Expected agentdeck-monitor-host.mjs in business modules')
  assert.equal(hostMod.status, 'collected')
  assert.equal(hostMod.role, 'entry_host')
  // Lines 5-6 are inside child-only-branch -> MUST be covered!
  assert.ok(!hostMod.uncoveredLineNumbers.includes(5), 'Child-only branch line 5 must be covered')
  assert.ok(!hostMod.uncoveredLineNumbers.includes(6), 'Child-only branch line 6 must be covered')
  // Lines 9-10 are inside never-taken-branch -> MUST be uncovered!
  assert.ok(hostMod.uncoveredLineNumbers.includes(9), 'Never-taken branch line 9 must be uncovered')
  assert.ok(hostMod.uncoveredLineNumbers.includes(10), 'Never-taken branch line 10 must be uncovered')
  assert.ok(hostMod.coveredLines > 0)
  assert.equal(hostMod.coveredLines + hostMod.uncoveredLines, hostMod.executableLines)
})

test('CLI --coverage node and --coverage-base write sanitized JSON and HTML coverage reports', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-node-cov-cli-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await createNodeCoverageFixture(dir)

  // Initialize git repo so --coverage-base HEAD yields not_applicable (0 new lines)
  const git = args => {
    const res = spawnSync('git', args, { cwd: dir, encoding: 'utf8' })
    assert.equal(res.status, 0, `git ${args.join(' ')} failed: ${res.stderr}`)
  }
  git(['init', '-b', 'main'])
  git(['config', 'user.email', 'test@agentdeck.local'])
  git(['config', 'user.name', 'AgentDeck Test'])
  git(['add', '.'])
  git(['commit', '-m', 'initial fixture'])

  const runOut = join(dir, 'out/run-summary.json')
  const htmlOut = join(dir, 'out/report.html')
  const nodeCovOut = join(dir, 'out/node-coverage.json')

  const cli = spawnSync(process.execPath, [
    cliPath,
    '--cwd', dir,
    '--suite', 'node',
    '--node-suite', 'node:fixture=Tests/FixtureMonitorTests',
    '--coverage', 'node',
    '--coverage-base', 'HEAD',
    '--manifest-out', join(dir, 'out/manifest.json'),
    '--run-out', runOut,
    '--html-out', htmlOut,
    '--node-coverage-out', nodeCovOut,
    '--json',
  ], { encoding: 'utf8' })

  assert.equal(cli.status, 0, cli.stderr)
  const summary = JSON.parse(await readFile(runOut, 'utf8'))
  const standalone = JSON.parse(await readFile(nodeCovOut, 'utf8'))
  const html = await readFile(htmlOut, 'utf8')

  assert.deepEqual(standalone, summary.coverage.node)
  assert.equal(standalone.redacted, true)
  assert.equal(standalone.targets.coreBusinessPct, 90)
  assert.equal(standalone.targets.newBusinessPct, 85)
  assert.equal(standalone.newBusinessLines.status, 'not_applicable')
  assert.equal(standalone.newBusinessLines.baseRef, 'HEAD')

  // HTML must independently present Node coverage baseline, roles, modules, and new-lines comparison
  assert.match(html, /id="node-coverage"/)
  assert.match(html, /data-coverage-language="node"/)
  assert.match(html, /Vendor\/agent-monitor\/agentdeck-monitor-host\.mjs/)
  assert.match(html, /Vendor\/agent-monitor\/agentdeck-fast-scanners\.mjs/)
  assert.match(html, /Vendor\/agent-monitor\/agentdeck-t3-agy\.mjs/)
  assert.match(html, /Entry &amp; Host/)
  assert.match(html, /Scanners/)
  assert.match(html, /not_applicable/)

  // Zero personal paths in JSON & HTML
  const jsonText = JSON.stringify(summary)
  assert.doesNotMatch(jsonText, /\/Users\/[^/\s"]+/)
  assert.doesNotMatch(html, /\/Users\/[^/\s"]+/)
})

test('source, packaged dist/ copy, and deleted temp copy deduplicate to count once while ignoring unrelated stubs', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-node-cov-dedup-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await createNodeCoverageFixture(dir)

  // Create a packaged replica inside dist/AgentDeck.app/Contents/Resources/agent-monitor/
  const distDir = join(dir, 'dist/AgentDeck.app/Contents/Resources/agent-monitor')
  await mkdir(distDir, { recursive: true })
  const srcHost = join(dir, 'Vendor/agent-monitor/agentdeck-monitor-host.mjs')
  const distHost = join(distDir, 'agentdeck-monitor-host.mjs')
  await cp(srcHost, distHost)

  // Rewrite test to run canonical source (child-only-branch), dist/ replica (never-taken-branch),
  // a short-lived temp copy deleted in t.after (default branch), AND an unrelated stub script with the same basename.
  await writeFile(join(dir, 'Tests/FixtureMonitorTests/subprocess.test.mjs'), `
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { cp, mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { scanFast } from '../../Vendor/agent-monitor/agentdeck-fast-scanners.mjs'
import { scanT3Agy } from '../../Vendor/agent-monitor/agentdeck-t3-agy.mjs'

const srcHost = fileURLToPath(new URL('../../Vendor/agent-monitor/agentdeck-monitor-host.mjs', import.meta.url))
const distHost = fileURLToPath(new URL('../../dist/AgentDeck.app/Contents/Resources/agent-monitor/agentdeck-monitor-host.mjs', import.meta.url))

test('deduplicates canonical, dist copy, and cleaned-up temp copy', async t => {
  const r1 = spawnSync(process.execPath, [srcHost, 'child-only-branch'], { env: { HOME: '/tmp', PATH: '' }, encoding: 'utf8' })
  assert.equal(r1.status, 0)

  const r2 = spawnSync(process.execPath, [distHost, 'never-taken-branch'], { env: { HOME: '/tmp', PATH: '' }, encoding: 'utf8' })
  assert.equal(r2.status, 0)

  const tempRuntimeDir = await mkdtemp(join(tmpdir(), 'agentdeck-runtime-copy-'))
  const tempHost = join(tempRuntimeDir, 'agentdeck-monitor-host.mjs')
  await cp(srcHost, tempHost)
  t.after(() => rm(tempRuntimeDir, { recursive: true, force: true }))
  const r3 = spawnSync(process.execPath, [tempHost, 'other-mode'], { env: { HOME: '/tmp', PATH: '' }, encoding: 'utf8' })
  assert.equal(r3.status, 0)
  assert.equal(r3.stdout.trim(), 'default')

  // Unrelated 2-line stub with the same filename must NOT merge or corrupt denominator
  const stubDir = await mkdtemp(join(tmpdir(), 'agentdeck-stub-'))
  const stubHost = join(stubDir, 'agentdeck-monitor-host.mjs')
  await writeFile(stubHost, 'console.log("stub-only")\\n', 'utf8')
  t.after(() => rm(stubDir, { recursive: true, force: true }))
  const r4 = spawnSync(process.execPath, [stubHost], { env: { HOME: '/tmp', PATH: '' }, encoding: 'utf8' })
  assert.equal(r4.status, 0)

  assert.deepEqual(scanFast(true), ['fast-hit'])
  assert.deepEqual(scanT3Agy(true), { scope: 'full', count: 1 })
})
`, 'utf8')

  const result = await runUnifiedTests({
    cwd: dir,
    suites: ['node'],
    nodeSuites: [{ id: 'node:fixture', target: 'Tests/FixtureMonitorTests' }],
    coverage: 'node',
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: join(dir, 'out/run-summary.json'),
    htmlOut: join(dir, 'out/report.html'),
    quiet: true,
    commit: 'fixture-dedup',
  })

  assert.equal(result.exitCode, 0)
  const nc = result.report.coverage.node
  const hostModules = nc.modules.filter(m => m.path.includes('agentdeck-monitor-host.mjs'))
  assert.equal(hostModules.length, 1, 'Canonical source and packaged/temp copies must count ONLY ONCE')

  const hostMod = hostModules[0]
  assert.equal(hostMod.status, 'collected')
  assert.equal(hostMod.executableLines, 11, 'Denominator must stay exact single-file executable line count')
  assert.equal(hostMod.coveredLines, 11, 'Union of canonical + dist + deleted temp copy covers all 11 executable lines')
  assert.equal(hostMod.uncoveredLines, 0)
  assert.equal(hostMod.lineCoveragePct, 100)
  assert.equal(hostMod.gapToTargetPct, 0)
  assert.equal(hostMod.deduplicatedCopyCount, 2)
  assert.equal(nc.summary.deduplication.deduplicatedCopyEntries, 2)
  // Deduplicated copy paths must be sanitized
  assert.doesNotMatch(JSON.stringify(nc.summary.deduplication), /\/Users\/[^/\s"]+/)
})

test('merging V8 coverage dumps from repeated executions keeps line counts and denominators identical', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-node-cov-merge-'))
  const cov1 = await mkdtemp(join(tmpdir(), 'agentdeck-v8-run1-'))
  const cov2 = await mkdtemp(join(tmpdir(), 'agentdeck-v8-run2-'))
  t.after(async () => {
    await rm(dir, { recursive: true, force: true })
    await rm(cov1, { recursive: true, force: true })
    await rm(cov2, { recursive: true, force: true })
  })
  await createNodeCoverageFixture(dir)

  const runOnce = covDir => {
    const res = spawnSync(process.execPath, ['--test', 'Tests/FixtureMonitorTests/subprocess.test.mjs'], {
      cwd: dir,
      env: { ...process.env, NODE_V8_COVERAGE: covDir },
      encoding: 'utf8',
    })
    assert.equal(res.status, 0, res.stderr)
  }

  runOnce(cov1)
  runOnce(cov2)

  const single = await analyzeNodeCoverage({ cwd: dir, v8CoverageDirs: [cov1], commit: 'merge-test' })
  const merged = await analyzeNodeCoverage({ cwd: dir, v8CoverageDirs: [cov1, cov2], commit: 'merge-test' })

  assert.equal(merged.summary.business.executableLines, single.summary.business.executableLines)
  assert.equal(merged.summary.business.coveredLines, single.summary.business.coveredLines)
  assert.equal(merged.summary.business.uncoveredLines, single.summary.business.uncoveredLines)
  assert.equal(merged.summary.business.lineCoveragePct, single.summary.business.lineCoveragePct)
  assert.equal(merged.summary.business.gapToTargetPct, single.summary.business.gapToTargetPct)

  for (let i = 0; i < single.modules.length; i += 1) {
    assert.equal(merged.modules[i].path, single.modules[i].path)
    assert.equal(merged.modules[i].executableLines, single.modules[i].executableLines)
    assert.equal(merged.modules[i].coveredLines, single.modules[i].coveredLines)
    assert.deepEqual(merged.modules[i].uncoveredLineNumbers, single.modules[i].uncoveredLineNumbers)
    assert.equal(merged.modules[i].lineCoveragePct, single.modules[i].lineCoveragePct)
    assert.equal(merged.modules[i].dumpCount, single.modules[i].dumpCount * 2)
  }
})

test('omitting subprocess or module coverage marks modules uncollected and never reuses prior run data', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-node-cov-uncollected-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await createNodeCoverageFixture(dir)

  const outOpts = {
    cwd: dir,
    suites: ['node'],
    nodeSuites: [{ id: 'node:fixture', target: 'Tests/FixtureMonitorTests' }],
    coverage: 'node',
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: join(dir, 'out/run-summary.json'),
    htmlOut: join(dir, 'out/report.html'),
    nodeCoverageOut: join(dir, 'out/node-coverage.json'),
    quiet: true,
  }

  // Run 1: all 3 business modules collected and written to out/
  const run1 = await runUnifiedTests({ ...outOpts, commit: 'run-1' })
  assert.equal(run1.exitCode, 0)
  assert.equal(run1.report.coverage.node.status, 'collected')
  assert.equal(run1.report.coverage.node.summary.business.uncollectedCount, 0)
  const run1Denominator = run1.report.coverage.node.summary.business.executableLines

  // Run 2: deliberately strip NODE_V8_COVERAGE from child subprocess AND omit importing agentdeck-t3-agy.mjs
  await writeFile(join(dir, 'Tests/FixtureMonitorTests/subprocess.test.mjs'), `
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { scanFast } from '../../Vendor/agent-monitor/agentdeck-fast-scanners.mjs'

const hostPath = fileURLToPath(new URL('../../Vendor/agent-monitor/agentdeck-monitor-host.mjs', import.meta.url))

test('subprocess coverage deliberately omitted', () => {
  const res = spawnSync(process.execPath, [hostPath, 'child-only-branch'], {
    env: { HOME: '/tmp', PATH: '', NODE_V8_COVERAGE: undefined },
    encoding: 'utf8',
  })
  assert.equal(res.status, 0)
  assert.deepEqual(scanFast(true), ['fast-hit'])
})
`, 'utf8')

  const run2 = await runUnifiedTests({ ...outOpts, commit: 'run-2' })
  assert.equal(run2.exitCode, 0)
  const nc2 = run2.report.coverage.node
  assert.equal(nc2.status, 'incomplete')
  assert.equal(nc2.summary.business.status, 'incomplete')
  assert.equal(nc2.summary.business.executableLines, run1Denominator, 'Denominator must remain stable across runs')
  assert.equal(nc2.summary.business.uncollectedCount, 2)
  assert.deepEqual(nc2.summary.business.uncollectedModules, [
    'Vendor/agent-monitor/agentdeck-monitor-host.mjs',
    'Vendor/agent-monitor/agentdeck-t3-agy.mjs',
  ])

  const hostMod = nc2.modules.find(m => m.path === 'Vendor/agent-monitor/agentdeck-monitor-host.mjs')
  assert.equal(hostMod.status, 'uncollected')
  assert.equal(hostMod.coveredLines, 0)
  assert.equal(hostMod.lineCoveragePct, null)
  assert.equal(hostMod.gapToTargetPct, 90)
  assert.ok(hostMod.uncollectedReason)

  const agyMod = nc2.modules.find(m => m.path === 'Vendor/agent-monitor/agentdeck-t3-agy.mjs')
  assert.equal(agyMod.status, 'uncollected')
  assert.equal(agyMod.coveredLines, 0)

  const fastMod = nc2.modules.find(m => m.path === 'Vendor/agent-monitor/agentdeck-fast-scanners.mjs')
  assert.equal(fastMod.status, 'collected')
  assert.ok(fastMod.coveredLines > 0)

  // HTML must display uncollected badge
  assert.match(run2.html, /data-coverage-status="uncollected"/)
})

test('separates AgentDeck business modules by role from upstream, generated, dependencies, and tests', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-node-cov-classify-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await createNodeCoverageFixture(dir)

  // Add a third-party dependency inside Vendor/agent-monitor/node_modules/
  await mkdir(join(dir, 'Vendor/agent-monitor/node_modules/fake-dep'), { recursive: true })
  await writeFile(join(dir, 'Vendor/agent-monitor/node_modules/fake-dep/index.js'), `export function depFn(v) { return v * 2 }\n`, 'utf8')
  await writeFile(join(dir, 'Tests/FixtureMonitorTests/deps-and-gen.test.mjs'), `
import assert from 'node:assert/strict'
import { createRequire } from 'node:module'
import { test } from 'node:test'
import { depFn } from '../../Vendor/agent-monitor/node_modules/fake-dep/index.js'

const require = createRequire(import.meta.url)
const validators = require('../../Vendor/agent-monitor/src/validators.cjs')

test('loads generated validator and node_modules dependency', () => {
  assert.equal(validators.validFrame(true), true)
  assert.equal(depFn(21), 42)
})
`, 'utf8')

  const result = await runUnifiedTests({
    cwd: dir,
    suites: ['node'],
    nodeSuites: [{ id: 'node:fixture', target: 'Tests/FixtureMonitorTests' }],
    coverage: 'node',
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: join(dir, 'out/run-summary.json'),
    htmlOut: join(dir, 'out/report.html'),
    quiet: true,
    commit: 'fixture-classify',
  })

  assert.equal(result.exitCode, 0)
  const nc = result.report.coverage.node

  // Business modules contain ONLY AgentDeck-owned files
  assert.deepEqual(
    nc.modules.map(m => m.path),
    [
      'Vendor/agent-monitor/agentdeck-fast-scanners.mjs',
      'Vendor/agent-monitor/agentdeck-monitor-host.mjs',
      'Vendor/agent-monitor/agentdeck-t3-agy.mjs',
    ],
  )
  assert.ok(nc.summary.byRole.entry_host)
  assert.equal(nc.summary.byRole.entry_host.moduleCount, 1)
  assert.ok(nc.summary.byRole.scanner)
  assert.equal(nc.summary.byRole.scanner.moduleCount, 2)

  // Non-business categories are reported separately
  assert.deepEqual(nc.nonBusinessModules.upstream.map(m => m.path), ['Vendor/agent-monitor/src/host.js'])
  assert.deepEqual(nc.nonBusinessModules.generated.map(m => m.path), ['Vendor/agent-monitor/src/validators.cjs'])
  assert.equal(nc.summary.nonBusiness.generated.collectedCount, 1)
  assert.ok(nc.summary.nonBusiness.dependencies.ignoredScriptCount >= 1)
  // Test files are completely excluded from business and non-business denominators
  const allReportedPaths = [
    ...nc.modules.map(m => m.path),
    ...nc.nonBusinessModules.upstream.map(m => m.path),
    ...nc.nonBusinessModules.generated.map(m => m.path),
  ]
  assert.ok(allReportedPaths.every(p => !p.startsWith('Tests/')))
})

test('computes new/modified business line coverage against git base ref and 85% target', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-node-cov-delta-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await createNodeCoverageFixture(dir)

  const git = args => {
    const res = spawnSync('git', args, { cwd: dir, encoding: 'utf8' })
    assert.equal(res.status, 0, `git ${args.join(' ')} failed: ${res.stderr}`)
  }
  git(['init', '-b', 'main'])
  git(['config', 'user.email', 'test@agentdeck.local'])
  git(['config', 'user.name', 'AgentDeck Test'])
  git(['add', '.'])
  git(['commit', '-m', 'base commit'])

  // Append a new business function with 4 executable lines + 2 comment lines
  const fastPath = join(dir, 'Vendor/agent-monitor/agentdeck-fast-scanners.mjs')
  const origFast = await readFile(fastPath, 'utf8')
  await writeFile(fastPath, origFast + `
// Newly added business comment 1
// Newly added business comment 2
export function classifyNewEvent(kind) {
  if (kind === 'hit') {
    return 'covered-new-line'
  }
  return 'uncovered-new-line'
}
`, 'utf8')

  // Test covers only the 'hit' branch (3 of 4 executable lines: declaration, if, return 'covered-new-line'; line 'uncovered-new-line' is uncovered -> 75% < 85%)
  const testPath = join(dir, 'Tests/FixtureMonitorTests/subprocess.test.mjs')
  const origTest = await readFile(testPath, 'utf8')
  await writeFile(testPath, origTest.replace(
    "import { scanFast } from '../../Vendor/agent-monitor/agentdeck-fast-scanners.mjs'",
    "import { classifyNewEvent, scanFast } from '../../Vendor/agent-monitor/agentdeck-fast-scanners.mjs'",
  ) + `
test('partially covers newly added business lines', () => {
  assert.equal(classifyNewEvent('hit'), 'covered-new-line')
})
`, 'utf8')

  const partial = await runUnifiedTests({
    cwd: dir,
    suites: ['node'],
    nodeSuites: [{ id: 'node:fixture', target: 'Tests/FixtureMonitorTests' }],
    coverage: 'node',
    coverageBase: 'HEAD',
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: join(dir, 'out/run-summary.json'),
    htmlOut: join(dir, 'out/report.html'),
    quiet: true,
    commit: 'delta-partial',
  })

  assert.equal(partial.exitCode, 0)
  const nlPartial = partial.report.coverage.node.newBusinessLines
  assert.equal(nlPartial.status, 'measured')
  assert.equal(nlPartial.baseRef, 'HEAD')
  assert.equal(nlPartial.executableLines, 4)
  assert.equal(nlPartial.coveredLines, 3)
  assert.equal(nlPartial.uncoveredLines, 1)
  assert.equal(nlPartial.lineCoveragePct, 75)
  assert.equal(nlPartial.targetPct, 85)
  assert.equal(nlPartial.gapToTargetPct, 10)
  assert.equal(nlPartial.meetsTarget, false)

  // Now cover the remaining branch -> 100% >= 85%, gap = 0
  await writeFile(testPath, (await readFile(testPath, 'utf8')) + `
test('covers remaining newly added business branch', () => {
  assert.equal(classifyNewEvent('miss'), 'uncovered-new-line')
})
`, 'utf8')

  const full = await runUnifiedTests({
    cwd: dir,
    suites: ['node'],
    nodeSuites: [{ id: 'node:fixture', target: 'Tests/FixtureMonitorTests' }],
    coverage: 'node',
    coverageBase: 'HEAD',
    manifestOut: join(dir, 'out/manifest.json'),
    runOut: join(dir, 'out/run-summary.json'),
    htmlOut: join(dir, 'out/report.html'),
    quiet: true,
    commit: 'delta-full',
  })

  assert.equal(full.exitCode, 0)
  const nlFull = full.report.coverage.node.newBusinessLines
  assert.equal(nlFull.status, 'measured')
  assert.equal(nlFull.executableLines, 4)
  assert.equal(nlFull.coveredLines, 4)
  assert.equal(nlFull.uncoveredLines, 0)
  assert.equal(nlFull.lineCoveragePct, 100)
  assert.equal(nlFull.gapToTargetPct, 0)
  assert.equal(nlFull.meetsTarget, true)
})

test('CLI --coverage without argument enables Node coverage and invalid --coverage value exits 2', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-node-cov-flags-'))
  t.after(() => rm(dir, { recursive: true, force: true }))
  await createNodeCoverageFixture(dir)

  const okCli = spawnSync(process.execPath, [
    cliPath,
    '--cwd', dir,
    '--coverage',
    '--suite', 'node',
    '--node-suite', 'node:fixture=Tests/FixtureMonitorTests',
    '--manifest-out', join(dir, 'out/manifest.json'),
    '--run-out', join(dir, 'out/run-summary.json'),
    '--html-out', join(dir, 'out/report.html'),
    '--json',
  ], { encoding: 'utf8' })

  assert.equal(okCli.status, 0, okCli.stderr)
  const report = JSON.parse(okCli.stdout)
  assert.equal(report.coverage?.node?.status, 'collected')

  const badCli = spawnSync(process.execPath, [
    cliPath,
    '--cwd', dir,
    '--coverage', 'python',
  ], { encoding: 'utf8' })
  assert.equal(badCli.status, 2)
  assert.match(badCli.stderr, /Invalid --coverage value/)
})

test('empty or missing V8 coverage directory marks all business modules uncollected', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-node-cov-empty-'))
  const emptyCovDir = await mkdtemp(join(tmpdir(), 'agentdeck-node-cov-emptyv8-'))
  t.after(async () => {
    await rm(dir, { recursive: true, force: true })
    await rm(emptyCovDir, { recursive: true, force: true })
  })
  await createNodeCoverageFixture(dir)

  const report = await analyzeNodeCoverage({
    cwd: dir,
    v8CoverageDir: emptyCovDir,
    commit: 'empty-v8',
  })

  assert.equal(report.status, 'uncollected')
  assert.equal(report.summary.business.status, 'uncollected')
  assert.equal(report.summary.business.collectedCount, 0)
  assert.equal(report.summary.business.uncollectedCount, 3)
  assert.equal(report.summary.business.lineCoveragePct, null)
  assert.equal(report.summary.business.gapToTargetPct, 90)
  assert.ok(report.modules.every(m => m.status === 'uncollected' && m.coveredLines === 0 && m.lineCoveragePct === null))
})
