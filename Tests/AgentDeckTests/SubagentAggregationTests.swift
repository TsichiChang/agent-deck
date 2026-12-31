import AgentDeckDomain
import AgentDeckRuntime
import Foundation
import SQLite3
import XCTest

final class SubagentAggregationTests: XCTestCase {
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

    @MainActor
    func testT3DelegatedSubagentsFoldIntoParentNeverPersistOrPoisonWithFinishedOrStale() throws {
        let root = try makeSandbox()
        let dbPath = root.appendingPathComponent("statev2.sqlite").path
        try createT3Fixture(at: dbPath, envRoot: root)

        let t3Host = T3HostAdapter(
            userdataDirectoryPath: root.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let resolver = HostResolver(t3Host: t3Host)
        let prefs = PreferenceStore(url: root.appendingPathComponent("preferences.json"))
        let store = DeckStore(
            t3Host: t3Host,
            persistence: prefs,
            defaultProject: nil,
            hostResolver: resolver
        )

        // 1. Parent is idle while Codex + AGY delegated subagents are working and waiting_input.
        //    Result: exactly 1 Session (parent), state == .waitingInput, blockers merged, no "子代理" copy.
        let blocker = MonitorPendingBlocker(
            blockerId: "b-sub-2",
            kind: "permission_approval",
            summary: "Approve subagent tool",
            toolName: "run_command"
        )
        let snap1 = MonitorSnapshot(
            capturedAt: "2026-12-30T12:02:00Z",
            sessions: [
                makeAggregate(sessionId: "codex:cx-main-new", harness: .codex, state: .idle, reason: "initialized", stateSince: "2026-12-30T12:00:00Z", cwd: "/tmp/main-repo"),
                makeAggregate(sessionId: "codex:cx-sub-1", harness: .codex, state: .working, reason: "running", stateSince: "2026-12-30T12:01:00Z", cwd: "/tmp/wt-sub-1"),
                makeAggregate(sessionId: "agy:agy-sub-2", harness: .agy, state: .waitingInput, reason: "permission_approval", stateSince: "2026-12-30T12:02:00Z", cwd: "/tmp/wt-sub-2", blockers: [blocker])
            ]
        )

        // Verify HostResolver excludes subagents from persistentHostSessionIDs
        let resolved1 = resolver.resolveHosts(for: snap1, t3Enabled: true)
        XCTAssertTrue(resolved1.persistentHostSessionIDs.contains("codex:cx-main-new"))
        XCTAssertFalse(resolved1.persistentHostSessionIDs.contains("codex:cx-sub-1"))
        XCTAssertFalse(resolved1.persistentHostSessionIDs.contains("agy:agy-sub-2"))

        store.ingestSnapshot(snap1)
        XCTAssertEqual(store.sessions.map(\.id), ["codex:cx-main-new"])
        let main1 = try XCTUnwrap(store.sessions.first)
        XCTAssertEqual(main1.title, "Main Thread")
        XCTAssertEqual(main1.state, .waitingInput)
        XCTAssertEqual(main1.pendingBlockers, [blocker])
        XCTAssertEqual(main1.summary, "Approve subagent tool")
        XCTAssertEqual(main1.externalLink, "t3code://threads/env-adr0007/t3-main")
        XCTAssertNil(main1.branchLabel)
        XCTAssertEqual(store.pendingCount, 1)
        XCTAssertEqual(store.dashboardSurface.items.count, 1)
        XCTAssertFalse((store.dashboardSurface.items.first?.subtitle ?? "").contains("子代理"))

        // 2. Blocker resolves; sub-1 finishes and unloads (`stale / process_lost`), sub-2 keeps working,
        //    while parent itself is temporarily `.finished` (dispatch turn ended).
        //    Result: merged Session stays `.working` (never premature `.finished`, never poisoned `.stale`).
        let snap2 = MonitorSnapshot(
            capturedAt: "2026-12-30T12:03:00Z",
            sessions: [
                makeAggregate(sessionId: "codex:cx-main-new", harness: .codex, state: .finished, reason: "turn_completed", stateSince: "2026-12-30T12:01:30Z", cwd: "/tmp/main-repo"),
                makeAggregate(sessionId: "codex:cx-sub-1", harness: .codex, state: .stale, reason: "process_lost", stateSince: "2026-12-30T12:02:30Z", cwd: "/tmp/wt-sub-1"),
                makeAggregate(sessionId: "agy:agy-sub-2", harness: .agy, state: .working, reason: "running", stateSince: "2026-12-30T12:02:40Z", cwd: "/tmp/wt-sub-2")
            ]
        )
        store.ingestSnapshot(snap2)
        XCTAssertEqual(store.sessions.map(\.id), ["codex:cx-main-new"])
        XCTAssertEqual(store.sessions.first?.state, .working)
        XCTAssertFalse(store.sessions.first?.hasDegradedNodes ?? true)
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertEqual(store.runningCount, 1)

        // 3. Both subagents finish/unload (one `.finished`, one `.stale`), while parent is `.working`.
        //    Result: parent stays `.working`, zero degraded nodes, zero extra finished sessions.
        let snap3 = MonitorSnapshot(
            capturedAt: "2026-12-30T12:04:00Z",
            sessions: [
                makeAggregate(sessionId: "codex:cx-main-new", harness: .codex, state: .working, reason: "running", stateSince: "2026-12-30T12:03:10Z", cwd: "/tmp/main-repo"),
                makeAggregate(sessionId: "codex:cx-sub-1", harness: .codex, state: .stale, reason: "process_lost", stateSince: "2026-12-30T12:02:30Z", cwd: "/tmp/wt-sub-1"),
                makeAggregate(sessionId: "agy:agy-sub-2", harness: .agy, state: .finished, reason: "turn_completed", stateSince: "2026-12-30T12:03:05Z", cwd: "/tmp/wt-sub-2")
            ]
        )
        store.ingestSnapshot(snap3)
        XCTAssertEqual(store.sessions.map(\.id), ["codex:cx-main-new"])
        XCTAssertEqual(store.sessions.first?.state, .working)
        XCTAssertFalse(store.sessions.first?.hasDegradedNodes ?? true)
        XCTAssertEqual(store.finishedCount, 0)

        // 4. Parent completes its final turn while ended subagent error from earlier (`12:03:30 < 12:05:00`)
        //    is already digested by parent's later completion -> parent shows `.finished` cleanly.
        let snap4 = MonitorSnapshot(
            capturedAt: "2026-12-30T12:05:00Z",
            sessions: [
                makeAggregate(sessionId: "codex:cx-main-new", harness: .codex, state: .finished, reason: "turn_completed", stateSince: "2026-12-30T12:05:00Z", cwd: "/tmp/main-repo"),
                makeAggregate(sessionId: "codex:cx-sub-1", harness: .codex, state: .error, reason: "runtime_error", lifecycle: .ended, stateSince: "2026-12-30T12:03:30Z", cwd: "/tmp/wt-sub-1", errorMessage: "old child failure")
            ]
        )
        store.ingestSnapshot(snap4)
        XCTAssertEqual(store.sessions.map(\.id), ["codex:cx-main-new"])
        XCTAssertEqual(store.sessions.first?.state, .finished)
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.errorCount, 0)

        // 5. An undigested ended child error newer than parent's completion (`12:05:30 > 12:05:00`) bubbles up as `.error`.
        let snap5 = MonitorSnapshot(
            capturedAt: "2026-12-30T12:05:30Z",
            sessions: [
                makeAggregate(sessionId: "codex:cx-main-new", harness: .codex, state: .finished, reason: "turn_completed", stateSince: "2026-12-30T12:05:00Z", cwd: "/tmp/main-repo"),
                makeAggregate(sessionId: "codex:cx-sub-1", harness: .codex, state: .error, reason: "runtime_error", lifecycle: .ended, stateSince: "2026-12-30T12:05:30Z", cwd: "/tmp/wt-sub-1", errorMessage: "late child crash")
            ]
        )
        store.ingestSnapshot(snap5)
        XCTAssertEqual(store.sessions.map(\.id), ["codex:cx-main-new"])
        XCTAssertEqual(store.sessions.first?.state, .error)
        XCTAssertEqual(store.sessions.first?.summary, "late child crash")
        XCTAssertEqual(store.errorCount, 1)
    }

