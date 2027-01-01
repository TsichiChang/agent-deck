import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { join, resolve } from 'node:path'
import { setTimeout as delay } from 'node:timers/promises'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { watchOpenClawGateway } from '../../Vendor/agent-monitor/src/adapters/openclaw-gateway.js'
import { registerOpenClawPlugin } from '../../Vendor/agent-monitor/src/adapters/openclaw.js'
import { MonitorCore } from '../../Vendor/agent-monitor/src/core.js'
import { validReadModel } from '../../Vendor/agent-monitor/src/schema.js'
import {
  buildGatewayObserverDocument,
  generateDeviceIdentity,
  resolveGatewayObserverPaths,
} from '../../Vendor/agent-monitor/src/setup/openclaw-gateway-state.js'
import { listen } from '../../Vendor/agent-monitor/src/transport.js'
import {
  CURRENT_MONITOR_PROTOCOL_VERSION,
  NATIVE_ADAPTER_ENTRY_METHODS,
  loadScenario,
  validateScenario,
} from '../../scripts/testing/scenario-registry.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
export const OPENCLAW_DECLARATION_PATH = join(repoRoot, 'Tests/Scenarios/declarations/openclaw.json')
export const SCENARIOS_DIR = join(repoRoot, 'Tests/Scenarios')

const REQUIRED_ENTRY_POINTS = ['local_interactive_plugin', 'gateway_subscription']
const ENTRY_POINT_ORDER = ['local_interactive_plugin', 'gateway_subscription']

export async function loadOpenClawDeclaration(filePath = OPENCLAW_DECLARATION_PATH) {
  const raw = await readFile(filePath, 'utf8')
  return JSON.parse(raw)
}

export async function loadOpenClawScenario(scenarioId) {
  const filePath = join(SCENARIOS_DIR, `${scenarioId}.json`)
  return loadScenario(filePath)
}

export async function validateOpenClawDeclaration(declaration) {
  const errors = []
  if (!declaration || typeof declaration !== 'object') {
    return ['Declaration must be an object']
  }
  if (declaration.schemaVersion !== 1) {
    errors.push(`schemaVersion must be 1, got ${JSON.stringify(declaration.schemaVersion)}`)
  }
  if (declaration.harness !== 'openclaw') {
    errors.push(`harness must be "openclaw", got ${JSON.stringify(declaration.harness)}`)
  }
  if (declaration.monitorProtocolVersion !== CURRENT_MONITOR_PROTOCOL_VERSION) {
    errors.push(`monitorProtocolVersion must be ${CURRENT_MONITOR_PROTOCOL_VERSION}`)
  }
  if (!Array.isArray(declaration.entryPoints)) {
    return [...errors, 'entryPoints must be an array']
  }

  const byId = new Map()
  for (const entry of declaration.entryPoints) {
    if (!entry || typeof entry.id !== 'string' || !entry.id.trim()) {
      errors.push('Every entryPoint must have a non-empty string id')
      continue
    }
    byId.set(entry.id, entry)
    if (!NATIVE_ADAPTER_ENTRY_METHODS.has(entry.entryMethod)) {
      errors.push(`Entry ${entry.id} has invalid native entryMethod: ${JSON.stringify(entry.entryMethod)}`)
    }
    if (entry.countsTowardNativeCoverage !== true) {
      errors.push(`Entry ${entry.id} must set countsTowardNativeCoverage=true`)
    }
    if (!entry.observableStates || typeof entry.observableStates !== 'object') {
      errors.push(`Entry ${entry.id} must declare observableStates`)
    }
    if (!Array.isArray(entry.unobservableSignals) || entry.unobservableSignals.length === 0) {
      errors.push(`Entry ${entry.id} must declare at least one unobservableSignal`)
    }
    if (!Array.isArray(entry.boundaryScenarios) || entry.boundaryScenarios.length === 0) {
      errors.push(`Entry ${entry.id} must declare at least one boundaryScenario`)
    }
    if (!Array.isArray(entry.scenarioIds) || entry.scenarioIds.length === 0) {
      errors.push(`Entry ${entry.id} must declare scenarioIds`)
    }
  }

  for (const requiredId of REQUIRED_ENTRY_POINTS) {
    if (!byId.has(requiredId)) {
      errors.push(`Missing required OpenClaw entry point: ${requiredId}`)
    }
  }

  const localEntry = byId.get('local_interactive_plugin')
  if (localEntry) {
    if (localEntry.observableStates?.waiting_input) {
      errors.push('local_interactive_plugin must not declare waiting_input as observable')
    }
    const hasApprovalBlindSpot = Array.isArray(localEntry.unobservableSignals) &&
      localEntry.unobservableSignals.some(sig => sig.signal === 'approval_state' && sig.declaredBlindSpot === 'approval_state')
    if (!hasApprovalBlindSpot) {
      errors.push('local_interactive_plugin must declare approval_state blind spot in unobservableSignals')
    }
  }

  const gatewayEntry = byId.get('gateway_subscription')
  if (gatewayEntry) {
    const waitingReasons = gatewayEntry.observableStates?.waiting_input
    if (!Array.isArray(waitingReasons) || !waitingReasons.includes('permission_approval')) {
      errors.push('gateway_subscription must declare waiting_input: ["permission_approval"]')
    }
  }

  if (declaration.crossEntryInvariants?.independentVerificationRequired !== true) {
    errors.push('crossEntryInvariants.independentVerificationRequired must be true')
  }

  return errors
}

