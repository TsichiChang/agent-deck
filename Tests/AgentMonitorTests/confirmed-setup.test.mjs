import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'

const host = fileURLToPath(new URL('../../Vendor/agent-monitor/agentdeck-monitor-host.mjs', import.meta.url))

async function fixture(t) {
  const home = await mkdtemp('/tmp/agentdeck-confirm-')
  t.after(() => rm(home, { recursive: true, force: true }))
  await mkdir(home + '/.claude')
  const path = home + '/.claude/settings.json'
  function rpc(action, preview, expectedCode = 0) {
    const result = spawnSync(process.execPath, [host, 'setup-rpc'], {
      env: { HOME: home, PATH: '' },
      encoding: 'utf8',
      input: JSON.stringify({
        action, homeDir: home, isolateEnv: true, harnesses: ['claude'],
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
