import AgentDeckDomain
import Combine
import Darwin
import Foundation

public enum HarnessHealthStatus: String, Codable, CaseIterable, Sendable {
    case installed = "installed"
    case notInstalled = "not_installed"
    case outdated = "outdated"
    case partial = "partial"
    case conflict = "conflict"
    case invalidConfig = "invalid_config"

    /// Tolerant decoding for forward-compatible Node setup-rpc schemas:
    /// unrecognized status strings degrade to `.outdated` instead of failing the whole report.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = HarnessHealthStatus(rawValue: raw) ?? .outdated
    }

    public var title: String {
        switch self {
        case .installed: "已接入"
        case .notInstalled: "未配置"
        case .outdated: "需更新"
        case .partial: "部分接入"
        case .conflict: "配置冲突"
        case .invalidConfig: "配置损坏"
        }
    }
}

public enum HarnessFileAction: String, Codable, Sendable {
    case create
    case update
    case delete
    case noop
    case skip

    /// Tolerant decoding for forward-compatible Node setup-rpc schemas:
    /// unrecognized file actions fail-safe to `.skip`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = HarnessFileAction(rawValue: raw) ?? .skip
    }

    public var title: String {
        switch self {
        case .create: "新建"
        case .update: "更新"
        case .delete: "删除"
        case .noop: "无变更"
        case .skip: "跳过"
        }
    }
}

public struct HarnessConfigDirState: Codable, Equatable, Sendable {
    public let path: String
    public let exists: Bool

    public init(path: String, exists: Bool) {
        self.path = path
        self.exists = exists
    }
}

public struct HarnessFileInspection: Codable, Equatable, Sendable {
    public let role: String
    public let path: String
    public let exists: Bool
    public let status: HarnessHealthStatus
    public let hasManagedConfig: Bool
    public let reason: String?
    public let manualGuidance: String?

    public init(
        role: String,
        path: String,
        exists: Bool,
        status: HarnessHealthStatus,
        hasManagedConfig: Bool,
        reason: String? = nil,
        manualGuidance: String? = nil
    ) {
        self.role = role
        self.path = path
        self.exists = exists
        self.status = status
        self.hasManagedConfig = hasManagedConfig
        self.reason = reason
        self.manualGuidance = manualGuidance
    }
}

public struct HarnessIssueDetail: Codable, Equatable, Sendable {
    public let role: String?
    public let path: String
    public let reason: String?
    public let manualGuidance: String?

    public init(
        role: String? = nil,
        path: String,
        reason: String? = nil,
        manualGuidance: String? = nil
    ) {
        self.role = role
        self.path = path
        self.reason = reason
        self.manualGuidance = manualGuidance
    }
}

public struct HarnessInspection: Codable, Equatable, Identifiable, Sendable {
    public var id: DeckHarness { harness }
    public let harness: DeckHarness
    public let executablePath: String?
    public let usesCLI: Bool?
    public let configDirs: [HarnessConfigDirState]
    public let hasConfigDir: Bool
    public let defaultSelected: Bool
    public let status: HarnessHealthStatus
    public let hasManagedConfig: Bool
    public let files: [HarnessFileInspection]
    public let conflicts: [HarnessIssueDetail]
    public let invalidFiles: [HarnessIssueDetail]
    public let manualGuidance: [String]

    public init(
        harness: DeckHarness,
        executablePath: String? = nil,
        usesCLI: Bool? = true,
        configDirs: [HarnessConfigDirState] = [],
        hasConfigDir: Bool = false,
        defaultSelected: Bool = false,
        status: HarnessHealthStatus = .notInstalled,
        hasManagedConfig: Bool = false,
        files: [HarnessFileInspection] = [],
        conflicts: [HarnessIssueDetail] = [],
        invalidFiles: [HarnessIssueDetail] = [],
        manualGuidance: [String] = []
    ) {
        self.harness = harness
        self.executablePath = executablePath
        self.usesCLI = usesCLI
        self.configDirs = configDirs
        self.hasConfigDir = hasConfigDir
        self.defaultSelected = defaultSelected
        self.status = status
        self.hasManagedConfig = hasManagedConfig
        self.files = files
        self.conflicts = conflicts
        self.invalidFiles = invalidFiles
        self.manualGuidance = manualGuidance
    }