function formatDiagnosticPrefix({ entryPoint, scenarioId, stepId, turnId, checkLocation }) {
  const turnLabel = turnId ?? 'none'
  const entryLabel = entryPoint ?? 'openclaw'
  return `[entry: ${entryLabel}] [scenario: ${scenarioId}] [step: ${stepId}] [turn: ${turnLabel}] [checkLocation: ${checkLocation}]`
}

function entryPointForAdapterId(adapterId) {
  if (typeof adapterId !== 'string') return null
  if (adapterId.startsWith('openclaw-local:')) return 'local_interactive_plugin'
  if (adapterId.startsWith('openclaw-gateway:')) return 'gateway_subscription'
  return null
}

function sortedEntryPoints(set) {
  return ENTRY_POINT_ORDER.filter(id => set.has(id))
}

function arraysEqual(a, b) {
  if (!Array.isArray(a) || !Array.isArray(b)) return false
  if (a.length !== b.length) return false
  return a.every((val, idx) => val === b[idx])
}

async function withVirtualDate(getNowMs, fn) {
  const RealDate = globalThis.Date
  class VirtualDate extends RealDate {
    constructor(...args) {
      if (args.length === 0) {
        super(getNowMs())
      } else {
        super(...args)
      }
    }
    static now() {
      return getNowMs()
    }
  }
  globalThis.Date = VirtualDate
  try {
    return await fn()
  } finally {
    globalThis.Date = RealDate
  }
}

function createPluginHostApi() {
  const handlers = new Map()
  return {
    api: {
      on(name, fn) {
        let list = handlers.get(name)
        if (!list) {
          list = []
          handlers.set(name, list)
        }
        list.push(fn)
      },
    },
    emit(name, event, ctx) {
      const list = handlers.get(name) ?? []
      for (const fn of list) {
        fn(event, ctx)
      }
    },
  }
}

