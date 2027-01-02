import assert from 'node:assert/strict'
import {
  appendFileSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { pathToFileURL } from 'node:url'
import {
  createDarwinHarnessProbe,
  createFastCodexScanner,
} from '../../Vendor/agent-monitor/agentdeck-fast-scanners.mjs'
import { hook as codexHook } from '../../Vendor/agent-monitor/src/adapters/codex.js'
import { createDaemonObserver } from '../../Vendor/agent-monitor/src/adapters/codex/daemon.js'
import { MonitorCore } from '../../Vendor/agent-monitor/src/core.js'
import { scan as observeScan } from '../../Vendor/agent-monitor/src/observe.js'
import { validReadModel } from '../../Vendor/agent-monitor/src/schema.js'
import { encodeFrame } from '../../Vendor/agent-monitor/src/wire.js'
import { validateScenario } from '../../scripts/testing/scenario-registry.mjs'

export function formatCodexDiagnosticPrefix({
  entryPoint,
  scenarioId,
  stepId,
  turnId,
  checkLocation,
}) {
  const turnLabel = turnId ?? 'none'
  return `[entryPoint: ${entryPoint}] [scenario: ${scenarioId}] [step: ${stepId}] [turn: ${turnLabel}] [checkLocation: ${checkLocation}]`
}

function sqlString(value) {
  if (value === null || value === undefined) return 'NULL'
  return `'${String(value).replace(/'/g, "''")}'`
}

function createIsolatedDiskFixture() {
  const codexHome = realpathSync(mkdtempSync(join(tmpdir(), 'ad-codex-replay-')))
  const locksDir = join(codexHome, 'thread-writer-locks')
  mkdirSync(locksDir, { recursive: true })

  const stateDbPath = join(codexHome, 'state_5.sqlite')
  const stateDb = new DatabaseSync(stateDbPath)
  stateDb.exec(`
    CREATE TABLE threads (
      id TEXT PRIMARY KEY,
      rollout_path TEXT,
      source TEXT,
      thread_source TEXT,
      cwd TEXT,
      model TEXT,
      cli_version TEXT,
      updated_at TEXT,
      history_mode TEXT,
      status TEXT
    );
    CREATE TABLE thread_spawn_edges (
      parent_thread_id TEXT,
      child_thread_id TEXT
    );
  `)
  stateDb.close()

  const rolloutPaths = new Map()
  const lockPaths = new Map()
  let lsofStdout = ''

  const probe = createDarwinHarnessProbe({
    ttlMs: 0,
    runLsof: async () => lsofStdout,
  })
  const scanner = createFastCodexScanner({ probe, home: codexHome })
  let previousSnapshots

  function ensureThread({
    threadId,
    source = 'cli',
    threadSource = 'cli',
    cwd = '/workspace/demo-repo',
    model = 'gpt-5.4',
    cliVersion = '0.2.0',
    updatedAt = '2026-12-21T07:00:00.000Z',
    historyMode = 'legacy',
    status = 'open',
    parentThreadId = null,
    initialRolloutLines = [],
    createLock = true,
  }) {
    const rolloutPath = join(codexHome, `rollout-${threadId}.jsonl`)
    rolloutPaths.set(threadId, rolloutPath)
    if (Array.isArray(initialRolloutLines) && initialRolloutLines.length > 0) {
      const content = initialRolloutLines
        .map(line => (typeof line === 'string' ? line : JSON.stringify(line)))
        .join('\n') + '\n'
      writeFileSync(rolloutPath, content, 'utf8')
    } else if (!lockPaths.has(threadId)) {
      writeFileSync(rolloutPath, '', 'utf8')
    }

    if (createLock) {
      const lockPath = join(locksDir, `${threadId}.lock`)
      writeFileSync(lockPath, '', 'utf8')
      lockPaths.set(threadId, lockPath)
    }

    const db = new DatabaseSync(stateDbPath)
    try {
      const serializedSource = typeof source === 'string' ? source : JSON.stringify(source)
      db.exec(`
        INSERT OR REPLACE INTO threads
          (id, rollout_path, source, thread_source, cwd, model, cli_version, updated_at, history_mode, status)
        VALUES (
          ${sqlString(threadId)},
          ${sqlString(rolloutPath)},
          ${sqlString(serializedSource)},
          ${sqlString(threadSource)},
          ${sqlString(cwd)},
          ${sqlString(model)},
          ${sqlString(cliVersion)},
          ${sqlString(updatedAt)},
          ${sqlString(historyMode)},
          ${sqlString(status)}
        );
      `)
      if (parentThreadId) {
        db.exec(`
          INSERT INTO thread_spawn_edges (parent_thread_id, child_thread_id)
          VALUES (${sqlString(parentThreadId)}, ${sqlString(threadId)});
        `)
      }
    } finally {
      db.close()
    }
  }

  function appendRollout(threadId, lines) {
    const rolloutPath = rolloutPaths.get(threadId)
    if (!rolloutPath) {
      throw new Error(`No rollout file initialized for threadId=${threadId}`)
    }
    const serialized = lines
      .map(line => (typeof line === 'string' ? line : JSON.stringify(line)))
      .join('\n')
    const suffix = lines.length > 0 && typeof lines.at(-1) === 'string' && !lines.at(-1).trimEnd().endsWith('}')
      ? ''
      : '\n'
    appendFileSync(rolloutPath, serialized + suffix, 'utf8')
  }

  function rewriteRollout(threadId, lines) {
    const rolloutPath = rolloutPaths.get(threadId)
    if (!rolloutPath) {
      throw new Error(`No rollout file initialized for threadId=${threadId}`)
    }
    const serialized = lines
      .map(line => (typeof line === 'string' ? line : JSON.stringify(line)))
      .join('\n') + '\n'
    writeFileSync(rolloutPath, serialized, 'utf8')
  }

  function setWriters(threadIds) {
    if (!Array.isArray(threadIds) || threadIds.length === 0) {
      lsofStdout = ''
      return
    }
    const chunks = []
    for (const threadId of threadIds) {
      const lockPath = lockPaths.get(threadId) ?? join(locksDir, `${threadId}.lock`)
      chunks.push(
        `p${process.pid}`,
        'ccodex',
        'f15',
        'au',
        'l ',
        'G0x4003;0x2',
        `n${lockPath}`,
      )
    }
    lsofStdout = chunks.join('\n') + '\n'
  }

  async function runScan() {
    const result = await observeScan(scanner, { previousSnapshots })
    previousSnapshots = result.snapshots
    return result
  }

  return {
    codexHome,
    ensureThread,
    appendRollout,
    rewriteRollout,
    setWriters,
    runScan,
    cleanup() {
      rmSync(codexHome, { recursive: true, force: true })
    },
  }
}

function evaluateAdapterExpectations({ entryPoint, scenarioId, step, adapterTrace }) {
  const expectAdapter = step.expect?.adapter
  if (!expectAdapter) return []
  const failures = []
  const prefix = formatCodexDiagnosticPrefix({
    entryPoint,
    scenarioId,
    stepId: step.stepId,
    turnId: step.turnId ?? null,
    checkLocation: 'adapter_translation',
  })

  function check(field, expected, actual) {
    if (expected === undefined) return
    const eq = Array.isArray(expected) || (expected && typeof expected === 'object')
      ? JSON.stringify(expected) === JSON.stringify(actual)
      : expected === actual
    if (!eq) {
      failures.push({
        entryPoint,
        scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation: 'adapter_translation',
        field,
        expected,
        actual,
        message: `${prefix} adapter.${field} mismatch: expected ${JSON.stringify(expected)}, actual ${JSON.stringify(actual)}`,
      })
    }
  }

  check('emittedCount', expectAdapter.emittedCount, adapterTrace.emittedTypes.length)
  check('emittedTypes', expectAdapter.emittedTypes, adapterTrace.emittedTypes)
  if (expectAdapter.sourceKinds !== undefined) {
    check('sourceKinds', expectAdapter.sourceKinds, [...adapterTrace.sourceKinds])
  }
  if (expectAdapter.adapterIds !== undefined) {
    check('adapterIds', expectAdapter.adapterIds, [...adapterTrace.adapterIds])
  }
  if (expectAdapter.scanScope !== undefined) {
    check('scanScope', expectAdapter.scanScope, adapterTrace.lastScanScope)
  }
  if (expectAdapter.scanSnapshotCount !== undefined) {
    check('scanSnapshotCount', expectAdapter.scanSnapshotCount, adapterTrace.lastScanSnapshotCount)
  }
  if (Array.isArray(expectAdapter.blindSpotsInclude)) {
    for (const spot of expectAdapter.blindSpotsInclude) {
      if (!adapterTrace.blindSpots.has(spot)) {
        failures.push({
          entryPoint,
          scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation: 'adapter_translation',
          field: 'blindSpotsInclude',
          expected: spot,
          actual: [...adapterTrace.blindSpots].sort(),
          message: `${prefix} adapter.blindSpots missing expected blind spot ${JSON.stringify(spot)}, actual ${JSON.stringify([...adapterTrace.blindSpots].sort())}`,
        })
      }
    }
  }
  if (expectAdapter.confidence !== undefined) {
    check('confidence', expectAdapter.confidence, adapterTrace.lastConfidence)
  }

  return failures
}

function evaluateProtocolExpectations({ entryPoint, scenarioId, step, snapshot }) {
  const expectProto = step.expect?.protocol
  if (!expectProto) return []
  const failures = []
  const checkLocation = 'protocol_reduction'
  const prefix = formatCodexDiagnosticPrefix({
    entryPoint,
    scenarioId,
    stepId: step.stepId,
    turnId: step.turnId ?? null,
    checkLocation,
  })

  function check(field, expected, actual) {
    if (expected === undefined) return
    if (expected !== actual) {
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

  if (expectProto.sessionCount !== undefined) {
    check('sessionCount', expectProto.sessionCount, snapshot.sessions.length)
  }

  if (expectProto.sessionId !== undefined) {
    const session = snapshot.sessions.find(s => s.session_id === expectProto.sessionId)
    if (!session) {
      failures.push({
        entryPoint,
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
    check('errorCode', expectProto.errorCode, root?.error_code ?? null)
    check('instanceCount', expectProto.instanceCount, session.instances.length)

    if (Array.isArray(expectProto.blindSpotsInclude)) {
      const actualSpots = new Set(root?.blind_spots ?? [])
      for (const spot of expectProto.blindSpotsInclude) {
        if (!actualSpots.has(spot)) {
          failures.push({
            entryPoint,
            scenarioId,
            stepId: step.stepId,
            turnId: step.turnId ?? null,
            checkLocation,
            field: 'blindSpotsInclude',
            expected: spot,
            actual: [...actualSpots].sort(),
            message: `${prefix} protocol.blindSpots missing expected ${JSON.stringify(spot)}, actual ${JSON.stringify([...actualSpots].sort())}`,
          })
        }
      }
    }
  }

  return failures
}

export async function replayCodexNativeScenario(scenario, options = {}) {
  const validationErrors = validateScenario(scenario)
  if (validationErrors.length > 0) {
    throw new Error(`Invalid Codex scenario ${scenario?.scenarioId ?? 'unknown'}: ${validationErrors.join('; ')}`)
  }

  const entryPoint = scenario.entryMethod
  const baseMs = Date.parse(scenario.baseTime)
  let virtualNow = baseMs

  const core = new MonitorCore({
    now: () => virtualNow,
    mergeBufferMs: 0,
    ...(options.monitorOptions ?? {}),
  })

  const daemonObserver = createDaemonObserver()
  let diskFixture = null
  const seqByAdapter = new Map()
  const helloSentByConn = new Set()
  const observedSourceKinds = new Set()
  const observedAdapterIds = new Set()

  const stepResults = []
  const failures = []
  let eventCounter = 0

  function ensureDiskFixture() {
    diskFixture ??= createIsolatedDiskFixture()
    return diskFixture
  }

  function ingestFrame({
    step,
    adapterId,
    sourceKind,
    connectionId,
    message,
    occurredAt,
    useSequence = true,
  }) {
    observedSourceKinds.add(sourceKind)
    observedAdapterIds.add(adapterId)

    const frameInput = {
      protocol_version: scenario.monitorProtocolVersion ?? '1.0',
      event_id: `evt:${scenario.scenarioId}:${step.stepId}:${++eventCounter}`,
      adapter_id: adapterId,
      harness: 'codex',
      source_kind: sourceKind,
      occurred_at: occurredAt ?? new Date(virtualNow).toISOString(),
      type: message.type,
      payload: message.payload ?? {},
    }
    if (message.instance_id !== undefined) {
      frameInput.instance_id = message.instance_id
    }
    if (useSequence) {
      const nextSeq = (seqByAdapter.get(adapterId) ?? 0) + 1
      seqByAdapter.set(adapterId, nextSeq)
      frameInput.seq = nextSeq
    }

    const encoded = encodeFrame(frameInput)
    if (!encoded) {
      const prefix = formatCodexDiagnosticPrefix({
        entryPoint,
        scenarioId: scenario.scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation: 'protocol_reduction',
      })
      failures.push({
        entryPoint,
        scenarioId: scenario.scenarioId,
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation: 'protocol_reduction',
        field: 'encodeFrame',
        expected: 'valid v1 protocol frame',
        actual: frameInput,
        message: `${prefix} failed to encode v1 frame for type=${message.type}`,
      })
      return
    }

    const beforeDiag = { ...core.diagnostics }
    core.ingest(JSON.parse(encoded), connectionId)
    for (const [diagKey, count] of Object.entries(core.diagnostics)) {
      if (count > (beforeDiag[diagKey] ?? 0) && diagKey !== 'cycle_rejected') {
        const prefix = formatCodexDiagnosticPrefix({
          entryPoint,
          scenarioId: scenario.scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation: 'protocol_reduction',
        })
        failures.push({
          entryPoint,
          scenarioId: scenario.scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation: 'protocol_reduction',
          field: 'diagnostics',
          expected: 'no protocol validation error',
          actual: diagKey,
          message: `${prefix} MonitorCore rejected frame type=${message.type} with diagnostic=${diagKey}`,
        })
      }
    }
  }

  function ensureHello({ step, adapterId, sourceKind, connectionId }) {
    const key = `${connectionId}:${adapterId}`
    if (helloSentByConn.has(key)) return
    helloSentByConn.add(key)
    ingestFrame({
      step,
      adapterId,
      sourceKind,
      connectionId,
      message: {
        type: 'adapter.hello',
        payload: {
          connection_mode: 'persistent',
          adapter_epoch: `epoch:${adapterId}`,
        },
      },
      occurredAt: new Date(virtualNow).toISOString(),
    })
  }

  try {
    for (const step of scenario.steps) {
      if (typeof step.advanceMs === 'number' && step.advanceMs > 0) {
        virtualNow += step.advanceMs
        core.tick()
      }

      const adapterTrace = {
        emittedTypes: [],
        sourceKinds: new Set(),
        adapterIds: new Set(),
        blindSpots: new Set(),
        lastScanScope: null,
        lastScanSnapshotCount: null,
        lastConfidence: null,
      }

      let hadMonitorInput = false
      const nativeEvents = Array.isArray(step.nativeEvents) ? step.nativeEvents : []

      for (const action of nativeEvents) {
        switch (action.kind) {
          case 'codex_hook': {
            const adapterId = action.adapterId ?? 'codex-hook-native'
            const connectionId = action.connectionId ?? `conn:${adapterId}:${step.stepId}`
            const occurredAt = typeof action.occurredAtOffsetMs === 'number'
              ? new Date(baseMs + action.occurredAtOffsetMs).toISOString()
              : new Date(virtualNow).toISOString()

            const messages = codexHook(action.input)
            adapterTrace.sourceKinds.add('hook')
            adapterTrace.adapterIds.add(adapterId)
            for (const msg of messages) {
              hadMonitorInput = true
              adapterTrace.emittedTypes.push(msg.type)
              for (const spot of msg.payload?.blind_spots ?? []) adapterTrace.blindSpots.add(spot)
              ingestFrame({
                step,
                adapterId,
                sourceKind: 'hook',
                connectionId,
                message: msg,
                occurredAt,
                useSequence: action.useSequence !== false,
              })
            }
            break
          }

          case 'codex_daemon': {
            const adapterId = action.adapterId ?? 'codex-daemon-native'
            const connectionId = action.connectionId ?? `conn:${adapterId}`
            if (action.withHello !== false) {
              ensureHello({ step, adapterId, sourceKind: 'daemon', connectionId })
            }
            const occurredAt = typeof action.occurredAtOffsetMs === 'number'
              ? new Date(baseMs + action.occurredAtOffsetMs).toISOString()
              : new Date(virtualNow).toISOString()

            const messages = daemonObserver.observe(action.input)
            adapterTrace.sourceKinds.add('daemon')
            adapterTrace.adapterIds.add(adapterId)
            for (const msg of messages) {
              hadMonitorInput = true
              adapterTrace.emittedTypes.push(msg.type)
              for (const spot of msg.payload?.blind_spots ?? []) adapterTrace.blindSpots.add(spot)
              if (msg.payload?.confidence) adapterTrace.lastConfidence = msg.payload.confidence
              ingestFrame({
                step,
                adapterId,
                sourceKind: 'daemon',
                connectionId,
                message: msg,
                occurredAt,
                useSequence: action.useSequence !== false,
              })
            }
            break
          }

          case 'codex_daemon_disconnect': {
            const adapterId = action.adapterId ?? 'codex-daemon-native'
            const connectionId = action.connectionId ?? `conn:${adapterId}`
            hadMonitorInput = true
            core.eof(connectionId)
            helloSentByConn.delete(`${connectionId}:${adapterId}`)
            break
          }

          case 'codex_disk_fixture': {
            const fixture = ensureDiskFixture()
            if (action.op === 'create_thread') {
              fixture.ensureThread(action)
            } else if (action.op === 'append_rollout') {
              fixture.appendRollout(action.threadId, action.lines ?? [])
            } else if (action.op === 'rewrite_rollout') {
              fixture.rewriteRollout(action.threadId, action.lines ?? [])
            } else if (action.op === 'set_writers') {
              fixture.setWriters(action.threadIds ?? [])
            } else {
              throw new Error(`Unknown codex_disk_fixture op: ${action.op}`)
            }
            break
          }

          case 'codex_disk_scan': {
            const fixture = ensureDiskFixture()
            const adapterId = action.adapterId ?? 'codex-disk-scan-native'
            const connectionId = action.connectionId ?? `conn:${adapterId}`
            ensureHello({ step, adapterId, sourceKind: 'poller', connectionId })

            const { snapshots, scope } = await fixture.runScan()
            adapterTrace.sourceKinds.add('poller')
            adapterTrace.adapterIds.add(adapterId)
            adapterTrace.lastScanScope = scope
            adapterTrace.lastScanSnapshotCount = snapshots.length

            const syncId = `sync:${scenario.scenarioId}:${step.stepId}:${++eventCounter}`
            const batchMeta = { sync_id: syncId, reason: 'bootstrap', scope }
            hadMonitorInput = true

            ingestFrame({
              step,
              adapterId,
              sourceKind: 'poller',
              connectionId,
              message: { type: 'adapter.sync_start', payload: batchMeta },
              occurredAt: new Date(virtualNow).toISOString(),
            })

            for (const row of snapshots) {
              adapterTrace.emittedTypes.push(row.type)
              for (const spot of row.payload?.blind_spots ?? []) adapterTrace.blindSpots.add(spot)
              if (row.payload?.confidence) adapterTrace.lastConfidence = row.payload.confidence
              ingestFrame({
                step,
                adapterId,
                sourceKind: 'poller',
                connectionId,
                message: {
                  ...row,
                  payload: { ...row.payload, sync_id: syncId },
                },
                occurredAt: row.occurred_at ?? new Date(virtualNow).toISOString(),
              })
            }

            ingestFrame({
              step,
              adapterId,
              sourceKind: 'poller',
              connectionId,
              message: {
                type: 'adapter.sync_end',
                payload: { ...batchMeta, snapshot_count: snapshots.length },
              },
              occurredAt: new Date(virtualNow).toISOString(),
            })
            break
          }

          default:
            throw new Error(`Unsupported nativeEvents action kind: ${action.kind}`)
        }
      }

      const protocolEvents = Array.isArray(step.protocolEvents) ? step.protocolEvents : []
      for (const ev of protocolEvents) {
        hadMonitorInput = true
        const adapterId = ev.adapter_id ?? `codex-${entryPoint}-replay`
        const sourceKind = ev.source_kind ?? 'hook'
        const connectionId = ev.connection_id ?? `conn:${adapterId}`
        const occurredAt = typeof ev.occurred_at === 'string'
          ? ev.occurred_at
          : (typeof ev.occurredAtOffsetMs === 'number'
              ? new Date(baseMs + ev.occurredAtOffsetMs).toISOString()
              : new Date(virtualNow).toISOString())
        ingestFrame({
          step,
          adapterId,
          sourceKind,
          connectionId,
          message: {
            type: ev.type,
            instance_id: ev.instance_id,
            payload: ev.payload ?? {},
          },
          occurredAt,
          useSequence: ev.useSequence !== false,
        })
      }

      core.tick()
      const snapshot = core.snapshot()
      if (!validReadModel(snapshot)) {
        const prefix = formatCodexDiagnosticPrefix({
          entryPoint,
          scenarioId: scenario.scenarioId,
          stepId: step.stepId,
          turnId: step.turnId ?? null,
          checkLocation: 'protocol_reduction',
        })
        failures.push({
          entryPoint,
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

      failures.push(...evaluateAdapterExpectations({
        entryPoint,
        scenarioId: scenario.scenarioId,
        step,
        adapterTrace,
      }))
      failures.push(...evaluateProtocolExpectations({
        entryPoint,
        scenarioId: scenario.scenarioId,
        step,
        snapshot,
      }))

      stepResults.push({
        stepId: step.stepId,
        turnId: step.turnId ?? null,
        checkLocation: step.checkLocation,
        timestampMs: virtualNow,
        timestampIso: new Date(virtualNow).toISOString(),
        hadMonitorInput,
        adapterEmittedTypes: adapterTrace.emittedTypes,
        adapterSourceKinds: [...adapterTrace.sourceKinds],
        scanScope: adapterTrace.lastScanScope,
        snapshot,
      })
    }
  } finally {
    diskFixture?.cleanup()
  }

  return {
    scenarioId: scenario.scenarioId,
    entryPoint,
    monitorProtocolVersion: scenario.monitorProtocolVersion,
    vendorMonitorCommit: scenario.vendorMonitorCommit,
    observedSourceKinds: [...observedSourceKinds],
    observedAdapterIds: [...observedAdapterIds],
    diagnostics: { ...core.diagnostics },
    steps: stepResults,
    failures,
  }
}

export async function assertCodexNativeReplay(scenario, options = {}) {
  const result = await replayCodexNativeScenario(scenario, options)
  if (result.failures.length > 0) {
    assert.fail(result.failures.map(f => f.message).join('\n'))
  }
  return result
}

async function mainCli() {
  const args = process.argv.slice(2)
  const emitIdx = args.indexOf('--emit-snapshots')
  if (emitIdx === -1 || !args[emitIdx + 1]) {
    process.stderr.write('Usage: node Tests/AgentMonitorTests/codex-native-replay.mjs --emit-snapshots <scenario.json>\n')
    process.exit(2)
  }
  const filePath = resolve(process.cwd(), args[emitIdx + 1])
  const scenario = JSON.parse(readFileSync(filePath, 'utf8'))
  const result = await replayCodexNativeScenario(scenario)
  if (result.failures.length > 0) {
    process.stderr.write(result.failures.map(f => f.message).join('\n') + '\n')
    process.exit(1)
  }
  process.stdout.write(JSON.stringify(result) + '\n')
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  await mainCli()
}
