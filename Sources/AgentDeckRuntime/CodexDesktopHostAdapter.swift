import AgentDeckDomain
import Foundation
import SQLite3

/// Strictly read-only (`SQLITE_OPEN_READONLY`) WAL-cached reader for `~/.codex/state_5.sqlite`
/// `threads.originator` (to disambiguate Codex Desktop, T3 Code, and terminal `codex-tui`) and
/// Codex Desktop's local read-state stores (`~/.codex/sqlite/codex.db` `automation_runs.read_at` /
/// `inbox_items.read_at` and `~/.codex/.codex-global-state.sqlite` `electron-thread-read-state-v1`).
///
/// Concrete and local-substitutable: pass a temporary `databaseURL` / `databasePath` / `codexHome`
/// in tests for real SQLite correlation, or `.disabled` (`databaseURL: nil`) for zero disk I/O.
public final class CodexSQLiteOriginatorReader: @unchecked Sendable {
    struct DesktopDatabaseReadState: Equatable, Sendable {
        var readAtByThreadID: [String: Date] = [:]
        var unreadAutomationThreadIDs: Set<String> = []

        static let empty = Self()
    }

    struct GlobalReadState: Equatable, Sendable {
        var localUnread: [HostCompletionEvidence.LocalIdentity: Set<String>] = [:]

        static let unavailable = Self()
    }

    struct ReadStateGeneration: Equatable, Sendable {
        var desktopDB: UInt64 = 0
        var globalStateDB: UInt64 = 0
    }

    private struct RawElectronThreadReadState: Decodable {
        let version: Int?
        let unreadByIdentity: [String: [String: [String]]]?
    }

    public let databaseURL: URL?
    private let cache = ReadOnlySQLiteSnapshotCache<[String: String]>(initialValue: [:])
    let reminderCache = ReadOnlySQLiteSnapshotCache<[String: ReminderMetadata]>(initialValue: [:])
    private let desktopReadCache = ReadOnlySQLiteSnapshotCache<DesktopDatabaseReadState>(initialValue: .empty)
    private let globalReadStateCache = ReadOnlySQLiteSnapshotCache<GlobalReadState>(initialValue: .unavailable)
    private let statsLock = NSLock()
    private var _databaseOpenCount = 0
    private var _lastConsumedReadStateGeneration = ReadStateGeneration()

    public var databasePath: String? {
        databaseURL?.path
    }

    var codexHomeURL: URL? {
        databaseURL?.deletingLastPathComponent()
    }

    var codexDesktopDatabasePath: String? {
        codexHomeURL?.appendingPathComponent("sqlite/codex.db").path
    }

    var codexGlobalStateDatabasePath: String? {
        codexHomeURL?.appendingPathComponent(".codex-global-state.sqlite").path
    }

    var databaseOpenCount: Int {
        statsLock.withLock { _databaseOpenCount }
    }

    public static let disabled = CodexSQLiteOriginatorReader(databaseURL: nil)

    public init(databaseURL: URL?) {
        self.databaseURL = databaseURL.map { URL(fileURLWithPath: DeckProject.normalizePath($0.path)) }
    }

    public convenience init(databasePath: String?) {
        self.init(databaseURL: databasePath?.nonEmptyTrimmed.map { URL(fileURLWithPath: $0) })
    }

    public convenience init(codexHome: URL) {
        self.init(databaseURL: codexHome.appendingPathComponent("state_5.sqlite"))
    }

