import Foundation

/// Local-substitutable persistence seam for acknowledged session watermarks,
/// stored separately from user preferences.
public protocol SessionReadStateStoring: Sendable {
    func load() -> [String: SessionStateWatermark]
    func save(_ watermarks: [String: SessionStateWatermark]) throws
    func loadRecords() -> [String: SessionReadRecord]
    func saveRecords(_ records: [String: SessionReadRecord]) throws
}

public extension SessionReadStateStoring {
    func loadRecords() -> [String: SessionReadRecord] {
        load().mapValues { SessionReadRecord(acknowledgement: $0) }
    }

    func saveRecords(_ records: [String: SessionReadRecord]) throws {
        try save(records.compactMapValues(\.acknowledgement))
    }
}

/// File-backed read-state store writing `<preferences>.read-state.json` atomically.
public struct FileSessionReadStateStore: SessionReadStateStoring {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public init(preferencesURL: URL) {
        self.url = preferencesURL.deletingPathExtension().appendingPathExtension("read-state.json")
    }

    public func load() -> [String: SessionStateWatermark] {
        loadRecords().compactMapValues(\.acknowledgement)
    }

    public func loadRecords() -> [String: SessionReadRecord] {
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode([String: SessionReadRecord].self, from: data) else {
            return [:]
        }
        return saved.filter { id, record in
            id.nonEmptyTrimmed != nil && (record.acknowledgement != nil || record.result != nil)
        }
    }

    public func save(_ watermarks: [String: SessionStateWatermark]) throws {
        try saveRecords(watermarks.mapValues { SessionReadRecord(acknowledgement: $0) })
    }

    public func saveRecords(_ records: [String: SessionReadRecord]) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try JSONEncoder().encode(records).write(to: url, options: .atomic)
    }
}

/// In-memory read-state store for fast, deterministic, zero-disk-I/O testing.
public final class InMemorySessionReadStateStore: SessionReadStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: SessionReadRecord]
    private var saveFailure: (any Error)?

    public init(
        initial: [String: SessionStateWatermark] = [:],
        saveFailure: (any Error)? = nil
    ) {
        self.storage = initial.mapValues { SessionReadRecord(acknowledgement: $0) }
        self.saveFailure = saveFailure
    }

    public var watermarks: [String: SessionStateWatermark] {
        load()
    }

    public func setSaveFailure(_ error: (any Error)?) {
        lock.withLock { saveFailure = error }
    }

    public func load() -> [String: SessionStateWatermark] {
        loadRecords().compactMapValues(\.acknowledgement)
    }

    public func loadRecords() -> [String: SessionReadRecord] {
        lock.withLock { storage }
    }

    public func save(_ watermarks: [String: SessionStateWatermark]) throws {
        try saveRecords(watermarks.mapValues { SessionReadRecord(acknowledgement: $0) })
    }

    public func saveRecords(_ records: [String: SessionReadRecord]) throws {
        try lock.withLock {
            if let saveFailure { throw saveFailure }
            storage = records
        }
    }
}

/// Serialized asynchronous background writer for acknowledged session watermarks.
/// Coalesces superseding snapshots while a write is in flight so rapid acknowledgements
/// never block `@MainActor` or reorder on disk, and supports synchronous `flush()` on shutdown/tests.
public final class SerializedReadStateWriter: @unchecked Sendable {
    private let store: any SessionReadStateStoring
    private let queue = DispatchQueue(label: "AgentDeck.readstate.writer", qos: .utility)
    private let lock = NSLock()
    private var pendingRecords: [String: SessionReadRecord]?
    private var scheduled = false
    private var onErrorHandler: (@Sendable (any Error) -> Void)?
    private var unconsumedError: (any Error)?

    public init(
        store: any SessionReadStateStoring,
        onError: (@Sendable (any Error) -> Void)? = nil
    ) {
        self.store = store
        self.onErrorHandler = onError
    }

    public func setErrorHandler(_ handler: (@Sendable (any Error) -> Void)?) {
        lock.withLock { onErrorHandler = handler }
    }

    public func scheduleSave(_ watermarks: [String: SessionStateWatermark]) {
        scheduleSave(records: watermarks.mapValues { SessionReadRecord(acknowledgement: $0) })
    }

    package func scheduleSave(records: [String: SessionReadRecord]) {
        let shouldDispatch: Bool = lock.withLock {
            pendingRecords = records
            if scheduled {
                return false
            }
            scheduled = true
            return true
        }
        guard shouldDispatch else { return }
        queue.async { [self] in
            self.drainLoop()
        }
    }

    /// Synchronously drains any pending or in-flight watermark writes onto the backing store.
    public func flush() {
        queue.sync {
            self.drainLoop()
        }
    }

    /// Consumes and returns the latest background save error (if any) since the previous call.
    public func takeLatestError() -> (any Error)? {
        lock.withLock {
            defer { unconsumedError = nil }
            return unconsumedError
        }
    }

    private func drainLoop() {
        while true {
            let next: ([String: SessionReadRecord], (@Sendable (any Error) -> Void)?)? = lock.withLock {
                guard let payload = pendingRecords else {
                    scheduled = false
                    return nil
                }
                pendingRecords = nil
                return (payload, onErrorHandler)
            }
            guard let (payload, errorHandler) = next else {
                return
            }
            do {
                try store.saveRecords(payload)
            } catch {
                lock.withLock { unconsumedError = error }
                errorHandler?(error)
            }
        }
    }
}

private enum SessionBoardRevision {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var counter: UInt64 = 0

    static func next() -> UInt64 {
        lock.withLock {
            counter &+= 1
            if counter == 0 { counter = 1 }
            return counter
        }
    }
}

/// Immutable, Equatable, Sendable snapshot of the authoritative Session board computed
/// by `SessionStateEngine` and consumed read-only by `DeckStore` and `DashboardSurfaceModel`.
public struct SessionBoardState: Equatable, Sendable {
    public let sessions: [DeckSession]
    public let attentionQueue: [DeckSession]
    public let visibleSessions: [DeckSession]
    public let visibleAttentionQueue: [DeckSession]
    public let selectedSessionID: String?
    public let selection: DeckSession?
    public let projectFilter: UUID?
    public let hostFilter: DeckHostKind?
    public let harnessFilter: DeckHarness?
    public let activeHarnesses: [DeckHarness]
    public let activeHostKinds: [DeckHostKind]
    public let workspaceCounts: [UUID: Int]
    public let hostCounts: [DeckHostKind: Int]
    public let harnessCounts: [DeckHarness: Int]
    public let pendingCount: Int
    public let runningCount: Int
    public let finishedCount: Int
    public let errorCount: Int
    public let favorites: Set<String>
    package let revision: UInt64
    package let sessionsRevision: UInt64

    public static let empty = SessionBoardState(
        sessions: [],
        attentionQueue: [],
        visibleSessions: [],
        visibleAttentionQueue: [],
        selectedSessionID: nil,
        selection: nil,
        projectFilter: nil,
        hostFilter: nil,
        harnessFilter: nil,
        activeHarnesses: [],
        activeHostKinds: [],
        workspaceCounts: [:],
        hostCounts: [:],
        harnessCounts: [:],
        pendingCount: 0,
        runningCount: 0,
        finishedCount: 0,
        errorCount: 0,
        favorites: [],
        revision: 0,
        sessionsRevision: 0
    )

    func stamped(revision: UInt64, sessionsRevision: UInt64) -> Self {
        SessionBoardState(
            sessions: sessions,
            attentionQueue: attentionQueue,
            visibleSessions: visibleSessions,
            visibleAttentionQueue: visibleAttentionQueue,
            selectedSessionID: selectedSessionID,
            selection: selection,
            projectFilter: projectFilter,
            hostFilter: hostFilter,
            harnessFilter: harnessFilter,
            activeHarnesses: activeHarnesses,
            activeHostKinds: activeHostKinds,
            workspaceCounts: workspaceCounts,
            hostCounts: hostCounts,
            harnessCounts: harnessCounts,
            pendingCount: pendingCount,
            runningCount: runningCount,
            finishedCount: finishedCount,
            errorCount: errorCount,
            favorites: favorites,
            revision: revision,
            sessionsRevision: sessionsRevision
        )
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.revision != 0 && lhs.revision == rhs.revision {
            return true
        }
        guard lhs.projectFilter == rhs.projectFilter,
              lhs.hostFilter == rhs.hostFilter,
              lhs.harnessFilter == rhs.harnessFilter,
              lhs.selectedSessionID == rhs.selectedSessionID,
              lhs.favorites == rhs.favorites else {
            return false
        }
        if lhs.sessionsRevision != 0 && lhs.sessionsRevision == rhs.sessionsRevision {
            return true
        }
        return lhs.sessions == rhs.sessions
    }
}

/// Result returned by pure mutating `SessionStateEngine` operations.
public struct SessionStateUpdate: Sendable {
    public let state: SessionBoardState
    public let boardChanged: Bool
    public let transitionedSessions: [DeckSession]
    /// Non-nil when acknowledged watermarks changed during this operation and should be persisted
    /// asynchronously by the caller (such as `DeckStore`). `SessionStateEngine` itself performs zero disk I/O.
    public let dirtyWatermarks: [String: SessionStateWatermark]?
    package var resultsChanged = false
    public let readStateSaveError: (any Error)?

    public init(
        state: SessionBoardState,
        boardChanged: Bool,
        transitionedSessions: [DeckSession] = [],
        dirtyWatermarks: [String: SessionStateWatermark]? = nil,
        readStateSaveError: (any Error)? = nil
    ) {
        self.state = state
        self.boardChanged = boardChanged
        self.transitionedSessions = transitionedSessions
        self.dirtyWatermarks = dirtyWatermarks
        self.readStateSaveError = readStateSaveError
    }
}

/// Single deep, pure, non-UI engine owning the full Session pipeline:
/// snapshot projection -> persisted/host-visit/root-completionRead reconciliation ->
/// pure watermark dirty-intent emission -> transition deduplication -> global Attention Queue ->
/// filtered visible board, selection synchronization, and workspace/host/harness counts.
public struct SessionStateEngine: Sendable {
    public static let watermarkRetentionLimit = 2048

    public private(set) var state: SessionBoardState = .empty
    public private(set) var harnessCatalog: HarnessCatalog
    public private(set) var lastSnapshot: MonitorSnapshot?
    private var monitorDisconnected = false

    package private(set) var records: [String: SessionReadRecord]
    private struct TransitionBaseline: Sendable {
        let display: DeckState
        let lastError: SessionStateWatermark?
        let lastCompletion: SessionStateWatermark?
        let t3EnvironmentId: String?
    }
    private var knownStates: [String: TransitionBaseline] = [:]
    /// Live parent completions persisted for ADR-0008 while hidden behind an active subagent.
    /// In-memory only: cold restarts never treat persisted disk results as un-notified.
    private var deferredCompletionNotifications: Set<SessionStateWatermark> = []
    private var hostReadStates: [String: HostCompletionReadState] = [:]
    private var lastHosts: ResolvedSnapshotHosts = .init()
    private var delegates: [String: DelegateBinding] = [:]
    private struct OwnerThreadKey: Hashable, Sendable {
        let ownerKey: String
        let environmentId: String?

        init(ownerKey: String, environmentId: String?) {
            self.ownerKey = ownerKey
            self.environmentId = environmentId
        }

        init(threadId: String, environmentId: String?) {
            self.ownerKey = T3ThreadIdentity.canonicalKey(forThreadID: threadId)
            self.environmentId = environmentId
        }
    }
    private var ownerKnownKeys: [OwnerThreadKey: Set<String>] = [:]
    /// Root instance IDs previously replaced by a newer root on the same owning Session.
    /// Prevents a superseded root's late `process_lost` / `exited` scan (whose loss timestamp
    /// is newer than the successor's start or completion) from replacing its successor.
    private var supersededRootIDs: [OwnerThreadKey: Set<String>] = [:]
    /// Last direct (non-proxy) root instance ID observed per owning Session so supersession is
    /// still recorded even when a temporary owner proxy intervenes between rotated providers.
    private var lastDirectRootByOwner: [OwnerThreadKey: String] = [:]
    private var configuredProjects: [DeckProject] = []

    public init(
        initialWatermarks: [String: SessionStateWatermark] = [:],
        favorites: Set<String> = [],
        harnessCatalog: HarnessCatalog = .bundledDefault
    ) {
        self.records = initialWatermarks.mapValues { SessionReadRecord(acknowledgement: $0) }
        self.harnessCatalog = harnessCatalog
        if !favorites.isEmpty {
            let initial = Self.buildBoardState(
                sessions: [],
                projectFilter: nil,
                hostFilter: nil,
                harnessFilter: nil,
                selectedSessionID: nil,
                favorites: favorites
            )
            self.state = initial.stamped(
                revision: SessionBoardRevision.next(),
                sessionsRevision: SessionBoardRevision.next()
            )
        }
    }

    public init(
        readStateStore: any SessionReadStateStoring,
        favorites: Set<String> = [],
        harnessCatalog: HarnessCatalog = .bundledDefault
    ) {
        self.init(favorites: favorites, harnessCatalog: harnessCatalog)
        records = readStateStore.loadRecords()
    }

    public init(
        preferencesURL: URL,
        favorites: Set<String> = [],
        harnessCatalog: HarnessCatalog = .bundledDefault
    ) {
        self.init(
            readStateStore: FileSessionReadStateStore(preferencesURL: preferencesURL),
            favorites: favorites,
            harnessCatalog: harnessCatalog
        )
    }

    // MARK: - Read-Only Accessors

    public var hasIngestedSnapshot: Bool { lastSnapshot != nil }
    public var sessions: [DeckSession] { state.sessions }
    public var attentionQueue: [DeckSession] { state.attentionQueue }
    public var visibleSessions: [DeckSession] { state.visibleSessions }
    public var visibleAttentionQueue: [DeckSession] { state.visibleAttentionQueue }
    public var selectedSessionID: String? { state.selectedSessionID }
    public var selection: DeckSession? { state.selection }
    public var projectFilter: UUID? { state.projectFilter }
    public var hostFilter: DeckHostKind? { state.hostFilter }
    public var harnessFilter: DeckHarness? { state.harnessFilter }
    public var activeHarnesses: [DeckHarness] { state.activeHarnesses }
    public var activeHostKinds: [DeckHostKind] { state.activeHostKinds }
    public var workspaceCounts: [UUID: Int] { state.workspaceCounts }
    public var hostCounts: [DeckHostKind: Int] { state.hostCounts }
    public var harnessCounts: [DeckHarness: Int] { state.harnessCounts }
    public var pendingCount: Int { state.pendingCount }
    public var runningCount: Int { state.runningCount }
    public var finishedCount: Int { state.finishedCount }
    public var errorCount: Int { state.errorCount }
    public var acknowledgedWatermarks: [String: SessionStateWatermark] { records.compactMapValues(\.acknowledgement) }

    /// A temporary gap in the host index must not stop watching the original host.
    package func completionHostKind(for sessionID: String) -> DeckHostKind? {
        hostReadStates[sessionID]?.hostKind
    }

    // MARK: - Explicit Actions

    /// Single-pass atomic ingestion:
    /// 1. Projects active non-archived sessions (deduplicating stale shadows & matching projects/hosts).
    /// 2. Reconciles persisted watermarks, T3/host `lastVisitedAt`, and root `metadata.completionRead == true`
    ///    before finalizing `hasUnseenFinished` / `hasUnseenError` and persisting updated watermarks.
    /// 3. Emits deduplicated transitions only after read/visit reconciliation.
    /// 4. Computes the global `Attention Queue`, filtered `visibleSessions`, `selectedSessionID`
    ///    (without auto-acknowledging unread state), and workspace/host/harness counts.
    @discardableResult
    public mutating func ingest(
        snapshot: MonitorSnapshot,
        hosts: ResolvedSnapshotHosts = .init(),
        projects: [DeckProject]? = nil,
        favorites: Set<String>? = nil,
        harnessCatalog: HarnessCatalog? = nil,
        autoSort: Bool = true,
        disconnected: Bool = false,
        now: Date = Date()
    ) -> SessionStateUpdate {
        monitorDisconnected = disconnected
        let hosts = preservingDelegates(in: hosts, snapshot: snapshot)
        lastSnapshot = snapshot
        lastHosts = hosts
        if let projects {
            configuredProjects = projects
        }
        if let harnessCatalog {
            self.harnessCatalog = harnessCatalog
        }
        let activeFavorites = favorites ?? state.favorites
        return runIngestionPipeline(
            snapshot: snapshot,
            hosts: hosts,
            projects: configuredProjects,
            favorites: activeFavorites,
            projectFilter: state.projectFilter,
            hostFilter: state.hostFilter,
            harnessFilter: state.harnessFilter,
            selectedSessionID: state.selectedSessionID,
            autoSort: autoSort, now: now
        )
    }

    /// Reconnecting the transport alone does not establish liveness for any Session.
    package mutating func disconnectMonitor(now: Date) -> SessionStateUpdate {
        monitorDisconnected = true
        return reapplyContext(now: now)
    }

