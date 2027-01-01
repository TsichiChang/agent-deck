import { once } from 'node:events'
import { mkdtemp, rm } from 'node:fs/promises'
import { createConnection } from 'node:net'
import { createInterface } from 'node:readline'
import { PassThrough } from 'node:stream'
import { serve } from '../../../Vendor/agent-monitor/src/host.js'

/**
 * Create a private temp directory that is always removed in `t.after`, even on test failure.
 */
export async function createTempDir(t, prefix) {
  const dir = await mkdtemp(prefix)
  t.after(() => rm(dir, { recursive: true, force: true }))
  return dir
}

/**
 * Register unconditional child-process termination and temp-dir cleanup in `t.after`.
 */
export function registerChildCleanup(t, child, exit, tempDir = null) {
  t.after(async () => {
    if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL')
    await exit
    if (tempDir) await rm(tempDir, { recursive: true, force: true })
  })
}

/**
 * Start an in-process `serve()` instance backed by a private Unix socket and PassThrough pipes.
 * Guarantees graceful shutdown, socket removal, and temp-dir cleanup on both pass and failure.
 */
export async function startInProcessServer(t, { prefix = '/tmp/agent-deck-serve-', output = null } = {}) {
  const home = await createTempDir(t, prefix)
  const path = home + '/ingest.sock'
  const parentInput = new PassThrough()
  const resolvedOutput = output ?? new PassThrough()
  const lines = output ? null : createInterface({ input: resolvedOutput })[Symbol.asyncIterator]()
  const serving = serve({ path, parentInput, output: resolvedOutput })
  t.after(async () => {
    parentInput.end()
    await serving
    if (!output) resolvedOutput.end()
  })
  return {
    home,
    path,
    parentInput,
    output: resolvedOutput,
    lines,
    serving,
    connect() {
      const socket = createConnection(path)
      t.after(() => socket.destroy())
      return socket
    },
    async nextSnapshot() {
      const { value } = await lines.next()
      return JSON.parse(value)
    },
    async stop() {
      parentInput.end()
      await serving
    },
  }
}

export async function waitForChildExit(child) {
  return once(child, 'close')
}
