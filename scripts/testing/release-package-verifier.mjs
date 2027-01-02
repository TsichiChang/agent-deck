import { spawn, spawnSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { once } from 'node:events'
import { constants as fsConstants, createReadStream } from 'node:fs'
import { access, lstat, mkdir, mkdtemp, readdir, readFile, realpath, rm, stat } from 'node:fs/promises'
import { createConnection } from 'node:net'
import { homedir, tmpdir } from 'node:os'
import { basename, dirname, join, relative, resolve } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'

export const STRIPPED_ENV_VARS = Object.freeze([
  'AGENTDECK_NODE',
  'AGENTDECK_MONITOR_BUNDLE_DIR',
  'AGENTDECK_UPDATE_REPO',
  'AGENT_MONITOR_DISABLED',
  'AGENT_MONITOR_SOCKET',
  'AGENTDECK_PROJECT',
  'CODEX_HOME',
  'CLAUDE_CONFIG_DIR',
  'T3CODE_HOME',
])

export const CLEAN_SYSTEM_PATH = '/usr/bin:/bin:/usr/sbin:/sbin'

export const REQUIRED_MONITOR_FILES = Object.freeze([
  'package.json',
  'agentdeck-monitor-host.mjs',
  'agentdeck-fast-scanners.mjs',
  'agentdeck-t3-agy.mjs',
  'bin/agent-monitor.js',
  'src/serve.js',
  'src/host.js',
  'src/core.js',
  'src/observe.js',
  'src/validators.cjs',
  'src/harnesses.json',
  'src/setup/index.js',
  'src/setup/rpc.js',
  'src/adapters/hermes.py',
  'src/adapters/openclaw.js',
  'src/adapters/openclaw-shared.js',
  'src/adapters/openclaw-gateway.js',
  'src/adapters/openclaw-plugin/index.js',
  'src/adapters/openclaw-plugin/openclaw.plugin.json',
  'src/adapters/openclaw-plugin/package.json',
  'schemas/v1/envelope.schema.json',
  'schemas/v1/setup-rpc.schema.json',
  'node_modules/yaml/dist/index.js',
])

export const REQUIRED_EXECUTABLE_MONITOR_FILES = Object.freeze([
  'agentdeck-monitor-host.mjs',
  'bin/agent-monitor.js',
  'runtime/bin/node',
])

export const FORBIDDEN_TEST_FLAGS = Object.freeze([
  '--scenario',
  '--preset-sessions',
  '--mock-host',
  '--mock-monitor',
  '--inject-sessions',
  '--test-mode',
])

export const FORBIDDEN_BINARY_MARKERS = Object.freeze([
  '--scenario',
  '--preset-sessions',
  '--mock-host',
  '--mock-monitor',
  '--inject-sessions',
  '--test-scenario',
  'AGENTDECK_TEST_SCENARIO',
  'AGENTDECK_MOCK_HOST',
  'AGENTDECK_MOCK_MONITOR',
  'AGENTDECK_PRESET_SESSIONS',
  'AGENTDECK_TEST_MODE',
  'AgentDeckTestApp',
  'MockHostRouter',
  'MockMonitorService',
  'PresetSessionLoader',
  'TestScenarioInjector',
])

const FORBIDDEN_BUNDLE_NAME_RE = /(?:AgentDeckTestApp|TestSupport|preset[-_]?sessions|test[-_]?scenarios|mock[-_]?host|mock[-_]?monitor|scenario[-_]?fixtures)/i

export function buildIsolatedAppEnv(baseEnv = process.env) {
  const clean = { ...baseEnv }
  for (const key of STRIPPED_ENV_VARS) {
    delete clean[key]
  }
  clean.PATH = CLEAN_SYSTEM_PATH
  return clean
}

export function normalizeVersion(raw) {
  if (raw === null || raw === undefined) return null
  const trimmed = String(raw).trim()
  if (!trimmed) return null
  return trimmed.replace(/^v/i, '')
}

export function parseSemver(raw) {
  const normalized = normalizeVersion(raw)
  if (!normalized) return null
  const match = normalized.match(/^(\d+)\.(\d+)\.(\d+)(?:-[0-9A-Za-z.-]+)?$/)
  if (!match) return null
  return {
    major: Number.parseInt(match[1], 10),
    minor: Number.parseInt(match[2], 10),
    patch: Number.parseInt(match[3], 10),
    normalized: `${match[1]}.${match[2]}.${match[3]}`,
  }
}

export function isMinimumNodeVersion(parsed) {
  if (!parsed) return false
  return parsed.major > 22 || (parsed.major === 22 && parsed.minor >= 5)
}

export function parseOtoolDylibs(stdout) {
  const lines = String(stdout).split(/\r?\n/).slice(1)
  const dylibs = []
  for (const rawLine of lines) {
    const trimmed = rawLine.trim()
    if (!trimmed) continue
    const pathPart = trimmed.split(/\s+\(/)[0].trim()
    if (pathPart) dylibs.push(pathPart)
  }
  return dylibs
}

export async function computeFileSha256(filePath) {
  const hash = createHash('sha256')
  await new Promise((resolvePromise, rejectPromise) => {
    const stream = createReadStream(filePath)
    stream.on('data', chunk => hash.update(chunk))
    stream.on('error', rejectPromise)
    stream.on('end', resolvePromise)
  })
  return hash.digest('hex')
}

export function parseSha256SumsFile(content, zipFilename = null) {
  const entries = []
  for (const rawLine of String(content).split(/\r?\n/)) {
    const line = rawLine.trim()
    if (!line || line.startsWith('#')) continue
    const match = line.match(/^([0-9a-fA-F]{64})\s+\*?(.+)$/)
    if (!match) continue
    entries.push({
      sha256: match[1].toLowerCase(),
      filename: match[2].trim(),
    })
  }
  if (entries.length === 0) return null
  if (zipFilename) {
    const exact = entries.find(e => e.filename === zipFilename || basename(e.filename) === zipFilename)
    if (exact) return exact.sha256
    return null
  }
  return entries[0].sha256
}

function makeStepResult({ id, status, startedAt, expected = null, actual = null, message = '', diagnostics = {} }) {
  return {
    id,
    status,
    durationMs: Math.max(0, Date.now() - startedAt),
    expected,
    actual,
    message,
    diagnostics,
  }
}

function defaultExec(command, args, options = {}) {
  const res = spawnSync(command, args, {
    cwd: options.cwd,
    env: options.env,
    input: options.input,
    encoding: 'utf8',
    timeout: options.timeoutMs ?? 30000,
    maxBuffer: 32 * 1024 * 1024,
  })
  return {
    status: res.status,
    signal: res.signal,
    stdout: res.stdout ?? '',
    stderr: res.stderr ?? '',
    error: res.error ?? null,
  }
}

async function isExecutableFile(filePath) {
  try {
    const st = await stat(filePath)
    if (!st.isFile()) return false
    await access(filePath, fsConstants.X_OK)
    return true
  } catch {
    return false
  }
}

async function pathExists(p) {
  if (!p) return false
  try {
    await lstat(p)
    return true
  } catch {
    return false
  }
}

async function safeRealpath(p) {
  if (!p) return null
  try {
    return await realpath(p)
  } catch {
    return resolve(p)
  }
}

function isProcessAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false
  try {
    process.kill(pid, 0)
    return true
  } catch (error) {
    return error?.code === 'EPERM'
  }
}

function getProcessExecutablePath(pid, exec) {
  if (!Number.isInteger(pid) || pid <= 0) return null
  const py = [
    'import ctypes, sys',
    'pid = int(sys.argv[1])',
    'lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")',
    'buf = ctypes.create_string_buffer(4096)',
    'n = lib.proc_pidpath(pid, buf, 4096)',
    'sys.stdout.write(buf.value.decode("utf-8", "replace") if n > 0 else "")',
  ].join('; ')
  const res = exec('/usr/bin/python3', ['-c', py, String(pid)], {
    env: buildIsolatedAppEnv(process.env),
    timeoutMs: 5000,
  })
  if (res.error || res.status !== 0) return null
  const value = res.stdout.trim()
  return value || null
}

function getProcessPsInfo(pid, exec) {
  if (!Number.isInteger(pid) || pid <= 0) return null
  const res = exec('/bin/ps', ['-ww', '-p', String(pid), '-o', 'ppid=,command='], {
    env: buildIsolatedAppEnv(process.env),
    timeoutMs: 5000,
  })
  if (res.error || res.status !== 0) return null
  const line = res.stdout.trim()
  if (!line) return null
  const match = line.match(/^(\d+)\s+([\s\S]+)$/)
  if (!match) return null
  return {
    ppid: Number.parseInt(match[1], 10),
    command: match[2].trim(),
  }
}

function probeAccessibilityUI(pid, exec) {
  const py = `
import ctypes, json, sys
app_svc = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
cf.CFStringCreateWithCString.restype = ctypes.c_void_p
cf.CFArrayGetCount.argtypes = [ctypes.c_void_p]
cf.CFArrayGetCount.restype = ctypes.c_long
cf.CFRelease.argtypes = [ctypes.c_void_p]
app_svc.AXIsProcessTrusted.restype = ctypes.c_bool
app_svc.AXUIElementCreateApplication.argtypes = [ctypes.c_int32]
app_svc.AXUIElementCreateApplication.restype = ctypes.c_void_p
app_svc.AXUIElementCopyAttributeValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
app_svc.AXUIElementCopyAttributeValue.restype = ctypes.c_int32

def cfstr(s):
    return cf.CFStringCreateWithCString(None, s.encode("utf-8"), 0x08000100)

trusted = bool(app_svc.AXIsProcessTrusted())
if not trusted:
    print(json.dumps({"trusted": False, "extraMenuBarItemCount": None, "axWindowCount": None}))
    sys.exit(0)

pid = int(sys.argv[1])
app = app_svc.AXUIElementCreateApplication(pid)
extra_count = 0
extra = ctypes.c_void_p()
key_extra = cfstr("AXExtrasMenuBar")
err_extra = app_svc.AXUIElementCopyAttributeValue(app, key_extra, ctypes.byref(extra))
cf.CFRelease(key_extra)
if err_extra == 0 and extra.value:
    children = ctypes.c_void_p()
    key_children = cfstr("AXChildren")
    err_ch = app_svc.AXUIElementCopyAttributeValue(extra, key_children, ctypes.byref(children))
    cf.CFRelease(key_children)
    if err_ch == 0 and children.value:
        extra_count = int(cf.CFArrayGetCount(children))
        cf.CFRelease(children)
    cf.CFRelease(extra)

win_count = 0
wins = ctypes.c_void_p()
key_wins = cfstr("AXWindows")
err_wins = app_svc.AXUIElementCopyAttributeValue(app, key_wins, ctypes.byref(wins))
cf.CFRelease(key_wins)
if err_wins == 0 and wins.value:
    win_count = int(cf.CFArrayGetCount(wins))
    cf.CFRelease(wins)

cf.CFRelease(app)
print(json.dumps({"trusted": True, "extraMenuBarItemCount": extra_count, "axWindowCount": win_count}))
`
  const res = exec('/usr/bin/python3', ['-c', py, String(pid)], {
    env: buildIsolatedAppEnv(process.env),
    timeoutMs: 4000,
  })
  if (res.error || res.status !== 0) {
    return { trusted: false, extraMenuBarItemCount: null, axWindowCount: null, error: res.stderr.trim() || res.error?.message || null }
  }
  try {
    return JSON.parse(res.stdout.trim())
  } catch (error) {
    return { trusted: false, extraMenuBarItemCount: null, axWindowCount: null, error: error.message }
  }
}

function enclosingAppBundleFromExecutable(execPath) {
  if (typeof execPath !== 'string' || !execPath.trim()) return null
  const match = execPath.trim().match(/^(.*\.app)\/Contents\/MacOS\/[^/]+$/)
  return match ? match[1] : null
}

function activationPolicyToApplicationType(policy) {
  if (policy === 0) return 'Foreground'
  if (policy === 1) return 'UIElement'
  if (policy === 2) return 'BackgroundOnly'
  return null
}

function parseJxaJsonOutput(stdout, stderr) {
  const candidates = []
  const out = String(stdout ?? '').trim()
  const err = String(stderr ?? '').trim()
  if (out) candidates.push(out)
  if (err) candidates.push(err)

  for (const text of candidates) {
    try {
      return { ok: true, value: JSON.parse(text), error: null }
    } catch {
      // Fall through to line-by-line scan in case macOS frameworks emitted warning lines to stderr.
    }
  }

  for (const text of candidates) {
    const lines = text.split(/\r?\n/).map(line => line.trim()).filter(Boolean)
    for (let i = lines.length - 1; i >= 0; i -= 1) {
      const line = lines[i]
      if (!line.startsWith('{') && !line.startsWith('[')) continue
      try {
        return { ok: true, value: JSON.parse(line), error: null }
      } catch {
        // Keep scanning upward for the JSON payload line.
      }
    }
  }

  const rawSample = (err || out || '').slice(0, 200)
  return {
    ok: false,
    value: null,
    error: rawSample ? `Failed to parse CGWindowList output: ${rawSample}` : 'Empty CGWindowList output',
  }
}

export async function inspectLiveAppUI({ pid, appPath, exec }) {
  const cleanEnv = buildIsolatedAppEnv(process.env)
  const lsRes = exec('/usr/bin/lsappinfo', ['info', '-only', 'pid,bundlepath,name,ApplicationType', '-app', String(pid)], {
    env: cleanEnv,
    timeoutMs: 4000,
  })
  const lsOutput = `${lsRes.stdout}\n${lsRes.stderr}`.trim()
  const bundleMatch = lsOutput.match(/bundle path\s*=\s*"([^"]+)"/)
  const appTypeMatch = lsOutput.match(/type\s*=\s*"([^"]+)"/)
  const lsBundlePath = bundleMatch ? await safeRealpath(bundleMatch[1]) : null
  const lsApplicationType = appTypeMatch ? appTypeMatch[1] : null
  const normalizedExpectedApp = await safeRealpath(appPath)

  const jxa = `
ObjC.import("AppKit");
ObjC.import("CoreGraphics");
ObjC.import("Foundation");
const targetPid = ${Number(pid)};
const ref = $.CGWindowListCopyWindowInfo($.kCGWindowListOptionAll, 0);
const windows = ObjC.deepUnwrap(ObjC.castRefToObject(ref)) || [];
const owned = windows.filter(w => Number(w.kCGWindowOwnerPID) === targetPid).map(w => ({
  layer: Number(w.kCGWindowLayer),
  name: w.kCGWindowName || "",
  onscreen: Boolean(w.kCGWindowIsOnscreen),
  width: Number(w.kCGWindowBounds && w.kCGWindowBounds.Width || 0),
  height: Number(w.kCGWindowBounds && w.kCGWindowBounds.Height || 0),
}));
const runningApp = $.NSRunningApplication.runningApplicationWithProcessIdentifier(targetPid);
const appInfo = (runningApp && !runningApp.isNil()) ? {
  bundlePath: (runningApp.bundleURL && !runningApp.bundleURL.isNil()) ? ObjC.unwrap(runningApp.bundleURL.path) : null,
  executablePath: (runningApp.executableURL && !runningApp.executableURL.isNil()) ? ObjC.unwrap(runningApp.executableURL.path) : null,
  activationPolicy: Number(runningApp.activationPolicy),
} : null;
console.log(JSON.stringify({ windows: owned, app: appInfo }));
`
  const cgRes = exec('/usr/bin/osascript', ['-l', 'JavaScript', '-e', jxa], {
    env: cleanEnv,
    timeoutMs: 5000,
  })

  let ownedWindows = []
  let jxaApp = null
  let cgError = null
  const cgText = (cgRes.stderr || cgRes.stdout || '').trim()
  if (cgRes.error || cgRes.status !== 0) {
    cgError = cgRes.error?.message || cgText || `osascript exit ${cgRes.status}`
  } else {
    const parsedRes = parseJxaJsonOutput(cgRes.stdout, cgRes.stderr)
    if (!parsedRes.ok) {
      cgError = parsedRes.error
    } else if (Array.isArray(parsedRes.value)) {
      ownedWindows = parsedRes.value
    } else if (parsedRes.value && typeof parsedRes.value === 'object' && Array.isArray(parsedRes.value.windows)) {
      ownedWindows = parsedRes.value.windows
      jxaApp = parsedRes.value.app && typeof parsedRes.value.app === 'object' ? parsedRes.value.app : null
    } else {
      cgError = 'Unexpected CGWindowList output shape'
    }
  }

  let registeredBundlePath = lsBundlePath
  let bundleSource = lsBundlePath ? 'lsappinfo' : null
  if (registeredBundlePath === null && jxaApp) {
    const rawNsBundle = jxaApp.bundlePath || enclosingAppBundleFromExecutable(jxaApp.executablePath)
    if (rawNsBundle) {
      registeredBundlePath = await safeRealpath(rawNsBundle)
      bundleSource = 'NSRunningApplication'
    }
  }
  if (registeredBundlePath === null) {
    const osExecPath = getProcessExecutablePath(pid, exec)
    const rawOsBundle = enclosingAppBundleFromExecutable(osExecPath)
    if (rawOsBundle) {
      registeredBundlePath = await safeRealpath(rawOsBundle)
      bundleSource = 'proc_pidpath'
    }
  }

  const applicationType = lsApplicationType ?? activationPolicyToApplicationType(jxaApp?.activationPolicy)

  const ax = probeAccessibilityUI(pid, exec)
  const hasCGStatusWindow = ownedWindows.some(w => w.layer === 25 && w.width > 0 && w.height > 0)
  const hasMenuBarStatusItem = ax.trusted
    ? (ax.extraMenuBarItemCount ?? 0) > 0 || hasCGStatusWindow
    : hasCGStatusWindow || applicationType === 'UIElement'
  const hasCGDashboardWindow = ownedWindows.some(w => w.layer === 0 && w.width >= 100 && w.height >= 100)
  const hasDashboardWindow = ax.trusted
    ? hasCGDashboardWindow && (ax.axWindowCount ?? 0) > 0
    : hasCGDashboardWindow
  const bundleMatches = registeredBundlePath !== null && registeredBundlePath === normalizedExpectedApp

  const ok = !cgError && bundleMatches && hasMenuBarStatusItem && hasDashboardWindow
  let reason = null
  if (!ok) {
    const issues = []
    if (!bundleMatches) issues.push(`LaunchServices bundlepath=${registeredBundlePath} does not match ${normalizedExpectedApp}`)
    if (cgError) issues.push(`CGWindowList probe failed: ${cgError}`)
    if (!hasMenuBarStatusItem) {
      issues.push(
        ax.trusted
          ? `menu bar status item not observed (AXExtrasMenuBar items=${ax.extraMenuBarItemCount})`
          : `menu bar status item not observed (ApplicationType=${applicationType})`,
      )
    }
    if (!hasDashboardWindow) {
      issues.push(
        ax.trusted
          ? `dashboard window not operable (CGWindow=${hasCGDashboardWindow}, AXWindows=${ax.axWindowCount})`
          : 'dashboard window (layer 0) not observed',
      )
    }
    reason = issues.join('; ')
  }

  return {
    ok,
    pid,
    registeredBundlePath,
    bundleSource,
    applicationType,
    axTrusted: ax.trusted,
    extraMenuBarItemCount: ax.extraMenuBarItemCount,
    axWindowCount: ax.axWindowCount,
    hasMenuBarStatusItem,
    hasDashboardWindow,
    windowCount: ownedWindows.length,
    windows: ownedWindows,
    reason,
  }
}

