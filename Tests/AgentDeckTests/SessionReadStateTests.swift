import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import Foundation
import SQLite3
import XCTest

@MainActor
final class SessionReadStateTests: XCTestCase {
    private let finishedAt = "2026-12-21T07:00:00.000Z"

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func session(_ id: String, _ harness: DeckHarness, state: DeckState = .finished) -> MonitorSessionAggregate {
        TestSupport.aggregate(
            id: id, harness: harness, state: state, reason: state == .finished ? "turn_completed" : "running",
            cwd: "/tmp/alpha", title: "Private task", updatedAt: finishedAt
        )
    }

    private func lost(_ row: MonitorSessionAggregate, at time: String = "2026-12-21T07:02:00Z") -> MonitorSessionAggregate {
        var lost = row
        lost.aggregatedState = .stale
        lost.rootState = .stale
        lost.rootReason = "process_lost"
        lost.updatedAt = time
        lost.instances[0].primaryState = .stale
        lost.instances[0].reason = "process_lost"
        lost.instances[0].stateSince = time
        return lost
    }

    private func execute(_ sql: String, at path: String) throws {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    private func hostReadStore(
        in root: URL, withT3: Bool = false, now: Date? = nil, clock reminderClock: TestReminderClock? = nil
    ) -> DeckStore {
        let t3 = withT3
            ? T3HostAdapter(userdataDirectoryPath: root.path, applicationDirectories: [],
                            cliSearchPaths: [], system: NoopT3SystemBackend())
            : T3HostAdapter.unavailable()
        let clock = now ?? Date(timeIntervalSince1970: 1_798_761_600) // 2027-01-01 UTC
        let resolver = HostResolver(t3Host: t3, codexOriginatorReader: .init(codexHome: root), nowProvider: { clock })
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        let records = reminderClock.map { _ in FileSessionReadStateStore(url: root.appendingPathComponent("reads.json")) }
        let store = DeckStore(t3Host: t3, persistence: InMemoryPreferenceStore(initial: preferences),
                              defaultProject: nil, hostResolver: resolver, readStateStore: records)
        if let reminderClock { store.reminderClock = reminderClock }
        store.hostVisitPollBaseInterval = .milliseconds(25)
        return store
    }

    func testAcceptedCompletionSurvivesObservationLossAndRecoveryWithoutAnotherAlert() throws {
        let root = try fixture()
        let store = DeckStore(persistence: PreferenceStore(url: root.appendingPathComponent("preferences.json")), defaultProject: nil)
        var alerts: [String] = []
        store.didTransition = { alerts.append($0.id) }
        let codex = session("codex:original", .codex)
        var claude = session("claude:branch", .claude)
        claude.instances[0].metadata.completionRead = true
        let completed = MonitorSnapshot(capturedAt: finishedAt, sessions: [codex, claude])
        store.ingestSnapshot(completed)
        store.acknowledgeSession(codex.sessionId)

        let lostAt = "2026-12-21T07:02:00.000Z"
        for reason in ["process_lost", "heartbeat_timeout", "adapter_disconnected"] {
            let lost = MonitorSnapshot(capturedAt: lostAt, sessions: completed.sessions.map {
                TestSupport.aggregate(id: $0.sessionId, harness: $0.harness, state: .stale, reason: reason,
                                      cwd: "/tmp/alpha", title: "Renamed", updatedAt: lostAt)
            })
            for snapshot in [lost, lost, completed] {
                store.ingestSnapshot(snapshot)
                XCTAssertEqual(store.dashboardSurface.items.map(\.state), [.finished, .finished])
                XCTAssertEqual(store.surfaceSnapshot.projectedItems.map(\.state), [.finished, .finished])
                XCTAssertEqual(store.sessions.map(\.stateSince), [finishedAt, finishedAt])
                XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).unknown, 0)
                XCTAssertTrue(store.attentionQueue.isEmpty)
                XCTAssertEqual(store.finishedCount, 0)
                XCTAssertNotEqual(store.surfaceSnapshot.macroState, .finished)
                XCTAssertTrue(alerts.isEmpty)
            }
        }
    }

    func testLateCompletionCannotOverwriteNewProgressOrBeReusedWhenThatTurnGoesMissing() throws {
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
        let id = "codex:original"
        let first = session(id, .codex)
        var fork = session("codex:fork", .codex)
        fork.instances[0].forkedFrom = id
        func ingest(_ row: MonitorSessionAggregate) {
            store.ingestSnapshot(.init(capturedAt: row.updatedAt, sessions: [row, fork]))
        }
        ingest(first)
        store.acknowledgeSession(id)
        let next = TestSupport.aggregate(id: id, harness: .codex, state: .working,
                                         cwd: "/tmp/alpha", title: "Private task",
                                         updatedAt: "2026-12-21T07:05:00Z", turnGeneration: 0)
        ingest(next)
        var replay = first
        replay.updatedAt = "2026-12-21T07:06:00Z"
        replay.instances[0].turnGeneration = 0
        replay.instances[0].lastSeenAt = replay.updatedAt
        ingest(replay)
        XCTAssertEqual(store.runningCount, 1)
        XCTAssertEqual(store.sessions.first { $0.id == id }?.displayState, .working)
        let lost = TestSupport.aggregate(id: id, harness: .codex, state: .stale, reason: "process_lost",
                                         cwd: "/tmp/alpha", title: "Private task",
                                         updatedAt: "2026-12-21T07:07:00Z", turnGeneration: 0)
        ingest(lost)
        ingest(replay)
        ingest(lost)
        XCTAssertEqual(store.sessions.first { $0.id == id }?.displayState, .stale)
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).unknown, 1)
        XCTAssertEqual(store.attentionQueue.map(\.id), [fork.sessionId])
        var second = replay
        second.instances[0].stateSince = "2026-12-21T07:06:30Z"
        ingest(second)
        XCTAssertEqual(store.finishedCount, 2)
        XCTAssertEqual(store.sessions.first { $0.id == id }?.stateSince, "2026-12-21T07:06:30Z")
    }

    func testMissingRootEvidenceCannotCreateACompletionOrBeAcceptedByAVisit() throws {
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
        var alerts: [DeckState] = []
        store.didTransition = { alerts.append($0.displayState) }
        var rows = ["working", "waiting", "idle", "ambiguous", "child"].map { session("codex:" + $0, .codex, state: .working) }
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: rows))
        rows[1] = session("codex:waiting", .codex, state: .waitingInput)
        rows[2] = session("codex:idle", .codex, state: .idle)
        rows[3] = TestSupport.aggregate(id: "codex:ambiguous", harness: .codex, state: .finished,
                                        reason: "unknown", cwd: "/tmp/alpha", title: "Private task")
        rows[3].instances[0].metadata.completionRead = true
        rows[4] = session("codex:child", .codex)
        rows[4].rootInstanceId = "codex:missing"
        rows[4].instances[0].parentInstanceId = "codex:missing"
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: rows))
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertFalse(store.sessions.contains { $0.displayState == .finished })
        XCTAssertEqual(alerts, [.waitingInput])
        let lostAt = "2026-12-21T07:03:00Z"
        store.ingestSnapshot(.init(capturedAt: lostAt, sessions: rows.map {
            TestSupport.aggregate(id: $0.sessionId, harness: .codex, state: .stale, reason: "heartbeat_timeout",
                                  cwd: "/tmp/alpha", title: "Private task", updatedAt: lostAt)
        }))
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).unknown, 5)
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }

    func testReplacingTheNativeRootDoesNotInheritAcceptanceOrLetItsLateExitHideNewActivity() throws {
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
        let id = "codex:thread"
        func row(_ root: String, _ state: DeckState, _ reason: String, _ time: String) -> MonitorSessionAggregate {
            var item = TestSupport.aggregate(id: id, harness: .codex, state: state, reason: reason,
                                             cwd: "/tmp/alpha", title: "Private task", updatedAt: time, turnGeneration: 0)
            item.rootInstanceId = root
            item.instances[0].instanceId = root
            return item
        }
        func ingest(_ row: MonitorSessionAggregate) {
            store.ingestSnapshot(.init(capturedAt: row.updatedAt, sessions: [row]))
        }
        ingest(row("codex:old", .finished, "turn_completed", finishedAt))
        store.acknowledgeSession(id)
        ingest(row("codex:new", .finished, "turn_completed", finishedAt))
        XCTAssertEqual(store.attentionQueue.map(\.nativeSessionId), ["new"])
        ingest(row("codex:new", .working, "running", "2026-12-21T07:04:00Z"))
        ingest(row("codex:old", .stale, "process_lost", "2026-12-21T07:05:00Z"))
        XCTAssertEqual(store.selection?.nativeSessionId, "new")
        XCTAssertEqual(store.runningCount, 1)
        ingest(row("codex:new", .stale, "process_lost", "2026-12-21T07:06:00Z"))
        XCTAssertEqual(store.selection?.displayState, .stale)
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }

    func testLossCannotTransferAcceptedResultAcrossHostBranchesOrProcessReplacements() throws {
        struct Resolver: SessionHostResolving {
            func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
                var hosts: [String: DeckHost] = [:]
                for row in snapshot.sessions {
                    let parent = row.rootInstance?.forkedFrom
                    hosts[row.sessionId] = .t3(.init(threadId: parent == nil ? "original" : "fork", forkedFromThreadId: parent))
                }
                return ResolvedSnapshotHosts(hostsBySessionID: hosts)
            }
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: Resolver())
        let id = "codex:reused"
        var completed = session(id, .codex)
        completed.instances[0].process = .init(pid: 300, startedAt: "2026-12-21T06:59:00Z")
        let lostAt = "2026-12-21T07:05:00Z"
        func ingest(_ row: MonitorSessionAggregate) {
            store.ingestSnapshot(.init(capturedAt: row.updatedAt, sessions: [row]))
        }
        var lost = TestSupport.aggregate(id: id, harness: .codex, state: .stale, reason: "process_lost",
                                         cwd: "/tmp/alpha", title: "Private task", updatedAt: lostAt)
        ingest(completed)
        store.acknowledgeSession(id)
        lost.instances[0].process = .init(pid: 300, startedAt: "2026-12-21T07:02:00Z")
        ingest(lost)
        XCTAssertEqual(store.selection?.displayState, .stale)
        ingest(completed)
        lost.instances[0].process = completed.instances[0].process
        lost.instances[0].forkedFrom = "original"
        ingest(lost)
        XCTAssertEqual(store.selection?.displayState, .stale)
        completed.instances[0].forkedFrom = "original"
        ingest(completed)
        XCTAssertEqual(store.attentionQueue.map(\.host.t3ThreadId), ["fork"])
    }

    func testErrorRetainsOriginalTimeAndReadStateAcrossLossExitAndRecovery() throws {
        struct Resolver: SessionHostResolving {
            func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
                ResolvedSnapshotHosts(
                    hostsBySessionID: ["codex:failed": .codexDesktop(nativeSessionId: "failed", workspacePath: nil)],
                    persistentHostSessionIDs: ["codex:failed"],
                    lastVisitedAtBySessionID: ["codex:failed": Date(timeIntervalSince1970: 1_900_000_000)]
                )
            }
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: Resolver())
        var alerts: [DeckState] = []
        store.didTransition = { alerts.append($0.displayState) }
        let id = "codex:failed"
        func row(_ state: DeckState, _ reason: String, _ time: String) -> MonitorSessionAggregate {
            TestSupport.aggregate(id: id, harness: .codex, state: state,
                                  lifecycle: reason == "exited" ? .ended : .alive, reason: reason,
                                  cwd: "/tmp/alpha", title: "部署", updatedAt: time)
        }
        func ingest(_ row: MonitorSessionAggregate) {
            store.ingestSnapshot(.init(capturedAt: row.updatedAt, sessions: [row]))
        }
        var failure = row(.error, "runtime_error", finishedAt)
        failure.instances[0].metadata.completionRead = true
        let lost = row(.stale, "process_lost", "2026-12-21T07:02:00Z")
        let exit = row(.finished, "exited", "2026-12-21T07:03:00Z")
        ingest(row(.working, "running", "2026-12-21T06:59:00Z"))
        ingest(failure)
        store.selectSession(id, acknowledge: false)
        let originalLighting = store.surfaceSnapshot.ambientActivity
        for unread in [true, false] {
            for event in [lost, lost, exit, failure, failure] {
                ingest(event)
                XCTAssertEqual(store.dashboardSurface.items.map(\.state), [.error])
                XCTAssertEqual(store.surfaceSnapshot.projectedItems.map(\.state), [.error])
                XCTAssertEqual(store.selection?.stateSince, finishedAt)
                XCTAssertEqual(store.selection?.hasUnseenError, unread)
                XCTAssertEqual(store.attentionQueue.map(\.id), unread ? [id] : [])
                XCTAssertEqual(store.errorCount, unread ? 1 : 0)
                XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).errors, unread ? 1 : 0)
                XCTAssertEqual(store.surfaceSnapshot.macroState, unread ? .error : .idle)
                XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.menuBarLighting),
                               unread ? .error : .idle)
                if unread { XCTAssertEqual(store.surfaceSnapshot.ambientActivity, originalLighting) }
                XCTAssertEqual(alerts, [.error])
            }
            let displayed = try XCTUnwrap(store.selection)
            ingest(lost)
            store.acknowledgeSession(displayed)
            XCTAssertEqual(store.selection?.displayState, .error)
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(store.surfaceSnapshot.macroState, .idle)
        }
        var archived = exit
        archived.archived = true
        ingest(archived)
        XCTAssertTrue(store.sessions.isEmpty)
        ingest(failure)
        XCTAssertEqual(store.errorCount, 0)
    }

    func testColdReplayOfAnErrorDoesNotRestartItsFlashOrLoseAcknowledgementWhenTheCounterReturns() throws {
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
        let failure = session("codex:failed", .codex, state: .error)
        func ingest(_ row: MonitorSessionAggregate) {
            store.ingestSnapshot(.init(capturedAt: row.updatedAt, sessions: [row]))
        }
        ingest(failure)
        let original = store.surfaceSnapshot.ambientActivity
        var replay = failure
        replay.instances[0].turnGeneration = 0
        replay.updatedAt = "2026-12-21T07:01:00Z"
        ingest(replay)
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity, original)
        let lost = TestSupport.aggregate(id: failure.sessionId, harness: .codex, state: .stale, reason: "process_lost",
                                         cwd: "/tmp/alpha", title: "部署", updatedAt: "2026-12-21T07:02:00Z",
                                         turnGeneration: 0)
        ingest(lost)
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity, original)
        store.acknowledgeSession(failure.sessionId)
        for row in [failure, replay, lost, failure] {
            ingest(row)
            XCTAssertEqual(store.selection?.displayState, .error)
            XCTAssertTrue(store.attentionQueue.isEmpty)
        }
        var retry = failure
        retry.instances[0].turnGeneration += 1
        ingest(retry)
        XCTAssertEqual(store.errorCount, 1)
    }

    func testHostRefreshDuringAsyncErrorIngestionCannotEraseTheResultBeforeLoss() async {
        final class RefreshingResolver: SessionHostResolving, @unchecked Sendable {
            private let lock = NSLock()
            private var refresh: (@Sendable () -> Void)?

            func setWorkspaceProbeUpdatedHandler(_ handler: (@Sendable () -> Void)?) {
                lock.withLock { refresh = handler }
            }

            func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
                if snapshot.sessions.first?.aggregatedState == .error {
                    let update = lock.withLock { refresh }
                    update?()
                }
                return .init()
            }
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: RefreshingResolver())
        let id = "codex:failed"
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [session(id, .codex, state: .working)]))
        let failure = TestSupport.aggregate(id: id, harness: .codex, state: .error, reason: "api_error",
                                            cwd: "/tmp/alpha", title: "部署", updatedAt: "2026-12-21T07:01:00Z")
        await store.ingestSnapshotAsync(.init(capturedAt: failure.updatedAt, sessions: [failure]))
        let lost = TestSupport.aggregate(id: id, harness: .codex, state: .stale, reason: "process_lost",
                                         cwd: "/tmp/alpha", title: "部署", updatedAt: "2026-12-21T07:02:00Z")
        await store.ingestSnapshotAsync(.init(capturedAt: lost.updatedAt, sessions: [lost]))
        XCTAssertEqual(store.attentionQueue.map(\.id), [id])
        XCTAssertEqual(store.selection?.displayState, .error)
        XCTAssertEqual(store.selection?.stateSince, failure.updatedAt)
    }

    func testRescannedErrorCannotReplaceANewerTurnEvenAfterObservationLoss() {
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
        let id = "codex:original"
        var fork = session("codex:fork", .codex, state: .error)
        fork.instances[0].forkedFrom = id
        func ingest(_ row: MonitorSessionAggregate) {
            store.ingestSnapshot(.init(capturedAt: row.updatedAt, sessions: [row, fork]))
        }
        var first = session(id, .codex, state: .error)
        ingest(first)
        store.acknowledgeSession(fork.sessionId)
        first.instances[0].turnGeneration = 0
        first.updatedAt = "2026-12-21T07:09:00Z"
        for (state, time) in [(DeckState.working, "07:04"), (.waitingInput, "07:05"), (.stale, "07:06")] {
            let next = TestSupport.aggregate(id: id, harness: .codex, state: state,
                                             reason: state == .stale ? "process_lost" : "running",
                                             cwd: "/tmp/alpha", title: "部署",
                                             updatedAt: "2026-12-21T\(time):00Z", turnGeneration: 0)
            ingest(next)
            ingest(first)
            XCTAssertEqual(store.sessions.first { $0.id == id }?.displayState, state)
            XCTAssertEqual(store.errorCount, 0)
            XCTAssertEqual(store.attentionQueue.map(\.id), state == .waitingInput ? [id] : [])
        }
        first.instances[0].stateSince = "2026-12-21T07:07:00Z"
        ingest(first)
        XCTAssertEqual(store.attentionQueue.map(\.id), [id])
        XCTAssertEqual(store.errorCount, 1)
    }

    func testRestartNeedsTheOriginalTurnEventBeforeRestoringResultsAfterLoss() throws {
        let directory = try fixture()
        for (state, reason, read) in [
            (DeckState.finished, "turn_completed", false), (.finished, "turn_completed", true),
            (.error, "runtime_error", false), (.error, "runtime_error", true),
            (.idle, "user_interrupted", false), (.finished, "cancelled", false)
        ] {
            let preferences = PreferenceStore(url: directory.appendingPathComponent("\(reason)-\(read).json"))
            let id = "codex:task"
            let cancelled = reason == "user_interrupted" || reason == "cancelled"
            let pending = !read && !cancelled
            var result = TestSupport.aggregate(id: id, harness: .codex, state: state, reason: reason,
                                               cwd: "/tmp/alpha", title: "Private task", updatedAt: finishedAt,
                                               turnGeneration: 7)
            let first = DeckStore(persistence: preferences, defaultProject: nil)
            first.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [result]))
            if read { first.acknowledgeSession(id) }
            first.flushPersistence()

            let restarted = DeckStore(persistence: preferences, defaultProject: nil)
            var alerts: [DeckState] = []
            restarted.didTransition = { alerts.append($0.displayState) }
            let lostAt = "2026-12-21T07:02:00Z"
            restarted.ingestSnapshot(.init(capturedAt: lostAt, sessions: []))
            XCTAssertFalse(restarted.sessions.contains(where: \.isAlive))
            XCTAssertFalse(restarted.canUseQuickCommandsOnSelection)
            restarted.flushPersistence()
            var lost = TestSupport.aggregate(id: id, harness: .codex, state: .stale, reason: "process_lost",
                                             cwd: "/tmp/alpha", title: "Private task", updatedAt: lostAt,
                                             turnGeneration: 7)
            // Even a matching non-zero counter, title and session ID are not a turn event.
            restarted.ingestSnapshot(.init(capturedAt: lostAt, sessions: [lost]))
            XCTAssertEqual(restarted.selection?.displayState, .stale)
            XCTAssertTrue(restarted.attentionQueue.isEmpty)

            result.instances[0].turnGeneration = 0
            result.instances[0].metadata.title = "Renamed"
            restarted.ingestSnapshot(.init(capturedAt: lostAt, sessions: [result]))
            for counter in [0, 7] {
                lost.instances[0].turnGeneration = counter
                restarted.ingestSnapshot(.init(capturedAt: lostAt, sessions: [lost]))
                let restored = try XCTUnwrap(restarted.selection)
                XCTAssertEqual(restored.displayState, cancelled ? .idle : state, reason)
                XCTAssertEqual(restored.isCancelled, cancelled, reason)
                XCTAssertEqual(restored.stateSince, finishedAt, reason)
                XCTAssertFalse(restored.isMonitoringAvailable)
                XCTAssertEqual(restarted.attentionQueue.map(\.id), pending ? [id] : [], reason)
                XCTAssertEqual(restarted.finishedCount, pending && state == .finished ? 1 : 0)
                XCTAssertEqual(restarted.errorCount, pending && state == .error ? 1 : 0)
                XCTAssertEqual(restarted.surfaceSnapshot.macroState, pending ? (state == .error ? .error : .finished) : .idle)
                XCTAssertTrue(alerts.isEmpty)
            }
            restarted.flushPersistence()
        }
    }

    func testArchivedReminderRecordsKeepOnlyOriginalResultAndRoutingIdentifiers() throws {
        struct Hosts: SessionHostResolving {
            func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
                .init(hostsBySessionID: [
                    "codex:child": .t3(.init(threadId: "t3-fork", sourceThreadId: "t3-fork", forkedFromThreadId: "t3-parent",
                                              forkedFromTitle: "PRIVATE parent", title: "PRIVATE title",
                                              worktreePath: "/PRIVATE/worktree", environmentId: "env")),
                    "codex:desktop": .codexDesktop(nativeSessionId: "desktop", workspacePath: "/PRIVATE/work")
                ])
            }
        }
        let preferences = PreferenceStore(url: try fixture().appendingPathComponent("preferences.json"))
        let local = FileSessionReadStateStore(preferencesURL: preferences.url)
        let store = DeckStore(persistence: preferences, defaultProject: nil, hostResolver: Hosts())
        var fork = session("codex:child", .codex)
        fork.instances[0].forkedFrom = "codex:source"
        fork.instances[0].activitySummary = "PRIVATE reply"
        fork.instances[0].metadata.workspaceRoot = "/PRIVATE/project"
        let failure = TestSupport.aggregate(id: "codex:desktop", harness: .codex, state: .error,
                                            reason: "runtime_error", cwd: "/PRIVATE/work", title: "PRIVATE conversation",
                                            updatedAt: finishedAt, blockerSummary: "PRIVATE prompt", errorMessage: "PRIVATE error")
        var rows = [fork, failure]
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: rows))
        for index in rows.indices { rows[index].archived = true }
        store.ingestSnapshot(.init(capturedAt: "2026-12-21T08:00:00Z", sessions: rows))
        store.flushPersistence()
        let reopened = DeckStore(persistence: preferences, defaultProject: nil, hostResolver: Hosts())
        reopened.ingestSnapshot(.init(capturedAt: "2026-12-21T19:00:00Z", sessions: []))
        reopened.flushPersistence()
        XCTAssertFalse(reopened.sessions.contains(where: \.isAlive))
        XCTAssertFalse(reopened.canUseQuickCommandsOnSelection)
        let records = local.loadRecords()
        let noon = try XCTUnwrap(DeckSession.parseISO8601("2026-12-21T19:00:00Z"))
        let saved = try XCTUnwrap(records["t3:t3-fork"]?.pendingResult(at: noon))
        XCTAssertEqual(saved.harness, .codex)
        XCTAssertEqual(saved.watermark.stateSince, finishedAt)
        XCTAssertEqual(saved.watermark.forkedFrom, "codex:source")
        XCTAssertEqual(saved.watermark.rootInstanceId, "codex:child")
        XCTAssertEqual(saved.host, .t3(.init(threadId: "t3-fork", sourceThreadId: "t3-fork",
                                            forkedFromThreadId: "t3-parent", environmentId: "env")))
        XCTAssertEqual(saved.host.deepLink, "t3code://threads/env/t3-fork")
        let error = try XCTUnwrap(records[failure.sessionId]?.pendingResult(at: noon))
        XCTAssertEqual(error.host, .codexDesktop(nativeSessionId: "desktop", workspacePath: nil))
        XCTAssertEqual(error.watermark.state, .error)
        XCTAssertEqual(error.watermark.stateSince, finishedAt)
        XCTAssertTrue(local.load().isEmpty)
        let json = try String(contentsOf: local.url, encoding: .utf8)
        for forbidden in ["PRIVATE", "Private task", "alpha", "test-model", "instances", "cwd", "workspace", "summary",
                          "title", "activitySummary", "errorMessage", "pendingBlockers", "completionRead", "lastSeenAt"] {
            XCTAssertFalse(json.contains(forbidden), forbidden)
        }
    }

    func testOnlyPendingRecordsCanBeReusedBeforeTheOriginal24HourDeadline() throws {
        let preferences = PreferenceStore(url: try fixture().appendingPathComponent("preferences.json"))
        let local = FileSessionReadStateStore(preferencesURL: preferences.url)
        let store = DeckStore(persistence: preferences, defaultProject: nil)
        let finished = session("codex:done", .codex)
        let failed = session("claude:failed", .claude, state: .error)
        let read = session("codex:read", .codex, state: .error)
        let accepted = session("codex:accepted", .codex)
        let cancelled = TestSupport.aggregate(id: "codex:cancelled", harness: .codex, state: .idle,
                                              reason: "user_interrupted", cwd: "/tmp/alpha", title: "Cancelled")
        let rows = [finished, failed, read, accepted, cancelled, session("codex:unknown", .codex, state: .stale)]
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: rows))
        store.acknowledgeSession(accepted.sessionId)
        store.acknowledgeSession(read.sessionId)
        let loss = "2026-12-21T07:12:00Z"
        let lost = rows.map {
            TestSupport.aggregate(id: $0.sessionId, harness: $0.harness, state: .stale,
                                  reason: "process_lost", cwd: "/tmp/alpha", title: "Renamed", updatedAt: loss)
        }
        store.ingestSnapshot(.init(capturedAt: loss, sessions: lost))
        store.ingestSnapshot(.init(capturedAt: "2026-12-21T08:00:00Z", sessions: []))
        store.flushPersistence()
        let records = local.loadRecords()
        func eligible(_ time: String) throws -> Set<String> {
            let now = try XCTUnwrap(DeckSession.parseISO8601(time))
            return Set(records.compactMapValues { $0.pendingResult(at: now) }.keys)
        }
        XCTAssertEqual(try eligible("2026-12-21T06:59:59Z"), [])
        XCTAssertEqual(try eligible("2026-12-22T06:59:59.999Z"), [finished.sessionId, failed.sessionId])
        XCTAssertEqual(try eligible("2026-12-22T07:00:00Z"), [])
        let reopened = DeckStore(persistence: preferences, defaultProject: nil)
        reopened.ingestSnapshot(.init(capturedAt: "2026-12-22T07:00:01Z", sessions: rows))
        XCTAssertEqual(Set(reopened.attentionQueue.map(\.id)), [finished.sessionId, failed.sessionId])
        reopened.flushPersistence()
        XCTAssertEqual(Set(local.load().keys), [accepted.sessionId, read.sessionId])
    }

    func testBadEntriesDoNotEraseLegacyAcknowledgementsOrSupplyReminderIdentity() throws {
        let preferences = PreferenceStore(url: try fixture().appendingPathComponent("preferences.json"))
        let settings = try JSONEncoder().encode(DeckPreferences(projects: []))
        try settings.write(to: preferences.url)
        let local = FileSessionReadStateStore(preferencesURL: preferences.url)
        let good = session("codex:good", .codex)
        let old = session("codex:legacy", .codex)
        let first = DeckStore(persistence: preferences, defaultProject: nil)
        first.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [good]))
        first.flushPersistence()

        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: local.url)) as? [String: Any])
        entries[old.sessionId] = ["state": "finished", "stateSince": finishedAt, "turnGeneration": 1]
        entries["codex:invalid"] = "not a record"
        entries["codex:broken"] = ["result": ["watermark": "incomplete"]]
        for (id, change) in [
            ("missing", ["rootInstanceId": NSNull()] as [String: Any]),
            ("empty", ["rootInstanceId": " "]), ("bad-date", ["stateSince": "PRIVATE"]),
            ("bad-counter", ["turnGeneration": -2]), ("missing-host", ["hostThreadId": "t3-fork"]),
            ("broken-cancellation", ["cancellationReason": "PRIVATE"])
        ] {
            var event: [String: Any] = ["state": "finished", "stateSince": finishedAt,
                                         "turnGeneration": 1, "rootInstanceId": "codex:" + id,
                                         "owner": ["harness": "codex", "isFork": false]]
            event.merge(change) { _, new in new }
            entries["codex:" + id] = ["result": ["watermark": event, "fallbackKind": "unknownTerminal"]]
        }
        try JSONSerialization.data(withJSONObject: entries).write(to: local.url)
        let now = try XCTUnwrap(DeckSession.parseISO8601(finishedAt))
        let loaded = local.loadRecords()
        XCTAssertEqual(Set(loaded.compactMapValues { $0.pendingResult(at: now) }.keys), [good.sessionId])
        XCTAssertEqual(Set(local.load().keys), [old.sessionId])
        let reopened = DeckStore(persistence: preferences, defaultProject: nil)
        reopened.ingestSnapshot(.init(capturedAt: finishedAt, sessions: []))
        reopened.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [old, good]))
        XCTAssertEqual(reopened.attentionQueue.map(\.id), [good.sessionId])
        reopened.acknowledgeSession(good.sessionId)
        reopened.flushPersistence()
        XCTAssertEqual(try Data(contentsOf: preferences.url), settings)
        XCTAssertEqual(Set(local.loadRecords().keys), [good.sessionId, old.sessionId])
        XCTAssertFalse(try String(contentsOf: local.url, encoding: .utf8).contains("PRIVATE"))
    }

    func testRestartPrunesMixedResultsAndReadMarkersInOneBudgetEvenWithoutNewReads() throws {
        let preferences = PreferenceStore(url: try fixture().appendingPathComponent("preferences.json"))
        let local = FileSessionReadStateStore(preferencesURL: preferences.url)
        let store = DeckStore(persistence: preferences, defaultProject: nil)
        let active = session("codex:active", .codex)
        let inactive = session("codex:inactive", .codex, state: .error)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [active, inactive]))
        store.flushPersistence()
        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: local.url)) as? [String: Any])
        for i in 0..<2048 {
            entries["codex:old-\(i)"] = ["state": "finished", "turnGeneration": 1,
                "stateSince": i == 0 ? "2026-12-21T07:05:00Z" : "2026-12-21T07:10:00Z"]
        }
        try JSONSerialization.data(withJSONObject: entries).write(to: local.url)
        let restarted = DeckStore(persistence: preferences, defaultProject: nil)
        restarted.ingestSnapshot(.init(capturedAt: "2026-12-21T08:00:00Z", sessions: [active]))
        restarted.flushPersistence()
        let kept = local.loadRecords()
        XCTAssertEqual(kept.count, 2048)
        XCTAssertNotNil(kept[active.sessionId])
        XCTAssertNil(kept[inactive.sessionId])
        XCTAssertNil(kept["codex:old-0"])
        XCTAssertNotNil(kept["codex:old-1"])
        XCTAssertEqual(restarted.attentionQueue.map(\.id), [active.sessionId])
    }

    func testRestartDoesNotTransferReadStateOrNotificationSuppressionToAnotherSource() throws {
        struct Target: SessionHostResolving {
            var thread = "one"
            var parent = "parent"
            var environment = "local"
            func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
                .init(hostsBySessionID: ["codex:task": .t3(.init(threadId: thread, forkedFromThreadId: parent,
                                                                environmentId: environment))])
            }
        }
        let directory = try fixture()
        for change in ["root", "fork", "role", "group", "host", "parent", "environment", "harness", "turn"] {
            let preferences = PreferenceStore(url: directory.appendingPathComponent(change + ".json"))
            let original = DeckStore(persistence: preferences, defaultProject: nil, hostResolver: Target())
            var row = session("codex:task", .codex)
            original.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
            original.acknowledgeSession("t3:one")
            original.flushPersistence()

            var target = Target()
            switch change {
            case "root":
                row.rootInstanceId = "codex:replacement"
                row.instances[0].instanceId = "codex:replacement"
            case "fork": row.instances[0].forkedFrom = "codex:other"
            case "role": row.instances[0].role = "fork"
            case "group": row.groupId = "other"
            case "host": target.thread = "two"
            case "parent": target.parent = "other"
            case "environment": target.environment = "remote"
            case "harness":
                row.harness = .claude
                row.instances[0].harness = .claude
            default: row.instances[0].turnGeneration += 1
            }
            let restarted = DeckStore(persistence: preferences, defaultProject: nil, hostResolver: target)
            var alerts = [String]()
            restarted.didTransition = { alerts.append($0.id) }
            var start = row
            start.aggregatedState = .working
            start.instances[0].primaryState = .working
            start.instances[0].reason = "running"
            start.instances[0].stateSince = "2026-12-21T06:59:00Z"
            restarted.ingestSnapshot(.init(capturedAt: finishedAt, sessions: []))
            restarted.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [start]))
            restarted.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
            let expectedID = change == "host" ? "t3:two" : "t3:one"
            XCTAssertEqual(restarted.attentionQueue.map(\.id), [expectedID], change)
            XCTAssertEqual(alerts, [expectedID], change)
            restarted.flushPersistence()
        }
    }

    func testANewOwnerTurnRetiresThePreviousReminderAcrossRestartsWithoutTouchingAFork() throws {
        struct Hosts: SessionHostResolving {
            func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
                let owner = DeckHost.t3(.init(threadId: "owner", environmentId: "local"))
                return .init(hostsBySessionID: [
                    "codex:old": owner, "codex:new": owner,
                    "codex:fork": .t3(.init(threadId: "fork", forkedFromThreadId: "owner", environmentId: "local"))
                ])
            }
        }
        let directory = try fixture()
        for nextID in ["codex:old", "codex:new"] {
            let preferences = PreferenceStore(url: directory.appendingPathComponent(nextID + ".json"))
            let local = FileSessionReadStateStore(preferencesURL: preferences.url)
            let store = DeckStore(persistence: preferences, defaultProject: nil, hostResolver: Hosts())
            let fork = session("codex:fork", .codex, state: .error)
            let previous = session("codex:old", .codex)
            store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [previous, fork]))
            store.flushPersistence()
            let next = TestSupport.aggregate(id: nextID, harness: .codex, state: .working, cwd: "/tmp/alpha",
                                             title: "Private task", updatedAt: "2026-12-21T07:10:00Z", turnGeneration: 0)
            let restarted = DeckStore(persistence: preferences, defaultProject: nil, hostResolver: Hosts())
            restarted.ingestSnapshot(.init(capturedAt: next.updatedAt, sessions: [next]))
            restarted.ingestSnapshot(.init(capturedAt: "2026-12-21T07:11:00Z", sessions: []))
            restarted.flushPersistence()
            let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-21T07:12:00Z"))
            XCTAssertEqual(Set(local.loadRecords().compactMapValues { $0.pendingResult(at: now) }.keys), ["t3:fork"])
            XCTAssertTrue(local.load().isEmpty)
            let reopened = DeckStore(persistence: preferences, defaultProject: nil, hostResolver: Hosts())
            let lost = TestSupport.aggregate(id: nextID, harness: .codex, state: .stale, reason: "process_lost",
                                             cwd: "/tmp/alpha", title: "Private task", updatedAt: "2026-12-21T07:12:00Z",
                                             turnGeneration: 0)
            reopened.ingestSnapshot(.init(capturedAt: lost.updatedAt, sessions: [lost]))
            XCTAssertEqual(reopened.sessions.first { $0.id == "t3:owner" }?.displayState, .stale)
            reopened.ingestSnapshot(.init(capturedAt: lost.updatedAt, sessions: [previous]))
            XCTAssertTrue(reopened.attentionQueue.isEmpty)
            reopened.flushPersistence()
        }
    }

    func testFirstColdCompletionCanAcquireALiveCounterExactlyOnce() throws {
        let preferences = PreferenceStore(url: try fixture().appendingPathComponent("preferences.json"))
        var pending = session("codex:pending", .codex)
        var read = session("codex:read", .codex)
        pending.instances[0].turnGeneration = 0
        read.instances[0].turnGeneration = 0
        let first = DeckStore(persistence: preferences, defaultProject: nil)
        first.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [pending, read]))
        first.acknowledgeSession(read.sessionId)
        first.flushPersistence()

        let restarted = DeckStore(persistence: preferences, defaultProject: nil)
        var alerts = [String]()
        restarted.didTransition = { alerts.append($0.id) }
        restarted.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [pending, read]))
        for counter in [1, 2] {
            pending.instances[0].turnGeneration = counter
            read.instances[0].turnGeneration = counter
            restarted.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [pending, read]))
            if counter == 1 {
                XCTAssertTrue(alerts.isEmpty)
                XCTAssertEqual(restarted.attentionQueue.map(\.id), [pending.sessionId])
            } else {
                XCTAssertEqual(alerts.sorted(), [pending.sessionId, read.sessionId])
                XCTAssertEqual(restarted.finishedCount, 2)
            }
        }
        restarted.flushPersistence()
    }

    func testWorkerFailureCannotLeaveAnIndependentRecordOrRearmItsOwnersCompletion() throws {
        let preferences = PreferenceStore(url: try fixture().appendingPathComponent("preferences.json"))
        let local = FileSessionReadStateStore(preferencesURL: preferences.url)
        let done = session("codex:main", .codex)
        let worker = TestSupport.aggregate(id: "agy:worker", harness: .agy, state: .error, reason: "api_error",
                                           cwd: "/tmp/alpha", title: "Worker", updatedAt: "2026-12-21T07:01:00Z")
        let hosts = StaticMapHostResolver(hosts: [
            done.sessionId: .t3(.init(threadId: "owner", environmentId: "local")),
            worker.sessionId: .t3(.init(threadId: "owner", sourceThreadId: "worker", isSubagentSource: true,
                                         environmentId: "local"))
        ])
        var alerts: [String] = []
        func start() -> DeckStore {
            let store = DeckStore(persistence: preferences, defaultProject: nil, hostResolver: hosts)
            store.didTransition = { if $0.displayState == .finished { alerts.append($0.id) } }
            return store
        }
        let first = start()
        first.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [session(done.sessionId, .codex, state: .working)]))
        first.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [done]))
        first.ingestSnapshot(.init(capturedAt: worker.updatedAt, sessions: [done, worker]))
        XCTAssertEqual(first.errorCount, 1)
        first.flushPersistence()
        let restarted = start()
        restarted.ingestSnapshot(.init(capturedAt: worker.updatedAt, sessions: [done, worker]))
        restarted.ingestSnapshot(.init(capturedAt: worker.updatedAt, sessions: [done]))
        XCTAssertEqual(restarted.attentionQueue.map(\.id), ["t3:owner"])
        XCTAssertEqual(alerts, ["t3:owner"])
        restarted.ingestSnapshot(.init(capturedAt: worker.updatedAt, sessions: [worker]))
        restarted.ingestSnapshot(.init(capturedAt: worker.updatedAt, sessions: []))
        restarted.flushPersistence()
        XCTAssertEqual(Set(local.loadRecords().keys), ["t3:owner"])
    }

    func testDelayedHostResolutionUpgradesTheStoredTargetWithoutRearmingTheTurn() throws {
        let preferences = PreferenceStore(url: try fixture().appendingPathComponent("preferences.json"))
        let local = FileSessionReadStateStore(preferencesURL: preferences.url)
        let now = try XCTUnwrap(DeckSession.parseISO8601(finishedAt))
        let row = session("codex:task", .codex)
        let resolved = DeckHost.t3(.init(threadId: "thread", environmentId: "local"))
        let known = StaticMapHostResolver(hosts: [row.sessionId: resolved])
        let unknown = StaticMapHostResolver(hosts: [:])
        var alerts = [String]()
        for host in [unknown, known, unknown] {
            let store = DeckStore(persistence: preferences, defaultProject: nil, hostResolver: host)
            store.didTransition = { alerts.append($0.id) }
            store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
            store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: []))
            store.flushPersistence()
        }
        XCTAssertTrue(alerts.isEmpty)
        XCTAssertEqual(local.loadRecords()["t3:thread"]?.pendingResult(at: now)?.host, resolved)
    }

    func testOlderColdResultCannotReplaceTheLastConfirmedTurnOrItsNotificationBaseline() throws {
        let preferences = PreferenceStore(url: try fixture().appendingPathComponent("preferences.json"))
        let local = FileSessionReadStateStore(preferencesURL: preferences.url)
        let first = DeckStore(persistence: preferences, defaultProject: nil)
        let previous = session("codex:task", .codex)
        var latest = previous
        latest.instances[0].stateSince = "2026-12-21T07:05:00Z"
        latest.instances[0].turnGeneration = 2
        first.ingestSnapshot(.init(capturedAt: "2026-12-21T07:05:00Z", sessions: [latest]))
        first.flushPersistence()

        let restarted = DeckStore(persistence: preferences, defaultProject: nil)
        var alerts = [String]()
        restarted.didTransition = { alerts.append($0.stateSince) }
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-21T07:06:00Z"))
        restarted.ingestSnapshot(.init(capturedAt: "2026-12-21T07:06:00Z", sessions: [previous]))
        restarted.flushPersistence()
        let reminder = local.loadRecords()[latest.sessionId]?.pendingResult(at: now)
        XCTAssertEqual(reminder?.watermark.stateSince, "2026-12-21T07:05:00Z")
        XCTAssertFalse(restarted.attentionQueue.contains { $0.stateSince == self.finishedAt })
        restarted.ingestSnapshot(.init(capturedAt: "2026-12-21T07:06:10Z", sessions: [latest]))
        XCTAssertEqual(restarted.attentionQueue.map(\.stateSince), ["2026-12-21T07:05:00Z"])
        XCTAssertTrue(alerts.isEmpty)
        restarted.flushPersistence()
    }

    func testLocalAcknowledgementsSurviveEmptyStartupAndMonitorRestartButNotAnotherTurn() throws {
        let root = try fixture()
        let preferences = PreferenceStore(url: root.appendingPathComponent("preferences.json"))
        let finished = session("codex:completed", .codex)
        let failure = session("claude:failed", .claude, state: .error)
        let unread = session("agy:other", .agy)
        var snapshot = MonitorSnapshot(capturedAt: finishedAt, sessions: [finished, failure, unread])
        let empty = MonitorSnapshot(capturedAt: finishedAt, sessions: [])
        let original = DeckStore(persistence: preferences, defaultProject: nil)
        original.ingestSnapshot(snapshot)
        original.selectSession(finished.sessionId)
        original.acknowledgeSession(failure.sessionId)
        original.ingestSnapshot(empty)
        original.ingestSnapshot(snapshot)
        XCTAssertEqual(original.attentionQueue.map(\.id), [unread.sessionId])
        original.flushPersistence()

        let reopened = DeckStore(persistence: preferences, defaultProject: nil)
        reopened.ingestSnapshot(empty)
        snapshot.sessions[0].updatedAt = "2026-12-23T06:10:00Z"
        reopened.ingestSnapshot(snapshot)
        XCTAssertEqual(reopened.attentionQueue.map(\.id), [unread.sessionId])
        // Cold scans replay the original completion time without a live turn counter.
        snapshot.sessions[0].instances[0].turnGeneration = 0
        reopened.ingestSnapshot(snapshot)
        XCTAssertEqual(reopened.attentionQueue.map(\.id), [unread.sessionId])

        snapshot.sessions[0].instances[0].stateSince = "2026-12-23T06:11:00Z"
        snapshot.sessions[1].instances[0].turnGeneration += 1
        reopened.ingestSnapshot(snapshot)
        XCTAssertEqual(reopened.finishedCount, 2)
        XCTAssertEqual(reopened.errorCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: preferences.url.path))
    }

    func testDamagedReadStateKeepsUnreadResultsAndDoesNotOverwritePreferences() throws {
        let root = try fixture()
        let preferences = PreferenceStore(url: root.appendingPathComponent("preferences.json"))
        let settings = try JSONEncoder().encode(DeckPreferences(projects: []))
        try settings.write(to: preferences.url)
        let readFile = root.appendingPathComponent("preferences.read-state.json")
        try Data("invalid".utf8).write(to: readFile)
        let row = session("codex:completed", .codex)
        let snapshot = MonitorSnapshot(capturedAt: finishedAt, sessions: [row])
        let store = DeckStore(persistence: preferences, defaultProject: nil)
        store.ingestSnapshot(snapshot)
        XCTAssertEqual(store.finishedCount, 1)
        store.acknowledgeSession(row.sessionId)
        store.flushPersistence()
        XCTAssertEqual(try Data(contentsOf: preferences.url), settings)
        let records = try JSONDecoder().decode([String: SessionStateWatermark].self, from: Data(contentsOf: readFile))
        XCTAssertEqual(records, [row.sessionId: try XCTUnwrap(store.sessions.first).watermark])
        let contents = try String(contentsOf: readFile, encoding: .utf8)
        XCTAssertEqual(contents.components(separatedBy: finishedAt).count - 1, 1,
                       "An accepted result and its read marker share a single event")
    }

    func testT3LostForkAcceptsDelayedVisitOnlyFromItsOriginalEnvironmentWithoutSnapshot() async throws {
        let root = try fixture()
        let path = root.appendingPathComponent("statev2.sqlite").path
        let environment = root.appendingPathComponent("environment-id")
        try "home".write(to: environment, atomically: true, encoding: .utf8)
        try TestSupport.createT3StateV2Fixture(at: path)
        try execute("""
            PRAGMA journal_mode=WAL;
            UPDATE orchestration_v2_projection_threads SET payload_json =
                '{"lineage":{"relationshipToParent":"fork","parentThreadId":"t3-top-claude"}}'
                WHERE thread_id='t3-codex-persisted';
            CREATE TABLE orchestration_v2_projection_runs (thread_id TEXT, ordinal INTEGER, completed_at TEXT);
            INSERT INTO orchestration_v2_projection_runs VALUES ('t3-codex-persisted', 1, '2026-12-21T07:00:00.850Z');
            """, at: path)
        let store = hostReadStore(in: root, withT3: true)
        let original = session("claude:native-claude-top", .claude)
        let fork = session("codex:native-codex-ended-active", .codex)
        let completed = MonitorSnapshot(capturedAt: finishedAt, sessions: [original, fork])
        store.ingestSnapshot(completed)
        let loss = MonitorSnapshot(capturedAt: "2026-12-21T07:02:00Z", sessions: [lost(original), lost(fork)])
        func visitFork(_ time: String) throws {
            try execute("""
                UPDATE orchestration_v2_projection_threads
                SET payload_json=json_set(payload_json,'$.lastVisitedAt','\(time)')
                WHERE thread_id='t3-codex-persisted'
                """, at: path)
        }
        try visitFork("2026-12-21T07:00:00.800Z")
        store.ingestSnapshot(loss)
        XCTAssertEqual(store.finishedCount, 2)
        try "another-environment".write(to: environment, atomically: true, encoding: .utf8)
        try visitFork("2026-12-21T07:00:01Z")
        store.ingestSnapshot(loss)
        store.ingestSnapshot(loss)
        XCTAssertEqual(store.finishedCount, 2)
        try "home".write(to: environment, atomically: true, encoding: .utf8)
        try visitFork("invalid")
        store.ingestSnapshot(loss)
        XCTAssertEqual(store.finishedCount, 2)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        // The visit predates process loss. T3 publishes it only after monitoring is gone.
        try visitFork("2026-12-21T07:00:01Z")
        await TestSupport.waitUntil { store.finishedCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-top-claude"])
        let read = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-codex-persisted" })
        XCTAssertEqual(read.stateSince, finishedAt)
        XCTAssertEqual(read.displayState, .finished)
        XCTAssertFalse(read.isMonitoringAvailable)
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).finished, 1)
        try visitFork("invalid")
        store.ingestSnapshot(completed)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-top-claude"])
    }

    func testT3LostCompletionRejectsVisitsForAReplacedRunOrDifferentNativeRoot() throws {
        let root = try fixture()
        let path = root.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: path)
        try execute("""
            CREATE TABLE orchestration_v2_projection_runs (
                run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT
            );
            INSERT INTO orchestration_v2_projection_runs VALUES
                ('first', 't3-codex-persisted', 'pt-4', 1, '2026-12-21T07:00:00.250Z');
            """, at: path)
        let store = hostReadStore(in: root, withT3: true)
        let finished = session("codex:native-codex-ended-active", .codex)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [finished]))
        let loss = MonitorSnapshot(capturedAt: "2026-12-21T07:02:00Z", sessions: [lost(finished)])
        store.ingestSnapshot(loss)
        try execute("""
            UPDATE orchestration_v2_projection_threads
            SET payload_json='{"lastVisitedAt":"2026-12-21T07:01:00Z"}' WHERE thread_id='t3-codex-persisted';
            UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=2 WHERE provider_thread_id='pt-4';
            INSERT INTO orchestration_v2_projection_runs VALUES
                ('second', 't3-codex-persisted', 'pt-4', 2, '2026-12-21T07:00:59Z');
            """, at: path)
        store.ingestSnapshot(loss)
        XCTAssertEqual(store.finishedCount, 1)
        var second = finished
        second.instances[0].turnGeneration += 1
        second.instances[0].stateSince = "2026-12-21T07:00:59Z"
        store.ingestSnapshot(.init(capturedAt: loss.capturedAt, sessions: [second]))
        XCTAssertEqual(store.finishedCount, 0)

        // The shared session ID still resolves for routing. Its visit belongs to the prior native thread.
        var replacement = second
        replacement.rootInstanceId = "codex:replacement"
        replacement.instances[0].instanceId = "codex:replacement"
        store.ingestSnapshot(.init(capturedAt: loss.capturedAt, sessions: [replacement]))
        store.ingestSnapshot(.init(capturedAt: loss.capturedAt, sessions: [lost(replacement)]))
        XCTAssertEqual(store.attentionQueue.map(\.nativeSessionId), ["replacement"])
    }

    func testLostCompletionsIgnoreImpossibleVisitTimesAndUnrelatedProviderRuns() throws {
        let root = try fixture()
        let path = root.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: path)
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-21T07:03:00Z"))
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        let paths = try createCodexDesktopFixture(
            in: root, originators: [("app", "Codex Desktop")], inboxItems: [("1", "app", nil)]
        )
        let store = hostReadStore(in: root, withT3: true, now: now)
        let rows = [session("codex:app", .codex), session("codex:native-codex-ended-active", .codex),
                    session("claude:native-claude-top", .claude)]
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: rows))
        let loss = MonitorSnapshot(capturedAt: "2026-12-21T07:02:00Z", sessions: rows.map { lost($0) })
        try execute("UPDATE inbox_items SET read_at=\(ms + 86400000)", at: paths.desktopDBPath)
        try execute("""
            CREATE TABLE orchestration_v2_projection_runs (
                run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT
            );
            INSERT INTO orchestration_v2_projection_runs VALUES
                ('other','t3-codex-persisted','another-provider',1,'2026-12-21T07:00:00Z');
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:01:00Z"}';
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2099-01-01T00:00:00Z"}'
            WHERE thread_id='t3-top-claude'
            """, at: path)
        store.ingestSnapshot(loss)
        XCTAssertEqual(Set(store.attentionQueue.map(\.id)), ["codex:app", "t3:t3-codex-persisted", "t3:t3-top-claude"])
        try execute("UPDATE inbox_items SET read_at=\(ms - 1000)", at: paths.desktopDBPath)
        try execute("""
            UPDATE orchestration_v2_projection_runs SET run_id='own', provider_thread_id='pt-4';
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:01:00Z"}'
            """, at: path)
        store.ingestSnapshot(loss)
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }

    func testConsumedT3AndCodexVisitsCannotAcceptASecondRoundedCompletionAfterRestart() throws {
        let root = try fixture()
        let t3 = try t3Fixture(root)
        let clock = TestReminderClock()
        clock.now.addTimeInterval(60)
        let codex = try createCodexDesktopFixture(in: root, originators: [("app", "Codex Desktop")],
                                                  inboxItems: [("i", "app", 1797836400300)])
        try execute("""
            CREATE TABLE orchestration_v2_projection_runs (
              run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT);
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('one','t3-codex-persisted','pt-4',1,'2026-12-21T07:00:00.200Z');
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:00:00.300Z"}'
              WHERE thread_id='t3-codex-persisted';
            """, at: t3)
        let first = hostReadStore(in: root, withT3: true, clock: clock)
        var rows = [session("codex:native-codex-ended-active", .codex), session("codex:app", .codex)]
        let empty = MonitorSnapshot(capturedAt: finishedAt, sessions: [])
        first.ingestSnapshot(.init(capturedAt: finishedAt, sessions: rows))
        XCTAssertEqual(first.finishedCount, 0)
        first.ingestSnapshot(empty)
        first.flushPersistence()
        for i in rows.indices { rows[i].instances[0].turnGeneration += 1 }
        let next = MonitorSnapshot(capturedAt: finishedAt, sessions: rows)
        let restarted = hostReadStore(in: root, withT3: true, clock: clock)
        restarted.ingestSnapshot(next)
        XCTAssertEqual(restarted.finishedCount, 2)
        try execute("""
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:00:00.500Z"}'
              WHERE thread_id='t3-codex-persisted';
            """, at: t3)
        restarted.ingestSnapshot(empty)
        XCTAssertEqual(restarted.finishedCount, 2)
        restarted.flushPersistence()
        let again = hostReadStore(in: root, withT3: true, clock: clock)
        again.ingestSnapshot(empty)
        XCTAssertEqual(again.finishedCount, 2)
        try execute("UPDATE inbox_items SET read_at=1797836400900", at: codex.desktopDBPath)
        try execute("""
            UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=2 WHERE provider_thread_id='pt-4';
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('two','t3-codex-persisted','pt-4',2,'2026-12-21T07:00:00.700Z');
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:00:00.900Z"}'
              WHERE thread_id='t3-codex-persisted';
            """, at: t3)
        again.ingestSnapshot(empty)
        XCTAssertTrue(again.attentionQueue.isEmpty)
    }

    func testT3ErrorNeedsAFreshForegroundOpenForThisRequestNotAnOrdinaryVisit() async throws {
        let root = try fixture()
        let path = try t3Fixture(root)
        let t3 = T3HostAdapter(userdataDirectoryPath: root.path, applicationDirectories: [],
                               cliSearchPaths: [], system: NoopT3SystemBackend())
        let backend = RecordingHostExecutionBackend()
        let store = DeckStore(t3Host: t3, persistence: InMemoryPreferenceStore(), defaultProject: nil,
                              hostResolver: HostResolver(t3Host: t3), hostRouter: HostRouter(backend: backend, t3Host: t3))
        let row = session("codex:native-codex-ended-active", .codex, state: .error)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
        try execute("""
            CREATE TABLE orchestration_v2_projection_runs (
              run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT);
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('first','t3-codex-persisted','pt-4',1,'2026-12-21T07:00:00Z'),
              ('second','t3-codex-persisted','pt-4',2,'2026-12-21T07:00:00Z');
            """, at: path)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
        let target = try XCTUnwrap(store.attentionQueue.first)
        for action in ["visit", "otherThread", "background", "unchanged", "rotated", "different", "open"] {
            if action == "open" {
                try execute("UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=1 WHERE provider_thread_id='pt-4'", at: path)
            }
            backend.activationSucceeds = action != "background"
            backend.onSessionDelivery = { [self] _ in
                guard action != "unchanged" else { return }
                let thread = action == "otherThread" ? "t3-top-claude" : "t3-codex-persisted"
                let opened = action == "visit" ? 1797836400000 : Int64(Date().timeIntervalSince1970 * 1000)
                do {
                    if action == "rotated" {
                        try execute("UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=2 WHERE provider_thread_id='pt-4'", at: path)
                    }
                    try execute("""
                        UPDATE orchestration_v2_projection_threads
                        SET payload_json='{"lastVisitedAt":"\(Date().ISO8601Format())","opens":{"openedAt":\(opened)}}'
                        WHERE thread_id='\(thread)'
                        """, at: path)
                } catch { XCTFail("\(error)") }
            }
            let outcome = await store.jumpSilently(to: target)
            XCTAssertEqual(outcome.openedSession(target), action == "open", action)
            XCTAssertEqual(store.errorCount, action == "open" ? 0 : 1, action)
        }
        XCTAssertNil(store.feedbackBannerSlice.retrySessionID)

        // The new error arrives before T3 advances from the old run.
        var next = row
        next.instances[0].turnGeneration += 1
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [next]))
        let unbound = try XCTUnwrap(store.attentionQueue.first)
        let outcome = await store.jumpSilently(to: unbound)
        XCTAssertFalse(outcome.openedSession(unbound))
        XCTAssertEqual(store.errorCount, 1)
    }

    func testT3PriorRunCannotConsumeNewTurnWhileItsProjectionIsCatchingUp() throws {
        let root = try fixture()
        let path = root.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: path)
        try execute("""
            CREATE TABLE orchestration_v2_projection_runs (
                run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT
            );
            INSERT INTO orchestration_v2_projection_runs VALUES
                ('first','t3-codex-persisted','pt-4',1,'2026-12-21T07:00:00.200Z');
            """, at: path)
        let store = hostReadStore(in: root, withT3: true)
        var row = session("codex:native-codex-ended-active", .codex)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
        // A delayed visit to the prior run appears after a second completion rounded to the same second.
        row.instances[0].turnGeneration += 1
        try execute("""
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:00:00.300Z"}'
            WHERE thread_id='t3-codex-persisted'
            """, at: path)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
        let loss = MonitorSnapshot(capturedAt: "2026-12-21T07:02:00Z", sessions: [lost(row)])
        store.ingestSnapshot(loss)
        XCTAssertEqual(store.finishedCount, 1)
        try execute("""
            UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=2 WHERE provider_thread_id='pt-4';
            INSERT INTO orchestration_v2_projection_runs VALUES
                ('second','t3-codex-persisted','pt-4',2,'2026-12-21T07:00:00.700Z');
            """, at: path)
        store.ingestSnapshot(loss)
        XCTAssertEqual(store.finishedCount, 1)
        try execute("""
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:00:00.900Z"}'
            WHERE thread_id='t3-codex-persisted'
            """, at: path)
        store.ingestSnapshot(loss)
        XCTAssertEqual(store.finishedCount, 0)
    }

    func testT3RootVisitOnlyAcknowledgesMatchingCompletionAndSurvivesRelaunchWithoutT3() async throws {
        let root = try fixture()
        let path = root.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: path)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            INSERT INTO orchestration_v2_projection_provider_threads VALUES (
                'pt-root-agy', 't3-root-agy', NULL, 'antigravity', NULL, 'idle', 1, 1,
                '2026-12-21T07:00:00Z',
                '{"nativeThreadRef":{"driver":"antigravity","nativeId":"native-agy-root","strength":"strong"}}',
                'antigravity', NULL
            );
            """, nil, nil, nil), SQLITE_OK)
        func visit(_ thread: String, _ time: String) {
            let sql = """
            UPDATE orchestration_v2_projection_threads
            SET payload_json = json_set(payload_json, '$.lastVisitedAt', '\(time)') WHERE thread_id = '\(thread)'
            """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        let preferences = PreferenceStore(url: root.appendingPathComponent("preferences.json"))
        let t3Host = T3HostAdapter(
            userdataDirectoryPath: root.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let resolver = HostResolver(t3Host: t3Host)
        let store = DeckStore(t3Host: t3Host, persistence: preferences, defaultProject: nil, hostResolver: resolver)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        let agy = session("agy:native-agy-root", .agy)
        let agySubagent = session("agy:native-agy-child", .agy)
        let claude = session("claude:native-claude-top", .claude)
        let snapshot = MonitorSnapshot(capturedAt: finishedAt, sessions: [agy, agySubagent, claude])

        visit("t3-root-agy", "2026-12-21T14:59:59.999+08:00")
        visit("t3-top-claude", "invalid")
        store.ingestSnapshot(snapshot)
        // Per ADR-0007, finished subagent `agy:native-agy-child` folds into `agy:native-agy-root`
        // rather than surfacing a third finished row.
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertEqual(store.finishedCount, 2)

        visit("t3-root-agy", "2026-12-21T15:00:01+08:00")
        // Reading a finished reply in T3 doesn't itself generate an agent-monitor event.
        await TestSupport.waitUntil(timeout: .seconds(3)) { store.finishedCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-top-claude"])
        XCTAssertEqual(store.surfaceSnapshot.unseenFinishedCount, 1)
        let read = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-root-agy" })
        XCTAssertEqual(read.state, .finished)
        XCTAssertEqual(read.effectiveAttentionState, .idle)
        store.flushPersistence()

        // Without T3 host mapping on relaunch, pass the two top-level sessions so persisted
        // watermarks suppress only the already-acknowledged AGY completion.
        let topLevelOnly = MonitorSnapshot(capturedAt: finishedAt, sessions: [agy, claude])
        let reopened = DeckStore(persistence: preferences, defaultProject: nil)
        reopened.ingestSnapshot(topLevelOnly)
        XCTAssertEqual(reopened.attentionQueue.map(\.id), [claude.sessionId])

        visit("t3-top-claude", finishedAt)
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
        store.ingestSnapshot(topLevelOnly)
        XCTAssertEqual(store.attentionQueue.map(\.id), [claude.sessionId])
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        store.ingestSnapshot(snapshot)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).finished, 0)

        var next = snapshot
        next.sessions[0].instances[0].stateSince = "2026-12-21T07:00:02Z"
        store.ingestSnapshot(next)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-root-agy"])
    }

    func testDSHForksKeepSeparateUnreadResultsAcrossProfilesAndTurns() throws {
        let root = try fixture()
        let store = DeckStore(persistence: PreferenceStore(url: root.appendingPathComponent("preferences.json")), defaultProject: nil)
        var rows: [MonitorSessionAggregate] = []
        for profile in ["dsh", "dsh-desktop"] {
            let harness = try XCTUnwrap(DeckHarness(rawValue: profile))
            let original = session(profile + ":original", harness)
            var branch = session(profile + ":branch", harness)
            branch.instances[0].role = "fork"
            var nested = session(profile + ":nested", harness)
            nested.instances[0].forkedFrom = branch.sessionId
            rows += [original, branch, nested]
        }
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: rows))
        let items = store.dashboardSurface.items
        XCTAssertEqual(items.filter { $0.subtitle?.hasPrefix("分支") == true }.count, 4)
        XCTAssertEqual(items.filter { $0.subtitle?.hasPrefix("分支 · 来自 branch") == true }.count, 2)
        rows[1].instances[0].metadata.completionRead = true
        let encoded = try JSONEncoder().encode(MonitorSnapshot(capturedAt: finishedAt, sessions: rows))
        let line = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(line.contains("\"completion_read\":true"))
        store.ingestSnapshot(try XCTUnwrap(MonitorSnapshot.decodeNDJSONLine(line)))
        XCTAssertEqual(store.finishedCount, 5)
        store.selectSession("dsh-desktop:nested")
        XCTAssertEqual(Set(store.attentionQueue.map(\.id)), ["dsh:original", "dsh:nested", "dsh-desktop:original", "dsh-desktop:branch"])
        rows[1].instances[0].metadata.completionRead = false
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: rows))
        XCTAssertEqual(store.finishedCount, 4)
        rows[1].instances[0].turnGeneration += 1
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: rows))
        XCTAssertEqual(store.finishedCount, 5)
        XCTAssertTrue(store.attentionQueue.contains { $0.id == "dsh:branch" })
    }

    func testT3ForkVisitClearsItsOwnResultsWithoutReadingTheOriginalThread() async throws {
        let root = try fixture()
        try "env-test".write(to: root.appendingPathComponent("environment-id"), atomically: true, encoding: .utf8)
        let path = root.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: path)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        PRAGMA journal_mode=WAL;
        UPDATE orchestration_v2_projection_threads SET payload_json =
            '{"lineage":{"relationshipToParent":"fork","parentThreadId":"t3-top-claude","rootThreadId":"t3-top-claude"}}'
            WHERE thread_id='t3-codex-persisted';
        UPDATE orchestration_v2_projection_threads SET payload_json =
            '{"lineage":{"relationshipToParent":"subagent","parentThreadId":"t3-codex-persisted","rootThreadId":"t3-top-claude"}}'
            WHERE thread_id='thread:subagent:child-1';
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let t3Host = T3HostAdapter(
            userdataDirectoryPath: root.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let store = DeckStore(
            t3Host: t3Host,
            persistence: PreferenceStore(url: root.appendingPathComponent("preferences.json")),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: t3Host)
        )
        let original = session("claude:native-claude-top", .claude)
        let fork = session("codex:native-codex-ended-active", .codex)
        let child = session("agy:native-agy-child", .agy)
        let snapshot = MonitorSnapshot(capturedAt: finishedAt, sessions: [original, fork, child])
        store.startMonitoring()
        defer { store.stopMonitoring() }
        store.ingestSnapshot(snapshot)
        // Per ADR-0007, `child` (subagent of `fork`) folds into `fork` instead of surfacing
        // as a third standalone card or finished count.
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertEqual(store.finishedCount, 2)
        XCTAssertEqual(store.sessions.first { $0.id == "t3:t3-codex-persisted" }?.host.t3ThreadId, "t3-codex-persisted")
        XCTAssertNil(store.sessions.first { $0.id == child.sessionId })
        let items = store.dashboardSurface.items
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.first { $0.id == "t3:t3-codex-persisted" }?.subtitle?.hasPrefix("分支 · 来自 Claude Top Thread") == true)
        XCTAssertFalse(items.contains { ($0.subtitle ?? "").contains("子代理") })
        let forkRow = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-codex-persisted" })
        XCTAssertEqual(forkRow.title, "Codex Persisted")
        XCTAssertEqual(forkRow.externalLink, "t3code://threads/env-test/t3-codex-persisted")

        // While the fork's subagent is actively working, its state aggregates into the fork only
        // (never into the original thread and never as a standalone subagent card).
        var workingChild = snapshot
        workingChild.sessions[2].aggregatedState = .working
        workingChild.sessions[2].rootState = .working
        workingChild.sessions[2].rootReason = "running"
        workingChild.sessions[2].instances[0].primaryState = .working
        workingChild.sessions[2].instances[0].reason = "running"
        store.ingestSnapshot(workingChild)
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertEqual(store.sessions.first { $0.id == "t3:t3-codex-persisted" }?.state, .working)
        XCTAssertEqual(store.sessions.first { $0.id == "t3:t3-top-claude" }?.state, .finished)
        XCTAssertEqual(store.finishedCount, 1)

        // Once the fork's subagent finishes again, the fork returns to its own finished state.
        store.ingestSnapshot(snapshot)
        XCTAssertEqual(store.finishedCount, 2)

        // Visiting the fork in T3 does not emit a monitor snapshot.
        XCTAssertEqual(sqlite3_exec(db, """
            UPDATE orchestration_v2_projection_threads SET payload_json =
                json_set(payload_json, '$.lastVisitedAt', '2026-12-21T07:00:01Z')
            WHERE thread_id='t3-codex-persisted'
            """, nil, nil, nil), SQLITE_OK)
        await TestSupport.waitUntil(timeout: .seconds(3)) { store.finishedCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-top-claude"])
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).finished, 1)

        // A later visit to the original must not read a new result in the fork.
        var next = snapshot
        next.sessions[1].instances[0].stateSince = "2026-12-21T07:00:02Z"
        next.sessions[1].instances[0].turnGeneration += 1
        XCTAssertEqual(sqlite3_exec(db, """
            UPDATE orchestration_v2_projection_threads SET payload_json =
                json_set(payload_json, '$.lastVisitedAt', '2026-12-21T07:00:03Z')
            WHERE thread_id='t3-top-claude'
            """, nil, nil, nil), SQLITE_OK)
        store.ingestSnapshot(next)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-codex-persisted"])
    }

    func testNestedForkKeepsItsOwnTargetEvenWhenOriginalIsArchived() throws {
        let root = try fixture()
        let path = root.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: path)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        UPDATE orchestration_v2_projection_threads SET payload_json =
          '{"lineage":{"relationshipToParent":"fork","parentThreadId":"t3-codex-archived","rootThreadId":"t3-codex-archived"},"lastVisitedAt":"2026-12-21T07:01:00Z"}'
          WHERE thread_id='t3-top-claude';
        UPDATE orchestration_v2_projection_threads SET payload_json =
          '{"lineage":{"relationshipToParent":"fork","parentThreadId":"t3-top-claude","rootThreadId":"t3-codex-archived"}}'
          WHERE thread_id='t3-codex-persisted';
        UPDATE orchestration_v2_projection_threads SET payload_json =
          '{"lineage":{"relationshipToParent":"subagent","parentThreadId":"t3-codex-persisted","rootThreadId":"t3-codex-archived"}}'
          WHERE thread_id='t3-root-agy';
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let catalog = T3HostAdapter(
            userdataDirectoryPath: root.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        ).identityCatalog()
        let first = try XCTUnwrap(catalog.match(harness: .claude, nativeSessionIDs: ["native-claude-top"]))
        XCTAssertTrue(first.isActive)
        XCTAssertNotNil(first.lastVisitedAt)
        XCTAssertNil(first.identity.forkedFromTitle)
        for (harness, id) in [(DeckHarness.codex, "native-codex-ended-active"), (.agy, "native-agy-child")] {
            let match = try XCTUnwrap(catalog.match(harness: harness, nativeSessionIDs: [id]))
            XCTAssertTrue(match.isActive)
            XCTAssertEqual(match.identity.threadId, "t3-codex-persisted")
            XCTAssertEqual(match.identity.forkedFromThreadId, "t3-top-claude")
            XCTAssertNil(match.lastVisitedAt)
        }
    }

    func testAlreadyVisitedCompletionDoesNotNotifyOrClearBlockersOrErrors() throws {
        let root = try fixture()
        let path = root.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: path)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE orchestration_v2_projection_runs (thread_id TEXT, ordinal INTEGER, completed_at TEXT);
        INSERT INTO orchestration_v2_projection_runs VALUES
            ('t3-codex-persisted', 1, '2026-12-21T07:00:00.850Z');
        UPDATE orchestration_v2_projection_threads
        SET payload_json = json_set(payload_json, '$.lastVisitedAt', '2026-12-21T07:00:00.100Z')
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)

        let t3Host = T3HostAdapter(
            userdataDirectoryPath: root.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let store = DeckStore(
            t3Host: t3Host,
            persistence: PreferenceStore(url: root.appendingPathComponent("preferences.json")),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: t3Host)
        )
        var notifications: [DeckState] = []
        store.didTransition = { notifications.append($0.state) }
        func report(_ state: DeckState) {
            let row = session("codex:native-codex-ended-active", .codex, state: state)
            store.ingestSnapshot(MonitorSnapshot(capturedAt: finishedAt, sessions: [row]))
        }
        // Codex disk scans can round the completion time down to the start of the second.
        report(.finished)
        XCTAssertEqual(store.finishedCount, 1)
        report(.working)
        XCTAssertEqual(store.runningCount, 1)
        XCTAssertEqual(sqlite3_exec(db, """
            UPDATE orchestration_v2_projection_threads
            SET payload_json = json_set(payload_json, '$.lastVisitedAt', '2026-12-21T07:00:00.860Z')
            """, nil, nil, nil), SQLITE_OK)
        report(.finished)
        XCTAssertTrue(notifications.isEmpty)
        XCTAssertEqual(store.finishedCount, 0)
        report(.waitingInput)
        XCTAssertEqual(store.pendingCount, 1)
        report(.error)
        XCTAssertEqual(store.errorCount, 1)
        XCTAssertEqual(notifications, [.waitingInput, .error])
    }

    func testDSHCompletionReadRequiresRootInstanceAndSuppressesFalseTransition() throws {
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh"))
        let readStore = InMemorySessionReadStateStore()
        var engine = SessionStateEngine(readStateStore: readStore)

        let rootWorking = session("dsh:root", dsh, state: .working)
        let base = engine.ingest(snapshot: MonitorSnapshot(capturedAt: finishedAt, sessions: [rootWorking]))
        XCTAssertTrue(base.transitionedSessions.isEmpty)

        // Child instance completionRead == true must NOT suppress unread status or transition for root.
        var childRead = session("dsh:root", dsh, state: .finished)
        var childInstance = childRead.instances[0]
        childInstance.instanceId = "dsh:subagent-1"
        childInstance.metadata.completionRead = true
        childRead.instances.append(childInstance)
        let childUpdate = engine.ingest(snapshot: MonitorSnapshot(capturedAt: finishedAt, sessions: [childRead]))
        XCTAssertEqual(childUpdate.transitionedSessions.map(\.id), ["dsh:root"])
        XCTAssertEqual(engine.finishedCount, 1)
        XCTAssertNil(childUpdate.dirtyWatermarks)
        XCTAssertTrue(readStore.watermarks.isEmpty)

        // Root instance completionRead == true on a new working -> finished transition reconciles in single pass with ZERO notification.
        engine.ingest(snapshot: MonitorSnapshot(capturedAt: finishedAt, sessions: [rootWorking]))
        var rootRead = session("dsh:root", dsh, state: .finished)
        rootRead.instances[0].turnGeneration = 2
        rootRead.instances[0].metadata.completionRead = true
        let rootUpdate = engine.ingest(snapshot: MonitorSnapshot(capturedAt: finishedAt, sessions: [rootRead]))
        XCTAssertTrue(rootUpdate.transitionedSessions.isEmpty)
        XCTAssertEqual(engine.finishedCount, 0)
        XCTAssertEqual(rootUpdate.dirtyWatermarks?["dsh:root"]?.turnGeneration, 2)
        XCTAssertTrue(readStore.watermarks.isEmpty, "Pure SessionStateEngine must hand off dirty watermarks without synchronous writes")
    }

    func testSessionStateEnginePrunesOldestInactiveWatermarksAndSurfacesSaveError() throws {
        struct DiskFullError: Error {}

        var initial: [String: SessionStateWatermark] = [:]
        for idx in 0..<(SessionStateEngine.watermarkRetentionLimit + 4) {
            let minute = String(format: "%02d", idx % 60)
            let hour = String(format: "%02d", (idx / 60) % 24)
            let day = String(format: "%02d", 1 + (idx / 1440))
            initial["codex:old-\(idx)"] = SessionStateWatermark(
                state: .finished,
                stateSince: "2026-12-\(day)T\(hour):\(minute):00.000Z",
                turnGeneration: 1
            )
        }
        let readStore = InMemorySessionReadStateStore(initial: initial)
        let writer = SerializedReadStateWriter(store: readStore)
        var engine = SessionStateEngine(readStateStore: readStore)

        let active = session("codex:active", .codex, state: .finished)
        engine.ingest(snapshot: MonitorSnapshot(capturedAt: finishedAt, sessions: [active]))
        let ack = engine.acknowledge(sessionID: active.sessionId)
        XCTAssertTrue(ack.boardChanged)
        let prunedWatermarks = try XCTUnwrap(ack.dirtyWatermarks)
        XCTAssertEqual(prunedWatermarks.count, SessionStateEngine.watermarkRetentionLimit)
        XCTAssertNotNil(prunedWatermarks[active.sessionId])
        XCTAssertNil(prunedWatermarks["codex:old-0"], "Oldest inactive watermark must be pruned first")
        XCTAssertNotNil(prunedWatermarks["codex:old-\(SessionStateEngine.watermarkRetentionLimit + 3)"])

        writer.scheduleSave(prunedWatermarks)
        writer.flush()
        XCTAssertNil(writer.takeLatestError())
        XCTAssertEqual(readStore.watermarks.count, SessionStateEngine.watermarkRetentionLimit)
        XCTAssertNotNil(readStore.watermarks[active.sessionId])

        // When persistence fails, in-memory acknowledgement still clears unread state while surfacing the error via writer.
        readStore.setSaveFailure(DiskFullError())
        let another = session("claude:err", .claude, state: .error)
        engine.ingest(snapshot: MonitorSnapshot(capturedAt: finishedAt, sessions: [active, another]))
        let failedSave = engine.acknowledge(sessionID: another.sessionId)
        XCTAssertTrue(failedSave.boardChanged)
        writer.scheduleSave(try XCTUnwrap(failedSave.dirtyWatermarks))
        writer.flush()
        XCTAssertNotNil(writer.takeLatestError())
        XCTAssertEqual(engine.errorCount, 0)
        XCTAssertTrue(engine.attentionQueue.isEmpty)
    }

    func testT3OpenedAtClearsFinishedWhenLastVisitedAtClampsBehindCodexStateSince() async throws {
        let root = try fixture()
        let path = root.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: path)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE orchestration_v2_projection_runs (thread_id TEXT, ordinal INTEGER, completed_at TEXT);
            INSERT INTO orchestration_v2_projection_runs VALUES
                ('t3-codex-persisted', 1, '2026-12-21T07:00:00.500Z');
            """, nil, nil, nil), SQLITE_OK)

        let t3Host = T3HostAdapter(
            userdataDirectoryPath: root.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let store = DeckStore(
            t3Host: t3Host,
            persistence: PreferenceStore(url: root.appendingPathComponent("preferences.json")),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: t3Host)
        )
        store.startMonitoring()
        defer { store.stopMonitoring() }

        // Codex rollout/hook stamped completion 300ms after T3's run completed_at.
        var codexFinished = session("codex:native-codex-ended-active", .codex, state: .finished)
        codexFinished.instances[0].stateSince = "2026-12-21T07:00:00.800Z"
        let working = session("agy:native-agy-child", .agy, state: .working)
        let snapshot = MonitorSnapshot(capturedAt: "2026-12-21T07:00:01.000Z", sessions: [codexFinished, working])

        // 1. Subagent-style copied opens.openedAt without lastVisitedAt must NOT falsely acknowledge.
        let futureClickMs = Int64(try XCTUnwrap(DeckSession.parseISO8601("2026-12-21T07:00:05.000Z")).timeIntervalSince1970 * 1000)
        XCTAssertEqual(sqlite3_exec(db, """
            UPDATE orchestration_v2_projection_threads
            SET payload_json = '{"opens":{"openedAt":\(futureClickMs)}}'
            WHERE thread_id = 't3-codex-persisted'
            """, nil, nil, nil), SQLITE_OK)
        store.ingestSnapshot(snapshot)
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.surfaceSnapshot.macroState, .finished, "Default priority alerts finished (green) over working (blue)")
        XCTAssertEqual(StatusBarIconSurface.tone(for: MenuBarStatusSignature(snapshot: store.surfaceSnapshot)), .finished)

        // 2. An in-flight click BEFORE run.completed_at must NOT acknowledge even with both fields set.
        let beforeCompleteMs = Int64(try XCTUnwrap(DeckSession.parseISO8601("2026-12-21T07:00:00.200Z")).timeIntervalSince1970 * 1000)
        XCTAssertEqual(sqlite3_exec(db, """
            UPDATE orchestration_v2_projection_threads
            SET payload_json = '{"lastVisitedAt":"2026-12-21T07:00:00.200Z","opens":{"openedAt":\(beforeCompleteMs)}}'
            WHERE thread_id = 't3-codex-persisted'
            """, nil, nil, nil), SQLITE_OK)
        store.ingestSnapshot(snapshot)
        XCTAssertEqual(store.finishedCount, 1)

        // 3. User clicks the thread in T3 at 07:00:05Z: T3 clamps lastVisitedAt to 07:00:00.500Z (< stateSince 07:00:00.800Z)
        // while writing the real click time into opens.openedAt. AgentDeck clears finished and falls back to working (blue).
        XCTAssertEqual(sqlite3_exec(db, """
            UPDATE orchestration_v2_projection_threads
            SET payload_json = '{"lastVisitedAt":"2026-12-21T07:00:00.500Z","opens":{"openedAt":\(futureClickMs)}}'
            WHERE thread_id = 't3-codex-persisted'
            """, nil, nil, nil), SQLITE_OK)
        await TestSupport.waitUntil(timeout: .seconds(3)) { store.finishedCount == 0 }
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(store.surfaceSnapshot.macroState, .working)
        XCTAssertEqual(StatusBarIconSurface.tone(for: MenuBarStatusSignature(snapshot: store.surfaceSnapshot)), .running)
    }

    func testT3FallbackClassifiedFinishedSessionStartsVisitMonitoringAndClearsWhenSQLiteCatchesUp() async throws {
        let root = try fixture()
        let path = root.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: path)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil), SQLITE_OK)

        struct FakeT3ProcessInspector: ProcessInspecting {
            func inspectProcess(pid: Int) -> ProcessEnvironmentSnapshot? {
                if pid == 9001 {
                    return ProcessEnvironmentSnapshot(
                        pid: 9001,
                        ppid: 9000,
                        routingEnv: [:],
                        bundleIdentifier: nil,
                        localizedAppName: "codex"
                    )
                }
                if pid == 9000 {
                    return ProcessEnvironmentSnapshot(
                        pid: 9000,
                        ppid: 1,
                        routingEnv: [:],
                        bundleIdentifier: "com.t3tools.t3code.beta",
                        localizedAppName: "T3 Code (Beta)"
                    )
                }
                return nil
            }
        }

        let t3Host = T3HostAdapter(
            userdataDirectoryPath: root.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let resolver = HostResolver(
            t3Host: t3Host,
            processInspector: FakeT3ProcessInspector()
        )
        let store = DeckStore(
            t3Host: t3Host,
            persistence: PreferenceStore(url: root.appendingPathComponent("preferences.json")),
            defaultProject: nil,
            hostResolver: resolver
        )
        store.startMonitoring()
        defer { store.stopMonitoring() }

        // Initial snapshot arrives before provider_threads contains `native-codex-late`, so HostResolver
        // classifies it via T3 process ancestry (`host = .t3(threadId: nil)`, `hasPersistentHostEntry = false`).
        var late = session("codex:native-codex-late", .codex, state: .finished)
        late.instances[0].process = MonitorProcessFingerprint(pid: 9001, startedAt: finishedAt, shared: true)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: finishedAt, sessions: [late]))
        XCTAssertEqual(store.finishedCount, 1)
        let initial = try XCTUnwrap(store.sessions.first)
        XCTAssertEqual(initial.host.kind, .t3)
        XCTAssertNil(initial.host.t3ThreadId)
        XCTAssertFalse(initial.hasPersistentHostEntry)

        // Subsequently T3 flushes both the thread mapping and the user's visit into statev2.sqlite.
        // Without any new agent-monitor snapshot, hostVisitTask must detect the WAL change and clear unread.
        let sql = """
        INSERT INTO orchestration_v2_projection_threads (
            thread_id, project_id, title, default_provider, created_at, updated_at, archived_at, deleted_at, payload_json
        ) VALUES (
            't3-late-codex', 'proj-1', 'Late Codex', 'codex', '2026-12-21T06:59:00.000Z', '2026-12-21T07:00:05.000Z', NULL, NULL,
            '{"lastVisitedAt":"2026-12-21T07:00:05.000Z"}'
        );
        INSERT INTO orchestration_v2_projection_provider_threads (
            provider_thread_id, thread_id, provider, provider_session_id, status, last_run_ordinal, updated_at, payload_json, driver
        ) VALUES (
            'pt-late', 't3-late-codex', 'codex', 'native-codex-late', 'idle', 1, '2026-12-21T07:00:05.000Z',
            '{"nativeThreadRef":{"driver":"codex","nativeId":"native-codex-late"}}', 'codex'
        );
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        await TestSupport.waitUntil(timeout: .seconds(3)) { store.finishedCount == 0 }
        XCTAssertEqual(store.sessions.first?.host.t3ThreadId, "t3-late-codex")
        XCTAssertTrue(store.sessions.first?.hasPersistentHostEntry == true)
    }

    // MARK: - Codex Desktop Read-State Synchronization

    func testCodexUnreadTransitionAfterLossUpdatesSurfacesWithoutAnotherSnapshot() async throws {
        let root = try fixture()
        let paths = try createCodexDesktopFixture(
            in: root, originators: [("original", "Codex Desktop"), ("branch", "Codex Desktop")],
            globalReadStateJSON: #"{"version":1,"unreadByIdentity":{"acct":{"local":["original","branch"]}}}"#
        )
        let store = hostReadStore(in: root)
        let preferences = store.preferences
        store.startMonitoring()
        defer { store.stopMonitoring() }
        var alerts: [String] = []
        store.didTransition = { alerts.append($0.id) }
        let original = session("codex:original", .codex)
        var branch = session("codex:branch", .codex)
        branch.instances[0].forkedFrom = original.sessionId
        let completed = MonitorSnapshot(capturedAt: finishedAt, sessions: [original, branch])
        store.ingestSnapshot(completed)
        store.ingestSnapshot(.init(capturedAt: "2026-12-21T07:02:00Z", sessions: [lost(original), lost(branch)]))
        XCTAssertEqual(store.finishedCount, 2)
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: preferences.lighting), .finished)

        try execute(#"UPDATE settings SET value='{"version":1,"unreadByIdentity":{"acct":{"local":["original"]}}}'"#,
                    at: paths.globalStateDBPath)
        await TestSupport.waitUntil { store.finishedCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), [original.sessionId])
        let read = try XCTUnwrap(store.dashboardSurface.items.first { $0.id == branch.sessionId }?.session)
        XCTAssertEqual(DeckSessionSignal(session: read).detailLabel, "已完成")
        XCTAssertEqual(read.stateSince, finishedAt)
        XCTAssertFalse(read.isMonitoringAvailable)

        try execute(#"UPDATE settings SET value='{"version":1,"unreadByIdentity":{"acct":{"local":[]}}}'"#,
                    at: paths.globalStateDBPath)
        await TestSupport.waitUntil { store.attentionQueue.isEmpty }
        XCTAssertEqual(store.surfaceSnapshot.unseenFinishedCount, 0)
        XCTAssertNil(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).lightBar)
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: preferences.lighting), .idle)
        XCTAssertFalse(store.canUseQuickCommandsOnSelection)
        store.ingestSnapshot(completed)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertTrue(alerts.isEmpty)
    }

    func testCodexUnreadNeedsTheSameLocalIdentityAndConfirmedTurnAcrossLoss() throws {
        let root = try fixture()
        let paths = try createCodexDesktopFixture(
            in: root, originators: [("chat", "Codex Desktop"), ("late", "Codex Desktop"), ("next", "Codex Desktop")],
            globalReadStateJSON: #"{"version":1,"unreadByIdentity":{"a":{"local:mac":["chat","next"]}}}"#
        )
        let store = hostReadStore(in: root)
        let chat = session("codex:chat", .codex)
        let late = session("codex:late", .codex)
        var next = session("codex:next", .codex)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [chat, late, next]))
        // Separate turns can share a rounded completion time. An old transition cannot acknowledge the new one.
        next.instances[0].turnGeneration += 1
        try execute(#"UPDATE settings SET value='{"version":1,"unreadByIdentity":{"a":{"local:mac":["chat"]}}}'"#,
                    at: paths.globalStateDBPath)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [chat, late, next]))
        let loss = MonitorSnapshot(capturedAt: "2026-12-21T07:02:00Z", sessions: [lost(chat), lost(late), lost(next)])
        store.ingestSnapshot(loss)
        XCTAssertEqual(store.finishedCount, 3)

        func report(_ json: String) throws {
            try execute("UPDATE settings SET value='\(json)'", at: paths.globalStateDBPath)
            store.ingestSnapshot(loss)
        }
        try report(#"{"version":1,"unreadByIdentity":{"b":{"local:mac":[]},"a":{"local:other":[]}}}"#)
        XCTAssertEqual(store.finishedCount, 3)
        try report(#"{"version":99,"unreadByIdentity":{}}"#)
        XCTAssertEqual(store.finishedCount, 3)
        // "late" first enters the unread list after loss. "chat" still has its original baseline.
        try report(#"{"version":1,"unreadByIdentity":{"a":{"local:mac":["late"]}}}"#)
        XCTAssertEqual(Set(store.attentionQueue.map(\.id)), [late.sessionId, next.sessionId])
        try report(#"{"version":1,"unreadByIdentity":{"a":{"local:mac":[]}}}"#)
        XCTAssertEqual(store.attentionQueue.map(\.id), [next.sessionId])
    }

    func testCodexCompletionDoesNotConsumeAT3VisitWhenTheSameNativeIDChangesHost() throws {
        let root = try fixture()
        let t3Path = root.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: t3Path)
        try execute("""
            UPDATE orchestration_v2_projection_threads SET archived_at='2026-12-21T06:00:00Z'
            WHERE thread_id='t3-codex-persisted'
            """, at: t3Path)
        let native = "native-codex-ended-active"
        let paths = try createCodexDesktopFixture(
            in: root, originators: [(native, "Codex Desktop")], inboxItems: [("1", native, nil)]
        )
        let store = hostReadStore(in: root, withT3: true)
        let row = session("codex:" + native, .codex)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
        XCTAssertEqual(store.attentionQueue.first?.host.kind, .codexDesktop)
        let loss = MonitorSnapshot(capturedAt: "2026-12-21T07:02:00Z", sessions: [lost(row)])
        try execute("""
            UPDATE orchestration_v2_projection_threads
            SET archived_at=NULL, payload_json='{"lastVisitedAt":"2026-12-21T07:01:00Z"}'
            WHERE thread_id='t3-codex-persisted'
            """, at: t3Path)
        store.ingestSnapshot(loss)
        store.ingestSnapshot(loss)
        XCTAssertEqual(store.finishedCount, 1)

        try execute("DELETE FROM orchestration_v2_projection_provider_threads", at: t3Path)
        let ms = Int64(try XCTUnwrap(DeckSession.parseISO8601(finishedAt)).timeIntervalSince1970 * 1000)
        try execute("UPDATE inbox_items SET read_at=\(ms + 1000)", at: paths.desktopDBPath)
        store.ingestSnapshot(loss)
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertFalse(try XCTUnwrap(store.selection).isMonitoringAvailable)
    }

    func testCodexMissingOriginatorKeepsThePendingReadUntilTheOriginalHostReturns() async throws {
        let root = try fixture()
        let paths = try createCodexDesktopFixture(
            in: root, originators: [("chat", "Codex Desktop")],
            globalReadStateJSON: #"{"version":1,"unreadByIdentity":{"a":{"local":["chat"]}}}"#
        )
        let store = hostReadStore(in: root)
        let row = session("codex:chat", .codex)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
        try execute("DELETE FROM threads", at: paths.stateDBPath)
        try execute(#"UPDATE settings SET value='{"version":1,"unreadByIdentity":{"a":{"local":[]}}}'"#,
                    at: paths.globalStateDBPath)
        store.ingestSnapshot(.init(capturedAt: "2026-12-21T07:02:00Z", sessions: [lost(row)]))
        XCTAssertEqual(store.finishedCount, 1)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        try execute("INSERT INTO threads VALUES ('chat','Codex Desktop')", at: paths.stateDBPath)
        await TestSupport.waitUntil { store.finishedCount == 0 }
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertEqual(store.selection?.host.kind, .codexDesktop)
        XCTAssertFalse(try XCTUnwrap(store.selection).isMonitoringAvailable)
    }

    func testCodexDelayedReadAtCoversOneCompletionAndNeverAnErrorBlockerOrNewTurn() async throws {
        let root = try fixture()
        let time = try XCTUnwrap(DeckSession.parseISO8601(finishedAt))
        let ms = Int64(time.timeIntervalSince1970 * 1000)
        let paths = try createCodexDesktopFixture(
            in: root, originators: ["auto", "inbox", "error", "waiting", "running"].map { ($0, "Codex Desktop") },
            automationRuns: [("auto", "PENDING_REVIEW", nil), ("running", "IN_PROGRESS", ms + 100)],
            inboxItems: [("1", "inbox", ms - 1), ("2", "error", ms + 100), ("3", "waiting", ms + 100)]
        )
        let store = hostReadStore(in: root)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        var auto = session("codex:auto", .codex)
        let inbox = session("codex:inbox", .codex)
        let running = session("codex:running", .codex)
        let blockers = [session("codex:error", .codex, state: .error), session("codex:waiting", .codex, state: .waitingInput)]
        func report(_ rows: [MonitorSessionAggregate]) {
            store.ingestSnapshot(.init(capturedAt: rows[0].updatedAt, sessions: rows + blockers))
        }
        report([auto, inbox, running])
        report([lost(auto), lost(inbox), lost(running)])
        XCTAssertEqual(store.finishedCount, 3)
        try execute("""
            UPDATE automation_runs SET read_at=\(ms + 100) WHERE thread_id='auto';
            UPDATE inbox_items SET read_at=\(ms + 200) WHERE thread_id='inbox'
            """, at: paths.desktopDBPath)
        await TestSupport.waitUntil { store.finishedCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), ["codex:waiting", "codex:error", running.sessionId])
        XCTAssertEqual(store.pendingCount, 1)
        XCTAssertEqual(store.errorCount, 1)

        // A previous read_at is later than both rounded timestamps, but predates this new turn.
        auto.instances[0].turnGeneration += 1
        report([auto, inbox, running])
        report([lost(auto), lost(inbox), lost(running)])
        XCTAssertEqual(store.finishedCount, 2)
        XCTAssertTrue(store.attentionQueue.contains { $0.id == auto.sessionId })
        try execute("UPDATE automation_runs SET read_at=\(ms + 900) WHERE thread_id='auto'", at: paths.desktopDBPath)
        await TestSupport.waitUntil { store.finishedCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), ["codex:waiting", "codex:error", running.sessionId])
    }

    private func createCodexDesktopFixture(
        in codexHome: URL,
        originators: [(id: String, originator: String)] = [],
        automationRuns: [(threadId: String, status: String, readAtMs: Int64?)] = [],
        inboxItems: [(id: String, threadId: String, readAtMs: Int64?)] = [],
        globalReadStateJSON: String? = nil
    ) throws -> (stateDBPath: String, desktopDBPath: String, globalStateDBPath: String) {
        let fm = FileManager.default
        let sqliteDir = codexHome.appendingPathComponent("sqlite", isDirectory: true)
        try fm.createDirectory(at: sqliteDir, withIntermediateDirectories: true)

        let stateDBPath = codexHome.appendingPathComponent("state_5.sqlite").path
        var stateDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(stateDBPath, &stateDB), SQLITE_OK)
        defer { sqlite3_close(stateDB) }
        XCTAssertEqual(sqlite3_exec(stateDB, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE threads (id TEXT PRIMARY KEY, originator TEXT);
            """, nil, nil, nil), SQLITE_OK)
        for entry in originators {
            XCTAssertEqual(
                sqlite3_exec(
                    stateDB,
                    "INSERT INTO threads (id, originator) VALUES ('\(entry.id)', '\(entry.originator)');",
                    nil, nil, nil
                ),
                SQLITE_OK
            )
        }

        let desktopDBPath = sqliteDir.appendingPathComponent("codex.db").path
        if !automationRuns.isEmpty || !inboxItems.isEmpty {
            var desktopDB: OpaquePointer?
            XCTAssertEqual(sqlite3_open(desktopDBPath, &desktopDB), SQLITE_OK)
            defer { sqlite3_close(desktopDB) }
            XCTAssertEqual(sqlite3_exec(desktopDB, """
                PRAGMA journal_mode=WAL;
                CREATE TABLE automation_runs (
                    thread_id TEXT PRIMARY KEY,
                    automation_id TEXT NOT NULL,
                    status TEXT NOT NULL,
                    read_at INTEGER,
                    updated_at INTEGER NOT NULL
                );
                CREATE TABLE inbox_items (
                    id TEXT PRIMARY KEY,
                    thread_id TEXT,
                    read_at INTEGER
                );
                """, nil, nil, nil), SQLITE_OK)
            for run in automationRuns {
                let readLiteral = run.readAtMs.map(String.init) ?? "NULL"
                XCTAssertEqual(
                    sqlite3_exec(
                        desktopDB,
                        "INSERT INTO automation_runs (thread_id, automation_id, status, read_at, updated_at) VALUES ('\(run.threadId)', 'auto-1', '\(run.status)', \(readLiteral), 1798168403879);",
                        nil, nil, nil
                    ),
                    SQLITE_OK
                )
            }
            for item in inboxItems {
                let readLiteral = item.readAtMs.map(String.init) ?? "NULL"
                XCTAssertEqual(
                    sqlite3_exec(
                        desktopDB,
                        "INSERT INTO inbox_items (id, thread_id, read_at) VALUES ('\(item.id)', '\(item.threadId)', \(readLiteral));",
                        nil, nil, nil
                    ),
                    SQLITE_OK
                )
            }
        }

        let globalStateDBPath = codexHome.appendingPathComponent(".codex-global-state.sqlite").path
        if let globalReadStateJSON {
            var globalDB: OpaquePointer?
            XCTAssertEqual(sqlite3_open(globalStateDBPath, &globalDB), SQLITE_OK)
            defer { sqlite3_close(globalDB) }
            XCTAssertEqual(sqlite3_exec(globalDB, """
                CREATE TABLE settings (
                    scope TEXT NOT NULL,
                    key TEXT NOT NULL,
                    value TEXT NOT NULL,
                    PRIMARY KEY (scope, key)
                ) WITHOUT ROWID;
                """, nil, nil, nil), SQLITE_OK)
            var stmt: OpaquePointer?
            XCTAssertEqual(
                sqlite3_prepare_v2(
                    globalDB,
                    "INSERT INTO settings (scope, key, value) VALUES ('global', 'electron-thread-read-state-v1', ?);",
                    -1, &stmt, nil
                ),
                SQLITE_OK
            )
            defer { sqlite3_finalize(stmt) }
            XCTAssertEqual(
                sqlite3_bind_text(stmt, 1, globalReadStateJSON, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)),
                SQLITE_OK
            )
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }

        return (stateDBPath, desktopDBPath, globalStateDBPath)
    }

    func testCodexDesktopAutomationReadAtAndInboxReadAtSyncAndWatchWALChanges() async throws {
        let root = try fixture()
        let codexHome = root.appendingPathComponent("codex-home", isDirectory: true)
        let completedDate = try XCTUnwrap(DeckSession.parseISO8601("2026-12-25T03:13:23.000Z"))
        let readAfterMs = Int64((completedDate.timeIntervalSince1970 + 3.0) * 1000)

        // Include `auto-read` in stale `electron-thread-read-state-v1` to verify `automation_runs.read_at` takes precedence.
        let globalJSON = """
        {"version":1,"unreadByIdentity":{"acct-1":{"local:host-a":["auto-read"]}}}
        """
        let paths = try createCodexDesktopFixture(
            in: codexHome,
            originators: [
                ("auto-read", "Codex Desktop"),
                ("auto-unread", "Codex Desktop"),
                ("auto-accepted", "Codex Desktop"),
                ("inbox-read", "Codex Desktop"),
                ("tui-thread", "codex-tui")
            ],
            automationRuns: [
                ("auto-read", "PENDING_REVIEW", readAfterMs),
                ("auto-unread", "PENDING_REVIEW", nil),
                ("auto-accepted", "ACCEPTED", readAfterMs)
            ],
            inboxItems: [
                ("inbox-1", "inbox-read", readAfterMs)
            ],
            globalReadStateJSON: globalJSON
        )

        let reader = CodexSQLiteOriginatorReader(codexHome: codexHome)
        let resolver = HostResolver(t3Host: .unavailable(), codexOriginatorReader: reader)
        let store = DeckStore(
            t3Host: .unavailable(),
            persistence: PreferenceStore(url: root.appendingPathComponent("preferences.json")),
            defaultProject: nil,
            hostResolver: resolver
        )
        var transitions: [String] = []
        store.didTransition = { transitions.append($0.id) }
        store.startMonitoring()
        defer { store.stopMonitoring() }

        func finishedCodex(_ nativeId: String, stateSince: String = "2026-12-25T03:13:23.000Z") -> MonitorSessionAggregate {
            var agg = session("codex:\(nativeId)", .codex, state: .finished)
            agg.updatedAt = stateSince
            agg.instances[0].stateSince = stateSince
            return agg
        }

        let initial = MonitorSnapshot(
            capturedAt: "2026-12-25T03:13:30.000Z",
            sessions: [
                finishedCodex("auto-read"),
                finishedCodex("auto-unread"),
                finishedCodex("auto-accepted"),
                finishedCodex("inbox-read"),
                finishedCodex("tui-thread")
            ]
        )
        store.ingestSnapshot(initial)

        // `auto-read`, `auto-accepted`, and `inbox-read` reconcile immediately via `codex.db`.
        // `auto-unread` stays unread (`read_at IS NULL` even though absent from `electron-thread-read-state-v1`).
        // `tui-thread` is not Codex Desktop and stays unread.
        XCTAssertEqual(Set(store.attentionQueue.map(\.id)), ["codex:auto-unread", "codex:tui-thread"])
        XCTAssertEqual(store.finishedCount, 2)
        XCTAssertTrue(transitions.isEmpty)

        // User reads `auto-unread` in Codex Desktop -> writes `read_at` into `codex.db-wal`.
        // Without a new monitor snapshot, `hostVisitTask` detects the WAL update and clears it.
        var desktopDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(paths.desktopDBPath, &desktopDB), SQLITE_OK)
        defer { sqlite3_close(desktopDB) }
        XCTAssertEqual(
            sqlite3_exec(
                desktopDB,
                "UPDATE automation_runs SET read_at = \(readAfterMs + 5000) WHERE thread_id = 'auto-unread';",
                nil, nil, nil
            ),
            SQLITE_OK
        )
        await TestSupport.waitUntil(timeout: .seconds(3)) { store.finishedCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), ["codex:tui-thread"])

        // A follow-up turn on `auto-read` AFTER its original `read_at` must NOT be falsely acknowledged by the old `read_at`.
        var followUp = initial
        followUp.sessions[0] = finishedCodex("auto-read", stateSince: "2026-12-25T03:20:00.000Z")
        store.ingestSnapshot(followUp)
        XCTAssertTrue(store.attentionQueue.contains { $0.id == "codex:auto-read" })
    }

    func testCodexDesktopGlobalReadStateRequiresAnObservedTransitionEvenAfterTheRaceWindow() async throws {
        let root = try fixture()
        let codexHome = root.appendingPathComponent("codex-home", isDirectory: true)
        let t0 = try XCTUnwrap(DeckSession.parseISO8601("2026-12-25T04:00:00.000Z"))

        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            init(_ initial: Date) { self.value = initial }
            var now: Date { lock.withLock { value } }
            func set(_ next: Date) { lock.withLock { value = next } }
        }
        let clock = ClockBox(t0.addingTimeInterval(0.2)) // 200ms after turn completion (inside 3s grace window)

        let paths = try createCodexDesktopFixture(
            in: codexHome,
            originators: [
                ("chat-unread", "Codex Desktop"),
                ("chat-race", "Codex Desktop"),
                ("chat-foreground", "Codex Desktop")
            ],
            globalReadStateJSON: """
            {"version":1,"unreadByIdentity":{"acct-1":{"local:host-1":["chat-unread"],"durable:cloud-1":["chat-foreground"]}}}
            """
        )

        func setGlobalReadState(_ json: String) {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(paths.globalStateDBPath, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            var stmt: OpaquePointer?
            XCTAssertEqual(
                sqlite3_prepare_v2(
                    db,
                    "UPDATE settings SET value = ? WHERE scope = 'global' AND key = 'electron-thread-read-state-v1';",
                    -1, &stmt, nil
                ),
                SQLITE_OK
            )
            defer { sqlite3_finalize(stmt) }
            XCTAssertEqual(
                sqlite3_bind_text(stmt, 1, json, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)),
                SQLITE_OK
            )
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }

        let reader = CodexSQLiteOriginatorReader(codexHome: codexHome)
        let resolver = HostResolver(
            t3Host: .unavailable(),
            codexOriginatorReader: reader,
            nowProvider: { clock.now },
            codexReadStateGraceInterval: 3.0
        )
        let store = DeckStore(
            t3Host: .unavailable(),
            persistence: PreferenceStore(url: root.appendingPathComponent("preferences.json")),
            defaultProject: nil,
            hostResolver: resolver
        )
        store.startMonitoring()
        defer { store.stopMonitoring() }

        func finished(_ nativeId: String) -> MonitorSessionAggregate {
            var agg = session("codex:\(nativeId)", .codex, state: .finished)
            agg.updatedAt = "2026-12-25T04:00:00.000Z"
            agg.instances[0].stateSince = "2026-12-25T04:00:00.000Z"
            return agg
        }

        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-25T04:00:00.200Z",
            sessions: [finished("chat-unread"), finished("chat-race"), finished("chat-foreground")]
        )
        store.ingestSnapshot(snapshot)

        // Within the 3s grace window: `chat-unread` is explicitly unread; `chat-race` and `chat-foreground`
        // are held back so we never prematurely clear a background completion before Codex Desktop flushes.
        XCTAssertEqual(store.finishedCount, 3)

        // 1. Codex Desktop flushes `chat-race` into `unreadByIdentity` and marks `chat-unread` read (user clicked it).
        // Even while still inside the 3s grace window (t0 + 0.5s), `chat-unread` clears immediately because
        // we observed the unread -> read transition, while `chat-race` stays unread!
        clock.set(t0.addingTimeInterval(0.5))
        setGlobalReadState("""
        {"version":1,"unreadByIdentity":{"acct-1":{"local:host-1":["chat-race"],"durable:cloud-1":["chat-foreground"]}}}
        """)
        await TestSupport.waitUntil(timeout: .seconds(3)) {
            !store.attentionQueue.contains { $0.id == "codex:chat-unread" }
        }
        XCTAssertEqual(Set(store.attentionQueue.map(\.id)), ["codex:chat-race", "codex:chat-foreground"])

        // A missing local record, even after the old 3-second window, cannot prove a visit.
        // Replaying the same turn before and after loss must not produce an acknowledgement.
        clock.set(t0.addingTimeInterval(3.5))
        store.ingestSnapshot(snapshot)
        store.ingestSnapshot(.init(capturedAt: "2026-12-25T04:02:00Z", sessions: snapshot.sessions.map {
            lost($0, at: "2026-12-25T04:02:00Z")
        }))
        XCTAssertEqual(Set(store.attentionQueue.map(\.id)), ["codex:chat-race", "codex:chat-foreground"])

        // 3. Finally the user reads `chat-race` in Codex Desktop -> cleared automatically within ~1s.
        setGlobalReadState("""
        {"version":1,"unreadByIdentity":{"acct-1":{"local:host-1":[]}}}
        """)
        await TestSupport.waitUntil(timeout: .seconds(3)) { store.finishedCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), ["codex:chat-foreground"])
        store.ingestSnapshot(snapshot)
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).finished, 1)
    }

    func testCodexDesktopMissingOrInvalidGlobalReadStateNeverFalselyAcknowledges() throws {
        let root = try fixture()
        let codexHome = root.appendingPathComponent("codex-home", isDirectory: true)
        _ = try createCodexDesktopFixture(
            in: codexHome,
            originators: [("chat-1", "Codex Desktop")],
            globalReadStateJSON: "{\"version\":99,\"unreadByIdentity\":{}}"
        )

        let reader = CodexSQLiteOriginatorReader(codexHome: codexHome)
        let resolver = HostResolver(t3Host: .unavailable(), codexOriginatorReader: reader)
        let store = DeckStore(
            t3Host: .unavailable(),
            persistence: PreferenceStore(url: root.appendingPathComponent("preferences.json")),
            defaultProject: nil,
            hostResolver: resolver
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: finishedAt, sessions: [session("codex:chat-1", .codex)]))
        XCTAssertEqual(store.finishedCount, 1)
    }
}

