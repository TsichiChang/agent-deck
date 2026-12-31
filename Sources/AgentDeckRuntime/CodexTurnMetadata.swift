import AgentDeckDomain
import Foundation
import SQLite3

enum CodexTurnStatus: String, Sendable {
    case completed, failed, interrupted

    var state: DeckState {
        switch self {
        case .completed: .finished
        case .failed: .error
        case .interrupted: .idle
        }
    }
}

struct CodexTurnMetadata: Sendable {
    let threadID: String
    let turnID: String
    let status: CodexTurnStatus?
    let startedAt: Int64
    let completedAt: Int64
    let readTurnID: String?
    let archived: Bool

    init(threadID: String, turnID: String, status: String, startedAt: Int64, completedAt: Int64,
         readTurnID: String? = nil, archived: Bool = false) {
        self.archived = archived
        self.threadID = threadID
        self.turnID = turnID
        self.status = CodexTurnStatus(rawValue: status)
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.readTurnID = readTurnID
    }
}

protocol CodexTurnMetadataReading: Sendable {
    func latestCodexTurn(threadID: String) async throws -> CodexTurnMetadata?
}

extension CodexSQLiteOriginatorReader {
    /// Read only the paginated projection used by the bundled Codex scanner.
    /// Never fall back to the rollout, error payload or thread items.
    func latestTurnMetadata(threadID: String) -> CodexTurnMetadata? {
        guard let databasePath, let history = codexHomeURL?.appendingPathComponent("thread_history_1.sqlite"),
              !threadID.isEmpty, !threadID.utf8.contains(0) else { return nil }
        let indexSQL = "SELECT id FROM threads WHERE id = ? AND history_mode = 'paginated'"
        guard Self.readRow(at: databasePath, sql: indexSQL, threadID: threadID, decode: {
            sqlite3_column_text($0, 0).map { String(cString: $0) }
        }) == threadID else { return nil }

        // A receipt may already exist before the last live row goes stale.
        // It is usable only with this exact native turn on the desktop Host.
        let thread = reminderMetadata(for: [threadID: ""]).value[threadID]
        // Select the latest turn BEFORE validating it. A later in-progress turn
        // must prevent a match with an earlier, already completed one.
        let sql = """
            WITH latest AS (
                SELECT thread_id, turn_id, status, started_at, completed_at, rollout_ordinal
                FROM thread_turns WHERE thread_id = ? ORDER BY rollout_ordinal DESC LIMIT 1
            )
            SELECT thread_id, turn_id, status, started_at, completed_at FROM latest
            WHERE typeof(rollout_ordinal) = 'integer' AND rollout_ordinal >= 0
              AND typeof(turn_id) = 'text' AND typeof(status) = 'text'
              AND NOT EXISTS (
                  SELECT 1 FROM thread_turns AS other
                  WHERE other.thread_id = latest.thread_id AND other.turn_id <> latest.turn_id
                    AND (other.started_at = latest.started_at OR other.rollout_ordinal = latest.rollout_ordinal)
              )
            """
        return Self.readRow(at: history.path, sql: sql, threadID: threadID) { statement in
            guard let id = sqlite3_column_text(statement, 0),
                  let turn = sqlite3_column_text(statement, 1),
                  let status = sqlite3_column_text(statement, 2),
                  sqlite3_column_type(statement, 3) == SQLITE_INTEGER,
                  sqlite3_column_type(statement, 4) == SQLITE_INTEGER else { return nil }
            return CodexTurnMetadata(
                threadID: String(cString: id), turnID: String(cString: turn), status: String(cString: status),
                startedAt: sqlite3_column_int64(statement, 3), completedAt: sqlite3_column_int64(statement, 4),
                readTurnID: thread?.readTurn, archived: thread?.archived == true
            )
        }
    }

    private static func readRow<Value: Sendable>(
        at path: String, sql: String, threadID: String, decode: (OpaquePointer) -> Value?
    ) -> Value? {
        ReadOnlySQLiteSnapshotCache<Value>.withReadOnlyDatabase(at: path) { db -> Value? in
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
            return threadID.withCString {
                defer { sqlite3_finalize(statement) }
                guard sqlite3_bind_text(statement, 1, $0, -1, nil) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_ROW, let value = decode(statement),
                      sqlite3_step(statement) == SQLITE_DONE else { return nil }
                return value
            }
        } ?? nil
    }
}

/// A scan generation is not a Codex rollout ordinal. Bind the last live disk scan
/// to a unique native start, and reject results older than that live observation.
struct CodexTurnLookup: Sendable {
    struct Key: Hashable {
        let sessionID: String
        let hostKind: DeckHostKind
        let environment: String?
        let hostFork: String?
        let evidence: SessionStateWatermark

