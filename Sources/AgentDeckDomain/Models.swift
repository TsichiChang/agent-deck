import CryptoKit
import Foundation

public struct DeckProject: Codable, Identifiable, Hashable, Sendable {
    package static func normalizePath(_ raw: String) -> String {
        PathNormalizer.normalize(raw)
    }

    /// Stable RFC 4122-shaped deterministic UUID for non-UUID SQLite `project_id` or workspace paths.
    package static func stableProjectID(rawID: String?, normalizedPath: String) -> UUID {
        if let rawID, let parsed = UUID(uuidString: rawID) {
            return parsed
        }
        let seed = rawID.flatMap { $0.isEmpty ? nil : $0 } ?? normalizedPath
        var digest = Array(SHA256.hash(data: Data(("agentdeck.project:" + seed).utf8)))
        digest[6] = (digest[6] & 0x0F) | 0x50
        digest[8] = (digest[8] & 0x3F) | 0x80
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        ))
    }

    package static let unspecifiedPath = "未指定工作区"
    public var id: UUID = UUID()
    public var path: String
    public var name: String {
        let last = URL(fileURLWithPath: path).lastPathComponent
        return last.isEmpty ? path : last
    }

    package var workspaceName: String? { path == Self.unspecifiedPath ? nil : name }

    public init(id: UUID = UUID(), path: String) {
        self.id = id
        self.path = path
    }
}

/// Normalize configured roots once for the whole monitor snapshot. Walk up
/// path components so "/app2" cannot match "/app" and the closest root wins.
struct DeckProjectIndex {
    private let projects: [String: DeckProject]

    init(_ projects: [DeckProject]) {
        self.projects = Dictionary(
            projects.map { (DeckProject.normalizePath($0.path), $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    func resolve(_ workspacePath: String?) -> DeckProject {
        guard let raw = workspacePath?.nonEmptyTrimmed else {
            let fallbackPath = DeckProject.unspecifiedPath
            return DeckProject(
                id: DeckProject.stableProjectID(rawID: "unspecified-workspace", normalizedPath: fallbackPath),
                path: fallbackPath
            )
        }
        let normalized = DeckProject.normalizePath(raw)
        var candidate = normalized
        while true {
            if let project = projects[candidate] { return project }
            guard let slash = candidate.lastIndex(of: "/"), slash != candidate.startIndex else { break }
            candidate.removeSubrange(slash...)
        }
        return DeckProject(
            id: DeckProject.stableProjectID(rawID: nil, normalizedPath: normalized),
            path: normalized
        )
    }
}

public enum DeckState: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case idle = "idle"
    case working = "working"
    case waitingInput = "waiting_input"
    case finished = "finished"
    case error = "error"
    case stale = "stale"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .idle: "空闲"
        case .working: "工作中"
        case .waitingInput: "等待输入"
        case .finished: "已完成"
        case .error: "异常"
        case .stale: "状态未知"
        }
    }

    public var hex: String {
        switch self {
        case .idle: "E0E3E8"
        case .working: "58A7FF"
        case .waitingInput: "FFBF58"
        case .finished: "68D99A"
        case .error: "FF6E78"
        case .stale: "9BA2AD"
        }
    }

    public var priority: Int {
        switch self {
        case .waitingInput: 0
        case .error: 1
        case .working: 2
        case .finished: 3
        case .stale: 4
        case .idle: 5
        }
    }

    public static func migrateLegacyKey(_ raw: String) -> DeckState? {
        if let canonical = DeckState(rawValue: raw) {
            return canonical
        }
        switch raw {
        case "running": return .working
        case "waiting": return .waitingInput
        case "done": return .finished
        case "unknown": return .stale
        default: return nil
        }
    }
}

public struct SessionStateWatermark: Codable, Equatable, Hashable, Sendable {
    struct InstanceEvent: Codable, Hashable, Sendable {
        let stateSince: String
        let turnGeneration: Int

        func matches(_ read: Self?) -> Bool {
            guard let read else { return false }
            return stateSince == read.stateSince && (turnGeneration == read.turnGeneration || turnGeneration == 0)
        }
    }

    struct Owner: Codable, Hashable, Sendable {
        let harness: DeckHarness
        let groupId: String?
        let isFork: Bool
    }