    /// Re-runs projection and board state when preferences, configured projects, favorites,
    /// T3 availability, or host metadata change without a new `MonitorSnapshot` arriving.
    @discardableResult
    public mutating func reapplyContext(
        hosts: ResolvedSnapshotHosts? = nil,
        projects: [DeckProject]? = nil,
        favorites: Set<String>? = nil,
        harnessCatalog: HarnessCatalog? = nil,
        removedProjectIDs: Set<UUID> = [],
        t3Enabled: Bool? = nil,
        autoSort: Bool = true,
        now: Date = Date()
    ) -> SessionStateUpdate {
        if let hosts {
            if t3Enabled == false {
                delegates.removeAll()
                ownerKnownKeys.removeAll()
            }
            lastHosts = lastSnapshot.map { preservingDelegates(in: hosts, snapshot: $0) } ?? hosts
        }
        if let projects {
            configuredProjects = projects
        }
        if let harnessCatalog {
            self.harnessCatalog = harnessCatalog
        }
        let activeFavorites = favorites ?? state.favorites
        var nextProjectFilter = state.projectFilter
        if let pf = nextProjectFilter, removedProjectIDs.contains(pf) {
            nextProjectFilter = nil
        }
        var nextHostFilter = state.hostFilter
        if t3Enabled == false && nextHostFilter == .t3 {
            nextHostFilter = nil
        }

        if let snapshot = lastSnapshot {
            return runIngestionPipeline(
                snapshot: snapshot,
                hosts: lastHosts,
                projects: configuredProjects,
                favorites: activeFavorites,
                projectFilter: nextProjectFilter,
                hostFilter: nextHostFilter,
                harnessFilter: state.harnessFilter,
                selectedSessionID: state.selectedSessionID,
                autoSort: autoSort, now: now
            )
        }

        var nextSessions = state.sessions
        if autoSort && activeFavorites != state.favorites {
            let favoritedIDs = Self.favoritedSessionIDs(in: nextSessions, favorites: activeFavorites)
            nextSessions.sort { Self.sidebarEarlier($0, $1, favoritedIDs: favoritedIDs) }
        }
        let nextState = Self.buildBoardState(
            sessions: nextSessions,
            projectFilter: nextProjectFilter,
            hostFilter: nextHostFilter,
            harnessFilter: state.harnessFilter,
            selectedSessionID: state.selectedSessionID,
            favorites: activeFavorites
        )
        let changed = commitBoardState(nextState)
        return SessionStateUpdate(state: state, boardChanged: changed)
    }

    /// A deadline affects the board only. Never replay a snapshot or mark the result as read.
    package mutating func expireReminders(at now: Date) -> SessionStateUpdate {
        let remaining = state.sessions.filter { session in
            guard let deadline = session.reminderDeadline else { return true }
            return deadline > now
        }
        let next = Self.buildBoardState(
            sessions: remaining, projectFilter: state.projectFilter, hostFilter: state.hostFilter,
            harnessFilter: state.harnessFilter,
            selectedSessionID: state.selectedSessionID, favorites: state.favorites
        )
        let changed = commitBoardState(next)
        return SessionStateUpdate(state: state, boardChanged: changed)
    }

    /// Marks an unseen `error` or `finished` Session as read and returns dirty watermarks for async persistence.
    /// `waiting_input` sessions remain in the `Attention Queue` until the monitor resolves the blocker.
    @discardableResult
    public mutating func acknowledge(sessionID: String) -> SessionStateUpdate {
        guard let index = state.sessions.firstIndex(where: { $0.id == sessionID }),
              state.sessions[index].hasUnseenError || state.sessions[index].hasUnseenFinished else {
            return SessionStateUpdate(state: state, boardChanged: false)
        }
        var nextSessions = state.sessions
        let dirtyWatermarks = recordAcknowledgement(at: index, in: &nextSessions)
        let nextState = Self.buildBoardState(
            sessions: nextSessions,
            projectFilter: state.projectFilter,
            hostFilter: state.hostFilter,
            harnessFilter: state.harnessFilter,
            selectedSessionID: state.selectedSessionID,
            favorites: state.favorites
        )
        state = nextState.stamped(
            revision: SessionBoardRevision.next(),
            sessionsRevision: SessionBoardRevision.next()
        )
        return SessionStateUpdate(
            state: state,
            boardChanged: true,
            transitionedSessions: [],
            dirtyWatermarks: dirtyWatermarks
        )
    }

    private mutating func recordAcknowledgement(at index: Int, in sessions: inout [DeckSession]) -> [String: SessionStateWatermark]? {
        let session = sessions[index]
        let id = session.id
        var recordIndex = RecordLookupIndex(records: records)
        let candidateKeys = Self.candidateRecordKeys(in: records, index: recordIndex, for: session)
        let preservedRecord = candidateKeys.compactMap { records[$0] }
            .first(where: { $0.acknowledgement?.state == .finished })
            ?? candidateKeys.first.flatMap { records[$0] }
        let watermark = sessions[index].acknowledge(preserving: preservedRecord)
        if sessions[index].isRetainedReminder { sessions.remove(at: index) }
        let fallbackKey: String = {
            if session.isOwnerProxy {
                return session.host.environmentScopedOwnerKey ?? id
            }
            return session.rootInstanceId ?? session.host.environmentScopedOwnerKey ?? id
        }()
        let writeKey = canonicalRecordWriteKey(
            preferred: watermark.canonicalT3RecordKey ?? session.host.ownerThreadGroupKey ?? id,
            fallback: fallbackKey,
            host: session.host,
            watermark: watermark
        )
        return mergeAndPruneWatermarks(
            [writeKey: watermark],
            activeSessions: sessions,
            absorbedLegacyKeys: [writeKey: candidateKeys + [id]],
            recordIndex: &recordIndex
        )
    }

    /// Selects a Session by ID, clearing only active filters that would hide it,
    /// and optionally acknowledging unseen `error`/`finished` state in the same atomic update.
    @discardableResult
    public mutating func select(sessionID: String, acknowledge: Bool = true) -> SessionStateUpdate {
        guard let index = state.sessions.firstIndex(where: { $0.id == sessionID }) else {
            return SessionStateUpdate(state: state, boardChanged: false)
        }

        var nextSessions = state.sessions
        var nextProjectFilter = state.projectFilter
        var nextHostFilter = state.hostFilter
        var nextHarnessFilter = state.harnessFilter

        let match = nextSessions[index]
        if !Self.matchesFilters(
            match,
            projectFilter: nextProjectFilter,
            hostFilter: nextHostFilter,
            harnessFilter: nextHarnessFilter
        ) {
            if let pf = nextProjectFilter, pf != match.project.id {
                nextProjectFilter = nil
            }
            if let hf = nextHostFilter, hf != match.host.kind {
                nextHostFilter = nil
            }
            if let har = nextHarnessFilter, har != match.harness {
                nextHarnessFilter = nil
            }
        }

        var dirtyWatermarks: [String: SessionStateWatermark]?
        var didAcknowledge = false
        if acknowledge && (nextSessions[index].hasUnseenError || nextSessions[index].hasUnseenFinished) {
            didAcknowledge = true
            dirtyWatermarks = recordAcknowledgement(at: index, in: &nextSessions)
        }

        let nextState = Self.buildBoardState(
            sessions: nextSessions,
            projectFilter: nextProjectFilter,
            hostFilter: nextHostFilter,
            harnessFilter: nextHarnessFilter,
            selectedSessionID: sessionID,
            favorites: state.favorites,
            sessionsRevision: didAcknowledge ? 0 : state.sessionsRevision
        )
        let changed = commitBoardState(nextState, sessionsUnchanged: !didAcknowledge)
        return SessionStateUpdate(
            state: state,
            boardChanged: changed,
            transitionedSessions: [],
            dirtyWatermarks: dirtyWatermarks
        )
    }

    /// Selects a currently visible Session by index without clearing filters or auto-acknowledging.
    @discardableResult
    public mutating func selectVisible(at index: Int, acknowledge: Bool = false) -> SessionStateUpdate {
        guard state.visibleSessions.indices.contains(index) else {
            return SessionStateUpdate(state: state, boardChanged: false)
        }
        return select(sessionID: state.visibleSessions[index].id, acknowledge: acknowledge)
    }

    @discardableResult
    public mutating func setProjectFilter(_ projectID: UUID?) -> SessionStateUpdate {
        applyFilterChange(
            projectFilter: projectID,
            hostFilter: state.hostFilter,
            harnessFilter: state.harnessFilter
        )
    }

    @discardableResult
    public mutating func setHostFilter(_ hostKind: DeckHostKind?) -> SessionStateUpdate {
        applyFilterChange(
            projectFilter: state.projectFilter,
            hostFilter: hostKind,
            harnessFilter: state.harnessFilter
        )
    }

    @discardableResult
    public mutating func setHarnessFilter(_ harness: DeckHarness?) -> SessionStateUpdate {
        applyFilterChange(
            projectFilter: state.projectFilter,
            hostFilter: state.hostFilter,
            harnessFilter: harness
        )
    }

    /// Explicitly re-sorts the sidebar board by favorites, non-stale, canonical state priority, and recency.
    @discardableResult
    public mutating func prioritize(favorites: Set<String>? = nil) -> SessionStateUpdate {
        let activeFavorites = favorites ?? state.favorites
        var sorted = state.sessions
        let favoritedIDs = Self.favoritedSessionIDs(in: sorted, favorites: activeFavorites)
        sorted.sort { Self.earlier($0, $1, favoritedIDs: favoritedIDs) }
        let nextState = Self.buildBoardState(
            sessions: sorted,
            projectFilter: state.projectFilter,
            hostFilter: state.hostFilter,
            harnessFilter: state.harnessFilter,
            selectedSessionID: state.selectedSessionID,
            favorites: activeFavorites
        )
        let changed = commitBoardState(nextState)
        return SessionStateUpdate(state: state, boardChanged: changed)
    }

    private mutating func commitBoardState(
        _ candidate: SessionBoardState,
        sessionsUnchanged: Bool = false
    ) -> Bool {
        guard candidate != state else { return false }
        let nextSessionsRev: UInt64
        if sessionsUnchanged {
            nextSessionsRev = state.sessionsRevision != 0 ? state.sessionsRevision : SessionBoardRevision.next()
        } else if state.sessionsRevision != 0 && candidate.sessions == state.sessions {
            nextSessionsRev = state.sessionsRevision
        } else {
            nextSessionsRev = SessionBoardRevision.next()
        }
        state = candidate.stamped(
            revision: SessionBoardRevision.next(),
            sessionsRevision: nextSessionsRev
        )
        return true
    }

    // MARK: - Single-Pass Pipeline Internals

    fileprivate struct ResolvedAggregateEntry {
        var aggregate: MonitorSessionAggregate
        let host: DeckHost
        let hostVisitedAt: Date?
        let hasPersistentHost: Bool
        let externalLink: String?
        let isSubagent: Bool
        let workspaceOverride: String?
        var rawOwnerSessionID: String? = nil
        var delegatedQuestionSources: [String] = []
        var isOwnerProxy: Bool = false
        var associatedSessionIDs: Set<String> = []
    }

    private struct PreviousSessionLookup {
        let sessions: [DeckSession]
        let byID: [String: Int]
        let directByRootID: [String: Int]

        init(sessions: [DeckSession]) {
            self.sessions = sessions
            var byID: [String: Int] = [:]
            var directByRootID: [String: Int] = [:]
            byID.reserveCapacity(sessions.count)
            directByRootID.reserveCapacity(sessions.count)
            for index in sessions.indices {
                let session = sessions[index]
                guard !session.isRetainedReminder else { continue }
                byID[session.id] = index
                if !session.isOwnerProxy, let root = session.rootInstanceId?.nonEmptyTrimmed {
                    directByRootID[root] = index
                }
            }
            self.byID = byID
            self.directByRootID = directByRootID
        }

        func directSession(forID id: String, rootInstanceID: String?, host: DeckHost) -> DeckSession? {
            if let idx = byID[id] {
                let candidate = sessions[idx]
                if !candidate.isOwnerProxy,
                   (rootInstanceID != nil && candidate.rootInstanceId == rootInstanceID)
                    || candidate.host.hasCompatibleT3Environment(with: host) {
                    return candidate
                }
            }
            if let root = rootInstanceID?.nonEmptyTrimmed, let idx = directByRootID[root] {
                return sessions[idx]
            }
            return nil
        }

        func directSession(forRootID rootID: String, host: DeckHost) -> DeckSession? {
            if let idx = directByRootID[rootID] {
                return sessions[idx]
            }
            if let idx = byID[rootID] {
                let candidate = sessions[idx]
                if !candidate.isOwnerProxy, candidate.host.hasCompatibleT3Environment(with: host) {
                    return candidate
                }
            }
            return nil
        }
    }

    package struct RecoveredTurn: Sendable {
        let id: String
        let harness: DeckHarness
        let host: DeckHost
        let persistent: Bool
        package let result: SessionStateWatermark
        let hostUpdate: HostResultUpdate?

        package init(sessionID: String, harness: DeckHarness, host: DeckHost,
                     hasPersistentHost: Bool, result: SessionStateWatermark, hostUpdate: HostResultUpdate? = nil) {
            self.hostUpdate = hostUpdate
            id = sessionID
            self.harness = harness
            self.host = host
            persistent = hasPersistentHost
            var event = result
            event.resultHost = .init(host)
            event.owner = .init(harness: harness, groupId: nil, isFork: event.forkedFrom != nil)
            self.result = event
        }

        func matches(
            sessionID: String,
            rootInstanceID: String?,
            isOwnerProxy: Bool,
            host: DeckHost
        ) -> Bool {
            guard !isOwnerProxy,
                  host.hasCompatibleT3Environment(with: self.host) else {
                return false
            }
            if let expectedRoot = result.rootInstanceId?.nonEmptyTrimmed {
                return rootInstanceID?.nonEmptyTrimmed == expectedRoot
            }
            return sessionID == id
        }

        package func matchesRecoveredSession(_ session: DeckSession) -> Bool {
            guard matches(
                sessionID: session.id,
                rootInstanceID: session.rootInstanceId,
                isOwnerProxy: session.isOwnerProxy,
                host: session.host
            ), let confirmed = session.confirmedResult else {
                return false
            }
            return confirmed == result || confirmed.matchesAcknowledgement(result)
        }

        func resolvedResult(for currentHost: DeckHost) -> SessionStateWatermark {
            guard result.resultHost == nil,
                  result.hostThreadId == nil,
                  case .t3(let identity) = currentHost,
                  let threadId = identity.threadId,
                  identity.hasResolvedOwnerThread else {
                return result
            }
            var enriched = SessionStateWatermark(
                state: result.state,
                stateSince: result.stateSince,
                turnGeneration: result.turnGeneration,
                rootInstanceId: result.rootInstanceId,
                hostThreadId: threadId,
                forkedFrom: result.forkedFrom,
                reason: result.cancellationReason
            )
            enriched.resultHost = .init(currentHost)
            enriched.owner = result.owner
            return enriched
        }
    }

    package mutating func recoverTurn(_ turn: RecoveredTurn, now: Date) -> SessionStateUpdate? {
        guard let snapshot = lastSnapshot, let occurred = RFC3339DateParser.parse(turn.result.stateSince),
              occurred <= now else { return nil }
        var hosts = lastHosts
        if let update = turn.hostUpdate { hosts.resultUpdates[turn.result] = update }
        return runIngestionPipeline(
            snapshot: snapshot, hosts: hosts, projects: configuredProjects, favorites: state.favorites,
            projectFilter: state.projectFilter, hostFilter: state.hostFilter,
            harnessFilter: state.harnessFilter, selectedSessionID: state.selectedSessionID, autoSort: true,
            now: now, recovered: turn
        )
    }

