import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdir, mkdtemp, readFile, rm, stat, symlink, writeFile } from 'node:fs/promises'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'

const host = fileURLToPath(new URL('../../Vendor/agent-monitor/agentdeck-monitor-host.mjs', import.meta.url))

async function fixture(t, harnesses = ['claude']) {
  const home = await mkdtemp('/tmp/agentdeck-confirm-')
  t.after(() => rm(home, { recursive: true, force: true }))
  await mkdir(home + '/.claude')
  const path = home + '/.claude/settings.json'
  function rpc(action, preview, expectedCode = 0) {
    const result = spawnSync(process.execPath, [host, 'setup-rpc'], {
      env: { HOME: home, PATH: '' },
      encoding: 'utf8',
      input: JSON.stringify({
        action, homeDir: home, isolateEnv: true, harnesses,
        previewToken: preview?.previewToken, backupDir: preview?.backupDir,
      }),
    })
    assert.doesNotMatch(result.stdout + result.stderr, /PRIVATE_VALUE/)
    assert.doesNotMatch(result.stdout + result.stderr, /BEGIN PRIVATE KEY/)
    assert.equal(result.status, expectedCode, result.stderr)
    if (expectedCode) {
      assert.match(result.stderr, /重新预览/)
      return
    }
    return JSON.parse(result.stdout)
  }
  return { path, home, rpc }
}

test('a confirmed batch installs and removes all eight harnesses without changing user settings or repeating writes', async t => {
  const harnesses = ['claude', 'codex', 'agy', 'pi', 'dsh', 'dsh-desktop', 'openclaw', 'hermes']
  const { home, path, rpc } = await fixture(t, harnesses)
  const original = '{"theme":"dark","env":{"CUSTOM":"PRIVATE_VALUE"}}'
  await writeFile(path, original)

  const setup = rpc('preview-setup')
  assert.equal(setup.hasConflicts, false)
  assert.equal(setup.hasErrors, false)
  assert.equal(await readFile(path, 'utf8'), original)
  for (const file of setup.files.filter(file => file.action === 'create')) {
    await assert.rejects(stat(file.path), { code: 'ENOENT' })
  }

  const installed = rpc('confirm-setup', setup)
  assert.deepEqual(installed.inspection.harnesses.map(item => item.harness).sort(), [...harnesses].sort())
  assert.ok(installed.inspection.harnesses.every(item => item.status === 'installed'))
  assert.equal(await readFile(setup.backupDir + '/.claude/settings.json', 'utf8'), original)
  rpc('confirm-setup', setup, 75)
  assert.equal(rpc('preview-setup').hasChanges, false)

  const removed = rpc('confirm-uninstall', rpc('preview-uninstall'))
  assert.equal(removed.inspection.harnesses.length, harnesses.length)
  assert.ok(removed.inspection.harnesses.every(item => item.status === 'not_installed'))
  assert.equal(rpc('preview-uninstall').hasChanges, false)
  assert.deepEqual(JSON.parse(await readFile(path, 'utf8')), JSON.parse(original))
  await assert.rejects(stat(home + '/.hermes/plugins/agent-monitor'), { code: 'ENOENT' })
})

test('confirmed setup refuses a create that became an update, without exposing settings', async t => {
  const { path, rpc } = await fixture(t)
  const preview = rpc('preview-setup')
  assert.equal(preview.files[0].action, 'create')
  const original = '{"theme":"PRIVATE_VALUE"}'
  await writeFile(path, original)
  rpc('confirm-setup', preview, 75)
  assert.equal(await readFile(path, 'utf8'), original)
})

test('only the previewed backup directory may be used and only once', async t => {
  const { path, home, rpc } = await fixture(t)
  const original = '{"theme":"PRIVATE_VALUE"}'
  await writeFile(path, original)
  const preview = rpc('preview-setup')
  assert.equal(preview.files[0].action, 'update')
  rpc('confirm-setup', { ...preview, backupDir: home + '/elsewhere' }, 75)
  await mkdir(preview.backupDir, { recursive: true })
  rpc('confirm-setup', preview, 75)
  assert.equal(await readFile(path, 'utf8'), original)

  const fresh = rpc('preview-setup')
  const { applied } = rpc('confirm-setup', fresh)
  assert.equal(applied.backupDir, fresh.backupDir)
  assert.equal(await readFile(fresh.backupDir + '/.claude/settings.json', 'utf8'), original)
})

