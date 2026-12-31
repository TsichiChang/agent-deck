import AgentDeckDomain
import Foundation
import SQLite3

package struct CodexTurnMetadata: Sendable {
    package let threadID: String
    package let turnID: String
    package let status: String
    package let startedAt: Int64
    package let completedAt: Int64
}

package protocol CodexTurnMetadataReading: Sendable {
    func latestCodexTurn(threadID: String) async throws -> CodexTurnMetadata?
}

extension HostResolver: CodexTurnMetadataReading {
    package func latestCodexTurn(threadID: String) async throws -> CodexTurnMetadata? {
        guard let path = codexOriginatorReader.databasePath,
              let history = codexOriginatorReader.codexHomeURL?.appendingPathComponent("thread_history_1.sqlite")
        else { return nil }
        return await HostBackgroundExecutor.run {
            typealias Reader = ReadOnlySQLiteSnapshotCache<CodexTurnMetadata?>
            let indexed = Reader.withReadOnlyDatabase(at: path) { db in
                let sql = "SELECT id FROM threads WHERE id = ? AND history_mode = 'paginated'"
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return false }
                defer { sqlite3_finalize(statement) }
                return threadID.withCString {
                    sqlite3_bind_text(statement, 1, $0, -1, nil) == SQLITE_OK
                        && sqlite3_step(statement) == SQLITE_ROW && sqlite3_step(statement) == SQLITE_DONE
                }
            }
            guard indexed == true else { return nil }
            return Reader.withReadOnlyDatabase(at: history.path) { db -> CodexTurnMetadata? in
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
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
                defer { sqlite3_finalize(statement) }
                return threadID.withCString {
                    guard sqlite3_bind_text(statement, 1, $0, -1, nil) == SQLITE_OK,
                          sqlite3_step(statement) == SQLITE_ROW,
                          let id = sqlite3_column_text(statement, 0),
                          let turn = sqlite3_column_text(statement, 1),
                          let status = sqlite3_column_text(statement, 2),
                          sqlite3_column_type(statement, 3) == SQLITE_INTEGER,
                          sqlite3_column_type(statement, 4) == SQLITE_INTEGER else { return nil }
                    let metadata = CodexTurnMetadata(
                        threadID: String(cString: id), turnID: String(cString: turn), status: String(cString: status),
                        startedAt: sqlite3_column_int64(statement, 3), completedAt: sqlite3_column_int64(statement, 4)
                    )
                    return sqlite3_step(statement) == SQLITE_DONE ? metadata : nil
                }
            } ?? nil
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
        guard session.harness.rawValue == "codex", session.isMonitoringAvailable,
              let evidence = session.latestTurnEvidence, evidence.state == .working,
              let root = session.instances.first(where: { $0.instanceId == evidence.rootInstanceId }),
              root.instanceId == "codex:" + session.nativeSessionId, root.sessionId == session.id,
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
        guard row.sessionId == key.sessionID, row.harness == harness, !row.isAlive, !row.isOrphanSubagent,
              row.rootInstanceId == key.evidence.rootInstanceId, let root = row.rootInstance,
              root.instanceId == row.rootInstanceId, root.turnGeneration == key.evidence.turnGeneration,
              root.forkedFrom == key.evidence.forkedFrom, root.primaryState == .finished, root.reason == "exited"
        else { return false }
        return root.process == nil || root.process == process
    }

    func result(from metadata: CodexTurnMetadata) -> SessionStateWatermark? {
        guard metadata.threadID == threadID, metadata.turnID.nonEmptyTrimmed != nil,
              Double(metadata.startedAt) == start, Double(metadata.completedAt) > lastSeen,
              metadata.completedAt < 253402300800 else { return nil }
        let state: DeckState
        switch metadata.status {
        case "completed": state = .finished
        case "failed": state = .error
        case "interrupted": state = .idle
        default: return nil
        }
        let timestamp = Date(timeIntervalSince1970: Double(metadata.completedAt))
        let evidence = key.evidence
        return SessionStateWatermark(
            state: state, stateSince: timestamp.ISO8601Format(.init(includingFractionalSeconds: true)),
            turnGeneration: evidence.turnGeneration, rootInstanceId: evidence.rootInstanceId,
            hostThreadId: evidence.hostThreadId, forkedFrom: evidence.forkedFrom,
            reason: metadata.status == "interrupted" ? "user_interrupted" : nil
        )
    }
}
