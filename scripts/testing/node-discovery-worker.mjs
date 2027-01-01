#!/usr/bin/env node
import module from 'node:module'
import { resolve } from 'node:path'
import { pathToFileURL } from 'node:url'

const state = {
  currentFile: null,
  suiteStack: [],
  cases: [],
  pendingPromises: [],
}

globalThis.__AGENTDECK_TEST_DISCOVERY__ = state

module.registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === 'node:test') {
      return { url: 'agentdeck-test-discovery://node-test', shortCircuit: true }
    }
    return nextResolve(specifier, context)
  },
  load(url, context, nextLoad) {
    if (url === 'agentdeck-test-discovery://node-test') {
      return {
        format: 'module',
        shortCircuit: true,
        source: `
const state = globalThis.__AGENTDECK_TEST_DISCOVERY__;

function parseArgs(args, defaultFlags = {}) {
  let idx = 0;
  let name;
  let options = {};
  let fn;

  if (typeof args[idx] === 'string') {
    name = args[idx++];
  } else if (typeof args[idx] === 'function') {
    fn = args[idx++];
    name = fn.name || '<anonymous>';
  }

  if (!fn && args[idx] && typeof args[idx] === 'object') {
    options = args[idx++];
  }

  if (!fn && typeof args[idx] === 'function') {
    fn = args[idx++];
    if (!name) name = fn.name || '<anonymous>';
  }

  if (!name) name = '<anonymous>';

  return {
    name,
    fn,
    skip: Boolean(defaultFlags.skip || options.skip),
    todo: Boolean(defaultFlags.todo || options.todo),
    only: Boolean(defaultFlags.only || options.only),
  };
}

function registerCase(args, defaultFlags = {}) {
  const parsed = parseArgs(args, defaultFlags);
  const inheritedSkip = state.suiteStack.some(s => s.skip);
  const inheritedTodo = state.suiteStack.some(s => s.todo);
  const inheritedOnly = state.suiteStack.some(s => s.only);
  state.cases.push({
    file: state.currentFile,
    suitePath: state.suiteStack.map(s => s.name),
    name: parsed.name,
    declaredSkip: Boolean(parsed.skip || inheritedSkip),
    declaredTodo: Boolean(parsed.todo || inheritedTodo),
    declaredOnly: Boolean(parsed.only || inheritedOnly),
  });
  return Promise.resolve();
}

function registerSuite(args, defaultFlags = {}) {
  const parsed = parseArgs(args, defaultFlags);
  const entry = {
    name: parsed.name,
    skip: parsed.skip,
    todo: parsed.todo,
    only: parsed.only,
  };
  state.suiteStack.push(entry);
  let isAsync = false;
  try {
    const maybePromise = parsed.fn ? parsed.fn() : undefined;
    if (maybePromise && typeof maybePromise.then === 'function') {
      isAsync = true;
      const tracked = Promise.resolve(maybePromise).finally(() => {
        const pos = state.suiteStack.lastIndexOf(entry);
        if (pos !== -1) state.suiteStack.splice(pos, 1);
      });
      state.pendingPromises.push(tracked);
      return tracked;
    }
  } finally {
    if (!isAsync) {
      const pos = state.suiteStack.lastIndexOf(entry);
      if (pos !== -1) state.suiteStack.splice(pos, 1);
    }
  }
  return Promise.resolve();
}

function makeCaseFn() {
  const fn = (...args) => registerCase(args);
  fn.skip = (...args) => registerCase(args, { skip: true });
  fn.todo = (...args) => registerCase(args, { todo: true });
  fn.only = (...args) => registerCase(args, { only: true });
  return fn;
}

function makeSuiteFn() {
  const fn = (...args) => registerSuite(args);
  fn.skip = (...args) => registerSuite(args, { skip: true });
  fn.todo = (...args) => registerSuite(args, { todo: true });
  fn.only = (...args) => registerSuite(args, { only: true });
  return fn;
}

export const test = makeCaseFn();
export const it = makeCaseFn();
export const describe = makeSuiteFn();
export const suite = makeSuiteFn();
export function before() {}
export function after() {}
export function beforeEach() {}
export function afterEach() {}
export const mock = {
  fn: () => () => {},
  method: () => {},
  getter: () => {},
  setter: () => {},
  reset: () => {},
  restoreAll: () => {},
  timers: { enable: () => {}, reset: () => {}, tick: () => {}, setTime: () => {} },
};
export function run() {
  throw new Error('node:test run() is unavailable during test discovery');
}
export default test;
`,
      }
    }
    return nextLoad(url, context)
  },
})

async function main() {
  const files = process.argv.slice(2)
  for (const relPath of files) {
    state.currentFile = relPath
    state.suiteStack = []
    state.pendingPromises = []
    try {
      const absPath = resolve(process.cwd(), relPath)
      await import(pathToFileURL(absPath).href)
      while (state.pendingPromises.length > 0) {
        const batch = state.pendingPromises.splice(0, state.pendingPromises.length)
        await Promise.all(batch)
      }
    } catch (error) {
      const payload = {
        ok: false,
        file: relPath,
        error: {
          name: error?.name || 'Error',
          message: error?.message || String(error),
        },
      }
      process.stdout.write(JSON.stringify(payload) + '\n')
      process.exit(2)
    }
  }
  process.stdout.write(JSON.stringify({ ok: true, cases: state.cases }) + '\n')
}

await main()
