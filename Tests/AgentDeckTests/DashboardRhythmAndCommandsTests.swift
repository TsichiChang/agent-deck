@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import SwiftUI
import XCTest

@MainActor
final class DashboardRhythmAndCommandsTests: XCTestCase {
    private let baseTimestamp = "2026-12-29T08:00:00.000Z"

    // MARK: - Slice 1: Uniform 4-Char Chinese Default Commands & Legacy Compatibility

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
            XCTAssertEqual(
                command.title.count,
                4,
                "Default Host Action title '\(command.title)' must be 4 Chinese characters"
            )
            XCTAssertTrue(
                command.title.unicodeScalars.allSatisfy { scalar in
                    (0x4E00...0x9FFF).contains(scalar.value)
                },
                "Default Host Action title '\(command.title)' must consist strictly of Chinese characters"
            )

            let trimmedPrompt = command.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertFalse(trimmedPrompt.isEmpty, "Default prompt for '\(command.title)' must not be empty")
            XCTAssertTrue(
                trimmedPrompt.unicodeScalars.allSatisfy(\.isASCII),
                "Default prompt for '\(command.title)' must remain concise editable English"
            )
        }
    }

    func testCustomCommandsDecodeUntouchedAndResetCommandsRestoresFourCharChineseDefaults() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentdeck-t21-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Legacy saved preferences JSON containing old "Code Review" + user custom commands must decode untouched.
        let legacyIDs = (0..<7).map { _ in UUID() }
        let legacyCommands: [[String: String]] = [
            ["id": legacyIDs[0].uuidString, "title": "Code Review", "prompt": "My custom review checklist."],
            ["id": legacyIDs[1].uuidString, "title": "发布自检", "prompt": "Check release notes and tags."],
            ["id": legacyIDs[2].uuidString, "title": "Explain Diff", "prompt": "Explain staged git diff."],
            ["id": legacyIDs[3].uuidString, "title": "总结进度", "prompt": "Custom summary prompt."],
            ["id": legacyIDs[4].uuidString, "title": "检查差异", "prompt": "Custom diff prompt."],
            ["id": legacyIDs[5].uuidString, "title": "诊断问题", "prompt": "Custom debug prompt."],
            ["id": legacyIDs[6].uuidString, "title": "整理计划", "prompt": "Custom plan prompt."]
        ]
        let payload: [String: Any] = ["commands": legacyCommands]
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])
        let prefURL = dir.appendingPathComponent("preferences.json")
        try jsonData.write(to: prefURL)

        let prefStore = PreferenceStore(url: prefURL, writeMode: .synchronous)
        let loaded = prefStore.load(defaultProject: nil)
        XCTAssertNil(loaded.warning)
        XCTAssertEqual(loaded.value.commands.count, 7)
        XCTAssertEqual(loaded.value.commands[0].id, legacyIDs[0])
        XCTAssertEqual(loaded.value.commands[0].title, "Code Review")
        XCTAssertEqual(loaded.value.commands[0].prompt, "My custom review checklist.")
        XCTAssertEqual(loaded.value.commands[1].title, "发布自检")
        XCTAssertEqual(loaded.value.commands[2].title, "Explain Diff")

        // 2. Partial legacy commands array preserves user entries and backfills remaining slots with updated 4-char defaults.
        let partialID = UUID()
        let partialPayload: [String: Any] = [
            "commands": [
                ["id": partialID.uuidString, "title": "我的命令", "prompt": "Run custom check."]
            ]
        ]
        let partialURL = dir.appendingPathComponent("partial-preferences.json")
        try JSONSerialization.data(withJSONObject: partialPayload).write(to: partialURL)
        let partialLoaded = PreferenceStore(url: partialURL, writeMode: .synchronous).load(defaultProject: nil)
        XCTAssertEqual(partialLoaded.value.commands.count, 7)
        XCTAssertEqual(partialLoaded.value.commands[0].id, partialID)
        XCTAssertEqual(partialLoaded.value.commands[0].title, "我的命令")
        XCTAssertEqual(partialLoaded.value.commands[1].title, "运行测试")

        // 3. Prompts & titles remain freely editable, and resetCommands restores all 7 4-char Chinese defaults.
        var prefs = loaded.value
        let editableID = prefs.commands[0].id
        prefs = try prefStore.apply(.commandTitle(editableID, "代码体检"), to: prefs)
        prefs = try prefStore.apply(.commandPrompt(editableID, "Audit changed Swift files for concurrency issues."), to: prefs)
        XCTAssertEqual(prefs.commands[0].title, "代码体检")
        XCTAssertEqual(prefs.commands[0].prompt, "Audit changed Swift files for concurrency issues.")

        prefs = try prefStore.apply(.resetCommands, to: prefs)
        XCTAssertEqual(
            prefs.commands.map(\.title),
            ["代码审查", "运行测试", "解释代码", "总结进度", "检查差异", "诊断问题", "整理计划"]
        )
        XCTAssertTrue(prefs.commands[0].prompt.contains("Review the current changes"))
    }

    // MARK: - Slice 2: Compact Collapsible Host Action Deck & T3 / Non-T3 Layout Stability

    private struct StaticHostResolver: SessionHostResolving {
        let map: [String: DeckHost]

        func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
            var resolved: [String: DeckHost] = [:]
            for session in snapshot.sessions {
                resolved[session.sessionId] = map[session.sessionId]
                    ?? .statusOnly(kind: .terminalApp, terminalName: "Terminal", bundleId: "com.apple.Terminal")
            }
            return ResolvedSnapshotHosts(hostsBySessionID: resolved)
        }
    }

    private func makeStore(
        t3Available: Bool = true,
        hosts: [String: DeckHost] = [:],
        projects: [DeckProject] = []
    ) -> DeckStore {
        DeckStore(
            t3Host: .noop(availability: t3Available ? .available() : .unavailable),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: projects)),
            defaultProject: nil,
            hostResolver: StaticHostResolver(map: hosts),
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore()
        )
    }

    func testSessionCardBottomStripShowsCustomColorsEvenForIdleUnknownAndBrightStates() throws {
        for state in [DeckState.idle, .stale, .working] {
            let session = DeckSession(sessionId: "claude:color", harness: .claude, state: state, title: "Test", cwd: "/tmp")
            let snapshot = DeckSurfaceSnapshot(
                sessions: [session], attentionQueue: [],
                lighting: AmbientLightingConfig(syncKeyColors: false),
                colorOverrides: [state.rawValue: "FFFF00"]
            )
            let card = SessionDeckCard(
                item: snapshot.projectedItem(for: session), selected: false, onSelect: {}, onOpenHost: {}
            )
            let host = OffscreenViewHost(rootView: card, size: NSSize(width: 280, height: 154), appearance: .aqua)
            defer { host.teardown() }
            let pixels = try XCTUnwrap(NSBitmapImageRep(data: host.renderSnapshotData()))
            let bottom = (pixels.pixelsHigh * 3 / 4)..<pixels.pixelsHigh
            XCTAssertTrue(bottom.contains { y in
                guard let pixel = pixels.colorAt(x: pixels.pixelsWide / 2, y: y)?.usingColorSpace(.sRGB) else { return false }
                return pixel.redComponent > 0.8 && pixel.greenComponent > 0.8 && pixel.blueComponent < 0.4
            }, "The \(state.title) card should display the selected yellow along its bottom edge")
        }
    }

    func testHostActionDeckPresentationModeEnforcesCollapseDefaultAndADR0002Boundaries() {
        let t3Session = DeckSession(
            sessionId: "claude:t3-1",
            harness: .claude,
            state: .working,
            title: "T3 活跃任务",
            cwd: "/tmp/repo",
            host: .t3(T3ThreadIdentity(threadId: "thr-1", workspaceRoot: "/tmp/repo"))
        )
        let vscodeSession = DeckSession(
            sessionId: "codex:vscode-1",
            harness: .codex,
            state: .working,
            title: "VS Code 任务",
            cwd: "/tmp/repo",
            host: .vscode(workspacePath: "/tmp/repo")
        )
        let terminalSession = DeckSession(
            sessionId: "pi:901:term-1",
            harness: .pi,
            state: .idle,
            title: "Terminal 只读任务",
            cwd: "/tmp/repo",
            host: .statusOnly(kind: .terminalApp, terminalName: "Terminal", bundleId: "com.apple.Terminal")
        )

        // Default UI state starts collapsed so 1-3 active sessions remain visually dominant.
        let ui = DeckViewState()
        XCTAssertFalse(ui.isHostActionDeckExpanded)

        // When T3 integration is globally disabled, the dock is hidden entirely.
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

        // T3 session selected -> defaults to compact collapsed bar, expands only on user request.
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

        // Non-T3 jumpable & status-only sessions NEVER expose Host Action pads even when expanded (ADR-0002),
        // and accurately distinguish jumpable hosts from status-only hosts in the read-only strip.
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

    func testHostActionDeckCollapsesByDefaultExpandsOnToggleAndKeepsStageStableAcrossT3AndNonT3Switching() throws {
        let project = DeckProject(path: "/Users/dev/agent-deck")
        let store = makeStore(
            t3Available: true,
            hosts: [
                "claude:t3-1": .t3(T3ThreadIdentity(threadId: "t3-thr-1", workspaceRoot: project.path)),
                "codex:vscode-1": .vscode(workspacePath: project.path),
                "pi:901:term-1": .statusOnly(kind: .terminalApp, terminalName: "Terminal", bundleId: "com.apple.Terminal")
            ],
            projects: [project]
        )

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: baseTimestamp,
            sessions: [
                TestSupport.aggregate(id: "claude:t3-1", harness: .claude, state: .waitingInput, reason: "approval", cwd: project.path, title: "T3 核心开发会话", updatedAt: baseTimestamp),
                TestSupport.aggregate(id: "codex:vscode-1", harness: .codex, state: .working, reason: "running", cwd: project.path, title: "VS Code 辅助会话", updatedAt: baseTimestamp),
                TestSupport.aggregate(id: "pi:901:term-1", harness: .pi, state: .idle, reason: "idle", cwd: project.path, title: "Terminal 只读会话", updatedAt: baseTimestamp)
            ]
        ))
        store.selectSession("claude:t3-1", acknowledge: false)

        let ui = DeckViewState()
        let probe = DashboardLayoutMetricsProbe()
        var editCommandsClicks = 0
        let host = OffscreenViewHost(
            rootView: DashboardView(
                store: store,
                ui: ui,
                editCommands: { editCommandsClicks += 1 }
            )
            .onPreferenceChange(DashboardLayoutMetricsKey.self) { metrics in
                probe.latest = metrics
            },
            size: NSSize(width: 1040, height: 660),
            appearance: .aqua
        )
        defer { host.teardown() }

        // 1. Collapsed by default with 3 active sessions: compact bar only, ZERO 7-8 fixed cards dominating.
        XCTAssertFalse(ui.isHostActionDeckExpanded)
        let collapsedT3Stage = probe.latest.sessionStageFrame
        let collapsedT3Deck = probe.latest.hostActionDeckFrame
        XCTAssertGreaterThan(collapsedT3Stage.height, 140)
        XCTAssertLessThanOrEqual(
            collapsedT3Deck.height,
            52,
            "Collapsed Host Action bar must remain compact (measured \(collapsedT3Deck.height)pt)"
        )
        XCTAssertLessThan(
            collapsedT3Deck.height,
            collapsedT3Stage.height * 0.45,
            "Collapsed Host Action bar must not visually overpower 1-3 active session cards"
        )
        XCTAssertTrue(
            host.findControls(role: .button, labelContains: "快捷命令 C").isEmpty,
            "Collapsed deck must not render C1-C7 action cards"
        )
        let expandBtn = try XCTUnwrap(
            host.findControl(exactLabel: HostActionDeckView.expandToggleLabel, role: .button)
        )
        XCTAssertGreaterThanOrEqual(expandBtn.bounds.height, DeckHitTarget.minimumSize)

        // 2. Switch selection T3 -> non-T3 (VS Code) -> non-T3 (Terminal) -> T3 while collapsed:
        //    session stage minY/height AND bottom dock height remain rock-solid (zero vertical jump).
        for readOnlyID in ["codex:vscode-1", "pi:901:term-1"] {
            store.selectSession(readOnlyID, acknowledge: false)
            host.pumpLayout()

            XCTAssertEqual(probe.latest.sessionStageFrame.minY, collapsedT3Stage.minY, accuracy: 0.5)
            XCTAssertEqual(probe.latest.sessionStageFrame.height, collapsedT3Stage.height, accuracy: 0.5)
            XCTAssertEqual(probe.latest.hostActionDeckFrame.height, collapsedT3Deck.height, accuracy: 0.5)
            XCTAssertNil(
                host.findControl(exactLabel: HostActionDeckView.expandToggleLabel, role: .button),
                "Read-only Host selection must NOT expose write-action expand toggle (ADR-0002)"
            )
            XCTAssertTrue(
                host.findControls(role: .button, labelContains: "快捷命令 C").isEmpty,
                "Read-only Host selection must NOT expose Host Action pads (ADR-0002)"
            )
        }

        // Switch back to T3 session -> stage stays fixed and expand toggle returns.
        store.selectSession("claude:t3-1", acknowledge: false)
        host.pumpLayout()
        XCTAssertEqual(probe.latest.sessionStageFrame.minY, collapsedT3Stage.minY, accuracy: 0.5)
        XCTAssertEqual(probe.latest.sessionStageFrame.height, collapsedT3Stage.height, accuracy: 0.5)

        // 3. Click expand toggle -> reveals compact 7 command pads (with updated 4-char Chinese titles).
        let expandBtnAgain = try XCTUnwrap(
            host.findControl(exactLabel: HostActionDeckView.expandToggleLabel, role: .button)
        )
        XCTAssertTrue(expandBtnAgain.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertTrue(ui.isHostActionDeckExpanded)

        let expandedDeck = probe.latest.hostActionDeckFrame
        XCTAssertGreaterThan(expandedDeck.height, collapsedT3Deck.height + 60)
        XCTAssertEqual(
            probe.latest.sessionStageFrame.minY,
            collapsedT3Stage.minY,
            accuracy: 0.5,
            "Expanding the bottom dock must not shift the top active session stage"
        )
        let firstPad = try XCTUnwrap(
            host.findControl(exactLabel: "快捷命令 C1：代码审查", role: .button),
            "Expanded deck must expose C1 with updated 4-char Chinese title 代码审查"
        )
        XCTAssertTrue(firstPad.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertNotNil(store.commandGateSlice.intent, "Pressing C1 pad must stage a CommandGate confirmation intent")
        store.cancelIntent()
        host.pumpLayout()

        // 4. Even while expanded, switching from T3 to non-T3 hides all write pads (ADR-0002)
        //    AND keeps the active session stage anchored at the exact same vertical position!
        store.selectSession("codex:vscode-1", acknowledge: false)
        host.pumpLayout()
        XCTAssertEqual(
            probe.latest.sessionStageFrame.minY,
            collapsedT3Stage.minY,
            accuracy: 0.5,
            "Switching T3 -> non-T3 while expanded must not vertically jump the session stage"
        )
        XCTAssertEqual(probe.latest.sessionStageFrame.height, collapsedT3Stage.height, accuracy: 0.5)
        XCTAssertTrue(
            host.findControls(role: .button, labelContains: "快捷命令 C").isEmpty,
            "Non-T3 selection must strictly hide Host Action pads even when deck was expanded"
        )

        // Switch back to T3 and collapse cleanly.
        store.selectSession("claude:t3-1", acknowledge: false)
        host.pumpLayout()
        let collapseBtn = try XCTUnwrap(
            host.findControl(exactLabel: HostActionDeckView.collapseToggleLabel, role: .button)
        )
        XCTAssertTrue(collapseBtn.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertFalse(ui.isHostActionDeckExpanded)
        XCTAssertTrue(host.findControls(role: .button, labelContains: "快捷命令 C").isEmpty)

        // Clicking collapsed-bar edit button routes to Commands tab callback.
        let editBtn = try XCTUnwrap(
            host.findControl(exactLabel: HostActionDeckView.editCommandsLabel, role: .button)
        )
        XCTAssertTrue(editBtn.accessibilityPerformPress())
        XCTAssertEqual(editCommandsClicks, 1)
    }

    // MARK: - Slice 3: Default Window Size (1040×660), Bottom-Pinned Inspector Footer & Primary Button Hierarchy

    func testWindowDefaultSizeAndInspectorPrimaryActionHierarchy() {
        XCTAssertEqual(DeckWindowLayout.defaultContentSize, NSSize(width: 1040, height: 660))
        XCTAssertEqual(DeckWindowLayout.minimumContentSize.width, 900)
        XCTAssertLessThanOrEqual(DeckWindowLayout.minimumContentSize.height, 640)

        let t3Session = DeckSession(
            sessionId: "claude:t3-1",
            harness: .claude,
            state: .working,
            title: "T3 会话",
            cwd: "/tmp/repo",
            host: .t3(T3ThreadIdentity(threadId: "thr-1", workspaceRoot: "/tmp/repo"))
        )
        let vscodeSession = DeckSession(
            sessionId: "codex:vscode-1",
            harness: .codex,
            state: .working,
            title: "VS Code 会话",
            cwd: "/tmp/repo",
            host: .vscode(workspacePath: "/tmp/repo")
        )
        let terminalSession = DeckSession(
            sessionId: "pi:901:term-1",
            harness: .pi,
            state: .idle,
            title: "Terminal 会话",
            cwd: "/tmp/repo",
            host: .statusOnly(kind: .terminalApp, terminalName: "Terminal", bundleId: "com.apple.Terminal")
        )

        // Single primary button hierarchy across every inspector state:
        // 1. T3 session with empty prompt -> Open in Host is the sole primary CTA.
        XCTAssertEqual(
            SessionInspectorPrimaryAction.resolve(
                newMode: false,
                canCreateNewT3Session: true,
                selectedSession: t3Session,
                canUseQuickCommandsOnSelectedSession: true,
                prompt: ""
            ),
            .openInHost
        )
        // 2. T3 session with non-empty prompt -> Send Prompt becomes sole primary CTA (Open demotes to secondary).
        XCTAssertEqual(
            SessionInspectorPrimaryAction.resolve(
                newMode: false,
                canCreateNewT3Session: true,
                selectedSession: t3Session,
                canUseQuickCommandsOnSelectedSession: true,
                prompt: "Run unit tests"
            ),
            .sendPrompt
        )
        // 3. New session mode -> Create Session is the sole primary CTA.
        XCTAssertEqual(
            SessionInspectorPrimaryAction.resolve(
                newMode: true,
                canCreateNewT3Session: true,
                selectedSession: t3Session,
                canUseQuickCommandsOnSelectedSession: true,
                prompt: ""
            ),
            .createSession
        )
        // 4. Jumpable non-T3 session -> Open in Host is primary CTA (even if draft text lingers in state).
        XCTAssertEqual(
            SessionInspectorPrimaryAction.resolve(
                newMode: false,
                canCreateNewT3Session: true,
                selectedSession: vscodeSession,
                canUseQuickCommandsOnSelectedSession: false,
                prompt: "Leftover text"
            ),
            .openInHost
        )
        // 5. Status-only session -> no prominent primary button.
        XCTAssertEqual(
            SessionInspectorPrimaryAction.resolve(
                newMode: false,
                canCreateNewT3Session: true,
                selectedSession: terminalSession,
                canUseQuickCommandsOnSelectedSession: false,
                prompt: ""
            ),
            .none
        )
    }

    func testInspectorFooterPinsSolidlyToBottomAcrossDefaultCompactAndMinimumWindowSizes() throws {
        let project = DeckProject(path: "/Users/dev/agent-deck")
        let store = makeStore(
            t3Available: true,
            hosts: [
                "claude:t3-1": .t3(T3ThreadIdentity(threadId: "t3-thr-1", workspaceRoot: project.path)),
                "codex:vscode-1": .vscode(workspacePath: project.path),
                "pi:901:term-1": .statusOnly(kind: .terminalApp, terminalName: "Terminal", bundleId: "com.apple.Terminal")
            ],
            projects: [project]
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: baseTimestamp,
            sessions: [
                TestSupport.aggregate(id: "claude:t3-1", harness: .claude, state: .error, reason: "tool_failed", cwd: project.path, title: "T3 异常排查", updatedAt: baseTimestamp),
                TestSupport.aggregate(id: "codex:vscode-1", harness: .codex, state: .working, reason: "running", cwd: project.path, title: "VS Code 开发", updatedAt: baseTimestamp),
                TestSupport.aggregate(id: "pi:901:term-1", harness: .pi, state: .idle, reason: "idle", cwd: project.path, title: "Terminal 观测", updatedAt: baseTimestamp)
            ]
        ))

        let windowSizes = [
            DeckWindowLayout.defaultContentSize,   // 1040×660 (new default)
            NSSize(width: 1040, height: 740),      // legacy tall default compatibility
            NSSize(width: 900, height: 660),       // narrow width at default height
            DeckWindowLayout.minimumContentSize    // 900×620 minimum window size
        ]

        for windowSize in windowSizes {
            let ui = DeckViewState()
            let probe = DashboardLayoutMetricsProbe()
            let host = OffscreenViewHost(
                rootView: DashboardView(store: store, ui: ui, editCommands: {})
                    .onPreferenceChange(DashboardLayoutMetricsKey.self) { metrics in
                        probe.latest = metrics
                    },
                size: windowSize,
                appearance: .aqua
            )
            defer { host.teardown() }

            // Check T3 session (Open + Acknowledge + Composer pinned to bottom),
            // non-T3 jumpable session (Open pinned to bottom),
            // status-only session (Read-only footer pinned to bottom),
            // and new-session mode (Create composer pinned to bottom).
            let scenarios: [(label: String, apply: () -> Void)] = [
                ("T3 session", { ui.newMode = false; store.selectSession("claude:t3-1", acknowledge: false) }),
                ("VS Code session", { ui.newMode = false; store.selectSession("codex:vscode-1", acknowledge: false) }),
                ("Terminal status-only", { ui.newMode = false; store.selectSession("pi:901:term-1", acknowledge: false) }),
                ("New T3 session mode", { ui.newMode = true })
            ]

            for scenario in scenarios {
                scenario.apply()
                host.pumpLayout()

                let bounds = probe.latest.dashboardBounds
                let footer = probe.latest.inspectorFooterFrame
                let deck = probe.latest.hostActionDeckFrame
                let stage = probe.latest.sessionStageFrame

                XCTAssertGreaterThan(bounds.height, 0)
                XCTAssertGreaterThan(
                    footer.height,
                    30,
                    "Inspector pinned footer must have non-zero height for \(scenario.label) at \(Int(windowSize.width))×\(Int(windowSize.height))"
                )
                XCTAssertEqual(
                    footer.maxY,
                    bounds.maxY,
                    accuracy: 2.0,
                    "Inspector footer must pin flush to the bottom edge for \(scenario.label) at \(Int(windowSize.width))×\(Int(windowSize.height)) (footer.maxY=\(footer.maxY), bounds.maxY=\(bounds.maxY))"
                )
                XCTAssertGreaterThan(
                    footer.minY,
                    bounds.minY + 120,
                    "Inspector footer must leave room for scrollable details above for \(scenario.label) at \(Int(windowSize.width))×\(Int(windowSize.height))"
                )
                XCTAssertEqual(
                    deck.maxY,
                    bounds.maxY,
                    accuracy: 2.0,
                    "Left collapsible Host Action dock must pin flush to bottom edge at \(Int(windowSize.width))×\(Int(windowSize.height))"
                )
                XCTAssertLessThan(
                    stage.maxY,
                    deck.minY + 1.0,
                    "Active session stage must sit cleanly above the bottom dock without overlapping at \(Int(windowSize.width))×\(Int(windowSize.height))"
                )
            }
        }
    }

    // MARK: - Slice 4: CommandsView Lightweight "预览发送" Trigger, Tooltip & Focus Highlight

    func testCommandPreviewSendTriggerVisualDemotionAndTooltipCopy() {
        XCTAssertEqual(CommandsView.previewSendTitle, "预览发送")
        XCTAssertEqual(CommandsView.previewSendTooltip(canDraft: true), "预览发给当前会话的指令")
        XCTAssertEqual(CommandsView.previewSendTooltip(canDraft: false), "先在控制台选择可发送指令的 T3 会话")
        XCTAssertEqual(
            CommandsView.previewSendAccessibilityLabel(index: 0, title: "代码审查"),
            "预览发送 C1：代码审查"
        )

        // Disabled state never highlights on hover or focus.
        XCTAssertEqual(
            CommandPreviewTriggerVisualState.resolve(canDraft: false, isHovered: false, isFocused: false),
            .disabled
        )
        XCTAssertEqual(
            CommandPreviewTriggerVisualState.resolve(canDraft: false, isHovered: true, isFocused: true),
            .disabled
        )
        // Enabled resting state is quiet (low visual noise across 7 parallel cards).
        XCTAssertEqual(
            CommandPreviewTriggerVisualState.resolve(canDraft: true, isHovered: false, isFocused: false),
            .quiet
        )
        // Hover OR keyboard focus cleanly elevates the trigger to highlighted state.
        XCTAssertEqual(
            CommandPreviewTriggerVisualState.resolve(canDraft: true, isHovered: true, isFocused: false),
            .highlighted
        )
        XCTAssertEqual(
            CommandPreviewTriggerVisualState.resolve(canDraft: true, isHovered: false, isFocused: true),
            .highlighted
        )
    }

    func testCommandsViewRendersSevenLightweightPreviewSendTriggersWithTooltipFocusAndDraftAction() throws {
        let project = DeckProject(path: "/Users/dev/agent-deck")
        let store = makeStore(
            t3Available: true,
            hosts: [
                "claude:t3-1": .t3(T3ThreadIdentity(threadId: "t3-thr-1", workspaceRoot: project.path)),
                "codex:vscode-1": .vscode(workspacePath: project.path)
            ],
            projects: [project]
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: baseTimestamp,
            sessions: [
                TestSupport.aggregate(id: "claude:t3-1", harness: .claude, state: .waitingInput, reason: "approval", cwd: project.path, title: "T3 目标会话", updatedAt: baseTimestamp),
                TestSupport.aggregate(id: "codex:vscode-1", harness: .codex, state: .working, reason: "running", cwd: project.path, title: "VS Code 只读会话", updatedAt: baseTimestamp)
            ]
        ))

        // 1. When a non-T3 session is selected, all 7 triggers expose "预览发送" disabled with guidance tooltip.
        store.selectSession("codex:vscode-1", acknowledge: false)
        let host = OffscreenViewHost(
            rootView: CommandsView(store: store),
            size: DeckWindowLayout.defaultContentSize,
            appearance: .aqua
        )
        defer { host.teardown() }

        XCTAssertTrue(
            host.findControls(role: .button, labelContains: "预览草稿").isEmpty,
            "Legacy '预览草稿' label must no longer appear in CommandsView"
        )
        let disabledTriggers = host.findControls(role: .button, labelContains: "预览发送")
        XCTAssertEqual(disabledTriggers.count, 7)
        for trigger in disabledTriggers {
            XCTAssertFalse(trigger.isEnabled)
            XCTAssertEqual(trigger.toolTip, "先在控制台选择可发送指令的 T3 会话")
            XCTAssertGreaterThanOrEqual(trigger.bounds.height, DeckHitTarget.minimumSize)
        }

        // 2. When a writable T3 session is selected, all 7 triggers enable, accept keyboard focus,
        //    expose the enabled tooltip, and stage a CommandGate intent on press.
        store.selectSession("claude:t3-1", acknowledge: false)
        host.pumpLayout()

        let firstTrigger = try XCTUnwrap(
            host.findControl(exactLabel: "预览发送 C1：代码审查", role: .button)
        )
        XCTAssertTrue(firstTrigger.isEnabled)
        XCTAssertEqual(firstTrigger.toolTip, "预览发给当前会话的指令")
        XCTAssertGreaterThanOrEqual(firstTrigger.bounds.height, DeckHitTarget.minimumSize)

        // Keyboard focus elevates the lightweight trigger cleanly via AppKit firstResponder.
        XCTAssertTrue(host.makeFirstResponder(firstTrigger))
        host.pumpLayout()
        XCTAssertTrue(host.firstResponder === firstTrigger)

        // Activating C1 trigger drafts the "代码审查" command for confirmation.
        XCTAssertTrue(firstTrigger.accessibilityPerformPress())
        host.pumpLayout()
        let intent = try XCTUnwrap(store.commandGateSlice.intent)
        XCTAssertTrue(intent.prompt.contains("Review the current changes"))
        store.cancelIntent()
    }
}

@MainActor
private final class DashboardLayoutMetricsProbe {
    var latest = DashboardLayoutMetrics()
}