    // MARK: - 2. Absent parent with active T3 subagents -> single owning-thread proxy, vanishes once done

    @MainActor
    func testAbsentT3ParentSurfacesSingleOwnerProxyOnlyWhileSubagentsAreActive() throws {
        let root = try makeSandbox()
        let dbPath = root.appendingPathComponent("statev2.sqlite").path
        try createT3Fixture(at: dbPath, envRoot: root)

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

        // Two concurrent delegated subagents in isolated worktrees, parent absent (unloaded).
        // Plus one active subagent under a fork thread.
        let activeSnap = MonitorSnapshot(
            capturedAt: "2026-12-30T12:02:00Z",
            sessions: [
                makeAggregate(sessionId: "codex:cx-sub-1", harness: .codex, state: .working, reason: "running", stateSince: "2026-12-30T12:01:00Z", cwd: "/tmp/wt-sub-1"),
                makeAggregate(sessionId: "agy:agy-sub-2", harness: .agy, state: .working, reason: "running", stateSince: "2026-12-30T12:02:00Z", cwd: "/tmp/wt-sub-2"),
                makeAggregate(sessionId: "codex:cx-fork-sub", harness: .codex, state: .working, reason: "running", stateSince: "2026-12-30T12:01:30Z", cwd: "/tmp/wt-fork-sub")
            ]
        )
        store.ingestSnapshot(activeSnap)

        XCTAssertEqual(Set(store.sessions.map(\.id)), ["t3:t3-main", "t3:t3-fork"])
        let mainProxy = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-main" })
        XCTAssertEqual(mainProxy.title, "Main Thread")
        XCTAssertEqual(mainProxy.state, .working)
        XCTAssertEqual(mainProxy.project.path, "/tmp/main-repo", "Owner proxy must resolve to parent project, not child worktree")
        XCTAssertFalse(mainProxy.hasPersistentHostEntry)
        XCTAssertNil(mainProxy.branchLabel)
        XCTAssertEqual(mainProxy.externalLink, "t3code://threads/env-adr0007/t3-main")

        let forkProxy = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-fork" })
        XCTAssertEqual(forkProxy.title, "Fork Thread")
        XCTAssertEqual(forkProxy.branchLabel, "分支 · 来自 Main Thread")
        XCTAssertEqual(forkProxy.externalLink, "t3code://threads/env-adr0007/t3-fork")
        XCTAssertFalse(store.dashboardSurface.items.contains { ($0.subtitle ?? "").contains("子代理") })

        // Once subagents finish, idle, stale, or exit without a direct parent, they vanish immediately
        // (zero lingering finished cards, zero spurious finished notifications).
        let settledSnap = MonitorSnapshot(
            capturedAt: "2026-12-30T12:05:00Z",
            sessions: [
                makeAggregate(sessionId: "codex:cx-sub-1", harness: .codex, state: .finished, reason: "turn_completed", stateSince: "2026-12-30T12:05:00Z", cwd: "/tmp/wt-sub-1"),
                makeAggregate(sessionId: "agy:agy-sub-2", harness: .agy, state: .stale, reason: "process_lost", stateSince: "2026-12-30T12:05:00Z", cwd: "/tmp/wt-sub-2"),
                makeAggregate(sessionId: "codex:cx-fork-sub", harness: .codex, state: .idle, reason: "initialized", stateSince: "2026-12-30T12:05:00Z", cwd: "/tmp/wt-fork-sub")
            ]
        )
        store.ingestSnapshot(settledSnap)
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }

    // MARK: - 3. Multiple direct provider threads for one T3 thread deduplicate cleanly

    @MainActor
    func testRotatedT3ProviderThreadsCollapseIntoSingleVisibleSession() throws {
        let root = try makeSandbox()
        let dbPath = root.appendingPathComponent("statev2.sqlite").path
        try createT3Fixture(at: dbPath, envRoot: root)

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

        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-30T12:05:00Z",
            sessions: [
                makeAggregate(sessionId: "codex:cx-main-old", harness: .codex, state: .finished, reason: "turn_completed", lifecycle: .ended, stateSince: "2026-12-30T11:50:00Z", cwd: "/tmp/main-repo"),
                makeAggregate(sessionId: "codex:cx-main-new", harness: .codex, state: .working, reason: "running", lifecycle: .alive, stateSince: "2026-12-30T12:00:00Z", cwd: "/tmp/main-repo")
            ]
        )
        store.ingestSnapshot(snapshot)

        XCTAssertEqual(store.sessions.map(\.id), ["codex:cx-main-new"])
        XCTAssertEqual(store.sessions.first?.state, .working)
    }

    @MainActor
    func testRescannedT3ProviderCannotRestoreOldSuccessWhenCurrentProviderLosesMonitoring() throws {
        let root = try makeSandbox()
        try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
        let t3 = T3HostAdapter(userdataDirectoryPath: root.path, applicationDirectories: [],
                               cliSearchPaths: [], system: NoopT3SystemBackend())
        let store = DeckStore(t3Host: t3, persistence: InMemoryPreferenceStore(), defaultProject: nil,
                              hostResolver: HostResolver(t3Host: t3))
        var old = makeAggregate(sessionId: "codex:cx-main-old", harness: .codex, state: .finished,
                                reason: "turn_completed", stateSince: "2026-12-30T11:50:00Z")
        store.ingestSnapshot(.init(capturedAt: old.updatedAt, sessions: [old]))
        store.acknowledgeSession(old.sessionId)
        let current = makeAggregate(sessionId: "codex:cx-main-new", harness: .codex, state: .working)
        store.ingestSnapshot(.init(capturedAt: current.updatedAt, sessions: [current]))
        old.updatedAt = "2026-12-30T12:05:00Z"
        let lost = makeAggregate(sessionId: current.sessionId, harness: .codex, state: .stale,
                                 reason: "process_lost", stateSince: "2026-12-30T12:04:00Z")
        for rows in [[old, current], [lost, old], [old, lost]] {
            store.ingestSnapshot(.init(capturedAt: old.updatedAt, sessions: rows))
            XCTAssertEqual(store.sessions.map(\.id), [current.sessionId])
            XCTAssertEqual(store.selection?.displayState, rows.contains(current) ? .working : .stale)
            XCTAssertTrue(store.attentionQueue.isEmpty)
        }
    }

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
            XCTAssertEqual(engine.state.sessions.map(\.id), [owner.sessionId])
            engine.ingest(snapshot: .init(capturedAt: owner.updatedAt, sessions: []))
            XCTAssertTrue(engine.state.sessions.isEmpty)
        }
        let reassigned = makeAggregate(sessionId: childID, harness: .codex, state: .working)
        let hosts = ResolvedSnapshotHosts(hostsBySessionID: [
            childID: .t3(.init(threadId: "new-owner", environmentId: "local"))
        ])
        engine.ingest(snapshot: .init(capturedAt: owner.updatedAt, sessions: [reassigned]), hosts: hosts)
        XCTAssertEqual(engine.state.sessions.map(\.id), [childID])
    }

    @MainActor
    func testRescannedT3ProviderErrorCannotHideTheCurrentProviderOrItsLostTurn() {
        let host = DeckHost.t3(.init(threadId: "main", environmentId: "env"))
        let old = makeAggregate(sessionId: "codex:old", harness: .codex, state: .error, reason: "api_error",
                                stateSince: "2026-12-30T11:55:00Z", updatedAt: "2026-12-30T12:05:00Z")
        let current = makeAggregate(sessionId: "codex:new", harness: .codex, state: .working)
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil,
                              hostResolver: StaticMapHostResolver(hosts: [old.sessionId: host, current.sessionId: host]))
        store.ingestSnapshot(.init(capturedAt: current.updatedAt, sessions: [current]))
        let lost = makeAggregate(sessionId: current.sessionId, harness: .codex, state: .stale, reason: "process_lost",
                                 stateSince: "2026-12-30T12:04:00Z")
        for rows in [[old, current], [lost, old], [old, lost]] {
            store.ingestSnapshot(.init(capturedAt: old.updatedAt, sessions: rows))
            XCTAssertEqual(store.sessions.map(\.id), [current.sessionId])
            XCTAssertEqual(store.selection?.displayState, rows.contains(current) ? .working : .stale)
            XCTAssertTrue(store.attentionQueue.isEmpty)
        }
    }

    @MainActor
    func testRescanningAnEndedNativeErrorOutsideAttentionDoesNotReopenTheOwnersReadError() {
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
        var owner = makeAggregate(sessionId: "codex:owner", harness: .codex, state: .error, reason: "api_error",
                                  errorMessage: "owner failed")
        store.ingestSnapshot(.init(capturedAt: owner.updatedAt, sessions: [owner]))
        store.acknowledgeSession(owner.sessionId)

        // The monitor keeps the retired worker in instances but excludes it from attention_instances.
        var worker = makeAggregate(sessionId: "codex:worker", harness: .codex, state: .error, reason: "runtime_error",
                                   lifecycle: .ended, stateSince: "2026-12-30T11:00:00Z",
                                   parentInstanceId: owner.sessionId, errorMessage: "previous failure").instances[0]
        worker.sessionId = owner.sessionId
        owner.instances.insert(worker, at: 0)
        owner.countsByState.error += 1
        store.ingestSnapshot(.init(capturedAt: owner.updatedAt, sessions: [owner]))
        XCTAssertEqual(store.selection?.summary, "owner failed")
        XCTAssertEqual(store.selection?.displayState, .error)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(store.surfaceSnapshot.macroState, .idle)
    }

    @MainActor
    func testReadingTheOwnerErrorDoesNotReadANewDelegatedErrorAtTheSameInstant() throws {
        let owner = makeAggregate(sessionId: "codex:fork", harness: .codex, state: .error, reason: "api_error")
        let worker = makeAggregate(sessionId: "agy:worker", harness: .agy, state: .error, reason: "runtime_error")
        let lost = makeAggregate(sessionId: owner.sessionId, harness: .codex, state: .stale, reason: "process_lost",
                                 stateSince: "2026-12-30T12:03:00Z")
        let resolver = StaticMapHostResolver(hosts: [
            owner.sessionId: .t3(.init(threadId: "fork", forkedFromThreadId: "parent")),
            worker.sessionId: .t3(.init(threadId: "fork", sourceThreadId: "worker", isSubagentSource: true,
                                        forkedFromThreadId: "parent"))
        ])
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: resolver)
        func ingest(_ rows: [MonitorSessionAggregate]) {
            store.ingestSnapshot(.init(capturedAt: lost.updatedAt, sessions: rows))
            XCTAssertEqual(store.sessions.map(\.id), [owner.sessionId])
            XCTAssertEqual(store.selection?.displayState, .error)
        }
        ingest([owner])
        store.acknowledgeSession(try XCTUnwrap(store.selection))
        ingest([lost])
        XCTAssertTrue(store.attentionQueue.isEmpty)
        ingest([lost, worker])
        XCTAssertEqual(store.attentionQueue.map(\.id), [owner.sessionId])
        XCTAssertEqual(store.surfaceSnapshot.macroState, .error)
        store.acknowledgeSession(try XCTUnwrap(store.selection))
        for rows in [[owner, worker], [lost, worker], [owner], [lost], [worker, owner]] {
            ingest(rows)
            XCTAssertEqual(store.errorCount, 0)
            XCTAssertTrue(store.attentionQueue.isEmpty)
        }
        var retry = worker
        retry.instances[0].turnGeneration += 1
        ingest([owner, retry])
        XCTAssertEqual(store.errorCount, 1)
    }

    @MainActor
    func testDelegatedActivityTemporarilyHidesAnUnreadErrorWithoutNotifyingItTwice() {
        let owner = makeAggregate(sessionId: "codex:main", harness: .codex, state: .error, reason: "runtime_error")
        let lost = makeAggregate(sessionId: owner.sessionId, harness: .codex, state: .stale, reason: "process_lost",
                                 stateSince: "2026-12-30T12:03:00Z")
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil,
                              hostResolver: StaticMapHostResolver(hosts: [
                                owner.sessionId: .t3(.init(threadId: "main")),
                                "agy:worker": .t3(.init(threadId: "main", sourceThreadId: "worker", isSubagentSource: true))
                              ]))
        var notifications: [DeckState] = []
        store.didTransition = { notifications.append($0.displayState) }
        let running = makeAggregate(sessionId: owner.sessionId, harness: .codex, state: .working,
                                    stateSince: "2026-12-30T11:59:00Z")
        store.ingestSnapshot(.init(capturedAt: running.updatedAt, sessions: [running]))
        store.ingestSnapshot(.init(capturedAt: owner.updatedAt, sessions: [owner]))
        for state in [DeckState.working, .waitingInput, .finished, .stale] {
            let worker = makeAggregate(sessionId: "agy:worker", harness: .agy, state: state,
                                       stateSince: "2026-12-30T12:04:00Z")
            store.ingestSnapshot(.init(capturedAt: worker.updatedAt, sessions: [lost, worker]))
            let visible = state == .finished || state == .stale ? DeckState.error : state
            XCTAssertEqual(store.sessions.map(\.displayState), [visible])
            XCTAssertEqual(store.errorCount, visible == .error ? 1 : 0)
            XCTAssertEqual(store.attentionQueue.map(\.id), visible == .working ? [] : [owner.sessionId])
        }
        store.ingestSnapshot(.init(capturedAt: lost.updatedAt, sessions: [owner]))
        XCTAssertEqual(notifications, [.error, .waitingInput])
    }

    @MainActor
    func testReadingADelegatedFailureDoesNotUndoTheOwnersAcceptanceWhenTheWorkerDisappears() {
        let done = makeAggregate(sessionId: "codex:main", harness: .codex, state: .finished, reason: "turn_completed")
        let lost = makeAggregate(sessionId: done.sessionId, harness: .codex, state: .stale, reason: "process_lost",
                                 stateSince: "2026-12-30T12:04:00Z")
        let worker = makeAggregate(sessionId: "agy:worker", harness: .agy, state: .error, reason: "runtime_error",
                                   stateSince: "2026-12-30T12:05:00Z")
        let resolver = StaticMapHostResolver(hosts: [
            done.sessionId: .t3(.init(threadId: "main")),
            worker.sessionId: .t3(.init(threadId: "main", sourceThreadId: "worker", isSubagentSource: true))
        ])
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: resolver)
        store.ingestSnapshot(.init(capturedAt: done.updatedAt, sessions: [done]))
        store.acknowledgeSession(done.sessionId)
        store.ingestSnapshot(.init(capturedAt: worker.updatedAt, sessions: [lost, worker]))
        XCTAssertEqual(store.errorCount, 1)
        store.acknowledgeSession(done.sessionId)
        for rows in [[lost], [done], [done, worker], [lost, worker], [lost]] {
            store.ingestSnapshot(.init(capturedAt: worker.updatedAt, sessions: rows))
            XCTAssertEqual(store.sessions.map(\.id), [done.sessionId])
            XCTAssertEqual(store.selection?.displayState, rows.contains(worker) ? .error : .finished)
            XCTAssertTrue(store.attentionQueue.isEmpty)
        }
    }

    @MainActor
    func testAcceptedOwnerResultDoesNotHideDelegatedWorkWhenOwnerLosesMonitoring() throws {
        let root = try makeSandbox()
        try createT3Fixture(at: root.appendingPathComponent("statev2.sqlite").path, envRoot: root)
        let t3 = T3HostAdapter(userdataDirectoryPath: root.path, applicationDirectories: [],
                               cliSearchPaths: [], system: NoopT3SystemBackend())
        let store = DeckStore(t3Host: t3, persistence: InMemoryPreferenceStore(), defaultProject: nil,
                              hostResolver: HostResolver(t3Host: t3))
        let done = makeAggregate(sessionId: "codex:cx-main-new", harness: .codex, state: .finished, reason: "turn_completed")
        store.ingestSnapshot(.init(capturedAt: done.updatedAt, sessions: [done]))
        store.acknowledgeSession(done.sessionId)
        let lost = makeAggregate(sessionId: done.sessionId, harness: .codex, state: .stale, reason: "process_lost",
                                 stateSince: "2026-12-30T12:04:00Z")
        for state in [DeckState.working, .waitingInput, .error, .finished] {
            let child = makeAggregate(sessionId: "agy:agy-sub-2", harness: .agy, state: state,
                                      reason: state == .finished ? "turn_completed" : state.rawValue,
                                      stateSince: "2026-12-30T12:05:00Z")
            store.ingestSnapshot(.init(capturedAt: child.updatedAt, sessions: [lost, child]))
            XCTAssertEqual(store.sessions.map(\.id), [done.sessionId])
            XCTAssertEqual(store.selection?.displayState, state)
            XCTAssertFalse(store.canUseQuickCommandsOnSelection)
            XCTAssertEqual(store.finishedCount, 0)
        }
        XCTAssertEqual(store.selection?.stateSince, done.updatedAt)
        XCTAssertTrue(store.attentionQueue.isEmpty)
    }

    // MARK: - 4. Archived, cyclic, parentless T3 subagents & non-T3 orphan subagents are suppressed

    @MainActor
    func testArchivedCyclicParentlessT3SubagentsAndNonT3OrphanSubagentsAreSuppressed() throws {
        let root = try makeSandbox()
        let dbPath = root.appendingPathComponent("statev2.sqlite").path
        try createT3Fixture(at: dbPath, envRoot: root)

        let t3Process = MonitorProcessFingerprint(pid: 9001, startedAt: "2026-12-30T10:00:00Z", shared: true)
        let inspector = StaticProcessInspector(snapshots: [
            9001: .init(pid: 9001, ppid: 9000, routingEnv: [:], bundleIdentifier: nil, localizedAppName: nil),
            9000: .init(pid: 9000, ppid: 1, routingEnv: [:], bundleIdentifier: "com.t3tools.t3code.beta", localizedAppName: "T3 Code (Beta)")
        ])

        let t3Host = T3HostAdapter(
            userdataDirectoryPath: root.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let resolver = HostResolver(t3Host: t3Host, processInspector: inspector)
        let store = DeckStore(
            t3Host: t3Host,
            persistence: PreferenceStore(url: root.appendingPathComponent("preferences.json")),
            defaultProject: nil,
            hostResolver: resolver
        )

        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-30T12:05:00Z",
            sessions: [
                // Archived T3 parent's subagent (even with live T3 process ancestry!) -> must be suppressed
                makeAggregate(sessionId: "codex:cx-arch-sub", harness: .codex, state: .working, cwd: "/tmp/main-repo", process: t3Process),
                // Cyclic T3 subagent -> must be suppressed
                makeAggregate(sessionId: "codex:cx-cyc-a", harness: .codex, state: .working, cwd: "/tmp/main-repo", process: t3Process),
                // Parentless T3 subagent -> must be suppressed
                makeAggregate(sessionId: "codex:cx-parentless", harness: .codex, state: .working, cwd: "/tmp/main-repo", process: t3Process),
                // Non-T3 orphan Codex thread_spawn subagent -> must be suppressed
                makeAggregate(sessionId: "codex:orphan-spawn", harness: .codex, state: .working, cwd: "/tmp/other", parentInstanceId: "codex:unloaded-parent"),
                // Non-T3 orphan AGY subagent -> must be suppressed
                makeAggregate(sessionId: "agy:orphan-child", harness: .agy, state: .working, cwd: "/tmp/other", parentInstanceId: "agy:unloaded-parent"),
                // Non-T3 orphan Claude SubagentStart -> must be suppressed
                makeAggregate(sessionId: "claude:sid-1:agent-9", harness: .claude, state: .working, cwd: "/tmp/other", role: "subagent"),
                // Legitimate top-level sessions MUST remain visible:
                // 1) Explicit DSH fork
                makeAggregate(sessionId: "dsh:fork-1", harness: .dsh, state: .working, cwd: "/tmp/dsh", role: "fork", forkedFrom: "dsh:orig-1"),
                // 2) Claude Agent Team collaboration group (`groupId != nil`)
                makeAggregate(sessionId: "group:claude:team:lead-1", harness: .claude, state: .working, cwd: "/tmp/team", groupId: "claude:team:lead-1", role: "lead")
            ]
        )

        store.ingestSnapshot(snapshot)
        XCTAssertEqual(
            Set(store.sessions.map { $0.id }),
            ["dsh:fork-1", "group:claude:team:lead-1"]
        )

        // Direct MonitorSessionProjector helper also filters non-T3 orphan subagents
        let filtered = MonitorSessionProjector.filterActiveAggregates(from: snapshot)
        XCTAssertFalse(filtered.contains { $0.sessionId == "codex:orphan-spawn" })
        XCTAssertFalse(filtered.contains { $0.sessionId == "agy:orphan-child" })
        XCTAssertFalse(filtered.contains { $0.sessionId == "claude:sid-1:agent-9" })
        XCTAssertTrue(filtered.contains { $0.sessionId == "dsh:fork-1" })
        XCTAssertTrue(filtered.contains { $0.sessionId == "group:claude:team:lead-1" })
    }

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

    @MainActor
    func testOrphanCodexSubagentFromEmbeddedMonitorIsSuppressedWhenT3DisabledOrUnmatched() throws {
        let orphanThreadID = "019a0000-1111-7222-8333-444455556666"
        let normalThreadID = "019a0000-1111-7222-8333-999999999999"
        let orphanSnapshots = try replayCodexMonitorSnapshots(threadId: orphanThreadID, threadSource: "subagent")
        let normalSnapshots = try replayCodexMonitorSnapshots(threadId: normalThreadID, threadSource: "cli")
        XCTAssertEqual(orphanSnapshots.count, 3)
        XCTAssertEqual(normalSnapshots.count, 3)
        XCTAssertEqual(orphanSnapshots.first?.sessions.first?.rootInstance?.role, "subagent")
        XCTAssertNil(orphanSnapshots.first?.sessions.first?.rootInstance?.parentInstanceId)

        // 1. T3 integration disabled: orphan Codex thread_source='subagent' never enters any surface,
        // Attention Queue, or read-state.json across working -> finished -> stale transitions.
        let disabledRoot = try makeSandbox()
        let disabledPrefsURL = disabledRoot.appendingPathComponent("preferences.json")
        let disabledReadStateURL = disabledRoot.appendingPathComponent("preferences.read-state.json")
        let disabledT3 = T3HostAdapter(
            userdataDirectoryPath: disabledRoot.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let disabledStore = DeckStore(
            t3Host: disabledT3,
            persistence: PreferenceStore(url: disabledPrefsURL),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: disabledT3)
        )
        XCTAssertTrue(disabledStore.edit(.t3IntegrationEnabled(false)))

        for snapshot in orphanSnapshots {
            disabledStore.ingestSnapshot(snapshot)
            XCTAssertTrue(disabledStore.sessions.isEmpty)
            XCTAssertTrue(disabledStore.attentionQueue.isEmpty)
            XCTAssertTrue(disabledStore.surfaceSnapshot.sessions.isEmpty)
            XCTAssertTrue(disabledStore.surfaceSnapshot.projectedItems.isEmpty)
            XCTAssertTrue(disabledStore.surfaceSnapshot.projectedAttentionItems.isEmpty)
            XCTAssertEqual(disabledStore.surfaceSnapshot.macroState, .idle)
            XCTAssertEqual(disabledStore.surfaceSnapshot.ambientActivity, .empty)
        }
        disabledStore.flushPersistence()
        if FileManager.default.fileExists(atPath: disabledReadStateURL.path) {
            let raw = try String(contentsOf: disabledReadStateURL, encoding: .utf8)
            XCTAssertFalse(raw.contains(orphanThreadID))
        }
        // Relaunching DeckStore against the same preferences directory also surfaces zero reminders.
        let relaunchedDisabled = DeckStore(
            t3Host: disabledT3,
            persistence: PreferenceStore(url: disabledPrefsURL),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: disabledT3)
        )
        XCTAssertTrue(relaunchedDisabled.sessions.isEmpty)
        XCTAssertTrue(relaunchedDisabled.attentionQueue.isEmpty)

        // 2. T3 integration enabled, but T3 SQLite lags behind Codex index (neither thread exists in T3),
        // even when the Codex process runs under T3 Code ancestry: orphan subagent is still suppressed
        // while the normal cli session remains visible.
        let laggingRoot = try makeSandbox()
        try createT3Fixture(at: laggingRoot.appendingPathComponent("statev2.sqlite").path, envRoot: laggingRoot)
        let laggingPrefsURL = laggingRoot.appendingPathComponent("preferences.json")
        let laggingReadStateURL = laggingRoot.appendingPathComponent("preferences.read-state.json")
        let laggingT3 = T3HostAdapter(
            userdataDirectoryPath: laggingRoot.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let replayPid = orphanSnapshots.first?.sessions.first?.rootInstance?.process?.pid ?? Int(ProcessInfo.processInfo.processIdentifier)
        let t3ProcessInspector = StaticProcessInspector(snapshots: [
            replayPid: .init(pid: replayPid, ppid: 9000, routingEnv: [:], bundleIdentifier: nil, localizedAppName: nil),
            9000: .init(pid: 9000, ppid: 1, routingEnv: [:], bundleIdentifier: "com.t3tools.t3code.beta", localizedAppName: "T3 Code (Beta)")
        ])
        let laggingStore = DeckStore(
            t3Host: laggingT3,
            persistence: PreferenceStore(url: laggingPrefsURL),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: laggingT3, processInspector: t3ProcessInspector)
        )
        for index in 0..<3 {
            let combined = MonitorSnapshot(
                capturedAt: orphanSnapshots[index].capturedAt,
                sessions: orphanSnapshots[index].sessions + normalSnapshots[index].sessions
            )
            laggingStore.ingestSnapshot(combined)
            XCTAssertEqual(laggingStore.sessions.map(\.id), ["codex:\(normalThreadID)"])
            XCTAssertEqual(laggingStore.surfaceSnapshot.projectedItems.map(\.id), ["codex:\(normalThreadID)"])
            XCTAssertFalse(laggingStore.attentionQueue.contains { $0.id.contains(orphanThreadID) })
        }
        laggingStore.flushPersistence()
        if FileManager.default.fileExists(atPath: laggingReadStateURL.path) {
            let raw = try String(contentsOf: laggingReadStateURL, encoding: .utf8)
            XCTAssertFalse(raw.contains(orphanThreadID))
        }
    }
}

private struct StaticProcessInspector: ProcessInspecting {
    let snapshots: [Int: ProcessEnvironmentSnapshot]
    func inspectProcess(pid: Int) -> ProcessEnvironmentSnapshot? { snapshots[pid] }
}
