import AgentDeckDomain
import Combine
import Foundation

/// Distinguishes local installation/configuration states for a managed Harness so UI copy
/// never conflates "missing CLI binary with existing local config directory" vs "not installed".
public enum HarnessDetectionState: Equatable, Sendable {
    /// CLI executable was detected on PATH.
    case cliAvailable
    /// Non-CLI desktop Harness whose local config directory exists (for example DSH Desktop).
    case desktopConfigDetected
    /// CLI-based Harness whose executable is missing from PATH, but local config directory exists.
    case configDirOnlyWithoutCLI
    /// Non-CLI desktop Harness whose local config directory does not exist yet.
    case desktopNotDetected
    /// Neither CLI executable nor local config directory was detected.
    case notDetected
}

/// Per-harness runtime status combining static setup inspection, persistent post-setup
/// Host restart reminders, and live `agent-monitor` session heartbeat counts.
public struct HarnessLiveStatus: Equatable, Identifiable, Sendable {
    public var id: DeckHarness { harness }
    public let harness: DeckHarness
    public let displayName: String
    public let shortLabel: String
    public let inspectionStatus: HarnessHealthStatus
    public let detectionState: HarnessDetectionState
    public let isDetectedLocally: Bool
    public let hasManagedConfig: Bool
    public let requiresHostRestartAfterSetup: Bool
    public let isPendingHostRestart: Bool
    public let setupHint: String?
    public let activeSessionCount: Int
    public let manualGuidance: [String]
    public let needsPairing: Bool

    public init(
        harness: DeckHarness,
        displayName: String,
        shortLabel: String,
        inspectionStatus: HarnessHealthStatus,
        detectionState: HarnessDetectionState,
        isDetectedLocally: Bool,
        hasManagedConfig: Bool,
        requiresHostRestartAfterSetup: Bool,
        isPendingHostRestart: Bool,
        setupHint: String?,
        activeSessionCount: Int,
        manualGuidance: [String] = [],
        needsPairing: Bool = false
    ) {
        self.harness = harness
        self.displayName = displayName
        self.shortLabel = shortLabel
        self.inspectionStatus = inspectionStatus
        self.detectionState = detectionState
        self.isDetectedLocally = isDetectedLocally
        self.hasManagedConfig = hasManagedConfig
        self.requiresHostRestartAfterSetup = requiresHostRestartAfterSetup
        self.isPendingHostRestart = isPendingHostRestart
        self.setupHint = setupHint
        self.activeSessionCount = activeSessionCount
        self.manualGuidance = manualGuidance
        self.needsPairing = needsPairing
    }

    /// True once `agent-monitor` reports at least one live (non-stale) session for this Harness.
    public var hasLiveHeartbeat: Bool {
        activeSessionCount > 0
    }

    /// True when the Harness is detected locally (CLI or config dir) but not yet fully installed.
    public var isUnconfiguredLocally: Bool {
        isDetectedLocally && inspectionStatus != .installed
    }

    /// True when setup inspection surfaced actionable manual follow-up (for example OpenClaw device pairing).
    public var hasManualGuidance: Bool {
        !manualGuidance.isEmpty
    }
}

/// Active Harness source & live session count observed by the `agent-monitor` daemon.
public struct ActiveHarnessSourceCount: Equatable, Identifiable, Sendable {
    public var id: DeckHarness { harness }
    public let harness: DeckHarness
    public let displayName: String
    public let shortLabel: String
    public let sessionCount: Int
}

/// Shared, pure onboarding & live-connectivity projection consumed by Main Dashboard empty state,
/// Dashboard lightweight onboarding prompt / Spec #10 inline Quick Start card, Menu Bar Popover
/// empty state, and Settings -> 接入 Agent.
public struct HarnessOnboardingProjection: Equatable, Sendable {
    public let hasInspectionReport: Bool
    public let isMonitorConnected: Bool
    public let hasActiveSessions: Bool
    public let hasActiveT3Sessions: Bool
    public let totalActiveSessionCount: Int
    public let items: [HarnessLiveStatus]
    public let activeSources: [ActiveHarnessSourceCount]
    public let activeCountsByHarness: [DeckHarness: Int]
    public let detectedHarnesses: [HarnessLiveStatus]
    public let unconfiguredHarnesses: [HarnessLiveStatus]
    public let pendingRestartHarnesses: [HarnessLiveStatus]
    public let installedCount: Int
    public let totalManagedCount: Int
    public let installedDetectedCount: Int
    public let detectedCount: Int

