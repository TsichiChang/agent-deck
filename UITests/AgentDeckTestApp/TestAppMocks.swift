import AgentDeckDomain
import AgentDeckRuntime
import AgentDeckUI
import Foundation

// MARK: - Preset Monitor Stream (Zero real process scanning or Node subprocesses)

final class PresetMonitorStream: AgentMonitorStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private let initialSnapshot: MonitorSnapshot
    private var continuations: [UUID: AsyncStream<AgentMonitorStreamEvent>.Continuation] = [:]
    private var stopped = false

    init(snapshot: MonitorSnapshot?) {
        if let snapshot {
            self.initialSnapshot = snapshot
        } else {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.initialSnapshot = MonitorSnapshot(
                schemaVersion: "1.0",
                capturedAt: formatter.string(from: Date()),
                sessions: []
            )
        }
    }

    func events() -> AsyncStream<AgentMonitorStreamEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            let shouldFinish: Bool = lock.withLock {
                if stopped {
                    return true
                }
                continuations[id] = continuation
                return false
            }
            if shouldFinish {
                continuation.finish()
                return
            }
            continuation.yield(.connected)
            continuation.yield(.snapshot(initialSnapshot))
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock {
                    _ = self?.continuations.removeValue(forKey: id)
                }
            }
        }
    }

    func stop() {
        let active: [AsyncStream<AgentMonitorStreamEvent>.Continuation] = lock.withLock {
            stopped = true
            let all = Array(continuations.values)
            continuations.removeAll()
            return all
        }
        for continuation in active {
            continuation.finish()
        }
    }

    func stopSynchronously(timeoutMilliseconds: Int) {
        _ = timeoutMilliseconds
        stop()
    }
}

// MARK: - Mock Setup Service (Zero disk reads/writes on personal harness configs)

final class MockSetupService: AgentMonitorSetupServing, @unchecked Sendable {
    private let detectedHarnesses: [HarnessInspection]
    private let isolatedHomeDir: String

    init(detectedHarnesses: [HarnessInspection], isolatedHomeDir: String) {
        self.detectedHarnesses = detectedHarnesses
        self.isolatedHomeDir = isolatedHomeDir
    }

    private func makeReport() -> HarnessEnvironmentReport {
        HarnessEnvironmentReport(
            repo: .init(
                status: "ready",
                repoDir: "\(isolatedHomeDir)/mock-monitor",
                hasNodeModules: true,
                hasValidators: true
            ),
            nodePath: "/usr/bin/env",
            harnesses: detectedHarnesses
        )
    }

    private func makePlan(operation: String) -> HarnessOperationPlan {
        HarnessOperationPlan(
            operation: operation,
            homeDir: isolatedHomeDir,
            repoDir: "\(isolatedHomeDir)/mock-monitor",
            backupDir: "\(isolatedHomeDir)/mock-backups",
            files: [],
            hasChanges: false,
            needsBackup: false,
            hasConflicts: false,
            hasErrors: false
        )
    }

    func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
        let op = confirmation.operation?.rawValue ?? "setup"
        let plan = makePlan(operation: op)
        return HarnessApplyOutcome(
            plan: plan,
            applied: .init(operation: op, dryRun: false),
            inspection: makeReport()
        )
    }

    func inspect(harnesses: [DeckHarness]) async throws -> HarnessEnvironmentReport {
        _ = harnesses
        return makeReport()
    }

    func planSetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan {
        _ = (harnesses, sync)
        return makePlan(operation: "setup")
    }

    func applySetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
        _ = (harnesses, sync)
        let plan = makePlan(operation: "setup")
        return HarnessApplyOutcome(
            plan: plan,
            applied: .init(operation: "setup", dryRun: false),
            inspection: makeReport()
        )
    }

    func planUninstall(harnesses: [DeckHarness]) async throws -> HarnessOperationPlan {
        _ = harnesses
        return makePlan(operation: "uninstall")
    }

    func applyUninstall(harnesses: [DeckHarness]) async throws -> HarnessApplyOutcome {
        _ = harnesses
        let plan = makePlan(operation: "uninstall")
        return HarnessApplyOutcome(
            plan: plan,
            applied: .init(operation: "uninstall", dryRun: false),
            inspection: makeReport()
        )
    }
}

