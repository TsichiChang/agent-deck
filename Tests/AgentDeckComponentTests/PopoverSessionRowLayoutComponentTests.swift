@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import SwiftUI
import XCTest

@MainActor
final class PopoverSessionRowLayoutComponentTests: XCTestCase {
    private let baseTimestamp = "2026-12-21T07:00:00.000Z"

    // MARK: - Popover Session Row Layout (from PopoverSessionRowLayoutTests, 8 tests)

    func testRowSpacingIsUniformWithinAndBetweenAttentionAndWorkingGroups() throws {
        let pending = ["验收一", "验收二"].map { title in
            var task = session(title, workspace: "app")
            task.hasUnseenFinished = true
            return task
        }
        let working = ["执行一", "执行二"].map { session($0, workspace: "app", state: .working) }
        let sessions = pending + working
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: DeckSurfaceSnapshot(sessions: sessions, attentionQueue: pending))
        let host = makeDashboardPopoverHost(interaction: interaction)
        defer { host.teardown() }

        let rows = try sessions.map { try host.dashboardPopoverButton(for: $0).accessibilityFrame() }
        let betweenGroups = rows[1].minY - rows[2].maxY
        XCTAssertGreaterThan(betweenGroups, 0)
        XCTAssertEqual(rows[0].minY - rows[1].maxY, betweenGroups, accuracy: 0.5)
        XCTAssertEqual(rows[2].minY - rows[3].maxY, betweenGroups, accuracy: 0.5)
    }

    func testShortAndLongRowsKeepTheWorkingRowHeightAt376pt() throws {
        let short = session("短标题", workspace: "app")
        let long = session(String(repeating: "长标题", count: 12), workspace: String(repeating: "monorepo", count: 8))
        let working = session("正在执行", workspace: "agent-deck", state: .working)
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: DeckSurfaceSnapshot(sessions: [short, long, working], attentionQueue: []))
        let host = makeDashboardPopoverHost(interaction: interaction)
        defer { host.teardown() }

        func row(_ session: DeckSession) throws -> CGRect {
            try host.dashboardPopoverButton(for: session).accessibilityFrame()
        }
        let reference = try row(working)
        XCTAssertGreaterThan(reference.height, 24)
        XCTAssertEqual(try row(short).height, reference.height, accuracy: 1.0)
        XCTAssertEqual(try row(long).height, reference.height, accuracy: 1.0)
        let middle = try row(long).midY
        XCTAssertEqual(try row(short).midY - middle, middle - reference.midY, accuracy: 1.0)
    }

    func testActivitySummaryKeepsTwoLinesWhileErrorDetailsRemainVisible() throws {
        let plain = session("普通任务", workspace: "app", state: .working)
        var working = session("编译任务", workspace: "app", state: .working)
        working.summary = "正在生成资源"
        var finished = session("打包任务", workspace: "app")
        finished.summary = "产物已生成"
        var error = session("发布任务", workspace: "app", state: .error)
        error.summary = "签名失败"
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: DeckSurfaceSnapshot(
            sessions: [plain, working, finished, error], attentionQueue: [error]
        ))
        let host = makeDashboardPopoverHost(interaction: interaction)
        defer { host.teardown() }

        let height = try host.dashboardPopoverButton(for: plain).accessibilityFrame().height
        for task in [working, finished] {
            XCTAssertEqual(try host.dashboardPopoverButton(for: task).accessibilityFrame().height, height, accuracy: 1.0, task.title)
        }
        let errorButton = try host.dashboardPopoverButton(for: error)
        XCTAssertGreaterThan(errorButton.accessibilityFrame().height, height)
        XCTAssertTrue(try XCTUnwrap(errorButton.accessibilityLabel()).contains("签名失败"))
    }

    /// Removes self-height comparison of the `timeOnly` baseline row per docs/test-suite-review.md (#83 dup reduction #3).
    /// Preserves absence-of-separator (`·`) checks on all 3 rows and height comparison of `[workspaceOnly, neither]` vs `reference`.
    func testMissingMetadataOmitsSeparatorsWithoutCollapsingSecondLine() throws {
        let timeOnly = session("app", workspace: "app")
        var workspaceOnly = session("build", workspace: "repo")
        workspaceOnly.updatedAt = ""
        var neither = session("docs", workspace: "docs")
        neither.updatedAt = ""
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: DeckSurfaceSnapshot(sessions: [timeOnly, workspaceOnly, neither], attentionQueue: []))
        let host = makeDashboardPopoverHost(interaction: interaction)
        defer { host.teardown() }

        let reference = try host.dashboardPopoverButton(for: timeOnly)
        let referenceLabel = try XCTUnwrap(reference.accessibilityLabel())
        XCTAssertTrue(referenceLabel.contains("刚刚"))
        XCTAssertFalse(referenceLabel.contains("·"))

        let workspaceButton = try host.dashboardPopoverButton(for: workspaceOnly)
        XCTAssertTrue(try XCTUnwrap(workspaceButton.accessibilityLabel()).contains("repo"))

        let referenceHeight = reference.accessibilityFrame().height
        for row in [workspaceOnly, neither] {
            let element = try host.dashboardPopoverButton(for: row)
            XCTAssertFalse(try XCTUnwrap(element.accessibilityLabel()).contains("·"))
            XCTAssertEqual(element.accessibilityFrame().height, referenceHeight, accuracy: 1.0)
        }
    }

    func testWorkingStatusAndRelativeTimeRemainVisibleBesideLongText() throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("Text.Layout.isTruncated requires macOS 15") }
        let working = session(
            String(repeating: "任务", count: 20),
            workspace: String(repeating: "monorepo", count: 8),
            state: .working
        )
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: DeckSurfaceSnapshot(sessions: [working], attentionQueue: []))
        let probe = DashboardPopoverRowLayoutProbe()
        let host = makeDashboardPopoverHost(interaction: interaction, probe: probe)
        defer { host.teardown() }
        let button = try host.dashboardPopoverButton(for: working)
        let label = try XCTUnwrap(button.accessibilityLabel())
        let status = try XCTUnwrap(label.range(of: "工作中"))
        let workspace = try XCTUnwrap(label.range(of: "monorepo"))
        XCTAssertLessThan(status.lowerBound, workspace.lowerBound)
        XCTAssertEqual(label.components(separatedBy: "刚刚").count, 2)
        let (frame, row) = probe.row(for: button, in: host)
        let clipped = row.filter { $0.truncated == true }.sorted { $0.frame.minY < $1.frame.minY }
        XCTAssertEqual(clipped.count, 2, "Only title and workspace should truncate: \(row)")
        let title = try XCTUnwrap(clipped.first?.frame)
        let subtitle = try XCTUnwrap(clipped.last?.frame)
        XCTAssertLessThan(title.maxY, subtitle.minY)
        XCTAssertEqual(title.minX, subtitle.minX, accuracy: 1)
        for text in [title, subtitle] {
            let suffix = try XCTUnwrap(row.first {
                $0.frame.minX > text.maxX && abs($0.frame.midY - text.midY) <= 1
            }, "Missing status or time beside \(text): \(row)")
            XCTAssertEqual(suffix.truncated, false)
            XCTAssertLessThanOrEqual(suffix.frame.maxX, frame.maxX + 1)
        }
    }

    func testBareExitShowsAndAnnouncesUnknownInsteadOfACompletionMark() throws {
        var task = session("打包任务", workspace: "app")
        task.reason = "exited"
        try assertInactiveStatus("状态未知", for: task)
    }

    func testCancellationAndInterruptionShowAndAnnounceCancellationInsteadOfACompletionMark() throws {
        var cancelled = session("编译任务", workspace: "app")
        cancelled.reason = "cancelled"
        try assertInactiveStatus("已取消", for: cancelled)

        let interrupted = DashboardHostTestHelpers.aggregate(
            id: "codex:task", harness: TestHarnessFixtures.codex, state: .idle, reason: "user_interrupted",
            cwd: "/tmp/app", title: "发布任务"
        )
        try assertInactiveStatus("已取消", for: DeckSession(aggregate: interrupted, projects: []))
    }

    private func assertInactiveStatus(_ expected: String, for task: DeckSession) throws {
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: DeckSurfaceSnapshot(sessions: [task], attentionQueue: []))
        let probe = DashboardPopoverRowLayoutProbe()
        let host = makeDashboardPopoverHost(interaction: interaction, probe: probe)
        defer { host.teardown() }

        let signal = DeckSessionSignal(session: task)
        XCTAssertEqual(signal.compactLabel, expected)
        XCTAssertEqual(signal.detailLabel, expected)
        let button = try host.dashboardPopoverButton(for: task)
        let label = try XCTUnwrap(button.accessibilityLabel())
        XCTAssertTrue(label.contains(expected), label)
        XCTAssertFalse(label.contains("已完成") || label.contains("已读") || label.contains("待验收"), label)
        let lines = probe.row(for: button, in: host).lines
        let top = try XCTUnwrap(lines.map { $0.frame.midY }.min())
        XCTAssertGreaterThanOrEqual(lines.filter { abs($0.frame.midY - top) < 3 }.count, 2, "\(lines)")
    }

    /// Preserves all post-action height measurements (after pending, read, focus, expand quick commands, and waitingInput)
    /// per docs/test-suite-review.md preserved scenario #4.
    func testCompletionAndFocusKeepTheSameHeightAndSessionDetails() throws {
        var task = session("修复测试", workspace: "app", state: .working)
        task.host = .t3(T3ThreadIdentity(threadId: "fork", forkedFromThreadId: "base", forkedFromTitle: "原任务"))
        var other = session("其他会话", workspace: "app")
        other.host = .cursor(workspacePath: other.cwd)
        let interaction = PopoverInteractionModel()
        func render() {
            interaction.render(snapshot: DeckSurfaceSnapshot(
                sessions: [task, other], attentionQueue: task.requiresAttention ? [task] : [],
                anchorLabelsBySessionID: [task.id: ["入口"]], favoriteSessionIDs: [task.id]
            ))
        }
        render()
        let host = makeDashboardPopoverHost(interaction: interaction)
        defer { host.teardown() }

        func height(status: String) throws -> CGFloat {
            host.pumpLayout()
            let button = try host.dashboardPopoverButton(for: task)
            let label = try XCTUnwrap(button.accessibilityLabel())
            for part in [status, "入口", "已置顶", "分支 · 来自 原任务 · app · T3", "刚刚"] {
                XCTAssertTrue(label.contains(part), "Missing \(part) in \(label)")
            }
            return button.accessibilityFrame().height
        }

        let workingHeight = try height(status: "工作中")
        task.state = .finished
        task.hasUnseenFinished = true
        render()
        XCTAssertEqual(try height(status: "待验收"), workingHeight, accuracy: 0.5)
        task.hasUnseenFinished = false
        render()
        XCTAssertEqual(try height(status: "已完成（已读）"), workingHeight, accuracy: 0.5)
        interaction.focusedSessionID = task.id
        XCTAssertEqual(try height(status: "已完成（已读）"), workingHeight, accuracy: 0.5)
        XCTAssertNotNil(host.findControl(exactLabel: "向「修复测试」发送快捷命令", role: .button))
        interaction.toggleQuickCommands(for: task.id)
        XCTAssertEqual(try height(status: "已完成（已读）"), workingHeight, accuracy: 0.5)
        XCTAssertNotNil(host.findControl(exactLabel: "收起「修复测试」快捷命令", role: .button))

        interaction.toggleQuickCommands(for: task.id)
        task.state = .waitingInput
        task.pendingBlockers = [MonitorPendingBlocker(blockerId: "b", kind: "permission_approval", summary: "确认写入文件")]
        render()
        XCTAssertGreaterThan(try height(status: "等待回复 1"), workingHeight)
        XCTAssertFalse(host.findAccessibilityElements(role: .button, labelContains: "确认写入文件").isEmpty)
    }

    // MARK: - Popover Workspace Menu & Quiet Row Width (from DashboardConsistencyAndLayoutTests, 3 tests)

    func testPopoverWorkspaceMenuLeadsWhenStatusFiltersAreHidden() throws {
        let project = DeckProject(path: "/Users/dev/agent-deck")
        let store = LayeredStoreFactory.makeIsolatedStore(projects: [project, DeckProject(path: "/Users/dev/other")])
        let interaction = PopoverInteractionModel()
        store.registerSurface(interaction)

        func showSession(_ state: DeckState) {
            store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:layout", harness: TestHarnessFixtures.claude, state: state, cwd: project.path, title: "检查浮窗布局")
            ]))
        }

        showSession(.idle)
        let host = makeDashboardPopoverHost(store: store, interaction: interaction, height: 320)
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
            TestHarnessFixtures.agy, TestHarnessFixtures.codex, TestHarnessFixtures.claude,
            try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop")),
            try XCTUnwrap(DeckHarness(rawValue: "future-agent_2")),
            oversized
        ]
        let hosts = Dictionary(uniqueKeysWithValues: harnesses.map { harness in
            ("\(harness.id):layout", DeckHost.t3(T3ThreadIdentity(threadId: harness.id, workspaceRoot: project.path)))
        })
        let store = LayeredStoreFactory.makeIsolatedStore(hosts: hosts, projects: [project])
        let interaction = PopoverInteractionModel()
        let now = Date().ISO8601Format()

        func updateCodex(_ state: DeckState) {
            let sessions = harnesses.map { harness in
                DashboardHostTestHelpers.aggregate(
                    id: "\(harness.id):layout",
                    harness: harness,
                    state: harness == TestHarnessFixtures.codex ? state : .working,
                    reason: harness == TestHarnessFixtures.codex && state == .finished ? "turn_completed" : "running",
                    cwd: project.path,
                    title: "\(harness.id) 检查长标题和工作区名称在菜单栏会话列表中的显示位置",
                    updatedAt: now
                )
            }
            store.ingestSnapshot(MonitorSnapshot(capturedAt: now, sessions: sessions))
            interaction.render(snapshot: store.surfaceSnapshot)
        }

        updateCodex(.working)
        let probe = DashboardPopoverRowLayoutProbe()
        let host = makeDashboardPopoverHost(store: store, interaction: interaction, height: 540, probe: probe)
        defer { host.teardown() }

        var titleLeading: CGFloat?
        func checkRows() throws {
            host.pumpLayout()
            for harness in harnesses {
                let session = try XCTUnwrap(interaction.snapshot.sessions.first { $0.harness == harness })
                let button = try host.dashboardPopoverButton(for: session)
                let (bounds, lines) = probe.row(for: button, in: host)
                let frames = lines.map(\.frame)
                let label = try XCTUnwrap(frames.min { $0.minX < $1.minX })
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

        store.acknowledgeSession("t3:codex")
        interaction.render(snapshot: store.surfaceSnapshot)
        let codex = try XCTUnwrap(interaction.snapshot.sessions.first { $0.id == "t3:codex" })
        XCTAssertEqual(codex.state, .finished)
        XCTAssertFalse(codex.hasUnseenFinished)
        try checkRows()

        interaction.focusedSessionID = "t3:codex"
        try checkRows()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "发送快捷命令").isEmpty)
    }

    func testPopoverQuietRowPrioritizesReadableTitleWidthAt376px() throws {
        let project = DeckProject(path: "/Users/dev/agent-deck")
        let mediumTitle = "统一主控制台状态术语与窄宽排版"
        let veryLongTitle = "统一主控制台与菜单栏浮窗状态术语统计及窄宽排版优化验证"
        let quietMedium = DeckSession(
            sessionId: "claude:quiet-medium", harness: TestHarnessFixtures.claude, state: .finished,
            reason: "turn_completed", title: mediumTitle, cwd: project.path, workspaceRoot: project.path,
            project: project, updatedAt: baseTimestamp,
            host: .t3(T3ThreadIdentity(threadId: "t3-q1", workspaceRoot: project.path)), hasUnseenFinished: false
        )
        let quietVeryLong = DeckSession(
            sessionId: "agy:quiet-verylong", harness: TestHarnessFixtures.agy, state: .finished,
            reason: "turn_completed", title: veryLongTitle, cwd: project.path, workspaceRoot: project.path,
            project: project, updatedAt: baseTimestamp, host: .vscode(workspacePath: project.path), hasUnseenFinished: false
        )
        let quietShort = DeckSession(
            sessionId: "codex:quiet-short", harness: TestHarnessFixtures.codex, state: .idle,
            reason: "idle", title: "修 lint", cwd: project.path, workspaceRoot: project.path,
            project: project, updatedAt: baseTimestamp, host: .cursor(workspacePath: project.path)
        )

        let snapshot = DeckSurfaceSnapshot(sessions: [quietMedium, quietVeryLong, quietShort], attentionQueue: [])
        let mediumItem = snapshot.projectedItem(for: quietMedium)
        let veryLongItem = snapshot.projectedItem(for: quietVeryLong)
        let shortItem = snapshot.projectedItem(for: quietShort)
        XCTAssertEqual(mediumItem.subtitle, "agent-deck · T3")
        XCTAssertEqual(veryLongItem.subtitle, "agent-deck · VS Code")
        XCTAssertEqual(shortItem.subtitle, "agent-deck · Cursor")

        let layoutProbe = DashboardPopoverRowLayoutProbe()
        let host = OffscreenViewHost(
            rootView: VStack(spacing: 4) {
                PopoverSessionRow(item: mediumItem, emphasized: false, focused: false, drawerOpen: false, canSendCommand: true, onOpenSession: {}, onToggleQuickCommands: {}, onInspect: {}, onToggleFavorite: {})
                PopoverSessionRow(item: veryLongItem, emphasized: false, focused: false, drawerOpen: false, canSendCommand: false, onOpenSession: {}, onToggleQuickCommands: {}, onInspect: {}, onToggleFavorite: {})
                PopoverSessionRow(item: shortItem, emphasized: false, focused: false, drawerOpen: false, canSendCommand: false, onOpenSession: {}, onToggleQuickCommands: {}, onInspect: {}, onToggleFavorite: {})
            }
            .padding(.horizontal, 12)
            .frame(width: 376)
            .onPreferenceChange(PopoverRowTitleWidthKey.self) { widths in layoutProbe.titleWidths = widths },
            size: NSSize(width: 376, height: 180), appearance: .aqua
        )
        defer { host.teardown() }

        let measuredMediumWidth = try XCTUnwrap(layoutProbe.titleWidths[mediumItem.id])
        let mediumNaturalWidth = ceil((mediumTitle as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .regular)]).width)
        XCTAssertGreaterThanOrEqual(measuredMediumWidth, mediumNaturalWidth - 1.0)

        let measuredVeryLongWidth = try XCTUnwrap(layoutProbe.titleWidths[veryLongItem.id])
        XCTAssertGreaterThanOrEqual(measuredVeryLongWidth, 200)

        let popoverStore = LayeredStoreFactory.makeIsolatedStore(
            hosts: [
                "claude:quiet-medium": .t3(T3ThreadIdentity(threadId: "t3-q1", workspaceRoot: project.path)),
                "agy:quiet-verylong": .vscode(workspacePath: project.path)
            ],
            projects: [project]
        )
        popoverStore.ingestSnapshot(MonitorSnapshot(
            capturedAt: baseTimestamp,
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:quiet-medium", harness: TestHarnessFixtures.claude, state: .finished, reason: "turn_completed", cwd: project.path, title: mediumTitle, updatedAt: baseTimestamp),
                DashboardHostTestHelpers.aggregate(id: "agy:quiet-verylong", harness: TestHarnessFixtures.agy, state: .finished, reason: "turn_completed", cwd: project.path, title: veryLongTitle, updatedAt: baseTimestamp)
            ]
        ))
        popoverStore.acknowledgeSession("claude:quiet-medium")
        popoverStore.acknowledgeSession("agy:quiet-verylong")
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: popoverStore.surfaceSnapshot)
        let fullPopoverProbe = DashboardPopoverRowLayoutProbe()
        let fullPopoverHost = makeDashboardPopoverHost(store: popoverStore, interaction: interaction, height: 460, probe: fullPopoverProbe)
        defer { fullPopoverHost.teardown() }

        let fullPopoverLongWidth = try XCTUnwrap(fullPopoverProbe.titleWidths["agy:quiet-verylong"])
        XCTAssertGreaterThanOrEqual(fullPopoverLongWidth, 200)
    }

    // MARK: - Helper

    private func session(_ title: String, workspace: String, state: DeckState = .finished) -> DeckSession {
        let path = "/Users/dev/\(workspace)"
        return DeckSession(
            sessionId: "codex:\(title)", harness: TestHarnessFixtures.codex, state: state, title: title,
            cwd: path, project: DeckProject(path: path), updatedAt: ISO8601DateFormatter().string(from: Date()),
            host: .t3(T3ThreadIdentity(threadId: title, workspaceRoot: path)), hasUnseenFinished: false
        )
    }
}
