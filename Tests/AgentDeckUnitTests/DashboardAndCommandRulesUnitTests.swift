@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import Combine
import Foundation
import Made90Lighting
import SwiftUI
import XCTest

final class DashboardAndCommandRulesUnitTests: XCTestCase {
    // MARK: - Helpers

    private func makeSession(
        _ id: String,
        harness: DeckHarness = TestHarnessFixtures.claude,
        state: DeckState,
        lifecycle: MonitorLifecycle = .alive,
        reason: String = "unknown",
        project: DeckProject,
        updatedAt: String = "2026-01-01T00:00:00Z",
        stateSince: String? = nil,
        pendingCount: Int = 0,
        unseenError: Bool? = nil,
        unseenFinished: Bool? = nil,
        externalLink: String? = nil,
        host: DeckHost = .statusOnly(kind: .unknownTerminal)
    ) -> DeckSession {
        let blockers = (0..<pendingCount).map { idx in
            MonitorPendingBlocker(blockerId: "b-\(idx)", kind: "permission_approval", summary: "Approval \(idx)")
        }
        return DeckSession(
            sessionId: "\(harness.rawValue):\(id)",
            nativeSessionId: id,
            harness: harness,
            state: state,
            lifecycle: lifecycle,
            reason: reason,
            title: "Session \(id)",
            cwd: project.path,
            project: project,
            model: "test-model",
            updatedAt: updatedAt,
            stateSince: stateSince ?? updatedAt,
            pendingBlockers: blockers,
            host: host,
            hasUnseenError: unseenError,
            hasUnseenFinished: unseenFinished,
            externalLink: externalLink
        )
    }

    private func makeAggregate(
        _ id: String,
        harness: DeckHarness = TestHarnessFixtures.claude,
        state: DeckState,
        lifecycle: MonitorLifecycle = .alive,
        reason: String = "unknown",
        cwd: String,
        title: String? = nil,
        updatedAt: String = "2026-12-18T10:00:00Z",
        stateSince: String? = nil,
        pendingCount: Int = 0
    ) -> MonitorSessionAggregate {
        let canonicalID = "\(harness.rawValue):\(id)"
        let blockers = (0..<pendingCount).map { idx in
            MonitorPendingBlocker(blockerId: "b-\(idx)", kind: "permission_approval", summary: "Approval \(idx)")
        }
        let inst = MonitorInstanceState(
            instanceId: canonicalID,
            sessionId: canonicalID,
            harness: harness,
            primaryState: state,
            reason: reason,
            lifecycle: lifecycle,
            stateSince: stateSince ?? updatedAt,
            lastSeenAt: updatedAt,
            pendingBlockers: blockers,
            metadata: MonitorInstanceMetadata(cwd: cwd, title: title ?? "Session \(id)", model: "test-model")
        )
        return MonitorSessionAggregate(
            sessionId: canonicalID,
            harness: harness,
            rootInstanceId: canonicalID,
            aggregatedState: state,
            rootState: state,
            rootReason: reason,
            updatedAt: updatedAt,
            instances: [inst]
        )
    }

    // MARK: - Session Board Ordering, Filtering & Stale Deduplication (from BaselineTests)

    func testSessionBoardOrderingFilteringAndStaleDeduplication() {
        let project = DeckProject(path: "/tmp/project")
        let second = DeckProject(path: "/tmp/b")
        var aggregates = [
            makeAggregate("a", state: .working, cwd: project.path),
            makeAggregate("b", state: .finished, reason: "turn_completed", cwd: project.path)
        ]
        var engine = SessionStateEngine()
        engine.ingest(
            snapshot: MonitorSnapshot(capturedAt: "2026-12-18T10:00:00Z", sessions: aggregates),
            projects: [project],
            favorites: [],
            autoSort: false
        )
        XCTAssertEqual(engine.visibleSessions.map(\.id), ["claude:a", "claude:b"])

        aggregates[1] = makeAggregate("b", state: .waitingInput, cwd: project.path, pendingCount: 1)
        engine.selectVisible(at: 1)
        engine.ingest(
            snapshot: MonitorSnapshot(capturedAt: "2026-12-18T10:00:01Z", sessions: aggregates),
            projects: [project],
            favorites: [],
            autoSort: false
        )
        XCTAssertEqual(engine.visibleSessions.map(\.id), ["claude:a", "claude:b"])
        XCTAssertEqual(engine.selection?.id, "claude:b")

        engine.prioritize(favorites: [])
        XCTAssertEqual(engine.visibleSessions.map(\.id), ["claude:b", "claude:a"])
        engine.prioritize(favorites: ["claude:a"])
        XCTAssertEqual(engine.visibleSessions.map(\.id), ["claude:a", "claude:b"])

        aggregates = (0..<8).map { i in
            makeAggregate("\(i)", state: .working, cwd: i < 5 ? project.path : second.path)
        }
        engine.ingest(
            snapshot: MonitorSnapshot(capturedAt: "2026-12-18T10:00:02Z", sessions: aggregates),
            projects: [project, second],
            favorites: [],
            autoSort: false
        )
        XCTAssertEqual(engine.visibleSessions.count, 8)
        XCTAssertNotNil(engine.selection)
        engine.setProjectFilter(project.id)
        XCTAssertEqual(engine.visibleSessions.count, 5)
        engine.reapplyContext(projects: [second], removedProjectIDs: [project.id], autoSort: false)
        XCTAssertNil(engine.projectFilter)
        XCTAssertEqual(engine.visibleSessions.count, 8)

        let staleCopy = makeAggregate("0", state: .stale, cwd: project.path)
        engine.ingest(
            snapshot: MonitorSnapshot(capturedAt: "2026-12-18T10:00:03Z", sessions: [staleCopy, aggregates[0]]),
            projects: [project],
            favorites: [],
            autoSort: false
        )
        XCTAssertEqual(engine.sessions.count, 1)
        XCTAssertEqual(engine.selection?.isStale, false)

        engine.ingest(
            snapshot: MonitorSnapshot(capturedAt: "2026-12-18T10:00:04Z", sessions: [staleCopy]),
            projects: [project],
            favorites: [],
            autoSort: false
        )
        XCTAssertEqual(engine.sessions.first?.state, .stale)
    }

