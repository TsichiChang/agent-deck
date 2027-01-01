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
final class SessionReminderIntegrationTests: XCTestCase {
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

    func testOnlyDelegatedWorkersCannotAuthorizeSendingToTheirAbsentParent() throws {
        let hosts = Hosts(hosts: [
            completion.sessionId: .t3(.init(threadId: "owner", environmentId: "local")),
            "agy:worker": .t3(.init(threadId: "owner", sourceThreadId: "worker", environmentId: "local"))
        ])
        let store = makeStore(hosts: hosts)
        let worker = SessionMonitorTestSupport.aggregate(id: "agy:worker", harness: .agy, state: .working,
                                           cwd: "/tmp/project", title: "worker")
        report([completion, worker], to: store)
        store.prepareSend("parent command")
        let draft = try XCTUnwrap(store.intent)
        let lost = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .stale,
                                         reason: "process_lost", cwd: "/tmp/project", title: "owner")
        report([lost, worker], to: store)
        XCTAssertFalse(store.canUseQuickCommandsOnSelection)
        report([worker], to: store)
        let proxy = try XCTUnwrap(store.selection)
        XCTAssertEqual(proxy.externalLink, "t3code://threads/local/owner")
        XCTAssertFalse(proxy.isMonitoringAvailable)
        XCTAssertFalse(store.canSendHostAction(to: proxy))
        store.confirm(draft)
        XCTAssertFalse(store.isSending)
        store.prepareSend(to: proxy, prompt: "another command")
        XCTAssertNil(store.intent)
        report([completion, worker], to: store)
        XCTAssertTrue(store.canUseQuickCommandsOnSelection)
    }

    func testT3WorkerQuestionsFollowTheirOwnerOrForkExactlyOnce() {
        let request = MonitorPendingBlocker(blockerId: "t3:q", kind: "user_question")
        let forkRequest = MonitorPendingBlocker(blockerId: "t3:f", kind: "user_question")
        let hosts = Hosts(hosts: [
            "agy:owner": .t3(.init(threadId: "main", environmentId: "local")),
            "codex:c": .t3(.init(threadId: "main", sourceThreadId: "child", environmentId: "local")),
            "codex:f": .t3(.init(threadId: "fork", sourceThreadId: "forkChild", forkedFromThreadId: "main",
                                  environmentId: "local"))
        ], questions: ["codex:c": [request, request], "codex:f": [forkRequest]])
        let store = makeStore(hosts: hosts)
        let rows = ["agy:owner", "codex:c", "codex:f"].map {
            SessionMonitorTestSupport.aggregate(id: $0, harness: $0 == "agy:owner" ? .agy : .codex,
                                  state: .working, cwd: "/tmp", title: $0)
        }
        report(rows, to: store)
        XCTAssertEqual(store.pendingCount, 2)
        XCTAssertEqual(store.attentionQueue.first { $0.id == "t3:main" }?.pendingHostQuestions, [request])
        XCTAssertEqual(store.attentionQueue.first { $0.id == "t3:fork" }?.pendingHostQuestions, [forkRequest])
        report([rows[0]], to: store)
        XCTAssertEqual(store.pendingCount, 0)
    }

    func testWorkerActivityHidesButDoesNotDiscardTheFirstOwnerResult() {
        for owner in [completion, failure] {
            let hosts = Hosts(hosts: [
                owner.sessionId: .t3(.init(threadId: "main", environmentId: "local")),
                "agy:worker": .t3(.init(threadId: "main", sourceThreadId: "child", environmentId: "local"))
            ])
            let local = fileStore()
            let store = makeStore(local, hosts: hosts)
            let worker = SessionMonitorTestSupport.aggregate(id: "agy:worker", harness: .agy, state: .working,
                                               cwd: "/tmp", title: "worker", updatedAt: "2026-12-21T06:58:00Z")
            report([owner, worker], to: store)
            XCTAssertEqual(store.runningCount, 1)
            XCTAssertTrue(store.attentionQueue.isEmpty)
            report([], to: store)
            XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:main"])
            XCTAssertEqual(store.attentionQueue.first?.rootInstanceId, owner.sessionId)
            store.flushPersistence()
            let restarted = makeStore(local, hosts: hosts)
            report([], to: restarted)
            XCTAssertEqual(restarted.attentionQueue.map(\.displayState), [owner.aggregatedState])
            XCTAssertEqual(restarted.selection?.stateSince, owner.updatedAt)
        }
    }

    func testLostOwnerStillSuppressesAnExitedWorkerFailureBeforeItsAcceptedCompletion() {
        let hosts = Hosts(hosts: [
            completion.sessionId: .t3(.init(threadId: "main", environmentId: "local")),
            "agy:worker": .t3(.init(threadId: "main", sourceThreadId: "child", environmentId: "local"))
        ])
        let store = makeStore(hosts: hosts)
        var worker = SessionMonitorTestSupport.aggregate(id: "agy:worker", harness: .agy, state: .error, lifecycle: .ended,
                                           reason: "runtime_error", cwd: "/tmp", title: "worker",
                                           updatedAt: "2026-12-21T06:59:00Z")
        worker.attentionInstances = [worker.sessionId]
        report([completion, worker], to: store)
        store.acknowledgeSession("t3:main")
        var alerts = [String]()
        store.didTransition = { alerts.append($0.id) }
        clock.now.addTimeInterval(120)
        let lost = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .stale,
                                         cwd: "/tmp", title: "owner", updatedAt: "2026-12-21T07:02:00Z")
        report([lost, worker], to: store)
        XCTAssertEqual(store.selection?.displayState, .finished)
        XCTAssertEqual(store.errorCount, 0)
        report([], to: store)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertTrue(alerts.isEmpty)
    }

    func testHandledWorkerErrorsStayFilteredWithoutRevivingAnEarlierOwnerTurn() {
        let hosts = Hosts(hosts: [
            completion.sessionId: .t3(.init(threadId: "main", environmentId: "local")),
            "agy:worker": .t3(.init(threadId: "main", sourceThreadId: "child", environmentId: "local"))
        ])
        func endedWorker(_ time: String) -> MonitorSessionAggregate {
            var worker = SessionMonitorTestSupport.aggregate(id: "agy:worker", harness: .agy, state: .error, lifecycle: .ended,
                                               reason: "runtime_error", cwd: "/tmp", title: "worker", updatedAt: time)
            worker.attentionInstances = [worker.sessionId]
            return worker
        }
        let old = endedWorker("2026-12-21T06:59:00Z")
        clock.now = Date(timeIntervalSince1970: 1797836640)
        for path in ["idle", "working", "empty", "restart", "loss then restart"] {
            let local = fileStore()
            var store = makeStore(local, hosts: hosts)
            report([completion, old], to: store)
            store.acknowledgeSession("t3:main")
            let generation = path == "working" ? 2 : 1
            let lost = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .stale,
                                             reason: "process_lost", cwd: "/tmp", title: "owner",
                                             updatedAt: "2026-12-21T07:03:00Z", turnGeneration: generation)
            switch path {
            case "idle", "working":
                let next = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex,
                                                 state: path == "idle" ? .idle : .working, cwd: "/tmp", title: "owner",
                                                 updatedAt: "2026-12-21T07:01:00Z", turnGeneration: generation)
                report([next], to: store)
            case "empty": report([], to: store)
            default:
                if path == "loss then restart" { report([lost, old], to: store) }
                store.flushPersistence()
                store = makeStore(local, hosts: hosts)
            }
            var alerts = [DeckState]()
            store.didTransition = { alerts.append($0.displayState) }
            report([lost, old], to: store)
            XCTAssertEqual(store.selection?.displayState, .stale, path)
            XCTAssertNil(store.selection?.confirmedResult, path)
            XCTAssertEqual(store.errorCount, 0, path)
            report([], to: store)
            XCTAssertTrue(store.attentionQueue.isEmpty, path)
            XCTAssertTrue(alerts.isEmpty, path)

            report([lost, endedWorker("2026-12-21T07:02:00Z")], to: store)
            XCTAssertEqual(store.attentionQueue.map(\.stateSince), ["2026-12-21T07:02:00Z"], path)
        }
    }

    func testAnAcceptanceCannotHideWorkerErrorsInAnotherEnvironmentOrFork() {
        let owner = DeckHost.t3(.init(threadId: "main", environmentId: "local"))
        let local = fileStore()
        let store = makeStore(local, hosts: Hosts(hosts: [completion.sessionId: owner]))
        report([completion], to: store)
        store.acknowledgeSession(completion.sessionId)
        store.flushPersistence()

        for (env, thread, parent) in [("remote", "main", nil), ("local", "fork", "main")] {
            let hosts = Hosts(hosts: [
                completion.sessionId: .t3(.init(threadId: thread, forkedFromThreadId: parent, environmentId: env)),
                "agy:worker": .t3(.init(threadId: thread, sourceThreadId: "child", forkedFromThreadId: parent,
                                         environmentId: env))
            ])
            let restarted = makeStore(local, hosts: hosts)
            let lost = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .stale,
                                             reason: "process_lost", cwd: "/tmp", title: "owner")
            var worker = SessionMonitorTestSupport.aggregate(id: "agy:worker", harness: .agy, state: .error, lifecycle: .ended,
                                               reason: "runtime_error", cwd: "/tmp", title: "worker",
                                               updatedAt: "2026-12-21T06:59:00Z")
            worker.attentionInstances = [worker.sessionId]
            report([lost, worker], to: restarted)
            XCTAssertEqual(restarted.attentionQueue.map(\.stateSince), [worker.updatedAt])
        }
    }

    func testStartingANewTurnAtTheSameInstantRetiresTheOldResultAcrossColdReplay() {
        for later in [completion.updatedAt, "2026-12-21T07:05:00Z"] {
            let local = fileStore()
            let store = makeStore(local)
            report([completion], to: store)
            let next = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .working,
                                             cwd: "/tmp", title: "Task", updatedAt: later, turnGeneration: 2)
            report([next], to: store)
            report([], to: store)
            XCTAssertTrue(store.attentionQueue.isEmpty)
            store.flushPersistence()
            let reopened = makeStore(local)
            var replay = completion
            replay.instances[0].turnGeneration = 0
            report([replay], to: reopened)
            XCTAssertTrue(reopened.attentionQueue.isEmpty)
            XCTAssertEqual(reopened.selection?.displayState, .stale)
            XCTAssertNil(reopened.selection?.confirmedResult)
            report([], to: reopened)
            XCTAssertTrue(reopened.sessions.isEmpty)
            clock.now.addTimeInterval(600)
            let current = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .finished,
                                                cwd: "/tmp", title: "Task", updatedAt: "2026-12-21T07:06:00Z",
                                                turnGeneration: 2)
            report([current], to: reopened)
            XCTAssertEqual(reopened.attentionQueue.map(\.stateSince), [current.updatedAt])
        }
    }

    func testTemporaryT3ProviderGapCannotEraseTheKnownTargetOrProveAVisit() {
        struct PartialT3: SessionHostResolving {
            let first: String
            func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
                let known = snapshot.capturedAt == first
                let host = DeckHost.t3(.init(threadId: known ? "fork" : nil, sourceThreadId: known ? "fork" : nil,
                                             forkedFromThreadId: known ? "parent" : nil, environmentId: "local"))
                let ids = snapshot.sessions.map(\.sessionId)
                return .init(hostsBySessionID: Dictionary(uniqueKeysWithValues: ids.map { ($0, host) }),
                             lastVisitedAtBySessionID: known ? [:] : Dictionary(uniqueKeysWithValues: ids.map {
                                ($0, Date(timeIntervalSince1970: 1797836401))
                             }))
            }
        }
        for row in [completion, failure] {
            let local = fileStore()
            let store = makeStore(local, hosts: PartialT3(first: clock.now.ISO8601Format()))
            report([row], to: store)
            clock.now.addTimeInterval(60)
            report([row], to: store)
            XCTAssertEqual(store.attentionQueue.map(\.id), [row.sessionId])
            report([], to: store)
            store.flushPersistence()
            let restarted = makeStore(local)
            report([], to: restarted)
            XCTAssertEqual(restarted.selection?.externalLink ?? restarted.selection?.host.deepLink,
                           "t3code://threads/local/fork")
            XCTAssertEqual(restarted.attentionQueue.map(\.displayState), [row.aggregatedState])
        }
    }

    func testMonitorClampedReplayKeepsOriginalTimeNoticeAndDeadline() {
        for terminal in [completion, failure] {
            for handled in [false, true] {
                let local = fileStore()
                let store = makeStore(local)
                var alerts = [DeckState]()
                store.didTransition = { alerts.append($0.displayState) }
                let working = SessionMonitorTestSupport.aggregate(id: terminal.sessionId, harness: terminal.harness, state: .working,
                                                    cwd: "/tmp", title: "Task", updatedAt: "2026-12-21T06:59:00Z",
                                                    turnGeneration: 0)
                var original = terminal
                original.instances[0].turnGeneration = 0
                report([working], to: store)
                report([original], to: store)
                if handled { store.acknowledgeSession(original.sessionId) }
                // MonitorCore clamps an older source event to the state_since of process_lost.
                let lost = SessionMonitorTestSupport.aggregate(id: terminal.sessionId, harness: terminal.harness, state: .stale,
                                                 reason: "process_lost", cwd: "/tmp", title: "Task",
                                                 updatedAt: "2026-12-21T07:02:00.000Z", turnGeneration: 0)
                var restored = original
                restored.instances[0].stateSince = lost.updatedAt
                restored.updatedAt = "2026-12-21T07:04:00.000Z"
                clock.now = Date(timeIntervalSince1970: 1797836640)
                for frame in [lost, restored, restored] {
                    report([frame], to: store)
                    XCTAssertEqual(store.selection?.stateSince, original.updatedAt)
                    XCTAssertEqual(store.attentionQueue.count, handled ? 0 : 1)
                }
                XCTAssertEqual(alerts, [original.aggregatedState])
                store.flushPersistence()
                let restarted = makeStore(local)
                report([restored], to: restarted)
                XCTAssertEqual(restarted.selection?.stateSince, original.updatedAt)
                XCTAssertEqual(restarted.attentionQueue.count, handled ? 0 : 1)
                clock.now = Date(timeIntervalSince1970: 1797836400 + 86400)
                report([], to: restarted)
                XCTAssertTrue(restarted.sessions.isEmpty)
            }
        }
    }

    func testAcceptedResultRemainsAcceptedWhenLossAndReplayBothFollowRestart() {
        let local = fileStore()
        let first = makeStore(local)
        report([completion], to: first)
        first.acknowledgeSession(completion.sessionId)
        first.flushPersistence()

        let restarted = makeStore(local)
        var alerts = [DeckState]()
        restarted.didTransition = { alerts.append($0.displayState) }
        report([completion], to: restarted)
        let loss = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .stale,
                                         reason: "process_lost", cwd: "/tmp/project", title: "Task",
                                         updatedAt: "2026-12-21T07:02:00.000Z")
        var replay = completion
        replay.instances[0].stateSince = loss.updatedAt
        clock.now = Date(timeIntervalSince1970: 1797836640)
        report([loss], to: restarted)
        report([replay], to: restarted)
        XCTAssertEqual(restarted.selection?.stateSince, completion.updatedAt)
        XCTAssertTrue(restarted.attentionQueue.isEmpty)
        XCTAssertTrue(alerts.isEmpty)
    }

    func testCodexCompactionOnlyTemporarilyHidesTheSameTurn() {
        clock.now = Date(timeIntervalSince1970: 1797836640)
        for handled in [false, true] {
            let local = fileStore()
            let store = makeStore(local)
            var alerts = [DeckState]()
            store.didTransition = { alerts.append($0.displayState) }
            func frame(_ state: DeckState, _ reason: String, _ minute: Int) -> MonitorSessionAggregate {
                SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: state, reason: reason,
                                      cwd: "/tmp", title: "Task", updatedAt: "2026-12-21T07:0\(minute):00.000Z")
            }
            let done = frame(.finished, "turn_completed", 1)
            report([frame(.working, "running", 0)], to: store)
            report([done], to: store)
            if handled { store.acknowledgeSession(done.sessionId) }
            report([frame(.working, "compacting", 2)], to: store)
            XCTAssertEqual(store.runningCount, 1)
            XCTAssertTrue(store.attentionQueue.isEmpty)
            store.flushPersistence()
            let lost = makeStore(local)
            report([], to: lost)
            XCTAssertEqual(lost.attentionQueue.map(\.stateSince), handled ? [] : [done.updatedAt])
            let post = frame(.finished, "turn_completed", 3)
            report([post], to: lost)
            XCTAssertEqual(lost.selection?.stateSince, done.updatedAt)
            XCTAssertEqual(lost.finishedCount, handled ? 0 : 1)
            for _ in 0..<2 {
                report([post], to: store)
                XCTAssertEqual(store.selection?.stateSince, done.updatedAt)
                XCTAssertEqual(store.finishedCount, handled ? 0 : 1)
            }
            XCTAssertEqual(alerts, [.finished])
            report([], to: store)
            XCTAssertEqual(store.attentionQueue.map(\.stateSince), handled ? [] : [done.updatedAt])
        }
    }

    func testCompactingBeforeOrAfterAGapPreservesTheSameCompletionAndAcceptance() {
        checkCompactingAcrossGaps(generation: 1)
        checkCompactingAcrossGaps(generation: 0)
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

    func testCompactionCannotReuseAnAcknowledgementAfterAHostForkOrTaskChange() {
        let main = DeckHost.t3(.init(threadId: "main", environmentId: "local"))
        let fork = DeckHost.t3(.init(threadId: "branch", forkedFromThreadId: "main", environmentId: "local"))
        let app = DeckHost.codexDesktop(nativeSessionId: "done", workspacePath: nil)
        clock.now = Date(timeIntervalSince1970: 1797836640)
        for target in [app, fork, main] {
            let local = fileStore()
            var store = makeStore(local, hosts: Hosts(hosts: [completion.sessionId: main]))
            report([completion], to: store)
            store.acknowledgeSession(completion.sessionId)
            store.flushPersistence()
            let hosts = Hosts(hosts: [completion.sessionId: target])
            store = makeStore(local, hosts: hosts)
            // A fresh monitor may reuse the previous counter even for a different task.
            if target == main {
                let next = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .working,
                                                 reason: "running", cwd: "/tmp", title: "Task",
                                                 updatedAt: "2026-12-21T07:01:00Z")
                report([next], to: store)
                report([], to: store)
                store.flushPersistence()
                store = makeStore(local, hosts: hosts)
            }
            let compact = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .working,
                                                reason: "compacting", cwd: "/tmp", title: "Task",
                                                updatedAt: "2026-12-21T07:02:00Z")
            let done = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .finished,
                                             cwd: "/tmp", title: "Task", updatedAt: "2026-12-21T07:03:00Z")
            report([compact], to: store)
            report([done], to: store)
            XCTAssertEqual(store.attentionQueue.map(\.stateSince), [done.updatedAt], "\(target)")
            XCTAssertEqual(store.selection?.stateSince, done.updatedAt, "\(target)")
        }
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

    func testEarlyRemovalKeepsOnlyPendingResultsOnAllSurfacesWithoutLiveInstances() throws {
        let store = makeStore()
        let switcher = QuickSwitcherModel(store: store)
        func other(_ id: String, _ state: DeckState, _ reason: String? = nil) -> MonitorSessionAggregate {
            SessionMonitorTestSupport.aggregate(id: "codex:" + id, harness: .codex, state: state, reason: reason,
                                  cwd: "/tmp/project", title: id)
        }
        report([completion, failure, other("read", .error), other("accepted", .finished),
                other("cancelled", .idle, "user_interrupted"), other("lost", .stale),
                other("working", .working), other("waiting", .waitingInput)], to: store)
        store.acknowledgeSession("codex:read")
        store.acknowledgeSession("codex:accepted")
        clock.now.addTimeInterval(60)
        report([], to: store)

        let ids = [failure.sessionId, completion.sessionId]
        XCTAssertEqual(store.attentionQueue.map(\.id), ids)
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertTrue(store.sessions.allSatisfy { !$0.isAlive && !$0.isMonitoringAvailable && $0.instances.isEmpty })
        XCTAssertEqual(store.runningCount, 0)
        XCTAssertEqual(store.pendingCount, 0)
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.errorCount, 1)
        XCTAssertEqual(Set(store.dashboardSurface.items.map(\.id)), Set(ids))
        XCTAssertEqual(Set(switcher.results.map(\.session.id)), Set(ids))
        let menu = MenuBarStatusSignature(snapshot: store.surfaceSnapshot)
        XCTAssertEqual(menu.finished, 1)
        XCTAssertEqual(menu.unknown, 0)
        XCTAssertEqual(menu.lightBar?.rule, store.preferences.menuBarLighting.rule(for: .error))
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.lighting), .error)
    }

    func testArchiveAfterExitAndLossRestoresMarkedCardsAndOriginalTargetsOnEmptyRestart() throws {
        let local = fileStore()
        let host = DeckHost.t3(.init(threadId: "branch", forkedFromThreadId: "source", environmentId: "local"))
        let hosts = Hosts(hosts: [completion.sessionId: host], persistent: [completion.sessionId])
        let store = makeStore(local, hosts: hosts)
        var notifications = [String]()
        store.didTransition = { notifications.append($0.id) }
        var working = completion
        working.aggregatedState = .working
        working.instances[0].primaryState = .working
        working.instances[0].reason = "running"
        working.instances[0].stateSince = "2026-12-21T06:55:00Z"
        report([working], to: store)
        report([completion, failure], to: store)
        let initialLights = store.surfaceSnapshot.ambientActivity

        var exited = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .finished,
                                           lifecycle: .ended, reason: "exited", cwd: "/tmp/project", title: "Task",
                                           updatedAt: "2026-12-21T07:01:00Z")
        var lost = SessionMonitorTestSupport.aggregate(id: failure.sessionId, harness: .claude, state: .stale,
                                         reason: "process_lost", cwd: "/tmp/project", title: "Failure",
                                         updatedAt: "2026-12-21T07:01:00Z")
        clock.now.addTimeInterval(60)
        report([exited, lost], to: store)
        XCTAssertEqual(store.sessions.map(\.instances.count), [1, 1])
        clock.now.addTimeInterval(15 * 60)
        exited.archived = true
        report([exited, lost], to: store)
        XCTAssertEqual(store.attentionQueue.map(\.instances.count), [1, 0])
        clock.now.addTimeInterval(15 * 60)
        lost.archived = true
        report([exited, lost], to: store)
        XCTAssertEqual(store.attentionQueue.map(\.instances.count), [0, 0])
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity, initialLights)
        store.flushPersistence()

        clock.now.addTimeInterval((12 * 60 - 31) * 60)
        let restarted = makeStore(local)
        restarted.didTransition = { notifications.append($0.id) }
        report([], to: restarted)
        let switcher = QuickSwitcherModel(store: restarted)
        XCTAssertEqual(restarted.attentionQueue.map(\.id), [failure.sessionId, "t3:branch"])
        XCTAssertEqual(restarted.surfaceSnapshot.ambientActivity, initialLights)
        let done = try XCTUnwrap(restarted.dashboardSurface.items.first { $0.id == "t3:branch" })
        XCTAssertEqual(done.session.host, host)
        XCTAssertEqual(done.session.externalLink, "t3code://threads/local/branch")
        XCTAssertEqual(DeckSessionSignal(session: done.session).detailLabel, "待验收 · 失去监控")
        let error = try XCTUnwrap(switcher.results.first { $0.session.id == failure.sessionId })
        XCTAssertEqual(DeckSessionSignal(session: error.session).compactLabel, "异常 · 失去监控")
        XCTAssertEqual(notifications, ["t3:branch"])
    }

    func testProcessingRemovesOnlyTheMatchingCardImmediatelyAndNeverEnablesSending() async throws {
        let local = fileStore()
        let router = SessionMonitorSilentHostRouter()
        let hosts = Hosts(hosts: [
            completion.sessionId: .t3(.init(threadId: "parent", environmentId: "local")),
            failure.sessionId: .t3(.init(threadId: "branch", forkedFromThreadId: "parent", environmentId: "local"))
        ])
        let store = makeStore(local, hosts: hosts, router: router)
        report([completion, failure], to: store)
        XCTAssertTrue(store.canUseQuickCommandsOnSelection)
        store.prepareSend("old command")
        let draft = try XCTUnwrap(store.intent)
        report([], to: store)
        let branch = try XCTUnwrap(store.attentionQueue.first)
        XCTAssertFalse(store.canSendHostAction(to: branch))
        store.confirm(draft)
        XCTAssertFalse(store.isSending)
        store.prepareSend(to: branch, prompt: "new command")
        store.input(.command(0))
        let command = try XCTUnwrap(store.preferences.commands.first)
        XCTAssertFalse(store.triggerT3HostCommandShortcut(id: command.id))
        XCTAssertNil(store.intent)
        XCTAssertFalse(store.isSending)

        router.jumpResult = { _ in .jumped(host: .t3, detail: "opened", destination: .application()) }
        await store.jumpSilently(to: branch)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:branch", "t3:parent"])
        router.jumpResult = nil
        XCTAssertEqual(store.activateNextAttentionSession()?.id, "t3:branch")
        await SessionMonitorTestSupport.waitUntil { store.errorCount == 0 }
        XCTAssertEqual(store.sessions.map(\.id), ["t3:parent"])
        XCTAssertEqual(store.surfaceSnapshot.macroState, .finished)
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).lightBar?.rule,
                       store.preferences.menuBarLighting.rule(for: .finished))
        store.acknowledgeSession(try XCTUnwrap(store.selection))
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertNil(store.selection)
        XCTAssertTrue(store.dashboardSurface.items.isEmpty)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertNil(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).lightBar)
        store.flushPersistence()

        let restarted = makeStore(local, hosts: hosts)
        report([], to: restarted)
        XCTAssertTrue(restarted.sessions.isEmpty)
        report([completion, failure], to: restarted)
        XCTAssertEqual(restarted.sessions.count, 2)
        XCTAssertTrue(restarted.attentionQueue.isEmpty)
        XCTAssertTrue(restarted.canUseQuickCommandsOnSelection)
    }

    func testDeadlinesFireWithoutSnapshotsFromOriginalTimesAndNeverReadOrHideLiveResults() throws {
        let local = fileStore()
        let store = makeStore(local)
        let later = SessionMonitorTestSupport.aggregate(id: failure.sessionId, harness: .claude, state: .error,
                                          cwd: "/tmp", title: "later", updatedAt: "2026-12-21T07:02:00Z")
        let live = SessionMonitorTestSupport.aggregate(id: "agy:live", harness: .agy, state: .finished,
                                         cwd: "/tmp", title: "live")
        clock.now.addTimeInterval(120)
        report([completion, live, later], to: store)
        report([live], to: store)
        store.flushPersistence()

        clock.now.addTimeInterval(12 * 3600 - 120)
        let restarted = makeStore(local)
        var notifications = [String]()
        restarted.didTransition = { notifications.append($0.id) }
        report([], to: restarted)
        for _ in 0..<2 {
            report([live, completion, later], to: restarted)
            XCTAssertEqual(restarted.attentionQueue.count, 3)
            XCTAssertTrue(restarted.sessions.allSatisfy(\.isMonitoringAvailable))
            report([live], to: restarted)
        }
        clock.now.addTimeInterval(12 * 3600 - 1)
        XCTAssertEqual(restarted.attentionQueue.count, 3)
        clock.now.addTimeInterval(1)
        XCTAssertEqual(Set(restarted.sessions.map(\.id)), [live.sessionId, later.sessionId])
        XCTAssertEqual(restarted.finishedCount, 1)
        XCTAssertEqual(restarted.errorCount, 1)
        XCTAssertEqual(restarted.surfaceSnapshot.macroState, .error)
        clock.now.addTimeInterval(119)
        XCTAssertEqual(restarted.errorCount, 1)
        clock.now.addTimeInterval(1)
        XCTAssertEqual(restarted.attentionQueue.map(\.id), [live.sessionId])
        XCTAssertEqual(restarted.dashboardSurface.items.map(\.id), [live.sessionId])
        XCTAssertEqual(restarted.errorCount, 0)
        XCTAssertEqual(restarted.surfaceSnapshot.macroState, .finished)
        report([], to: restarted)
        XCTAssertTrue(restarted.sessions.isEmpty)
        XCTAssertNil(MenuBarStatusSignature(snapshot: restarted.surfaceSnapshot).lightBar)
        restarted.flushPersistence()
        XCTAssertTrue(local.load().isEmpty)
        report([completion, later], to: restarted)
        XCTAssertEqual(restarted.attentionQueue.map(\.id), [later.sessionId, completion.sessionId])
        XCTAssertTrue(notifications.isEmpty)
    }

    func testRestoredForkNeedsFreshTurnEvidenceBeforeItCanExplainALiveStaleRow() async throws {
        let local = fileStore()
        let router = SessionMonitorSilentHostRouter()
        let hosts = Hosts(hosts: [completion.sessionId: .codexDesktop(nativeSessionId: "done", workspacePath: "/tmp/project")])
        let store = makeStore(local, hosts: hosts)
        var fork = completion
        fork.instances[0].forkedFrom = "codex:source"
        fork.instances[0].turnGeneration = 0
        report([fork], to: store)
        store.flushPersistence()
        clock.now.addTimeInterval(3600)
        let restarted = makeStore(local, hosts: hosts, router: router)
        report([], to: restarted)
        let restored = try XCTUnwrap(restarted.selection)
        XCTAssertEqual(restarted.dashboardSurface.items.first?.session.branchLabel, "分支 · 来自 source")
        var ambiguous = SessionMonitorTestSupport.aggregate(id: fork.sessionId, harness: .codex, state: .stale,
                                              reason: "process_lost", cwd: "/tmp/project", title: fork.sessionId,
                                              updatedAt: "2026-12-21T07:59:00Z", turnGeneration: 0)
        ambiguous.instances[0].forkedFrom = "codex:source"
        report([ambiguous], to: restarted)
        XCTAssertEqual(restarted.sessions.map(\.displayState), [.stale])
        XCTAssertTrue(restarted.attentionQueue.isEmpty)
        report([], to: restarted)
        XCTAssertEqual(restarted.attentionQueue.map(\.id), [fork.sessionId])

        // A cold scan can learn the original live counter while the host opens.
        fork.instances[0].turnGeneration = 7
        router.jumpResult = { session in
            self.report([fork], to: restarted)
            return .jumped(host: .codexDesktop, detail: "done", destination: .session(session.host))
        }
        await restarted.jumpSilently(to: restored)
        router.jumpResult = nil
        XCTAssertEqual(restarted.sessions.map(\.displayState), [.finished])
        XCTAssertTrue(restarted.attentionQueue.isEmpty)
        report([], to: restarted)
        XCTAssertTrue(restarted.sessions.isEmpty)
    }

    func testActiveWorkersReplaceTheirAbsentOwnersReminderAndANewProviderTurnRetiresIt() throws {
        let local = fileStore()
        let owner = DeckHost.t3(.init(threadId: "owner", environmentId: "local"))
        let hosts = Hosts(hosts: [
            completion.sessionId: owner, "codex:next": owner,
            failure.sessionId: .t3(.init(threadId: "fork", forkedFromThreadId: "owner", environmentId: "local")),
            "agy:child": .t3(.init(threadId: "owner", sourceThreadId: "child",
                                   isSubagentSource: true, environmentId: "local"))
        ])
        let store = makeStore(local, hosts: hosts)
        report([completion, failure], to: store)
        store.flushPersistence()
        clock.now.addTimeInterval(3600)
        let restarted = makeStore(local, hosts: hosts)
        report([], to: restarted)
        for state in [DeckState.working, .waitingInput, .error] {
            let worker = SessionMonitorTestSupport.aggregate(id: "agy:child", harness: .agy, state: state,
                                               cwd: "/tmp", title: "worker", updatedAt: "2026-12-21T07:10:00Z")
            report([worker], to: restarted)
            XCTAssertEqual(Set(restarted.sessions.map(\.id)), ["t3:owner", "t3:fork"])
            XCTAssertEqual(restarted.sessions.first { $0.id == "t3:owner" }?.displayState, state)
            XCTAssertEqual(restarted.finishedCount, 0)
            XCTAssertEqual(restarted.errorCount, state == .error ? 2 : 1)
            report([], to: restarted)
            XCTAssertEqual(restarted.attentionQueue.map(\.id), ["t3:fork", "t3:owner"])
        }
        let next = SessionMonitorTestSupport.aggregate(id: "codex:next", harness: .codex, state: .working,
                                        cwd: "/tmp", title: "Task", updatedAt: "2026-12-21T07:20:00Z", turnGeneration: 0)
        report([next], to: restarted)
        XCTAssertEqual(restarted.runningCount, 1)
        XCTAssertEqual(restarted.attentionQueue.map(\.id), ["t3:fork"])
        report([], to: restarted)
        restarted.flushPersistence()
        let reopened = makeStore(local, hosts: hosts)
        report([], to: reopened)
        XCTAssertEqual(reopened.sessions.map(\.id), ["t3:fork"])
    }

    func testLateChildIdentificationCannotLeaveAStandaloneResultAfterAnotherRestart() {
        let local = fileStore()
        let initial = makeStore(local)
        report([completion, failure], to: initial)
        initial.flushPersistence()

        let hosts = Hosts(hosts: [completion.sessionId: .t3(.init(
            threadId: "parent", sourceThreadId: "child", isSubagentSource: true, environmentId: "local"
        ))])
        let resolved = makeStore(local, hosts: hosts)
        var orphan = failure
        orphan.instances[0].parentInstanceId = "claude:missing"
        orphan.instances[0].role = "worker"
        report([completion, orphan], to: resolved)
        XCTAssertTrue(resolved.sessions.isEmpty)
        report([], to: resolved)
        XCTAssertTrue(resolved.sessions.isEmpty)
        resolved.flushPersistence()
        let restarted = makeStore(local)
        report([], to: restarted)
        XCTAssertTrue(restarted.attentionQueue.isEmpty)
    }

    func testEmptyStartupRejectsDamagedUnlocatableAndExpiredResultsBesideValidRecords() throws {
        let local = fileStore()
        let original = makeStore(local)
        let expired = SessionMonitorTestSupport.aggregate(id: "codex:expired", harness: .codex, state: .error,
                                           cwd: "/tmp", title: "Expired", updatedAt: "2026-12-20T07:00:00Z")
        report([completion, expired], to: original)
        original.flushPersistence()
        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: local.url)) as? [String: Any])
        entries["codex:damaged"] = ["result": "incomplete"]
        entries["codex:wrong-owner"] = entries[completion.sessionId]
        for (name, edits) in [
            ("root", ["rootInstanceId": NSNull()] as [String: Any]),
            ("host", ["hostThreadId": "missing-environment"]),
            ("branch", ["forkedFrom": "codex:source"]),
            ("time", ["stateSince": "invalid"]),
            ("future", ["stateSince": "2026-12-21T07:00:01Z"])
        ] {
            let id = "codex:" + name
            var event: [String: Any] = ["rootInstanceId": id, "state": "finished",
                                         "stateSince": "2026-12-21T07:00:00Z", "turnGeneration": 1,
                                         "owner": ["harness": "codex", "isFork": false]]
            event.merge(edits) { _, new in new }
            entries[id] = ["result": ["watermark": event, "fallbackKind": "unknownTerminal"]]
        }
        try JSONSerialization.data(withJSONObject: entries).write(to: local.url)
        let restarted = makeStore(local)
        report([], to: restarted)
        XCTAssertEqual(restarted.sessions.map(\.id), [completion.sessionId])
        XCTAssertEqual(restarted.finishedCount, 1)
        XCTAssertEqual(restarted.errorCount, 0)
        try Data("{".utf8).write(to: local.url)
        let damaged = makeStore(local)
        report([], to: damaged)
        XCTAssertTrue(damaged.sessions.isEmpty)
    }

    func testNewTurnOfTheSameRootDuringAHostIndexGapCannotReviveTheOldReminder() {
        let local = fileStore()
        let hosts = Hosts(hosts: [
            completion.sessionId: .t3(.init(threadId: "original", environmentId: "local")),
            failure.sessionId: .t3(.init(threadId: "branch", forkedFromThreadId: "original", environmentId: "local"))
        ])
        let first = makeStore(local, hosts: hosts)
        report([completion, failure], to: first)
        first.flushPersistence()
        clock.now.addTimeInterval(3600)
        let restarted = makeStore(local)
        report([], to: restarted)
        XCTAssertEqual(restarted.attentionQueue.count, 2)
        let next = SessionMonitorTestSupport.aggregate(id: completion.sessionId, harness: .codex, state: .working,
                                        cwd: "/tmp", title: "Task", updatedAt: "2026-12-21T07:30:00Z", turnGeneration: 0)
        report([next], to: restarted)
        XCTAssertEqual(restarted.runningCount, 1)
        report([], to: restarted)
        XCTAssertEqual(restarted.attentionQueue.map(\.id), ["t3:branch"])
        restarted.flushPersistence()
        let reopened = makeStore(local, hosts: hosts)
        report([], to: reopened)
        XCTAssertEqual(reopened.attentionQueue.map(\.id), ["t3:branch"])
    }

    func testTerminalRemovalUsesTheExplicitFinalEventWithoutKeepingTheExitedSessionAlive() {
        let local = fileStore()
        let store = makeStore(local)
        report([completion, failure], to: store)
        clock.now.addTimeInterval(60)
        let ended = [
            (completion.sessionId, DeckHarness.codex, DeckState.finished, "cancelled"),
            (failure.sessionId, .claude, .idle, "user_interrupted"),
            ("codex:ended", .codex, .finished, "turn_completed"),
            ("claude:ended", .claude, .error, "runtime_error"),
            ("codex:unknown", .codex, .finished, "exited")
        ].map { id, harness, state, reason in
            SessionMonitorTestSupport.aggregate(id: id, harness: harness, state: state, lifecycle: .ended, reason: reason,
                                  cwd: "/tmp", title: "Task", updatedAt: "2026-12-21T07:01:00Z")
        }
        report(ended, to: store)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["claude:ended", "codex:ended"])
        XCTAssertTrue(store.sessions.allSatisfy { $0.instances.isEmpty })
        store.flushPersistence()
        let restarted = makeStore(local)
        report([], to: restarted)
        XCTAssertEqual(restarted.attentionQueue.map(\.id), ["claude:ended", "codex:ended"])
    }

    func testAnOlderColdReplayCannotReplaceALiveRowWithTheSavedCardOrSuppressItsWorker() {
        let local = fileStore()
        let hosts = Hosts(hosts: [
            completion.sessionId: .t3(.init(threadId: "owner", environmentId: "local")),
            "agy:worker": .t3(.init(threadId: "owner", sourceThreadId: "worker", environmentId: "local"))
        ])
        let store = makeStore(local, hosts: hosts)
        report([completion], to: store)
        store.flushPersistence()
        clock.now.addTimeInterval(600)
        let restarted = makeStore(local, hosts: hosts)
        report([], to: restarted)
        var replay = completion
        replay.instances[0].turnGeneration = 0
        replay.instances[0].stateSince = "2026-12-21T06:00:00Z"
        report([replay], to: restarted)
        XCTAssertEqual(restarted.sessions.map(\.isMonitoringAvailable), [true])
        XCTAssertFalse(restarted.attentionQueue.contains { $0.stateSince == "2026-12-21T06:00:00Z" })
        let worker = SessionMonitorTestSupport.aggregate(id: "agy:worker", harness: .agy, state: .waitingInput,
                                           cwd: "/tmp", title: "worker", updatedAt: "2026-12-21T07:08:00Z")
        report([replay, worker], to: restarted)
        XCTAssertEqual(restarted.attentionQueue.map(\.displayState), [.waitingInput])
        XCTAssertEqual(restarted.finishedCount, 0)
        report([], to: restarted)
        XCTAssertEqual(restarted.attentionQueue.map(\.stateSince), [completion.updatedAt])
    }

    func testLateProviderReplayCannotRestoreTwoCardsForOneHostThreadOrReviveItsOlderResult() throws {
        let local = fileStore()
        let owner = DeckHost.t3(.init(threadId: "owner", environmentId: "local"))
        let hosts = Hosts(hosts: [completion.sessionId: owner, "codex:new": owner])
        let store = makeStore(local, hosts: hosts)
        let latest = SessionMonitorTestSupport.aggregate(id: "codex:new", harness: .codex, state: .error,
                                          cwd: "/tmp", title: "Failure", updatedAt: "2026-12-21T07:10:00Z")
        clock.now.addTimeInterval(3600)
        report([latest], to: store)
        report([completion], to: store)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:owner"])
        XCTAssertEqual(store.attentionQueue.first?.rootInstanceId, latest.sessionId)
        XCTAssertEqual(store.errorCount, 1)
        XCTAssertEqual(store.finishedCount, 0)
        report([], to: store)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:owner"])
        XCTAssertEqual(store.attentionQueue.first?.rootInstanceId, latest.sessionId)
        store.acknowledgeSession(try XCTUnwrap(store.selection))
        store.flushPersistence()
        let restarted = makeStore(local, hosts: hosts)
        report([], to: restarted)
        XCTAssertTrue(restarted.sessions.isEmpty)
    }

    func testManualReadOfLastFilteredReminderRevealsRemainingQueueImmediately() {
        let store = makeStore()
        report([completion, failure], to: store)
        report([], to: store)
        store.setHarnessFilter(.claude)
        XCTAssertEqual(store.visible.map(\.id), [failure.sessionId])
        store.selectSession(failure.sessionId, acknowledge: false)
        XCTAssertEqual(store.errorCount, 1)
        store.acknowledgeSession(failure.sessionId)
        XCTAssertEqual(store.sessions.map(\.id), [completion.sessionId])
        XCTAssertEqual(store.dashboardSurface.attentionItems.map(\.id), [completion.sessionId])
        XCTAssertEqual(store.selectedID, completion.sessionId)
        store.selectSession(completion.sessionId)
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }

    func testAT3ThreadInAnotherEnvironmentCannotHideOrConsumeTheOriginalReminder() {
        let hosts = Hosts(hosts: [
            completion.sessionId: .t3(.init(threadId: "same", environmentId: "local")),
            "codex:remote": .t3(.init(threadId: "same", environmentId: "remote"))
        ])
        let store = makeStore(hosts: hosts)
        report([completion], to: store)
        clock.now.addTimeInterval(60)
        let remote = SessionMonitorTestSupport.aggregate(id: "codex:remote", harness: .codex, state: .working, cwd: "/tmp",
                                          title: "Other", updatedAt: "2026-12-21T07:01:00Z")
        report([remote], to: store)
        XCTAssertEqual(store.runningCount, 1)
        XCTAssertEqual(store.attentionQueue.map(\.id), [completion.sessionId])
        report([], to: store)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:same"])
        XCTAssertEqual(store.attentionQueue.first?.rootInstanceId, completion.sessionId)
    }

    func testReadingRetainedWorkerFailurePreservesTheOwnersEarlierAcceptance() throws {
        let local = fileStore()
        let hosts = Hosts(hosts: [
            completion.sessionId: .t3(.init(threadId: "owner", environmentId: "local")),
            "agy:worker": .t3(.init(threadId: "owner", sourceThreadId: "worker", environmentId: "local"))
        ])
        let worker = SessionMonitorTestSupport.aggregate(id: "agy:worker", harness: .agy, state: .error, cwd: "/tmp",
                                           title: "Worker", updatedAt: "2026-12-21T07:01:00Z")
        let store = makeStore(local, hosts: hosts)
        report([completion], to: store)
        store.acknowledgeSession("t3:owner")
        clock.now.addTimeInterval(60)
        report([completion, worker], to: store)
        store.flushPersistence()
        let restarted = makeStore(local, hosts: hosts)
        report([], to: restarted)
        XCTAssertEqual(restarted.attentionQueue.map(\.id), ["t3:owner"])
        XCTAssertEqual(restarted.errorCount, 1)
        restarted.acknowledgeSession(try XCTUnwrap(restarted.selection))
        XCTAssertTrue(restarted.sessions.isEmpty)
        restarted.flushPersistence()
        let reopened = makeStore(local, hosts: hosts)
        for rows in [[], [completion, worker], [completion]] {
            report(rows, to: reopened)
            XCTAssertTrue(reopened.attentionQueue.isEmpty)
        }
    }
}

