import AgentDeckDomain
import AgentDeckRuntime
import AgentDeckTestSupport
@testable import AgentDeckUI
import XCTest

@MainActor
final class SessionCompletionIntegrationTests: XCTestCase {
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

    func testManualAcceptanceDuringARescanClearsLightsAndSurvivesTheLiveResultReturning() throws {
        let id = "codex:owner"
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: preferences), defaultProject: nil,
            hostResolver: SessionMonitorMapHostResolver(hosts: [id: .t3(.init(threadId: "owner", environmentId: "local"))]),
            readStateStore: InMemorySessionReadStateStore()
        )
        let switcher = QuickSwitcherModel(store: store)
        let done = SessionMonitorTestSupport.aggregate(
            id: id, harness: TestHarnessFixtures.codex, state: .finished, cwd: "/tmp/alpha", title: "主任务",
            updatedAt: completedAt, turnGeneration: 3
        )
        var scan = done
        scan.instances[0].turnGeneration = 0
        let lost = SessionMonitorTestSupport.aggregate(
            id: id, harness: TestHarnessFixtures.codex, state: .stale, reason: "process_lost", cwd: "/tmp/alpha",
            title: "主任务", updatedAt: "2026-12-31T04:14:00Z", turnGeneration: 0
        )
        func ingest(_ row: MonitorSessionAggregate) {
            store.ingestSnapshot(.init(capturedAt: row.updatedAt, sessions: [row]))
        }
        ingest(done)
        ingest(scan)
        ingest(lost)
        let pending = try XCTUnwrap(store.dashboardSurface.items.first?.session)
        XCTAssertEqual(DeckSessionSignal(session: pending).detailLabel, "待验收")
        XCTAssertEqual(switcher.results.first?.projected.attentionRank, 1)
        XCTAssertEqual(store.attentionQueue.map(\.stateSince), [completedAt])
        let menu = MenuBarStatusSignature(snapshot: store.surfaceSnapshot)
        XCTAssertEqual(menu.finished, 1)
        XCTAssertEqual(menu.unknown, 0)
        XCTAssertEqual(menu.lightBar?.rule, preferences.menuBarLighting.rule(for: .finished))
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: preferences.lighting), .finished)
        XCTAssertFalse(store.canUseQuickCommandsOnSelection)

        store.acknowledgeSession(pending)
        XCTAssertFalse(store.canUseQuickCommandsOnSelection)
        for row in [nil, lost, scan, done] {
            if let row { ingest(row) }
            let accepted = try XCTUnwrap(store.dashboardSurface.items.first?.session)
            XCTAssertEqual(DeckSessionSignal(session: accepted).detailLabel, "已完成")
            XCTAssertEqual(switcher.results.first?.session.hasUnseenFinished, false)
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(store.finishedCount, 0)
            XCTAssertNil(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).lightBar)
            XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: preferences.lighting), .idle)
        }
    }

    func testReplayingACompletionWithoutTheLiveTurnCounterDoesNotNotifyAgain() throws {
        let id = "codex:owner"
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(), defaultProject: nil,
            hostResolver: SessionMonitorMapHostResolver(hosts: [:]),
            readStateStore: InMemorySessionReadStateStore()
        )
        var alerts: [String] = []
        store.didTransition = { alerts.append($0.stateSince) }
        func report(_ state: DeckState, at time: String, generation: Int) {
            let row = SessionMonitorTestSupport.aggregate(
                id: id, harness: TestHarnessFixtures.codex, state: state, reason: state == .stale ? "process_lost" : nil,
                cwd: "/tmp/alpha", title: "主任务", updatedAt: time, turnGeneration: generation
            )
            store.ingestSnapshot(.init(capturedAt: time, sessions: [row]))
        }
        report(.working, at: "2026-12-31T04:11:00Z", generation: 3)
        for generation in [3, 0, 3] {
            report(.finished, at: completedAt, generation: generation)
            report(.stale, at: "2026-12-31T04:14:00Z", generation: generation)
            XCTAssertEqual(store.attentionQueue.map(\.stateSince), [completedAt])
            XCTAssertEqual(alerts, [completedAt])
        }
        report(.finished, at: completedAt, generation: 4)
        XCTAssertEqual(alerts.count, 2, "A confirmed different turn can complete within the same second")
    }

    func testCompletionNotifiesOnceWhenDelegatedWorkTemporarilyHidesTheLostResult() {
        let id = "codex:owner"
        let worker = SessionMonitorTestSupport.aggregate(
            id: "codex:worker", harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/alpha",
            title: "子任务", updatedAt: "2026-12-31T04:14:00Z"
        )
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(), defaultProject: nil,
            hostResolver: SessionMonitorMapHostResolver(hosts: [
                id: .t3(.init(threadId: "owner")),
                worker.sessionId: .t3(.init(threadId: "owner", sourceThreadId: "worker", isSubagentSource: true))
            ]),
            readStateStore: InMemorySessionReadStateStore()
        )
        var alerts: [String] = []
        store.didTransition = { alerts.append($0.stateSince) }
        func report(_ state: DeckState, _ time: String, withWorker: Bool = false) {
            let row = SessionMonitorTestSupport.aggregate(
                id: id, harness: TestHarnessFixtures.codex, state: state, reason: state == .stale ? "process_lost" : nil,
                cwd: "/tmp/alpha", title: "主任务", updatedAt: time
            )
            store.ingestSnapshot(.init(capturedAt: time, sessions: withWorker ? [row, worker] : [row]))
        }

        report(.working, "2026-12-31T04:11:00Z")
        report(.finished, completedAt)
        XCTAssertEqual(alerts, [completedAt])
        for _ in 0..<2 {
            report(.stale, "2026-12-31T04:13:00Z")
            report(.stale, "2026-12-31T04:13:00Z", withWorker: true)
            XCTAssertEqual(store.runningCount, 1)
            XCTAssertTrue(store.attentionQueue.isEmpty)
            report(.stale, "2026-12-31T04:13:00Z")
            XCTAssertEqual(store.attentionQueue.map(\.stateSince), [completedAt])
            report(.finished, completedAt)
            XCTAssertEqual(alerts, [completedAt])
        }
    }

    func testLostNativeWorkerDoesNotSuppressCompletionLightsOrDuplicateAcknowledgedResult() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        let store = DeckStore(
            t3Host: .noop(), persistence: InMemoryPreferenceStore(initial: preferences),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let task = completedWithLostWorker()
        let peer = SessionMonitorTestSupport.aggregate(
            id: "codex:peer", harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/alpha", title: "Other"
        )
        let working = SessionMonitorTestSupport.aggregate(
            id: task.sessionId, harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/alpha", title: "Task",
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
        store.ingestSnapshot(next)
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(transitions, [.finished, .finished])
    }
}