test('changed update contents require another preview and removal uses the same checks', async t => {
  const { path, rpc } = await fixture(t)
  await writeFile(path, '{}')
  const stale = rpc('preview-setup')
  await writeFile(path, '{"theme":"PRIVATE_VALUE"}')
  rpc('confirm-setup', stale, 75)
  rpc('confirm-setup', rpc('preview-setup'))
  const removal = rpc('preview-uninstall')
  rpc('confirm-setup', removal, 75)
  const { applied } = rpc('confirm-uninstall', removal)
  assert.equal(applied.backupDir, removal.backupDir)
  assert.deepEqual(JSON.parse(await readFile(path)), { theme: 'PRIVATE_VALUE' })
})

test('DSH conflict stays visible without disclosing the profile or changing it during batch setup', async t => {
  for (const harnesses of [['dsh'], ['dsh', 'claude']]) {
    const { home, rpc } = await fixture(t, harnesses)
    const dir = home + '/.dsh/profiles/web'
    await mkdir(dir, { recursive: true })
    const file = dir + '/cordis.patch.yml'
    const original = '- insert:\n  - id: agent-monitor-dsh\n    name: PRIVATE_VALUE\n'
    await writeFile(file, original)
    const preview = rpc('preview-setup')
    assert.equal(preview.hasConflicts, true)
    assert.equal(preview.hasChanges, harnesses.length === 2)
    const conflict = preview.files.find(row => row.path === file)
    assert.equal(conflict.status, 'conflict')
    assert.equal(conflict.action, 'skip')
    assert.equal(conflict.reason, undefined)
    assert.equal(conflict.content, undefined)
    if (preview.hasChanges) {
      const { applied } = rpc('confirm-setup', preview)
      assert.deepEqual(applied.skipped.map(row => row.path), [file])
      assert.deepEqual(applied.created.map(row => row.harness), ['claude'])
    } else {
      rpc('confirm-setup', preview, 75)
    }
    assert.equal(await readFile(file, 'utf8'), original)
  }
})

test('Hermes reviewed setup respects HERMES_HOME, leaves config.yaml & profiles untouched, skips conflicts/symlinks, enforces TOCTOU, and removes empty plugin dir on uninstall', async t => {
  const home = await mkdtemp('/tmp/agentdeck-hermes-confirm-')
  t.after(() => rm(home, { recursive: true, force: true }))
  const customHermesHome = home + '/custom-hermes'
  const configYaml = customHermesHome + '/config.yaml'
  const profileConfig = customHermesHome + '/profiles/alt/config.yaml'
  const pluginDir = customHermesHome + '/plugins/agent-monitor'
  await mkdir(customHermesHome + '/profiles/alt', { recursive: true })
  await writeFile(configYaml, 'model: claude-sonnet-4\napi_key: PRIVATE_VALUE\n')
  await writeFile(profileConfig, 'profile: alt\ntoken: PRIVATE_VALUE\n')

  function rpc(action, preview, expectedCode = 0) {
    const result = spawnSync(process.execPath, [host, 'setup-rpc'], {
      env: { HOME: home, HERMES_HOME: customHermesHome, PATH: '' },
      encoding: 'utf8',
      input: JSON.stringify({
        action,
        homeDir: home,
        isolateEnv: false,
        harnesses: ['hermes'],
        previewToken: preview?.previewToken,
        backupDir: preview?.backupDir,
      }),
    })
    assert.doesNotMatch(result.stdout + result.stderr, /PRIVATE_VALUE/)
    assert.doesNotMatch(result.stdout + result.stderr, /BEGIN PRIVATE KEY/)
    assert.equal(result.status, expectedCode, result.stderr)
    if (expectedCode) {
      assert.match(result.stderr, /重新预览/)
      return
    }
    return JSON.parse(result.stdout)
  }

  // Preview -> confirm install
  const preview = rpc('preview-setup')
  assert.equal(preview.hasChanges, true)
  assert.deepEqual(preview.files.map(f => f.action), ['create', 'create'])
  assert.ok(preview.files.every(f => f.path.startsWith(pluginDir + '/')))
  await assert.rejects(stat(pluginDir), { code: 'ENOENT' })

  const installed = rpc('confirm-setup', preview)
  assert.equal(installed.inspection.harnesses[0].status, 'installed')
  assert.equal(await readFile(configYaml, 'utf8'), 'model: claude-sonnet-4\napi_key: PRIVATE_VALUE\n')
  assert.equal(await readFile(profileConfig, 'utf8'), 'profile: alt\ntoken: PRIVATE_VALUE\n')
  await assert.rejects(stat(customHermesHome + '/profiles/alt/plugins'), { code: 'ENOENT' })

  // TOCTOU stale uninstall preview rejected with exit 75
  const staleRemoval = rpc('preview-uninstall')
  const initPath = pluginDir + '/__init__.py'
  const originalInit = await readFile(initPath, 'utf8')
  await writeFile(initPath, originalInit + '\n# tampered\n')
  rpc('confirm-uninstall', staleRemoval, 75)

  // Non-managed edit produces conflict and skips without mutating
  const conflictPreview = rpc('preview-uninstall')
  assert.equal(conflictPreview.hasConflicts, true)
  assert.equal(conflictPreview.hasChanges, false)
  assert.ok(conflictPreview.files.every(f => f.action === 'skip' && f.status === 'conflict'))

  // Restore managed file -> symmetric uninstall removes empty plugin dir and backs up managed files
  await writeFile(initPath, originalInit)
  const cleanRemoval = rpc('preview-uninstall')
  const removed = rpc('confirm-uninstall', cleanRemoval)
  assert.equal(removed.inspection.harnesses[0].status, 'not_installed')
  assert.equal(removed.applied.deleted.length, 2)
  assert.equal(removed.applied.backups.length, 2)
  await assert.rejects(stat(pluginDir), { code: 'ENOENT' })
  assert.equal(await readFile(configYaml, 'utf8'), 'model: claude-sonnet-4\napi_key: PRIVATE_VALUE\n')

  // Symlinked plugin directory is rejected as conflict
  const targetDir = home + '/symlink-target'
  await mkdir(targetDir, { recursive: true })
  await symlink(targetDir, pluginDir)
  const symlinkPreview = rpc('preview-setup')
  assert.equal(symlinkPreview.hasConflicts, true)
  assert.equal(symlinkPreview.hasChanges, false)
  rpc('confirm-setup', symlinkPreview, 75)
  await assert.rejects(stat(targetDir + '/plugin.yaml'), { code: 'ENOENT' })
})

