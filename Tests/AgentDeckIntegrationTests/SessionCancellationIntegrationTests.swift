import AgentDeckDomain
import AgentDeckRuntime
import AgentDeckTestSupport
import AgentDeckUI
import XCTest

@MainActor
final class SessionCancellationIntegrationTests: XCTestCase {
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

    private func makeStore() -> DeckStore {
        DeckStore(
            persistence: InMemoryPreferenceStore(), defaultProject: nil,
            hostResolver: PersistentHost(), readStateStore: InMemorySessionReadStateStore()
        )
    }

    func testPreviousCancellationCannotReplaceANewTurnOrExplainItsExit() throws {
        for (state, reason) in [(DeckState.finished, "cancelled"), (.idle, "user_interrupted")] {
            let store = makeStore()
            var alerts: [String] = []
            store.didTransition = { alerts.append($0.id) }
            func ingest(_ event: MonitorSessionAggregate) {
                store.ingestSnapshot(.init(capturedAt: event.updatedAt, sessions: [event]))
            }
            let cancelled = row(state, reason, minute: 1)
            ingest(cancelled)
            ingest(row(.working, "running", minute: 2, turn: 2))
            var replay = cancelled
            replay.updatedAt = "2026-12-21T07:03:00Z"
            ingest(replay)
            XCTAssertEqual(store.runningCount, 1)
            XCTAssertNil(store.selection?.confirmedResult)

            ingest(row(.finished, "exited", minute: 4, turn: 2, lifecycle: .ended))
            replay.updatedAt = "2026-12-21T07:05:00Z"
            ingest(replay)
            XCTAssertEqual(store.selection?.displayState, .stale)
            XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).unknown, 1)
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(store.finishedCount, 0)
            XCTAssertNotEqual(store.surfaceSnapshot.macroState, .finished)
            XCTAssertTrue(alerts.isEmpty)
            store.ingestSnapshot(.init(capturedAt: "2026-12-21T07:05:00Z", sessions: []))
            XCTAssertTrue(store.sessions.isEmpty)
        }
    }

    func testExplicitCancellationStaysConfirmedWhileVisibleWithoutCompletionAlerts() throws {
        for (state, reason) in [(DeckState.finished, "cancelled"), (.idle, "user_interrupted"),
                                (.idle, "cancelled"), (.finished, "user_interrupted")] {
            let store = makeStore()
            var alerts: [String] = []
            store.didTransition = { alerts.append($0.id) }
            let working = row(.working, "running", minute: 0)
            store.ingestSnapshot(.init(capturedAt: working.updatedAt, sessions: [working]))
            let stopped = row(state, reason, minute: 1, lifecycle: state == .finished ? .ended : .alive)
            for event in [stopped, row(.stale, "process_lost", minute: 2),
                          row(.finished, "exited", minute: 3, lifecycle: .ended)] {
                store.ingestSnapshot(.init(capturedAt: event.updatedAt, sessions: [event]))
                let session = try XCTUnwrap(store.sessions.first)
                XCTAssertEqual(session.state, event.aggregatedState)
                XCTAssertEqual(session.displayStateTitle, "已取消")
                XCTAssertEqual(session.confirmedResult?.stateSince, stopped.updatedAt, reason)
                XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).unknown, 0, reason)
                XCTAssertFalse(session.hasUnseenFinished)
                XCTAssertEqual(store.finishedCount, 0)
                XCTAssertTrue(store.attentionQueue.isEmpty)
                XCTAssertNotEqual(store.surfaceSnapshot.macroState, .finished)
                XCTAssertTrue(alerts.isEmpty)
            }
            store.ingestSnapshot(.init(capturedAt: "2026-12-21T07:04:00Z", sessions: []))
            XCTAssertTrue(store.sessions.isEmpty)
            XCTAssertTrue(store.dashboardSurface.items.isEmpty)
            XCTAssertTrue(store.surfaceSnapshot.projectedItems.isEmpty)
        }
    }

    func testOlderInterruptedProviderCannotReplaceTheCurrentT3SessionAfterObservationLoss() throws {
        let host = DeckHost.t3(.init(threadId: "owner"))
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(), defaultProject: nil,
            hostResolver: SessionMonitorMapHostResolver(hosts: ["codex:previous": host, "codex:task": host]),
            readStateStore: InMemorySessionReadStateStore()
        )
        var old = SessionMonitorTestSupport.aggregate(
            id: "codex:previous", harness: TestHarnessFixtures.codex, state: .idle, reason: "user_interrupted",
            cwd: "/tmp/task", title: "编译", updatedAt: "2026-12-21T07:00:00Z"
        )
        let working = row(.working, "running", minute: 1)
        store.ingestSnapshot(.init(capturedAt: working.updatedAt, sessions: [working]))
        let lost = row(.stale, "process_lost", minute: 2)
        old.updatedAt = "2026-12-21T07:03:00Z"
        store.ingestSnapshot(.init(capturedAt: old.updatedAt, sessions: [old, lost]))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:owner"])
        XCTAssertEqual(store.selection?.rootInstanceId, working.sessionId)
        XCTAssertEqual(store.selection?.displayStateTitle, "状态未知")
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }
}
