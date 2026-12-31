import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import Foundation
import SQLite3
import XCTest

@MainActor
final class T3AsyncQuestionTests: XCTestCase {
    private let id = "codex:native-codex-ended-active"
    private let canonicalID = "t3:t3-codex-persisted"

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
                run_id TEXT PRIMARY KEY, thread_id TEXT, provider_thread_id TEXT, ordinal INTEGER, completed_at TEXT,
                status TEXT NOT NULL
            );
            CREATE TABLE orchestration_v2_projection_nodes (node_id TEXT PRIMARY KEY, thread_id TEXT, run_id TEXT);
            CREATE TABLE orchestration_v2_projection_runtime_requests (
                runtime_request_id TEXT PRIMARY KEY, thread_id TEXT, node_id TEXT, kind TEXT, status TEXT,
                created_at TEXT, resolved_at TEXT, payload_json TEXT
            );
            INSERT INTO orchestration_v2_projection_runs VALUES ('r1','t3-codex-persisted','pt-4',1,NULL,'running');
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
            store.didTransition = { transitions.append($0.effectiveAttentionState) }
            stream.channel.continuation.yield(.snapshot(working))
            await TestSupport.waitUntil { store.runningCount == 1 }
            XCTAssertEqual(store.runningCount, 1)

            let original = try XCTUnwrap(store.sessions.first)
            // T3 projects the async agentMessage as a pending request without pausing Codex.
            execute(ask("q1"))
            await TestSupport.waitUntil { store.pendingCount == 1 }
            XCTAssertEqual(store.attentionQueue.map(\.id), [canonicalID])
            XCTAssertEqual(store.sessions.first?.state, .working)
            XCTAssertEqual(store.sessions.first?.effectiveAttentionState, .waitingInput)
            XCTAssertEqual(store.sessions.first?.watermark, original.watermark)
            XCTAssertEqual(store.sessions.first?.reason, original.reason)
            XCTAssertEqual(store.sessions.first?.attentionInstances, original.attentionInstances)
            XCTAssertEqual(store.surfaceSnapshot.projectedItems.first?.state, .waitingInput)
            XCTAssertEqual(store.sessions.first?.instances, working.sessions[0].instances)
            XCTAssertEqual(store.sessions.first?.countsByState, MonitorStateCounts(working: 1))
            XCTAssertEqual(store.sessions.first?.pendingHostQuestions.map(\.kind), ["user_question"])
            XCTAssertEqual(store.sessions.first?.pendingBlockers, [])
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

    private func finished(lifecycle: MonitorLifecycle = .alive) -> MonitorSnapshot {
        let row = TestSupport.aggregate(
            id: id, harness: .codex, state: .finished, lifecycle: lifecycle, reason: "turn_completed",
            cwd: "/tmp/alpha", title: "Task", updatedAt: "2026-12-21T07:00:04Z"
        )
        return MonitorSnapshot(capturedAt: row.updatedAt, sessions: [row])
    }

    private let completeRun = """
        UPDATE orchestration_v2_projection_runs SET status='completed', completed_at='2026-12-21T07:00:04Z';
        """
    private let answer = """
        UPDATE orchestration_v2_projection_runtime_requests SET status='resolved', resolved_at='2026-12-21T07:00:08Z';
        """

    func testQuestionSurvivesCompletionAndRestoresUnseenResultWhenAnswered() async throws {
        try await withStore { store, _, execute in
            var transitions: [DeckState] = []
            store.didTransition = { transitions.append($0.effectiveAttentionState) }
            store.ingestSnapshot(working)
            execute(ask("q1"))
            store.ingestSnapshot(working)
            let asking = store.surfaceSnapshot.ambientActivity
            execute(completeRun)
            store.ingestSnapshot(working) // SQLite may record completion before the monitor.
            XCTAssertEqual(store.pendingCount, 1)
            store.ingestSnapshot(finished())
            let session = try XCTUnwrap(store.sessions.first)
            XCTAssertEqual(session.state, .finished)
            XCTAssertTrue(session.hasUnseenFinished)
            XCTAssertEqual(DeckSessionSignal(session: session).compactLabel, "等待回复 1")
            XCTAssertEqual(session.pendingHostQuestions.map(\.blockerId), ["t3:q1"])
            XCTAssertEqual(store.attentionQueue.map(\.id), [canonicalID])
            XCTAssertEqual(store.surfaceSnapshot.projectedItems.first?.state, .waitingInput)
            XCTAssertEqual(store.pendingCount, 1)
            XCTAssertEqual(store.finishedCount, 0)
            XCTAssertFalse(store.surfaceSnapshot.ambientActivity.hasNewOccurrence(of: .waitingInput, since: asking))
            XCTAssertEqual(transitions, [.waitingInput])

            execute(answer)
            await TestSupport.waitUntil { store.pendingCount == 0 }
            XCTAssertEqual(store.pendingCount, 0)
            XCTAssertEqual(store.finishedCount, 1)
            XCTAssertEqual(store.sessions.first?.effectiveAttentionState, .finished)
            XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.lighting), .finished)
            XCTAssertEqual(transitions, [.waitingInput])
        }
    }

    func testVisitAcknowledgesOnlyCompletionAndAnswerClearsWithoutMonitorRefresh() async throws {
        try await withStore { store, _, execute in
            execute(ask("q1") + completeRun)
            store.ingestSnapshot(finished())
            XCTAssertEqual(store.pendingCount, 1)
            execute("""
                UPDATE orchestration_v2_projection_threads
                SET payload_json='{"lastVisitedAt":"2026-12-21T07:00:06Z"}' WHERE thread_id='t3-codex-persisted';
                """)
            await TestSupport.waitUntil { store.sessions.first?.hasUnseenFinished == false }
            XCTAssertEqual(store.sessions.first?.hasUnseenFinished, false)
            XCTAssertEqual(store.pendingCount, 1)
            XCTAssertEqual(store.sessions.first?.effectiveAttentionState, .waitingInput)
            execute(answer)
            await TestSupport.waitUntil { store.pendingCount == 0 }
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(store.sessions.first?.effectiveAttentionState, .idle)
            XCTAssertEqual(store.surfaceSnapshot.projectedItems.first?.state, .finished)
        }
    }

    func testPersistedCompletedThreadKeepsQuestionOnlyUntilNextRun() async throws {
        try await withStore { store, _, execute in
            execute(ask("q1") + completeRun)
            execute("UPDATE orchestration_v2_projection_threads SET active_provider_thread_id=NULL")
            store.ingestSnapshot(finished(lifecycle: .ended))
            XCTAssertEqual(store.pendingCount, 1)
            store.acknowledgeSession(canonicalID)
            XCTAssertEqual(store.pendingCount, 1)
            execute("""
                INSERT INTO orchestration_v2_projection_runs VALUES ('r2','t3-codex-persisted','pt-new',2,NULL,'running');
                """)
            await TestSupport.waitUntil { store.pendingCount == 0 }
            XCTAssertTrue(store.attentionQueue.isEmpty)
        }
    }

    func testPendingRequestSurvivesCompletionWithoutRunStatusColumn() async throws {
        try await withStore { store, _, execute in
            execute("ALTER TABLE orchestration_v2_projection_runs DROP COLUMN status")
            execute(ask("q1"))
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 1)
            execute("UPDATE orchestration_v2_projection_runs SET completed_at='2026-12-21T07:00:04Z'")
            store.ingestSnapshot(finished())
            XCTAssertEqual(store.pendingCount, 1)
        }
    }

    func testQuestionOutranksAnUnseenErrorAndCompletion() async throws {
        try await withStore { store, _, execute in
            execute(ask("q1") + completeRun)
            var snapshot = finished()
            snapshot.sessions.append(TestSupport.aggregate(
                id: "codex:failed", harness: .codex, state: .error, cwd: "/tmp/alpha", title: "Failed"
            ))
            snapshot.sessions.append(TestSupport.aggregate(
                id: "codex:done", harness: .codex, state: .finished, cwd: "/tmp/alpha", title: "Done"
            ))
            store.ingestSnapshot(snapshot)
            XCTAssertEqual(store.attentionQueue.map(\.id), [canonicalID, "codex:failed", "codex:done"])
            XCTAssertEqual(store.attentionQueue.map(\.state), [.finished, .error, .finished])
            XCTAssertEqual(store.surfaceSnapshot.projectedItems.first?.state, .waitingInput)
        }
    }

    func testCancelledRunCannotKeepAPendingQuestion() async throws {
        try await withStore { store, _, execute in
            execute(ask("q1") + completeRun)
            execute("UPDATE orchestration_v2_projection_runs SET status='cancelled'")
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 0)
        }
    }

    func testInterruptedTurnDoesNotRestoreItsOldQuestionWhenMonitoringIsLost() async throws {
        try await withStore { store, _, execute in
            execute(ask("q1"))
            store.ingestSnapshot(working)
            XCTAssertEqual(store.attentionQueue.map(\.id), [canonicalID])
            // The host has not yet marked the pending request resolved.
            for (state, reason) in [(DeckState.idle, "user_interrupted"), (.stale, "process_lost")] {
                let event = TestSupport.aggregate(
                    id: id, harness: .codex, state: state, reason: reason, cwd: "/tmp/alpha", title: "Task",
                    updatedAt: state == .idle ? "2026-12-21T07:00:03Z" : "2026-12-21T07:00:05Z"
                )
                store.ingestSnapshot(.init(capturedAt: event.updatedAt, sessions: [event]))
                XCTAssertEqual(store.sessions.first?.displayStateTitle, "已取消")
                XCTAssertTrue(store.attentionQueue.isEmpty)
                XCTAssertEqual(store.pendingCount, 0)
            }
        }
    }

    func testQuestionsAndApprovalResolveIndependentlyWithoutDuplicateTransitions() async throws {
        try await withStore { store, _, execute in
            var transitions: [DeckState] = []
            store.didTransition = { transitions.append($0.effectiveAttentionState) }
            store.ingestSnapshot(working)
            execute(ask("q1") + ask("q2"))
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 1)
            XCTAssertEqual(store.sessions.first?.pendingRequestCount, 2)

            let approval = TestSupport.aggregate(
                id: id, harness: .codex, state: .waitingInput, reason: "permission_approval",
                cwd: "/tmp/alpha", title: "Task", blockerSummary: "Allow command?"
            )
            let waiting = MonitorSnapshot(capturedAt: approval.updatedAt, sessions: [approval])
            execute("UPDATE orchestration_v2_projection_runtime_requests SET status='resolved' WHERE runtime_request_id='q1'")
            store.ingestSnapshot(waiting)
            XCTAssertEqual(store.sessions.first?.pendingBlockers.map(\.kind), ["permission_approval"])
            XCTAssertEqual(store.sessions.first?.pendingHostQuestions.map(\.kind), ["user_question"])
            XCTAssertEqual(store.sessions.first?.pendingRequestCount, 2)
            XCTAssertEqual(store.sessions.first?.reason, "permission_approval")
            let mixed = try XCTUnwrap(store.sessions.first)
            XCTAssertEqual(DeckSessionSignal(session: mixed).detailLabel, "1 个提问 · 1 项审批")
            XCTAssertEqual(store.surfaceSnapshot.projectedItems.first?.blockingSummary, "Allow command?")
            store.ingestSnapshot(working)
            XCTAssertEqual(store.sessions.first?.pendingRequestCount, 1)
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
            XCTAssertEqual(store.attentionQueue.map(\.id), [canonicalID])
            XCTAssertEqual(store.sessions.first { $0.id == "t3:fork" }?.state, .working)

            // A provider switch can leave the old provider's last_run_ordinal unchanged.
            execute("""
                UPDATE orchestration_v2_projection_threads SET active_provider_thread_id='pt-new'
                WHERE thread_id='t3-codex-persisted';
                INSERT INTO orchestration_v2_projection_runs VALUES ('r2','t3-codex-persisted','pt-new',2,NULL,'running');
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
                INSERT INTO orchestration_v2_projection_runs VALUES ('r2','t3-codex-persisted','pt-4',2,NULL,'running');
                """)
            var next = working
            next.sessions[0].instances[0].turnGeneration += 1
            store.ingestSnapshot(next)
            XCTAssertEqual(store.runningCount, 1)
            XCTAssertEqual(store.pendingCount, 0)
        }
    }

    private func replaySnapshots(in directory: URL, script: String) throws -> [MonitorSnapshot] {
        let node = try XCTUnwrap(NodeRuntimeResolver.resolve())
        let replay = Process()
        replay.executableURL = URL(fileURLWithPath: node.executablePath)
        replay.currentDirectoryURL = directory
        replay.arguments = ["--input-type=module", "-e", script]
        let output = Pipe()
        replay.standardOutput = output
        try replay.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        replay.waitUntilExit()
        XCTAssertEqual(replay.terminationStatus, 0)
        return try data.split(separator: 10).map { try XCTUnwrap(MonitorSnapshot.decodeNDJSONLine(Data($0))) }
    }

    func testFastScannerLosingWriterKeepsHostQuestionUntilAnswer() async throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let scans = try replaySnapshots(in: tests.appendingPathComponent("AgentMonitorTests"), script: """
            import { replayCodexScans } from './fixtures/codex-scanner.mjs'
            await replayCodexScans()
            """)
        let native = try XCTUnwrap(scans.first?.sessions.first?.nativeSessionID)
        XCTAssertEqual(scans.compactMap { $0.sessions.first?.aggregatedState }, [.working, .finished, .stale])
        try await withStore { store, _, execute in
            execute("""
                UPDATE orchestration_v2_projection_provider_threads
                SET payload_json=replace(payload_json,'native-codex-ended-active','\(native)') WHERE provider_thread_id='pt-4';
                """)
            var transitions: [DeckState] = []
            store.didTransition = { transitions.append($0.displayState) }
            store.ingestSnapshot(try XCTUnwrap(scans.first))
            execute(ask("q1"))
            for scan in scans {
                if scan.sessions.first?.aggregatedState == .finished { execute(completeRun) }
                await store.ingestSnapshotAsync(scan)
                XCTAssertEqual(store.pendingCount, 1)
                XCTAssertEqual(store.attentionQueue.map(\.id), [canonicalID])
                XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.lighting), .waitingInput)
            }
            let lost = try XCTUnwrap(store.sessions.first)
            XCTAssertTrue(lost.isStale)
            XCTAssertEqual(lost.reason, "process_lost")
            XCTAssertEqual(lost.displayState, .waitingInput)
            XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).unknown, 0)
            XCTAssertEqual(transitions, [.waitingInput])
            execute(answer)
            await TestSupport.waitUntil { store.pendingCount == 0 }
            // Resolving the host question reveals the completed turn from the preceding scan.
            XCTAssertEqual(store.attentionQueue.map(\.id), [canonicalID])
            XCTAssertEqual(store.finishedCount, 1)
            XCTAssertEqual(store.sessions.first?.stateSince, "2026-12-21T07:00:04.000Z")
            XCTAssertEqual(transitions, [.waitingInput])
            store.acknowledgeSession(lost.id)
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(store.sessions.first?.displayState, .finished)
            XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).unknown, 0)
            XCTAssertFalse(store.canUseQuickCommandsOnSelection)
        }
    }

    func testCodexReplayAddsOnlyAsyncQuestionsAndDoesNotDuplicateLiveInput() async throws {
        var snapshots = try replaySnapshots(in: AgentMonitorRuntimeSync.defaultBundledRuntimeDirectory(), script: """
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
            """).makeIterator()

        try await withStore { store, _, execute in
            store.ingestSnapshot(try XCTUnwrap(snapshots.next()))
            store.ingestSnapshot(try XCTUnwrap(snapshots.next()))
            XCTAssertEqual(store.runningCount, 1)
            XCTAssertEqual(store.pendingCount, 0)
            execute(ask("async"))
            store.ingestSnapshot(try XCTUnwrap(snapshots.next()))
            XCTAssertEqual(store.pendingCount, 1)
            store.ingestSnapshot(try XCTUnwrap(snapshots.next()))
            XCTAssertEqual(store.sessions.first?.state, .working)
            XCTAssertEqual(store.sessions.first?.effectiveAttentionState, .waitingInput)
            XCTAssertEqual(store.sessions.first?.instances.first?.primaryState, .working)

            // A synchronous request already has its own monitor blocker.
            execute("UPDATE orchestration_v2_projection_runtime_requests SET status='resolved'")
            execute(ask("blocking").replacingOccurrences(of: "message", with: "live"))
            store.ingestSnapshot(try XCTUnwrap(snapshots.next()))
            XCTAssertEqual(store.sessions.first?.pendingBlockers.map(\.kind), ["user_question"])
        }
    }

    func testQueuedFollowUpDoesNotSupersedeQuestionUntilExecution() async throws {
        try await withStore { store, _, execute in
            execute(ask("q1"))
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 1)
            execute("INSERT INTO orchestration_v2_projection_runs VALUES ('next','t3-codex-persisted',NULL,2,NULL,'queued')")
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 1)
            execute("""
                UPDATE orchestration_v2_projection_provider_threads SET last_run_ordinal=2 WHERE provider_thread_id='pt-4';
                UPDATE orchestration_v2_projection_runs SET provider_thread_id='pt-4' WHERE run_id='next';
                """)
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 1)
            execute("UPDATE orchestration_v2_projection_runs SET status='running' WHERE run_id='next'")
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 0)
        }
    }

    func testCancellingQueuedWorkBeforeItStartsDoesNotClearCurrentQuestion() async throws {
        try await withStore { store, _, execute in
            execute(ask("q1"))
            execute("""
                ALTER TABLE orchestration_v2_projection_runs ADD COLUMN payload_json TEXT;
                INSERT INTO orchestration_v2_projection_runs VALUES
                    ('r2','t3-codex-persisted',NULL,2,'2026-12-21T07:00:02Z','cancelled','{}');
                """)
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 1)
            execute("""
                UPDATE orchestration_v2_projection_runs SET payload_json='{"startedAt":"2026-12-21T07:00:01Z"}'
                WHERE run_id='r2';
                """)
            store.ingestSnapshot(working)
            XCTAssertEqual(store.pendingCount, 0)
        }
    }

    func testMacLightTrialDoesNotReplayWorkingFlashAfterSameSessionAnswersAsyncQuestion() async throws {
        try await withStore { store, _, execute in
            let clock = TestReminderClock()
            let now = clock.mediaTimeSource()
            store.reminderClock = clock
            var lighting = store.preferences.menuBarLighting
            lighting.rules["working"]?.style = .flash
            lighting.rules["working"]?.flashCount = 1
            XCTAssertTrue(store.edit(.updateMenuBarLighting(lighting)))
            let fixture = try MacLightDisplayFixture(settings: .init(store: store), mediaTime: now)
            defer { fixture.shutdown() }
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            store.ingestSnapshot(working)
            let original = try XCTUnwrap(store.sessions.first)
            XCTAssertEqual(original.id, canonicalID)
            clock.now.addTimeInterval(0.75)
            XCTAssertEqual(try fixture.opacity(at: now()), 0.36, accuracy: 0.001)
            clock.now.addTimeInterval(1.25)
            XCTAssertEqual(try fixture.opacity(at: now()), 1, accuracy: 0.001)
            try host.press("在选中屏幕试灯")
            clock.now.addTimeInterval(1)
            execute(ask("q1"))
            await TestSupport.waitUntil { store.pendingCount == 1 }
            XCTAssertEqual(store.attentionQueue.map(\.id), [canonicalID])
            XCTAssertEqual(store.sessions.first?.watermark, original.watermark)
            XCTAssertEqual(store.runningCount, 0)
            XCTAssertFalse(store.surfaceSnapshot.ambientActivity.contains(.working))
            clock.now.addTimeInterval(1.75)
            execute(answer)
            await TestSupport.waitUntil { store.runningCount == 1 }
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(store.sessions.first?.watermark, original.watermark)
            XCTAssertEqual(try fixture.stripColor(), "FFB800")
            clock.now.addTimeInterval(0.25)
            XCTAssertEqual(try fixture.stripColor(), "2484FF")
            XCTAssertEqual(try fixture.opacity(at: now()), 1, accuracy: 0.001)
            clock.now.addTimeInterval(0.5)
            XCTAssertEqual(try fixture.opacity(at: now()), 1, accuracy: 0.001)

            let next = TestSupport.aggregate(id: id, harness: .codex, state: .working, cwd: "/tmp/alpha",
                                             title: "Task", updatedAt: clock.now.ISO8601Format(), turnGeneration: 2)
            store.ingestSnapshot(.init(capturedAt: next.updatedAt, sessions: [next]))
            XCTAssertEqual(store.sessions.first?.id, canonicalID)
            XCTAssertNotEqual(store.sessions.first?.watermark, original.watermark)
            clock.now.addTimeInterval(0.75)
            XCTAssertEqual(try fixture.opacity(at: now()), 0.36, accuracy: 0.001)
        }
    }

    func testReplacementQuestionRestartsFlashBetweenSnapshots() async throws {
        try await withStore { store, _, execute in
            store.ingestSnapshot(working)
            execute(ask("q1"))
            store.ingestSnapshot(working)
            var lighting = AmbientLightingConfig.standard
            var rule = lighting.rule(for: .waitingInput)
            rule.style = .flash
            lighting.setRule(rule, for: .waitingInput)
            @MainActor func menuSignature() -> MenuBarStatusSignature {
                MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
                    sessions: store.sessions, attentionQueue: store.attentionQueue,
                    waitingInputCount: store.pendingCount, menuBarLightEnabled: true, menuBarLighting: lighting
                ))
            }
            var engine = Made90AmbientEngine()
            let old = store.surfaceSnapshot.ambientActivity
            let firstMenu = menuSignature()
            engine.observe(old, now: 0)
            let afterFlash = rule.flashBurstDuration + 1
            XCTAssertNotEqual(engine.activeState(at: afterFlash, config: lighting), .waitingInput)
            execute(answer + ask("q2").replacingOccurrences(of: "07:00:01", with: "07:00:10"))
            store.ingestSnapshot(working)
            XCTAssertEqual(store.sessions.first?.pendingHostQuestions.first?.blockerId, "t3:q2")
            let replacement = store.surfaceSnapshot.ambientActivity
            XCTAssertTrue(replacement.hasNewOccurrence(of: .waitingInput, since: old))
            engine.observe(replacement, now: afterFlash)
            XCTAssertEqual(engine.activeState(at: afterFlash, config: lighting), .waitingInput)
            let replacementMenu = menuSignature()
            XCTAssertNotEqual(replacementMenu, firstMenu)
            XCTAssertTrue(replacementMenu.shouldReplayWaitingFlash(after: firstMenu))
            store.ingestSnapshot(working)
            XCTAssertFalse(menuSignature().shouldReplayWaitingFlash(after: replacementMenu))
            execute(ask("q3"))
            store.ingestSnapshot(working)
            let both = store.surfaceSnapshot.ambientActivity
            let bothMenu = menuSignature()
            XCTAssertTrue(both.hasNewOccurrence(of: .waitingInput, since: replacement))
            execute("UPDATE orchestration_v2_projection_runtime_requests SET status='resolved' WHERE runtime_request_id='q2'")
            store.ingestSnapshot(working)
            XCTAssertFalse(store.surfaceSnapshot.ambientActivity.hasNewOccurrence(of: .waitingInput, since: both))
            XCTAssertFalse(menuSignature().shouldReplayWaitingFlash(after: bothMenu))
        }
    }

    func testLateQuestionAfterVisitAppearsWithoutMonitorRefresh() async throws {
        try await withStore { store, _, execute in
            store.ingestSnapshot(working)
            execute(completeRun)
            store.ingestSnapshot(finished())
            store.acknowledgeSession(canonicalID)
            XCTAssertTrue(store.attentionQueue.isEmpty)
            execute(ask("q1"))
            await TestSupport.waitUntil { store.pendingCount == 1 }
            XCTAssertEqual(store.pendingCount, 1, "delayed T3 projection while monitor quiet")
            store.ingestSnapshot(finished())
            XCTAssertEqual(store.pendingCount, 1)
        }
    }
}
