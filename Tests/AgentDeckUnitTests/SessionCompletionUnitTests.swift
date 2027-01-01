import AgentDeckDomain
import AgentDeckTestSupport
import XCTest

final class SessionCompletionUnitTests: XCTestCase {
    private let completedAt = "2026-12-31T04:12:30.000Z"

    private func completedWithLostWorker() -> MonitorSessionAggregate {
        var task = SessionMonitorTestSupport.aggregate(
            id: "codex:root", harness: TestHarnessFixtures.codex, state: .finished, reason: "turn_completed",
            cwd: "/tmp/alpha", title: "Task", updatedAt: completedAt, turnGeneration: 0
        )
        let worker = MonitorInstanceState(
            instanceId: "codex:worker", sessionId: task.sessionId, harness: TestHarnessFixtures.codex,
            primaryState: .stale, reason: "process_lost", stateSince: "2026-12-31T03:32:08.000Z",
            parentInstanceId: task.rootInstanceId
        )
        task.instances.append(worker)
        task.aggregatedState = .stale
        task.countsByState = MonitorStateCounts(finished: 1, stale: 1)
        task.hasDegradedNodes = true
        task.attentionInstances = [worker.instanceId]
        return task
    }

    func testWorkerReappearingAfterAcknowledgementCannotChangeTheCompletionTime() {
        var task = completedWithLostWorker()
        let acknowledged = SessionStateWatermark(state: .finished, stateSince: completedAt, turnGeneration: 0)
        task.instances[1].primaryState = .finished
        task.instances[1].reason = "turn_completed"
        task.instances[1].stateSince = "2026-12-31T04:12:40.000Z"
        task.aggregatedState = .finished
        task.countsByState = MonitorStateCounts(finished: 2)
        task.hasDegradedNodes = false
        task.attentionInstances = []
        let session = DeckSession(aggregate: task, projects: [], acknowledged: acknowledged)
        XCTAssertEqual(session.stateSince, completedAt)
        XCTAssertFalse(session.hasUnseenFinished)
    }

    func testHostVisitMustFollowRootCompletionEvenWhenWorkerWasLostEarlier() throws {
        let task = completedWithLostWorker()
        let snapshot = MonitorSnapshot(capturedAt: completedAt, sessions: [task])
        var engine = SessionStateEngine()
        let before = try XCTUnwrap(DeckSession.parseISO8601("2026-12-31T04:11:34.282Z"))
        let after = try XCTUnwrap(DeckSession.parseISO8601("2026-12-31T04:12:30.146Z"))
        engine.ingest(snapshot: snapshot, hosts: .init(lastVisitedAtBySessionID: [task.sessionId: before]))
        XCTAssertEqual(engine.finishedCount, 1)
        XCTAssertEqual(engine.lastSnapshot, snapshot)
        engine.ingest(snapshot: snapshot, hosts: .init(lastVisitedAtBySessionID: [task.sessionId: after]))
        XCTAssertEqual(engine.finishedCount, 0)
        XCTAssertEqual(engine.acknowledgedWatermarks[task.sessionId]?.stateSince, completedAt)
    }

    func testRootResultDoesNotOverrideActiveChildrenGroupsOrMissingRoots() {
        for state in [DeckState.waitingInput, .working, .error] {
            var task = completedWithLostWorker()
            task.aggregatedState = state
            task.instances.append(MonitorInstanceState(
                instanceId: "codex:active", sessionId: task.sessionId, harness: TestHarnessFixtures.codex,
                primaryState: state, parentInstanceId: task.rootInstanceId
            ))
            XCTAssertEqual(DeckSession(aggregate: task, projects: []).state, state)
        }
        var group = completedWithLostWorker()
        group.groupId = "team"
        XCTAssertEqual(DeckSession(aggregate: group, projects: []).state, .stale)
        var missingRoot = completedWithLostWorker()
        missingRoot.rootInstanceId = nil
        XCTAssertEqual(DeckSession(aggregate: missingRoot, projects: []).state, .stale)
        var unrelated = completedWithLostWorker()
        unrelated.instances[1].parentInstanceId = nil
        XCTAssertEqual(DeckSession(aggregate: unrelated, projects: []).state, .stale)
        var lostRoot = completedWithLostWorker()
        lostRoot.instances[0].primaryState = .stale
        lostRoot.instances[0].reason = "process_lost"
        XCTAssertEqual(DeckSession(aggregate: lostRoot, projects: []).state, .stale)
        var endedRoot = completedWithLostWorker()
        endedRoot.instances[0].lifecycle = .ended
        XCTAssertEqual(DeckSession(aggregate: endedRoot, projects: []).state, .stale)
    }
}