extension SessionReminderIntegrationTests {
    func testStaleNativeChildDoesNotDisableIdleParent() {
        var row = SessionMonitorTestSupport.aggregate(id: "codex:root", harness: .codex, state: .idle, reason: "initialized",
                                        cwd: "/tmp", title: "owner")
        var worker = SessionMonitorTestSupport.aggregate(id: "codex:worker", harness: .codex, state: .stale, reason: "process_lost",
                                           cwd: "/tmp", title: "worker").instances[0]
        worker.sessionId = row.sessionId
        worker.parentInstanceId = row.sessionId
        worker.role = "subagent"
        row.instances.append(worker)
        row.attentionInstances = [worker.instanceId]
        row.countsByState = .init(idle: 1, stale: 1)
        row.aggregatedState = .stale
        row.hasDegradedNodes = true
        let store = makeStore(hosts: Hosts(hosts: [row.sessionId: .t3(.init(threadId: "owner", environmentId: "local"))]))
        report([row], to: store)
        XCTAssertEqual(store.selection?.displayState, .idle)
        XCTAssertTrue(store.canUseQuickCommandsOnSelection)
    }

    func testPendingHostQuestionSurvivesDelegateCompletion() {
        let request = MonitorPendingBlocker(blockerId: "t3:q", kind: "user_question")
        let hosts = Hosts(hosts: [
            completion.sessionId: .t3(.init(threadId: "main", environmentId: "local")),
            "codex:c": .t3(.init(threadId: "main", sourceThreadId: "child", environmentId: "local"))
        ], questions: ["codex:c": [request]])
        let store = makeStore(hosts: hosts)
        for state in [DeckState.working, .finished] {
            let worker = SessionMonitorTestSupport.aggregate(id: "codex:c", harness: .codex, state: state, cwd: "/tmp", title: "child")
            report([completion, worker], to: store)
            XCTAssertEqual(store.sessions.map(\.displayState), [.waitingInput], state.rawValue)
            XCTAssertEqual(store.sessions.first?.pendingHostQuestions, [request], state.rawValue)
        }
        report([completion], to: store)
        XCTAssertEqual(store.sessions.map(\.displayState), [.finished])

        let proxyStore = makeStore(hosts: hosts)
        let child = SessionMonitorTestSupport.aggregate(id: "codex:c", harness: .codex, state: .finished, cwd: "/tmp", title: "child")
        report([child], to: proxyStore)
        XCTAssertEqual(proxyStore.sessions.map(\.displayState), [.waitingInput])
        XCTAssertEqual(proxyStore.finishedCount, 0)
        report([], to: proxyStore)
        XCTAssertTrue(proxyStore.sessions.isEmpty)
    }

}
