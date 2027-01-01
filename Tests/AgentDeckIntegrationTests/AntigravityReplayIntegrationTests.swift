@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
import Foundation
import SQLite3
import XCTest

@MainActor
final class AntigravityReplayIntegrationTests: XCTestCase {
    func testScenario_antigravityHookNative() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "antigravity-hook-native")
        XCTAssertEqual(report.scenarioID, "antigravity-hook-native")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_antigravityStatusBarNative() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "antigravity-status-bar-native")
        XCTAssertEqual(report.scenarioID, "antigravity-status-bar-native")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
    }

    func testScenario_antigravityClientScanNative() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "antigravity-client-scan-native")
        XCTAssertEqual(report.scenarioID, "antigravity-client-scan-native")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_antigravityT3DirScanNative() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "antigravity-t3-dir-scan-native")
        XCTAssertEqual(report.scenarioID, "antigravity-t3-dir-scan-native")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_antigravityStopWithActiveSubagentRetainsWorkingThenNotifiesOnce() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-agy-subagent-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let baseDate = try XCTUnwrap(DeckSession.parseISO8601("2026-12-21T09:30:00.000Z"))
        let clock = ScenarioReminderClock(initialNow: baseDate)
        let router = ControllableHostRouter()
        let hostResolver = ScenarioHostResolver(hostsBySessionID: [
            "agy:parent-1": .vscode(workspacePath: "/Users/dev/agy-project"),
        ])
        let readStateStore = FileSessionReadStateStore(
            preferencesURL: tempDir.appendingPathComponent("preferences.json")
        )
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [
                DeckProject(path: "/Users/dev/agy-project"),
            ])),
            defaultProject: "/Users/dev/agy-project",
            hostResolver: hostResolver,
            hostRouter: router,
            readStateStore: readStateStore
        )
        store.reminderClock = clock

        var finishedNotifications = 0
        store.didTransition = { session in
            if session.displayState == .finished {
                finishedNotifications += 1
            }
        }

        let agyHarness = try XCTUnwrap(DeckHarness(rawValue: "agy"))

        func makeInstance(
            id: String,
            parentID: String? = nil,
            state: DeckState,
            reason: String,
            turnGen: Int,
            stateSince: String
        ) -> MonitorInstanceState {
            MonitorInstanceState(
                instanceId: id,
                sessionId: "agy:parent-1",
                harness: agyHarness,
                primaryState: state,
                reason: reason,
                lifecycle: .alive,
                stateSince: stateSince,
                lastSeenAt: stateSince,
                turnGeneration: turnGen,
                parentInstanceId: parentID,
                metadata: MonitorInstanceMetadata(cwd: "/Users/dev/agy-project", workspaceRoot: "/Users/dev/agy-project")
            )
        }

        // Step 1: Root and subagent both working
        let step1 = MonitorSnapshot(
            capturedAt: "2026-12-21T09:30:02.000Z",
            sessions: [
                MonitorSessionAggregate(
                    sessionId: "agy:parent-1",
                    harness: agyHarness,
                    rootInstanceId: "agy:parent-1",
                    aggregatedState: .working,
                    rootState: .working,
                    rootReason: "running",
                    countsByState: MonitorStateCounts(working: 2),
                    updatedAt: "2026-12-21T09:30:02.000Z",
                    instances: [
                        makeInstance(id: "agy:parent-1", state: .working, reason: "running", turnGen: 1, stateSince: "2026-12-21T09:30:01.000Z"),
                        makeInstance(id: "agy:child-1", parentID: "agy:parent-1", state: .working, reason: "running", turnGen: 1, stateSince: "2026-12-21T09:30:02.000Z"),
                    ]
                ),
            ]
        )
        store.ingestSnapshot(step1)
        XCTAssertEqual(store.sessions.first?.displayState, .working)
        XCTAssertEqual(finishedNotifications, 0)

        // Step 2: Root receives Stop (rootState=.finished) while child-1 is STILL working
        clock.advance(byMilliseconds: 2000)
        let step2 = MonitorSnapshot(
            capturedAt: "2026-12-21T09:30:04.000Z",
            sessions: [
                MonitorSessionAggregate(
                    sessionId: "agy:parent-1",
                    harness: agyHarness,
                    rootInstanceId: "agy:parent-1",
                    aggregatedState: .working,
                    rootState: .finished,
                    rootReason: "turn_completed",
                    countsByState: MonitorStateCounts(working: 1, finished: 1),
                    updatedAt: "2026-12-21T09:30:04.000Z",
                    instances: [
                        makeInstance(id: "agy:parent-1", state: .finished, reason: "turn_completed", turnGen: 1, stateSince: "2026-12-21T09:30:04.000Z"),
                        makeInstance(id: "agy:child-1", parentID: "agy:parent-1", state: .working, reason: "running", turnGen: 1, stateSince: "2026-12-21T09:30:02.000Z"),
                    ]
                ),
            ]
        )
        store.ingestSnapshot(step2)
        let whileWorking = try XCTUnwrap(store.sessions.first { $0.id == "agy:parent-1" })
        XCTAssertEqual(whileWorking.displayState, .working)
        XCTAssertFalse(whileWorking.hasUnseenFinished)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(finishedNotifications, 0)

        // Step 3: Child completes -> session transitions to finished with EXACTLY ONE completion reminder
        clock.advance(byMilliseconds: 3000)
        let step3 = MonitorSnapshot(
            capturedAt: "2026-12-21T09:30:07.000Z",
            sessions: [
                MonitorSessionAggregate(
                    sessionId: "agy:parent-1",
                    harness: agyHarness,
                    rootInstanceId: "agy:parent-1",
                    aggregatedState: .finished,
                    rootState: .finished,
                    rootReason: "turn_completed",
                    countsByState: MonitorStateCounts(finished: 2),
                    updatedAt: "2026-12-21T09:30:07.000Z",
                    instances: [
                        makeInstance(id: "agy:parent-1", state: .finished, reason: "turn_completed", turnGen: 1, stateSince: "2026-12-21T09:30:04.000Z"),
                        makeInstance(id: "agy:child-1", parentID: "agy:parent-1", state: .finished, reason: "turn_completed", turnGen: 1, stateSince: "2026-12-21T09:30:07.000Z"),
                    ]
                ),
            ]
        )
        store.ingestSnapshot(step3)
        let finishedSession = try XCTUnwrap(store.sessions.first { $0.id == "agy:parent-1" })
        XCTAssertEqual(finishedSession.displayState, .finished)
        XCTAssertTrue(finishedSession.hasUnseenFinished)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["agy:parent-1"])
        XCTAssertEqual(finishedNotifications, 1)

        // Step 4: Duplicate snapshot does not re-notify
        clock.advance(byMilliseconds: 1000)
        store.ingestSnapshot(step3)
        XCTAssertEqual(finishedNotifications, 1)
    }

    func testScenario_antigravityStandaloneAndT3HostIsolation() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-agy-t3-iso-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        try "env-agy-iso".write(
            to: sandbox.appendingPathComponent("environment-id"),
            atomically: true,
            encoding: .utf8
        )
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(sandbox.appendingPathComponent("statev2.sqlite").path, &db), SQLITE_OK)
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
            ('proj-t3-agy', 'T3 AGY Workspace', '/Users/dev/t3-agy-workspace', NULL, NULL, '2026-12-21T12:00:00Z');
        INSERT INTO orchestration_v2_projection_threads VALUES
            ('t3-agy-thread-1', 'proj-t3-agy', 'T3 Antigravity Thread', 'pt-agy-1', NULL, NULL, '2026-12-21T12:00:00Z',
             '{"lineage":{"parentThreadId":null,"relationshipToParent":null,"rootThreadId":"t3-agy-thread-1"}}');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('pt-agy-1', 't3-agy-thread-1', 't3-main-1', 'antigravity', 1, '2026-12-21T12:00:00Z',
             '{"nativeThreadRef":{"driver":"antigravity","nativeId":"t3-main-1"}}');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)

        let t3Host = T3HostAdapter(
            userdataDirectoryPath: sandbox.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let prefsStore = PreferenceStore(
            url: sandbox.appendingPathComponent("preferences.json"),
            writeMode: .synchronous
        )
        let baseDate = try XCTUnwrap(DeckSession.parseISO8601("2026-12-21T12:00:00.000Z"))
        let clock = ScenarioReminderClock(initialNow: baseDate)
        let agyHarness = try XCTUnwrap(DeckHarness(rawValue: "agy"))
        let store = DeckStore(
            t3Host: t3Host,
            persistence: prefsStore,
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: t3Host, nowProvider: { baseDate }),
            hostRouter: ControllableHostRouter()
        )
        store.reminderClock = clock

        func makeSession(id: String, cwd: String, state: DeckState, reason: String, at: String) -> MonitorSessionAggregate {
            MonitorSessionAggregate(
                sessionId: id,
                harness: agyHarness,
                rootInstanceId: id,
                aggregatedState: state,
                rootState: state,
                rootReason: reason,
                countsByState: state == .working ? MonitorStateCounts(working: 1) : MonitorStateCounts(finished: 1),
                updatedAt: at,
                instances: [
                    MonitorInstanceState(
                        instanceId: id,
                        sessionId: id,
                        harness: agyHarness,
                        primaryState: state,
                        reason: reason,
                        lifecycle: .alive,
                        stateSince: at,
                        lastSeenAt: at,
                        turnGeneration: 1,
                        metadata: MonitorInstanceMetadata(cwd: cwd, workspaceRoot: cwd)
                    ),
                ]
            )
        }

        // First scan: both T3 Antigravity session and standalone Antigravity session are working simultaneously
        let workingBoth = MonitorSnapshot(
            capturedAt: "2026-12-21T12:00:05.000Z",
            sessions: [
                makeSession(id: "agy:t3-main-1", cwd: "/Users/dev/t3-agy-workspace", state: .working, reason: "running", at: "2026-12-21T12:00:05.000Z"),
                makeSession(id: "agy:client-main-1", cwd: "/Users/dev/agy-standalone-repo", state: .working, reason: "running", at: "2026-12-21T12:00:05.000Z"),
            ]
        )
        store.ingestSnapshot(workingBoth)

        let t3Session = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-agy-thread-1" })
        let standaloneSession = try XCTUnwrap(store.sessions.first { $0.id == "agy:client-main-1" })
        XCTAssertEqual(t3Session.host.kind, .t3)
        XCTAssertEqual(t3Session.nativeSessionId, "t3-main-1")
        XCTAssertNotEqual(standaloneSession.host.kind, .t3, "Standalone agy session MUST NOT leak into T3 host")
        XCTAssertEqual(standaloneSession.nativeSessionId, "client-main-1")

        // Second scan: T3 session finishes while standalone remains working; reminders never cross hosts
        clock.advance(byMilliseconds: 5000)
        let t3FinishedStandaloneWorking = MonitorSnapshot(
            capturedAt: "2026-12-21T12:00:10.000Z",
            sessions: [
                makeSession(id: "agy:t3-main-1", cwd: "/Users/dev/t3-agy-workspace", state: .finished, reason: "turn_completed", at: "2026-12-21T12:00:10.000Z"),
                makeSession(id: "agy:client-main-1", cwd: "/Users/dev/agy-standalone-repo", state: .working, reason: "running", at: "2026-12-21T12:00:05.000Z"),
            ]
        )
        store.ingestSnapshot(t3FinishedStandaloneWorking)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-agy-thread-1"])
        XCTAssertEqual(store.sessions.first { $0.id == "t3:t3-agy-thread-1" }?.hasUnseenFinished, true)
        XCTAssertEqual(store.sessions.first { $0.id == "agy:client-main-1" }?.displayState, .working)
        XCTAssertEqual(store.sessions.first { $0.id == "agy:client-main-1" }?.hasUnseenFinished, false)
    }

    func testScenario_antigravityFailureDiagnosticsPinpointEntryScenarioAndStep() async throws {
        var scenario = try ScenarioReplayEngine.loadScenario(scenarioID: "antigravity-hook-native")
        guard let idx = scenario.steps.firstIndex(where: { $0.stepId == "hook-turn-1-stop-fully-idle" }) else {
            return XCTFail("Expected step hook-turn-1-stop-fully-idle")
        }
        scenario.steps[idx].expect?.store?.hasUnseenFinished = false

        let report = try await ScenarioReplayEngine.replay(scenario: scenario)
        XCTAssertFalse(report.failures.isEmpty)
        let failure = try XCTUnwrap(report.failures.first)
        XCTAssertEqual(failure.scenarioID, "antigravity-hook-native")
        XCTAssertEqual(failure.stepID, "hook-turn-1-stop-fully-idle")
        XCTAssertEqual(failure.turnID, "turn-1")
        XCTAssertEqual(failure.checkLocation, "adapter_translation")
        XCTAssertTrue(failure.formattedMessage.contains("[entry: hook]"), "Expected [entry: hook] in \(failure.formattedMessage)")
        XCTAssertTrue(failure.formattedMessage.contains("[scenario: antigravity-hook-native]"))
        XCTAssertTrue(failure.formattedMessage.contains("[step: hook-turn-1-stop-fully-idle]"))
        XCTAssertTrue(failure.formattedMessage.contains("[turn: turn-1]"))
        XCTAssertTrue(failure.formattedMessage.contains("[checkLocation: adapter_translation]"))
    }
}