    private mutating func runIngestionPipeline(
        snapshot: MonitorSnapshot,
        hosts: ResolvedSnapshotHosts,
        projects: [DeckProject],
        favorites: Set<String>,
        projectFilter: UUID?,
        hostFilter: DeckHostKind?,
        harnessFilter: DeckHarness?,
        selectedSessionID: String?,
        autoSort: Bool,
        now: Date,
        recovered: RecoveredTurn? = nil
    ) -> SessionStateUpdate {
        // An independent reminder cannot establish live continuity for a stale scan,
        // even if the root ID and generation happen to be the same.
        let previousLookup = PreviousSessionLookup(sessions: state.sessions)
        var recordIndex = RecordLookupIndex(records: records)

        let owners = resolveOwners(snapshot: snapshot, hosts: hosts, previousLookup: previousLookup,
                                   recordIndex: recordIndex, recovered: recovered)
        var projection = projectSessions(owners.entries, hosts: hosts, previousLookup: previousLookup,
                                         recordIndex: recordIndex, projectIndex: DeckProjectIndex(projects),
                                         recovered: recovered)

        // Compare with the previous result before committing this snapshot's notification baseline.
        let transitions = detectTransitions(in: projection.sessions, recordIndex: recordIndex)
        let observedChanges = recordResults(projection, subagentIDs: owners.subagentIDs, recordIndex: &recordIndex)
        let hostChanges = reconcileHostUpdates(hosts, projection: &projection, now: now, recordIndex: &recordIndex)
        let dirtyWatermarks = mergeAndPruneWatermarks(
            projection.acknowledgements,
            activeSessions: projection.sessions,
            absorbedLegacyKeys: projection.absorbedLegacyKeys,
            recordIndex: &recordIndex
        )
        appendIndependentReminders(to: &projection, now: now)
        hostReadStates = projection.hostReads

        // Build the queue, filtered board, selection and counts from the same list.
        let ordered = orderedSessions(&projection, autoSort: autoSort, favorites: favorites)
        let effectiveSelectedID: String? = {
            guard let selectedSessionID else { return nil }
            if ordered.contains(where: { $0.id == selectedSessionID }) {
                return selectedSessionID
            }
            guard let previousSelected = state.sessions.first(where: { $0.id == selectedSessionID }),
                  !previousSelected.isOwnerProxy,
                  let previousRoot = previousSelected.rootInstanceId?.nonEmptyTrimmed,
                  let remapped = ordered.first(where: {
                      !$0.isOwnerProxy
                          && $0.rootInstanceId == previousRoot
                          && $0.host.hasCompatibleT3Environment(with: previousSelected.host)
                  }) else {
                return selectedSessionID
            }
            return remapped.id
        }()
        let nextState = Self.buildBoardState(
            sessions: ordered,
            projectFilter: projectFilter,
            hostFilter: hostFilter,
            harnessFilter: harnessFilter,
            selectedSessionID: effectiveSelectedID,
            favorites: favorites
        )
        let changed = commitBoardState(nextState)
        var update = SessionStateUpdate(
            state: state,
            boardChanged: changed,
            transitionedSessions: transitions,
            dirtyWatermarks: dirtyWatermarks
        )
        update.resultsChanged = observedChanges || hostChanges
        return update
    }

    private struct DelegateBinding: Sendable {
        let instanceID: String
        let harness: DeckHarness
        let forkedFrom: String?
        let process: MonitorProcessFingerprint?
        let host: DeckHost

        func matches(_ root: MonitorInstanceState) -> Bool {
            instanceID == root.instanceId && harness == root.harness && forkedFrom == root.forkedFrom
                && (process == nil || root.process == nil || process == root.process)
        }
    }

    /// Provider rows and entire snapshots can disappear independently. Keep only
    /// verified delegate bindings, and yield to a new instance or explicit Host lineage.
    private mutating func preservingDelegates(
        in hosts: ResolvedSnapshotHosts, snapshot: MonitorSnapshot
    ) -> ResolvedSnapshotHosts {
        guard !delegates.isEmpty || hosts.hostsBySessionID.values.contains(where: {
            $0.lineageMetadata?.isSubagent == true
        }) else { return hosts }
        var resolved = hosts
        for row in snapshot.sessions where !row.archived {
            guard let root = row.rootInstance else { continue }
            let id = row.sessionId
            if let host = hosts.hostsBySessionID[id], let lineage = host.lineageMetadata {
                delegates[id] = lineage.isSubagent ? DelegateBinding(
                    instanceID: root.instanceId, harness: root.harness, forkedFrom: root.forkedFrom,
                    process: root.process, host: host
                ) : nil
            } else if let binding = delegates[id] {
                if binding.matches(root) {
                    resolved.hostsBySessionID[id] = binding.host
                } else {
                    delegates[id] = nil
                }
            }
        }
        if delegates.count > Self.watermarkRetentionLimit {
            let listed = Set(snapshot.sessions.map(\.sessionId))
            delegates = delegates.filter { listed.contains($0.key) }
        }
        return resolved
    }

    private static func deduplicatedSessions(in snapshot: MonitorSnapshot) -> [MonitorSessionAggregate] {
        var deduped: [MonitorSessionAggregate] = []
        deduped.reserveCapacity(snapshot.sessions.count)
        var dedupIndexByID: [String: Int] = [:]
        dedupIndexByID.reserveCapacity(snapshot.sessions.count)
        for rawAggregate in snapshot.sessions where !rawAggregate.archived {
            let aggregate = rawAggregate.resolvingNativeRoot
            let id = aggregate.sessionId
            if let existingIndex = dedupIndexByID[id] {
                if deduped[existingIndex].aggregatedState == .stale && aggregate.aggregatedState != .stale {
                    deduped[existingIndex] = aggregate
                }
            } else {
                dedupIndexByID[id] = deduped.count
                deduped.append(aggregate)
            }
        }
        return deduped
    }

    private func resolveOwners(
        snapshot: MonitorSnapshot, hosts: ResolvedSnapshotHosts, previousLookup: PreviousSessionLookup,
        recordIndex: RecordLookupIndex, recovered: RecoveredTurn?
    ) -> (entries: [ResolvedAggregateEntry], subagentIDs: Set<String>) {
        let deduped = Self.deduplicatedSessions(in: snapshot)
        let persistent = hosts.persistentHostSessionIDs
        // Enforce ADR-0007 top-level / fork Session boundary.
        // - Fold subagents & rotated provider sessions sharing one visible Host owner thread.
        // - Suppress orphan native subagents and unowned/archived Host subagents.
        enum ProjectionSlot {
            case standalone(ResolvedAggregateEntry)
            case ownerGroup(OwnerThreadKey)
        }

        var slots: [ProjectionSlot] = []
        slots.reserveCapacity(deduped.count)
        var ownerGroups: [OwnerThreadKey: [ResolvedAggregateEntry]] = [:]
        var subagentIDs = Set<String>()

        // A scan may contain only the previous provider. Compare its root event with
        // the latest observation for this exact environment, thread and fork.
        var latestByThread: [T3ThreadIdentity: SessionStateWatermark] = [:]
        func remember(_ event: SessionStateWatermark?) {
            guard let event, let thread = event.resultThread, event.errorWatermarks == nil else { return }
            if let prior = latestByThread[thread],
               DeckSession.compareTimestampsDescending(event.stateSince, prior.stateSince) != .orderedAscending { return }
            latestByThread[thread] = event
        }
        if hosts.hostsBySessionID.values.contains(where: { $0.kind == .t3 }) {
            for record in records.values { remember(record.latestResult) }
            for session in state.sessions where !session.isOwnerProxy && !session.isRetainedReminder && session.rootInstanceId != nil {
                remember(session.latestTurnEvidence)
            }
        }
        for aggregate in deduped {
            let id = aggregate.sessionId
            let hostPolicy = harnessCatalog[aggregate.harness]?.processHostPolicy
                ?? aggregate.harness.hostMetadata.processHostPolicy
            let fallbackHostKind = hostPolicy.fallbackHostKind(for: aggregate)
            let host = hosts.hostsBySessionID[id] ?? .statusOnly(kind: fallbackHostKind)
            let hasPersistentHost = aggregate.hasPersistentHost(in: persistent)
            let isSubagent = (host.lineageMetadata?.isSubagent == true) || aggregate.isOrphanSubagent
            // A first scan may have listed a child before the host or native parent
            // was known. It must not return as an independent reminder later.
            if isSubagent { subagentIDs.insert(id) }
            for child in aggregate.instances where child.parentInstanceId != nil && child.instanceId != aggregate.rootInstanceId {
                subagentIDs.insert(child.instanceId)
            }
            if !isSubagent, !latestByThread.isEmpty,
               let event = aggregate.turnEvidence(after: nil, host: host),
               event.result(for: aggregate.aggregatedState) != nil,
               let thread = event.resultThread, let latest = latestByThread[thread],
               latest.rootInstanceId != event.rootInstanceId,
               DeckSession.compareTimestampsDescending(event.stateSince, latest.stateSince) == .orderedDescending {
                continue
            }
            var entry = ResolvedAggregateEntry(
                aggregate: aggregate,
                host: host,
                // Legacy resolvers only supply a timestamp. Scoped observations are reconciled
                // against the projected result below, after owner folding.
                hostVisitedAt: hosts.completionEvidenceBySessionID[id] == nil ? hosts.lastVisitedAtBySessionID[id] : nil,
                hasPersistentHost: hasPersistentHost,
                externalLink: hosts.externalLinksBySessionID[id],
                isSubagent: isSubagent,
                workspaceOverride: nil,
                rawOwnerSessionID: id
            )

            if !isSubagent, !aggregate.isAlive, !hasPersistentHost {
                // An ended terminal can deliver its first explicit result in the
                // same scan that removes it. An exit by itself proves nothing.
                if aggregate.turnEvidence(after: nil, host: host)?.result(for: aggregate.aggregatedState) != nil {
                    if let ownerKey = host.ownerThreadGroupKey {
                        entry.aggregate.rootInstanceId = entry.aggregate.rootInstanceId ?? entry.aggregate.sessionId
                        entry.aggregate.sessionId = ownerKey
                    }
                    slots.append(.standalone(entry))
                }
            } else if let ownerKey = host.ownerThreadGroupKey {
                let groupKey = OwnerThreadKey(ownerKey: ownerKey, environmentId: host.t3EnvironmentId)
                if ownerGroups[groupKey] == nil {
                    slots.append(.ownerGroup(groupKey))
                }
                ownerGroups[groupKey, default: []].append(entry)
            } else if !isSubagent {
                slots.append(.standalone(entry))
            }
        }

        var resolvedEntries: [ResolvedAggregateEntry] = []
        resolvedEntries.reserveCapacity(slots.count)
        for slot in slots {
            switch slot {
            case .standalone(let entry):
                resolvedEntries.append(entry)
            case .ownerGroup(let groupKey):
                let ownerKey = groupKey.ownerKey
                if let entries = ownerGroups[groupKey] {
                    var seededOwnerKeys = hosts.associatedSessionIDsByOwnerKey[ownerKey] ?? []
                    if let remembered = ownerKnownKeys[groupKey] {
                        seededOwnerKeys.formUnion(remembered)
                    }
                    if let folded = Self.foldOwnerGroup(ownerKey: ownerKey, entries: entries, records: records,
                                                        recordIndex: recordIndex,
                                                        questions: hosts.pendingQuestionsBySessionID,
                                                        seededOwnerKeys: seededOwnerKeys,
                                                        previousByRoot: { rootID, host in
                           previousLookup.directSession(forRootID: rootID, host: host)
                       },
                                                        previousForOwner: { rootID, host in
                           previousLookup.directSession(forID: ownerKey, rootInstanceID: rootID, host: host)
                       }) {
                        resolvedEntries.append(folded)
                    }
                }
            }
        }

        // A full scan can drop a writer without ever reporting a stale instance.
        // Reconcile the missing owner's verified result with zero live instances,
        // unless the same root is already present or a rotated direct owner occupies the thread.
        if let recovered,
           !resolvedEntries.contains(where: {
               recovered.matches(
                   sessionID: $0.aggregate.sessionId,
                   rootInstanceID: $0.aggregate.rootInstanceId,
                   isOwnerProxy: $0.isOwnerProxy,
                   host: $0.host
               )
           }),
           !resolvedEntries.contains(where: {
               !$0.isOwnerProxy
                   && recovered.host.ownerThreadGroupKey != nil
                   && $0.host.ownerThreadGroupKey == recovered.host.ownerThreadGroupKey
                   && $0.host.hasCompatibleT3Environment(with: recovered.host)
           }) {
            let missing = MonitorSessionAggregate(
                sessionId: recovered.id, harness: recovered.harness, rootInstanceId: recovered.result.rootInstanceId,
                aggregatedState: .stale, updatedAt: recovered.result.stateSince, instances: []
            )
            resolvedEntries.append(ResolvedAggregateEntry(
                aggregate: missing, host: recovered.host, hostVisitedAt: nil, hasPersistentHost: recovered.persistent,
                externalLink: recovered.host.deepLink, isSubagent: false, workspaceOverride: nil
            ))
        }
        return (resolvedEntries, subagentIDs)
    }

    private struct SessionProjection {
        var sessions: [DeckSession] = []
        var indexByID: [String: Int] = [:]
        var offBoardResults: [DeckSession] = []
        var acknowledgements: [String: SessionStateWatermark] = [:]
        var absorbedLegacyKeys: [String: [String]] = [:]
        var hostReads: [String: HostCompletionReadState] = [:]
    }

    /// Per-pass secondary index over `records` so `candidateRecordKeys` and alias propagation
    /// run in O(1) amortized time instead of scanning up to 2,048 records per session per stage.
    private struct RecordLookupIndex {
        private(set) var canonicalKeysByRootInstanceID: [String: [String]] = [:]
        private(set) var keysByT3ThreadID: [String: [String]] = [:]

        init(records: [String: SessionReadRecord]) {
            guard !records.isEmpty else { return }
            for (key, record) in records {
                index(key: key, record: record)
            }
        }

        mutating func index(key: String, record: SessionReadRecord) {
            let isT3Key = T3ThreadIdentity.isT3RecordKey(key)
            for watermark in record.storedWatermarks {
                if isT3Key, let root = watermark.rootInstanceId?.nonEmptyTrimmed {
                    appendUnique(key, to: &canonicalKeysByRootInstanceID[root, default: []])
                }
                if let thread = watermark.hostThreadId?.nonEmptyTrimmed {
                    appendUnique(key, to: &keysByT3ThreadID[thread, default: []])
                }
            }
        }

        private func appendUnique(_ key: String, to bucket: inout [String]) {
            if !bucket.contains(key) {
                bucket.append(key)
            }
        }
    }

    private static func appendSortedMatchingKeys(
        _ candidateKeys: [String],
        in records: [String: SessionReadRecord],
        into keys: inout [String],
        seen: inout Set<String>,
        where predicate: (SessionReadRecord) -> Bool
    ) {
        let matching = candidateKeys.compactMap { key -> (String, String)? in
            guard !seen.contains(key), let record = records[key], predicate(record) else { return nil }
            return (key, record.stateSince)
        }.sorted { lhs, rhs in
            let order = DeckSession.compareTimestampsDescending(lhs.1, rhs.1)
            return order == .orderedSame ? lhs.0 < rhs.0 : order == .orderedAscending
        }
        for (key, _) in matching where seen.insert(key).inserted {
            keys.append(key)
        }
    }

    private static func candidateRecordKeys(
        in records: [String: SessionReadRecord],
        index: RecordLookupIndex,
        for session: DeckSession
    ) -> [String] {
        candidateRecordKeys(
            in: records,
            index: index,
            sessionID: session.id,
            host: session.host,
            rootInstanceID: session.rootInstanceId,
            nativeSessionID: session.nativeSessionId,
            isOwnerProxy: session.isOwnerProxy
        )
    }

    /// Resolves all authorized `records` keys for a visible Session in priority order:
    /// 1. Exact `sessionID` (filtered for T3 environment/thread compatibility)
    /// 2. Canonical T3 owner key (`t3:<threadId>`)
    /// 3. For direct owners (`!isOwnerProxy`): `rootInstanceID`, bare `nativeSessionID`, and
    ///    T3-disabled degradation fallback (`t3:*` matching `rootInstanceID`)
    /// 4. For temporary proxies (`isOwnerProxy`): owning T3 thread records (never subagent keys!).
    private static func candidateRecordKeys(
        in records: [String: SessionReadRecord],
        index: RecordLookupIndex,
        sessionID: String,
        host: DeckHost,
        rootInstanceID: String?,
        nativeSessionID: String?,
        isOwnerProxy: Bool
    ) -> [String] {
        guard !records.isEmpty else { return [] }
        var keys: [String] = []
        var seen = Set<String>()

        func appendIfPresent(_ key: String?) {
            guard let key = key?.nonEmptyTrimmed, seen.insert(key).inserted,
                  let record = records[key], record.matchesHost(host) else { return }
            keys.append(key)
        }

        appendIfPresent(sessionID)
        let ownerKey = host.ownerThreadGroupKey
        appendIfPresent(ownerKey)
        appendIfPresent(host.environmentScopedOwnerKey)

        if !isOwnerProxy {
            appendIfPresent(rootInstanceID)
            appendIfPresent(nativeSessionID)
            // T3 disabled / host index gap degradation: inherit canonical/env-scoped `t3` record by rootInstanceId.
            if ownerKey == nil,
               let rootID = rootInstanceID?.nonEmptyTrimmed,
               let indexed = index.canonicalKeysByRootInstanceID[rootID] {
                appendSortedMatchingKeys(indexed, in: records, into: &keys, seen: &seen) { record in
                    record.matchesRootInstance(rootID) && record.matchesHost(host)
                }
            } else if case .t3(let identity) = host,
                      let threadId = identity.threadId,
                      let indexed = index.keysByT3ThreadID[threadId] {
                appendSortedMatchingKeys(indexed, in: records, into: &keys, seen: &seen) { record in
                    record.matchesT3Thread(identity) && record.matchesHost(host)
                }
            }
        } else if case .t3(let identity) = host,
                  let threadId = identity.threadId,
                  let indexed = index.keysByT3ThreadID[threadId] {
            // Temporary proxy: inherit owning T3 thread records (e.g. legacy native or env-scoped key)
            // without ever matching a subagent's own rootInstanceId/nativeSessionId.
            appendSortedMatchingKeys(indexed, in: records, into: &keys, seen: &seen) { record in
                record.matchesT3Thread(identity) && record.matchesHost(host)
            }
        }

        return keys
    }

