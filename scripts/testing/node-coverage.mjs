import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, readdirSync, readFileSync, realpathSync } from 'node:fs'
import { readdir, readFile } from 'node:fs/promises'
import { join, posix, relative, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

export const CORE_BUSINESS_TARGET_PCT = 90
export const NEW_BUSINESS_TARGET_PCT = 85

export const ROLE_LABELS = {
  entry_host: 'Entry & Host',
  entry: 'Entry',
  host: 'Host',
  scanner: 'Scanners',
  adapter: 'Adapter',
}

const JS_EXT_PATTERN = /\.(?:mjs|js|cjs)$/i

function toPosix(p) {
  return p.split(sep).join(posix.sep).replace(/^\.\//, '')
}

function roundPct(value) {
  return Math.round(value * 100) / 100
}

function computePct(covered, executable) {
  if (executable === 0) return 100
  return roundPct((covered / executable) * 100)
}

function computeGap(pct, targetPct) {
  if (pct === null || pct === undefined) return targetPct
  return Math.max(0, roundPct(targetPct - pct))
}

function sha256(text) {
  return createHash('sha256').update(text, 'utf8').digest('hex')
}

function safeRealpath(absPath) {
  try {
    return realpathSync(absPath)
  } catch {
    return resolve(absPath)
  }
}

export function classifyNodeFile(relPathInput) {
  const relPath = toPosix(relPathInput)

  if (/(^|\/)node_modules(\/|$)/.test(relPath)) {
    return { category: 'dependencies', role: null, roleLabel: null }
  }
  if (relPath.startsWith('Tests/') || relPath.startsWith('scripts/')) {
    return { category: 'excluded', role: null, roleLabel: null }
  }

  if (relPath === 'Vendor/agent-monitor/agentdeck-monitor-host.mjs') {
    return { category: 'business', role: 'entry_host', roleLabel: ROLE_LABELS.entry_host }
  }
  if (
    relPath === 'Vendor/agent-monitor/agentdeck-fast-scanners.mjs' ||
    relPath === 'Vendor/agent-monitor/agentdeck-t3-agy.mjs'
  ) {
    return { category: 'business', role: 'scanner', roleLabel: ROLE_LABELS.scanner }
  }
  if (/^Vendor\/agent-monitor\/agentdeck-.*\.(?:mjs|js|cjs)$/i.test(relPath)) {
    const base = posix.basename(relPath).toLowerCase()
    let role = 'adapter'
    if (/(?:entry|cli|bin)/.test(base)) role = 'entry'
    else if (/(?:host|daemon|rpc)/.test(base)) role = 'host'
    else if (/(?:scan|agy|claude|codex|probe)/.test(base)) role = 'scanner'
    return { category: 'business', role, roleLabel: ROLE_LABELS[role] ?? role }
  }

  if (
    relPath === 'Vendor/agent-monitor/src/validators.cjs' ||
    /\.generated\.(?:mjs|js|cjs)$/i.test(relPath) ||
    /(^|\/)generated(\/|$)/.test(relPath)
  ) {
    return { category: 'generated', role: null, roleLabel: null }
  }

  if (
    relPath.startsWith('Vendor/agent-monitor/src/') ||
    relPath.startsWith('Vendor/agent-monitor/bin/')
  ) {
    return { category: 'upstream', role: null, roleLabel: null }
  }

  return { category: 'excluded', role: null, roleLabel: null }
}

/**
 * Deterministically identify executable lines and their UTF-16 code-unit spans
 * from JS/MJS/CJS source text. Blank lines, shebang lines, comment-only lines,
 * and standalone structural punctuation/keyword lines are excluded so the
 * executable denominator stays stable and accurate.
 */
export function findExecutableLines(source) {
  const len = source.length
  const lines = []

  let lineNumber = 1
  let codeStart = -1
  let codeEnd = -1
  let codeText = ''

  let inLineComment = false
  let inBlockComment = false
  let quote = null // "'", '"', '`'
  let escaped = false

  const flushLine = () => {
    if (codeStart !== -1 && codeEnd > codeStart) {
      const trimmed = codeText.trim()
      const isStructuralOnly =
        /^[\s})\],;]+$/.test(trimmed) ||
        /^[\s}]*(?:else|try|finally)[\s{]*$/.test(trimmed)
      if (trimmed.length > 0 && !isStructuralOnly) {
        lines.push({ line: lineNumber, start: codeStart, end: codeEnd })
      }
    }
    lineNumber += 1
    codeStart = -1
    codeEnd = -1
    codeText = ''
    inLineComment = false
  }

  let i = 0
  // Skip shebang on line 1
  if (source.startsWith('#!')) {
    while (i < len && source[i] !== '\n') i += 1
  }

  for (; i < len; i += 1) {
    const ch = source[i]
    const next = i + 1 < len ? source[i + 1] : ''

    if (ch === '\n') {
      if (quote && quote !== '`') {
        quote = null
        escaped = false
      }
      flushLine()
      continue
    }

    if (inLineComment) {
      continue
    }

    if (inBlockComment) {
      if (ch === '*' && next === '/') {
        inBlockComment = false
        i += 1
      }
      continue
    }

    if (quote) {
      if (codeStart === -1 && ch !== ' ' && ch !== '\t' && ch !== '\r') {
        codeStart = i
      }
      if (ch !== ' ' && ch !== '\t' && ch !== '\r') {
        codeEnd = i + 1
      }
      codeText += ch
      if (escaped) {
        escaped = false
      } else if (ch === '\\') {
        escaped = true
      } else if (ch === quote) {
        quote = null
      }
      continue
    }

    if (ch === '/' && next === '/') {
      inLineComment = true
      i += 1
      continue
    }
    if (ch === '/' && next === '*') {
      inBlockComment = true
      i += 1
      continue
    }

    if (ch === '\'' || ch === '"' || ch === '`') {
      quote = ch
      escaped = false
    }

    if (ch !== ' ' && ch !== '\t' && ch !== '\r') {
      if (codeStart === -1) codeStart = i
      codeEnd = i + 1
      codeText += ch
    } else if (codeStart !== -1) {
      codeText += ch
    }
  }

  // Flush final line if file didn't end with newline
  if (codeStart !== -1 || lineNumber === 1) {
    flushLine()
  }

  return lines
}

