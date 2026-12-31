import AgentDeckDomain
import AgentDeckRuntime
@testable import AgentDeckUI
import XCTest

@MainActor
final class SessionCompletionLightTests: XCTestCase {
    private let completedAt = "2026-12-31T04:12:30.000Z"

    // A full Codex scan loses the worker's writer lock. The monitor retains it
    // in the same aggregate and ranks its stale state above the root's result.
    private func completedWithLostWorker() -> MonitorSessionAggregate {
        var task = TestSupport.aggregate(
            id: "codex:root", harness: .codex, state: .finished, reason: "turn_completed",
            cwd: "/tmp/alpha", title: "Task", updatedAt: completedAt, turnGeneration: 0
        )
        let worker = MonitorInstanceState(
            instanceId: "codex:worker", sessionId: task.sessionId, harness: .codex,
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

    func testLostNativeWorkerDoesNotSuppressCompletionLightsOrDuplicateAcknowledgedResult() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        let store = DeckStore(
            t3Host: .noop(), persistence: InMemoryPreferenceStore(initial: preferences),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let task = completedWithLostWorker()
        let peer = TestSupport.aggregate(
            id: "codex:peer", harness: .codex, state: .working, cwd: "/tmp/alpha", title: "Other"
        )
        let working = TestSupport.aggregate(
            id: task.sessionId, harness: .codex, state: .working, cwd: "/tmp/alpha", title: "Task",
            updatedAt: "2026-12-31T04:11:54.000Z", turnGeneration: 0
        )
        var transitions: [DeckState] = []
        store.didTransition = { transitions.append($0.state) }
        store.ingestSnapshot(MonitorSnapshot(capturedAt: working.updatedAt, sessions: [working, peer]))
        store.ingestSnapshot(MonitorSnapshot(capturedAt: completedAt, sessions: [task]))
        let signature = MenuBarStatusSignature(snapshot: store.surfaceSnapshot)
        XCTAssertEqual(signature.finished, 1)
        XCTAssertEqual(signature.lightBar?.rule, preferences.menuBarLighting.rule(for: .finished))
        XCTAssertEqual(store.attentionQueue.map(\.id), [task.sessionId])
        let session = try XCTUnwrap(store.sessions.first)
        XCTAssertEqual(session.reason, "turn_completed")
        XCTAssertEqual(session.stateSince, completedAt)
        XCTAssertEqual(session.instances, task.instances)
        XCTAssertTrue(session.hasDegradedNodes)

        let snapshot = MonitorSnapshot(capturedAt: completedAt, sessions: [task, peer])
        store.ingestSnapshot(snapshot)
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).indicator.tone, .finished)
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: preferences.lighting), .finished)
        XCTAssertEqual(transitions, [.finished])

        store.acknowledgeSession(task.sessionId)
        store.ingestSnapshot(snapshot)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).indicator.tone, .running)
        var next = snapshot
        next.sessions[0].instances[0].stateSince = "2026-12-31T04:15:10.000Z"
        store.ingestSnapshot(next)
        XCTAssertEqual(store.finishedCount, 1)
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
                instanceId: "codex:active", sessionId: task.sessionId, harness: .codex,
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