    private mutating func projectSessions(
        _ resolvedEntries: [ResolvedAggregateEntry], hosts: ResolvedSnapshotHosts, previousLookup: PreviousSessionLookup,
        recordIndex: RecordLookupIndex, projectIndex: DeckProjectIndex, recovered: RecoveredTurn?
    ) -> SessionProjection {
        var board = SessionProjection()
        board.sessions.reserveCapacity(resolvedEntries.count)
        board.indexByID.reserveCapacity(resolvedEntries.count)

        for var entry in resolvedEntries {
            var id = entry.aggregate.sessionId
            var existingIndex = entry.aggregate.instances.isEmpty ? nil : board.indexByID[id]
            if let existing = existingIndex {
                if !board.sessions[existing].host.hasCompatibleT3Environment(with: entry.host) {
                    let fallbackID: String? = {
                        if !entry.isOwnerProxy, let rawOwner = entry.rawOwnerSessionID, rawOwner != id {
                            return rawOwner
                        }
                        if let scoped = entry.host.environmentScopedOwnerKey, scoped != id {
                            return scoped
                        }
                        return entry.aggregate.rootInstanceId.flatMap { $0 != id ? $0 : nil }
                    }()
                    if let fallbackID {
                        id = fallbackID
                        entry.aggregate.sessionId = fallbackID
                        existingIndex = board.indexByID[id]
                    }
                }
            }
            let aggregate = entry.aggregate
            if let existingIndex, !(board.sessions[existingIndex].isStale && aggregate.aggregatedState != .stale) {
                continue
            }
            let candidateKeys = Self.candidateRecordKeys(
                in: records,
                index: recordIndex,
                sessionID: id,
                host: entry.host,
                rootInstanceID: aggregate.rootInstanceId,
                nativeSessionID: aggregate.nativeSessionID,
                isOwnerProxy: entry.isOwnerProxy
            )
            var candidateRecords = candidateKeys.compactMap { records[$0] }
            if let rootID = aggregate.rootInstanceId,
               let rootMatchIdx = candidateRecords.firstIndex(where: { $0.matchesRootInstance(rootID) }),
               rootMatchIdx != 0 {
                let primary = candidateRecords.remove(at: rootMatchIdx)
                candidateRecords.insert(primary, at: 0)
            }
            let previousDirect = entry.isOwnerProxy
                ? nil
                : previousLookup.directSession(forID: id, rootInstanceID: aggregate.rootInstanceId, host: entry.host)
            let directOwnerKey = OwnerThreadKey(
                ownerKey: entry.host.ownerThreadGroupKey ?? id,
                environmentId: entry.host.t3EnvironmentId
            )
            let isPreviouslySuperseded: Bool = {
                guard !entry.isOwnerProxy,
                      let root = aggregate.rootInstanceId?.nonEmptyTrimmed else { return false }
                return supersededRootIDs[directOwnerKey]?.contains(root) == true
            }()
            if !entry.isOwnerProxy,
               previousDirect == nil,
               isPreviouslySuperseded,
               aggregate.aggregatedState == .stale || !aggregate.isAlive {
                continue
            }
            let (projectedSession, reconciledWatermark, keptPrevious) = Self.projectAndReconcile(
                entry: entry,
                previous: previousDirect,
                projectIndex: projectIndex,
                candidateRecords: candidateRecords,
                disconnected: monitorDisconnected,
                isPreviouslySuperseded: isPreviouslySuperseded,
                recoveredResult: recovered.flatMap {
                    $0.matches(
                        sessionID: id,
                        rootInstanceID: aggregate.rootInstanceId,
                        isOwnerProxy: entry.isOwnerProxy,
                        host: entry.host
                    ) ? $0.resolvedResult(for: entry.host) : nil
                }
            )
            if !entry.isOwnerProxy,
               !keptPrevious,
               let currRoot = projectedSession.rootInstanceId?.nonEmptyTrimmed {
                let priorRoot = previousDirect?.rootInstanceId?.nonEmptyTrimmed
                    ?? lastDirectRootByOwner[directOwnerKey]
                if let priorRoot, priorRoot != currRoot {
                    supersededRootIDs[directOwnerKey, default: []].insert(priorRoot)
                }
                supersededRootIDs[directOwnerKey]?.remove(currRoot)
                lastDirectRootByOwner[directOwnerKey] = currRoot
            }
            // The file omits a redundant copy of an acknowledged result. Restore it
            // for this owner before tracking compaction or retiring it for a new task.
            if !keptPrevious {
                for key in candidateKeys {
                    if let record = records[key], record.result == nil, let read = record.latestResult,
                       read.errorWatermarks == nil, aggregate.owns(read, on: entry.host, isOwnerProxy: entry.isOwnerProxy) {
                        records[key]?.result = SavedSessionResult(projectedSession, watermark: read, previous: nil)
                    }
                }
            }
            // Keep the monitored root and its host questions during an older result replay.
            // Workers have independent clocks and must keep their own priority.
            var session = projectedSession
            if keptPrevious {
                session.associatedSessionIDs.formUnion(entry.associatedSessionIDs)
            } else {
                session.isOwnerProxy = entry.isOwnerProxy
                session.associatedSessionIDs = entry.associatedSessionIDs
                session.ownerQuestionSourceID = entry.isOwnerProxy ? nil : entry.rawOwnerSessionID
            }
            session.delegatedQuestionSources = entry.delegatedQuestionSources
            if !entry.isOwnerProxy,
               case .t3(let identity) = session.host,
               let threadId = identity.threadId,
               identity.hasResolvedOwnerThread {
                let key = OwnerThreadKey(threadId: threadId, environmentId: identity.environmentId)
                var known = ownerKnownKeys[key] ?? []
                if let rawOwner = entry.rawOwnerSessionID?.nonEmptyTrimmed { known.insert(rawOwner) }
                if let root = session.rootInstanceId?.nonEmptyTrimmed { known.insert(root) }
                if let native = session.nativeSessionId.nonEmptyTrimmed { known.insert(native) }
                ownerKnownKeys[key] = known
            }
            let candidateSavedResults = candidateKeys.compactMap { records[$0]?.result }
            let matchingSavedResult: SavedSessionResult? = {
                if let event = session.confirmedResult,
                   let exact = candidateSavedResults.first(where: { $0.watermark == event || $0.hasObserved(event) }) {
                    return exact
                }
                return candidateSavedResults.first
            }()
            let update = hosts.update(for: session.confirmedResult, saved: matchingSavedResult)
            if let event = session.confirmedResult,
               candidateKeys.contains(where: { records[$0]?.isEarlierTurn(event) == true }) || update?.isSuperseded == true {
                // The first snapshot may already show an obsolete result. Remember it for cold replays.
                if update?.isSuperseded == true && matchingSavedResult?.watermark != event {
                    board.offBoardResults.append(projectedSession)
                }
                guard session.isAlive || (entry.hasPersistentHost && !session.instances.isEmpty) else { continue }
                session.isEarlierTurnReplay = true
                session.latestTurnEvidence = nil
                session.projectedError = nil
                session.hasUnseenFinished = false
                session.hasUnseenError = false
            } else if case .removed = update {
                session.hasUnseenFinished = false
                session.hasUnseenError = false
            } else if let event = session.confirmedResult,
                      candidateKeys.contains(where: {
                          guard let saved = records[$0]?.result, saved.retired == true else { return false }
                          return saved.hasObserved(event)
                      }) {
                session.hasUnseenFinished = false
                session.hasUnseenError = false
            } else if let reconciledWatermark {
                board.acknowledgements[id] = reconciledWatermark
                board.absorbedLegacyKeys[id, default: []].append(contentsOf: candidateKeys)
            }
            if entry.aggregate.instances.isEmpty || (!entry.aggregate.isAlive && !entry.hasPersistentHost) {
                // Apply the same retention rules to terminal events and read-only
                // lookups of missing owners, including concurrent replies.
                board.offBoardResults.append(projectedSession)
                continue
            }
            session.monitorDisconnected = monitorDisconnected
            let existingHostRead = hostReadStates[id] ?? candidateKeys.compactMap { hostReadStates[$0] }.first
            // Binding a late T3 run is useful even for already handled results.
            // Only an outstanding completion can produce a new read marker.
            if session.host == entry.host, let result = session.confirmedResult, result.state != .idle,
               let evidence = hosts.evidence(for: result, sessionID: session.ownerQuestionSourceID ?? id, fallbackSessionID: id) {
                var observation = existingHostRead ?? .init()
                if observation.confirmsRead(of: result, nativeID: session.nativeSessionId,
                                            host: session.host, evidence: evidence, saved: matchingSavedResult),
                   session.hasUnseenFinished {
                    session.hasUnseenFinished = false
                    board.acknowledgements[id] = result
                    board.absorbedLegacyKeys[id, default: []].append(contentsOf: candidateKeys)
                }
                board.hostReads[id] = observation
            } else {
                board.hostReads[id] = existingHostRead
            }
            if case .t3 = session.host, let event = session.confirmedResult {
                session.boundT3Run = board.hostReads[id]?.boundRun(for: event)
                if session.boundT3Run == nil, let saved = matchingSavedResult, saved.watermark == event {
                    session.boundT3Run = saved.t3Run
                }
            }
            if let existingIndex {
                board.sessions[existingIndex] = session
            } else {
                board.indexByID[id] = board.sessions.count
                board.sessions.append(session)
            }
        }

        if ownerKnownKeys.count > Self.watermarkRetentionLimit {
            let activeKeys = Set(resolvedEntries.compactMap { resolved -> OwnerThreadKey? in
                guard case .t3(let id) = resolved.host, let tid = id.threadId else { return nil }
                return OwnerThreadKey(threadId: tid, environmentId: id.environmentId)
            })
            ownerKnownKeys = ownerKnownKeys.filter { activeKeys.contains($0.key) }
        }
        if supersededRootIDs.count > Self.watermarkRetentionLimit || lastDirectRootByOwner.count > Self.watermarkRetentionLimit {
            let activeOwnerKeys = Set(board.sessions.map {
                OwnerThreadKey(ownerKey: $0.host.ownerThreadGroupKey ?? $0.id, environmentId: $0.host.t3EnvironmentId)
            })
            if supersededRootIDs.count > Self.watermarkRetentionLimit {
                supersededRootIDs = supersededRootIDs.filter { activeOwnerKeys.contains($0.key) }
            }
            if lastDirectRootByOwner.count > Self.watermarkRetentionLimit {
                lastDirectRootByOwner = lastDirectRootByOwner.filter { activeOwnerKeys.contains($0.key) }
            }
        }

        // A host question changes what needs attention, not the underlying
        // monitor instances or their execution counts (ADR-0002).
        if !hosts.pendingQuestionsBySessionID.isEmpty {
            for index in board.sessions.indices {
                let session = board.sessions[index]
                var seen = Set<String>()
                var questions: [MonitorPendingBlocker] = []
                for source in session.ownerHostQuestionSources {
                    for request in hosts.pendingQuestionsBySessionID[source] ?? [] {
                        if request.blockerId.map({ seen.insert($0).inserted }) ?? true {
                            questions.append(request)
                        }
                    }
                }
                var hasDelegated = false
                for source in session.delegatedQuestionSources {
                    for request in hosts.pendingQuestionsBySessionID[source] ?? [] {
                        if request.blockerId.map({ seen.insert($0).inserted }) ?? true {
                            questions.append(request)
                            hasDelegated = true
                        }
                    }
                }
                board.sessions[index].pendingHostQuestions = questions
                board.sessions[index].hasDelegatedPendingHostQuestions = hasDelegated
            }
        }
        return board
    }

    private func conflictsByT3Environment(
        _ existing: SessionReadRecord,
        host: DeckHost?,
        watermark: SessionStateWatermark?
    ) -> Bool {
        let targetEnv = host?.t3EnvironmentId ?? watermark?.t3EnvironmentId
        return !T3ThreadIdentity.areEnvironmentsCompatible(targetEnv, existing.t3EnvironmentId)
    }

    private func canonicalRecordWriteKey(
        preferred: String,
        fallback: String,
        host: DeckHost?,
        watermark: SessionStateWatermark?
    ) -> String {
        if let existing = records[preferred],
           conflictsByT3Environment(existing, host: host, watermark: watermark) {
            return fallback
        }
        return preferred
    }

    private mutating func absorbLegacyRecordKeys(
        _ legacyKeys: [String],
        into targetKey: String,
        host: DeckHost?,
        watermark: SessionStateWatermark?
    ) {
        guard T3ThreadIdentity.isCanonicalKey(targetKey) else { return }
        for legacyKey in legacyKeys where legacyKey != targetKey && !T3ThreadIdentity.isCanonicalKey(legacyKey) {
            guard let legacy = records[legacyKey] else { continue }
            if let host, !legacy.matchesHost(host) { continue }
            if conflictsByT3Environment(legacy, host: host, watermark: watermark) { continue }
            if let legacyResult = legacy.result, legacyResult.retired != true,
               let currentWatermark = watermark,
               DeckSession.compareTimestampsDescending(legacyResult.watermark.stateSince, currentWatermark.stateSince) == .orderedAscending {
                continue
            }
            if records[targetKey]?.result == nil, let legacyResult = legacy.result {
                records[targetKey, default: SessionReadRecord()].result = legacyResult
            }
            if records[targetKey]?.acknowledgement == nil, let legacyAck = legacy.acknowledgement {
                records[targetKey, default: SessionReadRecord()].acknowledgement = legacyAck
            }
            records.removeValue(forKey: legacyKey)
        }
    }

    private mutating func saveResult(
        _ saved: SavedSessionResult,
        to writeKey: String,
        host: DeckHost?,
        legacyKeys: [String],
        recordIndex: inout RecordLookupIndex
    ) {
        records[writeKey, default: SessionReadRecord()].result = saved
        absorbLegacyRecordKeys(legacyKeys, into: writeKey, host: host, watermark: saved.watermark)
        if let updated = records[writeKey] {
            recordIndex.index(key: writeKey, record: updated)
        }
    }

    private mutating func recordResults(
        _ projection: SessionProjection,
        subagentIDs: Set<String>,
        recordIndex: inout RecordLookupIndex
    ) -> Bool {
        let observedSessions = projection.offBoardResults.isEmpty
            ? projection.sessions : projection.sessions + projection.offBoardResults
        var resultsChanged = retireSupersededResults(in: observedSessions, subagentIDs: subagentIDs, recordIndex: &recordIndex)
        for session in observedSessions {
            // Workers can temporarily hide the root's terminal event from all surfaces.
            guard let result = session.confirmedResult ?? session.latestTurnEvidence?.result(for: .stale) else { continue }
            let candidateKeys = Self.candidateRecordKeys(in: records, index: recordIndex, for: session)
            if candidateKeys.contains(where: { records[$0]?.isEarlierTurn(result) == true }) { continue }
            let matchedResultKey = candidateKeys.first(where: {
                guard let saved = records[$0]?.result else { return false }
                return saved.watermark == result || saved.hasObserved(result)
            }) ?? candidateKeys.first(where: { records[$0]?.result != nil })
            let previous = matchedResultKey.flatMap { records[$0]?.result }
            let writeKey = canonicalRecordWriteKey(
                preferred: result.canonicalT3RecordKey ?? session.host.ownerThreadGroupKey ?? session.id,
                fallback: session.rootInstanceId ?? session.id,
                host: session.host,
                watermark: result
            )
            if let matchedResultKey, var saved = previous, result == saved.watermark,
               let root = session.instances.first(where: { $0.instanceId == result.rootInstanceId }) {
                if root.primaryState == .working && root.reason == "compacting" {
                    saved.compactingSince = root.stateSince
                } else if root.primaryState == .stale {
                    saved.replaySince = root.stateSince
                } else if saved.compactingSince != nil && root.primaryState == result.state {
                    saved.compactingSince = nil
                    saved.replaySince = root.stateSince
                }
                if saved != previous {
                    saveResult(saved, to: writeKey, host: session.host,
                               legacyKeys: candidateKeys + [matchedResultKey], recordIndex: &recordIndex)
                    resultsChanged = true
                }
            }
            // A later host lookup can supply the real jump target for a previously
            // status-only result. A transient lookup failure must never erase it.
            if previous?.retired == true, previous?.hasObserved(result) == true { continue }
            if result.matchesAcknowledgement(previous?.watermark),
               previous?.watermark.resultHost != nil || result.resultHost == nil { continue }
            // Preserve pre-ADR-0008 legacy watermarks without forcing a disk rewrite when the
            // observed result is already accepted by that legacy watermark.
            if previous == nil, !session.hasUnseenFinished, !session.hasUnseenError,
               candidateKeys.contains(where: {
                   guard let ack = records[$0]?.acknowledgement, ack.owner == nil else { return false }
                   return result.matchesAcknowledgement(ack)
               }) {
                continue
            }
            let wasAcknowledged = candidateKeys.contains { key in
                guard let ack = records[key]?.acknowledgement else { return false }
                return result.matchesAcknowledgement(ack) || result.suppliesMissingCounter(for: ack)
            } || records[writeKey]?.acknowledgement.map { ack in
                result.matchesAcknowledgement(ack) || result.suppliesMissingCounter(for: ack)
            } == true
            guard let saved = SavedSessionResult(session, watermark: result, previous: previous) else { continue }
            saveResult(saved, to: writeKey, host: session.host, legacyKeys: candidateKeys, recordIndex: &recordIndex)
            let coveredBySubagent = session.confirmedResult == nil || session.hasDelegatedPendingHostQuestions
            if coveredBySubagent,
               result.state == .finished,
               session.isAlive,
               session.displayState == .working || session.displayState == .waitingInput,
               previous?.hasObserved(result) != true,
               !wasAcknowledged,
               session.confirmedResult == nil || session.hasUnseenFinished {
                if deferredCompletionNotifications.count >= Self.watermarkRetentionLimit {
                    deferredCompletionNotifications.removeFirst()
                }
                deferredCompletionNotifications.insert(result)
            }
            resultsChanged = true
        }
        return resultsChanged
    }

