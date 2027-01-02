import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { homedir, tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import {
  classifySwiftFile,
  evaluateSwiftCoverage,
  loadSwiftCoverageScope,
  parseGitDiffAddedLines,
  parseLlvmCovExport,
} from '../../scripts/testing/swift-coverage.mjs'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const cliPath = fileURLToPath(new URL('../../scripts/testing/test-cli.mjs', import.meta.url))
const hookDir = join(repoRoot, 'Tests/AgentDeckTestObserverHook')
const observerSwiftPath = join(repoRoot, 'Tests/AgentDeckTestSupport/XCTestEventObserver.swift')

async function createBranchFixturePackage(dir) {
  await mkdir(join(dir, 'Sources/SampleCore'), { recursive: true })
  await mkdir(join(dir, 'Tests/SampleCoreTests'), { recursive: true })

  await writeFile(join(dir, 'Package.swift'), `// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BranchFixture",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "SampleCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "SampleCoreTests",
            dependencies: ["SampleCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
`, 'utf8')

  // Explicit known line numbers:
  // 1: public enum BranchRule {
  // 2:     public static func route(_ value: Int) -> String {
  // 3:         if value > 0 {
  // 4:             return "positive"
  // 5:         } else {
  // 6:             return "non-positive"
  // 7:         }
  // 8:     }
  // 9: }
  await writeFile(join(dir, 'Sources/SampleCore/BranchRule.swift'), [
    'public enum BranchRule {',
    '    public static func route(_ value: Int) -> String {',
    '        if value > 0 {',
    '            return "positive"',
    '        } else {',
    '            return "non-positive"',
    '        }',
    '    }',
    '}',
    '',
  ].join('\n'), 'utf8')

  await writeFile(join(dir, 'Tests/SampleCoreTests/BranchRuleTests.swift'), `import XCTest
@testable import SampleCore

final class BranchRuleTests: XCTestCase {
    func testPositiveSide() {
        XCTAssertEqual(BranchRule.route(3), "positive")
    }

    func testNonPositiveSide() {
        XCTAssertEqual(BranchRule.route(0), "non-positive")
    }
}
`, 'utf8')
}

function runSwiftCodecov(cwd, filter = null) {
  const args = ['test', '--enable-code-coverage']
  if (filter) args.push('--filter', filter)
  const testRun = spawnSync('swift', args, { cwd, encoding: 'utf8' })
  assert.equal(testRun.status, 0, `swift test failed:\n${testRun.stdout}\n${testRun.stderr}`)

  const pathRun = spawnSync('swift', ['test', '--show-codecov-path'], { cwd, encoding: 'utf8' })
  assert.equal(pathRun.status, 0, `swift test --show-codecov-path failed:\n${pathRun.stderr}`)
  const codecovPath = pathRun.stdout.trim()
  assert.ok(codecovPath.length > 0, 'Expected non-empty codecov path')
  return codecovPath
}

test('controlled branch fixture: executing one side vs both sides reports exact covered and uncovered line numbers', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-swift-cov-branch-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  await createBranchFixturePackage(dir)

  // 1. Execute ONLY the positive side
  const oneSidePath = runSwiftCodecov(dir, 'BranchRuleTests/testPositiveSide')
  const oneSideRaw = JSON.parse(await readFile(oneSidePath, 'utf8'))
  const oneSideParsed = parseLlvmCovExport(oneSideRaw, { cwd: dir })

  const oneSideFile = oneSideParsed.files.get('Sources/SampleCore/BranchRule.swift')
  assert.ok(oneSideFile, 'Expected Sources/SampleCore/BranchRule.swift in parsed llvm-cov output')
  assert.equal(oneSideFile.executableLines, 7)
  assert.equal(oneSideFile.coveredLines, 5)
  assert.equal(oneSideFile.uncoveredLines, 2)
  assert.deepEqual(oneSideFile.coveredLineNumbers, [2, 3, 4, 5, 8])
  assert.deepEqual(oneSideFile.uncoveredLineNumbers, [6, 7])
  assert.ok(oneSideFile.coveredLineNumbers.includes(4), 'positive branch line 4 must be covered')
  assert.ok(oneSideFile.uncoveredLineNumbers.includes(6), 'else branch line 6 must be uncovered')

  // 2. Execute BOTH sides
  const bothSidesPath = runSwiftCodecov(dir)
  const bothSidesRaw = JSON.parse(await readFile(bothSidesPath, 'utf8'))
  const bothSidesParsed = parseLlvmCovExport(bothSidesRaw, { cwd: dir })

  const bothSidesFile = bothSidesParsed.files.get('Sources/SampleCore/BranchRule.swift')
  assert.ok(bothSidesFile)
  assert.equal(bothSidesFile.executableLines, 7)
  assert.equal(bothSidesFile.coveredLines, 7)
  assert.equal(bothSidesFile.uncoveredLines, 0)
  assert.deepEqual(bothSidesFile.coveredLineNumbers, [2, 3, 4, 5, 6, 7, 8])
  assert.deepEqual(bothSidesFile.uncoveredLineNumbers, [])
})

