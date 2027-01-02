import {
  EXIT_CODES as INVENTORY_EXIT_CODES,
  classifyLayer,
  compareStrings,
} from './inventory.mjs'

export { classifyLayer }

export const CASE_STATUSES = [
  'passed',
  'failed',
  'skipped',
  'not_started',
  'interrupted',
  'environment_error',
  'flaky',
]

export const EXIT_CODES = {
  ...INVENTORY_EXIT_CODES,
  ENVIRONMENT_ERROR: 5,
}

const ASSERTION_PATTERN = /\b(XCTAssert\w*\s+failed|AssertionError|ERR_ASSERTION)\b/i
const UI_TIMEOUT_PATTERN = /\b(UI_TIMEOUT|UI wait timed out|Timed out waiting for|XCTWaiter.*timedOut|Wait for .+ timed out|Wait timed out)\b/i
const ENV_ERROR_PATTERN = /\b(AGENTDECK_ENV_ERROR|environment_error|environment error|missing prerequisite|tool missing|command not found|not available in environment|login expired|quota exceeded|ENOENT|EACCES)\b/i

export function classifyFailureKind({ issueType = null, error = null, message = '' } = {}) {
  const combined = [
    message,
    error?.name,
    error?.message,
    error?.code,
  ].filter(Boolean).join(' ')

  if (
    issueType === 'assertionFailure' ||
    error?.code === 'ERR_ASSERTION' ||
    error?.name === 'AssertionError' ||
    ASSERTION_PATTERN.test(combined)
  ) {
    return 'assertion'
  }

  if (
    issueType === 'environmentError' ||
    error?.code === 'AGENTDECK_ENV_ERROR' ||
    ENV_ERROR_PATTERN.test(combined)
  ) {
    return 'environment_error'
  }

  if (
    issueType === 'uiTimeout' ||
    error?.code === 'UI_TIMEOUT' ||
    UI_TIMEOUT_PATTERN.test(combined)
  ) {
    return 'ui_timeout'
  }

  return 'runtime_error'
}

export function isRetryableUITimeout(attempt) {
  if (!attempt || attempt.status !== 'failed') return false
  if (attempt.failureKind === 'assertion' || attempt.failureKind === 'environment_error') {
    return false
  }
  const combined = [attempt.actual, attempt.sanitizedLog].filter(Boolean).join(' ')
  if (ASSERTION_PATTERN.test(combined)) {
    return false
  }
  if (attempt.failureKind === 'ui_timeout') {
    return true
  }
  return UI_TIMEOUT_PATTERN.test(combined)
}

