import AgentDeckDomain
@testable import AgentDeckRuntime
import Foundation
import SQLite3
import XCTest

@MainActor
final class DualKeyFallbackMatchingTests: XCTestCase {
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
            .appendingPathComponent("agentdeck-ticket57-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func createT3Fixture(at path: String, envRoot: URL, environmentId: String = "env-dual") throws {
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
            archived_at TEXT,
            deleted_at TEXT,
            updated_at TEXT,
            payload_json TEXT
        );
        CREATE TABLE orchestration_v2_projection_provider_threads (
            id TEXT PRIMARY KEY,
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
            ('t3-main', 'proj-main', 'Main Thread', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":null,"relationshipToParent":null,"rootThreadId":"t3-main"}}'),
            ('t3-other', 'proj-main', 'Other Thread', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":null,"relationshipToParent":null,"rootThreadId":"t3-other"}}'),
            ('t3-fork', 'proj-main', 'Fork Thread', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"fork","rootThreadId":"t3-main"}}'),
            ('thread:delegated-task:1', 'proj-main', 'Subtask 1', NULL, NULL, '2026-12-30T12:01:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"subagent","rootThreadId":"t3-main"},"worktreePath":"/tmp/wt-sub-1"}'),
            ('thread:delegated-task:2', 'proj-main', 'Subtask 2', NULL, NULL, '2026-12-30T12:02:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"subagent","rootThreadId":"t3-main"},"worktreePath":"/tmp/wt-sub-2"}');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('pt-main-old', 't3-main', 'cx-main-old', 'codex', 1, '2026-12-30T11:50:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-old"}}'),
            ('pt-main-new', 't3-main', 'cx-main-new', 'codex', 2, '2026-12-30T12:00:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-new"}}'),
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
            hostResolver: HostResolver(t3Host: t3Host, nowProvider: nowProvider),
            hostRouter: router
        )
        if let clock {
            store.reminderClock = clock
        }
        return (store, prefsStore, prefsURL)
    }

    // MARK: - Slice 1: Dual-key Anchor matching (normal, multi-instance merge, parent-unloaded proxy)

    func testPinnedSessionAnchorsFallbackAcrossCanonicalNativeRotatedAndMergedKeysWithoutRewritingDisk() async throws {
        let root = try makeSandbox()
        try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)

        let legacyPrefixedAnchor = DeckAnchor(
            label: "LegacyPrefixed",
            target: .session(sessionId: "codex:cx-main-new", titleHint: "Main Thread"),
            indicatorKey: .numpad1
        )
        let legacyBareAnchor = DeckAnchor(
            label: "LegacyBare",
            target: .session(sessionId: "cx-main-new", titleHint: "Main Thread"),
            indicatorKey: .numpad2
        )
        let legacyRotatedAnchor = DeckAnchor(
            label: "LegacyRotated",
            target: .session(sessionId: "codex:cx-main-old", titleHint: "Main Thread"),
            indicatorKey: .numpad3
        )
        let canonicalAnchor = DeckAnchor(
            label: "CanonicalT3",
            target: .session(sessionId: "t3:t3-main", titleHint: "Main Thread"),
            indicatorKey: .numpad4
        )
        let mergedSubagentPrefixedAnchor = DeckAnchor(
            label: "MergedSubPrefixed",
            target: .session(sessionId: "agy:agy-sub-2", titleHint: "Subtask 2"),
            indicatorKey: .numpad5
        )
        let mergedSubagentBareAnchor = DeckAnchor(
            label: "MergedSubBare",
            target: .session(sessionId: "agy-sub-2", titleHint: "Subtask 2"),
            indicatorKey: .numpad6
        )
        let forkAnchor = DeckAnchor(
            label: "ForkOnly",
            target: .session(sessionId: "codex:cx-fork", titleHint: "Fork Thread"),
            indicatorKey: .numpad7
        )

        var initialPrefs = DeckPreferences(projects: [])
        initialPrefs.anchors = [
            legacyPrefixedAnchor,
            legacyBareAnchor,
            legacyRotatedAnchor,
            canonicalAnchor,
            mergedSubagentPrefixedAnchor,
            mergedSubagentBareAnchor,
            forkAnchor
        ]
        let prefsURL = root.appendingPathComponent("preferences.json")
        try PreferenceStore(url: prefsURL, writeMode: .synchronous).saveSynchronously(initialPrefs)
        let originalDiskBytes = try Data(contentsOf: prefsURL)

        let router = RecordingJumpRouter()
        let (store, _, _) = makeT3Store(root: root, router: router)

