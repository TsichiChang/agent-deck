import { spawn } from 'node:child_process'
import { mkdir, mkdtemp, readFile, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, posix, relative, resolve, sep } from 'node:path'
import {
  DEFAULT_L4_ARTIFACTS_DIR,
  DEFAULT_L4_DERIVED_DATA_DIR,
  DEFAULT_L4_PROJECT,
  DEFAULT_L4_SCHEME,
  DEFAULT_L4_SUITE_ID,
  DEFAULT_L4_TARGET,
  DEFAULT_L4_TESTS_DIR,
  DEFAULT_L4_XCRESULT_DIR,
  discoverL4Suite,
  parseSwiftUITestCases,
} from './l4-discovery.mjs'
import { isRetryableUITimeout, reconcileRun } from './reconcile.mjs'

export {
  DEFAULT_L4_ARTIFACTS_DIR,
  DEFAULT_L4_DERIVED_DATA_DIR,
  DEFAULT_L4_PROJECT,
  DEFAULT_L4_SCHEME,
  DEFAULT_L4_SUITE_ID,
  DEFAULT_L4_TARGET,
  DEFAULT_L4_TESTS_DIR,
  DEFAULT_L4_XCRESULT_DIR,
  discoverL4Suite,
  parseSwiftUITestCases,
}

