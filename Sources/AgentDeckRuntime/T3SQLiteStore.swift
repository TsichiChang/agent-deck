import AgentDeckDomain
import Foundation
import SQLite3

// MARK: - T3 Identity Value Models

public struct T3IdentityMatch: Equatable, Sendable {
    public var nativeId: String
    public var identity: T3ThreadIdentity
    public var lastVisitedAt: Date?
    // A wall-clock open of this thread, distinct from activity and read markers.
    var openedAt: Date?
    var run: HostCompletionEvidence.T3Run?
    var completedAt: Date?
    var pendingQuestions: [MonitorPendingBlocker] = []
    public var isArchived: Bool
    public var isDeleted: Bool

    public init(
        nativeId: String,
        identity: T3ThreadIdentity,
        lastVisitedAt: Date? = nil,
        isArchived: Bool = false,
        isDeleted: Bool = false
    ) {
        self.nativeId = nativeId
        self.identity = identity
        self.lastVisitedAt = lastVisitedAt
        self.isArchived = isArchived
        self.isDeleted = isDeleted
    }

    func completionEvidence(now: Date) -> HostCompletionEvidence {
        return .t3(nativeID: nativeId, run: run, visitedAt: lastVisitedAt.flatMap { $0 <= now ? $0 : nil },
                   completedAt: completedAt)
    }

    public var isActive: Bool {
        !isArchived && !isDeleted
    }
}

public struct T3IdentityCatalog: Equatable, Sendable {
    public var environmentId: String?
    struct ThreadChange: Equatable, Sendable {
        var removedAt: Date?
        var started: HostCompletionEvidence.T3Run?
        var startedAt: Date?
    }
    var threadChanges: [String: ThreadChange] = [:]
    private let byDriverAndNativeId: [String: T3IdentityMatch]
    private let byNativeId: [String: T3IdentityMatch]
    private let ownerKeysByThreadId: [String: Set<String>]

    private static let t3Harnesses: [DeckHarness] = ["claude", "codex", "agy", "pi"].compactMap(DeckHarness.init(rawValue:))

    public static let empty = T3IdentityCatalog(environmentId: nil, matches: [])

    public init(environmentId: String?, matches: [T3IdentityMatch]) {
        self.environmentId = environmentId?.nonEmptyTrimmed
        var driverMap: [String: T3IdentityMatch] = [:]
        var plainMap: [String: T3IdentityMatch] = [:]
        var ownerKeys: [String: Set<String>] = [:]
        // Prefer active (`!isArchived && !isDeleted`) matches over archived/deleted rows, preserving newest-first order within each tier.
        for match in matches {
            if let existingPlain = plainMap[match.nativeId] {
                if !existingPlain.isActive && match.isActive {
                    plainMap[match.nativeId] = match
                }
            } else {
                plainMap[match.nativeId] = match
            }
            if let driver = match.identity.driver?.lowercased() {
                let composite = "\(driver)|\(match.nativeId)"
                if let existingDriver = driverMap[composite] {
                    if !existingDriver.isActive && match.isActive {
                        driverMap[composite] = match
                    }
                } else {
                    driverMap[composite] = match
                }
            }
            if match.isActive, !match.identity.isSubagent, let threadId = match.identity.threadId {
                ownerKeys[threadId, default: []].insert(match.nativeId)
                if let driver = match.identity.driver?.lowercased(),
                   let harness = Self.t3Harnesses.first(where: { Self.expectedT3Drivers(for: $0).contains(driver) }) {
                    ownerKeys[threadId, default: []].insert("\(harness.rawValue):\(match.nativeId)")
                }
            }
        }
        self.byDriverAndNativeId = driverMap
        self.byNativeId = plainMap
        self.ownerKeysByThreadId = ownerKeys
    }

    package func ownerSessionKeys(forThreadID threadId: String) -> Set<String> {
        ownerKeysByThreadId[threadId] ?? []
    }