/**
 * Convert a single V8 ScriptCoverage object into per-line execution counts
 * over `executableLines`, using the V8 nested-range (innermost-wins) rule.
 */
export function evaluateScriptCoverageLines(scriptCoverage, executableLines, sourceLength) {
  const ranges = []
  const functions = scriptCoverage?.functions ?? []
  for (let fnIdx = 0; fnIdx < functions.length; fnIdx += 1) {
    const fnRanges = functions[fnIdx]?.ranges ?? []
    for (let rIdx = 0; rIdx < fnRanges.length; rIdx += 1) {
      const r = fnRanges[rIdx]
      const start = Math.max(0, Math.min(sourceLength, Number(r.startOffset) || 0))
      const end = Math.max(0, Math.min(sourceLength, Number(r.endOffset) || 0))
      if (end <= start) continue
      ranges.push({
        start,
        end,
        span: end - start,
        count: Number(r.count) || 0,
        order: fnIdx * 100000 + rIdx,
      })
    }
  }

  const hitsByLine = new Map()
  if (ranges.length === 0 || executableLines.length === 0) {
    for (const l of executableLines) hitsByLine.set(l.line, 0)
    return hitsByLine
  }

  // Build sweep-line events so each elementary interval picks the narrowest enclosing range.
  const events = []
  for (let idx = 0; idx < ranges.length; idx += 1) {
    const r = ranges[idx]
    events.push({ pos: r.start, type: 1, idx })
    events.push({ pos: r.end, type: 0, idx })
  }
  events.sort((a, b) => (a.pos - b.pos) || (a.type - b.type))

  const active = new Set()
  const segments = []

  let ei = 0
  let prevPos = null
  while (ei < events.length) {
    const pos = events[ei].pos
    if (prevPos !== null && pos > prevPos && active.size > 0) {
      let best = null
      for (const idx of active) {
        const candidate = ranges[idx]
        if (
          best === null ||
          candidate.span < best.span ||
          (candidate.span === best.span && candidate.order > best.order)
        ) {
          best = candidate
        }
      }
      if (best) {
        if (segments.length > 0 && segments[segments.length - 1].end === prevPos && segments[segments.length - 1].count === best.count) {
          segments[segments.length - 1].end = pos
        } else {
          segments.push({ start: prevPos, end: pos, count: best.count })
        }
      }
    }
    while (ei < events.length && events[ei].pos === pos) {
      const ev = events[ei]
      if (ev.type === 1) active.add(ev.idx)
      else active.delete(ev.idx)
      ei += 1
    }
    prevPos = pos
  }

  // Two-pointer sweep over segments and executableLines
  let segIdx = 0
  for (const lineInfo of executableLines) {
    while (segIdx < segments.length && segments[segIdx].end <= lineInfo.start) {
      segIdx += 1
    }
    let maxCount = 0
    let k = segIdx
    while (k < segments.length && segments[k].start < lineInfo.end) {
      if (segments[k].count > maxCount) {
        maxCount = segments[k].count
      }
      k += 1
    }
    hitsByLine.set(lineInfo.line, maxCount)
  }

  return hitsByLine
}