    enum ResultHost: Codable, Hashable, Sendable {
        case t3(environment: String?, parent: String?, source: String?)
        case codexDesktop(nativeID: String)
        case other(DeckHostKind)

        init?(_ host: DeckHost) {
            switch host {
            case .t3(let thread):
                // Process ancestry alone identifies the app, never a thread or a branch.
                guard thread.threadId != nil else { return nil }
                self = .t3(environment: thread.environmentId, parent: thread.forkedFromThreadId, source: thread.sourceThreadId)
            case .codexDesktop(let id, _): self = .codexDesktop(nativeID: id)
            case .statusOnly: return nil
            default: self = .other(host.kind)
            }
        }

        func matches(_ other: Self, threadId: String?) -> Bool {
            if self == other { return true }
            guard case let .t3(env, parent, source) = self,
                  case let .t3(otherEnv, otherParent, otherSource) = other,
                  env == otherEnv,
                  parent == otherParent,
                  let threadId else { return false }
            return (source == nil || source == threadId)
                && (otherSource == nil || otherSource == threadId)
        }
    }

    public let state: DeckState
    public let stateSince: String
    public let turnGeneration: Int
    public let rootInstanceId: String?
    public let hostThreadId: String?
    public let forkedFrom: String?
    public let cancellationReason: String?
    private enum CodingKeys: String, CodingKey {
        case state, stateSince, turnGeneration, rootInstanceId, hostThreadId, forkedFrom, cancellationReason, errorWatermarks
        case owner
        case resultHost = "errorHost" // Older acknowledgements only recorded this for failures.
    }
    var owner: Owner?
    var resultHost: ResultHost?
    /// Only needed when workers contribute. The owner alone is identified by the fields above.
    var errorWatermarks: [String: InstanceEvent]?

    public init(
        state: DeckState, stateSince: String, turnGeneration: Int,
        rootInstanceId: String? = nil, hostThreadId: String? = nil, forkedFrom: String? = nil,
        reason: String? = nil
    ) {
        // An interrupted turn has no completion to acknowledge. Keep its explicit
        // reason separate from ordinary idle activity and the raw monitor state.
        let cancelled = (state == .idle || state == .finished) && DeckSession.isCancellationReason(reason)
        self.cancellationReason = cancelled ? reason : nil
        self.state = cancelled ? .idle : state
        self.stateSince = stateSince
        self.turnGeneration = turnGeneration
        self.rootInstanceId = rootInstanceId
        self.hostThreadId = hostThreadId
        self.forkedFrom = forkedFrom
    }

    package var canonicalT3RecordKey: String? {
        guard case .t3 = resultHost, let thread = hostThreadId?.nonEmptyTrimmed else { return nil }
        return T3ThreadIdentity.canonicalKey(forThreadID: thread)
    }

    package var environmentScopedT3RecordKey: String? {
        guard case let .t3(env, _, _) = resultHost,
              let env = env?.nonEmptyTrimmed,
              let thread = hostThreadId?.nonEmptyTrimmed else { return nil }
        return T3ThreadIdentity.environmentScopedKey(environmentId: env, threadId: thread)
    }

    package var t3EnvironmentId: String? {
        if case let .t3(env, _, _)? = resultHost { return env }
        return nil
    }

    package func hasCompatibleT3Environment(with other: Self) -> Bool {
        T3ThreadIdentity.areEnvironmentsCompatible(t3EnvironmentId, other.t3EnvironmentId)
    }

    package func matchesT3Identity(_ identity: T3ThreadIdentity, requireThreadId: Bool) -> Bool {
        if let currentThread = identity.threadId {
            if let storedThread = hostThreadId {
                if storedThread != currentThread { return false }
            } else if requireThreadId {
                return false
            }
        } else if requireThreadId {
            return false
        }
        if case let .t3(env, parent, _)? = resultHost {
            if !T3ThreadIdentity.areEnvironmentsCompatible(env, identity.environmentId) {
                return false
            }
            // Only compare fork lineage when the current Host positively resolved a thread;
            // an unresolved T3 process-ancestry fallback (`threadId == nil`) omits lineage.
            if identity.threadId != nil, parent != identity.forkedFromThreadId {
                return false
            }
        }
        return true
    }

