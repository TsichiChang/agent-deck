import { appendFileSync, mkdirSync } from 'node:fs'
import { dirname, posix, relative, sep } from 'node:path'

function normalizeFile(filePath, cwd) {
  if (!filePath) return null
  const rel = filePath.startsWith('/') ? relative(cwd, filePath) : filePath
  return rel.split(sep).join(posix.sep).replace(/^\.\//, '')
}

function serializeError(rawError) {
  if (!rawError) return null
  const cause = rawError.cause && typeof rawError.cause === 'object' ? rawError.cause : null
  const primary = cause ?? rawError
  return {
    name: primary.name ?? rawError.name ?? 'Error',
    message: primary.message ?? rawError.message ?? String(primary),
    code: primary.code ?? rawError.code ?? null,
    failureType: rawError.failureType ?? primary.failureType ?? null,
    expected: primary.expected !== undefined ? stringifyValue(primary.expected) : null,
    actual: primary.actual !== undefined ? stringifyValue(primary.actual) : null,
    operator: primary.operator ?? null,
    stack: primary.stack ?? rawError.stack ?? null,
  }
}

function stringifyValue(value) {
  if (value === null) return 'null'
  if (value === undefined) return 'undefined'
  if (typeof value === 'string') return value
  try {
    return JSON.stringify(value)
  } catch {
    return String(value)
  }
}

function createWriter() {
  const eventsPath = process.env.AGENTDECK_NODE_EVENTS_PATH
  let dirReady = false
  return event => {
    const line = JSON.stringify(event) + '\n'
    if (eventsPath) {
      if (!dirReady) {
        mkdirSync(dirname(eventsPath), { recursive: true })
        dirReady = true
      }
      appendFileSync(eventsPath, line, 'utf8')
      return ''
    }
    return line
  }
}

export default async function* agentDeckNodeEventReporter(source) {
  const cwd = process.cwd()
  const write = createWriter()
  const stackByFile = new Map()

  for await (const event of source) {
    const now = new Date().toISOString()
    const data = event.data ?? {}
    const file = normalizeFile(data.file, cwd)
    const fileKey = file ?? '<unknown>'

    if (event.type === 'test:start') {
      const nesting = data.nesting ?? 0
      const stack = stackByFile.get(fileKey) ?? []
      stack.length = nesting
      const suitePath = stack.map(entry => entry.name)
      stack[nesting] = { name: data.name, line: data.line ?? null, column: data.column ?? null }
      stackByFile.set(fileKey, stack)

      const out = write({
        type: 'case_start',
        source: 'reporter',
        timestamp: now,
        file,
        suitePath,
        name: data.name,
        nesting,
        line: data.line ?? null,
        column: data.column ?? null,
      })
      if (out) yield out
      continue
    }

    if (event.type === 'test:pass' || event.type === 'test:fail') {
      const nesting = data.nesting ?? 0
      const stack = stackByFile.get(fileKey) ?? []
      const suitePath = stack.slice(0, nesting).map(entry => entry.name)
      if (stack.length > nesting) {
        stack.length = nesting
      }
      stackByFile.set(fileKey, stack)

      const isSuite = data.details?.type === 'suite'
      if (isSuite) {
        const out = write({
          type: 'suite_finish',
          timestamp: now,
          file,
          suitePath,
          name: data.name,
          nesting,
          outcome: event.type === 'test:pass' ? 'passed' : 'failed',
          durationMs: data.details?.duration_ms ?? null,
          error: event.type === 'test:fail' ? serializeError(data.details?.error) : null,
        })
        if (out) yield out
        continue
      }

      const isSkipped = Boolean(data.skip)
      const isTodo = Boolean(data.todo)
      const skipReason = typeof data.skip === 'string'
        ? data.skip
        : (typeof data.todo === 'string' ? data.todo : (isSkipped ? 'Skipped without explicit reason' : null))

      const error = event.type === 'test:fail' ? serializeError(data.details?.error) : null

      // When a Node test worker exits abruptly (e.g., process.exit / signal), node:test emits
      // a synthetic file-level failure with failureType === 'testCodeFailure' and name === file path
      // or an error indicating process exit. Emit a file_abort event instead of a normal case_finish.
      const isFileLevelAbort =
        event.type === 'test:fail' &&
        nesting === 0 &&
        (
          (file && (data.name === data.file || normalizeFile(data.name, cwd) === file)) ||
          error?.code === 'ERR_TEST_FAILURE' && /exited with|terminated|killed|signal/i.test(error?.message ?? '')
        )

      if (isFileLevelAbort) {
        const out = write({
          type: 'file_abort',
          timestamp: now,
          file,
          name: data.name,
          durationMs: data.details?.duration_ms ?? null,
          error,
        })
        if (out) yield out
        continue
      }

      const outcome = isSkipped || isTodo
        ? 'skipped'
        : (event.type === 'test:pass' ? 'passed' : 'failed')

      const out = write({
        type: 'case_finish',
        source: 'reporter',
        timestamp: now,
        file,
        suitePath,
        name: data.name,
        nesting,
        line: data.line ?? null,
        column: data.column ?? null,
        outcome,
        skipReason,
        durationMs: data.details?.duration_ms ?? null,
        error,
      })
      if (out) yield out
      continue
    }

    if (event.type === 'test:diagnostic') {
      const out = write({
        type: 'diagnostic',
        timestamp: now,
        file,
        message: data.message ?? '',
      })
      if (out) yield out
    }
  }
}
