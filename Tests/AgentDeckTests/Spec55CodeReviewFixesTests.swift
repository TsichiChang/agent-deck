import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckUI
import Foundation
import SQLite3
import XCTest

@MainActor
final class Spec55CodeReviewFixesTests: XCTestCase {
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
        clock: TestReminderClock? = nil,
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

    func testDeferredCompletionNotificationFiresOnceWhenCoveringSubagentEndsAndNeverReFiresOrReplaysOnRestart() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))
        let root = try makeSandbox()
        try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)

        let clock = TestReminderClock()
        clock.now = now
        let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })

        var finishedAlerts: [String] = []
        store.didTransition = { session in
            if session.displayState == .finished {
                finishedAlerts.append(session.id)
            }
        }

        let parentWorking = TestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .working,
            reason: "thinking",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:00:00Z",
            turnGeneration: 1
        )
        let sub1Working = TestSupport.aggregate(
            id: "codex:cx-sub-1",
            harness: .codex,
            state: .working,
            reason: "thinking",
            cwd: "/tmp/wt-sub-1",
            title: "Subtask 1",
            updatedAt: "2026-12-30T12:01:00Z",
            turnGeneration: 1
        )
        let parentFinished = TestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:02:00Z",
            turnGeneration: 1
        )
        let sub2Working = TestSupport.aggregate(
            id: "agy:agy-sub-2",
            harness: .agy,
            state: .working,
            reason: "thinking",
            cwd: "/tmp/wt-sub-2",
            title: "Subtask 2",
            updatedAt: "2026-12-30T12:04:00Z",
            turnGeneration: 1
        )

        // 1. Live parent + active subagent working
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:01:00Z", sessions: [parentWorking, sub1Working]))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
        XCTAssertEqual(store.sessions.first?.displayState, .working)
        XCTAssertTrue(finishedAlerts.isEmpty)

        // 2. Parent completes while covered by active subagent -> still .working, NO notification yet,
        //    AND ADR-0008 persists the confirmed result on disk.
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:02:00Z", sessions: [parentFinished, sub1Working]))
        XCTAssertEqual(store.sessions.first?.displayState, .working)
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertTrue(finishedAlerts.isEmpty, "Must not notify while active subagent still covers parent")
        store.flushPersistence()
        let (offlineProbe, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
        offlineProbe.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:02:30Z", sessions: []))
        XCTAssertEqual(
            offlineProbe.sessions.map(\.id),
            ["t3:t3-main"],
            "ADR-0008 must preserve parent's confirmed completion even while covered by active subagent"
        )
        XCTAssertEqual(offlineProbe.sessions.first?.stateSince, "2026-12-30T12:02:00Z")
        XCTAssertEqual(offlineProbe.finishedCount, 1)

        // 3. Subagent 1 ends -> exposes parent's unacknowledged turn as .finished -> MUST notify ONCE!
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:03:00Z", sessions: [parentFinished]))
        XCTAssertEqual(store.sessions.first?.displayState, .finished)
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(finishedAlerts, ["t3:t3-main"], "Deferred completion notification must fire once when subagent ends")

        // 4. Another subagent subsequently appears and ends exposing the SAME turn -> MUST NOT re-fire!
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:04:00Z", sessions: [parentFinished, sub2Working]))
        XCTAssertEqual(store.sessions.first?.displayState, .working)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [parentFinished]))
        XCTAssertEqual(store.sessions.first?.displayState, .finished)
        XCTAssertEqual(finishedAlerts, ["t3:t3-main"], "Same turn must never re-fire after another subagent appears/ends")

        // 5. Cold app restart loading persisted result -> even if covered by subagent then uncovered, MUST NOT re-fire!
        store.flushPersistence()
        let (restarted, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
        var restartedAlerts: [String] = []
        restarted.didTransition = { session in
            if session.displayState == .finished {
                restartedAlerts.append(session.id)
            }
        }
        restarted.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:00Z", sessions: [parentFinished, sub2Working]))
        restarted.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:07:00Z", sessions: [parentFinished]))
        XCTAssertEqual(restarted.sessions.first?.displayState, .finished)
        XCTAssertEqual(restarted.finishedCount, 1)
        XCTAssertTrue(restartedAlerts.isEmpty, "Cold restart of already-persisted result must never re-fire completion notification")
    }

    // MARK: - Fix 2: Provider rotation to newer ended/stale provider + ownerQuestionSourceID preservation (Spec (c) #1)

    func testProviderRotationToStrictlyNewerEndedOrStaleProviderProjectsCleanlyWhileOlderReplayRetainsOwnerAndQuestions() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))
        let p1Working = TestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .working,
            reason: "thinking",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:00:00Z",
            turnGeneration: 1
        )
        let p1Error = TestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .error,
            reason: "runtime_error",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:00:00Z",
            turnGeneration: 1,
            errorMessage: "p1 failed"
        )
        let p2EndedFinished = TestSupport.aggregate(
            id: "codex:cx-main-2",
            harness: .codex,
            state: .finished,
            lifecycle: .ended,
            reason: "turn_completed",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:05:00Z",
            turnGeneration: 1
        )
        let p2EndedError = TestSupport.aggregate(
            id: "codex:cx-main-2",
            harness: .codex,
            state: .error,
            lifecycle: .ended,
            reason: "runtime_error",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:05:00Z",
            turnGeneration: 1,
            errorMessage: "p2 failed"
        )
        let p2Stale = TestSupport.aggregate(
            id: "codex:cx-main-2",
            harness: .codex,
            state: .stale,
            lifecycle: .alive,
            reason: "process_lost",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:05:00Z",
            turnGeneration: 1
        )
        let p0OlderEnded = TestSupport.aggregate(
            id: "codex:cx-main-0",
            harness: .codex,
            state: .stale,
            lifecycle: .ended,
            reason: "process_lost",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T11:50:00Z",
            turnGeneration: 1
        )

        // Subcase A: p1 (.working) rotates to strictly newer ended p2 (finished / turn_completed)
        do {
            let root = try makeSandbox(prefix: "spec55-rot-fin")
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [p1Working]))
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-1")

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [p2EndedFinished]))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-2", "Newer ended p2 must replace dead p1")
            XCTAssertEqual(store.sessions.first?.displayState, .finished)
            XCTAssertEqual(store.finishedCount, 1)

            // Verify ADR-0008 persisted p2's completion
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:00Z", sessions: []))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-2")
            XCTAssertEqual(store.finishedCount, 1)
        }

        // Subcase B: p1 (.working) rotates to strictly newer ended p2 (error) -> projects, notifies & persists
        do {
            let root = try makeSandbox(prefix: "spec55-rot-err")
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
            var errorAlerts: [String] = []
            store.didTransition = { if $0.displayState == .error { errorAlerts.append($0.id) } }

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [p1Working]))
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [p2EndedError]))
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-2")
            XCTAssertEqual(store.sessions.first?.displayState, .error)
            XCTAssertEqual(store.errorCount, 1)
            XCTAssertEqual(errorAlerts, ["t3:t3-main"])
        }

        // Subcase C: p1 (.error) rotates to strictly newer stale p2 -> projects p2 as .stale, NOT frozen on p1
        do {
            let root = try makeSandbox(prefix: "spec55-rot-stale")
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [p1Error]))
            XCTAssertEqual(store.errorCount, 1)
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [p2Stale]))
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-2")
            XCTAssertEqual(store.sessions.first?.displayState, .stale)
            XCTAssertEqual(store.errorCount, 0)
        }

        // Subcase D: Older stale/ended p0 replay MUST still be superseded by live p1 AND preserve p1's ownerQuestionSourceID!
        do {
            let ownerHost = DeckHost.t3(T3ThreadIdentity(threadId: "t3-main", environmentId: "env-review"))
            let question = MonitorPendingBlocker(
                blockerId: "t3:req-1",
                kind: "user_question",
                summary: "Need approval",
                requestedAt: "2026-12-30T12:00:30Z"
            )
            let hosts = ResolvedSnapshotHosts(
                hostsBySessionID: [
                    "codex:cx-main-1": ownerHost,
                    "codex:cx-main-0": ownerHost
                ],
                persistentHostSessionIDs: ["codex:cx-main-1", "codex:cx-main-0"],
                pendingQuestionsBySessionID: ["codex:cx-main-1": [question]]
            )
            let resolver = StubHostResolver(hosts)
            let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: resolver)

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:30Z", sessions: [p1Working]))
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-1")
            XCTAssertEqual(store.sessions.first?.pendingHostQuestions, [question])

            // Out-of-order replay containing only older dead p0 (11:50 < 12:00)
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:01:00Z", sessions: [p0OlderEnded]))
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-1", "Older dead p0 must not replace live p1")
            XCTAssertEqual(
                store.sessions.first?.pendingHostQuestions,
                [question],
                "Keeping previous p1 on superseded replay must retain p1.ownerQuestionSourceID so p1's async questions stay attached"
            )
            XCTAssertEqual(store.sessions.first?.displayState, .waitingInput)
        }
    }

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

    func testCrossEnvironmentSameThreadIDPreservesBothOffBoardRemindersAcknowledgementsProxiesAndHostUpdates() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))

        // Gap 1: Two simultaneous off-board reminders from distinct environments sharing threadId must NOT overwrite each other
        do {
            let root = try makeSandbox(prefix: "spec55-xenv-rem")
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            try twoEnvOffBoardRecordsJSON(localKey: "t3:same", remoteKey: "codex:remote-1").write(to: readStateURL)

            let clock = TestReminderClock()
            clock.now = now
            let store = DeckStore(
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: nil,
                hostResolver: StubHostResolver()
            )
            store.reminderClock = clock
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: []))

            XCTAssertEqual(store.sessions.count, 2, "Both environments' off-board reminders must surface without overwriting")
            XCTAssertEqual(store.finishedCount, 2)
            XCTAssertEqual(Set(store.sessions.compactMap(\.rootInstanceId)), ["codex:local-1", "codex:remote-1"])
            XCTAssertEqual(Set(store.sessions.compactMap(\.externalLink)), [
                "t3code://threads/env-local/same",
                "t3code://threads/env-remote/same"
            ])
        }

        // Gap 2: Acknowledging live env-remote displayed as t3:same must NOT overwrite env-local's records["t3:same"]
        // (especially an already-acknowledged env-local record, which would otherwise resurrect as unread!)
        do {
            let root = try makeSandbox(prefix: "spec55-xenv-ack")
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            let localAckedJSON = """
            {
              "t3:same": {
                "state": "finished",
                "stateSince": "2026-12-30T12:00:00Z",
                "turnGeneration": 1,
                "rootInstanceId": "codex:local-1",
                "hostThreadId": "same",
                "owner": { "harness": "codex", "isFork": false },
                "errorHost": { "t3": { "environment": "env-local", "source": "same" } },
                "result": {
                  "watermark": {
                    "state": "finished",
                    "stateSince": "2026-12-30T12:00:00Z",
                    "turnGeneration": 1,
                    "rootInstanceId": "codex:local-1",
                    "hostThreadId": "same",
                    "owner": { "harness": "codex", "isFork": false },
                    "errorHost": { "t3": { "environment": "env-local", "source": "same" } }
                  }
                }
              }
            }
            """
            try Data(localAckedJSON.utf8).write(to: readStateURL)

            let remoteHost = DeckHost.t3(T3ThreadIdentity(threadId: "same", environmentId: "env-remote"))
            let resolver = StubHostResolver(ResolvedSnapshotHosts(
                hostsBySessionID: ["codex:remote-1": remoteHost],
                persistentHostSessionIDs: ["codex:remote-1"]
            ))
            let clock = TestReminderClock()
            clock.now = now
            let store = DeckStore(
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: nil,
                hostResolver: resolver
            )
            store.reminderClock = clock

            let remoteDone = TestSupport.aggregate(
                id: "codex:remote-1",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/remote",
                title: "Remote Same",
                updatedAt: "2026-12-30T12:02:00Z",
                turnGeneration: 1
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:02:00Z", sessions: [remoteDone]))
            XCTAssertEqual(store.finishedCount, 1, "Only live env-remote should be pending; env-local was already acknowledged")

            let liveRemote = try XCTUnwrap(store.sessions.first { $0.rootInstanceId == "codex:remote-1" })
            XCTAssertEqual(liveRemote.id, "t3:same")
            store.acknowledgeSession(liveRemote.id)
            store.flushPersistence()

            // Now empty snapshot (cold restart): env-local MUST STILL stay acknowledged (not resurrected!) and env-remote stays acked!
            let restarted = DeckStore(
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: nil,
                hostResolver: StubHostResolver()
            )
            restarted.reminderClock = clock
            restarted.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:00Z", sessions: []))
            XCTAssertTrue(
                restarted.sessions.isEmpty,
                "Acknowledging env-remote must NOT overwrite env-local's records[\"t3:same\"] acknowledgement and resurrect env-local!"
            )
            XCTAssertEqual(restarted.finishedCount, 0)
        }

        // Gap 3: Two colliding-environment temporary proxies sharing threadId must BOTH appear deterministically
        do {
            let localSubHost = DeckHost.t3(T3ThreadIdentity(
                threadId: "same",
                sourceThreadId: "sub-local",
                isSubagentSource: true,
                title: "Local Same",
                ownerDriver: "codex",
                environmentId: "env-local"
            ))
            let remoteSubHost = DeckHost.t3(T3ThreadIdentity(
                threadId: "same",
                sourceThreadId: "sub-remote",
                isSubagentSource: true,
                title: "Remote Same",
                ownerDriver: "claude",
                environmentId: "env-remote"
            ))
            let resolver = StubHostResolver(ResolvedSnapshotHosts(
                hostsBySessionID: [
                    "codex:sub-local": localSubHost,
                    "agy:sub-remote": remoteSubHost
                ]
            ))
            let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: resolver)
            let localSub = TestSupport.aggregate(
                id: "codex:sub-local",
                harness: .codex,
                state: .working,
                reason: "thinking",
                cwd: "/tmp/local",
                title: "Sub Local",
                updatedAt: "2026-12-30T12:02:00Z"
            )
            let remoteSub = TestSupport.aggregate(
                id: "agy:sub-remote",
                harness: .agy,
                state: .waitingInput,
                reason: "approval",
                cwd: "/tmp/remote",
                title: "Sub Remote",
                updatedAt: "2026-12-30T12:03:00Z"
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:03:00Z", sessions: [localSub, remoteSub]))
            XCTAssertEqual(store.sessions.count, 2, "Both colliding-environment temporary proxies must surface")
            XCTAssertEqual(Set(store.sessions.compactMap(\.externalLink)), [
                "t3code://threads/env-local/same",
                "t3code://threads/env-remote/same"
            ])
            XCTAssertEqual(Set(store.sessions.map(\.id)).count, 2)
        }

        // Gap 4: Two off-board .observed(visit) updates for distinct environments sharing threadId
        // (neither yet under records["t3:same"]) must not collide in-flight or misbind evidence
        do {
            let root = try makeSandbox(prefix: "spec55-xenv-host")
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            try twoEnvOffBoardRecordsJSON(localKey: "codex:local-1", remoteKey: "codex:remote-1").write(to: readStateURL)

            let localLoaded = FileSessionReadStateStore(preferencesURL: prefsURL).loadRecords()
            let localEvent = try XCTUnwrap(localLoaded["codex:local-1"]?.pendingResult(at: now)?.watermark)
            let remoteEvent = try XCTUnwrap(localLoaded["codex:remote-1"]?.pendingResult(at: now)?.watermark)

            let localVisited = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:03:00Z"))
            let remotePreVisit = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T11:59:00Z"))
            let remoteCompleted = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:01:00Z"))
            var resolved = ResolvedSnapshotHosts()
            // env-local IS visited after completion (should be acknowledged),
            // env-remote is NOT visited after completion but binds run-remote-2 (must stay pending and keep its own run!)
            resolved.resultUpdates[localEvent] = .observed(.t3(
                nativeID: "local-1",
                run: .init(id: "run-local-1", ordinal: 1),
                visitedAt: localVisited,
                completedAt: try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:00:00Z"))
            ))
            resolved.resultUpdates[remoteEvent] = .observed(.t3(
                nativeID: "remote-1",
                run: .init(id: "run-remote-2", ordinal: 2),
                visitedAt: remotePreVisit,
                completedAt: remoteCompleted
            ))

            let clock = TestReminderClock()
            clock.now = now
            let store = DeckStore(
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: nil,
                hostResolver: StubHostResolver(resolved)
            )
            store.reminderClock = clock
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: []))

            XCTAssertEqual(store.sessions.count, 1, "Only env-remote should remain pending after env-local visit")
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:remote-1")
            XCTAssertEqual(store.sessions.first?.externalLink, "t3code://threads/env-remote/same")
            XCTAssertEqual(store.sessions.first?.boundT3Run, .init(id: "run-remote-2", ordinal: 2))

            // Verify persistence across cold restart too
            store.flushPersistence()
            let reloaded = FileSessionReadStateStore(preferencesURL: prefsURL).loadRecords()
            let remoteRecord = reloaded.values.first { $0.pendingResult(at: now)?.watermark.rootInstanceId == "codex:remote-1" }
            XCTAssertEqual(remoteRecord?.pendingResult(at: now)?.t3Run, .init(id: "run-remote-2", ordinal: 2))
            let localPending = reloaded.values.first { $0.pendingResult(at: now)?.watermark.rootInstanceId == "codex:local-1" }
            XCTAssertNil(localPending, "env-local must stay acknowledged after persistence")
        }
    }

    // MARK: - Fix 4: Acknowledging while T3 integration is OFF propagates to canonical t3:<threadId> record (Spec (c) #3)

    func testAcknowledgingWhileT3IntegrationIsOffPropagatesAcknowledgementToCanonicalT3Record() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))
        let root = try makeSandbox(prefix: "spec55-t3off-ack")
        try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)

        let clock = TestReminderClock()
        clock.now = now
        let (store, prefsStore, prefsURL) = makeT3Store(root: root, clock: clock, nowProvider: { now })

        let mainDone = TestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:00:00Z",
            turnGeneration: 1
        )

        // 1. T3 ON: session finishes -> saved under canonical records["t3:t3-main"]
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [mainDone]))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
        XCTAssertEqual(store.finishedCount, 1)

        // 2. Disable T3 integration -> degrades to native ID codex:cx-main-1
        store.edit(.t3IntegrationEnabled(false))
        XCTAssertEqual(store.sessions.map(\.id), ["codex:cx-main-1"])
        XCTAssertEqual(store.finishedCount, 1)

        // 3. Acknowledge while T3 integration is OFF
        store.acknowledgeSession("codex:cx-main-1")
        XCTAssertEqual(store.finishedCount, 0)
        store.flushPersistence()

        // 4. Verify canonical records["t3:t3-main"] is ALSO acknowledged on disk (cannot be picked up by host lookup or resurrect if native key is pruned!)
        let readStore = FileSessionReadStateStore(preferencesURL: prefsURL)
        var recordsOnDisk = readStore.loadRecords()
        XCTAssertNil(
            recordsOnDisk["t3:t3-main"]?.pendingResult(at: now),
            "Canonical t3:t3-main record must also be acknowledged when acknowledging native key with T3 OFF"
        )

        // Simulate native key eviction under 2048-entry pruning while keeping only t3:t3-main on disk, then re-enable T3 on restart
        recordsOnDisk.removeValue(forKey: "codex:cx-main-1")
        try readStore.saveRecords(recordsOnDisk)
        _ = try prefsStore.apply(.t3IntegrationEnabled(true), to: store.preferences)

        let (restarted, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
        restarted.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: []))
        XCTAssertTrue(
            restarted.sessions.isEmpty,
            "Canonical t3:t3-main must not resurrect after native key eviction and T3 re-enable"
        )
        XCTAssertEqual(restarted.finishedCount, 0)
    }

    // MARK: - Fix 5: Active T3 legacy record retention pruning (Standards #1)

    func testRetentionPruningProtectsActiveT3SessionsUnrewrittenLegacyReadRecords() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))
        let root = try makeSandbox(prefix: "spec55-prune-legacy")
        try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)

        let prefsURL = root.appendingPathComponent("preferences.json")
        let readStore = FileSessionReadStateStore(preferencesURL: prefsURL)

        // Seed 2048 newer inactive records + 1 older unrewritten legacy read record for active T3 session `t3:t3-main`
        var initialWatermarks: [String: SessionStateWatermark] = [:]
        initialWatermarks.reserveCapacity(SessionStateEngine.watermarkRetentionLimit + 1)
        initialWatermarks["codex:cx-main-1"] = SessionStateWatermark(
            state: .finished,
            stateSince: "2026-12-28T00:00:00Z",
            turnGeneration: 1
        )
        for idx in 0..<SessionStateEngine.watermarkRetentionLimit {
            initialWatermarks["codex:inactive-\(idx)"] = SessionStateWatermark(
                state: .finished,
                stateSince: "2026-12-29T12:00:00Z",
                turnGeneration: 1
            )
        }
        try readStore.save(initialWatermarks)

        let clock = TestReminderClock()
        clock.now = now
        let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })

        let mainDone = TestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-28T00:00:00Z",
            turnGeneration: 1
        )

        // First snapshot triggers retention pruning (2049 > 2048) while `t3:t3-main` is active
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [mainDone]))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
        XCTAssertEqual(store.finishedCount, 0)
        store.flushPersistence()

        // Second snapshot (and disk records) must STILL retain the legacy read record for active `t3:t3-main`
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:01:00Z", sessions: [mainDone]))
        XCTAssertEqual(
            store.finishedCount,
            0,
            "Active T3 session's unrewritten legacy read record must not be classified as inactive and evicted during 2048-entry pruning"
        )
        let persisted = readStore.load()
        XCTAssertNotNil(
            persisted["codex:cx-main-1"],
            "Legacy read record belonging to active T3 session must survive retention pruning"
        )
        XCTAssertEqual(persisted.count, SessionStateEngine.watermarkRetentionLimit)
    }

    // MARK: - Fix 6: Anchor exact-session.id precedence consistency across surfaces & QuickSwitcher (Spec (c) #4)

    func testAnchorExactSessionIDPrecedenceIsConsistentAcrossIndicatorsLabelsAnchorsMatchingAndQuickSwitcher() throws {
        let anchor = DeckAnchor(
            label: "Pin1",
            target: .session(sessionId: "codex:cx-shared", titleHint: "Shared"),
            indicatorKey: .numpad1
        )
        let ownerHost = DeckHost.t3(T3ThreadIdentity(threadId: "t3-main", title: "Main", environmentId: "env-1"))
        var resolved = ResolvedSnapshotHosts(
            hostsBySessionID: [
                "codex:cx-new": ownerHost,
                "codex:cx-shared": .statusOnly(kind: .unknownTerminal)
            ],
            persistentHostSessionIDs: ["codex:cx-new"]
        )
        resolved.associatedSessionIDsByOwnerKey["t3:t3-main"] = ["codex:cx-shared"]

        let root = try makeSandbox(prefix: "spec55-anchor-prec")
        let prefsURL = root.appendingPathComponent("preferences.json")
        var prefs = DeckPreferences(projects: [])
        prefs.anchors = [anchor]
        let prefsStore = PreferenceStore(url: prefsURL, writeMode: .synchronous)
        try prefsStore.saveSynchronously(prefs)

        let store = DeckStore(persistence: prefsStore, defaultProject: nil, hostResolver: StubHostResolver(resolved))
        let switcher = QuickSwitcherModel(store: store)

        // Case A: Stale exact-ID session MUST NOT mask active fallback session's indicator light, label, anchors(matching:), or QuickSwitcher badge
        let staleExactAgg = TestSupport.aggregate(
            id: "codex:cx-shared",
            harness: .codex,
            state: .stale,
            reason: "process_lost",
            cwd: "/tmp/a",
            title: "Stale Exact",
            updatedAt: "2026-12-30T12:00:00Z"
        )
        let activeFallbackAgg = TestSupport.aggregate(
            id: "codex:cx-new",
            harness: .codex,
            state: .working,
            reason: "thinking",
            cwd: "/tmp/b",
            title: "Active Fallback",
            updatedAt: "2026-12-30T12:01:00Z"
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:01:00Z", sessions: [staleExactAgg, activeFallbackAgg]))
        switcher.render(snapshot: store.surfaceSnapshot)

        let staleExact = try XCTUnwrap(store.sessions.first { $0.id == "codex:cx-shared" })
        let activeFallback = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-main" })
        XCTAssertEqual(store.primarySession(for: anchor)?.id, "t3:t3-main")
        XCTAssertEqual(store.matchingSessions(for: anchor).map(\.id), ["t3:t3-main"])
        XCTAssertEqual(
            store.surfaceSnapshot.keyIndicators[.numpad1],
            .state(.working),
            "Stale exact-ID session must not mask active fallback session's key indicator light"
        )
        XCTAssertEqual(store.surfaceSnapshot.anchorLabelsBySessionID["t3:t3-main"], ["Pin1"])
        XCTAssertNil(store.surfaceSnapshot.anchorLabelsBySessionID["codex:cx-shared"])
        XCTAssertEqual(store.anchors(matching: activeFallback).map(\.id), [anchor.id])
        XCTAssertTrue(store.anchors(matching: staleExact).isEmpty)
        XCTAssertEqual(switcher.results.first { $0.id == "t3:t3-main" }?.matchingAnchors.map(\.id), [anchor.id])
        XCTAssertEqual(switcher.results.first { $0.id == "codex:cx-shared" }?.matchingAnchors.map(\.id), [])

        // Case B: Active exact-ID session takes precedence over active fallback session across ALL surfaces
        let activeExactAgg = TestSupport.aggregate(
            id: "codex:cx-shared",
            harness: .codex,
            state: .working,
            reason: "thinking",
            cwd: "/tmp/a",
            title: "Active Exact",
            updatedAt: "2026-12-30T12:02:00Z"
        )
        let activeFallbackWaitingAgg = TestSupport.aggregate(
            id: "codex:cx-new",
            harness: .codex,
            state: .waitingInput,
            reason: "approval",
            cwd: "/tmp/b",
            title: "Active Fallback Waiting",
            updatedAt: "2026-12-30T12:03:00Z"
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:03:00Z", sessions: [activeExactAgg, activeFallbackWaitingAgg]))
        switcher.render(snapshot: store.surfaceSnapshot)

        let activeExact = try XCTUnwrap(store.sessions.first { $0.id == "codex:cx-shared" })
        let activeFallback2 = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-main" })
        XCTAssertEqual(store.primarySession(for: anchor)?.id, "codex:cx-shared")
        XCTAssertEqual(store.matchingSessions(for: anchor).map(\.id), ["codex:cx-shared"])
        XCTAssertEqual(store.surfaceSnapshot.keyIndicators[.numpad1], .state(.working))
        XCTAssertEqual(store.surfaceSnapshot.anchorLabelsBySessionID["codex:cx-shared"], ["Pin1"])
        XCTAssertNil(store.surfaceSnapshot.anchorLabelsBySessionID["t3:t3-main"])
        XCTAssertEqual(store.anchors(matching: activeExact).map(\.id), [anchor.id])
        XCTAssertTrue(
            store.anchors(matching: activeFallback2).isEmpty,
            "anchors(matching:) must honor exact-session.id precedence when an active exact-ID session exists"
        )
        XCTAssertEqual(switcher.results.first { $0.id == "codex:cx-shared" }?.matchingAnchors.map(\.id), [anchor.id])
        XCTAssertEqual(
            switcher.results.first { $0.id == "t3:t3-main" }?.matchingAnchors.map(\.id),
            [],
            "QuickSwitcherModel must honor exact-session.id precedence consistently with AnchorCoordinator"
        )
    }

    // MARK: - Fix 8.1: Lost-turn recovery dual-key alignment when T3 correlation flips mid-lookup

    func testLostTurnRecoveryMatchesByDualKeyWithoutSynthesizingDuplicateCardWhenT3CorrelationFlips() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))
        let start = "2026-12-30T12:00:00Z"
        let finish = "2026-12-30T12:00:20Z"
        let loss = "2026-12-30T12:00:30Z"

        var working = TestSupport.aggregate(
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
}
