import assert from 'node:assert/strict'
import { lstat, mkdir, mkdtemp, readFile, rm, symlink, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import {
  DSH_ENTRY_POINTS,
  DSH_RESULT_CATEGORIES,
  buildDshAcceptanceReport,
  createDshAcceptanceDriver,
} from '../../scripts/testing/acceptance-drivers/dsh.mjs'
import {
  OUTCOME_STATES,
  REAL_MODEL_DISALLOWED_ENV_KEY,
  runRealAcceptance,
} from '../../scripts/testing/real-acceptance-runner.mjs'

async function withTempDir(prefix, fn) {
  const dir = await mkdtemp(join(tmpdir(), prefix))
  try {
    return await fn(dir)
  } finally {
    await rm(dir, { recursive: true, force: true })
  }
}

async function writeValidDshPatch(dshHome, profile, adapterPath) {
  const dir = join(dshHome, 'profiles', profile)
  await mkdir(dir, { recursive: true })
  const filePath = join(dir, 'cordis.patch.yml')
  const line = `- ${JSON.stringify({ insert: [{ id: 'agent-monitor-dsh', name: adapterPath }] })} # agent-monitor:dsh-file\n`
  await writeFile(filePath, line, 'utf8')
  return filePath
}

test('createDshAcceptanceDriver declares independent dsh_web_plugin and dsh_desktop_plugin entry points and scoped tasks', () => {
  const driver = createDshAcceptanceDriver()

  assert.equal(DSH_ENTRY_POINTS.WEB.entryPointId, 'dsh_web_plugin')
  assert.equal(DSH_ENTRY_POINTS.DESKTOP.entryPointId, 'dsh_desktop_plugin')
  assert.deepEqual(
    driver.entryPoints.map(e => ({
      id: e.entryPointId,
      harness: e.harness,
      nativeHarness: e.nativeHarness,
      profile: e.profile,
      sessionIdPrefix: e.sessionIdPrefix,
      independent: e.independent,
    })),
    [
      {
        id: 'dsh_web_plugin',
        harness: 'dsh-web',
        nativeHarness: 'dsh',
        profile: 'web',
        sessionIdPrefix: 'dsh:',
        independent: true,
      },
      {
        id: 'dsh_desktop_plugin',
        harness: 'dsh-desktop',
        nativeHarness: 'dsh-desktop',
        profile: 'desktop',
        sessionIdPrefix: 'dsh-desktop:',
        independent: true,
      },
    ],
  )

  assert.equal(typeof driver.drivers['dsh-web'], 'function')
  assert.equal(typeof driver.drivers['dsh-desktop'], 'function')

  const tasks = driver.createTasks({ invokesRealModel: false })
  assert.ok(tasks.some(t => t.harness === 'dsh-web' && t.entryKind === 'dsh_web_plugin'))
  assert.ok(tasks.some(t => t.harness === 'dsh-desktop' && t.entryKind === 'dsh_desktop_plugin'))
  assert.ok(tasks.every(t => t.invokesRealModel === false))
})

test('verifyPluginConfig and probeTool validate Web and Desktop independently so one passing never passes the other', async () => {
  await withTempDir('agentdeck-dsh-cfg-', async root => {
    const dshHome = join(root, 'dsh-home')
    const adapterPath = join(root, 'bundle', 'src', 'adapters', 'dsh.js')
    await mkdir(join(root, 'bundle', 'src', 'adapters'), { recursive: true })
    await writeFile(adapterPath, '// bundled dsh adapter\n', 'utf8')

    // Only configure Web; leave Desktop completely absent.
    await writeValidDshPatch(dshHome, 'web', adapterPath)

    const driver = createDshAcceptanceDriver({
      dshHome,
      expectedAdapterPath: adapterPath,
      webProbe: async () => ({ available: true, authenticated: true, version: 'dsh-web 0.3.0' }),
      desktopProbe: async () => ({ available: false, authenticated: false, version: null, reason: 'DSH Desktop app not installed' }),
    })

    const webCfg = await driver.verifyPluginConfig('web')
    assert.equal(webCfg.ok, true)
    assert.equal(webCfg.entryPointId, 'dsh_web_plugin')
    assert.equal(webCfg.profile, 'web')
    assert.equal(webCfg.pluginLoadedPath, adapterPath)

    const desktopCfg = await driver.verifyPluginConfig('desktop')
    assert.equal(desktopCfg.ok, false)
    assert.equal(desktopCfg.entryPointId, 'dsh_desktop_plugin')
    assert.equal(desktopCfg.code, 'missing_plugin_config')

    const webProbe = await driver.probeTool('dsh-web')
    assert.equal(webProbe.available, true)
    assert.equal(webProbe.authenticated, true)
    assert.equal(webProbe.version, 'dsh-web 0.3.0')

    const desktopProbe = await driver.probeTool('dsh-desktop')
    assert.equal(desktopProbe.available, false)
    assert.equal(desktopProbe.authenticated, false)

    // Symlinked Desktop config must be rejected rather than silently accepted.
    const desktopDir = join(dshHome, 'profiles', 'desktop')
    await mkdir(desktopDir, { recursive: true })
    await symlink(join(dshHome, 'profiles', 'web', 'cordis.patch.yml'), join(desktopDir, 'cordis.patch.yml'))
    const symlinkCfg = await driver.verifyPluginConfig('desktop')
    assert.equal(symlinkCfg.ok, false)
    assert.equal(symlinkCfg.code, 'symlink_plugin_config')
  })
})

test('verifyPluginConfig supports DSH folded/block YAML and probeTool reads Desktop Info.plist version independently of CLI', async () => {
  await withTempDir('agentdeck-dsh-yaml-', async root => {
    const dshHome = join(root, 'dsh-home')
    const adapterPath = join(root, 'bundle', 'very-long-segment', 'src', 'adapters', 'dsh.js')
    await mkdir(join(root, 'bundle', 'very-long-segment', 'src', 'adapters'), { recursive: true })
    await writeFile(adapterPath, '// bundled dsh adapter\n', 'utf8')

    // Web uses DSH-rewritten folded double-quoted YAML
    const splitAt = Math.floor(adapterPath.length / 2)
    const foldedWebYaml = [
      '- insert:',
      '    - id: agent-monitor-dsh',
      `      name: "${adapterPath.slice(0, splitAt)}\\`,
      `        ${adapterPath.slice(splitAt)}"`,
      '',
    ].join('\n')
    await mkdir(join(dshHome, 'profiles', 'web'), { recursive: true })
    await writeFile(join(dshHome, 'profiles', 'web', 'cordis.patch.yml'), foldedWebYaml, 'utf8')

    // Desktop uses single-quoted block YAML
    const blockDesktopYaml = [
      '- insert:',
      '    - id: agent-monitor-dsh',
      `      name: '${adapterPath}'`,
      '',
    ].join('\n')
    await mkdir(join(dshHome, 'profiles', 'desktop'), { recursive: true })
    await writeFile(join(dshHome, 'profiles', 'desktop', 'cordis.patch.yml'), blockDesktopYaml, 'utf8')

    // Fake Desktop app bundle with Info.plist version
    const fakeDesktopApp = join(root, 'DeepSeek Harness.app')
    await mkdir(join(fakeDesktopApp, 'Contents'), { recursive: true })
    await writeFile(
      join(fakeDesktopApp, 'Contents', 'Info.plist'),
      `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleShortVersionString</key>
  <string>0.3.0-rc.4</string>
</dict></plist>
`,
      'utf8',
    )

    const driver = createDshAcceptanceDriver({
      dshHome,
      expectedAdapterPath: adapterPath,
      desktopAppPath: fakeDesktopApp,
      exec: () => ({ status: 127, stdout: '', stderr: 'dsh: command not found', error: { code: 'ENOENT' } }),
    })

    const webCfg = await driver.verifyPluginConfig('web')
    assert.equal(webCfg.ok, true)
    assert.equal(webCfg.pluginLoadedPath, adapterPath)

    const desktopCfg = await driver.verifyPluginConfig('desktop')
    assert.equal(desktopCfg.ok, true)
    assert.equal(desktopCfg.pluginLoadedPath, adapterPath)

    // Desktop probe succeeds without `dsh` CLI and reads Info.plist version; Web probe fails because CLI is missing
    const desktopProbe = await driver.probeTool('dsh-desktop')
    assert.equal(desktopProbe.available, true)
    assert.equal(desktopProbe.authenticated, true)
    assert.equal(desktopProbe.version, '0.3.0-rc.4')

    const webProbe = await driver.probeTool('dsh-web')
    assert.equal(webProbe.available, false)
    assert.equal(webProbe.authenticated, false)
  })
})

function buildFakeDshClient({
  profile,
  adapterPath,
  version,
  overrides = {},
}) {
  const isWeb = profile === 'web'
  const harness = isWeb ? 'dsh-web' : 'dsh-desktop'
  const nativeHarness = isWeb ? 'dsh' : 'dsh-desktop'
  const entryKind = isWeb ? 'dsh_web_plugin' : 'dsh_desktop_plugin'
  const prefix = overrides.sessionPrefix ?? (isWeb ? 'dsh:' : 'dsh-desktop:')

  return {
    getVersion: () => version ?? (isWeb ? 'dsh-web 0.3.0-rc.4' : 'dsh-desktop 0.3.0-rc.4'),
    async checkPluginLoaded() {
      if (overrides.checkPluginLoaded) return overrides.checkPluginLoaded()
      return { loaded: true, pluginPath: adapterPath }
    },
    async createSession({ projectDir, nativeSessionId }) {
      const ts = Date.now()
      const sessionId = `${prefix}${nativeSessionId}`
      const hostKind = overrides.hostKind ?? 'statusOnly'
      const t3ThreadId = overrides.t3ThreadId ?? null
      return {
        sessionId,
        nativeSessionId,
        hostKind,
        supportsJump: overrides.supportsJump ?? false,
        t3ThreadId,
        toolSignal: {
          harness,
          nativeHarness,
          entryKind,
          sourceKind: 'extension',
          sessionId,
          turnId: 'init',
          eventType: 'agent/created',
          state: 'idle',
          projectPath: projectDir,
          timestamp: ts,
        },
        monitorSession: {
          harness,
          nativeHarness,
          sourceKind: entryKind,
          protocolSourceKind: 'extension',
          sessionId,
          turnId: 'init',
          state: 'idle',
          projectPath: projectDir,
          hostKind,
          t3ThreadId,
          observedAt: ts + 5,
        },
        uiState: {
          sessionId,
          turnId: 'init',
          visible: true,
          status: 'idle',
          hostKind,
          t3ThreadId,
          observedAt: ts + 10,
        },
      }
    },
    async runTurn({ sessionId, turnId, action, projectDir }) {
      const ts = Date.now()
      const artifactPath = join(projectDir, `${profile}-${action}-${turnId}.txt`)
      await writeFile(artifactPath, `result:${profile}:${action}:${turnId}\n`, 'utf8')

      if (overrides.runTurn) {
        return overrides.runTurn({ sessionId, turnId, action, projectDir, artifactPath, ts, harness, nativeHarness, entryKind })
      }

      if (action === 'safe_error' && overrides.safeErrorUnsupported) {
        return { safeErrorUnsupported: true, reason: 'Safe error cannot be triggered in current environment.' }
      }

      const settledMonitorState = action === 'complete' ? 'completed' : (action === 'cancel' ? 'cancelled' : 'error')
      const settledUiStatus = action === 'complete' ? 'pending_review' : (action === 'cancel' ? 'cancelled' : 'error')
      const settledOutcome = action === 'complete' ? 'completed' : (action === 'cancel' ? 'cancelled' : 'error')

      return {
        invocations: 0,
        costUsd: 0,
        working: {
          toolSignal: {
            harness,
            nativeHarness,
            entryKind,
            sourceKind: 'extension',
            sessionId,
            turnId,
            eventType: 'turn/start',
            state: 'working',
            projectPath: projectDir,
            timestamp: ts,
          },
          monitorSession: {
            harness,
            nativeHarness,
            sourceKind: entryKind,
            protocolSourceKind: 'extension',
            sessionId,
            turnId,
            state: 'working',
            projectPath: projectDir,
            observedAt: ts + 5,
          },
          uiState: {
            sessionId,
            turnId,
            visible: true,
            status: 'working',
            observedAt: ts + 10,
          },
        },
        settled: {
          toolSignal: {
            harness,
            nativeHarness,
            entryKind,
            sourceKind: 'extension',
            sessionId,
            turnId,
            eventType: action === 'safe_error' ? 'agent/error' : 'turn/end',
            state: settledMonitorState,
            projectPath: projectDir,
            timestamp: ts + 20,
          },
          monitorSession: {
            harness,
            nativeHarness,
            sourceKind: entryKind,
            protocolSourceKind: 'extension',
            sessionId,
            turnId,
            state: settledMonitorState,
            projectPath: projectDir,
            observedAt: ts + 25,
          },
          uiState: {
            sessionId,
            turnId,
            visible: true,
            status: settledUiStatus,
            observedAt: ts + 30,
          },
          taskResult: {
            sessionId,
            turnId,
            verified: true,
            outcome: settledOutcome,
            projectPath: projectDir,
            artifacts: [artifactPath],
          },
        },
      }
    },
    async restartAndRecover({ sessionId, turnId, pendingKind, projectDir }) {
      const ts = Date.now()
      const base = {
        beforeRestart: {
          pendingCount: 1,
          notificationCount: 1,
          pendingTurnId: turnId,
          pendingKind,
          stateSince: ts - 500,
        },
        afterRestart: {
          pendingCount: 1,
          notificationCount: 1,
          pendingTurnId: turnId,
          pendingKind,
          stateSince: ts - 500,
          hostOwnershipPreserved: true,
          monitorSession: {
            harness,
            nativeHarness,
            sourceKind: entryKind,
            protocolSourceKind: 'extension',
            sessionId,
            turnId,
            state: 'completed',
            projectPath: projectDir,
            observedAt: ts + 15,
          },
          uiState: {
            sessionId,
            turnId,
            visible: true,
            status: 'pending_review',
            observedAt: ts + 20,
          },
        },
      }
      if (overrides.restartAndRecover) {
        return overrides.restartAndRecover(base)
      }
      return base
    },
  }
}

test('runClientLifecycle verifies full Web and Desktop lifecycle, provenance, ownership, restart non-duplication, and 4-way correlation', async () => {
  await withTempDir('agentdeck-dsh-life-', async root => {
    const dshHome = join(root, 'dsh-home')
    const projectDir = join(root, 'project')
    const profileDir = join(root, 'profile')
    const adapterPath = join(root, 'bundle', 'src', 'adapters', 'dsh.js')
    await mkdir(projectDir, { recursive: true })
    await mkdir(profileDir, { recursive: true })
    await mkdir(join(root, 'bundle', 'src', 'adapters'), { recursive: true })
    await writeFile(adapterPath, '// bundled dsh adapter\n', 'utf8')
    await writeValidDshPatch(dshHome, 'web', adapterPath)
    await writeValidDshPatch(dshHome, 'desktop', adapterPath)

    const driver = createDshAcceptanceDriver({
      dshHome,
      expectedAdapterPath: adapterPath,
      webClient: buildFakeDshClient({ profile: 'web', adapterPath }),
      desktopClient: buildFakeDshClient({ profile: 'desktop', adapterPath }),
    })

    const webRes = await driver.runClientLifecycle('web', { projectDir, profileDir, includeSafeError: true })
    assert.equal(webRes.ok, true)
    assert.equal(webRes.category, 'passed')
    assert.equal(webRes.entryPointId, 'dsh_web_plugin')
    assert.equal(webRes.toolVersion, 'dsh-web 0.3.0-rc.4')
    assert.ok(webRes.sessionId.startsWith('dsh:'))
    assert.equal(webRes.stages.pluginConfig.ok, true)
    assert.equal(webRes.stages.pluginLoaded.ok, true)
    assert.equal(webRes.stages.create.ok, true)
    assert.equal(webRes.stages.working.ok, true)
    assert.equal(webRes.stages.completed.ok, true)
    assert.equal(webRes.stages.cancelled.ok, true)
    assert.equal(webRes.stages.restartRecovery.ok, true)
    assert.equal(webRes.stages.restartRecovery.duplicateNotifications, 0)
    assert.equal(webRes.stages.safeError.ok, true)
    assert.equal(webRes.evidence.toolSignal.sessionId, webRes.sessionId)
    assert.equal(webRes.evidence.monitorSession.sessionId, webRes.sessionId)
    assert.equal(webRes.evidence.uiState.sessionId, webRes.sessionId)
    assert.equal(webRes.evidence.taskResult.sessionId, webRes.sessionId)

    const desktopRes = await driver.runClientLifecycle('desktop', { projectDir, profileDir, includeSafeError: true })
    assert.equal(desktopRes.ok, true)
    assert.equal(desktopRes.category, 'passed')
    assert.equal(desktopRes.entryPointId, 'dsh_desktop_plugin')
    assert.ok(desktopRes.sessionId.startsWith('dsh-desktop:'))
  })
})

test('runClientLifecycle rejects wrong session prefix, T3 host hijacking, duplicate restart notifications, and separates missing_evidence from functional_failure', async () => {
  await withTempDir('agentdeck-dsh-life-neg-', async root => {
    const dshHome = join(root, 'dsh-home')
    const projectDir = join(root, 'project')
    const profileDir = join(root, 'profile')
    const adapterPath = join(root, 'bundle', 'src', 'adapters', 'dsh.js')
    await mkdir(projectDir, { recursive: true })
    await mkdir(profileDir, { recursive: true })
    await mkdir(join(root, 'bundle', 'src', 'adapters'), { recursive: true })
    await writeFile(adapterPath, '// bundled dsh adapter\n', 'utf8')
    await writeValidDshPatch(dshHome, 'web', adapterPath)
    await writeValidDshPatch(dshHome, 'desktop', adapterPath)

    // 1. Wrong session prefix (Desktop emitting Web prefix `dsh:`)
    const badPrefixDriver = createDshAcceptanceDriver({
      dshHome,
      expectedAdapterPath: adapterPath,
      desktopClient: buildFakeDshClient({ profile: 'desktop', adapterPath, overrides: { sessionPrefix: 'dsh:' } }),
    })
    const prefixRes = await badPrefixDriver.runClientLifecycle('desktop', { projectDir, profileDir })
    assert.equal(prefixRes.ok, false)
    assert.equal(prefixRes.category, 'functional_failure')
    assert.equal(prefixRes.failureCode, 'invalid_session_ownership')

    // 2. T3 host hijacking on observer-only DSH session
    const hijackedDriver = createDshAcceptanceDriver({
      dshHome,
      expectedAdapterPath: adapterPath,
      webClient: buildFakeDshClient({ profile: 'web', adapterPath, overrides: { hostKind: 't3', t3ThreadId: 't3-thread-99' } }),
    })
    const hijackRes = await hijackedDriver.runClientLifecycle('web', { projectDir, profileDir })
    assert.equal(hijackRes.ok, false)
    assert.equal(hijackRes.category, 'functional_failure')
    assert.equal(hijackRes.failureCode, 'observer_only_host_violated')

    // 3. Duplicate notification emitted after restart
    const dupNotifyDriver = createDshAcceptanceDriver({
      dshHome,
      expectedAdapterPath: adapterPath,
      webClient: buildFakeDshClient({
        profile: 'web',
        adapterPath,
        overrides: {
          restartAndRecover: base => ({
            ...base,
            afterRestart: { ...base.afterRestart, notificationCount: 2 },
          }),
        },
      }),
    })
    const dupRes = await dupNotifyDriver.runClientLifecycle('web', { projectDir, profileDir })
    assert.equal(dupRes.ok, false)
    assert.equal(dupRes.category, 'functional_failure')
    assert.equal(dupRes.failureCode, 'restart_duplicate_notification')

    // 4. Missing monitor evidence is classified distinctly as missing_evidence
    const missingEvDriver = createDshAcceptanceDriver({
      dshHome,
      expectedAdapterPath: adapterPath,
      webClient: buildFakeDshClient({
        profile: 'web',
        adapterPath,
        overrides: {
          runTurn: ({ sessionId, turnId, projectDir: pDir, artifactPath, ts, harness, nativeHarness, entryKind }) => ({
            invocations: 0,
            costUsd: 0,
            working: {
              toolSignal: { harness, nativeHarness, entryKind, sourceKind: 'extension', sessionId, turnId, state: 'working', projectPath: pDir, timestamp: ts },
              monitorSession: { harness, nativeHarness, sourceKind: entryKind, sessionId, turnId, state: 'working', projectPath: pDir, observedAt: ts + 5 },
              uiState: { sessionId, turnId, visible: true, status: 'working', observedAt: ts + 10 },
            },
            settled: {
              toolSignal: { harness, nativeHarness, entryKind, sourceKind: 'extension', sessionId, turnId, state: 'completed', projectPath: pDir, timestamp: ts + 20 },
              monitorSession: null,
              uiState: { sessionId, turnId, visible: true, status: 'pending_review', observedAt: ts + 30 },
              taskResult: { sessionId, turnId, verified: true, outcome: 'completed', projectPath: pDir, artifacts: [artifactPath] },
            },
          }),
        },
      }),
    })
    const missingRes = await missingEvDriver.runClientLifecycle('web', { projectDir, profileDir })
    assert.equal(missingRes.ok, false)
    assert.equal(missingRes.category, 'missing_evidence')
    assert.equal(missingRes.failureCode, 'missing_monitor_session')

    // 5. Restart recovery rejects missing stateSince or stale/wrong pendingTurnId
    const staleRestartDriver = createDshAcceptanceDriver({
      dshHome,
      expectedAdapterPath: adapterPath,
      webClient: buildFakeDshClient({
        profile: 'web',
        adapterPath,
        overrides: {
          restartAndRecover: base => ({
            beforeRestart: { ...base.beforeRestart, stateSince: undefined, pendingTurnId: 'stale-turn' },
            afterRestart: { ...base.afterRestart, stateSince: undefined, pendingTurnId: 'stale-turn' },
          }),
        },
      }),
    })
    const staleRestartRes = await staleRestartDriver.runClientLifecycle('web', { projectDir, profileDir })
    assert.equal(staleRestartRes.ok, false)
    assert.equal(staleRestartRes.category, 'functional_failure')
    assert.equal(staleRestartRes.failureCode, 'restart_pending_state_mismatch')
  })
})

function buildDualClientPair({
  adapterPath,
  projectDir,
  behavior = {},
}) {
  const sharedState = {
    desktopQuestionActive: false,
    desktopAnswered: false,
    desktopStatus: 'idle',
    desktopPendingReview: false,
    desktopReadConfirmed: false,
    desktopNotificationCount: 0,
    webApprovalActive: false,
    webApproved: false,
    webStatus: 'idle',
    desktopSessionId: null,
    desktopTurnId: null,
    webSessionId: null,
    webTurnId: null,
  }

  const desktopBase = buildFakeDshClient({ profile: 'desktop', adapterPath })
  const webBase = buildFakeDshClient({ profile: 'web', adapterPath })

  const desktopClient = {
    ...desktopBase,
    async raiseQuestion({ nativeSessionId, turnId, projectDir: pDir }) {
      const ts = Date.now()
      const sessionId = `dsh-desktop:${nativeSessionId}`
      sharedState.desktopSessionId = sessionId
      sharedState.desktopTurnId = turnId
      sharedState.desktopQuestionActive = true
      sharedState.desktopStatus = 'waiting_input'
      sharedState.desktopNotificationCount = 1
      return {
        sessionId,
        turnId,
        reminderActive: true,
        blockerKind: 'user_question',
        toolSignal: {
          harness: 'dsh-desktop',
          nativeHarness: 'dsh-desktop',
          entryKind: 'dsh_desktop_plugin',
          sourceKind: 'extension',
          sessionId,
          turnId,
          eventType: 'user-questions/request',
          state: 'waiting_input',
          projectPath: pDir,
          timestamp: ts,
        },
        monitorSession: {
          harness: 'dsh-desktop',
          nativeHarness: 'dsh-desktop',
          sourceKind: 'dsh_desktop_plugin',
          protocolSourceKind: 'extension',
          sessionId,
          turnId,
          state: 'waiting_input',
          pendingBlocker: 'user_question',
          projectPath: pDir,
          hostKind: 'statusOnly',
          observedAt: ts + 5,
        },
        uiState: {
          sessionId,
          turnId,
          visible: true,
          status: 'waiting_input',
          blockerKind: 'user_question',
          observedAt: ts + 10,
        },
      }
    },
    async answerQuestion({ sessionId, turnId, projectDir: pDir }) {
      const ts = Date.now()
      sharedState.desktopQuestionActive = false
      sharedState.desktopAnswered = true
      sharedState.desktopStatus = 'pending_review'
      sharedState.desktopPendingReview = true
      sharedState.desktopReadConfirmed = false
      if (behavior.dropWebApprovalOnDesktopAnswer) {
        sharedState.webApprovalActive = false
        sharedState.webStatus = 'idle'
      }
      const artifactPath = join(pDir, `desktop-question-answer-${turnId}.txt`)
      await writeFile(artifactPath, `desktop-answered:${turnId}\n`, 'utf8')
      return {
        sessionId,
        turnId,
        invocations: 0,
        costUsd: 0,
        status: sharedState.desktopStatus,
        pendingReview: sharedState.desktopPendingReview,
        readConfirmed: sharedState.desktopReadConfirmed,
        notificationCount: sharedState.desktopNotificationCount,
        toolSignal: {
          harness: 'dsh-desktop',
          nativeHarness: 'dsh-desktop',
          entryKind: 'dsh_desktop_plugin',
          sourceKind: 'extension',
          sessionId,
          turnId,
          eventType: 'turn/end',
          state: 'completed',
          projectPath: pDir,
          timestamp: ts,
        },
        monitorSession: {
          harness: 'dsh-desktop',
          nativeHarness: 'dsh-desktop',
          sourceKind: 'dsh_desktop_plugin',
          protocolSourceKind: 'extension',
          sessionId,
          turnId,
          state: 'completed',
          projectPath: pDir,
          hostKind: 'statusOnly',
          observedAt: ts + 5,
        },
        uiState: {
          sessionId,
          turnId,
          visible: true,
          status: 'pending_review',
          observedAt: ts + 10,
        },
        taskResult: {
          sessionId,
          turnId,
          verified: true,
          outcome: 'completed',
          projectPath: pDir,
          artifacts: [artifactPath],
        },
      }
    },
    async inspectState({ sessionId, turnId, projectDir: pDir }) {
      const ts = Date.now()
      return {
        sessionId,
        turnId,
        status: sharedState.desktopStatus,
        pendingReview: sharedState.desktopPendingReview,
        readConfirmed: sharedState.desktopReadConfirmed,
        notificationCount: sharedState.desktopNotificationCount,
        reminderActive: sharedState.desktopQuestionActive,
        blockerKind: sharedState.desktopQuestionActive ? 'user_question' : null,
        monitorSession: {
          harness: 'dsh-desktop',
          sourceKind: 'dsh_desktop_plugin',
          sessionId,
          turnId,
          state: sharedState.desktopQuestionActive ? 'waiting_input' : 'completed',
          projectPath: pDir,
          observedAt: ts,
        },
        uiState: {
          sessionId,
          turnId,
          visible: true,
          status: sharedState.desktopStatus,
          observedAt: ts + 2,
        },
      }
    },
  }

  const webClient = {
    ...webBase,
    async requestFileCreation({ nativeSessionId, turnId, targetRelativePath, expectedContent, projectDir: pDir }) {
      const ts = Date.now()
      const sessionId = `dsh:${nativeSessionId}`
      const targetPath = join(pDir, targetRelativePath)
      sharedState.webSessionId = sessionId
      sharedState.webTurnId = turnId
      sharedState.webApprovalActive = true
      sharedState.webStatus = 'waiting_input'

      if (behavior.createFileBeforeApproval) {
        await writeFile(targetPath, expectedContent, 'utf8')
      }

      return {
        sessionId,
        turnId,
        targetPath,
        reminderActive: true,
        blockerKind: 'permission_approval',
        toolSignal: {
          harness: 'dsh-web',
          nativeHarness: 'dsh',
          entryKind: 'dsh_web_plugin',
          sourceKind: 'extension',
          sessionId,
          turnId,
          eventType: 'approval/request',
          state: 'waiting_input',
          projectPath: pDir,
          timestamp: ts,
        },
        monitorSession: {
          harness: 'dsh-web',
          nativeHarness: 'dsh',
          sourceKind: 'dsh_web_plugin',
          protocolSourceKind: 'extension',
          sessionId,
          turnId,
          state: 'waiting_input',
          pendingBlocker: 'permission_approval',
          projectPath: pDir,
          hostKind: 'statusOnly',
          observedAt: ts + 5,
        },
        uiState: {
          sessionId,
          turnId,
          visible: true,
          status: 'waiting_input',
          blockerKind: 'permission_approval',
          observedAt: ts + 10,
        },
      }
    },
    async approveFileCreation({ sessionId, turnId, targetPath, expectedContent, projectDir: pDir }) {
      const ts = Date.now()
      sharedState.webApprovalActive = false
      sharedState.webApproved = true
      sharedState.webStatus = 'pending_review'

      const contentToWrite = behavior.corruptFileContent !== undefined
        ? behavior.corruptFileContent
        : expectedContent
      await writeFile(targetPath, contentToWrite, 'utf8')

      if (behavior.mutateDesktopOnWebApproval) {
        sharedState.desktopStatus = 'idle'
        sharedState.desktopPendingReview = false
        sharedState.desktopNotificationCount += 1
      }

      return {
        sessionId,
        turnId,
        invocations: 0,
        costUsd: 0,
        approved: true,
        toolSignal: {
          harness: 'dsh-web',
          nativeHarness: 'dsh',
          entryKind: 'dsh_web_plugin',
          sourceKind: 'extension',
          sessionId,
          turnId,
          eventType: 'turn/end',
          state: 'completed',
          projectPath: pDir,
          timestamp: ts,
        },
        monitorSession: {
          harness: 'dsh-web',
          nativeHarness: 'dsh',
          sourceKind: 'dsh_web_plugin',
          protocolSourceKind: 'extension',
          sessionId,
          turnId,
          state: 'completed',
          projectPath: pDir,
          hostKind: 'statusOnly',
          observedAt: ts + 5,
        },
        uiState: {
          sessionId,
          turnId,
          visible: true,
          status: 'pending_review',
          observedAt: ts + 10,
        },
        taskResult: {
          sessionId,
          turnId,
          verified: true,
          outcome: 'completed',
          projectPath: pDir,
          artifacts: [targetPath],
        },
      }
    },
    async inspectState({ sessionId, turnId, projectDir: pDir }) {
      const ts = Date.now()
      return {
        sessionId,
        turnId,
        status: sharedState.webStatus,
        reminderActive: sharedState.webApprovalActive,
        blockerKind: sharedState.webApprovalActive ? 'permission_approval' : null,
        monitorSession: {
          harness: 'dsh-web',
          sourceKind: 'dsh_web_plugin',
          sessionId,
          turnId,
          state: sharedState.webApprovalActive ? 'waiting_input' : 'completed',
          projectPath: pDir,
          observedAt: ts,
        },
        uiState: {
          sessionId,
          turnId,
          visible: true,
          status: sharedState.webStatus,
          observedAt: ts + 2,
        },
      }
    },
  }

  return { webClient, desktopClient, sharedState }
}

test('runConcurrentDualClientCheck verifies simultaneous Desktop question + Web file approval, pre-approval non-existence, post-answer retention, exact file content, and Desktop isolation', async () => {
  await withTempDir('agentdeck-dsh-dual-', async root => {
    const dshHome = join(root, 'dsh-home')
    const projectDir = join(root, 'project')
    const adapterPath = join(root, 'bundle', 'src', 'adapters', 'dsh.js')
    await mkdir(projectDir, { recursive: true })
    await mkdir(join(root, 'bundle', 'src', 'adapters'), { recursive: true })
    await writeFile(adapterPath, '// bundled dsh adapter\n', 'utf8')
    await writeValidDshPatch(dshHome, 'web', adapterPath)
    await writeValidDshPatch(dshHome, 'desktop', adapterPath)

    const { webClient, desktopClient } = buildDualClientPair({ adapterPath, projectDir })
    const driver = createDshAcceptanceDriver({
      dshHome,
      expectedAdapterPath: adapterPath,
      webClient,
      desktopClient,
    })

    const targetRelativePath = 'nested/approved-artifact.txt'
    const expectedContent = 'DSH Web approved content v1\nline-2\n'
    await mkdir(join(projectDir, 'nested'), { recursive: true })

    const res = await driver.runConcurrentDualClientCheck({
      projectDir,
      nativeSessionId: 'shared-native-42',
      targetRelativePath,
      expectedContent,
    })

    assert.equal(res.ok, true)
    assert.equal(res.category, 'passed')
    assert.equal(res.desktop.sessionId, 'dsh-desktop:shared-native-42')
    assert.equal(res.web.sessionId, 'dsh:shared-native-42')
    assert.equal(res.checks.simultaneousRemindersCoexisted, true)
    assert.equal(res.checks.fileAbsentBeforeApproval, true)
    assert.equal(res.checks.webApprovalRetainedAfterDesktopAnswer, true)
    assert.equal(res.checks.fileAbsentAfterDesktopAnswerBeforeWebApproval, true)
    assert.equal(res.checks.fileCreatedInsideProjectWithExactContent, true)
    assert.equal(res.checks.desktopStateIsolatedAfterWebApproval, true)
    assert.equal(res.desktop.correlation.matched, true)
    assert.equal(res.web.correlation.matched, true)
  })
})

test('runConcurrentDualClientCheck fails if file appears before approval, Web approval drops on Desktop answer, file content mismatches, Desktop state mutates, or one side is missing', async () => {
  await withTempDir('agentdeck-dsh-dual-neg-', async root => {
    const dshHome = join(root, 'dsh-home')
    const adapterPath = join(root, 'bundle', 'src', 'adapters', 'dsh.js')
    await mkdir(join(root, 'bundle', 'src', 'adapters'), { recursive: true })
    await writeFile(adapterPath, '// bundled dsh adapter\n', 'utf8')
    await writeValidDshPatch(dshHome, 'web', adapterPath)
    await writeValidDshPatch(dshHome, 'desktop', adapterPath)

    // 1. Negative test: file appears on disk EARLY (before Web approval!)
    {
      const projectDir = join(root, 'proj-early')
      await mkdir(projectDir, { recursive: true })
      const { webClient, desktopClient } = buildDualClientPair({
        adapterPath,
        projectDir,
        behavior: { createFileBeforeApproval: true },
      })
      const driver = createDshAcceptanceDriver({ dshHome, expectedAdapterPath: adapterPath, webClient, desktopClient })
      const res = await driver.runConcurrentDualClientCheck({
        projectDir,
        targetRelativePath: 'early.txt',
        expectedContent: 'should not exist yet\n',
      })
      assert.equal(res.ok, false)
      assert.equal(res.category, 'functional_failure')
      assert.equal(res.failureCode, 'file_created_before_approval')
      assert.equal(res.checks.fileAbsentBeforeApproval, false)
    }

    // 2. Negative test: answering Desktop's question drops Web's active approval
    {
      const projectDir = join(root, 'proj-drop')
      await mkdir(projectDir, { recursive: true })
      const { webClient, desktopClient } = buildDualClientPair({
        adapterPath,
        projectDir,
        behavior: { dropWebApprovalOnDesktopAnswer: true },
      })
      const driver = createDshAcceptanceDriver({ dshHome, expectedAdapterPath: adapterPath, webClient, desktopClient })
      const res = await driver.runConcurrentDualClientCheck({
        projectDir,
        targetRelativePath: 'approval.txt',
        expectedContent: 'expected\n',
      })
      assert.equal(res.ok, false)
      assert.equal(res.category, 'functional_failure')
      assert.equal(res.failureCode, 'web_approval_dropped_after_desktop_answer')
    }

    // 3. Negative test: approved file has wrong content on disk
    {
      const projectDir = join(root, 'proj-content')
      await mkdir(projectDir, { recursive: true })
      const { webClient, desktopClient } = buildDualClientPair({
        adapterPath,
        projectDir,
        behavior: { corruptFileContent: 'wrong content!\n' },
      })
      const driver = createDshAcceptanceDriver({ dshHome, expectedAdapterPath: adapterPath, webClient, desktopClient })
      const res = await driver.runConcurrentDualClientCheck({
        projectDir,
        targetRelativePath: 'artifact.txt',
        expectedContent: 'exact expected content\n',
      })
      assert.equal(res.ok, false)
      assert.equal(res.category, 'functional_failure')
      assert.equal(res.failureCode, 'file_content_mismatch')
    }

    // 4. Negative test: Web approval mutates Desktop's independent state
    {
      const projectDir = join(root, 'proj-iso')
      await mkdir(projectDir, { recursive: true })
      const { webClient, desktopClient } = buildDualClientPair({
        adapterPath,
        projectDir,
        behavior: { mutateDesktopOnWebApproval: true },
      })
      const driver = createDshAcceptanceDriver({ dshHome, expectedAdapterPath: adapterPath, webClient, desktopClient })
      const res = await driver.runConcurrentDualClientCheck({
        projectDir,
        targetRelativePath: 'iso.txt',
        expectedContent: 'ok\n',
      })
      assert.equal(res.ok, false)
      assert.equal(res.category, 'functional_failure')
      assert.equal(res.failureCode, 'desktop_state_mutated_by_web_approval')
    }

    // 5. Negative test: path traversal outside temp project rejected
    {
      const projectDir = join(root, 'proj-escape')
      await mkdir(projectDir, { recursive: true })
      const { webClient, desktopClient } = buildDualClientPair({ adapterPath, projectDir })
      const driver = createDshAcceptanceDriver({ dshHome, expectedAdapterPath: adapterPath, webClient, desktopClient })
      const res = await driver.runConcurrentDualClientCheck({
        projectDir,
        targetRelativePath: '../escaped.txt',
        expectedContent: 'escape\n',
      })
      assert.equal(res.ok, false)
      assert.equal(res.category, 'functional_failure')
      assert.equal(res.failureCode, 'target_path_outside_project')
    }

    // 6. Negative test: missing Desktop side cannot be substituted by Web
    {
      const projectDir = join(root, 'proj-missing-desktop')
      await mkdir(projectDir, { recursive: true })
      const { webClient } = buildDualClientPair({ adapterPath, projectDir })
      const driver = createDshAcceptanceDriver({
        dshHome,
        expectedAdapterPath: adapterPath,
        webClient,
        desktopClient: null,
      })
      const res = await driver.runConcurrentDualClientCheck({
        projectDir,
        targetRelativePath: 'web-only.txt',
        expectedContent: 'ok\n',
      })
      assert.equal(res.ok, false)
      assert.equal(res.category, 'environment_blocked')
      assert.equal(res.failureCode, 'dual_client_prerequisite_missing')
    }

    // 7. Negative test: taskResult.artifacts pointing to a different file than the approved target fails
    {
      const projectDir = join(root, 'proj-wrong-artifact')
      await mkdir(projectDir, { recursive: true })
      const { webClient, desktopClient } = buildDualClientPair({ adapterPath, projectDir })
      const origApprove = webClient.approveFileCreation.bind(webClient)
      webClient.approveFileCreation = async args => {
        const res = await origApprove(args)
        const decoy = join(projectDir, 'decoy.txt')
        await writeFile(decoy, 'decoy\n', 'utf8')
        return {
          ...res,
          taskResult: {
            ...res.taskResult,
            artifacts: [decoy],
          },
        }
      }
      const driver = createDshAcceptanceDriver({ dshHome, expectedAdapterPath: adapterPath, webClient, desktopClient })
      const res = await driver.runConcurrentDualClientCheck({
        projectDir,
        targetRelativePath: 'approved.txt',
        expectedContent: 'real content\n',
      })
      assert.equal(res.ok, false)
      assert.equal(res.category, 'functional_failure')
      assert.equal(res.failureCode, 'approved_file_not_in_task_artifacts')
    }
  })
})

async function buildFakeCandidateHarness(root) {
  const workDir = join(root, 'fake-verify-work')
  const appPath = join(workDir, 'extracted', 'AgentDeck.app')
  const appExec = join(appPath, 'Contents', 'MacOS', 'AgentDeck')
  const nodeExec = join(appPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin', 'node')
  await mkdir(join(appPath, 'Contents', 'MacOS'), { recursive: true })
  await mkdir(join(appPath, 'Contents', 'Resources', 'agent-monitor', 'runtime', 'bin'), { recursive: true })
  await writeFile(appExec, '#!/bin/sh\n', 'utf8')
  await writeFile(nodeExec, '#!/bin/sh\n', 'utf8')

  const verifyPackage = async () => ({
    ok: true,
    workDir,
    candidate: {
      commit: 'abc1234',
      actualVersion: '1.2.3',
      actualBuild: '42',
      actualBundleId: 'org.agentdeck.t3control',
      zipSha256: 'deadbeef'.repeat(8),
      source: 'local-dry-run',
      zipFilename: 'AgentDeck-1.2.3.zip',
      bundledNodeVersion: 'v22.0.0',
    },
    steps: [],
  })

  const launchIsolatedInstance = async ({ profileDir }) => {
    const socketPath = join(profileDir, 'ingest.sock')
    await writeFile(socketPath, '', 'utf8')
    return {
      ok: true,
      appPid: process.pid,
      osExecutablePath: appExec,
      monitorOsExecutablePath: nodeExec,
      identity: {
        runID: 'dsh-accept-run-1',
        pid: process.pid,
        bundlePath: appPath,
        executablePath: appExec,
        profileDirectory: profileDir,
        socketPath,
        monitorRuntimeDirectory: join(profileDir, 'monitor'),
        monitorChildPID: null,
        monitorChildExecutablePath: nodeExec,
      },
      stop: async () => {},
    }
  }

  return { verifyPackage, launchIsolatedInstance }
}

test('drivers wire into runRealAcceptance with explicit gate, 4-way correlation, independent failure isolation, redacted reports, and scoped cleanup', async () => {
  await withTempDir('agentdeck-dsh-e2e-', async root => {
    const fakeHome = join(root, 'fake-home')
    const dshHome = join(fakeHome, '.dsh')
    const personalPrefs = join(fakeHome, 'Library', 'Application Support', 'AgentDeck', 'preferences.json')
    const personalSock = join(fakeHome, '.agent-monitor', 'ingest.sock')
    const adapterPath = join(root, 'bundle', 'src', 'adapters', 'dsh.js')
    await mkdir(join(fakeHome, 'Library', 'Application Support', 'AgentDeck'), { recursive: true })
    await mkdir(join(fakeHome, '.agent-monitor'), { recursive: true })
    await mkdir(join(root, 'bundle', 'src', 'adapters'), { recursive: true })
    await writeFile(personalPrefs, '{"theme":"personal"}\n', 'utf8')
    await writeFile(personalSock, 'daily-sock\n', 'utf8')
    await writeFile(adapterPath, '// bundled dsh adapter\n', 'utf8')
    const webPatchPath = await writeValidDshPatch(dshHome, 'web', adapterPath)
    const desktopPatchPath = await writeValidDshPatch(dshHome, 'desktop', adapterPath)

    // 1. Authorization gate blocks real-model DSH tasks when not explicitly authorized / in daily env
    {
      const { verifyPackage, launchIsolatedInstance } = await buildFakeCandidateHarness(join(root, 'auth-gate'))
      let clientCalled = false
      const driver = createDshAcceptanceDriver({
        dshHome,
        expectedAdapterPath: adapterPath,
        webProbe: async () => ({ available: true, authenticated: true, version: 'dsh-web 0.3.0-rc.4' }),
        desktopProbe: async () => ({ available: true, authenticated: true, version: '0.3.0-rc.4' }),
        webClient: {
          getVersion: () => 'dsh-web 0.3.0-rc.4',
          checkPluginLoaded: async () => {
            clientCalled = true
            return { loaded: true, pluginPath: adapterPath }
          },
        },
        desktopClient: {
          getVersion: () => '0.3.0-rc.4',
          checkPluginLoaded: async () => {
            clientCalled = true
            return { loaded: true, pluginPath: adapterPath }
          },
        },
      })
      const gated = await runRealAcceptance(
        {
          zipPath: join(root, 'AgentDeck-1.2.3.zip'),
          homeDir: fakeHome,
          env: { [REAL_MODEL_DISALLOWED_ENV_KEY]: '1' },
          explicitReleaseAcceptance: true,
          allowRealModels: true,
          harnesses: ['dsh-web', 'dsh-desktop'],
          tasks: driver.createTasks({ invokesRealModel: true }),
          drivers: driver.drivers,
          personalPathsToGuard: [personalPrefs, personalSock, webPatchPath, desktopPatchPath],
        },
        { verifyPackage, launchIsolatedInstance, probeTool: driver.probeTool },
      )
      assert.equal(gated.report.overallStatus, OUTCOME_STATES.NOT_RUN)
      assert.equal(gated.report.authorization.realModelInvocationsCount, 0)
      assert.equal(clientCalled, false)
    }

    // 2. Full 4-task bounded run passes 4-way correlation, redacts sensitive payloads, and cleans up ONLY this run's resources
    {
      const { verifyPackage, launchIsolatedInstance } = await buildFakeCandidateHarness(join(root, 'full-run'))
      const seenTempProjectDirs = []
      const { webClient, desktopClient } = buildDualClientPair({ adapterPath, projectDir: root })

      // Wrap webClient.runTurn to inject sensitive-looking metadata into evidence to verify redaction
      const origWebRunTurn = webClient.runTurn.bind(webClient)
      webClient.runTurn = async args => {
        seenTempProjectDirs.push(args.projectDir)
        const res = await origWebRunTurn(args)
        if (res?.settled) {
          res.settled.rawPrompt = 'SECRET_USER_PROMPT_DO_NOT_LEAK'
          res.settled.apiKey = 'sk-live-secret1234567890abcdef'
          res.settled.debugNote = `Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signature12345 path=${fakeHome}/secret.txt`
        }
        return res
      }

      const driver = createDshAcceptanceDriver({
        dshHome,
        expectedAdapterPath: adapterPath,
        webProbe: async () => ({ available: true, authenticated: true, version: 'dsh-web 0.3.0-rc.4' }),
        desktopProbe: async () => ({ available: true, authenticated: true, version: '0.3.0-rc.4' }),
        webClient,
        desktopClient,
      })

      const tasks = driver.createTasks({ invokesRealModel: false })
      const runResult = await runRealAcceptance(
        {
          zipPath: join(root, 'AgentDeck-1.2.3.zip'),
          homeDir: fakeHome,
          cwd: root,
          explicitReleaseAcceptance: true,
          allowRealModels: false,
          harnesses: ['dsh-web', 'dsh-desktop'],
          tasks,
          drivers: driver.drivers,
          budget: {
            allowedTasks: tasks.map(t => t.id),
            allowedHarnesses: ['dsh-web', 'dsh-desktop'],
            maxInvocations: 10,
            maxCostUsd: 0,
            maxDurationMs: 30000,
            perTaskTimeoutMs: 10000,
          },
          personalPathsToGuard: [personalPrefs, personalSock, webPatchPath, desktopPatchPath],
        },
        { verifyPackage, launchIsolatedInstance, probeTool: driver.probeTool },
      )

      assert.equal(runResult.report.overallStatus, OUTCOME_STATES.PASSED)
      assert.equal(runResult.report.summary.total, 4)
      assert.equal(runResult.report.summary.passed, 4)
      assert.equal(runResult.report.toolVersions['dsh-web'], 'dsh-web 0.3.0-rc.4')
      assert.equal(runResult.report.toolVersions['dsh-desktop'], '0.3.0-rc.4')
      assert.deepEqual(
        runResult.report.items.map(i => ({ id: i.id, harness: i.harness, entryKind: i.entryKind, status: i.status })),
        [
          { id: 'dsh-web-lifecycle', harness: 'dsh-web', entryKind: 'dsh_web_plugin', status: 'passed' },
          { id: 'dsh-desktop-lifecycle', harness: 'dsh-desktop', entryKind: 'dsh_desktop_plugin', status: 'passed' },
          { id: 'dsh-dual-desktop-question', harness: 'dsh-desktop', entryKind: 'dsh_desktop_plugin', status: 'passed' },
          { id: 'dsh-dual-web-file-approval', harness: 'dsh-web', entryKind: 'dsh_web_plugin', status: 'passed' },
        ],
      )

      // Redaction check across both JSON and HTML reports
      const serialized = JSON.stringify(runResult.report)
      assert.equal(runResult.report.redacted, true)
      assert.ok(!serialized.includes('SECRET_USER_PROMPT_DO_NOT_LEAK'))
      assert.ok(!serialized.includes('sk-live-secret1234567890abcdef'))
      assert.ok(!serialized.includes('eyJhbGciOiJIUzI1NiJ9'))
      assert.ok(!serialized.includes(fakeHome))
      assert.ok(!runResult.html.includes('SECRET_USER_PROMPT_DO_NOT_LEAK'))
      assert.ok(!runResult.html.includes('sk-live-secret1234567890abcdef'))

      // Scoped cleanup: run's temp project removed, while personal prefs, socket, and ~/.dsh configs remain untouched
      assert.equal(runResult.report.cleanup.ok, true)
      assert.equal(runResult.report.cleanup.dailyDataUntouched, true)
      assert.ok(seenTempProjectDirs.length > 0)
      await assert.rejects(() => lstat(seenTempProjectDirs[0]), { code: 'ENOENT' })
      assert.equal(await readFile(personalPrefs, 'utf8'), '{"theme":"personal"}\n')
      assert.equal(await readFile(personalSock, 'utf8'), 'daily-sock\n')
      assert.ok((await readFile(webPatchPath, 'utf8')).includes('agent-monitor-dsh'))
      assert.ok((await readFile(desktopPatchPath, 'utf8')).includes('agent-monitor-dsh'))
    }

    // 3. One-side availability (Web only, Desktop missing) never passes Desktop or dual-client tasks
    {
      const { verifyPackage, launchIsolatedInstance } = await buildFakeCandidateHarness(join(root, 'web-only-run'))
      const webOnlyDshHome = join(root, 'web-only-dsh-home')
      await writeValidDshPatch(webOnlyDshHome, 'web', adapterPath)
      const { webClient } = buildDualClientPair({ adapterPath, projectDir: root })

      const driver = createDshAcceptanceDriver({
        dshHome: webOnlyDshHome,
        expectedAdapterPath: adapterPath,
        webProbe: async () => ({ available: true, authenticated: true, version: 'dsh-web 0.3.0-rc.4' }),
        desktopProbe: async () => ({ available: false, authenticated: false, version: null, reason: 'Desktop app missing' }),
        webClient,
        desktopClient: null,
      })

      const tasks = driver.createTasks({ invokesRealModel: false })
      const partialRes = await runRealAcceptance(
        {
          zipPath: join(root, 'AgentDeck-1.2.3.zip'),
          homeDir: fakeHome,
          cwd: root,
          explicitReleaseAcceptance: true,
          allowRealModels: false,
          harnesses: ['dsh-web', 'dsh-desktop'],
          tasks,
          drivers: driver.drivers,
          personalPathsToGuard: [personalPrefs, personalSock, webPatchPath, desktopPatchPath],
        },
        { verifyPackage, launchIsolatedInstance, probeTool: driver.probeTool },
      )

      assert.equal(partialRes.report.overallStatus, OUTCOME_STATES.ENVIRONMENT_BLOCKED)
      const byId = Object.fromEntries(partialRes.report.items.map(i => [i.id, i.status]))
      assert.equal(byId['dsh-web-lifecycle'], OUTCOME_STATES.PASSED)
      assert.equal(byId['dsh-desktop-lifecycle'], OUTCOME_STATES.ENVIRONMENT_BLOCKED)
      assert.equal(byId['dsh-dual-desktop-question'], OUTCOME_STATES.ENVIRONMENT_BLOCKED)
      assert.equal(byId['dsh-dual-web-file-approval'], OUTCOME_STATES.ENVIRONMENT_BLOCKED)
    }
  })
})

test('buildDshAcceptanceReport records independent entry points, tool versions, redacted conclusions, and distinguishes missing_evidence, environment_blocked, and functional_failure', () => {
  const fakeHome = '/Users/alice-secret-user'
  const mixed = buildDshAcceptanceReport(
    {
      webLifecycle: {
        ok: true,
        category: DSH_RESULT_CATEGORIES.PASSED,
        entryPointId: 'dsh_web_plugin',
        harness: 'dsh-web',
        toolVersion: 'dsh-web 0.3.0-rc.4',
        sessionId: 'dsh:sess-1',
        turnId: 'turn-1',
        reason: null,
        evidence: {
          rawPrompt: 'TOP_SECRET_PROMPT',
          apiKey: 'sk-ant-api03-verysecretkey123456',
          note: `seen under ${fakeHome}/.dsh/profiles/web/cordis.patch.yml`,
        },
      },
      desktopLifecycle: {
        ok: false,
        category: DSH_RESULT_CATEGORIES.MISSING_EVIDENCE,
        failureCode: 'missing_monitor_session',
        entryPointId: 'dsh_desktop_plugin',
        harness: 'dsh-desktop',
        toolVersion: '0.3.0-rc.4',
        reason: `Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiI0MiJ9.sig12345 missing monitor session in ${fakeHome}`,
      },
      concurrentDual: {
        ok: false,
        category: DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED,
        failureCode: 'dual_client_prerequisite_missing',
        reason: 'Desktop runtime blocked',
        checks: {
          simultaneousRemindersCoexisted: false,
          fileAbsentBeforeApproval: false,
          webApprovalRetainedAfterDesktopAnswer: false,
          fileAbsentAfterDesktopAnswerBeforeWebApproval: false,
          fileCreatedInsideProjectWithExactContent: false,
          desktopStateIsolatedAfterWebApproval: false,
        },
      },
    },
    { homeDir: fakeHome },
  )

  assert.equal(mixed.redacted, true)
  assert.equal(mixed.overallCategory, DSH_RESULT_CATEGORIES.MISSING_EVIDENCE)
  assert.equal(mixed.entries.dsh_web_plugin.category, DSH_RESULT_CATEGORIES.PASSED)
  assert.equal(mixed.entries.dsh_web_plugin.toolVersion, 'dsh-web 0.3.0-rc.4')
  assert.equal(mixed.entries.dsh_desktop_plugin.category, DSH_RESULT_CATEGORIES.MISSING_EVIDENCE)
  assert.equal(mixed.entries.dsh_desktop_plugin.toolVersion, '0.3.0-rc.4')
  assert.equal(mixed.concurrentDual.category, DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED)
  assert.deepEqual(mixed.summary, {
    passed: 1,
    missing_evidence: 1,
    environment_blocked: 1,
    functional_failure: 0,
    not_run: 0,
  })

  const rawJson = JSON.stringify(mixed)
  assert.ok(!rawJson.includes('TOP_SECRET_PROMPT'))
  assert.ok(!rawJson.includes('sk-ant-api03-verysecretkey123456'))
  assert.ok(!rawJson.includes('eyJhbGciOiJIUzI1NiJ9'))
  assert.ok(!rawJson.includes(fakeHome))

  // Functional failure takes highest precedence over missing_evidence and environment_blocked
  const withFuncFail = buildDshAcceptanceReport({
    webLifecycle: { ok: false, category: DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE, failureCode: 'restart_duplicate_notification', entryPointId: 'dsh_web_plugin', harness: 'dsh-web', toolVersion: '0.3.0' },
    desktopLifecycle: { ok: false, category: DSH_RESULT_CATEGORIES.ENVIRONMENT_BLOCKED, failureCode: 'missing_plugin_config', entryPointId: 'dsh_desktop_plugin', harness: 'dsh-desktop', toolVersion: null },
    concurrentDual: { ok: false, category: DSH_RESULT_CATEGORIES.MISSING_EVIDENCE, failureCode: 'missing_concurrent_reminder_evidence' },
  })
  assert.equal(withFuncFail.overallCategory, DSH_RESULT_CATEGORIES.FUNCTIONAL_FAILURE)
  assert.equal(withFuncFail.summary.functional_failure, 1)
  assert.equal(withFuncFail.summary.environment_blocked, 1)
  assert.equal(withFuncFail.summary.missing_evidence, 1)
})