function toPosixRelative(cwd, filePath) {
  if (!filePath) return null
  const rel = filePath.startsWith('/') ? relative(cwd, filePath) : filePath
  if (!rel.startsWith('..') && !rel.startsWith('/')) {
    return rel.split(sep).join(posix.sep).replace(/^\.\//, '')
  }
  return filePath
}

async function readNdjsonEvents(filePath) {
  let raw
  try {
    raw = await readFile(filePath, 'utf8')
  } catch (error) {
    if (error?.code === 'ENOENT') return []
    throw error
  }
  const events = []
  for (const line of raw.split(/\r?\n/)) {
    const trimmed = line.trim()
    if (!trimmed) continue
    try {
      events.push(JSON.parse(trimmed))
    } catch {
      // Ignore partial trailing line if runner crashed mid-write
    }
  }
  return events
}

function spawnCapture(command, args, { cwd, env, quiet = false }) {
  return new Promise(resolvePromise => {
    let stdout = ''
    let stderr = ''
    let settled = false

    let child
    try {
      child = spawn(command, args, {
        cwd,
        env,
        stdio: ['ignore', 'pipe', 'pipe'],
      })
    } catch (error) {
      resolvePromise({
        exitCode: null,
        signal: null,
        spawnError: { code: error?.code ?? null, message: error?.message ?? String(error) },
        stdout: '',
        stderr: '',
      })
      return
    }

    child.stdout?.setEncoding('utf8')
    child.stderr?.setEncoding('utf8')
    child.stdout?.on('data', chunk => {
      stdout += chunk
      if (!quiet) process.stdout.write(chunk)
    })
    child.stderr?.on('data', chunk => {
      stderr += chunk
      if (!quiet) process.stderr.write(chunk)
    })

    child.on('error', error => {
      if (settled) return
      settled = true
      resolvePromise({
        exitCode: null,
        signal: null,
        spawnError: { code: error?.code ?? null, message: error?.message ?? String(error) },
        stdout,
        stderr,
      })
    })

    child.on('close', (code, signal) => {
      if (settled) return
      settled = true
      resolvePromise({
        exitCode: code,
        signal: signal ?? null,
        spawnError: null,
        stdout,
        stderr,
      })
    })
  })
}

function detectUITestingEnvironmentError(run, events) {
  if (run.spawnError) {
    return `xcodebuild unavailable (${run.spawnError.code ?? 'spawn_error'}): ${run.spawnError.message}`
  }
  if ((events ?? []).length > 0) {
    return null
  }
  const combined = `${run.stdout ?? ''}\n${run.stderr ?? ''}`
  if (
    /Failed to initialize for UI testing|com\.apple\.LocalAuthentication|Automation Mode|not authorized to perform UI testing|Developer mode is currently disabled/i.test(combined)
  ) {
    return "macOS UI Testing Automation Mode is not authorized on this host (enable Developer Mode / Automation Mode via 'sudo DevToolsSecurity -enable' and 'automationmode-enable', or run on an authorized macOS CI runner)."
  }
  return null
}

function sanitizeFilenameToken(value) {
  return String(value).replace(/[^A-Za-z0-9._-]+/g, '-').replace(/^-+|-+$/g, '') || 'l4'
}

export async function runL4Suite({
  suite,
  manifest,
  cwd,
  filter,
  scenario = null,
  xcodebuildBin = 'xcodebuild',
  quiet = false,
  maxUiRetries = 1,
  xcresultDir = DEFAULT_L4_XCRESULT_DIR,
  l4ArtifactsDir = DEFAULT_L4_ARTIFACTS_DIR,
  derivedDataDir = DEFAULT_L4_DERIVED_DATA_DIR,
  eventsDir,
  suiteIndex = 0,
  envOverrides = {},
}) {
  const suiteCases = manifest.cases.filter(c => c.suite === suite.id)
  const xcresultDirAbs = resolve(cwd, xcresultDir)
  const artifactsDirAbs = resolve(cwd, l4ArtifactsDir)
  const derivedDataAbs = resolve(cwd, derivedDataDir)
  await mkdir(xcresultDirAbs, { recursive: true })
  await mkdir(artifactsDirAbs, { recursive: true })
  await mkdir(derivedDataAbs, { recursive: true })

  const stagingDir = await mkdtemp(join(tmpdir(), 'agentdeck-l4-staging-'))
  const runStamp = new Date().toISOString().replace(/[:.]/g, '-')
  const primaryXcresultAbs = join(xcresultDirAbs, `l4-${runStamp}-attempt1.xcresult`)
  await rm(primaryXcresultAbs, { recursive: true, force: true })

  const eventsPath = join(eventsDir, `l4-${suiteIndex}.ndjson`)
  const projectPath = suite.project ?? DEFAULT_L4_PROJECT
  const schemeName = suite.scheme ?? DEFAULT_L4_SCHEME

  const buildXcodebuildArgs = (xcresultAbs, onlyTestingList) => {
    const args = [
      'test',
      '-project',
      projectPath,
      '-scheme',
      schemeName,
      '-destination',
      'platform=macOS',
      '-derivedDataPath',
      derivedDataAbs,
      '-resultBundlePath',
      xcresultAbs,
    ]
    for (const ident of onlyTestingList) {
      args.push(`-only-testing:${ident}`)
    }
    return args
  }

  const makeRunnerEnv = (evPath, runTag) => ({
    ...process.env,
    ...envOverrides,
    AGENTDECK_DISALLOW_REAL_MODELS: '1',
    TEST_RUNNER_AGENTDECK_DISALLOW_REAL_MODELS: '1',
    AGENTDECK_L4_EVENTS_PATH: evPath,
    AGENTDECK_L4_ARTIFACTS_DIR: artifactsDirAbs,
    AGENTDECK_L4_STAGING_DIR: stagingDir,
    AGENTDECK_L4_RUN_ID: runTag,
    TEST_RUNNER_AGENTDECK_L4_EVENTS_PATH: evPath,
    TEST_RUNNER_AGENTDECK_L4_ARTIFACTS_DIR: artifactsDirAbs,
    TEST_RUNNER_AGENTDECK_L4_STAGING_DIR: stagingDir,
    TEST_RUNNER_AGENTDECK_L4_RUN_ID: runTag,
  })

  try {
    const isSubset = suiteCases.length > 0 && typeof suite.discoveredCount === 'number' && suiteCases.length < suite.discoveredCount
    const onlyTesting = (filter || scenario || isSubset)
      ? suiteCases.map(c => c.xcuitestIdentifier).filter(Boolean)
      : []

    const primaryRun = await spawnCapture(
      xcodebuildBin,
      buildXcodebuildArgs(primaryXcresultAbs, onlyTesting),
      {
        cwd,
        env: makeRunnerEnv(eventsPath, `${runStamp}-a1`),
        quiet,
      },
    )
    const primaryEvents = await readNdjsonEvents(eventsPath)
    const primaryXcresultRel = toPosixRelative(cwd, primaryXcresultAbs)

    const primaryEnvError = detectUITestingEnvironmentError(primaryRun, primaryEvents)
    const xcresultPaths = primaryRun.spawnError ? [] : [primaryXcresultRel]
    const suiteExec = {
      id: suite.id,
      runner: 'xcuitest',
      exitCode: primaryRun.exitCode,
      signal: primaryRun.signal,
      spawnError: primaryRun.spawnError,
      environmentError: primaryEnvError,
      stdout: primaryRun.stdout,
      stderr: primaryRun.stderr,
      events: primaryEvents,
      xcresultPath: primaryRun.spawnError ? null : primaryXcresultRel,
      xcresultPaths,
      retriesByCaseId: {},
    }

    if (maxUiRetries > 0 && !primaryRun.spawnError) {
      const probeReport = reconcileRun({
        manifest: { ...manifest, suites: [suite], cases: suiteCases },
        suiteExecutions: [suiteExec],
      })
      const retryableCases = probeReport.cases.filter(
        c => c.status === 'failed' && isRetryableUITimeout(c.attempts?.[0]),
      )

      for (let i = 0; i < retryableCases.length; i += 1) {
        const targetCase = suiteCases.find(sc => sc.id === retryableCases[i].id)
        if (!targetCase?.xcuitestIdentifier) continue

        const retryAttempts = []
        for (let retryNum = 1; retryNum <= maxUiRetries; retryNum += 1) {
          const retryEventsPath = join(eventsDir, `l4-${suiteIndex}-retry-${i}-${retryNum}.ndjson`)
          const safeCase = sanitizeFilenameToken(targetCase.name)
          const retryXcresultAbs = join(
            xcresultDirAbs,
            `l4-${runStamp}-${safeCase}-retry${retryNum}.xcresult`,
          )
          await rm(retryXcresultAbs, { recursive: true, force: true })

          const retryRun = await spawnCapture(
            xcodebuildBin,
            buildXcodebuildArgs(retryXcresultAbs, [targetCase.xcuitestIdentifier]),
            {
              cwd,
              env: makeRunnerEnv(retryEventsPath, `${runStamp}-r${retryNum}-${i}`),
              quiet,
            },
          )
          const retryEvents = await readNdjsonEvents(retryEventsPath)
          const retryXcresultRel = toPosixRelative(cwd, retryXcresultAbs)
          if (!retryRun.spawnError) {
            xcresultPaths.push(retryXcresultRel)
          }

          const retryProbe = reconcileRun({
            manifest: { ...manifest, suites: [suite], cases: [targetCase] },
            suiteExecutions: [{
              id: suite.id,
              runner: 'xcuitest',
              exitCode: retryRun.exitCode,
              signal: retryRun.signal,
              spawnError: retryRun.spawnError,
              stdout: retryRun.stdout,
              stderr: retryRun.stderr,
              events: retryEvents,
              xcresultPath: retryRun.spawnError ? null : retryXcresultRel,
              xcresultPaths: retryRun.spawnError ? [] : [retryXcresultRel],
            }],
          })
          const retryCase = retryProbe.cases[0]
          const firstAttempt = retryCase?.attempts?.[0]
          retryAttempts.push({
            attempt: retryNum + 1,
            status: retryCase?.status ?? 'failed',
            failureKind: firstAttempt?.failureKind ?? null,
            durationMs: retryCase?.durationMs ?? 0,
            startedAt: firstAttempt?.startedAt ?? null,
            finishedAt: firstAttempt?.finishedAt ?? null,
            expected: retryCase?.expected ?? null,
            actual: retryCase?.actual ?? null,
            step: firstAttempt?.step ?? `retry-${retryNum + 1}`,
            sanitizedLog: retryCase?.sanitizedLog ?? '',
            xcresultPath: retryRun.spawnError ? null : retryXcresultRel,
            screenshots: retryCase?.screenshots ?? [],
          })
          if (retryCase?.status === 'passed') {
            break
          }
        }
        suiteExec.retriesByCaseId[targetCase.id] = retryAttempts
      }
    }

    return suiteExec
  } finally {
    await rm(stagingDir, { recursive: true, force: true })
  }
}