    public var isDetectedLocally: Bool {
        defaultSelected || executablePath != nil || hasConfigDir || hasManagedConfig || status == .installed
    }

    public var detectionState: HarnessDetectionState {
        if usesCLI == false {
            return hasConfigDir ? .desktopConfigDetected : .desktopNotDetected
        }
        if executablePath != nil {
            return .cliAvailable
        }
        return hasConfigDir ? .configDirOnlyWithoutCLI : .notDetected
    }
}

public struct HarnessEnvironmentReport: Codable, Equatable, Sendable {
    public struct RepoStatus: Codable, Equatable, Sendable {
        public let status: String
        public let repoDir: String
        public let hasNodeModules: Bool
        public let hasValidators: Bool

        public init(status: String, repoDir: String, hasNodeModules: Bool, hasValidators: Bool) {
            self.status = status
            self.repoDir = repoDir
            self.hasNodeModules = hasNodeModules
            self.hasValidators = hasValidators
        }
    }

    public let repo: RepoStatus
    public let nodePath: String
    public let bunPath: String?
    public let runtime: String
    public let sync: Bool
    public fileprivate(set) var harnesses: [HarnessInspection]

    public init(
        repo: RepoStatus,
        nodePath: String,
        bunPath: String? = nil,
        runtime: String = "node",
        sync: Bool = false,
        harnesses: [HarnessInspection]
    ) {
        self.repo = repo
        self.nodePath = nodePath
        self.bunPath = bunPath
        self.runtime = runtime
        self.sync = sync
        self.harnesses = harnesses
    }
}

public struct HarnessPlannedFile: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(harness.rawValue):\(role):\(path)" }
    public let harness: DeckHarness
    public let role: String
    public let path: String
    public let exists: Bool
    public let action: HarnessFileAction
    public let status: String
    public let summary: String?
    public let content: String?
    public let reason: String?
    public let manualGuidance: String?

    // The Node bridge deliberately strips parser messages that can contain private data.
    public var previewDetail: String? {
        switch status {
        case "conflict": "配置冲突。请检查现有插件或手动修改的接入项后重试。"
        case "invalid_config": "无法安全读取配置。请检查文件格式和权限后重试。"
        default: reason ?? summary
        }
    }

    public init(
        harness: DeckHarness,
        role: String,
        path: String,
        exists: Bool,
        action: HarnessFileAction,
        status: String,
        summary: String? = nil,
        content: String? = nil,
        reason: String? = nil,
        manualGuidance: String? = nil
    ) {
        self.harness = harness
        self.role = role
        self.path = path
        self.exists = exists
        self.action = action
        self.status = status
        self.summary = summary
        self.content = content
        self.reason = reason
        self.manualGuidance = manualGuidance
    }
}

public struct HarnessOperationPlan: Codable, Equatable, Sendable {
    public let operation: String
    public let homeDir: String
    public let repoDir: String
    public let backupDir: String
    public let previewToken: String?
    public let files: [HarnessPlannedFile]
    public let hasChanges: Bool
    public let needsBackup: Bool
    public let hasConflicts: Bool
    public let hasErrors: Bool

    public init(
        operation: String,
        homeDir: String,
        repoDir: String,
        backupDir: String,
        previewToken: String? = nil,
        files: [HarnessPlannedFile],
        hasChanges: Bool,
        needsBackup: Bool,
        hasConflicts: Bool,
        hasErrors: Bool
    ) {
        self.operation = operation
        self.homeDir = homeDir
        self.repoDir = repoDir
        self.previewToken = previewToken
        self.backupDir = backupDir
        self.files = files
        self.hasChanges = hasChanges
        self.needsBackup = needsBackup
        self.hasConflicts = hasConflicts
        self.hasErrors = hasErrors
    }
}