// MARK: - Recording Mock Host Router (Zero real host URLs / app activations)

final class RecordingHostRouter: HostRouting, @unchecked Sendable {
    private let lock = NSLock()
    private var rules: [TestAppLaunchConfig.MockHostJumpRule]
    private let recorder: TestRequestRecorder

    init(rules: [TestAppLaunchConfig.MockHostJumpRule], recorder: TestRequestRecorder) {
        self.rules = rules
        self.recorder = recorder
    }

    private func nextMatchingRule(sessionID: String?, hostKind: DeckHostKind) -> TestAppLaunchConfig.MockHostJumpRule? {
        lock.withLock {
            guard let idx = rules.firstIndex(where: { rule in
                let sessionMatches = rule.sessionID == nil || rule.sessionID == sessionID
                let hostMatches = rule.hostKind == nil || rule.hostKind == hostKind.rawValue
                return sessionMatches && hostMatches
            }) else {
                return nil
            }
            return rules.remove(at: idx)
        }
    }

    @MainActor
    func jump(to session: DeckSession, t3Enabled: Bool) async -> HostJumpOutcome {
        _ = t3Enabled
        if let rule = nextMatchingRule(sessionID: session.sessionId, hostKind: session.host.kind) {
            let outcome: HostJumpOutcome
            switch rule.outcome {
            case "failed":
                outcome = .failed(host: session.host.kind, message: rule.message ?? "模拟宿主跳转失败，请重试。")
            case "status_only":
                outcome = .statusOnly(hostName: session.host.displayName, message: rule.message ?? DeckHost.statusOnlyHint)
            case "jumped_workspace":
                outcome = .jumped(host: session.host.kind, detail: rule.detail ?? session.project.path, destination: .workspace)
            default:
                outcome = .jumped(host: session.host.kind, detail: rule.detail ?? session.sessionId, destination: .session(session.host))
            }
            recorder.record(
                kind: "jump",
                sessionID: session.sessionId,
                hostKind: session.host.kind.rawValue,
                workspacePath: session.project.path,
                outcome: rule.outcome,
                detail: rule.message ?? rule.detail
            )
            return outcome
        }

        if !session.host.supportsJump {
            recorder.record(
                kind: "jump",
                sessionID: session.sessionId,
                hostKind: session.host.kind.rawValue,
                workspacePath: session.project.path,
                outcome: "status_only"
            )
            return .statusOnly(hostName: session.host.displayName, message: DeckHost.statusOnlyHint)
        }

        recorder.record(
            kind: "jump",
            sessionID: session.sessionId,
            hostKind: session.host.kind.rawValue,
            workspacePath: session.project.path,
            outcome: "jumped_session",
            detail: "mock-jump-ok"
        )
        return .jumped(host: session.host.kind, detail: "mock-jump-ok", destination: .session(session.host))
    }

    @MainActor
    func jumpToT3Thread(
        threadId: String,
        environmentId: String?,
        fallbackWorkspacePath: String?,
        t3Enabled: Bool
    ) async -> HostJumpOutcome {
        _ = (environmentId, t3Enabled)
        recorder.record(
            kind: "jump_t3_thread",
            sessionID: threadId,
            hostKind: DeckHostKind.t3.rawValue,
            workspacePath: fallbackWorkspacePath,
            outcome: "jumped_session",
            detail: threadId
        )
        return .jumped(host: .t3, detail: threadId)
    }

