@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import SwiftUI
import XCTest

@MainActor
final class PopoverSessionRowLayoutTests: XCTestCase {
    func testShortAndLongRowsKeepTheWorkingRowHeightAt376pt() throws {
        let short = session("短标题", workspace: "app")
        let long = session(String(repeating: "长标题", count: 12), workspace: String(repeating: "monorepo", count: 8))
        let working = session("正在执行", workspace: "agent-deck", state: .working)
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: DeckSurfaceSnapshot(sessions: [short, long, working], attentionQueue: []))
        let host = makePopover(interaction)
        defer { host.teardown() }

        func row(_ session: DeckSession) throws -> CGRect {
            try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: session.title).first)
                .accessibilityFrame()
        }
        let reference = try row(working)
        XCTAssertGreaterThan(reference.height, 24)
        XCTAssertEqual(try row(short).height, reference.height, accuracy: 0.5)
        XCTAssertEqual(try row(long).height, reference.height, accuracy: 0.5)
        let middle = try row(long).midY
        XCTAssertEqual(try row(short).midY - middle, middle - reference.midY, accuracy: 0.5)
    }

    func testMissingMetadataOmitsSeparatorsWithoutCollapsingSecondLine() throws {
        let timeOnly = session("app", workspace: "app")
        var workspaceOnly = session("build", workspace: "repo")
        workspaceOnly.updatedAt = ""
        var neither = session("docs", workspace: "docs")
        neither.updatedAt = ""
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: DeckSurfaceSnapshot(sessions: [timeOnly, workspaceOnly, neither], attentionQueue: []))
        let host = makePopover(interaction)
        defer { host.teardown() }
        func button(_ session: DeckSession) throws -> OffscreenAccessibilityElement {
            try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: session.title).first)
        }
        let reference = try button(timeOnly)
        XCTAssertTrue(try XCTUnwrap(reference.accessibilityLabel()).contains("刚刚"))
        XCTAssertTrue(try XCTUnwrap(button(workspaceOnly).accessibilityLabel()).contains("repo"))
        for session in [timeOnly, workspaceOnly, neither] {
            let element = try button(session)
            XCTAssertFalse(try XCTUnwrap(element.accessibilityLabel()).contains("·"))
            XCTAssertEqual(element.accessibilityFrame().height, reference.accessibilityFrame().height, accuracy: 0.5)
        }
    }

    func testWorkingStatusAndRelativeTimeRemainVisibleBesideLongText() throws {
        guard #available(macOS 15.0, *) else { throw XCTSkip("Text.LayoutKey requires macOS 15") }
        let working = session(
            String(repeating: "任务", count: 20),
            workspace: String(repeating: "monorepo", count: 8),
            state: .working
        )
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: DeckSurfaceSnapshot(sessions: [working], attentionQueue: []))
        let host = makePopover(interaction)
        defer { host.teardown() }
        let button = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: working.title).first)
        let label = try XCTUnwrap(button.accessibilityLabel())
        let status = try XCTUnwrap(label.range(of: "工作中"))
        let workspace = try XCTUnwrap(label.range(of: "monorepo"))
        XCTAssertLessThan(status.lowerBound, workspace.lowerBound)
        XCTAssertEqual(label.components(separatedBy: "刚刚").count, 2)
        let frame = host.controller.view.convert(host.window.convertFromScreen(button.accessibilityFrame()), from: nil)
        let row = lines.filter { frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        let clipped = row.filter(\.truncated).sorted { $0.frame.minY < $1.frame.minY }
        XCTAssertEqual(clipped.count, 2, "Only title and workspace should truncate: \(row)")
        let title = try XCTUnwrap(clipped.first?.frame)
        let subtitle = try XCTUnwrap(clipped.last?.frame)
        XCTAssertLessThan(title.maxY, subtitle.minY)
        XCTAssertEqual(title.minX, subtitle.minX, accuracy: 1)
        for text in [title, subtitle] {
            let suffix = try XCTUnwrap(row.first {
                $0.frame.minX > text.maxX && abs($0.frame.midY - text.midY) <= 1
            }, "Missing status or time beside \(text): \(row)")
            XCTAssertFalse(suffix.truncated)
            XCTAssertLessThanOrEqual(suffix.frame.maxX, frame.maxX + 1)
        }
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
        let host = makePopover(interaction)
        defer { host.teardown() }

        func height(status: String) throws -> CGFloat {
            host.pumpLayout()
            let button = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: task.title)
                .first { $0.accessibilityLabel()?.contains("Codex") == true })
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

    // SwiftUI combines the row into one accessible button. Read the actual text positions
    // and truncation separately, since its label still includes clipped characters.
    private struct Line: Equatable {
        let frame: CGRect
        let truncated: Bool
    }

    private var lines: [Line] = []

    @ViewBuilder
    private func measuring(_ content: some View) -> some View {
        if #available(macOS 15.0, *) {
            content.overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { proxy in
                    let measured = layouts.flatMap { text in
                        let origin = proxy[text.origin]
                        return text.layout.map { line in
                            Line(frame: line.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y),
                                 truncated: text.layout.isTruncated)
                        }
                    }
                    Color.clear.onChange(of: measured, initial: true) { _, value in self.lines = value }
                }
            }
        } else {
            content
        }
    }

    private func session(_ title: String, workspace: String, state: DeckState = .finished) -> DeckSession {
        let path = "/Users/dev/\(workspace)"
        return DeckSession(
            sessionId: "codex:\(title)", harness: .codex, state: state, title: title,
            cwd: path, project: DeckProject(path: path), updatedAt: ISO8601DateFormatter().string(from: Date()),
            host: .t3(T3ThreadIdentity(threadId: title, workspaceRoot: path)), hasUnseenFinished: false
        )
    }

    private func makePopover(_ interaction: PopoverInteractionModel) -> OffscreenViewHost<some View> {
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        return OffscreenViewHost(
            rootView: measuring(MenuBarPopoverView(
                store: store,
                visibility: DeckWindowVisibility(isVisible: true),
                permissions: DeckPermissionsMonitor(
                    initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                    signingStatus: .adHoc
                ),
                interaction: interaction, updater: AppUpdater.live(onTerminateForInstall: {}),
                onOpenDashboard: {}, onInspectSession: { _ in }, onPrepareCommand: { _, _ in },
                onOpenSettings: { _, _ in }, onDismissIfUnpinned: {}, onQuit: {}
            ).frame(width: 376, height: 520)),
            size: NSSize(width: 376, height: 520), appearance: .aqua
        )
    }
}
