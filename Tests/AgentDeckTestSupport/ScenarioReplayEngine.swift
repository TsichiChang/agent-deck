import AgentDeckDomain
@testable import AgentDeckRuntime
import Combine
import Foundation

// MARK: - Controllable Business Clock (Zero Real Sleeps)

@MainActor
package final class ScenarioReminderClock: ReminderClock {
    private var alarms: [UUID: (Date, @MainActor @Sendable () -> Void)] = [:]
    private var timers: [UUID: (Duration, @MainActor @Sendable () -> Void)] = [:]
    private(set) package var elapsed: Duration = .zero

    package var now: Date {
        didSet {
            fireDueAlarms()
        }
    }

    package init(initialNow: Date) {
        self.now = initialNow
    }

    package func advance(byMilliseconds ms: Int) {
        guard ms > 0 else { return }
        let seconds = Double(ms) / 1000.0
        elapsed += .milliseconds(ms)
        now = now.addingTimeInterval(seconds)
        fireDueTimers()
    }

    package func schedule(at date: Date, _ action: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable {
        let id = UUID()
        alarms[id] = (date, action)
        return AnyCancellable { [weak self] in self?.alarms[id] = nil }
    }

    package func schedule(after duration: Duration, _ action: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable {
        let id = UUID()
        timers[id] = (elapsed + duration, action)
        return AnyCancellable { [weak self] in self?.timers[id] = nil }
    }

    private func fireDueAlarms() {
        let due = alarms.filter { $0.value.0 <= now }
        for (id, entry) in due {
            alarms.removeValue(forKey: id)
            entry.1()
        }
    }

    private func fireDueTimers() {
        let due = timers.filter { $0.value.0 <= elapsed }
        for (id, entry) in due {
            timers.removeValue(forKey: id)
            entry.1()
        }
    }
}

// MARK: - Controllable Delayed Host Router (Zero Real Sleeps)

@MainActor
package final class ControllableHostRouter: HostRouting {
    private struct HeldReceipt {
        let session: DeckSession
        let continuation: CheckedContinuation<HostJumpOutcome, Never>
    }

    private var plannedHoldReceiptIDs: [String] = []
    private var heldReceipts: [String: HeldReceipt] = [:]
    private var holdWaiters: [String: CheckedContinuation<Void, Never>] = [:]
    private var immediateOutcomeByReceiptID: [String: HostJumpOutcome] = [:]
    private var nextImmediateReceiptID: String?

    package private(set) var jumpedSessionIDs: [String] = []

    package init() {}

    package func planHoldNextJump(receiptID: String) {
        plannedHoldReceiptIDs.append(receiptID)
    }

    package func planImmediateOutcome(receiptID: String, outcome: HostJumpOutcome) {
        nextImmediateReceiptID = receiptID
        immediateOutcomeByReceiptID[receiptID] = outcome
    }

    package func waitUntilReceiptHeld(receiptID: String) async {
        if heldReceipts[receiptID] != nil { return }
        await withCheckedContinuation { continuation in
            holdWaiters[receiptID] = continuation
        }
    }

    package func releaseReceipt(
        receiptID: String,
        outcomeBuilder: (DeckSession) -> HostJumpOutcome
    ) -> Bool {
        guard let held = heldReceipts.removeValue(forKey: receiptID) else {
            return false
        }
        held.continuation.resume(returning: outcomeBuilder(held.session))
        return true
    }

    package func jump(to session: DeckSession, t3Enabled: Bool) async -> HostJumpOutcome {
        jumpedSessionIDs.append(session.id)
        if !plannedHoldReceiptIDs.isEmpty {
            let receiptID = plannedHoldReceiptIDs.removeFirst()
            return await withCheckedContinuation { continuation in
                heldReceipts[receiptID] = HeldReceipt(session: session, continuation: continuation)
                if let waiter = holdWaiters.removeValue(forKey: receiptID) {
                    waiter.resume()
                }
            }
        }
        if let receiptID = nextImmediateReceiptID {
            nextImmediateReceiptID = nil
            if let outcome = immediateOutcomeByReceiptID.removeValue(forKey: receiptID) {
                return outcome
            }
        }
        guard session.host.supportsJump else {
            return .statusOnly(hostName: session.host.displayName, message: DeckHost.statusOnlyHint)
        }
        return .jumped(host: session.host.kind, detail: session.id, destination: .session(session.host))
    }

    package func jumpToT3Thread(
        threadId: String,
        environmentId: String?,
        fallbackWorkspacePath: String?,
        t3Enabled: Bool
    ) async -> HostJumpOutcome {
        .jumped(host: .t3, detail: threadId)
    }

    package func openNewSessionInHost(
        workspacePath: String,
        preferredHost: DeckHostKind,
        t3Enabled: Bool
    ) async -> HostJumpOutcome {
        .jumped(host: preferredHost, detail: workspacePath)
    }
}

// MARK: - Scenario Host Resolver (Supports Host Read Receipts)

package final class ScenarioHostResolver: ReminderHostResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var hostsBySessionID: [String: DeckHost]
    private var completionEvidenceBySessionID: [String: HostCompletionEvidence] = [:]
    private var persistentHostSessionIDs: Set<String>

    package init(hostsBySessionID: [String: DeckHost], persistentHostSessionIDs: Set<String> = []) {
        self.hostsBySessionID = hostsBySessionID
        self.persistentHostSessionIDs = persistentHostSessionIDs
    }

    package func setCompletionEvidence(_ evidence: HostCompletionEvidence?, for sessionID: String) {
        lock.withLock {
            completionEvidenceBySessionID[sessionID] = evidence
        }
    }

    package func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
        resolveHosts(for: snapshot, t3Enabled: t3Enabled, reminders: [])
    }

    package func resolveHosts(
        for snapshot: MonitorSnapshot,
        t3Enabled: Bool,
        reminders: [SavedSessionResult]
    ) -> ResolvedSnapshotHosts {
        let (hostMap, evidenceMap, persistentSet) = lock.withLock {
            (hostsBySessionID, completionEvidenceBySessionID, persistentHostSessionIDs)
        }
        var resolved: [String: DeckHost] = [:]
        for session in snapshot.sessions {
            resolved[session.sessionId] = hostMap[session.sessionId]
                ?? .statusOnly(kind: .terminalApp, terminalName: "Terminal", bundleId: "com.apple.Terminal")
        }
        var out = ResolvedSnapshotHosts(
            hostsBySessionID: resolved,
            persistentHostSessionIDs: persistentSet
        )
        out.completionEvidenceBySessionID = evidenceMap
        return out
    }
}