    /// True when `recordKey` is an authorized storage key for this watermark's owner:
    /// either its native `rootInstanceId` (legacy/non-T3), its canonical `t3:<hostThreadId>` key,
    /// or its environment-scoped `t3env:<environmentId>:<hostThreadId>` fallback key.
    package func matchesRecordKey(_ recordKey: String) -> Bool {
        if let root = rootInstanceId?.nonEmptyTrimmed, recordKey == root {
            return true
        }
        if let canonical = canonicalT3RecordKey, recordKey == canonical {
            return true
        }
        if let scoped = environmentScopedT3RecordKey, recordKey == scoped {
            return true
        }
        return false
    }

    /// Legacy acknowledgements predate root IDs. A temporarily unavailable Host can
    /// omit its mapping, but a positive mapping to another branch is a different result.
    func matchesSource(_ other: Self) -> Bool {
        if let owner, let otherOwner = other.owner, owner != otherOwner { return false }
        if let resultHost, let otherHost = other.resultHost,
           !resultHost.matches(otherHost, threadId: hostThreadId ?? other.hostThreadId) { return false }
        if let rootInstanceId, let otherRoot = other.rootInstanceId, rootInstanceId != otherRoot { return false }
        if let hostThreadId, let otherThread = other.hostThreadId, hostThreadId != otherThread { return false }
        return forkedFrom == other.forkedFrom
    }

    func matchesAcknowledgement(_ saved: Self?) -> Bool {
        guard let saved else { return false }
        let sameSource = matchesSource(saved)
        // A delegated worker error on the exact same resolved T3 thread keeps the same
        // worker instance errorWatermarks across direct-owner <-> temporary-proxy transitions.
        let sameT3DelegatedError: Bool = {
            guard !sameSource, state == .error, let errorWatermarks, !errorWatermarks.isEmpty,
                  saved.errorWatermarks != nil,
                  let hostThreadId, hostThreadId == saved.hostThreadId,
                  case .t3 = resultHost,
                  let resultHost, let savedHost = saved.resultHost,
                  resultHost.matches(savedHost, threadId: hostThreadId),
                  forkedFrom == saved.forkedFrom else { return false }
            return true
        }()
        guard sameSource || sameT3DelegatedError else { return false }
        // A fresh monitor replays disk snapshots before it has observed any turn.started events.
        guard sameT3DelegatedError || turnGeneration == saved.turnGeneration || turnGeneration == 0 else { return false }
        if state == .error, let read = saved.errorWatermarks {
            // Workers may disappear while the owner's already-read error is still visible.
            if let errorWatermarks {
                return errorWatermarks.allSatisfy { id, error in error.matches(read[id]) }
            }
            guard sameSource, let rootInstanceId else { return false }
            return InstanceEvent(stateSince: stateSince, turnGeneration: turnGeneration).matches(read[rootInstanceId])
        }
        return state == saved.state && errorWatermarks == nil && stateSince == saved.stateSince
    }

    /// A cold scan can be the first observation of the event. Once a live counter
    /// becomes available, pin it so the next non-zero generation is independent.
    package func suppliesMissingCounter(for saved: Self?) -> Bool {
        guard let saved, saved.turnGeneration == 0, turnGeneration > 0,
              saved.rootInstanceId != nil, saved.rootInstanceId == rootInstanceId,
              saved.errorWatermarks == nil, errorWatermarks == nil,
              saved.cancellationReason == cancellationReason else { return false }
        return saved.matchesAcknowledgement(self)
    }