async function walkVendorJsFiles(rootDir, relPrefix = '') {
  const out = []
  let entries
  try {
    entries = await readdir(rootDir, { withFileTypes: true })
  } catch (error) {
    if (error?.code === 'ENOENT') return out
    throw error
  }
  entries.sort((a, b) => a.name.localeCompare(b.name))
  for (const entry of entries) {
    if (entry.name === 'node_modules' || entry.name === '.git') continue
    const full = join(rootDir, entry.name)
    const rel = relPrefix ? `${relPrefix}/${entry.name}` : entry.name
    if (entry.isDirectory()) {
      out.push(...await walkVendorJsFiles(full, rel))
    } else if (entry.isFile() && JS_EXT_PATTERN.test(entry.name)) {
      out.push({ absPath: full, relPath: rel })
    }
  }
  return out
}

async function buildCanonicalCatalog(cwd, expectedBusinessModules = null) {
  const vendorDir = join(cwd, 'Vendor/agent-monitor')
  const discovered = await walkVendorJsFiles(vendorDir, 'Vendor/agent-monitor')
  const byRelPath = new Map()
  const byRealPath = new Map()
  const byAbsPath = new Map()
  const bySha256 = new Map()
  const byVendorRelSuffix = new Map()

  const registerFile = async relPath => {
    const posixRel = toPosix(relPath)
    if (byRelPath.has(posixRel)) return
    const absPath = resolve(cwd, posixRel)
    const realPath = safeRealpath(absPath)
    const classification = classifyNodeFile(posixRel)
    let source = ''
    let exists = true
    try {
      source = await readFile(absPath, 'utf8')
    } catch (error) {
      if (error?.code === 'ENOENT') {
        exists = false
      } else {
        throw error
      }
    }
    const hash = exists ? sha256(source) : null
    const executableLines = exists ? findExecutableLines(source) : []
    const vendorSuffix = posixRel.startsWith('Vendor/agent-monitor/')
      ? posixRel.slice('Vendor/agent-monitor/'.length)
      : posixRel

    const record = {
      relPath: posixRel,
      absPath,
      realPath,
      vendorSuffix,
      exists,
      sourceLength: source.length,
      sha256: hash,
      executableLines,
      executableLineSet: new Set(executableLines.map(l => l.line)),
      ...classification,
    }
    byRelPath.set(posixRel, record)
    byAbsPath.set(absPath, record)
    byRealPath.set(realPath, record)
    if (hash) {
      const list = bySha256.get(hash) ?? []
      list.push(record)
      bySha256.set(hash, list)
    }
    byVendorRelSuffix.set(vendorSuffix, record)
  }

  for (const item of discovered) {
    await registerFile(item.relPath)
  }
  if (Array.isArray(expectedBusinessModules)) {
    for (const rel of expectedBusinessModules) {
      await registerFile(rel)
    }
  }

  return {
    records: [...byRelPath.values()].sort((a, b) => a.relPath.localeCompare(b.relPath)),
    byRelPath,
    byRealPath,
    byAbsPath,
    bySha256,
    byVendorRelSuffix,
  }
}

function parseFileUrl(urlString) {
  if (!urlString || typeof urlString !== 'string') return null
  if (!urlString.startsWith('file://')) return null
  try {
    const parsed = new URL(urlString)
    parsed.search = ''
    parsed.hash = ''
    return fileURLToPath(parsed)
  } catch {
    return null
  }
}

function maxScriptEndOffset(scriptCoverage) {
  let maxEnd = 0
  for (const fn of scriptCoverage?.functions ?? []) {
    for (const r of fn?.ranges ?? []) {
      const end = Number(r?.endOffset) || 0
      if (end > maxEnd) maxEnd = end
    }
  }
  return maxEnd
}

