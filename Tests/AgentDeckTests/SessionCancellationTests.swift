import AgentDeckDomain
import AgentDeckRuntime
import AgentDeckUI
import XCTest

@MainActor
final class SessionCancellationTests: XCTestCase {
    private struct PersistentHost: SessionHostResolving {
        func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
            ResolvedSnapshotHosts(persistentHostSessionIDs: Set(snapshot.sessions.map(\.sessionId)))
        }
    }

    private func row(
        _ state: DeckState, _ reason: String, minute: Int, turn: Int = 1, lifecycle: MonitorLifecycle = .alive
    ) -> MonitorSessionAggregate {
        TestSupport.aggregate(
            id: "codex:task", harness: .codex, state: state, lifecycle: lifecycle, reason: reason,
            cwd: "/tmp/task", title: "编译", updatedAt: "2026-12-21T07:0\(minute):00Z", turnGeneration: turn
        )
    }

    private func makeStore() -> DeckStore {
        DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: PersistentHost())
    }

    func testExitKeepsTheConfirmedCompletionAndItsAcknowledgementInThePopover() throws {
        let store = makeStore()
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
        let host = makePopoverHost(store: store, interaction: interaction)
        defer { host.teardown() }
        func label() throws -> String {
            let task = try XCTUnwrap(store.sessions.first)
            return try XCTUnwrap(host.popoverButton(for: task).accessibilityLabel())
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
            hostResolver: StaticMapHostResolver(hosts: ["codex:previous": host, "codex:task": host])
        )
        var old = TestSupport.aggregate(
            id: "codex:previous", harness: .codex, state: .idle, reason: "user_interrupted",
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