    /// Active children take precedence over the owner's result.
    func result(for aggregateState: DeckState) -> Self? {
        if cancellationReason != nil {
            return aggregateState == .idle || aggregateState == .finished || aggregateState == .stale ? self : nil
        }
        if state == .error && aggregateState == .error { return self }
        guard aggregateState == .finished || aggregateState == .stale else { return nil }
        return state == .finished || state == .error ? self : nil
    }
}

public struct DeckSession: Identifiable, Hashable, Sendable {
    public var sessionId: String
    public var id: String { sessionId }
    public var nativeSessionId: String
    public var harness: DeckHarness
    public var state: DeckState
    public var lifecycle: MonitorLifecycle
    public var isAlive: Bool { lifecycle == .alive }
    public var isStale: Bool { state == .stale }
    /// Only an independent reminder has a result but no monitored instances.
    package var isRetainedReminder: Bool { instances.isEmpty && isStale && !isAlive && confirmedResult != nil }
    package var reminderDeadline: Date? {
        guard isRetainedReminder else { return nil }
        return Self.parseISO8601(stateSince)?.addingTimeInterval(SessionReadRecord.retention)
    }
    var monitorDisconnected = false
    var isEarlierTurnReplay = false
    /// True only when this Session is a temporary ADR-0007 proxy synthesized for an absent T3 owner
    /// while its delegated subagents remain active.
    package internal(set) var isOwnerProxy = false
    /// Runtime-only fallback identifiers belonging to the same owning Session (e.g. rotated or
    /// folded T3 provider thread IDs). Never persisted to `read-state.json` (ADR-0008).
    package internal(set) var associatedSessionIDs: Set<String> = []
    /// A persistent Host can still open a result after the monitored process exits.
    public var isMonitoringAvailable: Bool {
        guard !monitorDisconnected, !isOwnerProxy, isAlive, !isStale, reason != "exited" else { return false }
        guard let rootInstanceId, !instances.isEmpty else { return true }
        guard let root = instances.first(where: { $0.instanceId == rootInstanceId }) else { return false }
        // An owner proxy is backed only by its workers. They cannot authorize a send to the owner.
        return (root.sessionId == id || host.ownerThreadGroupKey == id)
            && root.lifecycle == .alive && root.primaryState != .stale && root.reason != "exited"
    }

    /// Iterates every normalized, non-empty runtime identity key belonging to this Session in
    /// priority order without intermediate allocation. Stops early when `visitor` returns `true`.
    @discardableResult
    private func forEachIdentityKey(_ visitor: (String) -> Bool) -> Bool {
        if let trimmedID = id.nonEmptyTrimmed, visitor(trimmedID) { return true }
        if let ownerKey = host.ownerThreadGroupKey?.nonEmptyTrimmed, visitor(ownerKey) { return true }
        if let root = rootInstanceId?.nonEmptyTrimmed {
            if visitor(root) { return true }
            if let bareRoot = MonitorSessionProjector.extractNativeSessionID(
                from: root,
                harness: harness
            ).nonEmptyTrimmed, visitor(bareRoot) {
                return true
            }
        }
        if let native = nativeSessionId.nonEmptyTrimmed, visitor(native) { return true }
        for associated in associatedSessionIDs {
            if let trimmed = associated.nonEmptyTrimmed, visitor(trimmed) { return true }
        }
        for instance in instances {
            if let instanceID = instance.instanceId.nonEmptyTrimmed {
                if visitor(instanceID) { return true }
                if let bareInstance = MonitorSessionProjector.extractNativeSessionID(
                    from: instanceID,
                    harness: instance.harness
                ).nonEmptyTrimmed, visitor(bareInstance) {
                    return true
                }
            }
            if let sessionID = instance.sessionId.nonEmptyTrimmed {
                if visitor(sessionID) { return true }
                if let bareSession = MonitorSessionProjector.extractNativeSessionID(
                    from: sessionID,
                    harness: instance.harness
                ).nonEmptyTrimmed, visitor(bareSession) {
                    return true
                }
            }
        }
        return false
    }

    /// All runtime identity keys identifying this Session across canonical `t3:<threadId>`,
    /// primary root/native identifiers, merged/contributing instance identifiers (prefixed and
    /// bare native), and associated owning-thread provider identifiers.
    package var identityMatchKeys: Set<String> {
        var keys = Set<String>()
        forEachIdentityKey { key in
            keys.insert(key)
            return false
        }
        return keys
    }

    /// Runtime dual-key match prioritizing `session.id`, then falling back to canonical T3 thread
    /// key, `rootInstanceId` / `nativeSessionId`, merged/contributing instance identifiers (with
    /// or without Harness prefix), and associated owning-thread provider identifiers.
    package func matchesSessionKey(_ key: String) -> Bool {
        guard let target = key.nonEmptyTrimmed else { return false }
        return forEachIdentityKey { $0 == target }
    }

