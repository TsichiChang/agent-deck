import { spawnSync } from 'node:child_process'
import { readFile } from 'node:fs/promises'
import { join, posix, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

const DEFAULT_BASE_CANDIDATES = ['origin/main', 'main']
const BUILTIN_AFFECTED_MAP_PATH = fileURLToPath(new URL('../../docs/testing/affected-map.json', import.meta.url))
export const DEFAULT_AFFECTED_MAP_REL_PATH = 'docs/testing/affected-map.json'
const FULL_DAILY_LAYERS = ['L1', 'L2', 'L3', 'legacy', 'node']
const LAYER_ORDER = new Map([
  ['L1', 0],
  ['L2', 1],
  ['L3', 2],
  ['legacy', 3],
  ['node', 4],
])

function compareStrings(a, b) {
  return a < b ? -1 : a > b ? 1 : 0
}

function sortLayers(layers) {
  return [...new Set(layers.filter(l => l !== 'L4'))].sort((a, b) => {
    const rankA = LAYER_ORDER.get(a) ?? 99
    const rankB = LAYER_ORDER.get(b) ?? 99
    return rankA !== rankB ? rankA - rankB : compareStrings(a, b)
  })
}

function normalizePosixPath(filePath) {
  if (typeof filePath !== 'string') return ''
  return filePath.split(sep).join(posix.sep).replace(/^\.\//, '')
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

export function globToRegExp(pattern) {
  const normalized = normalizePosixPath(pattern)
  let regexStr = '^'
  for (let i = 0; i < normalized.length; i += 1) {
    const ch = normalized[i]
    if (ch === '*') {
      if (normalized[i + 1] === '*') {
        if (normalized[i + 2] === '/') {
          regexStr += '(?:.*/)?'
          i += 2
        } else {
          regexStr += '.*'
          i += 1
        }
      } else {
        regexStr += '[^/]*'
      }
    } else if (ch === '?') {
      regexStr += '[^/]'
    } else if (/[.+^${}()|[\]\\]/.test(ch)) {
      regexStr += `\\${ch}`
    } else {
      regexStr += ch
    }
  }
  regexStr += '$'
  return new RegExp(regexStr)
}

export function matchGlob(filePath, pattern) {
  const normalizedPath = normalizePosixPath(filePath)
  if (!normalizedPath) return false
  return globToRegExp(pattern).test(normalizedPath)
}

function matchesAnyPattern(filePath, patterns) {
  return (patterns ?? []).some(pattern => matchGlob(filePath, pattern))
}

function parseNameStatusZ(stdout, source) {
  if (!stdout) return []
  const tokens = stdout.split('\0')
  const entries = []
  let i = 0
  while (i < tokens.length) {
    const rawStatus = tokens[i]
    i += 1
    if (!rawStatus) continue
    const code = rawStatus[0]
    if (code === 'R' || code === 'C') {
      const oldPath = normalizePosixPath(tokens[i] ?? '')
      const newPath = normalizePosixPath(tokens[i + 1] ?? '')
      i += 2
      if (newPath) {
        entries.push({
          path: newPath,
          oldPath: oldPath || null,
          status: code,
          rawStatus,
          source,
        })
      }
    } else {
      const filePath = normalizePosixPath(tokens[i] ?? '')
      i += 1
      if (filePath) {
        entries.push({
          path: filePath,
          oldPath: null,
          status: code,
          rawStatus,
          source,
        })
      }
    }
  }
  return entries
}

function parseUntrackedZ(stdout) {
  if (!stdout) return []
  return stdout
    .split('\0')
    .map(normalizePosixPath)
    .filter(Boolean)
    .map(filePath => ({
      path: filePath,
      oldPath: null,
      status: '??',
      rawStatus: '??',
      source: 'untracked',
    }))
}

function mergeChangeEntries(rawEntries) {
  const byPath = new Map()
  for (const entry of rawEntries) {
    const existing = byPath.get(entry.path)
    if (!existing) {
      byPath.set(entry.path, {
        path: entry.path,
        oldPath: entry.oldPath ?? null,
        statuses: [entry.status],
        sources: [entry.source],
      })
    } else {
      if (entry.oldPath && !existing.oldPath) {
        existing.oldPath = entry.oldPath
      }
      if (!existing.statuses.includes(entry.status)) {
        existing.statuses.push(entry.status)
      }
      if (!existing.sources.includes(entry.source)) {
        existing.sources.push(entry.source)
      }
    }
  }
  return [...byPath.values()].sort((a, b) => compareStrings(a.path, b.path))
}

export function collectGitChanges({
  cwd = process.cwd(),
  baseRef = null,
  exec = defaultExec,
} = {}) {
  const insideWorkTree = exec('git', ['rev-parse', '--is-inside-work-tree'], { cwd })
  if (insideWorkTree.error || insideWorkTree.status !== 0 || insideWorkTree.stdout.trim() !== 'true') {
    const detail = insideWorkTree.error?.message || insideWorkTree.stderr.trim() || 'not a git repository'
    return {
      ok: false,
      baseRef: baseRef ?? null,
      mergeBase: null,
      changes: [],
      fallbackReason: `Git repository check failed (${detail}); cannot determine changed files reliably`,
    }
  }

  const headVerify = exec('git', ['rev-parse', '--verify', 'HEAD^{commit}'], { cwd })
  if (headVerify.error || headVerify.status !== 0) {
    return {
      ok: false,
      baseRef: baseRef ?? null,
      mergeBase: null,
      changes: [],
      fallbackReason: 'Git HEAD commit could not be resolved; cannot determine changed files reliably',
    }
  }

  let resolvedBaseRef = null
  let mergeBase = null

  if (baseRef) {
    const verify = exec('git', ['rev-parse', '--verify', `${baseRef}^{commit}`], { cwd })
    if (verify.error || verify.status !== 0) {
      return {
        ok: false,
        baseRef,
        mergeBase: null,
        changes: [],
        fallbackReason: `Git comparison base ref ${JSON.stringify(baseRef)} could not be resolved`,
      }
    }
    const mb = exec('git', ['merge-base', baseRef, 'HEAD'], { cwd })
    if (mb.error || mb.status !== 0 || !mb.stdout.trim()) {
      return {
        ok: false,
        baseRef,
        mergeBase: null,
        changes: [],
        fallbackReason: `No valid git merge-base between ${JSON.stringify(baseRef)} and HEAD`,
      }
    }
    resolvedBaseRef = baseRef
    mergeBase = mb.stdout.trim()
  } else {
    for (const candidate of DEFAULT_BASE_CANDIDATES) {
      const verify = exec('git', ['rev-parse', '--verify', `${candidate}^{commit}`], { cwd })
      if (verify.error || verify.status !== 0) continue
      const mb = exec('git', ['merge-base', candidate, 'HEAD'], { cwd })
      if (mb.error || mb.status !== 0 || !mb.stdout.trim()) continue
      resolvedBaseRef = candidate
      mergeBase = mb.stdout.trim()
      break
    }
    if (!resolvedBaseRef || !mergeBase) {
      return {
        ok: false,
        baseRef: null,
        mergeBase: null,
        changes: [],
        fallbackReason: `No valid git comparison base found (tried ${DEFAULT_BASE_CANDIDATES.join(', ')})`,
      }
    }
  }

  const committed = exec('git', ['diff', '--name-status', '-M', '-z', mergeBase, 'HEAD'], { cwd })
  if (committed.error || committed.status !== 0) {
    return {
      ok: false,
      baseRef: resolvedBaseRef,
      mergeBase,
      changes: [],
      fallbackReason: `Failed to compute committed git diff against ${resolvedBaseRef}: ${committed.stderr.trim() || committed.error?.message || 'unknown error'}`,
    }
  }

  const staged = exec('git', ['diff', '--cached', '--name-status', '-M', '-z'], { cwd })
  if (staged.error || staged.status !== 0) {
    return {
      ok: false,
      baseRef: resolvedBaseRef,
      mergeBase,
      changes: [],
      fallbackReason: `Failed to compute staged git diff: ${staged.stderr.trim() || staged.error?.message || 'unknown error'}`,
    }
  }

  const unstaged = exec('git', ['diff', '--name-status', '-M', '-z'], { cwd })
  if (unstaged.error || unstaged.status !== 0) {
    return {
      ok: false,
      baseRef: resolvedBaseRef,
      mergeBase,
      changes: [],
      fallbackReason: `Failed to compute unstaged git diff: ${unstaged.stderr.trim() || unstaged.error?.message || 'unknown error'}`,
    }
  }

  const untracked = exec('git', ['ls-files', '--others', '--exclude-standard', '-z'], { cwd })
  if (untracked.error || untracked.status !== 0) {
    return {
      ok: false,
      baseRef: resolvedBaseRef,
      mergeBase,
      changes: [],
      fallbackReason: `Failed to list untracked files: ${untracked.stderr.trim() || untracked.error?.message || 'unknown error'}`,
    }
  }

  const rawEntries = [
    ...parseNameStatusZ(committed.stdout, 'committed'),
    ...parseNameStatusZ(staged.stdout, 'staged'),
    ...parseNameStatusZ(unstaged.stdout, 'unstaged'),
    ...parseUntrackedZ(untracked.stdout),
  ]

  return {
    ok: true,
    baseRef: resolvedBaseRef,
    mergeBase,
    changes: mergeChangeEntries(rawEntries),
    fallbackReason: null,
  }
}

export async function loadAffectedMap({ cwd = process.cwd(), mapPath = null } = {}) {
  if (mapPath) {
    const abs = resolve(cwd, mapPath)
    return JSON.parse(await readFile(abs, 'utf8'))
  }
  const repoLocalPath = join(cwd, DEFAULT_AFFECTED_MAP_REL_PATH)
  try {
    return JSON.parse(await readFile(repoLocalPath, 'utf8'))
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error
  }
  return JSON.parse(await readFile(BUILTIN_AFFECTED_MAP_PATH, 'utf8'))
}

function buildRecommendedL4List(workflowIdsWithRule, catalog = {}) {
  const byId = new Map()
  for (const { id, ruleId } of workflowIdsWithRule) {
    if (!id) continue
    const def = catalog[id] ?? {
      id,
      priority: 'P1',
      title: id,
      command: `./test.sh --layer L4 --filter ${id}`,
      filter: id,
    }
    const existing = byId.get(id)
    if (!existing) {
      byId.set(id, {
        id: def.id ?? id,
        priority: def.priority ?? 'P1',
        title: def.title ?? id,
        command: def.command ?? `./test.sh --layer L4 --filter ${id}`,
        filter: def.filter ?? null,
        autoLaunched: false,
        matchedByRules: ruleId ? [ruleId] : [],
      })
    } else if (ruleId && !existing.matchedByRules.includes(ruleId)) {
      existing.matchedByRules.push(ruleId)
    }
  }
  const priorityRank = p => (p === 'P0' ? 0 : p === 'P1' ? 1 : 2)
  return [...byId.values()].sort((a, b) => {
    const pDiff = priorityRank(a.priority) - priorityRank(b.priority)
    return pDiff !== 0 ? pDiff : compareStrings(a.id, b.id)
  })
}

function mergeSuiteFilters(existing, incoming) {
  if (!existing) {
    return {
      fullSuite: Boolean(incoming.fullSuite),
      optional: Boolean(incoming.optional),
      fallbackToFullSuite: Boolean(incoming.fallbackToFullSuite),
      regexes: [...new Set((incoming.regexes ?? []).filter(Boolean))].sort(compareStrings),
    }
  }
  const mergedFullSuite = existing.fullSuite || Boolean(incoming.fullSuite)
  return {
    fullSuite: mergedFullSuite,
    optional: existing.optional && Boolean(incoming.optional),
    fallbackToFullSuite: existing.fallbackToFullSuite || Boolean(incoming.fallbackToFullSuite),
    regexes: mergedFullSuite
      ? []
      : [...new Set([...existing.regexes, ...(incoming.regexes ?? []).filter(Boolean)])].sort(compareStrings),
  }
}

export async function selectAffectedTests({
  cwd = process.cwd(),
  baseRef = null,
  mapPath = null,
  impactMap = null,
  gitResult = null,
  exec = defaultExec,
} = {}) {
  const map = impactMap ?? await loadAffectedMap({ cwd, mapPath })
  const fullLayers = sortLayers(map.fullDailyScope?.layers ?? FULL_DAILY_LAYERS)
  const fullSuites = [...(map.fullDailyScope?.suites ?? ['all'])]
  const git = gitResult ?? collectGitChanges({ cwd, baseRef, exec })

  // Case 1: Git comparison base missing / invalid / not a git repo
  if (!git.ok) {
    const reason = `${git.fallbackReason}; conservatively falling back to complete L1-L3 + Node suites.`
    return {
      mode: 'affected',
      scope: 'fallback_full_daily',
      fallback: true,
      fallbackReason: reason,
      isPartial: false,
      fullPassProof: false,
      baseRef: git.baseRef ?? baseRef ?? null,
      mergeBase: git.mergeBase ?? null,
      changedFiles: [],
      matchedRules: [],
      fallbackTriggers: [{ id: 'git-base-unavailable', path: null, reason: git.fallbackReason }],
      unmappedFiles: [],
      layers: fullLayers,
      suites: fullSuites,
      suiteFilters: null,
      filters: [],
      scenarios: [],
      recommendedL4: [],
      rationale: {
        summary: 'Conservative fallback to full L1-L3 + Node suites (git comparison base unavailable).',
        reasons: [reason],
      },
    }
  }

  const changedFiles = git.changes ?? []

  // Case 2: Zero changes detected relative to base -> conservative fallback (never emit 0-test pass)
  if (changedFiles.length === 0) {
    const reason = `No git changes detected relative to ${git.baseRef}; conservatively falling back to complete L1-L3 + Node suites.`
    return {
      mode: 'affected',
      scope: 'fallback_full_daily',
      fallback: true,
      fallbackReason: reason,
      isPartial: false,
      fullPassProof: false,
      baseRef: git.baseRef,
      mergeBase: git.mergeBase,
      changedFiles: [],
      matchedRules: [],
      fallbackTriggers: [{ id: 'no-changes-detected', path: null, reason }],
      unmappedFiles: [],
      layers: fullLayers,
      suites: fullSuites,
      suiteFilters: null,
      filters: [],
      scenarios: [],
      recommendedL4: [],
      rationale: {
        summary: 'Conservative fallback to full L1-L3 + Node suites (no changed files detected).',
        reasons: [reason],
      },
    }
  }

  // Evaluate EVERY path (including BOTH new path and oldPath for renames!)
  const evaluatedPaths = []
  const seenEvalPaths = new Set()
  for (const change of changedFiles) {
    for (const candidate of [change.path, change.oldPath]) {
      if (!candidate) continue
      const normalized = normalizePosixPath(candidate)
      if (!normalized || seenEvalPaths.has(normalized)) continue
      seenEvalPaths.add(normalized)
      evaluatedPaths.push(normalized)
    }
  }
  evaluatedPaths.sort(compareStrings)

  const fallbackTriggers = []
  const matchedRuleFiles = new Map()
  const matchedRuleDefs = new Map()
  const unmappedFiles = []
  const recommendedL4Pairs = []

  const fallbackRules = map.fallbackRules ?? []
  const rules = map.rules ?? []

  for (const filePath of evaluatedPaths) {
    let matchedFallback = false
    for (const fbRule of fallbackRules) {
      if (matchesAnyPattern(filePath, fbRule.patterns)) {
        matchedFallback = true
        fallbackTriggers.push({
          id: fbRule.id,
          path: filePath,
          reason: fbRule.reason ?? fbRule.description ?? `Matched fallback rule ${fbRule.id}`,
        })
        for (const wfId of fbRule.recommendedL4 ?? []) {
          recommendedL4Pairs.push({ id: wfId, ruleId: fbRule.id })
        }
      }
    }

    let matchedAnyRule = false
    for (const rule of rules) {
      if (matchesAnyPattern(filePath, rule.patterns)) {
        matchedAnyRule = true
        matchedRuleDefs.set(rule.id, rule)
        const fileList = matchedRuleFiles.get(rule.id) ?? []
        if (!fileList.includes(filePath)) fileList.push(filePath)
        matchedRuleFiles.set(rule.id, fileList)
        for (const wfId of rule.recommendedL4 ?? []) {
          recommendedL4Pairs.push({ id: wfId, ruleId: rule.id })
        }
      }
    }

    if (!matchedFallback && !matchedAnyRule) {
      unmappedFiles.push(filePath)
    }
  }

  const matchedRules = [...matchedRuleDefs.entries()]
    .sort((a, b) => compareStrings(a[0], b[0]))
    .map(([id, rule]) => ({
      id,
      description: rule.description ?? id,
      files: [...(matchedRuleFiles.get(id) ?? [])].sort(compareStrings),
    }))

  const recommendedL4 = buildRecommendedL4List(recommendedL4Pairs, map.l4Workflows)

  // Case 3: Conservative fallback triggered by cross-module rule or unknown/unmapped files
  if (fallbackTriggers.length > 0 || unmappedFiles.length > 0) {
    const reasons = []
    const seenFallbackRuleIds = new Set()
    for (const trig of fallbackTriggers) {
      const filesForRule = fallbackTriggers
        .filter(t => t.id === trig.id)
        .map(t => t.path)
        .filter(Boolean)
      if (!seenFallbackRuleIds.has(trig.id)) {
        seenFallbackRuleIds.add(trig.id)
        reasons.push(`[${trig.id}] ${trig.reason} (files: ${filesForRule.join(', ')})`)
      }
    }
    if (unmappedFiles.length > 0) {
      reasons.push(
        `[unmapped-files] Unknown/unmapped changed file(s) cannot be safely narrowed: ${unmappedFiles.join(', ')}. Falling back to complete L1-L3 + Node suites.`,
      )
    }
    const fallbackReason = reasons.join(' | ')
    return {
      mode: 'affected',
      scope: 'fallback_full_daily',
      fallback: true,
      fallbackReason,
      isPartial: false,
      fullPassProof: false,
      baseRef: git.baseRef,
      mergeBase: git.mergeBase,
      changedFiles,
      matchedRules,
      fallbackTriggers,
      unmappedFiles,
      layers: fullLayers,
      suites: fullSuites,
      suiteFilters: null,
      filters: [],
      scenarios: [],
      recommendedL4,
      rationale: {
        summary: `Conservative fallback to full L1-L3 + Node suites across ${changedFiles.length} changed file(s).`,
        reasons,
      },
    }
  }

  // Case 4: Targeted affected selection — merge & deduplicate across all matched rules
  const layerSet = new Set()
  const suiteSet = new Set()
  const scenarioSet = new Set()
  const suiteFilters = {}

  for (const [ruleId] of matchedRuleDefs.entries()) {
    const rule = matchedRuleDefs.get(ruleId)
    for (const l of rule.layers ?? []) {
      if (l !== 'L4') layerSet.add(l)
    }
    for (const s of rule.suites ?? []) {
      if (s === 'xcuitest' || s.startsWith('xcuitest:')) continue
      suiteSet.add(s)
    }
    for (const sc of rule.scenarios ?? []) {
      if (sc) scenarioSet.add(sc)
    }
    for (const [suiteId, sf] of Object.entries(rule.suiteFilters ?? {})) {
      if (suiteId === 'xcuitest' || suiteId.startsWith('xcuitest:')) continue
      suiteSet.add(suiteId)
      suiteFilters[suiteId] = mergeSuiteFilters(suiteFilters[suiteId], sf)
    }
  }

  const layers = sortLayers([...layerSet])
  const suites = [...suiteSet].sort(compareStrings)
  const scenarios = [...scenarioSet].sort(compareStrings)
  const filters = [...new Set(
    Object.values(suiteFilters).flatMap(sf => sf.regexes ?? []),
  )].sort(compareStrings)

  const reasons = matchedRules.map(
    r => `[${r.id}] ${r.description} (files: ${r.files.join(', ')})`,
  )

  return {
    mode: 'affected',
    scope: 'partial',
    fallback: false,
    fallbackReason: null,
    isPartial: true,
    fullPassProof: false,
    baseRef: git.baseRef,
    mergeBase: git.mergeBase,
    changedFiles,
    matchedRules,
    fallbackTriggers: [],
    unmappedFiles: [],
    layers,
    suites,
    suiteFilters,
    filters,
    scenarios,
    recommendedL4,
    rationale: {
      summary: `Targeted affected selection (${layers.join(', ')}) from ${changedFiles.length} changed file(s) matching ${matchedRules.length} rule(s).`,
      reasons,
    },
  }
}

export function formatAffectedRationaleText(plan) {
  const lines = [
    '',
    plan.fallback
      ? '=== Affected Test Selection [CONSERVATIVE FALLBACK -> FULL L1-L3 + NODE] ==='
      : '=== Affected Test Selection [PARTIAL SCOPE — NOT A FULL-SUITE PASS PROOF] ===',
    `Scope: mode=${plan.mode} isPartial=${plan.isPartial} fullPassProof=${plan.fullPassProof}`,
    `Git base: ${plan.baseRef ?? 'unavailable'}${plan.mergeBase ? ` (merge-base ${plan.mergeBase.slice(0, 12)})` : ''}`,
  ]

  if (plan.fallback && plan.fallbackReason) {
    lines.push(`Fallback reason: ${plan.fallbackReason}`)
  }

  lines.push(`Changed files (${plan.changedFiles.length}):`)
  if (plan.changedFiles.length === 0) {
    lines.push('  (none)')
  } else {
    for (const f of plan.changedFiles) {
      const statusStr = (f.statuses ?? []).join(',')
      const sourceStr = (f.sources ?? []).join(',')
      const pathStr = f.oldPath ? `${f.oldPath} -> ${f.path}` : f.path
      lines.push(`  [${statusStr}] ${pathStr} (${sourceStr})`)
    }
  }

  if (plan.matchedRules.length > 0) {
    lines.push(`Matched rules (${plan.matchedRules.length}):`)
    for (const r of plan.matchedRules) {
      lines.push(`  - ${r.id}: ${r.description} [${r.files.join(', ')}]`)
    }
  }

  if (plan.unmappedFiles.length > 0) {
    lines.push(`Unmapped files (${plan.unmappedFiles.length}): ${plan.unmappedFiles.join(', ')}`)
  }

  lines.push(`Selected layers: ${plan.layers.join(', ') || 'none'}`)
  lines.push(`Selected suites: ${plan.suites.join(', ') || 'none'}`)
  if (plan.scenarios.length > 0) {
    lines.push(`Selected scenarios: ${plan.scenarios.join(', ')}`)
  }
  if (plan.filters.length > 0) {
    lines.push(`Case filters: ${plan.filters.join(' | ')}`)
  }

  if (plan.recommendedL4.length > 0) {
    lines.push('Recommended explicit L4 desktop workflows (NOT auto-launched):')
    for (const wf of plan.recommendedL4) {
      lines.push(`  - [${wf.priority}] ${wf.id}: ${wf.title}`)
      lines.push(`      Run explicitly: ${wf.command}`)
    }
  } else {
    lines.push('Recommended explicit L4 desktop workflows: none (L4 is never auto-launched in affected mode)')
  }

  lines.push('')
  return lines.join('\n')
}
