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

    package struct T3Run: Hashable, Codable, Sendable {
        package let id: String
        package let ordinal: Int64

        package init(id: String, ordinal: Int64) {
            self.id = id
            self.ordinal = ordinal
        }
    }

    case t3(nativeID: String, run: T3Run?, visitedAt: Date?, completedAt: Date? = nil)
    case codex(nativeID: String, readAt: Date?, unreadByIdentity: [LocalIdentity: Bool], readTurnID: String? = nil)

    package var visitTimestamp: Date? {
        switch self {
        case .t3(_, _, let date, _), .codex(_, let date, _, _): date
        }
    }
}

/// The lookup is scoped to an exact result. A rejected match must not fall
/// back to a visit for an arbitrary execution of the same thread.
package enum HostResultUpdate: Equatable, Sendable {
    case unavailable
    case removed
    case superseded(startedAt: Date)
    case observed(HostCompletionEvidence)

    var isSuperseded: Bool {
        if case .superseded = self { return true }
        return false
    }
}

/// Visits belong to a Host. A run binding belongs to a single result on that Host.
struct HostReadHistory: Equatable, Sendable {
    var t3Run: HostCompletionEvidence.T3Run?
    var previousT3RunID: String?
    var consumedThrough: Date?

    enum CodexReceipt: Codable, Equatable, Sendable {
        case consumed(turnID: String)
        case ambiguousSecond
    }
    var codexReceipt: CodexReceipt?

    init(for event: SessionStateWatermark, previous: SavedSessionResult?) {
        guard let previous, event.matchesSource(previous.watermark),
              event.resultHost == previous.watermark.resultHost else { return }
        let sameResult = previous.hasObserved(event)
        consumedThrough = previous.consumedThrough
        // The history index can lag a second completion. Its single matching
        // row is not unique evidence when the monitor already saw two turns.
        if case .codexDesktop = event.resultHost, event.state == .finished {
            if sameResult {
                codexReceipt = previous.codexReceipt
            } else if previous.watermark.state == .finished,
                      let prior = RFC3339DateParser.parse(previous.watermark.stateSince),
                      let current = RFC3339DateParser.parse(event.stateSince),
                      floor(prior.timeIntervalSince1970) == floor(current.timeIntervalSince1970) {
                codexReceipt = .ambiguousSecond
            } else if case .consumed = previous.codexReceipt {
                codexReceipt = previous.codexReceipt
            }
        }
        if sameResult {
            t3Run = previous.t3Run
            previousT3RunID = previous.previousT3RunID
        } else {
            previousT3RunID = previous.t3Run?.id ?? previous.previousT3RunID
        }
    }

    /// The monitor can round to seconds and T3 may publish either an older or
    /// a newer run. Never bind an in-progress run to a terminal observation.
    mutating func matchesRun(
        _ run: HostCompletionEvidence.T3Run?, completedAt: Date?, occurred: Date
    ) -> Bool {
        if let t3Run { return run == t3Run }
        if let previousT3RunID, run == nil || run?.id == previousT3RunID { return false }
        if let completedAt, abs(completedAt.timeIntervalSince(occurred)) >= 1 { return false }
        if let run {
            guard completedAt != nil else { return false }
            t3Run = run
            previousT3RunID = nil
        }
        return true
    }
}

/// Keep the unread observation with the committed result, never with an in-flight SQLite query.
struct HostCompletionReadState: Sendable {
    private enum Target: Equatable {
        case t3(environmentID: String?, threadID: String, forkedFrom: String?)
        case codex(nativeID: String)
    }

    private var target: Target?
    private var history: HostReadHistory?
    private var completion: SessionStateWatermark?
    private var observedUnread: Set<HostCompletionEvidence.LocalIdentity> = []

    var observedWatermark: SessionStateWatermark? { completion }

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
        guard let visit, visit >= completed, history?.consumedThrough.map({ visit > $0 }) ?? true else { return false }
        history?.consumedThrough = visit
        return true
    }

    func boundRun(for result: SessionStateWatermark) -> HostCompletionEvidence.T3Run? {
        completion == result ? history?.t3Run : nil
    }

    func saveEvidence(in result: inout SavedSessionResult) {
        guard completion == result.watermark, let history else { return }
        result.store(history)
    }

    /// Bind both kinds of terminal result, but only a completion can be read by a visit.
    mutating func confirmsRead(
        of result: SessionStateWatermark, nativeID: String, host: DeckHost, evidence: HostCompletionEvidence,
        saved: SavedSessionResult?
    ) -> Bool {
        guard let completed = DeckSession.parseISO8601(result.stateSince) else { return false }
        if completion != result {
            history = HostReadHistory(for: result, previous: saved)
            target = nil
            observedUnread.removeAll()
            completion = result
        }
        switch (host, evidence) {
        case let (.t3(identity), .t3(source, run, visitedAt, runCompletedAt)):
            guard source == nativeID, !identity.isSubagent, let threadID = identity.threadId,
                  result.hostThreadId == nil || result.hostThreadId == threadID else { return false }
            let current = Target.t3(environmentID: identity.environmentId, threadID: threadID,
                                    forkedFrom: identity.forkedFromThreadId)
            if target == nil { target = current }
            guard target == current else { return false }
            guard history?.matchesRun(run, completedAt: runCompletedAt, occurred: completed) == true,
                  result.state == .finished else { return false }
            return consume(visitedAt, after: completed)
        case let (.codexDesktop(threadID, _), .codex(source, readAt, unread, readTurnID)):
            guard result.state == .finished, threadID == nativeID, source == nativeID, result.hostThreadId == nil else { return false }
            if target == nil { target = .codex(nativeID: threadID) }
            guard target == .codex(nativeID: threadID) else { return false }
            // One view can update both stores. Consume both pieces of evidence
            // together so neither can acknowledge the next turn on its own.
            let visited = consume(readAt, after: completed)
            if let turnID = readTurnID, history?.codexReceipt != .ambiguousSecond,
               history?.codexReceipt != .consumed(turnID: turnID) {
                history?.codexReceipt = .consumed(turnID: turnID)
                return true
            }
            if visited { return true }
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