    public static let empty = HarnessOnboardingProjection(
        hasInspectionReport: false,
        isMonitorConnected: false,
        hasActiveSessions: false,
        hasActiveT3Sessions: false,
        totalActiveSessionCount: 0,
        items: [],
        activeSources: [],
        activeCountsByHarness: [:],
        detectedHarnesses: [],
        unconfiguredHarnesses: [],
        pendingRestartHarnesses: [],
        installedCount: 0,
        totalManagedCount: 0,
        installedDetectedCount: 0,
        detectedCount: 0
    )

    /// True when locally detected Harnesses remain unconfigured — even if T3 sessions are already active.
    public var hasUnconfiguredLocalHarnesses: Bool {
        !unconfiguredHarnesses.isEmpty
    }

    /// True when recently onboarded Harnesses still await restarting their Host before reporting sessions.
    public var hasPendingHostRestarts: Bool {
        !pendingRestartHarnesses.isEmpty
    }

    /// Harnesses with actionable manual follow-up guidance (such as OpenClaw `pairing required`).
    public var harnessesWithManualGuidance: [HarnessLiveStatus] {
        items.filter(\.hasManualGuidance)
    }

    /// True when any inspected Harness surfaced actionable manual follow-up guidance.
    public var hasManualGuidance: Bool {
        !harnessesWithManualGuidance.isEmpty
    }

    /// True when the user has actionable onboarding, Host-restart, or manual-guidance follow-up.
    public var needsOnboardingAttention: Bool {
        hasUnconfiguredLocalHarnesses || hasPendingHostRestarts || hasManualGuidance
    }

    /// True when cold-start empty states should direct the user to "接入 Agent…" as primary CTA.
    public var prefersHarnessOnboardingEmptyCTA: Bool {
        !hasInspectionReport || installedCount == 0 || hasUnconfiguredLocalHarnesses || hasPendingHostRestarts || hasManualGuidance
    }

    /// Concise `installed/detected` ratio (for example `"0/3"`) across locally detected Harnesses.
    public var detectedOnboardingRatioText: String {
        "\(installedDetectedCount)/\(detectedCount)"
    }

    public func status(for harness: DeckHarness) -> HarnessLiveStatus? {
        items.first { $0.harness == harness }
    }

    public func activeSessionCount(for harness: DeckHarness) -> Int {
        activeCountsByHarness[harness] ?? 0
    }

    public static func build(
        report: HarnessEnvironmentReport?,
        pendingRestartHarnesses: [DeckHarness],
        snapshot: DeckSurfaceSnapshot,
        harnessCatalog: HarnessCatalog? = nil
    ) -> HarnessOnboardingProjection {
        build(
            report: report,
            pendingRestartHarnesses: pendingRestartHarnesses,
            sessions: snapshot.sessions,
            isMonitorConnected: snapshot.isMonitorConnected,
            harnessCatalog: harnessCatalog ?? snapshot.harnessCatalog
        )
    }