test('OpenClaw confirmed setup preserves JSON5 comments and secrets, backs up original, and uninstalls cleanly without secret leakage', async t => {
  const { home, rpc } = await fixture(t, ['openclaw'])
  const dir = home + '/.openclaw'
  await mkdir(dir, { recursive: true })
  const file = dir + '/openclaw.json'
  const original = `{
  // Keep this comment
  gateway: {
    auth: {
      token: 'PRIVATE_VALUE',
    },
  },
  plugins: {
    load: {
      paths: ['/custom/plugin'],
    },
  },
}\n`
  await writeFile(file, original, { mode: 0o644 })

  const observerFile = home + '/.agent-monitor/openclaw/gateway-observer.json'
  const statusFile = home + '/.agent-monitor/openclaw/gateway-status.json'

  const preview = rpc('preview-setup')
  assert.equal(preview.hasChanges, true)
  assert.equal(preview.needsBackup, true)
  assert.equal(preview.files.length, 2)
  assert.equal(preview.files.find(f => f.role === 'config')?.action, 'update')
  assert.equal(preview.files.find(f => f.role === 'gateway-observer')?.action, 'create')
  assert.ok(preview.files.every(f => f.content === undefined))
  assert.equal(await readFile(file, 'utf8'), original)
  await assert.rejects(stat(observerFile), { code: 'ENOENT' })

  // Stale preview rejected if openclaw.json changes before confirm
  await writeFile(file, original.replace('/custom/plugin', '/custom/changed'), { mode: 0o644 })
  rpc('confirm-setup', preview, 75)
  await writeFile(file, original, { mode: 0o644 })

  const fresh = rpc('preview-setup')
  const { applied, inspection } = rpc('confirm-setup', fresh)
  assert.equal(applied.backupDir, fresh.backupDir)
  assert.equal(await readFile(fresh.backupDir + '/.openclaw/openclaw.json', 'utf8'), original)
  assert.equal((await stat(file)).mode & 0o777, 0o600)
  assert.equal((await stat(observerFile)).mode & 0o777, 0o600)
  assert.equal(inspection.harnesses[0].status, 'installed')
  assert.match(await readFile(file, 'utf8'), /\/\/ Keep this comment/)
  assert.match(await readFile(file, 'utf8'), /src\/adapters\/openclaw-plugin/)
  const observerContent = await readFile(observerFile, 'utf8')
  assert.doesNotMatch(observerContent, /PRIVATE_VALUE/)
  assert.match(observerContent, /BEGIN PRIVATE KEY/)

  // Pairing-required diagnostic surfaces openclaw devices approve via setup-rpc inspect without secret leakage
  await writeFile(statusFile, JSON.stringify({
    schemaVersion: 1,
    status: 'pairing_required',
    requestId: 'req-reviewed-7',
    updatedAt: '2026-12-29T12:00:00.000Z',
  }), { mode: 0o600 })
  const inspectResult = rpc('inspect')
  assert.ok(
    inspectResult.harnesses[0].manualGuidance.some(g => g.includes('openclaw devices approve req-reviewed-7')),
    'setup-rpc inspect must surface OpenClaw pairing guidance',
  )

  const removal = rpc('preview-uninstall')
  assert.equal(removal.files.find(f => f.role === 'config')?.action, 'update')
  assert.equal(removal.files.find(f => f.role === 'gateway-observer')?.action, 'delete')
  const removed = rpc('confirm-uninstall', removal)
  assert.equal(removed.inspection.harnesses[0].status, 'not_installed')
  assert.deepEqual(removed.inspection.harnesses[0].manualGuidance, [])
  assert.equal(await readFile(file, 'utf8'), original)
  await assert.rejects(stat(observerFile), { code: 'ENOENT' })
  await assert.rejects(stat(statusFile), { code: 'ENOENT' })
  await assert.rejects(stat(home + '/.agent-monitor/openclaw'), { code: 'ENOENT' })
})

