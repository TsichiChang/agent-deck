import { appendFileSync, mkdirSync } from 'node:fs'
import module from 'node:module'
import { dirname, posix, relative, sep } from 'node:path'
import * as realNodeTest from 'node:test'
import { fileURLToPath } from 'node:url'

const eventsPath = process.env.AGENTDECK_NODE_EVENTS_PATH
const isWorker = process.env.NODE_TEST_CONTEXT === 'child-v8'

if (eventsPath && isWorker) {
  let dirReady = false
  const cwd = process.cwd()

  function emit(event) {
    if (!dirReady) {
      mkdirSync(dirname(eventsPath), { recursive: true })
      dirReady = true
    }
    appendFileSync(eventsPath, JSON.stringify(event) + '\n', 'utf8')
  }

  function normalizeFileFromUrl(urlString) {
    if (!urlString) return null
    try {
      const abs = urlString.startsWith('file://') ? fileURLToPath(urlString) : urlString
      const rel = abs.startsWith('/') ? relative(cwd, abs) : abs
      return rel.split(sep).join(posix.sep).replace(/^\.\//, '')
    } catch {
      return null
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

  function serializeError(err) {
    if (!err) return null
    return {
      name: err.name ?? 'Error',
      message: err.message ?? String(err),
      code: err.code ?? null,
      failureType: err.failureType ?? null,
      expected: err.expected !== undefined ? stringifyValue(err.expected) : null,
      actual: err.actual !== undefined ? stringifyValue(err.actual) : null,
      operator: err.operator ?? null,
      stack: err.stack ?? null,
    }
  }

  const suiteStacks = new Map()

  function getStack(file) {
    const key = file ?? '<unknown>'
    let stack = suiteStacks.get(key)
    if (!stack) {
      stack = []
      suiteStacks.set(key, stack)
    }
    return stack
  }

  function findCallbackIndex(args) {
    for (let i = args.length - 1; i >= 0; i -= 1) {
      if (typeof args[i] === 'function') return i
    }
    return -1
  }

  function extractName(args, fnIndex) {
    if (typeof args[0] === 'string') return args[0]
    if (fnIndex >= 0 && args[fnIndex]?.name) return args[fnIndex].name
    return '<anonymous>'
  }

  function wrapCaseInvoker(origFn, file, defaultFlags = {}) {
    return function wrappedCase(...args) {
      const fnIdx = findCallbackIndex(args)
      const name = extractName(args, fnIdx)
      const suitePath = [...getStack(file)]
      const options = fnIdx === 2 && args[1] && typeof args[1] === 'object'
        ? args[1]
        : (fnIdx === 1 && args[0] && typeof args[0] === 'object' ? args[0] : {})

      const isDeclaredSkip = Boolean(defaultFlags.skip || options.skip)
      const isDeclaredTodo = Boolean(defaultFlags.todo || options.todo)

      if (fnIdx === -1 || isDeclaredSkip || isDeclaredTodo) {
        return origFn.apply(this, args)
      }

      const origCallback = args[fnIdx]
      const wrappedArgs = [...args]

      // Preserve callback arity (e.g. (t, done) vs (t) vs ())
      const runWithTracking = (t, restArgs, callOrig) => {
        const startedAt = Date.now()
        let skippedReason = null
        let wasSkipped = false

        if (t && typeof t === 'object' && typeof t.skip === 'function') {
          const origSkip = t.skip.bind(t)
          t.skip = (msg, ...skipRest) => {
            wasSkipped = true
            skippedReason = typeof msg === 'string' && msg.length > 0
              ? msg
              : 'Skipped without explicit reason'
            return origSkip(msg, ...skipRest)
          }
        }

        emit({
          type: 'case_start',
          source: 'worker',
          timestamp: new Date(startedAt).toISOString(),
          pid: process.pid,
          file,
          suitePath,
          name,
        })

        const finishPassOrSkip = () => {
          emit({
            type: 'case_finish',
            source: 'worker',
            timestamp: new Date().toISOString(),
            pid: process.pid,
            file,
            suitePath,
            name,
            outcome: wasSkipped ? 'skipped' : 'passed',
            skipReason: wasSkipped ? skippedReason : null,
            durationMs: Date.now() - startedAt,
            error: null,
          })
        }

        const finishFail = err => {
          emit({
            type: 'case_finish',
            source: 'worker',
            timestamp: new Date().toISOString(),
            pid: process.pid,
            file,
            suitePath,
            name,
            outcome: 'failed',
            skipReason: null,
            durationMs: Date.now() - startedAt,
            error: serializeError(err),
          })
        }

        try {
          const result = callOrig(t, ...restArgs)
          if (result && typeof result.then === 'function') {
            return result.then(
              val => {
                finishPassOrSkip()
                return val
              },
              err => {
                finishFail(err)
                throw err
              },
            )
          }
          finishPassOrSkip()
          return result
        } catch (err) {
          finishFail(err)
          throw err
        }
      }

      if (origCallback.length >= 2) {
        wrappedArgs[fnIdx] = function wrappedDoneCase(t, done) {
          const startedAt = Date.now()
          let finished = false
          emit({
            type: 'case_start',
            source: 'worker',
            timestamp: new Date(startedAt).toISOString(),
            pid: process.pid,
            file,
            suitePath,
            name,
          })
          const wrappedDone = err => {
            if (!finished) {
              finished = true
              emit({
                type: 'case_finish',
                source: 'worker',
                timestamp: new Date().toISOString(),
                pid: process.pid,
                file,
                suitePath,
                name,
                outcome: err ? 'failed' : 'passed',
                skipReason: null,
                durationMs: Date.now() - startedAt,
                error: err ? serializeError(err) : null,
              })
            }
            return done(err)
          }
          return origCallback.call(this, t, wrappedDone)
        }
      } else {
        wrappedArgs[fnIdx] = function wrappedSingleArgCase(t, ...rest) {
          return runWithTracking(t, rest, (...innerArgs) => origCallback.apply(this, innerArgs))
        }
      }

      return origFn.apply(this, wrappedArgs)
    }
  }

  function wrapSuiteInvoker(origFn, file) {
    return function wrappedSuite(...args) {
      const fnIdx = findCallbackIndex(args)
      const name = extractName(args, fnIdx)
      if (fnIdx === -1) {
        return origFn.apply(this, args)
      }
      const origCallback = args[fnIdx]
      const wrappedArgs = [...args]
      wrappedArgs[fnIdx] = function wrappedSuiteBody(...bodyArgs) {
        const stack = getStack(file)
        stack.push(name)
        let isAsync = false
        try {
          const res = origCallback.apply(this, bodyArgs)
          if (res && typeof res.then === 'function') {
            isAsync = true
            return res.finally(() => {
              const idx = stack.lastIndexOf(name)
              if (idx !== -1) stack.splice(idx, 1)
            })
          }
          return res
        } finally {
          if (!isAsync) {
            const idx = stack.lastIndexOf(name)
            if (idx !== -1) stack.splice(idx, 1)
          }
        }
      }
      return origFn.apply(this, wrappedArgs)
    }
  }

  function makeWrappedCase(orig, file) {
    const fn = wrapCaseInvoker(orig, file)
    if (orig.skip) fn.skip = wrapCaseInvoker(orig.skip, file, { skip: true })
    if (orig.todo) fn.todo = wrapCaseInvoker(orig.todo, file, { todo: true })
    if (orig.only) fn.only = wrapCaseInvoker(orig.only, file, { only: true })
    return fn
  }

  function makeWrappedSuite(orig, file) {
    const fn = wrapSuiteInvoker(orig, file)
    if (orig.skip) fn.skip = orig.skip
    if (orig.todo) fn.todo = orig.todo
    if (orig.only) fn.only = wrapSuiteInvoker(orig.only, file)
    return fn
  }

  const wrappersByFile = new Map()
  globalThis.__AGENTDECK_GET_NODE_TEST_WRAPPER__ = file => {
    const key = file ?? '<unknown>'
    if (!wrappersByFile.has(key)) {
      const wrappedTest = makeWrappedCase(realNodeTest.test, file)
      const wrappedIt = makeWrappedCase(realNodeTest.it, file)
      const wrappedDescribe = makeWrappedSuite(realNodeTest.describe, file)
      const wrappedSuite = makeWrappedSuite(realNodeTest.suite, file)
      wrappersByFile.set(key, {
        ...realNodeTest,
        default: wrappedTest,
        test: wrappedTest,
        it: wrappedIt,
        describe: wrappedDescribe,
        suite: wrappedSuite,
      })
    }
    return wrappersByFile.get(key)
  }

  const selfUrl = import.meta.url
  module.registerHooks({
    resolve(specifier, context, nextResolve) {
      if (specifier === 'node:test' && context.parentURL && context.parentURL !== selfUrl) {
        const file = normalizeFileFromUrl(context.parentURL)
        return {
          url: `agentdeck-node-exec-hook://node-test?file=${encodeURIComponent(file ?? '')}`,
          shortCircuit: true,
        }
      }
      return nextResolve(specifier, context)
    },
    load(url, context, nextLoad) {
      if (url.startsWith('agentdeck-node-exec-hook://node-test')) {
        const parsed = new URL(url)
        const file = parsed.searchParams.get('file') || null
        return {
          format: 'module',
          shortCircuit: true,
          source: `
const w = globalThis.__AGENTDECK_GET_NODE_TEST_WRAPPER__(${JSON.stringify(file)});
export const test = w.test;
export const it = w.it;
export const describe = w.describe;
export const suite = w.suite;
export const before = w.before;
export const after = w.after;
export const beforeEach = w.beforeEach;
export const afterEach = w.afterEach;
export const mock = w.mock;
export const run = w.run;
export const snapshot = w.snapshot;
export default w.default;
`,
        }
      }
      return nextLoad(url, context)
    },
  })
}