function makeSyntheticLlvmFile(filename, coveredCount, uncoveredCount) {
  const segments = []
  let line = 1
  for (let i = 0; i < coveredCount; i += 1) {
    segments.push([line, 1, 1, true, true, false])
    line += 1
  }
  for (let i = 0; i < uncoveredCount; i += 1) {
    segments.push([line, 1, 0, true, true, false])
    line += 1
  }
  segments.push([line, 1, 0, false, false, false])
  const total = coveredCount + uncoveredCount
  return {
    filename,
    segments,
    summary: {
      lines: {
        count: total,
        covered: coveredCount,
        percent: total > 0 ? (coveredCount / total) * 100 : 0,
      },
    },
  }
}

test('classifies core business vs pure layout, generated code, dependencies, and excludes tests', async () => {
  const scopeConfig = await loadSwiftCoverageScope()

  assert.deepEqual(classifySwiftFile('Sources/AgentDeckDomain/SessionStateEngine.swift', scopeConfig), {
    category: 'core_business',
    moduleId: 'AgentDeckDomain',
    moduleName: 'AgentDeckDomain',
  })
  assert.deepEqual(classifySwiftFile('Sources/AgentDeckRuntime/DeckStore.swift', scopeConfig), {
    category: 'core_business',
    moduleId: 'AgentDeckRuntime',
    moduleName: 'AgentDeckRuntime',
  })
  assert.deepEqual(classifySwiftFile('Sources/AgentDeckUI/QuickSwitcher.swift', scopeConfig), {
    category: 'core_business',
    moduleId: 'AgentDeckUI-business',
    moduleName: 'AgentDeckUI (business)',
  })
  assert.deepEqual(classifySwiftFile('Sources/AgentDeckUI/CommandConfirmationPanelController.swift', scopeConfig), {
    category: 'core_business',
    moduleId: 'AgentDeckUI-business',
    moduleName: 'AgentDeckUI (business)',
  })
  assert.deepEqual(classifySwiftFile('Sources/AgentDeck/AppRuntime.swift', scopeConfig), {
    category: 'core_business',
    moduleId: 'AgentDeck',
    moduleName: 'AgentDeck',
  })
  assert.deepEqual(classifySwiftFile('Sources/AgentDeckUI/DeckTokens.swift', scopeConfig), {
    category: 'pure_layout',
    moduleId: 'pure_layout',
    moduleName: 'Pure Layout & Visual Views',
  })
  assert.deepEqual(classifySwiftFile('Sources/AgentDeckUI/Generated/Icons.generated.swift', scopeConfig), {
    category: 'generated',
    moduleId: 'generated',
    moduleName: 'Generated Code',
  })
  assert.deepEqual(classifySwiftFile('.build/checkouts/swift-melgeek-made90/Sources/Made90Lighting/Protocol.swift', scopeConfig), {
    category: 'dependencies',
    moduleId: 'dependencies',
    moduleName: 'External Dependencies',
  })
  assert.equal(classifySwiftFile('Tests/AgentDeckTests/BaselineTests.swift', scopeConfig).category, 'tests')
})