    public func match(harness: DeckHarness, nativeSessionIDs: [String]) -> T3IdentityMatch? {
        let expectedDrivers = Self.expectedT3Drivers(for: harness)
        guard !expectedDrivers.isEmpty else { return nil }
        for rawId in nativeSessionIDs {
            guard let candidate = rawId.nonEmptyTrimmed else { continue }
            for driver in expectedDrivers {
                if let exact = byDriverAndNativeId["\(driver)|\(candidate)"] {
                    return exact
                }
            }
            if let fallback = byNativeId[candidate] {
                if let rowDriver = fallback.identity.driver?.lowercased(),
                   !rowDriver.isEmpty,
                   !expectedDrivers.contains(rowDriver) {
                    continue
                }
                return fallback
            }
        }
        return nil
    }

    func resolveReminders(_ reminders: [SavedSessionResult], at now: Date, hosts: inout ResolvedSnapshotHosts) {
        for result in reminders {
            guard case .t3(let owner) = result.host, owner.environmentId == environmentId,
                  let root = result.watermark.rootInstanceId, let id = owner.threadId,
                  let occurred = RFC3339DateParser.parse(result.watermark.stateSince) else { continue }
            hosts.resultUpdates[result.watermark] = .unavailable
            if let change = threadChanges[id] {
                if let removed = change.removedAt, removed <= now {
                    hosts.resultUpdates[result.watermark] = .removed
                    continue
                }
                if let started = change.startedAt, started > occurred, started <= now,
                   let next = change.started, let prior = result.t3Run,
                   next.id != prior.id, next.ordinal > prior.ordinal {
                    hosts.resultUpdates[result.watermark] = .superseded(startedAt: started)
                    continue
                }
            }
            let native = MonitorSessionProjector.extractNativeSessionID(from: root, harness: result.harness)
            guard let match = self.match(harness: result.harness, nativeSessionIDs: [native]),
                  match.isActive, !match.identity.isSubagent, match.identity.threadId == owner.threadId,
                  match.identity.forkedFromThreadId == owner.forkedFromThreadId,
                  result.t3Run == nil || match.run == result.t3Run else { continue }
            hosts.resultUpdates[result.watermark] = .observed(match.completionEvidence(now: now))
        }
    }

    public static func expectedT3Drivers(for harness: DeckHarness) -> [String] {
        guard harness.hostMetadata.processHostPolicy.allowsT3Correlation else { return [] }
        return harness.hostMetadata.driverAliases + [harness.rawValue]
    }
}

// MARK: - Single Shared WAL-Cached Read-Only T3 SQLite Store

/// Strictly read-only (`SQLITE_OPEN_READONLY`) WAL-cached `statev2.sqlite` store serving BOTH
/// thread/fork/subagent/visit correlation AND active `projection_projects` discovery from one
/// shared `ReadOnlySQLiteSnapshotCache`.
///
/// Per ADR-0002, thread and run statuses never substitute for monitor state.
/// A pending input request is independent of whether the agent is still working.
public final class T3SQLiteStore: @unchecked Sendable {
    private struct CachedStateSnapshot: Sendable {
        var catalog: T3IdentityCatalog
        var rawProjects: [DeckProject]

        static let empty = CachedStateSnapshot(catalog: .empty, rawProjects: [])
    }

    private let databasePathProvider: @Sendable () -> String
    private let environmentIdPathProvider: @Sendable () -> String
    private let isDisabled: Bool

    private let stateCache = ReadOnlySQLiteSnapshotCache<CachedStateSnapshot>(initialValue: .empty)
    private let statsLock = NSLock()
    private var _databaseOpenCount = 0
    private var _lastConsumedCatalogGeneration: UInt64 = 0

    var databaseOpenCount: Int {
        statsLock.withLock { _databaseOpenCount }
    }