async function probeMonitorSocket(socketPath) {
  const bytes = Buffer.byteLength(socketPath, 'utf8')
  if (bytes >= 104) {
    return { ok: false, reason: `Socket path length ${bytes} bytes exceeds macOS 104-byte limit` }
  }
  let sockStat
  try {
    sockStat = await lstat(socketPath)
  } catch (error) {
    return { ok: false, reason: `Socket file does not exist: ${error.message}` }
  }
  if (!sockStat.isSocket()) {
    return { ok: false, reason: `Path is not a Unix domain socket: ${socketPath}` }
  }
  const sockMode = sockStat.mode & 0o777
  if (sockMode !== 0o600) {
    return { ok: false, reason: `Socket mode expected 0600, got 0${sockMode.toString(8)}` }
  }
  const parentDir = dirname(socketPath)
  const parentStat = await lstat(parentDir)
  const parentMode = parentStat.mode & 0o777
  if (!parentStat.isDirectory() || parentStat.uid !== process.getuid() || parentMode !== 0o700) {
    return {
      ok: false,
      reason: `Socket parent directory must be 0700 owned by uid ${process.getuid()} (got mode 0${parentMode.toString(8)}, uid ${parentStat.uid})`,
    }
  }

  const adapterId = `release-verify-${randomUUID().slice(0, 8)}`
  const now = Date.now()
  const hello = JSON.stringify({
    v: 1,
    source: { adapter_id: adapterId, source_kind: 'hook', harness: 'claude' },
    type: 'adapter.hello',
    ts: now,
    payload: {},
  })
  const bye = JSON.stringify({
    v: 1,
    source: { adapter_id: adapterId, source_kind: 'hook', harness: 'claude' },
    type: 'adapter.bye',
    ts: now + 1,
    payload: {},
  })

  let socket
  try {
    socket = createConnection(socketPath)
    await once(socket, 'connect', { signal: AbortSignal.timeout(1500) })
    socket.end(`${hello}\n${bye}\n`)
    await once(socket, 'finish', { signal: AbortSignal.timeout(1500) })
    return { ok: true, socketMode: `0${sockMode.toString(8)}`, parentMode: `0${parentMode.toString(8)}`, byteLength: bytes }
  } catch (error) {
    return { ok: false, reason: `Failed Unix socket handshake on ${socketPath}: ${error.message}` }
  } finally {
    socket?.destroy()
  }
}