function escapeRegExp(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

function shellQuote(arg) {
  return `'${String(arg).replace(/'/g, `'\\''`)}'`
}

export function buildReproduceCommand(testCase) {
  const suite = testCase.suite
  if (testCase.runner === 'xcuitest' && testCase.xcuitestIdentifier) {
    const filter = `^${escapeRegExp(testCase.id)}$`
    return `./test.sh --layer L4 --filter ${shellQuote(filter)}`
  }
  if (testCase.runner === 'swift' && testCase.swiftIdentifier) {
    const filter = `^${escapeRegExp(testCase.swiftIdentifier)}$`
    return `./test.sh --suite ${suite} --filter ${shellQuote(filter)}`
  }
  const filter = `^${escapeRegExp(testCase.id)}$`
  return `./test.sh --suite ${suite} --filter ${shellQuote(filter)}`
}

function parseAssertionDiff(message, error) {
  if (error && (error.expected !== null && error.expected !== undefined || error.actual !== null && error.actual !== undefined)) {
    return {
      expected: error.expected ?? null,
      actual: error.actual ?? null,
    }
  }
  const text = String(message ?? '')
  let m = text.match(/XCTAssertEqual failed:\s*\("([^"]*)"\)\s+is not equal to\s+\("([^"]*)"\)/)
  if (m) {
    return { actual: m[1], expected: m[2] }
  }
  m = text.match(/XCTAssertNotEqual failed:\s*\("([^"]*)"\)\s+is equal to\s+\("([^"]*)"\)/)
  if (m) {
    return { actual: m[1], expected: `not ${m[2]}` }
  }
  if (/XCTAssertTrue failed/i.test(text)) {
    return { expected: 'true', actual: 'false' }
  }
  if (/XCTAssertFalse failed/i.test(text)) {
    return { expected: 'false', actual: 'true' }
  }
  m = text.match(/XCTAssertNil failed:\s*"([^"]*)"/)
  if (m) {
    return { expected: 'nil', actual: m[1] }
  }
  if (/XCTAssertNotNil failed/i.test(text)) {
    return { expected: 'non-nil', actual: 'nil' }
  }
  return { expected: null, actual: null }
}

function extractStructuredFields(text) {
  const result = { scenario: null, step: null, turnId: null, checkLocation: null }
  if (!text) return result
  const scenarioMatch = text.match(/\[scenario:\s*([^\]]+)\]/i)
  if (scenarioMatch) result.scenario = scenarioMatch[1].trim()
  const stepMatch = text.match(/\[step:\s*([^\]]+)\]/i)
  if (stepMatch) result.step = stepMatch[1].trim()
  const turnMatch = text.match(/\[turn:\s*([^\]]+)\]/i)
  if (turnMatch) {
    const rawTurn = turnMatch[1].trim()
    if (rawTurn && rawTurn.toLowerCase() !== 'none') {
      result.turnId = rawTurn
    }
  }
  const locMatch = text.match(/\[checkLocation:\s*([^\]]+)\]/i)
  if (locMatch) {
    const rawLoc = locMatch[1].trim()
    if (['protocol_reduction', 'adapter_translation', 'host_action'].includes(rawLoc)) {
      result.checkLocation = rawLoc
    }
  }
  return result
}

function extractSwiftSkipReasons(output) {
  const reasons = new Map()
  if (!output) return reasons
  const lines = String(output).split(/\r?\n/)
  let pendingSkipMsg = null
  for (const line of lines) {
    // e.g. /path/File.swift:42: -[Target.Class testMethod] : Test skipped - Requires macOS 15
    const inlineSkipMatch = line.match(/-\[([^\s\]]+)\s+([^\]]+)\]\s*:\s*Test skipped(?:\s*-\s*|\s*:\s*)(.+)$/i)
    if (inlineSkipMatch) {
      const key = `${inlineSkipMatch[1]}/${inlineSkipMatch[2]}`
      reasons.set(key, inlineSkipMatch[3].trim())
      pendingSkipMsg = null
      continue
    }
    // e.g. /path/File.swift:42: Test skipped - Requires macOS 15
    const msgMatch = line.match(/:\d+:\s*Test skipped(?:\s*-\s*|\s*:\s*)(.+)$/i)
    if (msgMatch) {
      pendingSkipMsg = msgMatch[1].trim()
      continue
    }
    // e.g. Test Case '-[Target.Class testMethod]' skipped (0.001 seconds): reason
    const caseSkipWithReason = line.match(/Test Case '-\[([^\s\]]+)\s+([^\]]+)\]' skipped(?:\s*\([^)]+\))?\s*:\s*(.+)$/)
    if (caseSkipWithReason) {
      const key = `${caseSkipWithReason[1]}/${caseSkipWithReason[2]}`
      reasons.set(key, caseSkipWithReason[3].trim())
      pendingSkipMsg = null
      continue
    }
    // e.g. Test Case '-[Target.Class testMethod]' skipped (0.001 seconds).
    const caseSkipMatch = line.match(/Test Case '-\[([^\s\]]+)\s+([^\]]+)\]' skipped/)
    if (caseSkipMatch) {
      const key = `${caseSkipMatch[1]}/${caseSkipMatch[2]}`
      if (pendingSkipMsg) {
        reasons.set(key, pendingSkipMsg)
        pendingSkipMsg = null
      }
      continue
    }
    // Reset stale pending skip if another test case line appears
    if (/Test Case '-\[/.test(line)) {
      pendingSkipMsg = null
    }
  }
  return reasons
}

function extractTailExcerpt(text, maxLines = 40) {
  if (!text) return ''
  const lines = String(text).trim().split(/\r?\n/)
  if (lines.length <= maxLines) return lines.join('\n')
  return lines.slice(-maxLines).join('\n')
}

function matchSwiftEventsToCases(suiteCases, events) {
  const bySwiftId = new Map()
  const byXcuitestId = new Map()
  const byClassMethod = new Map()
  for (const c of suiteCases) {
    if (c.swiftIdentifier) {
      bySwiftId.set(c.swiftIdentifier, c.id)
    }
    if (c.xcuitestIdentifier) {
      byXcuitestId.set(c.xcuitestIdentifier, c.id)
    }
    byClassMethod.set(`${c.container}/${c.name}`, c.id)
  }

  const startsByCaseId = new Map()
  const issuesByCaseId = new Map()
  const finishesByCaseId = new Map()
  const screenshotsByCaseId = new Map()
  const visualDiffsByCaseId = new Map()

  const resolveCaseId = ev => {
    if (ev.xcuitestIdentifier && byXcuitestId.has(ev.xcuitestIdentifier)) {
      return byXcuitestId.get(ev.xcuitestIdentifier)
    }
    if (ev.swiftIdentifier && bySwiftId.has(ev.swiftIdentifier)) {
      return bySwiftId.get(ev.swiftIdentifier)
    }
    if (ev.container && ev.name) {
      const key = `${ev.container}/${ev.name}`
      if (byClassMethod.has(key)) return byClassMethod.get(key)
    }
    if (ev.swiftIdentifier) {
      const dotIdx = ev.swiftIdentifier.indexOf('.')
      if (dotIdx > 0) {
        const suffix = ev.swiftIdentifier.slice(dotIdx + 1)
        if (byClassMethod.has(suffix)) return byClassMethod.get(suffix)
      }
    }
    if (ev.xcuitestIdentifier) {
      const parts = ev.xcuitestIdentifier.split('/')
      if (parts.length >= 3) {
        const suffix = `${parts[parts.length - 2]}/${parts[parts.length - 1]}`
        if (byClassMethod.has(suffix)) return byClassMethod.get(suffix)
      }
    }
    return null
  }

  for (const ev of events ?? []) {
    const caseId = resolveCaseId(ev)
    if (!caseId) continue
    if (ev.type === 'case_start') {
      startsByCaseId.set(caseId, ev)
    } else if (ev.type === 'case_issue') {
      const list = issuesByCaseId.get(caseId) ?? []
      list.push(ev)
      issuesByCaseId.set(caseId, list)
    } else if (ev.type === 'case_screenshot' && ev.path) {
      const list = screenshotsByCaseId.get(caseId) ?? []
      list.push({
        path: ev.path,
        step: ev.step ?? 'capture',
        scope: ev.scope ?? 'test_window_only',
      })
      screenshotsByCaseId.set(caseId, list)
    } else if (ev.type === 'case_visual_diff' && ev.snapshotName) {
      const list = visualDiffsByCaseId.get(caseId) ?? []
      list.push({
        snapshotName: ev.snapshotName,
        status: ev.status ?? 'mismatch',
        baselinePath: ev.baselinePath ?? null,
        actualPath: ev.actualPath ?? null,
        diffPath: ev.diffPath ?? null,
        changedPixels: Number.isFinite(ev.changedPixels) ? ev.changedPixels : 0,
        totalPixels: Number.isFinite(ev.totalPixels) ? ev.totalPixels : 0,
        environmentMismatch: ev.environmentMismatch ?? null,
        reproduceCommand: ev.reproduceCommand ?? null,
      })
      visualDiffsByCaseId.set(caseId, list)
    } else if (ev.type === 'case_finish') {
      finishesByCaseId.set(caseId, ev)
    }
  }

  return { startsByCaseId, issuesByCaseId, finishesByCaseId, screenshotsByCaseId, visualDiffsByCaseId }
}

function buildNodeBaseKey(suiteId, file, suitePath, name) {
  const sp = Array.isArray(suitePath) ? suitePath : []
  const fullTitle = sp.length > 0 ? `${sp.join(' > ')} > ${name}` : name
  return `${suiteId}:${file}::${fullTitle}`
}

function matchNodeEventsToCases(suiteId, suiteCases, events) {
  const caseIds = new Set(suiteCases.map(c => c.id))
  const byFileAndName = new Map()
  for (const c of suiteCases) {
    const key = `${c.file ?? c.container}\0${c.name}`
    const list = byFileAndName.get(key) ?? []
    list.push(c.id)
    byFileAndName.set(key, list)
  }

  const startsByCaseId = new Map()
  const finishesByCaseId = new Map()
  const workerStartsByCaseId = new Map()
  const workerFinishesByCaseId = new Map()
  const fileAborts = []

  const startCounts = { reporter: new Map(), worker: new Map() }
  const finishCounts = { reporter: new Map(), worker: new Map() }

  function resolveId(ev, countMap) {
    const baseKey = buildNodeBaseKey(suiteId, ev.file, ev.suitePath, ev.name)
    const count = (countMap.get(baseKey) ?? 0) + 1
    countMap.set(baseKey, count)
    const candidate = count === 1 ? baseKey : `${baseKey}#${count}`
    if (caseIds.has(candidate)) return candidate
    if (caseIds.has(baseKey)) return baseKey

    // Fallback when suitePath was omitted in a partial event
    const fallbackKey = `${ev.file}\0${ev.name}`
    const fallbackList = byFileAndName.get(fallbackKey)
    if (fallbackList && fallbackList.length === 1) {
      return fallbackList[0]
    }
    return null
  }

  for (const ev of events ?? []) {
    if (ev.type === 'file_abort') {
      fileAborts.push(ev)
      continue
    }
    const source = ev.source === 'worker' ? 'worker' : 'reporter'
    if (ev.type === 'case_start') {
      const caseId = resolveId(ev, startCounts[source])
      if (!caseId) continue
      if (source === 'worker') {
        workerStartsByCaseId.set(caseId, ev)
      } else {
        startsByCaseId.set(caseId, ev)
      }
    } else if (ev.type === 'case_finish') {
      const caseId = resolveId(ev, finishCounts[source])
      if (!caseId) continue
      if (source === 'worker') {
        workerFinishesByCaseId.set(caseId, ev)
      } else {
        finishesByCaseId.set(caseId, ev)
      }
    }
  }

  // Merge: prefer reporter finish when present; preserve worker start/finish when worker aborted before IPC flushed
  const mergedStarts = new Map(workerStartsByCaseId)
  for (const [k, v] of startsByCaseId.entries()) {
    if (!mergedStarts.has(k)) mergedStarts.set(k, v)
  }
  const mergedFinishes = new Map(workerFinishesByCaseId)
  for (const [k, v] of finishesByCaseId.entries()) {
    mergedFinishes.set(k, v)
  }

  return {
    startsByCaseId: mergedStarts,
    issuesByCaseId: new Map(),
    finishesByCaseId: mergedFinishes,
    fileAborts,
  }
}

