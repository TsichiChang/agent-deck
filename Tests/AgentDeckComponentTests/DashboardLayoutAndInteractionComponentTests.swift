@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import SwiftUI
import XCTest

@MainActor
private final class InspectorMetadataProbe {
    var latest: SessionInspectorSourceMetadata?
}

@MainActor
private final class HarnessPillFrameProbe {
    var frames: [String: CGRect] = [:]
}

@MainActor
private final class DashboardLayoutMetricsProbe {
    var latest = DashboardLayoutMetrics()
}

@MainActor
final class DashboardLayoutAndInteractionComponentTests: XCTestCase {
    private let baseTimestamp = "2026-12-21T07:00:00.000Z"

    private func makeStore(
        t3Available: Bool = true,
        hosts: [String: DeckHost] = [:],
        router: any HostRouting = NoopHostRouter(),
        readStateStore: InMemorySessionReadStateStore = InMemorySessionReadStateStore(),
        projects: [DeckProject] = []
    ) -> DeckStore {
        DeckStore(
            t3Host: .noop(availability: t3Available ? .available() : .unavailable),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: projects)),
            defaultProject: nil,
            hostResolver: StaticHostResolver(map: hosts),
            hostRouter: router,
            readStateStore: readStateStore
        )
    }

    // MARK: - Dashboard Consistency & Interaction (from DashboardConsistencyAndLayoutTests, 8 tests)

    func testDashboardAndQuickSwitcherDistinguishCancellationFromUnknownAfterLosingMonitoring() throws {
        let store = makeStore()
        func row(_ id: String, _ title: String, _ state: DeckState, _ reason: String) -> MonitorSessionAggregate {
            DashboardHostTestHelpers.aggregate(id: id, harness: TestHarnessFixtures.codex, state: state, reason: reason, cwd: "/tmp/app", title: title)
        }
        store.ingestSnapshot(.init(capturedAt: baseTimestamp, sessions: [
            row("codex:build", "编译", .idle, "user_interrupted"),
            row("codex:ship", "发布", .working, "running")
        ]))
        store.ingestSnapshot(.init(capturedAt: "2026-12-21T07:01:00Z", sessions: [
            row("codex:build", "编译", .stale, "process_lost"),
            row("codex:ship", "发布", .stale, "process_lost")
        ]))
        let switcher = QuickSwitcherModel(store: store)
        let panel = OffscreenViewHost(
            rootView: QuickSwitcherView(model: switcher, visibility: DeckWindowVisibility(isVisible: true), onActivateItem: { _ in }, onClose: {}),
            size: NSSize(width: QuickSwitcherModel.panelWidth, height: switcher.preferredPanelHeight)
        )
        defer { panel.teardown() }
        for (title, expected) in [("编译", "已取消"), ("发布", "状态未知")] {
            let item = try XCTUnwrap(store.dashboardSurface.items.first { $0.session.title == title })
            let card = OffscreenViewHost(
                rootView: SessionDeckCard(item: item, selected: false, onSelect: {}, onOpenHost: {}),
                size: NSSize(width: 320, height: 160)
            )
            defer { card.teardown() }
            let cardLabel = try XCTUnwrap(card.findControls(role: .button, labelContains: title).first?.accessibilityLabel())
            XCTAssertTrue(cardLabel.contains(expected), cardLabel)
            XCTAssertNil(SessionInspectorPanel.explicitAcknowledgeTitle(for: item.session))
            let rowLabel = try XCTUnwrap(panel.findAccessibilityElements(role: .button, labelContains: title).first?.accessibilityLabel())
            XCTAssertTrue(rowLabel.contains(expected), rowLabel)
            XCTAssertTrue(rowLabel.contains("仅查看"), rowLabel)
        }
        switcher.query = "已取消"
        XCTAssertEqual(switcher.results.map(\.id), ["codex:build"])
        switcher.query = "空闲"
        XCTAssertTrue(switcher.results.isEmpty)
    }

    func testCardSubtitleDeduplicatesHarnessNameCaseInsensitivelyAndInspectorAlwaysShowsSourceMetadata() throws {
        let claudeSameDir = DeckSession(
            sessionId: "claude:same-dir", harness: TestHarnessFixtures.claude, state: .working,
            title: "修复过滤栏折行", cwd: "/Users/dev/claude",
            host: .t3(T3ThreadIdentity(threadId: "t3-1", workspaceRoot: "/Users/dev/claude"))
        )
        let agyUpperDir = DeckSession(
            sessionId: "agy:upper-dir", harness: TestHarnessFixtures.agy, state: .working,
            title: "检查同步状态", cwd: "/Users/dev/AGY",
            host: .t3(T3ThreadIdentity(threadId: "t3-2", workspaceRoot: "/Users/dev/AGY"))
        )
        let agyDisplayNameDir = DeckSession(
            sessionId: "agy:display-dir", harness: TestHarnessFixtures.agy, state: .idle,
            title: "清理缓存", cwd: "/Users/dev/Antigravity",
            host: .t3(T3ThreadIdentity(threadId: "t3-3", workspaceRoot: "/Users/dev/Antigravity"))
        )
        let claudeDifferentDir = DeckSession(
            sessionId: "claude:other-dir", harness: TestHarnessFixtures.claude, state: .working,
            title: "补齐单元测试", cwd: "/Users/dev/claude-code",
            host: .t3(T3ThreadIdentity(threadId: "t3-4", workspaceRoot: "/Users/dev/claude-code"))
        )

        let singleHostSnapshot = DeckSurfaceSnapshot(
            sessions: [claudeSameDir, agyUpperDir, agyDisplayNameDir, claudeDifferentDir],
            attentionQueue: []
        )
        XCTAssertNil(singleHostSnapshot.projectedItem(for: claudeSameDir).subtitle)
        XCTAssertNil(singleHostSnapshot.projectedItem(for: agyUpperDir).subtitle)
        XCTAssertNil(singleHostSnapshot.projectedItem(for: agyDisplayNameDir).subtitle)
        XCTAssertEqual(singleHostSnapshot.projectedItem(for: claudeDifferentDir).subtitle, "claude-code")

        let cursorOther = DeckSession(
            sessionId: "codex:mixed", harness: TestHarnessFixtures.codex, state: .idle,
            title: "检查构建产物", cwd: "/Users/dev/CODEX",
            host: .cursor(workspacePath: "/Users/dev/CODEX")
        )
        let mixedSnapshot = DeckSurfaceSnapshot(sessions: [claudeSameDir, cursorOther], attentionQueue: [])
        XCTAssertEqual(mixedSnapshot.projectedItem(for: claudeSameDir).subtitle, "T3")
        XCTAssertEqual(mixedSnapshot.projectedItem(for: cursorOther).subtitle, "Cursor")

        let deduplicatedItem = singleHostSnapshot.projectedItem(for: claudeSameDir)
        let sourceMeta = SessionInspectorSourceMetadata(item: deduplicatedItem)
        XCTAssertEqual(sourceMeta.workspaceLabel, "claude")
        XCTAssertEqual(sourceMeta.hostLabel, "T3 Code")

        let unspecifiedSession = DeckSession(
            sessionId: "pi:unspecified", harness: TestHarnessFixtures.pi, state: .idle,
            title: "临时排查", cwd: nil,
            host: .statusOnly(kind: .iterm2, terminalName: "iTerm2", bundleId: "com.googlecode.iterm2")
        )
        let unspecifiedItem = DeckSurfaceSnapshot(sessions: [unspecifiedSession], attentionQueue: []).projectedItem(for: unspecifiedSession)
        let unspecifiedMeta = SessionInspectorSourceMetadata(item: unspecifiedItem)
        XCTAssertEqual(unspecifiedMeta.workspaceLabel, DeckProject.unspecifiedPath)
        XCTAssertEqual(unspecifiedMeta.hostLabel, "iTerm2")

        let ui = DeckViewState()
        let metadataProbe = InspectorMetadataProbe()
        let inspectorHost = OffscreenViewHost(
            rootView: SessionInspectorPanel(
                ui: ui, selectedItem: deduplicatedItem, hasVisibleItems: true,
                projectFilter: nil, allProjects: [claudeSameDir.project],
                canCreateNewT3Session: true, canUseQuickCommandsOnSelectedSession: true, isSending: false,
                onToggleFavorite: { _ in }, onOpenSelection: {}, onAcknowledge: { _ in },
                onOpenNewSessionInHost: { _ in }, onPrepareNew: { _, _ in }, onPrepareSend: { _, _ in }
            )
            .padding(16)
            .frame(width: 332)
            .onPreferenceChange(SessionInspectorRenderedMetadataKey.self) { metadata in metadataProbe.latest = metadata },
            size: NSSize(width: 332, height: 520), appearance: .aqua
        )
        defer { inspectorHost.teardown() }

        XCTAssertEqual(metadataProbe.latest, SessionInspectorSourceMetadata(item: deduplicatedItem))
        XCTAssertEqual(metadataProbe.latest?.workspaceLabel, "claude")
        XCTAssertEqual(metadataProbe.latest?.hostLabel, "T3 Code")
    }

    func testInspectorAcceptsOnlyTheCompletionShownOnItsButton() throws {
        let store = makeStore()
        let id = "codex:readonly"
        func ingest(_ state: DeckState, at time: String, turn: Int) {
            let row = DashboardHostTestHelpers.aggregate(
                id: id, harness: TestHarnessFixtures.codex, state: state,
                reason: state == .stale ? "process_lost" : "turn_completed",
                cwd: "/tmp/repo", title: "部署", updatedAt: time, turnGeneration: turn
            )
            store.ingestSnapshot(.init(capturedAt: time, sessions: [row]))
        }
        ingest(.finished, at: baseTimestamp, turn: 1)
        ingest(.stale, at: "2026-12-21T07:01:00Z", turn: 1)
        let displayed = try XCTUnwrap(store.dashboardSurface.items.first)
        XCTAssertEqual(displayed.state, .finished)
        XCTAssertFalse(displayed.session.host.supportsJump)
        let host = OffscreenViewHost(
            rootView: SessionInspectorPanel(
                ui: DeckViewState(), selectedItem: displayed, hasVisibleItems: true,
                projectFilter: nil, allProjects: [], canCreateNewT3Session: false,
                canUseQuickCommandsOnSelectedSession: false, isSending: false,
                onToggleFavorite: { _ in }, onOpenSelection: {},
                onAcknowledge: { store.acknowledgeSession($0) },
                onOpenNewSessionInHost: { _ in }, onPrepareNew: { _, _ in }, onPrepareSend: { _, _ in }
            ),
            size: NSSize(width: 332, height: 520), appearance: .aqua
        )
        defer { host.teardown() }
        let accept = try XCTUnwrap(host.findControl(exactLabel: "标为已验收", role: .button))

        ingest(.finished, at: "2026-12-21T07:02:00Z", turn: 2)
        XCTAssertTrue(accept.accessibilityPerformPress())
        XCTAssertEqual(store.attentionQueue.map(\.turnGeneration), [2])
        XCTAssertEqual(store.finishedCount, 1)
    }

    func testDashboardRetryOpensOriginalSessionAfterSelectionChanges() async throws {
        let router = RecordingHostRouter()
        let store = makeStore(hosts: [
            "claude:a": .t3(.init(threadId: "a", environmentId: "local")),
            "codex:b": .vscode(workspacePath: "/tmp/b")
        ], router: router)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [
            DashboardHostTestHelpers.aggregate(id: "claude:a", harness: TestHarnessFixtures.claude, state: .error, reason: "tool_failed", cwd: "/tmp/a", title: "A"),
            DashboardHostTestHelpers.aggregate(id: "codex:b", harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/b", title: "B")
        ]))
        router.jumpResult = { .failed(host: .t3, message: "未能打开窗口") }
        XCTAssertEqual(store.activateNextAttentionSession()?.id, "t3:a")
        await DashboardHostTestHelpers.waitUntil { store.feedbackBannerSlice.retrySessionID != nil }
        store.selectSession("codex:b", acknowledge: false)
        XCTAssertEqual(store.errorCount, 1)
        let host = OffscreenViewHost(
            rootView: DeckView(store: store, permissions: DeckPermissionsMonitor(
                initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                signingStatus: .adHoc
            )),
            size: DeckWindowLayout.minimumContentSize
        )
        defer { host.teardown() }
        router.jumpResult = nil
        let retry = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "重试", role: .button))
        XCTAssertTrue(retry.accessibilityPerformPress())
        await DashboardHostTestHelpers.waitUntil { store.errorCount == 0 }
        XCTAssertEqual(router.jumpedSessionIDs, ["t3:a", "t3:a"])
        XCTAssertEqual(store.errorCount, 0)
        XCTAssertNil(store.feedbackBannerSlice.retrySessionID)
        XCTAssertNil(store.message)
    }

    func testDraftStaysWithSessionAcrossSelectionFilterRemovalAndNewWorkspaces() throws {
        let alpha = DeckProject(path: "/tmp/alpha")
        let beta = DeckProject(path: "/tmp/beta")
        let store = makeStore(hosts: [
            "claude:1": .t3(T3ThreadIdentity(threadId: "a", workspaceRoot: alpha.path)),
            "codex:2": .t3(T3ThreadIdentity(threadId: "b", workspaceRoot: beta.path))
        ], projects: [alpha, beta])
        let a = DashboardHostTestHelpers.aggregate(id: "claude:1", harness: TestHarnessFixtures.claude, state: .working, cwd: alpha.path, title: "登录")
        let b = DashboardHostTestHelpers.aggregate(id: "codex:2", harness: TestHarnessFixtures.codex, state: .working, cwd: beta.path, title: "部署")
        let both = MonitorSnapshot(capturedAt: baseTimestamp, sessions: [a, b])
        store.ingestSnapshot(both)
        store.selectSession("t3:a", acknowledge: false)
        let ui = DeckViewState()
        let host = OffscreenViewHost(rootView: DashboardView(store: store, ui: ui, editCommands: {}), size: DeckWindowLayout.minimumContentSize)
        defer { host.teardown() }
        func editor() throws -> NSTextView {
            host.pumpLayout()
            return try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextView }.first { $0.isEditable })
        }
        func typeDraft(_ text: String) throws {
            let view = try editor()
            view.insertText(text, replacementRange: NSRange(location: 0, length: view.string.utf16.count))
            XCTAssertEqual(try editor().string, text)
        }
        try typeDraft("检查 alpha 登录")
        store.filter = beta.id
        XCTAssertEqual(try editor().string, "")
        try typeDraft("部署 beta")
        store.selectSession("t3:a", acknowledge: false)
        XCTAssertEqual(try editor().string, "检查 alpha 登录")
        let send = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "发送指令").first)
        XCTAssertTrue(send.accessibilityPerformPress())
        XCTAssertEqual(store.intent?.prompt, "检查 alpha 登录")
        store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [b]))
        XCTAssertEqual(store.intent?.title, "发送给：登录")
        store.cancelIntent()
        XCTAssertEqual(try editor().string, "部署 beta")
        store.ingestSnapshot(both)
        store.selectSession("t3:a", acknowledge: false)
        XCTAssertEqual(try editor().string, "检查 alpha 登录")
        ui.newMode = true
        ui.newProject = alpha.id
        XCTAssertEqual(try editor().string, "")
        try typeDraft("新任务")
        ui.newProject = beta.id
        XCTAssertEqual(try editor().string, "")
        ui.newProject = alpha.id
        XCTAssertEqual(try editor().string, "新任务")
        ui.newMode = false
        XCTAssertEqual(try editor().string, "检查 alpha 登录")
    }

    func testAttentionSeparatesJumpAndInspectEvenWhenFiltered() async throws {
        let router = RecordingHostRouter()
        let store = makeStore(hosts: ["codex:b": .vscode(workspacePath: "/tmp/b")], router: router)
        let terminal = DashboardHostTestHelpers.aggregate(id: "claude:a", harness: TestHarnessFixtures.claude, state: .error, reason: "tool_failed", cwd: "/tmp/a", title: "只读会话")
        let editor = DashboardHostTestHelpers.aggregate(id: "codex:b", harness: TestHarnessFixtures.codex, state: .waitingInput, reason: "permission_approval", cwd: "/tmp/b", title: "编辑器")
        store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [terminal, editor]))
        store.harnessFilter = TestHarnessFixtures.codex
        let host = OffscreenViewHost(rootView: DashboardView(store: store, ui: DeckViewState(), editCommands: {}), size: DeckWindowLayout.minimumContentSize)
        defer { host.teardown() }
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "待处理 2"))
        let inspect = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "仅查看 (1)", role: .button))
        XCTAssertTrue(inspect.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.selectedID, "claude:a")
        XCTAssertNil(store.harnessFilter)
        XCTAssertEqual(store.errorCount, 1)
        XCTAssertTrue(router.jumpedSessionIDs.isEmpty)
        let jump = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "跳转下一条 (1)", role: .button))
        XCTAssertTrue(jump.accessibilityPerformPress())
        await DashboardHostTestHelpers.waitUntil { !router.jumpedSessionIDs.isEmpty }
        XCTAssertEqual(router.jumpedSessionIDs, ["codex:b"])

        store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [editor]))
        host.pumpLayout()
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "下一条待处理 (1)", role: .button))
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "仅查看 (1)", role: .button))
        store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [terminal]))
        host.pumpLayout()
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "跳转下一条 (1)", role: .button))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "仅查看 (1)", role: .button))
        let center = HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend())
        var didInspect = false
        center.onInspectAttention = { didInspect = true }
        center.dispatch(.attentionQueue)
        await Task.yield()
        XCTAssertTrue(didInspect)
        XCTAssertEqual(store.errorCount, 1)
        XCTAssertEqual(router.jumpedSessionIDs, ["codex:b"])
    }

    func testSingleClickPreviewsWithoutAcknowledgingWhileDoubleClickJumpsAndInspectorExplicitlyAcknowledges() async throws {
        let project = DeckProject(path: "/Users/dev/agent-deck")
        let router = RecordingHostRouter()
        let readStateStore = InMemorySessionReadStateStore()
        let store = makeStore(
            hosts: [
                "claude:err-jump": .t3(.init(threadId: "t3-err", workspaceRoot: project.path, environmentId: "local")),
                "agy:fin-jump": .vscode(workspacePath: project.path),
                "agy:fin-open-btn": .t3(.init(threadId: "fin-open-btn", workspaceRoot: project.path, environmentId: "local")),
                "codex:wait-jump": .codexDesktop(nativeSessionId: "wait-1", workspacePath: project.path),
                "pi:901:err-readonly": .statusOnly(kind: .terminalApp, terminalName: "Terminal", bundleId: "com.apple.Terminal")
            ],
            router: router, readStateStore: readStateStore, projects: [project]
        )

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: baseTimestamp,
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:err-jump", harness: TestHarnessFixtures.claude, state: .error, reason: "tool_failed", cwd: project.path, title: "可跳转异常任务", updatedAt: baseTimestamp),
                DashboardHostTestHelpers.aggregate(id: "agy:fin-jump", harness: TestHarnessFixtures.agy, state: .finished, reason: "turn_completed", cwd: project.path, title: "待验收完成任务", updatedAt: baseTimestamp),
                DashboardHostTestHelpers.aggregate(id: "codex:wait-jump", harness: TestHarnessFixtures.codex, state: .waitingInput, reason: "permission_approval", cwd: project.path, title: "等待输入任务", updatedAt: baseTimestamp),
                DashboardHostTestHelpers.aggregate(id: "pi:901:err-readonly", harness: TestHarnessFixtures.pi, state: .error, reason: "command_failed", cwd: project.path, title: "只读终端异常", updatedAt: baseTimestamp)
            ]
        ))

        XCTAssertEqual(store.errorCount, 2)
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.pendingCount, 1)

        store.selectSession("codex:wait-jump", acknowledge: false)
        let ui = DeckViewState()
        let host = OffscreenViewHost(rootView: DashboardView(store: store, ui: ui, editCommands: {}), size: NSSize(width: 1040, height: 740), appearance: .aqua)
        defer { host.teardown() }

        func cardControl(sessionID: String) throws -> NSControl {
            try XCTUnwrap(host.accessibleControls().first { $0.accessibilityIdentifier() == "session-deck-card-\(sessionID)" })
        }

        let errCardControl = try cardControl(sessionID: "t3:t3-err")
        host.sendClick(to: errCardControl, clickCount: 1)
        store.flushPersistence()
        XCTAssertEqual(store.selectedID, "t3:t3-err")
        XCTAssertEqual(store.errorCount, 2)
        XCTAssertEqual(store.sessions.first { $0.id == "t3:t3-err" }?.hasUnseenError, true)
        XCTAssertTrue(readStateStore.watermarks.isEmpty)
        XCTAssertTrue(router.jumpedSessionIDs.isEmpty)

        let finCardControl = try cardControl(sessionID: "agy:fin-jump")
        host.sendClick(to: finCardControl, clickCount: 1)
        store.flushPersistence()
        XCTAssertEqual(store.selectedID, "agy:fin-jump")
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.sessions.first { $0.id == "agy:fin-jump" }?.hasUnseenFinished, true)
        XCTAssertTrue(readStateStore.watermarks.isEmpty)
        XCTAssertTrue(router.jumpedSessionIDs.isEmpty)

        let finSession = try XCTUnwrap(store.sessions.first { $0.id == "agy:fin-jump" })
        XCTAssertEqual(SessionInspectorPanel.explicitAcknowledgeTitle(for: finSession), "标为已验收")
        let markAcceptedBtn = try XCTUnwrap(host.findControl(exactLabel: "标为已验收", role: .button))
        XCTAssertTrue(markAcceptedBtn.accessibilityPerformPress())
        host.pumpLayout()
        store.flushPersistence()
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertEqual(store.sessions.first { $0.id == "agy:fin-jump" }?.hasUnseenFinished, false)
        XCTAssertNotNil(readStateStore.watermarks["agy:fin-jump"])
        XCTAssertNil(host.findControl(exactLabel: "标为已验收", role: .button))

        let readonlyCardControl = try cardControl(sessionID: "pi:901:err-readonly")
        host.sendClick(to: readonlyCardControl, clickCount: 2)
        store.flushPersistence()
        XCTAssertEqual(store.selectedID, "pi:901:err-readonly")
        XCTAssertEqual(store.sessions.first { $0.id == "pi:901:err-readonly" }?.hasUnseenError, true)
        XCTAssertTrue(router.jumpedSessionIDs.isEmpty)

        let markReadBtn = try XCTUnwrap(host.findControl(exactLabel: "标为已读", role: .button))
        XCTAssertTrue(markReadBtn.accessibilityPerformPress())
        host.pumpLayout()
        store.flushPersistence()
        XCTAssertEqual(store.sessions.first { $0.id == "pi:901:err-readonly" }?.hasUnseenError, false)
        XCTAssertNotNil(readStateStore.watermarks["pi:901:err-readonly"])
        XCTAssertEqual(store.errorCount, 1)

        let jumpableErrCard = try cardControl(sessionID: "t3:t3-err")
        host.sendClick(to: jumpableErrCard, clickCount: 2)
        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(2)) { router.jumpedSessionIDs.contains("t3:t3-err") }
        store.flushPersistence()
        XCTAssertEqual(store.selectedID, "t3:t3-err")
        XCTAssertEqual(store.errorCount, 0)
        XCTAssertEqual(store.sessions.first { $0.id == "t3:t3-err" }?.hasUnseenError, false)
        XCTAssertNotNil(readStateStore.watermarks["t3:t3-err"])

        var freshFinished = DashboardHostTestHelpers.aggregate(
            id: "agy:fin-open-btn", harness: TestHarnessFixtures.agy, state: .finished,
            reason: "turn_completed", cwd: project.path, title: "卡片打开按钮测试", updatedAt: "2026-12-21T07:05:00.000Z"
        )
        freshFinished.instances[0].turnGeneration = 2
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T07:05:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "codex:wait-jump", harness: TestHarnessFixtures.codex, state: .waitingInput, reason: "permission_approval", cwd: project.path, title: "等待输入任务", updatedAt: baseTimestamp),
                freshFinished
            ]
        ))
        host.pumpLayout()
        let openBtnCard = try cardControl(sessionID: "t3:fin-open-btn")
        host.sendClick(to: openBtnCard, clickCount: 1)
        XCTAssertEqual(store.finishedCount, 1)
        let cardOpenBtn = try XCTUnwrap(host.findControl(exactLabel: "在 T3 中打开「卡片打开按钮测试」", role: .button))
        XCTAssertTrue(cardOpenBtn.accessibilityPerformPress())
        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(2)) { router.jumpedSessionIDs.contains("t3:fin-open-btn") }
        store.flushPersistence()
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertNotNil(readStateStore.watermarks["t3:fin-open-btn"])

        let waitSession = try XCTUnwrap(store.sessions.first { $0.id == "codex:wait-jump" })
        XCTAssertNil(SessionInspectorPanel.explicitAcknowledgeTitle(for: waitSession))
        let waitCard = try cardControl(sessionID: "codex:wait-jump")
        host.sendClick(to: waitCard, clickCount: 2)
        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(2)) { router.jumpedSessionIDs.contains("codex:wait-jump") }
        XCTAssertEqual(store.attentionQueue.map(\.id), ["codex:wait-jump"])
    }

    func testDashboardHarnessFilterPillsStaySingleLineWithZeroWordWrapAt1040pxAnd900px() throws {
        let projectA = DeckProject(path: "/Users/dev/agent-deck")
        let projectB = DeckProject(path: "/Users/dev/long-workspace-repository-name")
        let dsh = TestHarnessFixtures.dsh
        let store = makeStore(
            hosts: [
                "claude:s1": .t3(T3ThreadIdentity(threadId: "t3-1", workspaceRoot: projectA.path)),
                "agy:s2": .cursor(workspacePath: projectA.path),
                "codex:s3": .codexDesktop(nativeSessionId: "s3", workspacePath: projectB.path),
                "pi:901:s4": .tmux(paneId: "%1", socketPath: nil, outerAppBundleId: nil),
                "dsh:s5": .statusOnly(kind: .unknownTerminal, terminalName: "DSH", bundleId: nil)
            ],
            projects: [projectA, projectB]
        )

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: baseTimestamp,
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:s1", harness: TestHarnessFixtures.claude, state: .waitingInput, reason: "approval", cwd: projectA.path, title: "Claude 会话", updatedAt: baseTimestamp),
                DashboardHostTestHelpers.aggregate(id: "agy:s2", harness: TestHarnessFixtures.agy, state: .error, reason: "failed", cwd: projectA.path, title: "AGY 会话", updatedAt: baseTimestamp),
                DashboardHostTestHelpers.aggregate(id: "codex:s3", harness: TestHarnessFixtures.codex, state: .working, reason: "running", cwd: projectB.path, title: "Codex 会话", updatedAt: baseTimestamp),
                DashboardHostTestHelpers.aggregate(id: "pi:901:s4", harness: TestHarnessFixtures.pi, state: .finished, reason: "turn_completed", cwd: projectB.path, title: "Pi 会话", updatedAt: baseTimestamp),
                DashboardHostTestHelpers.aggregate(id: "dsh:s5", harness: dsh, state: .idle, reason: "idle", cwd: projectA.path, title: "DSH 会话", updatedAt: baseTimestamp)
            ]
        ))

        let expectedPillIDs: [(id: String, title: String)] = [
            ("all", "全部"), ("agy", "AGY"), ("claude", "Claude"), ("codex", "Codex"), ("pi", "Pi"), ("dsh", "DSH Web")
        ]

        let singleLineTextMaxHeight: CGFloat = 19
        let singleLineControlMaxHeight: CGFloat = 28
        for windowSize in [NSSize(width: 1040, height: 740), NSSize(width: 900, height: 640)] {
            let ui = DeckViewState()
            let frameProbe = HarnessPillFrameProbe()
            let host = OffscreenViewHost(
                rootView: DashboardView(store: store, ui: ui, editCommands: {})
                    .onPreferenceChange(DashboardHarnessPillFramesKey.self) { frames in frameProbe.frames = frames },
                size: windowSize, appearance: .aqua
            )
            defer { host.teardown() }

            var pillRects: [(title: String, rect: NSRect)] = []
            for pill in expectedPillIDs {
                let control = try XCTUnwrap(host.findControl(exactLabel: "筛选 Harness：\(pill.title)", role: .button))
                let controlRect = host.frameInHost(control)
                let textFrame = try XCTUnwrap(frameProbe.frames[pill.id])
                let naturalTextWidth = ceil((pill.title as NSString).size(withAttributes: [
                    .font: NSFont.systemFont(ofSize: DeckTypography.minimumMetadataSize, weight: .semibold)
                ]).width)

                XCTAssertLessThanOrEqual(textFrame.height, singleLineTextMaxHeight)
                XCTAssertGreaterThanOrEqual(textFrame.width, naturalTextWidth - 1.5)
                XCTAssertLessThanOrEqual(controlRect.height, singleLineControlMaxHeight)
                XCTAssertGreaterThanOrEqual(controlRect.height, DeckHitTarget.minimumSize)
                pillRects.append((pill.title, controlRect))
            }

            let firstMidY = try XCTUnwrap(pillRects.first?.rect.midY)
            for entry in pillRects {
                XCTAssertEqual(entry.rect.midY, firstMidY, accuracy: 2.0)
            }

            let claudePill = try XCTUnwrap(host.findControl(exactLabel: "筛选 Harness：Claude", role: .button))
            XCTAssertTrue(claudePill.accessibilityPerformPress())
            host.pumpLayout()
            XCTAssertEqual(store.harnessFilter, TestHarnessFixtures.claude)
            let allPill = try XCTUnwrap(host.findControl(exactLabel: "筛选 Harness：全部", role: .button))
            XCTAssertTrue(allPill.accessibilityPerformPress())
            host.pumpLayout()
            XCTAssertNil(store.harnessFilter)
        }
    }

    // MARK: - Dashboard Rhythm & Commands UI (from DashboardRhythmAndCommandsTests, 4 tests)

    func testSessionCardBottomStripShowsCustomColorsEvenForIdleUnknownAndBrightStates() throws {
        for state in [DeckState.idle, .stale, .working] {
            let session = DeckSession(sessionId: "claude:color", harness: TestHarnessFixtures.claude, state: state, title: "Test", cwd: "/tmp")
            let snapshot = DeckSurfaceSnapshot(
                sessions: [session], attentionQueue: [],
                lighting: AmbientLightingConfig(syncKeyColors: false),
                colorOverrides: [state.rawValue: "FFFF00"]
            )
            let card = SessionDeckCard(item: snapshot.projectedItem(for: session), selected: false, onSelect: {}, onOpenHost: {})
            let host = OffscreenViewHost(rootView: card, size: NSSize(width: 280, height: 154), appearance: .aqua)
            defer { host.teardown() }
            let pixels = try XCTUnwrap(NSBitmapImageRep(data: host.renderSnapshotData()))
            let bottom = (pixels.pixelsHigh * 3 / 4)..<pixels.pixelsHigh
            XCTAssertTrue(bottom.contains { y in
                guard let pixel = pixels.colorAt(x: pixels.pixelsWide / 2, y: y)?.usingColorSpace(.sRGB) else { return false }
                return abs(pixel.hueComponent * 360 - 60) < 10
                    && pixel.saturationComponent > 0.5
                    && pixel.brightnessComponent > 0.8
            }, "The \(state.title) card should display the selected yellow along its bottom edge")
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
            capturedAt: "2026-12-29T08:00:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:t3-1", harness: TestHarnessFixtures.claude, state: .waitingInput, reason: "approval", cwd: project.path, title: "T3 核心开发会话", updatedAt: "2026-12-29T08:00:00.000Z"),
                DashboardHostTestHelpers.aggregate(id: "codex:vscode-1", harness: TestHarnessFixtures.codex, state: .working, reason: "running", cwd: project.path, title: "VS Code 辅助会话", updatedAt: "2026-12-29T08:00:00.000Z"),
                DashboardHostTestHelpers.aggregate(id: "pi:901:term-1", harness: TestHarnessFixtures.pi, state: .idle, reason: "idle", cwd: project.path, title: "Terminal 只读会话", updatedAt: "2026-12-29T08:00:00.000Z")
            ]
        ))
        store.selectSession("t3:t3-thr-1", acknowledge: false)

        let ui = DeckViewState()
        let probe = DashboardLayoutMetricsProbe()
        var editCommandsClicks = 0
        let host = OffscreenViewHost(
            rootView: DashboardView(store: store, ui: ui, editCommands: { editCommandsClicks += 1 })
                .onPreferenceChange(DashboardLayoutMetricsKey.self) { metrics in probe.latest = metrics },
            size: NSSize(width: 1040, height: 660), appearance: .aqua
        )
        defer { host.teardown() }

        XCTAssertFalse(ui.isHostActionDeckExpanded)
        let collapsedT3Stage = probe.latest.sessionStageFrame
        let collapsedT3Deck = probe.latest.hostActionDeckFrame
        XCTAssertGreaterThan(collapsedT3Stage.height, 140)
        XCTAssertLessThanOrEqual(collapsedT3Deck.height, 52)
        XCTAssertLessThan(collapsedT3Deck.height, collapsedT3Stage.height * 0.45)
        XCTAssertTrue(host.findControls(role: .button, labelContains: "快捷命令 C").isEmpty)
        let expandBtn = try XCTUnwrap(host.findControl(exactLabel: HostActionDeckView.expandToggleLabel, role: .button))
        XCTAssertGreaterThanOrEqual(expandBtn.bounds.height, DeckHitTarget.minimumSize)

        for readOnlyID in ["codex:vscode-1", "pi:901:term-1"] {
            store.selectSession(readOnlyID, acknowledge: false)
            host.pumpLayout()
            XCTAssertEqual(probe.latest.sessionStageFrame.minY, collapsedT3Stage.minY, accuracy: 0.5)
            XCTAssertEqual(probe.latest.sessionStageFrame.height, collapsedT3Stage.height, accuracy: 0.5)
            XCTAssertEqual(probe.latest.hostActionDeckFrame.height, collapsedT3Deck.height, accuracy: 0.5)
            XCTAssertNil(host.findControl(exactLabel: HostActionDeckView.expandToggleLabel, role: .button))
            XCTAssertTrue(host.findControls(role: .button, labelContains: "快捷命令 C").isEmpty)
        }

        store.selectSession("t3:t3-thr-1", acknowledge: false)
        host.pumpLayout()
        XCTAssertEqual(probe.latest.sessionStageFrame.minY, collapsedT3Stage.minY, accuracy: 0.5)
        XCTAssertEqual(probe.latest.sessionStageFrame.height, collapsedT3Stage.height, accuracy: 0.5)

        let expandBtnAgain = try XCTUnwrap(host.findControl(exactLabel: HostActionDeckView.expandToggleLabel, role: .button))
        XCTAssertTrue(expandBtnAgain.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertTrue(ui.isHostActionDeckExpanded)

        let expandedDeck = probe.latest.hostActionDeckFrame
        XCTAssertGreaterThan(expandedDeck.height, collapsedT3Deck.height + 60)
        XCTAssertEqual(probe.latest.sessionStageFrame.minY, collapsedT3Stage.minY, accuracy: 0.5)
        let firstPad = try XCTUnwrap(host.findControl(exactLabel: "快捷命令 C1：代码审查", role: .button))
        XCTAssertTrue(firstPad.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertNotNil(store.commandGateSlice.intent)
        store.cancelIntent()
        host.pumpLayout()

        store.selectSession("codex:vscode-1", acknowledge: false)
        host.pumpLayout()
        XCTAssertEqual(probe.latest.sessionStageFrame.minY, collapsedT3Stage.minY, accuracy: 0.5)
        XCTAssertEqual(probe.latest.sessionStageFrame.height, collapsedT3Stage.height, accuracy: 0.5)
        XCTAssertTrue(host.findControls(role: .button, labelContains: "快捷命令 C").isEmpty)

        store.selectSession("t3:t3-thr-1", acknowledge: false)
        host.pumpLayout()
        let collapseBtn = try XCTUnwrap(host.findControl(exactLabel: HostActionDeckView.collapseToggleLabel, role: .button))
        XCTAssertTrue(collapseBtn.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertFalse(ui.isHostActionDeckExpanded)
        XCTAssertTrue(host.findControls(role: .button, labelContains: "快捷命令 C").isEmpty)

        let editBtn = try XCTUnwrap(host.findControl(exactLabel: HostActionDeckView.editCommandsLabel, role: .button))
        XCTAssertTrue(editBtn.accessibilityPerformPress())
        XCTAssertEqual(editCommandsClicks, 1)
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
            capturedAt: "2026-12-29T08:00:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:t3-1", harness: TestHarnessFixtures.claude, state: .error, reason: "tool_failed", cwd: project.path, title: "T3 异常排查", updatedAt: "2026-12-29T08:00:00.000Z"),
                DashboardHostTestHelpers.aggregate(id: "codex:vscode-1", harness: TestHarnessFixtures.codex, state: .working, reason: "running", cwd: project.path, title: "VS Code 开发", updatedAt: "2026-12-29T08:00:00.000Z"),
                DashboardHostTestHelpers.aggregate(id: "pi:901:term-1", harness: TestHarnessFixtures.pi, state: .idle, reason: "idle", cwd: project.path, title: "Terminal 观测", updatedAt: "2026-12-29T08:00:00.000Z")
            ]
        ))

        let windowSizes = [
            DeckWindowLayout.defaultContentSize,
            NSSize(width: 1040, height: 740),
            NSSize(width: 900, height: 660),
            DeckWindowLayout.minimumContentSize
        ]

        for windowSize in windowSizes {
            let ui = DeckViewState()
            let probe = DashboardLayoutMetricsProbe()
            let host = OffscreenViewHost(
                rootView: DashboardView(store: store, ui: ui, editCommands: {})
                    .onPreferenceChange(DashboardLayoutMetricsKey.self) { metrics in probe.latest = metrics },
                size: windowSize, appearance: .aqua
            )
            defer { host.teardown() }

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
                XCTAssertGreaterThan(footer.height, 30)
                XCTAssertEqual(footer.maxY, bounds.maxY, accuracy: 2.0)
                XCTAssertGreaterThan(footer.minY, bounds.minY + 120)
                XCTAssertEqual(deck.maxY, bounds.maxY, accuracy: 2.0)
                XCTAssertLessThan(stage.maxY, deck.minY + 1.0)
            }
        }
    }

    func testCommandsShowSevenEditableCardsInOneColumnWithoutSendActions() throws {
        let store = makeStore()
        let backend = FakeHotkeyPlatformBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        XCTAssertTrue(store.edit(.hotkeys(true)))
        let c1 = DeckHotkeyTarget.t3HostCommand(store.preferences.commands[0].id)
        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        XCTAssertEqual(center.bind(f14, to: c1), .bound(f14))
        let f16 = try XCTUnwrap(HotkeyShortcut.functionKey(16))
        backend.stubStatus(-9878, for: f16.combo)
        _ = center.bind(f16, to: c1)
        let host = OffscreenViewHost(
            rootView: ScrollView { CommandsView(store: store, hotkeyCenter: center) },
            size: NSSize(width: 475, height: 500)
        )
        defer { host.teardown() }

        XCTAssertTrue(host.findAccessibilityElements(role: .button, labelContains: "预览发送").isEmpty)
        let recorders = host.findAccessibilityElements(role: .button, labelContains: "录制「C")
        XCTAssertEqual(recorders.count, 7)
        let clear = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "解除「C1 ·").first)
        let record = try XCTUnwrap(recorders.first { $0.accessibilityLabel()?.contains("C1 ·") == true })
        let failure = try XCTUnwrap(host.findAccessibilityElements(role: .staticText, labelContains: "F14 仍生效").first)
        XCTAssertTrue(failure.accessibilityLabel()?.contains("其他应用正在使用 F16") == true)
        for item in [clear, record, failure] {
            XCTAssertFalse(item.accessibilityFrame().isEmpty)
            XCTAssertTrue(host.window.frame.contains(item.accessibilityFrame()))
        }
        XCTAssertLessThanOrEqual(failure.accessibilityFrame().maxX, record.accessibilityFrame().minX)
        XCTAssertLessThanOrEqual(record.accessibilityFrame().maxX, clear.accessibilityFrame().minX)
        let fields = host.findAccessibilityElements()
        var previousBody: NSRect?
        for position in 1...7 {
            let title = try XCTUnwrap(fields.first {
                $0.accessibilityRole() == .textField && $0.accessibilityLabel() == "C\(position) 命令名称"
            }).accessibilityFrame()
            let body = try XCTUnwrap(fields.first {
                $0.accessibilityRole() == .textArea && $0.accessibilityLabel() == "C\(position) 命令正文"
            }).accessibilityFrame()
            XCTAssertGreaterThan(title.width, 350)
            XCTAssertLessThan(body.maxY, title.minY)
            if let previousBody {
                XCTAssertEqual(body.minX, previousBody.minX, accuracy: 1)
                XCTAssertLessThan(title.maxY, previousBody.minY)
            }
            previousBody = body
        }
        XCTAssertNil(store.commandGateSlice.intent)
    }

    // MARK: - OpenClaw Preview Sheet Component Check (from OpenClawLocalTuiSeamsTests step 5)

    func testOpenClawPreviewSheetDistinguishesBlockingInvalidConfigFromMixedBatch() {
        let catalog = HarnessCatalog.bundledDefault
        let skippedInvalid = HarnessPlannedFile(
            harness: TestHarnessFixtures.openclaw, role: "config", path: "/tmp/home/.openclaw/openclaw.json",
            exists: true, action: .skip, status: "invalid_config"
        )
        let createClaude = HarnessPlannedFile(
            harness: TestHarnessFixtures.claude, role: "settings", path: "/tmp/home/.claude/settings.json",
            exists: false, action: .create, status: "planned"
        )
        for files in [[skippedInvalid], [createClaude, skippedInvalid]] {
            let mixed = files.count > 1
            let plan = HarnessOperationPlan(
                operation: "setup", homeDir: "/tmp/home", repoDir: "/tmp/synced",
                backupDir: "/tmp/home/.agent-monitor/backups/b1",
                files: files, hasChanges: mixed, needsBackup: false, hasConflicts: false, hasErrors: true
            )
            let confirmation = HarnessPreviewConfirmation(plan: plan, targetHarnesses: files.map(\.harness))
            XCTAssertEqual(confirmation.canConfirm, mixed)
            let host = OffscreenViewHost(
                rootView: HarnessSetupPreviewSheet(
                    confirmation: confirmation, catalog: catalog, isBusy: false, errorMessage: nil,
                    onCancel: {}, onConfirm: {}
                ),
                size: NSSize(width: 540, height: 680)
            )
            defer { host.teardown() }
            XCTAssertFalse(
                host.findAccessibilityElements(labelContains: mixed ? "将跳过配置损坏的文件" : "需先修复后再写入").isEmpty
            )
        }
    }

    func testDashboardWorkspaceAndHostFilterMenusExposeDistinctAccessibilityIDs() {
        XCTAssertNotEqual(DeckAccessibilityID.dashboardWorkspaceFilter, DeckAccessibilityID.dashboardHostFilter)

        let hosts: [String: DeckHost] = [
            "codex:t3": .t3(T3ThreadIdentity(threadId: "t3-1", workspaceRoot: "/Users/dev/alpha")),
            "claude:cursor": .cursor(workspacePath: "/Users/dev/beta")
        ]
        let store = makeStore(hosts: hosts)
        store.ingestSnapshot(.init(capturedAt: baseTimestamp, sessions: [
            DashboardHostTestHelpers.aggregate(id: "codex:t3", harness: TestHarnessFixtures.codex, state: .working, reason: "running", cwd: "/Users/dev/alpha", title: "Alpha"),
            DashboardHostTestHelpers.aggregate(id: "claude:cursor", harness: TestHarnessFixtures.claude, state: .idle, reason: "idle", cwd: "/Users/dev/beta", title: "Beta")
        ]))

        let host = OffscreenViewHost(
            rootView: DashboardView(store: store, ui: DeckViewState(), editCommands: {}),
            size: NSSize(width: 1040, height: 740)
        )
        defer { host.teardown() }

        let menuButtons = host.findAccessibilityElements().filter { $0.accessibilityRole() == .menuButton }
        let workspaceMenus = menuButtons.filter { $0.accessibilityIdentifier() == DeckAccessibilityID.dashboardWorkspaceFilter }
        let hostMenus = menuButtons.filter { $0.accessibilityIdentifier() == DeckAccessibilityID.dashboardHostFilter }

        XCTAssertFalse(workspaceMenus.isEmpty, "Expected workspaceFilter menu button to be present")
        XCTAssertFalse(hostMenus.isEmpty, "Expected hostFilter menu button to be present")
        XCTAssertTrue(
            workspaceMenus.contains { $0.accessibilityLabel()?.contains("全部工作区") == true || ($0.accessibilityValue() as? String)?.contains("全部工作区") == true },
            "Workspace filter menu should expose '全部工作区' under dashboardWorkspaceFilter"
        )
        XCTAssertTrue(
            hostMenus.contains { $0.accessibilityLabel()?.contains("全部来源") == true || ($0.accessibilityValue() as? String)?.contains("全部来源") == true },
            "Host filter menu should expose '全部来源' under dashboardHostFilter"
        )
        XCTAssertFalse(
            workspaceMenus.contains { $0.accessibilityLabel()?.contains("全部来源") == true || ($0.accessibilityValue() as? String)?.contains("全部来源") == true },
            "Host filter menu must not share dashboardWorkspaceFilter accessibility identifier"
        )
        XCTAssertFalse(
            hostMenus.contains { $0.accessibilityLabel()?.contains("全部工作区") == true || ($0.accessibilityValue() as? String)?.contains("全部工作区") == true },
            "Workspace filter menu must not share dashboardHostFilter accessibility identifier"
        )
    }
}
