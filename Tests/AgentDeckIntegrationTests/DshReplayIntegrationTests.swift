@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
import Foundation
import SQLite3
import XCTest

// MARK: - DSH Native Scenario JSON Models (Swift L2 Consumer)

private struct DSHScenarioSessionExpectation: Codable, Equatable, Sendable {
    var sessionId: String
    var harness: String?
    var displayState: String?
    var state: String?
    var hasUnseenFinished: Bool?
    var hasUnseenError: Bool?
    var inAttentionQueue: Bool?
    var pendingBlockerCount: Int?
    var hostKind: String?
    var supportsJump: Bool?
    var supportsHostActions: Bool?
}

private struct DSHScenarioStoreExpectation: Codable, Equatable, Sendable {
    var sessionCount: Int?
    var attentionQueueCount: Int?
    var attentionQueueIds: [String]?
    var finishedCount: Int?
    var errorCount: Int?
    var pendingCount: Int?
    var runningCount: Int?
    var notificationCountTotal: Int?
    var notificationDelta: Int?
    // Single-session convenience fields
    var sessionId: String?
    var harness: String?
    var displayState: String?
    var state: String?
    var hasUnseenFinished: Bool?
    var hasUnseenError: Bool?
    var inAttentionQueue: Bool?
    var pendingBlockerCount: Int?
    var hostKind: String?
    var supportsJump: Bool?
    var supportsHostActions: Bool?
    // Multi-session assertions
    var sessions: [DSHScenarioSessionExpectation]?
}

private struct DSHScenarioStepExpectation: Codable, Equatable, Sendable {
    var store: DSHScenarioStoreExpectation?
}

private struct DSHScenarioHostAction: Codable, Equatable, Sendable {
    var kind: String
    var sessionId: String?
}

private struct DSHScenarioStepSpec: Codable, Equatable, Sendable {
    var stepId: String
    var turnId: String?
    var checkLocation: String
    var description: String
    var advanceMs: Int?
    var hostAction: DSHScenarioHostAction?
    var expect: DSHScenarioStepExpectation?
    var dshEvents: [JSONValue]?
    var tickAfterEvents: Bool?
}

private struct DSHScenarioSpec: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var scenarioId: String
    var title: String
    var description: String?
    var harness: String
    var entryMethod: String
    var entryPoint: String?
    var dshProfiles: [String]?
    var countsTowardNativeCoverage: Bool
    var host: ScenarioHostSpec
    var monitorProtocolVersion: String
    var vendorMonitorCommit: String
    var checkLocations: [String]
    var baseTime: String
    var initialSessions: [ScenarioInitialSession]
    var turns: [ScenarioTurnDeclaration]
    var steps: [DSHScenarioStepSpec]
}

private struct NodeDSHReplayStep: Decodable, Sendable {
    let stepId: String
    let turnId: String?
    let checkLocation: String
    let timestampMs: Int64
    let timestampIso: String
    let hadNativeEvents: Bool
    let snapshot: MonitorSnapshot
}

private struct NodeDSHReplayPayload: Decodable, Sendable {
    let entryPoint: String
    let scenarioId: String
    let monitorProtocolVersion: String
    let vendorMonitorCommit: String
    let profiles: [String]
    let steps: [NodeDSHReplayStep]
}

private struct DSHReplayFailure: Equatable, Sendable {
    let entryPoint: String
    let scenarioID: String
    let stepID: String
    let turnID: String?
    let checkLocation: String
    let field: String
    let expected: String
    let actual: String

    var formattedMessage: String {
        let turnLabel = turnID ?? "none"
        return "[entryPoint: \(entryPoint)] [scenario: \(scenarioID)] [step: \(stepID)] [turn: \(turnLabel)] [checkLocation: \(checkLocation)] store.\(field) mismatch: expected \(expected), actual \(actual)"
    }
}