async function snapshotFileMetadata(paths) {
  const map = new Map()
  for (const p of paths) {
    try {
      const st = await lstat(p)
      map.set(p, {
        exists: true,
        ino: st.ino,
        size: st.size,
        mtimeMs: st.mtimeMs,
      })
    } catch {
      map.set(p, { exists: false, ino: null, size: null, mtimeMs: null })
    }
  }
  return map
}

async function detectMutatedPaths(beforeMap) {
  const mutated = []
  for (const [p, before] of beforeMap.entries()) {
    let after
    try {
      const st = await lstat(p)
      after = { exists: true, ino: st.ino, size: st.size, mtimeMs: st.mtimeMs }
    } catch {
      after = { exists: false, ino: null, size: null, mtimeMs: null }
    }
    if (
      before.exists !== after.exists ||
      before.ino !== after.ino ||
      before.size !== after.size ||
      before.mtimeMs !== after.mtimeMs
    ) {
      mutated.push({ path: p, before, after })
    }
  }
  return mutated
}

async function findEscapingSymlinks(rootDir, allowedRoot) {
  const resolvedAllowedRoot = await realpath(allowedRoot)
  const escaping = []

  async function walk(dir) {
    let entries
    try {
      entries = await readdir(dir, { withFileTypes: true })
    } catch {
      return
    }
    for (const entry of entries) {
      const fullPath = join(dir, entry.name)
      let st
      try {
        st = await lstat(fullPath)
      } catch {
        continue
      }
      if (st.isSymbolicLink()) {
        try {
          const target = await realpath(fullPath)
          const rel = relative(resolvedAllowedRoot, target)
          if (
            rel.startsWith('..') ||
            (rel === '' && target !== resolvedAllowedRoot) ||
            (target.startsWith('/') && !target.startsWith(resolvedAllowedRoot + '/') && target !== resolvedAllowedRoot)
          ) {
            escaping.push({ link: relative(allowedRoot, fullPath), target })
          }
        } catch {
          escaping.push({ link: relative(allowedRoot, fullPath), target: '<dangling>' })
        }
      } else if (st.isDirectory()) {
        await walk(fullPath)
      }
    }
  }

  await walk(rootDir)
  return escaping
}

async function scanForbiddenBundleFiles(contentsDir, appPath) {
  const matches = []
  async function walk(dir) {
    let entries
    try {
      entries = await readdir(dir, { withFileTypes: true })
    } catch {
      return
    }
    for (const entry of entries) {
      if (entry.name === 'node_modules') continue
      const full = join(dir, entry.name)
      const rel = relative(appPath, full)
      if (FORBIDDEN_BUNDLE_NAME_RE.test(entry.name)) {
        matches.push(rel)
      }
      if (entry.isDirectory()) {
        await walk(full)
      }
    }
  }
  await walk(contentsDir)
  return matches.sort()
}

async function readInstanceJsonIfReady(instancePath) {
  try {
    const raw = await readFile(instancePath, 'utf8')
    const parsed = JSON.parse(raw)
    if (parsed && typeof parsed === 'object' && Number.isInteger(parsed.pid) && parsed.pid > 0) {
      return parsed
    }
  } catch {
    // Still being written or absent.
  }
  return null
}

async function waitForChildExit(child, exitState, timeoutMs) {
  if (exitState.exited) return true
  const deadline = Date.now() + timeoutMs
  while (!exitState.exited && Date.now() < deadline) {
    await delay(50)
  }
  return exitState.exited
}

async function forceReapProcess(pid) {
  if (!Number.isInteger(pid) || pid <= 0 || !isProcessAlive(pid)) return
  try {
    process.kill(pid, 'SIGTERM')
  } catch {
    return
  }
  const deadline = Date.now() + 1200
  while (Date.now() < deadline && isProcessAlive(pid)) {
    await delay(40)
  }
  if (isProcessAlive(pid)) {
    try {
      process.kill(pid, 'SIGKILL')
    } catch {
      // Ignore if already gone.
    }
    const killDeadline = Date.now() + 500
    while (Date.now() < killDeadline && isProcessAlive(pid)) {
      await delay(30)
    }
  }
}