function createFakeGatewayController(getNowMs) {
  const controller = {
    allowConnect: true,
    activeSocket: null,
    waitingSocket: null,
    nonceCounter: 0,
    state: {
      presence: [],
      sessionsList: [],
      pendingApprovals: [],
      processes: [],
      sessionDefaults: {},
    },
    updateState(patch = {}) {
      if (Array.isArray(patch.presence)) controller.state.presence = structuredClone(patch.presence)
      if (Array.isArray(patch.sessionsList)) controller.state.sessionsList = structuredClone(patch.sessionsList)
      if (Array.isArray(patch.pendingApprovals)) controller.state.pendingApprovals = structuredClone(patch.pendingApprovals)
      if (Array.isArray(patch.processes)) controller.state.processes = structuredClone(patch.processes)
      if (patch.sessionDefaults) controller.state.sessionDefaults = structuredClone(patch.sessionDefaults)
    },
    deliverChallenge(socket) {
      if (!socket || socket.closed || socket.challengeSent) return
      socket.challengeSent = true
      socket.readyState = 1
      controller.activeSocket = socket
      if (controller.waitingSocket === socket) controller.waitingSocket = null
      socket.dispatchMessage({
        type: 'event',
        event: 'connect.challenge',
        payload: {
          nonce: `replay-nonce-${++controller.nonceCounter}`,
          ts: getNowMs(),
        },
      })
    },
    sendServerEvent(event, payload) {
      if (!controller.activeSocket || controller.activeSocket.closed) {
        throw new Error(`Cannot emit gateway event ${event}: no active FakeGatewayWebSocket`)
      }
      controller.activeSocket.dispatchMessage({
        type: 'event',
        event,
        payload,
      })
    },
    closeCurrent() {
      const sock = controller.activeSocket ?? controller.waitingSocket
      controller.activeSocket = null
      controller.waitingSocket = null
      if (sock) sock.close()
    },
    resumeConnect() {
      controller.allowConnect = true
      if (controller.waitingSocket && !controller.waitingSocket.closed) {
        const sock = controller.waitingSocket
        queueMicrotask(() => controller.deliverChallenge(sock))
      }
    },
  }

  class FakeGatewayWebSocket {
    constructor(url) {
      this.url = url
      this.readyState = 0
      this.closed = false
      this.challengeSent = false
      this.listeners = new Map()
      if (controller.allowConnect) {
        queueMicrotask(() => controller.deliverChallenge(this))
      } else {
        controller.waitingSocket = this
      }
    }

    addEventListener(type, fn) {
      let list = this.listeners.get(type)
      if (!list) {
        list = []
        this.listeners.set(type, list)
      }
      list.push(fn)
    }

    dispatch(type, event) {
      const list = this.listeners.get(type) ?? []
      for (const fn of [...list]) {
        fn(event)
      }
    }

    dispatchMessage(frame) {
      if (this.closed) return
      this.dispatch('message', { data: JSON.stringify(frame) })
    }

    send(raw) {
      if (this.closed) return
      const req = JSON.parse(raw)
      if (req.type !== 'req') return
      const reply = (ok, payload) => {
        queueMicrotask(() => {
          this.dispatchMessage({ type: 'res', id: req.id, ok, payload })
        })
      }
      switch (req.method) {
        case 'connect':
          reply(true, {
            auth: { deviceToken: 'replay-device-token' },
            policy: { tickIntervalMs: 15_000 },
            features: {
              methods: ['exec.approval.list', 'plugin.approval.list', 'sessions.subscribe'],
            },
            snapshot: {
              presence: structuredClone(controller.state.presence),
              sessionDefaults: structuredClone(controller.state.sessionDefaults),
            },
          })
          break
        case 'sessions.list':
          reply(true, { sessions: structuredClone(controller.state.sessionsList) })
          break
        case 'exec.approval.list':
          reply(true, { approvals: structuredClone(controller.state.pendingApprovals) })
          break
        case 'plugin.approval.list':
          reply(true, { approvals: [] })
          break
        case 'sessions.subscribe':
          reply(true, { subscribed: true })
          break
        default:
          reply(true, {})
          break
      }
    }

    close() {
      if (this.closed) return
      this.closed = true
      this.readyState = 3
      if (controller.activeSocket === this) controller.activeSocket = null
      if (controller.waitingSocket === this) controller.waitingSocket = null
      queueMicrotask(() => this.dispatch('close', {}))
    }
  }

  return { controller, FakeGatewayWebSocket }
}