    package func isFavorite(in favorites: Set<String>) -> Bool {
        guard !favorites.isEmpty else { return false }
        return forEachIdentityKey { favorites.contains($0) }
    }

    package func canReceiveCommands(enabledActionHosts: Set<DeckHostKind>) -> Bool {
        isMonitoringAvailable && enabledActionHosts.contains(host.kind) && host.supportsSessionHostAction
    }

    static func isCancellationReason(_ reason: String?) -> Bool {
        reason == "cancelled" || reason == "user_interrupted"
    }

    public static func isTerminalExitReason(_ reason: String) -> Bool {
        reason == "exited" || isCancellationReason(reason)
    }
    public var isTerminalExitReason: Bool { Self.isTerminalExitReason(reason) }
    public var reason: String
    public var title: String
    public var summary: String?
    public var cwd: String?
    public var workspaceRoot: String?
    public var workspacePath: String? { workspaceRoot ?? cwd }
    public var project: DeckProject
    public var model: String?
    public var harnessVersion: String?
    public var updatedAt: String
    public var stateSince: String
    public var turnGeneration: Int
    public var rootInstanceId: String?
    public var groupId: String?
    public var hasDegradedNodes: Bool
    public var countsByState: MonitorStateCounts
    public var attentionInstances: [String]
    public var pendingBlockers: [MonitorPendingBlocker]
    /// Host questions can outlive the turn. Keep the monitor's blockers and watermark intact.
    // Raw monitor session ID of the direct owner (distinct from canonical `t3:<threadId>`) for
    // querying `ResolvedSnapshotHosts.pendingQuestionsBySessionID`.
    var ownerQuestionSourceID: String?
    // A live delegate may still have an open Host request after its work finished.
    var delegatedQuestionSources: [String] = []
    var hasDelegatedPendingHostQuestions = false
    package internal(set) var boundT3Run: HostCompletionEvidence.T3Run?
    public internal(set) var pendingHostQuestions: [MonitorPendingBlocker] = []
    public var pendingRequestCount: Int { pendingBlockers.count + pendingHostQuestions.count }
    public var process: MonitorProcessFingerprint?
    public var instances: [MonitorInstanceState]
    public var host: DeckHost
    public var hasPersistentHostEntry: Bool
    public var hasUnseenError: Bool
    public var hasUnseenFinished: Bool
    public var externalLink: String?
    /// The last observed turn activity survives observation loss, never list removal.
    package internal(set) var latestTurnEvidence: SessionStateWatermark?
    /// The visible error can come from a worker, independently of the owner's turn.
    var projectedError: SessionStateWatermark?
    public var confirmedResult: SessionStateWatermark? {
        if let projectedError { return projectedError }
        if let latestTurnEvidence {
            return latestTurnEvidence.result(for: Self.resultState(state, disconnected: monitorDisconnected, instances: instances))
        }
        // Directly constructed sessions have no monitor instances to project.
        guard instances.isEmpty, Self.isCancellationReason(reason) else { return nil }
        return SessionStateWatermark(
            state: state, stateSince: stateSince, turnGeneration: turnGeneration, rootInstanceId: rootInstanceId,
            reason: reason
        ).result(for: state)
    }

    /// The transport can close while its last raw snapshot still says working.
    /// Never let a lost root hide other participating instances.
    static func resultState(_ state: DeckState, disconnected: Bool, instances: [MonitorInstanceState]) -> DeckState {
        disconnected && state == .working && instances.count == 1 ? .stale : state
    }

    public var watermark: SessionStateWatermark {
        confirmedResult ?? SessionStateWatermark(
            state: state, stateSince: stateSince, turnGeneration: turnGeneration, rootInstanceId: rootInstanceId
        )
    }

    /// Display acknowledged results even when they no longer need attention.
    public var displayState: DeckState {
        if !pendingHostQuestions.isEmpty { return .waitingInput }
        if isEarlierTurnReplay { return .stale }
        if let confirmedResult { return confirmedResult.state }
        if monitorDisconnected && state != .error { return .stale }
        if state == .finished, reason == "exited" || !instances.isEmpty { return .stale }
        return state
    }

