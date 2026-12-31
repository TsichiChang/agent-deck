import Foundation

/// One slot per visible Session. An observed result consumes its notification opportunity
/// even on a silent initial scan. This is independent of whether the user has read it.
public struct SessionReadRecord: Codable, Equatable, Sendable {
    static let retention: TimeInterval = 24 * 60 * 60

    var acknowledgement: SessionStateWatermark?
    var result: SavedSessionResult?

    package func pendingResult(at now: Date) -> SavedSessionResult? {
        resultForHostLookup(at: now, listed: false)
    }

    /// A listed result can become obsolete even after the user handles it.
    /// Only an independent reminder requires both unread status and a live deadline.
    package func resultForHostLookup(at now: Date, listed: Bool) -> SavedSessionResult? {
        guard let result, result.retired != true, result.isValid,
              result.watermark.state == .finished || result.watermark.state == .error,
              let occurred = RFC3339DateParser.parse(result.watermark.stateSince),
              now >= occurred, listed || (now < occurred.addingTimeInterval(Self.retention)
                  && !result.watermark.matchesAcknowledgement(acknowledgement)) else { return nil }
        return result
    }

    package func resultForHostLookup(
        at now: Date,
        recordKey: String,
        listedSessionIDs: Set<String>
    ) -> SavedSessionResult? {
        guard let result, result.watermark.matchesRecordKey(recordKey) else { return nil }
        let isListed = listedSessionIDs.contains(recordKey)
            || (result.watermark.rootInstanceId.map(listedSessionIDs.contains) ?? false)
        return resultForHostLookup(at: now, listed: isListed)
    }

    var stateSince: String { result?.watermark.stateSince ?? acknowledgement?.stateSince ?? "" }

    /// Older read markers have no owner. They can match a live result but cannot
    /// independently provide evidence of a turn.
    var latestResult: SessionStateWatermark? {
        result?.watermark ?? (acknowledgement?.owner != nil ? acknowledgement : nil)
    }

    func matchesHost(_ host: DeckHost) -> Bool {
        guard case .t3(let identity) = host else { return true }
        let stored = result?.watermark ?? acknowledgement
        if case let .t3(env, parent, _)? = stored?.resultHost {
            if let env, let currentEnv = identity.environmentId, env != currentEnv {
                return false
            }
            // Only compare fork lineage when the current Host positively resolved a thread;
            // an unresolved T3 process-ancestry fallback (`threadId == nil`) omits lineage.
            if identity.threadId != nil, parent != identity.forkedFromThreadId {
                return false
            }
        }
        if let storedThread = stored?.hostThreadId, let currentThread = identity.threadId,
           storedThread != currentThread {
            return false
        }
        return true
    }

    func matchesRootInstance(_ rootID: String) -> Bool {
        acknowledgement?.rootInstanceId == rootID || result?.watermark.rootInstanceId == rootID
    }

    func matchesT3Thread(threadId: String, environmentId: String?, forkedFrom: String?) -> Bool {
        let candidates = [acknowledgement, result?.watermark].compactMap { $0 }
        return candidates.contains { wm in
            guard wm.hostThreadId == threadId else { return false }
            if case let .t3(env, parent, _)? = wm.resultHost {
                if let env, let environmentId, env != environmentId { return false }
                if parent != forkedFrom { return false }
            }
            return true
        }
    }

    func isEarlierTurn(_ event: SessionStateWatermark) -> Bool {
        guard let latest = latestResult, latest.errorWatermarks == nil, event.errorWatermarks == nil,
              event.matchesSource(latest) else { return false }
        if let result, let boundary = result.supersededAt {
            // A new turn invalidates the previous result even if both timestamps are rounded.
            return result.hasObserved(event)
                || DeckSession.compareTimestampsDescending(event.stateSince, boundary) == .orderedDescending
        }
        return DeckSession.compareTimestampsDescending(event.stateSince, latest.stateSince) == .orderedDescending
    }

    init(acknowledgement: SessionStateWatermark? = nil) {
        self.acknowledgement = acknowledgement
    }

    // Keep the legacy acknowledgement fields at the top level. In particular an
    // unread result must never be decoded as a legacy acknowledgement.
    private enum CodingKeys: CodingKey { case result }