function matchCanonicalRecord(rawPath, scriptCoverage, catalog) {
  const normalizedPosix = toPosix(rawPath)
  if (/(^|\/)node_modules(\/|$)/.test(normalizedPosix)) {
    return { kind: 'dependencies', record: null, isDeduplicatedCopy: false }
  }

  const realPath = safeRealpath(rawPath)
  const exact = catalog.byRealPath.get(realPath) ?? catalog.byAbsPath.get(resolve(rawPath))
  if (exact) {
    return { kind: 'matched', record: exact, isDeduplicatedCopy: false }
  }

  // Try content-hash matching for live packaged/temp copies (e.g. dist/ or /tmp/runtime-sync/)
  if (existsSync(realPath)) {
    try {
      const content = readFileSync(realPath, 'utf8')
      const hash = sha256(content)
      const candidates = catalog.bySha256.get(hash)
      if (candidates && candidates.length > 0) {
        const best = candidates.find(c => normalizedPosix.endsWith(`/${c.vendorSuffix}`)) ?? candidates[0]
        return { kind: 'matched', record: best, isDeduplicatedCopy: true }
      }
    } catch {
      // Fall through to suffix + V8 offset check
    }
    return { kind: 'unmatched', record: null, isDeduplicatedCopy: false }
  }

  // If the temp copy was already deleted before coverage post-processing, match by
  // exact vendor relative suffix AND verified V8 script endOffset == canonical sourceLength.
  const endOffset = maxScriptEndOffset(scriptCoverage)
  if (endOffset > 0) {
    for (const record of catalog.records) {
      if (!record.exists || record.sourceLength !== endOffset) continue
      if (
        normalizedPosix.endsWith(`/${record.vendorSuffix}`) ||
        normalizedPosix === record.vendorSuffix
      ) {
        return { kind: 'matched', record, isDeduplicatedCopy: true }
      }
    }
  }

  return { kind: 'unmatched', record: null, isDeduplicatedCopy: false }
}

function resolveGitInfo(cwd, baseRef) {
  const execGit = args => {
    try {
      return execFileSync('git', args, {
        cwd,
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'pipe'],
      }).trim()
    } catch {
      return null
    }
  }

  const isGitRepo = execGit(['rev-parse', '--is-inside-work-tree']) === 'true'
  if (!isGitRepo) {
    return {
      isGitRepo: false,
      effectiveBaseRef: baseRef ?? null,
      baseCommit: null,
      headCommit: null,
      validBaseRef: false,
    }
  }

  const headCommit = execGit(['rev-parse', 'HEAD'])
  const effectiveBaseRef = baseRef ?? 'HEAD'
  const baseCommit = execGit(['rev-parse', '--verify', `${effectiveBaseRef}^{commit}`])
  return {
    isGitRepo: true,
    effectiveBaseRef,
    baseCommit,
    headCommit,
    validBaseRef: Boolean(baseCommit),
  }
}

function computeGitAddedLinesByFile(cwd, baseRef, businessPaths) {
  const addedByFile = new Map()
  if (businessPaths.length === 0) return addedByFile

  let diffOutput = ''
  try {
    diffOutput = execFileSync(
      'git',
      ['diff', '--unified=0', '--no-color', '--diff-filter=AM', baseRef, '--', ...businessPaths],
      { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 16 * 1024 * 1024 },
    )
  } catch {
    return null
  }

  let currentFile = null
  for (const line of diffOutput.split(/\r?\n/)) {
    if (line.startsWith('+++ b/')) {
      currentFile = toPosix(line.slice('+++ b/'.length))
      if (!addedByFile.has(currentFile)) addedByFile.set(currentFile, new Set())
      continue
    }
    if (line.startsWith('+++ /dev/null')) {
      currentFile = null
      continue
    }
    if (currentFile && line.startsWith('@@ ')) {
      const match = line.match(/\+(\d+)(?:,(\d+))?/)
      if (!match) continue
      const startLine = Number(match[1])
      const count = match[2] === undefined ? 1 : Number(match[2])
      if (count > 0) {
        const set = addedByFile.get(currentFile)
        for (let ln = startLine; ln < startLine + count; ln += 1) {
          set.add(ln)
        }
      }
    }
  }

  // Also include untracked brand-new business files
  try {
    const untracked = execFileSync(
      'git',
      ['ls-files', '--others', '--exclude-standard', '--', ...businessPaths],
      { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] },
    ).trim()
    if (untracked) {
      for (const rel of untracked.split(/\r?\n/).map(toPosix).filter(Boolean)) {
        if (!addedByFile.has(rel)) {
          addedByFile.set(rel, 'ALL_LINES')
        }
      }
    }
  } catch {
    // Ignore untracked check error
  }

  return addedByFile
}

