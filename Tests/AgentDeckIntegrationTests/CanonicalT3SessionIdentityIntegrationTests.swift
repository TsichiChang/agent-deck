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
final class CanonicalT3SessionIdentityIntegrationTests: XCTestCase {
    private final class RecordingJumpRouter: HostRouting, @unchecked Sendable {
        private let lock = NSLock()
        private var jumpedSessions: [DeckSession] = []

        func snapshotJumpedSessions() -> [DeckSession] {
            lock.withLock { jumpedSessions }
        }

        func clear() {
            lock.withLock { jumpedSessions.removeAll() }
        }

        @MainActor
        func jump(to session: DeckSession, t3Enabled: Bool) async -> HostJumpOutcome {
            lock.withLock { jumpedSessions.append(session) }
            return .jumped(
                host: session.host.kind,
                detail: session.externalLink ?? session.id,
                destination: .session(session.host)
            )
        }

        @MainActor
        func jumpToT3Thread(
            threadId: String,
            environmentId: String?,
            fallbackWorkspacePath: String?,
            t3Enabled: Bool
        ) async -> HostJumpOutcome {
            .jumped(
                host: .t3,
                detail: threadId,
                destination: .session(.t3(.init(threadId: threadId, environmentId: environmentId)))
            )
        }

        @MainActor
        func openNewSessionInHost(
            workspacePath: String,
            preferredHost: DeckHostKind,
            t3Enabled: Bool
        ) async -> HostJumpOutcome {
            .jumped(host: preferredHost, detail: workspacePath, destination: .newSession)
        }
    }

