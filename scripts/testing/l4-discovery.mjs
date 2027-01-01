import { access, readdir, readFile } from 'node:fs/promises'
import { join, posix, relative, resolve, sep } from 'node:path'

export const DEFAULT_L4_SUITE_ID = 'xcuitest:AgentDeckUITests'
export const DEFAULT_L4_TARGET = 'AgentDeckUITests'
export const DEFAULT_L4_PROJECT = 'UITests/AgentDeckUITests.xcodeproj'
export const DEFAULT_L4_SCHEME = 'AgentDeckUITests'
export const DEFAULT_L4_TESTS_DIR = 'UITests/AgentDeckUITests'
export const DEFAULT_L4_XCRESULT_DIR = '.build/test-results/xcresults'
export const DEFAULT_L4_ARTIFACTS_DIR = '.build/test-results/l4-artifacts'
export const DEFAULT_L4_DERIVED_DATA_DIR = '.build/l4-derived-data'

function compareStrings(a, b) {
  return a < b ? -1 : a > b ? 1 : 0
}

function toPosixRelative(cwd, filePath) {
  if (!filePath) return null
  const rel = filePath.startsWith('/') ? relative(cwd, filePath) : filePath
  if (!rel.startsWith('..') && !rel.startsWith('/')) {
    return rel.split(sep).join(posix.sep).replace(/^\.\//, '')
  }
  return filePath
}

function stripSwiftComments(source) {
  return source
    .replace(/\/\*[\s\S]*?\*\//g, match => match.replace(/[^\n]/g, ' '))
    .replace(/\/\/[^\n]*/g, '')
}

export function parseSwiftUITestCases(
  source,
  { file, suiteId = DEFAULT_L4_SUITE_ID, target = DEFAULT_L4_TARGET },
) {
  const cleaned = stripSwiftComments(source)
  const cases = []
  const classRegex = /\b(?:final\s+)?class\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*([^{]+)\{/g
  let classMatch
  while ((classMatch = classRegex.exec(cleaned)) !== null) {
    const className = classMatch[1]
    const inheritance = classMatch[2]
    if (!/\b(XCTestCase|L4UITestCase|L4BaseUITestCase)\b/.test(inheritance)) {
      continue
    }
    let depth = 1
    let idx = classMatch.index + classMatch[0].length
    const bodyStart = idx
    while (idx < cleaned.length && depth > 0) {
      const ch = cleaned[idx]
      if (ch === '{') depth += 1
      else if (ch === '}') depth -= 1
      idx += 1
    }
    const body = cleaned.slice(bodyStart, Math.max(bodyStart, idx - 1))
    const funcRegex = /\bfunc\s+(test[A-Za-z0-9_]*)\s*\(\s*\)/g
    let funcMatch
    while ((funcMatch = funcRegex.exec(body)) !== null) {
      const methodName = funcMatch[1]
      const xcuitestIdentifier = `${target}/${className}/${methodName}`
      cases.push({
        id: `xcuitest:${xcuitestIdentifier}`,
        suite: suiteId,
        runner: 'xcuitest',
        layer: 'L4',
        target,
        file,
        container: className,
        name: methodName,
        xcuitestIdentifier,
      })
    }
  }
  return cases
}

async function listSwiftFilesRecursive(dir) {
  const results = []
  const entries = await readdir(dir, { withFileTypes: true })
  for (const entry of entries) {
    const full = join(dir, entry.name)
    if (entry.isDirectory()) {
      results.push(...await listSwiftFilesRecursive(full))
    } else if (entry.isFile() && entry.name.endsWith('.swift')) {
      results.push(full)
    }
  }
  return results.sort(compareStrings)
}

export async function discoverL4Suite({
  cwd,
  id = DEFAULT_L4_SUITE_ID,
  target = DEFAULT_L4_TARGET,
  project = DEFAULT_L4_PROJECT,
  scheme = DEFAULT_L4_SCHEME,
  testsDir = DEFAULT_L4_TESTS_DIR,
} = {}) {
  const projectAbs = resolve(cwd, project)
  const pbxprojAbs = join(projectAbs, 'project.pbxproj')
  try {
    await access(pbxprojAbs)
  } catch {
    return {
      suite: {
        id,
        runner: 'xcuitest',
        target,
        project,
        scheme,
        layer: 'L4',
        status: 'discovery_failure',
        reason: `L4 Xcode project not found at ${project}`,
        discoveredCount: 0,
        selectedCount: 0,
      },
      cases: [],
    }
  }

  const testsDirAbs = resolve(cwd, testsDir)
  let swiftFiles
  try {
    swiftFiles = await listSwiftFilesRecursive(testsDirAbs)
  } catch (error) {
    return {
      suite: {
        id,
        runner: 'xcuitest',
        target,
        project,
        scheme,
        layer: 'L4',
        status: 'discovery_failure',
        reason: `Failed to scan L4 UI test directory ${testsDir}: ${error.message}`,
        discoveredCount: 0,
        selectedCount: 0,
      },
      cases: [],
    }
  }

  const cases = []
  for (const absFile of swiftFiles) {
    const relFile = toPosixRelative(cwd, absFile)
    const content = await readFile(absFile, 'utf8')
    cases.push(...parseSwiftUITestCases(content, { file: relFile, suiteId: id, target }))
  }

  cases.sort((a, b) => compareStrings(a.id, b.id))

  if (cases.length === 0) {
    return {
      suite: {
        id,
        runner: 'xcuitest',
        target,
        project,
        scheme,
        layer: 'L4',
        status: 'empty_suite',
        reason: `L4 suite ${id} discovered 0 UI test methods under ${testsDir}`,
        discoveredCount: 0,
        selectedCount: 0,
      },
      cases: [],
    }
  }

  return {
    suite: {
      id,
      runner: 'xcuitest',
      target,
      project,
      scheme,
      layer: 'L4',
      status: 'ok',
      reason: null,
      discoveredCount: cases.length,
      selectedCount: cases.length,
    },
    cases,
  }
}
