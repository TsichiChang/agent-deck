import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { createPiObserver } from '../../Vendor/agent-monitor/src/adapters/pi/observer.js'
import { MonitorCore } from '../../Vendor/agent-monitor/src/core.js'
import { validReadModel } from '../../Vendor/agent-monitor/src/schema.js'
import { encodeFrame } from '../../Vendor/agent-monitor/src/wire.js'
import { validateScenario } from '../../scripts/testing/scenario-registry.mjs'
import { isClaudeNativeScenario, replayClaudeCodeScenario } from './claude-code-replay.mjs'
import { translateHermesNativeScenario } from './hermes-adapter-bridge.mjs'

function formatEntryLabel(scenario) {
  if (!scenario) return null
  if (scenario.entryPointId) {
    return `${scenario.harness}:${scenario.entryPointId}`
  }
  if (scenario.entryPoint) {
    return scenario.entryPoint
  }
  return scenario.entryMethod ?? 'protocol'
}

function formatDiagnosticPrefix({ entryLabel, entryPoint, entryMethod, scenarioId, stepId, turnId, checkLocation }) {
  const label = entryLabel ?? entryPoint ?? entryMethod ?? 'protocol'
  const turnLabel = turnId ?? 'none'
  return `[entry: ${label}] [scenario: ${scenarioId}] [step: ${stepId}] [turn: ${turnLabel}] [checkLocation: ${checkLocation}]`
}

function defaultSessionMeta(scenario, instanceId) {
  const sessions = Array.isArray(scenario.initialSessions) ? scenario.initialSessions : []
  return (
    sessions.find(s => s.instanceId === instanceId || s.sessionId === instanceId) ??
    sessions[0] ?? {
      harness: scenario.harness,
      adapterId: `${scenario.harness}-protocol-replay`,
      sourceKind: 'daemon',
    }
  )
}

function withVirtualDateNow(virtualNow, fn) {
  const originalNow = Date.now
  Date.now = () => virtualNow
  try {
    return fn()
  } finally {
    Date.now = originalNow
  }
}

function createPiNativeObserverEntry(initSession) {
  const cfg = initSession?.nativeObserver
  if (!cfg) return null
  const processInfo = cfg.processStartedAt
    ? {
        pid: cfg.pid,
        started_at: cfg.processStartedAt,
        shared: cfg.processShared === true,
      }
    : undefined
  const observer = createPiObserver({
    pid: cfg.pid,
    sessionId: cfg.nativeSessionId,
    process: processInfo,
    cwd: initSession.cwd,
    title: initSession.title,
    model: cfg.model ? { id: cfg.model } : undefined,
    mode: cfg.mode ?? 'tui',
    hasUI: cfg.hasUI ?? true,
    sourceKind: initSession.sourceKind ?? 'extension',
  })
  if (!observer) {
    throw new Error(
      `Failed to initialize Pi observer for session ${JSON.stringify(initSession.sessionId)}`,
    )
  }
  return {
    sessionId: initSession.sessionId,
    observer,
    source: observer.source,
    connectionId: `conn:${observer.source.adapter_id}`,
    epoch: `epoch:${observer.source.adapter_id}`,
    connected: false,
    lastStepId: null,
  }
}