test('removing one module coverage marks it uncollected and aggregate does not hide the gap', async () => {
  const scopeConfig = await loadSwiftCoverageScope()
  const cwd = '/repo/agent-deck'

  const expectedFiles = [
    'Sources/AgentDeckDomain/Models.swift',
    'Sources/AgentDeckRuntime/DeckStore.swift',
    'Sources/AgentDeckUI/QuickSwitcher.swift',
    'Sources/AgentDeck/AppRuntime.swift',
    'Sources/AgentDeckUI/DeckTokens.swift',
  ]

  // Note: Sources/AgentDeckRuntime/DeckStore.swift and Sources/AgentDeck/AppRuntime.swift are intentionally omitted!
  // Meanwhile, remaining collected business files are 100% covered, and non-business files have low coverage.
  const codecovJson = {
    data: [{
      files: [
        makeSyntheticLlvmFile(`${cwd}/Sources/AgentDeckDomain/Models.swift`, 10, 0),
        makeSyntheticLlvmFile(`${cwd}/Sources/AgentDeckUI/QuickSwitcher.swift`, 10, 0),
        makeSyntheticLlvmFile(`${cwd}/Sources/AgentDeckUI/DeckTokens.swift`, 1, 9),
        makeSyntheticLlvmFile(`${cwd}/Sources/AgentDeckDomain/Auto.generated.swift`, 0, 10),
        makeSyntheticLlvmFile(`${cwd}/.build/checkouts/swift-melgeek-made90/Sources/Made90Lighting/HID.swift`, 2, 18),
        makeSyntheticLlvmFile(`${cwd}/Tests/AgentDeckTests/DummyTests.swift`, 50, 0),
      ],
    }],
  }

  const result = evaluateSwiftCoverage({
    llvmCovExports: [codecovJson],
    expectedFiles,
    scopeConfig,
    cwd,
    metadata: {
      command: './test.sh --coverage swift',
      commit: 'abc1234',
      swiftVersion: 'Apple Swift version 6.4.4',
      baseRef: 'origin/main',
      baseCommit: 'def5678',
      timestamp: '2027-01-01T00:00:00.000Z',
    },
  })

  // Core business totals ONLY include collected core business files (10 + 10 = 20), NOT pure_layout/generated/dependencies/tests
  assert.equal(result.coreBusiness.coveredLines, 20)
  assert.equal(result.coreBusiness.executableLines, 20)
  assert.equal(result.coreBusiness.uncoveredLines, 0)
  assert.equal(result.coreBusiness.lineCoveragePct, 100)
  assert.equal(result.coreBusiness.gapToTargetPct, 0)

  // Critical: aggregate MUST NOT hide the uncollected module gaps!
  assert.equal(result.coreBusiness.status, 'incomplete')
  assert.equal(result.coreBusiness.hasUncollectedGaps, true)
  assert.equal(result.coreBusiness.meetsTarget, false)
  assert.deepEqual(result.coreBusiness.uncollectedModules, ['AgentDeckRuntime', 'AgentDeck'])
  assert.deepEqual(result.coreBusiness.uncollectedFiles, [
    'Sources/AgentDeck/AppRuntime.swift',
    'Sources/AgentDeckRuntime/DeckStore.swift',
  ])
  assert.ok(result.coreBusiness.completenessNote && result.coreBusiness.completenessNote.includes('AgentDeckRuntime'))

  const runtimeModule = result.modules.find(m => m.id === 'AgentDeckRuntime')
  assert.equal(runtimeModule.status, 'uncollected')
  assert.equal(runtimeModule.lineCoveragePct, null)
  assert.equal(runtimeModule.gapToTargetPct, null)
  assert.equal(runtimeModule.meetsTarget, false)
  assert.deepEqual(runtimeModule.uncollectedFiles, ['Sources/AgentDeckRuntime/DeckStore.swift'])

  const appModule = result.modules.find(m => m.id === 'AgentDeck')
  assert.equal(appModule.status, 'uncollected')
  assert.deepEqual(appModule.uncollectedFiles, ['Sources/AgentDeck/AppRuntime.swift'])

  // Non-business categories are reported separately
  assert.equal(result.nonBusinessCategories.pure_layout.coveredLines, 1)
  assert.equal(result.nonBusinessCategories.pure_layout.executableLines, 10)
  assert.equal(result.nonBusinessCategories.pure_layout.uncoveredLines, 9)
  assert.equal(result.nonBusinessCategories.generated.executableLines, 10)
  assert.equal(result.nonBusinessCategories.dependencies.executableLines, 20)
})