        // 1. Normal direct parent state
        let parentWorking = TestSupport.aggregate(
            id: "codex:cx-main-new",
            harness: .codex,
            state: .working,
            cwd: "/tmp/main-repo",
            title: "Main",
            updatedAt: "2026-12-30T12:00:00Z"
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [parentWorking]))
        let normalSession = try XCTUnwrap(store.sessions.first)

        for anchor in [legacyPrefixedAnchor, legacyBareAnchor, legacyRotatedAnchor, canonicalAnchor] {
            XCTAssertEqual(store.primarySession(for: anchor)?.id, normalSession.id, "Anchor \(anchor.label) should match normal T3 session")
            XCTAssertEqual(
                store.surfaceSnapshot.keyIndicators[try XCTUnwrap(anchor.indicatorKey)],
                .state(.working),
                "Key indicator for \(anchor.label) should light up working"
            )
            XCTAssertTrue(
                store.surfaceSnapshot.anchorLabelsBySessionID[normalSession.id, default: []].contains(anchor.label),
                "Anchor badge \(anchor.label) should appear on session"
            )
            let outcome = await store.activateAnchor(anchor)
            XCTAssertEqual(outcome?.didJump, true)
            XCTAssertEqual(router.snapshotJumpedSessions().last?.externalLink, "t3code://threads/env-dual/t3-main")
        }
        XCTAssertNil(store.primarySession(for: forkAnchor), "Fork anchor must not match main thread")
        XCTAssertNil(store.surfaceSnapshot.keyIndicators[.numpad7])

        // 2. Multi-instance merge (rotated old direct + current direct + active subagent waiting_input)
        let oldRotatedEnded = TestSupport.aggregate(
            id: "codex:cx-main-old",
            harness: .codex,
            state: .finished,
            lifecycle: .ended,
            reason: "turn_completed",
            cwd: "/tmp/main-repo",
            title: "Main Old",
            updatedAt: "2026-12-30T11:50:00Z"
        )
        let sub2Waiting = TestSupport.aggregate(
            id: "agy:agy-sub-2",
            harness: .agy,
            state: .waitingInput,
            reason: "permission_approval",
            cwd: "/tmp/wt-sub-2",
            title: "Sub 2",
            updatedAt: "2026-12-30T12:02:00Z",
            blockerSummary: "Need approval"
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:02:00Z",
            sessions: [oldRotatedEnded, parentWorking, sub2Waiting]
        ))
        XCTAssertEqual(store.sessions.count, 1)
        let mergedSession = try XCTUnwrap(store.sessions.first)
        for anchor in [
            legacyPrefixedAnchor, legacyBareAnchor, legacyRotatedAnchor,
            canonicalAnchor, mergedSubagentPrefixedAnchor, mergedSubagentBareAnchor
        ] {
            XCTAssertEqual(store.primarySession(for: anchor)?.id, mergedSession.id, "Anchor \(anchor.label) should match merged session")
            XCTAssertEqual(
                store.surfaceSnapshot.keyIndicators[try XCTUnwrap(anchor.indicatorKey)],
                .state(.waitingInput),
                "Key indicator for \(anchor.label) should reflect merged waiting_input state"
            )
            XCTAssertTrue(
                store.surfaceSnapshot.anchorLabelsBySessionID[mergedSession.id, default: []].contains(anchor.label)
            )
        }

        // 3. Parent-unloaded temporary proxy (only subagents present in snapshot; parent absent!)
        let sub1Working = TestSupport.aggregate(
            id: "codex:cx-sub-1",
            harness: .codex,
            state: .working,
            cwd: "/tmp/wt-sub-1",
            title: "Sub 1",
            updatedAt: "2026-12-30T12:01:00Z"
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:03:00Z",
            sessions: [sub1Working, sub2Waiting]
        ))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
        let proxySession = try XCTUnwrap(store.sessions.first)
        for anchor in [
            legacyPrefixedAnchor, legacyBareAnchor, legacyRotatedAnchor,
            canonicalAnchor, mergedSubagentPrefixedAnchor, mergedSubagentBareAnchor
        ] {
            XCTAssertEqual(store.primarySession(for: anchor)?.id, proxySession.id, "Anchor \(anchor.label) must stay online during temporary proxy")
            XCTAssertEqual(
                store.surfaceSnapshot.keyIndicators[try XCTUnwrap(anchor.indicatorKey)],
                .state(.waitingInput),
                "Key indicator for \(anchor.label) must stay lit during temporary proxy"
            )
            XCTAssertTrue(
                store.surfaceSnapshot.anchorLabelsBySessionID[proxySession.id, default: []].contains(anchor.label)
            )
            router.clear()
            let outcome = await store.activateAnchor(anchor)
            XCTAssertEqual(outcome?.didJump, true)
            XCTAssertEqual(router.snapshotJumpedSessions().last?.externalLink, "t3code://threads/env-dual/t3-main")
        }
        XCTAssertNil(store.primarySession(for: forkAnchor))

        // Verify cold start directly into parent-unloaded temporary proxy also resolves legacy native anchors
        let (coldStore, _, _) = makeT3Store(root: root, router: router)
        coldStore.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:03:00Z",
            sessions: [sub1Working]
        ))
        XCTAssertEqual(coldStore.sessions.map(\.id), ["t3:t3-main"])
        XCTAssertEqual(coldStore.primarySession(for: legacyPrefixedAnchor)?.id, "t3:t3-main")
        XCTAssertEqual(coldStore.primarySession(for: legacyBareAnchor)?.id, "t3:t3-main")
        XCTAssertEqual(coldStore.primarySession(for: legacyRotatedAnchor)?.id, "t3:t3-main")
        XCTAssertEqual(coldStore.surfaceSnapshot.keyIndicators[.numpad1], .state(.working))

        // Non-destructive read invariant: preferences.json on disk must remain byte-for-byte unchanged
        XCTAssertEqual(try Data(contentsOf: prefsURL), originalDiskBytes)
    }

    func testPinnedSessionAnchorPrefersExactSessionIDOverFallbackMatch() throws {
        let exact = DeckSession(
            sessionId: "shared-id",
            nativeSessionId: "exact-native",
            harness: .codex,
            state: .working,
            updatedAt: "2026-12-30T12:00:00Z"
        )
        let fallbackOnly = DeckSession(
            sessionId: "codex:shared-id",
            nativeSessionId: "shared-id",
            harness: .codex,
            state: .waitingInput,
            updatedAt: "2026-12-30T12:01:00Z"
        )
        let anchor = DeckAnchor(
            label: "Pinned",
            target: .session(sessionId: "shared-id", titleHint: nil),
            indicatorKey: .numpad1
        )
        let coordinator = AnchorCoordinator()
        XCTAssertEqual(coordinator.matchingSessions(for: anchor, in: [fallbackOnly, exact]).map(\.id), ["shared-id"])
        XCTAssertEqual(coordinator.primarySession(for: anchor, in: [fallbackOnly, exact])?.id, "shared-id")
        let metadata = coordinator.surfaceMetadata(
            anchors: [anchor],
            attentionIndicatorKey: nil,
            sessions: [fallbackOnly, exact],
            attentionQueue: [fallbackOnly]
        )
        XCTAssertEqual(metadata.indicators[.numpad1], .state(.working))
        XCTAssertEqual(metadata.labelsBySessionID["shared-id"], ["Pinned"])
        XCTAssertNil(metadata.labelsBySessionID["codex:shared-id"])
    }

    // MARK: - Slice 2: Dual-key Favorites (sorting, Display Surfaces, toggle cleanup)

    func testLegacyAndCanonicalFavoritesSortProjectAndCleanUpLegacyKeysOnToggle() throws {
        let root = try makeSandbox()
        try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)

        // Preset legacy native keys on disk (rotated prefixed + bare native)
        var initialPrefs = DeckPreferences(projects: [])
        initialPrefs.favorites = ["codex:cx-main-old", "cx-main-new"]
        let prefsURL = root.appendingPathComponent("preferences.json")
        try PreferenceStore(url: prefsURL, writeMode: .synchronous).saveSynchronously(initialPrefs)
        let originalDiskBytes = try Data(contentsOf: prefsURL)

        let (store, _, _) = makeT3Store(root: root)

        let otherNewer = TestSupport.aggregate(
            id: "codex:cx-other",
            harness: .codex,
            state: .working,
            cwd: "/tmp/main-repo",
            title: "Other",
            updatedAt: "2026-12-30T12:05:00Z"
        )
        let forkWorking = TestSupport.aggregate(
            id: "codex:cx-fork",
            harness: .codex,
            state: .working,
            cwd: "/tmp/main-repo",
            title: "Fork",
            updatedAt: "2026-12-30T12:04:00Z"
        )
        let mainOlder = TestSupport.aggregate(
            id: "codex:cx-main-new",
            harness: .codex,
            state: .working,
            cwd: "/tmp/main-repo",
            title: "Main",
            updatedAt: "2026-12-30T12:00:00Z"
        )

        // 1. Normal state: older favorited T3 session sorts ahead of newer peer & projects isFavorite on all surfaces
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:05:00Z",
            sessions: [otherNewer, forkWorking, mainOlder]
        ))
        XCTAssertEqual(store.sessions.first?.id, "t3:t3-main", "Legacy-favorited session must sort first")
        store.prioritize()
        XCTAssertEqual(store.sessions.first?.id, "t3:t3-main", "prioritize() must also respect legacy favorites")
        let normalMain = try XCTUnwrap(store.sessions.first)
        XCTAssertTrue(store.surfaceSnapshot.projectedItems.first(where: { $0.id == normalMain.id })?.isFavorite == true)
        XCTAssertTrue(store.surfaceSnapshot.projectedItem(for: normalMain).isFavorite)
        XCTAssertTrue(store.dashboardSurface.items.first(where: { $0.id == normalMain.id })?.isFavorite == true)
        XCTAssertFalse(store.surfaceSnapshot.projectedItems.first(where: { $0.id == "t3:t3-other" })?.isFavorite ?? true)
        XCTAssertFalse(store.surfaceSnapshot.projectedItems.first(where: { $0.id == "t3:t3-fork" })?.isFavorite ?? true)
        XCTAssertEqual(try Data(contentsOf: prefsURL), originalDiskBytes, "Reading legacy favorites must not rewrite preferences.json")

        // 2. Multi-instance merge (with waiting_input so it enters projectedAttentionItems)
        let sub2Waiting = TestSupport.aggregate(
            id: "agy:agy-sub-2",
            harness: .agy,
            state: .waitingInput,
            reason: "permission_approval",
            cwd: "/tmp/wt-sub-2",
            title: "Sub 2",
            updatedAt: "2026-12-30T12:02:00Z",
            blockerSummary: "Approve"
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:05:00Z",
            sessions: [otherNewer, mainOlder, sub2Waiting]
        ))
        XCTAssertEqual(store.sessions.first?.id, "t3:t3-main")
        XCTAssertTrue(store.surfaceSnapshot.projectedAttentionItems.first(where: { $0.id == "t3:t3-main" })?.isFavorite == true)

        // 3. Parent-unloaded temporary proxy (only sub-1 working, older than otherNewer)
        let sub1Working = TestSupport.aggregate(
            id: "codex:cx-sub-1",
            harness: .codex,
            state: .working,
            cwd: "/tmp/wt-sub-1",
            title: "Sub 1",
            updatedAt: "2026-12-30T12:01:00Z"
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:05:00Z",
            sessions: [otherNewer, sub1Working]
        ))
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main", "t3:t3-other"])
        let proxyMain = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-main" })
        XCTAssertTrue(store.surfaceSnapshot.projectedItems.first(where: { $0.id == "t3:t3-main" })?.isFavorite == true)
        XCTAssertTrue(store.surfaceSnapshot.projectedItem(for: proxyMain).isFavorite)
        XCTAssertTrue(store.dashboardSurface.items.first(where: { $0.id == "t3:t3-main" })?.isFavorite == true)

        // 4. Unfavorite on matched proxy: MUST clear ALL legacy native keys so no ghost star remains!
        store.toggleFavorite(proxyMain)
        XCTAssertTrue(store.preferences.favorites.isEmpty, "Unfavoriting must remove all matching legacy keys")
        XCTAssertFalse(store.surfaceSnapshot.projectedItems.first(where: { $0.id == "t3:t3-main" })?.isFavorite ?? true)
        XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-other", "t3:t3-main"])

        // Reload from disk to verify no ghost star returns
        let (reopenedAfterUnfav, _, _) = makeT3Store(root: root)
        reopenedAfterUnfav.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:05:00Z",
            sessions: [otherNewer, mainOlder]
        ))
        XCTAssertEqual(reopenedAfterUnfav.sessions.map(\.id), ["t3:t3-other", "t3:t3-main"])
        XCTAssertFalse(reopenedAfterUnfav.surfaceSnapshot.projectedItems.first(where: { $0.id == "t3:t3-main" })?.isFavorite ?? true)

        // 5. Re-favorite on direct session -> writes canonical t3:<threadId> and matches both normal & proxy states!
        let directMain = try XCTUnwrap(reopenedAfterUnfav.sessions.first { $0.id == "t3:t3-main" })
        reopenedAfterUnfav.toggleFavorite(directMain)
        XCTAssertEqual(reopenedAfterUnfav.preferences.favorites, ["t3:t3-main"])
        XCTAssertEqual(reopenedAfterUnfav.sessions.first?.id, "t3:t3-main")
        XCTAssertTrue(reopenedAfterUnfav.surfaceSnapshot.projectedItems.first(where: { $0.id == "t3:t3-main" })?.isFavorite == true)

        // Transition back to temporary proxy -> canonical favorite still matches and sorts first
        reopenedAfterUnfav.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:06:00Z",
            sessions: [otherNewer, sub1Working]
        ))
        XCTAssertEqual(reopenedAfterUnfav.sessions.first?.id, "t3:t3-main")
        XCTAssertTrue(reopenedAfterUnfav.surfaceSnapshot.projectedItems.first(where: { $0.id == "t3:t3-main" })?.isFavorite == true)
    }

    // MARK: - Slice 3a: Bidirectional read watermark inheritance & proxy error continuity

    func testCanonicalAndLegacyBareReadWatermarksSuppressUnseenResultsWithoutRewritingDisk() throws {
        // Part A: Canonical `t3:t3-main` acknowledged record on disk -> live direct session AND T3-disabled session inherit it
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)

            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            let canonicalJSON = """
            {
              "t3:t3-main": {
                "state": "finished",
                "stateSince": "2026-12-30T12:00:00Z",
                "turnGeneration": 1,
                "rootInstanceId": "codex:cx-main-new",
                "hostThreadId": "t3-main",
                "owner": { "harness": "codex", "isFork": false },
                "errorHost": { "t3": { "environment": "env-dual", "source": "t3-main" } }
              }
            }
            """
            let originalBytes = Data(canonicalJSON.utf8)
            try originalBytes.write(to: readStateURL)

            let clock = TestReminderClock()
            clock.now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:05:00Z"))
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: {
                DeckSession.parseISO8601("2026-12-30T12:05:00Z")!
            })
            var transitions: [DeckSession] = []
            store.didTransition = { transitions.append($0) }

            let mainDone = TestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:00:00Z"
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [mainDone]))
            XCTAssertEqual(store.finishedCount, 0, "Canonical t3:t3-main watermark must suppress unseen finished on live native session")
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(store.sessions.first?.displayState, .finished)
            XCTAssertEqual(store.sessions.first?.hasUnseenFinished, false)
            XCTAssertTrue(transitions.isEmpty)

            // Disable T3 integration -> degrades to statusOnly native session, MUST STILL inherit canonical watermark!
            XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
            XCTAssertEqual(store.finishedCount, 0, "Disabling T3 must not revive an already-accepted canonical completion")
            XCTAssertTrue(store.attentionQueue.isEmpty)

            // Re-enable T3 integration -> still accepted
            XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
            XCTAssertEqual(store.finishedCount, 0)
            XCTAssertTrue(store.attentionQueue.isEmpty)

            // Read-state JSON on disk must remain byte-for-byte untouched (zero destructive migration)
            store.flushPersistence()
            XCTAssertEqual(try Data(contentsOf: readStateURL), originalBytes)

            // Fork at the exact same completion timestamp must NOT inherit main thread's watermark
            let forkDone = TestSupport.aggregate(
                id: "codex:cx-fork",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Fork",
                updatedAt: "2026-12-30T12:00:00Z"
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [mainDone, forkDone]))
            XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-fork"])
        }

        // Part B: Pre-ADR-0008 bare native key watermark on disk (no rootInstanceId / hostThreadId)
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)

            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            let bareLegacyJSON = """
            {
              "cx-main-new": {
                "state": "finished",
                "stateSince": "2026-12-30T12:00:00Z",
                "turnGeneration": 1
              }
            }
            """
            let originalBytes = Data(bareLegacyJSON.utf8)
            try originalBytes.write(to: readStateURL)

            let clock = TestReminderClock()
            clock.now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:05:00Z"))
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: {
                DeckSession.parseISO8601("2026-12-30T12:05:00Z")!
            })

            let mainDone = TestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:00:00Z"
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [mainDone]))
            XCTAssertEqual(store.finishedCount, 0, "Bare legacy native watermark must suppress unseen finished")
            XCTAssertTrue(store.attentionQueue.isEmpty)
            store.flushPersistence()
            XCTAssertEqual(try Data(contentsOf: readStateURL), originalBytes)
        }
    }

    func testReadDelegatedErrorAndParentAcceptanceSurviveDirectToTemporaryProxyRoundTrip() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))
        let mainDone = TestSupport.aggregate(
            id: "codex:cx-main-new",
            harness: .codex,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/main-repo",
            title: "Main",
            updatedAt: "2026-12-30T12:00:00Z"
        )
        let sub2Error = TestSupport.aggregate(
            id: "agy:agy-sub-2",
            harness: .agy,
            state: .error,
            reason: "runtime_error",
            cwd: "/tmp/wt-sub-2",
            title: "Sub 2",
            updatedAt: "2026-12-30T12:05:00Z",
            errorMessage: "worker failed"
        )

        // Direction A: Read worker error while direct parent is present -> parent unloads into proxy -> must NOT re-alert
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
            var errorAlerts: [String] = []
            store.didTransition = { if $0.displayState == .error { errorAlerts.append($0.id) } }

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [mainDone]))
            store.acknowledgeSession("t3:t3-main")
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [mainDone, sub2Error]))
            XCTAssertEqual(store.errorCount, 1)
            XCTAssertEqual(errorAlerts.count, 1)

            store.acknowledgeSession("t3:t3-main")
            XCTAssertEqual(store.errorCount, 0)
            XCTAssertTrue(store.attentionQueue.isEmpty)

            // Parent unloads -> temporary proxy `t3:t3-main` shows the same already-read worker error
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:00Z", sessions: [sub2Error]))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.sessions.first?.displayState, .error)
            XCTAssertEqual(store.errorCount, 0, "Already-read worker error must not re-alert when switching to temporary proxy")
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(errorAlerts.count, 1)
        }

        // Direction B: Read worker error while on temporary proxy -> parent returns -> worker error stays read & parent acceptance preserved!
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [mainDone]))
            store.acknowledgeSession("t3:t3-main")
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [sub2Error]))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.errorCount, 1)

            store.acknowledgeSession("t3:t3-main")
            XCTAssertEqual(store.errorCount, 0)

            // Parent returns alongside worker error -> direct parent MUST surface (not dropped!) and worker error stays read
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:00Z", sessions: [mainDone, sub2Error]))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-new")
            XCTAssertEqual(store.errorCount, 0, "Worker error acknowledged on proxy must remain read when parent returns")
            XCTAssertTrue(store.attentionQueue.isEmpty)

            // Worker disappears -> parent remains visible and its earlier acceptance MUST still hold
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:07:00Z", sessions: [mainDone]))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.sessions.first?.rootInstanceId, "codex:cx-main-new")
            XCTAssertEqual(store.finishedCount, 0, "Acknowledging proxy worker error must not undo parent's earlier acceptance")
            XCTAssertTrue(store.attentionQueue.isEmpty)
        }
    }

    // MARK: - Slice 3b: ADR-0008 canonical/legacy saved results, host reconciliation & alias retirement

    private func canonicalUnreadResultJSON(
        recordKey: String = "t3:t3-main",
        rootInstanceId: String = "codex:cx-main-new",
        threadId: String = "t3-main",
        environment: String = "env-dual",
        stateSince: String = "2026-12-30T12:00:00Z"
    ) -> Data {
        let json = """
        {
          "\(recordKey)": {
            "result": {
              "watermark": {
                "state": "finished",
                "stateSince": "\(stateSince)",
                "turnGeneration": 1,
                "rootInstanceId": "\(rootInstanceId)",
                "hostThreadId": "\(threadId)",
                "owner": { "harness": "codex", "isFork": false },
                "errorHost": { "t3": { "environment": "\(environment)", "source": "\(threadId)" } }
              }
            }
          }
        }
        """
        return Data(json.utf8)
    }

    func testCanonicalSavedResultReminderReconcilesHostVisitsRetiresOnNewTurnAndSyncsAliasAcknowledgement() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:05:00Z"))

        // 1. Empty startup restores canonical t3:t3-main reminder, matches legacy Anchor/Favorite, and clears on T3 host visit
        do {
            let root = try makeSandbox()
            let dbPath = root.appendingPathComponent("statev2.sqlite").path
            try createT3Fixture(at: dbPath, envRoot: root)

            let prefsURL = root.appendingPathComponent("preferences.json")
            var initialPrefs = DeckPreferences(projects: [])
            let legacyAnchor = DeckAnchor(
                label: "LegacyPin",
                target: .session(sessionId: "codex:cx-main-new", titleHint: "Main Thread"),
                indicatorKey: .numpad1
            )
            initialPrefs.anchors = [legacyAnchor]
            initialPrefs.favorites = ["codex:cx-main-new"]
            try PreferenceStore(url: prefsURL, writeMode: .synchronous).saveSynchronously(initialPrefs)

            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            try canonicalUnreadResultJSON().write(to: readStateURL)

            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: []))

            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.finishedCount, 1)
            let reminder = try XCTUnwrap(store.sessions.first)
            XCTAssertEqual(reminder.nativeSessionId, "cx-main-new")
            XCTAssertEqual(reminder.externalLink, "t3code://threads/env-dual/t3-main")
            XCTAssertEqual(store.primarySession(for: legacyAnchor)?.id, "t3:t3-main")
            XCTAssertEqual(store.surfaceSnapshot.keyIndicators[.numpad1], .state(.finished))
            XCTAssertTrue(store.surfaceSnapshot.projectedItems.first?.isFavorite == true)

            // User visits t3-main in T3 after completion -> host reconciliation clears canonical reminder!
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(db, """
                UPDATE orchestration_v2_projection_threads
                SET payload_json = json_set(payload_json, '$.lastVisitedAt', '2026-12-30T12:02:00Z')
                WHERE thread_id = 't3-main';
                """, nil, nil, nil), SQLITE_OK)
            sqlite3_close(db)

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: []))
            XCTAssertTrue(store.sessions.isEmpty, "Host visit in T3 must reconcile and clear canonical t3:t3-main reminder")
            XCTAssertEqual(store.finishedCount, 0)
            XCTAssertTrue(store.attentionQueue.isEmpty)
        }

        // 2. Live native session arrival + acknowledgement must also clear canonical alias so empty snapshot does NOT resurrect it
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)

            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            try canonicalUnreadResultJSON().write(to: readStateURL)

            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })

            let mainDone = TestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:00:00Z"
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [mainDone]))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.finishedCount, 1)

            store.acknowledgeSession("t3:t3-main")
            XCTAssertEqual(store.finishedCount, 0)
            XCTAssertTrue(store.attentionQueue.isEmpty)

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:00Z", sessions: []))
            XCTAssertTrue(store.sessions.isEmpty, "Acknowledging live native session must prevent canonical alias reminder resurrection")
            XCTAssertEqual(store.finishedCount, 0)

            store.flushPersistence()
            let (reopened, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
            reopened.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:06:00Z", sessions: []))
            XCTAssertTrue(reopened.sessions.isEmpty)
        }

        // 3. New turn on same root during host index gap / T3 disabled retires canonical t3:t3-main reminder
        do {
            let root = try makeSandbox()
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            try canonicalUnreadResultJSON().write(to: readStateURL)

            let clock = TestReminderClock()
            clock.now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:15:00Z"))
            let store = DeckStore(
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: nil,
                hostResolver: PassthroughHostResolver()
            )
            store.reminderClock = clock

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:10:00Z", sessions: []))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.finishedCount, 1)

            let newTurnWorking = TestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .working,
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:12:00Z",
                turnGeneration: 0
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:12:00Z", sessions: [newTurnWorking]))
            XCTAssertEqual(store.runningCount, 1)
            XCTAssertEqual(store.finishedCount, 0)

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:13:00Z", sessions: []))
            XCTAssertTrue(store.sessions.isEmpty, "New turn on the same root during T3 gap must retire canonical reminder")
        }

        // 4. Temporary proxy suppresses canonical reminder while subagent runs, then restores parent's original result
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)

            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            try canonicalUnreadResultJSON().write(to: readStateURL)

            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })

            let sub1Working = TestSupport.aggregate(
                id: "codex:cx-sub-1",
                harness: .codex,
                state: .working,
                cwd: "/tmp/wt-sub-1",
                title: "Sub 1",
                updatedAt: "2026-12-30T12:03:00Z"
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:03:00Z", sessions: [sub1Working]))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.runningCount, 1)
            XCTAssertEqual(store.finishedCount, 0)

            let sub1Finished = TestSupport.aggregate(
                id: "codex:cx-sub-1",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/wt-sub-1",
                title: "Sub 1",
                updatedAt: "2026-12-30T12:04:00Z"
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:04:00Z", sessions: [sub1Finished]))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])
            XCTAssertEqual(store.finishedCount, 1)
            XCTAssertEqual(store.sessions.first?.stateSince, "2026-12-30T12:00:00Z", "Subagent finish must restore parent's original result, never overwrite it")
        }

        // 5. Wrong-owner canonical key (`t3:wrong-thread`) is rejected
        do {
            let root = try makeSandbox()
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            try canonicalUnreadResultJSON(recordKey: "t3:wrong-thread").write(to: readStateURL)

            let clock = TestReminderClock()
            clock.now = now
            let store = DeckStore(
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: nil
            )
            store.reminderClock = clock
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: []))
            XCTAssertTrue(store.sessions.isEmpty, "Mismatched canonical record key must be rejected")
        }

        // 6. Dual-key coexistence on disk: acknowledged legacy native key suppresses unread canonical alias for the same turn
        do {
            let root = try makeSandbox()
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            let dualJSON = """
            {
              "codex:cx-main-new": {
                "state": "finished",
                "stateSince": "2026-12-30T12:00:00Z",
                "turnGeneration": 1,
                "rootInstanceId": "codex:cx-main-new",
                "hostThreadId": "t3-main",
                "owner": { "harness": "codex", "isFork": false },
                "errorHost": { "t3": { "environment": "env-dual", "source": "t3-main" } }
              },
              "t3:t3-main": {
                "result": {
                  "watermark": {
                    "state": "finished",
                    "stateSince": "2026-12-30T12:00:00Z",
                    "turnGeneration": 1,
                    "rootInstanceId": "codex:cx-main-new",
                    "hostThreadId": "t3-main",
                    "owner": { "harness": "codex", "isFork": false },
                    "errorHost": { "t3": { "environment": "env-dual", "source": "t3-main" } }
                  }
                }
              }
            }
            """
            try Data(dualJSON.utf8).write(to: readStateURL)

            let clock = TestReminderClock()
            clock.now = now
            let store = DeckStore(
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: nil
            )
            store.reminderClock = clock
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: []))
            XCTAssertTrue(store.sessions.isEmpty, "Acknowledged legacy key must suppress unread canonical alias for the exact same turn")
        }
    }

    // MARK: - Slice 3c: Notification dedupe across identity switches & environment isolation

    func testNotificationDedupeAcrossCanonicalPreseedProxyRoundTripAndCrossEnvironmentIsolation() throws {
        let now = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:10:00Z"))

        // Part A: Pre-seeded canonical t3:t3-main saved result prevents duplicate notification on live native session
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            try canonicalUnreadResultJSON().write(to: readStateURL)

            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
            var notified: [String] = []
            store.didTransition = { notified.append($0.stateSince) }

            let working = TestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .working,
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T11:59:00Z"
            )
            let done = TestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:00:00Z"
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T11:59:00Z", sessions: [working]))
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [done]))
            XCTAssertTrue(notified.isEmpty, "Already-observed canonical saved result must not fire a duplicate completion notification")
        }

        // Part B: Direct completion -> parent unloads to temporary proxy -> parent returns -> notifies ONCE, next turn notifies again
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
            var notified: [String] = []
            store.didTransition = { if $0.displayState == .finished { notified.append($0.stateSince) } }

            let working1 = TestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .working,
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T11:59:00Z",
                turnGeneration: 1
            )
            let done1 = TestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:00:00Z",
                turnGeneration: 1
            )
            let sub1Working = TestSupport.aggregate(
                id: "codex:cx-sub-1",
                harness: .codex,
                state: .working,
                cwd: "/tmp/wt-sub-1",
                title: "Sub 1",
                updatedAt: "2026-12-30T12:02:00Z"
            )
            let working2 = TestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .working,
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:04:00Z",
                turnGeneration: 2
            )
            let done2 = TestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:05:00Z",
                turnGeneration: 2
            )

            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T11:59:00Z", sessions: [working1]))
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [done1]))
            XCTAssertEqual(notified, ["2026-12-30T12:00:00Z"])

            // Parent unloads into temporary proxy while subagent works
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:02:00Z", sessions: [sub1Working]))
            XCTAssertEqual(store.sessions.map(\.id), ["t3:t3-main"])

            // Parent returns with the exact same completed turn -> MUST NOT re-notify!
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:03:00Z", sessions: [done1]))
            XCTAssertEqual(notified, ["2026-12-30T12:00:00Z"])

            // New turn completes -> notifies normally
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:04:00Z", sessions: [working2]))
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:05:00Z", sessions: [done2]))
            XCTAssertEqual(notified, ["2026-12-30T12:00:00Z", "2026-12-30T12:05:00Z"])
        }

        // Part C: Different T3 environment with the same threadId must NOT inherit acceptance
        do {
            let root = try makeSandbox()
            try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root, environmentId: "env-remote")
            let prefsURL = root.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: prefsURL).url
            let localEnvAckJSON = """
            {
              "t3:t3-main": {
                "state": "finished",
                "stateSince": "2026-12-30T12:00:00Z",
                "turnGeneration": 1,
                "rootInstanceId": "codex:cx-main-new",
                "hostThreadId": "t3-main",
                "owner": { "harness": "codex", "isFork": false },
                "errorHost": { "t3": { "environment": "env-local", "source": "t3-main" } }
              }
            }
            """
            try Data(localEnvAckJSON.utf8).write(to: readStateURL)

            let clock = TestReminderClock()
            clock.now = now
            let (store, _, _) = makeT3Store(root: root, clock: clock, nowProvider: { now })
            let remoteDone = TestSupport.aggregate(
                id: "codex:cx-main-new",
                harness: .codex,
                state: .finished,
                reason: "turn_completed",
                cwd: "/tmp/main-repo",
                title: "Main",
                updatedAt: "2026-12-30T12:00:00Z"
            )
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-30T12:00:00Z", sessions: [remoteDone]))
            XCTAssertEqual(store.finishedCount, 1, "Acceptance from env-local must never suppress env-remote")
        }
    }
}