// MARK: - Shared JSON Scenario Schema Models

package struct ScenarioHostSpec: Codable, Equatable, Sendable {
    package var kind: String
    package var workspacePath: String?
    package var nativeSessionId: String?
    package var threadId: String?
    package var environmentId: String?
    package var paneId: String?
    package var supportsJump: Bool?

    package func toDeckHost(fallbackSessionID: String, fallbackWorkspacePath: String?) -> DeckHost {
        let workspace = workspacePath ?? fallbackWorkspacePath
        if supportsJump == false {
            return .statusOnly(kind: .terminalApp, terminalName: kind, bundleId: nil)
        }
        switch kind {
        case "t3":
            let thread = threadId ?? fallbackSessionID
            return .t3(T3ThreadIdentity(threadId: thread, workspaceRoot: workspace, environmentId: environmentId))
        case "codexDesktop":
            let native = nativeSessionId ?? fallbackSessionID.replacingOccurrences(of: "codex:", with: "")
            return .codexDesktop(nativeSessionId: native, workspacePath: workspace)
        case "vscode":
            return .vscode(workspacePath: workspace)
        case "cursor":
            return .cursor(workspacePath: workspace)
        case "zed":
            return .zed(workspacePath: workspace)
        case "tmux":
            return .tmux(paneId: paneId ?? "%1", socketPath: nil, outerAppBundleId: nil)
        case "kitty":
            return .kitty(windowId: paneId ?? "1", listenOn: nil)
        case "wezterm":
            return .wezterm(paneId: paneId ?? "1", unixSocket: nil)
        default:
            return .statusOnly(kind: .terminalApp, terminalName: "Terminal", bundleId: "com.apple.Terminal")
        }
    }
}

package struct ScenarioInitialSession: Codable, Equatable, Sendable {
    package var sessionId: String
    package var instanceId: String
    package var harness: String
    package var title: String?
    package var cwd: String?
    package var workspaceRoot: String?
    package var adapterId: String?
    package var sourceKind: String?
    package var nativeObserver: JSONValue?
    package var host: ScenarioHostSpec?
}

package struct ScenarioTurnDeclaration: Codable, Equatable, Sendable {
    package var turnId: String
    package var sessionId: String
    package var turnGeneration: Int
    package var label: String?
    package var expectedOutcome: String?
}

