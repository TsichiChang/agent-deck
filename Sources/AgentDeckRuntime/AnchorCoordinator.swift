import AgentDeckDomain
import Foundation

/// Anchor metadata derived in a single pass for surface snapshots:
/// physical key indicator states plus matched anchor labels per session ID.
public struct AnchorSurfaceMetadata: Equatable, Sendable {
    public let indicators: [DeckKeyCode: DeckKeyIndicator]
    public let labelsBySessionID: [String: [String]]

    public init(
        indicators: [DeckKeyCode: DeckKeyIndicator] = [:],
        labelsBySessionID: [String: [String]] = [:]
    ) {
        self.indicators = indicators
        self.labelsBySessionID = labelsBySessionID
    }
}

/// Activation decision produced by `AnchorCoordinator` when a user triggers a Spatial Anchor.
public enum AnchorActivationPlan: Equatable, Sendable {
    /// Select, acknowledge, and jump to the highest-priority live matching session.
    case jumpToSession(DeckSession)
    /// Launch a new session in the anchor's empty workspace via its preferred host.
    case openWorkspace(path: String, preferredHost: DeckHostKind)
    /// Pinned session anchor has no active session — display offline feedback.
    case offlineSession(message: String)
}

/// Coordinates Spatial Anchor matching, urgency ranking, physical indicator derivation,
/// and anchor activation policy independently of `DeckStore`.
public struct AnchorCoordinator: Sendable {
    public init() {}

    public static func urgencyTier(for session: DeckSession) -> Int {
        switch session.effectiveAttentionState {
        case .waitingInput: 0
        case .error: 1
        case .finished: 2
        case .working: 3
        case .idle: 4
        case .stale: 5
        }
    }

    public static func isEarlier(_ lhs: DeckSession, _ rhs: DeckSession) -> Bool {
        let lTier = urgencyTier(for: lhs)
        let rTier = urgencyTier(for: rhs)
        if lTier != rTier { return lTier < rTier }
        if lhs.host.supportsJump != rhs.host.supportsJump { return lhs.host.supportsJump }
        if lhs.pendingRequestCount != rhs.pendingRequestCount {
            return lhs.pendingRequestCount > rhs.pendingRequestCount
        }
        let cmp = DeckSession.compareUpdatedAtDescending(lhs, rhs)
        return cmp == .orderedSame ? lhs.id < rhs.id : cmp == .orderedAscending
    }

    public static func sortForPriority(_ sessions: [DeckSession]) -> [DeckSession] {
        sessions.sorted(by: isEarlier)
    }

    public func anchors(
        matching session: DeckSession,
        in anchors: [DeckAnchor],
        among sessions: [DeckSession]? = nil
    ) -> [DeckAnchor] {
        let matcher = DeckAnchorMatcher()
        guard let sessions, !sessions.isEmpty else {
            return anchors.filter { matcher.matches($0, session) }
        }
        let active = sessions.filter { $0.displayState != .stale }
        return anchors.filter { anchor in
            attributedSessions(for: anchor, in: sessions, active: active, matcher: matcher)
                .labelMatches
                .contains { $0.id == session.id }
        }
    }

    /// Computes matched anchors per session ID in a single pass using the same exact-`session.id`-first
    /// active-before-stale precedence as `matchingSessions`, `primarySession`, and `surfaceMetadata`.
    public func anchorsBySessionID(
        anchors: [DeckAnchor],
        in sessions: [DeckSession]
    ) -> [String: [DeckAnchor]] {
        guard !anchors.isEmpty && !sessions.isEmpty else { return [:] }
        let matcher = DeckAnchorMatcher()
        let active = sessions.filter { $0.displayState != .stale }
        var map: [String: [DeckAnchor]] = [:]
        map.reserveCapacity(sessions.count)
        for anchor in anchors {
            let (_, labelMatches) = attributedSessions(for: anchor, in: sessions, active: active, matcher: matcher)
            for session in labelMatches {
                map[session.id, default: []].append(anchor)
            }
        }
        return map
    }