    private mutating func reconcileHostUpdates(
        _ hosts: ResolvedSnapshotHosts,
        projection: inout SessionProjection,
        now: Date,
        recordIndex: inout RecordLookupIndex
    ) -> Bool {
        var resultsChanged = false
        // A late host reply belongs only to the exact result captured with the scan.
        for (id, store) in hosts.codexReceiptStores {
            guard case .codexDesktop = records[id]?.result?.watermark.resultHost else { continue }
            records[id]?.result?.codexReceiptStore = store
        }
        func conflictsInFlight(
            _ key: String,
            host: DeckHost,
            watermark: SessionStateWatermark,
            in projection: SessionProjection
        ) -> Bool {
            if let liveIdx = projection.indexByID[key],
               !projection.sessions[liveIdx].host.hasCompatibleT3Environment(with: host) {
                return true
            }
            if let pendingAck = projection.acknowledgements[key],
               !pendingAck.hasCompatibleT3Environment(with: watermark) {
                return true
            }
            if let pendingRead = projection.hostReads[key]?.observedWatermark,
               !pendingRead.hasCompatibleT3Environment(with: watermark) {
                return true
            }
            return false
        }

        func nonCollidingInFlightKey(
            preferred: String,
            currentID: String,
            event: SessionStateWatermark,
            host: DeckHost,
            in projection: SessionProjection
        ) -> String? {
            var candidates: [String] = []
            for key in [preferred, currentID, event.rootInstanceId?.nonEmptyTrimmed, event.environmentScopedT3RecordKey] {
                if let key, !candidates.contains(key) {
                    candidates.append(key)
                }
            }
            return candidates.first { !conflictsInFlight($0, host: host, watermark: event, in: projection) }
        }

        let sortedUpdates = hosts.resultUpdates.sorted { lhs, rhs in
            let lKey = lhs.key.rootInstanceId ?? lhs.key.canonicalT3RecordKey ?? ""
            let rKey = rhs.key.rootInstanceId ?? rhs.key.canonicalT3RecordKey ?? ""
            return lKey < rKey
        }
        for (event, update) in sortedUpdates {
            var candidateKeys: [String] = []
            if let canonical = event.canonicalT3RecordKey { candidateKeys.append(canonical) }
            if let scoped = event.environmentScopedT3RecordKey, !candidateKeys.contains(scoped) { candidateKeys.append(scoped) }
            if let root = event.rootInstanceId, !candidateKeys.contains(root) { candidateKeys.append(root) }
            for id in candidateKeys {
                guard let saved = records[id]?.result, saved.watermark == event else { continue }
                let preferredKey = event.canonicalT3RecordKey ?? id
                let canMigrateRecord = preferredKey != id
                    && !conflictsInFlight(preferredKey, host: saved.host, watermark: event, in: projection)
                let recordWriteKey = canMigrateRecord
                    ? canonicalRecordWriteKey(
                        preferred: preferredKey,
                        fallback: id,
                        host: saved.host,
                        watermark: event
                    )
                    : id
                switch update {
                case .unavailable:
                    continue
                case .removed:
                    guard saved.retired != true else { continue }
                    var updated = saved
                    updated.retired = true
                    saveResult(updated, to: recordWriteKey, host: saved.host, legacyKeys: [id], recordIndex: &recordIndex)
                    resultsChanged = true
                case .superseded(let started):
                    guard saved.supersededAt == nil else { continue }
                    var updated = saved
                    updated.retired = true
                    updated.supersededAt = started.ISO8601Format(.init(includingFractionalSeconds: true))
                    saveResult(updated, to: recordWriteKey, host: saved.host, legacyKeys: [id], recordIndex: &recordIndex)
                    resultsChanged = true
                case .observed(let visit):
                    guard let inFlightKey = nonCollidingInFlightKey(
                        preferred: preferredKey,
                        currentID: id,
                        event: event,
                        host: saved.host,
                        in: projection
                    ) else { continue }
                    let isLive = projection.sessions.contains {
                        !$0.isOwnerProxy && $0.host.hasCompatibleT3Environment(with: saved.host)
                            && ($0.id == id || $0.id == inFlightKey || $0.id == event.rootInstanceId || $0.rootInstanceId == event.rootInstanceId)
                    }
                    guard !isLive, records[id]?.pendingResult(at: now) != nil,
                          let reminder = saved.reminder(sessionID: inFlightKey) else { continue }
                    let existingObservation: HostCompletionReadState? = {
                        if let candidate = hostReadStates[inFlightKey],
                           candidate.observedWatermark?.hasCompatibleT3Environment(with: event) != false {
                            return candidate
                        }
                        if let candidate = hostReadStates[id],
                           candidate.observedWatermark?.hasCompatibleT3Environment(with: event) != false {
                            return candidate
                        }
                        return nil
                    }()
                    var observation = existingObservation ?? .init()
                    if observation.confirmsRead(of: event, nativeID: reminder.nativeSessionId, host: reminder.host,
                                                evidence: visit, saved: saved) {
                        projection.acknowledgements[inFlightKey] = event
                        projection.absorbedLegacyKeys[inFlightKey, default: []].append(id)
                    }
                    projection.hostReads[inFlightKey] = observation
                }
            }
        }
        for (id, observation) in projection.hostReads.sortedCanonicalFirst() {
            guard let observedEvent = observation.observedWatermark else { continue }
            let targetKey: String
            if records[id]?.result?.watermark == observedEvent {
                targetKey = id
            } else if let root = observedEvent.rootInstanceId,
                      records[root]?.result?.watermark == observedEvent {
                targetKey = root
            } else if let canonical = observedEvent.canonicalT3RecordKey,
                      records[canonical]?.result?.watermark == observedEvent {
                targetKey = canonical
            } else if let scoped = observedEvent.environmentScopedT3RecordKey,
                      records[scoped]?.result?.watermark == observedEvent {
                targetKey = scoped
            } else if let idx = projection.indexByID[id] {
                let session = projection.sessions[idx]
                let keys = Self.candidateRecordKeys(in: records, index: recordIndex, for: session)
                guard let matched = keys.first(where: { records[$0]?.result?.watermark == observedEvent }) else { continue }
                targetKey = matched
            } else {
                continue
            }
            guard var saved = records[targetKey]?.result else { continue }
            observation.saveEvidence(in: &saved)
            if saved != records[targetKey]?.result {
                let preferredKey = saved.watermark.canonicalT3RecordKey ?? targetKey
                let canMigrateRecord = preferredKey != targetKey
                    && !conflictsInFlight(preferredKey, host: saved.host, watermark: saved.watermark, in: projection)
                let writeKey = canMigrateRecord
                    ? canonicalRecordWriteKey(
                        preferred: preferredKey,
                        fallback: targetKey,
                        host: saved.host,
                        watermark: saved.watermark
                    )
                    : targetKey
                saveResult(saved, to: writeKey, host: saved.host, legacyKeys: [targetKey], recordIndex: &recordIndex)
                resultsChanged = true
            }
        }
        return resultsChanged
    }

    private func appendIndependentReminders(to projection: inout SessionProjection, now: Date) {
        // Only observations can change a turn, its read marker or its notification history.
        // Fill gaps after reconciliation and pruning, before sorting and building all surfaces.
        for reminder in independentReminders(at: now, live: projection.sessions, indexByID: projection.indexByID) {
            projection.indexByID[reminder.id] = projection.sessions.count
            projection.sessions.append(reminder)
            if projection.hostReads[reminder.id] == nil { projection.hostReads[reminder.id] = hostReadStates[reminder.id] }
        }
    }

    private func orderedSessions(
        _ projection: inout SessionProjection, autoSort: Bool, favorites: Set<String>
    ) -> [DeckSession] {
        if autoSort {
            let favoritedIDs = Self.favoritedSessionIDs(in: projection.sessions, favorites: favorites)
            projection.sessions.sort { Self.sidebarEarlier($0, $1, favoritedIDs: favoritedIDs) }
            return projection.sessions
        }
        var old: [DeckSession] = []
        old.reserveCapacity(min(state.sessions.count, projection.sessions.count))
        var keptIDs = Set<String>()
        keptIDs.reserveCapacity(old.capacity)
        var directIndexByRoot: [String: Int] = [:]
        for idx in projection.sessions.indices {
            let session = projection.sessions[idx]
            if !session.isOwnerProxy, let root = session.rootInstanceId?.nonEmptyTrimmed, directIndexByRoot[root] == nil {
                directIndexByRoot[root] = idx
            }
        }
        for previous in state.sessions {
            if let idx = projection.indexByID[previous.id], keptIDs.insert(previous.id).inserted {
                old.append(projection.sessions[idx])
            } else if !previous.isOwnerProxy,
                      let root = previous.rootInstanceId?.nonEmptyTrimmed,
                      let idx = directIndexByRoot[root] {
                let candidate = projection.sessions[idx]
                if candidate.host.hasCompatibleT3Environment(with: previous.host),
                   keptIDs.insert(candidate.id).inserted {
                    old.append(candidate)
                }
            }
        }
        var added = projection.sessions.filter { !keptIDs.contains($0.id) }
        let favoritedIDs = Self.favoritedSessionIDs(in: added, favorites: favorites)
        added.sort { Self.earlier($0, $1, favoritedIDs: favoritedIDs) }
        return old + added
    }

    private mutating func applyFilterChange(
        projectFilter: UUID?,
        hostFilter: DeckHostKind?,
        harnessFilter: DeckHarness?
    ) -> SessionStateUpdate {
        let unfiltered = (projectFilter == nil && hostFilter == nil && harnessFilter == nil)
        let nextVisible: [DeckSession]
        let nextVisibleAttention: [DeckSession]
        if unfiltered {
            nextVisible = state.sessions
            nextVisibleAttention = state.attentionQueue
        } else {
            nextVisible = state.sessions.filter {
                Self.matchesFilters($0, projectFilter: projectFilter, hostFilter: hostFilter, harnessFilter: harnessFilter)
            }
            nextVisibleAttention = state.attentionQueue.filter {
                Self.matchesFilters($0, projectFilter: projectFilter, hostFilter: hostFilter, harnessFilter: harnessFilter)
            }
        }

        let (nextSelectedID, nextSelection) = Self.resolveSelection(
            currentSelectedID: state.selectedSessionID,
            in: nextVisible
        )

        let nextState = SessionBoardState(
            sessions: state.sessions,
            attentionQueue: state.attentionQueue,
            visibleSessions: nextVisible,
            visibleAttentionQueue: nextVisibleAttention,
            selectedSessionID: nextSelectedID,
            selection: nextSelection,
            projectFilter: projectFilter,
            hostFilter: hostFilter,
            harnessFilter: harnessFilter,
            activeHarnesses: state.activeHarnesses,
            activeHostKinds: state.activeHostKinds,
            workspaceCounts: state.workspaceCounts,
            hostCounts: state.hostCounts,
            harnessCounts: state.harnessCounts,
            pendingCount: state.pendingCount,
            runningCount: state.runningCount,
            finishedCount: state.finishedCount,
            errorCount: state.errorCount,
            favorites: state.favorites,
            revision: 0,
            sessionsRevision: state.sessionsRevision
        )
        let changed = commitBoardState(nextState, sessionsUnchanged: true)
        return SessionStateUpdate(state: state, boardChanged: changed)
    }

    private func independentReminders(
        at now: Date, live: [DeckSession], indexByID: [String: Int]
    ) -> [DeckSession] {
        // A worker-only proxy uses the host thread ID, not the missing root's ID.
        var visibleOwners: [String: [T3ThreadIdentity]] = [:]
        var liveRootIDs = Set<String>()
        for session in live {
            if case .t3(let owner) = session.host, let id = owner.threadId {
                visibleOwners[id, default: []].append(owner)
            }
            if !session.isOwnerProxy, let root = session.rootInstanceId?.nonEmptyTrimmed {
                liveRootIDs.insert(root)
            }
        }
        var reminders: [String: DeckSession] = [:]
        var latest: [T3ThreadIdentity: (date: Date, storageID: String, displayID: String)] = [:]
        for (id, record) in records.sortedCanonicalFirst() {
            if let liveIndex = indexByID[id], record.matchesHost(live[liveIndex].host) {
                continue
            }
            if let rootID = record.result?.watermark.rootInstanceId, liveRootIDs.contains(rootID) {
                continue
            }
            // Validate the storage key `id` first so corrupted/wrong-owner keys are always rejected.
            let validPending: SavedSessionResult? = record.pendingResult(at: now).flatMap { saved in
                saved.watermark.matchesRecordKey(id) ? saved : nil
            }
            if let saved = validPending {
                let event = saved.watermark
                let acknowledgedByAlias = [event.canonicalT3RecordKey, event.environmentScopedT3RecordKey, event.rootInstanceId]
                    .compactMap { $0 }
                    .contains { alias in
                        guard alias != id, let ack = records[alias]?.acknowledgement else { return false }
                        return event.matchesAcknowledgement(ack) || event.suppliesMissingCounter(for: ack)
                    }
                if acknowledgedByAlias { continue }
            }
            // A rotated provider can replay an old result after the current one.
            // Include handled results so accepting the latest cannot uncover a prior card.
            // Resolve same-thread deduplication before picking `displayID` so a newer provider
            // on the same thread/environment can reclaim its canonical key while distinct
            // environments never overwrite each other.
            let retired = record.result?.retired == true ? record.result?.watermark : nil
            let threadEvent = validPending?.watermark ?? retired ?? record.acknowledgement
            var trackedThread: (T3ThreadIdentity, Date)?
            if let event = threadEvent,
               let thread = event.resultThread, let date = DeckSession.parseISO8601(event.stateSince),
               event.matchesRecordKey(id), date <= now {
                if let threadID = thread.threadId,
                   visibleOwners[threadID, default: []].contains(where: {
                       T3ThreadIdentity.areEnvironmentsCompatible($0.environmentId, thread.environmentId)
                   }) {
                    continue
                }
                if let prior = latest[thread] {
                    if (date, id) <= (prior.date, prior.storageID) { continue }
                    reminders[prior.displayID] = nil
                }
                trackedThread = (thread, date)
            }
            let displayID: String = {
                if let canonical = validPending?.watermark.canonicalT3RecordKey {
                    if indexByID[canonical] == nil && reminders[canonical] == nil {
                        return canonical
                    }
                    if let root = validPending?.watermark.rootInstanceId,
                       indexByID[root] == nil && reminders[root] == nil {
                        return root
                    }
                    if let scoped = validPending?.watermark.environmentScopedT3RecordKey,
                       indexByID[scoped] == nil && reminders[scoped] == nil {
                        return scoped
                    }
                }
                if indexByID[id] != nil || reminders[id] != nil {
                    if let root = validPending?.watermark.rootInstanceId,
                       indexByID[root] == nil && reminders[root] == nil {
                        return root
                    }
                    if let scoped = validPending?.watermark.environmentScopedT3RecordKey,
                       indexByID[scoped] == nil && reminders[scoped] == nil {
                        return scoped
                    }
                }
                return id
            }()
            let reminder = validPending?.reminder(sessionID: displayID)
            if let (thread, date) = trackedThread {
                latest[thread] = (date, id, displayID)
            }
            if let reminder {
                reminders[displayID] = reminder
            }
        }
        return Array(reminders.values)
    }

