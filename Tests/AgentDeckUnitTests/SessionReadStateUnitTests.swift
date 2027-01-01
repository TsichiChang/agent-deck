import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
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
final class SessionReadStateUnitTests: XCTestCase {
    private let finishedAt = "2026-12-21T07:00:00.000Z"

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func session(_ id: String, _ harness: DeckHarness, state: DeckState = .finished) -> MonitorSessionAggregate {
        SessionMonitorTestSupport.aggregate(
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
        in root: URL, withT3: Bool = false, now: Date? = nil, clock reminderClock: SessionMonitorReminderClock? = nil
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



    // MARK: - Codex Desktop Read-State Synchronization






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



}

// MARK: - Independent reminders with empty monitor snapshots

extension SessionReadStateUnitTests {

    private func t3Fixture(_ root: URL) throws -> String {
        let path = root.appendingPathComponent("statev2.sqlite").path
        try "home".write(to: root.appendingPathComponent("environment-id"), atomically: true, encoding: .utf8)
        try SessionMonitorTestSupport.createT3StateV2Fixture(at: path)
        return path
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









}

extension SessionReadStateUnitTests {








    private func verifyLateRunBinding(state: DeckState, handled: Bool) throws {
        let root = try fixture()
        let path = try t3Fixture(root)
        let clock = SessionMonitorReminderClock()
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



    private func verifyRecoveredCodexTurn(archived: Bool) async throws {
        let root = try fixture()
        let paths = try codexHistoryFixture(root)
        let clock = SessionMonitorReminderClock()
        clock.now.addTimeInterval(120)
        let store = hostReadStore(in: root, clock: clock)
        var alerts: [String] = []
        store.didTransition = { alerts.append($0.id) }
        var work = SessionMonitorTestSupport.aggregate(id: "codex:original", harness: .codex, state: .working,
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
        await SessionMonitorTestSupport.waitUntil { store.selection?.displayState == .stale }
        XCTAssertEqual(store.selection?.displayState, .stale)
        XCTAssertEqual(store.finishedCount, 0)
    }

}
