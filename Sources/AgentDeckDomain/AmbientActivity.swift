import Foundation

/// The lightbox only needs the current occurrences of each state. Share one
/// immutable value across the snapshot, hardware and local preview timelines.
package final class AmbientActivity: Equatable, Sendable {
    private enum Occurrence: Hashable, Sendable {
        case aggregate(AmbientStateKey)
        case monitor(sessionID: String, watermark: SessionStateWatermark)
        case hostQuestion(sessionID: String, requestID: String)
    }

    package static let empty = AmbientActivity([])

    private let groups: [AmbientStateKey: Set<Occurrence>]
    // Timing only. A question still replaces the monitor state in the active
    // groups used by the menu, keyboard, and previews.
    private let coveredMonitors: [Occurrence]

    /// A higher priority signal can cover a still-pending question. Keep each
    /// occurrence's own start until it is resolved, including sibling questions.
    package struct OccurrenceTimes {
        private var starts: [Occurrence: TimeInterval] = [:]
        private var latestVisible: [AmbientStateKey: TimeInterval] = [:]

        package init() {}

        package mutating func observe(
            _ activity: AmbientActivity, at now: TimeInterval, count: (AmbientStateKey) -> Int
        ) {
            var next: [Occurrence: TimeInterval] = [:]
            latestVisible.removeAll(keepingCapacity: true)
            for state in AmbientStateKey.allCases where count(state) > 0 {
                // Public snapshots can supply just counts. In that case a continuous
                // nonzero count is the only occurrence we can reliably identify.
                let occurrences = activity.groups[state] ?? [.aggregate(state)]
                for occurrence in occurrences {
                    let start = starts[occurrence] ?? now
                    next[occurrence] = start
                    latestVisible[state] = max(latestVisible[state] ?? start, start)
                }
            }
            // Keep only existing starts with an unchanged session and watermark.
            // They must not set the pace of another session in the same state.
            for occurrence in activity.coveredMonitors {
                next[occurrence] = starts[occurrence]
            }
            starts = next
        }

        package func latestStart(for state: AmbientStateKey) -> TimeInterval? {
            latestVisible[state]
        }
    }

    package init(_ sessions: [DeckSession]) {
        var groups: [AmbientStateKey: Set<Occurrence>] = [:]
        var coveredMonitors: [Occurrence] = []
        for session in sessions {
            let state = session.effectiveAttentionState
            guard state != .idle, let key = AmbientStateKey(rawValue: state.rawValue) else { continue }
            // Track each question independently. Completing the turn or resolving a
            // sibling request must not restart the flash for an existing question.
            for question in session.pendingHostQuestions {
                guard let id = question.blockerId else { continue }
                groups[key, default: []].insert(.hostQuestion(sessionID: session.id, requestID: id))
            }
            let monitor = Occurrence.monitor(sessionID: session.id, watermark: session.watermark)
            if session.pendingHostQuestions.isEmpty || session.state == .waitingInput {
                groups[key, default: []].insert(monitor)
            } else {
                coveredMonitors.append(monitor)
            }
        }
        self.groups = groups
        self.coveredMonitors = coveredMonitors
    }

    package static func == (lhs: AmbientActivity, rhs: AmbientActivity) -> Bool {
        lhs === rhs || lhs.groups == rhs.groups
    }

    package func contains(_ state: AmbientStateKey) -> Bool {
        state == .idle || groups[state] != nil
    }

    package func hasNewOccurrence(of state: AmbientStateKey, since previous: AmbientActivity?) -> Bool {
        guard let current = groups[state] else { return false }
        guard let prior = previous?.groups[state] else { return true }
        return !current.isSubset(of: prior)
    }

    /// Both projections use the same priorities. The timed projection can
    /// additionally skip a flash whose burst has already ended.
    package func highestPriority(
        in normalized: AmbientLightingConfig,
        flashActive: (AmbientStateKey, Double) -> Bool = { _, _ in true }
    ) -> AmbientStateKey? {
        Self.highestPriority(
            in: normalized,
            includeIdle: true,
            requireEnabled: true,
            isActive: { self.contains($0) },
            flashActive: flashActive
        )
    }

    /// Shared macro-state priority distiller for all single-state surfaces
    /// (MADE90 ambient lightbar and macOS menu bar indicator/light strip).
    package static func highestPriority(
        in normalized: AmbientLightingConfig,
        includeIdle: Bool = true,
        requireEnabled: Bool = true,
        isActive: (AmbientStateKey) -> Bool,
        flashActive: (AmbientStateKey, Double) -> Bool = { _, _ in true }
    ) -> AmbientStateKey? {
        normalized.priorityOrder.first { key in
            if !includeIdle && key == .idle { return false }
            guard isActive(key), let rule = normalized.rules[key.rawValue] else { return false }
            if requireEnabled && !rule.enabled { return false }
            return !requireEnabled || rule.style != .flash || flashActive(key, rule.flashBurstDuration)
        }
    }
}
