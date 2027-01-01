import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import Foundation
import AgentDeckTestSupport
import XCTest

private extension DeckHarness {
    static let claude = TestHarnessFixtures.claude
    static let codex = TestHarnessFixtures.codex
    static let agy = TestHarnessFixtures.agy
    static let pi = TestHarnessFixtures.pi
    static let dsh = TestHarnessFixtures.dsh
    static let dshDesktop = TestHarnessFixtures.dshDesktop
    static let openclaw = TestHarnessFixtures.openclaw
    static let hermes = TestHarnessFixtures.hermes
}

@MainActor
final class SessionReminderComponentTests: XCTestCase {
    private let clock = SessionMonitorReminderClock()
    private let completion = SessionMonitorTestSupport.aggregate(
        id: "codex:done", harness: .codex, state: .finished, cwd: "/tmp/project", title: "Task"
    )
    private let failure = SessionMonitorTestSupport.aggregate(
        id: "claude:failed", harness: .claude, state: .error, reason: "runtime_error",
        cwd: "/tmp/project", title: "Failure", errorMessage: "Private error"
    )

    private struct Hosts: SessionHostResolving {
        let hosts: [String: DeckHost]
        var persistent: Set<String> = []
        var questions: [String: [MonitorPendingBlocker]] = [:]
        func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
            .init(hostsBySessionID: hosts, persistentHostSessionIDs: persistent, pendingQuestionsBySessionID: questions)
        }
    }

    private func fileStore() -> FileSessionReadStateStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return FileSessionReadStateStore(url: root.appendingPathComponent("reminders.json"))
    }

    private func makeStore(
        _ local: any SessionReadStateStoring = InMemorySessionReadStateStore(),
        hosts: any SessionHostResolving = PassthroughHostResolver(),
        router: any HostRouting = NoopHostRouter()
    ) -> DeckStore {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        let store = DeckStore(t3Host: .noop(availability: .available()),
                              persistence: InMemoryPreferenceStore(initial: preferences), defaultProject: nil,
                              hostResolver: hosts, hostRouter: router, readStateStore: local)
        store.reminderClock = clock
        return store
    }

    private func report(_ rows: [MonitorSessionAggregate], to store: DeckStore) {
        store.ingestSnapshot(.init(capturedAt: clock.now.ISO8601Format(), sessions: rows))
    }













    private func checkCompactingAcrossGaps(generation: Int) {
        clock.now = Date(timeIntervalSince1970: 1797836640)
        var done = completion
        done.instances[0].turnGeneration = generation
        let hosts = Hosts(hosts: [completion.sessionId: .t3(.init(threadId: "main", environmentId: "local"))])
        let compact = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .working,
                                            reason: "compacting", cwd: "/tmp", title: "Task",
                                            updatedAt: "2026-12-21T07:02:00Z", turnGeneration: generation)
        let post = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .finished,
                                         cwd: "/tmp", title: "Task", updatedAt: "2026-12-21T07:03:00Z",
                                         turnGeneration: generation)
        for handled in [false, true] {
            for path in ["gap before", "restart before", "gap during", "restart during"] {
                let local = fileStore()
                var store = makeStore(local, hosts: hosts)
                report([done], to: store)
                if handled { store.acknowledgeSession("t3:main") }
                if path.hasSuffix("during") { report([compact], to: store) }
                if path.hasPrefix("restart") {
                    store.flushPersistence()
                    store = makeStore(local, hosts: hosts)
                } else {
                    report([], to: store)
                }
                var alerts = [DeckState]()
                store.didTransition = { alerts.append($0.displayState) }
                report([compact], to: store)
                XCTAssertEqual(store.runningCount, 1, path)
                XCTAssertTrue(store.attentionQueue.isEmpty, path)
                report([], to: store)
                XCTAssertEqual(store.attentionQueue.map(\.stateSince), handled ? [] : [completion.updatedAt], path)
                report([post], to: store)
                XCTAssertEqual(store.selection?.stateSince, completion.updatedAt, path)
                XCTAssertEqual(store.finishedCount, handled ? 0 : 1, path)
                XCTAssertTrue(alerts.isEmpty, path)
            }
        }
    }


    func testQuickSwitcherReadOnlyRowsAnnounceBothThePendingResultAndLostMonitoring() throws {
        let store = makeStore()
        report([completion, failure], to: store)
        report([], to: store)
        try assertReadOnlyResultLabels(in: store, suffix: " · 失去监控")
    }

    private func assertReadOnlyResultLabels(in store: DeckStore, suffix: String) throws {
        let switcher = QuickSwitcherModel(store: store)
        let panel = OffscreenViewHost(
            rootView: QuickSwitcherView(model: switcher, visibility: DeckWindowVisibility(isVisible: true),
                                        onActivateItem: { _ in }, onClose: {}),
            size: NSSize(width: QuickSwitcherModel.panelWidth, height: switcher.preferredPanelHeight)
        )
        defer { panel.teardown() }
        for (id, status) in [(completion.sessionId, "待验收\(suffix)"), (failure.sessionId, "异常\(suffix)")] {
            let session = try XCTUnwrap(store.sessions.first { $0.id == id })
            let row = try XCTUnwrap(panel.findAccessibilityElements(role: .button, labelContains: session.title).first)
            let label = try XCTUnwrap(row.accessibilityLabel())
            XCTAssertTrue(label.contains("仅查看"), label)
            XCTAssertTrue(label.contains(status), label)
        }
    }















}

extension SessionReminderComponentTests {


    func testQuickSwitcherReadOnlyRowsKeepResultLabelsWhileStaleSessionsRemainListed() throws {
        let store = makeStore()
        report([completion, failure], to: store)
        let rows = [completion, failure].map { row in
            SessionMonitorTestSupport.aggregate(id: row.sessionId, harness: row.harness, state: .stale, reason: "process_lost",
                                  cwd: "/tmp/project", title: row.sessionId, updatedAt: "2026-12-21T07:01:00.000Z")
        }
        report(rows, to: store)
        try assertReadOnlyResultLabels(in: store, suffix: "")
    }
}