package struct ScenarioCaptureSessionRef: Codable, Equatable, Sendable {
    package var ref: String
    package var sessionId: String
}

package struct ScenarioHostActionSpec: Codable, Equatable, Sendable {
    package var kind: String
    package var sessionId: String?
    package var receiptId: String?
    package var holdReceipt: Bool?
    package var outcome: String?
    package var capturedSessionRef: String?
    package var readAtOffsetMsFromBase: Int?
    package var readTurnId: String?
    package var errorMessage: String?
}

package struct ScenarioStoreExpectation: Codable, Equatable, Sendable {
    package var sessionId: String?
    package var displayState: String?
    package var state: String?
    package var turnGeneration: Int?
    package var hasUnseenFinished: Bool?
    package var hasUnseenError: Bool?
    package var inAttentionQueue: Bool?
    package var attentionQueueCount: Int?
    package var attentionQueueIds: [String]?
    package var finishedCount: Int?
    package var errorCount: Int?
    package var pendingCount: Int?
    package var runningCount: Int?
    package var pendingBlockerCount: Int?
    package var notificationCountTotal: Int?
    package var notificationDelta: Int?
    package var jumpCountTotal: Int?
    package var sessionCount: Int?
    package var instanceCount: Int?
    package var blindSpots: [String]?
}

package struct ScenarioStepExpectation: Codable, Equatable, Sendable {
    package var adapter: JSONValue?
    package var `protocol`: JSONValue?
    package var provenance: JSONValue?
    package var store: ScenarioStoreExpectation?
}

package struct ScenarioStepSpec: Codable, Equatable, Sendable {
    package var stepId: String
    package var turnId: String?
    package var checkLocation: String
    package var description: String
    package var advanceMs: Int?
    package var duplicateSnapshot: Bool?
    package var ingestTickSnapshot: Bool?
    package var captureSessionRef: ScenarioCaptureSessionRef?
    package var hostAction: ScenarioHostActionSpec?
    package var expect: ScenarioStepExpectation?
    package var nativeEvents: [JSONValue]?
    package var connectionAction: JSONValue?
    package var protocolEvents: [JSONValue]?
    package var claudeHookEvents: [JSONValue]?
    package var claudeScan: JSONValue?
}

package struct ScenarioSpec: Codable, Equatable, Sendable {
    package var schemaVersion: Int
    package var scenarioId: String
    package var title: String
    package var description: String?
    package var harness: String
    package var entryMethod: String
    package var secondaryEntryMethods: [String]?
    package var entryPoint: String?
    package var entryPointId: String?
    package var countsTowardNativeCoverage: Bool
    package var host: ScenarioHostSpec
    package var monitorProtocolVersion: String
    package var vendorMonitorCommit: String
    package var checkLocations: [String]
    package var baseTime: String
    package var initialSessions: [ScenarioInitialSession]
    package var turns: [ScenarioTurnDeclaration]
    package var steps: [ScenarioStepSpec]
    package var linkedCases: [String]?

    package var formattedEntryPoint: String {
        if let entryPointId, !entryPointId.isEmpty {
            return "\(harness):\(entryPointId)"
        }
        return "\(harness):\(entryMethod)"
    }

    package var resolvedEntryLabel: String {
        if let entryPointId, !entryPointId.isEmpty {
            return "\(harness):\(entryPointId)"
        }
        if let entryPoint, !entryPoint.isEmpty {
            return entryPoint
        }
        return entryMethod
    }
}

/// Lossless JSON container so Swift can round-trip mutated `ScenarioSpec` (including `protocolEvents`)
/// straight back to the Node `MonitorCore` snapshot emitter without dropping any fields.
package enum JSONValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? container.decode(Double.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let a = try? container.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? container.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .number(let n):
            if n.rounded() == n, abs(n) < Double(Int64.max) {
                try container.encode(Int64(n))
            } else {
                try container.encode(n)
            }
        case .bool(let b): try container.encode(b)
        case .object(let o): try container.encode(o)
        case .array(let a): try container.encode(a)
        case .null: try container.encodeNil()
        }
    }
}

// MARK: - Node MonitorCore Snapshot Emission Bridge

private struct NodeMonitorReplayStep: Decodable, Sendable {
    let stepId: String
    let turnId: String?
    let checkLocation: String
    let entry: String?
    let timestampMs: Int64
    let timestampIso: String
    let totalAdvanceMs: Int?
    let hadProtocolEvents: Bool
    let snapshot: MonitorSnapshot
}