    private func matchedSessions(
        for anchor: DeckAnchor,
        in sessions: [DeckSession],
        matcher: DeckAnchorMatcher
    ) -> [DeckSession] {
        if case .session(let targetID, _) = anchor.target {
            let exact = sessions.filter { $0.id == targetID }
            if !exact.isEmpty {
                return exact
            }
        }
        return sessions.filter { matcher.matches(anchor, $0) }
    }

    private func attributedSessions(
        for anchor: DeckAnchor,
        in sessions: [DeckSession],
        active: [DeckSession],
        matcher: DeckAnchorMatcher
    ) -> (activeMatches: [DeckSession], labelMatches: [DeckSession]) {
        let activeMatches = matchedSessions(for: anchor, in: active, matcher: matcher)
        switch anchor.target {
        case .session:
            let labelMatches = activeMatches.isEmpty
                ? matchedSessions(for: anchor, in: sessions, matcher: matcher)
                : activeMatches
            return (activeMatches, labelMatches)
        case .workspace:
            let labelMatches = matchedSessions(for: anchor, in: sessions, matcher: matcher)
            return (activeMatches, labelMatches)
        }
    }

    public func matchingSessions(for anchor: DeckAnchor, in sessions: [DeckSession]) -> [DeckSession] {
        let matcher = DeckAnchorMatcher()
        let active = sessions.filter { $0.displayState != .stale }
        return Self.sortForPriority(matchedSessions(for: anchor, in: active, matcher: matcher))
    }

    public func primarySession(for anchor: DeckAnchor, in sessions: [DeckSession]) -> DeckSession? {
        let matcher = DeckAnchorMatcher()
        let active = sessions.filter { $0.displayState != .stale }
        return matchedSessions(for: anchor, in: active, matcher: matcher).min(by: Self.isEarlier)
    }

    public func activationPlan(for anchor: DeckAnchor, in sessions: [DeckSession]) -> AnchorActivationPlan {
        let matches = matchingSessions(for: anchor, in: sessions)
        if !matches.isEmpty {
            let chosen = matches.first(where: { $0.host.supportsJump }) ?? matches[0]
            return .jumpToSession(chosen)
        }
        switch anchor.target {
        case .workspace(let path, let preferredHost):
            return .openWorkspace(path: path, preferredHost: preferredHost)
        case .session(let sessionId, let titleHint):
            let display = titleHint?.nonEmptyTrimmed ?? sessionId
            return .offlineSession(message: "快捷入口「\(anchor.label)」对应的会话「\(display)」已离线。")
        }
    }

    /// Computes both physical key indicators (for bound anchors + attention trigger key)
    /// and matched anchor labels per session in a single pass using one shared `DeckAnchorMatcher`.
    public func surfaceMetadata(
        anchors: [DeckAnchor],
        attentionIndicatorKey: DeckKeyCode?,
        sessions: [DeckSession],
        attentionQueue: [DeckSession]
    ) -> AnchorSurfaceMetadata {
        var indicators: [DeckKeyCode: DeckKeyIndicator] = [:]
        var labelsBySessionID: [String: [String]] = [:]

        func mergeState(_ candidate: DeckState, for key: DeckKeyCode) {
            if case .state(let existing)? = indicators[key],
               existing.priority <= candidate.priority {
                return
            }
            indicators[key] = .state(candidate)
        }

        if !anchors.isEmpty && !sessions.isEmpty {
            let matcher = DeckAnchorMatcher()
            let active = sessions.filter { $0.displayState != .stale }
            labelsBySessionID.reserveCapacity(sessions.count)
            for anchor in anchors {
                let (activeMatches, labelMatches) = attributedSessions(
                    for: anchor,
                    in: sessions,
                    active: active,
                    matcher: matcher
                )
                for session in labelMatches {
                    labelsBySessionID[session.id, default: []].append(anchor.label)
                }
                if let physicalKey = anchor.resolvedKeyCode,
                   let top = activeMatches.min(by: Self.isEarlier) {
                    mergeState(top.effectiveAttentionState, for: physicalKey)
                }
            }
        }

        if let attentionKey = attentionIndicatorKey,
           let topPending = attentionQueue.first {
            mergeState(topPending.effectiveAttentionState, for: attentionKey)
        }

        return AnchorSurfaceMetadata(
            indicators: indicators,
            labelsBySessionID: labelsBySessionID
        )
    }
}
