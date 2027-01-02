@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import CryptoKit
import SwiftUI
import XCTest

@MainActor
final class VisualBaselineComponentTests: XCTestCase {
    private func makeTempDirectory(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Determinism, Fault Detection, Environment Guard & Candidate Isolation

    func testDeterministicOffscreenRenderMatchesAcrossBackToBackRuns() throws {
        let fixedDate = try XCTUnwrap(DeckSession.parseISO8601(VisualEnvironmentContract.defaultReferenceTimestamp))
        let pngPair: (Data, Data) = VisualBaselineTestClock.withFrozenClock(
            now: fixedDate,
            timeZone: TimeZone(secondsFromGMT: 0)!
        ) {
            let (store, _) = DashboardStatusSummaryScenario.default.makeIngestedStore()
            let size = NSSize(width: 420, height: 180)
            let defaults = VisualBaselineFixtures.makeIsolatedDefaults(appearance: .light)
            let view = VStack(alignment: .leading, spacing: 8) {
                Text("Deterministic Surface Check")
                    .font(.system(size: 14, weight: .semibold))
                Text(DeckTimeFormatter.compact("2026-12-21T06:48:00.000Z"))
                    .font(.system(size: 12, design: .monospaced))
                Text("Sessions: \(store.sessions.count)")
                    .font(.system(size: 12))
            }
            .padding(16)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(DeckPalette.canvas)
            .defaultAppStorage(defaults)

            let host1 = OffscreenViewHost(rootView: view, size: size, appearance: .aqua)
            defer { host1.teardown() }
            XCTAssertNotEqual(NSApplication.shared.activationPolicy(), .regular)
            XCTAssertLessThan(host1.window.frame.origin.x, -10_000)
            let first = host1.renderDeterministicPNG(backingScale: 2.0)

            let host2 = OffscreenViewHost(rootView: view, size: size, appearance: .aqua)
            defer { host2.teardown() }
            let second = host2.renderDeterministicPNG(backingScale: 2.0)
            return (first, second)
        }

        let metrics1 = try XCTUnwrap(VisualImageCodec.dimensions(of: pngPair.0))
        XCTAssertEqual(metrics1.pixelWidth, 840)
        XCTAssertEqual(metrics1.pixelHeight, 360)

        let comparison = try VisualImageCodec.compare(baselinePNG: pngPair.0, actualPNG: pngPair.1)
        XCTAssertEqual(comparison.changedPixels, 0, "Back-to-back renders under fixed contract must have 0 differing pixels")
        XCTAssertEqual(comparison.totalPixels, 840 * 360)
    }

    func testControlledOcclusionAndTruncationMutationIsCaughtWithBaselineActualAndDiffArtifacts() throws {
        let tempRoot = try makeTempDirectory(prefix: "visual-fault")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let baselinesDir = tempRoot.appendingPathComponent("baselines", isDirectory: true)
        let diffsDir = tempRoot.appendingPathComponent("diffs", isDirectory: true)
        let candidatesDir = tempRoot.appendingPathComponent("candidates", isDirectory: true)

        let size = NSSize(width: 376, height: 140)
        let spec = VisualBaselineSpec(
            id: "fault-probe.light",
            surface: "fault-probe",
            variant: "light",
            logicalWidth: Int(size.width),
            logicalHeight: Int(size.height),
            appearance: .aqua
        )
        let env = VisualEnvironmentContract.currentHost()

        // 1. Render clean reference sample and seed temp baseline + manifest
        let cleanView = VStack(alignment: .leading, spacing: 8) {
            Text("Codex 长会话标题：验证视觉基准差异检测不会遗漏遮挡与截断")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.black)
                .lineLimit(2)
            HStack {
                Text("等待回复 2")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.22), in: Capsule())
                Spacer()
                Text("3m")
                    .font(.system(size: 11, design: .monospaced))
            }
        }
        .padding(14)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(Color.white)

        let cleanHost = OffscreenViewHost(rootView: cleanView, size: size, appearance: .aqua)
        defer { cleanHost.teardown() }
        let baselinePNG = cleanHost.renderDeterministicPNG(backingScale: env.backingScale)

        try VisualBaselineVerifier.seedBaselineFixture(
            spec: spec,
            pngData: baselinePNG,
            environment: env,
            baselinesDirectory: baselinesDir
        )
        let baselineURL = baselinesDir.appendingPathComponent("\(spec.id).png")
        let originalBaselineHash = sha256Hex(try Data(contentsOf: baselineURL))

        // 2. Render mutated sample introducing controlled truncation + occlusion bar
        let mutatedView = ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Codex 长会话...")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.black)
                    .lineLimit(1)
                HStack {
                    Text("等待回复 2")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.22), in: Capsule())
                    Spacer()
                    Text("3m")
                        .font(.system(size: 11, design: .monospaced))
                }
            }
            .padding(14)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.white)

            // Controlled occlusion defect covering the badge area
            Rectangle()
                .fill(Color.black)
                .frame(width: 96, height: 28)
                .offset(x: 12, y: 54)
        }
        .frame(width: size.width, height: size.height)

        let mutatedHost = OffscreenViewHost(rootView: mutatedView, size: size, appearance: .aqua)
        defer { mutatedHost.teardown() }
        let mutatedPNG = mutatedHost.renderDeterministicPNG(backingScale: env.backingScale)

        let verifier = VisualBaselineVerifier(
            baselinesDirectory: baselinesDir,
            diffsDirectory: diffsDir,
            candidatesDirectory: candidatesDir,
            hostEnvironment: env,
            mode: .verify
        )

        let outcome = verifier.verify(
            spec: spec,
            actualPNG: mutatedPNG,
            reproduceCommand: "./test.sh --layer L3 --filter 'VisualBaselineComponentTests'"
        )

        guard case .mismatch(let report) = outcome else {
            XCTFail("Expected visual mismatch for occluded/truncated sample, got: \(outcome)")
            return
        }
        XCTAssertGreaterThan(report.changedPixels, 100, "Controlled occlusion/truncation must produce significant pixel diff")
        XCTAssertEqual(report.totalPixels, Int(size.width * 2) * Int(size.height * 2))
        XCTAssertTrue(FileManager.default.fileExists(atPath: report.baselineArtifactPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: report.actualArtifactPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: report.diffArtifactPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: report.metadataPath))
        XCTAssertTrue(report.reproduceCommand.contains("--layer L3"))

        // Verify diff.png differs from baseline.png and actually highlights changed pixels
        let diffData = try Data(contentsOf: URL(fileURLWithPath: report.diffArtifactPath))
        XCTAssertFalse(diffData.isEmpty)
        XCTAssertNotEqual(sha256Hex(diffData), originalBaselineHash)

        // CRITICAL: normal verification MUST NEVER overwrite committed baseline!
        let postRunBaselineHash = sha256Hex(try Data(contentsOf: baselineURL))
        XCTAssertEqual(postRunBaselineHash, originalBaselineHash, "Normal visual verification must NEVER overwrite committed baseline")
    }

    func testEnvironmentMismatchReportsExactReasonWithoutOverwritingBaseline() throws {
        let tempRoot = try makeTempDirectory(prefix: "visual-env-mismatch")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let baselinesDir = tempRoot.appendingPathComponent("baselines", isDirectory: true)
        let diffsDir = tempRoot.appendingPathComponent("diffs", isDirectory: true)
        let candidatesDir = tempRoot.appendingPathComponent("candidates", isDirectory: true)

        let size = NSSize(width: 240, height: 100)
        let spec = VisualBaselineSpec(
            id: "env-probe.light",
            surface: "env-probe",
            variant: "light",
            logicalWidth: Int(size.width),
            logicalHeight: Int(size.height),
            appearance: .aqua
        )
        let actualEnv = VisualEnvironmentContract.currentHost()
        let mismatchedExpectedEnv = VisualEnvironmentContract(
            osName: actualEnv.osName,
            osMajorVersion: actualEnv.osMajorVersion - 1,
            architecture: actualEnv.architecture,
            backingScale: 1.0,
            colorSpace: actualEnv.colorSpace,
            localeIdentifier: actualEnv.localeIdentifier,
            timeZoneIdentifier: actualEnv.timeZoneIdentifier,
            referenceTimestamp: actualEnv.referenceTimestamp,
            animationsDisabled: true
        )

        let host = OffscreenViewHost(
            rootView: Text("Env Probe").frame(width: size.width, height: size.height).background(Color.white),
            size: size,
            appearance: .aqua
        )
        defer { host.teardown() }
        let png = host.renderDeterministicPNG(backingScale: actualEnv.backingScale)

        try VisualBaselineVerifier.seedBaselineFixture(
            spec: spec,
            pngData: png,
            environment: mismatchedExpectedEnv,
            baselinesDirectory: baselinesDir
        )
        let baselineURL = baselinesDir.appendingPathComponent("\(spec.id).png")
        let originalHash = sha256Hex(try Data(contentsOf: baselineURL))

        let verifier = VisualBaselineVerifier(
            baselinesDirectory: baselinesDir,
            diffsDirectory: diffsDir,
            candidatesDirectory: candidatesDir,
            hostEnvironment: actualEnv,
            mode: .verify
        )
        let outcome = verifier.verify(
            spec: spec,
            actualPNG: png,
            reproduceCommand: "./test.sh --layer L3"
        )

        guard case .environmentMismatch(let mismatch) = outcome else {
            XCTFail("Expected environmentMismatch, got: \(outcome)")
            return
        }
        XCTAssertTrue(mismatch.reason.contains("AGENTDECK_ENV_ERROR"))
        XCTAssertTrue(mismatch.reason.contains("osMajorVersion"))
        XCTAssertTrue(mismatch.reason.contains("backingScale"))
        XCTAssertTrue(mismatch.reason.contains("--generate-visual-candidates"))
        XCTAssertTrue(mismatch.reason.contains("promote-visual-baselines.mjs --approved-by"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mismatch.actualArtifactPath))
        XCTAssertEqual(sha256Hex(try Data(contentsOf: baselineURL)), originalHash)
    }

    func testPerOSBaselineProfilesCoexistAndResolveStrictlyByHostOS() throws {
        let tempRoot = try makeTempDirectory(prefix: "visual-per-os")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let baselinesDir = tempRoot.appendingPathComponent("baselines", isDirectory: true)
        let diffsDir = tempRoot.appendingPathComponent("diffs", isDirectory: true)
        let candidatesDir = tempRoot.appendingPathComponent("candidates", isDirectory: true)

        let size = NSSize(width: 240, height: 100)
        let spec = VisualBaselineSpec(
            id: "os-probe.light",
            surface: "os-probe",
            variant: "light",
            logicalWidth: Int(size.width),
            logicalHeight: Int(size.height),
            appearance: .aqua
        )
        let env27 = VisualEnvironmentContract(osMajorVersion: 27, architecture: "arm64")
        let env15 = VisualEnvironmentContract(osMajorVersion: 15, architecture: "arm64")
        let env14Unapproved = VisualEnvironmentContract(osMajorVersion: 14, architecture: "arm64")

        let host27 = OffscreenViewHost(
            rootView: Text("Rendered on macOS 27").foregroundStyle(Color.black).frame(width: size.width, height: size.height).background(Color.white),
            size: size,
            appearance: .aqua
        )
        defer { host27.teardown() }
        let png27 = host27.renderDeterministicPNG(backingScale: env27.backingScale)

        let host15 = OffscreenViewHost(
            rootView: Text("Rendered on macOS 15").foregroundStyle(Color.blue).frame(width: size.width, height: size.height).background(Color.yellow),
            size: size,
            appearance: .aqua
        )
        defer { host15.teardown() }
        let png15 = host15.renderDeterministicPNG(backingScale: env15.backingScale)

        // Seed macOS 27 at root "." and macOS 15 in "macos-15" subdirectory
        try VisualBaselineVerifier.seedBaselineFixture(
            spec: spec,
            pngData: png27,
            environment: env27,
            baselinesDirectory: baselinesDir,
            approvedBy: "dev-local"
        )
        try VisualBaselineVerifier.seedBaselineFixture(
            spec: spec,
            pngData: png15,
            environment: env15,
            baselinesDirectory: baselinesDir,
            approvedBy: "ci-reviewer",
            osSubdirectory: "macos-15"
        )

        // 1. macOS 27 host matches png27 and rejects png15
        let verifier27 = VisualBaselineVerifier(
            baselinesDirectory: baselinesDir,
            diffsDirectory: diffsDir,
            candidatesDirectory: candidatesDir,
            hostEnvironment: env27,
            mode: .verify
        )
        if case .matched(let id, _) = verifier27.verify(spec: spec, actualPNG: png27, reproduceCommand: "./test.sh --layer L3") {
            XCTAssertEqual(id, spec.id)
        } else {
            XCTFail("Expected macOS 27 profile to match png27")
        }
        if case .mismatch = verifier27.verify(spec: spec, actualPNG: png15, reproduceCommand: "./test.sh --layer L3") {
            // expected
        } else {
            XCTFail("Expected macOS 27 profile to reject macOS 15 pixels")
        }

        // 2. macOS 15 host matches png15 from macos-15/ and rejects png27
        let verifier15 = VisualBaselineVerifier(
            baselinesDirectory: baselinesDir,
            diffsDirectory: diffsDir,
            candidatesDirectory: candidatesDir,
            hostEnvironment: env15,
            mode: .verify
        )
        if case .matched(let id, _) = verifier15.verify(spec: spec, actualPNG: png15, reproduceCommand: "./test.sh --layer L3") {
            XCTAssertEqual(id, spec.id)
        } else {
            XCTFail("Expected macOS 15 profile to match png15")
        }
        if case .mismatch = verifier15.verify(spec: spec, actualPNG: png27, reproduceCommand: "./test.sh --layer L3") {
            // expected
        } else {
            XCTFail("Expected macOS 15 profile to reject macOS 27 pixels")
        }

        // 3. Unapproved OS (macOS 14) strictly fails with AGENTDECK_ENV_ERROR + exact candidate/promote commands
        let verifier14 = VisualBaselineVerifier(
            baselinesDirectory: baselinesDir,
            diffsDirectory: diffsDir,
            candidatesDirectory: candidatesDir,
            hostEnvironment: env14Unapproved,
            mode: .verify
        )
        let outcome14 = verifier14.verify(spec: spec, actualPNG: png15, reproduceCommand: "./test.sh --layer L3")
        guard case .environmentMismatch(let mismatch) = outcome14 else {
            XCTFail("Expected strict environmentMismatch for unapproved OS 14, got: \(outcome14)")
            return
        }
        XCTAssertTrue(mismatch.reason.contains("AGENTDECK_ENV_ERROR"))
        XCTAssertTrue(mismatch.reason.contains("macOS 14"))
        XCTAssertTrue(mismatch.reason.contains("--generate-visual-candidates"))
        XCTAssertTrue(mismatch.reason.contains("promote-visual-baselines.mjs --approved-by"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mismatch.actualArtifactPath))
    }

    func testCandidateGenerationWritesOnlyToCandidatesDirectoryAndNeverMutatesBaselines() throws {
        let tempRoot = try makeTempDirectory(prefix: "visual-candidates")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let baselinesDir = tempRoot.appendingPathComponent("baselines", isDirectory: true)
        let diffsDir = tempRoot.appendingPathComponent("diffs", isDirectory: true)
        let candidatesDir = tempRoot.appendingPathComponent("candidates", isDirectory: true)

        let size = NSSize(width: 240, height: 100)
        let spec = VisualBaselineSpec(
            id: "candidate-probe.dark",
            surface: "candidate-probe",
            variant: "dark",
            logicalWidth: Int(size.width),
            logicalHeight: Int(size.height),
            appearance: .darkAqua
        )
        let env = VisualEnvironmentContract.currentHost()

        let baseHost = OffscreenViewHost(
            rootView: Text("Original").foregroundStyle(Color.white).frame(width: size.width, height: size.height).background(Color.black),
            size: size,
            appearance: .darkAqua
        )
        defer { baseHost.teardown() }
        let baselinePNG = baseHost.renderDeterministicPNG(backingScale: env.backingScale)
        try VisualBaselineVerifier.seedBaselineFixture(
            spec: spec,
            pngData: baselinePNG,
            environment: env,
            baselinesDirectory: baselinesDir
        )
        let baselineURL = baselinesDir.appendingPathComponent("\(spec.id).png")
        let originalHash = sha256Hex(try Data(contentsOf: baselineURL))

        let updatedHost = OffscreenViewHost(
            rootView: Text("Updated Candidate").foregroundStyle(Color.yellow).frame(width: size.width, height: size.height).background(Color.black),
            size: size,
            appearance: .darkAqua
        )
        defer { updatedHost.teardown() }
        let candidatePNG = updatedHost.renderDeterministicPNG(backingScale: env.backingScale)

        let verifier = VisualBaselineVerifier(
            baselinesDirectory: baselinesDir,
            diffsDirectory: diffsDir,
            candidatesDirectory: candidatesDir,
            hostEnvironment: env,
            mode: .recordCandidates
        )
        let outcome = verifier.verify(
            spec: spec,
            actualPNG: candidatePNG,
            reproduceCommand: "./test.sh --layer L3 --generate-visual-candidates"
        )

        guard case .candidateRecorded(let record) = outcome else {
            XCTFail("Expected candidateRecorded, got: \(outcome)")
            return
        }
        XCTAssertEqual(record.status, "changed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.candidatePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: candidatesDir.appendingPathComponent("candidates-manifest.json").path))
        // Committed baseline MUST remain byte-for-byte identical
        XCTAssertEqual(sha256Hex(try Data(contentsOf: baselineURL)), originalHash)
    }

    // MARK: - Representative Surface Visual Baselines (Dashboard, Menu Bar Popover, Settings)

    private struct VisualSurfaceFixture {
        let fixedDate: Date
        let workspacePath = "/Workspace/agent-deck"
        let errorRawID = "claude:visual-err-1"
        let errorCanonicalID = "t3:t3-visual-err"
        let waitingID = "codex:visual-wait-1"
        let finishedID = "agy:visual-fin-1"
        let workingID = "pi:901:visual-work-1"

        let waitingTitle = "重构分层测试执行器并核对多工作区回放协议与长标题截断保护（等待审批与回复）"
        let errorTitle = "构建发布包签名校验失败：检测嵌入 Node 运行时动态库依赖异常"
        let finishedTitle = "完成顶部 Mac 状态灯带多屏幕选择与全屏隐藏边界回归验收"
        let workingTitle = "正在回放 OpenClaw Gateway 审批事件流与 Hermes 终端交互场景"

        init() throws {
            self.fixedDate = try XCTUnwrap(
                DeckSession.parseISO8601(VisualEnvironmentContract.defaultReferenceTimestamp)
            )
        }

        @MainActor
        func makeIngestedStore() -> (store: DeckStore, router: RecordingHostRouter) {
            let router = RecordingHostRouter()
            let project = DeckProject(path: workspacePath)
            var prefs = DeckPreferences(projects: [project])
            prefs.globalHotkeys = true
            prefs.menuBarIconEnabled = true
            prefs.openWindowOnLaunch = true
            prefs.hotkeyBindings.attentionQueue = HotkeyShortcut(keyCode: 18, modifiers: [.command, .shift])

            let hosts: [String: DeckHost] = [
                errorRawID: .t3(T3ThreadIdentity(threadId: "t3-visual-err", workspaceRoot: workspacePath)),
                waitingID: .codexDesktop(nativeSessionId: "visual-wait-1", workspacePath: workspacePath),
                finishedID: .vscode(workspacePath: workspacePath),
                workingID: .tmux(paneId: "%2", socketPath: nil, outerAppBundleId: nil)
            ]

            let store = DeckStore(
                t3Host: .noop(availability: .available()),
                persistence: InMemoryPreferenceStore(initial: prefs),
                defaultProject: nil,
                hostResolver: StaticHostResolver(map: hosts),
                hostRouter: router,
                readStateStore: InMemorySessionReadStateStore()
            )
            store.ingestSnapshot(
                MonitorSnapshot(
                    capturedAt: VisualEnvironmentContract.defaultReferenceTimestamp,
                    sessions: [
                        MonitorFixtureFactory.aggregate(
                            id: errorRawID,
                            harness: TestHarnessFixtures.claude,
                            state: .error,
                            reason: "tool_failed",
                            cwd: workspacePath,
                            title: errorTitle,
                            updatedAt: "2026-12-21T06:58:00.000Z",
                            errorMessage: "codesign --verify failed on embedded runtime"
                        ),
                        MonitorFixtureFactory.aggregate(
                            id: waitingID,
                            harness: TestHarnessFixtures.codex,
                            state: .waitingInput,
                            reason: "permission_approval",
                            cwd: workspacePath,
                            title: waitingTitle,
                            updatedAt: "2026-12-21T06:54:00.000Z",
                            pendingBlockers: [
                                MonitorPendingBlocker(
                                    blockerId: "vb-1",
                                    kind: "permission_approval",
                                    summary: "确认执行 ./test.sh --layer L3 全量验证"
                                ),
                                MonitorPendingBlocker(
                                    blockerId: "vb-2",
                                    kind: "user_question",
                                    summary: "是否同步更新视觉基准审核清单？"
                                )
                            ]
                        ),
                        MonitorFixtureFactory.aggregate(
                            id: finishedID,
                            harness: TestHarnessFixtures.agy,
                            state: .finished,
                            reason: "turn_completed",
                            cwd: workspacePath,
                            title: finishedTitle,
                            updatedAt: "2026-12-21T06:42:00.000Z"
                        ),
                        MonitorFixtureFactory.aggregate(
                            id: workingID,
                            harness: TestHarnessFixtures.pi,
                            state: .working,
                            reason: "running",
                            cwd: workspacePath,
                            title: workingTitle,
                            updatedAt: "2026-12-21T06:59:30.000Z"
                        )
                    ]
                )
            )
            return (store, router)
        }
    }

    func testDashboardVisualBaselinesLightAndDark() throws {
        let fixture = try VisualSurfaceFixture()
        let verifier = VisualBaselineVerifier.forRepository()
        let size = NSSize(width: 1040, height: 740)
        let repro = "./test.sh --layer L3 --filter 'VisualBaselineComponentTests/testDashboardVisualBaselinesLightAndDark'"

        for choice in [VisualAppearanceChoice.light, .dark] {
            try VisualBaselineTestClock.withFrozenClock(now: fixture.fixedDate) {
                let (store, router) = fixture.makeIngestedStore()
                store.selectSession(fixture.waitingID, acknowledge: false)
                let ui = DeckViewState()
                let defaults = VisualBaselineFixtures.makeIsolatedDefaults(appearance: choice)

                let host = OffscreenViewHost(
                    rootView: DeckView(
                        store: store,
                        ui: ui,
                        visibility: DeckWindowVisibility(isVisible: false),
                        permissions: DeckPermissionsMonitor(
                            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                            signingStatus: .adHoc
                        )
                    )
                    .defaultAppStorage(defaults),
                    size: size,
                    appearance: choice.nsAppearanceName
                )
                defer { host.teardown() }

                // Offscreen isolation invariant: never activate foreground window
                XCTAssertNotEqual(NSApplication.shared.activationPolicy(), .regular)
                XCTAssertLessThan(host.window.frame.origin.x, -10_000)

                // Capture deterministic 2x PNG of ONLY the target view before interactive clicks mutate selection
                let png = host.renderDeterministicPNG(backingScale: VisualEnvironmentContract.defaultBackingScale)
                let dims = try XCTUnwrap(VisualImageCodec.dimensions(of: png))
                XCTAssertEqual(dims.pixelWidth, Int(size.width) * 2)
                XCTAssertEqual(dims.pixelHeight, Int(size.height) * 2)

                let spec = VisualBaselineSpec(
                    id: "dashboard.\(choice.rawValue)",
                    surface: "dashboard",
                    variant: choice.rawValue,
                    logicalWidth: Int(size.width),
                    logicalHeight: Int(size.height),
                    appearance: choice.nsAppearanceName,
                    description: "Dashboard with long session titles, multi-request waiting badge (question+approval), unread error, pending acceptance, and working session (\(choice.rawValue))"
                )
                verifier.assertMatches(
                    spec: spec,
                    actualPNG: png,
                    reproduceCommand: repro,
                    testCase: self
                )

                // Retain real control operability, layout, and accessibility assertions
                let errorBtn = try XCTUnwrap(host.findControl(exactLabel: "1 个未查看的异常会话（点击定位）", role: .button))
                let waitingBtn = try XCTUnwrap(host.findControl(exactLabel: "1 个等待回复会话（点击定位）", role: .button))
                let workingBtn = try XCTUnwrap(host.findControl(exactLabel: "1 个工作中会话（点击定位）", role: .button))

                let hostBounds = host.controller.view.bounds
                for btn in [errorBtn, waitingBtn, workingBtn] {
                    let frame = host.frameInHost(btn)
                    XCTAssertGreaterThan(frame.width, 0)
                    XCTAssertGreaterThan(frame.height, 0)
                    XCTAssertTrue(hostBounds.intersects(frame), "Top-bar control must remain visible within dashboard bounds")
                }

                XCTAssertTrue(workingBtn.accessibilityPerformPress())
                host.pumpLayout()
                XCTAssertEqual(store.selectedID, fixture.workingID)

                XCTAssertTrue(errorBtn.accessibilityPerformPress())
                host.pumpLayout()
                XCTAssertEqual(store.selectedID, fixture.errorCanonicalID)
                XCTAssertEqual(store.errorCount, 1, "Top-bar error locator previews without clearing unread error")
                XCTAssertTrue(router.jumpedSessionIDs.isEmpty)
            }
        }
    }

    func testMenuBarPopoverVisualBaselinesLightAndDark() throws {
        let fixture = try VisualSurfaceFixture()
        let verifier = VisualBaselineVerifier.forRepository()
        let size = NSSize(width: 376, height: 540)
        let repro = "./test.sh --layer L3 --filter 'VisualBaselineComponentTests/testMenuBarPopoverVisualBaselinesLightAndDark'"

        for choice in [VisualAppearanceChoice.light, .dark] {
            try VisualBaselineTestClock.withFrozenClock(now: fixture.fixedDate) {
                let (store, _) = fixture.makeIngestedStore()
                let interaction = PopoverInteractionModel()
                interaction.render(snapshot: store.surfaceSnapshot)
                let defaults = VisualBaselineFixtures.makeIsolatedDefaults(appearance: choice)
                let updater = VisualBaselineFixtures.makeDeterministicUpdater(
                    defaults: defaults,
                    fixedDate: fixture.fixedDate
                )

                var openedDashboardCount = 0
                var openedSettingsCount = 0

                let host = OffscreenViewHost(
                    rootView: MenuBarPopoverView(
                        store: store,
                        visibility: DeckWindowVisibility(isVisible: false),
                        permissions: DeckPermissionsMonitor(
                            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                            signingStatus: .adHoc
                        ),
                        interaction: interaction,
                        updater: updater,
                        onOpenDashboard: { openedDashboardCount += 1 },
                        onInspectSession: { _ in },
                        onPrepareCommand: { _, _ in },
                        onOpenSettings: { _, _ in openedSettingsCount += 1 },
                        onDismissIfUnpinned: {},
                        onQuit: {}
                    )
                    .frame(width: size.width, height: size.height)
                    .defaultAppStorage(defaults),
                    size: size,
                    appearance: choice.nsAppearanceName
                )
                defer { host.teardown() }

                XCTAssertNotEqual(NSApplication.shared.activationPolicy(), .regular)
                XCTAssertLessThan(host.window.frame.origin.x, -10_000)

                let png = host.renderDeterministicPNG(backingScale: VisualEnvironmentContract.defaultBackingScale)
                let dims = try XCTUnwrap(VisualImageCodec.dimensions(of: png))
                XCTAssertEqual(dims.pixelWidth, Int(size.width) * 2)
                XCTAssertEqual(dims.pixelHeight, Int(size.height) * 2)

                let spec = VisualBaselineSpec(
                    id: "popover.\(choice.rawValue)",
                    surface: "popover",
                    variant: choice.rawValue,
                    logicalWidth: Int(size.width),
                    logicalHeight: Int(size.height),
                    appearance: choice.nsAppearanceName,
                    description: "Menu bar popover with long session titles, multi-request waiting badge, status counts, pending items, and footer controls (\(choice.rawValue))"
                )
                verifier.assertMatches(
                    spec: spec,
                    actualPNG: png,
                    reproduceCommand: repro,
                    testCase: self
                )

                // Retain real control operability, layout, and accessibility assertions
                let waitingRow = try XCTUnwrap(
                    host.findAccessibilityElements(role: .button, labelContains: "重构分层测试执行器").first,
                    "Menu bar popover must expose accessible button for long-titled waiting session"
                )
                let waitingFrame = waitingRow.accessibilityFrame()
                XCTAssertGreaterThan(waitingFrame.width, 260, "Popover session row must span container width cleanly")
                XCTAssertGreaterThan(waitingFrame.height, 24)

                let settingsBtn = try XCTUnwrap(
                    host.findAccessibilityElements(role: .button, labelContains: "设置").first,
                    "Menu bar popover footer must expose accessible Settings button"
                )
                XCTAssertTrue(settingsBtn.accessibilityPerformPress())
                host.pumpLayout()
                XCTAssertEqual(openedSettingsCount, 1)

                let dashboardBtn = try XCTUnwrap(
                    host.findAccessibilityElements(role: .button, labelContains: "打开控制台").first
                        ?? host.findAccessibilityElements(role: .button, labelContains: "控制台").first,
                    "Menu bar popover must expose accessible Open Dashboard button"
                )
                XCTAssertTrue(dashboardBtn.accessibilityPerformPress())
                host.pumpLayout()
                XCTAssertEqual(openedDashboardCount, 1)
            }
        }
    }

    func testSettingsVisualBaselinesLightAndDark() throws {
        let fixture = try VisualSurfaceFixture()
        let verifier = VisualBaselineVerifier.forRepository()
        let size = NSSize(width: 780, height: 600)
        let repro = "./test.sh --layer L3 --filter 'VisualBaselineComponentTests/testSettingsVisualBaselinesLightAndDark'"

        let tempOnboardingDir = try makeTempDirectory(prefix: "visual-settings-onboarding")
        defer { try? FileManager.default.removeItem(at: tempOnboardingDir) }

        for choice in [VisualAppearanceChoice.light, .dark] {
            try VisualBaselineTestClock.withFrozenClock(now: fixture.fixedDate) {
                let (store, _) = fixture.makeIngestedStore()
                let defaults = VisualBaselineFixtures.makeIsolatedDefaults(appearance: choice)
                let updater = VisualBaselineFixtures.makeDeterministicUpdater(
                    defaults: defaults,
                    fixedDate: fixture.fixedDate
                )
                let navigation = SettingsNavigationState()
                navigation.searchQuery = "颜色"

                let monitorRuntime = AgentMonitorRuntime(
                    configuration: .init(
                        runtimeSync: .init(destinationDirectory: tempOnboardingDir.appendingPathComponent("runtime", isDirectory: true)),
                        homeDir: tempOnboardingDir.path,
                        probeLoginShellPath: false
                    )
                )
                let onboarding = HarnessOnboardingController(
                    service: monitorRuntime.makeSetupService(options: .init(isolateEnvironment: true, pathEnvOverride: ""))
                )

                let host = OffscreenViewHost(
                    rootView: SettingsWindowView(
                        store: store,
                        permissions: DeckPermissionsMonitor(
                            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                            signingStatus: .adHoc
                        ),
                        hotkeyCenter: HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend()),
                        navigation: navigation,
                        loginManager: LaunchAtLoginManager(statusProvider: { .notRegistered }),
                        harnessOnboarding: onboarding,
                        updater: updater,
                        visibility: DeckWindowVisibility(isVisible: false),
                        screenInventory: ScreenInventoryMonitor()
                    )
                    .frame(width: size.width, height: size.height)
                    .defaultAppStorage(defaults),
                    size: size,
                    appearance: choice.nsAppearanceName
                )
                defer { host.teardown() }

                XCTAssertNotEqual(NSApplication.shared.activationPolicy(), .regular)
                XCTAssertLessThan(host.window.frame.origin.x, -10_000)

                let png = host.renderDeterministicPNG(backingScale: VisualEnvironmentContract.defaultBackingScale)
                let dims = try XCTUnwrap(VisualImageCodec.dimensions(of: png))
                XCTAssertEqual(dims.pixelWidth, Int(size.width) * 2)
                XCTAssertEqual(dims.pixelHeight, Int(size.height) * 2)

                let spec = VisualBaselineSpec(
                    id: "settings.\(choice.rawValue)",
                    surface: "settings",
                    variant: choice.rawValue,
                    logicalWidth: Int(size.width),
                    logicalHeight: Int(size.height),
                    appearance: choice.nsAppearanceName,
                    description: "Settings window showing General pane (appearance cards, session colors, menu bar style) with active sidebar search results (\(choice.rawValue))"
                )
                verifier.assertMatches(
                    spec: spec,
                    actualPNG: png,
                    reproduceCommand: repro,
                    testCase: self
                )

                // Retain real control operability, layout, and accessibility assertions
                let searchResult = try XCTUnwrap(
                    host.findAccessibilityElements(role: .button, labelContains: "会话状态颜色").first,
                    "Settings active search state must expose accessible '会话状态颜色' search result"
                )
                XCTAssertTrue(searchResult.accessibilityPerformPress())
                host.pumpLayout(duration: 0.12)

                let colorWell = try XCTUnwrap(
                    host.findControl(exactLabel: "工作中颜色", role: .colorWell),
                    "Activating '会话状态颜色' search result must reveal accessible '工作中颜色' color well"
                )
                let colorFrame = host.frameInHost(colorWell)
                XCTAssertGreaterThan(colorFrame.width, 0)
                XCTAssertGreaterThan(colorFrame.height, 0)
                XCTAssertTrue(host.controller.view.bounds.intersects(colorFrame))

                let clearSearchBtn = try XCTUnwrap(
                    host.findAccessibilityElement(exactLabel: "清空设置搜索", role: .button),
                    "Settings active search state must expose accessible '清空设置搜索' clear button"
                )
                XCTAssertTrue(clearSearchBtn.accessibilityPerformPress())
                host.pumpLayout()
                XCTAssertEqual(navigation.searchQuery, "", "Clicking clear search button must clear query cleanly")
            }
        }
    }
}