function evaluateProtocolExpectations({ entryPoint, scenarioId, step, snapshot, verifiedEntryPoints }) {
  const expectProto = step.expect?.protocol
  if (!expectProto) return []

  const failures = []
  const checkLocation = step.checkLocation
  const prefix = formatDiagnosticPrefix({
    entryPoint,
    scenarioId,
    stepId: step.stepId,
    turnId: step.turnId ?? null,
    checkLocation,
  })

  function fail(field, expected, actual, detail) {
    failures.push({
      entryPoint,
      scenarioId,
      stepId: step.stepId,
      turnId: step.turnId ?? null,
      checkLocation,
      field,
      expected,
      actual,
      message: detail ?? `${prefix} protocol.${field} mismatch: expected ${JSON.stringify(expected)}, actual ${JSON.stringify(actual)}`,
    })
  }

  function check(field, expected, actual) {
    if (expected === undefined) return
    if (expected !== actual) fail(field, expected, actual)
  }

  if (expectProto.sessionCount !== undefined) {
    check('sessionCount', expectProto.sessionCount, snapshot.sessions.length)
  }

  if (expectProto.verifiedEntryPoints !== undefined) {
    if (!arraysEqual(expectProto.verifiedEntryPoints, verifiedEntryPoints)) {
      fail('verifiedEntryPoints', expectProto.verifiedEntryPoints, verifiedEntryPoints)
    }
  }

  if (Array.isArray(expectProto.excludedSessionIds)) {
    const presentIds = new Set(snapshot.sessions.map(s => s.session_id))
    for (const forbidden of expectProto.excludedSessionIds) {
      if (presentIds.has(forbidden)) {
        fail('excludedSessionIds', `absent:${forbidden}`, [...presentIds])
      }
    }
  }

  const sessionChecks = Array.isArray(expectProto.sessions)
    ? expectProto.sessions
    : (expectProto.sessionId !== undefined ? [expectProto] : [])

  for (const sc of sessionChecks) {
    const session = snapshot.sessions.find(s => s.session_id === sc.sessionId)
    if (!session) {
      fail(
        'sessionId',
        sc.sessionId,
        snapshot.sessions.map(s => s.session_id),
        `${prefix} expected session ${JSON.stringify(sc.sessionId)} in MonitorSnapshot, actual sessions: ${JSON.stringify(snapshot.sessions.map(s => s.session_id))}`,
      )
      continue
    }
    const root = session.instances.find(i => i.instance_id === session.root_instance_id) ?? session.instances[0]
    check('aggregatedState', sc.aggregatedState, session.aggregated_state)
    check('rootState', sc.rootState, session.root_state)
    check('rootReason', sc.rootReason, session.root_reason)
    check('lifecycle', sc.lifecycle, root?.lifecycle)
    check('turnGeneration', sc.turnGeneration, root?.turn_generation)
    check('pendingBlockerCount', sc.pendingBlockerCount, root?.pending_blockers?.length ?? 0)
    if (Array.isArray(sc.remainingBlockerIds)) {
      const actualIds = (root?.pending_blockers ?? []).map(b => b.blocker_id)
      if (!arraysEqual(sc.remainingBlockerIds, actualIds)) {
        fail('remainingBlockerIds', sc.remainingBlockerIds, actualIds)
      }
    }
    if (Array.isArray(sc.blindSpotsContain)) {
      const spots = new Set(root?.blind_spots ?? [])
      for (const expectedSpot of sc.blindSpotsContain) {
        if (!spots.has(expectedSpot)) {
          fail('blindSpotsContain', expectedSpot, [...spots])
        }
      }
    }
  }

  return failures
}