    public static func standard(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> CodexSQLiteOriginatorReader {
        let codexHome = environment["CODEX_HOME"]?.nonEmptyTrimmed
            ?? URL(fileURLWithPath: homeDirectory).appendingPathComponent(".codex").path
        return CodexSQLiteOriginatorReader(codexHome: URL(fileURLWithPath: codexHome))
    }

    func originatorsSnapshot() -> (value: [String: String], generation: UInt64) {
        guard let dbPath = databasePath else {
            return ([:], 0)
        }
        return cache.valueWithGeneration(watchedPaths: [dbPath, dbPath + "-wal"]) {
            self.readOriginators(databasePath: dbPath)
        }
    }

    func hasOriginatorChanges(since generation: UInt64) -> Bool {
        guard let path = databasePath else { return false }
        return cache.generation != generation || cache.needsRefresh(watchedPaths: [path, path + "-wal"])
    }

    public func originator(forNativeSessionId nativeId: String) -> String? {
        guard let key = nativeId.nonEmptyTrimmed else {
            return nil
        }
        return originatorsSnapshot().value[key]
    }

    func hasReadStateChanges(since generation: ReadStateGeneration) -> Bool {
        guard let desktopPath = codexDesktopDatabasePath,
              let globalPath = codexGlobalStateDatabasePath else {
            return false
        }
        let desktopChanged = desktopReadCache.generation != generation.desktopDB
            || desktopReadCache.needsRefresh(watchedPaths: [desktopPath, desktopPath + "-wal"])
        if desktopChanged {
            return true
        }
        return globalReadStateCache.generation != generation.globalStateDB
            || globalReadStateCache.needsRefresh(watchedPaths: [globalPath, globalPath + "-wal"])
    }

    func readDesktopReadStateWithGeneration() -> (
        desktop: DesktopDatabaseReadState,
        global: GlobalReadState,
        generation: ReadStateGeneration
    ) {
        guard let desktopPath = codexDesktopDatabasePath,
              let globalPath = codexGlobalStateDatabasePath else {
            return (.empty, .unavailable, ReadStateGeneration())
        }
        let desktopLoaded = desktopReadCache.valueWithGeneration(
            watchedPaths: [desktopPath, desktopPath + "-wal"]
        ) {
            self.readCodexDesktopDatabase(at: desktopPath)
        }
        let globalLoaded = globalReadStateCache.valueWithGeneration(
            watchedPaths: [globalPath, globalPath + "-wal"]
        ) {
            self.readCodexGlobalState(at: globalPath)
        }
        let generation = ReadStateGeneration(
            desktopDB: desktopLoaded.generation,
            globalStateDB: globalLoaded.generation
        )
        statsLock.withLock { _lastConsumedReadStateGeneration = generation }
        return (
            desktop: desktopLoaded.value,
            global: globalLoaded.value,
            generation: generation
        )
    }

    private static func epochTimestampToDate(_ raw: Double) -> Date? {
        guard raw.isFinite, raw > 0 else { return nil }
        // Codex Desktop stores `read_at` in epoch milliseconds (13 digits); tolerate epoch seconds too.
        let seconds = raw >= 10_000_000_000 ? raw / 1000.0 : raw
        return Date(timeIntervalSince1970: seconds)
    }

    private func readCodexDesktopDatabase(at databasePath: String) -> DesktopDatabaseReadState {
        ReadOnlySQLiteSnapshotCache<DesktopDatabaseReadState>.withReadOnlyDatabase(
            at: databasePath,
            busyTimeoutMs: 150
        ) { db in
            var result = DesktopDatabaseReadState()

            let automationSQL = "SELECT thread_id, status, read_at FROM automation_runs WHERE thread_id IS NOT NULL;"
            var automationStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, automationSQL, -1, &automationStmt, nil) == SQLITE_OK,
               let automationStmt {
                defer { sqlite3_finalize(automationStmt) }
                while sqlite3_step(automationStmt) == SQLITE_ROW {
                    guard let idPtr = sqlite3_column_text(automationStmt, 0) else { continue }
                    guard let threadId = String(cString: idPtr).nonEmptyTrimmed else { continue }
                    let status = sqlite3_column_text(automationStmt, 1)
                        .map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
                        ?? ""
                    let readType = sqlite3_column_type(automationStmt, 2)
                    if readType == SQLITE_INTEGER || readType == SQLITE_FLOAT {
                        if status != "IN_PROGRESS",
                           let readAt = Self.epochTimestampToDate(sqlite3_column_double(automationStmt, 2)) {
                            if let existing = result.readAtByThreadID[threadId] {
                                result.readAtByThreadID[threadId] = max(existing, readAt)
                            } else {
                                result.readAtByThreadID[threadId] = readAt
                            }
                        }
                    } else if status == "PENDING_REVIEW" || status == "ACCEPTED" {
                        result.unreadAutomationThreadIDs.insert(threadId)
                    }
                }
            }

            let inboxSQL = "SELECT thread_id, MAX(read_at) FROM inbox_items WHERE thread_id IS NOT NULL AND read_at IS NOT NULL GROUP BY thread_id;"
            var inboxStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, inboxSQL, -1, &inboxStmt, nil) == SQLITE_OK,
               let inboxStmt {
                defer { sqlite3_finalize(inboxStmt) }
                while sqlite3_step(inboxStmt) == SQLITE_ROW {
                    guard let idPtr = sqlite3_column_text(inboxStmt, 0),
                          let threadId = String(cString: idPtr).nonEmptyTrimmed else { continue }
                    let readType = sqlite3_column_type(inboxStmt, 1)
                    guard readType == SQLITE_INTEGER || readType == SQLITE_FLOAT,
                          let readAt = Self.epochTimestampToDate(sqlite3_column_double(inboxStmt, 1)) else {
                        continue
                    }
                    if let existing = result.readAtByThreadID[threadId] {
                        result.readAtByThreadID[threadId] = max(existing, readAt)
                    } else {
                        result.readAtByThreadID[threadId] = readAt
                    }
                }
            }

            return result
        } ?? .empty
    }

    private func readCodexGlobalState(at databasePath: String) -> GlobalReadState {
        ReadOnlySQLiteSnapshotCache<GlobalReadState>.withReadOnlyDatabase(
            at: databasePath,
            busyTimeoutMs: 150
        ) { db in
            let sql = "SELECT value FROM settings WHERE scope = 'global' AND key = 'electron-thread-read-state-v1' LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return .unavailable
            }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW,
                  let valPtr = sqlite3_column_text(stmt, 0) else {
                return .unavailable
            }
            let rawJSON = String(cString: valPtr)
            guard let data = rawJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(RawElectronThreadReadState.self, from: data),
                  decoded.version == 1,
                  let unreadByIdentity = decoded.unreadByIdentity else {
                return .unavailable
            }
            var state = GlobalReadState()
            for (account, byHost) in unreadByIdentity where account.nonEmptyTrimmed != nil {
                for (host, ids) in byHost where host == "local" || host.hasPrefix("local:") {
                    let identity = HostCompletionEvidence.LocalIdentity(account: account, host: host)
                    state.localUnread[identity] = Set(ids.compactMap(\.nonEmptyTrimmed))
                }
            }
            return state
        } ?? .unavailable
    }

    private func readOriginators(databasePath: String) -> [String: String] {
        ReadOnlySQLiteSnapshotCache<[String: String]>.withReadOnlyDatabase(
            at: databasePath,
            busyTimeoutMs: 150
        ) { db in
            self.statsLock.withLock { self._databaseOpenCount += 1 }
            let sql = "SELECT id, originator FROM threads WHERE id IS NOT NULL AND originator IS NOT NULL;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return [:]
            }
            defer { sqlite3_finalize(stmt) }

            var map: [String: String] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idPtr = sqlite3_column_text(stmt, 0),
                      let origPtr = sqlite3_column_text(stmt, 1) else {
                    continue
                }
                let id = String(cString: idPtr)
                let originator = String(cString: origPtr)
                if !id.isEmpty, !originator.isEmpty {
                    map[id] = originator
                }
            }
            return map
        } ?? [:]
    }
}