function computeNewBusinessLinesReport({ cwd, baseRef, businessModules, catalog }) {
  const git = resolveGitInfo(cwd, baseRef)

  if (!git.isGitRepo) {
    if (baseRef) {
      return {
        status: 'unavailable',
        reason: `Cannot compare against base ref "${baseRef}": not a git repository`,
        baseRef,
        baseCommit: null,
        targetPct: NEW_BUSINESS_TARGET_PCT,
        coveredLines: 0,
        executableLines: 0,
        uncoveredLines: 0,
        lineCoveragePct: null,
        gapToTargetPct: null,
        meetsTarget: null,
        files: [],
      }
    }
    return {
      status: 'not_applicable',
      reason: 'Not a git repository',
      baseRef: null,
      baseCommit: null,
      targetPct: NEW_BUSINESS_TARGET_PCT,
      coveredLines: 0,
      executableLines: 0,
      uncoveredLines: 0,
      lineCoveragePct: null,
      gapToTargetPct: null,
      meetsTarget: null,
      files: [],
    }
  }

  if (!git.validBaseRef) {
    return {
      status: 'unavailable',
      reason: `Git base ref "${git.effectiveBaseRef}" could not be resolved`,
      baseRef: git.effectiveBaseRef,
      baseCommit: null,
      targetPct: NEW_BUSINESS_TARGET_PCT,
      coveredLines: 0,
      executableLines: 0,
      uncoveredLines: 0,
      lineCoveragePct: null,
      gapToTargetPct: null,
      meetsTarget: null,
      files: [],
    }
  }

  const businessPaths = businessModules.map(m => m.path)
  const addedByFile = computeGitAddedLinesByFile(cwd, git.effectiveBaseRef, businessPaths)
  if (addedByFile === null) {
    return {
      status: 'unavailable',
      reason: `git diff against "${git.effectiveBaseRef}" failed`,
      baseRef: git.effectiveBaseRef,
      baseCommit: git.baseCommit,
      targetPct: NEW_BUSINESS_TARGET_PCT,
      coveredLines: 0,
      executableLines: 0,
      uncoveredLines: 0,
      lineCoveragePct: null,
      gapToTargetPct: null,
      meetsTarget: null,
      files: [],
    }
  }

  const files = []
  let totalExec = 0
  let totalCovered = 0
  let hasUncollected = false

  for (const mod of businessModules) {
    const rawAdded = addedByFile.get(mod.path)
    if (!rawAdded) continue
    const record = catalog.byRelPath.get(mod.path)
    if (!record) continue

    const newExecLineNumbers = rawAdded === 'ALL_LINES'
      ? record.executableLines.map(l => l.line)
      : [...rawAdded].filter(ln => record.executableLineSet.has(ln)).sort((a, b) => a - b)

    if (newExecLineNumbers.length === 0) continue

    const uncoveredSet = new Set(mod.uncoveredLineNumbers)
    let fileCovered = 0
    const fileUncoveredNumbers = []
    if (mod.status === 'uncollected') {
      hasUncollected = true
      fileUncoveredNumbers.push(...newExecLineNumbers)
    } else {
      for (const ln of newExecLineNumbers) {
        if (uncoveredSet.has(ln)) {
          fileUncoveredNumbers.push(ln)
        } else {
          fileCovered += 1
        }
      }
    }

    const fileExec = newExecLineNumbers.length
    const fileUncov = fileExec - fileCovered
    const filePct = mod.status === 'uncollected' ? null : computePct(fileCovered, fileExec)
    files.push({
      path: mod.path,
      role: mod.role,
      status: mod.status,
      coveredLines: fileCovered,
      executableLines: fileExec,
      uncoveredLines: fileUncov,
      uncoveredLineNumbers: fileUncoveredNumbers,
      lineCoveragePct: filePct,
      targetPct: NEW_BUSINESS_TARGET_PCT,
      gapToTargetPct: filePct === null ? NEW_BUSINESS_TARGET_PCT : computeGap(filePct, NEW_BUSINESS_TARGET_PCT),
      meetsTarget: mod.status === 'collected' && filePct >= NEW_BUSINESS_TARGET_PCT,
    })

    totalExec += fileExec
    totalCovered += fileCovered
  }

  if (totalExec === 0) {
    return {
      status: 'not_applicable',
      reason: `Zero added or modified executable business lines compared to ${git.effectiveBaseRef}`,
      baseRef: git.effectiveBaseRef,
      baseCommit: git.baseCommit,
      targetPct: NEW_BUSINESS_TARGET_PCT,
      coveredLines: 0,
      executableLines: 0,
      uncoveredLines: 0,
      lineCoveragePct: null,
      gapToTargetPct: null,
      meetsTarget: null,
      files: [],
    }
  }

  const totalUncov = totalExec - totalCovered
  const pct = computePct(totalCovered, totalExec)
  return {
    status: hasUncollected ? 'incomplete' : 'measured',
    reason: hasUncollected ? 'One or more modified business modules were uncollected' : null,
    baseRef: git.effectiveBaseRef,
    baseCommit: git.baseCommit,
    targetPct: NEW_BUSINESS_TARGET_PCT,
    coveredLines: totalCovered,
    executableLines: totalExec,
    uncoveredLines: totalUncov,
    lineCoveragePct: pct,
    gapToTargetPct: computeGap(pct, NEW_BUSINESS_TARGET_PCT),
    meetsTarget: !hasUncollected && pct >= NEW_BUSINESS_TARGET_PCT,
    files,
  }
}

