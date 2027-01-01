@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
@testable import AgentDeckUI
import Foundation
import SQLite3
import XCTest

// MARK: - Codex Native Scenario Swift Models

private struct CodexStoreExpectation: Codable, Equatable, Sendable {
    var sessionCount: Int?
    var sessionId: String?
    var displayState: String?
    var displayStateTitle: String?
    var state: String?
    var isStale: Bool?
    var turnGeneration: Int?
    var hasUnseenFinished: Bool?
    var hasUnseenError: Bool?
    var inAttentionQueue: Bool?
    var attentionQueueCount: Int?
    var attentionQueueIds: [String]?
    var finishedCount: Int?
    var errorCount: Int?
    var pendingCount: Int?
    var runningCount: Int?
    var pendingHostQuestionCount: Int?
    var unknownCount: Int?
    var stateSince: String?
    var notificationCountTotal: Int?
    var notificationDelta: Int?
    var jumpCountTotal: Int?
    var siblingSessionId: String?
    var siblingDisplayState: String?
    var siblingPendingHostQuestionCount: Int?
}

private struct CodexStepExpectation: Codable, Equatable, Sendable {
    var store: CodexStoreExpectation?
}

private struct CodexStepSpec: Codable, Equatable, Sendable {
    var stepId: String
    var turnId: String?
    var checkLocation: String
    var description: String
    var advanceMs: Int?
    var duplicateSnapshot: Bool?
    var t3Sql: [String]?
    var captureSessionRef: ScenarioCaptureSessionRef?
    var hostAction: ScenarioHostActionSpec?
    var expect: CodexStepExpectation?
}

private struct CodexScenarioSpec: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var scenarioId: String
    var title: String
    var harness: String
    var entryMethod: String
    var countsTowardNativeCoverage: Bool
    var host: ScenarioHostSpec
    var monitorProtocolVersion: String
    var vendorMonitorCommit: String
    var checkLocations: [String]
    var baseTime: String
    var initialSessions: [ScenarioInitialSession]
    var turns: [ScenarioTurnDeclaration]
    var steps: [CodexStepSpec]
}

private struct CodexNodeStepPayload: Decodable, Sendable {
    let stepId: String
    let turnId: String?
    let checkLocation: String
    let timestampMs: Int64
    let timestampIso: String
    let hadMonitorInput: Bool
    let adapterEmittedTypes: [String]
    let adapterSourceKinds: [String]
    let scanScope: String?
    let snapshot: MonitorSnapshot
}

private struct CodexNodeReplayPayload: Decodable, Sendable {
    let scenarioId: String
    let entryPoint: String
    let monitorProtocolVersion: String
    let vendorMonitorCommit: String
    let observedSourceKinds: [String]
    let steps: [CodexNodeStepPayload]
}

private struct CodexReplayFailure: Equatable, Sendable {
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

private struct CodexReplayReport: Sendable {
    let entryPoint: String
    let scenarioID: String
    let observedSourceKinds: [String]
    let verifiedCheckLocations: Set<String>
    let failures: [CodexReplayFailure]
    let notificationCountTotal: Int
    let jumpCountTotal: Int
    let quickCommandsAllowedWhenStale: Bool?
    let lightingPriorityByStep: [String: AmbientStateKey?]

    var failureSummary: String {
        failures.map(\.formattedMessage).joined(separator: "\n")
    }
}

// MARK: - Isolated T3 SQLite Schema Helper (Zero Personal Data)

private final class IsolatedT3SQLiteDatabase {
    private var db: OpaquePointer?