function evaluateAdapterExpectations({
  entryLabel,
  entryMethod,
  scenarioId,
  step,
  emittedBySession,
  observerEntry,
  turnIdsByStepAndSession,
}) {
  const expectAdapter = step.expect?.adapter
  if (!expectAdapter) return []

  const failures = []
  const checkLocation = 'adapter_translation'
  const prefix = formatDiagnosticPrefix({
    entryLabel,
    entryMethod,
    scenarioId,
    stepId: step.stepId,
    turnId: step.turnId ?? null,
    checkLocation,
  })

  function check(field, expected, actual) {
    if (expected === undefined) return
    const eq = JSON.stringify(expected) === JSON.stringify(actual)
    if (!eq) {
      failures.push({
        entry: entryLabel ?? null,
        entryMethod,
        scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation,
        field,
        expected,
        actual,
        message: `${prefix} adapter.${field} mismatch: expected ${JSON.stringify(expected)}, actual ${JSON.stringify(actual)}`,
      })
    }
  }

  const sessionId = expectAdapter.sessionId
  const emitted = sessionId ? (emittedBySession.get(sessionId) ?? []) : [...emittedBySession.values()].flat()

  check('sourceKind', expectAdapter.sourceKind, observerEntry?.source?.source_kind)
  if (expectAdapter.adapterIdPrefix !== undefined) {
    const actualId = observerEntry?.source?.adapter_id ?? ''
    if (!actualId.startsWith(expectAdapter.adapterIdPrefix)) {
      failures.push({
        entry: entryLabel ?? null,
        entryMethod,
        scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation,
        field: 'adapterIdPrefix',
        expected: expectAdapter.adapterIdPrefix,
        actual: actualId,
        message: `${prefix} adapter.adapterIdPrefix mismatch: expected prefix ${JSON.stringify(expectAdapter.adapterIdPrefix)}, actual ${JSON.stringify(actualId)}`,
      })
    }
  }

  check('emittedCount', expectAdapter.emittedCount, emitted.length)
  if (Array.isArray(expectAdapter.emittedTypes)) {
    check('emittedTypes', expectAdapter.emittedTypes, emitted.map(m => m.type))
  }

  if (expectAdapter.firstPayloadMatches && typeof expectAdapter.firstPayloadMatches === 'object') {
    const firstPayload = emitted[0]?.payload ?? null
    for (const [k, v] of Object.entries(expectAdapter.firstPayloadMatches)) {
      check(`firstPayload.${k}`, v, firstPayload?.[k])
    }
  }

  if (Array.isArray(expectAdapter.blindSpotsIncludes)) {
    const observedSpots = new Set([
      ...(observerEntry?.observer?.defaultBlindSpots ?? []),
      ...emitted.flatMap(m => (Array.isArray(m.payload?.blind_spots) ? m.payload.blind_spots : [])),
    ])
    for (const spot of expectAdapter.blindSpotsIncludes) {
      if (!observedSpots.has(spot)) {
        failures.push({
          entry: entryLabel ?? null,
          entryMethod,
          scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation,
          field: 'blindSpotsIncludes',
          expected: spot,
          actual: [...observedSpots],
          message: `${prefix} adapter.blindSpotsIncludes missing ${JSON.stringify(spot)}; actual=${JSON.stringify([...observedSpots])}`,
        })
      }
    }
  }

  if (expectAdapter.sameTurnIdAsStep !== undefined && sessionId) {
    const expectedTurnId = turnIdsByStepAndSession.get(`${expectAdapter.sameTurnIdAsStep}::${sessionId}`)
    const actualTurnIds = emitted
      .map(m => m.payload?.turn_id)
      .filter(id => typeof id === 'string' && id.length > 0)
    if (!expectedTurnId || actualTurnIds.length === 0 || actualTurnIds.some(id => id !== expectedTurnId)) {
      failures.push({
        entry: entryLabel ?? null,
        entryMethod,
        scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation,
        field: 'sameTurnIdAsStep',
        expected: expectedTurnId ?? `turn_id from ${expectAdapter.sameTurnIdAsStep}`,
        actual: actualTurnIds,
        message: `${prefix} adapter.sameTurnIdAsStep mismatch: expected all emitted turn_ids to equal ${JSON.stringify(expectedTurnId)}, actual ${JSON.stringify(actualTurnIds)}`,
      })
    }
  }

  return failures
}

