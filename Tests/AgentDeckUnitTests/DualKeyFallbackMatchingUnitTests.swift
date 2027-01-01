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
final class DualKeyFallbackMatchingUnitTests: XCTestCase {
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

    // MARK: - Slice 1: Dual-key Anchor matching (normal, multi-instance merge, parent-unloaded proxy)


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


    // MARK: - Slice 3a: Bidirectional read watermark inheritance & proxy error continuity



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


    // MARK: - Slice 3c: Notification dedupe across identity switches & environment isolation

}