public struct HarnessBackupRecord: Codable, Equatable, Sendable {
    public let sourcePath: String
    public let backupPath: String

    public init(sourcePath: String, backupPath: String) {
        self.sourcePath = sourcePath
        self.backupPath = backupPath
    }
}

public struct HarnessApplyOutcome: Codable, Equatable, Sendable {
    public struct AppliedSummary: Codable, Equatable, Sendable {
        public let operation: String
        public let dryRun: Bool
        public let backupDir: String?
        public let backups: [HarnessBackupRecord]
        public let created: [HarnessPlannedFile]
        public let updated: [HarnessPlannedFile]
        public let deleted: [HarnessPlannedFile]
        public let skipped: [HarnessPlannedFile]

        public init(
            operation: String,
            dryRun: Bool,
            backupDir: String? = nil,
            backups: [HarnessBackupRecord] = [],
            created: [HarnessPlannedFile] = [],
            updated: [HarnessPlannedFile] = [],
            deleted: [HarnessPlannedFile] = [],
            skipped: [HarnessPlannedFile] = []
        ) {
            self.operation = operation
            self.dryRun = dryRun
            self.backupDir = backupDir
            self.backups = backups
            self.created = created
            self.updated = updated
            self.deleted = deleted
            self.skipped = skipped
        }
    }

    public let plan: HarnessOperationPlan
    public let applied: AppliedSummary
    public let inspection: HarnessEnvironmentReport

    public init(plan: HarnessOperationPlan, applied: AppliedSummary, inspection: HarnessEnvironmentReport) {
        self.plan = plan
        self.applied = applied
        self.inspection = inspection
    }
}

/// Shared confirmation payload backing the lightweight pre-write preview sheet for both
/// batch onboarding and single-row onboarding/uninstall.
public struct HarnessPreviewConfirmation: Identifiable, Equatable, Sendable {
    public static let defaultReadOnlyBoundaryNote =
        "仅写入只读状态 Hook / 插件配置以接收会话状态变化，不修改提示词、工具权限或模型行为，也不会覆盖你的自定义配置。"
    public static let defaultUninstallBoundaryNote =
        "仅移除 AgentDeck 托管的只读 Hook / 插件条目，保留你的其他自定义配置并在修改前自动备份原文件。"

    public enum Operation: String, Sendable { case setup, uninstall }
    public let operation: Operation?
    public let id: UUID
    public let plan: HarnessOperationPlan
    public let targetHarnesses: [DeckHarness]
    public let restartRequiredHarnesses: [DeckHarness]
    public let readOnlyBoundaryNote: String

    public init(
        id: UUID = UUID(),
        plan: HarnessOperationPlan,
        targetHarnesses: [DeckHarness],
        harnessCatalog: HarnessCatalog = .bundledDefault
    ) {
        self.id = id
        self.plan = plan
        self.targetHarnesses = targetHarnesses
        self.operation = Operation(rawValue: plan.operation)
        let isUninstall = operation == .uninstall
        self.readOnlyBoundaryNote = isUninstall ? Self.defaultUninstallBoundaryNote : Self.defaultReadOnlyBoundaryNote
        if isUninstall {
            self.restartRequiredHarnesses = []
        } else {
            var seen: Set<DeckHarness> = []
            var restartRequired: [DeckHarness] = []
            for file in plan.files where file.action == .create || file.action == .update {
                if file.harness.requiresHostRestartAfterSetup(in: harnessCatalog),
                   seen.insert(file.harness).inserted {
                    restartRequired.append(file.harness)
                }
            }
            self.restartRequiredHarnesses = restartRequired
        }
    }

    public var isUninstall: Bool { operation == .uninstall }
    public var backupDirectory: String { plan.backupDir }
    public var changingFiles: [HarnessPlannedFile] {
        plan.files.filter { $0.action == .create || $0.action == .update || $0.action == .delete }
    }
    public var canConfirm: Bool { operation != nil && plan.hasChanges && !plan.hasErrors }
}

