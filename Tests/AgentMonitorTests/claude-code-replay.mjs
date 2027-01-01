import assert from 'node:assert/strict'
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import * as claudeAdapter from '../../Vendor/agent-monitor/src/adapters/claude.js'
import { MonitorCore } from '../../Vendor/agent-monitor/src/core.js'
import { validReadModel } from '../../Vendor/agent-monitor/src/schema.js'
import { encodeFrame } from '../../Vendor/agent-monitor/src/wire.js'
import { validateScenario } from '../../scripts/testing/scenario-registry.mjs'

function inferStepEntry(scenario, step, overrideEntry = null) {
  if (overrideEntry) return overrideEntry
  const hasHook = Array.isArray(step.claudeHookEvents) && step.claudeHookEvents.length > 0
  const hasScan = Boolean(step.claudeScan)
  if (hasHook && !hasScan) return 'hook'
  if (hasScan && !hasHook) return 'independent_scan'
  return scenario.entryMethod ?? 'hook'
}

function formatDiagnosticPrefix({ entry, scenarioId, stepId, turnId, checkLocation }) {
  const turnLabel = turnId ?? 'none'
  return `[entry: ${entry}] [scenario: ${scenarioId}] [step: ${stepId}] [turn: ${turnLabel}] [checkLocation: ${checkLocation}]`
}

function evaluateProtocolAndProvenance({
  scenario,
  step,
  snapshot,
  translatedMessageCount,
  provenance,
}) {
  const failures = []
  const stepEntry = inferStepEntry(scenario, step)
  const checkLocation = step.checkLocation ?? 'protocol_reduction'

  function pushFailure({ entry = stepEntry, field, expected, actual, message }) {
    const prefix = formatDiagnosticPrefix({
      entry,
      scenarioId: scenario.scenarioId,
      stepId: step.stepId,
      turnId: step.turnId ?? null,
      checkLocation,
    })
    failures.push({
      entry,
      scenarioId: scenario.scenarioId,
      stepId: step.stepId,
      turnId: step.turnId ?? null,
      checkLocation,
      field,
      expected,
      actual,
      message: `${prefix} ${message}`,
    })
  }

  function check(field, expected, actual, entry = stepEntry) {
    if (expected === undefined) return
    const isEqual = Array.isArray(expected)
      ? JSON.stringify(expected) === JSON.stringify(actual)
      : expected === actual
    if (!isEqual) {
      pushFailure({
        entry,
        field,
        expected,
        actual,
        message: `protocol.${field} mismatch: expected ${JSON.stringify(expected)}, actual ${JSON.stringify(actual)}`,
      })
    }
  }

  const expectProto = step.expect?.protocol
  if (expectProto) {
    if (expectProto.translatedMessageCount !== undefined) {
      check('translatedMessageCount', expectProto.translatedMessageCount, translatedMessageCount)
    }
    if (expectProto.sessionCount !== undefined) {
      check('sessionCount', expectProto.sessionCount, snapshot.sessions.length)
    }
    if (expectProto.sessionId !== undefined) {
      const session = snapshot.sessions.find(s => s.session_id === expectProto.sessionId)
      if (!session) {
        pushFailure({
          field: 'sessionId',
          expected: expectProto.sessionId,
          actual: snapshot.sessions.map(s => s.session_id),
          message: `expected session ${JSON.stringify(expectProto.sessionId)} in MonitorSnapshot, actual sessions: ${JSON.stringify(snapshot.sessions.map(s => s.session_id))}`,
        })
      } else {
        const root = session.instances.find(i => i.instance_id === session.root_instance_id) ?? session.instances[0]
        check('aggregatedState', expectProto.aggregatedState, session.aggregated_state)
        check('rootState', expectProto.rootState, session.root_state)
        check('rootReason', expectProto.rootReason, session.root_reason)
        check('lifecycle', expectProto.lifecycle, root?.lifecycle)
        check('turnGeneration', expectProto.turnGeneration, root?.turn_generation)
        check('pendingBlockerCount', expectProto.pendingBlockerCount, root?.pending_blockers?.length ?? 0)
        if (expectProto.pendingBlockerIds !== undefined) {
          const actualIds = (root?.pending_blockers ?? []).map(b => b.blocker_id)
          check('pendingBlockerIds', expectProto.pendingBlockerIds, actualIds)
        }
        check('errorMessage', expectProto.errorMessage, root?.error_message ?? null)
        check('errorCode', expectProto.errorCode, root?.error_code ?? null)
        check('archived', expectProto.archived, Boolean(session.archived))
        if (expectProto.hasProcessFingerprint !== undefined) {
          check('hasProcessFingerprint', expectProto.hasProcessFingerprint, Boolean(root?.process))
        }
        if (expectProto.processPid !== undefined) {
          check('processPid', expectProto.processPid, root?.process?.pid ?? null)
        }
        if (expectProto.harnessVersion !== undefined) {
          check('harnessVersion', expectProto.harnessVersion, root?.metadata?.harness_version ?? null)
        }
        if (Array.isArray(expectProto.blindSpotsIncludes)) {
          const actualBlindSpots = new Set(root?.blind_spots ?? [])
          for (const spot of expectProto.blindSpotsIncludes) {
            if (!actualBlindSpots.has(spot)) {
              pushFailure({
                field: 'blindSpotsIncludes',
                expected: spot,
                actual: [...actualBlindSpots],
                message: `expected blind_spots to include ${JSON.stringify(spot)}, actual ${JSON.stringify([...actualBlindSpots])}`,
              })
            }
          }
        }
      }
    }
  }

  const expectProv = step.expect?.provenance
  if (expectProv) {
    const targetSessionId = expectProv.sessionId
    for (const requiredEntry of expectProv.requiredEntries ?? []) {
      const bucket = provenance[requiredEntry]
      const observedForSession = Boolean(bucket && bucket.frameCount > 0 && bucket.sessionIds.has(targetSessionId))
      if (!observedForSession) {
        pushFailure({
          entry: requiredEntry,
          field: 'provenance.requiredEntries',
          expected: `${requiredEntry} observed ${targetSessionId}`,
          actual: {
            entry: requiredEntry,
            frameCount: bucket?.frameCount ?? 0,
            sessionIds: bucket ? [...bucket.sessionIds] : [],
          },
          message: `provenance check failed: entry ${JSON.stringify(requiredEntry)} did not observe session ${JSON.stringify(targetSessionId)} (other entries cannot satisfy ${requiredEntry})`,
        })
      }
    }
    for (const forbiddenEntry of expectProv.forbiddenEntries ?? []) {
      const bucket = provenance[forbiddenEntry]
      const observedForSession = Boolean(bucket && (bucket.frameCount > 0 || bucket.sessionIds.has(targetSessionId)))
      if (observedForSession) {
        pushFailure({
          entry: forbiddenEntry,
          field: 'provenance.forbiddenEntries',
          expected: `${forbiddenEntry} absent for ${targetSessionId}`,
          actual: {
            entry: forbiddenEntry,
            frameCount: bucket?.frameCount ?? 0,
            sessionIds: bucket ? [...bucket.sessionIds] : [],
          },
          message: `provenance isolation failed: forbidden entry ${JSON.stringify(forbiddenEntry)} unexpectedly contributed frames`,
        })
      }
    }
  }

  return failures
}