export async function verifyReleasePackage(options = {}, deps = {}) {
  const exec = deps.exec ?? defaultExec
  const inspectUI = deps.inspectUI ?? inspectLiveAppUI
  const startedAt = new Date().toISOString()
  const resolvedZipPath = options.zipPath ? resolve(String(options.zipPath)) : null
  const zipFilename = resolvedZipPath ? basename(resolvedZipPath) : null
  const expectedVersion = normalizeVersion(options.expectedVersion)
  const expectedBuild = options.expectedBuild !== undefined && options.expectedBuild !== null
    ? String(options.expectedBuild).trim() || null
    : null
  const expectedBundleId = options.expectedBundleId || 'org.agentdeck.t3control'
  const expectedNodeVersion = options.expectedNodeVersion || process.version
  const source = options.source ? String(options.source).trim() : (resolvedZipPath ? `local-file:${resolvedZipPath}` : null)
  const keepTemp = Boolean(options.keepTemp)
  const skipRuntime = Boolean(options.skipRuntime)
  const timeoutMs = Number.isFinite(options.timeoutMs) && options.timeoutMs > 0 ? options.timeoutMs : 15000
  const shutdownTimeoutMs = Number.isFinite(options.shutdownTimeoutMs) && options.shutdownTimeoutMs > 0 ? options.shutdownTimeoutMs : 8000

  const defaultPersonalGuards = [
    join(homedir(), 'Library/Application Support/AgentDeck/preferences.json'),
  ]
  const personalPathsToGuard = Array.isArray(options.personalPathsToGuard)
    ? options.personalPathsToGuard
    : defaultPersonalGuards

  const candidate = {
    commit: options.commit ? String(options.commit).trim() : null,
    source,
    expectedSource: options.expectedSource ? String(options.expectedSource).trim() : null,
    zipPath: resolvedZipPath,
    zipFilename,
    zipSizeBytes: null,
    zipSha256: null,
    expectedSha256: options.expectedSha256 ? String(options.expectedSha256).trim().toLowerCase() : null,
    expectedVersion,
    expectedBuild,
    expectedBundleId,
    actualVersion: null,
    actualBuild: null,
    actualBundleId: null,
    runnerNodeVersion: normalizeVersion(expectedNodeVersion),
    bundledNodeVersion: null,
  }

  const steps = []
  let workDir = null
  let appChild = null
  let appExitState = { exited: false, code: null, signal: null }
  let trackedMonitorChildPid = null
  let trackedSocketPath = null
  let trackedTempDirs = []

  const finalize = (failedStep = null) => ({
    schemaVersion: 1,
    ok: failedStep === null,
    startedAt,
    finishedAt: new Date().toISOString(),
    failedStep,
    candidate,
    workDir: keepTemp ? workDir : null,
    steps,
  })

  try {
    // Step 1: source_and_sha256
    {
      const stepStart = Date.now()
      if (!resolvedZipPath) {
        steps.push(makeStepResult({
          id: 'source_and_sha256',
          status: 'failed',
          startedAt: stepStart,
          expected: { zipPath: 'existing .zip file path' },
          actual: { zipPath: null },
          message: 'Missing required candidate ZIP path.',
          diagnostics: { hint: 'Pass --zip <path-to-signed-release.zip>' },
        }))
        return finalize('source_and_sha256')
      }

      let zipStat
      try {
        zipStat = await stat(resolvedZipPath)
        if (!zipStat.isFile()) {
          throw new Error('Path exists but is not a regular file')
        }
      } catch (error) {
        steps.push(makeStepResult({
          id: 'source_and_sha256',
          status: 'failed',
          startedAt: stepStart,
          expected: { zipPath: resolvedZipPath, isFile: true },
          actual: { exists: false, error: error.message },
          message: `Candidate ZIP is unreadable: ${error.message}`,
          diagnostics: { zipPath: resolvedZipPath },
        }))
        return finalize('source_and_sha256')
      }

      candidate.zipSizeBytes = zipStat.size
      candidate.zipSha256 = await computeFileSha256(resolvedZipPath)

      let shaFromFile = null
      if (options.sha256File) {
        const shaFilePath = resolve(String(options.sha256File))
        try {
          const content = await readFile(shaFilePath, 'utf8')
          shaFromFile = parseSha256SumsFile(content, zipFilename)
          if (!shaFromFile) {
            steps.push(makeStepResult({
              id: 'source_and_sha256',
              status: 'failed',
              startedAt: stepStart,
              expected: { sha256File: shaFilePath, entryFor: zipFilename },
              actual: { parsedSha256: null },
              message: `SHA256SUMS file does not contain a valid SHA-256 entry for ${zipFilename}.`,
              diagnostics: { sha256File: shaFilePath },
            }))
            return finalize('source_and_sha256')
          }
        } catch (error) {
          steps.push(makeStepResult({
            id: 'source_and_sha256',
            status: 'failed',
            startedAt: stepStart,
            expected: { sha256File: shaFilePath, readable: true },
            actual: { error: error.message },
            message: `Failed to read SHA256SUMS file: ${error.message}`,
            diagnostics: { sha256File: shaFilePath },
          }))
          return finalize('source_and_sha256')
        }
      }

      if (candidate.expectedSha256 && shaFromFile && candidate.expectedSha256 !== shaFromFile) {
        steps.push(makeStepResult({
          id: 'source_and_sha256',
          status: 'failed',
          startedAt: stepStart,
          expected: { expectedSha256: candidate.expectedSha256, sha256File: shaFromFile },
          actual: { zipSha256: candidate.zipSha256 },
          message: 'Expected SHA-256 argument disagrees with SHA256SUMS file.',
          diagnostics: { sha256File: options.sha256File },
        }))
        return finalize('source_and_sha256')
      }

      const effectiveExpectedSha = candidate.expectedSha256 || shaFromFile
      candidate.expectedSha256 = effectiveExpectedSha

      if (effectiveExpectedSha && !/^[0-9a-f]{64}$/.test(effectiveExpectedSha)) {
        steps.push(makeStepResult({
          id: 'source_and_sha256',
          status: 'failed',
          startedAt: stepStart,
          expected: { zipSha256: '64-character lowercase hex SHA-256' },
          actual: { expectedSha256: effectiveExpectedSha },
          message: `Invalid expected SHA-256 format: ${effectiveExpectedSha}`,
        }))
        return finalize('source_and_sha256')
      }

      if (candidate.expectedSource && candidate.source !== candidate.expectedSource) {
        steps.push(makeStepResult({
          id: 'source_and_sha256',
          status: 'failed',
          startedAt: stepStart,
          expected: { source: candidate.expectedSource },
          actual: { source: candidate.source },
          message: `Candidate source mismatch: expected "${candidate.expectedSource}", got "${candidate.source}".`,
          diagnostics: { zipPath: resolvedZipPath },
        }))
        return finalize('source_and_sha256')
      }

      if (effectiveExpectedSha && candidate.zipSha256 !== effectiveExpectedSha) {
        steps.push(makeStepResult({
          id: 'source_and_sha256',
          status: 'failed',
          startedAt: stepStart,
          expected: { zipSha256: effectiveExpectedSha },
          actual: { zipSha256: candidate.zipSha256 },
          message: `Candidate ZIP SHA-256 mismatch: expected ${effectiveExpectedSha}, got ${candidate.zipSha256}.`,
          diagnostics: { zipPath: resolvedZipPath, zipSizeBytes: candidate.zipSizeBytes },
        }))
        return finalize('source_and_sha256')
      }

      steps.push(makeStepResult({
        id: 'source_and_sha256',
        status: 'passed',
        startedAt: stepStart,
        expected: {
          source: candidate.expectedSource ?? candidate.source,
          zipSha256: effectiveExpectedSha ?? candidate.zipSha256,
        },
        actual: {
          source: candidate.source,
          zipSha256: candidate.zipSha256,
          zipSizeBytes: candidate.zipSizeBytes,
        },
        message: 'Candidate ZIP metadata, source, and SHA-256 verified.',
      }))
    }

    // Step 2: extract_zip
    workDir = await mkdtemp(join(tmpdir(), 'agentdeck-release-verify-'))
    const extractDir = join(workDir, 'extracted')
    let appPath = null
    {
      const stepStart = Date.now()
      const res = exec('/usr/bin/ditto', ['-x', '-k', resolvedZipPath, extractDir], {
        cwd: workDir,
        env: buildIsolatedAppEnv(process.env),
      })
      if (res.error || res.status !== 0) {
        steps.push(makeStepResult({
          id: 'extract_zip',
          status: 'failed',
          startedAt: stepStart,
          expected: { extracted: true, appBundle: 'AgentDeck.app' },
          actual: { exitCode: res.status, error: res.error?.message ?? null },
          message: `Failed to extract candidate ZIP with ditto: ${(res.stderr || res.error?.message || '').trim()}`,
          diagnostics: { zipPath: resolvedZipPath, stderr: res.stderr.trim() },
        }))
        return finalize('extract_zip')
      }

      const entries = await readdir(extractDir, { withFileTypes: true })
      const appBundles = entries
        .filter(e => e.isDirectory() && e.name.endsWith('.app'))
        .map(e => e.name)
        .sort()

      if (appBundles.length !== 1 || appBundles[0] !== 'AgentDeck.app') {
        steps.push(makeStepResult({
          id: 'extract_zip',
          status: 'failed',
          startedAt: stepStart,
          expected: { appBundles: ['AgentDeck.app'] },
          actual: { appBundles },
          message: `Extracted archive must contain exactly one top-level AgentDeck.app bundle (found: ${appBundles.join(', ') || 'none'}).`,
          diagnostics: { topLevelEntries: entries.map(e => e.name) },
        }))
        return finalize('extract_zip')
      }

      appPath = await realpath(join(extractDir, 'AgentDeck.app'))
      steps.push(makeStepResult({
        id: 'extract_zip',
        status: 'passed',
        startedAt: stepStart,
        expected: { appBundle: 'AgentDeck.app' },
        actual: { appPath },
        message: 'Extracted candidate ZIP into isolated temporary directory.',
      }))
    }

    // Step 3: verify_codesign
    {
      const stepStart = Date.now()
      const verifyRes = exec('/usr/bin/codesign', ['--verify', '--deep', '--strict', '--verbose=2', appPath], {
        cwd: workDir,
        env: buildIsolatedAppEnv(process.env),
      })
      const infoRes = exec('/usr/bin/codesign', ['-dv', '--verbose=4', appPath], {
        cwd: workDir,
        env: buildIsolatedAppEnv(process.env),
      })
      const signatureSummary = (infoRes.stderr || infoRes.stdout || '').trim()

      if (verifyRes.error || verifyRes.status !== 0) {
        steps.push(makeStepResult({
          id: 'verify_codesign',
          status: 'failed',
          startedAt: stepStart,
          expected: { codesignValid: true },
          actual: { codesignValid: false, exitCode: verifyRes.status },
          message: `Code signature verification failed: ${(verifyRes.stderr || verifyRes.error?.message || '').trim()}`,
          diagnostics: {
            appPath,
            verifyOutput: (verifyRes.stderr || verifyRes.stdout || '').trim(),
            signatureInfo: signatureSummary,
          },
        }))
        return finalize('verify_codesign')
      }

      steps.push(makeStepResult({
        id: 'verify_codesign',
        status: 'passed',
        startedAt: stepStart,
        expected: { codesignValid: true },
        actual: { codesignValid: true },
        message: 'Code signature passed deep strict verification.',
        diagnostics: { signatureInfo: signatureSummary },
      }))
    }

    // Step 4: verify_info_plist
    {
      const stepStart = Date.now()
      const plistPath = join(appPath, 'Contents/Info.plist')
      const plistRes = exec('/usr/bin/plutil', ['-convert', 'json', '-o', '-', plistPath], {
        cwd: workDir,
        env: buildIsolatedAppEnv(process.env),
      })
      if (plistRes.error || plistRes.status !== 0) {
        steps.push(makeStepResult({
          id: 'verify_info_plist',
          status: 'failed',
          startedAt: stepStart,
          expected: { plistPath, validPlist: true },
          actual: { validPlist: false, exitCode: plistRes.status },
          message: `Failed to parse Contents/Info.plist: ${(plistRes.stderr || plistRes.error?.message || '').trim()}`,
          diagnostics: { plistPath },
        }))
        return finalize('verify_info_plist')
      }

      let plist
      try {
        plist = JSON.parse(plistRes.stdout)
      } catch (error) {
        steps.push(makeStepResult({
          id: 'verify_info_plist',
          status: 'failed',
          startedAt: stepStart,
          expected: { validPlistJson: true },
          actual: { error: error.message },
          message: `Failed to decode Info.plist JSON: ${error.message}`,
          diagnostics: { plistPath },
        }))
        return finalize('verify_info_plist')
      }

      const actualBundleId = typeof plist.CFBundleIdentifier === 'string' ? plist.CFBundleIdentifier.trim() : null
      const actualVersion = normalizeVersion(plist.CFBundleShortVersionString)
      const actualBuild = plist.CFBundleVersion !== undefined && plist.CFBundleVersion !== null
        ? String(plist.CFBundleVersion).trim() || null
        : null
      const actualExecutable = typeof plist.CFBundleExecutable === 'string' ? plist.CFBundleExecutable.trim() : null

      candidate.actualBundleId = actualBundleId
      candidate.actualVersion = actualVersion
      candidate.actualBuild = actualBuild

      const mismatches = []
      if (actualBundleId !== expectedBundleId) {
        mismatches.push(`CFBundleIdentifier expected "${expectedBundleId}", got "${actualBundleId}"`)
      }
      if (actualExecutable !== 'AgentDeck') {
        mismatches.push(`CFBundleExecutable expected "AgentDeck", got "${actualExecutable}"`)
      }
      if (!actualVersion) {
        mismatches.push('CFBundleShortVersionString is missing or empty')
      } else if (expectedVersion && actualVersion !== expectedVersion) {
        mismatches.push(`CFBundleShortVersionString expected "${expectedVersion}", got "${actualVersion}"`)
      }
      if (!actualBuild) {
        mismatches.push('CFBundleVersion is missing or empty')
      } else if (expectedBuild && actualBuild !== expectedBuild) {
        mismatches.push(`CFBundleVersion expected "${expectedBuild}", got "${actualBuild}"`)
      }

      if (mismatches.length > 0) {
        steps.push(makeStepResult({
          id: 'verify_info_plist',
          status: 'failed',
          startedAt: stepStart,
          expected: {
            bundleId: expectedBundleId,
            executable: 'AgentDeck',
            version: expectedVersion ?? '(non-empty)',
            build: expectedBuild ?? '(non-empty)',
          },
          actual: {
            bundleId: actualBundleId,
            executable: actualExecutable,
            version: actualVersion,
            build: actualBuild,
          },
          message: `Info.plist metadata mismatch: ${mismatches.join('; ')}.`,
          diagnostics: { plistPath },
        }))
        return finalize('verify_info_plist')
      }

      steps.push(makeStepResult({
        id: 'verify_info_plist',
        status: 'passed',
        startedAt: stepStart,
        expected: {
          bundleId: expectedBundleId,
          version: expectedVersion ?? actualVersion,
          build: expectedBuild ?? actualBuild,
        },
        actual: {
          bundleId: actualBundleId,
          executable: actualExecutable,
          version: actualVersion,
          build: actualBuild,
        },
        message: `Info.plist verified (${actualBundleId} v${actualVersion} build ${actualBuild}).`,
      }))
    }

    // Step 5: verify_bundle_resources
    const appExecutable = await safeRealpath(join(appPath, 'Contents/MacOS/AgentDeck'))
    const bundledNodePath = await safeRealpath(join(appPath, 'Contents/Resources/agent-monitor/runtime/bin/node'))
    {
      const stepStart = Date.now()
      const missing = []
      const nonExecutable = []

      if (!(await isExecutableFile(appExecutable))) {
        missing.push('Contents/MacOS/AgentDeck')
      }

      const icnsPath = join(appPath, 'Contents/Resources/AgentDeck.icns')
      try {
        const icnsStat = await stat(icnsPath)
        if (!icnsStat.isFile() || icnsStat.size === 0) {
          missing.push('Contents/Resources/AgentDeck.icns')
        }
      } catch {
        missing.push('Contents/Resources/AgentDeck.icns')
      }

      const monitorRoot = join(appPath, 'Contents/Resources/agent-monitor')
      for (const rel of REQUIRED_MONITOR_FILES) {
        const full = join(monitorRoot, rel)
        try {
          const st = await stat(full)
          if (!st.isFile()) {
            missing.push(`Contents/Resources/agent-monitor/${rel}`)
          }
        } catch {
          missing.push(`Contents/Resources/agent-monitor/${rel}`)
        }
      }

      try {
        const st = await stat(bundledNodePath)
        if (!st.isFile()) {
          missing.push('Contents/Resources/agent-monitor/runtime/bin/node')
        }
      } catch {
        missing.push('Contents/Resources/agent-monitor/runtime/bin/node')
      }

      for (const rel of REQUIRED_EXECUTABLE_MONITOR_FILES) {
        const full = join(monitorRoot, rel)
        const displayRel = `Contents/Resources/agent-monitor/${rel}`
        if (missing.includes(displayRel)) continue
        if (!(await isExecutableFile(full))) {
          nonExecutable.push(displayRel)
        }
      }

      const escapingSymlinks = await findEscapingSymlinks(join(appPath, 'Contents'), appPath)

      if (missing.length > 0 || nonExecutable.length > 0 || escapingSymlinks.length > 0) {
        const parts = []
        if (missing.length > 0) parts.push(`missing ${missing.length} required resource(s): ${missing.join(', ')}`)
        if (nonExecutable.length > 0) parts.push(`not executable: ${nonExecutable.join(', ')}`)
        if (escapingSymlinks.length > 0) {
          parts.push(`symlink(s) escaping app bundle: ${escapingSymlinks.map(s => `${s.link} -> ${s.target}`).join(', ')}`)
        }
        steps.push(makeStepResult({
          id: 'verify_bundle_resources',
          status: 'failed',
          startedAt: stepStart,
          expected: {
            missing: [],
            nonExecutable: [],
            escapingSymlinks: [],
          },
          actual: {
            missing,
            nonExecutable,
            escapingSymlinks,
          },
          message: `Bundle resource verification failed: ${parts.join('; ')}.`,
          diagnostics: { appPath },
        }))
        return finalize('verify_bundle_resources')
      }

      steps.push(makeStepResult({
        id: 'verify_bundle_resources',
        status: 'passed',
        startedAt: stepStart,
        expected: { requiredMonitorFileCount: REQUIRED_MONITOR_FILES.length, escapingSymlinks: 0 },
        actual: { verifiedMonitorFileCount: REQUIRED_MONITOR_FILES.length, escapingSymlinks: 0 },
        message: 'All required app, icon, agent-monitor, schema, and bundled Node resources are present inside the bundle.',
      }))
    }

    // Step 6: verify_bundled_node
    {
      const stepStart = Date.now()
      const cleanEnv = buildIsolatedAppEnv(process.env)

      const otoolRes = exec('/usr/bin/otool', ['-L', bundledNodePath], { cwd: workDir, env: cleanEnv })
      if (otoolRes.error || otoolRes.status !== 0) {
        steps.push(makeStepResult({
          id: 'verify_bundled_node',
          status: 'failed',
          startedAt: stepStart,
          expected: { otoolSucceeded: true },
          actual: { exitCode: otoolRes.status, error: otoolRes.error?.message ?? null },
          message: `Failed to inspect bundled Node dynamic libraries with otool -L: ${(otoolRes.stderr || otoolRes.error?.message || '').trim()}`,
          diagnostics: { bundledNodePath },
        }))
        return finalize('verify_bundled_node')
      }

      const linkedDylibs = parseOtoolDylibs(otoolRes.stdout)
      const disallowedDylibs = linkedDylibs.filter(
        d => !d.startsWith('/System/Library/') && !d.startsWith('/usr/lib/'),
      )

      const verRes = exec(bundledNodePath, ['--version'], {
        cwd: workDir,
        env: cleanEnv,
        timeoutMs: 5000,
      })
      if (verRes.error || verRes.status !== 0) {
        steps.push(makeStepResult({
          id: 'verify_bundled_node',
          status: 'failed',
          startedAt: stepStart,
          expected: { executable: true, exitCode: 0 },
          actual: { exitCode: verRes.status, error: verRes.error?.message ?? null },
          message: `Bundled Node failed to report --version: ${(verRes.stderr || verRes.error?.message || '').trim()}`,
          diagnostics: { bundledNodePath },
        }))
        return finalize('verify_bundled_node')
      }

      const rawBundledVersion = verRes.stdout.trim()
      const parsedBundled = parseSemver(rawBundledVersion)
      const parsedExpected = parseSemver(expectedNodeVersion)
      candidate.bundledNodeVersion = parsedBundled?.normalized ?? rawBundledVersion
      candidate.runnerNodeVersion = parsedExpected?.normalized ?? normalizeVersion(expectedNodeVersion)

      const nodeSigRes = exec('/usr/bin/codesign', ['--verify', '--strict', bundledNodePath], {
        cwd: workDir,
        env: cleanEnv,
      })

      const problems = []
      if (!parsedBundled) {
        problems.push(`unrecognized Node version string "${rawBundledVersion}"`)
      } else {
        if (!isMinimumNodeVersion(parsedBundled)) {
          problems.push(`bundled Node ${parsedBundled.normalized} is below required minimum 22.5.0`)
        }
        if (parsedExpected && parsedBundled.normalized !== parsedExpected.normalized) {
          problems.push(`bundled Node ${parsedBundled.normalized} mismatches release test runner Node ${parsedExpected.normalized}`)
        }
      }
      if (disallowedDylibs.length > 0) {
        problems.push(`links non-system dylibs: ${disallowedDylibs.join(', ')}`)
      }
      if (nodeSigRes.error || nodeSigRes.status !== 0) {
        problems.push(`bundled Node signature invalid: ${(nodeSigRes.stderr || nodeSigRes.error?.message || '').trim()}`)
      }

      if (problems.length > 0) {
        steps.push(makeStepResult({
          id: 'verify_bundled_node',
          status: 'failed',
          startedAt: stepStart,
          expected: {
            nodeVersion: parsedExpected?.normalized ?? normalizeVersion(expectedNodeVersion),
            minimumNodeVersion: '22.5.0',
            disallowedDylibs: [],
            signatureValid: true,
          },
          actual: {
            nodeVersion: parsedBundled?.normalized ?? rawBundledVersion,
            linkedDylibs,
            disallowedDylibs,
            signatureValid: !nodeSigRes.error && nodeSigRes.status === 0,
          },
          message: `Bundled Node verification failed: ${problems.join('; ')}.`,
          diagnostics: { bundledNodePath, rawBundledVersion },
        }))
        return finalize('verify_bundled_node')
      }

      steps.push(makeStepResult({
        id: 'verify_bundled_node',
        status: 'passed',
        startedAt: stepStart,
        expected: {
          nodeVersion: parsedExpected?.normalized ?? parsedBundled.normalized,
          minimumNodeVersion: '22.5.0',
          disallowedDylibs: [],
        },
        actual: {
          nodeVersion: parsedBundled.normalized,
          linkedDylibs,
          disallowedDylibs: [],
        },
        message: `Bundled Node v${parsedBundled.normalized} verified (>= 22.5.0, system dylibs only, matches test runner).`,
      }))
    }

    // Step 7: verify_no_test_hooks
    {
      const stepStart = Date.now()
      const cleanEnv = buildIsolatedAppEnv(process.env)

      const acceptedFlags = []
      const flagProbes = []
      for (const flag of FORBIDDEN_TEST_FLAGS) {
        const probeRes = exec(appExecutable, [flag], {
          cwd: workDir,
          env: cleanEnv,
          timeoutMs: 4000,
        })
        const rejected = !probeRes.error && probeRes.status !== null && probeRes.status !== 0
        flagProbes.push({
          flag,
          status: probeRes.status,
          signal: probeRes.signal,
          error: probeRes.error?.code ?? probeRes.error?.message ?? null,
          rejected,
        })
        if (!rejected) {
          acceptedFlags.push(flag)
        }
      }

      const stringsRes = exec('/usr/bin/strings', ['-', appExecutable], {
        cwd: workDir,
        env: cleanEnv,
        timeoutMs: 15000,
      })
      if (stringsRes.error || stringsRes.status !== 0) {
        steps.push(makeStepResult({
          id: 'verify_no_test_hooks',
          status: 'failed',
          startedAt: stepStart,
          expected: { binaryStringsScanned: true },
          actual: { exitCode: stringsRes.status, error: stringsRes.error?.message ?? null },
          message: `Failed to scan release binary strings: ${(stringsRes.stderr || stringsRes.error?.message || '').trim()}`,
          diagnostics: { appExecutable },
        }))
        return finalize('verify_no_test_hooks')
      }

      const binaryText = stringsRes.stdout
      const binaryMatches = FORBIDDEN_BINARY_MARKERS.filter(marker => binaryText.includes(marker))
      const forbiddenFiles = await scanForbiddenBundleFiles(join(appPath, 'Contents'), appPath)

      if (acceptedFlags.length > 0 || binaryMatches.length > 0 || forbiddenFiles.length > 0) {
        const reasons = []
        if (acceptedFlags.length > 0) reasons.push(`forbidden CLI flag(s) not rejected: ${acceptedFlags.join(', ')}`)
        if (binaryMatches.length > 0) reasons.push(`forbidden test/mock marker(s) in binary: ${binaryMatches.join(', ')}`)
        if (forbiddenFiles.length > 0) reasons.push(`forbidden test/preset file(s) in bundle: ${forbiddenFiles.join(', ')}`)

        steps.push(makeStepResult({
          id: 'verify_no_test_hooks',
          status: 'failed',
          startedAt: stepStart,
          expected: {
            acceptedFlags: [],
            binaryMatches: [],
            forbiddenFiles: [],
          },
          actual: {
            acceptedFlags,
            binaryMatches,
            forbiddenFiles,
          },
          message: `Release bundle contains forbidden test/mock/scenario hooks: ${reasons.join('; ')}.`,
          diagnostics: { flagProbes },
        }))
        return finalize('verify_no_test_hooks')
      }

      steps.push(makeStepResult({
        id: 'verify_no_test_hooks',
        status: 'passed',
        startedAt: stepStart,
        expected: { acceptedFlags: [], binaryMatches: [], forbiddenFiles: [] },
        actual: { acceptedFlags: [], binaryMatches: [], forbiddenFiles: [] },
        message: 'Release bundle rejected all forbidden test flags and contains zero test-injection/mock-host markers or files.',
        diagnostics: { probedFlags: FORBIDDEN_TEST_FLAGS.length },
      }))
    }

    if (skipRuntime) {
      return finalize(null)
    }

    // Snapshot personal data before launching isolated runtime
    const personalBefore = await snapshotFileMetadata(personalPathsToGuard)
    const profileDir = join(workDir, 'profile')
    const workspaceDir = join(workDir, 'workspace')
    await mkdir(profileDir, { recursive: true, mode: 0o700 })
    await mkdir(workspaceDir, { recursive: true, mode: 0o700 })
    const resolvedProfileDir = await realpath(profileDir)
    const resolvedWorkspaceDir = await realpath(workspaceDir)
    const instancePath = join(resolvedProfileDir, 'instance.json')

    let stdoutTail = ''
    let stderrTail = ''
    let identity = null

    // Step 8: launch_isolated_app
    {
      const stepStart = Date.now()
      const cleanEnv = buildIsolatedAppEnv(process.env)
      appChild = spawn(appExecutable, ['--profile', resolvedProfileDir, '--project', resolvedWorkspaceDir], {
        cwd: workDir,
        env: cleanEnv,
        stdio: ['ignore', 'pipe', 'pipe'],
      })

      appChild.stdout?.on('data', chunk => {
        stdoutTail = (stdoutTail + chunk.toString('utf8')).slice(-4096)
      })
      appChild.stderr?.on('data', chunk => {
        stderrTail = (stderrTail + chunk.toString('utf8')).slice(-4096)
      })
      appChild.once('exit', (code, signal) => {
        appExitState.exited = true
        appExitState.code = code
        appExitState.signal = signal
      })

      const deadline = Date.now() + timeoutMs
      while (Date.now() < deadline && !appExitState.exited) {
        identity = await readInstanceJsonIfReady(instancePath)
        if (identity) break
        await delay(50)
      }

      if (appExitState.exited || !identity) {
        steps.push(makeStepResult({
          id: 'launch_isolated_app',
          status: 'failed',
          startedAt: stepStart,
          expected: { running: true, instanceFile: instancePath },
          actual: {
            pid: appChild.pid ?? null,
            exited: appExitState.exited,
            exitCode: appExitState.code,
            signal: appExitState.signal,
            instanceJsonPresent: Boolean(identity),
          },
          message: appExitState.exited
            ? `Isolated app exited prematurely (code=${appExitState.code}, signal=${appExitState.signal}) before becoming ready.`
            : `Timed out after ${timeoutMs}ms waiting for isolated app instance identity at ${instancePath}.`,
          diagnostics: {
            appExecutable,
            profileDir: resolvedProfileDir,
            stdout: stdoutTail.trim(),
            stderr: stderrTail.trim(),
          },
        }))
        return finalize('launch_isolated_app')
      }

      trackedSocketPath = identity.socketPath ?? null
      trackedTempDirs = Array.isArray(identity.createdResources?.temporaryDirectories)
        ? identity.createdResources.temporaryDirectories
        : []
      if (Number.isInteger(identity.monitorChildPID) && identity.monitorChildPID > 0) {
        trackedMonitorChildPid = identity.monitorChildPID
      }

      steps.push(makeStepResult({
        id: 'launch_isolated_app',
        status: 'passed',
        startedAt: stepStart,
        expected: { running: true, profileDir: resolvedProfileDir },
        actual: {
          pid: appChild.pid,
          runID: identity.runID,
          profileDir: identity.profileDirectory,
        },
        message: `Launched isolated AgentDeck process (PID ${appChild.pid}, runID ${identity.runID}).`,
      }))
    }

    // Step 9: verify_process_origin
    {
      const stepStart = Date.now()
      const osExecRaw = getProcessExecutablePath(appChild.pid, exec)
      const osExecReal = osExecRaw ? await safeRealpath(osExecRaw) : null
      const reportedBundleReal = identity.bundlePath ? await safeRealpath(identity.bundlePath) : null
      const reportedExecReal = identity.executablePath ? await safeRealpath(identity.executablePath) : null
      const reportedProfileReal = identity.profileDirectory ? await safeRealpath(identity.profileDirectory) : null

      const problems = []
      if (identity.pid !== appChild.pid) {
        problems.push(`instance.json PID ${identity.pid} != launched PID ${appChild.pid}`)
      }
      if (reportedBundleReal !== appPath) {
        problems.push(`instance.json bundlePath "${identity.bundlePath}" != extracted bundle "${appPath}"`)
      }
      if (reportedExecReal !== appExecutable) {
        problems.push(`instance.json executablePath "${identity.executablePath}" != extracted binary "${appExecutable}"`)
      }
      if (!osExecReal || osExecReal !== appExecutable) {
        problems.push(`OS process executable "${osExecReal}" != extracted binary "${appExecutable}"`)
      }
      if (reportedProfileReal !== resolvedProfileDir) {
        problems.push(`instance.json profileDirectory "${identity.profileDirectory}" != "${resolvedProfileDir}"`)
      }

      const dailyAppSupport = join(homedir(), 'Library/Application Support/AgentDeck')
      const dailySocket = join(homedir(), '.agent-monitor/ingest.sock')
      if (identity.monitorRuntimeDirectory?.startsWith(dailyAppSupport)) {
        problems.push(`monitorRuntimeDirectory points into daily Application Support: ${identity.monitorRuntimeDirectory}`)
      }
      if (identity.socketPath === dailySocket) {
        problems.push(`socketPath points to daily monitor socket: ${dailySocket}`)
      }

      if (problems.length > 0) {
        steps.push(makeStepResult({
          id: 'verify_process_origin',
          status: 'failed',
          startedAt: stepStart,
          expected: {
            pid: appChild.pid,
            bundlePath: appPath,
            executablePath: appExecutable,
            profileDirectory: resolvedProfileDir,
          },
          actual: {
            pid: identity.pid,
            reportedBundlePath: identity.bundlePath,
            reportedExecutablePath: identity.executablePath,
            osExecutablePath: osExecReal,
            reportedProfileDirectory: identity.profileDirectory,
          },
          message: `Process origin verification failed: ${problems.join('; ')}.`,
          diagnostics: { identity },
        }))
        return finalize('verify_process_origin')
      }

      steps.push(makeStepResult({
        id: 'verify_process_origin',
        status: 'passed',
        startedAt: stepStart,
        expected: { pid: appChild.pid, bundlePath: appPath, executablePath: appExecutable },
        actual: { pid: identity.pid, bundlePath: reportedBundleReal, osExecutablePath: osExecReal },
        message: 'Confirmed running process and instance identity strictly originate from the extracted release bundle.',
      }))
    }

    // Step 10: verify_ui_health
    {
      const stepStart = Date.now()
      const uiDeadline = Date.now() + Math.min(timeoutMs, 8000)
      let uiResult = null
      while (Date.now() < uiDeadline && !appExitState.exited) {
        uiResult = await inspectUI({ pid: appChild.pid, appPath, exec })
        if (uiResult?.ok) break
        await delay(150)
      }

      if (!uiResult?.ok || appExitState.exited) {
        steps.push(makeStepResult({
          id: 'verify_ui_health',
          status: 'failed',
          startedAt: stepStart,
          expected: {
            registeredBundlePath: appPath,
            hasMenuBarStatusItem: true,
            hasDashboardWindow: true,
          },
          actual: uiResult ?? { ok: false, exited: appExitState.exited },
          message: `UI health check failed: ${uiResult?.reason || 'menu bar or dashboard window unavailable'}.`,
          diagnostics: { pid: appChild.pid, appExited: appExitState.exited },
        }))
        return finalize('verify_ui_health')
      }

      steps.push(makeStepResult({
        id: 'verify_ui_health',
        status: 'passed',
        startedAt: stepStart,
        expected: { hasMenuBarStatusItem: true, hasDashboardWindow: true },
        actual: {
          registeredBundlePath: uiResult.registeredBundlePath,
          hasMenuBarStatusItem: uiResult.hasMenuBarStatusItem,
          hasDashboardWindow: uiResult.hasDashboardWindow,
          windowCount: uiResult.windowCount,
        },
        message: 'Confirmed menu bar status item and dashboard window are active for the isolated app.',
      }))
    }

    // Step 11: verify_bundled_monitor
    {
      const stepStart = Date.now()
      const monitorDeadline = Date.now() + timeoutMs
      let monitorPid = null
      let monitorExecReported = null
      let socketReady = false

      while (Date.now() < monitorDeadline && !appExitState.exited) {
        const latest = await readInstanceJsonIfReady(instancePath)
        if (latest) {
          identity = latest
          trackedSocketPath = latest.socketPath ?? trackedSocketPath
          if (Array.isArray(latest.createdResources?.temporaryDirectories)) {
            trackedTempDirs = latest.createdResources.temporaryDirectories
          }
          if (Number.isInteger(latest.monitorChildPID) && latest.monitorChildPID > 0) {
            monitorPid = latest.monitorChildPID
            trackedMonitorChildPid = monitorPid
            monitorExecReported = latest.monitorChildExecutablePath ?? null
          }
        }
        if (monitorPid && identity.socketPath && (await pathExists(identity.socketPath))) {
          socketReady = true
          break
        }
        await delay(75)
      }

      if (!monitorPid || !socketReady) {
        steps.push(makeStepResult({
          id: 'verify_bundled_monitor',
          status: 'failed',
          startedAt: stepStart,
          expected: {
            monitorChildAlive: true,
            socketExists: true,
            bundledNodeExecutable: bundledNodePath,
          },
          actual: {
            monitorChildPID: monitorPid,
            socketPath: identity?.socketPath ?? null,
            socketExists: socketReady,
            appExited: appExitState.exited,
          },
          message: !monitorPid
            ? `Timed out waiting for bundled agent-monitor child PID in instance.json (${timeoutMs}ms).`
            : `Bundled agent-monitor did not bind isolated socket at ${identity?.socketPath} within ${timeoutMs}ms.`,
          diagnostics: { identity, stderr: stderrTail.trim() },
        }))
        return finalize('verify_bundled_monitor')
      }

      const monitorAlive = isProcessAlive(monitorPid)
      const monitorOsExecRaw = getProcessExecutablePath(monitorPid, exec)
      const monitorOsExecReal = monitorOsExecRaw ? await safeRealpath(monitorOsExecRaw) : null
      const monitorReportedExecReal = monitorExecReported ? await safeRealpath(monitorExecReported) : null
      const psInfo = getProcessPsInfo(monitorPid, exec)
      const socketProbe = await probeMonitorSocket(identity.socketPath)

      const syncedHostScript = join(identity.monitorRuntimeDirectory, 'agentdeck-monitor-host.mjs')
      const setupEnv = {
        ...buildIsolatedAppEnv(process.env),
        HOME: identity.monitorHomeDirectory,
      }
      const setupRes = exec(bundledNodePath, [syncedHostScript, 'setup-rpc'], {
        cwd: workDir,
        env: setupEnv,
        input: JSON.stringify({ action: 'inspect' }),
        timeoutMs: 8000,
      })
      let setupRpcOk = false
      let setupRpcError = null
      if (setupRes.error || setupRes.status !== 0) {
        setupRpcError = (setupRes.stderr || setupRes.error?.message || `exit ${setupRes.status}`).trim()
      } else {
        try {
          const parsedRpc = JSON.parse(setupRes.stdout.trim())
          setupRpcOk = parsedRpc !== null && typeof parsedRpc === 'object'
        } catch (error) {
          setupRpcError = `Invalid JSON from setup-rpc: ${error.message}`
        }
      }

      const stillAliveAfterProbe = isProcessAlive(monitorPid) && isProcessAlive(appChild.pid)
      const monitorProblems = []
      if (!monitorAlive) monitorProblems.push(`monitor child PID ${monitorPid} is not alive`)
      if (psInfo && psInfo.ppid !== appChild.pid) {
        monitorProblems.push(`monitor child PPID ${psInfo.ppid} != app PID ${appChild.pid}`)
      }
      if (!monitorOsExecReal || monitorOsExecReal !== bundledNodePath) {
        monitorProblems.push(`monitor child executable "${monitorOsExecReal}" does not resolve to bundled Node "${bundledNodePath}"`)
      }
      if (monitorReportedExecReal && monitorReportedExecReal !== bundledNodePath) {
        monitorProblems.push(`instance.json monitorChildExecutablePath "${monitorExecReported}" does not resolve to bundled Node "${bundledNodePath}"`)
      }
      if (psInfo && !psInfo.command.includes(identity.monitorRuntimeDirectory)) {
        monitorProblems.push(`monitor command line does not execute synced runtime under ${identity.monitorRuntimeDirectory}: ${psInfo.command}`)
      }
      if (!socketProbe.ok) {
        monitorProblems.push(socketProbe.reason)
      }
      if (!setupRpcOk) {
        monitorProblems.push(`bundled setup-rpc inspect failed: ${setupRpcError}`)
      }
      if (!stillAliveAfterProbe) {
        monitorProblems.push('app or monitor child exited unexpectedly after socket probe')
      }

      if (monitorProblems.length > 0) {
        steps.push(makeStepResult({
          id: 'verify_bundled_monitor',
          status: 'failed',
          startedAt: stepStart,
          expected: {
            monitorChildAlive: true,
            ppid: appChild.pid,
            bundledNodeExecutable: bundledNodePath,
            socketHandshakeOk: true,
            setupRpcOk: true,
          },
          actual: {
            monitorChildPID: monitorPid,
            monitorChildAlive: monitorAlive,
            ppid: psInfo?.ppid ?? null,
            osExecutablePath: monitorOsExecReal,
            reportedExecutablePath: monitorReportedExecReal,
            command: psInfo?.command ?? null,
            socketPath: identity.socketPath,
            socketHandshakeOk: socketProbe.ok,
            setupRpcOk,
            stillAliveAfterProbe,
          },
          message: `Bundled agent-monitor verification failed: ${monitorProblems.join('; ')}.`,
          diagnostics: { socketProbe, setupRpcError },
        }))
        return finalize('verify_bundled_monitor')
      }

      steps.push(makeStepResult({
        id: 'verify_bundled_monitor',
        status: 'passed',
        startedAt: stepStart,
        expected: {
          monitorChildAlive: true,
          bundledNodeExecutable: bundledNodePath,
          socketHandshakeOk: true,
          setupRpcOk: true,
        },
        actual: {
          monitorChildPID: monitorPid,
          ppid: psInfo?.ppid ?? appChild.pid,
          osExecutablePath: monitorOsExecReal,
          socketPath: identity.socketPath,
          socketHandshakeOk: true,
          setupRpcOk: true,
        },
        message: `Bundled agent-monitor daemon (PID ${monitorPid}) verified using bundled Node and isolated socket.`,
        diagnostics: { socketProbe },
      }))
    }

    // Step 12: verify_clean_shutdown
    {
      const stepStart = Date.now()
      const appPid = appChild.pid
      const monitorPid = trackedMonitorChildPid
      const socketPath = identity.socketPath
      const defaultsPlistPath = identity.userDefaultsSuiteName
        ? join(homedir(), `Library/Preferences/${identity.userDefaultsSuiteName}.plist`)
        : null

      try {
        appChild.kill('SIGTERM')
      } catch {
        // Already exited.
      }
      const exitedInTime = await waitForChildExit(appChild, appExitState, shutdownTimeoutMs)

      // Allow brief kernel/FS settle for child teardown.
      const settleDeadline = Date.now() + Math.min(shutdownTimeoutMs, 2500)
      while (Date.now() < settleDeadline) {
        const childGone = !monitorPid || !isProcessAlive(monitorPid)
        const sockGone = !(await pathExists(socketPath))
        const instGone = !(await pathExists(instancePath))
        if (exitedInTime && childGone && sockGone && instGone) break
        await delay(50)
      }

      const appStillAlive = isProcessAlive(appPid)
      const monitorChildAlive = Boolean(monitorPid && isProcessAlive(monitorPid))
      const socketStillExists = await pathExists(socketPath)
      const instanceFileStillExists = await pathExists(instancePath)
      const remainingTempDirs = []
      for (const tempDir of trackedTempDirs) {
        if (await pathExists(tempDir)) {
          remainingTempDirs.push(tempDir)
        }
      }
      const userDefaultsPlistStillExists = defaultsPlistPath ? await pathExists(defaultsPlistPath) : false
      const mutatedPersonalPaths = await detectMutatedPaths(personalBefore)

      const shutdownProblems = []
      if (!exitedInTime || appStillAlive) {
        shutdownProblems.push(`app PID ${appPid} did not exit cleanly within ${shutdownTimeoutMs}ms after SIGTERM`)
      } else if (appExitState.code !== 0 && appExitState.signal !== 'SIGTERM') {
        shutdownProblems.push(`app exited with unexpected status code=${appExitState.code} signal=${appExitState.signal}`)
      }
      if (monitorChildAlive) {
        shutdownProblems.push(`monitor child PID ${monitorPid} is still alive after app exit`)
      }
      if (socketStillExists) {
        shutdownProblems.push(`isolated socket still exists after exit: ${socketPath}`)
      }
      if (instanceFileStillExists) {
        shutdownProblems.push(`instance.json still exists after exit: ${instancePath}`)
      }
      if (remainingTempDirs.length > 0) {
        shutdownProblems.push(`per-run temp director(ies) still exist: ${remainingTempDirs.join(', ')}`)
      }
      if (userDefaultsPlistStillExists) {
        shutdownProblems.push(`ephemeral UserDefaults plist still exists: ${defaultsPlistPath}`)
      }
      if (mutatedPersonalPaths.length > 0) {
        shutdownProblems.push(`personal data path(s) modified: ${mutatedPersonalPaths.map(m => m.path).join(', ')}`)
      }

      if (shutdownProblems.length > 0) {
        steps.push(makeStepResult({
          id: 'verify_clean_shutdown',
          status: 'failed',
          startedAt: stepStart,
          expected: {
            exitedCleanly: true,
            appStillAlive: false,
            monitorChildAlive: false,
            socketStillExists: false,
            instanceFileStillExists: false,
            remainingTempDirs: [],
            userDefaultsPlistStillExists: false,
            mutatedPersonalPaths: [],
          },
          actual: {
            exitedInTime,
            exitCode: appExitState.code,
            exitSignal: appExitState.signal,
            appStillAlive,
            monitorChildAlive,
            socketStillExists,
            instanceFileStillExists,
            remainingTempDirs,
            userDefaultsPlistStillExists,
            mutatedPersonalPaths,
          },
          message: `Clean shutdown verification failed: ${shutdownProblems.join('; ')}.`,
          diagnostics: { appPid, monitorChildPid: monitorPid, socketPath, instancePath },
        }))
        return finalize('verify_clean_shutdown')
      }

      steps.push(makeStepResult({
        id: 'verify_clean_shutdown',
        status: 'passed',
        startedAt: stepStart,
        expected: {
          exitedCleanly: true,
          monitorChildAlive: false,
          socketStillExists: false,
          instanceFileStillExists: false,
          mutatedPersonalPaths: [],
        },
        actual: {
          exitCode: appExitState.code,
          exitSignal: appExitState.signal,
          appStillAlive: false,
          monitorChildAlive: false,
          socketStillExists: false,
          instanceFileStillExists: false,
          remainingTempDirs: [],
          userDefaultsPlistStillExists: false,
          mutatedPersonalPaths: [],
        },
        message: 'App and bundled monitor exited cleanly on SIGTERM; all per-run sockets/temp resources released and personal data untouched.',
        diagnostics: { appPid, monitorChildPid: monitorPid },
      }))
    }

    return finalize(null)
  } finally {
    // Guaranteed cleanup so failed runs never leave orphan processes or leaked sockets.
    if (appChild?.pid && isProcessAlive(appChild.pid)) {
      await forceReapProcess(appChild.pid)
    }
    if (trackedMonitorChildPid && isProcessAlive(trackedMonitorChildPid)) {
      await forceReapProcess(trackedMonitorChildPid)
    }
    if (!keepTemp) {
      if (trackedSocketPath && (await pathExists(trackedSocketPath))) {
        await rm(trackedSocketPath, { force: true }).catch(() => {})
      }
      for (const tempDir of trackedTempDirs) {
        if (await pathExists(tempDir)) {
          await rm(tempDir, { recursive: true, force: true }).catch(() => {})
        }
      }
      if (workDir) {
        await rm(workDir, { recursive: true, force: true }).catch(() => {})
      }
    }
  }
}