private struct NodeMonitorReplayPayload: Decodable, Sendable {
    let scenarioId: String
    let monitorProtocolVersion: String
    let vendorMonitorCommit: String
    let steps: [NodeMonitorReplayStep]
}

// MARK: - Replay Diagnostics & Report

package struct ScenarioReplayFailure: Equatable, Sendable {
    package let entry: String?
    package var entryPoint: String? { entry }
    package var entryMethod: String { entry ?? "protocol" }
    package let scenarioID: String
    package let stepID: String
    package let turnID: String?
    package let checkLocation: String
    package let field: String
    package let expected: String
    package let actual: String

    package init(
        entry: String? = nil,
        scenarioID: String,
        stepID: String,
        turnID: String?,
        checkLocation: String,
        field: String,
        expected: String,
        actual: String
    ) {
        self.entry = entry
        self.scenarioID = scenarioID
        self.stepID = stepID
        self.turnID = turnID
        self.checkLocation = checkLocation
        self.field = field
        self.expected = expected
        self.actual = actual
    }

    package var formattedMessage: String {
        let turnLabel = turnID ?? "none"
        let entryPrefix = entry.map { "[entry: \($0)] " } ?? ""
        return "\(entryPrefix)[scenario: \(scenarioID)] [step: \(stepID)] [turn: \(turnLabel)] [checkLocation: \(checkLocation)] store.\(field) mismatch: expected \(expected), actual \(actual)"
    }
}

package struct ScenarioStepTrace: Equatable, Sendable {
    package let stepID: String
    package let turnID: String?
    package let checkLocation: String
    package let timestampISO: String
    package let attentionQueueIDs: [String]
    package let finishedCount: Int
    package let errorCount: Int
    package let pendingCount: Int
    package let runningCount: Int
    package let notificationCountTotal: Int
    package let jumpCountTotal: Int
}

package struct ScenarioReplayReport: Equatable, Sendable {
    package let scenarioID: String
    package let entryMethod: String
    package let countsTowardNativeCoverage: Bool
    package let monitorProtocolVersion: String
    package let vendorMonitorCommit: String
    package let verifiedCheckLocations: Set<String>
    package let stepTraces: [ScenarioStepTrace]
    package let failures: [ScenarioReplayFailure]
    package let notificationCountTotal: Int
    package let jumpCountTotal: Int

    package var failureSummary: String {
        failures.map(\.formattedMessage).joined(separator: "\n")
    }
}

package enum ScenarioReplayError: Error, LocalizedError {
    case nodeRuntimeUnavailable
    case monitorReplayFailed(exitCode: Int32, stderr: String)
    case invalidBaseTime(String)
    case missingSnapshotForStep(String)

    package var errorDescription: String? {
        switch self {
        case .nodeRuntimeUnavailable:
            return "Node runtime not found for MonitorCore scenario snapshot emission"
        case .monitorReplayFailed(let code, let stderr):
            return "Node MonitorCore scenario replay exited with status \(code): \(stderr)"
        case .invalidBaseTime(let raw):
            return "Invalid scenario baseTime ISO-8601 timestamp: \(raw)"
        case .missingSnapshotForStep(let stepID):
            return "Node MonitorCore output missing snapshot for step \(stepID)"
        }
    }
}

// MARK: - Swift DeckStore Replay Engine

