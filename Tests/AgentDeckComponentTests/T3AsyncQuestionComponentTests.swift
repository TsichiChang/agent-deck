import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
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
final class T3AsyncQuestionComponentTests: XCTestCase {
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
        try SessionMonitorTestSupport.createT3StateV2Fixture(at: path)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        let db = try XCTUnwrap(handle)
        defer { sqlite3_close(db) }
        let execute: @MainActor (String) -> Void = { sql in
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
        var row = SessionMonitorTestSupport.aggregate(id: id, harness: .codex, state: .working, cwd: "/tmp/alpha", title: "Task")
        row.countsByState.working = 1
        return MonitorSnapshot(capturedAt: row.updatedAt, sessions: [row])
    }


    private func finished(lifecycle: MonitorLifecycle = .alive) -> MonitorSnapshot {
        let row = SessionMonitorTestSupport.aggregate(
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





    func testMacLightTrialDoesNotReplayWorkingFlashAfterSameSessionAnswersAsyncQuestion() async throws {
        try await withStore { store, _, execute in
            let clock = SessionMonitorReminderClock()
            let now = clock.mediaTimeSource()
            store.reminderClock = clock
            var lighting = store.preferences.menuBarLighting
            lighting.rules["working"]?.style = .flash
            lighting.rules["working"]?.flashCount = 1
            XCTAssertTrue(store.edit(.updateMenuBarLighting(lighting)))
            let fixture = try SessionMonitorMacLightFixture(store: store, mediaTime: now)
            defer { fixture.shutdown() }
            let host = fixture.host()
            defer { host.teardown() }
            try fixture.press("启用 Mac 顶部灯带", in: host)
            store.ingestSnapshot(working)
            let original = try XCTUnwrap(store.sessions.first)
            XCTAssertEqual(original.id, canonicalID)
            clock.advance(by: 0.75)
            XCTAssertEqual(try fixture.opacity(at: now()), 0.36, accuracy: 0.001)
            clock.advance(by: 1.25)
            XCTAssertEqual(try fixture.opacity(at: now()), 1, accuracy: 0.001)
            try fixture.press("在选中屏幕试灯", in: host)
            clock.advance(by: 1)
            execute(ask("q1"))
            await SessionMonitorTestSupport.waitUntil { store.pendingCount == 1 }
            XCTAssertEqual(store.attentionQueue.map(\.id), [canonicalID])
            XCTAssertEqual(store.sessions.first?.watermark, original.watermark)
            XCTAssertEqual(store.runningCount, 0)
            XCTAssertFalse(store.surfaceSnapshot.ambientActivity.contains(.working))
            clock.advance(by: 1.75)
            execute(answer)
            await SessionMonitorTestSupport.waitUntil { store.runningCount == 1 }
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertEqual(store.sessions.first?.watermark, original.watermark)
            XCTAssertEqual(try fixture.stripColor(), "FFB800")
            clock.advance(by: 0.25)
            XCTAssertEqual(try fixture.stripColor(), "2484FF")
            XCTAssertEqual(try fixture.opacity(at: now()), 1, accuracy: 0.001)
            clock.advance(by: 0.5)
            XCTAssertEqual(try fixture.opacity(at: now()), 1, accuracy: 0.001)

            let next = SessionMonitorTestSupport.aggregate(id: id, harness: .codex, state: .working, cwd: "/tmp/alpha",
                                             title: "Task", updatedAt: clock.now.ISO8601Format(), turnGeneration: 2)
            store.ingestSnapshot(.init(capturedAt: next.updatedAt, sessions: [next]))
            XCTAssertEqual(store.sessions.first?.id, canonicalID)
            XCTAssertNotEqual(store.sessions.first?.watermark, original.watermark)
            clock.advance(by: 0.75)
            XCTAssertEqual(try fixture.opacity(at: now()), 0.36, accuracy: 0.001)
        }
    }


}