    public init(from decoder: Decoder) throws {
        // Decode each Session and its legacy read marker independently. A truncated
        // result must not discard an acknowledgement or its neighbours.
        if let read = try? SessionStateWatermark(from: decoder), read.hasValidEvent,
           read.state == .finished || read.state == .error {
            acknowledgement = read
        }
        if let fields = try? decoder.container(keyedBy: CodingKeys.self),
           let saved = try? fields.decode(SavedSessionResult.self, forKey: .result), saved.isValid {
            result = saved
        }
    }

    public func encode(to encoder: Encoder) throws {
        try acknowledgement?.encode(to: encoder)
        // The acknowledged event already contains its owner and terminal time.
        // A worker failure may also carry a separate notification for the owner.
        if result?.watermark == acknowledgement, result?.hiddenCompletion == nil, result?.replaySince == nil,
           result?.compactingSince == nil, result?.t3Run == nil, result?.consumedThrough == nil,
           result?.previousT3RunID == nil, result?.codexReceipt == nil, result?.retired != true { return }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(result, forKey: .result)
    }
}

/// A confirmed turn, with only the identity needed to locate its original owner.
/// Never encode DeckSession, DeckHost, or monitor instances: they can contain user text and paths.
package struct SavedSessionResult: Codable, Equatable, Sendable {
    // Archive, deletion and a newer execution invalidate a reminder without claiming a user read.
    var retired: Bool?
    // Host archives only retire the reminder. A newer turn also invalidates the result on live rows.
    var supersededAt: String?
    // MonitorCore may clamp a replayed terminal timestamp to the intervening loss.
    var replaySince: String?
    var compactingSince: String?
    // In-memory only. Never infer a hard delete from a missing index after a cold start.
    package var codexReceiptStore: String?
    package var t3Run: HostCompletionEvidence.T3Run?
    // T3 can still point to the preceding run when the monitor reports a new result.
    var previousT3RunID: String?
    var consumedThrough: Date?
    var codexReceipt: HostReadHistory.CodexReceipt?
    package let watermark: SessionStateWatermark
    package var harness: DeckHarness { owner.harness }
    package var groupId: String? { owner.groupId }
    package var isFork: Bool { owner.isFork }
    private let owner: SessionStateWatermark.Owner
    private let fallbackKind: DeckHostKind?
    fileprivate let hiddenCompletion: SessionStateWatermark.InstanceEvent?

    init?(_ session: DeckSession, watermark: SessionStateWatermark, previous: Self?) {
        guard let owner = watermark.owner else { return nil }
        // A temporary T3 proxy contains only other Sessions' instances (ADR-0007).
        guard !session.isOwnerProxy else { return nil }
        guard session.instances.isEmpty || session.instances.contains(where: {
            $0.instanceId == watermark.rootInstanceId
                && ($0.sessionId == session.id || session.host.ownerThreadGroupKey == session.id)
        }) else { return nil }
        self.watermark = watermark
        self.owner = owner
        fallbackKind = watermark.resultHost == nil ? session.host.kind : nil
        if watermark.state == .error, watermark.errorWatermarks != nil,
           let previous, previous.watermark.matchesSource(watermark) {
            hiddenCompletion = previous.watermark.state == .finished
                ? .init(stateSince: previous.watermark.stateSince, turnGeneration: previous.watermark.turnGeneration)
                : previous.hiddenCompletion
        } else {
            hiddenCompletion = nil
        }
        store(HostReadHistory(for: watermark, previous: previous))
    }

    // Keep the original flat Codable keys for compatibility with existing records.
    mutating func store(_ history: HostReadHistory) {
        t3Run = history.t3Run
        previousT3RunID = history.previousT3RunID
        consumedThrough = history.consumedThrough
        codexReceipt = history.codexReceipt
    }

    func hasObserved(_ event: SessionStateWatermark) -> Bool {
        if event.matchesAcknowledgement(watermark) || event.suppliesMissingCounter(for: watermark) { return true }
        // A worker can temporarily take priority over a previously notified owner.
        guard event.state == .finished, event.matchesSource(watermark), let hiddenCompletion else { return false }
        return SessionStateWatermark.InstanceEvent(stateSince: event.stateSince, turnGeneration: event.turnGeneration)
            .matches(hiddenCompletion)
    }

    private enum CodingKeys: CodingKey {
        case watermark, fallbackKind, hiddenCompletion, retired, supersededAt, replaySince, compactingSince
        case t3Run, previousT3RunID, consumedThrough, codexReceipt
    }

    package init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        watermark = try fields.decode(SessionStateWatermark.self, forKey: .watermark)
        consumedThrough = try fields.decodeIfPresent(Date.self, forKey: .consumedThrough)
        codexReceipt = try fields.decodeIfPresent(HostReadHistory.CodexReceipt.self, forKey: .codexReceipt)
        previousT3RunID = try fields.decodeIfPresent(String.self, forKey: .previousT3RunID)
        t3Run = try fields.decodeIfPresent(HostCompletionEvidence.T3Run.self, forKey: .t3Run)
        compactingSince = try fields.decodeIfPresent(String.self, forKey: .compactingSince)
        replaySince = try fields.decodeIfPresent(String.self, forKey: .replaySince)
        retired = try fields.decodeIfPresent(Bool.self, forKey: .retired)
        supersededAt = try fields.decodeIfPresent(String.self, forKey: .supersededAt)
        fallbackKind = try fields.decodeIfPresent(DeckHostKind.self, forKey: .fallbackKind)
        hiddenCompletion = try fields.decodeIfPresent(SessionStateWatermark.InstanceEvent.self, forKey: .hiddenCompletion)
        guard let owner = watermark.owner else {
            throw DecodingError.dataCorruptedError(forKey: .watermark, in: fields, debugDescription: "Missing turn owner")
        }
        self.owner = owner
    }

    var isValid: Bool {
        guard watermark.hasValidEvent, let root = watermark.rootInstanceId?.nonEmptyTrimmed,
              groupId?.isEmpty != true else { return false }
        switch watermark.resultHost {
        case let .t3(environment, _, source):
            guard let thread = watermark.hostThreadId?.nonEmptyTrimmed,
                  environment?.nonEmptyTrimmed != nil else { return false }
            return source == nil || source == thread
        case .codexDesktop(let nativeID):
            return watermark.hostThreadId == nil && nativeID.nonEmptyTrimmed != nil
                && nativeID == MonitorSessionProjector.extractNativeSessionID(from: root, harness: harness)
        case .other, nil:
            return watermark.hostThreadId == nil && (watermark.resultHost != nil || fallbackKind != nil)
                && host.kind != .t3 && host.kind != .codexDesktop
        }
    }

    func reminder(sessionID: String) -> DeckSession? {
        // Accept either the native root instance ID (legacy/non-T3) or canonical `t3:<threadId>` key.
        // Do not recreate a result under another key or contradict its native fork.
        guard watermark.matchesRecordKey(sessionID),
              watermark.forkedFrom == nil || (isFork && watermark.forkedFrom?.nonEmptyTrimmed != nil),
              host.kind != .t3 && host.kind != .codexDesktop || host.deepLink != nil else { return nil }
        var session = DeckSession(
            sessionId: sessionID, harness: harness, state: .stale, lifecycle: .ended,
            title: "会话 · " + sessionID.suffix(8), updatedAt: watermark.stateSince,
            turnGeneration: watermark.turnGeneration, rootInstanceId: watermark.rootInstanceId,
            groupId: groupId, host: host, hasUnseenError: watermark.state == .error,
            hasUnseenFinished: watermark.state == .finished
        )
        session.latestTurnEvidence = watermark
        session.boundT3Run = t3Run
        return session
    }

    package var host: DeckHost {
        switch watermark.resultHost {
        case let .t3(environment, parent, source):
            .t3(.init(threadId: watermark.hostThreadId, sourceThreadId: source,
                      forkedFromThreadId: parent, environmentId: environment))
        case .codexDesktop(let nativeID):
            .codexDesktop(nativeSessionId: nativeID, workspacePath: nil)
        case .other(let kind):
            .statusOnly(kind: kind)
        case nil:
            .statusOnly(kind: fallbackKind ?? .unknownTerminal)
        }
    }
}

private extension SessionStateWatermark {
    var hasValidEvent: Bool {
        guard turnGeneration >= 0, RFC3339DateParser.parse(stateSince) != nil,
              errorWatermarks?.allSatisfy({ id, error in
                  id.nonEmptyTrimmed != nil && error.turnGeneration >= 0 && RFC3339DateParser.parse(error.stateSince) != nil
              }) != false else { return false }
        if state == .idle { return DeckSession.isCancellationReason(cancellationReason) }
        return cancellationReason == nil && (state == .finished || state == .error)
    }
}
