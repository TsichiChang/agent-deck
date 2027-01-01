import AgentDeckDomain
import AgentDeckRuntime
import AgentDeckTestSupport
import Foundation
import XCTest

final class SessionProjectionIntegrationTests: XCTestCase {
    @MainActor
    func testSelectingAnErrorOutsideFiltersRevealsAndAcknowledgesItInOneUpdate() throws {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: SessionMonitorMapHostResolver(hosts: [
                "claude:work": .tmux(paneId: "%7", socketPath: nil, outerAppBundleId: nil)
            ]),
            readStateStore: InMemorySessionReadStateStore()
        )
        let working = SessionMonitorTestSupport.aggregate(
            id: "claude:work", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/a", title: "Work"
        )
        let error = SessionMonitorTestSupport.aggregate(
            id: "codex:err", harness: TestHarnessFixtures.codex, state: .error, cwd: "/tmp/b", title: "Fail"
        )
        let snapshot = MonitorSnapshot(capturedAt: working.updatedAt, sessions: [working, error])
        store.ingestSnapshot(snapshot)
        store.filter = try XCTUnwrap(store.sessions.first { $0.id == working.sessionId }).project.id
        store.hostFilter = .tmux
        store.harnessFilter = TestHarnessFixtures.claude
        XCTAssertEqual(store.dashboardSurface.items.map(\.id), [working.sessionId])
        XCTAssertEqual(store.attentionQueue.map(\.id), [error.sessionId])
        XCTAssertEqual(store.surfaceSnapshot.macroState, .error)

        var updates = 0
        store.didUpdate = { updates += 1 }
        store.selectSession(error.sessionId)
        XCTAssertEqual(updates, 1)
        XCTAssertEqual(store.selection?.id, error.sessionId)
        XCTAssertNil(store.filter)
        XCTAssertNil(store.hostFilter)
        XCTAssertNil(store.harnessFilter)
        XCTAssertNil(store.dashboardSurface.projectFilter)
        XCTAssertNil(store.dashboardSurface.hostFilter)
        XCTAssertNil(store.dashboardSurface.harnessFilter)
        XCTAssertTrue(store.dashboardSurface.items.contains { $0.id == error.sessionId })
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(store.surfaceSnapshot.unseenErrorCount, 0)
        XCTAssertEqual(store.surfaceSnapshot.macroState, .working)

        store.ingestSnapshot(snapshot)
        XCTAssertEqual(updates, 1)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        var later = error
        later.instances[0].turnGeneration += 1
        store.ingestSnapshot(MonitorSnapshot(capturedAt: working.updatedAt, sessions: [working, later]))
        XCTAssertEqual(store.surfaceSnapshot.attentionQueue.map(\.id), [error.sessionId])
        XCTAssertEqual(store.surfaceSnapshot.unseenErrorCount, 1)
        XCTAssertEqual(store.surfaceSnapshot.macroState, .error)
    }
}