public protocol AgentMonitorSetupServing: Sendable {
    var harnessCatalog: HarnessCatalog { get }
    func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome
    func inspect(harnesses: [DeckHarness]) async throws -> HarnessEnvironmentReport
    func planSetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan
    func applySetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome
    func planUninstall(harnesses: [DeckHarness]) async throws -> HarnessOperationPlan
    func applyUninstall(harnesses: [DeckHarness]) async throws -> HarnessApplyOutcome
}

public extension AgentMonitorSetupServing {
    var harnessCatalog: HarnessCatalog { .bundledDefault }
}

private struct StalePreview: LocalizedError {
    let errorDescription: String?
}

public struct AgentMonitorSetupService: AgentMonitorSetupServing, Sendable {
    public struct Configuration: Sendable {
        public var runtimeSync: AgentMonitorRuntimeSync
        public var homeDir: String
        public var isolateEnvironment: Bool
        public var pathEnvOverride: String?
        public var nodeOverride: ResolvedNodeRuntime?
        public var probeLoginShellPath: Bool

        public init(
            runtimeSync: AgentMonitorRuntimeSync = .init(),
            homeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
            isolateEnvironment: Bool = false,
            pathEnvOverride: String? = nil,
            nodeOverride: ResolvedNodeRuntime? = nil,
            probeLoginShellPath: Bool = true
        ) {
            self.runtimeSync = runtimeSync
            self.homeDir = homeDir
            self.isolateEnvironment = isolateEnvironment
            self.pathEnvOverride = pathEnvOverride
            self.nodeOverride = nodeOverride
            self.probeLoginShellPath = probeLoginShellPath
        }
    }

    private struct RPCRequest: Encodable, Sendable {
        let action: String
        let homeDir: String
        let repoDir: String
        let nodePath: String
        let pathEnv: String
        let harnesses: [String]
        let runtime: String
        let sync: Bool
        let isolateEnv: Bool
        let previewToken: String?
        let backupDir: String?
    }

    private let runtime: AgentMonitorRuntime
    private let options: AgentMonitorRuntime.SetupOptions

    public init(runtime: AgentMonitorRuntime, options: AgentMonitorRuntime.SetupOptions = .init()) {
        self.runtime = runtime
        self.options = options
    }

    public init(configuration: Configuration = .init()) {
        self.runtime = AgentMonitorRuntime(
            configuration: .init(
                runtimeSync: configuration.runtimeSync,
                homeDir: configuration.homeDir,
                nodeOverride: configuration.nodeOverride,
                probeLoginShellPath: configuration.probeLoginShellPath
            )
        )
        self.options = AgentMonitorRuntime.SetupOptions(
            isolateEnvironment: configuration.isolateEnvironment,
            pathEnvOverride: configuration.pathEnvOverride
        )
    }

    public var harnessCatalog: HarnessCatalog {
        runtime.harnessCatalog
    }

    public func inspect(harnesses: [DeckHarness] = []) async throws -> HarnessEnvironmentReport {
        try await invokeRPC(action: "inspect", harnesses: harnesses, sync: false)
    }

    public func planSetup(harnesses: [DeckHarness] = [], sync: Bool = false) async throws -> HarnessOperationPlan {
        try await invokeRPC(action: "preview-setup", harnesses: harnesses, sync: sync)
    }

    public func applySetup(harnesses: [DeckHarness] = [], sync: Bool = false) async throws -> HarnessApplyOutcome {
        try await invokeRPC(action: "apply-setup", harnesses: harnesses, sync: sync)
    }

    public func planUninstall(harnesses: [DeckHarness] = []) async throws -> HarnessOperationPlan {
        try await invokeRPC(action: "preview-uninstall", harnesses: harnesses, sync: false)
    }

    public func applyUninstall(harnesses: [DeckHarness] = []) async throws -> HarnessApplyOutcome {
        try await invokeRPC(action: "apply-uninstall", harnesses: harnesses, sync: false)
    }