    private func makeSandbox() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-ticket59-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func createT3Fixture(at path: String, envRoot: URL, environmentId: String = "env-canon") throws {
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
            ('proj-main', 'AgentDeck', '/tmp/main-repo', NULL, NULL, '2026-12-30T12:00:00Z');
        INSERT INTO orchestration_v2_projection_threads VALUES
            ('t3-main', 'proj-main', 'Main Thread', 'pt-main-new', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":null,"relationshipToParent":null,"rootThreadId":"t3-main"}}'),
            ('t3-other', 'proj-main', 'Other Thread', 'pt-other', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":null,"relationshipToParent":null,"rootThreadId":"t3-other"}}'),
            ('t3-fork', 'proj-main', 'Fork Thread', 'pt-fork', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"fork","rootThreadId":"t3-main"}}'),
            ('thread:delegated-task:1', 'proj-main', 'Subtask 1', 'pt-sub-1', NULL, NULL, '2026-12-30T12:01:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"subagent","rootThreadId":"t3-main"},"worktreePath":"/tmp/wt-sub-1"}'),
            ('thread:delegated-task:2', 'proj-main', 'Subtask 2', 'pt-sub-2', NULL, NULL, '2026-12-30T12:02:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"subagent","rootThreadId":"t3-main"},"worktreePath":"/tmp/wt-sub-2"}');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('pt-main-old', 't3-main', 'cx-main-old', 'codex', 1, '2026-12-30T11:50:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-old"}}'),
            ('pt-main-new', 't3-main', 'cx-main-new', 'codex', 2, '2026-12-30T12:00:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-new"}}'),
            ('pt-main-v3', 't3-main', 'cx-main-v3', 'codex', 3, '2026-12-30T12:10:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-v3"}}'),
            ('pt-other', 't3-other', 'cx-other', 'codex', 1, '2026-12-30T12:00:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-other"}}'),
            ('pt-fork', 't3-fork', 'cx-fork', 'codex', 1, '2026-12-30T12:00:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-fork"}}'),
            ('pt-sub-1', 'thread:delegated-task:1', 'cx-sub-1', 'codex', 1, '2026-12-30T12:01:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-sub-1"}}'),
            ('pt-sub-2', 'thread:delegated-task:2', 'agy-sub-2', 'antigravity', 1, '2026-12-30T12:02:00Z',
             '{"nativeThreadRef":{"driver":"antigravity","nativeId":"agy-sub-2"}}');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func makeT3Store(
        root: URL,
        router: any HostRouting = RecordingJumpRouter(),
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
            hostResolver: HostResolver(t3Host: t3Host, nowProvider: nowProvider),
            hostRouter: router
        )
        if let clock {
            store.reminderClock = clock
        }
        return (store, prefsStore, prefsURL)
    }

    // MARK: - Slice 1: Active T3 sessions (top-level & fork) expose canonical `t3:<threadId>` while preserving nativeSessionId & monitoring availability

    func testActiveT3DirectAndForkSessionsExposeCanonicalIDWhilePreservingNativeIDAndNonT3Identity() throws {
        let root = try makeSandbox()
        try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
        let (store, _, _) = makeT3Store(root: root)

        let mainWorking = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-main-new",
            harness: .codex,
            state: .working,
            cwd: "/tmp/main-repo",
            title: "Main",
            updatedAt: "2026-12-30T12:00:00Z"
        )
        let forkWorking = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-fork",
            harness: .codex,
            state: .working,
            cwd: "/tmp/main-repo",
            title: "Fork",
            updatedAt: "2026-12-30T12:01:00Z"
        )
        let nonT3Standalone = SessionMonitorTestSupport.aggregate(
            id: "claude:plain-terminal",
            harness: .claude,
            state: .working,
            cwd: "/tmp/other-repo",
            title: "Plain Terminal",
            updatedAt: "2026-12-30T11:59:00Z"
        )

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:01:00Z",
            sessions: [mainWorking, forkWorking, nonT3Standalone]
        ))

        let ids = Set(store.sessions.map(\.id))
        XCTAssertEqual(ids, ["t3:t3-main", "t3:t3-fork", "claude:plain-terminal"])

        let main = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-main" })
        XCTAssertEqual(main.nativeSessionId, "cx-main-new")
        XCTAssertEqual(main.rootInstanceId, "codex:cx-main-new")
        XCTAssertTrue(main.isMonitoringAvailable, "Live direct T3 owner must remain monitoring-available under canonical ID")
        XCTAssertEqual(main.externalLink, "t3code://threads/env-canon/t3-main")

        let fork = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-fork" })
        XCTAssertEqual(fork.nativeSessionId, "cx-fork")
        XCTAssertEqual(fork.rootInstanceId, "codex:cx-fork")
        XCTAssertTrue(fork.isMonitoringAvailable)
        XCTAssertEqual(fork.host.lineageMetadata?.branchLabel, "分支 · 来自 Main Thread")

        let plain = try XCTUnwrap(store.sessions.first { $0.id == "claude:plain-terminal" })
        XCTAssertEqual(plain.nativeSessionId, "plain-terminal")
        XCTAssertTrue(plain.isMonitoringAvailable)

        // When parent unloads and only a subagent runs, temporary proxy keeps `t3:t3-main` with isMonitoringAvailable == false
        let subWorking = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-sub-1",
            harness: .codex,
            state: .working,
            cwd: "/tmp/wt-sub-1",
            title: "Sub 1",
            updatedAt: "2026-12-30T12:02:00Z"
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:02:00Z",
            sessions: [subWorking]
        ))
        let proxy = try XCTUnwrap(store.sessions.first)
        XCTAssertEqual(proxy.id, "t3:t3-main")
        XCTAssertEqual(proxy.nativeSessionId, "cx-sub-1")
        XCTAssertFalse(proxy.isMonitoringAvailable, "Temporary subagent proxy must NOT report monitoring available")
    }

    // MARK: - Slice 2: Identity, selection, favorite, Anchor & notification continuity across provider rotation and proxy round-trips

    func testCanonicalIdentitySelectionAnchorFavoriteAndNotificationContinuityAcrossRotationsAndProxyRoundTrips() async throws {
        let root = try makeSandbox()
        try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)

        let clock = SessionMonitorReminderClock()
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:15:00Z"))
        clock.now = now
        let router = RecordingJumpRouter()
        let (store, _, _) = makeT3Store(root: root, router: router, clock: clock, nowProvider: { now })

        var completionNotifications: [String] = []
        store.didTransition = { session in
            if session.displayState == .finished {
                completionNotifications.append("\(session.id)|\(session.stateSince)")
            }
        }

        // Peer session that is newer, so selection staying on `t3:t3-main` proves continuity rather than defaulting to first item
        let otherNewer = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-other",
            harness: .codex,
            state: .working,
            cwd: "/tmp/main-repo",
            title: "Other",
            updatedAt: "2026-12-30T12:14:00Z"
        )
        let mainOldWorking = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-main-old",
            harness: .codex,
            state: .working,
            cwd: "/tmp/main-repo",
            title: "Main Old",
            updatedAt: "2026-12-30T11:50:00Z"
        )

        // 1. Initial direct provider `cx-main-old`
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T11:50:00Z",
            sessions: [otherNewer, mainOldWorking]
        ))
        let initialMain = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-main" })
        XCTAssertEqual(initialMain.nativeSessionId, "cx-main-old")

        // Select `t3:t3-main`, favorite it, and pin an Anchor using `session.id`
        store.selectSession(initialMain.id, acknowledge: false)
        XCTAssertEqual(store.selectedID, "t3:t3-main")
        store.toggleFavorite(initialMain)
        XCTAssertEqual(store.preferences.favorites, ["t3:t3-main"])
        let pinnedAnchor = DeckAnchor(
            label: "MainPin",
            target: .session(sessionId: initialMain.id, titleHint: initialMain.title),
            indicatorKey: .numpad1
        )
        XCTAssertTrue(store.edit(.upsertAnchor(pinnedAnchor)))
        // Also pin a legacy native Anchor targeting the first provider `codex:cx-main-old`
        let legacyAnchor = DeckAnchor(
            label: "LegacyPin",
            target: .session(sessionId: "codex:cx-main-old", titleHint: "Main Thread"),
            indicatorKey: .numpad2
        )
        XCTAssertTrue(store.edit(.upsertAnchor(legacyAnchor)))

        // 2. Provider rotates to `cx-main-new` and finishes turn 1
        let mainNewDone = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-main-new",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/main-repo",
            title: "Main New",
            updatedAt: "2026-12-30T12:00:00Z",
            turnGeneration: 1
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:00:00Z",
            sessions: [otherNewer, mainNewDone]
        ))
        let afterRotate = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-main" })
        XCTAssertEqual(afterRotate.nativeSessionId, "cx-main-new")
        XCTAssertEqual(store.selectedID, "t3:t3-main")
        XCTAssertTrue(store.surfaceSnapshot.projectedItems.first(where: { $0.id == "t3:t3-main" })?.isFavorite == true)
        XCTAssertEqual(store.primarySession(for: pinnedAnchor)?.id, "t3:t3-main")
        XCTAssertEqual(store.primarySession(for: legacyAnchor)?.id, "t3:t3-main")
        XCTAssertEqual(store.surfaceSnapshot.keyIndicators[.numpad1], .state(.finished))
        XCTAssertEqual(store.surfaceSnapshot.keyIndicators[.numpad2], .state(.finished))
        XCTAssertEqual(completionNotifications, ["t3:t3-main|2026-12-30T12:00:00Z"])

        // 3. Parent unloads -> temporary proxy backed by active subagent `codex:cx-sub-1`
        let sub1Working = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-sub-1",
            harness: .codex,
            state: .working,
            cwd: "/tmp/wt-sub-1",
            title: "Sub 1",
            updatedAt: "2026-12-30T12:02:00Z"
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:02:00Z",
            sessions: [otherNewer, sub1Working]
        ))
        let duringProxy = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-main" })
        XCTAssertEqual(duringProxy.nativeSessionId, "cx-sub-1")
        XCTAssertFalse(duringProxy.isMonitoringAvailable)
        XCTAssertEqual(store.selectedID, "t3:t3-main")
        XCTAssertTrue(store.surfaceSnapshot.projectedItems.first(where: { $0.id == "t3:t3-main" })?.isFavorite == true)
        XCTAssertEqual(store.primarySession(for: pinnedAnchor)?.id, "t3:t3-main")
        XCTAssertEqual(store.primarySession(for: legacyAnchor)?.id, "t3:t3-main")
        XCTAssertEqual(store.surfaceSnapshot.keyIndicators[.numpad1], .state(.working))
        XCTAssertEqual(store.surfaceSnapshot.keyIndicators[.numpad2], .state(.working))

        // 4. Subagent exits and ended persisted parent `cx-main-new` returns with the SAME completed turn
        //    (Must NOT stay stuck in the proxy's working state AND must NOT re-notify!)
        let mainNewEnded = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-main-new",
            harness: .codex,
            state: .finished,
            lifecycle: .ended,
            reason: "turn_completed",
            cwd: "/tmp/main-repo",
            title: "Main New",
            updatedAt: "2026-12-30T12:00:00Z",
            turnGeneration: 1
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:03:00Z",
            sessions: [otherNewer, mainNewEnded]
        ))
        let afterProxyReturn = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-main" })
        XCTAssertEqual(afterProxyReturn.nativeSessionId, "cx-main-new")
        XCTAssertEqual(afterProxyReturn.displayState, .finished)
        XCTAssertTrue(afterProxyReturn.hasUnseenFinished)
        XCTAssertEqual(store.selectedID, "t3:t3-main")
        XCTAssertEqual(completionNotifications, ["t3:t3-main|2026-12-30T12:00:00Z"], "Same turn must never re-notify after proxy round-trip")

        // 5. Third provider rotation `cx-main-v3` starts and completes a new turn -> notifies ONCE for turn 2
        let mainV3Working = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-main-v3",
            harness: .codex,
            state: .working,
            cwd: "/tmp/main-repo",
            title: "Main V3",
            updatedAt: "2026-12-30T12:10:00Z",
            turnGeneration: 1
        )
        let mainV3Done = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-main-v3",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/main-repo",
            title: "Main V3",
            updatedAt: "2026-12-30T12:11:00Z",
            turnGeneration: 1
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:10:00Z",
            sessions: [otherNewer, mainV3Working]
        ))
        XCTAssertEqual(store.selectedID, "t3:t3-main")
        XCTAssertEqual(store.sessions.first { $0.id == "t3:t3-main" }?.nativeSessionId, "cx-main-v3")

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:11:00Z",
            sessions: [otherNewer, mainV3Done]
        ))
        XCTAssertEqual(store.selectedID, "t3:t3-main")
        XCTAssertEqual(completionNotifications, [
            "t3:t3-main|2026-12-30T12:00:00Z",
            "t3:t3-main|2026-12-30T12:11:00Z"
        ])

        // Anchor activation still jumps straight to the owning T3 thread
        let outcome = await store.activateAnchor(pinnedAnchor)
        XCTAssertEqual(outcome?.didJump, true)
        XCTAssertEqual(router.snapshotJumpedSessions().last?.externalLink, "t3code://threads/env-canon/t3-main")
    }

    // MARK: - Slice 3: Converged `t3:<threadId>` writes, automatic legacy-key convergence on write-back & cross-env isolation

    func testNewWritesAndLegacyInheritedReadStateConvergeToCanonicalT3KeyOnWriteBack() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:15:00Z"))

        // Part A: Fresh T3 session writes canonical `t3:t3-main` into read-state.json for result + acknowledgement
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let clock = SessionMonitorReminderClock()
            clock.now = now
            let (store, _, prefsURL) = makeT3Store(root: root, clock: clock, nowProvider: { now })

            let mainDone = SessionMonitorTestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:00:00Z",
                turnGeneration: 1
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [mainDone]))
            store.flushPersistence()

            let readStore = FileSessionReadStateStore(preferencesURL: prefsURL)
            XCTAssertEqual(Set(readStore.loadRecords().keys), ["t3:t3-main"])
            XCTAssertEqual(readStore.loadRecords()["t3:t3-main"]?.pendingResult(at: now)?.watermark.rootInstanceId, "codex:cx-main-new")

            store.acknowledgeSession("t3:t3-main")
            store.flushPersistence()
            XCTAssertEqual(Set(readStore.loadRecords().keys), ["t3:t3-main"])
            XCTAssertEqual(readStore.load()["t3:t3-main"]?.state, .finished)
        }

        // Part B: Legacy unread result under `codex:cx-main-new` on disk -> untouched on pure read,
        // converges to ONLY `t3:t3-main` on user acknowledge, and never resurrects across restarts!
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStore = FileSessionReadStateStore(preferencesURL: prefsURL)
            let legacyJSON = """
            {
              "codex:cx-main-new": {
                "result": {
                  "watermark": {
                    "state": "finished",
                    "stateSince": "2026-12-30T12:00:00Z",
                    "turnGeneration": 1,
                    "rootInstanceId": "codex:cx-main-new",
                    "hostThreadId": "t3-main",
                    "owner": { "harness": "codex", "isFork": false },
                    "errorHost": { "t3": { "environment": "env-canon", "source": "t3-main" } }
                  }
                }
              }
            }
            """
            let originalBytes = Data(legacyJSON.utf8)
            try originalBytes.write(to: readStore.url)

            let clock = SessionMonitorReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
            var notifications: [String] = []
            store.didTransition = { notifications.append($0.id) }

            let mainDone = SessionMonitorTestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:00:00Z",
                turnGeneration: 1
            )
            // Pure read: no disk rewrite, no duplicate notification, canonical ID on board
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [mainDone]))
            store.flushPersistence()
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.finishedCount, 1)
            XCTAssertTrue(notifications.isEmpty)
            XCTAssertEqual(try Data(contentsOf: readStore.url), originalBytes, "Pure read must not rewrite legacy read-state.json")

            // Write-back via acknowledge -> converges disk keys to ONLY `t3:t3-main` (removes `codex:cx-main-new`)
            store.acknowledgeSession("t3:t3-main")
            store.flushPersistence()
            XCTAssertEqual(Set(readStore.loadRecords().keys), ["t3:t3-main"], "Write-back must converge legacy native key to canonical t3:<threadId>")
            XCTAssertEqual(readStore.load()["t3:t3-main"]?.state, .finished)

            // Restart with empty snapshot and with live replay -> stays accepted, zero duplicate reminders
            let (restarted, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
            restarted.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:00Z", sessions: []))
            XCTAssertTrue(restarted.sessions.isEmpty)
            restarted.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:07:00Z", sessions: [mainDone]))
            XCTAssertEqual(restarted.finishedCount, 0)
            XCTAssertTrue(restarted.attentionQueue.isEmpty)
        }

        // Part C: Legacy unread result under `codex:cx-main-new` restored on EMPTY snapshot ->
        // surfaces with canonical `t3:t3-main` and converges on disk when T3 host visit confirms read!
        do {
            let root = try makeSandbox()
            let dbPath = root.appendingPathComponent("statev2.sqlite").path
            try createT3Fixture(at: dbPath, envRoot: root)
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStore = FileSessionReadStateStore(preferencesURL: prefsURL)
            let legacyJSON = """
            {
              "codex:cx-main-new": {
                "result": {
                  "watermark": {
                    "state": "finished",
                    "stateSince": "2026-12-30T12:00:00Z",
                    "turnGeneration": 1,
                    "rootInstanceId": "codex:cx-main-new",
                    "hostThreadId": "t3-main",
                    "owner": { "harness": "codex", "isFork": false },
                    "errorHost": { "t3": { "environment": "env-canon", "source": "t3-main" } }
                  }
                }
              }
            }
            """
            try Data(legacyJSON.utf8).write(to: readStore.url)

            let clock = SessionMonitorReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: []))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.finishedCount, 1)

            // User visits t3-main in T3 -> host reconciliation clears reminder and converges disk record to `t3:t3-main`
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, """
                UPDATE orchestration_v2_projection_threads
                SET payload_json = json_set(payload_json, '$.lastVisitedAt', '2026-12-30T12:03:00Z')
                WHERE thread_id = 't3-main';
                """, nil, nil, nil), SQLITE_OK)
            sqlite3_close(db)

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: []))
            store.flushPersistence()
            XCTAssertTrue(store.sessions.isEmpty)
            XCTAssertEqual(Set(readStore.loadRecords().keys), ["t3:t3-main"], "Host-visit write-back must converge legacy native key to canonical t3:<threadId>")
        }

        // Part D: Bare pre-ADR-0008 legacy watermark `cx-main-new` -> untouched on read, converges on new turn completion!
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStore = FileSessionReadStateStore(preferencesURL: prefsURL)
            let bareJSON = """
            {
              "cx-main-new": {
                "state": "finished",
                "stateSince": "2026-12-30T12:00:00Z",
                "turnGeneration": 1
              }
            }
            """
            let originalBytes = Data(bareJSON.utf8)
            try originalBytes.write(to: readStore.url)

            let clock = SessionMonitorReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
            let turn1 = SessionMonitorTestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:00:00Z",
                turnGeneration: 1
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [turn1]))
            store.flushPersistence()
            XCTAssertEqual(store.finishedCount, 0)
            XCTAssertEqual(try Data(contentsOf: readStore.url), originalBytes)

            // Turn 2 completes -> writes canonical `t3:t3-main` and retires legacy bare key `cx-main-new`
            let turn2 = SessionMonitorTestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:08:00Z",
                turnGeneration: 2
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:08:00Z", sessions: [turn2]))
            store.flushPersistence()
            XCTAssertEqual(store.finishedCount, 1)
            XCTAssertEqual(Set(readStore.loadRecords().keys), ["t3:t3-main"], "New turn write-back must absorb legacy bare native key into canonical t3:<threadId>")
        }
    }

    func testDifferentT3EnvironmentsWithSameThreadIDDoNotHideOrOverwriteEachOthersReminders() throws {
        struct StaticHosts: SessionHostResolving {
            let map: [String: DeckHost]
            func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
                ResolvedSnapshotHosts(hostsBySessionID: map)
            }
        }
        let clock = SessionMonitorReminderClock()
        clock.now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:05:00Z"))
        let hosts = StaticHosts(map: [
            "codex:local-task": .t3(.init(threadId: "same", environmentId: "env-local")),
            "codex:remote-task": .t3(.init(threadId: "same", environmentId: "env-remote"))
        ])
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: hosts
        )
        store.reminderClock = clock

        let localDone = SessionMonitorTestSupport.aggregate(
            id: "codex:local-task",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp",
            title: "Local",
            updatedAt: "2026-12-30T12:00:00Z"
        )
        let remoteWorking = SessionMonitorTestSupport.aggregate(
            id: "codex:remote-task",
            harness: .codex,
            state: .working,
            cwd: "/tmp",
            title: "Remote",
            updatedAt: "2026-12-30T12:01:00Z"
        )

        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [localDone]))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:same"])

        // Remote environment's `same` arrives while local reminder is pending ->
        // both remain visible with distinct session IDs (no Identifiable collision, local reminder preserved!)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:01:00Z", sessions: [remoteWorking]))
        XCTAssertEqual(store.runningCount, 1)
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(Set(store.sessions.map(\.id)).count, 2, "Live remote session and local reminder must have unique IDs")
        XCTAssertEqual(store.attentionQueue.first?.externalLink, "t3code://threads/env-local/same")

        // When remote leaves, local reminder returns cleanly under canonical `t3:same`
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:02:00Z", sessions: []))
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:same"])
        XCTAssertEqual(store.attentionQueue.first?.externalLink, "t3code://threads/env-local/same")
    }

    // MARK: - Slice 4: T3 async questions (#49) & host completion evidence under canonical `t3:<threadId>`

    func testCanonicalT3SessionPreservesOwnerAndSubagentAsyncQuestionsAndHostVisitEvidence() async throws {
        let root = try makeSandbox()
        let dbPath = root.appendingPathComponent("statev2.sqlite").path
        try createT3Fixture(at: dbPath, envRoot: root)

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        func exec(_ sql: String) {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        }
        exec("""
            CREATE TABLE orchestration_v2_projection_runs (
                run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT,
                status TEXT NOT NULL
            );
            CREATE TABLE orchestration_v2_projection_nodes (node_id TEXT PRIMARY KEY, thread_id TEXT, run_id TEXT);
            CREATE TABLE orchestration_v2_projection_runtime_requests (
                runtime_request_id TEXT PRIMARY KEY, thread_id TEXT, node_id TEXT, kind TEXT, status TEXT,
                created_at TEXT, resolved_at TEXT, payload_json TEXT
            );
            INSERT INTO orchestration_v2_projection_runs VALUES
                ('run-owner', 't3-main', 'pt-main-new', 2, NULL, 'running'),
                ('run-sub', 'thread:delegated-task:1', 'pt-sub-1', 1, NULL, 'running');
            INSERT INTO orchestration_v2_projection_nodes VALUES
                ('node-owner', 't3-main', 'run-owner'),
                ('node-sub', 'thread:delegated-task:1', 'run-sub');
            INSERT INTO orchestration_v2_projection_runtime_requests VALUES
                ('q-owner', 't3-main', 'node-owner', 'user_input', 'pending', '2026-12-30T12:00:05Z', NULL,
                 '{"responseCapability":{"type":"message"}}');
            """)

        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:05:00Z"))
        let clock = SessionMonitorReminderClock()
        clock.now = now
        let router = RecordingJumpRouter()
        let (store, _, _) = makeT3Store(root: root, router: router, clock: clock, nowProvider: { now })

        // 1. Direct owner with canonical ID `t3:t3-main` MUST receive its owner-level T3 async question!
        let mainWorking = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-main-new",
            harness: .codex,
            state: .working,
            cwd: "/tmp/main-repo",
            title: "Main",
            updatedAt: "2026-12-30T12:00:00Z"
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:10Z", sessions: [mainWorking]))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
        XCTAssertEqual(store.pendingCount, 1, "Owner async question must attach even though session.id is canonical t3:t3-main")
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-main"])
        XCTAssertEqual(store.sessions.first?.pendingHostQuestions.map(\.blockerId), ["t3:q-owner"])

        // 2. Surviving subagent also asks a question -> BOTH owner + subagent questions aggregate under `t3:t3-main`
        exec("""
            INSERT INTO orchestration_v2_projection_runtime_requests VALUES
                ('q-sub', 'thread:delegated-task:1', 'node-sub', 'user_input', 'pending', '2026-12-30T12:01:05Z', NULL,
                 '{"responseCapability":{"type":"message"}}');
            """)
        let subWorking = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-sub-1",
            harness: .codex,
            state: .working,
            cwd: "/tmp/wt-sub-1",
            title: "Sub 1",
            updatedAt: "2026-12-30T12:01:00Z"
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:01:10Z", sessions: [mainWorking, subWorking]))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
        XCTAssertEqual(Set(store.sessions.first?.pendingHostQuestions.compactMap(\.blockerId) ?? []), ["t3:q-owner", "t3:q-sub"])

        // Activating Attention Queue jumps back to parent thread `t3code://threads/env-canon/t3-main`
        let activated = store.activateNextAttentionSession()
        XCTAssertEqual(activated?.id, "t3:t3-main")
        await SessionMonitorTestSupport.waitUntil { !router.snapshotJumpedSessions().isEmpty }
        XCTAssertEqual(router.snapshotJumpedSessions().last?.externalLink, "t3code://threads/env-canon/t3-main")

        // 3. When parent unloads into temporary proxy, ONLY surviving subagent questions appear (never owner-only questions)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:01:20Z", sessions: [subWorking]))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
        XCTAssertEqual(store.sessions.first?.pendingHostQuestions.map(\.blockerId), ["t3:q-sub"])

        // 4. Resolve questions, owner finishes, and T3 host visit (via completionEvidenceBySessionID) acknowledges completion!
        exec("""
            UPDATE orchestration_v2_projection_runtime_requests SET status = 'resolved', resolved_at = '2026-12-30T12:02:00Z';
            UPDATE orchestration_v2_projection_runs SET status = 'completed', completed_at = '2026-12-30T12:02:00Z'
            WHERE run_id = 'run-owner';
            """)
        let mainDone = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-main-new",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/main-repo",
            title: "Main",
            updatedAt: "2026-12-30T12:02:00Z",
            turnGeneration: 1
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:02:05Z", sessions: [mainDone]))
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.sessions.first?.boundT3Run?.id, "run-owner", "Host completion evidence must bind T3 run under canonical session ID")

        exec("""
            UPDATE orchestration_v2_projection_threads
            SET payload_json = json_set(payload_json, '$.lastVisitedAt', '2026-12-30T12:03:00Z')
            WHERE thread_id = 't3-main';
            """)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:03:05Z", sessions: [mainDone]))
        XCTAssertEqual(store.finishedCount, 0, "Host visit evidence must acknowledge canonical T3 session")
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }

    // MARK: - Slice 5: T3 integration OFF <-> ON degradation & restoration with selection and orphan subagent continuity

    func testDisablingAndReenablingT3IntegrationDegradesAndRestoresCanonicalIdentityAndSelectionContinuity() throws {
        let root = try makeSandbox()
        try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:05:00Z"))
        let clock = SessionMonitorReminderClock()
        clock.now = now
        let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })

        let otherNewer = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-other",
            harness: .codex,
            state: .working,
            cwd: "/tmp/main-repo",
            title: "Other",
            updatedAt: "2026-12-30T12:04:00Z"
        )
        let mainDoneOlder = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-main-new",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/main-repo",
            title: "Main",
            updatedAt: "2026-12-30T12:00:00Z"
        )
        var orphanSub = SessionMonitorTestSupport.aggregate(
            id: "codex:cx-sub-1",
            harness: .codex,
            state: .working,
            cwd: "/tmp/wt-sub-1",
            title: "Delegated Subagent",
            updatedAt: "2026-12-30T12:03:00Z"
        )
        orphanSub.instances[0].role = "subagent"

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:04:00Z",
            sessions: [otherNewer, mainDoneOlder, orphanSub]
        ))
        // Note: orphanSub folds into `t3:t3-main` (making it working while subagent runs)
        // Use only direct sessions + orphan subagent not in T3 or check with subagent finished:
        var independentOrphan = SessionMonitorTestSupport.aggregate(
            id: "codex:orphan-unlinked",
            harness: .codex,
            state: .working,
            cwd: "/tmp/wt-orphan",
            title: "Orphan Subagent",
            updatedAt: "2026-12-30T12:03:00Z"
        )
        independentOrphan.instances[0].role = "subagent"

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:04:00Z",
            sessions: [otherNewer, mainDoneOlder, independentOrphan]
        ))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-other", "t3:t3-main"])

        // Select the second card (`t3:t3-main`) and acknowledge it
        store.selectSession("t3:t3-main", acknowledge: true)
        XCTAssertEqual(store.selectedID, "t3:t3-main")
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertTrue(store.attentionQueue.isEmpty)

        // Disable T3 integration -> degrades smoothly to native monitor IDs, keeps selection on main & suppresses orphan subagent
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
        XCTAssertEqual(store.sessions.map(\.id), ["codex:cx-other", "codex:cx-main-new"])
        XCTAssertEqual(store.selectedID, "codex:cx-main-new", "Selection must follow the same session across T3 OFF degradation")
        XCTAssertEqual(store.finishedCount, 0, "Accepted state must survive T3 OFF degradation")
        XCTAssertTrue(store.attentionQueue.isEmpty)

        // Re-enable T3 integration -> seamlessly restores canonical `t3:<threadId>` and preserves selection
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-other", "t3:t3-main"])
        XCTAssertEqual(store.selectedID, "t3:t3-main", "Selection must follow the same session across T3 ON restoration")
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertTrue(store.attentionQueue.isEmpty)

        // Repeated identical heartbeat snapshots on canonical T3 sessions must be a pure no-op (zero spurious diffs)
        var updates = 0
        store.didUpdate = { updates += 1 }
        let steady = MonitorSnapshot(
            capturedAt: "2026-12-30T12:04:00Z",
            sessions: [otherNewer, mainDoneOlder, independentOrphan]
        )
        store.ingestSnapshot(steady)
        updates = 0
        for _ in 0..<3 {
            store.ingestSnapshot(steady)
        }
        XCTAssertEqual(updates, 0, "Repeated identical snapshots for canonical T3 sessions must not trigger spurious board updates")
    }
}
