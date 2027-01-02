import AgentDeckDomain
import AgentDeckRuntime
import AgentDeckUI
import Foundation

// MARK: - Preset Monitor Stream (Zero real process scanning or Node subprocesses)

final class PresetMonitorStream: AgentMonitorStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var currentSnapshot: MonitorSnapshot
    private var continuations: [UUID: AsyncStream<AgentMonitorStreamEvent>.Continuation] = [:]
    private var stopped = false

    init(snapshot: MonitorSnapshot?) {
        if let snapshot {
            self.currentSnapshot = snapshot
        } else {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.currentSnapshot = MonitorSnapshot(
                schemaVersion: "1.0",
                capturedAt: formatter.string(from: Date()),
                sessions: []
            )
        }
    }

    func events() -> AsyncStream<AgentMonitorStreamEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            let initial: MonitorSnapshot? = lock.withLock {
                if stopped {
                    return nil
                }
                continuations[id] = continuation
                return currentSnapshot
            }
            guard let initial else {
                continuation.finish()
                return
            }
            continuation.yield(.connected)
            continuation.yield(.snapshot(initial))
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock {
                    _ = self?.continuations.removeValue(forKey: id)
                }
            }
        }
    }

    func push(snapshot: MonitorSnapshot) {
        let active: [AsyncStream<AgentMonitorStreamEvent>.Continuation] = lock.withLock {
            guard !stopped else { return [] }
            currentSnapshot = snapshot
            return Array(continuations.values)
        }
        for continuation in active {
            continuation.yield(.snapshot(snapshot))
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

// MARK: - Preset Host Resolver (Zero real workspace/process host probing)

final class PresetHostResolver: SessionHostResolving, @unchecked Sendable {
    private let specs: [String: TestAppLaunchConfig.MockHostSpec]

    init(specs: [String: TestAppLaunchConfig.MockHostSpec]) {
        self.specs = specs
    }

    func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
        _ = t3Enabled
        guard !specs.isEmpty else {
            return ResolvedSnapshotHosts()
        }
        var hostsBySessionID: [String: DeckHost] = [:]
        var persistentHostSessionIDs: Set<String> = []
        for session in snapshot.sessions {
            if let spec = specs[session.sessionId] {
                let fallbackWorkspace = session.instances.first?.metadata.workspaceRoot
                    ?? session.instances.first?.metadata.cwd
                let host = spec.toDeckHost(
                    fallbackSessionID: session.sessionId,
                    fallbackWorkspacePath: fallbackWorkspace
                )
                hostsBySessionID[session.sessionId] = host
                if host.kind == .codexDesktop || host.kind == .t3 {
                    persistentHostSessionIDs.insert(session.sessionId)
                }
            }
        }
        return ResolvedSnapshotHosts(
            hostsBySessionID: hostsBySessionID,
            persistentHostSessionIDs: persistentHostSessionIDs
        )
    }
}

// MARK: - Recording Mock Host Router (Zero real host URLs / app activations)

final class RecordingHostRouter: HostRouting, @unchecked Sendable {
    private let lock = NSLock()
    private var rules: [TestAppLaunchConfig.MockHostJumpRule]
    private let recorder: TestRequestRecorder
    private let monitorStream: PresetMonitorStream?

    init(
        rules: [TestAppLaunchConfig.MockHostJumpRule],
        recorder: TestRequestRecorder,
        monitorStream: PresetMonitorStream? = nil
    ) {
        self.rules = rules
        self.recorder = recorder
        self.monitorStream = monitorStream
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
        let requestedTurn = session.watermark.turnGeneration
        let requestedStateSince = session.stateSince

        if let rule = nextMatchingRule(sessionID: session.sessionId, hostKind: session.host.kind) {
            if let nextSnapshot = rule.emitSnapshotBeforeReturn {
                monitorStream?.push(snapshot: nextSnapshot)
                let delayMs = max(20, rule.delayMilliseconds ?? 150)
                try? await Task.sleep(for: .milliseconds(delayMs))
            } else if let delayMs = rule.delayMilliseconds, delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }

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
                detail: rule.message ?? rule.detail,
                turnGeneration: requestedTurn,
                stateSince: requestedStateSince
            )
            return outcome
        }

        if !session.host.supportsJump {
            recorder.record(
                kind: "jump",
                sessionID: session.sessionId,
                hostKind: session.host.kind.rawValue,
                workspacePath: session.project.path,
                outcome: "status_only",
                turnGeneration: requestedTurn,
                stateSince: requestedStateSince
            )
            return .statusOnly(hostName: session.host.displayName, message: DeckHost.statusOnlyHint)
        }

        recorder.record(
            kind: "jump",
            sessionID: session.sessionId,
            hostKind: session.host.kind.rawValue,
            workspacePath: session.project.path,
            outcome: "jumped_session",
            detail: "mock-jump-ok",
            turnGeneration: requestedTurn,
            stateSince: requestedStateSince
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

        if let rule = nextMatchingRule(kind: kind, sessionID: sessionID) {
            if let delayMs = rule.delayMilliseconds, delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            if rule.shouldFail {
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
final class RecordingAmbientController: DeckAmbientControlling, DisplaySurface {
    struct RenderedLightingPayload: Codable, Equatable, Sendable {
        var preset: String
        var ambientEnabled: Bool
        var nativeAmbientEnabled: Bool
        var brightness: Double
        var transitionSeconds: Double
        var transitionCurve: String
        var idleStyle: String
        var workingStyle: String
        var errorFlashCount: Int
        var macroState: String?
        var macroColorHex: String?
        var outputMode: String
        var previewRequest: String?
    }

    let surfaceID = "made90_mock"
    private let recorder: TestRequestRecorder
    private weak var boundStore: DeckStore?
    private var lastRenderedPayload: RenderedLightingPayload?

    init(recorder: TestRequestRecorder) {
        self.recorder = recorder
    }

    func bind(to store: DeckStore, isWindowVisible: @escaping () -> Bool) {
        _ = isWindowVisible
        boundStore = store
        recorder.record(kind: "ambient_bind", hostKind: "made90_mock", outcome: "ok")
        store.registerSurface(self)
    }

    func render(snapshot: DeckSurfaceSnapshot) {
        let payload = makePayload(
            lighting: snapshot.lighting,
            ambientEnabled: snapshot.ambientEnabled,
            nativeAmbientEnabled: snapshot.nativeAmbientEnabled,
            macroState: snapshot.macroState,
            macroColorHex: snapshot.macroColorHex,
            previewRequest: nil
        )
        guard payload != lastRenderedPayload else { return }
        lastRenderedPayload = payload
        recorder.record(
            kind: "ambient_render",
            hostKind: "made90_mock",
            outcome: payload.outputMode,
            detail: encodePayload(payload)
        )
    }

    func syncNow() {
        let snapshot = boundStore?.surfaceSnapshot
        let detail = snapshot.map {
            encodePayload(makePayload(
                lighting: $0.lighting,
                ambientEnabled: $0.ambientEnabled,
                nativeAmbientEnabled: $0.nativeAmbientEnabled,
                macroState: $0.macroState,
                macroColorHex: $0.macroColorHex,
                previewRequest: nil
            ))
        }
        recorder.record(kind: "ambient_sync", hostKind: "made90_mock", outcome: "ok", detail: detail)
    }

    func triggerPreview(_ request: AmbientPreviewRequest, config: AmbientLightingConfig) {
        let snapshot = boundStore?.surfaceSnapshot
        let payload = makePayload(
            lighting: config,
            ambientEnabled: snapshot?.ambientEnabled ?? true,
            nativeAmbientEnabled: snapshot?.nativeAmbientEnabled ?? true,
            macroState: snapshot?.macroState,
            macroColorHex: snapshot?.macroColorHex,
            previewRequest: String(describing: request)
        )
        recorder.record(
            kind: "ambient_preview",
            hostKind: "made90_mock",
            outcome: "triggered",
            detail: encodePayload(payload)
        )
    }

    func stopSynchronously() {
        boundStore?.unregisterSurface(id: surfaceID)
        boundStore = nil
        recorder.record(kind: "ambient_stop", hostKind: "made90_mock", outcome: "ok")
    }

    private func makePayload(
        lighting: AmbientLightingConfig,
        ambientEnabled: Bool,
        nativeAmbientEnabled: Bool,
        macroState: AmbientStateKey?,
        macroColorHex: String?,
        previewRequest: String?
    ) -> RenderedLightingPayload {
        let normalized = lighting.normalized()
        let presetKey: String
        switch PopoverLightingTilePresentation.presetTitle(for: normalized, isMenuBar: false) {
        case "默认": presetKey = "standard"
        case "静谧专注": presetKey = "focus"
        case "极简纯色": presetKey = "minimal"
        default: presetKey = "custom"
        }

        let outputMode: String
        if !nativeAmbientEnabled && !normalized.keyMatrixEnabled {
            outputMode = "disabled"
        } else if !ambientEnabled {
            outputMode = "off"
        } else if macroColorHex == nil {
            outputMode = "release_native"
        } else {
            outputMode = "frame"
        }

        return RenderedLightingPayload(
            preset: presetKey,
            ambientEnabled: ambientEnabled,
            nativeAmbientEnabled: nativeAmbientEnabled,
            brightness: normalized.brightness,
            transitionSeconds: normalized.transitionSeconds,
            transitionCurve: normalized.transitionCurve.rawValue,
            idleStyle: normalized.rule(for: .idle).style.rawValue,
            workingStyle: normalized.rule(for: .working).style.rawValue,
            errorFlashCount: normalized.rule(for: .error).flashCount,
            macroState: macroState?.rawValue,
            macroColorHex: macroColorHex,
            outputMode: outputMode,
            previewRequest: previewRequest
        )
    }

    private func encodePayload(_ payload: RenderedLightingPayload) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload),
              let text = String(data: data, encoding: .utf8) else {
            return payload.preset
        }
        return text
    }
}