    public var isCancelled: Bool {
        pendingHostQuestions.isEmpty && confirmedResult?.cancellationReason != nil
    }

    public var displayStateTitle: String {
        isCancelled ? "已取消" : displayState.title
    }

    /// Canonical attention-aware state accounting for acknowledgement watermarks (`hasUnseenError` / `hasUnseenFinished`).
    public var effectiveAttentionState: DeckState {
        switch displayState {
        case .waitingInput:
            return .waitingInput
        case .error:
            return hasUnseenError ? .error : .idle
        case .finished:
            return hasUnseenFinished ? .finished : .idle
        case .working:
            return .working
        case .idle:
            return .idle
        case .stale:
            return .stale
        }
    }

    /// Returns `true` when this Session belongs in the `Attention Queue` (`waiting_input`, unseen `error`, or unseen `finished`).
    public var requiresAttention: Bool {
        switch effectiveAttentionState {
        case .waitingInput, .error, .finished:
            return true
        case .working, .idle, .stale:
            return false
        }
    }

    /// Compares two RFC 3339 / ISO-8601 timestamps newest-first using parsed `Date` instants so mixed timezone offsets sort chronologically.
    public static func compareTimestampsDescending(_ lhsRaw: String, _ rhsRaw: String) -> ComparisonResult {
        RFC3339DateParser.compareDescending(lhsRaw, rhsRaw)
    }

    public static func compareUpdatedAtDescending(_ lhs: DeckSession, _ rhs: DeckSession) -> ComparisonResult {
        compareTimestampsDescending(lhs.updatedAt, rhs.updatedAt)
    }

    public init(
        sessionId: String,
        nativeSessionId: String? = nil,
        harness: DeckHarness? = nil,
        state: DeckState,
        lifecycle: MonitorLifecycle = .alive,
        reason: String = "unknown",
        title: String? = nil,
        summary: String? = nil,
        cwd: String? = nil,
        workspaceRoot: String? = nil,
        project: DeckProject? = nil,
        model: String? = nil,
        harnessVersion: String? = nil,
        updatedAt: String = "2026-12-21T00:00:00.000Z",
        stateSince: String? = nil,
        turnGeneration: Int = 1,
        rootInstanceId: String? = nil,
        groupId: String? = nil,
        hasDegradedNodes: Bool = false,
        countsByState: MonitorStateCounts = .zero,
        attentionInstances: [String] = [],
        pendingBlockers: [MonitorPendingBlocker] = [],
        process: MonitorProcessFingerprint? = nil,
        instances: [MonitorInstanceState] = [],
        host: DeckHost = .statusOnly(kind: .unknownTerminal),
        hasPersistentHostEntry: Bool = false,
        hasUnseenError: Bool? = nil,
        hasUnseenFinished: Bool? = nil,
        externalLink: String? = nil
    ) {
        let harness = harness ?? DeckHarness(rawValue: String(sessionId.prefix { $0 != ":" })) ?? DeckHarness(rawValue: "unknown")!
        let resolvedNative = nativeSessionId
            ?? MonitorSessionProjector.extractNativeSessionID(from: rootInstanceId ?? sessionId, harness: harness)
        let resolvedWorkspace = workspaceRoot?.nonEmptyTrimmed ?? cwd?.nonEmptyTrimmed
        let resolvedProject = project ?? Self.resolveProject(workspacePath: resolvedWorkspace, projects: [])
        let resolvedSince = stateSince ?? updatedAt
        self.sessionId = sessionId
        self.nativeSessionId = resolvedNative
        self.harness = harness
        self.state = state
        self.lifecycle = lifecycle
        self.reason = reason
        self.title = Self.resolveTitle(host: host, title: title, project: resolvedProject, nativeID: resolvedNative)
        self.summary = summary
        self.cwd = cwd?.nonEmptyTrimmed
        self.workspaceRoot = workspaceRoot?.nonEmptyTrimmed
        self.project = resolvedProject
        self.model = model?.nonEmptyTrimmed
        self.harnessVersion = harnessVersion?.nonEmptyTrimmed
        self.updatedAt = updatedAt
        self.stateSince = resolvedSince
        self.turnGeneration = turnGeneration
        self.rootInstanceId = rootInstanceId
        self.groupId = groupId
        self.hasDegradedNodes = hasDegradedNodes
        self.countsByState = countsByState
        self.attentionInstances = attentionInstances
        self.pendingBlockers = pendingBlockers
        self.process = process
        self.instances = instances
        self.host = host
        self.hasPersistentHostEntry = hasPersistentHostEntry
        let terminalExit = Self.isTerminalExitReason(reason)
        self.hasUnseenError = hasUnseenError ?? (state == .error)
        self.hasUnseenFinished = hasUnseenFinished ?? (state == .finished && !terminalExit)
        self.externalLink = externalLink ?? host.deepLink
    }

