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
    assert.equal(result.status, expectedCode, result.stderr)
    if (expectedCode) {
      assert.match(result.stderr, /重新预览/)
      return
    }
    return JSON.parse(result.stdout)
  }
  return { path, home, rpc }
}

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
