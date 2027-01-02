import { spawnSync } from 'node:child_process'
import { realpathSync } from 'node:fs'
import { readdir, readFile } from 'node:fs/promises'
import { join, posix, relative, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { sanitizeReport } from './sanitize.mjs'

const defaultRepoRoot = fileURLToPath(new URL('../..', import.meta.url))
export const DEFAULT_SWIFT_COVERAGE_SCOPE_PATH = 'docs/testing/swift-coverage-scope.json'
export const DEFAULT_SWIFT_COVERAGE_TARGETS = {
  coreBusinessPct: 90,
  newBusinessPct: 85,
}

function compareStrings(a, b) {
  return a < b ? -1 : a > b ? 1 : 0
}

function roundPct(value) {
  if (value === null || value === undefined || Number.isNaN(value)) return null
  return Math.round(value * 100) / 100
}

function computeLinePct(covered, executable) {
  if (!executable || executable <= 0) return null
  return roundPct((covered / executable) * 100)
}

function computeGapToTarget(pct, targetPct) {
  if (pct === null || pct === undefined) return null
  return Math.max(0, roundPct(targetPct - pct))
}

function tryRealpath(filePath) {
  try {
    return realpathSync(filePath)
  } catch {
    return resolve(filePath)
  }
}

export function normalizeCoverageFilePath(filename, { cwd } = {}) {
  if (!filename) return ''
  const raw = String(filename)
  if (!cwd) {
    return raw.split(sep).join(posix.sep).replace(/^\.\//, '')
  }

  const cwdNorm = resolve(cwd)
  const cwdReal = tryRealpath(cwdNorm)

  for (const base of new Set([cwdReal, cwdNorm])) {
    const candidate = raw.startsWith('/') ? raw : resolve(base, raw)
    const rel = relative(base, candidate)
    if (rel && !rel.startsWith('..') && !rel.startsWith('/')) {
      return rel.split(sep).join(posix.sep)
    }
    const candidateReal = tryRealpath(candidate)
    const relReal = relative(base, candidateReal)
    if (relReal && !relReal.startsWith('..') && !relReal.startsWith('/')) {
      return relReal.split(sep).join(posix.sep)
    }
  }

  const posixRaw = raw.split(sep).join(posix.sep)
  const checkoutsMatch = posixRaw.match(/(?:^|\/)(\.build\/checkouts\/.+|SourcePackages\/checkouts\/.+)$/)
  if (checkoutsMatch) {
    return checkoutsMatch[1]
  }
  return posixRaw
}

function globToRegExp(pattern) {
  let regex = '^'
  let i = 0
  while (i < pattern.length) {
    const ch = pattern[i]
    if (ch === '*' && pattern[i + 1] === '*') {
      if (pattern[i + 2] === '/') {
        regex += '(?:.+/)?'
        i += 3
      } else {
        regex += '.*'
        i += 2
      }
    } else if (ch === '*') {
      regex += '[^/]*'
      i += 1
    } else if (ch === '?') {
      regex += '[^/]'
      i += 1
    } else {
      regex += ch.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
      i += 1
    }
  }
  regex += '$'
  return new RegExp(regex)
}

function matchesAnyPattern(relPath, patterns = []) {
  for (const pattern of patterns) {
    if (globToRegExp(pattern).test(relPath)) return true
  }
  return false
}

export async function loadSwiftCoverageScope(scopePath = null, { cwd = defaultRepoRoot } = {}) {
  const targetPath = scopePath
    ? resolve(cwd, scopePath)
    : resolve(cwd, DEFAULT_SWIFT_COVERAGE_SCOPE_PATH)
  try {
    const raw = await readFile(targetPath, 'utf8')
    return JSON.parse(raw)
  } catch (error) {
    if (scopePath || cwd === defaultRepoRoot) throw error
    const fallbackPath = resolve(defaultRepoRoot, DEFAULT_SWIFT_COVERAGE_SCOPE_PATH)
    const raw = await readFile(fallbackPath, 'utf8')
    return JSON.parse(raw)
  }
}

export function classifySwiftFile(relPath, scopeConfig) {
  const norm = String(relPath ?? '').split(sep).join(posix.sep).replace(/^\.\//, '')

  if (matchesAnyPattern(norm, scopeConfig.excludePatterns ?? ['Tests/**'])) {
    return { category: 'tests', moduleId: 'tests', moduleName: 'Tests' }
  }

  if (
    matchesAnyPattern(norm, scopeConfig.dependencyPatterns ?? []) ||
    norm.startsWith('/') ||
    norm.startsWith('../')
  ) {
    return { category: 'dependencies', moduleId: 'dependencies', moduleName: 'External Dependencies' }
  }

  const generatedPatterns = [
    ...(scopeConfig.generatedPatterns ?? []),
    '.build/**/DerivedSources/**',
    '.build/**/*.derived/**',
    '.build/out/**',
  ]
  if (matchesAnyPattern(norm, generatedPatterns)) {
    return { category: 'generated', moduleId: 'generated', moduleName: 'Generated Code' }
  }

  for (const mod of scopeConfig.coreBusinessModules ?? []) {
    const explicitFiles = mod.files ?? []
    if (explicitFiles.includes(norm)) {
      return {
        category: 'core_business',
        moduleId: mod.id,
        moduleName: mod.name ?? mod.id,
      }
    }
    for (const dir of mod.directories ?? []) {
      const prefix = dir.replace(/\/+$/, '') + '/'
      if (norm.startsWith(prefix)) {
        return {
          category: 'core_business',
          moduleId: mod.id,
          moduleName: mod.name ?? mod.id,
        }
      }
    }
  }

  for (const dir of scopeConfig.pureLayoutDirectories ?? []) {
    const prefix = dir.replace(/\/+$/, '') + '/'
    if (norm.startsWith(prefix)) {
      return {
        category: 'pure_layout',
        moduleId: 'pure_layout',
        moduleName: 'Pure Layout & Visual Views',
      }
    }
  }

  return {
    category: 'pure_layout',
    moduleId: 'pure_layout',
    moduleName: 'Pure Layout & Visual Views',
  }
}

/**
 * Mirrors LLVM's LineCoverageStats (llvm/lib/ProfileData/Coverage/CoverageMapping.cpp)
 * to derive exact executable, covered, and uncovered line numbers from llvm-cov export segments.
 *
 * Each llvm-cov segment tuple is:
 *   [line, col, count, hasCount, isRegionEntry, isGapRegion]
 */
export function extractFileLineCoverage(llvmFile) {
  const rawSegments = Array.isArray(llvmFile?.segments) ? llvmFile.segments : []
  const segments = rawSegments
    .filter(seg => Array.isArray(seg) && seg.length >= 5)
    .map(seg => ({
      line: Number(seg[0]),
      col: Number(seg[1]),
      count: Number(seg[2]),
      hasCount: Boolean(seg[3]),
      isRegionEntry: Boolean(seg[4]),
      isGapRegion: Boolean(seg[5] ?? false),
    }))
    .sort((a, b) => (a.line - b.line) || (a.col - b.col))

  const coveredLineNumbers = []
  const uncoveredLineNumbers = []
  const lineCounts = new Map()

  if (segments.length > 0) {
    const byLine = new Map()
    let minLine = segments[0].line
    let maxLine = segments[0].line
    for (const seg of segments) {
      if (seg.line < minLine) minLine = seg.line
      if (seg.line > maxLine) maxLine = seg.line
      if (!byLine.has(seg.line)) byLine.set(seg.line, [])
      byLine.get(seg.line).push(seg)
    }

    let wrapped = null
    for (let line = minLine; line <= maxLine; line += 1) {
      const lineSegs = byLine.get(line) ?? []

      const isStartOfSkippedRegion = seg => !seg.hasCount && seg.isRegionEntry
      const hasStartOfSkippedRegion =
        lineSegs.length > 0 && isStartOfSkippedRegion(lineSegs[0])

      let mapped = false
      let executionCount = 0

      const wrappedCounts =
        wrapped !== null &&
        wrapped.hasCount &&
        !wrapped.isGapRegion &&
        !hasStartOfSkippedRegion

      const firstSeg = lineSegs[0] ?? null
      const wrappedSupersededAtCol1 =
        firstSeg !== null && firstSeg.col === 1 && (!firstSeg.hasCount || firstSeg.isRegionEntry)

      if (wrappedCounts && !wrappedSupersededAtCol1) {
        mapped = true
        executionCount = wrapped.count
      }

      for (const seg of lineSegs) {
        if (seg.hasCount && seg.isRegionEntry && !seg.isGapRegion) {
          mapped = true
          if (seg.count > executionCount) {
            executionCount = seg.count
          }
        }
      }

      if (mapped) {
        lineCounts.set(line, executionCount)
        if (executionCount > 0) {
          coveredLineNumbers.push(line)
        } else {
          uncoveredLineNumbers.push(line)
        }
      }

      if (lineSegs.length > 0) {
        wrapped = lineSegs[lineSegs.length - 1]
      }
    }
  }

  const summaryLines = llvmFile?.summary?.lines
  const executableLines = coveredLineNumbers.length + uncoveredLineNumbers.length

  return {
    executableLines,
    coveredLines: coveredLineNumbers.length,
    uncoveredLines: uncoveredLineNumbers.length,
    coveredLineNumbers,
    uncoveredLineNumbers,
    lineCounts,
    llvmSummaryLines: summaryLines
      ? {
          count: Number(summaryLines.count ?? 0),
          covered: Number(summaryLines.covered ?? 0),
        }
      : null,
  }
}

export function mergeFileLineCoverage(a, b) {
  const mergedCounts = new Map(a.lineCounts)
  for (const [line, count] of b.lineCounts.entries()) {
    mergedCounts.set(line, (mergedCounts.get(line) ?? 0) + count)
  }
  const lines = [...mergedCounts.keys()].sort((x, y) => x - y)
  const coveredLineNumbers = []
  const uncoveredLineNumbers = []
  for (const line of lines) {
    if ((mergedCounts.get(line) ?? 0) > 0) {
      coveredLineNumbers.push(line)
    } else {
      uncoveredLineNumbers.push(line)
    }
  }
  return {
    executableLines: lines.length,
    coveredLines: coveredLineNumbers.length,
    uncoveredLines: uncoveredLineNumbers.length,
    coveredLineNumbers,
    uncoveredLineNumbers,
    lineCounts: mergedCounts,
    llvmSummaryLines: null,
  }
}

export function parseLlvmCovExport(codecovJson, { cwd } = {}) {
  const exportsList = Array.isArray(codecovJson) ? codecovJson : [codecovJson]
  const files = new Map()

  for (const exp of exportsList) {
    if (!exp || !Array.isArray(exp.data)) continue
    for (const datum of exp.data) {
      if (!datum || !Array.isArray(datum.files)) continue
      for (const llvmFile of datum.files) {
        if (!llvmFile?.filename) continue
        const relPath = normalizeCoverageFilePath(llvmFile.filename, { cwd })
        const extracted = extractFileLineCoverage(llvmFile)
        if (files.has(relPath)) {
          files.set(relPath, mergeFileLineCoverage(files.get(relPath), extracted))
        } else {
          files.set(relPath, extracted)
        }
      }
    }
  }

  return { files }
}

function summarizeBucket({ id, name, category, fileEntries, targetPct = null }) {
  const sortedEntries = [...fileEntries].sort((a, b) => compareStrings(a.path, b.path))
  let coveredLines = 0
  let executableLines = 0
  let uncoveredLines = 0
  let collectedFileCount = 0
  const uncollectedFiles = []

  const files = sortedEntries.map(entry => {
    if (entry.status === 'collected') {
      collectedFileCount += 1
      coveredLines += entry.coveredLines
      executableLines += entry.executableLines
      uncoveredLines += entry.uncoveredLines
      return {
        path: entry.path,
        status: 'collected',
        coveredLines: entry.coveredLines,
        executableLines: entry.executableLines,
        uncoveredLines: entry.uncoveredLines,
        lineCoveragePct: computeLinePct(entry.coveredLines, entry.executableLines),
      }
    }
    uncollectedFiles.push(entry.path)
    return {
      path: entry.path,
      status: 'uncollected',
      coveredLines: 0,
      executableLines: 0,
      uncoveredLines: 0,
      lineCoveragePct: null,
    }
  })

  const expectedFileCount = files.length
  const uncollectedFileCount = uncollectedFiles.length
  let status
  if (expectedFileCount === 0) {
    status = 'empty'
  } else if (collectedFileCount === 0) {
    status = 'uncollected'
  } else if (uncollectedFileCount > 0) {
    status = 'partial'
  } else {
    status = 'collected'
  }

  const lineCoveragePct = status === 'uncollected' ? null : computeLinePct(coveredLines, executableLines)
  const gapToTargetPct =
    targetPct === null || lineCoveragePct === null ? null : computeGapToTarget(lineCoveragePct, targetPct)
  const meetsTarget =
    targetPct === null
      ? null
      : status === 'collected' && lineCoveragePct !== null && lineCoveragePct >= targetPct

  return {
    id,
    name,
    category,
    status,
    coveredLines,
    executableLines,
    uncoveredLines,
    lineCoveragePct,
    ...(targetPct !== null ? { targetPct, gapToTargetPct, meetsTarget } : {}),
    expectedFileCount,
    collectedFileCount,
    uncollectedFileCount,
    uncollectedFiles,
    files,
  }
}

export function parseGitDiffAddedLines(diffText) {
  const result = new Map()
  if (!diffText) return result

  let currentFile = null
  for (const line of String(diffText).split(/\r?\n/)) {
    if (line.startsWith('+++ ')) {
      let target = line.slice(4).trim()
      if (target === '/dev/null') {
        currentFile = null
        continue
      }
      if (target.startsWith('"') && target.endsWith('"')) {
        target = target.slice(1, -1)
      }
      if (target.startsWith('b/')) {
        target = target.slice(2)
      }
      currentFile = target.split(sep).join(posix.sep).replace(/^\.\//, '')
      continue
    }

    if (currentFile && line.startsWith('@@ ')) {
      const match = line.match(/^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/)
      if (!match) continue
      const start = Number(match[1])
      const count = match[2] === undefined ? 1 : Number(match[2])
      if (count <= 0) continue
      if (!result.has(currentFile)) {
        result.set(currentFile, new Set())
      }
      const set = result.get(currentFile)
      for (let ln = start; ln < start + count; ln += 1) {
        set.add(ln)
      }
    }
  }

  return result
}

function evaluateNewBusinessLines({
  parsedFiles,
  addedLinesByFile,
  scopeConfig,
  targets,
  baseRef,
  baseCommit,
  baseRefError = null,
}) {
  const targetPct = targets.newBusinessPct
  if (baseRefError) {
    return {
      status: 'unavailable',
      displayStatus: '基准不可用',
      comparisonMethod: 'git_diff_added_executable_lines',
      baseRef,
      baseCommit: null,
      reason: baseRefError,
      hasUncollectedGaps: false,
      coveredLines: 0,
      executableLines: 0,
      uncoveredLines: 0,
      lineCoveragePct: null,
      targetPct,
      gapToTargetPct: null,
      meetsTarget: false,
      uncollectedFiles: [],
      files: [],
    }
  }

  const entriesMap = addedLinesByFile instanceof Map
    ? addedLinesByFile
    : new Map(Object.entries(addedLinesByFile ?? {}))

  let coveredLines = 0
  let executableLines = 0
  let uncoveredLines = 0
  const uncollectedFiles = []
  const files = []

  for (const relPath of [...entriesMap.keys()].sort(compareStrings)) {
    const rawLineSet = entriesMap.get(relPath)
    const addedLineNumbers = [...(rawLineSet ?? [])]
      .map(Number)
      .filter(n => Number.isInteger(n) && n > 0)
      .sort((a, b) => a - b)
    if (addedLineNumbers.length === 0) continue

    const cls = classifySwiftFile(relPath, scopeConfig)
    if (cls.category !== 'core_business') continue

    const cov = parsedFiles.get(relPath)
    if (!cov) {
      uncollectedFiles.push(relPath)
      files.push({
        path: relPath,
        moduleId: cls.moduleId,
        moduleName: cls.moduleName,
        status: 'uncollected',
        addedLineCount: addedLineNumbers.length,
        coveredLines: 0,
        executableLines: 0,
        uncoveredLines: 0,
        lineCoveragePct: null,
        coveredLineNumbers: [],
        uncoveredLineNumbers: [],
      })
      continue
    }

    const fileCovered = []
    const fileUncovered = []
    for (const ln of addedLineNumbers) {
      if (!cov.lineCounts.has(ln)) continue
      if ((cov.lineCounts.get(ln) ?? 0) > 0) {
        fileCovered.push(ln)
      } else {
        fileUncovered.push(ln)
      }
    }

    const fileExec = fileCovered.length + fileUncovered.length
    if (fileExec === 0) continue

    coveredLines += fileCovered.length
    executableLines += fileExec
    uncoveredLines += fileUncovered.length
    files.push({
      path: relPath,
      moduleId: cls.moduleId,
      moduleName: cls.moduleName,
      status: 'collected',
      addedLineCount: addedLineNumbers.length,
      coveredLines: fileCovered.length,
      executableLines: fileExec,
      uncoveredLines: fileUncovered.length,
      lineCoveragePct: computeLinePct(fileCovered.length, fileExec),
      coveredLineNumbers: fileCovered,
      uncoveredLineNumbers: fileUncovered,
    })
  }

  uncollectedFiles.sort(compareStrings)
  const hasUncollectedGaps = uncollectedFiles.length > 0

  if (hasUncollectedGaps) {
    const pct = computeLinePct(coveredLines, executableLines)
    return {
      status: 'incomplete',
      displayStatus: '未采集',
      comparisonMethod: 'git_diff_added_executable_lines',
      baseRef,
      baseCommit,
      hasUncollectedGaps: true,
      coveredLines,
      executableLines,
      uncoveredLines,
      lineCoveragePct: pct,
      targetPct,
      gapToTargetPct: computeGapToTarget(pct, targetPct),
      meetsTarget: false,
      uncollectedFiles,
      completenessNote: `New business lines include ${uncollectedFiles.length} uncollected file(s) [${uncollectedFiles.join(', ')}]; cannot mark target met until collected.`,
      files,
    }
  }

  if (executableLines === 0) {
    return {
      status: 'not_applicable',
      displayStatus: '不适用',
      comparisonMethod: 'git_diff_added_executable_lines',
      baseRef,
      baseCommit,
      hasUncollectedGaps: false,
      coveredLines: 0,
      executableLines: 0,
      uncoveredLines: 0,
      lineCoveragePct: null,
      targetPct,
      gapToTargetPct: null,
      meetsTarget: null,
      uncollectedFiles: [],
      files: [],
    }
  }

  const pct = computeLinePct(coveredLines, executableLines)
  return {
    status: 'applicable',
    displayStatus: '已评估',
    comparisonMethod: 'git_diff_added_executable_lines',
    baseRef,
    baseCommit,
    hasUncollectedGaps: false,
    coveredLines,
    executableLines,
    uncoveredLines,
    lineCoveragePct: pct,
    targetPct,
    gapToTargetPct: computeGapToTarget(pct, targetPct),
    meetsTarget: pct !== null && pct >= targetPct,
    uncollectedFiles: [],
    files,
  }
}

export function evaluateSwiftCoverage({
  llvmCovExports = [],
  expectedFiles = [],
  scopeConfig,
  addedLinesByFile = null,
  metadata = {},
  cwd = null,
}) {
  const targets = {
    coreBusinessPct: scopeConfig?.targets?.coreBusinessPct ?? DEFAULT_SWIFT_COVERAGE_TARGETS.coreBusinessPct,
    newBusinessPct: scopeConfig?.targets?.newBusinessPct ?? DEFAULT_SWIFT_COVERAGE_TARGETS.newBusinessPct,
  }

  const parsed = parseLlvmCovExport(llvmCovExports, { cwd })

  const allPaths = new Set()
  for (const relPath of expectedFiles) {
    allPaths.add(normalizeCoverageFilePath(relPath, { cwd }))
  }
  for (const relPath of parsed.files.keys()) {
    allPaths.add(relPath)
  }

  const coreBuckets = new Map()
  for (const mod of scopeConfig?.coreBusinessModules ?? []) {
    coreBuckets.set(mod.id, {
      id: mod.id,
      name: mod.name ?? mod.id,
      description: mod.description ?? null,
      entries: [],
    })
  }

  const nonBusinessBuckets = {
    pure_layout: { id: 'pure_layout', name: 'Pure Layout & Visual Views', entries: [] },
    generated: { id: 'generated', name: 'Generated Code', entries: [] },
    dependencies: { id: 'dependencies', name: 'External Dependencies', entries: [] },
  }

  let excludedTestFilesCount = 0

  for (const relPath of [...allPaths].sort(compareStrings)) {
    const cls = classifySwiftFile(relPath, scopeConfig)
    if (cls.category === 'tests') {
      excludedTestFilesCount += 1
      continue
    }

    const cov = parsed.files.get(relPath)
    const entry = cov
      ? {
          path: relPath,
          status: 'collected',
          coveredLines: cov.coveredLines,
          executableLines: cov.executableLines,
          uncoveredLines: cov.uncoveredLines,
          lineCounts: cov.lineCounts,
        }
      : {
          path: relPath,
          status: 'uncollected',
          coveredLines: 0,
          executableLines: 0,
          uncoveredLines: 0,
          lineCounts: null,
        }

    if (cls.category === 'core_business') {
      if (!coreBuckets.has(cls.moduleId)) {
        coreBuckets.set(cls.moduleId, {
          id: cls.moduleId,
          name: cls.moduleName,
          description: null,
          entries: [],
        })
      }
      coreBuckets.get(cls.moduleId).entries.push(entry)
    } else if (nonBusinessBuckets[cls.category]) {
      nonBusinessBuckets[cls.category].entries.push(entry)
    }
  }

  const modules = []
  let coreCovered = 0
  let coreExecutable = 0
  let coreUncovered = 0
  let coreExpectedFiles = 0
  let coreCollectedFiles = 0
  const uncollectedModules = []
  const coreUncollectedFiles = []

  for (const bucket of coreBuckets.values()) {
    const modSummary = summarizeBucket({
      id: bucket.id,
      name: bucket.name,
      category: 'core_business',
      fileEntries: bucket.entries,
      targetPct: targets.coreBusinessPct,
    })
    if (bucket.description) {
      modSummary.description = bucket.description
    }
    modules.push(modSummary)

    coreCovered += modSummary.coveredLines
    coreExecutable += modSummary.executableLines
    coreUncovered += modSummary.uncoveredLines
    coreExpectedFiles += modSummary.expectedFileCount
    coreCollectedFiles += modSummary.collectedFileCount
    if (modSummary.status === 'uncollected' || modSummary.status === 'partial') {
      uncollectedModules.push(modSummary.id)
      coreUncollectedFiles.push(...modSummary.uncollectedFiles)
    }
  }

  coreUncollectedFiles.sort(compareStrings)
  const hasUncollectedGaps = coreUncollectedFiles.length > 0 || uncollectedModules.length > 0
  const coreLineCoveragePct = computeLinePct(coreCovered, coreExecutable)
  const coreGapToTargetPct = computeGapToTarget(coreLineCoveragePct, targets.coreBusinessPct)
  const coreMeetsTarget =
    !hasUncollectedGaps &&
    coreLineCoveragePct !== null &&
    coreLineCoveragePct >= targets.coreBusinessPct

  const completenessNote = hasUncollectedGaps
    ? `Incomplete coverage: ${uncollectedModules.length} module(s) [${uncollectedModules.join(', ')}] have ${coreUncollectedFiles.length} uncollected file(s); aggregate percentages reflect collected files only and cannot satisfy the target until gaps are collected.`
    : null

  const nonBusinessCategories = {
    pure_layout: summarizeBucket({
      id: 'pure_layout',
      name: nonBusinessBuckets.pure_layout.name,
      category: 'pure_layout',
      fileEntries: nonBusinessBuckets.pure_layout.entries,
    }),
    generated: summarizeBucket({
      id: 'generated',
      name: nonBusinessBuckets.generated.name,
      category: 'generated',
      fileEntries: nonBusinessBuckets.generated.entries,
    }),
    dependencies: summarizeBucket({
      id: 'dependencies',
      name: nonBusinessBuckets.dependencies.name,
      category: 'dependencies',
      fileEntries: nonBusinessBuckets.dependencies.entries,
    }),
  }

  const resolvedBaseRef = metadata.baseRef ?? scopeConfig?.defaultBaseRef ?? 'origin/main'
  const newBusinessLines = evaluateNewBusinessLines({
    parsedFiles: parsed.files,
    addedLinesByFile,
    scopeConfig,
    targets,
    baseRef: resolvedBaseRef,
    baseCommit: metadata.baseCommit ?? null,
    baseRefError: metadata.baseRefError ?? null,
  })

  return {
    schemaVersion: 1,
    language: 'swift',
    targets,
    metadata: {
      command: metadata.command ?? null,
      commit: metadata.commit ?? null,
      swiftVersion: metadata.swiftVersion ?? null,
      baseRef: resolvedBaseRef,
      baseCommit: metadata.baseCommit ?? null,
      timestamp: metadata.timestamp ?? new Date().toISOString(),
      codecovPaths: metadata.codecovPaths ?? [],
      excludedTestFilesCount,
    },
    coreBusiness: {
      status: hasUncollectedGaps ? 'incomplete' : (coreExpectedFiles > 0 ? 'complete' : 'empty'),
      hasUncollectedGaps,
      coveredLines: coreCovered,
      executableLines: coreExecutable,
      uncoveredLines: coreUncovered,
      lineCoveragePct: coreLineCoveragePct,
      targetPct: targets.coreBusinessPct,
      gapToTargetPct: coreGapToTargetPct,
      meetsTarget: coreMeetsTarget,
      expectedFileCount: coreExpectedFiles,
      collectedFileCount: coreCollectedFiles,
      uncollectedFileCount: coreUncollectedFiles.length,
      uncollectedModules,
      uncollectedFiles: coreUncollectedFiles,
      completenessNote,
    },
    modules,
    nonBusinessCategories,
    newBusinessLines,
  }
}

function defaultExec(command, args, options = {}) {
  const result = spawnSync(command, args, {
    cwd: options.cwd,
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
    env: options.env ?? process.env,
  })
  return {
    status: result.status,
    signal: result.signal,
    stdout: result.stdout ?? '',
    stderr: result.stderr ?? '',
    error: result.error ?? null,
  }
}

async function listSwiftFilesRecursively(cwd, relDir) {
  const absDir = resolve(cwd, relDir)
  let entries
  try {
    entries = await readdir(absDir, { withFileTypes: true })
  } catch (error) {
    if (error?.code === 'ENOENT') return []
    throw error
  }
  const files = []
  for (const entry of entries) {
    const childRel = posix.join(relDir.split(sep).join(posix.sep).replace(/\/+$/, ''), entry.name)
    if (entry.isDirectory()) {
      files.push(...await listSwiftFilesRecursively(cwd, childRel))
    } else if (entry.isFile() && entry.name.endsWith('.swift')) {
      files.push(childRel)
    }
  }
  return files
}

export async function discoverExpectedSwiftFiles({ cwd, scopeConfig }) {
  const found = new Set()
  const dirsToScan = new Set()

  for (const mod of scopeConfig?.coreBusinessModules ?? []) {
    for (const dir of mod.directories ?? []) {
      dirsToScan.add(dir)
    }
    for (const file of mod.files ?? []) {
      const absFile = resolve(cwd, file)
      try {
        await readFile(absFile)
        found.add(file.split(sep).join(posix.sep).replace(/^\.\//, ''))
      } catch (error) {
        if (error?.code !== 'ENOENT') throw error
      }
    }
  }

  for (const dir of scopeConfig?.pureLayoutDirectories ?? []) {
    dirsToScan.add(dir)
  }

  for (const dir of dirsToScan) {
    const listed = await listSwiftFilesRecursively(cwd, dir)
    for (const f of listed) {
      found.add(f)
    }
  }

  return [...found].sort(compareStrings)
}

export function resolveSwiftVersion({ cwd, swiftBin = 'swift', exec = defaultExec } = {}) {
  const res = exec(swiftBin, ['--version'], { cwd })
  if (res.error || res.status !== 0) return null
  const firstLine = (res.stdout || res.stderr || '').split(/\r?\n/).map(s => s.trim()).find(Boolean)
  return firstLine ?? null
}

export function resolveSwiftCodecovPath({ cwd, swiftBin = 'swift', exec = defaultExec } = {}) {
  const res = exec(swiftBin, ['test', '--show-codecov-path'], { cwd })
  if (res.error || res.status !== 0) {
    return {
      path: null,
      error: res.error
        ? res.error.message
        : (res.stderr || res.stdout || `exit code ${res.status ?? 'null'}`).trim(),
    }
  }
  const codecovPath = (res.stdout || '').trim().split(/\r?\n/).pop()?.trim() ?? ''
  return { path: codecovPath || null, error: codecovPath ? null : 'Empty codecov path' }
}

export async function collectGitAddedSwiftLines({ cwd, baseRef = 'origin/main', exec = defaultExec } = {}) {
  const rev = exec('git', ['rev-parse', '--verify', `${baseRef}^{commit}`], { cwd })
  if (rev.error || rev.status !== 0) {
    return {
      baseRef,
      baseCommit: null,
      addedLinesByFile: new Map(),
      error: `Unable to resolve git base ref ${JSON.stringify(baseRef)}: ${(rev.stderr || rev.error?.message || 'unknown error').trim()}`,
    }
  }
  const baseCommit = (rev.stdout || '').trim()

  const diffRun = exec(
    'git',
    ['diff', '--unified=0', '--no-color', '--diff-filter=AM', baseCommit, '--', '*.swift'],
    { cwd },
  )
  if (diffRun.error || diffRun.status !== 0) {
    return {
      baseRef,
      baseCommit,
      addedLinesByFile: new Map(),
      error: `git diff failed against ${baseRef}: ${(diffRun.stderr || diffRun.error?.message || 'unknown error').trim()}`,
    }
  }

  const addedLinesByFile = parseGitDiffAddedLines(diffRun.stdout)

  const untrackedRun = exec(
    'git',
    ['ls-files', '--others', '--exclude-standard', '--', '*.swift'],
    { cwd },
  )
  if (!untrackedRun.error && untrackedRun.status === 0) {
    const untrackedFiles = (untrackedRun.stdout || '')
      .split(/\r?\n/)
      .map(s => s.trim())
      .filter(Boolean)
    for (const relPath of untrackedFiles) {
      try {
        const content = await readFile(join(cwd, relPath), 'utf8')
        const lineCount = content.split(/\r?\n/).length
        const set = addedLinesByFile.get(relPath) ?? new Set()
        for (let ln = 1; ln <= lineCount; ln += 1) {
          set.add(ln)
        }
        addedLinesByFile.set(relPath, set)
      } catch {
        // Ignore unreadable untracked files
      }
    }
  }

  return {
    baseRef,
    baseCommit,
    addedLinesByFile,
    error: null,
  }
}

export async function collectSwiftCoverage({
  cwd = process.cwd(),
  swiftBin = 'swift',
  codecovExports = null,
  codecovPaths = [],
  baseRef = null,
  scopeConfigPath = null,
  command = null,
  commit = null,
  exec = defaultExec,
} = {}) {
  const scopeConfig = await loadSwiftCoverageScope(scopeConfigPath, { cwd })
  const resolvedBaseRef = baseRef ?? scopeConfig.defaultBaseRef ?? 'origin/main'
  const expectedFiles = await discoverExpectedSwiftFiles({ cwd, scopeConfig })
  const swiftVersion = resolveSwiftVersion({ cwd, swiftBin, exec })
  const gitDiff = await collectGitAddedSwiftLines({ cwd, baseRef: resolvedBaseRef, exec })

  const loadedExports = []
  const normalizedPaths = []
  if (Array.isArray(codecovExports) && codecovExports.length > 0) {
    loadedExports.push(...codecovExports)
  } else {
    for (const p of codecovPaths) {
      if (!p) continue
      normalizedPaths.push(normalizeCoverageFilePath(p, { cwd }))
      try {
        const raw = await readFile(p, 'utf8')
        loadedExports.push(JSON.parse(raw))
      } catch {
        // Missing/unreadable codecov JSON leaves affected modules explicitly marked uncollected
      }
    }
  }

  const resolvedCommit = commit ?? (() => {
    const res = exec('git', ['rev-parse', 'HEAD'], { cwd })
    return !res.error && res.status === 0 ? (res.stdout || '').trim() : 'unknown'
  })()

  const rawResult = evaluateSwiftCoverage({
    llvmCovExports: loadedExports,
    expectedFiles,
    scopeConfig,
    addedLinesByFile: gitDiff.addedLinesByFile,
    cwd,
    metadata: {
      command,
      commit: resolvedCommit,
      swiftVersion,
      baseRef: resolvedBaseRef,
      baseCommit: gitDiff.baseCommit,
      baseRefError: gitDiff.error,
      timestamp: new Date().toISOString(),
      codecovPaths: normalizedPaths.length > 0
        ? normalizedPaths
        : codecovPaths.filter(Boolean).map(p => normalizeCoverageFilePath(p, { cwd })),
    },
  })

  return sanitizeReport(rawResult, { cwd })
}

function escapeHtml(value) {
  if (value === null || value === undefined) return ''
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

function formatPct(value) {
  if (value === null || value === undefined) return '—'
  return `${Number(value).toFixed(2)}%`
}

const COVERAGE_STATUS_COLORS = {
  complete: '#15803d',
  collected: '#15803d',
  applicable: '#1d4ed8',
  not_applicable: '#6b7280',
  partial: '#b45309',
  incomplete: '#9a3412',
  uncollected: '#991b1b',
  unavailable: '#7e22ce',
  empty: '#6b7280',
}

function renderCoverageBadge(status, label = null) {
  const color = COVERAGE_STATUS_COLORS[status] ?? '#374151'
  return `<span class="badge" style="background:${color}">${escapeHtml(label ?? status)}</span>`
}

export function renderSwiftCoverageHtmlSection(swiftCoverage) {
  if (!swiftCoverage) return ''
  const cb = swiftCoverage.coreBusiness ?? {}
  const nb = swiftCoverage.newBusinessLines ?? {}
  const meta = swiftCoverage.metadata ?? {}

  const warningBanner = cb.hasUncollectedGaps
    ? `<div class="case-card" style="border-left:4px solid #991b1b;background:#fef2f2;">
  <strong>Uncollected Swift Coverage Gap:</strong> ${escapeHtml(cb.completenessNote ?? '')}
</div>`
    : ''

  const moduleRows = (swiftCoverage.modules ?? []).map(m => `<tr data-swift-module="${escapeHtml(m.id)}" data-swift-module-status="${escapeHtml(m.status)}">
  <td><strong>${escapeHtml(m.name)}</strong><div class="muted">${escapeHtml(m.description ?? '')}</div></td>
  <td>${renderCoverageBadge(m.status)}</td>
  <td>${escapeHtml(m.collectedFileCount)}/${escapeHtml(m.expectedFileCount)}</td>
  <td>${escapeHtml(m.coveredLines)}</td>
  <td>${escapeHtml(m.executableLines)}</td>
  <td>${escapeHtml(m.uncoveredLines)}</td>
  <td>${escapeHtml(formatPct(m.lineCoveragePct))}</td>
  <td>${m.gapToTargetPct === null || m.gapToTargetPct === undefined ? '—' : escapeHtml(`${Number(m.gapToTargetPct).toFixed(2)}%`)}</td>
  <td>${m.uncollectedFiles?.length ? `<code>${escapeHtml(m.uncollectedFiles.join(', '))}</code>` : '—'}</td>
</tr>`).join('\n')

  const nonBusinessList = Object.values(swiftCoverage.nonBusinessCategories ?? {})
  const nonBusinessRows = nonBusinessList.map(cat => `<tr data-swift-category="${escapeHtml(cat.category)}">
  <td><strong>${escapeHtml(cat.name)}</strong> (<code>${escapeHtml(cat.category)}</code>)</td>
  <td>${renderCoverageBadge(cat.status)}</td>
  <td>${escapeHtml(cat.collectedFileCount)}/${escapeHtml(cat.expectedFileCount)}</td>
  <td>${escapeHtml(cat.coveredLines)}</td>
  <td>${escapeHtml(cat.executableLines)}</td>
  <td>${escapeHtml(cat.uncoveredLines)}</td>
  <td>${escapeHtml(formatPct(cat.lineCoveragePct))}</td>
</tr>`).join('\n')

  const newFilesRows = (nb.files ?? []).map(f => `<tr>
  <td><code>${escapeHtml(f.path)}</code></td>
  <td>${escapeHtml(f.moduleName)}</td>
  <td>${renderCoverageBadge(f.status)}</td>
  <td>${escapeHtml(f.coveredLines)}</td>
  <td>${escapeHtml(f.executableLines)}</td>
  <td>${escapeHtml(f.uncoveredLines)}</td>
  <td>${escapeHtml(formatPct(f.lineCoveragePct))}</td>
</tr>`).join('\n')

  return `
  <section id="swift-coverage" data-swift-core-status="${escapeHtml(cb.status)}" data-swift-core-pct="${escapeHtml(cb.lineCoveragePct ?? '')}" data-swift-new-status="${escapeHtml(nb.status ?? '')}">
    <h2>Swift Business Coverage ${renderCoverageBadge(cb.status)}</h2>
    <p class="muted">
      Language: <strong>Swift (isolated from Node)</strong> ·
      Swift: <code>${escapeHtml(meta.swiftVersion ?? 'unknown')}</code> ·
      Commit: <code>${escapeHtml(meta.commit ?? 'unknown')}</code> ·
      Diff Base: <code>${escapeHtml(meta.baseRef ?? 'origin/main')}</code>${meta.baseCommit ? ` (<code>${escapeHtml(String(meta.baseCommit).slice(0, 12))}</code>)` : ''} ·
      Measured: ${escapeHtml(meta.timestamp ?? '')}
    </p>
    ${meta.command ? `<p class="kv"><strong>Reproducible Command:</strong> <code class="repro">${escapeHtml(meta.command)}</code></p>` : ''}
    ${warningBanner}

    <section class="summary-grid" aria-label="Swift Coverage Summary">
      <div class="stat">
        <div class="stat-label">Core Business Coverage</div>
        <div class="stat-value">${escapeHtml(formatPct(cb.lineCoveragePct))}</div>
        <div class="muted">${escapeHtml(cb.coveredLines ?? 0)} / ${escapeHtml(cb.executableLines ?? 0)} lines (uncovered: ${escapeHtml(cb.uncoveredLines ?? 0)})</div>
      </div>
      <div class="stat">
        <div class="stat-label">Gap to ${escapeHtml(cb.targetPct ?? 90)}% Core Target</div>
        <div class="stat-value">${cb.gapToTargetPct === null || cb.gapToTargetPct === undefined ? '—' : escapeHtml(`${Number(cb.gapToTargetPct).toFixed(2)}%`)}</div>
        <div class="muted">${cb.hasUncollectedGaps ? `${escapeHtml(cb.uncollectedFileCount)} uncollected file(s)` : (cb.meetsTarget ? 'Target met' : 'Below target')}</div>
      </div>
      <div class="stat">
        <div class="stat-label">New Business Lines (vs ${escapeHtml(nb.baseRef ?? 'origin/main')})</div>
        <div class="stat-value">${nb.status === 'not_applicable' ? '不适用' : escapeHtml(formatPct(nb.lineCoveragePct))}</div>
        <div class="muted">${nb.status === 'not_applicable' ? '0 newly added executable business lines' : `${escapeHtml(nb.coveredLines ?? 0)} / ${escapeHtml(nb.executableLines ?? 0)} lines (uncovered: ${escapeHtml(nb.uncoveredLines ?? 0)})`}</div>
      </div>
      <div class="stat">
        <div class="stat-label">Gap to ${escapeHtml(nb.targetPct ?? 85)}% New Target</div>
        <div class="stat-value">${nb.status === 'not_applicable' ? '不适用' : (nb.gapToTargetPct === null || nb.gapToTargetPct === undefined ? '—' : escapeHtml(`${Number(nb.gapToTargetPct).toFixed(2)}%`))}</div>
        <div class="muted">${escapeHtml(nb.displayStatus ?? nb.status ?? '')}</div>
      </div>
    </section>

    <h3>Core Business Modules (Target &ge; ${escapeHtml(cb.targetPct ?? 90)}%)</h3>
    <table>
      <thead>
        <tr>
          <th>Module</th>
          <th>Status</th>
          <th>Files</th>
          <th>Covered</th>
          <th>Executable</th>
          <th>Uncovered</th>
          <th>Coverage</th>
          <th>Gap to ${escapeHtml(cb.targetPct ?? 90)}%</th>
          <th>Uncollected Files</th>
        </tr>
      </thead>
      <tbody>
        ${moduleRows}
      </tbody>
    </table>

    <h3>New / Modified Business Lines (Base: <code>${escapeHtml(nb.baseRef ?? 'origin/main')}</code>, Target &ge; ${escapeHtml(nb.targetPct ?? 85)}%)</h3>
    ${nb.status === 'not_applicable'
      ? '<p class="muted">不适用 (not_applicable) — 0 newly added or modified executable business lines relative to base ref.</p>'
      : `${nb.completenessNote ? `<p class="kv"><strong>Warning:</strong> ${escapeHtml(nb.completenessNote)}</p>` : ''}
    <table>
      <thead>
        <tr>
          <th>File</th>
          <th>Module</th>
          <th>Status</th>
          <th>Covered</th>
          <th>Executable</th>
          <th>Uncovered</th>
          <th>Coverage</th>
        </tr>
      </thead>
      <tbody>
        ${newFilesRows || '<tr><td colspan="7" class="muted">No changed executable business files.</td></tr>'}
      </tbody>
    </table>`}

    <h3>Non-Business Swift Categories (Reported Separately)</h3>
    <table>
      <thead>
        <tr>
          <th>Category</th>
          <th>Status</th>
          <th>Files</th>
          <th>Covered</th>
          <th>Executable</th>
          <th>Uncovered</th>
          <th>Coverage</th>
        </tr>
      </thead>
      <tbody>
        ${nonBusinessRows}
      </tbody>
    </table>
  </section>
`
}

export function formatSwiftCoverageText(swiftCoverage) {
  if (!swiftCoverage) return ''
  const cb = swiftCoverage.coreBusiness
  const nb = swiftCoverage.newBusinessLines
  const lines = [
    '',
    `=== Swift Business Coverage (${cb.status}) ===`,
    `Core Business (collected): ${cb.coveredLines}/${cb.executableLines} lines (uncovered=${cb.uncoveredLines}) = ${formatPct(cb.lineCoveragePct)} | target=${cb.targetPct}% | gap=${cb.gapToTargetPct === null ? 'n/a' : `${cb.gapToTargetPct.toFixed(2)}%`}`,
  ]
  if (cb.hasUncollectedGaps) {
    lines.push(`  WARNING: uncollected modules=[${cb.uncollectedModules.join(', ')}] (${cb.uncollectedFileCount} file(s)) — aggregate cannot hide gaps`)
  }
  for (const mod of swiftCoverage.modules ?? []) {
    lines.push(
      `  [${mod.status}] ${mod.name}: ${mod.coveredLines}/${mod.executableLines} (uncovered=${mod.uncoveredLines}, ${formatPct(mod.lineCoveragePct)}, gap=${mod.gapToTargetPct === null ? 'n/a' : `${mod.gapToTargetPct.toFixed(2)}%`})` +
      (mod.uncollectedFileCount > 0 ? ` — uncollected files: ${mod.uncollectedFiles.join(', ')}` : ''),
    )
  }
  if (nb) {
    if (nb.status === 'not_applicable') {
      lines.push(`New Business Lines (base=${nb.baseRef}): 不适用 (not_applicable, 0 new executable business lines)`)
    } else {
      lines.push(
        `New Business Lines (base=${nb.baseRef}, status=${nb.status}): ${nb.coveredLines}/${nb.executableLines} (uncovered=${nb.uncoveredLines}) = ${formatPct(nb.lineCoveragePct)} | target=${nb.targetPct}% | gap=${nb.gapToTargetPct === null ? 'n/a' : `${nb.gapToTargetPct.toFixed(2)}%`}`,
      )
    }
  }
  const nonBiz = Object.values(swiftCoverage.nonBusinessCategories ?? {})
    .map(c => `${c.category}=${c.coveredLines}/${c.executableLines} (${formatPct(c.lineCoveragePct)})`)
    .join(' | ')
  if (nonBiz) {
    lines.push(`Non-Business (separate): ${nonBiz}`)
  }
  return lines.join('\n')
}