private struct DSHReplayReport: Sendable {
    let entryPoint: String
    let scenarioID: String
    let failures: [DSHReplayFailure]
    let notificationCountTotal: Int
    let t3DatabaseOpenCount: Int
    let finalSessionIDs: [String]
    let finalHostKindsBySessionID: [String: DeckHostKind]

    var failureSummary: String {
        failures.map(\.formattedMessage).joined(separator: "\n")
    }
}

private struct UnexpectedDSHWorkspaceProbe: WorkspaceHostProbing {
    func resolveHost(forWorkspacePath path: String) -> DeckHost? {
        XCTFail("Observer-only DSH sessions must NEVER invoke workspace host inference for \(path)")
        return .vscode(workspacePath: path)
    }
}

// MARK: - Swift L2 DSH Native Replay Integration Tests

@MainActor
final class DSHReplayIntegrationTests: XCTestCase {
    func testScenario_dshWebPluginNative() async throws {
        let report = try await replayDSHScenario(scenarioID: "dsh-web-plugin-native")
        XCTAssertEqual(report.entryPoint, "dsh_web_plugin")
        XCTAssertEqual(report.scenarioID, "dsh-web-plugin-native")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertEqual(report.notificationCountTotal, 3)
        XCTAssertEqual(report.t3DatabaseOpenCount, 0, "DSH Web observer sessions must never touch T3 SQLite")
    }

    func testScenario_dshDesktopPluginNative() async throws {
        let report = try await replayDSHScenario(scenarioID: "dsh-desktop-plugin-native")
        XCTAssertEqual(report.entryPoint, "dsh_desktop_plugin")
        XCTAssertEqual(report.scenarioID, "dsh-desktop-plugin-native")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertEqual(report.notificationCountTotal, 3)
        XCTAssertEqual(report.t3DatabaseOpenCount, 0, "DSH Desktop observer sessions must never touch T3 SQLite")
    }

    func testScenario_dshDualHostConcurrent() async throws {
        let report = try await replayDSHScenario(scenarioID: "dsh-dual-host-concurrent")
        XCTAssertEqual(report.entryPoint, "dsh_web_plugin+dsh_desktop_plugin")
        XCTAssertEqual(report.scenarioID, "dsh-dual-host-concurrent")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertEqual(report.notificationCountTotal, 5)
        XCTAssertEqual(report.t3DatabaseOpenCount, 0, "Colliding native session ID across DSH Web & Desktop must never open T3 SQLite")
        XCTAssertEqual(Set(report.finalSessionIDs), ["dsh:shared-sess-01", "dsh-desktop:shared-sess-01"])
        XCTAssertEqual(report.finalHostKindsBySessionID["dsh:shared-sess-01"], .observer)
        XCTAssertEqual(report.finalHostKindsBySessionID["dsh-desktop:shared-sess-01"], .observer)
    }

