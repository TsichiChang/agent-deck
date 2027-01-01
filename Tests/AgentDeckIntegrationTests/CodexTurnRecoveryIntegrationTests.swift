import AgentDeckDomain
@testable import AgentDeckRuntime
import Foundation
import SQLite3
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
final class CodexTurnRecoveryIntegrationTests: XCTestCase {
    private let start = "2026-12-21T07:00:00.000Z"
    private let finish = "2026-12-21T07:00:20.000Z"
    private let loss = "2026-12-21T07:00:30.000Z"

    // Same fields as the bundled Codex disk scanner after MonitorCore reduction.
    private func working(_ thread: String = "original") -> MonitorSessionAggregate {
        var row = SessionMonitorTestSupport.aggregate(id: "codex:" + thread, harness: .codex, state: .working,
                                        reason: "unknown", cwd: "/tmp/project", title: "Task",
                                        updatedAt: start, turnGeneration: 0)
        row.instances[0].lastSeenAt = "2026-12-21T07:00:10.400Z"
        row.instances[0].confidence = "inferred"
        row.instances[0].blindSpots = ["background_tasks", "approval_state", "user_question", "transient_retry"]
        return row
    }

    private func lost(_ row: MonitorSessionAggregate) -> MonitorSessionAggregate {
        var result = row
        result.aggregatedState = .stale
        result.rootState = .stale
        result.rootReason = "process_lost"
        result.updatedAt = loss
        result.instances[0].primaryState = .stale
        result.instances[0].reason = "process_lost"
        result.instances[0].stateSince = loss
        return result
    }

    private func execute(_ sql: String, at path: URL) throws {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    private func codexHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        try execute("""
            CREATE TABLE threads(id TEXT PRIMARY KEY, originator TEXT, history_mode TEXT);
            INSERT INTO threads VALUES('original', 'Codex Desktop', 'paginated');
            """, at: home.appendingPathComponent("state_5.sqlite"))
        // No items, error_json, rollout files or other content.
        try execute("""
            CREATE TABLE thread_turns(thread_id TEXT, turn_id TEXT, rollout_ordinal INTEGER,
                                      status TEXT, started_at INTEGER, completed_at INTEGER);
            INSERT INTO thread_turns VALUES('original', 'turn-7', 42, 'completed', 1797836400, 1797836420);
            """, at: home.appendingPathComponent("thread_history_1.sqlite"))
        return home
    }

    func testCodexHistoryRecoversLostCompletionWithOriginalTimeWithoutVisitingOrResuming() async throws {
        let home = try codexHome()
        let resolver = HostResolver(codexOriginatorReader: .init(codexHome: home))
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: resolver)
        let row = working()
        await store.ingestSnapshotAsync(.init(capturedAt: row.instances[0].lastSeenAt, sessions: [row]))
        XCTAssertEqual(store.runningCount, 1)
        await store.ingestSnapshotAsync(.init(capturedAt: loss, sessions: [lost(row)]))
        await SessionMonitorTestSupport.waitUntil { store.finishedCount == 1 }