function evaluateProtocolExpectations({
  entryLabel,
  entryMethod,
  scenarioId,
  step,
  snapshot,
  stepNativeFrameCount,
  stepProbes,
}) {
  const expectProto = step.expect?.protocol
  if (!expectProto) return []

  const failures = []
  const checkLocation = step.checkLocation === 'adapter_translation' ? 'adapter_translation' : 'protocol_reduction'
  const prefix = formatDiagnosticPrefix({
    entryLabel,
    entryMethod,
    scenarioId,
    stepId: step.stepId,
    turnId: step.turnId ?? null,
    checkLocation,
  })

  function check(field, expected, actual) {
    if (expected === undefined) return
    const equal = typeof expected === 'object' && expected !== null
      ? JSON.stringify(expected) === JSON.stringify(actual)
      : expected === actual
    if (!equal) {
      failures.push({
        entry: entryLabel ?? null,
        entryMethod,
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

  if (expectProto.sessionCount !== undefined) {
    check('sessionCount', expectProto.sessionCount, snapshot.sessions.length)
  }

  if (expectProto.nativeFrameCount !== undefined) {
    check('nativeFrameCount', expectProto.nativeFrameCount, stepNativeFrameCount ?? 0)
  }

  if (expectProto.nonInteractiveProbesAllRejected === true) {
    const leaked = (stepProbes ?? []).filter(p => p.hooksRegistered > 0 || p.framesEmitted > 0)
    check('nonInteractiveProbesAllRejected', [], leaked)
  }

  if (expectProto.sessionId !== undefined) {
    const session = snapshot.sessions.find(s => s.session_id === expectProto.sessionId)
    if (!session) {
      failures.push({
        entry: entryLabel ?? null,
        entryMethod,
        scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation,
        field: 'sessionId',
        expected: expectProto.sessionId,
        actual: snapshot.sessions.map(s => s.session_id),
        message: `${prefix} expected session ${JSON.stringify(expectProto.sessionId)} in MonitorSnapshot, actual sessions: ${JSON.stringify(snapshot.sessions.map(s => s.session_id))}`,
      })
      return failures
    }

    const root = session.instances.find(i => i.instance_id === session.root_instance_id) ?? session.instances[0]
    check('aggregatedState', expectProto.aggregatedState, session.aggregated_state)
    check('rootState', expectProto.rootState, session.root_state)
    check('rootReason', expectProto.rootReason, session.root_reason)
    check('lifecycle', expectProto.lifecycle, root?.lifecycle)
    check('turnGeneration', expectProto.turnGeneration, root?.turn_generation)
    check('pendingBlockerCount', expectProto.pendingBlockerCount, root?.pending_blockers?.length ?? 0)
    const aggregatedPendingBlockers = session.instances.reduce(
      (sum, inst) => sum + (inst.lifecycle === 'alive' ? (inst.pending_blockers?.length ?? 0) : 0),
      0,
    )
    check('aggregatedPendingBlockerCount', expectProto.aggregatedPendingBlockerCount, aggregatedPendingBlockers)
    check('errorMessage', expectProto.errorMessage, root?.error_message ?? null)
    check('errorCode', expectProto.errorCode, root?.error_code ?? null)
    check('archived', expectProto.archived, Boolean(session.archived))
    if (Array.isArray(expectProto.blindSpotsIncludes)) {
      const actualSpots = Array.isArray(root?.blind_spots) ? root.blind_spots : []
      for (const spot of expectProto.blindSpotsIncludes) {
        if (!actualSpots.includes(spot)) {
          failures.push({
            entry: entryLabel ?? null,
            entryMethod,
            scenarioId,
            stepId: step.stepId,
            turnId: step.turnId ?? null,
            checkLocation,
            field: 'blindSpotsIncludes',
            expected: spot,
            actual: actualSpots,
            message: `${prefix} protocol.blindSpotsIncludes missing ${JSON.stringify(spot)}; actual=${JSON.stringify(actualSpots)}`,
          })
        }
      }
    }
    check('instanceCount', expectProto.instanceCount, session.instances.length)
    check('attentionInstances', expectProto.attentionInstances, session.attention_instances)
    if (Array.isArray(expectProto.blindSpots)) {
      const actualBlindSpots = [...new Set(root?.blind_spots ?? [])].sort()
      const expectedBlindSpots = [...new Set(expectProto.blindSpots)].sort()
      check('blindSpots', expectedBlindSpots, actualBlindSpots)
    }
  }

  return failures
}

export function replayScenarioInMonitor(scenario, options = {}) {
  const validationErrors = validateScenario(scenario)
  if (validationErrors.length > 0) {
    throw new Error(`Invalid scenario ${scenario?.scenarioId ?? 'unknown'}: ${validationErrors.join('; ')}`)
  }

  const entryLabel = formatEntryLabel(scenario)
  const hasNativeEvents = scenario.steps.some(
    s => Array.isArray(s.nativeEvents) && s.nativeEvents.length > 0,
  )
  let nativeTranslation = null
  let nativeStepsById = null
  if (hasNativeEvents && scenario.harness === 'hermes' && scenario.entryMethod === 'plugin') {
    nativeTranslation = translateHermesNativeScenario(scenario)
    nativeStepsById = new Map(nativeTranslation.steps.map(s => [s.stepId, s]))
  }
  const baseMs = Date.parse(scenario.baseTime)
  let virtualNow = baseMs
  const core = new MonitorCore({
    now: () => virtualNow,
    ...(options.monitorOptions ?? {}),
  })

  const seqByAdapter = new Map()
  const piObserversBySession = new Map()
  for (const initSession of scenario.initialSessions ?? []) {
    if ((initSession.harness ?? scenario.harness) === 'pi' && initSession.nativeObserver) {
      const entry = createPiNativeObserverEntry(initSession)
      if (entry) {
        piObserversBySession.set(initSession.sessionId, entry)
      }
    }
  }

  const adapterEvidenceBySession = new Map()
  const turnIdsByStepAndSession = new Map()
  const stepResults = []
  const failures = []

  function recordAdapterEvidence(sessionId, { sourceKind, adapterId, stepId, type }) {
    let rec = adapterEvidenceBySession.get(sessionId)
    if (!rec) {
      rec = {
        sessionId,
        sourceKinds: new Set(),
        adapterIds: new Set(),
        stepIds: [],
        emittedTypes: [],
        nativeFrameCount: 0,
      }
      adapterEvidenceBySession.set(sessionId, rec)
    }
    if (sourceKind) rec.sourceKinds.add(sourceKind)
    if (adapterId) rec.adapterIds.add(adapterId)
    if (stepId) rec.stepIds.push(stepId)
    if (type) rec.emittedTypes.push(type)
    rec.nativeFrameCount += 1
  }

  function ingestEncodedFrame({ frameInput, connectionId, step, idx, checkLocation }) {
    const encoded = encodeFrame(frameInput)
    if (!encoded) {
      const prefix = formatDiagnosticPrefix({
        entryLabel,
        entryMethod: scenario.entryMethod,
        scenarioId: scenario.scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation,
      })
      failures.push({
        entry: entryLabel,
        entryMethod: scenario.entryMethod,
        scenarioId: scenario.scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation,
        field: 'frame',
        expected: 'valid v1 protocol frame',
        actual: frameInput,
        message: `${prefix} failed to encode v1 protocol frame for event[${idx}] type=${frameInput.type}`,
      })
      return false
    }

    const beforeDiag = { ...core.diagnostics }
    core.ingest(JSON.parse(encoded), connectionId)
    for (const [diagKey, count] of Object.entries(core.diagnostics)) {
      if (count > (beforeDiag[diagKey] ?? 0) && diagKey !== 'cycle_rejected') {
        const prefix = formatDiagnosticPrefix({
          entryLabel,
          entryMethod: scenario.entryMethod,
          scenarioId: scenario.scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation,
        })
        failures.push({
          entry: entryLabel,
          entryMethod: scenario.entryMethod,
          scenarioId: scenario.scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation,
          field: 'diagnostics',
          expected: 'no protocol parse/validation diagnostic error',
          actual: diagKey,
          message: `${prefix} MonitorCore rejected frame event[${idx}] with diagnostic=${diagKey}`,
        })
      }
    }
    return true
  }

  function ensureObserverConnected(entry, step, eventIndex) {
    if (entry.connected) return
    const nextSeq = (seqByAdapter.get(entry.source.adapter_id) ?? 0) + 1
    seqByAdapter.set(entry.source.adapter_id, nextSeq)
    const helloFrame = {
      protocol_version: scenario.monitorProtocolVersion ?? '1.0',
      event_id: `evt:${scenario.scenarioId}:${step.stepId}:hello:${eventIndex}`,
      adapter_id: entry.source.adapter_id,
      harness: entry.source.harness,
      source_kind: entry.source.source_kind,
      occurred_at: new Date(virtualNow).toISOString(),
      seq: nextSeq,
      type: 'adapter.hello',
      payload: {
        connection_mode: 'persistent',
        adapter_epoch: entry.epoch,
        default_blind_spots: entry.observer.defaultBlindSpots,
      },
    }
    ingestEncodedFrame({
      frameInput: helloFrame,
      connectionId: entry.connectionId,
      step,
      idx: eventIndex,
      checkLocation: 'adapter_translation',
    })
    entry.connected = true
  }

  for (const step of scenario.steps) {
    const revisionBefore = core.revision
    const virtualBefore = virtualNow
    if (typeof step.advanceMs === 'number' && step.advanceMs > 0) {
      virtualNow += step.advanceMs
      core.tick()
    }

    const emittedBySession = new Map()
    let emittedNativeCount = 0
    let stepNativeFrameCount = 0
    let stepHadEof = false

    const nativeStep = nativeStepsById?.get(step.stepId)
    if (nativeStep && Array.isArray(nativeStep.events)) {
      for (let idx = 0; idx < nativeStep.events.length; idx += 1) {
        const nativeEv = nativeStep.events[idx]
        if (nativeEv.kind === 'advance') {
          if (typeof nativeEv.advanceMs === 'number' && nativeEv.advanceMs > 0) {
            virtualNow += nativeEv.advanceMs
            core.tick()
          }
          continue
        }
        if (nativeEv.kind === 'eof') {
          core.eof(nativeEv.connectionId)
          stepHadEof = true
          continue
        }
        if (nativeEv.kind === 'frame') {
          stepNativeFrameCount += 1
          const beforeDiag = { ...core.diagnostics }
          core.ingest(nativeEv.frame, nativeEv.connectionId)
          for (const [diagKey, count] of Object.entries(core.diagnostics)) {
            if (count > (beforeDiag[diagKey] ?? 0) && diagKey !== 'cycle_rejected') {
              const prefix = formatDiagnosticPrefix({
                entryLabel,
                entryMethod: scenario.entryMethod,
                scenarioId: scenario.scenarioId,
                stepId: step.stepId,
                turnId: step.turnId ?? null,
                checkLocation: 'adapter_translation',
              })
              failures.push({
                entry: entryLabel,
                entryMethod: scenario.entryMethod,
                scenarioId: scenario.scenarioId,
                stepId: step.stepId,
                turnId: step.turnId ?? null,
                checkLocation: 'adapter_translation',
                field: 'diagnostics',
                expected: 'no protocol parse/validation diagnostic error',
                actual: diagKey,
                message: `${prefix} MonitorCore rejected native adapter frame[${idx}] (${nativeEv.frame?.type}) with diagnostic=${diagKey}`,
              })
            }
          }
        }
      }
    } else {
      const nativeEvents = Array.isArray(step.nativeEvents) ? step.nativeEvents : []
      for (let idx = 0; idx < nativeEvents.length; idx += 1) {
        const item = nativeEvents[idx]
        const targetSessionId = item.sessionId ?? scenario.initialSessions[0]?.sessionId
        const entry = piObserversBySession.get(targetSessionId)
        if (!entry) {
          const prefix = formatDiagnosticPrefix({
            entryLabel,
            entryMethod: scenario.entryMethod,
            scenarioId: scenario.scenarioId,
            stepId: step.stepId,
            turnId: step.turnId ?? null,
            checkLocation: 'adapter_translation',
          })
          failures.push({
            entry: entryLabel,
            entryMethod: scenario.entryMethod,
            scenarioId: scenario.scenarioId,
            stepId: step.stepId,
            turnId: step.turnId ?? null,
            checkLocation: 'adapter_translation',
            field: 'nativeObserver',
            expected: `Pi observer for session ${targetSessionId}`,
            actual: null,
            message: `${prefix} no native Pi observer configured for session ${JSON.stringify(targetSessionId)}`,
          })
          continue
        }

        const rawMessages = withVirtualDateNow(virtualNow, () => entry.observer.observe(item.event))
        const bucket = emittedBySession.get(targetSessionId) ?? []
        emittedBySession.set(targetSessionId, bucket)

        for (let mIdx = 0; mIdx < rawMessages.length; mIdx += 1) {
          const msg = rawMessages[mIdx]
          ensureObserverConnected(entry, step, idx)

          let occurredAt
          if (typeof item.occurred_at === 'string') {
            occurredAt = item.occurred_at
          } else if (typeof item.occurredAtOffsetMs === 'number') {
            occurredAt = new Date(baseMs + item.occurredAtOffsetMs).toISOString()
          } else {
            occurredAt = new Date(virtualNow).toISOString()
          }

          const stamped = { ...msg, occurred_at: occurredAt }
          bucket.push(stamped)
          emittedNativeCount += 1

          if (typeof stamped.payload?.turn_id === 'string' && stamped.payload.turn_id.length > 0) {
            const stepKey = `${step.stepId}::${targetSessionId}`
            if (!turnIdsByStepAndSession.has(stepKey)) {
              turnIdsByStepAndSession.set(stepKey, stamped.payload.turn_id)
            }
          }

          const nextSeq = (seqByAdapter.get(entry.source.adapter_id) ?? 0) + 1
          seqByAdapter.set(entry.source.adapter_id, nextSeq)
          const frameInput = {
            protocol_version: scenario.monitorProtocolVersion ?? '1.0',
            event_id: `evt:${scenario.scenarioId}:${step.stepId}:native:${idx}:${mIdx}`,
            adapter_id: entry.source.adapter_id,
            harness: entry.source.harness,
            source_kind: entry.source.source_kind,
            occurred_at: occurredAt,
            seq: nextSeq,
            type: stamped.type,
            instance_id: stamped.instance_id,
            payload: stamped.payload ?? {},
          }
          const ok = ingestEncodedFrame({
            frameInput,
            connectionId: entry.connectionId,
            step,
            idx,
            checkLocation: 'adapter_translation',
          })
          if (ok) {
            entry.lastStepId = step.stepId
            recordAdapterEvidence(stamped.instance_id ?? targetSessionId, {
              sourceKind: entry.source.source_kind,
              adapterId: entry.source.adapter_id,
              stepId: step.stepId,
              type: stamped.type,
            })
          }
        }
      }
    }

    if (step.connectionAction) {
      const action = step.connectionAction
      const targetSessionId = action.sessionId ?? scenario.initialSessions[0]?.sessionId
      const entry = piObserversBySession.get(targetSessionId)
      if ((action.kind === 'eof' || action.kind === 'disconnect') && entry) {
        core.eof(entry.connectionId)
        entry.connected = false
        stepHadEof = true
      }
    }

    const events = Array.isArray(step.protocolEvents) ? step.protocolEvents : []
    for (let idx = 0; idx < events.length; idx += 1) {
      const ev = events[idx]
      const sessionMeta = defaultSessionMeta(scenario, ev.instance_id)
      const adapterId = ev.adapter_id ?? sessionMeta.adapterId ?? `${scenario.harness}-protocol-replay`
      const harness = ev.harness ?? sessionMeta.harness ?? scenario.harness
      const sourceKind = ev.source_kind ?? sessionMeta.sourceKind ?? 'daemon'
      const connectionId = ev.connection_id ?? `conn:${adapterId}`

      let occurredAt
      if (typeof ev.occurred_at === 'string') {
        occurredAt = ev.occurred_at
      } else if (typeof ev.occurredAtOffsetMs === 'number') {
        occurredAt = new Date(baseMs + ev.occurredAtOffsetMs).toISOString()
      } else {
        occurredAt = new Date(virtualNow).toISOString()
      }

      const frameInput = {
        protocol_version: scenario.monitorProtocolVersion ?? '1.0',
        event_id: `evt:${scenario.scenarioId}:${step.stepId}:${idx}`,
        adapter_id: adapterId,
        harness,
        source_kind: sourceKind,
        occurred_at: occurredAt,
        type: ev.type,
        payload: ev.payload ?? {},
      }
      if (ev.instance_id !== undefined) {
        frameInput.instance_id = ev.instance_id
      }
      if (ev.useSequence !== false) {
        const nextSeq = (seqByAdapter.get(adapterId) ?? 0) + 1
        seqByAdapter.set(adapterId, nextSeq)
        frameInput.seq = nextSeq
      }

      ingestEncodedFrame({
        frameInput,
        connectionId,
        step,
        idx,
        checkLocation: 'protocol_reduction',
      })
    }

    const snapshot = core.snapshot()
    if (!validReadModel(snapshot)) {
      const prefix = formatDiagnosticPrefix({
        entryLabel,
        entryMethod: scenario.entryMethod,
        scenarioId: scenario.scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation: 'protocol_reduction',
      })
      failures.push({
        entry: entryLabel,
        entryMethod: scenario.entryMethod,
        scenarioId: scenario.scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation: 'protocol_reduction',
        field: 'readModelSchema',
        expected: 'valid v1 MonitorSnapshot read-model',
        actual: 'invalid_read_model',
        message: `${prefix} MonitorCore emitted invalid v1 MonitorSnapshot read-model`,
      })
    }

    const targetAdapterSession = step.expect?.adapter?.sessionId ?? scenario.initialSessions[0]?.sessionId
    const adapterFailures = evaluateAdapterExpectations({
      entryLabel,
      entryMethod: scenario.entryMethod,
      scenarioId: scenario.scenarioId,
      step,
      emittedBySession,
      observerEntry: piObserversBySession.get(targetAdapterSession),
      turnIdsByStepAndSession,
    })
    failures.push(...adapterFailures)

    const stepFailures = evaluateProtocolExpectations({
      entryLabel,
      entryMethod: scenario.entryMethod,
      scenarioId: scenario.scenarioId,
      step,
      snapshot,
      stepNativeFrameCount,
      stepProbes: nativeTranslation?.nonInteractiveProbes,
    })
    failures.push(...stepFailures)

    const hadProtocolEvents =
      events.length > 0 ||
      emittedNativeCount > 0 ||
      stepNativeFrameCount > 0 ||
      stepHadEof ||
      Boolean(step.connectionAction) ||
      core.revision !== revisionBefore

    stepResults.push({
      stepId: step.stepId,
      turnId: step.turnId ?? null,
      checkLocation: step.checkLocation,
      timestampMs: virtualNow,
      timestampIso: new Date(virtualNow).toISOString(),
      totalAdvanceMs: virtualNow - virtualBefore,
      hadProtocolEvents,
      emittedNativeTypes: [...emittedBySession.values()].flat().map(m => m.type),
      snapshot,
    })
  }

  const adapterEvidence = {}
  for (const [sessionId, rec] of adapterEvidenceBySession.entries()) {
    adapterEvidence[sessionId] = {
      sessionId,
      sourceKinds: [...rec.sourceKinds],
      adapterIds: [...rec.adapterIds],
      stepIds: [...rec.stepIds],
      emittedTypes: [...rec.emittedTypes],
      nativeFrameCount: rec.nativeFrameCount,
    }
  }

  return {
    scenarioId: scenario.scenarioId,
    harness: scenario.harness,
    entryMethod: scenario.entryMethod,
    entryPoint: entryLabel,
    countsTowardNativeCoverage: scenario.countsTowardNativeCoverage,
    monitorProtocolVersion: scenario.monitorProtocolVersion,
    vendorMonitorCommit: scenario.vendorMonitorCommit,
    ...(nativeTranslation
      ? {
          nativeAdapterEvidence: {
            adapterModule: nativeTranslation.adapterModule,
            framesEmitted: nativeTranslation.framesEmitted,
            reconnectCount: nativeTranslation.reconnectCount,
            nonInteractiveProbes: nativeTranslation.nonInteractiveProbes,
          },
        }
      : {}),
    diagnostics: { ...core.diagnostics },
    adapterEvidence,
    steps: stepResults,
    failures,
  }
}

export function verifyPiExtensionEntry(replayResult, { expectedSessionIds = [] } = {}) {
  const failures = []
  const scenarioId = replayResult?.scenarioId ?? 'unknown'
  const entryMethod = 'extension'
  const firstStepId = replayResult?.steps?.[0]?.stepId ?? 'entry-check'

  if (replayResult?.entryMethod !== 'extension') {
    const prefix = formatDiagnosticPrefix({
      entryMethod,
      scenarioId,
      stepId: firstStepId,
      turnId: null,
      checkLocation: 'adapter_translation',
    })
    failures.push({
      entryMethod,
      scenarioId,
      stepId: firstStepId,
      turnId: null,
      checkLocation: 'adapter_translation',
      field: 'entryMethod',
      expected: 'extension',
      actual: replayResult?.entryMethod ?? null,
      message: `${prefix} Pi extension entry check requires entryMethod="extension", got ${JSON.stringify(replayResult?.entryMethod)}`,
    })
  }

  const evidenceMap = replayResult?.adapterEvidence ?? {}
  const sessionIdsToVerify = expectedSessionIds.length > 0
    ? expectedSessionIds
    : [...new Set(
        (replayResult?.steps ?? []).flatMap(s => (s.snapshot?.sessions ?? []).map(sess => sess.session_id)),
      )]

  if (sessionIdsToVerify.length === 0) {
    const prefix = formatDiagnosticPrefix({
      entryMethod,
      scenarioId,
      stepId: firstStepId,
      turnId: null,
      checkLocation: 'adapter_translation',
    })
    failures.push({
      entryMethod,
      scenarioId,
      stepId: firstStepId,
      turnId: null,
      checkLocation: 'adapter_translation',
      field: 'extensionSignal',
      expected: 'at least one Pi session reported via extension events',
      actual: 'none',
      message: `${prefix} Pi extension entry check failed: zero sessions observed from Pi extension signals`,
    })
  }

  for (const sessionId of sessionIdsToVerify) {
    const ev = evidenceMap[sessionId]
    const hasExtensionSource = Boolean(
      ev &&
      ev.nativeFrameCount > 0 &&
      Array.isArray(ev.sourceKinds) &&
      ev.sourceKinds.includes('extension') &&
      Array.isArray(ev.adapterIds) &&
      ev.adapterIds.some(id => typeof id === 'string' && id.startsWith('pi-ext:')),
    )
    if (!hasExtensionSource) {
      const prefix = formatDiagnosticPrefix({
        entryMethod,
        scenarioId,
        stepId: firstStepId,
        turnId: null,
        checkLocation: 'adapter_translation',
      })
      failures.push({
        entryMethod,
        scenarioId,
        stepId: firstStepId,
        turnId: null,
        checkLocation: 'adapter_translation',
        field: 'extensionSignal',
        expected: `native Pi extension signal (source_kind=extension, adapter_id=pi-ext:*) for ${sessionId}`,
        actual: ev ?? 'no_extension_signal',
        message: `${prefix} Pi extension entry check failed for session ${JSON.stringify(sessionId)}: process or session appeared without real Pi extension signal`,
      })
    }
  }

  return {
    ok: failures.length === 0,
    entryMethod,
    scenarioId,
    verifiedSessions: failures.length === 0 ? sessionIdsToVerify : [],
    failures,
  }
}

export function assertScenarioProtocolReplay(scenario, options = {}) {
  const result = replayScenarioInMonitor(scenario, options)
  if (result.failures.length > 0) {
    const first = result.failures[0]
    assert.fail(result.failures.map(f => f.message).join('\n'))
    return first
  }
  return result
}

async function mainCli() {
  const args = process.argv.slice(2)
  const emitIdx = args.indexOf('--emit-snapshots')
  if (emitIdx === -1 || !args[emitIdx + 1]) {
    process.stderr.write('Usage: node Tests/AgentMonitorTests/scenario-replay.mjs --emit-snapshots <scenario.json>\n')
    process.exit(2)
  }
  const filePath = resolve(process.cwd(), args[emitIdx + 1])
  const scenario = JSON.parse(readFileSync(filePath, 'utf8'))
  const disableHookInput = args.includes('--disable-hook-input')
  const disableScanInput = args.includes('--disable-scan-input')
  const result = isClaudeNativeScenario(scenario)
    ? await replayClaudeCodeScenario(scenario, { disableHookInput, disableScanInput })
    : replayScenarioInMonitor(scenario)
  if (result.failures.length > 0) {
    process.stderr.write(result.failures.map(f => f.message).join('\n') + '\n')
    process.exit(1)
  }
  process.stdout.write(JSON.stringify(result) + '\n')
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  await mainCli()
}