    public init(
        databasePathProvider: @escaping @Sendable () -> String,
        environmentIdPathProvider: @escaping @Sendable () -> String,
        isDisabled: Bool = false
    ) {
        self.databasePathProvider = databasePathProvider
        self.environmentIdPathProvider = environmentIdPathProvider
        self.isDisabled = isDisabled
    }

    public convenience init(
        databasePath: String,
        environmentIdPath: String? = nil,
        isDisabled: Bool = false
    ) {
        let normalizedDB = T3Paths.normalizePath(databasePath)
        let normalizedEnvID = environmentIdPath.map(T3Paths.normalizePath)
            ?? URL(fileURLWithPath: normalizedDB)
                .deletingLastPathComponent()
                .appendingPathComponent("environment-id").path
        self.init(
            databasePathProvider: { normalizedDB },
            environmentIdPathProvider: { normalizedEnvID },
            isDisabled: isDisabled
        )
    }

    public static let disabled = T3SQLiteStore(
        databasePathProvider: { "/nonexistent/statev2.sqlite" },
        environmentIdPathProvider: { "/nonexistent/environment-id" },
        isDisabled: true
    )

    private var watchedDatabasePaths: [String] {
        let db = databasePathProvider()
        return [db, db + "-wal", environmentIdPathProvider()]
    }

    public var snapshotGeneration: UInt64 {
        guard !isDisabled else { return 0 }
        return stateCache.generation
    }

    public var needsRefresh: Bool {
        guard !isDisabled else { return false }
        return stateCache.needsRefresh(watchedPaths: watchedDatabasePaths)
    }

    /// True if either `statev2.sqlite` changed on disk OR another consumer (such as `listProjects()`)
    /// already reloaded the shared WAL cache to a newer generation since the caller's last read.
    public func hasChanges(since generation: UInt64) -> Bool {
        guard !isDisabled else { return false }
        return stateCache.generation != generation || stateCache.needsRefresh(watchedPaths: watchedDatabasePaths)
    }

    public var hasUnconsumedCatalogChanges: Bool {
        guard !isDisabled else { return false }
        let lastSeen = statsLock.withLock { _lastConsumedCatalogGeneration }
        return hasChanges(since: lastSeen)
    }

    public func identityCatalog() -> T3IdentityCatalog {
        loadStateSnapshot().value.catalog
    }

    public func identityCatalogWithGeneration(
        reminderThreads: Set<String> = []
    ) -> (catalog: T3IdentityCatalog, generation: UInt64) {
        let loaded = loadStateSnapshot(reminderThreads: reminderThreads)
        statsLock.withLock { _lastConsumedCatalogGeneration = loaded.generation }
        return (loaded.value.catalog, loaded.generation)
    }

