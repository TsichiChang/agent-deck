import { appendFileSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { createDarwinHarnessProbe, createFastCodexScanner } from '../../../Vendor/agent-monitor/agentdeck-fast-scanners.mjs'
import { MonitorCore } from '../../../Vendor/agent-monitor/src/core.js'
import { scan } from '../../../Vendor/agent-monitor/src/observe.js'
import { encodeMessage } from '../../../Vendor/agent-monitor/src/wire.js'

export function createCodexFixture({
  threadId = '019a0000-1111-7222-8333-444455556666',
  threadSource = 'cli',
} = {}) {
  const codexHome = realpathSync(mkdtempSync('/tmp/ad-fast-codex-'))
  const locksDir = join(codexHome, 'thread-writer-locks')
  mkdirSync(locksDir, { recursive: true })
  const lockPath = join(locksDir, `${threadId}.lock`)
  writeFileSync(lockPath, '')

  const rolloutPath = join(codexHome, `rollout-${threadId}.jsonl`)
  writeFileSync(rolloutPath, [
    JSON.stringify({ timestamp: '2026-12-21T07:00:00.000Z', type: 'session_meta', payload: { id: threadId } }),
    JSON.stringify({ timestamp: '2026-12-21T07:00:02.000Z', type: 'event_msg', payload: { type: 'turn_started', turn_id: 't1', started_at: '2026-12-21T07:00:02.000Z' } }),
  ].join('\n') + '\n')

  const stateDb = new DatabaseSync(join(codexHome, 'state_5.sqlite'))
  stateDb.exec(`
    CREATE TABLE threads (
      id TEXT PRIMARY KEY, rollout_path TEXT, source TEXT, thread_source TEXT,
      cwd TEXT, model TEXT, cli_version TEXT, updated_at TEXT, history_mode TEXT, status TEXT
    );
    CREATE TABLE thread_spawn_edges (parent_thread_id TEXT, child_thread_id TEXT);
    INSERT INTO threads VALUES (
      '${threadId}', '${rolloutPath}', 'cli', '${threadSource}', '/tmp/repo', 'gpt-5', '0.1.0',
      '2026-12-21T07:00:02.000Z', 'legacy', 'open'
    );
  `)
  stateDb.close()

  let lsofStdout = ''
  const probe = createDarwinHarnessProbe({ ttlMs: 0, runLsof: async () => lsofStdout })
  const scanner = createFastCodexScanner({ probe, home: codexHome })

  return {
    threadId, scanner,
    setWriter(present) {
      lsofStdout = present
        ? [`p${process.pid}`, 'ccodex', 'f15', 'au', 'l ', 'G0x4003;0x2', `n${lockPath}`, ''].join('\n')
        : ''
    },
    complete() {
      appendFileSync(rolloutPath, JSON.stringify({
        timestamp: '2026-12-21T07:00:04.000Z', type: 'event_msg', payload: { type: 'task_complete', turn_id: 't1' },
      }) + '\n')
    },
    cleanup: () => rmSync(codexHome, { recursive: true, force: true }),
  }
}

// Exercise the same full-scan reconciliation as the embedded Darwin watcher.
export async function replayCodexScans(options = {}) {
  const fixture = createCodexFixture(options)
  const core = new MonitorCore({ mergeBufferMs: 0 })
  const source = { harness: 'codex', adapter_id: 'codex-fixture', source_kind: 'poller' }
  let seq = 0
  let previousSnapshots
  function send(message) {
    core.ingest(JSON.parse(encodeMessage(source, message, ++seq)))
  }
  async function refresh() {
    const { snapshots, scope } = await scan(fixture.scanner, { previousSnapshots })
    previousSnapshots = snapshots
    const batch = { sync_id: `batch-${seq}`, reason: 'bootstrap', scope }
    send({ type: 'adapter.sync_start', payload: batch })
    for (const row of snapshots) send({ ...row, payload: { ...row.payload, sync_id: batch.sync_id } })
    send({ type: 'adapter.sync_end', payload: { ...batch, snapshot_count: snapshots.length } })
    core.tick()
    console.log(JSON.stringify(core.snapshot()))
  }
  try {
    fixture.setWriter(true)
    await refresh()
    fixture.complete()
    await refresh()
    fixture.setWriter(false)
    await refresh()
  } finally {
    fixture.cleanup()
  }
}