    public func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
        guard confirmation.canConfirm, let operation = confirmation.operation, confirmation.plan.previewToken != nil else {
            throw AgentMonitorRuntimeError(message: "预览已失效，请重新预览。")
        }
        return try await invokeRPC(
            action: "confirm-\(operation.rawValue)", harnesses: confirmation.targetHarnesses,
            sync: false, preview: confirmation.plan
        )
    }

    private func invokeRPC<Response: Decodable & Sendable>(
        action: String,
        harnesses: [DeckHarness],
        sync: Bool,
        preview: HarnessOperationPlan? = nil
    ) async throws -> Response {
        try Task.checkCancellation()
        let prepared = try await runtime.prepareAsync()
        try Task.checkCancellation()

        let node = prepared.node
        let homeDir = runtime.configuration.homeDir
        let effectivePath = options.pathEnvOverride ?? node.mergedPathEnv
        let payload = RPCRequest(
            action: action,
            homeDir: homeDir,
            repoDir: prepared.runtimeDirectory.path,
            nodePath: node.executablePath,
            pathEnv: effectivePath,
            harnesses: harnesses.map(\.rawValue),
            runtime: "node",
            sync: sync,
            isolateEnv: options.isolateEnvironment,
            previewToken: preview?.previewToken,
            backupDir: preview?.backupDir
        )
        let requestData = try JSONEncoder().encode(payload)
        let hostScript = prepared.runtimeDirectory.appendingPathComponent("agentdeck-monitor-host.mjs").path

        var args: [String] = []
        if node.requiresNoWarningsFlag {
            args.append("--no-warnings")
        }
        args.append(contentsOf: [hostScript, "setup-rpc"])

        let baseEnv: [String: String]? = options.isolateEnvironment ? nil : ProcessInfo.processInfo.environment
        let envOverrides: [String: String] = [
            "HOME": homeDir,
            "PATH": effectivePath,
            "NO_COLOR": "1"
        ]
        // Event-driven off-cooperative-pool execution with structured cancellation (`SIGTERM` -> `SIGKILL`).
        let output = try await SubprocessRunner.runAsync(
            executable: node.executablePath,
            arguments: args,
            stdinData: requestData,
            currentDirectoryURL: prepared.runtimeDirectory,
            baseEnvironment: baseEnv,
            environmentOverrides: envOverrides,
            homeDirectory: homeDir,
            timeout: 10.0,
            isolateProcessGroup: true
        )
        if output.timedOut {
            throw AgentMonitorRuntimeError(message: "接入配置超时，请重试。")
        }
        if output.exitCode != 0 {
            let errText = output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            if preview != nil && output.exitCode == 75 { throw StalePreview(errorDescription: errText) }
            throw AgentMonitorRuntimeError(
                message: errText.isEmpty ? "接入配置失败（退出码 \(output.exitCode)）。" : errText
            )
        }
        return try JSONDecoder().decode(Response.self, from: output.stdout)
    }
}

private extension PendingHostRestart {
    func isAcknowledged(by session: MonitorSessionAggregate) -> Bool {
        guard session.harness == harness, session.aggregatedState != .stale, let writtenAt else { return false }
        return session.instances.contains { instance in
            guard instance.harness == harness, instance.lifecycle == .alive, instance.primaryState != .stale,
                  let seen = RFC3339DateParser.parse(instance.lastSeenAt) else { return false }
            return seen > writtenAt
        }
    }
}

@MainActor
public final class HarnessOnboardingController: ObservableObject {
    @Published public private(set) var report: HarnessEnvironmentReport?
    public var activePreviewPlan: HarnessOperationPlan? { activePreviewConfirmation?.plan }
    public var activePreviewHarnesses: [DeckHarness] { activePreviewConfirmation?.targetHarnesses ?? [] }
    @Published public private(set) var activePreviewConfirmation: HarnessPreviewConfirmation?
    @Published private(set) var pendingRestarts: [PendingHostRestart] = []
    public var pendingRestartHarnesses: [DeckHarness] { pendingRestarts.map(\.harness) }
    @Published public private(set) var projection: HarnessOnboardingProjection = .empty
    @Published public private(set) var lastBackupDirectory: String?
    @Published public private(set) var lastBackups: [HarnessBackupRecord] = []
    @Published public private(set) var isBusy = false
    @Published public var errorMessage: String?