extension CodexSQLiteOriginatorReader: HostReadStateProvider {
    public var hostKind: DeckHostKind { .codexDesktop }

    public var hasVisitChanges: Bool {
        let seen = statsLock.withLock { _lastConsumedReadStateGeneration }
        return hasReadStateChanges(since: seen)
    }

    public func isMonitoringEnabled(t3Enabled: Bool) -> Bool {
        databaseURL != nil
    }
}

/// Track Codex Desktop changes. An elapsed deadline is never evidence of a visit.
public final class CodexDesktopReadStateProvider: HostReadStateProvider, @unchecked Sendable {
    public static let defaultReadStateGraceInterval: TimeInterval = 3.0

    struct ResolutionSession {
        var originatorGeneration: UInt64?
        var reminderGeneration: UInt64?
        var resultOwners: [String: String] = [:]
        var loadedReadState: (
            desktop: CodexSQLiteOriginatorReader.DesktopDatabaseReadState,
            global: CodexSQLiteOriginatorReader.GlobalReadState,
            generation: CodexSQLiteOriginatorReader.ReadStateGeneration
        )?
    }

    public let hostKind: DeckHostKind = .codexDesktop

    private let reader: CodexSQLiteOriginatorReader
    private let nowProvider: @Sendable () -> Date
    private let lock = NSLock()
    private var hasActiveSessions = false
    private var lastOriginatorGeneration: UInt64?
    private var lastReminderGeneration: UInt64?
    private var lastConsumedGeneration = CodexSQLiteOriginatorReader.ReadStateGeneration()

