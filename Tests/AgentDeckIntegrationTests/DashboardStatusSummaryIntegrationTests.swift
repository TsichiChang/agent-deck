@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import XCTest

@MainActor
final class DashboardStatusSummaryIntegrationTests: XCTestCase {
    private let scenario = DashboardStatusSummaryScenario.default

    func testSnapshotAggregationKeepsBothApprovalsOnSingleCodexSessionAndDistinguishesTopBarFromAttentionQueue() throws {
        let (store, router) = scenario.makeIsolatedStore()
        store.ingestSnapshot(scenario.makeSnapshot())

        // Both pending approvals stay on the single waiting_input Codex session.
        XCTAssertEqual(store.sessions.count, 4)
        let waitingSessions = store.sessions.filter { $0.state == .waitingInput }
        XCTAssertEqual(waitingSessions.map(\.id), [scenario.waitingSessionID])
        let waitingSession = try XCTUnwrap(waitingSessions.first)
        XCTAssertEqual(waitingSession.pendingBlockers.map(\.blockerId), ["b-1", "b-2"])

        let errorSession = try XCTUnwrap(store.sessions.first { $0.id == scenario.errorCanonicalSessionID })
        XCTAssertEqual(errorSession.state, .error)

        // Top bar counts sessions per state: error=1, waiting_input=1 (NOT 2 approvals), working=1.
        XCTAssertEqual(store.dashboardSurface.errorCount, 1)
        XCTAssertEqual(store.dashboardSurface.pendingCount, 1, "Top-bar 等待回复 counts waiting_input sessions, not individual blockers")
        XCTAssertEqual(store.dashboardSurface.runningCount, 1)

        let pills = DeckTopBarTelemetryModel.pills(for: store.dashboardSurface)
        XCTAssertEqual(pills.map(\.label), ["异常", "等待回复", "工作中"])
        XCTAssertEqual(pills.map(\.count), [1, 1, 1])

        // Attention Queue and Popover pending group each contain 3 sessions (unread error + waiting_input + pending-acceptance finished).
        let popover = PopoverInteractionModel()
        popover.render(snapshot: store.surfaceSnapshot)
        XCTAssertEqual(popover.snapshot.attentionQueue.count, 3)
        XCTAssertEqual(
            Set(popover.snapshot.attentionQueue.map(\.id)),
            Set([scenario.errorCanonicalSessionID, scenario.waitingSessionID, scenario.finishedSessionID])
        )
        XCTAssertEqual(popover.partitionItems(in: store).attention.count, 3)

        // Passive snapshot ingestion must never invoke the mock host router.
        XCTAssertTrue(router.jumpedSessionIDs.isEmpty)
    }
}