    private mutating func retireSupersededResults(
        in sessions: [DeckSession],
        subagentIDs: Set<String>,
        recordIndex: inout RecordLookupIndex
    ) -> Bool {
        // T3 can rotate its native provider without changing the visible owner.
        // Only the root's turn event can invalidate a reminder. A host question,
        // worker's activity, scan time or stale timestamp cannot.
        var owners: [String: SessionStateWatermark] = [:]
        var ownersByRoot: [String: SessionStateWatermark] = [:]
        var threads: [T3ThreadIdentity: SessionStateWatermark] = [:]
        for session in sessions {
            guard !session.isOwnerProxy,
                  let event = session.latestTurnEvidence,
                  event.state == .working || event.state == .waitingInput || session.confirmedResult != nil,
                  session.instances.isEmpty || session.instances.contains(where: {
                      $0.instanceId == event.rootInstanceId
                  }) else { continue }
            if let thread = event.resultThread { threads[thread] = event }
            if event.state == .working || event.state == .waitingInput {
                owners[session.id] = event
                if let root = event.rootInstanceId?.nonEmptyTrimmed {
                    ownersByRoot[root] = event
                }
            }
        }
        guard !threads.isEmpty || !owners.isEmpty || !ownersByRoot.isEmpty || !subagentIDs.isEmpty else { return false }
        var retired: [(id: String, supersededAt: String?)] = []
        for (id, record) in records {
            guard let saved = record.result?.watermark, record.result?.retired != true else { continue }
            if subagentIDs.contains(id), saved.rootInstanceId == id {
                retired.append((id, nil))
                continue
            }
            guard let event = owners[id]
                ?? saved.rootInstanceId.flatMap({ ownersByRoot[$0] })
                ?? saved.resultThread.flatMap({ threads[$0] }) else { continue }
            let order = DeckSession.compareTimestampsDescending(event.stateSince, saved.stateSince)
            // Within a continuous observation the monitor can start another turn in the same second.
            let sameOwnerActive = owners[id] != nil || saved.rootInstanceId.map { ownersByRoot[$0] != nil } == true
            let advanced = order == .orderedSame && sameOwnerActive && saved.turnGeneration > 0
                && event.turnGeneration > saved.turnGeneration && event.matchesSource(saved)
                && state.sessions.contains {
                    ($0.id == id || (!$0.isOwnerProxy && $0.rootInstanceId == saved.rootInstanceId))
                        && !$0.isRetainedReminder && $0.latestTurnEvidence == saved
                }
            guard order == .orderedAscending || advanced else { continue }
            // A missing host index cannot invalidate the native root's own new turn.
            // A different provider, however, needs positive evidence of the same host.
            let sameRoot = event.rootInstanceId == saved.rootInstanceId && event.matchesSource(saved)
            let sameThread = saved.resultThread != nil && event.resultThread == saved.resultThread
            guard sameRoot || sameThread else { continue }
            retired.append((id, event.stateSince))
        }
        for (id, supersededAt) in retired {
            if let retiredWatermark = records[id]?.result?.watermark {
                pruneDeferredCompletions(matching: retiredWatermark)
            }
            if let supersededAt {
                // Persist the identity independently of acceptance. A cold replay must stay silent.
                records[id]?.result?.retired = true
                records[id]?.result?.supersededAt = supersededAt
                if !T3ThreadIdentity.isCanonicalKey(id),
                   let saved = records[id]?.result,
                   let canonical = saved.watermark.canonicalT3RecordKey,
                   canonical != id,
                   records[canonical] == nil {
                    records[canonical] = records[id]
                    records.removeValue(forKey: id)
                    if let moved = records[canonical] {
                        recordIndex.index(key: canonical, record: moved)
                    }
                }
            } else if records[id]?.acknowledgement == nil {
                records.removeValue(forKey: id)
            } else {
                records[id]?.result = nil
            }
        }
        return !retired.isEmpty
    }

    private mutating func mergeAndPruneWatermarks(
        _ changes: [String: SessionStateWatermark],
        activeSessions: [DeckSession],
        absorbedLegacyKeys: [String: [String]] = [:],
        recordIndex: inout RecordLookupIndex
    ) -> [String: SessionStateWatermark]? {
        for (id, read) in changes.sortedCanonicalFirst() {
            pruneDeferredCompletions(matching: read)
            let preferredKey = read.canonicalT3RecordKey ?? id
            let fallbackKey = (id != preferredKey ? id : nil) ?? read.rootInstanceId ?? read.environmentScopedT3RecordKey ?? id
            let liveEnvConflicts = records[preferredKey] == nil && activeSessions.contains {
                $0.id == preferredKey
                    && !T3ThreadIdentity.areEnvironmentsCompatible($0.host.t3EnvironmentId, read.t3EnvironmentId)
            }
            let writeKey = liveEnvConflicts
                ? fallbackKey
                : canonicalRecordWriteKey(
                    preferred: preferredKey,
                    fallback: fallbackKey,
                    host: nil,
                    watermark: read
                )
            records[writeKey, default: SessionReadRecord()].acknowledgement = read
            if T3ThreadIdentity.isCanonicalKey(writeKey) {
                var legacyKeys = absorbedLegacyKeys[id] ?? []
                if writeKey != id {
                    legacyKeys.append(id)
                    legacyKeys.append(contentsOf: absorbedLegacyKeys[writeKey] ?? [])
                }
                if let root = read.rootInstanceId?.nonEmptyTrimmed {
                    legacyKeys.append(root)
                    if let harness = read.owner?.harness {
                        let bare = MonitorSessionProjector.extractNativeSessionID(from: root, harness: harness)
                        if !bare.isEmpty { legacyKeys.append(bare) }
                    }
                }
                absorbLegacyRecordKeys(legacyKeys, into: writeKey, host: nil, watermark: read)
            } else {
                // Propagate acknowledgement to any authorized alias key (`t3:<threadId>` <-> `rootInstanceId`)
                // including absorbed keys (such as `t3:<threadId>` when acknowledging while T3 integration is OFF)
                // holding the exact same saved result so pruning, host lookup, or re-enabling T3 cannot resurrect it.
                var aliases = Set<String>()
                if let canonical = read.canonicalT3RecordKey { aliases.insert(canonical) }
                if let root = read.rootInstanceId?.nonEmptyTrimmed {
                    aliases.insert(root)
                    if let indexed = recordIndex.canonicalKeysByRootInstanceID[root] {
                        aliases.formUnion(indexed)
                    }
                }
                if let absorbed = absorbedLegacyKeys[id] { aliases.formUnion(absorbed) }
                if writeKey != id, let absorbed = absorbedLegacyKeys[writeKey] { aliases.formUnion(absorbed) }
                for alias in aliases where alias != writeKey {
                    guard let existing = records[alias],
                          !conflictsByT3Environment(existing, host: nil, watermark: read),
                          let saved = existing.result,
                          saved.watermark.matchesRecordKey(alias) else { continue }
                    let upgradedColdAck = saved.watermark.suppliesMissingCounter(for: read)
                    guard upgradedColdAck || saved.watermark.matchesAcknowledgement(read) else { continue }
                    if upgradedColdAck
                        || (read.resultHost == nil
                            && read.errorWatermarks == nil
                            && saved.watermark.errorWatermarks == nil
                            && (read.turnGeneration == 0 || read.turnGeneration == saved.watermark.turnGeneration)) {
                        records[alias]?.acknowledgement = saved.watermark
                    } else {
                        records[alias]?.acknowledgement = read
                    }
                }
            }
            if let updated = records[writeKey] {
                recordIndex.index(key: writeKey, record: updated)
            }
        }

        // A startup snapshot can be empty or partial. Only prune inactive history under pressure.
        if records.count > Self.watermarkRetentionLimit {
            var active = Set<String>()
            active.reserveCapacity(activeSessions.count * 2)
            for session in activeSessions {
                active.insert(session.id)
                for key in Self.candidateRecordKeys(in: records, index: recordIndex, for: session) {
                    active.insert(key)
                }
            }
            let oldestFirst = records.sorted {
                let leftActive = active.contains($0.key)
                if leftActive != active.contains($1.key) { return !leftActive }
                let order = DeckSession.compareTimestampsDescending($0.value.stateSince, $1.value.stateSince)
                return order == .orderedSame ? $0.key < $1.key : order == .orderedDescending
            }
            for entry in oldestFirst.prefix(records.count - Self.watermarkRetentionLimit) {
                records.removeValue(forKey: entry.key)
            }
            return acknowledgedWatermarks
        }

        return changes.isEmpty ? nil : acknowledgedWatermarks
    }

    private func hasDeferredCompletion(matching event: SessionStateWatermark) -> Bool {
        deferredCompletionNotifications.contains {
            event.matchesAcknowledgement($0) || event.suppliesMissingCounter(for: $0)
        }
    }

    @discardableResult
    private mutating func consumeDeferredCompletion(matching event: SessionStateWatermark) -> Bool {
        guard !deferredCompletionNotifications.isEmpty else { return false }
        let before = deferredCompletionNotifications.count
        deferredCompletionNotifications = deferredCompletionNotifications.filter {
            !(event.matchesAcknowledgement($0) || event.suppliesMissingCounter(for: $0))
        }
        return deferredCompletionNotifications.count < before
    }

    private mutating func pruneDeferredCompletions(matching watermark: SessionStateWatermark) {
        guard !deferredCompletionNotifications.isEmpty else { return }
        deferredCompletionNotifications = deferredCompletionNotifications.filter {
            !(watermark.matchesAcknowledgement($0)
              || $0.matchesAcknowledgement(watermark)
              || watermark.suppliesMissingCounter(for: $0)
              || $0.suppliesMissingCounter(for: watermark))
        }
    }

    private mutating func detectTransitions(
        in sessions: [DeckSession],
        recordIndex: RecordLookupIndex
    ) -> [DeckSession] {
        var nextKnown: [String: TransitionBaseline] = [:]
        nextKnown.reserveCapacity(sessions.count * 2)
        var changes: [DeckSession] = []

        func lookupPrevious(for session: DeckSession, env: String?) -> TransitionBaseline? {
            if let exact = knownStates[session.id],
               T3ThreadIdentity.areEnvironmentsCompatible(exact.t3EnvironmentId, env) {
                return exact
            }
            if let ownerKey = session.host.ownerThreadGroupKey,
               ownerKey != session.id,
               let byOwner = knownStates[ownerKey],
               T3ThreadIdentity.areEnvironmentsCompatible(byOwner.t3EnvironmentId, env) {
                return byOwner
            }
            if !session.isOwnerProxy,
               let root = session.rootInstanceId?.nonEmptyTrimmed,
               root != session.id,
               let byRoot = knownStates[root],
               T3ThreadIdentity.areEnvironmentsCompatible(byRoot.t3EnvironmentId, env) {
                return byRoot
            }
            return nil
        }

        func storeBaseline(_ baseline: TransitionBaseline, for session: DeckSession) {
            nextKnown[session.id] = baseline
            if let ownerKey = session.host.ownerThreadGroupKey, ownerKey != session.id,
               nextKnown[ownerKey] == nil {
                nextKnown[ownerKey] = baseline
            }
            if !session.isOwnerProxy,
               let root = session.rootInstanceId?.nonEmptyTrimmed,
               root != session.id,
               nextKnown[root] == nil {
                nextKnown[root] = baseline
            }
        }

        for session in sessions {
            let env = session.host.t3EnvironmentId
            let previous = lookupPrevious(for: session, env: env)
            let current = session.displayState
            if current == .stale {
                // Keep previous non-stale baseline intact so waiting_input -> stale -> waiting_input never spams.
                if let previous {
                    storeBaseline(previous, for: session)
                }
                continue
            }
            // Host questions and delegated work can hide a result and reveal it again.
            // Remember the result independently of display changes and user acceptance.
            // A matching disk replay with generation zero must not replace the live turn counter.
            let result = session.confirmedResult
            let candidateKeys = Self.candidateRecordKeys(in: records, index: recordIndex, for: session)
            let isDeferredCompletion: Bool
            let hasPendingDeferredCompletion: Bool
            if let event = result, event.state == .finished, !deferredCompletionNotifications.isEmpty {
                if current == .finished {
                    isDeferredCompletion = consumeDeferredCompletion(matching: event)
                    hasPendingDeferredCompletion = false
                } else {
                    isDeferredCompletion = false
                    hasPendingDeferredCompletion = hasDeferredCompletion(matching: event)
                }
            } else {
                isDeferredCompletion = false
                hasPendingDeferredCompletion = false
            }
            let deferCompletionBaseline = current != .finished
                && (hasPendingDeferredCompletion || session.hasDelegatedPendingHostQuestions)
            let replay = !isDeferredCompletion && result.map { event in
                candidateKeys.contains { records[$0]?.result?.hasObserved(event) == true }
            } == true
            let newError = result.flatMap { result in
                result.state == .error && !result.matchesAcknowledgement(previous?.lastError) && !replay ? result : nil
            }
            let newCompletion = deferCompletionBaseline ? nil : result.flatMap { result in
                result.state == .finished && !result.matchesAcknowledgement(previous?.lastCompletion) && !replay ? result : nil
            }
            storeBaseline(
                TransitionBaseline(
                    display: current, lastError: newError ?? previous?.lastError,
                    lastCompletion: newCompletion ?? previous?.lastCompletion,
                    t3EnvironmentId: env
                ),
                for: session
            )
            guard let previous else { continue }
            switch current {
            case .waitingInput where previous.display != current:
                changes.append(session)
            case .error where newError != nil && session.hasUnseenError:
                changes.append(session)
            case .finished where newCompletion != nil && session.isAlive
                && !session.isTerminalExitReason && session.hasUnseenFinished:
                changes.append(session)
            default:
                break
            }
        }

        knownStates = nextKnown
        return changes
    }

    // MARK: - ADR-0007 Host Owner-Thread Folding

    private static func foldOwnerGroup(
        ownerKey: String,
        entries: [ResolvedAggregateEntry],
        records: [String: SessionReadRecord],
        recordIndex: RecordLookupIndex,
        questions: [String: [MonitorPendingBlocker]],
        seededOwnerKeys: Set<String> = [],
        previousByRoot: (String, DeckHost) -> DeckSession?,
        previousForOwner: (String?, DeckHost) -> DeckSession?
    ) -> ResolvedAggregateEntry? {
        var associatedKeys = seededOwnerKeys
        for entry in entries where !entry.isSubagent {
            associatedKeys.insert(entry.aggregate.sessionId)
            if let root = entry.aggregate.rootInstanceId?.nonEmptyTrimmed {
                associatedKeys.insert(root)
            }
            if let native = entry.aggregate.nativeSessionID.nonEmptyTrimmed {
                associatedKeys.insert(native)
            }
        }
        // Track question sources independently of which workers contribute execution state.
        let delegates = entries.filter(\.isSubagent)
        let sources = delegates.compactMap { entry -> String? in
            guard let root = entry.aggregate.rootInstance, root.harness.supportsT3AsyncQuestions,
                  root.lifecycle == .alive, root.primaryState.canHaveHostQuestions,
                  root.primaryState != .stale, !DeckSession.isTerminalExitReason(root.reason) else { return nil }
            return entry.aggregate.sessionId
        }
        var directCandidates = entries.filter { !$0.isSubagent && ($0.aggregate.isAlive || $0.hasPersistentHost) }
        // A rescan can refresh an old provider's updatedAt after a newer provider
        // started its turn. Compare turn events before choosing the visible owner.
        if directCandidates.count > 1, let latest = directCandidates.compactMap({ entry in
            entry.aggregate.turnEvidence(
                after: previousByRoot(entry.aggregate.rootInstanceId ?? entry.aggregate.sessionId, entry.host),
                host: entry.host
            )
        }).map(\.stateSince).min(by: { DeckSession.compareTimestampsDescending($0, $1) == .orderedAscending }) {
            directCandidates.removeAll { entry in
                let aggregate = entry.aggregate
                let interrupted = aggregate.aggregatedState == .idle && DeckSession.isCancellationReason(aggregate.effectiveReason)
                return (aggregate.aggregatedState == .finished || aggregate.aggregatedState == .error || interrupted)
                    && DeckSession.compareTimestampsDescending(aggregate.effectiveStateSince, latest) == .orderedDescending
            }
        }
        if !directCandidates.isEmpty {
            let primary = directCandidates.min(by: primaryDirectEarlier) ?? directCandidates[0]
            let secondaryDirect = directCandidates.filter {
                $0.aggregate.sessionId != primary.aggregate.sessionId
                    && $0.aggregate.isAlive
                    && $0.aggregate.aggregatedState != .stale
            }
            let primaryRecordKeys = candidateRecordKeys(
                in: records,
                index: recordIndex,
                sessionID: ownerKey,
                host: primary.host,
                rootInstanceID: primary.aggregate.rootInstanceId ?? primary.aggregate.sessionId,
                nativeSessionID: primary.aggregate.nativeSessionID,
                isOwnerProxy: false
            )
            let primaryRecord = primaryRecordKeys.first.flatMap { records[$0] }
            let rawPrimarySessionID = primary.aggregate.sessionId
            var merged = mergeOwner(
                primary: primary.aggregate,
                supporting: delegates.map(\.aggregate) + secondaryDirect.map(\.aggregate),
                ownerCompletedAt: primary.aggregate.lastOwnerCompletion(
                    after: previousForOwner(primary.aggregate.rootInstanceId ?? rawPrimarySessionID, primary.host),
                    host: primary.host,
                    record: primaryRecord
                )
            )
            merged.rootInstanceId = primary.aggregate.rootInstanceId ?? rawPrimarySessionID
            merged.sessionId = ownerKey
            return ResolvedAggregateEntry(
                aggregate: merged,
                host: primary.host.owningHost,
                hostVisitedAt: primary.hostVisitedAt,
                hasPersistentHost: primary.hasPersistentHost,
                externalLink: primary.externalLink ?? primary.host.owningHost.deepLink,
                isSubagent: false,
                workspaceOverride: nil,
                rawOwnerSessionID: rawPrimarySessionID,
                delegatedQuestionSources: sources,
                isOwnerProxy: false,
                associatedSessionIDs: associatedKeys
            )
        }

        // No direct owner aggregate is present in the monitor snapshot: surface the owning Host
        // thread ONLY while at least one subagent is alive and actively waiting/working/errored.
        let activeSubagents = delegates.filter { entry in
            guard entry.aggregate.isAlive else { return false }
            switch entry.aggregate.aggregatedState {
            case .waitingInput, .working, .error:
                return true
            case .finished:
                let id = entry.aggregate.sessionId
                return questions[id]?.isEmpty == false && sources.contains(id)
            case .idle, .stale:
                return false
            }
        }
        guard !activeSubagents.isEmpty else { return nil }

        let primary = activeSubagents.min(by: activeSubagentEarlier) ?? activeSubagents[0]
        let ownerHost = primary.host.owningHost
        let proxyHarness = ownerHost.preferredOwnerHarness ?? primary.aggregate.harness
        let merged = synthesizeOwnerProxy(
            ownerKey: ownerKey,
            harness: proxyHarness,
            primary: primary.aggregate,
            activeSubagents: activeSubagents.map(\.aggregate)
        )
        return ResolvedAggregateEntry(
            aggregate: merged,
            host: ownerHost,
            hostVisitedAt: primary.hostVisitedAt,
            hasPersistentHost: false,
            externalLink: primary.externalLink ?? ownerHost.deepLink,
            isSubagent: false,
            workspaceOverride: ownerHost.preferredWorkspacePath,
            delegatedQuestionSources: sources,
            isOwnerProxy: true,
            associatedSessionIDs: associatedKeys
        )
    }

