@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
import Foundation
import XCTest

// MARK: - OpenClaw Native Replay Models & Runner (Drives Real Bundled OpenClaw Adapters -> DeckStore)

private struct OpenClawNativeStepSpec: Codable, Equatable, Sendable {
    var stepId: String
    var turnId: String?
    var checkLocation: String
    var description: String
    var advanceMs: Int?
    var duplicateSnapshot: Bool?
    var hostAction: ScenarioHostActionSpec?
    var expect: ScenarioStepExpectation?
    var nativeEvents: [JSONValue]?
}

private struct OpenClawNativeScenarioSpec: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var scenarioId: String
    var title: String
    var description: String?
    var harness: String
    var entryMethod: String
    var entryPoint: String?
    var countsTowardNativeCoverage: Bool
    var host: ScenarioHostSpec
    var monitorProtocolVersion: String
    var vendorMonitorCommit: String
    var checkLocations: [String]
    var baseTime: String
    var initialSessions: [ScenarioInitialSession]
    var turns: [ScenarioTurnDeclaration]
    var steps: [OpenClawNativeStepSpec]
}

private struct OpenClawEmitterStep: Decodable, Sendable {
    let stepId: String
    let turnId: String?
    let checkLocation: String
    let timestampMs: Int64
    let timestampIso: String
    let hadProtocolEvents: Bool
    let verifiedEntryPoints: [String]
    let snapshot: MonitorSnapshot
}

private struct OpenClawEmitterPayload: Decodable, Sendable {
    let scenarioId: String
    let entryPoint: String
    let verifiedEntryPoints: [String]
    let monitorProtocolVersion: String
    let vendorMonitorCommit: String
    let steps: [OpenClawEmitterStep]
}

private struct OpenClawReplayFailure: Equatable, Sendable {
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
        return "[entry: \(entryPoint)] [scenario: \(scenarioID)] [step: \(stepID)] [turn: \(turnLabel)] [checkLocation: \(checkLocation)] store.\(field) mismatch: expected \(expected), actual \(actual)"
    }
}

private struct OpenClawReplayReport: Equatable, Sendable {
    let scenarioID: String
    let entryPoint: String
    let verifiedEntryPoints: [String]
    let verifiedCheckLocations: Set<String>
    let failures: [OpenClawReplayFailure]
    let notificationCountTotal: Int

    var failureSummary: String {
        failures.map(\.formattedMessage).joined(separator: "\n")
    }
}

private enum OpenClawNativeReplayRunner {
    static func loadScenario(scenarioID: String) throws -> OpenClawNativeScenarioSpec {
        let url = ScenarioReplayEngine.scenarioURL(for: scenarioID)
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(OpenClawNativeScenarioSpec.self, from: data)
    }

    @MainActor
    static func replay(scenarioID: String) async throws -> OpenClawReplayReport {
        let url = ScenarioReplayEngine.scenarioURL(for: scenarioID)
        let scenario = try loadScenario(scenarioID: scenarioID)
        return try await replay(scenario: scenario, scenarioFileURL: url)
    }