    func testDshDualHost_swappedOrderDuplicateRequestsAndTempStorageRestart() async throws {
        // Load canonical dual-host scenario, swap cross-host event order (Web-first vs Desktop-first),
        // duplicate gateway requests, and replay duplicate snapshots across temp storage restart.
        let baseURL = ScenarioReplayEngine.scenarioURL(for: "dsh-dual-host-concurrent")
        var raw = try JSONDecoder().decode(DSHScenarioSpec.self, from: Data(contentsOf: baseURL))
        raw.scenarioId = "dsh-dual-host-swapped-swift"

        if let createIdx = raw.steps.firstIndex(where: { $0.stepId == "dual-sessions-created-same-native-id" }),
           var events = raw.steps[createIdx].dshEvents {
            events.reverse()
            raw.steps[createIdx].dshEvents = events
        }

        if let reqIdx = raw.steps.firstIndex(where: { $0.stepId == "dual-simultaneous-question-and-approval" }),
           let events = raw.steps[reqIdx].dshEvents {
            // Keep turn_start before gateway_pending, reverse Web vs Desktop order, and duplicate each gateway request
            var turnStarts: [JSONValue] = []
            var gatewayPolls: [JSONValue] = []
            for ev in events {
                if case .object(let dict) = ev, case .string(let kind) = dict["kind"] {
                    if kind == "turn_start" {
                        turnStarts.append(ev)
                    } else if kind == "gateway_pending" {
                        var duplicated = dict
                        if case .array(let items) = dict["events"] {
                            duplicated["events"] = .array(items + items)
                        }
                        gatewayPolls.append(.object(duplicated))
                    }
                }
            }
            turnStarts.reverse()
            gatewayPolls.reverse()
            raw.steps[reqIdx].dshEvents = turnStarts + gatewayPolls
        }

        let report = try await replayDSHScenario(spec: raw, replayDuplicateSnapshotsOnRestart: true)
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertEqual(report.notificationCountTotal, 5, "Swapped order, duplicate requests, and restart must keep exact notification count")
        XCTAssertEqual(report.t3DatabaseOpenCount, 0)
        XCTAssertEqual(Set(report.finalSessionIDs), ["dsh:shared-sess-01", "dsh-desktop:shared-sess-01"])
        XCTAssertEqual(report.finalHostKindsBySessionID["dsh:shared-sess-01"], .observer)
        XCTAssertEqual(report.finalHostKindsBySessionID["dsh-desktop:shared-sess-01"], .observer)
    }

    func testDshReplay_failureDiagnosticsPinpointEntryPointScenarioAndStep() async throws {
        let baseURL = ScenarioReplayEngine.scenarioURL(for: "dsh-web-plugin-native")
        var spec = try JSONDecoder().decode(DSHScenarioSpec.self, from: Data(contentsOf: baseURL))
        guard let idx = spec.steps.firstIndex(where: { $0.stepId == "web-approval-requested" }) else {
            return XCTFail("Expected step web-approval-requested")
        }
        spec.steps[idx].expect?.store?.pendingBlockerCount = 99

        let report = try await replayDSHScenario(spec: spec)
        XCTAssertFalse(report.failures.isEmpty)
        let failure = try XCTUnwrap(report.failures.first)
        XCTAssertEqual(failure.entryPoint, "dsh_web_plugin")
        XCTAssertEqual(failure.scenarioID, "dsh-web-plugin-native")
        XCTAssertEqual(failure.stepID, "web-approval-requested")
        XCTAssertEqual(failure.turnID, "web-turn-1")
        XCTAssertEqual(failure.checkLocation, "adapter_translation")
        XCTAssertTrue(failure.formattedMessage.contains("[entryPoint: dsh_web_plugin]"))
        XCTAssertTrue(failure.formattedMessage.contains("[scenario: dsh-web-plugin-native]"))
        XCTAssertTrue(failure.formattedMessage.contains("[step: web-approval-requested]"))
        XCTAssertTrue(failure.formattedMessage.contains("[turn: web-turn-1]"))
        XCTAssertTrue(failure.formattedMessage.contains("[checkLocation: adapter_translation]"))
    }

    // MARK: - Private Replay Harness (Real Bundled DSH Adapter + Real DeckStore + Real HostResolver + Temp Storage)

    private func replayDSHScenario(scenarioID: String) async throws -> DSHReplayReport {
        let url = ScenarioReplayEngine.scenarioURL(for: scenarioID)
        let spec = try JSONDecoder().decode(DSHScenarioSpec.self, from: Data(contentsOf: url))
        return try await replayDSHScenario(spec: spec, scenarioFileURL: url)
    }