test('OpenClaw corrupted JSON5, symlink, and conflict skip safely without leaking secrets or blocking batch setup', async t => {
  const cases = [
    {
      name: 'corrupted JSON5',
      expectedStatus: 'invalid_config',
      async setup(home, file) {
        const broken = '{ gateway: { auth: { token: "PRIVATE_VALUE" } } /* broken'
        await writeFile(file, broken, { mode: 0o600 })
        return broken
      },
    },
    {
      name: 'symlink',
      expectedStatus: 'invalid_config',
      async setup(home, file) {
        const external = home + '/outside-openclaw.json'
        const content = '{ gateway: { auth: { token: "PRIVATE_VALUE" } } }\n'
        await writeFile(external, content, { mode: 0o600 })
        await symlink(external, file)
        return { external, content }
      },
    },
    {
      name: 'manual conflict',
      expectedStatus: 'conflict',
      async setup(home, file) {
        const manual = '{ gateway: { auth: { token: "PRIVATE_VALUE" } }, plugins: { load: { paths: ["/manual/src/adapters/openclaw-plugin"] } } }\n'
        await writeFile(file, manual, { mode: 0o600 })
        return manual
      },
    },
  ]

  for (const scenario of cases) {
    for (const harnesses of [['openclaw'], ['openclaw', 'claude']]) {
      const { home, rpc } = await fixture(t, harnesses)
      const dir = home + '/.openclaw'
      await mkdir(dir, { recursive: true })
      const file = dir + '/openclaw.json'
      const prepared = await scenario.setup(home, file)

      const preview = rpc('preview-setup')
      const ocFile = preview.files.find(row => row.path === file)
      assert.equal(ocFile.status, scenario.expectedStatus, scenario.name)
      assert.equal(ocFile.action, 'skip', scenario.name)
      assert.equal(ocFile.content, undefined, scenario.name)
      assert.equal(ocFile.reason, undefined, scenario.name)
      assert.equal(preview.hasChanges, harnesses.length === 2, scenario.name)

      if (preview.hasChanges) {
        const { applied } = rpc('confirm-setup', preview)
        assert.deepEqual(
          applied.skipped.map(row => row.path),
          [file, home + '/.agent-monitor/openclaw/gateway-observer.json'],
          scenario.name,
        )
        assert.deepEqual(applied.created.map(row => row.harness), ['claude'], scenario.name)
      } else {
        rpc('confirm-setup', preview, 75)
      }

      if (typeof prepared === 'string') {
        assert.equal(await readFile(file, 'utf8'), prepared, scenario.name)
      } else {
        assert.equal(await readFile(prepared.external, 'utf8'), prepared.content, scenario.name)
      }
    }
  }
})