function defaultScenario(testCase) {
  if (testCase.runner === 'swift' || testCase.runner === 'xcuitest') {
    return `${testCase.container}.${testCase.name}`
  }
  const suitePrefix = Array.isArray(testCase.suitePath) && testCase.suitePath.length > 0
    ? `${testCase.suitePath.join(' > ')} > `
    : ''
  return `${suitePrefix}${testCase.name}`
}

function attachL4Fields(record, { testCase, suiteExec, screenshotEvents = [], visualDiffEvents = [], retryAttempts = [] }) {
  if (testCase.xcuitestIdentifier) {
    record.xcuitestIdentifier = testCase.xcuitestIdentifier
  }
  const primaryXcresult = suiteExec?.xcresultPath ?? null
  if (primaryXcresult) {
    record.xcresultPath = primaryXcresult
  }
  const allShots = [
    ...screenshotEvents.map(s => (typeof s === 'string' ? s : s.path)).filter(Boolean),
    ...retryAttempts.flatMap(r => (r.screenshots ?? []).map(s => (typeof s === 'string' ? s : s.path)).filter(Boolean)),
  ]
  const uniqueShots = [...new Set(allShots)]
  if (uniqueShots.length > 0 || testCase.runner === 'xcuitest') {
    record.screenshots = uniqueShots
    record.screenshotPath = uniqueShots[0] ?? null
  }
  if (Array.isArray(visualDiffEvents) && visualDiffEvents.length > 0) {
    record.visualDiffs = visualDiffEvents
  }
  return record
}