    private func replayDSHScenario(
        spec: DSHScenarioSpec,
        scenarioFileURL: URL? = nil,
        replayDuplicateSnapshotsOnRestart: Bool = false
    ) async throws -> DSHReplayReport {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-dsh-l2-\(spec.scenarioId)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let effectiveScenarioURL: URL
        if let scenarioFileURL {
            effectiveScenarioURL = scenarioFileURL
        } else {
            let tempScenarioURL = tempDir.appendingPathComponent("\(spec.scenarioId).json")
            let data = try JSONEncoder().encode(spec)
            try data.write(to: tempScenarioURL)
            effectiveScenarioURL = tempScenarioURL
        }

        // Emit real MonitorSnapshots through Vendor/agent-monitor/src/adapters/dsh.js + MonitorCore.
        let payload = try emitDSHMonitorSnapshots(scenarioURL: effectiveScenarioURL)
        let monitorStepByID = Dictionary(uniqueKeysWithValues: payload.steps.map { ($0.stepId, $0) })

        guard let baseDate = DeckSession.parseISO8601(spec.baseTime) else {
            throw ScenarioReplayError.invalidBaseTime(spec.baseTime)
        }

        // Provision an isolated colliding T3 SQLite database so HostResolver proves DSH sessions
        // NEVER get hijacked by a T3 thread with the exact same native session ID.
        let t3Dir = tempDir.appendingPathComponent("t3-userdata", isDirectory: true)
        try FileManager.default.createDirectory(at: t3Dir, withIntermediateDirectories: true)
        try Self.createCollidingT3Database(in: t3Dir, collidingNativeIDs: ["shared-sess-01", "sess-web-01", "sess-desktop-01"])

        let t3Host = T3HostAdapter(
            userdataDirectoryPath: t3Dir.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let hostResolver = HostResolver(t3Host: t3Host, workspaceHostProbe: UnexpectedDSHWorkspaceProbe())
        let prefsURL = tempDir.appendingPathComponent("preferences.json")

        var projects: [DeckProject] = []
        var seenPaths: Set<String> = []
        for s in spec.initialSessions {
            if let path = s.workspaceRoot ?? s.cwd, seenPaths.insert(path).inserted {
                projects.append(DeckProject(path: path))
            }
        }

        let clock = ScenarioReminderClock(initialNow: baseDate)
        var notificationCountTotal = 0

        func makeStore() -> DeckStore {
            let readStateStore = FileSessionReadStateStore(preferencesURL: prefsURL)
            let instance = DeckStore(
                t3Host: t3Host,
                persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: projects)),
                defaultProject: projects.first?.path,
                hostResolver: hostResolver,
                hostRouter: ControllableHostRouter(),
                readStateStore: readStateStore
            )
            instance.reminderClock = clock
            instance.didTransition = { _ in
                notificationCountTotal += 1
            }
            return instance
        }

        var store = makeStore()
        var failures: [DSHReplayFailure] = []

        for step in spec.steps {
            guard let monitorStep = monitorStepByID[step.stepId] else {
                throw ScenarioReplayError.missingSnapshotForStep(step.stepId)
            }

            if let advanceMs = step.advanceMs, advanceMs > 0 {
                clock.advance(byMilliseconds: advanceMs)
            }

            let notificationsBefore = notificationCountTotal

            if step.hostAction?.kind == "restart_store" {
                // Flush pending read-state writes cleanly before simulating process restart,
                // then re-create DeckStore backed by the SAME temp FileSessionReadStateStore!
                store.flushPersistence()
                store = makeStore()
                store.ingestSnapshot(monitorStep.snapshot)
                if replayDuplicateSnapshotsOnRestart {
                    store.ingestSnapshot(monitorStep.snapshot)
                }
            } else {
                if monitorStep.hadNativeEvents {
                    store.ingestSnapshot(monitorStep.snapshot)
                }
                if let action = step.hostAction {
                    switch action.kind {
                    case "acknowledge":
                        if let sessionID = action.sessionId {
                            store.acknowledgeSession(sessionID)
                        }
                    default:
                        break
                    }
                }
            }

            let notificationDelta = notificationCountTotal - notificationsBefore

            if let storeExpect = step.expect?.store {
                failures.append(
                    contentsOf: evaluateStoreExpectation(
                        storeExpect,
                        entryPoint: payload.entryPoint,
                        scenarioID: spec.scenarioId,
                        step: step,
                        store: store,
                        notificationCountTotal: notificationCountTotal,
                        notificationDelta: notificationDelta
                    )
                )
            }
        }

