import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { MonitorCore } from '../../Vendor/agent-monitor/src/core.js'
import { validReadModel } from '../../Vendor/agent-monitor/src/schema.js'
import { encodeFrame } from '../../Vendor/agent-monitor/src/wire.js'
import { validateScenario } from '../../scripts/testing/scenario-registry.mjs'
import { translateHermesNativeScenario } from './hermes-adapter-bridge.mjs'

function formatEntryLabel(scenario) {
  if (!scenario) return null
  if (scenario.entryPointId) {
    return `${scenario.harness}:${scenario.entryPointId}`
  }
  return `${scenario.harness}:${scenario.entryMethod}`
}

function formatDiagnosticPrefix({ entryLabel, scenarioId, stepId, turnId, checkLocation }) {
  const turnLabel = turnId ?? 'none'
  const entryPart = entryLabel ? `[entry: ${entryLabel}] ` : ''
  return `${entryPart}[scenario: ${scenarioId}] [step: ${stepId}] [turn: ${turnLabel}] [checkLocation: ${checkLocation}]`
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

function evaluateProtocolExpectations({ entryLabel, scenarioId, step, snapshot, stepNativeFrameCount, stepProbes }) {
  const expectProto = step.expect?.protocol
  if (!expectProto) return []

  const failures = []
  const checkLocation = step.checkLocation === 'adapter_translation' ? 'adapter_translation' : 'protocol_reduction'
  const prefix = formatDiagnosticPrefix({
    entryLabel,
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
  const stepResults = []
  const failures = []

  for (const step of scenario.steps) {
    const revisionBefore = core.revision
    const virtualBefore = virtualNow
    if (typeof step.advanceMs === 'number' && step.advanceMs > 0) {
      virtualNow += step.advanceMs
      core.tick()
    }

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
                scenarioId: scenario.scenarioId,
                stepId: step.stepId,
                turnId: step.turnId ?? null,
                checkLocation: 'adapter_translation',
              })
              failures.push({
                entry: entryLabel,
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

      const encoded = encodeFrame(frameInput)
      if (!encoded) {
        const prefix = formatDiagnosticPrefix({
          entryLabel,
          scenarioId: scenario.scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation: 'protocol_reduction',
        })
        failures.push({
          entry: entryLabel,
          scenarioId: scenario.scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation: 'protocol_reduction',
          field: 'protocolEvents',
          expected: 'valid v1 protocol frame',
          actual: frameInput,
          message: `${prefix} failed to encode v1 protocol frame for event[${idx}] type=${ev.type}`,
        })
        continue
      }

      const beforeDiag = { ...core.diagnostics }
      core.ingest(JSON.parse(encoded), connectionId)
      for (const [diagKey, count] of Object.entries(core.diagnostics)) {
        if (count > (beforeDiag[diagKey] ?? 0) && diagKey !== 'cycle_rejected') {
          const prefix = formatDiagnosticPrefix({
            entryLabel,
            scenarioId: scenario.scenarioId,
            stepId: step.stepId,
            turnId: step.turnId ?? null,
            checkLocation: 'protocol_reduction',
          })
          failures.push({
            entry: entryLabel,
            scenarioId: scenario.scenarioId,
            stepId: step.stepId,
            turnId: step.turnId ?? null,
            checkLocation: 'protocol_reduction',
            field: 'diagnostics',
            expected: 'no protocol parse/validation diagnostic error',
            actual: diagKey,
            message: `${prefix} MonitorCore rejected frame event[${idx}] with diagnostic=${diagKey}`,
          })
        }
      }
    }

    const snapshot = core.snapshot()
    if (!validReadModel(snapshot)) {
      const prefix = formatDiagnosticPrefix({
        entryLabel,
        scenarioId: scenario.scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation: 'protocol_reduction',
      })
      failures.push({
        entry: entryLabel,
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
    const stepFailures = evaluateProtocolExpectations({
      entryLabel,
      scenarioId: scenario.scenarioId,
      step,
      snapshot,
      stepNativeFrameCount,
      stepProbes: nativeTranslation?.nonInteractiveProbes,
    })
    failures.push(...stepFailures)

    const hadProtocolEvents =
      events.length > 0 ||
      stepNativeFrameCount > 0 ||
      stepHadEof ||
      core.revision !== revisionBefore

    stepResults.push({
      stepId: step.stepId,
      turnId: step.turnId ?? null,
      checkLocation: step.checkLocation,
      timestampMs: virtualNow,
      timestampIso: new Date(virtualNow).toISOString(),
      totalAdvanceMs: virtualNow - virtualBefore,
      hadProtocolEvents,
      snapshot,
    })
  }

  return {
    scenarioId: scenario.scenarioId,
    entryPoint: entryLabel,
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
    steps: stepResults,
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
  const result = replayScenarioInMonitor(scenario)
  if (result.failures.length > 0) {
    process.stderr.write(result.failures.map(f => f.message).join('\n') + '\n')
    process.exit(1)
  }
  process.stdout.write(JSON.stringify(result) + '\n')
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  await mainCli()
}