        init?(_ session: DeckSession, evidence: SessionStateWatermark) {
            sessionID = session.id
            hostKind = session.host.kind
            switch session.host {
            case .t3(let identity):
                guard let thread = identity.threadId, thread == evidence.hostThreadId, !identity.isSubagent else { return nil }
                environment = identity.environmentId
            case .codexDesktop(let nativeID, _):
                guard nativeID == session.nativeSessionId else { return nil }
                environment = nil
            default:
                guard hostKind != .t3 && hostKind != .codexDesktop else { return nil }
                environment = nil
            }
            hostFork = session.host.lineageMetadata?.forkedFromId
            self.evidence = evidence
        }
    }

    let key: Key
    let threadID: String
    let host: DeckHost
    let harness: DeckHarness
    let hasPersistentHost: Bool
    let process: MonitorProcessFingerprint?
    let start: TimeInterval
    let lastSeen: TimeInterval

    init?(_ session: DeckSession) {
        // Only scan.js buildDiskSnapshot supplies this inferred, in-progress
        // signature. Retry, ordinary working activity and degraded scans do not
        // establish a turn start. Codex's projected timestamps use whole seconds.
        guard session.harness.rawValue == "codex", session.isMonitoringAvailable, !session.isOwnerProxy,
              let evidence = session.latestTurnEvidence, evidence.state == .working,
              let root = session.instances.first(where: { $0.instanceId == evidence.rootInstanceId }),
              root.instanceId == "codex:" + session.nativeSessionId, root.sessionId == root.instanceId,
              session.id == root.sessionId || session.host.ownerThreadGroupKey == session.id,
              root.harness == session.harness, root.parentInstanceId == nil, session.groupId == nil,
              root.primaryState == .working, root.reason == "unknown", root.confidence == "inferred",
              root.blindSpots.contains("transient_retry"), root.blindSpots.contains("approval_state"),
              root.blindSpots.contains("user_question"), !root.blindSpots.contains("turn_boundary"),
              let start = RFC3339DateParser.parse(evidence.stateSince)?.timeIntervalSince1970,
              let seen = RFC3339DateParser.parse(root.lastSeenAt)?.timeIntervalSince1970,
              start > 0, start == start.rounded(), seen >= start + 1,
              let key = Key(session, evidence: evidence) else { return nil }
        self.key = key
        threadID = session.nativeSessionId
        host = session.host
        harness = session.harness
        hasPersistentHost = session.hasPersistentHostEntry
        process = root.process
        self.start = start
        lastSeen = seen
    }

    func matches(_ session: DeckSession) -> Bool {
        guard !session.isMonitoringAvailable,
              session.isStale || session.reason == "exited" || (session.state == .working && session.instances.count == 1),
              let evidence = session.latestTurnEvidence else { return false }
        return Key(session, evidence: evidence) == key
    }

    /// The board filters out ended terminals before projection (ADR-0004).
    /// A hidden row is only evidence of loss if the same root actually exited.
    func matchesExit(_ row: MonitorSessionAggregate) -> Bool {
        guard (row.sessionId == key.sessionID || row.sessionId == key.evidence.rootInstanceId),
              row.harness == harness, !row.isAlive, !row.isOrphanSubagent,
              row.rootInstanceId == key.evidence.rootInstanceId, let root = row.rootInstance,
              root.instanceId == row.rootInstanceId, root.turnGeneration == key.evidence.turnGeneration,
              root.forkedFrom == key.evidence.forkedFrom, root.primaryState == .finished, root.reason == "exited"
        else { return false }
        return root.process == nil || root.process == process
    }

    func result(from metadata: CodexTurnMetadata) -> SessionStateEngine.RecoveredTurn? {
        guard metadata.threadID == threadID, metadata.turnID.nonEmptyTrimmed != nil,
              Double(metadata.startedAt) == start, Double(metadata.completedAt) > lastSeen,
              metadata.completedAt < 253_402_300_800 else { return nil } // RFC 3339 ends at year 9999.
        guard let status = metadata.status else { return nil }
        let timestamp = Date(timeIntervalSince1970: Double(metadata.completedAt))
        let evidence = key.evidence
        let result = SessionStateWatermark(
            state: status.state, stateSince: timestamp.ISO8601Format(.init(includingFractionalSeconds: true)),
            turnGeneration: evidence.turnGeneration, rootInstanceId: evidence.rootInstanceId,
            hostThreadId: evidence.hostThreadId, forkedFrom: evidence.forkedFrom,
            reason: status == .interrupted ? "user_interrupted" : nil
        )
        var update: HostResultUpdate?
        if case .codexDesktop(let nativeID, _) = host, nativeID == threadID {
            if metadata.archived {
                update = .removed
            } else if status == .completed, metadata.readTurnID == metadata.turnID {
                update = .observed(.codex(nativeID: nativeID, readAt: nil, unreadByIdentity: [:], readTurnID: metadata.turnID))
            }
        }
        return .init(sessionID: key.sessionID, harness: harness, host: host,
                     hasPersistentHost: hasPersistentHost, result: result, hostUpdate: update)
    }
}