function reconcileSingleCase({
  testCase,
  suiteExec,
  startEvent,
  finishEvent,
  issueEvents,
  screenshotEvents = [],
  visualDiffEvents = [],
  swiftSkipReasons,
}) {
  const layer = classifyLayer(testCase)
  const reproduceCommand = buildReproduceCommand(testCase)
  const combinedSuiteLog = [suiteExec?.stdout, suiteExec?.stderr].filter(Boolean).join('\n').trim()

  // Missing suite (never executed at all)
  if (!suiteExec) {
    return {
      id: testCase.id,
      suite: testCase.suite,
      runner: testCase.runner,
      layer,
      container: testCase.container,
      name: testCase.name,
      status: 'not_started',
      required: testCase.required !== false,
      durationMs: 0,
      skipReason: null,
      scenario: defaultScenario(testCase),
      step: 'suite-launch',
      expected: 'Expected suite executes and completes all selected test cases',
      actual: `Suite ${testCase.suite} was missing and never executed`,
      sanitizedLog: `Suite ${testCase.suite} did not run (suite_missing).`,
      reproduceCommand,
      interruptionEvidence: null,
      attempts: [],
    }
  }

  // Suite-level environment error (e.g. missing swift/node binary, spawn error, prerequisite missing)
  if (suiteExec.environmentError || suiteExec.spawnError) {
    const envMsg = suiteExec.environmentError
      ?? `Failed to launch ${suiteExec.runner} runner: ${suiteExec.spawnError?.message ?? 'unknown error'}`
    return attachL4Fields({
      id: testCase.id,
      suite: testCase.suite,
      runner: testCase.runner,
      layer,
      container: testCase.container,
      name: testCase.name,
      status: 'environment_error',
      required: testCase.required !== false,
      durationMs: 0,
      skipReason: null,
      scenario: defaultScenario(testCase),
      step: 'environment-setup',
      expected: `Test runtime for ${testCase.suite} is available`,
      actual: envMsg,
      sanitizedLog: [envMsg, extractTailExcerpt(combinedSuiteLog)].filter(Boolean).join('\n'),
      reproduceCommand,
      interruptionEvidence: null,
      attempts: [
        {
          attempt: 1,
          status: 'environment_error',
          failureKind: 'environment_error',
          durationMs: 0,
          startedAt: null,
          finishedAt: null,
          expected: `Test runtime for ${testCase.suite} is available`,
          actual: envMsg,
          step: 'environment-setup',
          sanitizedLog: [envMsg, extractTailExcerpt(combinedSuiteLog)].filter(Boolean).join('\n'),
          ...(suiteExec?.xcresultPath ? { xcresultPath: suiteExec.xcresultPath } : {}),
        },
      ],
    }, { testCase, suiteExec, screenshotEvents, visualDiffEvents })
  }

  // Case never started (and no finish event)
  if (!startEvent && !finishEvent) {
    const actualReason = suiteExec.signal
      ? `Test never started because suite terminated with signal ${suiteExec.signal}`
      : (suiteExec.exitCode !== 0
          ? `Test never started (suite exited with code ${suiteExec.exitCode})`
          : 'Test was in pre-run manifest but never emitted a start event')
    return {
      id: testCase.id,
      suite: testCase.suite,
      runner: testCase.runner,
      layer,
      container: testCase.container,
      name: testCase.name,
      status: 'not_started',
      required: testCase.required !== false,
      durationMs: 0,
      skipReason: null,
      scenario: defaultScenario(testCase),
      step: 'case-start',
      expected: 'Case starts and completes execution',
      actual: actualReason,
      sanitizedLog: [actualReason, extractTailExcerpt(combinedSuiteLog, 20)].filter(Boolean).join('\n'),
      reproduceCommand,
      interruptionEvidence: null,
      attempts: [],
    }
  }

  // Case started but NEVER emitted a finish event -> interrupted!
  if (startEvent && !finishEvent) {
    const interruptionEvidence = {
      startedAt: startEvent.timestamp ?? null,
      missingFinishEvent: true,
      processExitCode: suiteExec.exitCode ?? null,
      processSignal: suiteExec.signal ?? null,
      lastOutput: extractTailExcerpt(combinedSuiteLog, 20),
    }
    const actualReason = suiteExec.signal
      ? `Test started at ${startEvent.timestamp ?? 'unknown'} and was interrupted by signal ${suiteExec.signal} without a finish event`
      : `Test started at ${startEvent.timestamp ?? 'unknown'} and aborted (exit code ${suiteExec.exitCode ?? 'null'}) without a finish event`
    return {
      id: testCase.id,
      suite: testCase.suite,
      runner: testCase.runner,
      layer,
      container: testCase.container,
      name: testCase.name,
      status: 'interrupted',
      required: testCase.required !== false,
      durationMs: 0,
      skipReason: null,
      scenario: defaultScenario(testCase),
      step: 'case-execution',
      expected: 'Case finishes cleanly with a terminal result event',
      actual: actualReason,
      sanitizedLog: [actualReason, interruptionEvidence.lastOutput].filter(Boolean).join('\n'),
      reproduceCommand,
      interruptionEvidence,
      attempts: [
        {
          attempt: 1,
          status: 'interrupted',
          failureKind: 'interrupted',
          durationMs: 0,
          startedAt: startEvent.timestamp ?? null,
          finishedAt: null,
          expected: 'Case finishes cleanly with a terminal result event',
          actual: actualReason,
          step: 'case-execution',
          sanitizedLog: [actualReason, interruptionEvidence.lastOutput].filter(Boolean).join('\n'),
        },
      ],
    }
  }

  // Case finished -> build attempt 1
  const durationMs = finishEvent.durationMs ?? 0
  if (finishEvent.outcome === 'skipped') {
    const skipReason =
      finishEvent.skipReason ||
      (testCase.swiftIdentifier ? swiftSkipReasons.get(testCase.swiftIdentifier) : null) ||
      (testCase.container && testCase.name ? swiftSkipReasons.get(`${testCase.container}/${testCase.name}`) : null) ||
      'Skipped without explicit reason'
    return {
      id: testCase.id,
      suite: testCase.suite,
      runner: testCase.runner,
      layer,
      container: testCase.container,
      name: testCase.name,
      status: 'skipped',
      required: testCase.required !== false,
      durationMs,
      skipReason,
      scenario: defaultScenario(testCase),
      step: 'skip',
      expected: 'Case runs to completion (or documents explicit skip reason)',
      actual: `Skipped: ${skipReason}`,
      sanitizedLog: `Skipped: ${skipReason}`,
      reproduceCommand,
      interruptionEvidence: null,
      attempts: [
        {
          attempt: 1,
          status: 'skipped',
          failureKind: 'skipped',
          durationMs,
          startedAt: startEvent?.timestamp ?? null,
          finishedAt: finishEvent.timestamp ?? null,
          expected: null,
          actual: `Skipped: ${skipReason}`,
          step: 'skip',
          sanitizedLog: `Skipped: ${skipReason}`,
        },
      ],
    }
  }

  if (finishEvent.outcome === 'passed') {
    return attachL4Fields({
      id: testCase.id,
      suite: testCase.suite,
      runner: testCase.runner,
      layer,
      container: testCase.container,
      name: testCase.name,
      status: 'passed',
      required: testCase.required !== false,
      durationMs,
      skipReason: null,
      scenario: defaultScenario(testCase),
      step: 'complete',
      expected: null,
      actual: null,
      sanitizedLog: '',
      reproduceCommand,
      interruptionEvidence: null,
      attempts: [
        {
          attempt: 1,
          status: 'passed',
          failureKind: null,
          durationMs,
          startedAt: startEvent?.timestamp ?? null,
          finishedAt: finishEvent.timestamp ?? null,
          expected: null,
          actual: null,
          step: 'complete',
          sanitizedLog: '',
          ...(suiteExec?.xcresultPath ? { xcresultPath: suiteExec.xcresultPath } : {}),
        },
      ],
    }, { testCase, suiteExec, screenshotEvents, visualDiffEvents })
  }

  // Failed attempt 1: gather issue/error details
  const primaryIssue = (issueEvents ?? []).find(i => i.isFailure !== false) ?? (issueEvents ?? [])[0] ?? null
  const finishIssues = Array.isArray(finishEvent.issues) ? finishEvent.issues : []
  const effectiveIssue = primaryIssue ?? finishIssues[0] ?? null
  const nodeError = finishEvent.error ?? null

  const primaryMessage =
    effectiveIssue?.compactDescription ||
    effectiveIssue?.detailedDescription ||
    nodeError?.message ||
    'Test case failed'

  const failureKind = classifyFailureKind({
    issueType: effectiveIssue?.issueType ?? null,
    error: nodeError,
    message: primaryMessage,
  })

  const diff = parseAssertionDiff(primaryMessage, nodeError)
  const structured = extractStructuredFields(
    [primaryMessage, effectiveIssue?.detailedDescription, nodeError?.stack].filter(Boolean).join('\n'),
  )

  const fileLoc = effectiveIssue?.file
    ? `${effectiveIssue.file}${effectiveIssue.line ? `:${effectiveIssue.line}` : ''}`
    : (finishEvent.file && finishEvent.line ? `${finishEvent.file}:${finishEvent.line}` : null)

  const step = effectiveIssue?.step ?? structured.step ?? fileLoc ?? 'execution'
  const scenario = effectiveIssue?.scenario ?? structured.scenario ?? defaultScenario(testCase)
  const turnId = effectiveIssue?.turnId ?? structured.turnId ?? null
  const checkLocation = effectiveIssue?.checkLocation ?? structured.checkLocation ?? null
  const expected = effectiveIssue?.expected ?? diff.expected ?? 'Case passes without failure'
  const actual = effectiveIssue?.actual ?? diff.actual ?? primaryMessage

  const attempt1LogParts = [
    primaryMessage,
    effectiveIssue?.detailedDescription && effectiveIssue.detailedDescription !== primaryMessage
      ? effectiveIssue.detailedDescription
      : null,
    fileLoc ? `Location: ${fileLoc}` : null,
    nodeError?.stack ?? null,
  ].filter(Boolean)
  const attempt1Log = attempt1LogParts.join('\n') || extractTailExcerpt(combinedSuiteLog, 20)

  const attempt1Status = failureKind === 'environment_error' ? 'environment_error' : 'failed'
  const attempt1 = {
    attempt: 1,
    status: attempt1Status,
    failureKind,
    durationMs,
    startedAt: startEvent?.timestamp ?? null,
    finishedAt: finishEvent.timestamp ?? null,
    expected,
    actual,
    step,
    ...(turnId ? { turnId } : {}),
    ...(checkLocation ? { checkLocation } : {}),
    sanitizedLog: attempt1Log,
    ...(suiteExec?.xcresultPath ? { xcresultPath: suiteExec.xcresultPath } : {}),
  }

  const retries = suiteExec.retriesByCaseId?.[testCase.id] ?? []
  const attempts = [attempt1, ...retries.map((r, idx) => ({
    attempt: r.attempt ?? idx + 2,
    status: r.status,
    failureKind: r.failureKind ?? null,
    durationMs: r.durationMs ?? 0,
    startedAt: r.startedAt ?? null,
    finishedAt: r.finishedAt ?? null,
    expected: r.expected ?? null,
    actual: r.actual ?? null,
    step: r.step ?? `retry-${idx + 2}`,
    sanitizedLog: r.sanitizedLog ?? '',
    ...(r.xcresultPath ? { xcresultPath: r.xcresultPath } : {}),
  }))]

  // CRITICAL INVARIANT:
  // - Business assertion failure is NEVER masked by a retry!
  // - ONLY a retryable UI wait timeout whose retry passes becomes `flaky` (and NEVER `passed`)!
  let finalStatus = attempt1Status
  if (
    attempt1Status === 'failed' &&
    isRetryableUITimeout(attempt1) &&
    retries.some(r => r.status === 'passed')
  ) {
    finalStatus = 'flaky'
  }

  return attachL4Fields({
    id: testCase.id,
    suite: testCase.suite,
    runner: testCase.runner,
    layer,
    container: testCase.container,
    name: testCase.name,
    status: finalStatus,
    required: testCase.required !== false,
    durationMs: attempts.reduce((sum, a) => sum + (a.durationMs ?? 0), 0),
    skipReason: null,
    scenario,
    step,
    ...(turnId ? { turnId } : {}),
    ...(checkLocation ? { checkLocation } : {}),
    expected,
    actual,
    sanitizedLog: attempt1Log,
    reproduceCommand,
    interruptionEvidence: null,
    attempts,
  }, { testCase, suiteExec, screenshotEvents, visualDiffEvents, retryAttempts: retries })
}