// MARK: - Independent reminders with empty monitor snapshots

extension SessionReadStateTests {
    func testIndependentT3VisitChecksOriginalForkAndPreciseCompletionWhileMonitorIsEmpty() async throws {
        let root = try fixture()
        let clock = TestReminderClock()
        let path = try t3Fixture(root)
        let environment = root.appendingPathComponent("environment-id")
        try execute("""
            UPDATE orchestration_v2_projection_threads SET payload_json =
              '{"lineage":{"relationshipToParent":"fork","parentThreadId":"t3-top-claude"}}'
              WHERE thread_id='t3-codex-persisted';
            CREATE TABLE orchestration_v2_projection_runs (
              run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT);
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('first', 't3-codex-persisted', 'pt-4', 1, '2026-12-21T07:00:00.850Z');
            """, at: path)
        let store = hostReadStore(in: root, withT3: true, clock: clock)
        let original = session("claude:native-claude-top", .claude)
        let fork = session("codex:native-codex-ended-active", .codex)
        let finished = MonitorSnapshot(capturedAt: finishedAt, sessions: [original, fork])
        let empty = MonitorSnapshot(capturedAt: "2026-12-21T07:02:00Z", sessions: [])
        store.ingestSnapshot(finished)
        clock.now.addTimeInterval(120)
        func visit(_ date: String) throws {
            try execute("""
                UPDATE orchestration_v2_projection_threads
                SET payload_json=json_set(payload_json,'$.lastVisitedAt','\(date)')
                WHERE thread_id='t3-codex-persisted'
                """, at: path)
        }
        try visit("2026-12-21T07:00:00.800Z")
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.finishedCount, 2)
        try "other".write(to: environment, atomically: true, encoding: .utf8)
        try visit("2026-12-21T07:01:00Z")
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.finishedCount, 2)
        try "home".write(to: environment, atomically: true, encoding: .utf8)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        await TestSupport.waitUntil { store.finishedCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-top-claude"])
        XCTAssertEqual(store.dashboardSurface.items.map(\.id), ["t3:t3-top-claude"])
        XCTAssertFalse(store.canUseQuickCommandsOnSelection)
        store.flushPersistence()

        try visit("invalid")
        let restarted = hostReadStore(in: root, withT3: true, clock: clock)
        restarted.ingestSnapshot(empty)
        XCTAssertEqual(restarted.sessions.map(\.id), ["t3:t3-top-claude"])
        restarted.ingestSnapshot(finished)
        XCTAssertEqual(restarted.attentionQueue.map(\.id), ["t3:t3-top-claude"])
    }

    private func t3Fixture(_ root: URL) throws -> String {
        let path = root.appendingPathComponent("statev2.sqlite").path
        try "home".write(to: root.appendingPathComponent("environment-id"), atomically: true, encoding: .utf8)
        try TestSupport.createT3StateV2Fixture(at: path)
        return path
    }

    func testIndependentT3OnlyExplicitOwnerArchiveOrDeletionRemovesUnreadErrors() async throws {
        let root = try fixture()
        let path = try t3Fixture(root)
        let clock = TestReminderClock()
        let store = hostReadStore(in: root, withT3: true, clock: clock)
        let error = session("claude:native-claude-top", .claude, state: .error)
        let other = session("codex:native-codex-ended-active", .codex, state: .error)
        let before = MonitorSnapshot(capturedAt: finishedAt, sessions: [error, other])
        let empty = MonitorSnapshot(capturedAt: finishedAt, sessions: [])
        store.ingestSnapshot(before)
        clock.now.addTimeInterval(60)
        try execute("""
            UPDATE projection_projects SET archived_at='2026-12-21T07:00:30Z';
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:00:50Z"}';
            DELETE FROM orchestration_v2_projection_provider_threads;
            """, at: path)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.errorCount, 2)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        try execute("""
            UPDATE orchestration_v2_projection_threads SET archived_at='2026-12-21T07:00:55Z'
              WHERE thread_id='t3-top-claude';
            """, at: path)
        await TestSupport.waitUntil { store.errorCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-codex-persisted"])
        try execute("""
            UPDATE orchestration_v2_projection_threads SET deleted_at='2026-12-21T07:00:58Z'
              WHERE thread_id='t3-codex-persisted';
            """, at: path)
        await TestSupport.waitUntil { store.sessions.isEmpty }
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.lighting), .idle)
        store.flushPersistence()
        let restarted = hostReadStore(in: root, withT3: true, clock: clock)
        restarted.ingestSnapshot(empty)
        restarted.ingestSnapshot(before)
        XCTAssertTrue(restarted.attentionQueue.isEmpty)
    }

    func testIndependentT3NewRunMustStartOnSameThreadEvenAfterProviderRotation() throws {
        let root = try fixture()
        let path = try t3Fixture(root)
        let clock = TestReminderClock()
        try execute("""
            CREATE TABLE orchestration_v2_projection_runs (
              run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT,
              status TEXT, payload_json TEXT);
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('first','t3-codex-persisted','pt-4',1,'2026-12-21T07:00:00Z','completed','{}');
            """, at: path)
        let store = hostReadStore(in: root, withT3: true, clock: clock)
        let finished = session("codex:native-codex-ended-active", .codex)
        let old = MonitorSnapshot(capturedAt: finishedAt, sessions: [finished])
        let empty = MonitorSnapshot(capturedAt: "2026-12-21T07:05:00Z", sessions: [])
        store.ingestSnapshot(old)
        clock.now.addTimeInterval(300)
        store.ingestSnapshot(empty)
        store.flushPersistence()
        try execute("""
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('queued','t3-codex-persisted','pt-4',2,NULL,'queued','{}');
            UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=2 WHERE provider_thread_id='pt-4';
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:02:00Z"}'
              WHERE thread_id='t3-codex-persisted';
            """, at: path)
        let restarted = hostReadStore(in: root, withT3: true, clock: clock)
        restarted.ingestSnapshot(empty)
        XCTAssertEqual(restarted.finishedCount, 1)
        try execute("""
            UPDATE orchestration_v2_projection_runs SET status='cancelled',completed_at='2026-12-21T07:01:00Z'
              WHERE run_id='queued';
            """, at: path)
        restarted.ingestSnapshot(empty)
        XCTAssertEqual(restarted.finishedCount, 1)
        try execute("""
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('next','t3-codex-persisted','pt-new',3,NULL,'running','{"startedAt":"2026-12-21T07:03:00Z"}');
            """, at: path)
        restarted.ingestSnapshot(empty)
        XCTAssertTrue(restarted.sessions.isEmpty)
        restarted.flushPersistence()
        let replay = hostReadStore(in: root, withT3: true, clock: clock)
        replay.ingestSnapshot(old)
        XCTAssertTrue(replay.attentionQueue.isEmpty)
        var next = finished
        next.instances[0].stateSince = "2026-12-21T07:04:00Z"
        next.instances[0].turnGeneration += 1
        replay.ingestSnapshot(.init(capturedAt: empty.capturedAt, sessions: [next]))
        replay.ingestSnapshot(empty)
        XCTAssertEqual(replay.attentionQueue.map(\.stateSince), ["2026-12-21T07:04:00Z"])
    }

    func testIndependentCodexObservesOnlyMatchingLocalUnreadTransitionOrExplicitRead() async throws {
        let root = try fixture()
        let clock = TestReminderClock()
        let paths = try createCodexDesktopFixture(
            in: root, originators: ["branch", "original", "error"].map { ($0, "Codex Desktop") },
            inboxItems: [("i", "original", 1_797_836_399_000), ("e", "error", nil)],
            globalReadStateJSON: #"{"version":1,"unreadByIdentity":{"one":{"local":["branch","error"]}}}"#
        )
        let store = hostReadStore(in: root, clock: clock)
        var branch = session("codex:branch", .codex)
        branch.instances[0].forkedFrom = "codex:original"
        let original = session("codex:original", .codex)
        let error = session("codex:error", .codex, state: .error)
        let before = MonitorSnapshot(capturedAt: finishedAt, sessions: [branch, original, error])
        let empty = MonitorSnapshot(capturedAt: finishedAt, sessions: [])
        store.ingestSnapshot(before)
        clock.now.addTimeInterval(120)
        try execute(#"UPDATE settings SET value='{"version":1,"unreadByIdentity":{"other":{"local":[]}}}'"#,
                    at: paths.globalStateDBPath)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.finishedCount, 2)
        XCTAssertEqual(store.errorCount, 1)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        try execute(#"UPDATE settings SET value='{"version":1,"unreadByIdentity":{"one":{"local":[]}}}'"#,
                    at: paths.globalStateDBPath)
        await TestSupport.waitUntil { store.finishedCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), [error.sessionId, original.sessionId])
        try execute("UPDATE inbox_items SET read_at=1797836401000", at: paths.desktopDBPath)
        await TestSupport.waitUntil { store.finishedCount == 0 }
        XCTAssertEqual(store.sessions.map(\.id), [error.sessionId])
        XCTAssertFalse(store.canUseQuickCommandsOnSelection)
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.lighting), .error)
        store.flushPersistence()
        var alerts = [String]()
        let replay = hostReadStore(in: root, clock: clock)
        replay.didTransition = { alerts.append($0.id) }
        replay.ingestSnapshot(empty)
        replay.ingestSnapshot(before)
        XCTAssertEqual(replay.attentionQueue.map(\.id), [error.sessionId])
        XCTAssertTrue(alerts.isEmpty)
    }

    func testIndependentCodexArchiveNeedsExplicitFlagOnOriginalAppThreadAndSurvivesReplay() async throws {
        let root = try fixture()
        let clock = TestReminderClock()
        let paths = try createCodexDesktopFixture(
            in: root, originators: [("original", "Codex Desktop"), ("fork", "Codex Desktop")]
        )
        try execute("ALTER TABLE threads ADD COLUMN archived INTEGER NOT NULL DEFAULT 0", at: paths.stateDBPath)
        let store = hostReadStore(in: root, clock: clock)
        let error = session("codex:original", .codex, state: .error)
        var fork = session("codex:fork", .codex, state: .error)
        fork.instances[0].forkedFrom = error.sessionId
        let before = MonitorSnapshot(capturedAt: finishedAt, sessions: [error, fork])
        let empty = MonitorSnapshot(capturedAt: finishedAt, sessions: [])
        store.ingestSnapshot(before)
        try execute("""
            DELETE FROM threads WHERE id='original';
            UPDATE threads SET archived=1, originator='codex-tui' WHERE id='fork';
            """, at: paths.stateDBPath)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.errorCount, 2)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        try execute("UPDATE threads SET originator='Codex Desktop' WHERE id='fork'", at: paths.stateDBPath)
        await TestSupport.waitUntil { store.errorCount == 1 }
        XCTAssertEqual(store.attentionQueue.map(\.id), [error.sessionId])
        store.flushPersistence()
        try execute("UPDATE threads SET archived=0", at: paths.stateDBPath)
        let restarted = hostReadStore(in: root, clock: clock)
        restarted.ingestSnapshot(empty)
        restarted.ingestSnapshot(before)
        XCTAssertEqual(restarted.attentionQueue.map(\.id), [error.sessionId])
    }

    private func codexHistoryFixture(_ root: URL, inboxRead: Int64? = nil) throws -> (index: String, history: String) {
        let paths = try createCodexDesktopFixture(
            in: root, originators: [("original", "Codex Desktop"), ("fork", "Codex Desktop")],
            inboxItems: inboxRead.map { [("i", "original", $0)] } ?? []
        )
        try execute("""
            ALTER TABLE threads ADD COLUMN archived INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE threads ADD COLUMN history_mode TEXT NOT NULL DEFAULT 'paginated';
            CREATE TABLE thread_read_receipts (
              thread_id TEXT PRIMARY KEY NOT NULL, first_unread_turn TEXT, revision TEXT NOT NULL,
              last_published_turn TEXT);
            INSERT INTO thread_read_receipts VALUES ('original',NULL,'r1','old'),('fork',NULL,'r2','fork-turn');
            """, at: paths.stateDBPath)
        let history = root.appendingPathComponent("thread_history_1.sqlite").path
        try execute("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE thread_turns (
              thread_id TEXT NOT NULL, turn_id TEXT NOT NULL, rollout_ordinal INTEGER NOT NULL, status TEXT NOT NULL,
              started_at INTEGER, completed_at INTEGER, PRIMARY KEY(thread_id,turn_id));
            INSERT INTO thread_turns VALUES
              ('original','old',1,'completed',1797836200,1797836250),
              ('original','current',2,'completed',1797836300,1797836400),
              ('fork','fork-turn',2,'failed',1797836300,1797836400);
            """, at: history)
        return (paths.stateDBPath, history)
    }

    func testCodexLinkImmediatelyReconcilesAnExactCompletionReceiptButNeverReadsAnError() async throws {
        let root = try fixture()
        let paths = try codexHistoryFixture(root)
        let backend = RecordingHostExecutionBackend()
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil,
                              hostResolver: HostResolver(codexOriginatorReader: .init(codexHome: root)),
                              hostRouter: HostRouter(backend: backend))
        let clock = TestReminderClock()
        clock.now.addTimeInterval(120)
        store.reminderClock = clock
        let done = session("codex:original", .codex)
        let error = session("codex:fork", .codex, state: .error)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [done, error]))
        let target = try XCTUnwrap(store.attentionQueue.first { $0.id == done.sessionId })
        let failure = try XCTUnwrap(store.attentionQueue.first { $0.id == error.sessionId })
        backend.onSessionDelivery = { [self] url in
            guard url.lastPathComponent == "original" else { return }
            do {
                try execute("UPDATE thread_read_receipts SET last_published_turn='current' WHERE thread_id='original'",
                            at: paths.index)
            } catch { XCTFail("\(error)") }
        }
        await store.jumpSilently(to: target)
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertNil(store.feedbackBannerSlice.retrySessionID)
        await store.jumpSilently(to: failure)
        XCTAssertEqual(store.attentionQueue.map(\.id), [error.sessionId])
        XCTAssertEqual(store.feedbackBannerSlice.retrySessionID, error.sessionId)
    }

    func testStaleLiveRowsFollowExactCodexReceiptsAndExplicitHostArchivesWithoutMoreSnapshots() async throws {
        let root = try fixture()
        let paths = try codexHistoryFixture(root)
        let path = try t3Fixture(root)
        let clock = TestReminderClock()
        let store = hostReadStore(in: root, withT3: true, clock: clock)
        let rows = [session("codex:original", .codex), session("codex:fork", .codex, state: .error),
                    session("claude:native-claude-top", .claude, state: .error)]
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: rows))
        clock.now.addTimeInterval(120)
        store.ingestSnapshot(.init(capturedAt: lost(rows[0]).updatedAt, sessions: rows.map { lost($0) }))
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.errorCount, 2)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        try execute("UPDATE thread_read_receipts SET last_published_turn='current' WHERE thread_id='original'",
                    at: paths.index)
        await TestSupport.waitUntil { store.finishedCount == 0 }
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertEqual(store.errorCount, 2)
        try execute("UPDATE threads SET archived=1 WHERE id='fork'", at: paths.index)
        try execute("""
            UPDATE orchestration_v2_projection_threads SET archived_at='2026-12-21T07:01:55Z'
              WHERE thread_id='t3-top-claude'
            """, at: path)
        await TestSupport.waitUntil { store.attentionQueue.isEmpty }
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(store.sessions.map(\.state), [.stale, .stale, .stale])
        XCTAssertEqual(store.surfaceSnapshot.macroState, .idle)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: []))
        XCTAssertTrue(store.sessions.isEmpty)
    }

    func testIndependentCodexReceiptMustIdentifyThisExactCompletedTurnOnFirstEmptyRestart() throws {
        let root = try fixture()
        let paths = try codexHistoryFixture(root)
        let clock = TestReminderClock()
        let store = hostReadStore(in: root, clock: clock)
        let original = session("codex:original", .codex)
        let error = session("codex:fork", .codex, state: .error)
        let empty = MonitorSnapshot(capturedAt: finishedAt, sessions: [])
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [original, error]))
        clock.now.addTimeInterval(120)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.finishedCount, 1)
        try execute("""
            UPDATE thread_read_receipts SET first_unread_turn='', last_published_turn='current' WHERE thread_id='original'
            """, at: paths.index)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.finishedCount, 1)
        try execute("UPDATE thread_read_receipts SET first_unread_turn=NULL", at: paths.index)
        try execute("INSERT INTO thread_turns VALUES ('original','same-second',3,'completed',1797836399,1797836400)",
                    at: paths.history)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.finishedCount, 1)
        store.flushPersistence()
        try execute("DELETE FROM thread_turns WHERE turn_id='same-second'", at: paths.history)
        let restarted = hostReadStore(in: root, clock: clock)
        restarted.ingestSnapshot(empty)
        XCTAssertEqual(restarted.attentionQueue.map(\.id), [error.sessionId])
        XCTAssertEqual(restarted.finishedCount, 0)
    }

    func testIndependentCodexNewTurnRequiresVerifiedOrderAndStartAndNeverConsumesNextResult() async throws {
        let root = try fixture()
        let paths = try codexHistoryFixture(root)
        let clock = TestReminderClock()
        let store = hostReadStore(in: root, clock: clock)
        var fork = session("codex:fork", .codex, state: .error)
        fork.instances[0].forkedFrom = "codex:original"
        let before = MonitorSnapshot(capturedAt: finishedAt, sessions: [fork])
        let empty = MonitorSnapshot(capturedAt: finishedAt, sessions: [])
        store.ingestSnapshot(before)
        clock.now.addTimeInterval(120)
        try execute("""
            INSERT INTO thread_turns VALUES
              ('original','other',3,'inProgress',1797836410,NULL),
              ('fork','next',1,'inProgress',1797836410,NULL);
            """, at: paths.history)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.errorCount, 1)
        try execute("UPDATE thread_turns SET rollout_ordinal=3, started_at=NULL WHERE turn_id='next'", at: paths.history)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.errorCount, 1)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        try execute("UPDATE thread_turns SET started_at=1797836410 WHERE turn_id='next'", at: paths.history)
        await TestSupport.waitUntil { store.sessions.isEmpty }
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertNil(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).lightBar)
        store.flushPersistence()
        let replay = hostReadStore(in: root, clock: clock)
        replay.ingestSnapshot(before)
        XCTAssertEqual(replay.errorCount, 0)
        var next = session(fork.sessionId, .codex)
        next.instances[0].forkedFrom = "codex:original"
        next.instances[0].stateSince = "2026-12-21T07:01:00Z"
        next.instances[0].turnGeneration += 1
        replay.ingestSnapshot(.init(capturedAt: next.instances[0].stateSince, sessions: [next]))
        replay.ingestSnapshot(empty)
        XCTAssertEqual(replay.attentionQueue.map(\.stateSince), ["2026-12-21T07:01:00Z"])
    }

    func testIndependentCodexHardDeleteNeedsSameDatabaseAndPreviouslyObservedReceipt() throws {
        let root = try fixture()
        let paths = try codexHistoryFixture(root)
        let clock = TestReminderClock()
        let store = hostReadStore(in: root, clock: clock)
        let fork = session("codex:fork", .codex, state: .error)
        let original = session("codex:original", .codex)
        let empty = MonitorSnapshot(capturedAt: finishedAt, sessions: [])
        try execute("DELETE FROM thread_read_receipts WHERE thread_id='original'", at: paths.index)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [original, fork]))
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.attentionQueue.count, 2)
        try execute("DELETE FROM threads", at: paths.index)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.attentionQueue.count, 2, "Neither a missing index nor the absence of a baseline proves deletion")
        let saved = paths.index + ".saved"
        try FileManager.default.moveItem(atPath: paths.index, toPath: saved)
        try FileManager.default.copyItem(atPath: saved, toPath: paths.index)
        try execute("DELETE FROM thread_read_receipts", at: paths.index)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.attentionQueue.count, 2, "Different database")
        try FileManager.default.removeItem(atPath: paths.index)
        try FileManager.default.moveItem(atPath: saved, toPath: paths.index)
        try execute("""
            INSERT INTO threads (id,originator) VALUES ('fork','Codex Desktop');
            """, at: paths.index)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.attentionQueue.count, 2)
        try execute("""
            BEGIN;
            DELETE FROM threads WHERE id='fork';
            DELETE FROM thread_read_receipts WHERE thread_id='fork';
            COMMIT;
            """, at: paths.index)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.attentionQueue.map(\.id), [original.sessionId])
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.lighting), .finished)
        clock.now.addTimeInterval(24 * 3600)
        XCTAssertTrue(store.sessions.isEmpty)
    }

    func testIndependentUnavailableHostsRecoverWithoutAnotherWriteOrExtendingDeadline() async throws {
        let root = try fixture()
        let clock = TestReminderClock()
        let path = try t3Fixture(root)
        let paths = try createCodexDesktopFixture(
            in: root, originators: [("desktop", "Codex Desktop"), ("failed", "Codex Desktop")],
            automationRuns: [("desktop", "IN_PROGRESS", 1_797_836_401_000)]
        )
        let store = hostReadStore(in: root, withT3: true, clock: clock)
        let t3 = session("claude:native-claude-top", .claude)
        let desktop = session("codex:desktop", .codex)
        let failed = session("codex:failed", .codex, state: .error)
        let empty = MonitorSnapshot(capturedAt: finishedAt, sessions: [])
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [t3, desktop, failed]))
        clock.now.addTimeInterval(12 * 3600)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.finishedCount, 2)
        try execute("""
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:05:00Z"}'
              WHERE thread_id='t3-top-claude'
            """, at: path)
        try execute("UPDATE automation_runs SET status='ACCEPTED'", at: paths.desktopDBPath)
        let files = [path, paths.desktopDBPath]
        for file in files { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file) }
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.attentionQueue.count, 3)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        for file in files { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file) }
        await TestSupport.waitUntil { store.finishedCount == 0 }
        XCTAssertEqual(store.attentionQueue.map(\.id), [failed.sessionId])
        clock.now.addTimeInterval(12 * 3600)
        XCTAssertTrue(store.sessions.isEmpty)
    }

    func testIndependentT3LatePriorRunVisitCannotConsumeNextCompletionAfterRestart() throws {
        let root = try fixture()
        let path = try t3Fixture(root)
        let clock = TestReminderClock()
        try execute("""
            CREATE TABLE orchestration_v2_projection_runs (
              run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT);
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('prior','t3-codex-persisted','pt-4',1,'2026-12-21T07:00:00.100Z');
            """, at: path)
        let store = hostReadStore(in: root, withT3: true, clock: clock)
        var row = session("codex:native-codex-ended-active", .codex)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
        row.instances[0].turnGeneration += 1
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
        clock.now.addTimeInterval(120)
        store.flushPersistence()
        try execute("""
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:00:00.200Z"}'
              WHERE thread_id='t3-codex-persisted';
            """, at: path)
        let restarted = hostReadStore(in: root, withT3: true, clock: clock)
        let empty = MonitorSnapshot(capturedAt: finishedAt, sessions: [])
        restarted.ingestSnapshot(empty)
        XCTAssertEqual(restarted.finishedCount, 1)
        try execute("""
            UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=2 WHERE provider_thread_id='pt-4';
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('current','t3-codex-persisted','pt-4',2,'2026-12-21T07:00:00.750Z');
            """, at: path)
        restarted.ingestSnapshot(empty)
        XCTAssertEqual(restarted.finishedCount, 1)
        try execute("""
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:00:00.900Z"}'
              WHERE thread_id='t3-codex-persisted';
            """, at: path)
        restarted.ingestSnapshot(empty)
        XCTAssertTrue(restarted.sessions.isEmpty)
    }

    func testIndependentCodexDeletionBetweenCompletionAndFirstEmptyScanUsesLiveReceipt() throws {
        let root = try fixture()
        let paths = try codexHistoryFixture(root)
        let clock = TestReminderClock()
        let store = hostReadStore(in: root, clock: clock)
        let fork = session("codex:fork", .codex, state: .error)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [fork]))
        XCTAssertEqual(store.errorCount, 1)
        try execute("""
            BEGIN;
            DELETE FROM threads WHERE id='fork';
            DELETE FROM thread_read_receipts WHERE thread_id='fork';
            COMMIT;
            """, at: paths.index)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: []))
        XCTAssertTrue(store.sessions.isEmpty)
    }

    func testIndependentT3LaggingRunCannotOwnALaterResult() throws {
        let root = try fixture()
        let path = try t3Fixture(root)
        let clock = TestReminderClock()
        try execute("""
            CREATE TABLE orchestration_v2_projection_runs (
              run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT);
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('old','t3-codex-persisted','pt-4',1,'2026-12-21T06:50:00Z');
            """, at: path)
        let store = hostReadStore(in: root, withT3: true, clock: clock)
        let row = session("codex:native-codex-ended-active", .codex)
        let empty = MonitorSnapshot(capturedAt: finishedAt, sessions: [])
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
        clock.now.addTimeInterval(60)
        try execute("""
            UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:00:01Z"}'
              WHERE thread_id='t3-codex-persisted';
            """, at: path)
        store.ingestSnapshot(.init(capturedAt: lost(row).updatedAt, sessions: [lost(row)]))
        XCTAssertEqual(store.finishedCount, 1)
        store.ingestSnapshot(empty)
        XCTAssertEqual(store.finishedCount, 1)
        try execute("""
            UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=2 WHERE provider_thread_id='pt-4';
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('actual','t3-codex-persisted','pt-4',2,'2026-12-21T07:00:00.750Z');
            """, at: path)
        store.ingestSnapshot(empty)
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }
}

extension SessionReadStateTests {
    func testUnboundT3ResultRejectsVisitForALaterRunWhetherListedOrMissing() throws {
        for listed in [false, true] {
            let root = try fixture()
            let path = try t3Fixture(root)
            let clock = TestReminderClock()
            try execute("""
                CREATE TABLE orchestration_v2_projection_runs (
                  run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT);
                INSERT INTO orchestration_v2_projection_runs VALUES
                  ('old','t3-codex-persisted','pt-4',1,'2026-12-21T06:50:00Z');
                """, at: path)
            let store = hostReadStore(in: root, withT3: true, clock: clock)
            let row = session("codex:native-codex-ended-active", .codex)
            store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [row]))
            XCTAssertEqual(store.finishedCount, 1)
            clock.now.addTimeInterval(200)
            try execute("""
                UPDATE orchestration_v2_projection_threads SET payload_json='{"lastVisitedAt":"2026-12-21T07:03:00Z"}'
                  WHERE thread_id='t3-codex-persisted';
                UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=3 WHERE provider_thread_id='pt-4';
                INSERT INTO orchestration_v2_projection_runs VALUES
                  ('actual','t3-codex-persisted','pt-4',2,'2026-12-21T07:00:00.750Z'),
                  ('later','t3-codex-persisted','pt-4',3,'2026-12-21T07:02:00Z');
                """, at: path)
            store.ingestSnapshot(.init(capturedAt: "2026-12-21T07:03:20Z", sessions: listed ? [lost(row)] : []))
            XCTAssertEqual(store.finishedCount, 1, "listed=\(listed)")
            store.flushPersistence()
            let file = FileSessionReadStateStore(url: root.appendingPathComponent("reads.json"))
            XCTAssertNil(file.load()[row.sessionId], "wrongly acknowledged listed=\(listed)")
        }
    }

    func testT3ArchiveRetiresUnchangedLiveResultsOnTheFirstRefresh() throws {
        let root = try fixture()
        let path = try t3Fixture(root)
        let clock = TestReminderClock()
        let store = hostReadStore(in: root, withT3: true, clock: clock)
        let rows = [session("codex:native-codex-ended-active", .codex),
                    session("claude:native-claude-top", .claude, state: .error)]
        let snapshot = MonitorSnapshot(capturedAt: finishedAt, sessions: rows)
        store.ingestSnapshot(snapshot)
        XCTAssertEqual(store.attentionQueue.count, 2)
        clock.now.addTimeInterval(120)
        try execute("""
            UPDATE orchestration_v2_projection_threads SET archived_at='2026-12-21T07:01:55Z'
              WHERE thread_id IN ('t3-top-claude','t3-codex-persisted')
            """, at: path)
        store.ingestSnapshot(snapshot)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(store.surfaceSnapshot.macroState, .idle)
        store.ingestSnapshot(snapshot)
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }

    func testNewCodexTurnSuppressesBothStaleResultsOnListedRows() async throws {
        for acknowledged in [false, true] {
            let root = try fixture()
            let paths = try codexHistoryFixture(root)
            let clock = TestReminderClock()
            let store = hostReadStore(in: root, clock: clock)
            let done = session("codex:original", .codex)
            let error = session("codex:fork", .codex, state: .error)
            store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [done, error]))
            if acknowledged {
                store.acknowledgeSession(done.sessionId)
                store.acknowledgeSession(error.sessionId)
            }
            clock.now.addTimeInterval(120)
            let stale = MonitorSnapshot(capturedAt: lost(done).updatedAt, sessions: [lost(done), lost(error)])
            store.ingestSnapshot(stale)
            XCTAssertEqual(store.attentionQueue.count, acknowledged ? 0 : 2)
            XCTAssertEqual(Set(store.sessions.map(\.displayState)), [.finished, .error])
            clock.now.addTimeInterval(10)
            store.startMonitoring()
            defer { store.stopMonitoring() }
            try execute("""
                INSERT INTO thread_turns VALUES
                ('original','next',3,'inProgress',1797836525,NULL),
                ('fork','next',3,'inProgress',1797836525,NULL);
                """, at: paths.history)
            await TestSupport.waitUntil { store.sessions.allSatisfy { $0.displayState == .stale } }
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(store.sessions.map(\.displayState), [.stale, .stale])
            store.ingestSnapshot(stale)
            XCTAssertEqual(store.sessions.map(\.displayState), [.stale, .stale])
        }
    }

    func testCodexReceiptIsAppliedOnFirstCompletionWithoutWaitingForAPoll() throws {
        let root = try fixture()
        let paths = try codexHistoryFixture(root)
        let clock = TestReminderClock()
        clock.now.addTimeInterval(120)
        try execute("UPDATE thread_read_receipts SET last_published_turn='current' WHERE thread_id='original'", at: paths.index)
        let store = hostReadStore(in: root, clock: clock)
        var alerts: [String] = []
        store.didTransition = { alerts.append($0.id) }
        let done = session("codex:original", .codex)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [done]))
        XCTAssertTrue(alerts.isEmpty)
        XCTAssertEqual(store.finishedCount, 0)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [done]))
        XCTAssertEqual(store.finishedCount, 0)
    }

    func testCodexReceiptCannotAcknowledgeTwoTurnsInOneSecond() throws {
        for delayed in [false, true] {
            let root = try fixture()
            let paths = try codexHistoryFixture(root)
            let clock = TestReminderClock()
            let receipt = "UPDATE thread_read_receipts SET last_published_turn='current' WHERE thread_id='original'"
            if !delayed { try execute(receipt, at: paths.index) }
            let store = hostReadStore(in: root, clock: clock)
            var done = session("codex:original", .codex)
            store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [done]))
            XCTAssertEqual(store.finishedCount, delayed ? 1 : 0)
            store.flushPersistence()
            let restarted = hostReadStore(in: root, clock: clock)
            done.instances[0].turnGeneration += 1
            let next = MonitorSnapshot(capturedAt: finishedAt, sessions: [done])
            restarted.ingestSnapshot(next)
            XCTAssertEqual(restarted.finishedCount, 1)
            if delayed { try execute(receipt, at: paths.index) }
            restarted.ingestSnapshot(.init(capturedAt: finishedAt, sessions: []))
            XCTAssertEqual(restarted.finishedCount, 1)
        }
    }

    func testCodexReceiptAlsoConsumesTheDesktopVisitBeforeRestart() throws {
        let root = try fixture()
        let paths = try codexHistoryFixture(root, inboxRead: 1797836400300)
        let clock = TestReminderClock()
        clock.now.addTimeInterval(60)
        try execute("UPDATE thread_read_receipts SET last_published_turn='current' WHERE thread_id='original'", at: paths.index)
        let first = hostReadStore(in: root, clock: clock)
        var done = session("codex:original", .codex)
        first.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [done]))
        XCTAssertEqual(first.finishedCount, 0)
        first.flushPersistence()
        try execute("UPDATE thread_read_receipts SET first_unread_turn='second' WHERE thread_id='original'", at: paths.index)
        let restarted = hostReadStore(in: root, clock: clock)
        done.instances[0].turnGeneration += 1
        let next = MonitorSnapshot(capturedAt: finishedAt, sessions: [done])
        restarted.ingestSnapshot(next)
        XCTAssertEqual(restarted.finishedCount, 1)
        try execute("UPDATE inbox_items SET read_at=1797836400900", at: root.appendingPathComponent("sqlite/codex.db").path)
        restarted.ingestSnapshot(next)
        XCTAssertEqual(restarted.finishedCount, 0)
    }

    func testLateT3RunBindingRetiresUnreadFailureWhenNextRunStarts() throws {
        try verifyLateRunBinding(state: .error, handled: false)
    }

    func testLateT3RunBindingAlsoInvalidatesHandledResultsThatRemainListed() throws {
        for state in [DeckState.finished, .error] {
            try verifyLateRunBinding(state: state, handled: true)
        }
    }

    private func verifyLateRunBinding(state: DeckState, handled: Bool) throws {
        let root = try fixture()
        let path = try t3Fixture(root)
        let clock = TestReminderClock()
        try execute("""
            CREATE TABLE orchestration_v2_projection_runs (
              run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT,
              status TEXT, payload_json TEXT);
            """, at: path)
        let store = hostReadStore(in: root, withT3: true, clock: clock)
        let row = session("codex:native-codex-ended-active", .codex, state: state)
        let old = MonitorSnapshot(capturedAt: finishedAt, sessions: [row])
        let empty = MonitorSnapshot(capturedAt: "2026-12-21T07:05:00Z", sessions: [])
        store.ingestSnapshot(old)
        if handled { store.acknowledgeSession("t3:t3-codex-persisted") }
        clock.now.addTimeInterval(300)
        try execute("""
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('first','t3-codex-persisted','pt-4',1,'2026-12-21T07:00:00Z','\(state == .error ? "failed" : "completed")','{"startedAt":"2026-12-21T06:59:00Z"}');
            """, at: path)
        store.ingestSnapshot(old)
        let scan = handled ? MonitorSnapshot(capturedAt: empty.capturedAt, sessions: [lost(row)]) : empty
        store.ingestSnapshot(scan)
        XCTAssertEqual(store.selection?.displayState, state)
        XCTAssertEqual(store.errorCount, handled ? 0 : 1)
        try execute("""
            INSERT INTO orchestration_v2_projection_runs VALUES
              ('next','t3-codex-persisted','pt-4',2,NULL,'running','{"startedAt":"2026-12-21T07:03:00Z"}');
            UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=2 WHERE provider_thread_id='pt-4';
            """, at: path)
        store.ingestSnapshot(scan)
        XCTAssertEqual(store.errorCount, 0)
        if handled { XCTAssertEqual(store.selection?.displayState, .stale) }
    }

    func testCodexReceiptIsAppliedWhenRecoveringAStaleTurn() async throws {
        try await verifyRecoveredCodexTurn(archived: false)
    }

    func testAlreadyArchivedCodexTurnCannotCreateANewReminderDuringRecovery() async throws {
        try await verifyRecoveredCodexTurn(archived: true)
    }

    private func verifyRecoveredCodexTurn(archived: Bool) async throws {
        let root = try fixture()
        let paths = try codexHistoryFixture(root)
        let clock = TestReminderClock()
        clock.now.addTimeInterval(120)
        let store = hostReadStore(in: root, clock: clock)
        var alerts: [String] = []
        store.didTransition = { alerts.append($0.id) }
        var work = TestSupport.aggregate(id: "codex:original", harness: .codex, state: .working,
                                        reason: "unknown", cwd: "/tmp/project", title: "Task",
                                        updatedAt: "2026-12-21T06:58:20.000Z", turnGeneration: 0)
        work.instances[0].lastSeenAt = "2026-12-21T06:58:50.400Z"
        work.instances[0].confidence = "inferred"
        work.instances[0].blindSpots = ["background_tasks", "approval_state", "user_question", "transient_retry"]
        await store.ingestSnapshotAsync(.init(capturedAt: work.updatedAt, sessions: [work]))
        let change = archived
            ? "UPDATE threads SET archived=1 WHERE id='original'"
            : "UPDATE thread_read_receipts SET last_published_turn='current' WHERE thread_id='original'"
        try execute(change, at: paths.index)
        let stale = MonitorSnapshot(capturedAt: lost(work).updatedAt, sessions: [lost(work)])
        await store.ingestSnapshotAsync(stale)
        XCTAssertEqual(store.sessions.first?.displayState, .finished)
        XCTAssertTrue(alerts.isEmpty)
        XCTAssertEqual(store.finishedCount, 0)
        if archived {
            store.flushPersistence()
            XCTAssertNil(FileSessionReadStateStore(url: root.appendingPathComponent("reads.json")).load()[work.sessionId])
            return
        }
        store.startMonitoring()
        defer { store.stopMonitoring() }
        clock.now.addTimeInterval(10)
        try execute("INSERT INTO thread_turns VALUES ('original','next',3,'inProgress',1797836525,NULL)", at: paths.history)
        await TestSupport.waitUntil { store.selection?.displayState == .stale }
        XCTAssertEqual(store.selection?.displayState, .stale)
        XCTAssertEqual(store.finishedCount, 0)
    }

    func testT3ErrorKeepsOriginalLinkDuringHostIndexGap() throws {
        let root = try fixture()
        let path = try t3Fixture(root)
        let clock = TestReminderClock()
        let store = hostReadStore(in: root, withT3: true, clock: clock)
        let failure = session("codex:native-codex-ended-active", .codex, state: .error)
        store.ingestSnapshot(.init(capturedAt: finishedAt, sessions: [failure]))
        let link = try XCTUnwrap(store.selection?.host.deepLink)
        clock.now.addTimeInterval(120)
        let stale = MonitorSnapshot(capturedAt: lost(failure).updatedAt, sessions: [lost(failure)])
        store.ingestSnapshot(stale)
        XCTAssertEqual(store.selection?.host.deepLink, link)
        try execute("DELETE FROM orchestration_v2_projection_provider_threads WHERE provider_thread_id='pt-4'", at: path)
        store.ingestSnapshot(stale)
        XCTAssertEqual(store.errorCount, 1)
        XCTAssertEqual(store.selection?.host.deepLink, link)
    }
}