export async function replayOpenClawScenario(scenario, options = {}) {
  const validationErrors = validateScenario(scenario)
  if (validationErrors.length > 0) {
    throw new Error(`Invalid scenario ${scenario?.scenarioId ?? 'unknown'}: ${validationErrors.join('; ')}`)
  }

  const prevDisabled = process.env.AGENT_MONITOR_DISABLED
  delete process.env.AGENT_MONITOR_DISABLED

  const sandbox = await mkdtemp('/tmp/ad-oc-replay-')
  const fakeHome = join(sandbox, 'h')
  const socketPath = join(sandbox, 's.sock')
  const baseMs = Date.parse(scenario.baseTime)
  let virtualNow = baseMs

  const alivePids = new Set()
  const verifiedEntryPoints = new Set()
  const bus = new EventEmitter()
  const receivedFrames = []
  let eofCount = 0

  const core = new MonitorCore({
    now: () => virtualNow,
    probe: proc => {
      if (!proc || typeof proc.pid !== 'number') return undefined
      return alivePids.has(proc.pid) ? true : undefined
    },
    ...(options.monitorOptions ?? {}),
  })

  const endpoint = await listen({
    ingest(frame, connectionId) {
      receivedFrames.push({ frame, connectionId })
      if (frame?.instance_id) {
        const entry = entryPointForAdapterId(frame.adapter_id)
        if (entry) verifiedEntryPoints.add(entry)
      }
      core.ingest(frame, connectionId)
      bus.emit('frame', frame)
    },
    eof(connectionId) {
      eofCount += 1
      core.eof(connectionId)
      bus.emit('eof', connectionId)
    },
    record(counter) {
      core.record(counter)
    },
  }, { path: socketPath })

  const plugins = new Map() // pluginId -> { host, cleanup, pid }
  let gatewayAbort = null
  let gatewayPromise = null
  let gatewayCtrl = null
  const stepResults = []
  const failures = []
  const entryPoint = scenario.entryPoint ?? (scenario.entryMethod === 'plugin' ? 'local_interactive_plugin' : 'gateway_subscription')

  function waitForFrame(predicate, startIndex, timeoutMs = 2000) {
    for (let i = startIndex; i < receivedFrames.length; i += 1) {
      if (predicate(receivedFrames[i].frame)) return Promise.resolve(receivedFrames[i].frame)
    }
    return new Promise((resolveWait, rejectWait) => {
      const timer = setTimeout(() => {
        bus.off('frame', onFrame)
        rejectWait(new Error(`Timed out waiting for UDS frame after ${timeoutMs}ms`))
      }, timeoutMs)
      function onFrame(frame) {
        if (predicate(frame)) {
          clearTimeout(timer)
          bus.off('frame', onFrame)
          resolveWait(frame)
        }
      }
      bus.on('frame', onFrame)
    })
  }

  function waitForEof(targetCount, timeoutMs = 2000) {
    if (eofCount >= targetCount) return Promise.resolve()
    return new Promise((resolveWait, rejectWait) => {
      const timer = setTimeout(() => {
        bus.off('eof', onEof)
        rejectWait(new Error(`Timed out waiting for UDS EOF after ${timeoutMs}ms`))
      }, timeoutMs)
      function onEof() {
        if (eofCount >= targetCount) {
          clearTimeout(timer)
          bus.off('eof', onEof)
          resolveWait()
        }
      }
      bus.on('eof', onEof)
    })
  }

  function ensureLocalPlugin(ev) {
    const pluginId = ev.pluginId ?? 'local-default'
    let entry = plugins.get(pluginId)
    if (entry) return entry
    const host = createPluginHostApi()
    const pid = ev.pid ?? 42001
    alivePids.add(pid)
    let cleanupFn = null
    registerOpenClawPlugin(host.api, {
      argv: ev.argv ?? ['node', '/usr/local/bin/openclaw', 'tui', '--local'],
      stdinIsTTY: ev.stdinIsTTY ?? true,
      stdoutIsTTY: ev.stdoutIsTTY ?? true,
      env: ev.env ?? {},
      pid,
      process: { pid, started_at: scenario.baseTime, shared: false },
      cwd: ev.cwd ?? '/Users/dev/openclaw-local-workspace',
      socketPath,
      onCleanup: fn => { cleanupFn = fn },
    })
    entry = { host, cleanup: () => cleanupFn?.(), pid }
    plugins.set(pluginId, entry)
    return entry
  }

  async function startGateway(ev) {
    const { dir, observerPath } = resolveGatewayObserverPaths({ homeDir: fakeHome })
    await mkdir(dir, { recursive: true, mode: 0o700 })
    await mkdir(join(fakeHome, '.openclaw'), { recursive: true, mode: 0o700 })
    const identity = generateDeviceIdentity()
    await writeFile(observerPath, buildGatewayObserverDocument(identity), { mode: 0o600 })
    await writeFile(
      join(fakeHome, '.openclaw', 'openclaw.json'),
      JSON.stringify({ gateway: { mode: 'local', port: 18789, auth: { mode: 'none' } } }),
      { mode: 0o600 },
    )

    const { controller, FakeGatewayWebSocket } = createFakeGatewayController(() => virtualNow)
    gatewayCtrl = controller
    gatewayCtrl.updateState(ev)
    for (const proc of ev.processes ?? []) {
      if (typeof proc.pid === 'number') alivePids.add(proc.pid)
    }

    gatewayAbort = new AbortController()
    const startIdx = receivedFrames.length
    gatewayPromise = watchOpenClawGateway({
      path: socketPath,
      signal: gatewayAbort.signal,
      homeDir: fakeHome,
      env: { HOME: fakeHome },
      gatewayUrl: 'ws://127.0.0.1:18789',
      listLocalProcesses: async () => structuredClone(gatewayCtrl.state.processes),
      WebSocket: FakeGatewayWebSocket,
      now: () => virtualNow,
      reconnectMinMs: 20,
      reconnectMaxMs: 50,
      processRefreshMs: 60_000,
    })

    await waitForFrame(
      frame => frame.type === 'adapter.sync_end' && frame.adapter_id?.startsWith('openclaw-gateway:'),
      startIdx,
    )
  }

  try {
    await withVirtualDate(() => virtualNow, async () => {
      for (const step of scenario.steps) {
        if (typeof step.advanceMs === 'number' && step.advanceMs > 0) {
          virtualNow += step.advanceMs
          core.tick()
        }

        const nativeEvents = Array.isArray(step.nativeEvents) ? step.nativeEvents : []
        const framesBeforeStep = receivedFrames.length
        const eofsBeforeStep = eofCount

        for (const ev of nativeEvents) {
          if (ev.entryPoint === 'local_interactive_plugin') {
            if (ev.kind === 'plugin_context_probe') {
              const probeHost = createPluginHostApi()
              let probeCleanup = null
              registerOpenClawPlugin(probeHost.api, {
                argv: ev.argv,
                stdinIsTTY: ev.stdinIsTTY,
                stdoutIsTTY: ev.stdoutIsTTY,
                env: ev.env ?? {},
                pid: ev.pid ?? 49999,
                process: { pid: ev.pid ?? 49999, started_at: scenario.baseTime, shared: false },
                cwd: ev.cwd ?? '/Users/dev/openclaw-local-workspace',
                socketPath,
                onCleanup: fn => { probeCleanup = fn },
              })
              if (ev.fireGatewayStart) {
                probeHost.emit('gateway_start', {}, {})
              }
              probeHost.emit('session_start', { sessionKey: ev.sessionKey }, { sessionKey: ev.sessionKey })
              probeHost.emit('before_agent_run', { sessionKey: ev.sessionKey, runId: 'probe-run' }, { sessionKey: ev.sessionKey, runId: 'probe-run' })
              await probeCleanup?.()
              await delay(20)
            } else if (ev.kind === 'plugin_hook') {
              const plugin = ensureLocalPlugin(ev)
              const startIdx = receivedFrames.length
              plugin.host.emit(ev.hook, ev.event ?? {}, ev.ctx ?? {})
              if (ev.waitForFrameType) {
                await waitForFrame(
                  frame => frame.type === ev.waitForFrameType &&
                    (!ev.waitForInstanceId || frame.instance_id === ev.waitForInstanceId),
                  startIdx,
                )
              }
            } else if (ev.kind === 'plugin_disconnect') {
              const pluginId = ev.pluginId ?? 'local-default'
              const plugin = plugins.get(pluginId)
              if (plugin) {
                if (typeof ev.pid === 'number') alivePids.delete(ev.pid)
                else alivePids.delete(plugin.pid)
                const targetEof = eofCount + 1
                await plugin.cleanup()
                await waitForEof(targetEof)
                plugins.delete(pluginId)
              }
              if (typeof ev.advanceAfterDisconnectMs === 'number' && ev.advanceAfterDisconnectMs > 0) {
                virtualNow += ev.advanceAfterDisconnectMs
                core.tick()
              }
            }
          } else if (ev.entryPoint === 'gateway_subscription') {
            if (ev.kind === 'gateway_connect') {
              await startGateway(ev)
            } else if (ev.kind === 'gateway_event') {
              const startIdx = receivedFrames.length
              gatewayCtrl.sendServerEvent(ev.event, ev.payload ?? {})
              if (ev.expectNoFrame) {
                await delay(25)
              } else if (ev.waitForFrameType) {
                await waitForFrame(
                  frame => frame.type === ev.waitForFrameType &&
                    frame.adapter_id?.startsWith('openclaw-gateway:') &&
                    (!ev.waitForInstanceId || frame.instance_id === ev.waitForInstanceId),
                  startIdx,
                )
              }
            } else if (ev.kind === 'gateway_disconnect') {
              if (typeof ev.dropLivePid === 'number') alivePids.delete(ev.dropLivePid)
              gatewayCtrl.allowConnect = false
              const targetEof = eofCount + 1
              gatewayCtrl.closeCurrent()
              await waitForEof(targetEof)
              if (typeof ev.advanceAfterDisconnectMs === 'number' && ev.advanceAfterDisconnectMs > 0) {
                virtualNow += ev.advanceAfterDisconnectMs
                core.tick()
              }
            } else if (ev.kind === 'gateway_reconnect') {
              gatewayCtrl.updateState(ev)
              for (const proc of ev.processes ?? []) {
                if (typeof proc.pid === 'number') alivePids.add(proc.pid)
              }
              const startIdx = receivedFrames.length
              gatewayCtrl.resumeConnect()
              await waitForFrame(
                frame => frame.type === 'adapter.sync_end' && frame.adapter_id?.startsWith('openclaw-gateway:'),
                startIdx,
              )
            }
          }
        }

        const snapshot = core.snapshot()
        const verifiedList = sortedEntryPoints(verifiedEntryPoints)
        if (!validReadModel(snapshot)) {
          const prefix = formatDiagnosticPrefix({
            entryPoint,
            scenarioId: scenario.scenarioId,
            stepId: step.stepId,
            turnId: step.turnId ?? null,
            checkLocation: step.checkLocation,
          })
          failures.push({
            entryPoint,
            scenarioId: scenario.scenarioId,
            stepId: step.stepId,
            turnId: step.turnId ?? null,
            checkLocation: step.checkLocation,
            field: 'readModelSchema',
            expected: 'valid v1 MonitorSnapshot read-model',
            actual: 'invalid_read_model',
            message: `${prefix} MonitorCore emitted invalid v1 MonitorSnapshot read-model`,
          })
        }

        const stepFailures = evaluateProtocolExpectations({
          entryPoint,
          scenarioId: scenario.scenarioId,
          step,
          snapshot,
          verifiedEntryPoints: verifiedList,
        })
        failures.push(...stepFailures)

        stepResults.push({
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation: step.checkLocation,
          timestampMs: virtualNow,
          timestampIso: new Date(virtualNow).toISOString(),
          hadProtocolEvents: receivedFrames.length > framesBeforeStep || eofCount > eofsBeforeStep || (step.advanceMs ?? 0) > 0,
          verifiedEntryPoints: verifiedList,
          snapshot,
        })
      }
    })
  } finally {
    if (gatewayAbort) {
      gatewayAbort.abort()
      await gatewayPromise
    }
    for (const plugin of plugins.values()) {
      await plugin.cleanup()
    }
    plugins.clear()
    await endpoint.close()
    await rm(sandbox, { recursive: true, force: true })
    if (prevDisabled === undefined) delete process.env.AGENT_MONITOR_DISABLED
    else process.env.AGENT_MONITOR_DISABLED = prevDisabled
  }

  return {
    scenarioId: scenario.scenarioId,
    entryPoint,
    verifiedEntryPoints: sortedEntryPoints(verifiedEntryPoints),
    monitorProtocolVersion: scenario.monitorProtocolVersion,
    vendorMonitorCommit: scenario.vendorMonitorCommit,
    diagnostics: { ...core.diagnostics },
    steps: stepResults,
    failures,
  }
}

export async function assertOpenClawScenarioReplay(scenario, options = {}) {
  const result = await replayOpenClawScenario(scenario, options)
  if (result.failures.length > 0) {
    assert.fail(result.failures.map(f => f.message).join('\n'))
  }
  return result
}

async function mainCli() {
  const args = process.argv.slice(2)
  const emitIdx = args.indexOf('--emit-snapshots')
  if (emitIdx === -1 || !args[emitIdx + 1]) {
    process.stderr.write('Usage: node Tests/AgentMonitorTests/openclaw-native-replay.mjs --emit-snapshots <scenario.json>\n')
    process.exit(2)
  }
  const filePath = resolve(process.cwd(), args[emitIdx + 1])
  const scenario = JSON.parse(await readFile(filePath, 'utf8'))
  const result = await replayOpenClawScenario(scenario)
  if (result.failures.length > 0) {
    process.stderr.write(result.failures.map(f => f.message).join('\n') + '\n')
    process.exit(1)
  }
  process.stdout.write(JSON.stringify(result) + '\n')
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  await mainCli()
}