function summarizeCaseCounts(cases) {
  const counts = {
    total: cases.length,
    passed: 0,
    failed: 0,
    skipped: 0,
    not_started: 0,
    interrupted: 0,
    environment_error: 0,
    flaky: 0,
  }
  for (const c of cases) {
    if (Object.hasOwn(counts, c.status)) {
      counts[c.status] += 1
    }
  }
  return counts
}

function computeSuiteStatus(manifestSuite, suiteExec, suiteCases) {
  if (manifestSuite.status !== 'ok') {
    return manifestSuite.status
  }
  if (!suiteExec) {
    return 'suite_missing'
  }
  if (suiteExec.environmentError || suiteExec.spawnError) {
    return 'environment_error'
  }
  const counts = summarizeCaseCounts(suiteCases)
  const requiredSkipped = suiteCases.filter(c => c.status === 'skipped' && c.required !== false).length
  if (counts.failed > 0) return 'failed'
  if (counts.interrupted > 0) return 'interrupted'
  if (counts.environment_error > 0) return 'environment_error'
  if (counts.not_started > 0 || requiredSkipped > 0) return 'incomplete'
  if (counts.flaky > 0) return 'flaky'
  if (suiteExec.signal) return 'interrupted'
  if (suiteExec.exitCode !== 0 && suiteExec.exitCode !== null) return 'failed'
  return 'passed'
}