    private let service: any AgentMonitorSetupServing
    private var observedSessions: [DeckSession] = []
    private var observedMonitorConnected = false
    private var observedHarnessCatalog: HarnessCatalog?

    public init(service: any AgentMonitorSetupServing = AgentMonitorSetupService()) {
        self.service = service
    }

    public var harnessCatalog: HarnessCatalog {
        observedHarnessCatalog ?? service.harnessCatalog
    }

    public var installedCount: Int {
        report?.harnesses.filter { $0.status == .installed }.count ?? 0
    }

    func restorePendingRestarts(_ saved: [PendingHostRestart]) {
        guard !saved.isEmpty else { return }
        var seen = Set(pendingRestartHarnesses)
        // Legacy reminders have no write time. Wait for a live observation after restore.
        let restoredAt = Date()
        pendingRestarts += saved.compactMap { restart in
            guard seen.insert(restart.harness).inserted else { return nil }
            return PendingHostRestart(harness: restart.harness, writtenAt: restart.writtenAt ?? restoredAt)
        }
        if let report { prunePendingRestarts(against: report.harnesses) }
    }

    // Only the monitor can acknowledge a restart. Display updates can replay old sessions,
    // and even a newly captured monitor snapshot can contain pre-setup observations.
    func observeHeartbeats(in snapshot: MonitorSnapshot) {
        guard !pendingRestarts.isEmpty else { return }
        let remaining = pendingRestarts.filter { restart in
            !snapshot.sessions.contains { restart.isAcknowledged(by: $0) }
        }
        guard remaining != pendingRestarts else { return }
        pendingRestarts = remaining
        rebuildProjection()
    }

    public func observe(snapshot: DeckSurfaceSnapshot) {
        observeActiveSessions(
            snapshot.sessions,
            isMonitorConnected: snapshot.isMonitorConnected,
            harnessCatalog: snapshot.harnessCatalog
        )
    }

    public func observeActiveSessions(
        _ sessions: [DeckSession],
        isMonitorConnected: Bool,
        harnessCatalog: HarnessCatalog? = nil
    ) {
        observedSessions = sessions
        observedMonitorConnected = isMonitorConnected
        if let harnessCatalog {
            observedHarnessCatalog = harnessCatalog
        }
        rebuildProjection()
    }

