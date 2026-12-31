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

    case t3(nativeID: String, run: T3Run?, visitedAt: Date?, completedAt: Date? = nil)
    case codexReceipt(nativeID: String)
    case codex(nativeID: String, readAt: Date?, unreadByIdentity: [LocalIdentity: Bool])

    package var visitTimestamp: Date? {
        switch self {
        case .codexReceipt: nil
        case .t3(_, _, let date, _), .codex(_, let date, _): date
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
    private(set) var t3Run: HostCompletionEvidence.T3Run?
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

    func saveEvidence(in result: inout SavedSessionResult) {
        guard completion == result.watermark else { return }
        result.consumedThrough = consumedThrough
        if let t3Run {
            result.t3Run = t3Run
            result.previousT3RunID = nil
        }
    }

    mutating func confirmsRead(
        of result: SessionStateWatermark, nativeID: String, host: DeckHost, evidence: HostCompletionEvidence,
        saved: SavedSessionResult?
    ) -> Bool {
        guard result.state == .finished, let completed = DeckSession.parseISO8601(result.stateSince) else { return false }
        if completion != result {
            t3Run = nil
            previousRunID = nil
            consumedThrough = nil
            if let saved, saved.watermark.matchesSource(result), saved.watermark.resultHost == result.resultHost {
                consumedThrough = saved.consumedThrough
                if saved.hasObserved(result) {
                    t3Run = saved.t3Run
                    previousRunID = saved.previousT3RunID
                } else {
                    previousRunID = saved.t3Run?.id ?? saved.previousT3RunID
                }
            }
            target = nil
            observedUnread.removeAll()
            completion = result
        }
        switch (host, evidence) {
        case let (.t3(identity), .t3(source, run, visitedAt, runCompletedAt)):
            // On a stale frame only the engine still knows the original completion.
            // Reject a lagging projection before binding its run ID.
            if let runCompletedAt, runCompletedAt.timeIntervalSince(completed) <= -1 { return false }
            let runID = run?.id
            guard source == nativeID, !identity.isSubagent, let threadID = identity.threadId,
                  result.hostThreadId == nil || result.hostThreadId == threadID else { return false }
            let current = Target.t3(environmentID: identity.environmentId, threadID: threadID,
                                    forkedFrom: identity.forkedFromThreadId)
            if target == nil { target = current }
            guard target == current else { return false }
            // The monitor can deliver the next completion before T3 updates last_run_ordinal.
            if let previousRunID, runID == nil || runID == previousRunID { return false }
            if t3Run == nil { t3Run = run }
            guard t3Run == run else { return false }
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
