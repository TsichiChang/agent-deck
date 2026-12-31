@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import XCTest

@MainActor
final class PopoverSessionRowLayoutTests: XCTestCase {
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
        let host = makePopoverHost(interaction: interaction)
        defer { host.teardown() }

        let rows = try sessions.map { try host.popoverButton(for: $0).accessibilityFrame() }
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
        let host = makePopoverHost(interaction: interaction)
        defer { host.teardown() }

        func row(_ session: DeckSession) throws -> CGRect {
            try host.popoverButton(for: session).accessibilityFrame()
        }
        let reference = try row(working)
        XCTAssertGreaterThan(reference.height, 24)
        XCTAssertEqual(try row(short).height, reference.height, accuracy: 0.5)
        XCTAssertEqual(try row(long).height, reference.height, accuracy: 0.5)
        let middle = try row(long).midY
        XCTAssertEqual(try row(short).midY - middle, middle - reference.midY, accuracy: 0.5)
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
        let host = makePopoverHost(interaction: interaction)
        defer { host.teardown() }

        let height = try host.popoverButton(for: plain).accessibilityFrame().height
        for task in [working, finished] {
            XCTAssertEqual(try host.popoverButton(for: task).accessibilityFrame().height, height, accuracy: 0.5, task.title)
        }
        let errorButton = try host.popoverButton(for: error)
        XCTAssertGreaterThan(errorButton.accessibilityFrame().height, height)
        XCTAssertTrue(try XCTUnwrap(errorButton.accessibilityLabel()).contains("签名失败"))
    }

    func testMissingMetadataOmitsSeparatorsWithoutCollapsingSecondLine() throws {
        let timeOnly = session("app", workspace: "app")
        var workspaceOnly = session("build", workspace: "repo")
        workspaceOnly.updatedAt = ""
        var neither = session("docs", workspace: "docs")
        neither.updatedAt = ""
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: DeckSurfaceSnapshot(sessions: [timeOnly, workspaceOnly, neither], attentionQueue: []))
        let host = makePopoverHost(interaction: interaction)
        defer { host.teardown() }
        let reference = try host.popoverButton(for: timeOnly)
        XCTAssertTrue(try XCTUnwrap(reference.accessibilityLabel()).contains("刚刚"))
        XCTAssertTrue(try XCTUnwrap(host.popoverButton(for: workspaceOnly).accessibilityLabel()).contains("repo"))
        for session in [timeOnly, workspaceOnly, neither] {
            let element = try host.popoverButton(for: session)
            XCTAssertFalse(try XCTUnwrap(element.accessibilityLabel()).contains("·"))
            XCTAssertEqual(element.accessibilityFrame().height, reference.accessibilityFrame().height, accuracy: 0.5)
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
        let probe = PopoverRowLayoutProbe()
        let host = makePopoverHost(interaction: interaction, probe: probe)
        defer { host.teardown() }
        let button = try host.popoverButton(for: working)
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

        let interrupted = TestSupport.aggregate(
            id: "codex:task", harness: .codex, state: .idle, reason: "user_interrupted",
            cwd: "/tmp/app", title: "发布任务"
        )
        try assertInactiveStatus("已取消", for: DeckSession(aggregate: interrupted, projects: []))
    }

    private func assertInactiveStatus(_ expected: String, for task: DeckSession) throws {
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: DeckSurfaceSnapshot(sessions: [task], attentionQueue: []))
        let probe = PopoverRowLayoutProbe()
        let host = makePopoverHost(interaction: interaction, probe: probe)
        defer { host.teardown() }

        let signal = DeckSessionSignal(session: task)
        XCTAssertEqual(signal.compactLabel, expected)
        XCTAssertEqual(signal.detailLabel, expected)
        let button = try host.popoverButton(for: task)
        let label = try XCTUnwrap(button.accessibilityLabel())
        XCTAssertTrue(label.contains(expected), label)
        XCTAssertFalse(label.contains("已完成") || label.contains("已读") || label.contains("待验收"), label)
        let lines = probe.row(for: button, in: host).lines
        // A checkmark has no text layout. Require visible text beside the title.
        let top = try XCTUnwrap(lines.map { $0.frame.midY }.min())
        XCTAssertGreaterThanOrEqual(lines.filter { abs($0.frame.midY - top) < 3 }.count, 2, "\(lines)")
    }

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
        let host = makePopoverHost(interaction: interaction)
        defer { host.teardown() }

        func height(status: String) throws -> CGFloat {
            host.pumpLayout()
            let button = try host.popoverButton(for: task)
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

    private func session(_ title: String, workspace: String, state: DeckState = .finished) -> DeckSession {
        let path = "/Users/dev/\(workspace)"
        return DeckSession(
            sessionId: "codex:\(title)", harness: .codex, state: state, title: title,
            cwd: path, project: DeckProject(path: path), updatedAt: ISO8601DateFormatter().string(from: Date()),
            host: .t3(T3ThreadIdentity(threadId: title, workspaceRoot: path)), hasUnseenFinished: false
        )
    }
}