    private static func primaryDirectEarlier(_ lhs: ResolvedAggregateEntry, _ rhs: ResolvedAggregateEntry) -> Bool {
        if lhs.aggregate.isAlive != rhs.aggregate.isAlive { return lhs.aggregate.isAlive }
        let lhsStale = lhs.aggregate.aggregatedState == .stale
        let rhsStale = rhs.aggregate.aggregatedState == .stale
        if lhsStale != rhsStale { return !lhsStale }
        let cmp = DeckSession.compareTimestampsDescending(lhs.aggregate.updatedAt, rhs.aggregate.updatedAt)
        if cmp != .orderedSame { return cmp == .orderedAscending }
        if lhs.aggregate.aggregatedState.priority != rhs.aggregate.aggregatedState.priority {
            return lhs.aggregate.aggregatedState.priority < rhs.aggregate.aggregatedState.priority
        }
        return lhs.aggregate.sessionId < rhs.aggregate.sessionId
    }

    private static func activeSubagentEarlier(_ lhs: ResolvedAggregateEntry, _ rhs: ResolvedAggregateEntry) -> Bool {
        let lRank = activeSubagentRank(lhs.aggregate.aggregatedState)
        let rRank = activeSubagentRank(rhs.aggregate.aggregatedState)
        if lRank != rRank { return lRank < rRank }
        let cmp = DeckSession.compareTimestampsDescending(lhs.aggregate.updatedAt, rhs.aggregate.updatedAt)
        if cmp != .orderedSame { return cmp == .orderedAscending }
        return lhs.aggregate.sessionId < rhs.aggregate.sessionId
    }

    private static func activeSubagentRank(_ state: DeckState) -> Int {
        switch state {
        case .waitingInput: 0
        case .working: 1
        case .error: 2
        case .finished: 3
        case .stale: 4
        case .idle: 5
        }
    }

    private static func mergeOwner(
        primary: MonitorSessionAggregate,
        supporting: [MonitorSessionAggregate],
        ownerCompletedAt: String?
    ) -> MonitorSessionAggregate {
        var contributing: [MonitorSessionAggregate] = []
        var hasAliveWaiting = false
        var hasAliveWorking = false
        var hasContributingError = false

        for child in supporting {
            switch child.aggregatedState {
            case .waitingInput where child.isAlive:
                hasAliveWaiting = true
                contributing.append(child)
            case .working where child.isAlive:
                hasAliveWorking = true
                contributing.append(child)
            case .error:
                if !child.isAlive, let ownerCompletedAt,
                   DeckSession.compareTimestampsDescending(child.effectiveStateSince, ownerCompletedAt) != .orderedAscending {
                    continue
                }
                hasContributingError = true
                contributing.append(child)
            default:
                // Subagent finished / idle / stale / digested ended error never alters the owner.
                continue
            }
        }

        guard !contributing.isEmpty else { return primary }

        let aggregatedState: DeckState
        if primary.aggregatedState == .waitingInput || hasAliveWaiting {
            aggregatedState = .waitingInput
        } else if primary.aggregatedState == .working || hasAliveWorking {
            aggregatedState = .working
        } else if primary.aggregatedState == .error || hasContributingError {
            aggregatedState = .error
        } else {
            aggregatedState = primary.aggregatedState
        }

        var owner = primary
        owner.aggregatedState = aggregatedState
        owner.rootInstanceId = primary.rootInstanceId ?? primary.sessionId
        owner.hasDegradedNodes = primary.hasDegradedNodes || hasContributingError
        return mergingInstances(from: contributing, into: owner)
    }

    private static func synthesizeOwnerProxy(
        ownerKey: String,
        harness: DeckHarness,
        primary: MonitorSessionAggregate,
        activeSubagents: [MonitorSessionAggregate]
    ) -> MonitorSessionAggregate {
        // activeSubagentEarlier has already selected the highest-priority worker.
        let proxy = MonitorSessionAggregate(
            sessionId: ownerKey,
            harness: harness,
            rootInstanceId: primary.rootInstanceId ?? primary.sessionId,
            groupId: primary.groupId,
            // Only a pending question can keep a completed delegate's proxy visible.
            aggregatedState: primary.aggregatedState == .finished ? .waitingInput : primary.aggregatedState,
            rootState: primary.rootState,
            rootReason: primary.rootReason,
            hasDegradedNodes: activeSubagents.contains { $0.aggregatedState == .error },
            updatedAt: primary.updatedAt,
            instances: []
        )
        return mergingInstances(from: activeSubagents, into: proxy)
    }

    private static func mergingInstances(
        from contributors: [MonitorSessionAggregate], into owner: MonitorSessionAggregate
    ) -> MonitorSessionAggregate {
        var merged = owner
        var seenInstances = Set(owner.instances.map(\.instanceId))
        var seenAttention = Set(owner.attentionInstances)
        for child in contributors {
            if DeckSession.compareTimestampsDescending(child.updatedAt, merged.updatedAt) == .orderedAscending {
                merged.updatedAt = child.updatedAt
            }
            for instance in child.instances where seenInstances.insert(instance.instanceId).inserted {
                merged.instances.append(instance)
                incrementCounts(&merged.countsByState, for: instance)
            }
            for id in child.attentionInstances where seenAttention.insert(id).inserted {
                merged.attentionInstances.append(id)
            }
        }
        return merged
    }

    private static func incrementCounts(_ counts: inout MonitorStateCounts, for instance: MonitorInstanceState) {
        if instance.participation == "auxiliary" && instance.primaryState != .waitingInput {
            return
        }
        switch instance.primaryState {
        case .idle: counts.idle += 1
        case .working: counts.working += 1
        case .waitingInput: counts.waitingInput += 1
        case .finished: counts.finished += 1
        case .error: counts.error += 1
        case .stale: counts.stale += 1
        }
    }

    // MARK: - Single-Pass Projection & Reconciliation

    fileprivate static func projectAndReconcile(
        entry: ResolvedAggregateEntry,
        previous: DeckSession? = nil,
        projectIndex: DeckProjectIndex,
        candidateRecords: [SessionReadRecord] = [],
        disconnected: Bool = false,
        isPreviouslySuperseded: Bool = false,
        recoveredResult: SessionStateWatermark? = nil
    ) -> (session: DeckSession, reconciledWatermark: SessionStateWatermark?, keptPrevious: Bool) {
        let aggregate = entry.aggregate
        let hostVisitedAt = entry.hostVisitedAt
        let hasPersistentHostEntry = entry.hasPersistentHost
        let externalLink = entry.externalLink
        let workspaceOverride = entry.workspaceOverride
        let isOwnerProxy = entry.isOwnerProxy
        let primaryRecord = candidateRecords.first
        let offlineResult = disconnected && previous?.monitorDisconnected == true && previous?.host == entry.host
            && previous?.instances == aggregate.instances
            ? previous?.confirmedResult : nil
        let evidence = recoveredResult ?? offlineResult
            ?? (isOwnerProxy ? nil : aggregate.turnEvidence(after: previous, host: entry.host, record: primaryRecord))
        // A transient host-index change during loss cannot redirect the original
        // completion or count as a visit to it. Only live continuity reaches here.
        let keepOriginalHost = (evidence?.state == .finished || evidence?.state == .error)
            && previous?.latestTurnEvidence == evidence
            && evidence?.resultHost != nil && evidence?.resultHost != .init(entry.host)
            && (aggregate.rootInstance?.primaryState == .stale || aggregate.rootInstance?.reason == "exited")
        let host = keepOriginalHost ? previous?.host ?? entry.host : entry.host
        // A new scan can replay a previous turn even after its successor lost monitoring.
        // Compare event times, never capturedAt, updatedAt or the time of the loss.
        if let previous, aggregate.isSuperseded(
            by: previous,
            evidence: evidence,
            isPreviouslySuperseded: isPreviouslySuperseded
        ) {
            var current = previous
            current.pendingHostQuestions = []
            return (current, nil, true)
        }
        let rootInstance = aggregate.rootInstance
        let state = aggregate.aggregatedState
        let matchingStateInstances = aggregate.instances.filter { instance in
            guard instance.primaryState == state else { return false }
            guard state == .error else { return true }
            // Native groups retain ended workers after the owner has handled their errors.
            return instance.participation != "auxiliary" && (
                instance.lifecycle == .alive || instance.instanceId == aggregate.rootInstanceId
                || aggregate.attentionInstances.contains(instance.instanceId)
            )
        }
        let representative = (rootInstance?.primaryState == state ? rootInstance : nil)
            ?? matchingStateInstances.first
            ?? rootInstance

        let reason = aggregate.effectiveReason

        let cwd = rootInstance?.metadata.cwd?.nonEmptyTrimmed
            ?? aggregate.instances.lazy.compactMap { $0.metadata.cwd?.nonEmptyTrimmed }.first
        let rawWorkspaceRoot = rootInstance?.metadata.workspaceRoot?.nonEmptyTrimmed
            ?? aggregate.instances.lazy.compactMap { $0.metadata.workspaceRoot?.nonEmptyTrimmed }.first
        let workspaceRoot = workspaceOverride?.nonEmptyTrimmed ?? rawWorkspaceRoot
        let project = projectIndex.resolve(workspaceRoot ?? cwd)

        let rawTitle = rootInstance?.metadata.title?.nonEmptyTrimmed
            ?? aggregate.instances.lazy.compactMap { $0.metadata.title?.nonEmptyTrimmed }.first
            ?? rootInstance?.activitySummary?.nonEmptyTrimmed

        let model = rootInstance?.metadata.model?.nonEmptyTrimmed
            ?? aggregate.instances.lazy.compactMap { $0.metadata.model?.nonEmptyTrimmed }.first
        let harnessVersion = rootInstance?.metadata.harnessVersion?.nonEmptyTrimmed
            ?? aggregate.instances.lazy.compactMap { $0.metadata.harnessVersion?.nonEmptyTrimmed }.first

        let aliveBlockers = aggregate.aliveBlockers

        let summary: String? = {
            switch state {
            case .waitingInput:
                return aliveBlockers.lazy.compactMap { $0.summary?.nonEmptyTrimmed }.first
                    ?? representative?.activitySummary?.nonEmptyTrimmed
            case .error:
                return matchingStateInstances.lazy.compactMap {
                    $0.errorMessage?.nonEmptyTrimmed ?? $0.errorCode?.nonEmptyTrimmed
                }.first ?? representative?.activitySummary?.nonEmptyTrimmed
            default:
                return rootInstance?.activitySummary?.nonEmptyTrimmed
                    ?? representative?.activitySummary?.nonEmptyTrimmed
            }
        }()

        let turnGeneration = rootInstance?.turnGeneration
            ?? matchingStateInstances.map(\.turnGeneration).max()
            ?? 0
        let result = state == .error
            ? aggregate.errorResult(from: matchingStateInstances, owner: evidence, host: host, turnGeneration: turnGeneration)
            : evidence?.result(for: DeckSession.resultState(state, disconnected: disconnected, instances: aggregate.instances))
        let stateSince = result?.stateSince ?? aggregate.effectiveStateSince
        let process = aggregate.activeProcessFingerprint

        let watermark = result ?? SessionStateWatermark(
            state: state,
            stateSince: stateSince,
            turnGeneration: turnGeneration,
            rootInstanceId: aggregate.rootInstanceId
        )
        let persistedAcks = candidateRecords.compactMap(\.acknowledgement)
        let strongerRead = persistedAcks.contains { result?.suppliesMissingCounter(for: $0) == true }
        let matchedPersisted = strongerRead || persistedAcks.contains { watermark.matchesAcknowledgement($0) }
        let hasUnseenError = watermark.state == .error && !matchedPersisted

        let hasUnseenFinished: Bool
        let reconciledWatermark: SessionStateWatermark?
        if result?.state == .finished && !matchedPersisted {
            let rootID = aggregate.rootInstanceId ?? aggregate.sessionId
            let confirmedByRoot = aggregate.instances.contains {
                $0.instanceId == rootID
                    && $0.primaryState == .finished && $0.reason == "turn_completed"
                    && $0.metadata.completionRead == true
            }
            let confirmedByHostVisit: Bool
            if confirmedByRoot {
                confirmedByHostVisit = false
            } else if !keepOriginalHost, host.kind != .t3 || host.t3ThreadId != nil, let hostVisitedAt,
                      let completed = RFC3339DateParser.parse(stateSince),
                      hostVisitedAt >= completed {
                confirmedByHostVisit = true
            } else {
                confirmedByHostVisit = false
            }

            if confirmedByRoot || confirmedByHostVisit {
                hasUnseenFinished = false
                reconciledWatermark = watermark
            } else {
                hasUnseenFinished = true
                reconciledWatermark = nil
            }
        } else {
            hasUnseenFinished = false
            reconciledWatermark = strongerRead ? watermark : nil
        }

        let nativeID = aggregate.nativeSessionID
        var session = DeckSession(
            projectedSessionId: aggregate.sessionId,
            nativeSessionId: nativeID,
            harness: aggregate.harness,
            state: state,
            lifecycle: aggregate.isAlive ? .alive : .ended,
            reason: reason,
            title: DeckSession.resolveTitle(host: host, title: rawTitle, project: project, nativeID: nativeID),
            summary: summary,
            cwd: cwd,
            workspaceRoot: workspaceRoot,
            project: project,
            model: model,
            harnessVersion: harnessVersion,
            updatedAt: aggregate.updatedAt,
            stateSince: stateSince,
            turnGeneration: turnGeneration,
            rootInstanceId: aggregate.rootInstanceId,
            groupId: aggregate.groupId,
            hasDegradedNodes: aggregate.hasDegradedNodes,
            countsByState: aggregate.countsByState,
            attentionInstances: aggregate.attentionInstances,
            pendingBlockers: aliveBlockers,
            process: process,
            instances: aggregate.instances,
            host: host,
            hasPersistentHostEntry: hasPersistentHostEntry,
            hasUnseenError: hasUnseenError,
            hasUnseenFinished: hasUnseenFinished,
            externalLink: keepOriginalHost ? previous?.externalLink : externalLink ?? host.deepLink
        )
        session.latestTurnEvidence = evidence
        if result?.state == .error { session.projectedError = result }
        return (session, reconciledWatermark, false)
    }

    // MARK: - Board Projection & Ordering

    package static func boardState(from snapshot: DeckSurfaceSnapshot) -> SessionBoardState {
        buildBoardState(
            sessions: snapshot.sessions,
            projectFilter: nil,
            hostFilter: nil,
            harnessFilter: nil,
            selectedSessionID: nil,
            favorites: []
        )
    }