    init(
        projectedSessionId: String,
        nativeSessionId: String,
        harness: DeckHarness,
        state: DeckState,
        lifecycle: MonitorLifecycle,
        reason: String,
        title: String,
        summary: String?,
        cwd: String?,
        workspaceRoot: String?,
        project: DeckProject,
        model: String?,
        harnessVersion: String?,
        updatedAt: String,
        stateSince: String,
        turnGeneration: Int,
        rootInstanceId: String?,
        groupId: String?,
        hasDegradedNodes: Bool,
        countsByState: MonitorStateCounts,
        attentionInstances: [String],
        pendingBlockers: [MonitorPendingBlocker],
        process: MonitorProcessFingerprint?,
        instances: [MonitorInstanceState],
        host: DeckHost,
        hasPersistentHostEntry: Bool,
        hasUnseenError: Bool,
        hasUnseenFinished: Bool,
        externalLink: String?
    ) {
        self.sessionId = projectedSessionId
        self.nativeSessionId = nativeSessionId
        self.harness = harness
        self.state = state
        self.lifecycle = lifecycle
        self.reason = reason
        self.title = title
        self.summary = summary
        self.cwd = cwd
        self.workspaceRoot = workspaceRoot
        self.project = project
        self.model = model
        self.harnessVersion = harnessVersion
        self.updatedAt = updatedAt
        self.stateSince = stateSince
        self.turnGeneration = turnGeneration
        self.rootInstanceId = rootInstanceId
        self.groupId = groupId
        self.hasDegradedNodes = hasDegradedNodes
        self.countsByState = countsByState
        self.attentionInstances = attentionInstances
        self.pendingBlockers = pendingBlockers
        self.process = process
        self.instances = instances
        self.host = host
        self.hasPersistentHostEntry = hasPersistentHostEntry
        self.hasUnseenError = hasUnseenError
        self.hasUnseenFinished = hasUnseenFinished
        self.externalLink = externalLink
    }

    static func resolveTitle(host: DeckHost, title: String?, project: DeckProject, nativeID: String) -> String {
        if let title = host.sessionTitle ?? title?.nonEmptyTrimmed { return title }
        let workspace = project.workspaceName ?? "未命名会话"
        // Read-only plugins may omit titles and prompts for several sessions in one directory.
        return host.kind == .observer ? "\(workspace) · \(nativeID.suffix(8))" : workspace
    }

    public static func resolveProject(workspacePath: String?, projects: [DeckProject]) -> DeckProject {
        DeckProjectIndex(projects).resolve(workspacePath)
    }

    public static func parseISO8601(_ raw: String?) -> Date? {
        RFC3339DateParser.parse(raw)
    }
}

public enum DeckInput: Equatable, Sendable {
    case command(Int), refresh
}

public struct ActionIntent: Identifiable, Sendable {
    public enum Target: Sendable {
        case existing(sessionID: String, title: String, project: DeckProject)
        case new(project: DeckProject)
    }
    public let id = UUID()
    public let hostKind: DeckHostKind
    public let target: Target
    public let prompt: String

    public init(hostKind: DeckHostKind = .t3, target: Target, prompt: String) {
        self.hostKind = hostKind
        self.target = target
        self.prompt = prompt
    }

    public var title: String {
        switch target {
        case let .existing(_, title, _): "发送给：\(title)"
        case let .new(project): "新建会话：\(project.name)"
        }
    }
}
