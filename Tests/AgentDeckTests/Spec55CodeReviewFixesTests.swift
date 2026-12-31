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

    // MARK: - Pass-2 Fix 1: Cross-environment reconcileHostUpdates Loop 1 & Loop 2 (Standards Hard #1)

    func testCrossEnvironmentReconcileHostUpdatesPreservesLiveInFlightAckAndHostReadAndBlocksLoop2Migration() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))
        let envBCompleted = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:00:00Z"))
        let envACompleted = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:02:00Z"))
        let visitedAfterBoth = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:03:00Z"))
        let visitedBefore = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T11:59:00Z"))

        func singleEnvRecordJSON(key: String, rootID: String, env: String, since: String) -> Data {
            Data("""
            {
              "\(key)": {
                "result": {
                  "watermark": {
                    "state": "finished",
                    "stateSince": "\(since)",
                    "turnGeneration": 1,
                    "rootInstanceId": "\(rootID)",
                    "hostThreadId": "same",
                    "owner": { "harness": "codex", "isFork": false },
                    "errorHost": { "t3": { "environment": "\(env)", "source": "same" } }
                  }
                }
              }
            }
            """.utf8)
        }

        // Loop 1A: Off-board env-b stored at records["t3:same"] + live env-a on "t3:same" BOTH confirmed read in the same pass.
        // Loop 1 must NOT overwrite env-a's in-flight projection.acknowledgements["t3:same"] or hostReads["t3:same"].
        do {
            let root = try makeSandbox(prefix: "spec55-p2-loop1a")
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStore = FileSessionReadStateStore(preferencesURL: prefsURL)
            try singleEnvRecordJSON(key: "t3:same", rootID: "codex:b-1", env: "env-b", since: "2026-12-30T12:00:00Z")
                .write(to: readStore.url)
            let envBEvent = try XCTUnwrap(readStore.loadRecords()["t3:same"]?.pendingResult(at: now)?.watermark)

            let envAHost = DeckHost.t3(T3ThreadIdentity(threadId: "same", environmentId: "env-a"))
            var resolved = ResolvedSnapshotHosts(
                hostsBySessionID: ["codex:a-1": envAHost],
                persistentHostSessionIDs: ["codex:a-1"]
            )
            resolved.completionEvidenceBySessionID["codex:a-1"] = .t3(
                nativeID: "a-1",
                run: .init(id: "run-a-1", ordinal: 1),
                visitedAt: visitedAfterBoth,
                completedAt: envACompleted
            )
            resolved.resultUpdates[envBEvent] = .observed(.t3(
                nativeID: "b-1",
                run: .init(id: "run-b-1", ordinal: 1),
                visitedAt: visitedAfterBoth,
                completedAt: envBCompleted
            ))

            let clock = TestReminderClock()
            clock.now = now
            let store = DeckStore(
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: nil,
                hostResolver: StubHostResolver(resolved)
            )
            store.reminderClock = clock

            let envADone = TestSupport.aggregate(
                id: "codex:a-1",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/env-a",
                title: "Env A",
                updatedAt: "2026-12-30T12:02:00Z",
                turnGeneration: 1
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:04:00Z", sessions: [envADone]))
            XCTAssertEqual(store.finishedCount, 0, "Both env-a and env-b were confirmed read")
            XCTAssertEqual(store.sessions.first { $0.rootInstanceId == "codex:a-1" }?.boundT3Run, .init(id: "run-a-1", ordinal: 1))
            store.flushPersistence()

            // Cold restart with empty snapshot: NEITHER env-a NOR env-b may resurrect as unread!
            let restarted = DeckStore(
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: nil,
                hostResolver: StubHostResolver()
            )
            restarted.reminderClock = clock
            restarted.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: []))
            XCTAssertTrue(
                restarted.sessions.isEmpty,
                "env-a's in-flight acknowledgement must NOT be clobbered by off-board env-b's reconcileHostUpdates Loop 1 write"
            )
            let onDisk = readStore.loadRecords()
            XCTAssertNil(onDisk["codex:a-1"]?.pendingResult(at: now), "env-a must be persisted as acknowledged")
            XCTAssertNil(onDisk["t3:same"]?.pendingResult(at: now), "env-b must be persisted as acknowledged")
            XCTAssertEqual(onDisk["codex:a-1"]?.resultForHostLookup(at: now, listed: true)?.t3Run, .init(id: "run-a-1", ordinal: 1), "env-a hostRead evidence must not be clobbered")
        }

        // Loop 1B: Off-board env-b at records["t3:same"] binds run-b-1 (unvisited) while live env-a on "t3:same"
        // is confirmed read and binds run-a-1 -> env-a stays acked with run-a-1, env-b stays pending with run-b-1.
        do {
            let root = try makeSandbox(prefix: "spec55-p2-loop1b")
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStore = FileSessionReadStateStore(preferencesURL: prefsURL)
            try singleEnvRecordJSON(key: "t3:same", rootID: "codex:b-1", env: "env-b", since: "2026-12-30T12:00:00Z")
                .write(to: readStore.url)
            let envBEvent = try XCTUnwrap(readStore.loadRecords()["t3:same"]?.pendingResult(at: now)?.watermark)

            let envAHost = DeckHost.t3(T3ThreadIdentity(threadId: "same", environmentId: "env-a"))
            var resolved = ResolvedSnapshotHosts(
                hostsBySessionID: ["codex:a-1": envAHost],
                persistentHostSessionIDs: ["codex:a-1"]
            )
            resolved.completionEvidenceBySessionID["codex:a-1"] = .t3(
                nativeID: "a-1",
                run: .init(id: "run-a-1", ordinal: 1),
                visitedAt: visitedAfterBoth,
                completedAt: envACompleted
            )
            resolved.resultUpdates[envBEvent] = .observed(.t3(
                nativeID: "b-1",
                run: .init(id: "run-b-1", ordinal: 1),
                visitedAt: visitedBefore,
                completedAt: envBCompleted
            ))

            let clock = TestReminderClock()
            clock.now = now
            let store = DeckStore(
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: nil,
                hostResolver: StubHostResolver(resolved)
            )
            store.reminderClock = clock

            let envADone = TestSupport.aggregate(
                id: "codex:a-1",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/env-a",
                title: "Env A",
                updatedAt: "2026-12-30T12:02:00Z",
                turnGeneration: 1
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:04:00Z", sessions: [envADone]))
            XCTAssertEqual(store.finishedCount, 1, "Only unvisited off-board env-b should remain pending")
            let envBCard = try XCTUnwrap(store.sessions.first { $0.rootInstanceId == "codex:b-1" })
            XCTAssertEqual(envBCard.boundT3Run, .init(id: "run-b-1", ordinal: 1))
            store.flushPersistence()

            let onDisk = readStore.loadRecords()
            XCTAssertEqual(onDisk["codex:a-1"]?.resultForHostLookup(at: now, listed: true)?.t3Run, .init(id: "run-a-1", ordinal: 1))
            XCTAssertNil(onDisk["codex:a-1"]?.pendingResult(at: now))
            XCTAssertEqual(onDisk["t3:same"]?.pendingResult(at: now)?.t3Run, .init(id: "run-b-1", ordinal: 1))
        }

        // Loop 2: Off-board env-b stored at records["codex:b-1"] receives .observed(visit) binding run-b-1
        // while live env-a (.working, no persisted record yet) occupies projection.indexByID["t3:same"].
        // Loop 2 must NOT migrate env-b onto records["t3:same"]!
        do {
            let root = try makeSandbox(prefix: "spec55-p2-loop2")
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStore = FileSessionReadStateStore(preferencesURL: prefsURL)
            try singleEnvRecordJSON(key: "codex:b-1", rootID: "codex:b-1", env: "env-b", since: "2026-12-30T12:00:00Z")
                .write(to: readStore.url)
            let envBEvent = try XCTUnwrap(readStore.loadRecords()["codex:b-1"]?.pendingResult(at: now)?.watermark)

            let envAHost = DeckHost.t3(T3ThreadIdentity(threadId: "same", environmentId: "env-a"))
            var resolved = ResolvedSnapshotHosts(
                hostsBySessionID: ["codex:a-1": envAHost],
                persistentHostSessionIDs: ["codex:a-1"]
            )
            resolved.resultUpdates[envBEvent] = .observed(.t3(
                nativeID: "b-1",
                run: .init(id: "run-b-1", ordinal: 1),
                visitedAt: visitedBefore,
                completedAt: envBCompleted
            ))

            let clock = TestReminderClock()
            clock.now = now
            let store = DeckStore(
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: nil,
                hostResolver: StubHostResolver(resolved)
            )
            store.reminderClock = clock

            let envAWorking = TestSupport.aggregate(
                id: "codex:a-1",
                harness: .codex,
                state: .working,
                reason: "thinking",
                cwd: "/tmp/env-a",
                title: "Env A",
                updatedAt: "2026-12-30T12:02:00Z",
                turnGeneration: 1
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:04:00Z", sessions: [envAWorking]))
            store.flushPersistence()

            let onDisk = readStore.loadRecords()
            XCTAssertNil(
                onDisk["t3:same"],
                "Loop 2 must NOT migrate off-board env-b onto canonical records[\"t3:same\"] while live env-a occupies \"t3:same\""
            )
            XCTAssertEqual(onDisk["codex:b-1"]?.pendingResult(at: now)?.t3Run, .init(id: "run-b-1", ordinal: 1))
        }
    }

    // MARK: - Pass-2 Fix 2: Superseded p1 reappearing after rotated p2 completes + proxy-intervening rotation (Spec (c) #1)

    func testSupersededProviderReappearingStaleOrExitedAfterRotatedSuccessorCompletesOrAcrossProxyCannotOverwriteSuccessor() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:15:00Z"))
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
        let p2Working = TestSupport.aggregate(
            id: "codex:cx-main-2",
            harness: .codex,
            state: .working,
            reason: "thinking",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:05:00Z",
            turnGeneration: 1
        )
        let p2Finished = TestSupport.aggregate(
            id: "codex:cx-main-2",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:06:00Z",
            turnGeneration: 1
        )
        let p2StaleAfterFinish = TestSupport.aggregate(
            id: "codex:cx-main-2",
            harness: .codex,
            state: .stale,
            reason: "process_lost",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:06:30Z",
            turnGeneration: 1
        )
        let p1LateStale = TestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .stale,
            reason: "process_lost",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:07:00Z",
            turnGeneration: 1
        )
        let p1LateExited = TestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .finished,
            lifecycle: .ended,
            reason: "exited",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:07:30Z",
            turnGeneration: 1
        )

        // Subcase A: p1 -> p2 (working -> finished -> stale-with-confirmed-result), then late dead p1 reappears
        do {
            let root = try makeSandbox(prefix: "spec55-p2-superseded-fin")
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [p1Working]))
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [p2Working]))
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:00Z", sessions: [p2Finished]))
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-2")
            XCTAssertEqual(store.sessions.first?.displayState, .finished)
            XCTAssertEqual(store.finishedCount, 1)

            // Late dead p1 (.stale at 12:07 > 12:06) reappears alone -> MUST NOT overwrite p2's .finished!
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:07:00Z", sessions: [p1LateStale]))
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-2", "Superseded dead p1 must not overwrite completed p2")
            XCTAssertEqual(store.sessions.first?.displayState, .finished)
            XCTAssertEqual(store.finishedCount, 1)

            // Same if p2 went .stale while retaining its confirmed .finished result, and p1 reappears exited
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:30Z", sessions: [p2StaleAfterFinish]))
            XCTAssertEqual(store.sessions.first?.displayState, .finished)
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:07:30Z", sessions: [p1LateExited]))
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-2", "Superseded exited p1 must not overwrite p2's confirmed result")
            XCTAssertEqual(store.sessions.first?.displayState, .finished)
            XCTAssertEqual(store.finishedCount, 1)

            // Even after p2 leaves the live list (off-board ADR-0008 reminder), dead p1 reappearing must NOT suppress p2's reminder!
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:08:00Z", sessions: []))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-2")
            XCTAssertEqual(store.finishedCount, 1)

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:09:00Z", sessions: [p1LateStale]))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-2", "Dead superseded p1 must not suppress p2's off-board ADR-0008 reminder")
            XCTAssertEqual(store.sessions.first?.displayState, .finished)
            XCTAssertEqual(store.finishedCount, 1)
        }

        // Subcase B: Temporary owner proxy intervenes between direct p1 and direct p2 -> p1 is STILL marked superseded!
        do {
            let root = try makeSandbox(prefix: "spec55-p2-superseded-proxy")
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })

            // 1. Direct p1 live
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [p1Working]))
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-1")

            // 2. Temporary owner proxy intervenes while p1 is absent and sub-1 is working
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:01:00Z", sessions: [sub1Working]))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.sessions.first?.displayState, .working)

            // 3. Direct p2 arrives and completes
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [p2Working]))
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-2")
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:00Z", sessions: [p2Finished]))
            XCTAssertEqual(store.sessions.first?.displayState, .finished)

            // 4. Late dead p1 (.stale at 12:07 > 12:06) reappears -> MUST be blocked because p1 was superseded across the proxy handoff!
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:07:00Z", sessions: [p1LateStale]))
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-2", "p1 superseded across intervening proxy must not overwrite p2")
            XCTAssertEqual(store.sessions.first?.displayState, .finished)
            XCTAssertEqual(store.finishedCount, 1)
        }
    }

    // MARK: - Pass-2 Fix 3: Cold-scanned (turnGeneration == 0) completion acknowledged while T3 integration is OFF (Spec (c) #2)

    func testColdScannedZeroGenerationAcknowledgementWhileT3IsOffPropagatesToCanonicalRecordAndBlocksResurrection() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))
        let root = try makeSandbox(prefix: "spec55-p2-cold-t3off")
        try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)

        let clock = TestReminderClock()
        clock.now = now
        let (store, prefsStore, prefsURL) = makeT3Store(root: root, clock: clock, nowProvider: { now })

        let liveDoneGen1 = TestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:00:00Z",
            turnGeneration: 1
        )
        let coldDoneGen0 = TestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:00:00Z",
            turnGeneration: 0
        )

        // 1. T3 ON: live completion with turnGeneration == 1 persisted under records["t3:t3-main"]
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [liveDoneGen1]))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
        XCTAssertEqual(store.finishedCount, 1)
        store.flushPersistence()

        // 2. Cold restart with T3 integration OFF + cold-scanned turnGeneration == 0 completion
        _ = try prefsStore.apply(.t3IntegrationEnabled(false), to: store.preferences)
        let (t3OffStore, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
        t3OffStore.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:01:00Z", sessions: [coldDoneGen0]))
        XCTAssertEqual(t3OffStore.sessions.map(\.id), ["codex:cx-main-1"])
        XCTAssertEqual(t3OffStore.sessions.first?.turnGeneration, 0)
        XCTAssertEqual(t3OffStore.finishedCount, 1)

        // 3. Acknowledge the cold-scanned native session while T3 is OFF
        t3OffStore.acknowledgeSession("codex:cx-main-1")
        XCTAssertEqual(t3OffStore.finishedCount, 0)
        t3OffStore.flushPersistence()

        // 4. Session exits while T3 is STILL OFF -> records["t3:t3-main"] must NOT resurrect!
        t3OffStore.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:02:00Z", sessions: []))
        XCTAssertTrue(
            t3OffStore.sessions.isEmpty,
            "Cold-scanned (turnGeneration == 0) acknowledgement with T3 OFF must not let records[\"t3:t3-main\"] resurrect on exit"
        )

        // 5. Canonical record on disk MUST be acknowledged with pinned turnGeneration == 1 (so gen 2 stays independent!)
        let readStore = FileSessionReadStateStore(preferencesURL: prefsURL)
        var onDisk = readStore.loadRecords()
        XCTAssertNil(
            onDisk["t3:t3-main"]?.pendingResult(at: now),
            "Canonical t3:t3-main record must be acknowledged when acknowledging matching cold-scanned turnGeneration == 0 native session"
        )

        // Evict native key, re-enable T3, and verify neither empty snapshot resurrects nor gen 2 is suppressed
        onDisk.removeValue(forKey: "codex:cx-main-1")
        try readStore.saveRecords(onDisk)
        _ = try prefsStore.apply(.t3IntegrationEnabled(true), to: t3OffStore.preferences)

        let (t3OnAgain, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
        t3OnAgain.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:03:00Z", sessions: []))
        XCTAssertTrue(t3OnAgain.sessions.isEmpty, "Re-enabling T3 must not resurrect acknowledged t3:t3-main")

        let liveDoneGen2 = TestSupport.aggregate(
            id: "codex:cx-main-1",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/review-repo",
            title: "Main Thread",
            updatedAt: "2026-12-30T12:00:00Z",
            turnGeneration: 2
        )
        t3OnAgain.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:04:00Z", sessions: [liveDoneGen2]))
        XCTAssertEqual(t3OnAgain.finishedCount, 1, "Pinned turnGeneration == 1 acknowledgement must keep turnGeneration == 2 independent")

        // 6. Also verify independentReminders directly honors suppliesMissingCounter on an existing turnGeneration == 0 alias ack
        do {
            let aliasRoot = try makeSandbox(prefix: "spec55-p2-cold-alias")
            let aliasPrefsURL = aliasRoot.appendingPathComponent("preferences.json")
            let aliasReadStore = FileSessionReadStateStore(preferencesURL: aliasPrefsURL)
            let rawJSON = """
            {
              "t3:t3-main": {
                "result": {
                  "watermark": {
                    "state": "finished",
                    "stateSince": "2026-12-30T12:00:00Z",
                    "turnGeneration": 1,
                    "rootInstanceId": "codex:cx-main-1",
                    "hostThreadId": "t3-main",
                    "owner": { "harness": "codex", "isFork": false },
                    "errorHost": { "t3": { "environment": "env-review", "source": "t3-main" } }
                  }
                }
              },
              "codex:cx-main-1": {
                "state": "finished",
                "stateSince": "2026-12-30T12:00:00Z",
                "turnGeneration": 0,
                "rootInstanceId": "codex:cx-main-1",
                "owner": { "harness": "codex", "isFork": false }
              }
            }
            """
            try Data(rawJSON.utf8).write(to: aliasReadStore.url)
            let aliasStore = DeckStore(
                persistence: PreferenceStore(url: aliasPrefsURL, writeMode: .synchronous),
                defaultProject: nil,
                hostResolver: StubHostResolver()
            )
            aliasStore.reminderClock = clock
            aliasStore.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: []))
            XCTAssertTrue(
                aliasStore.sessions.isEmpty,
                "independentReminders must suppress records[\"t3:t3-main\"] when native alias holds matching turnGeneration == 0 acknowledgement"
            )
        }
    }

    // MARK: - Pass-2 Fix 4: Deferred completion notification survives pending T3 host question until displayState == .finished (Spec (c) #3)

    func testDeferredCompletionNotificationWaitsUntilPendingHostQuestionResolvesForBothWorkingAndSubagentQuestionCoverage() throws {
        let ownerHost = DeckHost.t3(T3ThreadIdentity(threadId: "t3-main", title: "Main Thread", environmentId: "env-review"))
        let subHost = DeckHost.t3(T3ThreadIdentity(
            threadId: "t3-main",
            sourceThreadId: "sub-1",
            isSubagentSource: true,
            title: "Main Thread",
            ownerDriver: "codex",
            environmentId: "env-review"
        ))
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
        let subWorking = TestSupport.aggregate(
            id: "codex:cx-sub-1",
            harness: .codex,
            state: .working,
            reason: "thinking",
            cwd: "/tmp/wt-sub-1",
            title: "Subtask 1",
            updatedAt: "2026-12-30T12:01:00Z",
            turnGeneration: 1
        )
        let subFinishedAlive = TestSupport.aggregate(
            id: "codex:cx-sub-1",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/wt-sub-1",
            title: "Subtask 1",
            updatedAt: "2026-12-30T12:01:30Z",
            turnGeneration: 1
        )
        let question = MonitorPendingBlocker(
            blockerId: "t3:q-sub-1",
            kind: "user_question",
            summary: "Confirm subagent action?",
            requestedAt: "2026-12-30T12:01:30Z"
        )
        let baseHosts = ResolvedSnapshotHosts(
            hostsBySessionID: [
                "codex:cx-main-1": ownerHost,
                "codex:cx-sub-1": subHost
            ],
            persistentHostSessionIDs: ["codex:cx-main-1"]
        )

        // Case A: Working subagent covers parent's completion, then working subagent finishes while a T3 host question
        // remains open (displayState == .waitingInput while confirmedResult == .finished). Answering the question must
        // emit exactly ONE .finished notification and never duplicate afterwards.
        do {
            let resolver = StubHostResolver(baseHosts)
            let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: resolver)
            var finishedAlerts: [String] = []
            store.didTransition = { if $0.displayState == .finished { finishedAlerts.append($0.id) } }

            // 1. Live parent working + subagent working
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:01:00Z", sessions: [parentWorking, subWorking]))
            XCTAssertTrue(finishedAlerts.isEmpty)

            // 2. Parent finishes while covered by working subagent (queues deferred completion)
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:02:00Z", sessions: [parentFinished, subWorking]))
            XCTAssertEqual(store.sessions.first?.displayState, .working)
            XCTAssertTrue(finishedAlerts.isEmpty)

            // 3. Working subagent finishes, BUT a pending T3 host question keeps displayState == .waitingInput!
            var hostsWithQuestion = baseHosts
            hostsWithQuestion.pendingQuestionsBySessionID["codex:cx-main-1"] = [question]
            resolver.setResolved(hostsWithQuestion)
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:03:00Z", sessions: [parentFinished]))
            XCTAssertEqual(store.sessions.first?.displayState, .waitingInput)
            XCTAssertTrue(finishedAlerts.isEmpty, "Must not emit .finished while host question still covers displayState")

            // 4. Host question resolves -> displayState becomes .finished -> MUST emit .finished ONCE!
            resolver.setResolved(baseHosts)
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:04:00Z", sessions: [parentFinished]))
            XCTAssertEqual(store.sessions.first?.displayState, .finished)
            XCTAssertEqual(finishedAlerts, ["t3:t3-main"], "Deferred completion must fire once when covering host question resolves")

            // 5. Covering again and uncovering must NEVER duplicate
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [parentFinished, subWorking]))
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:00Z", sessions: [parentFinished]))
            XCTAssertEqual(finishedAlerts, ["t3:t3-main"], "Same turn must never re-fire after already notifying")
        }

        // Case B: Parent finishes while directly covered by a live subagent's pending T3 host question
        // (confirmedResult != nil && displayState == .waitingInput). Answering subagent's question must emit
        // .finished ONCE and never duplicate afterwards.
        do {
            var hostsWithSubQuestion = baseHosts
            hostsWithSubQuestion.pendingQuestionsBySessionID["codex:cx-sub-1"] = [question]
            let resolver = StubHostResolver(hostsWithSubQuestion)
            let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: resolver)
            var finishedAlerts: [String] = []
            store.didTransition = { if $0.displayState == .finished { finishedAlerts.append($0.id) } }

            // 1. Parent working while live subagent already has a pending T3 host question
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:01:30Z", sessions: [parentWorking, subFinishedAlive]))
            XCTAssertEqual(store.sessions.first?.displayState, .waitingInput)
            XCTAssertTrue(finishedAlerts.isEmpty)

            // 2. Parent finishes while still covered by live subagent's pending T3 host question
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:02:00Z", sessions: [parentFinished, subFinishedAlive]))
            XCTAssertEqual(store.sessions.first?.displayState, .waitingInput)
            XCTAssertEqual(store.sessions.first?.confirmedResult?.state, .finished)
            XCTAssertTrue(finishedAlerts.isEmpty)

            // 3. Subagent's host question resolves -> displayState becomes .finished -> MUST emit .finished ONCE!
            resolver.setResolved(baseHosts)
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:03:00Z", sessions: [parentFinished, subFinishedAlive]))
            XCTAssertEqual(store.sessions.first?.displayState, .finished)
            XCTAssertEqual(
                finishedAlerts,
                ["t3:t3-main"],
                "Parent completion hidden behind a live subagent's pending T3 host question must fire once when the question resolves"
            )

            // 4. Re-covering with subagent question and resolving again must NEVER duplicate
            resolver.setResolved(hostsWithSubQuestion)
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:04:00Z", sessions: [parentFinished, subFinishedAlive]))
            resolver.setResolved(baseHosts)
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [parentFinished, subFinishedAlive]))
            XCTAssertEqual(finishedAlerts, ["t3:t3-main"])
        }
    }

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
            let p1Working = TestSupport.aggregate(
                id: "codex:cx-main-1",
                harness: .codex,
                state: .working,
                reason: "unknown",
                cwd: "/tmp/review-repo",
                title: "Main Thread",
                updatedAt: start,
                turnGeneration: 0
            )
            let subWorking = TestSupport.aggregate(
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
            let p2Stale = TestSupport.aggregate(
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

    func testCrossEnvironmentCollidingTemporaryProxyErrorAcknowledgementUsesEnvScopedOwnerKeyAndPersistsWhenDirectParentReturns() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))
        let root = try makeSandbox(prefix: "spec55-p2-proxy-xenv-err")
        let prefsURL = root.appendingPathComponent("preferences.json")
        let readStore = FileSessionReadStateStore(preferencesURL: prefsURL)

        // env-local already occupies canonical records["t3:same"]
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
        try Data(localAckedJSON.utf8).write(to: readStore.url)

        let localOwnerHost = DeckHost.t3(T3ThreadIdentity(threadId: "same", title: "Local Same", environmentId: "env-local"))
        let remoteOwnerHost = DeckHost.t3(T3ThreadIdentity(threadId: "same", title: "Remote Same", environmentId: "env-remote"))
        let remoteSubHost = DeckHost.t3(T3ThreadIdentity(
            threadId: "same",
            sourceThreadId: "sub-remote",
            isSubagentSource: true,
            title: "Remote Same",
            ownerDriver: "codex",
            environmentId: "env-remote"
        ))
        let resolver = StubHostResolver(ResolvedSnapshotHosts(
            hostsBySessionID: [
                "codex:local-1": localOwnerHost,
                "codex:remote-parent": remoteOwnerHost,
                "agy:remote-sub": remoteSubHost
            ],
            persistentHostSessionIDs: ["codex:local-1", "codex:remote-parent"]
        ))
        let clock = TestReminderClock()
        clock.now = now
        let store = DeckStore(
            persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
            defaultProject: nil,
            hostResolver: resolver
        )
        store.reminderClock = clock

        let localDone = TestSupport.aggregate(
            id: "codex:local-1",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/local",
            title: "Local Same",
            updatedAt: "2026-12-30T12:00:00Z",
            turnGeneration: 1
        )
        let remoteSubError = TestSupport.aggregate(
            id: "agy:remote-sub",
            harness: .agy,
            state: .error,
            reason: "runtime_error",
            cwd: "/tmp/remote-sub",
            title: "Remote Sub",
            updatedAt: "2026-12-30T12:02:00Z",
            turnGeneration: 1,
            errorMessage: "worker failed"
        )
        let remoteParentIdle = TestSupport.aggregate(
            id: "codex:remote-parent",
            harness: .codex,
            state: .idle,
            reason: "idle",
            cwd: "/tmp/remote",
            title: "Remote Same",
            updatedAt: "2026-12-30T12:01:00Z",
            turnGeneration: 1
        )

        // 1. Live env-local at "t3:same" + colliding env-remote temporary proxy surfacing subagent error
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:02:00Z", sessions: [localDone, remoteSubError]))
        let remoteProxy = try XCTUnwrap(store.sessions.first { $0.externalLink == "t3code://threads/env-remote/same" })
        XCTAssertEqual(remoteProxy.id, "t3env:env-remote:same")
        XCTAssertEqual(remoteProxy.displayState, .error)
        XCTAssertEqual(store.errorCount, 1)

        // 2. Acknowledge colliding temporary proxy error -> MUST persist under env-scoped owner key, NOT transient subagent key!
        store.acknowledgeSession(remoteProxy.id)
        XCTAssertEqual(store.errorCount, 0)
        store.flushPersistence()

        let persistedAcks = readStore.load()
        XCTAssertNil(
            persistedAcks["agy:remote-sub"],
            "Colliding proxy error acknowledgement must NOT fall back to transient subagent key (ADR-0007)"
        )
        XCTAssertNotNil(
            persistedAcks["t3env:env-remote:same"],
            "Colliding proxy error acknowledgement must fall back to environment-scoped owner key"
        )
        XCTAssertEqual(
            persistedAcks["t3:same"]?.rootInstanceId,
            "codex:local-1",
            "env-local canonical record must remain completely untouched"
        )

        // 3. env-remote direct parent returns while subagent error and env-local collision persist -> MUST NOT re-alert!
        var errorAlerts: [String] = []
        store.didTransition = { if $0.displayState == .error { errorAlerts.append($0.id) } }
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:03:00Z",
            sessions: [localDone, remoteParentIdle, remoteSubError]
        ))
        let remoteDirect = try XCTUnwrap(store.sessions.first { $0.externalLink == "t3code://threads/env-remote/same" })
        XCTAssertEqual(remoteDirect.rootInstanceId, "codex:remote-parent")
        XCTAssertEqual(remoteDirect.displayState, .error)
        XCTAssertFalse(
            remoteDirect.hasUnseenError,
            "Returning direct parent must inherit the colliding proxy's env-scoped error acknowledgement without re-alerting"
        )
        XCTAssertEqual(store.errorCount, 0)
        XCTAssertTrue(errorAlerts.isEmpty)
    }
}