    @MainActor
    static func replay(
        scenario: OpenClawNativeScenarioSpec,
        scenarioFileURL: URL? = nil
    ) async throws -> OpenClawReplayReport {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-openclaw-replay-\(scenario.scenarioId)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let effectiveScenarioURL: URL
        if let scenarioFileURL {
            effectiveScenarioURL = scenarioFileURL
        } else {
            let tempScenarioURL = tempDir.appendingPathComponent("\(scenario.scenarioId).json")
            let encoded = try JSONEncoder().encode(scenario)
            try encoded.write(to: tempScenarioURL)
            effectiveScenarioURL = tempScenarioURL
        }

        let emitted = try emitOpenClawSnapshots(scenarioURL: effectiveScenarioURL)
        let emittedByStep = Dictionary(uniqueKeysWithValues: emitted.steps.map { ($0.stepId, $0) })

        guard let baseDate = DeckSession.parseISO8601(scenario.baseTime) else {
            throw ScenarioReplayError.invalidBaseTime(scenario.baseTime)
        }

        var hostsBySessionID: [String: DeckHost] = [:]
        var projects: [DeckProject] = []
        var seenProjectPaths: Set<String> = []

        for initSession in scenario.initialSessions {
            let hostSpec = initSession.host ?? scenario.host
            let deckHost = hostSpec.toDeckHost(
                fallbackSessionID: initSession.sessionId,
                fallbackWorkspacePath: initSession.workspaceRoot ?? initSession.cwd
            )
            hostsBySessionID[initSession.sessionId] = deckHost
            if let path = initSession.workspaceRoot ?? initSession.cwd ?? hostSpec.workspacePath,
               seenProjectPaths.insert(path).inserted {
                projects.append(DeckProject(path: path))
            }
        }

        let clock = ScenarioReminderClock(initialNow: baseDate)
        let router = ControllableHostRouter()
        let hostResolver = ScenarioHostResolver(hostsBySessionID: hostsBySessionID)
        let prefsURL = tempDir.appendingPathComponent("preferences.json")
        let readStateStore = FileSessionReadStateStore(preferencesURL: prefsURL)

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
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

        var lastIngestedSnapshot: MonitorSnapshot?
        var failures: [OpenClawReplayFailure] = []
        var verifiedCheckLocations: Set<String> = ["adapter_translation"]
        let entryPoint = emitted.entryPoint

        for step in scenario.steps {
            guard let emittedStep = emittedByStep[step.stepId] else {
                throw ScenarioReplayError.missingSnapshotForStep(step.stepId)
            }

            if let advanceMs = step.advanceMs, advanceMs > 0 {
                clock.advance(byMilliseconds: advanceMs)
            }

            let notificationsBefore = notificationCountTotal

            if emittedStep.hadProtocolEvents {
                store.ingestSnapshot(emittedStep.snapshot)
                lastIngestedSnapshot = emittedStep.snapshot
            }
            if step.duplicateSnapshot == true, let prev = lastIngestedSnapshot {
                store.ingestSnapshot(prev)
            }

            if let action = step.hostAction {
                verifiedCheckLocations.insert("host_action")
                if action.kind == "acknowledge", let sessionID = action.sessionId {
                    store.acknowledgeSession(sessionID)
                } else if action.kind == "jump_and_confirm",
                          let sessionID = action.sessionId,
                          let target = store.sessions.first(where: { $0.id == sessionID }) {
                    _ = await store.jumpSilently(to: target)
                }
            }

            let notificationDelta = notificationCountTotal - notificationsBefore

            if let storeExpect = step.expect?.store {
                verifiedCheckLocations.insert(step.checkLocation)
                failures.append(
                    contentsOf: evaluateStoreExpectation(
                        storeExpect,
                        entryPoint: entryPoint,
                        scenarioID: scenario.scenarioId,
                        step: step,
                        store: store,
                        notificationCountTotal: notificationCountTotal,
                        notificationDelta: notificationDelta
                    )
                )
            }
        }

        return OpenClawReplayReport(
            scenarioID: scenario.scenarioId,
            entryPoint: entryPoint,
            verifiedEntryPoints: emitted.verifiedEntryPoints,
            verifiedCheckLocations: verifiedCheckLocations,
            failures: failures,
            notificationCountTotal: notificationCountTotal
        )
    }

