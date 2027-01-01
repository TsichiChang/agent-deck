import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import { mkdtemp, readFile, rm } from 'node:fs/promises'
import { resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { apply as applyDshPlugin } from '../../Vendor/agent-monitor/src/adapters/dsh.js'
import { MonitorCore } from '../../Vendor/agent-monitor/src/core.js'
import { validReadModel } from '../../Vendor/agent-monitor/src/schema.js'
import { listen } from '../../Vendor/agent-monitor/src/transport.js'
import { validateScenario } from '../../scripts/testing/scenario-registry.mjs'

function formatDiagnosticPrefix({ entryPoint, scenarioId, stepId, turnId, checkLocation }) {
  const turnLabel = turnId ?? 'none'
  return `[entryPoint: ${entryPoint}] [scenario: ${scenarioId}] [step: ${stepId}] [turn: ${turnLabel}] [checkLocation: ${checkLocation}]`
}

function defaultEntryPointForScenario(scenario) {
  if (typeof scenario.entryPoint === 'string' && scenario.entryPoint.trim()) {
    return scenario.entryPoint.trim()
  }
  if (scenario.harness === 'dsh') return 'dsh_web_plugin'
  if (scenario.harness === 'dsh-desktop') return 'dsh_desktop_plugin'
  return 'dsh_web_plugin+dsh_desktop_plugin'
}

function requiredProfilesForScenario(scenario) {
  if (Array.isArray(scenario.dshProfiles) && scenario.dshProfiles.length > 0) {
    return [...scenario.dshProfiles]
  }
  const profiles = new Set()
  for (const s of scenario.initialSessions ?? []) {
    if (s.harness === 'dsh') profiles.add('web')
    else if (s.harness === 'dsh-desktop') profiles.add('desktop')
  }
  if (profiles.size === 0) {
    if (scenario.harness === 'dsh-desktop') profiles.add('desktop')
    else profiles.add('web')
  }
  return [...profiles]
}

function createReadStatusStream() {
  const queue = []
  let waitingConsumer = null
  let consumedResolve = null

  async function* follow(signal) {
    while (!signal?.aborted) {
      if (consumedResolve) {
        const done = consumedResolve
        consumedResolve = null
        done()
      }
      if (queue.length > 0) {
        yield queue.shift()
        continue
      }
      const next = await new Promise(resolveNext => {
        const onAbort = () => resolveNext(null)
        signal?.addEventListener('abort', onAbort, { once: true })
        waitingConsumer = value => {
          signal?.removeEventListener('abort', onAbort)
          resolveNext(value)
        }
      })
      if (next === null || signal?.aborted) return
      yield next
    }
  }

  async function push(frame) {
    const consumed = new Promise(resolveConsumed => {
      consumedResolve = resolveConsumed
    })
    if (waitingConsumer) {
      const deliver = waitingConsumer
      waitingConsumer = null
      deliver(frame)
    } else {
      queue.push(frame)
    }
    await consumed
  }

  return { follow, push }
}

function createDshProfileRuntime(profile, socketPath) {
  const bus = new EventEmitter()
  const sessions = new Map()
  const agents = new Map()
  let pendingRemoteEvents = []
  let gatewayError = null
  let gatewayPoll = null
  let disposePlugin = null
  let stopReads = null
  const readStream = createReadStatusStream()

  const prevSocket = process.env.AGENT_MONITOR_SOCKET
  const prevDisabled = process.env.AGENT_MONITOR_DISABLED
  const realSetInterval = globalThis.setInterval
  delete process.env.AGENT_MONITOR_DISABLED
  process.env.AGENT_MONITOR_SOCKET = socketPath

  try {
    globalThis.setInterval = (fn, ms, ...args) => {
      if (ms === 250) {
        gatewayPoll = () => fn(...args)
        return { unref() { return this }, ref() { return this } }
      }
      return realSetInterval(fn, ms, ...args)
    }

    applyDshPlugin({
      profileContext: { name: profile },
      agents: {
        list: () => [...agents.values()],
      },
      typertGateway: {
        getPendingRemoteEvents: () => {
          if (gatewayError) throw gatewayError
          return pendingRemoteEvents.map(item => ({ ...item }))
        },
      },
      on: (eventName, listener) => {
        bus.on(eventName, listener)
      },
      effect: start => {
        disposePlugin = start()
      },
      inject: (deps, start) => {
        if (Array.isArray(deps) && deps.includes('sessionStatus')) {
          start({
            sessionStatus: { follow: signal => readStream.follow(signal) },
            effect: effectStart => {
              stopReads = effectStart()
            },
          })
        }
      },
    })
  } finally {
    globalThis.setInterval = realSetInterval
    if (prevSocket === undefined) delete process.env.AGENT_MONITOR_SOCKET
    else process.env.AGENT_MONITOR_SOCKET = prevSocket
    if (prevDisabled !== undefined) process.env.AGENT_MONITOR_DISABLED = prevDisabled
  }

  return {
    profile,
    harness: profile === 'desktop' ? 'dsh-desktop' : 'dsh',
    adapterId: `${profile === 'desktop' ? 'dsh-desktop' : 'dsh'}-${process.pid}`,
    bus,
    sessions,
    agents,
    pollGateway() {
      gatewayPoll?.()
    },
    setGatewayPending(events) {
      gatewayError = null
      pendingRemoteEvents = Array.isArray(events) ? events.map(e => ({ ...e })) : []
      gatewayPoll?.()
    },
    setGatewayError(message) {
      gatewayError = new Error(message || 'Gateway unavailable')
      gatewayPoll?.()
    },
    async pushReadStatus(frame) {
      await readStream.push(frame)
    },
    async close() {
      stopReads?.()
      await disposePlugin?.()
    },
  }
}

function createObservedCore(getVirtualNow, monitorOptions = {}) {
  const core = new MonitorCore({
    now: getVirtualNow,
    ...monitorOptions,
  })
  const ingested = []
  const listeners = new Set()
  const eofListeners = new Set()
  let eofCount = 0

  const origIngest = core.ingest.bind(core)
  core.ingest = (input, connectionId = 'default') => {
    const res = origIngest(input, connectionId)
    ingested.push({ frame: input, connectionId })
    for (const fn of [...listeners]) fn(input, connectionId)
    return res
  }

  const origEof = core.eof.bind(core)
  core.eof = (connectionId = 'default') => {
    const res = origEof(connectionId)
    eofCount += 1
    for (const fn of [...eofListeners]) fn(connectionId)
    return res
  }

  function waitForFrame(predicate, timeoutMs = 3000, description = 'frame', fromIndex = 0) {
    const existing = ingested.slice(fromIndex).find(entry => predicate(entry.frame, entry.connectionId))
    if (existing) return Promise.resolve(existing)
    return new Promise((resolveWait, rejectWait) => {
      const timer = setTimeout(() => {
        listeners.delete(onFrame)
        rejectWait(new Error(`Timed out waiting for ${description} after ${timeoutMs}ms`))
      }, timeoutMs)
      function onFrame(frame, connectionId) {
        if (!predicate(frame, connectionId)) return
        clearTimeout(timer)
        listeners.delete(onFrame)
        resolveWait({ frame, connectionId })
      }
      listeners.add(onFrame)
    })
  }

  function waitForFrameCountAtLeast(minCount, timeoutMs = 2000) {
    if (ingested.length >= minCount) return Promise.resolve()
    return new Promise((resolveWait, rejectWait) => {
      const timer = setTimeout(() => {
        listeners.delete(onFrame)
        rejectWait(new Error(`Timed out waiting for frame count >= ${minCount} (got ${ingested.length})`))
      }, timeoutMs)
      function onFrame() {
        if (ingested.length < minCount) return
        clearTimeout(timer)
        listeners.delete(onFrame)
        resolveWait()
      }
      listeners.add(onFrame)
    })
  }

  async function settleQuiet(quietMs = 15, maxWaitMs = 500) {
    const start = performance.now()
    while (performance.now() - start < maxWaitMs) {
      const before = ingested.length
      await new Promise(r => setTimeout(r, quietMs))
      if (ingested.length === before) return
    }
  }

  function waitForEofCountAtLeast(minCount, timeoutMs = 2000) {
    if (eofCount >= minCount) return Promise.resolve()
    return new Promise((resolveWait, rejectWait) => {
      const timer = setTimeout(() => {
        eofListeners.delete(onEof)
        rejectWait(new Error(`Timed out waiting for EOF count >= ${minCount} (got ${eofCount})`))
      }, timeoutMs)
      function onEof() {
        if (eofCount < minCount) return
        clearTimeout(timer)
        eofListeners.delete(onEof)
        resolveWait()
      }
      eofListeners.add(onEof)
    })
  }

  return {
    core,
    ingested,
    getEofCount: () => eofCount,
    waitForFrame,
    waitForFrameCountAtLeast,
    settleQuiet,
    waitForEofCountAtLeast,
  }
}

function evaluateSingleSessionExpectation({
  expectSession,
  snapshot,
  entryPoint,
  scenarioId,
  step,
  stateSinceByStep,
}) {
  const failures = []
  const checkLocation = step.checkLocation ?? 'adapter_translation'
  const prefix = formatDiagnosticPrefix({
    entryPoint,
    scenarioId,
    stepId: step.stepId,
    turnId: step.turnId ?? null,
    checkLocation,
  })

  function check(field, expected, actual) {
    if (expected === undefined) return
    const equal = Array.isArray(expected) || (expected && typeof expected === 'object')
      ? JSON.stringify(expected) === JSON.stringify(actual)
      : expected === actual
    if (!equal) {
      failures.push({
        entryPoint,
        scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation,
        field,
        expected,
        actual,
        message: `${prefix} protocol.${field} mismatch: expected ${JSON.stringify(expected)}, actual ${JSON.stringify(actual)}`,
      })
    }
  }

  const session = snapshot.sessions.find(s => s.session_id === expectSession.sessionId)
  if (!session) {
    failures.push({
      entryPoint,
      scenarioId,
      stepId: step.stepId,
      turnId: step.turnId ?? null,
      checkLocation,
      field: 'sessionId',
      expected: expectSession.sessionId,
      actual: snapshot.sessions.map(s => s.session_id),
      message: `${prefix} expected session ${JSON.stringify(expectSession.sessionId)} in MonitorSnapshot, actual sessions: ${JSON.stringify(snapshot.sessions.map(s => s.session_id))}`,
    })
    return failures
  }

  const root = session.instances.find(i => i.instance_id === session.root_instance_id) ?? session.instances[0]
  const label = expectSession.sessionId
  check(`${label}.harness`, expectSession.harness, session.harness)
  check(`${label}.aggregatedState`, expectSession.aggregatedState, session.aggregated_state)
  check(`${label}.rootState`, expectSession.rootState, session.root_state)
  check(`${label}.rootReason`, expectSession.rootReason, session.root_reason)
  check(`${label}.lifecycle`, expectSession.lifecycle, root?.lifecycle)
  check(`${label}.turnGeneration`, expectSession.turnGeneration, root?.turn_generation)
  check(`${label}.pendingBlockerCount`, expectSession.pendingBlockerCount, root?.pending_blockers?.length ?? 0)
  if (expectSession.pendingBlockerKinds !== undefined) {
    const actualKinds = (root?.pending_blockers ?? []).map(b => b.kind).sort()
    const expectedKinds = [...expectSession.pendingBlockerKinds].sort()
    check(`${label}.pendingBlockerKinds`, expectedKinds, actualKinds)
  }
  if (expectSession.completionRead !== undefined) {
    check(`${label}.completionRead`, expectSession.completionRead, root?.metadata?.completion_read ?? false)
  }
  if (expectSession.stateSinceMatchesStep !== undefined) {
    const expectedSince = stateSinceByStep.get(`${expectSession.stateSinceMatchesStep}::${label}`)
    check(`${label}.stateSince`, expectedSince, root?.state_since)
  }
  if (expectSession.blindSpots !== undefined) {
    const actualSpots = [...(root?.blind_spots ?? [])].sort()
    const expectedSpots = [...expectSession.blindSpots].sort()
    check(`${label}.blindSpots`, expectedSpots, actualSpots)
  }
  if (expectSession.instanceCount !== undefined) {
    check(`${label}.instanceCount`, expectSession.instanceCount, session.instances.length)
  }
  if (expectSession.role !== undefined) {
    check(`${label}.role`, expectSession.role, root?.role ?? null)
  }
  if (expectSession.forkedFrom !== undefined) {
    check(`${label}.forkedFrom`, expectSession.forkedFrom, root?.forked_from ?? null)
  }
  if (expectSession.subagentInstanceId !== undefined) {
    const sub = session.instances.find(i => i.instance_id === expectSession.subagentInstanceId)
    check(`${label}.subagentParent`, expectSession.sessionId, sub?.parent_instance_id ?? null)
  }
  if (expectSession.archived !== undefined) {
    check(`${label}.archived`, expectSession.archived, Boolean(session.archived))
  }

  return failures
}

function evaluateProtocolExpectations({
  entryPoint,
  scenarioId,
  step,
  snapshot,
  stateSinceByStep,
}) {
  const expectProto = step.expect?.protocol
  if (!expectProto) return []

  const failures = []
  const checkLocation = step.checkLocation ?? 'adapter_translation'
  const prefix = formatDiagnosticPrefix({
    entryPoint,
    scenarioId,
    stepId: step.stepId,
    turnId: step.turnId ?? null,
    checkLocation,
  })

  if (expectProto.sessionCount !== undefined && expectProto.sessionCount !== snapshot.sessions.length) {
    failures.push({
      entryPoint,
      scenarioId,
      stepId: step.stepId,
      turnId: step.turnId ?? null,
      checkLocation,
      field: 'sessionCount',
      expected: expectProto.sessionCount,
      actual: snapshot.sessions.length,
      message: `${prefix} protocol.sessionCount mismatch: expected ${expectProto.sessionCount}, actual ${snapshot.sessions.length}`,
    })
  }

  if (expectProto.absentSessionIds !== undefined) {
    for (const absentId of expectProto.absentSessionIds) {
      if (snapshot.sessions.some(s => s.session_id === absentId)) {
        failures.push({
          entryPoint,
          scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation,
          field: 'absentSessionIds',
          expected: `absent ${absentId}`,
          actual: snapshot.sessions.map(s => s.session_id),
          message: `${prefix} session ${JSON.stringify(absentId)} must NOT be present in MonitorSnapshot`,
        })
      }
    }
  }

  if (expectProto.sessionId !== undefined) {
    failures.push(
      ...evaluateSingleSessionExpectation({
        expectSession: expectProto,
        snapshot,
        entryPoint,
        scenarioId,
        step,
        stateSinceByStep,
      }),
    )
  }

  if (Array.isArray(expectProto.sessions)) {
    for (const expectSession of expectProto.sessions) {
      failures.push(
        ...evaluateSingleSessionExpectation({
          expectSession,
          snapshot,
          entryPoint,
          scenarioId,
          step,
          stateSinceByStep,
        }),
      )
    }
  }

  return failures
}

export async function replayDshNativeScenario(scenario, options = {}) {
  const validationErrors = validateScenario(scenario)
  if (validationErrors.length > 0) {
    throw new Error(`Invalid scenario ${scenario?.scenarioId ?? 'unknown'}: ${validationErrors.join('; ')}`)
  }

  const entryPoint = defaultEntryPointForScenario(scenario)
  const profiles = requiredProfilesForScenario(scenario)
  const baseMs = Date.parse(scenario.baseTime)
  let virtualNow = baseMs
  const getVirtualNow = () => virtualNow

  const RealDate = globalThis.Date
  class DeterministicDate extends RealDate {
    constructor(...args) {
      if (args.length === 0) super(getVirtualNow())
      else super(...args)
    }
    static now() {
      return getVirtualNow()
    }
  }
  globalThis.Date = DeterministicDate

  const socketDir = await mkdtemp('/tmp/dsh-replay-')
  const socketPath = `${socketDir}/ingest.sock`

  let observed = createObservedCore(getVirtualNow, options.monitorOptions)
  let listener = await listen(observed.core, { path: socketPath })
  const runtimes = new Map()
  const stepResults = []
  const failures = []
  const stateSinceByStep = new Map()

  try {
    // Mount the REAL bundled Vendor/agent-monitor/src/adapters/dsh.js plugin for each declared profile.
    for (const profile of profiles) {
      const runtime = createDshProfileRuntime(profile, socketPath)
      runtimes.set(profile, runtime)
      await observed.waitForFrame(
        frame => frame.adapter_id === runtime.adapterId && frame.type === 'adapter.sync_end',
        3000,
        `${profile} initial adapter.sync_end`,
      )
    }

    for (const step of scenario.steps) {
      if (typeof step.advanceMs === 'number' && step.advanceMs > 0) {
        virtualNow += step.advanceMs
        observed.core.tick()
      }

      const dshEvents = Array.isArray(step.dshEvents) ? step.dshEvents : []
      let expectedFrameIncrease = 0

      for (const ev of dshEvents) {
        if (ev.kind === 'monitor_restart') {
          await listener.close()
          observed = createObservedCore(getVirtualNow, options.monitorOptions)
          listener = await listen(observed.core, { path: socketPath })
          for (const runtime of runtimes.values()) {
            await observed.waitForFrame(
              frame => frame.adapter_id === runtime.adapterId && frame.type === 'adapter.sync_end',
              4000,
              `${runtime.profile} post-restart adapter.sync_end`,
            )
          }
          continue
        }

        if (ev.kind === 'disconnect_plugin') {
          const eofBefore = observed.getEofCount()
          await listener.close()
          listener = null
          await observed.waitForEofCountAtLeast(eofBefore + 1, 2000)
          continue
        }

        if (ev.kind === 'reconnect_plugin') {
          const fromIdx = observed.ingested.length
          if (!listener) {
            listener = await listen(observed.core, { path: socketPath })
          }
          const targetProfiles = ev.profile ? [ev.profile] : [...runtimes.keys()]
          for (const prof of targetProfiles) {
            const rt = runtimes.get(prof)
            if (!rt) continue
            await observed.waitForFrame(
              frame => frame.adapter_id === rt.adapterId && frame.type === 'adapter.sync_end',
              4000,
              `${prof} reconnect adapter.sync_end`,
              fromIdx,
            )
          }
          continue
        }

        const profile = ev.profile ?? profiles[0]
        const runtime = runtimes.get(profile)
        if (!runtime) {
          throw new Error(
            `${formatDiagnosticPrefix({
              entryPoint,
              scenarioId: scenario.scenarioId,
              stepId: step.stepId,
              turnId: step.turnId ?? null,
              checkLocation: step.checkLocation,
            })} unknown profile ${JSON.stringify(profile)}; active profiles: [${[...runtimes.keys()].join(', ')}]`,
          )
        }

        switch (ev.kind) {
          case 'agent_created': {
            const session = {
              id: ev.sessionId,
              header: ev.header ?? {},
              firstLiveSeq: ev.firstLiveSeq ?? 1,
            }
            const agent = {
              id: ev.sessionId,
              session,
              status: ev.status ?? 'idle',
            }
            runtime.sessions.set(ev.sessionId, session)
            runtime.agents.set(ev.sessionId, agent)
            const countBefore = observed.ingested.length
            runtime.bus.emit('agent/created', { agent })
            expectedFrameIncrease = ev.status === 'running' ? 2 : 1
            await observed.waitForFrameCountAtLeast(countBefore + expectedFrameIncrease)
            break
          }

          case 'turn_start': {
            const session = runtime.sessions.get(ev.sessionId)
            const countBefore = observed.ingested.length
            const seq = ev.seq ?? session?.firstLiveSeq ?? 1
            runtime.bus.emit('session/event', session, {
              type: 'turn/start',
              seq,
              data: { turn: ev.turn },
            })
            if (session && seq >= session.firstLiveSeq) {
              await observed.waitForFrameCountAtLeast(countBefore + 1)
            }
            break
          }

          case 'turn_end': {
            const session = runtime.sessions.get(ev.sessionId)
            const countBefore = observed.ingested.length
            const seq = ev.seq ?? session?.firstLiveSeq ?? 1
            const reasonKind = ev.reasonKind ?? 'completed'
            runtime.bus.emit('session/event', session, {
              type: 'turn/end',
              seq,
              data: { turn: ev.turn, reason: { kind: reasonKind } },
            })
            const shouldEmit =
              ev.expectNoFrame !== true &&
              session &&
              seq >= session.firstLiveSeq &&
              reasonKind !== 'interrupted' &&
              reasonKind !== 'forked'
            if (shouldEmit) {
              await observed.waitForFrameCountAtLeast(countBefore + 1)
            }
            break
          }

          case 'session_event_raw': {
            const session = runtime.sessions.get(ev.sessionId)
            runtime.bus.emit('session/event', session, {
              type: ev.eventType,
              seq: ev.seq ?? (session?.firstLiveSeq ?? 1),
              data: ev.data ?? {},
            })
            break
          }

          case 'agent_error': {
            const agent = runtime.agents.get(ev.sessionId)
            const countBefore = observed.ingested.length
            runtime.bus.emit('agent/error', { agent, turn: ev.turn })
            if (ev.expectNoFrame !== true) {
              await observed.waitForFrameCountAtLeast(countBefore + 1)
            }
            break
          }

          case 'agent_disposed': {
            const agent = runtime.agents.get(ev.sessionId)
            const countBefore = observed.ingested.length
            runtime.bus.emit('agent/disposed', { agent })
            runtime.agents.delete(ev.sessionId)
            runtime.sessions.delete(ev.sessionId)
            if (ev.expectNoFrame !== true) {
              await observed.waitForFrameCountAtLeast(countBefore + 1)
            }
            break
          }

          case 'gateway_pending': {
            const countBefore = observed.ingested.length
            runtime.setGatewayPending(ev.events ?? [])
            if (typeof ev.expectedFrames === 'number' && ev.expectedFrames > 0) {
              await observed.waitForFrameCountAtLeast(countBefore + ev.expectedFrames)
            }
            break
          }

          case 'gateway_error': {
            runtime.setGatewayError(ev.message)
            break
          }

          case 'session_read_status': {
            const countBefore = observed.ingested.length
            const frameType = ev.frameType ?? 'changed'
            const frame = frameType === 'baseline'
              ? { type: 'baseline', items: ev.items ?? [] }
              : { type: 'changed', state: ev.state }
            await runtime.pushReadStatus(frame)
            if (ev.expectedFrames && ev.expectedFrames > 0) {
              await observed.waitForFrameCountAtLeast(countBefore + ev.expectedFrames)
            }
            break
          }

          default:
            throw new Error(`Unsupported DSH native event kind: ${JSON.stringify(ev.kind)}`)
        }
      }

      if (dshEvents.length > 0) {
        await observed.settleQuiet(12, 300)
      }

      // Tick after frame ingestion if requested or after disconnect grace advance.
      if (step.tickAfterEvents === true) {
        observed.core.tick()
      }

      const snapshot = observed.core.snapshot()
      for (const s of snapshot.sessions) {
        const root = s.instances.find(i => i.instance_id === s.root_instance_id) ?? s.instances[0]
        if (root?.state_since) {
          stateSinceByStep.set(`${step.stepId}::${s.session_id}`, root.state_since)
        }
      }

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
        stateSinceByStep,
      })
      failures.push(...stepFailures)

      stepResults.push({
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation: step.checkLocation,
        timestampMs: virtualNow,
        timestampIso: new RealDate(virtualNow).toISOString(),
        hadNativeEvents: dshEvents.length > 0 || step.tickAfterEvents === true,
        snapshot,
      })
    }

    return {
      entryPoint,
      scenarioId: scenario.scenarioId,
      monitorProtocolVersion: scenario.monitorProtocolVersion,
      vendorMonitorCommit: scenario.vendorMonitorCommit,
      profiles,
      diagnostics: { ...observed.core.diagnostics },
      steps: stepResults,
      failures,
    }
  } finally {
    for (const runtime of runtimes.values()) {
      await runtime.close().catch(() => {})
    }
    if (listener) {
      await listener.close().catch(() => {})
    }
    globalThis.Date = RealDate
    await rm(socketDir, { recursive: true, force: true }).catch(() => {})
  }
}

export async function assertDshNativeScenarioReplay(scenario, options = {}) {
  const result = await replayDshNativeScenario(scenario, options)
  if (result.failures.length > 0) {
    assert.fail(result.failures.map(f => f.message).join('\n'))
  }
  return result
}

async function mainCli() {
  const args = process.argv.slice(2)
  const emitIdx = args.indexOf('--emit-snapshots')
  if (emitIdx === -1 || !args[emitIdx + 1]) {
    process.stderr.write(
      'Usage: node Tests/AgentMonitorTests/dsh-native-replay.mjs --emit-snapshots <scenario.json>\n',
    )
    process.exit(2)
  }
  const filePath = resolve(process.cwd(), args[emitIdx + 1])
  const scenario = JSON.parse(await readFile(filePath, 'utf8'))
  const result = await replayDshNativeScenario(scenario)
  if (result.failures.length > 0) {
    process.stderr.write(result.failures.map(f => f.message).join('\n') + '\n')
    process.exit(1)
  }
  process.stdout.write(JSON.stringify(result) + '\n')
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  await mainCli()
}
