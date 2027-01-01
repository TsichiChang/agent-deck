import AgentDeckDomain
import AgentDeckRuntime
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

final class SubagentAggregationUnitTests: XCTestCase {
    private func makeSandbox() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-adr0007-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeAggregate(
        sessionId: String,
        harness: DeckHarness,
        state: DeckState,
        reason: String = "running",
        lifecycle: MonitorLifecycle = .alive,
        stateSince: String = "2026-12-30T12:00:00Z",
        updatedAt: String? = nil,
        cwd: String = "/tmp/alpha",
        groupId: String? = nil,
        parentInstanceId: String? = nil,
        role: String? = nil,
        forkedFrom: String? = nil,
        blockers: [MonitorPendingBlocker] = [],
        errorMessage: String? = nil,
        process: MonitorProcessFingerprint? = nil
    ) -> MonitorSessionAggregate {
        let effectiveUpdated = updatedAt ?? stateSince
        var counts = MonitorStateCounts.zero
        switch state {
        case .idle: counts.idle = 1
        case .working: counts.working = 1
        case .waitingInput: counts.waitingInput = 1
        case .finished: counts.finished = 1
        case .error: counts.error = 1
        case .stale: counts.stale = 1
        }
        let attention = (state == .waitingInput || state == .error || state == .stale) ? [sessionId] : []
        let instance = MonitorInstanceState(
            instanceId: sessionId,
            sessionId: sessionId,
            harness: harness,
            primaryState: state,
            reason: reason,
            lifecycle: lifecycle,
            stateSince: stateSince,
            lastSeenAt: effectiveUpdated,
            turnGeneration: 1,
            pendingBlockers: blockers,
            parentInstanceId: parentInstanceId,
            groupId: groupId,
            role: role,
            forkedFrom: forkedFrom,
            process: process,
            metadata: .init(cwd: cwd, workspaceRoot: cwd),
            errorMessage: errorMessage
        )
        return MonitorSessionAggregate(
            sessionId: sessionId,
            harness: harness,
            rootInstanceId: sessionId,
            groupId: groupId,
            aggregatedState: state,
            rootState: state,
            rootReason: reason,
            hasDegradedNodes: state == .error || state == .stale,
            countsByState: counts,
            attentionInstances: attention,
            archived: false,
            updatedAt: effectiveUpdated,
            instances: [instance]
        )
    }