function summarizeNonBusiness(modules) {
  let coveredLines = 0
  let executableLines = 0
  let collectedCount = 0
  let uncollectedCount = 0
  for (const m of modules) {
    executableLines += m.executableLines
    coveredLines += m.coveredLines
    if (m.status === 'collected') collectedCount += 1
    else uncollectedCount += 1
  }
  const uncoveredLines = executableLines - coveredLines
  return {
    moduleCount: modules.length,
    collectedCount,
    uncollectedCount,
    coveredLines,
    executableLines,
    uncoveredLines,
    lineCoveragePct: executableLines > 0 ? computePct(coveredLines, executableLines) : null,
  }
}

export async function analyzeNodeCoverage({
  cwd = process.cwd(),
  v8CoverageDir,
  v8CoverageDirs = null,
  baseRef = null,
  commit = null,
  reproduceCommand = './test.sh --suite node --coverage node',
  expectedBusinessModules = null,
  generatedAt = new Date().toISOString(),
} = {}) {
  const dirs = Array.isArray(v8CoverageDirs)
    ? v8CoverageDirs.filter(Boolean)
    : (v8CoverageDir ? [v8CoverageDir] : [])

  const catalog = await buildCanonicalCatalog(cwd, expectedBusinessModules)

  // Accumulator per canonical relPath: union of line hit counts across all V8 dumps
  const mergedByRelPath = new Map()
  for (const rec of catalog.records) {
    const lineHits = new Map()
    for (const l of rec.executableLines) lineHits.set(l.line, 0)
    mergedByRelPath.set(rec.relPath, {
      record: rec,
      dumpCount: 0,
      deduplicatedCopyCount: 0,
      deduplicatedSources: new Set(),
      lineHits,
    })
  }

  let v8JsonFileCount = 0
  let rawScriptEntries = 0
  let ignoredDependencyScripts = 0
  let deduplicatedCopyEntries = 0
  const deduplicatedCopiesList = []
  const deduplicatedPairsSeen = new Set()

  for (const dir of dirs) {
    let entries = []
    try {
      entries = readdirSync(dir)
        .filter(name => name.endsWith('.json'))
        .sort()
    } catch {
      continue
    }

    for (const fileName of entries) {
      let parsed
      try {
        parsed = JSON.parse(readFileSync(join(dir, fileName), 'utf8'))
      } catch {
        continue
      }
      v8JsonFileCount += 1
      const scripts = Array.isArray(parsed?.result) ? parsed.result : []
      for (const script of scripts) {
        const rawPath = parseFileUrl(script?.url)
        if (!rawPath) continue
        rawScriptEntries += 1

        const match = matchCanonicalRecord(rawPath, script, catalog)
        if (match.kind === 'dependencies') {
          ignoredDependencyScripts += 1
          continue
        }
        if (match.kind !== 'matched' || !match.record) {
          continue
        }

        const acc = mergedByRelPath.get(match.record.relPath)
        if (!acc) continue

        acc.dumpCount += 1
        if (match.isDeduplicatedCopy) {
          acc.deduplicatedCopyCount += 1
          deduplicatedCopyEntries += 1
          const copyKey = `${match.record.relPath}::${toPosix(rawPath)}`
          if (!deduplicatedPairsSeen.has(copyKey)) {
            deduplicatedPairsSeen.add(copyKey)
            deduplicatedCopiesList.push({
              canonicalPath: match.record.relPath,
              copyPath: toPosix(rawPath),
            })
          }
        }

        const dumpHits = evaluateScriptCoverageLines(
          script,
          match.record.executableLines,
          match.record.sourceLength,
        )
        for (const [lineNo, count] of dumpHits.entries()) {
          if (count > 0) {
            acc.lineHits.set(lineNo, (acc.lineHits.get(lineNo) ?? 0) + count)
          }
        }
      }
    }
  }

  const businessModules = []
  const upstreamModules = []
  const generatedModules = []

  for (const rec of catalog.records) {
    if (rec.category === 'excluded' || rec.category === 'dependencies') continue
    const acc = mergedByRelPath.get(rec.relPath)
    const collected = acc.dumpCount > 0
    const executableLines = rec.executableLines.length

    let coveredLines = 0
    const uncoveredLineNumbers = []
    if (collected) {
      for (const l of rec.executableLines) {
        if ((acc.lineHits.get(l.line) ?? 0) > 0) {
          coveredLines += 1
        } else {
          uncoveredLineNumbers.push(l.line)
        }
      }
    } else {
      for (const l of rec.executableLines) {
        uncoveredLineNumbers.push(l.line)
      }
    }

    const uncoveredLines = executableLines - coveredLines
    const lineCoveragePct = collected ? computePct(coveredLines, executableLines) : null

    const baseEntry = {
      path: rec.relPath,
      category: rec.category,
      role: rec.role,
      roleLabel: rec.roleLabel,
      status: collected ? 'collected' : 'uncollected',
      uncollectedReason: collected
        ? null
        : (v8JsonFileCount === 0
            ? 'No V8 coverage files were produced in this run'
            : 'Module was not executed or its subprocess V8 coverage was not collected'),
      dumpCount: acc.dumpCount,
      deduplicatedCopyCount: acc.deduplicatedCopyCount,
      coveredLines,
      executableLines,
      uncoveredLines,
      uncoveredLineNumbers,
      lineCoveragePct,
    }

    if (rec.category === 'business') {
      businessModules.push({
        ...baseEntry,
        targetPct: CORE_BUSINESS_TARGET_PCT,
        gapToTargetPct: lineCoveragePct === null
          ? CORE_BUSINESS_TARGET_PCT
          : computeGap(lineCoveragePct, CORE_BUSINESS_TARGET_PCT),
        meetsTarget: collected && lineCoveragePct >= CORE_BUSINESS_TARGET_PCT,
      })
    } else if (rec.category === 'upstream') {
      const { uncoveredLineNumbers: _omit, ...compactEntry } = baseEntry
      upstreamModules.push(compactEntry)
    } else if (rec.category === 'generated') {
      const { uncoveredLineNumbers: _omit, ...compactEntry } = baseEntry
      generatedModules.push(compactEntry)
    }
  }

  // Business summary & role breakdown
  let bizCovered = 0
  let bizExec = 0
  let bizCollectedCount = 0
  const uncollectedBusinessModules = []
  const byRoleMap = new Map()

  for (const mod of businessModules) {
    bizExec += mod.executableLines
    bizCovered += mod.coveredLines
    if (mod.status === 'collected') bizCollectedCount += 1
    else uncollectedBusinessModules.push(mod.path)

    const roleKey = mod.role ?? 'adapter'
    let roleAcc = byRoleMap.get(roleKey)
    if (!roleAcc) {
      roleAcc = {
        label: ROLE_LABELS[roleKey] ?? roleKey,
        moduleCount: 0,
        collectedCount: 0,
        uncollectedCount: 0,
        uncollectedModules: [],
        coveredLines: 0,
        executableLines: 0,
      }
      byRoleMap.set(roleKey, roleAcc)
    }
    roleAcc.moduleCount += 1
    roleAcc.executableLines += mod.executableLines
    roleAcc.coveredLines += mod.coveredLines
    if (mod.status === 'collected') {
      roleAcc.collectedCount += 1
    } else {
      roleAcc.uncollectedCount += 1
      roleAcc.uncollectedModules.push(mod.path)
    }
  }

  const byRole = {}
  for (const [roleKey, roleAcc] of [...byRoleMap.entries()].sort((a, b) => a[0].localeCompare(b[0]))) {
    const uncoveredLines = roleAcc.executableLines - roleAcc.coveredLines
    const roleStatus = roleAcc.collectedCount === 0
      ? 'uncollected'
      : (roleAcc.uncollectedCount > 0 ? 'incomplete' : 'collected')
    const lineCoveragePct = roleAcc.collectedCount === 0
      ? null
      : computePct(roleAcc.coveredLines, roleAcc.executableLines)
    byRole[roleKey] = {
      label: roleAcc.label,
      status: roleStatus,
      moduleCount: roleAcc.moduleCount,
      collectedCount: roleAcc.collectedCount,
      uncollectedCount: roleAcc.uncollectedCount,
      uncollectedModules: roleAcc.uncollectedModules,
      coveredLines: roleAcc.coveredLines,
      executableLines: roleAcc.executableLines,
      uncoveredLines,
      lineCoveragePct,
      targetPct: CORE_BUSINESS_TARGET_PCT,
      gapToTargetPct: lineCoveragePct === null
        ? CORE_BUSINESS_TARGET_PCT
        : computeGap(lineCoveragePct, CORE_BUSINESS_TARGET_PCT),
      meetsTarget: roleStatus === 'collected' && lineCoveragePct >= CORE_BUSINESS_TARGET_PCT,
    }
  }

  const bizStatus = businessModules.length === 0 || bizCollectedCount === 0
    ? 'uncollected'
    : (uncollectedBusinessModules.length > 0 ? 'incomplete' : 'collected')
  const bizLineCoveragePct = bizCollectedCount === 0
    ? null
    : computePct(bizCovered, bizExec)
  const bizSummary = {
    status: bizStatus,
    moduleCount: businessModules.length,
    collectedCount: bizCollectedCount,
    uncollectedCount: uncollectedBusinessModules.length,
    uncollectedModules: uncollectedBusinessModules,
    coveredLines: bizCovered,
    executableLines: bizExec,
    uncoveredLines: bizExec - bizCovered,
    lineCoveragePct: bizLineCoveragePct,
    targetPct: CORE_BUSINESS_TARGET_PCT,
    gapToTargetPct: bizLineCoveragePct === null
      ? CORE_BUSINESS_TARGET_PCT
      : computeGap(bizLineCoveragePct, CORE_BUSINESS_TARGET_PCT),
    meetsTarget: bizStatus === 'collected' && bizLineCoveragePct >= CORE_BUSINESS_TARGET_PCT,
  }

  const newBusinessLines = computeNewBusinessLinesReport({
    cwd,
    baseRef,
    businessModules,
    catalog,
  })

  const mergedCanonicalFiles = [...mergedByRelPath.values()].filter(a => a.dumpCount > 0).length

  return {
    schemaVersion: 1,
    language: 'node',
    status: bizStatus,
    commit: commit ?? resolveGitInfo(cwd, null).headCommit ?? 'unknown',
    generatedAt,
    reproduceCommand,
    redacted: false,
    targets: {
      coreBusinessPct: CORE_BUSINESS_TARGET_PCT,
      newBusinessPct: NEW_BUSINESS_TARGET_PCT,
    },
    summary: {
      business: bizSummary,
      byRole,
      nonBusiness: {
        upstream: summarizeNonBusiness(upstreamModules),
        generated: summarizeNonBusiness(generatedModules),
        dependencies: {
          ignoredScriptCount: ignoredDependencyScripts,
        },
      },
      deduplication: {
        v8DumpFileCount: v8JsonFileCount,
        rawScriptEntries,
        mergedCanonicalFiles,
        deduplicatedCopyEntries,
        deduplicatedCopies: deduplicatedCopiesList,
      },
    },
    newBusinessLines,
    modules: businessModules,
    nonBusinessModules: {
      upstream: upstreamModules,
      generated: generatedModules,
    },
  }
}