    public static func build(
        report: HarnessEnvironmentReport?,
        pendingRestartHarnesses: [DeckHarness],
        sessions: [DeckSession],
        isMonitorConnected: Bool,
        harnessCatalog: HarnessCatalog = .bundledDefault
    ) -> HarnessOnboardingProjection {
        let liveSessions = sessions.filter { !$0.isStale }
        var countsByHarness: [DeckHarness: Int] = [:]
        countsByHarness.reserveCapacity(liveSessions.count)
        var hasT3 = false
        for session in liveSessions {
            countsByHarness[session.harness, default: 0] += 1
            if session.host.kind == .t3 {
                hasT3 = true
            }
        }

        let pendingSet = Set(pendingRestartHarnesses)
        let inspectedRows = report?.harnesses ?? []

        var liveItems: [HarnessLiveStatus] = []
        liveItems.reserveCapacity(inspectedRows.count)
        for row in inspectedRows {
            let def = harnessCatalog[row.harness]
            let requiresRestart = row.harness.requiresHostRestartAfterSetup(in: harnessCatalog)
            liveItems.append(HarnessLiveStatus(
                harness: row.harness,
                displayName: harnessCatalog.displayName(for: row.harness),
                shortLabel: harnessCatalog.shortLabel(for: row.harness),
                inspectionStatus: row.status,
                detectionState: row.detectionState,
                isDetectedLocally: row.isDetectedLocally,
                hasManagedConfig: row.hasManagedConfig,
                requiresHostRestartAfterSetup: requiresRestart,
                isPendingHostRestart: pendingSet.contains(row.harness),
                setupHint: def?.setupHint,
                activeSessionCount: countsByHarness[row.harness] ?? 0,
                manualGuidance: row.manualGuidance.compactMap(\.nonEmptyTrimmed),
                needsPairing: row.needsPairing
            ))
        }

        let orderedKnownHarnesses: [DeckHarness] = !inspectedRows.isEmpty
            ? inspectedRows.map(\.harness)
            : harnessCatalog.definitions.map(\.id)
        var activeSources: [ActiveHarnessSourceCount] = []
        var emittedHarnesses: Set<DeckHarness> = []
        for harness in orderedKnownHarnesses {
            guard let count = countsByHarness[harness], count > 0, emittedHarnesses.insert(harness).inserted else {
                continue
            }
            activeSources.append(ActiveHarnessSourceCount(
                harness: harness,
                displayName: harnessCatalog.displayName(for: harness),
                shortLabel: harnessCatalog.shortLabel(for: harness),
                sessionCount: count
            ))
        }
        let extraHarnesses = countsByHarness.keys
            .filter { !emittedHarnesses.contains($0) && (countsByHarness[$0] ?? 0) > 0 }
            .sorted { $0.rawValue < $1.rawValue }
        for harness in extraHarnesses {
            guard let count = countsByHarness[harness], count > 0 else { continue }
            activeSources.append(ActiveHarnessSourceCount(
                harness: harness,
                displayName: harnessCatalog.displayName(for: harness),
                shortLabel: harnessCatalog.shortLabel(for: harness),
                sessionCount: count
            ))
        }

        let detected = liveItems.filter(\.isDetectedLocally)
        let unconfigured = detected.filter(\.isUnconfiguredLocally)
        var pendingItems = liveItems.filter(\.isPendingHostRestart)
        if pendingItems.isEmpty && !pendingRestartHarnesses.isEmpty {
            pendingItems = pendingRestartHarnesses.map { harness in
                HarnessLiveStatus(
                    harness: harness,
                    displayName: harnessCatalog.displayName(for: harness),
                    shortLabel: harnessCatalog.shortLabel(for: harness),
                    inspectionStatus: .installed,
                    detectionState: .cliAvailable,
                    isDetectedLocally: true,
                    hasManagedConfig: true,
                    requiresHostRestartAfterSetup: harness.requiresHostRestartAfterSetup(in: harnessCatalog),
                    isPendingHostRestart: true,
                    setupHint: harnessCatalog[harness]?.setupHint,
                    activeSessionCount: countsByHarness[harness] ?? 0
                )
            }
        }

        let installedCount = liveItems.filter { $0.inspectionStatus == .installed }.count
        let installedDetectedCount = detected.filter { $0.inspectionStatus == .installed && !$0.needsPairing }.count

        return HarnessOnboardingProjection(
            hasInspectionReport: report != nil,
            isMonitorConnected: isMonitorConnected,
            hasActiveSessions: !liveSessions.isEmpty,
            hasActiveT3Sessions: hasT3,
            totalActiveSessionCount: liveSessions.count,
            items: liveItems,
            activeSources: activeSources,
            activeCountsByHarness: countsByHarness,
            detectedHarnesses: detected,
            unconfiguredHarnesses: unconfigured,
            pendingRestartHarnesses: pendingItems,
            installedCount: installedCount,
            totalManagedCount: liveItems.count,
            installedDetectedCount: installedDetectedCount,
            detectedCount: detected.count
        )
    }
}

/// Focused narrow `ObservableObject` slice carrying `HarnessOnboardingProjection` so views
/// consuming onboarding readiness & live source counts never invalidate on unrelated state ticks.
@MainActor
public final class HarnessOnboardingSlice: ObservableObject {
    @Published public private(set) var projection: HarnessOnboardingProjection

    public init(projection: HarnessOnboardingProjection = .empty) {
        self.projection = projection
    }

    func update(projection: HarnessOnboardingProjection) {
        guard self.projection != projection else { return }
        self.projection = projection
    }
}
