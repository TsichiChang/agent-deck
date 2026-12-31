@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import SwiftUI
import XCTest

@MainActor
final class DashboardConsistencyAndLayoutTests: XCTestCase {
    private let baseTimestamp = "2026-12-21T07:00:00.000Z"

    @MainActor private final class RecordingHostRouter: HostRouting {
        var jumpResult: (() -> HostJumpOutcome)?
        private(set) var jumpedSessionIDs: [String] = []

        func jump(to session: DeckSession, t3Enabled: Bool) async -> HostJumpOutcome {
            jumpedSessionIDs.append(session.id)
            if let jumpResult { return jumpResult() }
            guard session.host.supportsJump else {
                return .statusOnly(hostName: session.host.displayName, message: DeckHost.statusOnlyHint)
            }
            return .jumped(host: session.host.kind, detail: session.id, destination: .session(session.host))
        }

        func jumpToT3Thread(
            threadId: String,
            environmentId: String?,
            fallbackWorkspacePath: String?,
            t3Enabled: Bool
        ) async -> HostJumpOutcome {
            .jumped(host: .t3, detail: threadId)
        }

        func openNewSessionInHost(
            workspacePath: String,
            preferredHost: DeckHostKind,
            t3Enabled: Bool
        ) async -> HostJumpOutcome {
            .jumped(host: preferredHost, detail: workspacePath)
        }
    }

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
        hosts: [String: DeckHost] = [:],
        router: any HostRouting = NoopHostRouter(),
        readStateStore: InMemorySessionReadStateStore = InMemorySessionReadStateStore(),
        projects: [DeckProject] = []
    ) -> DeckStore {
        DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: projects)),
            defaultProject: nil,
            hostResolver: StaticHostResolver(map: hosts),
            hostRouter: router,
            readStateStore: readStateStore
        )
    }

    // MARK: - Slice 1: Unified Status Terminology & Count Parity

    func testDashboardAndQuickSwitcherDistinguishCancellationFromUnknownAfterLosingMonitoring() throws {
        let store = makeStore()
        func row(_ id: String, _ title: String, _ state: DeckState, _ reason: String) -> MonitorSessionAggregate {
            TestSupport.aggregate(id: id, harness: .codex, state: state, reason: reason, cwd: "/tmp/app", title: title)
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
            rootView: QuickSwitcherView(model: switcher, visibility: DeckWindowVisibility(isVisible: true),
                                        onActivateItem: { _ in }, onClose: {}),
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

    func testStatusTerminologyUsesAnomalyAppWideAndDistinguishesTopBarFromAttentionQueue() throws {
        let project = DeckProject(path: "/Users/dev/agent-deck")
        let store = makeStore(
            hosts: [
                "claude:err-1": .t3(T3ThreadIdentity(threadId: "t3-err", workspaceRoot: project.path)),
                "codex:wait-1": .codexDesktop(nativeSessionId: "wait-1", workspacePath: project.path),
                "agy:fin-1": .vscode(workspacePath: project.path),
                "pi:901:work-1": .tmux(paneId: "%1", socketPath: nil, outerAppBundleId: nil)
            ],
            projects: [project]
        )

        var waitAgg = TestSupport.aggregate(
            id: "codex:wait-1",
            harness: .codex,
            state: .waitingInput,
            reason: "permission_approval",
            cwd: project.path,
            title: "等待批准命令",
            updatedAt: baseTimestamp
        )
        waitAgg.instances[0].pendingBlockers = [
            MonitorPendingBlocker(blockerId: "b-1", kind: "permission_approval", summary: "确认执行测试"),
            MonitorPendingBlocker(blockerId: "b-2", kind: "permission_approval", summary: "确认写入文件")
        ]

        let snapshot = MonitorSnapshot(
            capturedAt: baseTimestamp,
            sessions: [
                TestSupport.aggregate(
                    id: "claude:err-1",
                    harness: .claude,
                    state: .error,
                    reason: "tool_failed",
                    cwd: project.path,
                    title: "构建脚本异常",
                    updatedAt: baseTimestamp
                ),
                waitAgg,
                TestSupport.aggregate(
                    id: "agy:fin-1",
                    harness: .agy,
                    state: .finished,
                    reason: "turn_completed",
                    cwd: project.path,
                    title: "已完成代码审查",
                    updatedAt: baseTimestamp
                ),
                TestSupport.aggregate(
                    id: "pi:901:work-1",
                    harness: .pi,
                    state: .working,
                    reason: "running",
                    cwd: project.path,
                    title: "正在跑集成测试",
                    updatedAt: baseTimestamp
                )
            ]
        )
        store.ingestSnapshot(snapshot)

        // Top-bar telemetry explicitly separates 异常 (1), 等待回复 (1), 工作中 (1)
        // and NEVER labels waitingInput-only count as 待处理.
        let pills = DeckTopBarTelemetryModel.pills(for: store.dashboardSurface)
        XCTAssertEqual(pills.map(\.label), ["异常", "等待回复", "工作中"])
        XCTAssertEqual(pills.map(\.count), [1, 1, 1])
        XCTAssertFalse(pills.contains { $0.label.contains("失败") || $0.label == "待处理" })
        XCTAssertTrue(pills[0].tooltip.contains("异常"))
        XCTAssertFalse(pills[0].tooltip.contains("失败"))

        // Menu bar popover "待处理" counts the FULL Attention Queue (unseen error + waitingInput + unseen finished = 3).
        let popover = PopoverInteractionModel()
        popover.render(snapshot: store.surfaceSnapshot)
        XCTAssertEqual(PopoverFilter.attention.title, "待处理")
        XCTAssertEqual(popover.snapshot.attentionQueue.count, 3)
        XCTAssertEqual(popover.partitionItems(in: store).attention.count, 3)
        XCTAssertEqual(store.dashboardSurface.pendingCount, 1, "Top-bar 等待回复 counts waiting_input only")
        XCTAssertNotEqual(
            store.dashboardSurface.pendingCount,
            popover.snapshot.attentionQueue.count,
            "Waiting-input count and full Attention Queue count are distinct metrics and must never share the same label"
        )

        // Session signal labels avoid 「失败」 and never label waitingInput blockers as 「待处理」.
        let waitingSession = try XCTUnwrap(store.sessions.first { $0.id == "codex:wait-1" })
        let waitingSignal = DeckSessionSignal(session: waitingSession)
        XCTAssertEqual(waitingSignal.compactLabel, "等待回复 2")
        XCTAssertFalse(waitingSignal.compactLabel.contains("待处理"))

        let errorSession = try XCTUnwrap(store.sessions.first { $0.id == "claude:err-1" })
        let errorSignal = DeckSessionSignal(session: errorSession)
        XCTAssertEqual(errorSignal.compactLabel, "异常")
        XCTAssertEqual(DeckState.error.title, "异常")

        // Notification permission scope & settings search copy consistently use 「异常」 rather than 「失败」.
        XCTAssertTrue(DeckPermissionKind.notifications.scopeSummary.contains("异常"))
        XCTAssertFalse(DeckPermissionKind.notifications.scopeSummary.contains("失败"))
        let notifEntry = try XCTUnwrap(SettingsSearchIndex.all.first { $0.id == "notifications" })
        XCTAssertTrue(notifEntry.subtitle.contains("异常"))
        XCTAssertFalse(notifEntry.subtitle.contains("失败"))
        XCTAssertEqual(SessionInspectorPanel.errorCalloutTitle, "异常")

        // Rendered DeckView top bar exposes 「异常」「等待回复」「工作中」 controls without 「失败 / 待处理」.
        store.selectSession("claude:err-1", acknowledge: false)
        let ui = DeckViewState()
        let host = OffscreenViewHost(
            rootView: DeckView(
                store: store,
                ui: ui,
                visibility: DeckWindowVisibility(isVisible: true),
                permissions: DeckPermissionsMonitor(
                    initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                    signingStatus: .adHoc
                )
            ),
            size: NSSize(width: 1040, height: 740),
            appearance: .aqua
        )
        defer { host.teardown() }

        let errorPillBtn = try XCTUnwrap(host.findControl(exactLabel: "1 个未查看的异常会话（点击定位）", role: .button))
        let waitingPillBtn = try XCTUnwrap(host.findControl(exactLabel: "1 个等待回复会话（点击定位）", role: .button))
        let workingPillBtn = try XCTUnwrap(host.findControl(exactLabel: "1 个工作中会话（点击定位）", role: .button))
        XCTAssertTrue(host.findControls(role: .button, labelContains: "失败").isEmpty)
        XCTAssertTrue(host.findControls(role: .button, labelContains: "等待输入会话").isEmpty)

        // Clicking top-bar telemetry pill navigates directly to that state's session without clearing unread error.
        XCTAssertTrue(waitingPillBtn.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.selectedID, "codex:wait-1")
        XCTAssertTrue(workingPillBtn.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.selectedID, "pi:901:work-1")
        XCTAssertTrue(errorPillBtn.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.selectedID, "claude:err-1")
        XCTAssertEqual(store.errorCount, 1, "Top-bar error locator previews without clearing unread error")
    }

    // MARK: - Slice 2: Subtitle Case-Insensitive Deduplication & Inspector Source Metadata

    func testCardSubtitleDeduplicatesHarnessNameCaseInsensitivelyAndInspectorAlwaysShowsSourceMetadata() throws {
        let claudeSameDir = DeckSession(
            sessionId: "claude:same-dir",
            harness: .claude,
            state: .working,
            title: "修复过滤栏折行",
            cwd: "/Users/dev/claude",
            host: .t3(T3ThreadIdentity(threadId: "t3-1", workspaceRoot: "/Users/dev/claude"))
        )
        let agyUpperDir = DeckSession(
            sessionId: "agy:upper-dir",
            harness: .agy,
            state: .working,
            title: "检查同步状态",
            cwd: "/Users/dev/AGY",
            host: .t3(T3ThreadIdentity(threadId: "t3-2", workspaceRoot: "/Users/dev/AGY"))
        )
        let agyDisplayNameDir = DeckSession(
            sessionId: "agy:display-dir",
            harness: .agy,
            state: .idle,
            title: "清理缓存",
            cwd: "/Users/dev/Antigravity",
            host: .t3(T3ThreadIdentity(threadId: "t3-3", workspaceRoot: "/Users/dev/Antigravity"))
        )
        let claudeDifferentDir = DeckSession(
            sessionId: "claude:other-dir",
            harness: .claude,
            state: .working,
            title: "补齐单元测试",
            cwd: "/Users/dev/claude-code",
            host: .t3(T3ThreadIdentity(threadId: "t3-4", workspaceRoot: "/Users/dev/claude-code"))
        )

        // Single-host snapshot: matching workspace directories are deduplicated from card subtitle.
        let singleHostSnapshot = DeckSurfaceSnapshot(
            sessions: [claudeSameDir, agyUpperDir, agyDisplayNameDir, claudeDifferentDir],
            attentionQueue: []
        )
        XCTAssertNil(singleHostSnapshot.projectedItem(for: claudeSameDir).subtitle)
        XCTAssertNil(singleHostSnapshot.projectedItem(for: agyUpperDir).subtitle)
        XCTAssertNil(singleHostSnapshot.projectedItem(for: agyDisplayNameDir).subtitle)
        XCTAssertEqual(singleHostSnapshot.projectedItem(for: claudeDifferentDir).subtitle, "claude-code")

        // Mixed-host snapshot: matching workspace is dropped, while distinguishing Host label is preserved.
        let cursorOther = DeckSession(
            sessionId: "codex:mixed",
            harness: .codex,
            state: .idle,
            title: "检查构建产物",
            cwd: "/Users/dev/CODEX",
            host: .cursor(workspacePath: "/Users/dev/CODEX")
        )
        let mixedSnapshot = DeckSurfaceSnapshot(
            sessions: [claudeSameDir, cursorOther],
            attentionQueue: []
        )
        XCTAssertEqual(mixedSnapshot.projectedItem(for: claudeSameDir).subtitle, "T3")
        XCTAssertEqual(mixedSnapshot.projectedItem(for: cursorOther).subtitle, "Cursor")

        // Inspector ALWAYS shows structured workspace & Host source metadata directly below title,
        // even when card subtitle is nil (single Host + workspace matches Harness).
        let deduplicatedItem = singleHostSnapshot.projectedItem(for: claudeSameDir)
        let sourceMeta = SessionInspectorSourceMetadata(item: deduplicatedItem)
        XCTAssertEqual(sourceMeta.workspaceLabel, "claude")
        XCTAssertEqual(sourceMeta.hostLabel, "T3 Code")

        let unspecifiedSession = DeckSession(
            sessionId: "pi:unspecified",
            harness: .pi,
            state: .idle,
            title: "临时排查",
            cwd: nil,
            host: .statusOnly(kind: .iterm2, terminalName: "iTerm2", bundleId: "com.googlecode.iterm2")
        )
        let unspecifiedItem = DeckSurfaceSnapshot(sessions: [unspecifiedSession], attentionQueue: [])
            .projectedItem(for: unspecifiedSession)
        let unspecifiedMeta = SessionInspectorSourceMetadata(item: unspecifiedItem)
        XCTAssertEqual(unspecifiedMeta.workspaceLabel, DeckProject.unspecifiedPath)
        XCTAssertEqual(unspecifiedMeta.hostLabel, "iTerm2")

        let ui = DeckViewState()
        let metadataProbe = InspectorMetadataProbe()
        let inspectorHost = OffscreenViewHost(
            rootView: SessionInspectorPanel(
                ui: ui,
                selectedItem: deduplicatedItem,
                hasVisibleItems: true,
                projectFilter: nil,
                allProjects: [claudeSameDir.project],
                canCreateNewT3Session: true,
                canUseQuickCommandsOnSelectedSession: true,
                isSending: false,
                onToggleFavorite: { _ in },
                onOpenSelection: {},
                onAcknowledge: { _ in },
                onOpenNewSessionInHost: { _ in },
                onPrepareNew: { _, _ in },
                onPrepareSend: { _, _ in }
            )
            .padding(16)
            .frame(width: 332)
            .onPreferenceChange(SessionInspectorRenderedMetadataKey.self) { metadata in
                metadataProbe.latest = metadata
            },
            size: NSSize(width: 332, height: 520),
            appearance: .aqua
        )
        defer { inspectorHost.teardown() }

        XCTAssertEqual(metadataProbe.latest, SessionInspectorSourceMetadata(item: deduplicatedItem))
        XCTAssertEqual(metadataProbe.latest?.workspaceLabel, "claude")
        XCTAssertEqual(metadataProbe.latest?.hostLabel, "T3 Code")
    }

    // MARK: - Slice 3: Single-Click Preview vs Double-Click Jump & Explicit Acknowledge

    func testInspectorAcceptsOnlyTheCompletionShownOnItsButton() throws {
        let store = makeStore()
        let id = "codex:readonly"
        func ingest(_ state: DeckState, at time: String, turn: Int) {
            let row = TestSupport.aggregate(
                id: id, harness: .codex, state: state, reason: state == .stale ? "process_lost" : "turn_completed",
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

        // The monitor can deliver a new result before SwiftUI redraws the inspector.
        ingest(.finished, at: "2026-12-21T07:02:00Z", turn: 2)
        XCTAssertTrue(accept.accessibilityPerformPress())
        XCTAssertEqual(store.attentionQueue.map(\.turnGeneration), [2])
        XCTAssertEqual(store.finishedCount, 1)
    }

    func testFailedJumpKeepsReminderUntilRetrySucceedsForThatEvent() async throws {
        for state in [DeckState.error, .finished] {
            let router = RecordingHostRouter()
            let host = DeckHost.t3(.init(threadId: "a", environmentId: "local"))
            let store = makeStore(hosts: ["claude:1": host], router: router)
            func update(_ generation: Int) {
                store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [
                    TestSupport.aggregate(id: "claude:1", harness: .claude, state: state,
                        reason: state == .error ? "tool_failed" : "turn_completed",
                        cwd: "/tmp/a", title: "部署", updatedAt: baseTimestamp, turnGeneration: generation)
                ]))
            }
            update(1)
            let switcher = QuickSwitcherModel(store: store)
            router.jumpResult = { .failed(host: .t3, message: "未能打开窗口") }
            _ = await switcher.submitSelection()
            update(1)
            XCTAssertEqual(store.attentionQueue.map(\.id), ["claude:1"])
            XCTAssertTrue(switcher.statusHint?.contains("重试") == true)
            XCTAssertEqual(switcher.selectedSessionID, "claude:1")

            // A newer turn arrives while the previous jump is in flight.
            router.jumpResult = {
                update(2)
                return .jumped(host: .t3, detail: "opened", destination: .session(host))
            }
            _ = await switcher.submitSelection()
            XCTAssertEqual(store.attentionQueue.first?.turnGeneration, 2)
            router.jumpResult = nil
            _ = await switcher.submitSelection()
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertNil(switcher.statusHint)
            XCTAssertNil(store.message)
        }
    }

    func testDashboardRetryOpensOriginalSessionAfterSelectionChanges() async throws {
        let router = RecordingHostRouter()
        let store = makeStore(hosts: [
            "claude:a": .t3(.init(threadId: "a", environmentId: "local")),
            "codex:b": .vscode(workspacePath: "/tmp/b")
        ], router: router)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [
            TestSupport.aggregate(id: "claude:a", harness: .claude, state: .error,
                                  reason: "tool_failed", cwd: "/tmp/a", title: "A"),
            TestSupport.aggregate(id: "codex:b", harness: .codex, state: .working, cwd: "/tmp/b", title: "B")
        ]))
        router.jumpResult = { .failed(host: .t3, message: "未能打开窗口") }
        XCTAssertEqual(store.activateNextAttentionSession()?.id, "claude:a")
        await TestSupport.waitUntil { store.feedbackBannerSlice.retrySessionID != nil }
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
        await TestSupport.waitUntil { store.errorCount == 0 }
        XCTAssertEqual(router.jumpedSessionIDs, ["claude:a", "claude:a"])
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
        let a = TestSupport.aggregate(id: "claude:1", harness: .claude, state: .working, cwd: alpha.path, title: "登录")
        let b = TestSupport.aggregate(id: "codex:2", harness: .codex, state: .working, cwd: beta.path, title: "部署")
        let both = MonitorSnapshot(capturedAt: baseTimestamp, sessions: [a, b])
        store.ingestSnapshot(both)
        store.selectSession("claude:1", acknowledge: false)
        let ui = DeckViewState()
        let host = OffscreenViewHost(rootView: DashboardView(store: store, ui: ui, editCommands: {}),
                                     size: DeckWindowLayout.minimumContentSize)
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
        store.selectSession("claude:1", acknowledge: false)
        XCTAssertEqual(try editor().string, "检查 alpha 登录")
        let send = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "发送指令").first)
        XCTAssertTrue(send.accessibilityPerformPress())
        XCTAssertEqual(store.intent?.prompt, "检查 alpha 登录")
        store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [b]))
        XCTAssertEqual(store.intent?.title, "发送给：登录")
        store.cancelIntent()
        XCTAssertEqual(try editor().string, "部署 beta")
        store.ingestSnapshot(both)
        store.selectSession("claude:1", acknowledge: false)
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
        let terminal = TestSupport.aggregate(id: "claude:a", harness: .claude, state: .error,
            reason: "tool_failed", cwd: "/tmp/a", title: "只读会话")
        let editor = TestSupport.aggregate(id: "codex:b", harness: .codex, state: .waitingInput,
            reason: "permission_approval", cwd: "/tmp/b", title: "编辑器")
        store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [terminal, editor]))
        store.harnessFilter = .codex
        let host = OffscreenViewHost(rootView: DashboardView(store: store, ui: DeckViewState(), editCommands: {}),
                                     size: DeckWindowLayout.minimumContentSize)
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
        await TestSupport.waitUntil { !router.jumpedSessionIDs.isEmpty }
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
            router: router,
            readStateStore: readStateStore,
            projects: [project]
        )

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: baseTimestamp,
            sessions: [
                TestSupport.aggregate(
                    id: "claude:err-jump",
                    harness: .claude,
                    state: .error,
                    reason: "tool_failed",
                    cwd: project.path,
                    title: "可跳转异常任务",
                    updatedAt: baseTimestamp
                ),
                TestSupport.aggregate(
                    id: "agy:fin-jump",
                    harness: .agy,
                    state: .finished,
                    reason: "turn_completed",
                    cwd: project.path,
                    title: "待验收完成任务",
                    updatedAt: baseTimestamp
                ),
                TestSupport.aggregate(
                    id: "codex:wait-jump",
                    harness: .codex,
                    state: .waitingInput,
                    reason: "permission_approval",
                    cwd: project.path,
                    title: "等待输入任务",
                    updatedAt: baseTimestamp
                ),
                TestSupport.aggregate(
                    id: "pi:901:err-readonly",
                    harness: .pi,
                    state: .error,
                    reason: "command_failed",
                    cwd: project.path,
                    title: "只读终端异常",
                    updatedAt: baseTimestamp
                )
            ]
        ))

        XCTAssertEqual(store.errorCount, 2)
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.pendingCount, 1)

        // Start with waitingInput selected so single-clicking error/finished cards switches selection.
        store.selectSession("codex:wait-jump", acknowledge: false)
        let ui = DeckViewState()
        let host = OffscreenViewHost(
            rootView: DashboardView(store: store, ui: ui, editCommands: {}),
            size: NSSize(width: 1040, height: 740),
            appearance: .aqua
        )
        defer { host.teardown() }

        func cardControl(sessionID: String) throws -> NSControl {
            try XCTUnwrap(
                host.accessibleControls().first {
                    $0.accessibilityIdentifier() == "session-deck-card-\(sessionID)"
                }
            )
        }

        // 1. Single-click on unseen error card selects for preview WITHOUT clearing unread or jumping.
        let errCardControl = try cardControl(sessionID: "claude:err-jump")
        host.sendClick(to: errCardControl, clickCount: 1)
        store.flushPersistence()

        XCTAssertEqual(store.selectedID, "claude:err-jump")
        XCTAssertEqual(store.errorCount, 2)
        XCTAssertEqual(store.sessions.first { $0.id == "claude:err-jump" }?.hasUnseenError, true)
        XCTAssertTrue(readStateStore.watermarks.isEmpty)
        XCTAssertTrue(router.jumpedSessionIDs.isEmpty)

        // 2. Single-click on unseen finished card selects for preview WITHOUT clearing unread or jumping.
        let finCardControl = try cardControl(sessionID: "agy:fin-jump")
        host.sendClick(to: finCardControl, clickCount: 1)
        store.flushPersistence()

        XCTAssertEqual(store.selectedID, "agy:fin-jump")
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.sessions.first { $0.id == "agy:fin-jump" }?.hasUnseenFinished, true)
        XCTAssertTrue(readStateStore.watermarks.isEmpty)
        XCTAssertTrue(router.jumpedSessionIDs.isEmpty)

        // 3. Inspector exposes explicit 「标为已验收」 for unseen finished session and clears it on press.
        let finSession = try XCTUnwrap(store.sessions.first { $0.id == "agy:fin-jump" })
        XCTAssertEqual(SessionInspectorPanel.explicitAcknowledgeTitle(for: finSession), "标为已验收")
        let markAcceptedBtn = try XCTUnwrap(
            host.findControl(exactLabel: "标为已验收", role: .button)
        )
        XCTAssertTrue(markAcceptedBtn.accessibilityPerformPress())
        host.pumpLayout()
        store.flushPersistence()

        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertEqual(store.sessions.first { $0.id == "agy:fin-jump" }?.hasUnseenFinished, false)
        XCTAssertNotNil(readStateStore.watermarks["agy:fin-jump"])
        XCTAssertNil(host.findControl(exactLabel: "标为已验收", role: .button))

        // 4. Status-only error card: double-click does NOT jump or falsely clear unread,
        //    and inspector still offers explicit 「标为已读」.
        let readonlyCardControl = try cardControl(sessionID: "pi:901:err-readonly")
        host.sendClick(to: readonlyCardControl, clickCount: 2)
        store.flushPersistence()

        XCTAssertEqual(store.selectedID, "pi:901:err-readonly")
        XCTAssertEqual(store.sessions.first { $0.id == "pi:901:err-readonly" }?.hasUnseenError, true)
        XCTAssertTrue(router.jumpedSessionIDs.isEmpty)

        let markReadBtn = try XCTUnwrap(
            host.findControl(exactLabel: "标为已读", role: .button)
        )
        XCTAssertTrue(markReadBtn.accessibilityPerformPress())
        host.pumpLayout()
        store.flushPersistence()

        XCTAssertEqual(store.sessions.first { $0.id == "pi:901:err-readonly" }?.hasUnseenError, false)
        XCTAssertNotNil(readStateStore.watermarks["pi:901:err-readonly"])
        XCTAssertEqual(store.errorCount, 1)

        // 5. Double-click on jumpable unseen error card jumps directly to Host AND clears unread.
        let jumpableErrCard = try cardControl(sessionID: "claude:err-jump")
        host.sendClick(to: jumpableErrCard, clickCount: 2)
        await TestSupport.waitUntil(timeout: .seconds(2)) {
            router.jumpedSessionIDs.contains("claude:err-jump")
        }
        store.flushPersistence()

        XCTAssertEqual(store.selectedID, "claude:err-jump")
        XCTAssertEqual(store.errorCount, 0)
        XCTAssertEqual(store.sessions.first { $0.id == "claude:err-jump" }?.hasUnseenError, false)
        XCTAssertNotNil(readStateStore.watermarks["claude:err-jump"])

        // 6. Clicking the card's progressive open-in-host button jumps & acknowledges unread state.
        var freshFinished = TestSupport.aggregate(
            id: "agy:fin-open-btn",
            harness: .agy,
            state: .finished,
            reason: "turn_completed",
            cwd: project.path,
            title: "卡片打开按钮测试",
            updatedAt: "2026-12-21T07:05:00.000Z"
        )
        freshFinished.instances[0].turnGeneration = 2
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T07:05:00.000Z",
            sessions: [
                TestSupport.aggregate(
                    id: "codex:wait-jump",
                    harness: .codex,
                    state: .waitingInput,
                    reason: "permission_approval",
                    cwd: project.path,
                    title: "等待输入任务",
                    updatedAt: baseTimestamp
                ),
                freshFinished
            ]
        ))
        // Single-click selects for preview (showing open button) without clearing unread finished.
        host.pumpLayout()
        let openBtnCard = try cardControl(sessionID: "agy:fin-open-btn")
        host.sendClick(to: openBtnCard, clickCount: 1)
        XCTAssertEqual(store.finishedCount, 1)
        let cardOpenBtn = try XCTUnwrap(
            host.findControl(exactLabel: "在 T3 中打开「卡片打开按钮测试」", role: .button)
        )
        XCTAssertTrue(cardOpenBtn.accessibilityPerformPress())
        await TestSupport.waitUntil(timeout: .seconds(2)) {
            router.jumpedSessionIDs.contains("agy:fin-open-btn")
        }
        store.flushPersistence()
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertNotNil(readStateStore.watermarks["agy:fin-open-btn"])

        // 7. Double-click on waitingInput card jumps to Host while preserving it in Attention Queue per rules.
        let waitSession = try XCTUnwrap(store.sessions.first { $0.id == "codex:wait-jump" })
        XCTAssertNil(SessionInspectorPanel.explicitAcknowledgeTitle(for: waitSession))
        let waitCard = try cardControl(sessionID: "codex:wait-jump")
        host.sendClick(to: waitCard, clickCount: 2)
        await TestSupport.waitUntil(timeout: .seconds(2)) {
            router.jumpedSessionIDs.contains("codex:wait-jump")
        }
        XCTAssertEqual(store.attentionQueue.map(\.id), ["codex:wait-jump"])
    }

    // MARK: - Slice 4: Narrow-Width Dashboard Toolbar (1040px & 900px) Single-Line Harness Pills

    func testDashboardHarnessFilterPillsStaySingleLineWithZeroWordWrapAt1040pxAnd900px() throws {
        let projectA = DeckProject(path: "/Users/dev/agent-deck")
        let projectB = DeckProject(path: "/Users/dev/long-workspace-repository-name")
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh"))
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
                TestSupport.aggregate(id: "claude:s1", harness: .claude, state: .waitingInput, reason: "approval", cwd: projectA.path, title: "Claude 会话", updatedAt: baseTimestamp),
                TestSupport.aggregate(id: "agy:s2", harness: .agy, state: .error, reason: "failed", cwd: projectA.path, title: "AGY 会话", updatedAt: baseTimestamp),
                TestSupport.aggregate(id: "codex:s3", harness: .codex, state: .working, reason: "running", cwd: projectB.path, title: "Codex 会话", updatedAt: baseTimestamp),
                TestSupport.aggregate(id: "pi:901:s4", harness: .pi, state: .finished, reason: "turn_completed", cwd: projectB.path, title: "Pi 会话", updatedAt: baseTimestamp),
                TestSupport.aggregate(id: "dsh:s5", harness: dsh, state: .idle, reason: "idle", cwd: projectA.path, title: "DSH 会话", updatedAt: baseTimestamp)
            ]
        ))

        let expectedPillIDs: [(id: String, title: String)] = [
            ("all", "全部"),
            ("agy", "AGY"),
            ("claude", "Claude"),
            ("codex", "Codex"),
            ("pi", "Pi"),
            ("dsh", "DSH Web")
        ]

        let singleLineTextMaxHeight: CGFloat = 19
        let singleLineControlMaxHeight: CGFloat = 28
        for windowSize in [NSSize(width: 1040, height: 740), NSSize(width: 900, height: 640)] {
            let ui = DeckViewState()
            let frameProbe = HarnessPillFrameProbe()
            let host = OffscreenViewHost(
                rootView: DashboardView(store: store, ui: ui, editCommands: {})
                    .onPreferenceChange(DashboardHarnessPillFramesKey.self) { frames in
                        frameProbe.frames = frames
                    },
                size: windowSize,
                appearance: .aqua
            )
            defer { host.teardown() }

            var pillRects: [(title: String, rect: NSRect)] = []
            for pill in expectedPillIDs {
                let control = try XCTUnwrap(
                    host.findControl(exactLabel: "筛选 Harness：\(pill.title)", role: .button),
                    "Expected harness filter pill control '\(pill.title)' at window width \(Int(windowSize.width))"
                )
                let controlRect = host.frameInHost(control)
                let textFrame = try XCTUnwrap(
                    frameProbe.frames[pill.id],
                    "Expected measured text frame for pill '\(pill.title)' at window width \(Int(windowSize.width))"
                )
                let naturalTextWidth = ceil((pill.title as NSString).size(withAttributes: [
                    .font: NSFont.systemFont(ofSize: DeckTypography.minimumMetadataSize, weight: .semibold)
                ]).width)

                XCTAssertLessThanOrEqual(
                    textFrame.height,
                    singleLineTextMaxHeight,
                    "Pill text '\(pill.title)' wrapped to multiple lines at \(Int(windowSize.width))px (text height \(textFrame.height) > \(singleLineTextMaxHeight))"
                )
                XCTAssertGreaterThanOrEqual(
                    textFrame.width,
                    naturalTextWidth - 1.5,
                    "Pill text '\(pill.title)' was squeezed or truncated at \(Int(windowSize.width))px (text width \(textFrame.width), natural \(naturalTextWidth))"
                )
                XCTAssertLessThanOrEqual(
                    controlRect.height,
                    singleLineControlMaxHeight,
                    "Pill control '\(pill.title)' height exceeded single-line cap at \(Int(windowSize.width))px (height \(controlRect.height))"
                )
                XCTAssertGreaterThanOrEqual(controlRect.height, DeckHitTarget.minimumSize)
                pillRects.append((pill.title, controlRect))
            }

            // All pills in the harness SegmentedPillBar must sit on the same horizontal row.
            let firstMidY = try XCTUnwrap(pillRects.first?.rect.midY)
            for entry in pillRects {
                XCTAssertEqual(
                    entry.rect.midY,
                    firstMidY,
                    accuracy: 2.0,
                    "Pill '\(entry.title)' must stay aligned on a single horizontal line at \(Int(windowSize.width))px"
                )
            }

            // Pressing the Claude pill activates the Claude harness filter cleanly.
            let claudePill = try XCTUnwrap(host.findControl(exactLabel: "筛选 Harness：Claude", role: .button))
            XCTAssertTrue(claudePill.accessibilityPerformPress())
            host.pumpLayout()
            XCTAssertEqual(store.harnessFilter, .claude)
            let allPill = try XCTUnwrap(host.findControl(exactLabel: "筛选 Harness：全部", role: .button))
            XCTAssertTrue(allPill.accessibilityPerformPress())
            host.pumpLayout()
            XCTAssertNil(store.harnessFilter)
        }
    }

    // MARK: - Menu Bar Popover Layout

    func testPopoverWorkspaceMenuLeadsWhenStatusFiltersAreHidden() throws {
        let project = DeckProject(path: "/Users/dev/agent-deck")
        let store = makeStore(projects: [project, DeckProject(path: "/Users/dev/other")])
        let interaction = PopoverInteractionModel()
        store.registerSurface(interaction)

        func showSession(_ state: DeckState) {
            store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [
                TestSupport.aggregate(id: "claude:layout", harness: .claude, state: state, cwd: project.path, title: "检查浮窗布局")
            ]))
        }

        showSession(.idle)
        let host = makePopoverHost(store: store, interaction: interaction, height: 320)
        defer { host.teardown() }

        func workspaceFrame() throws -> NSRect {
            let menu = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "全部工作区"))
            return host.window.convertFromScreen(menu.accessibilityFrame())
        }

        let width = host.window.contentLayoutRect.width
        XCTAssertLessThan(try workspaceFrame().maxX, width / 4)

        showSession(.working)
        host.pumpLayout()
        XCTAssertGreaterThan(try workspaceFrame().minX, width * 3 / 4)
    }

    func testPopoverKeepsHarnessLabelsVisibleAndTitlesAlignedAt376pt() throws {
        let project = DeckProject(path: "/Users/dev/example_monorepo")
        let oversized = try XCTUnwrap(DeckHarness(rawValue: String(repeating: "a", count: 32)))
        let harnesses: [DeckHarness] = [
            .agy, .codex, .claude,
            try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop")),
            try XCTUnwrap(DeckHarness(rawValue: "future-agent_2")),
            oversized
        ]
        let hosts = Dictionary(uniqueKeysWithValues: harnesses.map { harness in
            ("\(harness.id):layout", DeckHost.t3(T3ThreadIdentity(threadId: harness.id, workspaceRoot: project.path)))
        })
        let store = makeStore(hosts: hosts, projects: [project])
        let interaction = PopoverInteractionModel()
        let now = Date().ISO8601Format()

        func updateCodex(_ state: DeckState) {
            let sessions = harnesses.map { harness in
                TestSupport.aggregate(
                    id: "\(harness.id):layout",
                    harness: harness,
                    state: harness == .codex ? state : .working,
                    reason: harness == .codex && state == .finished ? "turn_completed" : "running",
                    cwd: project.path,
                    title: "\(harness.id) 检查长标题和工作区名称在菜单栏会话列表中的显示位置",
                    updatedAt: now
                )
            }
            store.ingestSnapshot(MonitorSnapshot(capturedAt: now, sessions: sessions))
            interaction.render(snapshot: store.surfaceSnapshot)
        }

        updateCodex(.working)
        let probe = PopoverRowLayoutProbe()
        let host = makePopoverHost(store: store, interaction: interaction, height: 540, probe: probe)
        defer { host.teardown() }

        var titleLeading: CGFloat?
        func checkRows() throws {
            host.pumpLayout()
            for harness in harnesses {
                let session = try XCTUnwrap(interaction.snapshot.sessions.first { $0.harness == harness })
                let button = try host.popoverButton(for: session)
                let (bounds, lines) = probe.row(for: button, in: host)
                let frames = lines.map(\.frame)
                let label = try XCTUnwrap(frames.min { $0.minX < $1.minX })
                // The long title starts the first line to the right of the tool name.
                let title = try XCTUnwrap(frames.filter { $0.minX > label.minX }.min {
                    ($0.minY, $0.minX) < ($1.minY, $1.minX)
                })
                let naturalWidth = (harness.shortLabel as NSString).size(withAttributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
                ]).width
                if harness == oversized {
                    XCTAssertLessThan(label.width, naturalWidth)
                    let status = try XCTUnwrap(lines.first {
                        $0.frame.minX > title.maxX && abs($0.frame.midY - title.midY) <= 1
                    })
                    XCTAssertLessThanOrEqual(status.frame.maxX, bounds.maxX + 1)
                    if let truncated = status.truncated { XCTAssertFalse(truncated) }
                } else {
                    XCTAssertEqual(label.width, naturalWidth, accuracy: 1, harness.shortLabel)
                }
                XCTAssertLessThan(label.maxX, title.minX, harness.shortLabel)
                // Leave room for at least ten 12 pt Chinese characters and an ellipsis, even with the command button.
                XCTAssertGreaterThanOrEqual(title.width, 132, harness.shortLabel)
                XCTAssertLessThanOrEqual(title.maxX, bounds.maxX, harness.shortLabel)
                if let titleLeading {
                    XCTAssertEqual(title.minX, titleLeading, accuracy: 1, harness.shortLabel)
                } else {
                    titleLeading = title.minX
                }
            }
        }

        try checkRows()
        updateCodex(.finished)
        try checkRows()

        store.acknowledgeSession("codex:layout")
        interaction.render(snapshot: store.surfaceSnapshot)
        let codex = try XCTUnwrap(interaction.snapshot.sessions.first { $0.id == "codex:layout" })
        XCTAssertEqual(codex.state, .finished)
        XCTAssertFalse(codex.hasUnseenFinished)
        try checkRows()

        // Focus shows the same quick-command button that consumes space on hover.
        interaction.focusedSessionID = "codex:layout"
        try checkRows()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "发送快捷命令").isEmpty)
    }

    func testPopoverQuietRowPrioritizesReadableTitleWidthAt376px() throws {
        let project = DeckProject(path: "/Users/dev/agent-deck")
        let mediumTitle = "统一主控制台状态术语与窄宽排版"
        let veryLongTitle = "统一主控制台与菜单栏浮窗状态术语统计及窄宽排版优化验证"
        let quietMedium = DeckSession(
            sessionId: "claude:quiet-medium",
            harness: .claude,
            state: .finished,
            reason: "turn_completed",
            title: mediumTitle,
            cwd: project.path,
            workspaceRoot: project.path,
            project: project,
            updatedAt: baseTimestamp,
            host: .t3(T3ThreadIdentity(threadId: "t3-q1", workspaceRoot: project.path)),
            hasUnseenFinished: false
        )
        let quietVeryLong = DeckSession(
            sessionId: "agy:quiet-verylong",
            harness: .agy,
            state: .finished,
            reason: "turn_completed",
            title: veryLongTitle,
            cwd: project.path,
            workspaceRoot: project.path,
            project: project,
            updatedAt: baseTimestamp,
            host: .vscode(workspacePath: project.path),
            hasUnseenFinished: false
        )
        let quietShort = DeckSession(
            sessionId: "codex:quiet-short",
            harness: .codex,
            state: .idle,
            reason: "idle",
            title: "修 lint",
            cwd: project.path,
            workspaceRoot: project.path,
            project: project,
            updatedAt: baseTimestamp,
            host: .cursor(workspacePath: project.path)
        )

        let snapshot = DeckSurfaceSnapshot(sessions: [quietMedium, quietVeryLong, quietShort], attentionQueue: [])
        let mediumItem = snapshot.projectedItem(for: quietMedium)
        let veryLongItem = snapshot.projectedItem(for: quietVeryLong)
        let shortItem = snapshot.projectedItem(for: quietShort)
        XCTAssertEqual(mediumItem.subtitle, "agent-deck · T3")
        XCTAssertEqual(veryLongItem.subtitle, "agent-deck · VS Code")
        XCTAssertEqual(shortItem.subtitle, "agent-deck · Cursor")

        let layoutProbe = PopoverRowLayoutProbe()
        let host = OffscreenViewHost(
            rootView: VStack(spacing: 4) {
                PopoverSessionRow(
                    item: mediumItem,
                    emphasized: false,
                    focused: false,
                    drawerOpen: false,
                    canSendCommand: true,
                    onOpenSession: {},
                    onToggleQuickCommands: {},
                    onInspect: {},
                    onToggleFavorite: {}
                )
                PopoverSessionRow(
                    item: veryLongItem,
                    emphasized: false,
                    focused: false,
                    drawerOpen: false,
                    canSendCommand: false,
                    onOpenSession: {},
                    onToggleQuickCommands: {},
                    onInspect: {},
                    onToggleFavorite: {}
                )
                PopoverSessionRow(
                    item: shortItem,
                    emphasized: false,
                    focused: false,
                    drawerOpen: false,
                    canSendCommand: false,
                    onOpenSession: {},
                    onToggleQuickCommands: {},
                    onInspect: {},
                    onToggleFavorite: {}
                )
            }
            .padding(.horizontal, 12)
            .frame(width: 376)
            .onPreferenceChange(PopoverRowTitleWidthKey.self) { widths in
                layoutProbe.titleWidths = widths
            },
            size: NSSize(width: 376, height: 180),
            appearance: .aqua
        )
        defer { host.teardown() }

        let measuredMediumWidth = try XCTUnwrap(layoutProbe.titleWidths[mediumItem.id])
        let mediumNaturalWidth = ceil((mediumTitle as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .regular)
        ]).width)
        XCTAssertGreaterThanOrEqual(
            measuredMediumWidth,
            mediumNaturalWidth - 1.0,
            "15-char title must render completely without truncation at 376px (measured \(measuredMediumWidth), natural \(mediumNaturalWidth))"
        )

        let measuredVeryLongWidth = try XCTUnwrap(layoutProbe.titleWidths[veryLongItem.id])
        XCTAssertGreaterThanOrEqual(
            measuredVeryLongWidth,
            200,
            "Long title at 376px must claim the full middle column width (>= 200pt) instead of splitting width with workspace subtitle (measured \(measuredVeryLongWidth))"
        )

        // Also verify quiet row title readability inside the full 376px MenuBarPopoverView container.
        let popoverStore = makeStore(
            hosts: [
                "claude:quiet-medium": .t3(T3ThreadIdentity(threadId: "t3-q1", workspaceRoot: project.path)),
                "agy:quiet-verylong": .vscode(workspacePath: project.path)
            ],
            projects: [project]
        )
        popoverStore.ingestSnapshot(MonitorSnapshot(
            capturedAt: baseTimestamp,
            sessions: [
                TestSupport.aggregate(id: "claude:quiet-medium", harness: .claude, state: .finished, reason: "turn_completed", cwd: project.path, title: mediumTitle, updatedAt: baseTimestamp),
                TestSupport.aggregate(id: "agy:quiet-verylong", harness: .agy, state: .finished, reason: "turn_completed", cwd: project.path, title: veryLongTitle, updatedAt: baseTimestamp)
            ]
        ))
        popoverStore.acknowledgeSession("claude:quiet-medium")
        popoverStore.acknowledgeSession("agy:quiet-verylong")
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: popoverStore.surfaceSnapshot)
        let fullPopoverProbe = PopoverRowLayoutProbe()
        let fullPopoverHost = makePopoverHost(
            store: popoverStore, interaction: interaction, height: 460, probe: fullPopoverProbe
        )
        defer { fullPopoverHost.teardown() }

        let fullPopoverLongWidth = try XCTUnwrap(fullPopoverProbe.titleWidths["agy:quiet-verylong"])
        XCTAssertGreaterThanOrEqual(
            fullPopoverLongWidth,
            200,
            "Full 376px MenuBarPopoverView quiet row must give long titles >= 200pt width (got \(fullPopoverLongWidth))"
        )
    }
}

@MainActor
private final class InspectorMetadataProbe {
    var latest: SessionInspectorSourceMetadata?
}

@MainActor
private final class HarnessPillFrameProbe {
    var frames: [String: CGRect] = [:]
}