    // MARK: - CommandGate Validation, Single-Use Confirmation & Removal Invalidation (from BaselineTests)

    func testCommandGateValidationSingleUseAndRemovalInvalidation() throws {
        let project = DeckProject(path: "/tmp/project")
        var gate = CommandGate()
        let statusOnlyRow = makeSession("gate-readonly", state: .working, project: project)
        XCTAssertThrowsError(try gate.prepareSend(selection: statusOnlyRow, prompt: "blocked", enabledActionHosts: [.t3])) { error in
            XCTAssertTrue(error is CommandGate.Rejection)
        }
        XCTAssertNil(gate.intent)

        let row = makeSession("gate", state: .working, project: project, host: .t3(.init(threadId: "gate-thread")))
        XCTAssertThrowsError(try gate.prepareSend(selection: row, prompt: "blocked-disabled", enabledActionHosts: [])) { error in
            XCTAssertTrue(error is CommandGate.Rejection)
        }
        XCTAssertNil(gate.intent)

        try gate.prepareSend(selection: row, prompt: "first", enabledActionHosts: [.t3])
        let firstToken = try XCTUnwrap(gate.intent?.id)
        gate.cancel()
        try gate.prepareSend(selection: row, prompt: "second", enabledActionHosts: [.t3])
        let secondToken = try XCTUnwrap(gate.intent?.id)

        let obsolete = try gate.confirm(firstToken, sessions: [row], projects: [project], enabledActionHosts: [.t3])
        XCTAssertNil(obsolete)
        XCTAssertEqual(gate.intent?.id, secondToken)

        let approved = try gate.confirm(secondToken, sessions: [row], projects: [project], enabledActionHosts: [.t3])
        let duplicate = try gate.confirm(secondToken, sessions: [row], projects: [project], enabledActionHosts: [.t3])
        XCTAssertEqual(approved?.prompt, "second")
        XCTAssertNil(duplicate)
        XCTAssertTrue(gate.isSending)

        gate.finish(firstToken)
        XCTAssertTrue(gate.isSending)
        gate.finish(secondToken)
        XCTAssertFalse(gate.isSending)

        try gate.prepareSend(selection: row, prompt: "removed", enabledActionHosts: [.t3])
        let removedToken = try XCTUnwrap(gate.intent?.id)
        XCTAssertThrowsError(try gate.confirm(removedToken, sessions: [], projects: [], enabledActionHosts: [.t3])) { error in
            XCTAssertTrue(error is CommandGate.Rejection)
        }
        XCTAssertNil(gate.intent)
        XCTAssertFalse(gate.isSending)
    }

    // MARK: - Ambient Animation Rules, Hex/ISO-8601 Parsing & Time Formatting (from BaselineTests)

