import AgentDeckDomain
@testable import AgentDeckRuntime
import Foundation
import SQLite3
import XCTest

@MainActor
final class T3AsyncQuestionTests: XCTestCase {
    private let id = "codex:native-codex-ended-active"

    private struct Stream: AgentMonitorStreaming {
        let channel = AsyncStream<AgentMonitorStreamEvent>.makeStream()
        func events() -> AsyncStream<AgentMonitorStreamEvent> { channel.stream }
        func stop() { channel.continuation.finish() }
        func stopSynchronously(timeoutMilliseconds: Int) { stop() }
    }

    private func withStore(_ body: (DeckStore, Stream, @MainActor (String) -> Void) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: path)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        func execute(_ sql: String) {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        }
        execute("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE orchestration_v2_projection_runs (
                run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT
            );
            CREATE TABLE orchestration_v2_projection_nodes (node_id TEXT PRIMARY KEY, thread_id TEXT, run_id TEXT);
            CREATE TABLE orchestration_v2_projection_runtime_requests (
                runtime_request_id TEXT PRIMARY KEY, thread_id TEXT, node_id TEXT, kind TEXT, status TEXT,
                created_at TEXT, resolved_at TEXT, payload_json TEXT
            );
            INSERT INTO orchestration_v2_projection_runs VALUES ('r1','t3-codex-persisted','pt-4',1,NULL);
            INSERT INTO orchestration_v2_projection_nodes VALUES ('n1','t3-codex-persisted','r1');
            """)
        let t3 = T3HostAdapter(userdataDirectoryPath: root.path, applicationDirectories: [],
                               cliSearchPaths: [], system: NoopT3SystemBackend())
        let stream = Stream()
        let store = DeckStore(monitor: stream, t3Host: t3,
                              persistence: PreferenceStore(url: root.appendingPathComponent("preferences.json")),
                              defaultProject: nil, hostResolver: HostResolver(t3Host: t3))
        store.hostVisitPollBaseInterval = .milliseconds(25)
        store.startMonitoring()
        defer { store.stopMonitoring() }
        try await body(store, stream, execute)
    }

    private func ask(_ request: String) -> String {
        """
        INSERT INTO orchestration_v2_projection_runtime_requests VALUES
            ('\(request)','t3-codex-persisted','n1','user_input','pending','2026-12-21T07:00:01Z',NULL,
             '{"responseCapability":{"type":"message"}}');
        """
    }

    private var working: MonitorSnapshot {
        var row = TestSupport.aggregate(id: id, harness: .codex, state: .working, cwd: "/tmp/alpha", title: "Task")
        row.countsByState.working = 1
        return MonitorSnapshot(capturedAt: row.updatedAt, sessions: [row])
    }

    func testAsyncQuestionFollowsHostChangesWhileMonitorContinuesWorking() async throws {
        try await withStore { store, stream, execute in
            var transitions: [DeckState] = []
            store.didTransition = { transitions.append($0.state) }
            stream.channel.continuation.yield(.snapshot(working))
            await TestSupport.waitUntil { store.runningCount == 1 }
            XCTAssertEqual(store.runningCount, 1)

            // T3 projects the async agentMessage as a pending request without pausing Codex.
            execute(ask("q1"))
            await TestSupport.waitUntil { store.pendingCount == 1 }
            XCTAssertEqual(store.attentionQueue.map(\.id), [id])
            XCTAssertEqual(store.sessions.first?.state, .waitingInput)
            XCTAssertEqual(store.sessions.first?.instances, working.sessions[0].instances)
            XCTAssertEqual(store.sessions.first?.countsByState, MonitorStateCounts(working: 1))
            XCTAssertEqual(store.sessions.first?.pendingBlockers.map(\.kind), ["user_question"])
            XCTAssertEqual(store.surfaceSnapshot.waitingInputCount, 1)
            XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.lighting), .waitingInput)
            XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.menuBarLighting), .waitingInput)

            execute("UPDATE orchestration_v2_projection_threads SET payload_json='{\"lastVisitedAt\":\"2026-12-21T07:00:02Z\"}'")
            await store.ingestSnapshotAsync(working)
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 1)
            XCTAssertEqual(transitions, [.waitingInput])

            execute("UPDATE orchestration_v2_projection_runtime_requests SET status='resolved', resolved_at='2026-12-21T07:00:03Z'")
            await TestSupport.waitUntil { store.runningCount == 1 }
            XCTAssertEqual(store.sessions.first?.state, .working)
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(transitions, [.waitingInput])
        }
    }

    func testQuestionsAndApprovalResolveIndependentlyWithoutDuplicateTransitions() async throws {
        try await withStore { store, _, execute in
            var transitions: [DeckState] = []
            store.didTransition = { transitions.append($0.state) }
            store.ingestSnapshot(working)
            execute(ask("q1") + ask("q2"))
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 1)
            XCTAssertEqual(store.sessions.first?.pendingBlockers.count, 2)

            let approval = TestSupport.aggregate(
                id: id, harness: .codex, state: .waitingInput, reason: "permission_approval",
                cwd: "/tmp/alpha", title: "Task", blockerSummary: "Allow command?"
            )
            let waiting = MonitorSnapshot(capturedAt: approval.updatedAt, sessions: [approval])
            execute("UPDATE orchestration_v2_projection_runtime_requests SET status='resolved' WHERE runtime_request_id='q1'")
            store.ingestSnapshot(waiting)
            XCTAssertEqual(store.sessions.first?.pendingBlockers.map(\.kind), ["permission_approval", "user_question"])
            XCTAssertEqual(store.sessions.first?.reason, "permission_approval")
            store.ingestSnapshot(working)
            XCTAssertEqual(store.sessions.first?.pendingBlockers.count, 1)
            XCTAssertEqual(store.pendingCount, 1)

            execute("UPDATE orchestration_v2_projection_runtime_requests SET status='cancelled' WHERE runtime_request_id='q2'")
            store.ingestSnapshot(waiting)
            XCTAssertEqual(store.sessions.first?.pendingBlockers.map(\.kind), ["permission_approval"])
            store.ingestSnapshot(working)
            XCTAssertEqual(store.runningCount, 1)
            XCTAssertEqual(transitions, [.waitingInput])
        }
    }

    func testForkDoesNotInheritAnOriginalQuestionAndNewRunIgnoresOldProvider() async throws {
        try await withStore { store, _, execute in
            execute("""
                INSERT INTO orchestration_v2_projection_threads VALUES
                    ('fork','proj-alpha','Branch','codex',NULL,'pt-fork','2026-12-21','2026-12-21',NULL,NULL,
                     '{"lineage":{"relationshipToParent":"fork","parentThreadId":"t3-codex-persisted"}}');
                INSERT INTO orchestration_v2_projection_provider_threads VALUES
                    ('pt-fork','fork',NULL,'codex',NULL,'active',1,1,'2026-12-21',
                     '{"nativeThreadRef":{"nativeId":"branch"}}','codex',NULL);
                """)
            var both = working
            both.sessions.append(TestSupport.aggregate(
                id: "codex:branch", harness: .codex, state: .working, cwd: "/tmp/alpha", title: "Proceed?"
            ))
            store.ingestSnapshot(both)
            XCTAssertEqual(store.runningCount, 2)
            execute(ask("original"))
            store.ingestSnapshot(both)
            XCTAssertEqual(store.attentionQueue.map(\.id), [id])
            XCTAssertEqual(store.sessions.first { $0.id == "codex:branch" }?.state, .working)

            // A provider switch can leave the old provider's last_run_ordinal unchanged.
            execute("""
                UPDATE orchestration_v2_projection_threads SET active_provider_thread_id='pt-new'
                WHERE thread_id='t3-codex-persisted';
                INSERT INTO orchestration_v2_projection_runs VALUES ('r2','t3-codex-persisted','pt-new',2,NULL);
                """)
            store.ingestSnapshot(both)
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(store.runningCount, 2)
        }
    }

    func testOnlyCurrentRunCanAskWhenT3UsesFallbackProviderIdentity() async throws {
        try await withStore { store, _, execute in
            execute("""
                UPDATE orchestration_v2_projection_provider_threads
                SET provider_session_id='native-codex-ended-active', driver=NULL,
                    payload_json='{"nativeThreadRef":{"driver":"codex"}}'
                WHERE provider_thread_id='pt-4';
                """)
            execute(ask("old"))
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 1)

            execute("""
                UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=2 WHERE provider_thread_id='pt-4';
                INSERT INTO orchestration_v2_projection_runs VALUES ('r2','t3-codex-persisted','pt-4',2,NULL);
                """)
            var next = working
            next.sessions[0].instances[0].turnGeneration += 1
            store.ingestSnapshot(next)
            XCTAssertEqual(store.runningCount, 1)
            XCTAssertEqual(store.pendingCount, 0)
        }
    }

    func testCodexReplayAddsOnlyAsyncQuestionsAndDoesNotDuplicateLiveInput() async throws {
        let node = try XCTUnwrap(NodeRuntimeResolver.resolve())
        let replay = Process()
        replay.executableURL = URL(fileURLWithPath: node.executablePath)
        replay.currentDirectoryURL = AgentMonitorRuntimeSync.defaultBundledRuntimeDirectory()
        replay.arguments = ["--input-type=module", "-e", """
            import { createMirror } from './src/adapters/codex.js'
            import { MonitorCore } from './src/core.js'
            import { encodeMessage } from './src/wire.js'
            const observer = await createMirror()
            const core = new MonitorCore({ mergeBufferMs: 0 })
            const source = { harness: 'codex', adapter_id: 'replay', source_kind: 'daemon' }
            let seq = 0
            function emit(method, fields) {
              const params = { threadId: 'native-codex-ended-active', turnId: 'turn', ...fields }
              for (const message of observer.observe({ method, params, id: 1 })) {
                core.ingest(JSON.parse(encodeMessage(source, message, ++seq)))
              }
              core.tick()
              console.log(JSON.stringify(core.snapshot()))
            }
            emit('turn/started', { turn: { id: 'turn' } })
            const message = { type: 'agentMessage', delivery: 'async', text: 'Proceed?' }
            emit('item/completed', { item: { ...message, questions: [] } })
            emit('item/completed', { item: { ...message, questions: [{ title: 'Proceed?', options: ['Yes', 'No'] }] } })
            emit('item/started', { item: { type: 'commandExecution' } })
            emit('item/tool/requestUserInput', { isBlocking: true })
            """]
        let output = Pipe()
        replay.standardOutput = output
        try replay.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        replay.waitUntilExit()
        XCTAssertEqual(replay.terminationStatus, 0)
        var snapshots = try data.split(separator: 10).map { try XCTUnwrap(MonitorSnapshot.decodeNDJSONLine(Data($0))) }
            .makeIterator()

        try await withStore { store, _, execute in
            store.ingestSnapshot(try XCTUnwrap(snapshots.next()))
            store.ingestSnapshot(try XCTUnwrap(snapshots.next()))
            XCTAssertEqual(store.runningCount, 1)
            XCTAssertEqual(store.pendingCount, 0)
            execute(ask("async"))
            store.ingestSnapshot(try XCTUnwrap(snapshots.next()))
            XCTAssertEqual(store.pendingCount, 1)
            store.ingestSnapshot(try XCTUnwrap(snapshots.next()))
            XCTAssertEqual(store.sessions.first?.state, .waitingInput)
            XCTAssertEqual(store.sessions.first?.instances.first?.primaryState, .working)

            // A synchronous request already has its own monitor blocker.
            execute("UPDATE orchestration_v2_projection_runtime_requests SET status='resolved'")
            execute(ask("blocking").replacingOccurrences(of: "message", with: "live"))
            store.ingestSnapshot(try XCTUnwrap(snapshots.next()))
            XCTAssertEqual(store.sessions.first?.pendingBlockers.map(\.kind), ["user_question"])
        }
    }
}