test('parseGitDiffAddedLines extracts exact added/modified line numbers from unified=0 diff and ignores pure deletions', () => {
  const diffText = [
    'diff --git a/Sources/AgentDeckDomain/Models.swift b/Sources/AgentDeckDomain/Models.swift',
    'index 1111111..2222222 100644',
    '--- a/Sources/AgentDeckDomain/Models.swift',
    '+++ b/Sources/AgentDeckDomain/Models.swift',
    '@@ -3,0 +4,3 @@ struct Sample {',
    '+    let a = 1',
    '+    let b = 2',
    '+    let c = 3',
    '@@ -10,2 +13,0 @@ struct Sample {',
    '-    let removed1 = 1',
    '-    let removed2 = 2',
    '@@ -20 +21 @@ struct Sample {',
    '-    return old',
    '+    return updated',
    'diff --git a/Sources/AgentDeckUI/DeckTokens.swift b/Sources/AgentDeckUI/DeckTokens.swift',
    '--- a/Sources/AgentDeckUI/DeckTokens.swift',
    '+++ b/Sources/AgentDeckUI/DeckTokens.swift',
    '@@ -1,0 +2,2 @@',
    '+    static let spacing = 8',
    '+    static let radius = 6',
  ].join('\n')

  const added = parseGitDiffAddedLines(diffText)
  assert.deepEqual([...added.get('Sources/AgentDeckDomain/Models.swift')], [4, 5, 6, 21])
  assert.deepEqual([...added.get('Sources/AgentDeckUI/DeckTokens.swift')], [2, 3])
})

