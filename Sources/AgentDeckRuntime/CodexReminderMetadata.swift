import AgentDeckDomain
import Foundation
import SQLite3

extension CodexSQLiteOriginatorReader {
    struct ReminderMetadata: Sendable {
        let archived: Bool
        let paginated: Bool
        let readTurn: String?
        var receiptStore: String?
        var missingFromStore: String?
        var confirmedReadTurnID: String?
        var resultState: DeckState?
        var newerStart: Date?
    }

    private var historyPath: String? { codexHomeURL?.appendingPathComponent("thread_history_1.sqlite").path }

    private var reminderPaths: [String] {
        [databasePath, historyPath].compactMap { $0 }.flatMap { [$0, $0 + "-wal"] }
    }

    func hasReminderChanges(since generation: UInt64) -> Bool {
        guard databasePath != nil else { return false }
        return reminderCache.generation != generation || reminderCache.needsRefresh(watchedPaths: reminderPaths)
    }

    /// The selection is part of the cache key. A later completion on the same thread
    /// must be matched again even if the host hasn't written another WAL frame.
    func reminderMetadata(for selection: [String: String]) -> (value: [String: ReminderMetadata], generation: UInt64) {
        guard let databasePath, let historyPath else { return ([:], 0) }
        return reminderCache.valueWithGeneration(watchedPaths: reminderPaths, selection: selection) {
            let fileID = SQLiteFileStamp.inspect(databasePath).fileID
            var result = ReadOnlySQLiteSnapshotCache<ReminderMetadata>.withReadOnlyDatabase(at: databasePath) {
                Self.readThreads($0, selection: selection, fileID: fileID)
            } ?? [:]
            guard fileID == SQLiteFileStamp.inspect(databasePath).fileID else { return [:] }
            if selection.contains(where: { !$0.value.isEmpty && result[$0.key]?.paginated == true }) {
                ReadOnlySQLiteSnapshotCache<ReminderMetadata>.withReadOnlyDatabase(at: historyPath) { db in
                    Self.checkTurns(db, selection: selection, result: &result)
                }
            }
            return result
        }
    }

    private static func readThreads(
        _ db: OpaquePointer, selection: [String: String], fileID: String?
    ) -> [String: ReminderMetadata] {
        func has(_ table: String, _ column: String) -> Bool {
            sqlite3_table_column_metadata(db, nil, table, column, nil, nil, nil, nil, nil) == SQLITE_OK
        }
        let receipts = ["thread_id", "first_unread_turn", "last_published_turn", "revision"].allSatisfy {
            has("thread_read_receipts", $0)
        }
        let sql = """
            SELECT t.originator, \(has("threads", "archived") ? "t.archived" : "NULL"),
                   \(has("threads", "history_mode") ? "t.history_mode" : "NULL"),
                   \(receipts ? "r.thread_id, r.first_unread_turn, r.last_published_turn, r.revision" : "NULL, NULL, NULL, NULL"),
                   t.id, schema_version
            FROM (SELECT ?1 AS id) target CROSS JOIN pragma_schema_version
            LEFT JOIN threads t ON t.id=target.id
            \(receipts ? "LEFT JOIN thread_read_receipts r ON r.thread_id=target.id" : "")
            """
        var result: [String: ReminderMetadata] = [:]
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return result }
        defer { sqlite3_finalize(stmt) }
        for id in selection.keys where !id.utf8.contains(0) {
            guard bind(id, to: stmt), sqlite3_step(stmt) == SQLITE_ROW else { continue }
            let source = fileID.map { "\($0):\(sqlite3_column_int64(stmt, 8))" }
            // Migration 0061 keeps receipts across index rebuilds. Test both rows in
            // one SQLite statement, and only compare the same file and schema.
            if receipts, sqlite3_column_type(stmt, 7) == SQLITE_NULL, sqlite3_column_type(stmt, 3) == SQLITE_NULL {
                if sqlite3_step(stmt) == SQLITE_DONE, let source {
                    result[id] = .init(archived: false, paginated: false, readTurn: nil, missingFromStore: source)
                }
                continue
            }
            guard text(stmt, 7) == id,
                  DeckHostKind.codexDesktop.descriptor.matchesCodexOriginator(text(stmt, 0)) else { continue }
            let archived = sqlite3_column_type(stmt, 1) == SQLITE_INTEGER && sqlite3_column_int64(stmt, 1) == 1
            // An empty string is explicitly unread. A NULL from a missing join is not a receipt.
            let present = text(stmt, 3) == id && text(stmt, 6) != nil
            let read = present && sqlite3_column_type(stmt, 4) == SQLITE_NULL
            let metadata = ReminderMetadata(archived: archived, paginated: text(stmt, 2) == "paginated",
                                            readTurn: read ? text(stmt, 5) : nil, receiptStore: present ? source : nil)
            if sqlite3_step(stmt) == SQLITE_DONE { result[id] = metadata }
        }
        return result
    }

    private static func checkTurns(
        _ db: OpaquePointer, selection: [String: String], result: inout [String: ReminderMetadata]
    ) {
        // The monitor doesn't carry Codex's turn ID. Require a unique matching
        // terminal second before using a receipt for that specific native turn.
        let sql = """
            WITH latest AS (
                SELECT turn_id, rollout_ordinal, started_at, status
                FROM thread_turns WHERE thread_id=?1 ORDER BY rollout_ordinal DESC LIMIT 1
            )
            SELECT t.turn_id, t.status,
                   CASE WHEN typeof(t.rollout_ordinal)='integer' AND t.rollout_ordinal>=0
                          AND typeof(l.rollout_ordinal)='integer' AND l.rollout_ordinal>t.rollout_ordinal
                          AND typeof(l.turn_id)='text' AND trim(l.turn_id)<>'' AND l.turn_id<>t.turn_id
                          AND l.status IN ('inProgress','completed','failed','interrupted')
                        THEN l.started_at END
            FROM thread_turns t CROSS JOIN latest l
            WHERE t.thread_id=?1 AND t.completed_at=?2 AND typeof(t.completed_at)='integer'
            LIMIT 2
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        for (id, timestamp) in selection {
            guard var metadata = result[id], metadata.paginated, !metadata.archived,
                  let end = RFC3339DateParser.parse(timestamp), bind(id, to: stmt),
                  sqlite3_bind_int64(stmt, 2, Int64(end.timeIntervalSince1970)) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW, let turn = text(stmt, 0) else { continue }
            guard let raw = text(stmt, 1), let status = CodexTurnStatus(rawValue: raw),
                  status != .interrupted else { continue }
            metadata.resultState = status.state
            if sqlite3_column_type(stmt, 2) == SQLITE_INTEGER {
                let start = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
                if start > end { metadata.newerStart = start }
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { continue }
            if metadata.resultState == .finished, metadata.readTurn == turn {
                metadata.confirmedReadTurnID = turn
            }
            result[id] = metadata
        }
    }

    private static func text(_ stmt: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(stmt, column) == SQLITE_TEXT, let value = sqlite3_column_text(stmt, column) else { return nil }
        return String(cString: value).nonEmptyTrimmed
    }

    private static func bind(_ id: String, to stmt: OpaquePointer) -> Bool {
        sqlite3_reset(stmt) == SQLITE_OK &&
            sqlite3_bind_text(stmt, 1, id, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
    }
}