        let hostKinds = Dictionary(uniqueKeysWithValues: store.sessions.map { ($0.id, $0.host.kind) })
        return DSHReplayReport(
            entryPoint: payload.entryPoint,
            scenarioID: spec.scenarioId,
            failures: failures,
            notificationCountTotal: notificationCountTotal,
            t3DatabaseOpenCount: t3Host.databaseOpenCount,
            finalSessionIDs: store.sessions.map(\.id),
            finalHostKindsBySessionID: hostKinds
        )
    }

    private func evaluateStoreExpectation(
        _ expect: DSHScenarioStoreExpectation,
        entryPoint: String,
        scenarioID: String,
        step: DSHScenarioStepSpec,
        store: DeckStore,
        notificationCountTotal: Int,
        notificationDelta: Int
    ) -> [DSHReplayFailure] {
        var failures: [DSHReplayFailure] = []
        let checkLocation = step.checkLocation

        func check<T: Equatable>(_ field: String, expected: T?, actual: T) {
            guard let expected else { return }
            if expected != actual {
                failures.append(
                    DSHReplayFailure(
                        entryPoint: entryPoint,
                        scenarioID: scenarioID,
                        stepID: step.stepId,
                        turnID: step.turnId,
                        checkLocation: checkLocation,
                        field: field,
                        expected: String(describing: expected),
                        actual: String(describing: actual)
                    )
                )
            }
        }

        check("sessionCount", expected: expect.sessionCount, actual: store.sessions.count)
        check("attentionQueueCount", expected: expect.attentionQueueCount, actual: store.attentionQueue.count)
        check("attentionQueueIds", expected: expect.attentionQueueIds, actual: store.attentionQueue.map(\.id))
        check("finishedCount", expected: expect.finishedCount, actual: store.finishedCount)
        check("errorCount", expected: expect.errorCount, actual: store.errorCount)
        check("pendingCount", expected: expect.pendingCount, actual: store.pendingCount)
        check("runningCount", expected: expect.runningCount, actual: store.runningCount)
        check("notificationCountTotal", expected: expect.notificationCountTotal, actual: notificationCountTotal)
        check("notificationDelta", expected: expect.notificationDelta, actual: notificationDelta)

        func evaluateSession(_ sessionExpect: DSHScenarioSessionExpectation) {
            guard let session = store.sessions.first(where: { $0.id == sessionExpect.sessionId }) else {
                failures.append(
                    DSHReplayFailure(
                        entryPoint: entryPoint,
                        scenarioID: scenarioID,
                        stepID: step.stepId,
                        turnID: step.turnId,
                        checkLocation: checkLocation,
                        field: "sessionId",
                        expected: sessionExpect.sessionId,
                        actual: String(describing: store.sessions.map(\.id))
                    )
                )
                return
            }
            let prefix = sessionExpect.sessionId
            check("\(prefix).harness", expected: sessionExpect.harness, actual: session.harness.rawValue)
            check("\(prefix).displayState", expected: sessionExpect.displayState, actual: session.displayState.rawValue)
            check("\(prefix).state", expected: sessionExpect.state, actual: session.state.rawValue)
            check("\(prefix).hasUnseenFinished", expected: sessionExpect.hasUnseenFinished, actual: session.hasUnseenFinished)
            check("\(prefix).hasUnseenError", expected: sessionExpect.hasUnseenError, actual: session.hasUnseenError)
            check("\(prefix).inAttentionQueue", expected: sessionExpect.inAttentionQueue, actual: store.attentionQueue.contains { $0.id == session.id })
            check("\(prefix).pendingBlockerCount", expected: sessionExpect.pendingBlockerCount, actual: session.pendingBlockers.count)
            check("\(prefix).hostKind", expected: sessionExpect.hostKind, actual: session.host.kind.rawValue)
            check("\(prefix).supportsJump", expected: sessionExpect.supportsJump, actual: session.host.supportsJump)
            check("\(prefix).supportsHostActions", expected: sessionExpect.supportsHostActions, actual: session.host.supportsHostActions)
        }

        if let sessionID = expect.sessionId {
            evaluateSession(
                DSHScenarioSessionExpectation(
                    sessionId: sessionID,
                    harness: expect.harness,
                    displayState: expect.displayState,
                    state: expect.state,
                    hasUnseenFinished: expect.hasUnseenFinished,
                    hasUnseenError: expect.hasUnseenError,
                    inAttentionQueue: expect.inAttentionQueue,
                    pendingBlockerCount: expect.pendingBlockerCount,
                    hostKind: expect.hostKind,
                    supportsJump: expect.supportsJump,
                    supportsHostActions: expect.supportsHostActions
                )
            )
        }

        for sessionExpect in expect.sessions ?? [] {
            evaluateSession(sessionExpect)
        }

        return failures
    }

    private func emitDSHMonitorSnapshots(scenarioURL: URL) throws -> NodeDSHReplayPayload {
        guard let node = NodeRuntimeResolver.resolve(probeLoginShellPath: false)
                ?? NodeRuntimeResolver.resolve() else {
            throw ScenarioReplayError.nodeRuntimeUnavailable
        }

        let scriptURL = ScenarioReplayEngine.repoRootURL
            .appendingPathComponent("Tests", isDirectory: true)
            .appendingPathComponent("AgentMonitorTests", isDirectory: true)
            .appendingPathComponent("dsh-native-replay.mjs")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: node.executablePath)
        process.arguments = [scriptURL.path, "--emit-snapshots", scenarioURL.path]
        process.currentDirectoryURL = ScenarioReplayEngine.repoRootURL

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let stderrText = String(data: stderrData, encoding: .utf8) ?? ""
            throw ScenarioReplayError.monitorReplayFailed(
                exitCode: process.terminationStatus,
                stderr: stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        return try JSONDecoder().decode(NodeDSHReplayPayload.self, from: stdoutData)
    }

    private static func createCollidingT3Database(in userdataDir: URL, collidingNativeIDs: [String]) throws {
        try "local\n".write(to: userdataDir.appendingPathComponent("environment-id"), atomically: true, encoding: .utf8)
        let dbPath = userdataDir.appendingPathComponent("statev2.sqlite").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
            XCTFail("Failed to create temp colliding T3 DB")
            return
        }
        defer { sqlite3_close(db) }

        let schemaSQL = """
        CREATE TABLE projection_projects (
            project_id TEXT PRIMARY KEY,
            workspace_root TEXT,
            updated_at TEXT,
            archived_at TEXT,
            deleted_at TEXT
        );
        CREATE TABLE orchestration_v2_projection_threads (
            thread_id TEXT PRIMARY KEY,
            project_id TEXT,
            title TEXT,
            payload_json TEXT,
            archived_at TEXT,
            deleted_at TEXT
        );
        CREATE TABLE orchestration_v2_projection_provider_threads (
            thread_id TEXT,
            provider_session_id TEXT,
            driver TEXT,
            payload_json TEXT,
            updated_at TEXT,
            last_run_ordinal INTEGER
        );
        """
        XCTAssertEqual(sqlite3_exec(db, schemaSQL, nil, nil, nil), SQLITE_OK)

        for (index, nativeID) in collidingNativeIDs.enumerated() {
            let threadID = "colliding-t3-thread-\(index)"
            let insertSQL = """
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('\(threadID)', NULL, 'Colliding T3 Thread', '{}', NULL, NULL);
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('\(threadID)', '\(nativeID)', NULL, '{}', '2026-12-21T08:00:00Z', 1);
            """
            XCTAssertEqual(sqlite3_exec(db, insertSQL, nil, nil, nil), SQLITE_OK)
        }
    }
}