    @MainActor
    func openNewSessionInHost(
        workspacePath: String,
        preferredHost: DeckHostKind,
        t3Enabled: Bool
    ) async -> HostJumpOutcome {
        _ = t3Enabled
        recorder.record(
            kind: "open_new_session",
            hostKind: preferredHost.rawValue,
            workspacePath: workspacePath,
            outcome: "jumped_workspace"
        )
        return .jumped(host: preferredHost, detail: workspacePath, destination: .newSession)
    }
}

// MARK: - Recording Mock Host Action Performer (Zero real CLI/network/AI model calls)

final class RecordingHostActionPerformer: HostActionPerforming, @unchecked Sendable {
    let hostKind: DeckHostKind
    let isActionAvailable: Bool
    private let lock = NSLock()
    private var rules: [TestAppLaunchConfig.MockHostActionRule]
    private let recorder: TestRequestRecorder

    init(
        hostKind: DeckHostKind = .t3,
        isActionAvailable: Bool,
        rules: [TestAppLaunchConfig.MockHostActionRule],
        recorder: TestRequestRecorder
    ) {
        self.hostKind = hostKind
        self.isActionAvailable = isActionAvailable
        self.rules = rules
        self.recorder = recorder
    }

    private func nextMatchingRule(kind: String, sessionID: String?) -> TestAppLaunchConfig.MockHostActionRule? {
        lock.withLock {
            guard let idx = rules.firstIndex(where: { rule in
                let kindMatches = rule.kind == "any" || rule.kind == kind
                let sessionMatches = rule.sessionID == nil || rule.sessionID == sessionID
                return kindMatches && sessionMatches
            }) else {
                return nil
            }
            return rules.remove(at: idx)
        }
    }

    func performAction(_ intent: ActionIntent) async throws -> HostActionReceipt {
        let kind: String
        let sessionID: String?
        let workspacePath: String?
        switch intent.target {
        case .existing(let id, _, let project):
            kind = "sendPrompt"
            sessionID = id
            workspacePath = project.path
        case .new(let project):
            kind = "newSession"
            sessionID = nil
            workspacePath = project.path
        }

        if let rule = nextMatchingRule(kind: kind, sessionID: sessionID), rule.shouldFail {
            let msg = rule.errorMessage ?? "模拟宿主执行失败"
            recorder.record(
                kind: kind,
                sessionID: sessionID,
                hostKind: hostKind.rawValue,
                workspacePath: workspacePath,
                prompt: intent.prompt,
                outcome: "failed",
                detail: msg
            )
            throw NSError(domain: "AgentDeckTestApp.MockHostAction", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }

        recorder.record(
            kind: kind,
            sessionID: sessionID,
            hostKind: hostKind.rawValue,
            workspacePath: workspacePath,
            prompt: intent.prompt,
            outcome: "delivered",
            detail: "mock-host-action"
        )
        return HostActionReceipt(
            hostKind: hostKind,
            targetSessionId: sessionID,
            delivery: "mock-host-action"
        )
    }
}

// MARK: - Recording Mock Ambient Device Controller (Zero MADE90 HID hardware access)

@MainActor
final class RecordingAmbientController: DeckAmbientControlling {
    private let recorder: TestRequestRecorder

    init(recorder: TestRequestRecorder) {
        self.recorder = recorder
    }

    func bind(to store: DeckStore, isWindowVisible: @escaping () -> Bool) {
        _ = (store, isWindowVisible)
        recorder.record(kind: "ambient_bind", hostKind: "made90_mock", outcome: "ok")
    }

    func syncNow() {
        recorder.record(kind: "ambient_sync", hostKind: "made90_mock", outcome: "ok")
    }

    func triggerPreview(_ request: AmbientPreviewRequest, config: AmbientLightingConfig) {
        _ = config
        recorder.record(
            kind: "ambient_preview",
            hostKind: "made90_mock",
            outcome: "triggered",
            detail: String(describing: request)
        )
    }

    func stopSynchronously() {
        recorder.record(kind: "ambient_stop", hostKind: "made90_mock", outcome: "ok")
    }
}