test('diff-based new business lines: calculates gap to 85% target, ignores pure_layout & comments, and handles not_applicable & uncollected gaps', async () => {
  const scopeConfig = await loadSwiftCoverageScope()
  const cwd = '/repo/agent-deck'

  const expectedFiles = [
    'Sources/AgentDeckDomain/Models.swift',
    'Sources/AgentDeck/AppRuntime.swift',
    'Sources/AgentDeckUI/DeckTokens.swift',
  ]

  // Models.swift has lines 1..3 covered, lines 4..5 uncovered; line 99 is NOT executable (comment/blank)
  const codecovJson = {
    data: [{
      files: [
        makeSyntheticLlvmFile(`${cwd}/Sources/AgentDeckDomain/Models.swift`, 3, 2),
        makeSyntheticLlvmFile(`${cwd}/Sources/AgentDeckUI/DeckTokens.swift`, 0, 5),
      ],
    }],
  }

  // Case A: 4 added executable business lines (1, 2, 3 covered; 4 uncovered) + non-executable line 99 + pure_layout lines 1..3
  const addedWithBusiness = new Map([
    ['Sources/AgentDeckDomain/Models.swift', new Set([1, 2, 3, 4, 99])],
    ['Sources/AgentDeckUI/DeckTokens.swift', new Set([1, 2, 3])],
  ])
  const resApplicable = evaluateSwiftCoverage({
    llvmCovExports: [codecovJson],
    expectedFiles,
    scopeConfig,
    addedLinesByFile: addedWithBusiness,
    cwd,
    metadata: { baseRef: 'origin/main', baseCommit: '5e0cc39' },
  })
  assert.equal(resApplicable.newBusinessLines.status, 'applicable')
  assert.equal(resApplicable.newBusinessLines.baseRef, 'origin/main')
  assert.equal(resApplicable.newBusinessLines.baseCommit, '5e0cc39')
  assert.equal(resApplicable.newBusinessLines.coveredLines, 3)
  assert.equal(resApplicable.newBusinessLines.executableLines, 4)
  assert.equal(resApplicable.newBusinessLines.uncoveredLines, 1)
  assert.equal(resApplicable.newBusinessLines.lineCoveragePct, 75)
  assert.equal(resApplicable.newBusinessLines.targetPct, 85)
  assert.equal(resApplicable.newBusinessLines.gapToTargetPct, 10)
  assert.equal(resApplicable.newBusinessLines.meetsTarget, false)
  assert.equal(resApplicable.newBusinessLines.files.length, 1)
  assert.deepEqual(resApplicable.newBusinessLines.files[0].uncoveredLineNumbers, [4])

  // Case B: zero newly added executable business lines (only pure_layout or non-executable comments changed)
  const addedZeroBusiness = new Map([
    ['Sources/AgentDeckDomain/Models.swift', new Set([99])],
    ['Sources/AgentDeckUI/DeckTokens.swift', new Set([1, 2])],
  ])
  const resNotApplicable = evaluateSwiftCoverage({
    llvmCovExports: [codecovJson],
    expectedFiles,
    scopeConfig,
    addedLinesByFile: addedZeroBusiness,
    cwd,
    metadata: { baseRef: 'HEAD', baseCommit: 'abc1234' },
  })
  assert.equal(resNotApplicable.newBusinessLines.status, 'not_applicable')
  assert.equal(resNotApplicable.newBusinessLines.displayStatus, '不适用')
  assert.equal(resNotApplicable.newBusinessLines.executableLines, 0)
  assert.equal(resNotApplicable.newBusinessLines.lineCoveragePct, null)
  assert.equal(resNotApplicable.newBusinessLines.gapToTargetPct, null)
  assert.equal(resNotApplicable.newBusinessLines.meetsTarget, null)

  // Case C: newly added business lines in an uncollected file -> explicitly incomplete, never hides gap
  const addedUncollected = new Map([
    ['Sources/AgentDeckDomain/Models.swift', new Set([1, 2, 3])],
    ['Sources/AgentDeck/AppRuntime.swift', new Set([10, 11, 12])],
  ])
  const resIncomplete = evaluateSwiftCoverage({
    llvmCovExports: [codecovJson],
    expectedFiles,
    scopeConfig,
    addedLinesByFile: addedUncollected,
    cwd,
    metadata: { baseRef: 'origin/main', baseCommit: '5e0cc39' },
  })
  assert.equal(resIncomplete.newBusinessLines.status, 'incomplete')
  assert.equal(resIncomplete.newBusinessLines.hasUncollectedGaps, true)
  assert.equal(resIncomplete.newBusinessLines.meetsTarget, false)
  assert.deepEqual(resIncomplete.newBusinessLines.uncollectedFiles, ['Sources/AgentDeck/AppRuntime.swift'])
})

function git(cwd, args) {
  const res = spawnSync('git', args, {
    cwd,
    encoding: 'utf8',
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: 'Test Runner',
      GIT_AUTHOR_EMAIL: 'test@example.com',
      GIT_COMMITTER_NAME: 'Test Runner',
      GIT_COMMITTER_EMAIL: 'test@example.com',
    },
  })
  assert.equal(res.status, 0, `git ${args.join(' ')} failed:\n${res.stdout}\n${res.stderr}`)
  return res.stdout.trim()
}

