import AgentDeckDomain
import AgentDeckRuntime
import AgentDeckTestSupport
import AgentDeckUI
import XCTest

@MainActor
final class SessionCancellationComponentTests: XCTestCase {
    private struct PersistentHost: SessionHostResolving {
        func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
            ResolvedSnapshotHosts(persistentHostSessionIDs: Set(snapshot.sessions.map(\.sessionId)))
        }
    }

    private func row(
        _ state: DeckState, _ reason: String, minute: Int, turn: Int = 1, lifecycle: MonitorLifecycle = .alive
    ) -> MonitorSessionAggregate {
        SessionMonitorTestSupport.aggregate(
            id: "codex:task", harness: TestHarnessFixtures.codex, state: state, lifecycle: lifecycle, reason: reason,
            cwd: "/tmp/task", title: "编译", updatedAt: "2026-12-21T07:0\(minute):00Z", turnGeneration: turn
        )
    }

    func testExitKeepsTheConfirmedCompletionAndItsAcknowledgementInThePopover() throws {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(), defaultProject: nil,
            hostResolver: PersistentHost(), readStateStore: InMemorySessionReadStateStore()
        )
        let completed = row(.finished, "turn_completed", minute: 1)
        let exited = row(.finished, "exited", minute: 2, lifecycle: .ended)
        var alerts: [String] = []
        store.didTransition = { alerts.append($0.id) }
        for event in [row(.working, "running", minute: 0), completed, exited] {
            store.ingestSnapshot(.init(capturedAt: event.updatedAt, sessions: [event]))
        }
        XCTAssertEqual(alerts, [completed.sessionId])
        XCTAssertEqual(store.attentionQueue.map(\.stateSince), [completed.updatedAt])
        let interaction = PopoverInteractionModel()
        interaction.render(snapshot: store.surfaceSnapshot)
        let host = SessionMonitorPopoverSupport.makePopoverHost(store: store, interaction: interaction)
        defer { host.teardown() }
        func label() throws -> String {
            let task = try XCTUnwrap(store.sessions.first)
            return try XCTUnwrap(SessionMonitorPopoverSupport.popoverButton(for: task, in: host).accessibilityLabel())
        }
        XCTAssertTrue(try label().contains("待验收"))
        store.acknowledgeSession(completed.sessionId)
        store.ingestSnapshot(.init(capturedAt: exited.updatedAt, sessions: [exited]))
        interaction.render(snapshot: store.surfaceSnapshot)
        host.pumpLayout()
        XCTAssertTrue(try label().contains("已完成（已读）"))
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(alerts, [completed.sessionId])
    }
}
