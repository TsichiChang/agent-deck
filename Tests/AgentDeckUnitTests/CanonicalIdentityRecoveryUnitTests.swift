import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckUI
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
final class CanonicalIdentityRecoveryUnitTests: XCTestCase {
    private final class StubHostResolver: SessionHostResolving, @unchecked Sendable {
        private let lock = NSLock()
        private var resolved: ResolvedSnapshotHosts

        init(_ resolved: ResolvedSnapshotHosts = .init()) {
            self.resolved = resolved
        }

        func setResolved(_ next: ResolvedSnapshotHosts) {
            lock.withLock { resolved = next }
        }

        func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
            lock.withLock { resolved }
        }
    }

    private func makeSandbox(prefix: String = "agentdeck-spec55-review") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func createT3Fixture(at path: String, envRoot: URL, environmentId: String = "env-review") throws {
        try environmentId.write(
            to: envRoot.appendingPathComponent("environment-id"),
            atomically: true,
            encoding: .utf8
        )
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE projection_projects (
            project_id TEXT PRIMARY KEY,
            title TEXT,
            workspace_root TEXT NOT NULL,
            archived_at TEXT,
            deleted_at TEXT,
            updated_at TEXT
        );
        CREATE TABLE orchestration_v2_projection_threads (
            thread_id TEXT PRIMARY KEY,
            project_id TEXT,
            title TEXT,
            active_provider_thread_id TEXT,
            archived_at TEXT,
            deleted_at TEXT,
            updated_at TEXT,
            payload_json TEXT
        );
        CREATE TABLE orchestration_v2_projection_provider_threads (
            provider_thread_id TEXT PRIMARY KEY,
            thread_id TEXT NOT NULL,
            provider_session_id TEXT,
            driver TEXT,
            last_run_ordinal INTEGER,
            updated_at TEXT,
            payload_json TEXT
        );
        INSERT INTO projection_projects VALUES
            ('proj-main', 'AgentDeck', '/tmp/review-repo', NULL, NULL, '2026-12-30T12:00:00Z');
        INSERT INTO orchestration_v2_projection_threads VALUES
            ('t3-main', 'proj-main', 'Main Thread', 'pt-main-1', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":null,"relationshipToParent":null,"rootThreadId":"t3-main"}}'),
            ('thread:delegated-task:1', 'proj-main', 'Subtask 1', 'pt-sub-1', NULL, NULL, '2026-12-30T12:01:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"subagent","rootThreadId":"t3-main"},"worktreePath":"/tmp/wt-sub-1"}'),
            ('thread:delegated-task:2', 'proj-main', 'Subtask 2', 'pt-sub-2', NULL, NULL, '2026-12-30T12:02:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"subagent","rootThreadId":"t3-main"},"worktreePath":"/tmp/wt-sub-2"}');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('pt-main-0', 't3-main', 'cx-main-0', 'codex', 0, '2026-12-30T11:50:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-0"}}'),
            ('pt-main-1', 't3-main', 'cx-main-1', 'codex', 1, '2026-12-30T12:00:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-1"}}'),
            ('pt-main-2', 't3-main', 'cx-main-2', 'codex', 2, '2026-12-30T12:05:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-2"}}'),
            ('pt-sub-1', 'thread:delegated-task:1', 'cx-sub-1', 'codex', 1, '2026-12-30T12:01:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-sub-1"}}'),
            ('pt-sub-2', 'thread:delegated-task:2', 'agy-sub-2', 'antigravity', 1, '2026-12-30T12:02:00Z',
             '{"nativeThreadRef":{"driver":"antigravity","nativeId":"agy-sub-2"}}');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func makeT3Store(
        root: URL,
        clock: SessionMonitorReminderClock? = nil,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) -> (store: DeckStore, prefsStore: PreferenceStore, prefsURL: URL) {
        let prefsURL = root.appendingPathComponent("preferences.json")
        let prefsStore = PreferenceStore(url: prefsURL, writeMode: .synchronous)
        let t3Host = T3HostAdapter(
            userdataDirectoryPath: root.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let store = DeckStore(
            t3Host: t3Host,
            persistence: prefsStore,
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: t3Host, nowProvider: nowProvider)
        )
        if let clock {
            store.reminderClock = clock
        }
        return (store, prefsStore, prefsURL)
    }

    // MARK: - Fix 1: Deferred completion notification under active subagent (Spec (a) #1)


    // MARK: - Fix 2: Provider rotation to newer ended/stale provider + ownerQuestionSourceID preservation (Spec (c) #1)


    // MARK: - Fix 3: All 4 cross-environment same-threadId collision gaps (Spec (c) #2 & Standards #2)

    private func twoEnvOffBoardRecordsJSON(
        localKey: String = "t3:same",
        remoteKey: String = "codex:remote-1",
        localSince: String = "2026-12-30T12:00:00Z",
        remoteSince: String = "2026-12-30T12:01:00Z"
    ) -> Data {
        let json = """
        {
          "\(localKey)": {
            "result": {
              "watermark": {
                "state": "finished",
                "stateSince": "\(localSince)",
                "turnGeneration": 1,
                "rootInstanceId": "codex:local-1",
                "hostThreadId": "same",
                "owner": { "harness": "codex", "isFork": false },
                "errorHost": { "t3": { "environment": "env-local", "source": "same" } }
              }
            }
          },
          "\(remoteKey)": {
            "result": {
              "watermark": {
                "state": "finished",
                "stateSince": "\(remoteSince)",
                "turnGeneration": 1,
                "rootInstanceId": "codex:remote-1",
                "hostThreadId": "same",
                "owner": { "harness": "codex", "isFork": false },
                "errorHost": { "t3": { "environment": "env-remote", "source": "same" } }
              }
            }
          }
        }
        """
        return Data(json.utf8)
    }


    // MARK: - Fix 4: Acknowledging while T3 integration is OFF propagates to canonical t3:<threadId> record (Spec (c) #3)


    // MARK: - Fix 5: Active T3 legacy record retention pruning (Standards #1)


    // MARK: - Fix 6: Anchor exact-session.id precedence consistency across surfaces & QuickSwitcher (Spec (c) #4)


    // MARK: - Fix 8.1: Lost-turn recovery dual-key alignment when T3 correlation flips mid-lookup

    func testLostTurnRecoveryMatchesByDualKeyWithoutSynthesizingDuplicateCardWhenT3CorrelationFlips() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))
        let start = "2026-12-30T12:00:00Z"
        let finish = "2026-12-30T12:00:20Z"
        let loss = "2026-12-30T12:00:30Z"

        var working = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .working,
            reason: "unknown",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: start,
            turnGeneration: 0
        )
        working.instances[0].lastSeenAt = "2026-12-30T12:00:10Z"
        var lost = working
        lost.aggregatedState = .stale
        lost.rootState = .stale
        lost.rootReason = "process_lost"
        lost.updatedAt = loss
        lost.instances[0].primaryState = .stale
        lost.instances[0].reason = "process_lost"
        lost.instances[0].stateSince = loss

        let ownerHost = DeckHost.t3(T3ThreadIdentity(threadId: "t3-main", title: "Main Thread", environmentId: "env-review"))
        let t3Hosts = ResolvedSnapshotHosts(
            hostsBySessionID: ["codex:cx-main-1": ownerHost],
            persistentHostSessionIDs: ["codex:cx-main-1"]
        )

        // Direction A: RecoveredTurn built before T3 correlated (`codex:cx-main-1`), committed after T3 correlated (`t3:t3-main`)
        do {
            var engine = SessionStateEngine()
            _ = engine.ingest(snapshot: MonitorSnapshot(capturedAt: start, sessions: [working]), hosts: t3Hosts, now: now)
            _ = engine.ingest(snapshot: MonitorSnapshot(capturedAt: loss, sessions: [lost]), hosts: t3Hosts, now: now)
            XCTAssertEqual(engine.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(engine.sessions.first?.displayState, .stale)

            let recovered = SessionStateEngine.RecoveredTurn(
                sessionID: "codex:cx-main-1",
                harness: .codex,
                host: .statusOnly(kind: .unknownTerminal),
                hasPersistentHost: false,
                result: SessionStateWatermark(
                    state: .finished,
                    stateSince: finish,
                    turnGeneration: 0,
                    rootInstanceId: "codex:cx-main-1"
                )
            )
            _ = engine.recoverTurn(recovered, now: now)
            XCTAssertEqual(
                engine.sessions.map(\.id),
                ["t3:t3-main"],
                "RecoveredTurn matching non-proxy rootInstanceId must attach to existing t3:t3-main instead of synthesizing a duplicate card"
            )
            XCTAssertEqual(engine.sessions.first?.displayState, .finished)
            XCTAssertEqual(engine.finishedCount, 1)
        }

        // Direction B: RecoveredTurn built while T3 correlated (`t3:t3-main`), committed after T3 correlation dropped (`codex:cx-main-1`)
        do {
            var engine = SessionStateEngine()
            _ = engine.ingest(snapshot: MonitorSnapshot(capturedAt: start, sessions: [working]), hosts: .init(), now: now)
            _ = engine.ingest(snapshot: MonitorSnapshot(capturedAt: loss, sessions: [lost]), hosts: .init(), now: now)
            XCTAssertEqual(engine.sessions.map(\.id), ["codex:cx-main-1"])
            XCTAssertEqual(engine.sessions.first?.displayState, .stale)

            let recovered = SessionStateEngine.RecoveredTurn(
                sessionID: "t3:t3-main",
                harness: .codex,
                host: ownerHost,
                hasPersistentHost: true,
                result: SessionStateWatermark(
                    state: .finished,
                    stateSince: finish,
                    turnGeneration: 0,
                    rootInstanceId: "codex:cx-main-1",
                    hostThreadId: "t3-main"
                )
            )
            _ = engine.recoverTurn(recovered, now: now)
            XCTAssertEqual(
                engine.sessions.map(\.id),
                ["codex:cx-main-1"],
                "RecoveredTurn matching non-proxy rootInstanceId must attach to existing native session instead of synthesizing a duplicate t3:t3-main card"
            )
            XCTAssertEqual(engine.sessions.first?.displayState, .finished)
            XCTAssertEqual(engine.finishedCount, 1)
        }
    }

    // MARK: - Pass-2 Fix 1: Cross-environment reconcileHostUpdates Loop 1 & Loop 2 (Standards Hard #1)


    // MARK: - Pass-2 Fix 2: Superseded p1 reappearing after rotated p2 completes + proxy-intervening rotation (Spec (c) #1)


    // MARK: - Pass-2 Fix 3: Cold-scanned (turnGeneration == 0) completion acknowledged while T3 integration is OFF (Spec (c) #2)


    // MARK: - Pass-2 Fix 4: Deferred completion notification survives pending T3 host question until displayState == .finished (Spec (c) #3)


    // MARK: - Pass-2 Fix 5: RecoveredTurn.matches rejects owner proxies and mismatched rotated roots (Spec (c) #4)

    func testRecoveredTurnNeverMatchesOwnerProxyOrRotatedNewerRootSharingCanonicalSessionID() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))
        let start = "2026-12-30T12:00:00Z"
        let finish = "2026-12-30T12:00:20Z"
        let ownerHost = DeckHost.t3(T3ThreadIdentity(threadId: "t3-main", title: "Main Thread", environmentId: "env-review"))
        let subHost = DeckHost.t3(T3ThreadIdentity(
            threadId: "t3-main",
            sourceThreadId: "sub-1",
            isSubagentSource: true,
            title: "Main Thread",
            ownerDriver: "codex",
            environmentId: "env-review"
        ))
        let hosts = ResolvedSnapshotHosts(
            hostsBySessionID: [
                "codex:cx-main-1": ownerHost,
                "codex:cx-main-2": ownerHost,
                "codex:cx-sub-1": subHost
            ],
            persistentHostSessionIDs: ["codex:cx-main-1", "codex:cx-main-2"]
        )
        let recoveredOldRoot = SessionStateEngine.RecoveredTurn(
            sessionID: "t3:t3-main",
            harness: .codex,
            host: ownerHost,
            hasPersistentHost: true,
            result: SessionStateWatermark(
                state: .finished,
                stateSince: finish,
                turnGeneration: 0,
                rootInstanceId: "codex:cx-main-1",
                hostThreadId: "t3-main"
            )
        )

        // Subcase A: Temporary owner proxy active on "t3:t3-main" must NOT swallow lost parent's recovered turn;
        // once the subagent ends, the parent's recovered completion must surface as an ADR-0008 reminder!
        do {
            let p1Working = SessionMonitorTestSupport.aggregate(
                id: "codex:cx-main-1",
                harness: .codex,
                state: .working,
                reason: "unknown",
                cwd: "/tmp/review-repo",
                title: "Main Thread",
                updatedAt: start,
                turnGeneration: 0
            )
            let subWorking = SessionMonitorTestSupport.aggregate(
                id: "codex:cx-sub-1",
                harness: .codex,
                state: .working,
                reason: "thinking",
                cwd: "/tmp/wt-sub-1",
                title: "Subtask 1",
                updatedAt: "2026-12-30T12:00:10Z",
                turnGeneration: 1
            )
            var engine = SessionStateEngine()
            _ = engine.ingest(snapshot: MonitorSnapshot(capturedAt: start, sessions: [p1Working]), hosts: hosts, now: now)
            _ = engine.ingest(snapshot: MonitorSnapshot(capturedAt: "2026-12-30T12:00:30Z", sessions: [subWorking]), hosts: hosts, now: now)
            XCTAssertEqual(engine.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(engine.sessions.first?.displayState, .working)

            _ = engine.recoverTurn(recoveredOldRoot, now: now)
            let proxySession = try XCTUnwrap(engine.sessions.first)
            XCTAssertEqual(proxySession.displayState, .working, "Proxy remains working while subagent is active")
            XCTAssertFalse(
                recoveredOldRoot.matchesRecoveredSession(proxySession),
                "RecoveredTurn must never report matching a temporary owner proxy"
            )

            // Subagent exits -> parent's recovered turn must be preserved as ADR-0008 independent reminder!
            _ = engine.ingest(snapshot: MonitorSnapshot(capturedAt: "2026-12-30T12:01:00Z", sessions: []), hosts: hosts, now: now)
            XCTAssertEqual(engine.sessions.map(\.id), ["t3:t3-main"], "Recovered parent turn must survive proxy exit as ADR-0008 reminder")
            XCTAssertEqual(engine.sessions.first?.rootInstanceId, "codex:cx-main-1")
            XCTAssertEqual(engine.sessions.first?.displayState, .finished)
            XCTAssertEqual(engine.finishedCount, 1)
        }

        // Subcase B: Rotated newer root p2 (stale/unknown on "t3:t3-main") must NOT attach old lost root p1's recovered turn!
        do {
            let p2Stale = SessionMonitorTestSupport.aggregate(
                id: "codex:cx-main-2",
                harness: .codex,
                state: .stale,
                reason: "process_lost",
                cwd: "/tmp/review-repo",
                title: "Main Thread",
                updatedAt: "2026-12-30T12:05:00Z",
                turnGeneration: 0
            )
            var engine = SessionStateEngine()
            _ = engine.ingest(snapshot: MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [p2Stale]), hosts: hosts, now: now)
            XCTAssertEqual(engine.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(engine.sessions.first?.rootInstanceId, "codex:cx-main-2")
            XCTAssertEqual(engine.sessions.first?.displayState, .stale)

            _ = engine.recoverTurn(recoveredOldRoot, now: now)
            let p2Session = try XCTUnwrap(engine.sessions.first)
            XCTAssertEqual(p2Session.rootInstanceId, "codex:cx-main-2")
            XCTAssertEqual(
                p2Session.displayState,
                .stale,
                "Old lost root p1's recovered turn must NOT attach onto rotated newer root p2 sharing canonical ID t3:t3-main"
            )
            XCTAssertNil(p2Session.confirmedResult)
            XCTAssertEqual(engine.finishedCount, 0)
            XCTAssertFalse(recoveredOldRoot.matchesRecoveredSession(p2Session))
        }
    }

    // MARK: - Pass-2 Fix 6: Cross-environment colliding temporary-proxy error acknowledgement (Spec (c) #5)

}