    @MainActor
    func testMade90AmbientAnimationRulesHexDateAndTimeFormatting() throws {
        let project = DeckProject(path: "/tmp/project")
        func frameBytes(_ out: Made90AmbientOutput) throws -> [UInt8] {
            guard case .frame(_, _, let rgb) = out else {
                XCTFail("Expected RGB frame output")
                return []
            }
            return rgb
        }

        XCTAssertEqual(Made90AmbientEngine.horizontalPositions, Made90Geometry.ambientHorizontalPositions)
        XCTAssertEqual(Made90AmbientEngine.horizontalPositions.count, 201)

        let std = AmbientLightingConfig.standard
        let idleRule = std.rule(for: .idle)
        let workingRule = std.rule(for: .working)
        let waitingRule = std.rule(for: .waitingInput)
        let errorRule = std.rule(for: .error)

        var engine = Made90AmbientEngine()
        engine.observe(sessions: [], now: 0)
        XCTAssertEqual(engine.activeState(at: 0, config: std), .idle)
        let idleLow = try frameBytes(engine.render(at: 0, config: std))
        let idlePeak = try frameBytes(engine.render(at: idleRule.periodSeconds / 2, config: std))
        XCTAssertEqual(idleLow.count, 603)
        XCTAssertGreaterThan(idlePeak[0], idleLow[0])
        XCTAssertLessThanOrEqual(abs(Int(idlePeak[0]) - Int(idlePeak[2])), 12)

        var focusEngine = Made90AmbientEngine()
        focusEngine.observe(sessions: [], now: 0)
        XCTAssertEqual(focusEngine.render(at: 0, config: .focus), .releaseNative(state: .idle))
        let working = makeSession("r1", state: .working, project: project)
        focusEngine.observe(sessions: [working], now: 1.0)
        if case .frame(let st, _, _) = focusEngine.render(at: 1.0, config: .focus) {
            XCTAssertEqual(st, .working)
        } else {
            XCTFail("Focus preset failed to re-acquire on working")
        }

        var xfEngine = Made90AmbientEngine()
        xfEngine.observe(sessions: [], now: 0)
        _ = xfEngine.render(at: 0, config: std)
        xfEngine.observe(sessions: [working], now: 1.0)
        let xfStart = try frameBytes(xfEngine.render(at: 1.0, config: std))
        let xfMid = try frameBytes(xfEngine.render(at: 1.0 + std.transitionSeconds / 2, config: std))
        let xfEnd = try frameBytes(xfEngine.render(at: 1.0 + std.transitionSeconds + 0.05, config: std))
        let expectedStartWhite = xfEngine.renderRule(idleRule, now: 1.0)
        let expectedEndBlue = xfEngine.renderRule(workingRule, now: 1.0 + std.transitionSeconds + 0.05)
        XCTAssertEqual(xfStart, expectedStartWhite)
        XCTAssertEqual(xfEnd, expectedEndBlue)
        XCTAssertGreaterThan(xfMid[0], expectedEndBlue[0])
        XCTAssertGreaterThan(xfMid[2], 0)

        let waiting = makeSession("w1", state: .waitingInput, project: project, pendingCount: 1)
        var waitEngine = Made90AmbientEngine()
        waitEngine.observe(sessions: [working, waiting], now: 2.0)
        XCTAssertEqual(waitEngine.activeState(at: 2.0, config: std), .waitingInput)
        let waitLow = waitEngine.renderRule(waitingRule, now: 0)
        let waitPeak = waitEngine.renderRule(waitingRule, now: waitingRule.periodSeconds / 2)
        XCTAssertGreaterThan(waitPeak[0], waitLow[0])
        XCTAssertGreaterThan(waitPeak[1], waitPeak[2])
        XCTAssertLessThan(waitingRule.periodSeconds, idleRule.periodSeconds)

        let seenFailed = makeSession("e-old", state: .error, project: project, unseenError: false)
        var errEngine = Made90AmbientEngine()
        errEngine.observe(sessions: [working, seenFailed], now: 1.0)
        XCTAssertEqual(errEngine.activeState(at: 1.0, config: std), .working)

        let failed = makeSession("e1", state: .error, project: project, unseenError: true)
        errEngine.observe(sessions: [working, waiting, failed], now: 10.0)
        XCTAssertEqual(errEngine.activeState(at: 10.0, config: std), .error)
        var onFlashes = 0
        var offGaps = 0
        for cycle in 0..<errorRule.flashCount {
            let base = 10.0 + Double(cycle) * errorRule.flashCycleSeconds
            let onSample = try frameBytes(errEngine.render(at: base + 0.25, config: std))
            let offSample = try frameBytes(errEngine.render(at: base + 0.62, config: std))
            if onSample[0] > 200 && onSample[1] < 80 { onFlashes += 1 }
            if offSample[0] == 0 && offSample[1] == 0 && offSample[2] == 0 { offGaps += 1 }
        }
        XCTAssertEqual(onFlashes, 5)
        XCTAssertEqual(offGaps, 5)
        XCTAssertEqual(errorRule.flashBurstDuration, 3.75, accuracy: 0.001)
        let afterBurst = 10.0 + errorRule.flashBurstDuration + 0.05
        XCTAssertEqual(errEngine.activeState(at: afterBurst, config: std), .waitingInput)

        var customOrder = std
        customOrder.movePriority(.waitingInput, by: -1)
        XCTAssertEqual(customOrder.priorityOrder.first, .waitingInput)

        // Hex parsing
        XCTAssertEqual(AmbientStateRule.validHex(" #a1b2C3 "), "A1B2C3")
        XCTAssertEqual(AmbientStateRule.validHex("ff00ee"), "FF00EE")
        XCTAssertNil(AmbientStateRule.validHex("#12345"))
        XCTAssertNil(AmbientStateRule.validHex("GGGGGG"))
        XCTAssertEqual(DeckColorHex.rgbValue(" #a1b2C3 "), 0xA1B2C3)
        XCTAssertNil(DeckColorHex.rgbValue("##123456"))
        XCTAssertEqual(DeckColorHex.rgbBytes("102030").map { $0.0 == 0x10 && $0.1 == 0x20 && $0.2 == 0x30 }, true)

        // ISO-8601 parsing parity
        let refFrac = ISO8601DateFormatter()
        refFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let refStd = ISO8601DateFormatter()
        refStd.formatOptions = [.withInternetDateTime]
        for sample in [
            "1970-01-01T00:00:00Z",
            "2000-02-29T23:59:59Z",
            "2026-12-18T10:00:05.123Z",
            "2026-12-18T10:00:05.5Z",
            "2026-12-18T10:00:05.123456+08:00",
            "2026-07-04T00:30:15-05:00",
            "2024-02-29T12:00:00.000z"
        ] {
            let parsed = try XCTUnwrap(DeckSession.parseISO8601(sample), sample)
            let expected = try XCTUnwrap(refFrac.date(from: sample) ?? refStd.date(from: sample), sample)
            XCTAssertEqual(parsed.timeIntervalSince(expected), 0, accuracy: 0.0005, sample)
        }
        XCTAssertNil(DeckSession.parseISO8601("2026-02-30T00:00:00Z"))
        XCTAssertNil(DeckSession.parseISO8601("2025-02-29T00:00:00Z"))
        XCTAssertNil(DeckSession.parseISO8601("2026-12-18T25:00:00Z"))
        XCTAssertNil(DeckSession.parseISO8601("2026-12-18T10:00:00.Z"))
        XCTAssertNil(DeckSession.parseISO8601(""))
        XCTAssertNil(DeckSession.parseISO8601("not-a-date"))

        // Minimal steady state animation gating
        var minEngine = Made90AmbientEngine()
        minEngine.observe(sessions: [], now: 0)
        _ = minEngine.render(at: 0, config: .minimal)
        XCTAssertFalse(minEngine.needsAnimation(at: 0.1, config: .minimal))
        minEngine.observe(sessions: [working], now: 1.0)
        XCTAssertTrue(minEngine.needsAnimation(at: 1.0, config: .minimal))
        _ = minEngine.render(at: 1.0, config: .minimal)
        XCTAssertTrue(minEngine.needsAnimation(at: 1.2, config: .minimal))
        _ = minEngine.render(at: 2.0, config: .minimal)
        XCTAssertFalse(minEngine.needsAnimation(at: 2.1, config: .minimal))

        // AmbientLiveState duplicate emission suppression
        let liveState = AmbientLiveState()
        var emissions = 0
        let cancellable = liveState.objectWillChange.sink { _ in emissions += 1 }
        defer { cancellable.cancel() }
        let snapA = AmbientLiveSnapshot(rgb: nil, label: "等待 MADE90 接入", hardwareActive: false)
        liveState.update(snapA)
        liveState.update(snapA)
        liveState.update(snapA)
        XCTAssertEqual(emissions, 1)

        // Relative time formatting & Color hex round-trip
        let refNow = try XCTUnwrap(DeckSession.parseISO8601("2026-12-18T12:00:00Z"))
        XCTAssertEqual(DeckTimeFormatter.shortRelative("2026-12-18T11:59:30Z", now: refNow), "刚刚")
        XCTAssertEqual(DeckTimeFormatter.shortRelative("2026-12-18T11:45:00Z", now: refNow), "15m")
        XCTAssertEqual(DeckTimeFormatter.shortRelative("2026-12-18T09:00:00Z", now: refNow), "3h")
        XCTAssertEqual(DeckTimeFormatter.shortRelative("2026-12-16T12:00:00Z", now: refNow), "2d")
        XCTAssertEqual(Color(deckHex: "2484FF").deckHex, "2484FF")
    }