        let result = try XCTUnwrap(store.sessions.first)
        XCTAssertEqual(result.state, .stale)
        XCTAssertEqual(result.displayState, .finished)
        XCTAssertEqual(result.stateSince, finish)
        XCTAssertFalse(result.isMonitoringAvailable)
        XCTAssertEqual(store.attentionQueue.map(\.id), [row.sessionId])
        XCTAssertEqual(store.surfaceSnapshot.projectedItems.map(\.state), [.finished])
        XCTAssertEqual(store.surfaceSnapshot.macroState, .finished)
    }

    private final class Reader: SessionHostResolving, CodexTurnMetadataReading, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [String] = []
        var queriedThreads: [String] { lock.withLock { calls } }
        let read: @Sendable (String) async throws -> CodexTurnMetadata?

        let hosts: ResolvedSnapshotHosts
        let lostHosts: ResolvedSnapshotHosts?

        init(hosts: ResolvedSnapshotHosts = .init(), lostHosts: ResolvedSnapshotHosts? = nil,
             _ read: @escaping @Sendable (String) async throws -> CodexTurnMetadata?) {
            self.hosts = hosts
            self.lostHosts = lostHosts
            self.read = read
        }

        func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
            if let lostHosts, snapshot.sessions.first?.rootState == .stale { return lostHosts }
            return hosts
        }

        func latestCodexTurn(threadID: String) async throws -> CodexTurnMetadata? {
            lock.withLock { calls.append(threadID) }
            return try await read(threadID)
        }
    }

    func testFutureCompletionCannotReplaceUnknownOrBlockTheRealResult() async {
        let reader = Reader { thread in
            .init(threadID: thread, turnID: "turn", status: "completed",
                  startedAt: 1797836400, completedAt: 1797836400 + 86400)
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
        let clock = SessionMonitorReminderClock()
        clock.now.addTimeInterval(30)
        store.reminderClock = clock
        var alerts = [DeckState]()
        store.didTransition = { alerts.append($0.displayState) }
        let row = working()
        store.ingestSnapshot(.init(capturedAt: start, sessions: [row]))
        await store.ingestSnapshotAsync(.init(capturedAt: loss, sessions: [lost(row)]))
        XCTAssertEqual(store.selection?.displayState, .stale)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertTrue(alerts.isEmpty)
        let real = SessionMonitorTestSupport.aggregate(id: row.sessionId, harness: .codex, state: .finished,
                                         cwd: "/tmp/project", title: "Task", updatedAt: finish, turnGeneration: 0)
        store.ingestSnapshot(.init(capturedAt: loss, sessions: [real]))
        XCTAssertEqual(store.attentionQueue.map(\.stateSince), [finish])
        XCTAssertEqual(alerts, [.finished])
    }

    func testUnrelatedOrIncompleteTurnCannotSupplyAResult() async {
        let reader = Reader { thread in
            if thread == "failure" { throw CocoaError(.fileReadNoPermission) }
            if thread == "unavailable" { return nil }
            return .init(threadID: thread == "wrongThread" ? "source" : thread,
                         turnID: thread == "unidentified" ? "" : "turn",
                         status: thread == "running" ? "inProgress" : "completed",
                         startedAt: thread == "previous" ? 1797836300 : (thread == "next" ? 1797836415 : 1797836400),
                         completedAt: thread == "early" ? 1797836405 : (thread == "missingTime" ? 0 : 1797836420))
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
        let ids = ["previous", "next", "wrongThread", "unidentified", "running", "early", "missingTime", "failure", "unavailable"]
        let rows = ids.map(working)
        let disconnected = MonitorSnapshot(capturedAt: loss, sessions: rows.map(lost))
        store.ingestSnapshot(.init(capturedAt: rows[0].instances[0].lastSeenAt, sessions: rows))
        for _ in 0..<3 { await store.ingestSnapshotAsync(disconnected) }
        await SessionMonitorTestSupport.waitUntil { reader.queriedThreads.count == ids.count }
        XCTAssertEqual(reader.queriedThreads.sorted(), ids.sorted())
        XCTAssertTrue(store.sessions.allSatisfy { $0.displayState == .stale })
        XCTAssertEqual(store.attentionQueue.map(\.id), [])
        XCTAssertEqual(store.finishedCount, 0)
    }

    func testHistoryRequiresUniqueStartAndLatestTurnInSupportedSchema() async throws {
        let home = try codexHome()
        let history = home.appendingPathComponent("thread_history_1.sqlite")
        let index = home.appendingPathComponent("state_5.sqlite")
        let row = working()
        func checkUnknown(_ reason: String) async {
            let resolver = HostResolver(codexOriginatorReader: .init(codexHome: home))
            let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: resolver)
            store.ingestSnapshot(.init(capturedAt: row.instances[0].lastSeenAt, sessions: [row]))
            await store.ingestSnapshotAsync(.init(capturedAt: loss, sessions: [lost(row)]))
            XCTAssertEqual(store.selection?.displayState, .stale, reason)
            XCTAssertTrue(store.attentionQueue.isEmpty, reason)
        }
        try execute("INSERT INTO thread_turns VALUES('original', 'other', 40, 'completed', 1797836400, 1797836400)", at: history)
        await checkUnknown("Two turns began in the same second")
        try execute("UPDATE thread_turns SET started_at=1797836430, rollout_ordinal=60, status='inProgress' WHERE turn_id='other'", at: history)
        await checkUnknown("A newer running turn must not be skipped")
        try execute("DELETE FROM thread_turns WHERE turn_id='other'; UPDATE thread_turns SET completed_at=NULL", at: history)
        await checkUnknown("No completion time")
        try execute("UPDATE thread_turns SET completed_at=1797836420", at: history)
        try execute("UPDATE threads SET history_mode='legacy'", at: index)
        await checkUnknown("Legacy index")
        try execute("UPDATE threads SET history_mode='paginated', id='fork'", at: index)
        await checkUnknown("History without matching thread")
        try execute("ALTER TABLE threads DROP COLUMN history_mode", at: index)
        await checkUnknown("Unsupported schema")
    }

    func testOnlyUniquelyIdentifiableLostCodexRootIsQueriedEvenAfterFailedLookupAndReplay() async {
        let reader = Reader { _ in throw CocoaError(.fileReadNoPermission) }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
        var generic = working("generic")
        generic.instances[0].blindSpots = []
        var retry = working("retry")
        retry.instances[0].reason = "retrying"
        var degraded = working("degraded")
        degraded.instances[0].blindSpots.append("turn_boundary")
        var instant = working("scan-time")
        instant.instances[0].lastSeenAt = start
        var complete = SessionMonitorTestSupport.aggregate(id: "codex:done", harness: .codex, state: .finished,
                                             cwd: "/tmp/project", title: "Done", updatedAt: finish)
        complete.instances[0].metadata.completionRead = true
        var child = working("child")
        child.instances[0].parentInstanceId = "codex:original"
        let claude = SessionMonitorTestSupport.aggregate(id: "claude:other", harness: .claude, state: .working,
                                           cwd: "/tmp/project", title: "Other")
        let rows = [working(), generic, retry, degraded, instant, complete, child, claude]
        let live = MonitorSnapshot(capturedAt: finish, sessions: rows)
        let disconnected = MonitorSnapshot(capturedAt: loss, sessions: rows.map(lost))
        await store.ingestSnapshotAsync(live)
        XCTAssertEqual(reader.queriedThreads, [])
        for _ in 0..<2 {
            await store.ingestSnapshotAsync(live)
            await store.ingestSnapshotAsync(disconnected)
            await store.ingestSnapshotAsync(disconnected)
        }
        XCTAssertEqual(reader.queriedThreads, ["original"])
        XCTAssertEqual(store.sessions.first { $0.id == "codex:done" }?.displayState, .finished)
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }

    func testReadOnlyResultAlreadyExpiredWhenMissingThreadIsVerifiedCannotCreateACard() async {
        let reader = Reader { thread in
            .init(threadID: thread, turnID: "turn", status: "failed", startedAt: 1797836400, completedAt: 1797836420)
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
        let clock = SessionMonitorReminderClock()
        store.reminderClock = clock
        let row = working()
        store.ingestSnapshot(.init(capturedAt: row.instances[0].lastSeenAt, sessions: [row]))
        clock.now.addTimeInterval(86_420)
        await store.ingestSnapshotAsync(.init(capturedAt: clock.now.ISO8601Format(), sessions: []))
        XCTAssertEqual(reader.queriedThreads, ["original"])
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertEqual(store.errorCount, 0)
    }

    func testDirectRemovalChecksTheMissingRootOnceAndKeepsConfirmedResultSeparateFromLiveInstances() async throws {
        let reader = Reader { thread in
            .init(threadID: thread, turnID: "turn", status: "completed", startedAt: 1797836400, completedAt: 1797836420)
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
        let clock = SessionMonitorReminderClock()
        clock.now.addTimeInterval(30)
        store.reminderClock = clock
        let row = working()
        let empty = MonitorSnapshot(capturedAt: loss, sessions: [])
        store.ingestSnapshot(.init(capturedAt: row.instances[0].lastSeenAt, sessions: [row]))
        await store.ingestSnapshotAsync(empty)
        XCTAssertEqual(reader.queriedThreads, ["original"])
        let recovered = try XCTUnwrap(store.attentionQueue.first)
        XCTAssertEqual(recovered.id, row.sessionId)
        XCTAssertEqual(recovered.stateSince, finish)
        XCTAssertEqual(recovered.displayState, .finished)
        XCTAssertFalse(recovered.isAlive)
        XCTAssertFalse(recovered.isMonitoringAvailable)
        XCTAssertTrue(recovered.instances.isEmpty)
        XCTAssertEqual(store.runningCount, 0)
        await store.ingestSnapshotAsync(empty)
        XCTAssertEqual(store.attentionQueue.map(\.stateSince), [finish])
        store.acknowledgeSession(recovered.id)
        XCTAssertTrue(store.sessions.isEmpty)
        await store.ingestSnapshotAsync(empty)
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertEqual(reader.queriedThreads, ["original"])
    }

    func testLateReplyCannotResurrectReplacedTurnEvenIfItsSuccessorHasAlsoDisappeared() async throws {
        for change in ["newTurn", "fork", "confirmed", "acknowledged", "duplicate"] {
            let gate = AsyncStream<Void>.makeStream()
            let reader = Reader { thread in
                for await _ in gate.stream { break }
                return .init(threadID: thread, turnID: "t", status: "completed", startedAt: 1797836400, completedAt: 1797836420)
            }
            let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
            let row = working()
            let missing = MonitorSnapshot(capturedAt: loss, sessions: [lost(row)])
            store.ingestSnapshot(.init(capturedAt: row.instances[0].lastSeenAt, sessions: [row]))
            let query = Task { await store.ingestSnapshotAsync(missing) }
            await SessionMonitorTestSupport.waitUntil { reader.queriedThreads == ["original"] }
            XCTAssertEqual(reader.queriedThreads, ["original"], change)
            store.ingestSnapshot(missing)
            switch change {
            case "newTurn", "fork":
                var next = row
                next.instances[0].stateSince = "2026-12-21T07:00:40.000Z"
                if change == "fork" { next.instances[0].forkedFrom = "codex:source" }
                store.ingestSnapshot(.init(capturedAt: next.instances[0].stateSince, sessions: [next]))
                if change == "newTurn" { store.ingestSnapshot(.init(capturedAt: loss, sessions: [])) }
            case "confirmed", "acknowledged":
                let done = SessionMonitorTestSupport.aggregate(id: row.sessionId, harness: .codex, state: .finished,
                                                 cwd: "/tmp/project", title: "Task", updatedAt: loss, turnGeneration: 0)
                store.ingestSnapshot(.init(capturedAt: loss, sessions: [done]))
                if change == "acknowledged" {
                    store.acknowledgeSession(row.sessionId)
                    store.ingestSnapshot(.init(capturedAt: loss, sessions: []))
                }
            default: break
            }
            gate.continuation.finish()
            await query.value
            switch change {
            case "duplicate": XCTAssertEqual(store.attentionQueue.first?.stateSince, finish)
            case "confirmed": XCTAssertEqual(store.attentionQueue.first?.stateSince, loss)
            case "fork": XCTAssertEqual(store.selection?.displayState, .working)
            default: XCTAssertTrue(store.sessions.isEmpty, change)
            }
            XCTAssertEqual(reader.queriedThreads, ["original"], change)
        }
    }

    func testDisconnectedStreamConfirmsResultWithoutRestoringMonitoringOrSendingCommands() async throws {
        struct Stream: AgentMonitorStreaming {
            let channel = AsyncStream<AgentMonitorStreamEvent>.makeStream()
            func events() -> AsyncStream<AgentMonitorStreamEvent> { channel.stream }
            func stop() { channel.continuation.finish() }
            func stopSynchronously(timeoutMilliseconds: Int) { stop() }
        }
        let stream = Stream()
        let row = working()
        let reader = Reader(hosts: .init(hostsBySessionID: [row.sessionId: .t3(.init(threadId: "visible"))])) { thread in
            .init(threadID: thread, turnID: "turn", status: "completed", startedAt: 1797836400, completedAt: 1797836420)
        }
        let router = SessionMonitorSilentHostRouter()
        let store = DeckStore(monitor: stream, t3Host: .noop(availability: .available()),
                              persistence: InMemoryPreferenceStore(), defaultProject: nil,
                              hostResolver: reader, hostRouter: router)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        stream.channel.continuation.yield(.snapshot(.init(capturedAt: finish, sessions: [row])))
        await SessionMonitorTestSupport.waitUntil { store.canUseQuickCommandsOnSelection }
        XCTAssertTrue(store.canUseQuickCommandsOnSelection)
        stream.channel.continuation.yield(.disconnected(reason: "offline"))
        await SessionMonitorTestSupport.waitUntil { store.finishedCount == 1 }
        XCTAssertEqual(reader.queriedThreads, ["original"])
        XCTAssertEqual(store.attentionQueue.first?.stateSince, finish)
        XCTAssertEqual(store.selection?.state, .working)
        XCTAssertFalse(store.canUseQuickCommandsOnSelection)
        store.input(.command(0))
        XCTAssertNil(store.intent)
        XCTAssertTrue(router.jumpedSessionIDs.isEmpty)
        XCTAssertTrue(router.jumpedT3ThreadIDs.isEmpty)
        XCTAssertTrue(router.openedWorkspaces.isEmpty)
    }

    func testExitAndLossKeepTheCorrectForkAndPendingQuestionAboveConfirmedResults() async {
        let fork = working("fork")
        let original = working()
        let hosts = ResolvedSnapshotHosts(
            hostsBySessionID: [
                original.sessionId: .t3(.init(threadId: "owner", environmentId: "env")),
                fork.sessionId: .t3(.init(threadId: "branch", forkedFromThreadId: "owner", environmentId: "env"))
            ],
            persistentHostSessionIDs: [original.sessionId, fork.sessionId],
            pendingQuestionsBySessionID: [original.sessionId: [.init(blockerId: "q1", kind: "user_question")]]
        )
        let reader = Reader(hosts: hosts) { thread in
            .init(threadID: thread, turnID: "t", status: "completed", startedAt: 1797836400, completedAt: 1797836420)
        }
        var exited = lost(fork)
        exited.aggregatedState = .finished
        exited.rootState = .finished
        exited.rootReason = "exited"
        exited.instances[0].lifecycle = .ended
        exited.instances[0].primaryState = .finished
        exited.instances[0].reason = "exited"
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
        var transitions: [String] = []
        store.didTransition = { transitions.append($0.id) }
        store.ingestSnapshot(.init(capturedAt: finish, sessions: [original, fork]))
        let missing = MonitorSnapshot(capturedAt: loss, sessions: [lost(original), exited])
        for _ in 0..<2 { await store.ingestSnapshotAsync(missing) }
        XCTAssertEqual(reader.queriedThreads.sorted(), ["fork", "original"])
        XCTAssertEqual(store.pendingCount, 1)
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.attentionQueue.map(\.displayState), [.waitingInput, .finished])
        XCTAssertEqual(store.attentionQueue.map(\.stateSince), [finish, finish])
        XCTAssertEqual(store.attentionQueue.map(\.host.t3ThreadId), ["owner", "branch"])
        XCTAssertTrue(transitions.isEmpty)
        store.acknowledgeSession("t3:branch")
        store.ingestSnapshot(missing)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:owner"])
        XCTAssertEqual(store.pendingCount, 1)
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertTrue(transitions.isEmpty)
    }

    func testIndependentMissingThreadsRecoverTogetherWithoutReplayingAcknowledgedResult() async {
        let reader = Reader { thread in
            .init(threadID: thread, turnID: "turn", status: "completed", startedAt: 1797836400, completedAt: 1797836420)
        }
        let prior = SessionStateWatermark(state: .finished, stateSince: finish, turnGeneration: 0, rootInstanceId: "codex:read")
        let saved = InMemorySessionReadStateStore(initial: ["codex:read": prior])
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil,
                              hostResolver: reader, readStateStore: saved)
        let clock = SessionMonitorReminderClock()
        clock.now.addTimeInterval(30)
        store.reminderClock = clock
        let rows = ["first", "second", "read"].map(working)
        let empty = MonitorSnapshot(capturedAt: loss, sessions: [])
        store.ingestSnapshot(.init(capturedAt: finish, sessions: rows))
        await store.ingestSnapshotAsync(empty)
        XCTAssertEqual(store.attentionQueue.map(\.id).sorted(), ["codex:first", "codex:second"])
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertEqual(store.finishedCount, 2)
        store.flushPersistence()
        XCTAssertEqual(saved.watermarks, ["codex:read": prior])

        let unsupported = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
        unsupported.ingestSnapshot(.init(capturedAt: finish, sessions: rows))
        await unsupported.ingestSnapshotAsync(.init(capturedAt: loss, sessions: rows.map(lost)))
        XCTAssertEqual(unsupported.sessions.map(\.displayState), [.stale, .stale, .stale])
        XCTAssertTrue(unsupported.attentionQueue.isEmpty)
    }

    func testFilteredTerminalExitMayRecoverButChangedProcessAndExplicitResultsCannot() async {
        let reader = Reader { thread in
            .init(threadID: thread, turnID: "turn", status: "completed", startedAt: 1797836400, completedAt: 1797836420)
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
        let clock = SessionMonitorReminderClock()
        clock.now.addTimeInterval(30)
        store.reminderClock = clock
        let live = ["exit", "replaced", "cancelled", "wrongGeneration", "differentFork"].map { id in
            var row = working(id)
            row.instances[0].process = .init(pid: 123, startedAt: "2026-12-21T06:59:00Z")
            return row
        }
        let ended = live.map { row in
            var end = SessionMonitorTestSupport.aggregate(id: row.sessionId, harness: .codex, state: .finished, lifecycle: .ended,
                                            reason: row.nativeSessionID == "cancelled" ? "cancelled" : "exited",
                                            cwd: "/tmp/project", title: "Task", updatedAt: loss,
                                            turnGeneration: row.nativeSessionID == "wrongGeneration" ? 1 : 0)
            end.instances[0].process = row.instances[0].process
            if row.nativeSessionID == "replaced" { end.instances[0].process?.pid = 999 }
            if row.nativeSessionID == "differentFork" { end.instances[0].forkedFrom = "codex:source" }
            return end
        }
        store.ingestSnapshot(.init(capturedAt: finish, sessions: live))
        await store.ingestSnapshotAsync(.init(capturedAt: loss, sessions: ended))
        XCTAssertEqual(reader.queriedThreads, ["exit"])
        XCTAssertEqual(store.attentionQueue.map(\.id), ["codex:exit"])
        XCTAssertEqual(store.sessions.first?.stateSince, finish)
    }

    func testRecoveredFailureUsesOriginalErrorTimeAndSurvivesReadAndRepeatedLoss() async {
        let row = working()
        let hosts = ResolvedSnapshotHosts(lastVisitedAtBySessionID: [row.sessionId: Date(timeIntervalSince1970: 1797836429)])
        let reader = Reader(hosts: hosts) { thread in
            .init(threadID: thread, turnID: "t", status: "failed", startedAt: 1797836400, completedAt: 1797836420)
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
        var alerts: [DeckState] = []
        store.didTransition = { alerts.append($0.displayState) }
        store.ingestSnapshot(.init(capturedAt: finish, sessions: [row]))
        let missing = MonitorSnapshot(capturedAt: loss, sessions: [lost(row)])
        await store.ingestSnapshotAsync(missing)
        store.ingestSnapshot(missing)
        XCTAssertEqual(store.attentionQueue.map(\.id), [row.sessionId])
        XCTAssertEqual(store.selection?.state, .stale)
        XCTAssertEqual(store.selection?.displayState, .error)
        XCTAssertEqual(store.selection?.stateSince, finish)
        XCTAssertEqual(store.errorCount, 1)
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertEqual(store.surfaceSnapshot.macroState, .error)
        store.acknowledgeSession(row.sessionId)
        store.ingestSnapshot(missing)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(store.errorCount, 0)
        XCTAssertEqual(store.selection?.displayState, .error)
        XCTAssertEqual(alerts, [.error])
        XCTAssertEqual(reader.queriedThreads, ["original"])
    }

    func testReadRecoveredFailureOnlySuppressesTheSameTurnOnTheSameHostBranch() async {
        let row = working()
        let reads = InMemorySessionReadStateStore()
        let branch = DeckHost.t3(.init(threadId: "fork", forkedFromThreadId: "parent", environmentId: "env"))
        func recover(_ host: DeckHost) async -> DeckStore {
            let reader = Reader(hosts: .init(hostsBySessionID: [row.sessionId: host])) { thread in
                .init(threadID: thread, turnID: "t", status: "failed", startedAt: 1797836400, completedAt: 1797836420)
            }
            let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil,
                                  hostResolver: reader, readStateStore: reads)
            store.ingestSnapshot(.init(capturedAt: finish, sessions: [row]))
            await store.ingestSnapshotAsync(.init(capturedAt: loss, sessions: [lost(row)]))
            return store
        }

        let original = await recover(branch)
        XCTAssertEqual(original.attentionQueue.map(\.id), ["t3:fork"])
        original.acknowledgeSession("t3:fork")
        original.flushPersistence()

        let failure = SessionMonitorTestSupport.aggregate(id: row.sessionId, harness: .codex, state: .error, reason: "runtime_error",
                                            cwd: "/tmp/project", title: "Task", updatedAt: finish, turnGeneration: 0)
        for (host, expected) in [
            (branch, 0),
            (.t3(.init(threadId: "fork", forkedFromThreadId: "other", environmentId: "env")), 1),
            (.t3(.init(threadId: "fork", forkedFromThreadId: "parent", environmentId: "other")), 1),
            (.codexDesktop(nativeSessionId: "original", workspacePath: nil), 1)
        ] {
            let restored = await recover(host)
            XCTAssertEqual(restored.selection?.displayState, .error)
            XCTAssertEqual(restored.errorCount, expected, "\(host)")
            restored.ingestSnapshot(.init(capturedAt: loss, sessions: [failure]))
            XCTAssertEqual(restored.errorCount, expected, "\(host)")
        }
    }

    func testExplicitInterruptedTurnIsCancelledWithoutAttentionOrCompletionNotification() async {
        let reader = Reader { thread in
            .init(threadID: thread, turnID: "t", status: "interrupted", startedAt: 1797836400, completedAt: 1797836420)
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
        let row = working()
        var alerts: [DeckState] = []
        store.didTransition = { alerts.append($0.displayState) }
        store.ingestSnapshot(.init(capturedAt: finish, sessions: [row]))
        let missing = MonitorSnapshot(capturedAt: loss, sessions: [lost(row)])
        await store.ingestSnapshotAsync(missing)
        store.ingestSnapshot(missing)
        XCTAssertEqual(store.selection?.displayStateTitle, "已取消")
        XCTAssertEqual(store.selection?.stateSince, finish)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertNotEqual(store.surfaceSnapshot.macroState, .finished)
        XCTAssertTrue(alerts.isEmpty)
    }

    func testMissingOwnersVerifiedInterruptionSurvivesRestartWithoutCreatingAReminder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferences = PreferenceStore(url: directory.appendingPathComponent("preferences.json"))
        let reader = Reader { thread in
            .init(threadID: thread, turnID: "t", status: "interrupted", startedAt: 1797836400, completedAt: 1797836420)
        }
        let store = DeckStore(persistence: preferences, defaultProject: nil, hostResolver: reader)
        let row = working()
        store.ingestSnapshot(.init(capturedAt: finish, sessions: [row]))
        await store.ingestSnapshotAsync(.init(capturedAt: loss, sessions: []))
        store.flushPersistence()
        XCTAssertTrue(store.sessions.isEmpty)
        let local = FileSessionReadStateStore(preferencesURL: preferences.url)
        let now = try XCTUnwrap(DeckSession.parseISO8601(loss))
        XCTAssertEqual(Set(local.loadRecords().keys), [row.sessionId])
        XCTAssertNil(local.loadRecords()[row.sessionId]?.pendingResult(at: now))
        let restarted = DeckStore(persistence: preferences, defaultProject: nil)
        let earlier = SessionMonitorTestSupport.aggregate(id: row.sessionId, harness: .codex, state: .finished,
                                            cwd: "/tmp/project", title: "Task", updatedAt: "2026-12-21T06:59:00Z")
        restarted.ingestSnapshot(.init(capturedAt: loss, sessions: [earlier]))
        XCTAssertTrue(restarted.attentionQueue.isEmpty)
        restarted.flushPersistence()
    }

    func testHiddenCancellationInvalidatesAnOutstandingReplyEvenWhenBoardStaysEmpty() async {
        let gate = AsyncStream<Void>.makeStream()
        let reader = Reader { thread in
            for await _ in gate.stream { break }
            return .init(threadID: thread, turnID: "t", status: "completed", startedAt: 1797836400, completedAt: 1797836420)
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
        let row = working()
        store.ingestSnapshot(.init(capturedAt: finish, sessions: [row]))
        let empty = MonitorSnapshot(capturedAt: loss, sessions: [])
        let query = Task { await store.ingestSnapshotAsync(empty) }
        await SessionMonitorTestSupport.waitUntil { reader.queriedThreads == ["original"] }
        XCTAssertEqual(reader.queriedThreads, ["original"])
        let cancelled = SessionMonitorTestSupport.aggregate(id: row.sessionId, harness: .codex, state: .finished,
                                               lifecycle: .ended, reason: "cancelled", cwd: "/tmp/project",
                                               title: "Task", updatedAt: loss, turnGeneration: 0)
        store.ingestSnapshot(.init(capturedAt: loss, sessions: [cancelled]))
        XCTAssertTrue(store.sessions.isEmpty)
        store.ingestSnapshot(empty)
        gate.continuation.finish()
        await query.value
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }

    func testLookupNeverUsesAnotherDesktopThreadOrAnUnresolvedT3Branch() async {
        let t3 = working("t3")
        let desktop = working("desktop")
        let reader = Reader(
            hosts: .init(hostsBySessionID: [
                t3.sessionId: .t3(.init(threadId: "visible", environmentId: "env")),
                desktop.sessionId: .codexDesktop(nativeSessionId: "other", workspacePath: nil)
            ]),
            lostHosts: .init(hostsBySessionID: [
                t3.sessionId: .t3(.init(environmentId: "env")),
                desktop.sessionId: .codexDesktop(nativeSessionId: "desktop", workspacePath: nil)
            ])
        ) { thread in
            .init(threadID: thread, turnID: "t", status: "completed", startedAt: 1797836400, completedAt: 1797836420)
        }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: reader)
        store.ingestSnapshot(.init(capturedAt: finish, sessions: [t3, desktop]))
        await store.ingestSnapshotAsync(.init(capturedAt: loss, sessions: [lost(t3), lost(desktop)]))
        XCTAssertEqual(reader.queriedThreads, [])
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }

    func testAnExitWithAnOldReadFlagCannotAcknowledgeTheNewlyVerifiedCompletion() async {
        let row = working()
        let hosts = ResolvedSnapshotHosts(
            hostsBySessionID: [row.sessionId: .codexDesktop(nativeSessionId: "original", workspacePath: nil)],
            persistentHostSessionIDs: [row.sessionId]
        )
        let reader = Reader(hosts: hosts) { thread in
            .init(threadID: thread, turnID: "t", status: "completed", startedAt: 1797836400, completedAt: 1797836420)
        }
        let reads = InMemorySessionReadStateStore()
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil,
                              hostResolver: reader, readStateStore: reads)
        store.ingestSnapshot(.init(capturedAt: finish, sessions: [row]))
        var exit = SessionMonitorTestSupport.aggregate(id: row.sessionId, harness: .codex, state: .finished,
                                         lifecycle: .ended, reason: "exited", cwd: "/tmp/project",
                                         title: "Task", updatedAt: loss, turnGeneration: 0)
        exit.instances[0].metadata.completionRead = true
        let snapshot = MonitorSnapshot(capturedAt: loss, sessions: [exit])
        await store.ingestSnapshotAsync(snapshot)
        store.ingestSnapshot(snapshot)
        store.flushPersistence()
        XCTAssertEqual(store.attentionQueue.map(\.stateSince), [finish])
        XCTAssertTrue(reads.watermarks.isEmpty)
    }
}