test('end-to-end CLI --coverage swift integrates sanitized Swift coverage into JSON & HTML reports separately from Node', async t => {
  const dir = await mkdtemp(join(tmpdir(), 'agentdeck-swift-cov-e2e-'))
  t.after(() => rm(dir, { recursive: true, force: true }))

  await cp(hookDir, join(dir, 'Tests/AgentDeckTestObserverHook'), { recursive: true })
  await mkdir(join(dir, 'Sources/SampleDomain'), { recursive: true })
  await mkdir(join(dir, 'Sources/SampleUI'), { recursive: true })
  await mkdir(join(dir, 'Sources/SampleApp'), { recursive: true })
  await mkdir(join(dir, 'Tests/SampleTests'), { recursive: true })
  await cp(observerSwiftPath, join(dir, 'Tests/SampleTests/XCTestEventObserver.swift'))

  await writeFile(join(dir, 'Package.swift'), `// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CoverageFixture",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "SampleDomain", swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "SampleUI", dependencies: ["SampleDomain"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .executableTarget(name: "SampleApp", dependencies: ["SampleDomain", "SampleUI"], swiftSettings: [.swiftLanguageMode(.v6)]),
        .target(name: "AgentDeckTestObserverHook", path: "Tests/AgentDeckTestObserverHook"),
        .testTarget(
            name: "SampleTests",
            dependencies: ["SampleDomain", "SampleUI", "AgentDeckTestObserverHook"],
            path: "Tests/SampleTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
`, 'utf8')

  await writeFile(join(dir, 'coverage-scope.json'), JSON.stringify({
    schemaVersion: 1,
    language: 'swift',
    targets: { coreBusinessPct: 90, newBusinessPct: 85 },
    defaultBaseRef: 'HEAD~1',
    excludePatterns: ['Tests/**'],
    generatedPatterns: ['**/*.generated.swift'],
    dependencyPatterns: ['.build/checkouts/**'],
    coreBusinessModules: [
      { id: 'SampleDomain', name: 'SampleDomain', directories: ['Sources/SampleDomain'] },
      { id: 'SampleUI-business', name: 'SampleUI (business)', files: ['Sources/SampleUI/SearchModel.swift'] },
      { id: 'SampleApp', name: 'SampleApp', directories: ['Sources/SampleApp'] },
    ],
    pureLayoutDirectories: ['Sources/SampleUI'],
  }, null, 2), 'utf8')

  await writeFile(join(dir, 'Sources/SampleDomain/CoreRule.swift'), `public enum CoreRule {
    public static func base(_ x: Int) -> Int {
        return x + 1
    }
}
`, 'utf8')

  await writeFile(join(dir, 'Sources/SampleUI/SearchModel.swift'), `public enum SearchModel {
    public static func rank(_ q: String) -> Int {
        return q.count
    }
}
`, 'utf8')

  await writeFile(join(dir, 'Sources/SampleUI/PureLayout.swift'), `public enum PureLayout {
    public static func padding(_ compact: Bool) -> Int {
        if compact {
            return 4
        } else {
            return 12
        }
    }
}
`, 'utf8')

  await writeFile(join(dir, 'Sources/SampleApp/Main.swift'), `@main
struct SampleMain {
    static func main() {
        print("boot")
    }
}
`, 'utf8')

  await writeFile(join(dir, 'Tests/SampleTests/FixtureTests.swift'), `import XCTest
@testable import SampleDomain
@testable import SampleUI

final class FixtureTests: XCTestCase {
    func testCoreAndSearch() {
        XCTAssertEqual(CoreRule.base(1), 2)
        XCTAssertEqual(SearchModel.rank("abc"), 3)
    }
}
`, 'utf8')

  git(dir, ['init'])
  git(dir, ['add', '.'])
  git(dir, ['commit', '-m', 'base commit'])
  const baseSha = git(dir, ['rev-parse', 'HEAD'])

  // Second commit: add a new branch rule in SampleDomain where only one branch is tested
  await writeFile(join(dir, 'Sources/SampleDomain/CoreRule.swift'), `public enum CoreRule {
    public static func base(_ x: Int) -> Int {
        return x + 1
    }

    public static func gate(_ allowed: Bool) -> String {
        if allowed {
            return "send"
        } else {
            return "cancel"
        }
    }
}
`, 'utf8')

  await writeFile(join(dir, 'Tests/SampleTests/FixtureTests.swift'), `import XCTest
@testable import SampleDomain
@testable import SampleUI

final class FixtureTests: XCTestCase {
    func testCoreAndSearch() {
        XCTAssertEqual(CoreRule.base(1), 2)
        XCTAssertEqual(CoreRule.gate(true), "send")
        XCTAssertEqual(SearchModel.rank("abc"), 3)
    }
}
`, 'utf8')

  git(dir, ['add', '.'])
  git(dir, ['commit', '-m', 'add gate rule'])
  const headSha = git(dir, ['rev-parse', 'HEAD'])

  const run1 = spawnSync(process.execPath, [
    cliPath,
    '--cwd', dir,
    '--suite', 'swift',
    '--coverage', 'swift',
    '--coverage-base', 'HEAD~1',
    '--swift-coverage-scope', 'coverage-scope.json',
    '--manifest-out', 'out/manifest.json',
    '--run-out', 'out/run-summary.json',
    '--html-out', 'out/report.html',
    '--swift-coverage-out', 'out/swift-coverage.json',
    '--quiet',
  ], { encoding: 'utf8' })

  assert.equal(run1.status, 0, `CLI run failed:\n${run1.stdout}\n${run1.stderr}`)

  const summaryRaw = await readFile(join(dir, 'out/run-summary.json'), 'utf8')
  const swiftCovRaw = await readFile(join(dir, 'out/swift-coverage.json'), 'utf8')
  const htmlRaw = await readFile(join(dir, 'out/report.html'), 'utf8')

  const report = JSON.parse(summaryRaw)
  const swiftCovStandalone = JSON.parse(swiftCovRaw)

  // Swift coverage exists and is completely separate from Node
  assert.ok(report.coverage?.swift, 'Expected report.coverage.swift in run summary')
  assert.equal(report.coverage.node, undefined)
  assert.deepEqual(swiftCovStandalone, report.coverage.swift)

  const sc = report.coverage.swift
  assert.equal(sc.language, 'swift')
  assert.equal(sc.metadata.commit, headSha)
  assert.equal(sc.metadata.baseRef, 'HEAD~1')
  assert.equal(sc.metadata.baseCommit, baseSha)
  assert.ok(sc.metadata.swiftVersion && sc.metadata.swiftVersion.includes('Swift'))
  assert.ok(sc.metadata.command && sc.metadata.command.includes('--coverage'))
  assert.ok(sc.metadata.timestamp)

  // Uncollected executable target SampleApp MUST be surfaced in module and aggregate
  const appMod = sc.modules.find(m => m.id === 'SampleApp')
  assert.equal(appMod.status, 'uncollected')
  assert.deepEqual(appMod.uncollectedFiles, ['Sources/SampleApp/Main.swift'])
  assert.equal(sc.coreBusiness.status, 'incomplete')
  assert.equal(sc.coreBusiness.hasUncollectedGaps, true)
  assert.ok(sc.coreBusiness.uncollectedModules.includes('SampleApp'))
  assert.equal(sc.coreBusiness.meetsTarget, false)

  // Pure layout separated from core business
  assert.equal(sc.nonBusinessCategories.pure_layout.expectedFileCount, 1)
  assert.equal(sc.nonBusinessCategories.pure_layout.files[0].path, 'Sources/SampleUI/PureLayout.swift')

  // Diff-based new business lines against HEAD~1
  assert.equal(sc.newBusinessLines.status, 'applicable')
  assert.equal(sc.newBusinessLines.baseRef, 'HEAD~1')
  assert.equal(sc.newBusinessLines.targetPct, 85)
  assert.ok(sc.newBusinessLines.executableLines > 0)
  assert.ok(sc.newBusinessLines.uncoveredLines > 0)
  assert.ok(sc.newBusinessLines.gapToTargetPct > 0)

  // HTML includes dedicated Swift coverage section and matches JSON
  assert.match(htmlRaw, /id="swift-coverage"/)
  assert.match(htmlRaw, /SampleDomain/)
  assert.match(htmlRaw, /SampleApp/)
  assert.match(htmlRaw, /uncollected/)
  assert.match(htmlRaw, /HEAD~1/)

  // Zero personal paths anywhere in JSON or HTML
  const home = homedir()
  for (const [label, content] of [
    ['run-summary.json', summaryRaw],
    ['swift-coverage.json', swiftCovRaw],
    ['report.html', htmlRaw],
  ]) {
    assert.equal(content.includes(home), false, `${label} must not contain personal home directory`)
    assert.equal(/\/Users\/[^/\s"'`<>)}\]]+/.test(content), false, `${label} must not contain /Users/<name>`)
  }

  // Second run comparing against HEAD (zero new business lines -> not_applicable / 不适用)
  const run2 = spawnSync(process.execPath, [
    cliPath,
    '--cwd', dir,
    '--suite', 'swift',
    '--skip-build',
    '--coverage', 'swift',
    '--coverage-base', 'HEAD',
    '--swift-coverage-scope', 'coverage-scope.json',
    '--manifest-out', 'out2/manifest.json',
    '--run-out', 'out2/run-summary.json',
    '--html-out', 'out2/report.html',
    '--quiet',
  ], { encoding: 'utf8' })

  assert.equal(run2.status, 0, `Second CLI run failed:\n${run2.stdout}\n${run2.stderr}`)
  const report2 = JSON.parse(await readFile(join(dir, 'out2/run-summary.json'), 'utf8'))
  const html2 = await readFile(join(dir, 'out2/report.html'), 'utf8')
  assert.equal(report2.coverage.swift.newBusinessLines.status, 'not_applicable')
  assert.equal(report2.coverage.swift.newBusinessLines.displayStatus, '不适用')
  assert.match(html2, /不适用/)
})

test('extracts zero executable lines for indented LLVM skipped regions (#if blocks)', () => {
  const parsed = parseLlvmCovExport({
    data: [{
      files: [{
        filename: '/repo/Sources/AgentDeckRuntime/Sample.swift',
        segments: [
          [10, 20, 1, true, true, false],
          [11, 9, 0, false, true, false],
          [11, 31, 1, true, false, false],
          [12, 6, 0, false, false, false],
        ],
      }],
    }],
  }, { cwd: '/repo' })

  const file = parsed.files.get('Sources/AgentDeckRuntime/Sample.swift')
  assert.deepEqual(file.coveredLineNumbers, [10, 12])
  assert.deepEqual(file.uncoveredLineNumbers, [])
  assert.equal(file.executableLines, 2)
})

test('classifies Sources/AgentDeckUI/DeckAppDelegate.swift as core_business (AgentDeckUI-business), not pure_layout', async () => {
  const scope = await loadSwiftCoverageScope(join(repoRoot, 'docs/testing/swift-coverage-scope.json'))
  const classification = classifySwiftFile('Sources/AgentDeckUI/DeckAppDelegate.swift', scope)
  assert.equal(classification.category, 'core_business')
  assert.equal(classification.moduleId, 'AgentDeckUI-business')
})

test('classifies SwiftPM .build/*.derived/runner.swift as generated, not pure_layout', async () => {
  const scope = await loadSwiftCoverageScope(join(repoRoot, 'docs/testing/swift-coverage-scope.json'))
  const classification = classifySwiftFile('.build/arm64-apple-macosx/debug/AgentDeckPackageTests.derived/runner.swift', scope)
  assert.equal(classification.category, 'generated')
})