    private static func buildBoardState(
        sessions: [DeckSession],
        projectFilter: UUID?,
        hostFilter: DeckHostKind?,
        harnessFilter requestedHarness: DeckHarness?,
        selectedSessionID: String?,
        favorites: Set<String>,
        sessionsRevision: UInt64 = 0
    ) -> SessionBoardState {
        // Ingestion, acceptance and expiry can all remove the last card for a harness.
        let harnessFilter = requestedHarness.flatMap { harness in
            sessions.contains { $0.harness == harness } ? harness : nil
        }
        let unfiltered = (projectFilter == nil && hostFilter == nil && harnessFilter == nil)
        var pending = 0
        var working = 0
        var finished = 0
        var errors = 0
        var attention: [DeckSession] = []
        var visible: [DeckSession] = []
        if !unfiltered {
            visible.reserveCapacity(sessions.count)
        }
        var workspaceCounts: [UUID: Int] = [:]
        var hostCounts: [DeckHostKind: Int] = [:]
        var harnessCounts: [DeckHarness: Int] = [:]

        for session in sessions {
            workspaceCounts[session.project.id, default: 0] += 1
            hostCounts[session.host.kind, default: 0] += 1
            harnessCounts[session.harness, default: 0] += 1

            switch session.effectiveAttentionState {
            case .waitingInput: pending += 1
            case .working: working += 1
            case .finished: finished += 1
            case .error: errors += 1
            case .idle, .stale: break
            }
            if session.requiresAttention { attention.append(session) }

            if !unfiltered && matchesFilters(
                session,
                projectFilter: projectFilter,
                hostFilter: hostFilter,
                harnessFilter: harnessFilter
            ) {
                visible.append(session)
            }
        }

        attention.sort(by: Self.attentionEarlier)

        let visibleSessions = unfiltered ? sessions : visible
        let visibleAttentionQueue = unfiltered
            ? attention
            : attention.filter {
                matchesFilters($0, projectFilter: projectFilter, hostFilter: hostFilter, harnessFilter: harnessFilter)
            }

        let activeHarnesses = harnessCounts.keys.sorted { $0.rawValue < $1.rawValue }
        let activeHostKinds = DeckHostKind.allCases.filter { hostCounts[$0] != nil }
        let (resolvedSelectedID, resolvedSelection) = resolveSelection(
            currentSelectedID: selectedSessionID,
            in: visibleSessions
        )

        return SessionBoardState(
            sessions: sessions,
            attentionQueue: attention,
            visibleSessions: visibleSessions,
            visibleAttentionQueue: visibleAttentionQueue,
            selectedSessionID: resolvedSelectedID,
            selection: resolvedSelection,
            projectFilter: projectFilter,
            hostFilter: hostFilter,
            harnessFilter: harnessFilter,
            activeHarnesses: activeHarnesses,
            activeHostKinds: activeHostKinds,
            workspaceCounts: workspaceCounts,
            hostCounts: hostCounts,
            harnessCounts: harnessCounts,
            pendingCount: pending,
            runningCount: working,
            finishedCount: finished,
            errorCount: errors,
            favorites: favorites,
            revision: 0,
            sessionsRevision: sessionsRevision
        )
    }

    private static func matchesFilters(
        _ session: DeckSession,
        projectFilter: UUID?,
        hostFilter: DeckHostKind?,
        harnessFilter: DeckHarness?
    ) -> Bool {
        if let projectFilter, session.project.id != projectFilter {
            return false
        }
        if let hostFilter, session.host.kind != hostFilter {
            return false
        }
        if let harnessFilter, session.harness != harnessFilter {
            return false
        }
        return true
    }

    private static func resolveSelection(
        currentSelectedID: String?,
        in visible: [DeckSession]
    ) -> (String?, DeckSession?) {
        if let currentSelectedID,
           let existing = visible.first(where: { $0.id == currentSelectedID }) {
            return (existing.id, existing)
        }
        if let first = visible.first {
            return (first.id, first)
        }
        return (nil, nil)
    }

    // The Attention Queue is global. Sidebar filters and favorites never reorder it.
    private static func attentionEarlier(_ lhs: DeckSession, _ rhs: DeckSession) -> Bool {
        AttentionQueueNavigator.isEarlier(lhs, rhs)
    }

    private static func favoritedSessionIDs(in sessions: [DeckSession], favorites: Set<String>) -> Set<String> {
        guard !favorites.isEmpty else { return [] }
        var matched = Set<String>()
        matched.reserveCapacity(min(sessions.count, favorites.count))
        for session in sessions where session.isFavorite(in: favorites) {
            matched.insert(session.id)
        }
        return matched
    }

    private static func sidebarEarlier(_ lhs: DeckSession, _ rhs: DeckSession, favoritedIDs: Set<String>) -> Bool {
        let l = favoritedIDs.contains(lhs.id)
        let r = favoritedIDs.contains(rhs.id)
        if l != r { return l }
        if (lhs.displayState == .stale) != (rhs.displayState == .stale) { return lhs.displayState != .stale }
        let lActive = lhs.displayState == .waitingInput ? 0 : (lhs.displayState == .working ? 1 : 2)
        let rActive = rhs.displayState == .waitingInput ? 0 : (rhs.displayState == .working ? 1 : 2)
        if lActive != rActive { return lActive < rActive }
        let cmp = DeckSession.compareUpdatedAtDescending(lhs, rhs)
        if cmp != .orderedSame { return cmp == .orderedAscending }
        return lhs.id < rhs.id
    }

    private static func earlier(_ lhs: DeckSession, _ rhs: DeckSession, favoritedIDs: Set<String>) -> Bool {
        let l = favoritedIDs.contains(lhs.id)
        let r = favoritedIDs.contains(rhs.id)
        if l != r { return l }
        if (lhs.displayState == .stale) != (rhs.displayState == .stale) { return lhs.displayState != .stale }
        if lhs.displayState.priority != rhs.displayState.priority { return lhs.displayState.priority < rhs.displayState.priority }
        let cmp = DeckSession.compareUpdatedAtDescending(lhs, rhs)
        if cmp != .orderedSame { return cmp == .orderedAscending }
        return lhs.id < rhs.id
    }
}

private extension SessionStateWatermark {
    var resultThread: T3ThreadIdentity? {
        guard case let .t3(environment, parent, source) = resultHost,
              let hostThreadId, let environment, source == nil || source == hostThreadId else { return nil }
        return .init(threadId: hostThreadId, forkedFromThreadId: parent, environmentId: environment)
    }
}

extension MonitorSessionAggregate {
    /// Use the same owner and event identity for the first Host lookup and the board.
    package func observedRootResult(on host: DeckHost) -> SessionStateWatermark? {
        guard let root = rootInstance, root.instanceId == sessionId,
              root.primaryState == .finished || root.primaryState == .error,
              let event = resolvingNativeRoot.turnEvidence(after: nil, host: host),
              event.state == .finished || event.state == .error else { return nil }
        return event
    }
}

private extension MonitorSessionAggregate {
    func errorResult(
        from failures: [MonitorInstanceState], owner: SessionStateWatermark?, host: DeckHost, turnGeneration: Int
    ) -> SessionStateWatermark {
        var errors: [String: SessionStateWatermark.InstanceEvent] = [:]
        for instance in failures {
            errors[instance.instanceId] = .init(stateSince: instance.stateSince, turnGeneration: instance.turnGeneration)
        }
        // The owner's live state can change to stale/exited while a worker is still failing.
        if let owner, owner.state == .error, let id = owner.rootInstanceId {
            errors[id] = .init(stateSince: owner.stateSince, turnGeneration: owner.turnGeneration)
            if errors.count == 1 { return owner }
        }
        let latest = errors.values.map(\.stateSince).min {
            let order = DeckSession.compareTimestampsDescending($0, $1)
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
        var result = SessionStateWatermark(
            state: .error, stateSince: latest ?? effectiveStateSince, turnGeneration: turnGeneration,
            rootInstanceId: rootInstanceId, hostThreadId: host.t3ThreadId, forkedFrom: rootInstance?.forkedFrom
        )
        result.resultHost = .init(host)
        result.owner = turnOwner
        if !errors.isEmpty { result.errorWatermarks = errors }
        return result
    }

    func isSuperseded(
        by previous: DeckSession,
        evidence: SessionStateWatermark?,
        isPreviouslySuperseded: Bool = false
    ) -> Bool {
        if previous.rootInstanceId != rootInstanceId,
           aggregatedState == .stale || !isAlive {
            if isPreviouslySuperseded {
                return true
            }
            if previous.state == .working || previous.state == .waitingInput || previous.state == .error
                || previous.state == .finished || previous.confirmedResult != nil {
                let previousSince: String = {
                    if let latest = previous.latestTurnEvidence?.stateSince,
                       DeckSession.compareTimestampsDescending(latest, previous.stateSince) == .orderedAscending {
                        return latest
                    }
                    return previous.stateSince
                }()
                let candidateSince = evidence?.stateSince ?? effectiveStateSince
                if DeckSession.compareTimestampsDescending(candidateSince, previousSince) != .orderedAscending {
                    return true
                }
            }
        }
        guard let latest = previous.latestTurnEvidence,
              let result = evidence?.result(for: aggregatedState) else { return false }
        return DeckSession.compareTimestampsDescending(result.stateSince, latest.stateSince) == .orderedDescending
    }

    private var turnOwner: SessionStateWatermark.Owner {
        .init(harness: harness, groupId: groupId, isFork: rootInstance?.role == "fork" || rootInstance?.forkedFrom != nil)
    }

    func owns(_ event: SessionStateWatermark, on host: DeckHost, isOwnerProxy: Bool = false) -> Bool {
        guard !isOwnerProxy, let root = rootInstance,
              (root.sessionId == sessionId || host.ownerThreadGroupKey == sessionId),
              root.instanceId == (rootInstanceId ?? sessionId) else { return false }
        return event.rootInstanceId == root.instanceId && event.owner == turnOwner && event.forkedFrom == root.forkedFrom
            && event.hostThreadId == host.t3ThreadId && event.resultHost == .init(host)
    }

    // A previous completion still rules out older worker errors even when this turn
    // is unknown. Use it only for that comparison, never as a new root result.
    func lastOwnerCompletion(
        after previous: DeckSession?, host: DeckHost, record: SessionReadRecord?
    ) -> String? {
        let current = turnEvidence(after: previous, host: host, record: record)
        return [current, record?.result?.watermark, record?.acknowledgement].compactMap { event -> String? in
            guard let event, event.state == .finished || event.cancellationReason != nil,
                  owns(event, on: host) else { return nil }
            return event.stateSince
        }.min { DeckSession.compareTimestampsDescending($0, $1) == .orderedAscending }
    }

    func turnEvidence(
        after previous: DeckSession?, host: DeckHost, record: SessionReadRecord? = nil
    ) -> SessionStateWatermark? {
        guard let root = instances.first(where: { $0.instanceId == (rootInstanceId ?? sessionId) }),
              groupId != nil || root.parentInstanceId == nil else { return nil }
        var observed = SessionStateWatermark(
            state: root.primaryState, stateSince: root.stateSince, turnGeneration: root.turnGeneration,
            rootInstanceId: root.instanceId, hostThreadId: host.t3ThreadId, forkedFrom: root.forkedFrom,
            reason: root.reason
        )
        observed.resultHost = .init(host)
        observed.owner = turnOwner
        if observed.cancellationReason != nil
            || root.primaryState == .working || root.primaryState == .waitingInput || root.primaryState == .idle
            || root.primaryState == .error
            || (root.primaryState == .finished && root.reason == "turn_completed" && aggregatedState != .stale) {
            // MonitorCore restores the pre-compaction state with PostCompact's timestamp.
            // Preserve the terminal event while the aggregate still displays working.
            if root.primaryState == .working, root.reason == "compacting",
               let prior = record?.latestResult, record?.result?.retired != true,
               prior.errorWatermarks == nil, owns(prior, on: host),
               observed.turnGeneration == prior.turnGeneration,
               DeckSession.compareTimestampsDescending(root.stateSince, prior.stateSince) != .orderedDescending {
                if previous?.latestTurnEvidence == prior || record?.result?.compactingSince == root.stateSince {
                    return prior
                }
                // An explicit PreCompact after a gap can precede any live terminal replay.
                // A plain working scan or a conflicting intervening turn cannot do this.
                if previous == nil, prior.state == .finished {
                    return prior
                }
            }
            if let saved = record?.result, observed.matchesSource(saved.watermark),
               observed.rootInstanceId == saved.watermark.rootInstanceId, saved.watermark.errorWatermarks == nil {
                let sameCounter = observed.turnGeneration == saved.watermark.turnGeneration
                if observed.state == saved.watermark.state, observed.cancellationReason == saved.watermark.cancellationReason {
                    if saved.replaySince == root.stateSince && (sameCounter || observed.turnGeneration == 0) {
                        return saved.watermark
                    }
                    // A scan-only monitor can stay at generation zero throughout.
                    // Bind the restore to the explicit compacting event and its owner.
                    if let start = saved.compactingSince, sameCounter, saved.retired != true,
                       owns(saved.watermark, on: host), previous == nil || previous?.latestTurnEvidence == saved.watermark,
                       DeckSession.compareTimestampsDescending(root.stateSince, start) != .orderedDescending {
                        return saved.watermark
                    }
                }
            }
            // Keep stronger evidence when a disk scan replays a result without its live counter.
            if observed.turnGeneration == 0, observed.result(for: root.primaryState) != nil {
                let live = previous?.harness == harness ? previous?.latestTurnEvidence : nil
                for case let prior? in [live, record?.latestResult] where prior.turnGeneration != 0 {
                    guard prior.errorWatermarks == nil, observed.hostThreadId == prior.hostThreadId,
                          observed.cancellationReason == prior.cancellationReason,
                          observed.matchesAcknowledgement(prior) else { continue }
                    return prior
                }
            }
            return observed
        }
        // Host visits are checked independently by HostCompletionReadState. A
        // refresh without a new turn cannot revoke the live owner's completion.
        if previous?.latestTurnEvidence?.state == .finished { observed.resultHost = nil }
        guard root.primaryState == .stale || (root.primaryState == .finished && root.reason == "exited"),
              let previous, previous.harness == harness,
              let prior = previous.latestTurnEvidence, observed.matchesSource(prior),
              prior.turnGeneration == root.turnGeneration || previous.turnGeneration == root.turnGeneration else { return nil }
        if let process = root.process,
           let original = previous.instances.first(where: { $0.instanceId == root.instanceId })?.process,
           process.pid != original.pid || process.startedAt != original.startedAt { return nil }
        return prior
    }
}

extension DeckSession {
    fileprivate mutating func acknowledge(preserving record: SessionReadRecord?) -> SessionStateWatermark {
        hasUnseenError = false
        hasUnseenFinished = false
        // A worker can fail after its owner was accepted. Keep both acknowledgements
        // under the one visible session so removing the worker cannot revive the owner.
        let result = watermark
        guard let errors = result.errorWatermarks, let saved = record?.acknowledgement,
              saved.state == .finished else { return result }
        var owner: SessionStateWatermark
        if isRetainedReminder {
            guard record?.result?.hasObserved(saved) == true else { return result }
            owner = saved
        } else if isOwnerProxy {
            guard saved.hostThreadId == result.hostThreadId,
                  let savedHost = saved.resultHost,
                  let resultHost = result.resultHost,
                  savedHost.matches(resultHost, threadId: result.hostThreadId) else { return result }
            owner = saved
        } else {
            guard let live = latestTurnEvidence, live.state == .finished,
                  live.matchesAcknowledgement(saved) else { return result }
            owner = live
        }
        owner.errorWatermarks = errors
        owner.resultHost = result.resultHost
        return owner
    }

    public init(
        aggregate: MonitorSessionAggregate,
        projects: [DeckProject],
        acknowledged: SessionStateWatermark? = nil,
        host: DeckHost = .statusOnly(kind: .unknownTerminal),
        hasPersistentHostEntry: Bool = false,
        externalLink: String? = nil
    ) {
        self = SessionStateEngine.projectAndReconcile(
            entry: SessionStateEngine.ResolvedAggregateEntry(
                aggregate: aggregate.resolvingNativeRoot,
                host: host,
                hostVisitedAt: nil,
                hasPersistentHost: hasPersistentHostEntry,
                externalLink: externalLink,
                isSubagent: false,
                workspaceOverride: nil
            ),
            projectIndex: DeckProjectIndex(projects),
            candidateRecords: acknowledged.map { [SessionReadRecord(acknowledgement: $0)] } ?? []
        ).session
    }
}

extension DeckSession {
    /// T3 can publish a question after acknowledgement or loss of the Codex writer.
    /// Use the same eligibility for observing T3 and presenting its pending requests.
    package var canReceiveHostQuestions: Bool { !hostQuestionSources.isEmpty }

    fileprivate var ownerHostQuestionSources: [String] {
        guard host.kind == .t3, acceptsOwnerQuestions else { return [] }
        var sources: [String] = []
        if let rawOwner = ownerQuestionSourceID?.nonEmptyTrimmed {
            sources.append(rawOwner)
        } else if let root = rootInstanceId?.nonEmptyTrimmed, root != id {
            sources.append(root)
        }
        if !sources.contains(id) {
            sources.append(id)
        }
        return sources
    }

    fileprivate var hostQuestionSources: [String] {
        guard host.kind == .t3 else { return [] }
        return ownerHostQuestionSources + delegatedQuestionSources
    }

    private var acceptsOwnerQuestions: Bool {
        guard !isOwnerProxy, harness.supportsT3AsyncQuestions,
              !isCancelled, !isTerminalExitReason, state.canHaveHostQuestions,
              let root = rootInstanceId.flatMap({ id in instances.first { $0.instanceId == id } }) ?? instances.first,
              root.harness.supportsT3AsyncQuestions,
              root.primaryState.canHaveHostQuestions, !Self.isTerminalExitReason(root.reason)
        else { return false }
        if state == .stale || root.primaryState == .stale { return hasPersistentHostEntry }
        return root.lifecycle == .alive || (root.primaryState == .finished && hasPersistentHostEntry)
    }
}

private extension Dictionary where Key == String {
    func sortedCanonicalFirst() -> [(key: String, value: Value)] {
        sorted { lhs, rhs in
            let lCanon = T3ThreadIdentity.isCanonicalKey(lhs.key)
            let rCanon = T3ThreadIdentity.isCanonicalKey(rhs.key)
            if lCanon != rCanon { return lCanon }
            return lhs.key < rhs.key
        }
    }
}

private extension DeckState {
    var canHaveHostQuestions: Bool {
        self == .working || self == .waitingInput || self == .finished || self == .stale
    }
}