export function reconcileRun({
  manifest,
  suiteExecutions = [],
  artifacts = {},
  generatedAt = new Date().toISOString(),
}) {
  const execBySuiteId = new Map(suiteExecutions.map(e => [e.id, e]))
  const casesBySuiteId = new Map()
  for (const c of manifest.cases ?? []) {
    const list = casesBySuiteId.get(c.suite) ?? []
    list.push(c)
    casesBySuiteId.set(c.suite, list)
  }

  const allReconciledCases = []
  const reconciledSuites = []

  for (const manifestSuite of manifest.suites ?? []) {
    const suiteCases = casesBySuiteId.get(manifestSuite.id) ?? []
    const suiteExec = execBySuiteId.get(manifestSuite.id) ?? null

    if (manifestSuite.status !== 'ok') {
      reconciledSuites.push({
        id: manifestSuite.id,
        runner: manifestSuite.runner,
        target: manifestSuite.target,
        layer: classifyLayer({ suite: manifestSuite.id, target: manifestSuite.target, runner: manifestSuite.runner }),
        status: manifestSuite.status,
        reason: manifestSuite.reason ?? null,
        expectedCases: manifestSuite.selectedCount ?? 0,
        exitCode: null,
        signal: null,
        counts: summarizeCaseCounts([]),
      })
      continue
    }

    const swiftSkipReasons = suiteExec && (manifestSuite.runner === 'swift' || manifestSuite.runner === 'xcuitest')
      ? extractSwiftSkipReasons(`${suiteExec.stdout ?? ''}\n${suiteExec.stderr ?? ''}`)
      : new Map()

    const matched = !suiteExec
      ? { startsByCaseId: new Map(), issuesByCaseId: new Map(), finishesByCaseId: new Map(), screenshotsByCaseId: new Map(), visualDiffsByCaseId: new Map() }
      : (manifestSuite.runner === 'swift' || manifestSuite.runner === 'xcuitest'
          ? matchSwiftEventsToCases(suiteCases, suiteExec.events)
          : matchNodeEventsToCases(manifestSuite.id, suiteCases, suiteExec.events))

    const reconciledSuiteCases = suiteCases.map(testCase =>
      reconcileSingleCase({
        testCase,
        suiteExec,
        startEvent: matched.startsByCaseId.get(testCase.id) ?? null,
        finishEvent: matched.finishesByCaseId.get(testCase.id) ?? null,
        issueEvents: matched.issuesByCaseId.get(testCase.id) ?? [],
        screenshotEvents: matched.screenshotsByCaseId?.get(testCase.id) ?? [],
        visualDiffEvents: matched.visualDiffsByCaseId?.get(testCase.id) ?? [],
        swiftSkipReasons,
      }),
    )

    allReconciledCases.push(...reconciledSuiteCases)
    const counts = summarizeCaseCounts(reconciledSuiteCases)
    const suiteStatus = computeSuiteStatus(manifestSuite, suiteExec, reconciledSuiteCases)

    reconciledSuites.push({
      id: manifestSuite.id,
      runner: manifestSuite.runner,
      target: manifestSuite.target,
      layer: classifyLayer({ suite: manifestSuite.id, target: manifestSuite.target, runner: manifestSuite.runner }),
      status: suiteStatus,
      reason: suiteStatus === 'suite_missing'
        ? `Expected suite ${manifestSuite.id} did not execute`
        : (suiteExec?.environmentError ?? suiteExec?.spawnError?.message ?? null),
      expectedCases: suiteCases.length,
      exitCode: suiteExec?.exitCode ?? null,
      signal: suiteExec?.signal ?? null,
      ...(suiteExec?.xcresultPath ? { xcresultPath: suiteExec.xcresultPath } : {}),
      ...(Array.isArray(suiteExec?.xcresultPaths) && suiteExec.xcresultPaths.length > 0
        ? { xcresultPaths: suiteExec.xcresultPaths }
        : {}),
      counts,
    })
  }

  const caseCounts = summarizeCaseCounts(allReconciledCases)
  const suitesPassed = reconciledSuites.filter(s => s.status === 'passed').length
  const suitesMissing = reconciledSuites.filter(s => s.status === 'suite_missing').length
  const suitesFailed = reconciledSuites.filter(
    s => !['passed', 'suite_missing', 'filtered_out'].includes(s.status),
  ).length

  const summary = {
    ...caseCounts,
    suitesTotal: reconciledSuites.length,
    suitesPassed,
    suitesFailed,
    suitesMissing,
  }

  // Group counts by layer for downstream #79/#80/#81/#100 consumers
  const layerMap = new Map()
  for (const c of allReconciledCases) {
    const list = layerMap.get(c.layer) ?? []
    list.push(c)
    layerMap.set(c.layer, list)
  }
  const layers = [...layerMap.entries()]
    .sort((a, b) => compareStrings(a[0], b[0]))
    .map(([layer, list]) => ({
      layer,
      counts: summarizeCaseCounts(list),
    }))

  // Determine overall status & exit code
  const hasRunnableSuites = reconciledSuites.some(
    s => !['discovery_failure', 'empty_suite', 'filtered_out'].includes(s.status),
  )

  const requiredSkippedCount = allReconciledCases.filter(
    c => c.status === 'skipped' && c.required !== false,
  ).length

  let overallStatus = 'passed'
  let exitCode = EXIT_CODES.OK

  if (!hasRunnableSuites && manifest.status !== 'ok') {
    overallStatus = manifest.status
    exitCode = manifest.status === 'empty_suite'
      ? EXIT_CODES.EMPTY_SUITE
      : (manifest.status === 'filtered_out' ? EXIT_CODES.FILTERED_OUT : EXIT_CODES.DISCOVERY_FAILURE)
  } else if (reconciledSuites.some(s => s.status === 'failed') || summary.failed > 0) {
    overallStatus = 'failed'
    exitCode = EXIT_CODES.TEST_FAILURE
  } else if (reconciledSuites.some(s => s.status === 'interrupted') || summary.interrupted > 0) {
    overallStatus = 'interrupted'
    exitCode = EXIT_CODES.TEST_FAILURE
  } else if (suitesMissing > 0) {
    overallStatus = 'suite_missing'
    exitCode = EXIT_CODES.TEST_FAILURE
  } else if (reconciledSuites.some(s => s.status === 'discovery_failure')) {
    overallStatus = 'discovery_failure'
    exitCode = EXIT_CODES.DISCOVERY_FAILURE
  } else if (reconciledSuites.some(s => s.status === 'environment_error') || summary.environment_error > 0) {
    overallStatus = 'environment_error'
    exitCode = EXIT_CODES.ENVIRONMENT_ERROR
  } else if (summary.not_started > 0 || requiredSkippedCount > 0 || reconciledSuites.some(s => s.status === 'incomplete')) {
    overallStatus = 'incomplete'
    exitCode = EXIT_CODES.TEST_FAILURE
  } else if (reconciledSuites.some(s => s.status === 'empty_suite')) {
    overallStatus = 'empty_suite'
    exitCode = EXIT_CODES.EMPTY_SUITE
  } else if (summary.flaky > 0) {
    overallStatus = 'flaky'
    exitCode = EXIT_CODES.TEST_FAILURE
  } else if (summary.total === 0) {
    overallStatus = 'empty_suite'
    exitCode = EXIT_CODES.EMPTY_SUITE
  }

  const collectedXcresultPaths = [
    ...(Array.isArray(artifacts.xcresultPaths) ? artifacts.xcresultPaths : []),
    ...reconciledSuites.flatMap(s => s.xcresultPaths ?? (s.xcresultPath ? [s.xcresultPath] : [])),
  ]
  const uniqueXcresultPaths = [...new Set(collectedXcresultPaths.filter(Boolean))]

  const reportSelection = manifest.selection?.mode === 'affected'
    ? {
        ...manifest.selection,
        mode: 'affected',
        fullPassProof: false,
      }
    : manifest.selection

  return {
    schemaVersion: 2,
    generatedAt,
    redacted: false,
    commit: manifest.commit,
    selection: reportSelection,
    ...(manifest.scenarioMetadata ? { scenarioMetadata: manifest.scenarioMetadata } : {}),
    manifestPath: artifacts.manifestPath ?? null,
    artifacts: {
      manifestPath: artifacts.manifestPath ?? null,
      jsonReportPath: artifacts.jsonReportPath ?? null,
      htmlReportPath: artifacts.htmlReportPath ?? null,
      ...(uniqueXcresultPaths.length > 0 ? { xcresultPaths: uniqueXcresultPaths } : {}),
    },
    overallStatus,
    exitCode,
    summary,
    layers,
    suites: reconciledSuites,
    cases: allReconciledCases,
    // Backward-compatible fields consumed by #77 CLI tests
    manifest,
    execution: {
      status: overallStatus,
      suites: reconciledSuites.map(s => ({
        id: s.id,
        runner: s.runner,
        expectedCases: s.expectedCases,
        exitCode: s.exitCode,
        status: s.status,
      })),
    },
  }
}