extension CodexTurnRecoveryIntegrationTests {
    func testRecoveredIndependentCompletionKeepsWatchingCodexWhenFirstEmptyScanHadNoResult() async throws {
        let home = try codexHome()
        let clock = SessionMonitorReminderClock()
        let store = DeckStore(t3Host: .unavailable(), persistence: InMemoryPreferenceStore(),
                              defaultProject: nil, hostResolver: HostResolver(codexOriginatorReader: .init(codexHome: home)))
        store.reminderClock = clock
        store.hostVisitPollBaseInterval = .milliseconds(25)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        let row = working()
        await store.ingestSnapshotAsync(.init(capturedAt: row.instances[0].lastSeenAt, sessions: [row]))
        clock.now.addTimeInterval(30)
        await store.ingestSnapshotAsync(.init(capturedAt: loss, sessions: []))
        XCTAssertEqual(store.attentionQueue.map(\.id), [row.sessionId])
        try execute("""
            CREATE TABLE thread_read_receipts (
              thread_id TEXT PRIMARY KEY, first_unread_turn TEXT, revision TEXT NOT NULL, last_published_turn TEXT);
            INSERT INTO thread_read_receipts VALUES ('original',NULL,'r','turn-7');
            """, at: home.appendingPathComponent("state_5.sqlite"))
        await SessionMonitorTestSupport.waitUntil { store.sessions.isEmpty }
        XCTAssertTrue(store.sessions.isEmpty)
    }
}