export function isClaudeNativeScenario(scenario) {
  if (!scenario || scenario.harness !== 'claude') return false
  if (!Array.isArray(scenario.steps)) return false
  return scenario.steps.some(
    step => (Array.isArray(step.claudeHookEvents) && step.claudeHookEvents.length > 0) || Boolean(step.claudeScan),
  )
}

export async function replayClaudeCodeScenario(scenario, options = {}) {
  const validationErrors = validateScenario(scenario)
  if (validationErrors.length > 0) {
    throw new Error(`Invalid scenario ${scenario?.scenarioId ?? 'unknown'}: ${validationErrors.join('; ')}`)
  }

  const disableHookInput = Boolean(options.disableHookInput)
  const disableScanInput = Boolean(options.disableScanInput)
  const baseMs = Date.parse(scenario.baseTime)
  let virtualNow = baseMs

  const core = new MonitorCore({
    now: () => virtualNow,
    ...(options.monitorOptions ?? {}),
  })

  const tempDir = realpathSync(mkdtempSync(join(tmpdir(), 'agentdeck-claude-replay-')))
  const sessionsDir = join(tempDir, 'sessions')
  mkdirSync(sessionsDir, { recursive: true })
  const rowsPath = join(tempDir, 'rows.json')
  const mockCliPath = join(tempDir, 'mock-claude')
  writeFileSync(rowsPath, '[]', 'utf8')
  writeFileSync(mockCliPath, `#!/bin/sh\ncat "${rowsPath}"\n`, { mode: 0o700 })

  const fingerprintMap = new Map()
  const hookAdapterId = 'claude-hook-replay'
  const scanAdapterId = 'claude-watch-replay'
  const scanConnectionId = 'conn:claude-watch-replay'
  let scanConnected = false
  let scanSeq = 0
  let scanSyncCounter = 0

  const provenance = {
    hook: { frameCount: 0, sessionIds: new Set(), eventNames: [] },
    independent_scan: { frameCount: 0, scanCount: 0, sessionIds: new Set() },
  }

  const stepResults = []
  const failures = []

  function ingestFramed(frameInput, connectionId, step, entry) {
    const encoded = encodeFrame(frameInput)
    if (!encoded) {
      const prefix = formatDiagnosticPrefix({
        entry,
        scenarioId: scenario.scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation: 'adapter_translation',
      })
      failures.push({
        entry,
        scenarioId: scenario.scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation: 'adapter_translation',
        field: 'frame',
        expected: 'valid v1 protocol frame',
        actual: frameInput,
        message: `${prefix} failed to encode v1 protocol frame for type=${frameInput.type}`,
      })
      return false
    }
    const beforeDiag = { ...core.diagnostics }
    core.ingest(JSON.parse(encoded), connectionId)
    for (const [diagKey, count] of Object.entries(core.diagnostics)) {
      if (count > (beforeDiag[diagKey] ?? 0) && diagKey !== 'cycle_rejected') {
        const prefix = formatDiagnosticPrefix({
          entry,
          scenarioId: scenario.scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation: 'protocol_reduction',
        })
        failures.push({
          entry,
          scenarioId: scenario.scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation: 'protocol_reduction',
          field: 'diagnostics',
          expected: 'no protocol validation error',
          actual: diagKey,
          message: `${prefix} MonitorCore rejected frame with diagnostic=${diagKey}`,
        })
      }
    }
    return true
  }

  async function runOneScanPass(rows, step) {
    writeFileSync(rowsPath, JSON.stringify(rows), 'utf8')
    const result = await claudeAdapter.scan({
      command: mockCliPath,
      configDir: tempDir,
      now: () => virtualNow,
      fingerprint: async pid => fingerprintMap.get(String(pid)),
    })

    if (!scanConnected) {
      scanConnected = true
      scanSeq += 1
      ingestFramed(
        {
          protocol_version: scenario.monitorProtocolVersion ?? '1.0',
          event_id: `scan-hello:${scenario.scenarioId}:${scanSeq}`,
          adapter_id: scanAdapterId,
          harness: 'claude',
          source_kind: 'poller',
          occurred_at: new Date(virtualNow).toISOString(),
          seq: scanSeq,
          type: 'adapter.hello',
          payload: {
            connection_mode: 'persistent',
            adapter_epoch: 'epoch-claude-scan-1',
            default_blind_spots: [],
          },
        },
        scanConnectionId,
        step,
        'independent_scan',
      )
    }

    scanSyncCounter += 1
    const syncId = `sync-${scenario.scenarioId}-${scanSyncCounter}`
    const scope = result.scope ?? 'full'
    const snapshots = result.snapshots ?? []
    const batch = { sync_id: syncId, reason: scanSyncCounter === 1 ? 'bootstrap' : 'resync', scope }

    scanSeq += 1
    ingestFramed(
      {
        protocol_version: scenario.monitorProtocolVersion ?? '1.0',
        event_id: `scan-start:${syncId}`,
        adapter_id: scanAdapterId,
        harness: 'claude',
        source_kind: 'poller',
        occurred_at: new Date(virtualNow).toISOString(),
        seq: scanSeq,
        type: 'adapter.sync_start',
        payload: batch,
      },
      scanConnectionId,
      step,
      'independent_scan',
    )

    let translatedCount = 0
    for (let idx = 0; idx < snapshots.length; idx += 1) {
      const msg = snapshots[idx]
      scanSeq += 1
      const ok = ingestFramed(
        {
          protocol_version: scenario.monitorProtocolVersion ?? '1.0',
          event_id: `scan-row:${syncId}:${idx}`,
          adapter_id: scanAdapterId,
          harness: 'claude',
          source_kind: 'poller',
          occurred_at: msg.occurred_at ?? new Date(virtualNow).toISOString(),
          seq: scanSeq,
          instance_id: msg.instance_id,
          type: msg.type,
          payload: { ...msg.payload, sync_id: syncId },
        },
        scanConnectionId,
        step,
        'independent_scan',
      )
      if (ok) {
        translatedCount += 1
        provenance.independent_scan.frameCount += 1
        if (msg.instance_id) {
          provenance.independent_scan.sessionIds.add(msg.instance_id)
        }
      }
    }

    scanSeq += 1
    ingestFramed(
      {
        protocol_version: scenario.monitorProtocolVersion ?? '1.0',
        event_id: `scan-end:${syncId}`,
        adapter_id: scanAdapterId,
        harness: 'claude',
        source_kind: 'poller',
        occurred_at: new Date(virtualNow).toISOString(),
        seq: scanSeq,
        type: 'adapter.sync_end',
        payload: { ...batch, snapshot_count: snapshots.length },
      },
      scanConnectionId,
      step,
      'independent_scan',
    )

    provenance.independent_scan.scanCount += 1
    return translatedCount
  }

  try {
    for (const step of scenario.steps) {
      const revisionBeforeStep = core.revision
      if (typeof step.advanceMs === 'number' && step.advanceMs > 0) {
        virtualNow += step.advanceMs
        core.tick()
      }

      let translatedMessageCount = 0
      let hadAdapterActivity = false

      if (Array.isArray(step.claudeHookEvents) && step.claudeHookEvents.length > 0 && !disableHookInput) {
        hadAdapterActivity = true
        for (let evIdx = 0; evIdx < step.claudeHookEvents.length; evIdx += 1) {
          const hookEvent = step.claudeHookEvents[evIdx]
          const messages = claudeAdapter.hook(hookEvent.input)
          translatedMessageCount += messages.length

          let occurredAt
          if (typeof hookEvent.occurred_at === 'string') {
            occurredAt = hookEvent.occurred_at
          } else if (typeof hookEvent.occurredAtOffsetMs === 'number') {
            occurredAt = new Date(baseMs + hookEvent.occurredAtOffsetMs).toISOString()
          } else {
            occurredAt = new Date(virtualNow).toISOString()
          }

          const connectionId = hookEvent.connectionId ?? `conn:hook:${step.stepId}:${evIdx}`
          for (let msgIdx = 0; msgIdx < messages.length; msgIdx += 1) {
            const msg = messages[msgIdx]
            const baseEventId = hookEvent.eventId ?? `hook:${scenario.scenarioId}:${step.stepId}:${evIdx}`
            const eventId = messages.length === 1 ? baseEventId : `${baseEventId}:${msgIdx}`
            const ok = ingestFramed(
              {
                protocol_version: scenario.monitorProtocolVersion ?? '1.0',
                event_id: eventId,
                adapter_id: hookEvent.adapterId ?? hookAdapterId,
                harness: 'claude',
                source_kind: 'hook',
                occurred_at: occurredAt,
                instance_id: msg.instance_id,
                type: msg.type,
                payload: msg.payload ?? {},
              },
              connectionId,
              step,
              'hook',
            )
            if (ok) {
              provenance.hook.frameCount += 1
              if (hookEvent.input?.hook_event_name) {
                provenance.hook.eventNames.push(hookEvent.input.hook_event_name)
              }
              if (msg.instance_id) {
                provenance.hook.sessionIds.add(msg.instance_id)
              }
            }
          }
        }
      }

      if (step.claudeScan && !disableScanInput) {
        hadAdapterActivity = true
        for (const reg of step.claudeScan.sessionRegistrations ?? []) {
          writeFileSync(join(sessionsDir, `${reg.pid}.json`), JSON.stringify(reg), 'utf8')
        }
        for (const [pidKey, fp] of Object.entries(step.claudeScan.fingerprints ?? {})) {
          fingerprintMap.set(String(pidKey), fp)
        }
        translatedMessageCount += await runOneScanPass(step.claudeScan.rows ?? [], step)
        if (Array.isArray(step.claudeScan.followUpRows)) {
          translatedMessageCount += await runOneScanPass(step.claudeScan.followUpRows, step)
        }
      }

      const snapshot = core.snapshot()
      if (!validReadModel(snapshot)) {
        const entry = inferStepEntry(scenario, step)
        const prefix = formatDiagnosticPrefix({
          entry,
          scenarioId: scenario.scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation: 'protocol_reduction',
        })
        failures.push({
          entry,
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

      const stepFailures = evaluateProtocolAndProvenance({
        scenario,
        step,
        snapshot,
        translatedMessageCount,
        provenance,
      })
      failures.push(...stepFailures)

      stepResults.push({
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation: step.checkLocation,
        entry: inferStepEntry(scenario, step),
        timestampMs: virtualNow,
        timestampIso: new Date(virtualNow).toISOString(),
        hadProtocolEvents: hadAdapterActivity || core.revision !== revisionBeforeStep,
        translatedMessageCount,
        snapshot,
      })
    }
  } finally {
    rmSync(tempDir, { recursive: true, force: true })
  }

  return {
    scenarioId: scenario.scenarioId,
    entryMethod: scenario.entryMethod,
    monitorProtocolVersion: scenario.monitorProtocolVersion,
    vendorMonitorCommit: scenario.vendorMonitorCommit,
    diagnostics: { ...core.diagnostics },
    provenance: {
      hook: {
        frameCount: provenance.hook.frameCount,
        sessionIds: [...provenance.hook.sessionIds].sort(),
        eventNames: provenance.hook.eventNames,
      },
      independent_scan: {
        frameCount: provenance.independent_scan.frameCount,
        scanCount: provenance.independent_scan.scanCount,
        sessionIds: [...provenance.independent_scan.sessionIds].sort(),
      },
    },
    steps: stepResults,
    failures,
  }
}

export async function assertClaudeCodeScenarioReplay(scenario, options = {}) {
  const result = await replayClaudeCodeScenario(scenario, options)
  if (result.failures.length > 0) {
    assert.fail(result.failures.map(f => f.message).join('\n'))
  }
  return result
}