    /// Keep the graceInterval label for callers of the previous initializer. It no longer implies a read.
    public init(
        reader: CodexSQLiteOriginatorReader,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        graceInterval _: TimeInterval = CodexDesktopReadStateProvider.defaultReadStateGraceInterval
    ) {
        self.reader = reader
        self.nowProvider = nowProvider
    }

    public var hasVisitChanges: Bool {
        let (active, seenGen, originators, reminders) = lock.withLock {
            (hasActiveSessions, lastConsumedGeneration, lastOriginatorGeneration, lastReminderGeneration)
        }
        if let reminders, reader.hasReminderChanges(since: reminders) { return true }
        if let originators, reader.hasOriginatorChanges(since: originators) { return true }
        return active && reader.hasReadStateChanges(since: seenGen)
    }

    public func isMonitoringEnabled(t3Enabled: Bool) -> Bool {
        reader.databaseURL != nil
    }

    func completionEvidence(
        nativeThreadID threadID: String, session: inout ResolutionSession
    ) -> HostCompletionEvidence {
        let readState = session.loadedReadState ?? {
            let loaded = reader.readDesktopReadStateWithGeneration()
            session.loadedReadState = loaded
            return loaded
        }()

        let desktop = readState.desktop
        let unread = desktop.unreadAutomationThreadIDs.contains(threadID)
            ? [:] : readState.global.localUnread.mapValues { $0.contains(threadID) }
        let readAt = desktop.readAtByThreadID[threadID].flatMap { $0 <= nowProvider() ? $0 : nil }
        return .codex(nativeID: threadID, readAt: readAt, unreadByIdentity: unread)
    }

    func resolveReminders(
        _ reminders: [SavedSessionResult], at now: Date,
        session: inout ResolutionSession, hosts: inout ResolvedSnapshotHosts
    ) {
        let codex = reminders.compactMap { result -> (String, SavedSessionResult)? in
            guard case .codexDesktop(let id, _) = result.host else { return nil }
            return (id, result)
        }
        // Capture an existing receipt while the owner is still visible. The
        // thread can be deleted before the first scan without its writer.
        var selection = session.resultOwners.mapValues { _ in "" }
        for (id, result) in codex { selection[id] = result.watermark.stateSince }
        guard !selection.isEmpty else { return }
        let loaded = reader.reminderMetadata(for: selection)
        for (native, id) in session.resultOwners {
            hosts.codexReceiptStores[id] = loaded.value[native]?.receiptStore
        }
        if !codex.isEmpty { session.reminderGeneration = loaded.generation }
        for (id, result) in codex {
            let event = result.watermark
            guard let metadata = loaded.value[id] else { continue }
            if let source = metadata.missingFromStore {
                if result.codexReceiptStore == source { hosts.retiredReminders.insert(event) }
                continue
            }
            if let root = event.rootInstanceId { hosts.codexReceiptStores[root] = metadata.receiptStore }
            let newer = metadata.resultState == event.state && metadata.newerStart.map { $0 <= now } == true
            if metadata.archived || newer {
                hosts.retiredReminders.insert(event)
            } else if event.state == .finished && metadata.confirmedRead {
                hosts.reminderVisits[event] = .codexReceipt(nativeID: id)
            } else if event.state == .finished {
                hosts.reminderVisits[event] = completionEvidence(
                    nativeThreadID: id, session: &session
                )
            }
        }
    }

    func finishResolutionSession(_ session: ResolutionSession) {
        lock.withLock {
            lastOriginatorGeneration = session.originatorGeneration
            lastReminderGeneration = session.reminderGeneration
            hasActiveSessions = session.loadedReadState != nil
            if let loaded = session.loadedReadState {
                lastConsumedGeneration = loaded.generation
            }
        }
    }
}