    /// Returns active non-archived, non-deleted `projection_projects` folders that currently exist on disk,
    /// served from the exact same WAL-cached `statev2.sqlite` snapshot as `identityCatalog()`.
    public func readProjects() -> [DeckProject] {
        guard !isDisabled else { return [] }
        let rawProjects = loadStateSnapshot().value.rawProjects
        let fm = FileManager.default
        return rawProjects.filter { project in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: project.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    public func listProjects() async -> [DeckProject] {
        guard !isDisabled else { return [] }
        return await Task.detached(priority: .utility) { [self] in
            self.readProjects()
        }.value
    }

    private func loadStateSnapshot(
        reminderThreads: Set<String> = []
    ) -> (value: CachedStateSnapshot, generation: UInt64) {
        guard !isDisabled else { return (.empty, 0) }
        let dbPath = databasePathProvider()
        let envIdPath = environmentIdPathProvider()
        let selection = Dictionary(uniqueKeysWithValues: reminderThreads.map { ($0, "") })
        return stateCache.valueWithGeneration(watchedPaths: [dbPath, dbPath + "-wal", envIdPath], selection: selection) {
            let environmentId = T3Paths.readEnvironmentId(at: envIdPath)
            return ReadOnlySQLiteSnapshotCache<CachedStateSnapshot>.withReadOnlyDatabase(at: dbPath) { db in
                self.statsLock.withLock { self._databaseOpenCount += 1 }
                let matches = Self.queryIdentityMatches(db: db, environmentId: environmentId)
                var catalog = T3IdentityCatalog(environmentId: environmentId, matches: matches)
                if !reminderThreads.isEmpty {
                    catalog.threadChanges = Self.threadChanges(db: db, threads: reminderThreads)
                }
                return CachedStateSnapshot(catalog: catalog, rawProjects: Self.queryRawProjects(db: db))
            } ?? .empty
        }
    }

    // Catalog matches also inherit the project's and subagent's status. Only the
    // visible thread itself can retire a reminder, even after provider cleanup.
    private static func threadChanges(
        db: OpaquePointer, threads: Set<String>
    ) -> [String: T3IdentityCatalog.ThreadChange] {
        let runs = ["thread_id", "run_id", "ordinal", "status", "payload_json"].allSatisfy { (column: String) in
            sqlite3_table_column_metadata(db, nil, "orchestration_v2_projection_runs", column,
                                          nil, nil, nil, nil, nil) == SQLITE_OK
        }
        // Run ordinals are per visible thread. A queued/cancelled request may advance
        // the provider's ordinal without executing, or a new provider may take over.
        let join = runs ? """
            LEFT JOIN orchestration_v2_projection_runs r ON r.run_id = (
              SELECT n.run_id FROM orchestration_v2_projection_runs n
              WHERE n.thread_id = t.thread_id AND n.status <> 'queued'
                AND CASE WHEN json_valid(n.payload_json) THEN json_type(n.payload_json, '$.startedAt') END = 'text'
              ORDER BY n.ordinal DESC LIMIT 1
            ) AND r.thread_id = t.thread_id
            """ : ""
        let sql = """
            SELECT t.thread_id, t.archived_at, t.deleted_at,
                   \(runs ? "r.run_id, r.ordinal, json_extract(r.payload_json, '$.startedAt')" : "NULL, NULL, NULL")
            FROM orchestration_v2_projection_threads t \(join)
            WHERE t.thread_id = ?1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
        defer { sqlite3_finalize(stmt) }
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(stmt, column).map { String(cString: $0) }?.nonEmptyTrimmed
        }
        var result: [String: T3IdentityCatalog.ThreadChange] = [:]
        for id in threads where !id.utf8.contains(0) {
            guard sqlite3_reset(stmt) == SQLITE_OK,
                  sqlite3_bind_text(stmt, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW, text(0) == id else { continue }
            let removed = [text(1), text(2)].compactMap(RFC3339DateParser.parse).min()
            var change = T3IdentityCatalog.ThreadChange(removedAt: removed)
            if let run = text(3), sqlite3_column_type(stmt, 4) == SQLITE_INTEGER {
                change.started = .init(id: run, ordinal: sqlite3_column_int64(stmt, 4))
                change.startedAt = RFC3339DateParser.parse(text(5))
            }
            if sqlite3_step(stmt) == SQLITE_DONE { result[id] = change }
        }
        return result
    }

    private static let nativeIDSQL = """
        COALESCE(
          CASE WHEN json_valid(pt.payload_json) THEN json_extract(pt.payload_json, '$.nativeThreadRef.nativeId') END,
          pt.provider_session_id
        )
        """

    private static func providerDriverSQL(_ alias: String) -> String {
        """
        COALESCE(
          NULLIF(TRIM(\(alias).driver), ''),
          CASE WHEN json_valid(\(alias).payload_json)
            AND json_type(\(alias).payload_json, '$.nativeThreadRef.driver') = 'text'
            THEN NULLIF(TRIM(json_extract(\(alias).payload_json, '$.nativeThreadRef.driver')), '')
          END
        )
        """
    }

    private static func queryIdentityMatches(db: OpaquePointer, environmentId: String?) -> [T3IdentityMatch] {
        // Some T3 databases only expose the thread projection. Keep identity resolution
        // and the monitor timestamp comparison available without the run projection.
        func hasColumn(_ table: String, _ column: String) -> Bool {
            sqlite3_table_column_metadata(
                db, nil, table, column,
                nil, nil, nil, nil, nil
            ) == SQLITE_OK
        }
        func hasRunColumn(_ column: String) -> Bool {
            hasColumn("orchestration_v2_projection_runs", column)
        }
        let hasRuns = ["thread_id", "ordinal", "completed_at"].allSatisfy(hasRunColumn)
        let hasRunID = hasRuns && hasRunColumn("run_id")
        let hasProviderThreadID = hasColumn("orchestration_v2_projection_provider_threads", "provider_thread_id")
        let hasActiveProviderThreadID = hasProviderThreadID
            && hasColumn("orchestration_v2_projection_threads", "active_provider_thread_id")
        let checkProvider = hasRuns && hasRunColumn("provider_thread_id") && hasProviderThreadID
        let runJoin = hasRuns ? """
        LEFT JOIN orchestration_v2_projection_runs r
          ON r.thread_id = pt.thread_id AND r.ordinal = pt.last_run_ordinal
        """ : ""
        let ownerDriverExpr = providerDriverSQL("opt")
        let activeProviderOrder = hasActiveProviderThreadID
            ? "CASE WHEN ot.active_provider_thread_id IS NOT NULL AND opt.provider_thread_id = ot.active_provider_thread_id THEN 1 ELSE 0 END DESC,"
            : ""
        let activeProviderJoin = hasActiveProviderThreadID
            ? "LEFT JOIN orchestration_v2_projection_threads ot ON ot.thread_id = opt.thread_id"
            : ""
        // A fork owns its visits and deep link even when rootThreadId points to
        // the original conversation. Only subagents inherit their parent's
        // visible thread. Materialize `lineage` once so SQLite never flattens it
        // into an O(N^2) per-row full table JSON scan inside the recursive step.
        // Walk down from owners so cycles cannot recurse.
        // Thread and provider status are intentionally omitted (ADR-0002).
        let sql = """
        WITH RECURSIVE lineage(thread_id, parent_id, fork_source) AS MATERIALIZED (
          SELECT thread_id, CASE WHEN json_valid(payload_json) THEN
            CASE WHEN json_extract(payload_json, '$.lineage.relationshipToParent') = 'subagent'
              THEN COALESCE(
                json_extract(payload_json, '$.lineage.parentThreadId'),
                json_extract(payload_json, '$.lineage.rootThreadId')
              )
            END
          END,
          CASE WHEN json_valid(payload_json) THEN
            CASE WHEN json_extract(payload_json, '$.lineage.relationshipToParent') = 'fork'
              THEN json_extract(payload_json, '$.lineage.parentThreadId')
            END
          END
          FROM orchestration_v2_projection_threads
        ), subagents(thread_id, parent_id) AS MATERIALIZED (
          SELECT thread_id, parent_id FROM lineage WHERE parent_id IS NOT NULL
        ), owners(thread_id, target_id, fork_source) AS (
          SELECT thread_id, thread_id, fork_source FROM lineage WHERE parent_id IS NULL
          UNION ALL
          SELECT child.thread_id, owner.target_id, owner.fork_source
          FROM owners owner JOIN subagents child ON child.parent_id = owner.thread_id
        ), owner_drivers(thread_id, driver) AS MATERIALIZED (
          SELECT thread_id, driver
          FROM (
            SELECT
              opt.thread_id AS thread_id,
              \(ownerDriverExpr) AS driver,
              ROW_NUMBER() OVER (
                PARTITION BY opt.thread_id
                ORDER BY
                  \(activeProviderOrder)
                  opt.updated_at DESC,
                  COALESCE(opt.last_run_ordinal, 0) DESC
              ) AS rn
            FROM orchestration_v2_projection_provider_threads opt
            JOIN lineage ol ON ol.thread_id = opt.thread_id AND ol.parent_id IS NULL
            \(activeProviderJoin)
            WHERE \(ownerDriverExpr) IS NOT NULL
          )
          WHERE rn = 1
        )
        SELECT
          \(nativeIDSQL) AS native_id,
          \(providerDriverSQL("pt")) AS driver,
          pt.thread_id AS source_thread_id,
          COALESCE(rt.thread_id, t.thread_id) AS target_thread_id,
          COALESCE(rt.project_id, t.project_id) AS project_id,
          COALESCE(rt.title, t.title) AS title,
          p.workspace_root AS workspace_root,
          CASE WHEN rt.thread_id IS NOT NULL THEN
            CASE WHEN json_valid(rt.payload_json) THEN json_extract(rt.payload_json, '$.worktreePath') END
          ELSE
            CASE WHEN json_valid(t.payload_json) THEN json_extract(t.payload_json, '$.worktreePath') END
          END AS worktree_path,
          (
            t.archived_at IS NOT NULL
            OR (rt.thread_id IS NOT NULL AND rt.archived_at IS NOT NULL)
            OR (p.project_id IS NOT NULL AND p.archived_at IS NOT NULL)
          ) AS is_archived,
          (
            t.deleted_at IS NOT NULL
            OR (rt.thread_id IS NOT NULL AND rt.deleted_at IS NOT NULL)
            OR (p.project_id IS NOT NULL AND p.deleted_at IS NOT NULL)
          ) AS is_deleted,
          CASE WHEN json_valid(COALESCE(rt.payload_json, t.payload_json))
            THEN json_extract(COALESCE(rt.payload_json, t.payload_json), '$.lastVisitedAt')
          END AS last_visited_at,
          \(hasRuns ? "r.thread_id, r.completed_at" : "NULL, NULL"),
          owners.fork_source, origin.title,
          CASE WHEN json_valid(COALESCE(rt.payload_json, t.payload_json))
            THEN json_extract(COALESCE(rt.payload_json, t.payload_json), '$.opens.openedAt')
          END AS opened_at_ms,
          CASE WHEN json_valid(t.payload_json)
            AND json_extract(t.payload_json, '$.lineage.relationshipToParent') = 'subagent'
            THEN 1 ELSE 0
          END AS is_subagent,
          \(hasRunID ? "r.run_id" : "NULL"),
          \(checkProvider ? "r.provider_thread_id <> pt.provider_thread_id" : "0") AS different_provider,
          \(hasRunID ? "r.ordinal" : "NULL"),
          od.driver AS owner_driver
        FROM orchestration_v2_projection_provider_threads pt
        JOIN orchestration_v2_projection_threads t ON t.thread_id = pt.thread_id
        \(runJoin)
        LEFT JOIN owners ON owners.thread_id = t.thread_id
        LEFT JOIN orchestration_v2_projection_threads rt ON rt.thread_id = owners.target_id
        LEFT JOIN owner_drivers od ON od.thread_id = rt.thread_id
        LEFT JOIN orchestration_v2_projection_threads origin
          ON origin.thread_id = owners.fork_source AND origin.deleted_at IS NULL AND origin.archived_at IS NULL
        LEFT JOIN projection_projects p ON p.project_id = COALESCE(rt.project_id, t.project_id)
        WHERE (
          (json_valid(pt.payload_json) AND json_extract(pt.payload_json, '$.nativeThreadRef.nativeId') IS NOT NULL)
          OR pt.provider_session_id IS NOT NULL
        )
        ORDER BY
          (is_deleted = 0 AND is_archived = 0) DESC,
          pt.updated_at DESC,
          COALESCE(pt.last_run_ordinal, 0) DESC;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        func columnText(_ index: Int32) -> String? {
            guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
            return String(cString: ptr).nonEmptyTrimmed
        }

        func columnEpochMillisecondsDate(_ index: Int32) -> Date? {
            let type = sqlite3_column_type(stmt, index)
            guard type == SQLITE_INTEGER || type == SQLITE_FLOAT else { return nil }
            let ms = sqlite3_column_double(stmt, index)
            guard ms.isFinite, ms > 0 else { return nil }
            return Date(timeIntervalSince1970: ms / 1000.0)
        }

        func resultVisit() -> Date? {
            guard let visited = DeckSession.parseISO8601(columnText(10)) else { return nil }
            // T3 clamps `$.lastVisitedAt` to the thread's latest T3 activity timestamp, while
            // recording the wall-clock click timestamp in `$.opens.openedAt` (epoch ms).
            // Require `lastVisitedAt` to exist (subagent rows inherit `opens.openedAt` without a visit),
            // then take `max(lastVisitedAt, openedAt)` so selecting a finished thread in T3 still
            // clears unread state when Codex's `stateSince` lands slightly after T3's `updatedAt`.
            let effectiveVisit = columnEpochMillisecondsDate(15).map { max(visited, $0) } ?? visited
            // Codex can round a completion down to whole seconds. If T3 knows the run,
            // a visit must also cover its precise completion, never an in-flight reply.
            if sqlite3_column_type(stmt, 11) != SQLITE_NULL {
                guard let completed = DeckSession.parseISO8601(columnText(12)), effectiveVisit >= completed else { return nil }
            }
            return effectiveVisit
        }

        let questions = pendingQuestionsBySession(db: db)
        var loaded: [T3IdentityMatch] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let nativeId = columnText(0),
                  let targetThreadId = columnText(3) else {
                continue
            }
            let identity = T3ThreadIdentity(
                threadId: targetThreadId,
                sourceThreadId: columnText(2),
                isSubagentSource: sqlite3_column_int(stmt, 16) != 0,
                forkedFromThreadId: columnText(13),
                forkedFromTitle: columnText(14),
                projectId: columnText(4),
                title: columnText(5),
                workspaceRoot: columnText(6).map(T3Paths.normalizePath),
                worktreePath: columnText(7).map(T3Paths.normalizePath),
                driver: columnText(1),
                ownerDriver: columnText(20),
                environmentId: environmentId
            )
            let isArchived = sqlite3_column_int(stmt, 8) != 0
            let isDeleted = sqlite3_column_int(stmt, 9) != 0
            var match = T3IdentityMatch(
                nativeId: nativeId,
                identity: identity,
                isArchived: isArchived,
                isDeleted: isDeleted
            )
            // A provider rotation can leave two native threads pointing to the same ordinal.
            if sqlite3_column_int(stmt, 18) == 0 {
                if let runID = columnText(17), sqlite3_column_type(stmt, 19) == SQLITE_INTEGER {
                    match.run = .init(id: runID, ordinal: sqlite3_column_int64(stmt, 19))
                }
                match.completedAt = RFC3339DateParser.parse(columnText(12))
                match.lastVisitedAt = resultVisit()
                if DeckSession.parseISO8601(columnText(10)) != nil {
                    match.openedAt = columnEpochMillisecondsDate(15)
                }
            }
            if !questions.isEmpty, let source = identity.sourceThreadId,
               let pending = questions[SessionKey(threadID: source, nativeID: nativeId)] {
                match.pendingQuestions = pending
            }
            loaded.append(match)
        }
        return loaded
    }

    private struct SessionKey: Hashable {
        let threadID: String
        let nativeID: String
    }

    // Start with the indexed pending requests. Older T3 databases can lack these
    // projections, so keep the optional query independent of identity resolution.
    private static func pendingQuestionsBySession(db: OpaquePointer) -> [SessionKey: [MonitorPendingBlocker]] {
        // Older projections lack run status. Keep their explicit pending requests until
        // resolution or supersession. The monitor still excludes cancelled/exited sessions.
        func hasRunColumn(_ name: String) -> Bool {
            sqlite3_table_column_metadata(
                db, nil, "orchestration_v2_projection_runs", name, nil, nil, nil, nil, nil
            ) == SQLITE_OK
        }
        let hasStatus = hasRunColumn("status")
        let completed = hasStatus ? "r.status = 'completed'" : "r.completed_at IS NOT NULL"
        let eligibleRun = hasStatus
            ? "r.status IN ('preparing', 'starting', 'running', 'waiting', 'completed')"
            : "r.ordinal = pt.last_run_ordinal"
        // A queued message can advance the provider ordinal before the current
        // run finishes. Only a subsequent executed run supersedes its questions.
        var supersedes = hasStatus ? "newer.status <> 'queued'" : "1"
        if hasStatus && hasRunColumn("payload_json") {
            // Match T3's last-executed-run rule for a cancelled queued message.
            supersedes += """
             AND NOT (newer.status = 'cancelled' AND
                CASE WHEN json_valid(newer.payload_json)
                    THEN json_extract(newer.payload_json, '$.startedAt') END IS NULL)
            """
        }
        let sql = """
        SELECT q.thread_id, \(nativeIDSQL), q.runtime_request_id, q.created_at
        FROM orchestration_v2_projection_runtime_requests q
        JOIN orchestration_v2_projection_nodes n ON n.node_id = q.node_id AND n.thread_id = q.thread_id
        JOIN orchestration_v2_projection_runs r ON r.run_id = n.run_id AND r.thread_id = q.thread_id
        JOIN orchestration_v2_projection_provider_threads pt
          ON pt.provider_thread_id = r.provider_thread_id AND pt.thread_id = q.thread_id
        JOIN orchestration_v2_projection_threads t
          ON t.thread_id = q.thread_id
         AND (t.active_provider_thread_id = pt.provider_thread_id
              OR (t.active_provider_thread_id IS NULL AND \(completed)))
        WHERE q.status = 'pending' AND q.kind = 'user_input' AND q.resolved_at IS NULL
          AND CASE WHEN json_valid(q.payload_json)
                   THEN json_extract(q.payload_json, '$.responseCapability.type') END = 'message'
          AND \(eligibleRun)
          -- Provider rotation can leave the previous provider's last ordinal unchanged.
          AND NOT EXISTS (
            SELECT 1 FROM orchestration_v2_projection_runs newer
            WHERE newer.thread_id = r.thread_id AND newer.ordinal > r.ordinal
              AND \(supersedes)
          )
        ORDER BY q.created_at, q.runtime_request_id
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var result: [SessionKey: [MonitorPendingBlocker]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let thread = sqlite3_column_text(stmt, 0),
                  let native = sqlite3_column_text(stmt, 1),
                  let request = sqlite3_column_text(stmt, 2),
                  let created = sqlite3_column_text(stmt, 3) else { continue }
            let key = SessionKey(threadID: String(cString: thread), nativeID: String(cString: native))
            result[key, default: []].append(MonitorPendingBlocker(
                blockerId: "t3:" + String(cString: request), kind: "user_question", requestedAt: String(cString: created)
            ))
        }
        return result
    }

    private static func queryRawProjects(db: OpaquePointer) -> [DeckProject] {
        let sql = """
        SELECT project_id, workspace_root
        FROM projection_projects
        WHERE deleted_at IS NULL AND archived_at IS NULL
        ORDER BY updated_at DESC
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var seen = Set<String>()
        var projects: [DeckProject] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let pathPtr = sqlite3_column_text(stmt, 1) else { continue }
            let normalized = T3Paths.normalizePath(String(cString: pathPtr))
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            let rawID = sqlite3_column_text(stmt, 0).map { String(cString: $0) }
            let id = DeckProject.stableProjectID(rawID: rawID, normalizedPath: normalized)
            projects.append(DeckProject(id: id, path: normalized))
        }
        return projects
    }
}