    init(path: String) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let handle else {
            throw NSError(domain: "CodexReplay", code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey: "Failed to open isolated T3 statev2.sqlite at \(path)",
            ])
        }
        self.db = handle
        try execute("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE projection_projects (
                project_id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                workspace_root TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                deleted_at TEXT,
                archived_at TEXT,
                tracked_folders_json TEXT NOT NULL DEFAULT '[]'
            );
            CREATE TABLE orchestration_v2_projection_threads (
                thread_id TEXT PRIMARY KEY,
                project_id TEXT NOT NULL,
                title TEXT NOT NULL,
                default_provider TEXT NOT NULL,
                provider_instance_id TEXT,
                active_provider_thread_id TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                archived_at TEXT,
                deleted_at TEXT,
                payload_json TEXT NOT NULL
            );
            CREATE TABLE orchestration_v2_projection_provider_threads (
                provider_thread_id TEXT PRIMARY KEY,
                thread_id TEXT,
                owner_node_id TEXT,
                provider TEXT NOT NULL,
                provider_session_id TEXT,
                status TEXT NOT NULL,
                first_run_ordinal INTEGER,
                last_run_ordinal INTEGER,
                updated_at TEXT NOT NULL,
                payload_json TEXT NOT NULL,
                driver TEXT,
                provider_instance_id TEXT
            );
            CREATE TABLE orchestration_v2_projection_runs (
                run_id TEXT PRIMARY KEY,
                thread_id TEXT,
                provider_thread_id TEXT,
                ordinal INTEGER,
                completed_at TEXT,
                status TEXT NOT NULL
            );
            CREATE TABLE orchestration_v2_projection_nodes (
                node_id TEXT PRIMARY KEY,
                thread_id TEXT,
                run_id TEXT
            );
            CREATE TABLE orchestration_v2_projection_runtime_requests (
                runtime_request_id TEXT PRIMARY KEY,
                thread_id TEXT,
                node_id TEXT,
                kind TEXT,
                status TEXT,
                created_at TEXT,
                resolved_at TEXT,
                payload_json TEXT
            );
            """)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    func execute(_ sql: String) throws {
        guard let db else { return }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw NSError(domain: "CodexReplay", code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey: "Isolated T3 SQL failed: \(message)\nSQL: \(sql)",
            ])
        }
    }
}

// MARK: - Codex L2 Replay Engine

private enum CodexNativeL2Replay {
    static func scenarioURL(for scenarioID: String) -> URL {
        ScenarioReplayEngine.scenarioURL(for: scenarioID)
    }

    static func loadScenario(scenarioID: String) throws -> CodexScenarioSpec {
        let data = try Data(contentsOf: scenarioURL(for: scenarioID))
        return try JSONDecoder().decode(CodexScenarioSpec.self, from: data)
    }

    static func emitNativeSnapshots(scenarioURL: URL) throws -> CodexNodeReplayPayload {
        guard let node = NodeRuntimeResolver.resolve(probeLoginShellPath: false)
                ?? NodeRuntimeResolver.resolve() else {
            throw ScenarioReplayError.nodeRuntimeUnavailable
        }
        let scriptURL = ScenarioReplayEngine.repoRootURL
            .appendingPathComponent("Tests", isDirectory: true)
            .appendingPathComponent("AgentMonitorTests", isDirectory: true)
            .appendingPathComponent("codex-native-replay.mjs")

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

        return try JSONDecoder().decode(CodexNodeReplayPayload.self, from: stdoutData)
    }

    @MainActor
    static func replay(
        scenarioID: String,
        mutating: ((inout CodexScenarioSpec) -> Void)? = nil
    ) async throws -> CodexReplayReport {
        let fileURL = scenarioURL(for: scenarioID)
        var scenario = try loadScenario(scenarioID: scenarioID)
        mutating?(&scenario)

        let nodePayload = try emitNativeSnapshots(scenarioURL: fileURL)
        let nodeStepByID = Dictionary(uniqueKeysWithValues: nodePayload.steps.map { ($0.stepId, $0) })

        guard let baseDate = DeckSession.parseISO8601(scenario.baseTime) else {
            throw ScenarioReplayError.invalidBaseTime(scenario.baseTime)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-codex-l2-\(scenario.scenarioId)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var projects: [DeckProject] = []
        var seenPaths: Set<String> = []
        var hostsBySessionID: [String: DeckHost] = [:]
        var persistentIDs: Set<String> = []

        for initSession in scenario.initialSessions {
            let hostSpec = initSession.host ?? scenario.host
            let deckHost = hostSpec.toDeckHost(
                fallbackSessionID: initSession.sessionId,
                fallbackWorkspacePath: initSession.workspaceRoot ?? initSession.cwd
            )
            hostsBySessionID[initSession.sessionId] = deckHost
            if deckHost.kind == .codexDesktop || deckHost.kind == .t3 {
                persistentIDs.insert(initSession.sessionId)
            }
            if let path = initSession.workspaceRoot ?? initSession.cwd ?? hostSpec.workspacePath,
               seenPaths.insert(path).inserted {
                projects.append(DeckProject(path: path))
            }
        }

        let clock = ScenarioReminderClock(initialNow: baseDate)
        let router = ControllableHostRouter()
        let prefsURL = tempDir.appendingPathComponent("preferences.json")
        let readStateStore = FileSessionReadStateStore(preferencesURL: prefsURL)

        let usesRealT3SQLite = scenario.entryMethod == "t3_host_correlation"
            || scenario.steps.contains(where: { !($0.t3Sql ?? []).isEmpty })

        var t3DB: IsolatedT3SQLiteDatabase?
        let t3Host: T3HostAdapter
        let hostResolver: any SessionHostResolving
        let scenarioHostResolver: ScenarioHostResolver?

        if usesRealT3SQLite {
            let dbPath = tempDir.appendingPathComponent("statev2.sqlite").path
            try "env-demo-1\n".write(
                to: tempDir.appendingPathComponent("environment-id"),
                atomically: true,
                encoding: .utf8
            )
            t3DB = try IsolatedT3SQLiteDatabase(path: dbPath)
            t3Host = T3HostAdapter(
                userdataDirectoryPath: tempDir.path,
                applicationDirectories: [],
                cliSearchPaths: [],
                system: NoopT3SystemBackend()
            )
            hostResolver = HostResolver(t3Host: t3Host)
            scenarioHostResolver = nil
        } else {
            t3Host = .noop(availability: .available())
            let resolver = ScenarioHostResolver(
                hostsBySessionID: hostsBySessionID,
                persistentHostSessionIDs: persistentIDs
            )
            hostResolver = resolver
            scenarioHostResolver = resolver
        }

        let store = DeckStore(
            t3Host: t3Host,
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: projects)),
            defaultProject: projects.first?.path,
            hostResolver: hostResolver,
            hostRouter: router,
            readStateStore: readStateStore
        )
        store.reminderClock = clock

        var notificationCountTotal = 0
        store.didTransition = { _ in
            notificationCountTotal += 1
        }

        var capturedSessions: [String: DeckSession] = [:]
        var pendingJumpTasks: [String: Task<HostJumpOutcome, Never>] = [:]
        var lastIngestedSnapshot: MonitorSnapshot?
        var failures: [CodexReplayFailure] = []
        var verifiedCheckLocations: Set<String> = ["adapter_translation", "protocol_reduction"]
        var quickCommandsAllowedWhenStale: Bool?
        var lightingPriorityByStep: [String: AmbientStateKey?] = [:]

        defer {
            for (_, task) in pendingJumpTasks {
                task.cancel()
            }
        }

        for step in scenario.steps {
            guard let nodeStep = nodeStepByID[step.stepId] else {
                throw ScenarioReplayError.missingSnapshotForStep(step.stepId)
            }

            if let advanceMs = step.advanceMs, advanceMs > 0 {
                clock.advance(byMilliseconds: advanceMs)
            }

            if let statements = step.t3Sql, !statements.isEmpty, let t3DB {
                for sql in statements {
                    try t3DB.execute(sql)
                }
            }

            let notificationsBefore = notificationCountTotal

            if nodeStep.hadMonitorInput {
                store.ingestSnapshot(nodeStep.snapshot)
                lastIngestedSnapshot = nodeStep.snapshot
            } else if step.duplicateSnapshot == true, let prev = lastIngestedSnapshot {
                store.ingestSnapshot(prev)
            }

            // If both a monitor update AND duplicateSnapshot are requested on the same step,
            // re-ingest the identical snapshot to verify zero duplicate notifications/overwrites.
            if nodeStep.hadMonitorInput && step.duplicateSnapshot == true, let current = lastIngestedSnapshot {
                store.ingestSnapshot(current)
            }

            if let capture = step.captureSessionRef,
               let session = store.sessions.first(where: { $0.id == capture.sessionId }) {
                capturedSessions[capture.ref] = session
            }

            if let action = step.hostAction {
                verifiedCheckLocations.insert("host_action")
                try await executeHostAction(
                    action,
                    store: store,
                    router: router,
                    scenarioHostResolver: scenarioHostResolver,
                    baseDate: baseDate,
                    lastSnapshot: lastIngestedSnapshot ?? nodeStep.snapshot,
                    capturedSessions: capturedSessions,
                    pendingJumpTasks: &pendingJumpTasks
                )
            }

            let notificationsDelta = notificationCountTotal - notificationsBefore

            if let targetID = step.expect?.store?.sessionId,
               let target = store.sessions.first(where: { $0.id == targetID }),
               target.isStale {
                store.selectSession(target.id, acknowledge: false)
                quickCommandsAllowedWhenStale = store.canUseQuickCommandsOnSelection
            }

            lightingPriorityByStep[step.stepId] = store.surfaceSnapshot.ambientActivity
                .highestPriority(in: store.preferences.lighting)

            if let storeExpect = step.expect?.store {
                verifiedCheckLocations.insert(step.checkLocation)
                failures.append(contentsOf: evaluateStoreExpectation(
                    storeExpect,
                    entryPoint: scenario.entryMethod,
                    scenarioID: scenario.scenarioId,
                    step: step,
                    store: store,
                    router: router,
                    notificationCountTotal: notificationCountTotal,
                    notificationDelta: notificationsDelta
                ))
            }
        }

        return CodexReplayReport(
            entryPoint: scenario.entryMethod,
            scenarioID: scenario.scenarioId,
            observedSourceKinds: nodePayload.observedSourceKinds,
            verifiedCheckLocations: verifiedCheckLocations,
            failures: failures,
            notificationCountTotal: notificationCountTotal,
            jumpCountTotal: router.jumpedSessionIDs.count,
            quickCommandsAllowedWhenStale: quickCommandsAllowedWhenStale,
            lightingPriorityByStep: lightingPriorityByStep
        )
    }

    @MainActor
    private static func executeHostAction(
        _ action: ScenarioHostActionSpec,
        store: DeckStore,
        router: ControllableHostRouter,
        scenarioHostResolver: ScenarioHostResolver?,
        baseDate: Date,
        lastSnapshot: MonitorSnapshot,
        capturedSessions: [String: DeckSession],
        pendingJumpTasks: inout [String: Task<HostJumpOutcome, Never>]
    ) async throws {
        switch action.kind {
        case "start_jump":
            guard let sessionID = action.sessionId,
                  let target = store.sessions.first(where: { $0.id == sessionID }) else {
                return
            }
            let receiptID = action.receiptId ?? "receipt-\(sessionID)"
            if action.holdReceipt == true {
                router.planHoldNextJump(receiptID: receiptID)
                let task = Task { @MainActor in
                    await store.jumpSilently(to: target)
                }
                pendingJumpTasks[receiptID] = task
                await router.waitUntilReceiptHeld(receiptID: receiptID)
            } else {
                _ = await store.jumpSilently(to: target)
            }

        case "release_receipt":
            guard let receiptID = action.receiptId else { return }
            let outcomeKind = action.outcome ?? "opened_session"
            let errorMessage = action.errorMessage
            _ = router.releaseReceipt(receiptID: receiptID) { session in
                makeJumpOutcome(kind: outcomeKind, session: session, errorMessage: errorMessage)
            }
            if let task = pendingJumpTasks.removeValue(forKey: receiptID) {
                _ = await task.value
            }

        case "jump_and_confirm":
            guard let sessionID = action.sessionId,
                  let target = store.sessions.first(where: { $0.id == sessionID }) else {
                return
            }
            let receiptID = action.receiptId ?? "jump-\(sessionID)"
            let outcome = makeJumpOutcome(
                kind: action.outcome ?? "opened_session",
                session: target,
                errorMessage: action.errorMessage
            )
            router.planImmediateOutcome(receiptID: receiptID, outcome: outcome)
            _ = await store.jumpSilently(to: target)

        case "acknowledge":
            if let sessionID = action.sessionId {
                store.acknowledgeSession(sessionID)
            }

        case "acknowledge_displayed":
            if let ref = action.capturedSessionRef, let displayed = capturedSessions[ref] {
                store.acknowledgeSession(displayed)
            }

        case "stale_host_read_receipt", "host_read_receipt":
            guard let sessionID = action.sessionId, let scenarioHostResolver else { return }
            let offsetMs = action.readAtOffsetMsFromBase ?? 0
            let readDate = baseDate.addingTimeInterval(Double(offsetMs) / 1000.0)
            let nativeID = store.sessions.first(where: { $0.id == sessionID })?.nativeSessionId
                ?? sessionID.replacingOccurrences(of: "codex:", with: "")
            let evidence = HostCompletionEvidence.codex(
                nativeID: nativeID,
                readAt: readDate,
                unreadByIdentity: [:],
                readTurnID: action.readTurnId
            )
            scenarioHostResolver.setCompletionEvidence(evidence, for: sessionID)
            store.ingestSnapshot(lastSnapshot)

        default:
            break
        }
    }

    private static func makeJumpOutcome(
        kind: String,
        session: DeckSession,
        errorMessage: String?
    ) -> HostJumpOutcome {
        switch kind {
        case "opened_session":
            return .jumped(host: session.host.kind, detail: session.id, destination: .session(session.host))
        case "unconfirmed":
            return .jumped(host: session.host.kind, detail: session.id, destination: .unconfirmed)
        case "activated_app":
            return .jumped(host: session.host.kind, detail: session.id, destination: .application(warning: nil))
        case "failed":
            return .failed(host: session.host.kind, message: errorMessage ?? "Simulated host jump failure")
        default:
            return .jumped(host: session.host.kind, detail: session.id, destination: .session(session.host))
        }
    }

    @MainActor
    private static func evaluateStoreExpectation(
        _ expect: CodexStoreExpectation,
        entryPoint: String,
        scenarioID: String,
        step: CodexStepSpec,
        store: DeckStore,
        router: ControllableHostRouter,
        notificationCountTotal: Int,
        notificationDelta: Int
    ) -> [CodexReplayFailure] {
        var failures: [CodexReplayFailure] = []

        func check<T: Equatable>(_ field: String, expected: T?, actual: T) {
            guard let expected else { return }
            if expected != actual {
                failures.append(
                    CodexReplayFailure(
                        entryPoint: entryPoint,
                        scenarioID: scenarioID,
                        stepID: step.stepId,
                        turnID: step.turnId,
                        checkLocation: step.checkLocation,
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
        check("jumpCountTotal", expected: expect.jumpCountTotal, actual: router.jumpedSessionIDs.count)
        if let expectedUnknown = expect.unknownCount {
            let actualUnknown = MenuBarStatusSignature(snapshot: store.surfaceSnapshot).unknown
            check("unknownCount", expected: expectedUnknown, actual: actualUnknown)
        }

        if let sessionID = expect.sessionId {
            guard let session = store.sessions.first(where: { $0.id == sessionID }) else {
                failures.append(
                    CodexReplayFailure(
                        entryPoint: entryPoint,
                        scenarioID: scenarioID,
                        stepID: step.stepId,
                        turnID: step.turnId,
                        checkLocation: step.checkLocation,
                        field: "sessionId",
                        expected: sessionID,
                        actual: String(describing: store.sessions.map(\.id))
                    )
                )
                return failures
            }

            check("displayState", expected: expect.displayState, actual: session.displayState.rawValue)
            check("displayStateTitle", expected: expect.displayStateTitle, actual: session.displayStateTitle)
            check("state", expected: expect.state, actual: session.state.rawValue)
            check("isStale", expected: expect.isStale, actual: session.isStale)
            let rootID = session.rootInstanceId ?? session.id
            let rootTurnGen = (session.instances.first { $0.instanceId == rootID } ?? session.instances.first)?.turnGeneration ?? 0
            check("turnGeneration", expected: expect.turnGeneration, actual: rootTurnGen)
            check("hasUnseenFinished", expected: expect.hasUnseenFinished, actual: session.hasUnseenFinished)
            check("hasUnseenError", expected: expect.hasUnseenError, actual: session.hasUnseenError)
            check("inAttentionQueue", expected: expect.inAttentionQueue, actual: store.attentionQueue.contains { $0.id == sessionID })
            check("pendingHostQuestionCount", expected: expect.pendingHostQuestionCount, actual: session.pendingHostQuestions.count)
            check("stateSince", expected: expect.stateSince, actual: session.stateSince)
        }

        if let siblingID = expect.siblingSessionId {
            guard let sibling = store.sessions.first(where: { $0.id == siblingID }) else {
                failures.append(
                    CodexReplayFailure(
                        entryPoint: entryPoint,
                        scenarioID: scenarioID,
                        stepID: step.stepId,
                        turnID: step.turnId,
                        checkLocation: step.checkLocation,
                        field: "siblingSessionId",
                        expected: siblingID,
                        actual: String(describing: store.sessions.map(\.id))
                    )
                )
                return failures
            }
            check("siblingDisplayState", expected: expect.siblingDisplayState, actual: sibling.displayState.rawValue)
            check("siblingPendingHostQuestionCount", expected: expect.siblingPendingHostQuestionCount, actual: sibling.pendingHostQuestions.count)
        }

        return failures
    }
}

// MARK: - L2 Integration Tests (Independently Replayable per Entry Point via --scenario <id>)

@MainActor
final class CodexReplayIntegrationTests: XCTestCase {
    func testScenario_codexHookNative() async throws {
        let report = try await CodexNativeL2Replay.replay(scenarioID: "codex-hook-native")
        XCTAssertEqual(report.entryPoint, "hook")
        XCTAssertEqual(report.scenarioID, "codex-hook-native")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertTrue(report.observedSourceKinds.contains("hook"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_codexDiskScanNative() async throws {
        let report = try await CodexNativeL2Replay.replay(scenarioID: "codex-disk-scan-native")
        XCTAssertEqual(report.entryPoint, "disk_scan")
        XCTAssertEqual(report.scenarioID, "codex-disk-scan-native")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertTrue(report.observedSourceKinds.contains("poller"))
        XCTAssertTrue(report.observedSourceKinds.contains("hook"))
        XCTAssertEqual(report.quickCommandsAllowedWhenStale, false)
    }

    func testScenario_codexT3QuestionObservationLoss() async throws {
        let report = try await CodexNativeL2Replay.replay(scenarioID: "codex-t3-question-observation-loss")
        XCTAssertEqual(report.entryPoint, "t3_host_correlation")
        XCTAssertEqual(report.scenarioID, "codex-t3-question-observation-loss")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertTrue(report.observedSourceKinds.contains("daemon"))
        XCTAssertTrue(report.observedSourceKinds.contains("hook"))
        XCTAssertTrue(report.observedSourceKinds.contains("poller"))
        XCTAssertEqual(report.quickCommandsAllowedWhenStale, false)
        XCTAssertEqual(
            report.lightingPriorityByStep["t3-turn-1-observation-lost-question-still-open"] ?? nil,
            .waitingInput
        )
        XCTAssertEqual(
            report.lightingPriorityByStep["t3-turn-1-question-answered-restores-pending"] ?? nil,
            .finished
        )
    }

    func testScenario_codexFailureDiagnosticsPinpointEntryPointScenarioAndStep() async throws {
        let report = try await CodexNativeL2Replay.replay(scenarioID: "codex-t3-question-observation-loss") { spec in
            if let idx = spec.steps.firstIndex(where: { $0.stepId == "t3-turn-1-question-answered-restores-pending" }) {
                spec.steps[idx].expect?.store?.finishedCount = 0
            }
        }
        XCTAssertFalse(report.failures.isEmpty)
        let failure = try XCTUnwrap(report.failures.first)
        XCTAssertEqual(failure.entryPoint, "t3_host_correlation")
        XCTAssertEqual(failure.scenarioID, "codex-t3-question-observation-loss")
        XCTAssertEqual(failure.stepID, "t3-turn-1-question-answered-restores-pending")
        XCTAssertEqual(failure.turnID, "turn-1")
        XCTAssertEqual(failure.checkLocation, "host_action")
        XCTAssertTrue(failure.formattedMessage.contains("[entryPoint: t3_host_correlation]"))
        XCTAssertTrue(failure.formattedMessage.contains("[scenario: codex-t3-question-observation-loss]"))
        XCTAssertTrue(failure.formattedMessage.contains("[step: t3-turn-1-question-answered-restores-pending]"))
        XCTAssertTrue(failure.formattedMessage.contains("[turn: turn-1]"))
        XCTAssertTrue(failure.formattedMessage.contains("[checkLocation: host_action]"))
    }
}