    public func refresh() async {
        guard !isBusy else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            let inspected = try await service.inspect(harnesses: [])
            report = inspected
            prunePendingRestarts(against: inspected.harnesses)
            rebuildProjection()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Prepares a dry-run setup preview plan for explicit confirmation before writing.
    public func previewSetup(for harnesses: [DeckHarness] = []) async {
        guard !isBusy else { return }
        activePreviewConfirmation = await setupConfirmation(for: harnesses)
    }

    // Welcome and Settings use the same dry run, but each owns its own presentation.
    func setupConfirmation(for harnesses: [DeckHarness]) async -> HarnessPreviewConfirmation? {
        await loadPreview(for: harnesses) { service in
            try await service.planSetup(harnesses: harnesses, sync: false)
        }
    }

    /// Prepares a dry-run uninstall preview plan for explicit confirmation before writing.
    public func previewUninstall(for harnesses: [DeckHarness] = []) async {
        guard !isBusy else { return }
        activePreviewConfirmation = await loadPreview(for: harnesses) { service in
            try await service.planUninstall(harnesses: harnesses)
        }
    }

    private func loadPreview(
        for harnesses: [DeckHarness],
        fetchPlan: (any AgentMonitorSetupServing) async throws -> HarnessOperationPlan
    ) async -> HarnessPreviewConfirmation? {
        guard !isBusy else { return nil }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            let plan = try await fetchPlan(service)
            return HarnessPreviewConfirmation(
                plan: plan,
                targetHarnesses: harnesses,
                harnessCatalog: harnessCatalog
            )
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    public func dismissPreview() {
        activePreviewConfirmation = nil
    }

    @discardableResult
    public func confirmActivePreview() async -> Bool {
        guard let confirmation = activePreviewConfirmation, !isBusy else { return false }
        guard confirmation.canConfirm else {
            dismissPreview()
            return false
        }
        let replacement = await apply(confirmation)
        if activePreviewConfirmation == confirmation { activePreviewConfirmation = replacement }
        return errorMessage == nil
    }

    // Only a stale preview can be replaced automatically. The new plan still
    // requires a separate confirmation and belongs to the originating view.
    func apply(_ confirmation: HarnessPreviewConfirmation) async -> HarnessPreviewConfirmation? {
        guard confirmation.canConfirm, !isBusy else { return nil }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            do {
                finish(try await service.apply(confirmation))
            } catch let stale as StalePreview {
                errorMessage = stale.localizedDescription
                let targets = confirmation.targetHarnesses
                let plan = confirmation.isUninstall
                    ? try await service.planUninstall(harnesses: targets)
                    : try await service.planSetup(harnesses: targets, sync: false)
                return HarnessPreviewConfirmation(plan: plan, targetHarnesses: targets, harnessCatalog: harnessCatalog)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        return nil
    }

    public func applySetup(for harnesses: [DeckHarness] = []) async {
        guard !isBusy else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            finish(try await service.applySetup(harnesses: harnesses, sync: false))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func applyUninstall(for harnesses: [DeckHarness] = []) async {
        guard !isBusy else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            finish(try await service.applyUninstall(harnesses: harnesses))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func finish(_ outcome: HarnessApplyOutcome) {
        // A single-row operation returns only the inspected targets.
        var updated = outcome.inspection
        if let previous = report, updated.harnesses.count < previous.harnesses.count {
            let changed = updated.harnesses
            updated.harnesses = previous.harnesses.map { row in
                changed.first { $0.harness == row.harness } ?? row
            }
        }
        report = updated
        dismissPreview()
        lastBackupDirectory = outcome.applied.backupDir
        lastBackups = outcome.applied.backups
        updatePendingRestarts(after: outcome, mergedHarnesses: updated.harnesses)
        rebuildProjection()
        if !outcome.applied.skipped.isEmpty {
            errorMessage = outcome.applied.skipped.map {
                "\($0.harness.displayName(in: harnessCatalog)) 已跳过。\($0.previewDetail ?? "请检查配置。")"
            }.joined(separator: "\n")
        }
    }

    private func updatePendingRestarts(after outcome: HarnessApplyOutcome, mergedHarnesses: [HarnessInspection]) {
        var next = pendingRestarts
        if outcome.applied.operation == "uninstall" {
            let removed = Set(outcome.applied.deleted.map(\.harness))
            next.removeAll { removed.contains($0.harness) }
        } else {
            let written = Set((outcome.applied.created + outcome.applied.updated).map(\.harness))
            let writtenAt = Date()
            for item in mergedHarnesses where written.contains(item.harness) {
                guard item.harness.requiresHostRestartAfterSetup(in: harnessCatalog) else { continue }
                next.removeAll { $0.harness == item.harness }
                next.append(PendingHostRestart(harness: item.harness, writtenAt: writtenAt))
            }
        }
        prunePendingRestarts(against: mergedHarnesses, candidates: next)
    }

    private func prunePendingRestarts(against harnesses: [HarnessInspection], candidates: [PendingHostRestart]? = nil) {
        let next = (candidates ?? pendingRestarts).filter { restart in
            guard let row = harnesses.first(where: { $0.harness == restart.harness }) else { return true }
            return row.hasManagedConfig || row.status == .installed
        }
        if next != pendingRestarts { pendingRestarts = next }
    }

    private func rebuildProjection() {
        let next = HarnessOnboardingProjection.build(
            report: report,
            pendingRestartHarnesses: pendingRestartHarnesses,
            sessions: observedSessions,
            isMonitorConnected: observedMonitorConnected,
            harnessCatalog: harnessCatalog
        )
        if next != projection {
            projection = next
        }
    }
}