    @MainActor
    private static func evaluateStoreExpectation(
        _ expect: ScenarioStoreExpectation,
        entryPoint: String,
        scenarioID: String,
        step: OpenClawNativeStepSpec,
        store: DeckStore,
        notificationCountTotal: Int,
        notificationDelta: Int
    ) -> [OpenClawReplayFailure] {
        var failures: [OpenClawReplayFailure] = []
        let checkLocation = step.checkLocation

        func check<T: Equatable>(_ field: String, expected: T?, actual: T) {
            guard let expected else { return }
            if expected != actual {
                failures.append(
                    OpenClawReplayFailure(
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

        if let sessionID = expect.sessionId {
            guard let session = store.sessions.first(where: { $0.id == sessionID }) else {
                failures.append(
                    OpenClawReplayFailure(
                        entryPoint: entryPoint,
                        scenarioID: scenarioID,
                        stepID: step.stepId,
                        turnID: step.turnId,
                        checkLocation: checkLocation,
                        field: "sessionId",
                        expected: sessionID,
                        actual: String(describing: store.sessions.map(\.id))
                    )
                )
                return failures
            }

            check("displayState", expected: expect.displayState, actual: session.displayState.rawValue)
            check("state", expected: expect.state, actual: session.state.rawValue)
            let rootID = session.rootInstanceId ?? session.id
            let rootTurnGen = (session.instances.first { $0.instanceId == rootID } ?? session.instances.first)?.turnGeneration ?? 0
            check("turnGeneration", expected: expect.turnGeneration, actual: rootTurnGen)
            check("hasUnseenFinished", expected: expect.hasUnseenFinished, actual: session.hasUnseenFinished)
            check("hasUnseenError", expected: expect.hasUnseenError, actual: session.hasUnseenError)
            check("inAttentionQueue", expected: expect.inAttentionQueue, actual: store.attentionQueue.contains { $0.id == sessionID })
            check("pendingBlockerCount", expected: expect.pendingBlockerCount, actual: session.pendingBlockers.count)
        }

        return failures
    }

    private static func emitOpenClawSnapshots(scenarioURL: URL) throws -> OpenClawEmitterPayload {
        guard let node = NodeRuntimeResolver.resolve(probeLoginShellPath: false)
                ?? NodeRuntimeResolver.resolve() else {
            throw ScenarioReplayError.nodeRuntimeUnavailable
        }

        let scriptURL = ScenarioReplayEngine.repoRootURL
            .appendingPathComponent("Tests", isDirectory: true)
            .appendingPathComponent("AgentMonitorTests", isDirectory: true)
            .appendingPathComponent("openclaw-native-replay.mjs")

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

        return try JSONDecoder().decode(OpenClawEmitterPayload.self, from: stdoutData)
    }
}

// MARK: - Swift L2 Integration Tests for OpenClaw Native Replay

@MainActor
final class OpenClawReplayIntegrationTests: XCTestCase {
    func testScenario_openclawLocalPluginNative() async throws {
        let report = try await OpenClawNativeReplayRunner.replay(scenarioID: "openclaw-local-plugin-native")
        XCTAssertEqual(report.scenarioID, "openclaw-local-plugin-native")
        XCTAssertEqual(report.entryPoint, "local_interactive_plugin")
        XCTAssertEqual(report.verifiedEntryPoints, ["local_interactive_plugin"])
        XCTAssertFalse(
            report.verifiedEntryPoints.contains("gateway_subscription"),
            "Single local-plugin replay must never mark gateway_subscription verified"
        )
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertEqual(report.notificationCountTotal, 2)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_openclawGatewayApprovalsNative() async throws {
        let report = try await OpenClawNativeReplayRunner.replay(scenarioID: "openclaw-gateway-approvals-native")
        XCTAssertEqual(report.scenarioID, "openclaw-gateway-approvals-native")
        XCTAssertEqual(report.entryPoint, "gateway_subscription")
        XCTAssertEqual(report.verifiedEntryPoints, ["gateway_subscription"])
        XCTAssertFalse(
            report.verifiedEntryPoints.contains("local_interactive_plugin"),
            "Single gateway replay must never mark local_interactive_plugin verified"
        )
        XCTAssertEqual(report.failures, [], report.failureSummary)
        // 1 approval notification + 1 finished notification + 1 error notification; zero duplicate reminders on duplicate approval or reconnect!
        XCTAssertEqual(report.notificationCountTotal, 3)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_openclawDualPathOwnershipNative() async throws {
        let report = try await OpenClawNativeReplayRunner.replay(scenarioID: "openclaw-dual-path-ownership-native")
        XCTAssertEqual(report.scenarioID, "openclaw-dual-path-ownership-native")
        XCTAssertEqual(report.verifiedEntryPoints, ["local_interactive_plugin", "gateway_subscription"])
        XCTAssertEqual(report.failures, [], report.failureSummary)
        // 2 approval notifications (shared + peer) + 1 finished notification for shared; duplicate Gateway final produces 0 extra notifications!
        XCTAssertEqual(report.notificationCountTotal, 3)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
    }

    func testOpenClawFailureDiagnosticsPinpointEntryScenarioStepAndCheckLocation() async throws {
        var scenario = try OpenClawNativeReplayRunner.loadScenario(scenarioID: "openclaw-local-plugin-native")
        guard let idx = scenario.steps.firstIndex(where: { $0.stepId == "local-long-tool-wait-no-guessed-approval" }) else {
            return XCTFail("Expected step local-long-tool-wait-no-guessed-approval")
        }
        scenario.steps[idx].expect?.store?.displayState = "waiting_input"

        let report = try await OpenClawNativeReplayRunner.replay(scenario: scenario)
        XCTAssertFalse(report.failures.isEmpty)
        let failure = try XCTUnwrap(report.failures.first)
        XCTAssertEqual(failure.entryPoint, "local_interactive_plugin")
        XCTAssertEqual(failure.scenarioID, "openclaw-local-plugin-native")
        XCTAssertEqual(failure.stepID, "local-long-tool-wait-no-guessed-approval")
        XCTAssertEqual(failure.turnID, "run-local-1")
        XCTAssertEqual(failure.checkLocation, "adapter_translation")
        XCTAssertTrue(failure.formattedMessage.contains("[entry: local_interactive_plugin]"))
        XCTAssertTrue(failure.formattedMessage.contains("[scenario: openclaw-local-plugin-native]"))
        XCTAssertTrue(failure.formattedMessage.contains("[step: local-long-tool-wait-no-guessed-approval]"))
        XCTAssertTrue(failure.formattedMessage.contains("[turn: run-local-1]"))
        XCTAssertTrue(failure.formattedMessage.contains("[checkLocation: adapter_translation]"))
    }
}