    private func createT3Fixture(at path: String, envRoot: URL) throws {
        try "env-adr0007".write(to: envRoot.appendingPathComponent("environment-id"), atomically: true, encoding: .utf8)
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
        INSERT INTO projection_projects VALUES ('proj-main', 'AgentDeck', '/tmp/main-repo', NULL, NULL, '2026-12-30T12:00:00Z');
        INSERT INTO orchestration_v2_projection_threads VALUES
            ('t3-main', 'proj-main', 'Main Thread', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":null,"relationshipToParent":null,"rootThreadId":"t3-main"}}'),
            ('thread:delegated-task:1', 'proj-main', 'Subtask 1', NULL, NULL, '2026-12-30T12:01:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"subagent","rootThreadId":"t3-main"},"worktreePath":"/tmp/wt-sub-1"}'),
            ('thread:delegated-task:2', 'proj-main', 'Subtask 2', NULL, NULL, '2026-12-30T12:02:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"subagent","rootThreadId":"t3-main"},"worktreePath":"/tmp/wt-sub-2"}'),
            ('t3-fork', 'proj-main', 'Fork Thread', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"fork","rootThreadId":"t3-main"}}'),
            ('thread:subagent:fork-child', 'proj-main', 'Fork Subagent', NULL, NULL, '2026-12-30T12:01:00Z',
             '{"lineage":{"parentThreadId":"t3-fork","relationshipToParent":"subagent","rootThreadId":"t3-main"}}'),
            ('t3-archived-parent', 'proj-main', 'Archived Parent', '2026-12-30T11:00:00Z', NULL, '2026-12-30T11:00:00Z',
             '{"lineage":{"parentThreadId":null,"relationshipToParent":null,"rootThreadId":"t3-archived-parent"}}'),
            ('thread:delegated-task:archived-child', 'proj-main', 'Archived Child', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":"t3-archived-parent","relationshipToParent":"subagent","rootThreadId":"t3-archived-parent"}}'),
            ('thread:subagent:cyc-a', 'proj-main', 'Cyclic A', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":"thread:subagent:cyc-b","relationshipToParent":"subagent"}}'),
            ('thread:subagent:cyc-b', 'proj-main', 'Cyclic B', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":"thread:subagent:cyc-a","relationshipToParent":"subagent"}}'),
            ('thread:subagent:parentless', 'proj-main', 'Parentless Sub', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"relationshipToParent":"subagent"}}');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('pt-main-old', 't3-main', 'cx-main-old', 'codex', 1, '2026-12-30T11:50:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-old"}}'),
            ('pt-main-new', 't3-main', 'cx-main-new', 'codex', 2, '2026-12-30T12:00:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-new"}}'),
            ('pt-sub-1', 'thread:delegated-task:1', 'cx-sub-1', 'codex', 1, '2026-12-30T12:01:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-sub-1"}}'),
            ('pt-sub-2', 'thread:delegated-task:2', 'agy-sub-2', 'antigravity', 1, '2026-12-30T12:02:00Z',
             '{"nativeThreadRef":{"driver":"antigravity","nativeId":"agy-sub-2"}}'),
            ('pt-fork-sub', 'thread:subagent:fork-child', 'cx-fork-sub', 'codex', 1, '2026-12-30T12:01:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-fork-sub"}}'),
            ('pt-arch-sub', 'thread:delegated-task:archived-child', 'cx-arch-sub', 'codex', 1, '2026-12-30T12:00:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-arch-sub"}}'),
            ('pt-cyc-a', 'thread:subagent:cyc-a', 'cx-cyc-a', 'codex', 1, '2026-12-30T12:00:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-cyc-a"}}'),
            ('pt-parentless', 'thread:subagent:parentless', 'cx-parentless', 'codex', 1, '2026-12-30T12:00:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-parentless"}}');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    // MARK: - 1. T3 delegated & cross-harness subagents fold into owning parent Session


    // MARK: - 2. Absent parent with active T3 subagents -> single owning-thread proxy, vanishes once done


    // MARK: - 3. Multiple direct provider threads for one T3 thread deduplicate cleanly



    @MainActor
    func testTemporaryT3IndexGapDoesNotPromoteADelegateToIndependentSession() {
        let owner = makeAggregate(sessionId: "codex:owner", harness: .codex, state: .idle)
        let childID = "codex:delegate"
        let ownerHost = DeckHost.t3(.init(threadId: "owner", environmentId: "local"))
        let childHost = DeckHost.t3(.init(threadId: "owner", sourceThreadId: "delegate", environmentId: "local"))
        var engine = SessionStateEngine()
        for state in [DeckState.working, .finished, .finished] {
            let child = makeAggregate(sessionId: childID, harness: .codex, state: state,
                                      reason: state == .finished ? "turn_completed" : "running")
            let host: DeckHost = state == .working ? childHost : .statusOnly(kind: .unknownTerminal)
            let hosts = ResolvedSnapshotHosts(hostsBySessionID: [owner.sessionId: ownerHost, childID: host])
            engine.ingest(snapshot: .init(capturedAt: owner.updatedAt, sessions: [owner, child]), hosts: hosts)
            XCTAssertEqual(engine.state.sessions.map(\.id), ["t3:owner"])
            engine.ingest(snapshot: .init(capturedAt: owner.updatedAt, sessions: []))
            XCTAssertTrue(engine.state.sessions.isEmpty)
        }
        let reassigned = makeAggregate(sessionId: childID, harness: .codex, state: .working)
        let hosts = ResolvedSnapshotHosts(hostsBySessionID: [
            childID: .t3(.init(threadId: "new-owner", environmentId: "local"))
        ])
        engine.ingest(snapshot: .init(capturedAt: owner.updatedAt, sessions: [reassigned]), hosts: hosts)
        XCTAssertEqual(engine.state.sessions.map(\.id), ["t3:new-owner"])
        XCTAssertEqual(engine.state.sessions.first?.rootInstanceId, childID)
    }







    // MARK: - 4. Archived, cyclic, parentless T3 subagents & non-T3 orphan subagents are suppressed


    // MARK: - 5. Cross-harness temporary owner proxy inherits parent thread's Harness (#58)

    private func createFullSchemaT3ProxyFixture(at path: String, envRoot: URL, sqlBody: String) throws {
        try "env-proxy-harness".write(to: envRoot.appendingPathComponent("environment-id"), atomically: true, encoding: .utf8)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE projection_projects (
            project_id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            workspace_root TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            deleted_at TEXT,
            archived_at TEXT
        );
        CREATE TABLE orchestration_v2_projection_threads (
            thread_id TEXT PRIMARY KEY,
            project_id TEXT NOT NULL,
            title TEXT NOT NULL,
            default_provider TEXT,
            active_provider_thread_id TEXT,
            updated_at TEXT NOT NULL,
            archived_at TEXT,
            deleted_at TEXT,
            payload_json TEXT NOT NULL
        );
        CREATE TABLE orchestration_v2_projection_provider_threads (
            provider_thread_id TEXT PRIMARY KEY,
            thread_id TEXT NOT NULL,
            provider_session_id TEXT,
            driver TEXT,
            last_run_ordinal INTEGER,
            updated_at TEXT NOT NULL,
            payload_json TEXT NOT NULL
        );
        \(sqlBody)
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, schema, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown sqlite error"
            sqlite3_free(errMsg)
            XCTFail("SQLite fixture error: \(msg)")
        }
    }




    // MARK: - 6. Embedded monitor orphan Codex subagent suppression (#56)

    private func replayCodexMonitorSnapshots(threadId: String, threadSource: String) throws -> [MonitorSnapshot] {
        let node = try XCTUnwrap(NodeRuntimeResolver.resolve())
        let testsDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("AgentMonitorTests", isDirectory: true)
        let replay = Process()
        replay.executableURL = URL(fileURLWithPath: node.executablePath)
        replay.currentDirectoryURL = testsDir
        replay.arguments = [
            "--input-type=module",
            "-e",
            """
            import { replayCodexScans } from './fixtures/codex-scanner.mjs'
            await replayCodexScans({ threadId: '\(threadId)', threadSource: '\(threadSource)' })
            """
        ]
        let output = Pipe()
        replay.standardOutput = output
        try replay.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        replay.waitUntilExit()
        XCTAssertEqual(replay.terminationStatus, 0)
        return try data.split(separator: 10).map { try XCTUnwrap(MonitorSnapshot.decodeNDJSONLine(Data($0))) }
    }

}

private struct StaticProcessInspector: ProcessInspecting {
    let snapshots: [Int: ProcessEnvironmentSnapshot]
    func inspectProcess(pid: Int) -> ProcessEnvironmentSnapshot? { snapshots[pid] }
}