export function formatVerificationReportText(report) {
  const lines = [
    `Release Package Verification: ${report.ok ? 'PASSED' : `FAILED at ${report.failedStep}`}`,
    `  ZIP:      ${report.candidate.zipPath ?? '(none)'}`,
    `  SHA-256:  ${report.candidate.zipSha256 ?? '(uncomputed)'}`,
    `  Source:   ${report.candidate.source ?? '(unknown)'}`,
    `  Commit:   ${report.candidate.commit ?? '(unspecified)'}`,
    `  Version:  ${report.candidate.actualVersion ?? report.candidate.expectedVersion ?? '(unknown)'} (build ${report.candidate.actualBuild ?? report.candidate.expectedBuild ?? '?'})`,
    `  Node:     bundled=${report.candidate.bundledNodeVersion ?? '(unchecked)'} runner=${report.candidate.runnerNodeVersion ?? '(unknown)'}`,
    'Steps:',
  ]
  for (const step of report.steps) {
    const tag = step.status === 'passed' ? 'PASS' : 'FAIL'
    lines.push(`  [${tag}] ${step.id} (${step.durationMs}ms) — ${step.message}`)
    if (step.status !== 'passed') {
      if (step.expected !== null) lines.push(`         expected: ${JSON.stringify(step.expected)}`)
      if (step.actual !== null) lines.push(`         actual:   ${JSON.stringify(step.actual)}`)
    }
  }
  return lines.join('\n') + '\n'
}