    // MARK: - Default Commands & Host Action Deck Presentation Mode (from DashboardRhythmAndCommandsTests)

    func testDefaultCommandsUseFourCharChineseTitlesAndConciseEnglishPrompts() {
        let defaults = DeckCommand.defaults
        XCTAssertEqual(defaults.count, 7)

        let expectedTitles = [
            "代码审查",
            "运行测试",
            "解释代码",
            "总结进度",
            "检查差异",
            "诊断问题",
            "整理计划"
        ]
        XCTAssertEqual(defaults.map(\.title), expectedTitles)
        XCTAssertFalse(defaults.contains { $0.title == "Code Review" })

        for command in defaults {
            XCTAssertEqual(command.title.count, 4)
            XCTAssertTrue(
                command.title.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) },
                "Default Host Action title '\(command.title)' must consist strictly of Chinese characters"
            )
            let trimmedPrompt = command.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertFalse(trimmedPrompt.isEmpty)
            XCTAssertTrue(trimmedPrompt.unicodeScalars.allSatisfy(\.isASCII))
        }
    }

    @MainActor
    func testHostActionDeckPresentationModeEnforcesCollapseDefaultAndADR0002Boundaries() {
        let t3Session = DeckSession(
            sessionId: "claude:t3-1",
            harness: TestHarnessFixtures.claude,
            state: .working,
            title: "T3 活跃任务",
            cwd: "/tmp/repo",
            host: .t3(T3ThreadIdentity(threadId: "thr-1", workspaceRoot: "/tmp/repo"))
        )
        let vscodeSession = DeckSession(
            sessionId: "codex:vscode-1",
            harness: TestHarnessFixtures.codex,
            state: .working,
            title: "VS Code 任务",
            cwd: "/tmp/repo",
            host: .vscode(workspacePath: "/tmp/repo")
        )
        let terminalSession = DeckSession(
            sessionId: "pi:901:term-1",
            harness: TestHarnessFixtures.pi,
            state: .idle,
            title: "Terminal 只读任务",
            cwd: "/tmp/repo",
            host: .statusOnly(kind: .terminalApp, terminalName: "Terminal", bundleId: "com.apple.Terminal")
        )

        let ui = DeckViewState()
        XCTAssertFalse(ui.isHostActionDeckExpanded)

        let disabledMode = HostActionDeckPresentationMode.resolve(
            canCreateNewT3Session: false,
            isNewMode: false,
            selectedSession: t3Session,
            canUseQuickCommandsOnSelectedSession: false,
            isExpanded: true
        )
        XCTAssertEqual(disabledMode, .hidden)
        XCTAssertFalse(disabledMode.isVisible)
        XCTAssertFalse(disabledMode.showsCommandPads)
        XCTAssertFalse(disabledMode.allowsExpandToggle)

        let collapsedMode = HostActionDeckPresentationMode.resolve(
            canCreateNewT3Session: true,
            isNewMode: false,
            selectedSession: t3Session,
            canUseQuickCommandsOnSelectedSession: true,
            isExpanded: false
        )
        XCTAssertEqual(collapsedMode, .collapsed)
        XCTAssertTrue(collapsedMode.isVisible)
        XCTAssertTrue(collapsedMode.allowsExpandToggle)
        XCTAssertFalse(collapsedMode.showsCommandPads)

        let expandedMode = HostActionDeckPresentationMode.resolve(
            canCreateNewT3Session: true,
            isNewMode: false,
            selectedSession: t3Session,
            canUseQuickCommandsOnSelectedSession: true,
            isExpanded: true
        )
        XCTAssertEqual(expandedMode, .expanded)
        XCTAssertTrue(expandedMode.isVisible)
        XCTAssertTrue(expandedMode.allowsExpandToggle)
        XCTAssertTrue(expandedMode.showsCommandPads)

        let vscodeMode = HostActionDeckPresentationMode.resolve(
            canCreateNewT3Session: true,
            isNewMode: false,
            selectedSession: vscodeSession,
            canUseQuickCommandsOnSelectedSession: false,
            isExpanded: true
        )
        XCTAssertTrue(vscodeMode.isVisible)
        XCTAssertFalse(vscodeMode.allowsExpandToggle)
        XCTAssertFalse(vscodeMode.showsCommandPads)
        if case .readOnlyUnavailable(let reason) = vscodeMode {
            XCTAssertTrue(reason.contains(vscodeSession.host.displayName))
            XCTAssertTrue(reason.contains("跳转"))
            XCTAssertFalse(reason.contains("仅支持查看状态"))
        } else {
            XCTFail("Expected readOnlyUnavailable mode for jumpable non-T3 session")
        }

        let terminalMode = HostActionDeckPresentationMode.resolve(
            canCreateNewT3Session: true,
            isNewMode: false,
            selectedSession: terminalSession,
            canUseQuickCommandsOnSelectedSession: false,
            isExpanded: true
        )
        XCTAssertTrue(terminalMode.isVisible)
        XCTAssertFalse(terminalMode.allowsExpandToggle)
        XCTAssertFalse(terminalMode.showsCommandPads)
        if case .readOnlyUnavailable(let reason) = terminalMode {
            XCTAssertTrue(reason.contains(terminalSession.host.displayName))
            XCTAssertTrue(reason.contains("仅支持查看状态"))
        } else {
            XCTFail("Expected readOnlyUnavailable mode for status-only non-T3 session")
        }
    }

    func testWindowDefaultSizeAndInspectorPrimaryActionHierarchy() {
        XCTAssertEqual(DeckWindowLayout.defaultContentSize, NSSize(width: 1040, height: 660))
        XCTAssertEqual(DeckWindowLayout.minimumContentSize.width, 900)
        XCTAssertLessThanOrEqual(DeckWindowLayout.minimumContentSize.height, 640)

        let t3Session = DeckSession(
            sessionId: "claude:t3-1",
            harness: TestHarnessFixtures.claude,
            state: .working,
            title: "T3 会话",
            cwd: "/tmp/repo",
            host: .t3(T3ThreadIdentity(threadId: "thr-1", workspaceRoot: "/tmp/repo"))
        )
        let vscodeSession = DeckSession(
            sessionId: "codex:vscode-1",
            harness: TestHarnessFixtures.codex,
            state: .working,
            title: "VS Code 会话",
            cwd: "/tmp/repo",
            host: .vscode(workspacePath: "/tmp/repo")
        )
        let terminalSession = DeckSession(
            sessionId: "pi:901:term-1",
            harness: TestHarnessFixtures.pi,
            state: .idle,
            title: "Terminal 会话",
            cwd: "/tmp/repo",
            host: .statusOnly(kind: .terminalApp, terminalName: "Terminal", bundleId: "com.apple.Terminal")
        )

        XCTAssertEqual(
            SessionInspectorPrimaryAction.resolve(
                newMode: false, canCreateNewT3Session: true,
                selectedSession: t3Session, canUseQuickCommandsOnSelectedSession: true, prompt: ""
            ),
            .openInHost
        )
        XCTAssertEqual(
            SessionInspectorPrimaryAction.resolve(
                newMode: false, canCreateNewT3Session: true,
                selectedSession: t3Session, canUseQuickCommandsOnSelectedSession: true, prompt: "Run unit tests"
            ),
            .sendPrompt
        )
        XCTAssertEqual(
            SessionInspectorPrimaryAction.resolve(
                newMode: true, canCreateNewT3Session: true,
                selectedSession: t3Session, canUseQuickCommandsOnSelectedSession: true, prompt: ""
            ),
            .createSession
        )
        XCTAssertEqual(
            SessionInspectorPrimaryAction.resolve(
                newMode: false, canCreateNewT3Session: true,
                selectedSession: vscodeSession, canUseQuickCommandsOnSelectedSession: false, prompt: "Leftover text"
            ),
            .openInHost
        )
        XCTAssertEqual(
            SessionInspectorPrimaryAction.resolve(
                newMode: false, canCreateNewT3Session: true,
                selectedSession: terminalSession, canUseQuickCommandsOnSelectedSession: false, prompt: ""
            ),
            .none
        )
    }

    // MARK: - Menu Bar Light Disabled Rule Fallthrough & Style Toggles (from InteractiveFunctionalTests)

    func testMenuBarLightDisabledRuleFallthroughAndStyleToggles() {
        var lighting = AmbientLightingConfig.standard
        var errorRule = lighting.rule(for: .error)
        errorRule.enabled = false
        lighting.setRule(errorRule, for: .error)

        let fallthroughSig = MenuBarStatusSignature(
            running: 2, pending: 3, errors: 1, finished: 1,
            hasSyncError: false, style: .smartCount, lightBarEnabled: true,
            ambientActive: false, lighting: lighting
        )
        XCTAssertEqual(StatusBarIconSurface.tone(for: fallthroughSig), .waiting)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: fallthroughSig), " 3")
        XCTAssertEqual(fallthroughSig.lightBar?.rule.color, lighting.rule(for: .waitingInput).color)

        for key in [AmbientStateKey.waitingInput, .finished, .working] {
            var rule = lighting.rule(for: key)
            rule.enabled = false
            lighting.setRule(rule, for: key)
        }
        let allDisabledSig = MenuBarStatusSignature(
            running: 2, pending: 3, errors: 1, finished: 1,
            hasSyncError: false, style: .smartCount, lightBarEnabled: true,
            ambientActive: false, lighting: lighting
        )
        XCTAssertNil(allDisabledSig.lightBar)
        XCTAssertEqual(StatusBarIconSurface.tone(for: allDisabledSig), .error)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: allDisabledSig), " 1")

        for style in MenuBarDisplayStyle.allCases {
            for lightBarEnabled in [false, true] {
                let sig = MenuBarStatusSignature(
                    running: 2, pending: 0, errors: 0, finished: 0,
                    hasSyncError: false, style: style, lightBarEnabled: lightBarEnabled,
                    ambientActive: false, lighting: .standard
                )
                XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: sig), style.showsCount ? " 2" : "")
                XCTAssertEqual(sig.lightBar != nil, lightBarEnabled)
                let icon = StatusBarIconSurface.makeIcon(for: sig, lightVisible: lightBarEnabled)
                XCTAssertGreaterThan(icon.size.width, 0)
                XCTAssertEqual(icon.isTemplate, !style.showsDot)
            }
        }
    }

    // MARK: - Anchor Draft & Permissions Ordering Helpers (from Ticket6SeamsTests)

    func testSettingsAnchorDraftAndPermissionsOrderingHelpers() throws {
        XCTAssertTrue(SettingsAnchorDraft.availableEmptyWorkspaceHosts(t3Enabled: true).contains(.t3))
        XCTAssertFalse(SettingsAnchorDraft.availableEmptyWorkspaceHosts(t3Enabled: false).contains(.t3))

        var draft = SettingsAnchorDraft()
        XCTAssertFalse(draft.canSubmit)
        XCTAssertNil(draft.buildWorkspaceAnchor(t3Enabled: true))
        XCTAssertEqual(draft.effectiveHost(t3Enabled: true), .t3)
        XCTAssertEqual(draft.effectiveHost(t3Enabled: false), .codexDesktop)

        draft.preferredHost = .cursor
        XCTAssertEqual(draft.effectiveHost(t3Enabled: false), .cursor)

        draft.applySelectedWorkspace(path: "  /tmp/my-repo  ", suggestedLabel: "my-repo")
        XCTAssertTrue(draft.canSubmit)
        XCTAssertEqual(draft.label, "my-repo")
        draft.label = "Custom Name"
        draft.applySelectedWorkspace(path: "/tmp/other-repo", suggestedLabel: "other-repo")
        XCTAssertEqual(draft.label, "Custom Name")

        draft.preferredHost = .t3
        let built = try XCTUnwrap(draft.buildWorkspaceAnchor(t3Enabled: false))
        XCTAssertEqual(built.label, "Custom Name")
        XCTAssertEqual(built.target, .workspace(path: "/tmp/other-repo", preferredHost: .codexDesktop))

        let updatedHost = SettingsAnchorDraft.updatingWorkspaceHost(built, to: .vscode)
        XCTAssertEqual(updatedHost.target, .workspace(path: "/tmp/other-repo", preferredHost: .vscode))

        let updatedIndicator = SettingsAnchorDraft.updatingIndicatorMode(updatedHost, to: .explicit(.numpad4))
        XCTAssertEqual(updatedIndicator.indicatorKeyMode, .explicit(.numpad4))

        draft.reset()
        XCTAssertFalse(draft.canSubmit)
        XCTAssertEqual(draft.label, "")
        XCTAssertEqual(draft.path, "")

        var prefs = DeckPreferences(projects: [])
        prefs.notifications = true
        let snapshot = DeckPermissionSnapshot(accessibility: .granted, notifications: .denied)
        let evaluated = DeckPermissionRequirement.evaluate(
            snapshot: snapshot,
            preferences: prefs,
            t3DetectedAvailable: false
        )
        let ordered = SettingsPermissionsOrdering.prioritized(evaluated)
        XCTAssertEqual(ordered.first?.kind, .notifications)
        XCTAssertTrue(ordered.first?.needsAttention == true)
        XCTAssertFalse(SettingsPermissionsOrdering.defaultTroubleshootingExpanded(
            missingPermissionCount: 0,
            signingIsStable: true,
            highlightedEntryID: nil
        ))
        XCTAssertTrue(SettingsPermissionsOrdering.defaultTroubleshootingExpanded(
            missingPermissionCount: 0,
            signingIsStable: true,
            highlightedEntryID: "perm-tcc-reset"
        ))
    }

    // MARK: - Appearance Storage Key & Lightbar Geometry (from Wave3UIViewsTests)

    func testDeckAppearanceStorageKeyAndCycleConsistency() {
        XCTAssertEqual(DeckAppearance.storageKey, "agentdeck.appearance")
        XCTAssertEqual(DeckAppearance.system.next, .dark)
        XCTAssertEqual(DeckAppearance.dark.next, .light)
        XCTAssertEqual(DeckAppearance.light.next, .system)
        XCTAssertNil(DeckAppearance.system.colorScheme)
        XCTAssertEqual(DeckAppearance.light.colorScheme, .light)
        XCTAssertEqual(DeckAppearance.dark.colorScheme, .dark)

        let suiteName = "agentdeck.wave3.appearance.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Failed to create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        for mode in DeckAppearance.allCases {
            defaults.set(mode.rawValue, forKey: DeckAppearance.storageKey)
            let readBack = defaults.string(forKey: DeckAppearance.storageKey)
            XCTAssertEqual(readBack.flatMap(DeckAppearance.init(rawValue:)), mode)
        }
    }

    func testMade90LightbarRowGeometryMappingAndRGBAPixels() throws {
        XCTAssertEqual(Made90LightbarRowGeometry.columns, 68)
        XCTAssertEqual(Made90LightbarRowGeometry.rows, 3)
        XCTAssertEqual(Made90LightbarRowGeometry.row0Count, 68)
        XCTAssertEqual(Made90LightbarRowGeometry.row1Count, 65)
        XCTAssertEqual(Made90LightbarRowGeometry.row2Count, 68)
        XCTAssertEqual(Made90LightbarRowGeometry.totalLEDs, Made90Geometry.ambientLampCount)

        XCTAssertNil(Made90LightbarRowGeometry.source(row: -1, column: 0))
        XCTAssertNil(Made90LightbarRowGeometry.source(row: 3, column: 0))
        XCTAssertNil(Made90LightbarRowGeometry.source(row: 0, column: -1))
        XCTAssertNil(Made90LightbarRowGeometry.source(row: 0, column: 68))

        XCTAssertEqual(Made90LightbarRowGeometry.source(row: 0, column: 0), .led(0))
        XCTAssertEqual(Made90LightbarRowGeometry.source(row: 0, column: 67), .led(67))

        XCTAssertEqual(Made90LightbarRowGeometry.source(row: 1, column: 0), .led(68))
        XCTAssertEqual(Made90LightbarRowGeometry.source(row: 1, column: 1), .bridged(leftLED: 68, rightLED: 69, fraction: 0.25))
        XCTAssertEqual(Made90LightbarRowGeometry.source(row: 1, column: 2), .bridged(leftLED: 68, rightLED: 69, fraction: 0.50))
        XCTAssertEqual(Made90LightbarRowGeometry.source(row: 1, column: 3), .bridged(leftLED: 68, rightLED: 69, fraction: 0.75))
        XCTAssertEqual(Made90LightbarRowGeometry.source(row: 1, column: 4), .led(69))
        XCTAssertEqual(Made90LightbarRowGeometry.source(row: 1, column: 67), .led(132))

        XCTAssertEqual(Made90LightbarRowGeometry.source(row: 2, column: 0), .led(133))
        XCTAssertEqual(Made90LightbarRowGeometry.source(row: 2, column: 67), .led(200))

        XCTAssertNil(Made90LightbarRowGeometry.makeRGBAPixels(from: []))
        XCTAssertNil(Made90LightbarRowGeometry.makeRGBAPixels(from: Array(repeating: 0, count: 600)))

        var rgb = Array(repeating: UInt8(0), count: Made90LightbarRowGeometry.totalLEDs * 3)
        rgb[0] = 10; rgb[1] = 20; rgb[2] = 30
        rgb[68 * 3] = 0; rgb[68 * 3 + 1] = 100; rgb[68 * 3 + 2] = 200
        rgb[69 * 3] = 200; rgb[69 * 3 + 1] = 200; rgb[69 * 3 + 2] = 0
        rgb[132 * 3] = 42; rgb[132 * 3 + 1] = 84; rgb[132 * 3 + 2] = 126
        rgb[200 * 3] = 255; rgb[200 * 3 + 1] = 128; rgb[200 * 3 + 2] = 64

        let pixels = try XCTUnwrap(Made90LightbarRowGeometry.makeRGBAPixels(from: rgb))
        XCTAssertEqual(pixels.count, 68 * 3 * 4)

        func rgba(row: Int, col: Int) -> [UInt8] {
            let offset = (row * 68 + col) * 4
            return [pixels[offset], pixels[offset + 1], pixels[offset + 2], pixels[offset + 3]]
        }

        XCTAssertEqual(rgba(row: 0, col: 0), [10, 20, 30, 255])
        XCTAssertEqual(rgba(row: 1, col: 0), [0, 100, 200, 255])
        XCTAssertEqual(rgba(row: 1, col: 1), [50, 125, 150, 255])
        XCTAssertEqual(rgba(row: 1, col: 2), [100, 150, 100, 255])
        XCTAssertEqual(rgba(row: 1, col: 3), [150, 175, 50, 255])
        XCTAssertEqual(rgba(row: 1, col: 4), [200, 200, 0, 255])
        XCTAssertEqual(rgba(row: 1, col: 67), [42, 84, 126, 255])
        XCTAssertEqual(rgba(row: 2, col: 67), [255, 128, 64, 255])
    }
}
