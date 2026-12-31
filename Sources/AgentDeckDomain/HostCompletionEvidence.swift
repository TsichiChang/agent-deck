import Foundation

/// Read-only observations. Only the state engine knows which completion survived a loss of monitoring.
package enum HostCompletionEvidence: Equatable, Sendable {
    package struct LocalIdentity: Hashable, Sendable {
        let account: String
        let host: String

        package init(account: String, host: String) {
            self.account = account
            self.host = host
        }
    }

    package struct T3Run: Equatable, Codable, Sendable {
        package let id: String
        package let ordinal: Int64

        package init(id: String, ordinal: Int64) {
            self.id = id
            self.ordinal = ordinal
        }
    }

    case t3(nativeID: String, run: T3Run?, visitedAt: Date?)
    case codexReceipt(nativeID: String)
    case codex(nativeID: String, readAt: Date?, unreadByIdentity: [LocalIdentity: Bool])

    package var visitTimestamp: Date? {
        switch self {
        case .codexReceipt: nil
        case .t3(_, _, let date), .codex(_, let date, _): date
        }
    }
}

/// Keep the unread observation with the committed result, never with an in-flight SQLite query.
struct HostCompletionReadState: Sendable {
    private enum Target: Equatable {
        case t3(environmentID: String?, threadID: String, forkedFrom: String?)
        case codex(nativeID: String)
    }

    private var target: Target?
    private(set) var t3RunID: String?
    private var previousRunID: String?
    private var completion: SessionStateWatermark?
    private var observedUnread: Set<HostCompletionEvidence.LocalIdentity> = []
    private var consumedThrough: Date?

    var hostKind: DeckHostKind? {
        switch target {
        case .codex: .codexDesktop
        case .t3: .t3
        case nil: nil
        }
    }

    /// Two different turns can finish within the same timestamp precision.
    /// A visit already used for the first one cannot confirm the second.
    private mutating func consume(_ visit: Date?, after completed: Date) -> Bool {
        guard let visit, visit >= completed, consumedThrough.map({ visit > $0 }) ?? true else { return false }
        consumedThrough = visit
        return true
    }

    mutating func confirmsRead(
        of result: SessionStateWatermark, nativeID: String, host: DeckHost, evidence: HostCompletionEvidence,
        saved: SavedSessionResult?
    ) -> Bool {
        guard result.state == .finished, let completed = DeckSession.parseISO8601(result.stateSince) else { return false }
        if completion != result {
            previousRunID = t3RunID ?? previousRunID
            t3RunID = nil
            if let saved, saved.watermark == result {
                t3RunID = saved.t3Run?.id
                previousRunID = saved.previousT3RunID ?? previousRunID
            }
            target = nil
            observedUnread.removeAll()
            completion = result
        }
        switch (host, evidence) {
        case let (.t3(identity), .t3(source, run, visitedAt)):
            let runID = run?.id
            guard source == nativeID, !identity.isSubagent, let threadID = identity.threadId,
                  result.hostThreadId == nil || result.hostThreadId == threadID else { return false }
            let current = Target.t3(environmentID: identity.environmentId, threadID: threadID,
                                    forkedFrom: identity.forkedFromThreadId)
            if target == nil { target = current }
            guard target == current else { return false }
            // The monitor can deliver the next completion before T3 updates last_run_ordinal.
            if let previousRunID, runID == nil || runID == previousRunID { return false }
            if t3RunID == nil { t3RunID = runID }
            guard t3RunID == runID else { return false }
            return consume(visitedAt, after: completed)
        case let (.codexDesktop(threadID, _), .codexReceipt(source)):
            return threadID == nativeID && source == nativeID && result.hostThreadId == nil
        case let (.codexDesktop(threadID, _), .codex(source, readAt, unread)):
            guard threadID == nativeID, source == nativeID, result.hostThreadId == nil else { return false }
            if target == nil { target = .codex(nativeID: threadID) }
            guard target == .codex(nativeID: threadID) else { return false }
            if consume(readAt, after: completed) { return true }
            let nowUnread = unread.filter(\.value).keys
            if !nowUnread.isEmpty {
                observedUnread.formUnion(nowUnread)
                return false
            }
            // An absent account/host, unsupported schema or failed read is not an empty local list.
            return !observedUnread.isEmpty && observedUnread.isSubset(of: unread.keys)
        default:
            return false
        }
    }
}