package enum ScenarioReplayEngine {
    package static var repoRootURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AgentDeckTestSupport
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    package static func scenarioURL(for scenarioID: String) -> URL {
        repoRootURL
            .appendingPathComponent("Tests", isDirectory: true)
            .appendingPathComponent("Scenarios", isDirectory: true)
            .appendingPathComponent("\(scenarioID).json")
    }

    package static func loadScenario(scenarioID: String) throws -> ScenarioSpec {
        try loadScenario(at: scenarioURL(for: scenarioID))
    }

    package static func loadScenario(at url: URL) throws -> ScenarioSpec {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(ScenarioSpec.self, from: data)
    }

    @MainActor
    package static func replay(scenarioID: String) async throws -> ScenarioReplayReport {
        let url = scenarioURL(for: scenarioID)
        let scenario = try loadScenario(at: url)
        return try await replay(scenario: scenario, scenarioFileURL: url)
    }

    @MainActor
    package static func replay(
        scenario: ScenarioSpec,
        scenarioFileURL: URL? = nil,
        extraEmitterArguments: [String] = []
    ) async throws -> ScenarioReplayReport {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-scenario-\(scenario.scenarioId)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Always emit snapshots through the REAL Vendor/agent-monitor MonitorCore so Swift
        // ingests the exact protocol-reduced MonitorSnapshot objects.
        let effectiveScenarioURL: URL
        if let scenarioFileURL {
            effectiveScenarioURL = scenarioFileURL
        } else {
            let tempScenarioURL = tempDir.appendingPathComponent("\(scenario.scenarioId).json")
            let encoded = try JSONEncoder().encode(scenario)
            try encoded.write(to: tempScenarioURL)
            effectiveScenarioURL = tempScenarioURL
        }

        let monitorPayload = try emitMonitorSnapshots(
            scenarioURL: effectiveScenarioURL,
            extraArguments: extraEmitterArguments
        )
        let monitorStepByID = Dictionary(uniqueKeysWithValues: monitorPayload.steps.map { ($0.stepId, $0) })

        guard let baseDate = DeckSession.parseISO8601(scenario.baseTime) else {
            throw ScenarioReplayError.invalidBaseTime(scenario.baseTime)
        }

        var hostsBySessionID: [String: DeckHost] = [:]
        var projects: [DeckProject] = []
        var seenProjectPaths: Set<String> = []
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
               seenProjectPaths.insert(path).inserted {
                projects.append(DeckProject(path: path))
            }
        }

        let clock = ScenarioReminderClock(initialNow: baseDate)
        let router = ControllableHostRouter()
        let hostResolver = ScenarioHostResolver(
            hostsBySessionID: hostsBySessionID,
            persistentHostSessionIDs: persistentIDs
        )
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

        var capturedSessions: [String: DeckSession] = [:]
        var pendingJumpTasks: [String: Task<HostJumpOutcome, Never>] = [:]
        var lastIngestedSnapshot: MonitorSnapshot?
        var failures: [ScenarioReplayFailure] = []
        var traces: [ScenarioStepTrace] = []
        var verifiedCheckLocations: Set<String> = ["protocol_reduction"]
        if scenario.checkLocations.contains("adapter_translation") {
            verifiedCheckLocations.insert("adapter_translation")
        }

        defer {
            for (_, task) in pendingJumpTasks {
                task.cancel()
            }
        }

        for step in scenario.steps {
            guard let monitorStep = monitorStepByID[step.stepId] else {
                throw ScenarioReplayError.missingSnapshotForStep(step.stepId)
            }

            let effectiveAdvanceMs = monitorStep.totalAdvanceMs ?? step.advanceMs ?? 0
            if effectiveAdvanceMs > 0 {
                clock.advance(byMilliseconds: effectiveAdvanceMs)
            }

            let notificationsBefore = notificationCountTotal

            if monitorStep.hadProtocolEvents || step.ingestTickSnapshot == true {
                store.ingestSnapshot(monitorStep.snapshot)
                lastIngestedSnapshot = monitorStep.snapshot
            } else if step.duplicateSnapshot == true, let prev = lastIngestedSnapshot {
                store.ingestSnapshot(prev)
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
                    hostResolver: hostResolver,
                    baseDate: baseDate,
                    lastSnapshot: lastIngestedSnapshot ?? monitorStep.snapshot,
                    capturedSessions: capturedSessions,
                    pendingJumpTasks: &pendingJumpTasks
                )
            }

            let notificationsDelta = notificationCountTotal - notificationsBefore

            if let storeExpect = step.expect?.store {
                verifiedCheckLocations.insert(step.checkLocation)
                let stepFailures = evaluateStoreExpectation(
                    storeExpect,
                    entry: monitorStep.entry ?? scenario.resolvedEntryLabel,
                    scenarioID: scenario.scenarioId,
                    step: step,
                    store: store,
                    router: router,
                    notificationCountTotal: notificationCountTotal,
                    notificationDelta: notificationsDelta
                )
                failures.append(contentsOf: stepFailures)
            } else if step.checkLocation == "adapter_translation" {
                verifiedCheckLocations.insert(step.checkLocation)
            }

            traces.append(
                ScenarioStepTrace(
                    stepID: step.stepId,
                    turnID: step.turnId,
                    checkLocation: step.checkLocation,
                    timestampISO: monitorStep.timestampIso,
                    attentionQueueIDs: store.attentionQueue.map(\.id),
                    finishedCount: store.finishedCount,
                    errorCount: store.errorCount,
                    pendingCount: store.pendingCount,
                    runningCount: store.runningCount,
                    notificationCountTotal: notificationCountTotal,
                    jumpCountTotal: router.jumpedSessionIDs.count
                )
            )
        }

        return ScenarioReplayReport(
            scenarioID: scenario.scenarioId,
            entryMethod: scenario.entryMethod,
            countsTowardNativeCoverage: scenario.countsTowardNativeCoverage,
            monitorProtocolVersion: monitorPayload.monitorProtocolVersion,
            vendorMonitorCommit: monitorPayload.vendorMonitorCommit,
            verifiedCheckLocations: verifiedCheckLocations,
            stepTraces: traces,
            failures: failures,
            notificationCountTotal: notificationCountTotal,
            jumpCountTotal: router.jumpedSessionIDs.count
        )
    }

    // MARK: - Host Action Execution

    @MainActor
    private static func executeHostAction(
        _ action: ScenarioHostActionSpec,
        store: DeckStore,
        router: ControllableHostRouter,
        hostResolver: ScenarioHostResolver,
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
            guard let sessionID = action.sessionId else { return }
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
            hostResolver.setCompletionEvidence(evidence, for: sessionID)
            store.ingestSnapshot(lastSnapshot)

        case "tick_clock":
            break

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

    // MARK: - Store Assertion Evaluation

    @MainActor
    private static func evaluateStoreExpectation(
        _ expect: ScenarioStoreExpectation,
        entry: String?,
        scenarioID: String,
        step: ScenarioStepSpec,
        store: DeckStore,
        router: ControllableHostRouter,
        notificationCountTotal: Int,
        notificationDelta: Int
    ) -> [ScenarioReplayFailure] {
        var failures: [ScenarioReplayFailure] = []
        let checkLocation = step.checkLocation

        func check<T: Equatable>(_ field: String, expected: T?, actual: T) {
            guard let expected else { return }
            if expected != actual {
                failures.append(
                    ScenarioReplayFailure(
                        entry: entry,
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
        check("jumpCountTotal", expected: expect.jumpCountTotal, actual: router.jumpedSessionIDs.count)

        if let sessionID = expect.sessionId {
            guard let session = store.sessions.first(where: { $0.id == sessionID }) else {
                failures.append(
                    ScenarioReplayFailure(
                        entry: entry,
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
            let rootInstance = session.instances.first { $0.instanceId == rootID } ?? session.instances.first
            let rootTurnGen = rootInstance?.turnGeneration ?? 0
            check("turnGeneration", expected: expect.turnGeneration, actual: rootTurnGen)
            check("hasUnseenFinished", expected: expect.hasUnseenFinished, actual: session.hasUnseenFinished)
            check("hasUnseenError", expected: expect.hasUnseenError, actual: session.hasUnseenError)
            check("inAttentionQueue", expected: expect.inAttentionQueue, actual: store.attentionQueue.contains { $0.id == sessionID })
            check("pendingBlockerCount", expected: expect.pendingBlockerCount, actual: session.pendingBlockers.count)
            check("instanceCount", expected: expect.instanceCount, actual: session.instances.count)
            if let expectedBlindSpots = expect.blindSpots {
                let actualBlindSpots = Array(Set(rootInstance?.blindSpots ?? [])).sorted()
                let sortedExpected = Array(Set(expectedBlindSpots)).sorted()
                check("blindSpots", expected: sortedExpected, actual: actualBlindSpots)
            }
        }

        return failures
    }

    // MARK: - Subprocess Invocation of Real MonitorCore Emitter

    private static func emitMonitorSnapshots(
        scenarioURL: URL,
        extraArguments: [String] = []
    ) throws -> NodeMonitorReplayPayload {
        guard let node = NodeRuntimeResolver.resolve(probeLoginShellPath: false)
                ?? NodeRuntimeResolver.resolve() else {
            throw ScenarioReplayError.nodeRuntimeUnavailable
        }

        let scriptURL = repoRootURL
            .appendingPathComponent("Tests", isDirectory: true)
            .appendingPathComponent("AgentMonitorTests", isDirectory: true)
            .appendingPathComponent("scenario-replay.mjs")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: node.executablePath)
        process.arguments = [scriptURL.path, "--emit-snapshots", scenarioURL.path] + extraArguments
        process.currentDirectoryURL = repoRootURL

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

        return try JSONDecoder().decode(NodeMonitorReplayPayload.self, from: stdoutData)
    }
}
