import AgentDeckDomain
import AgentDeckRuntime
import Foundation

extension OnboardingCoordinator.MonitorPhase {
    var progressMessage: String? {
        switch self {
        case .syncing: "正在同步内置监控组件…"
        case .inspecting: "正在检测本机工具…"
        case .ready, .failed: nil
        }
    }

    var retryReason: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

extension HarnessCatalog {
    func restartGuidance(for harness: DeckHarness) -> String {
        self[harness]?.setupHint ?? "请重启 \(shortLabel(for: harness)) 并打开会话。"
    }
}

/// Determines how Main Dashboard presents onboarding & Host-restart follow-up so it composes
/// cleanly with Spec #10's inline Quick Start card and never stacks duplicate banners.
public enum DashboardOnboardingBannerMode: Equatable, Sendable {
    case none
    case integratedInEmptyState
    case lightweightPrompt

    /// Pass `isExternalQuickStartCardPresented = true` when Spec #10's inline Quick Start card is active so banners never duplicate.
    public static func resolve(
        projection: HarnessOnboardingProjection,
        hasActiveSessions: Bool,
        showsEmptyState: Bool,
        isExternalQuickStartCardPresented: Bool,
        isPromptDismissed: Bool
    ) -> DashboardOnboardingBannerMode {
        if isExternalQuickStartCardPresented {
            return .none
        }
        if showsEmptyState {
            return .integratedInEmptyState
        }
        if hasActiveSessions && projection.needsOnboardingAttention && !isPromptDismissed {
            return .lightweightPrompt
        }
        return .none
    }
}

/// Shared cold-start empty-state presentation consumed by both Main Dashboard and Menu Bar Popover
/// so both surfaces share the same setup action and destination.
public struct ColdStartEmptyStatePresentation: Equatable, Sendable {
    public let title: String
    public let subtitle: String
    public let primaryButtonTitle: String
    public let primaryButtonTarget: SettingsPane

    public static func make(from projection: HarnessOnboardingProjection) -> ColdStartEmptyStatePresentation {
        let subtitle: String
        var action = "接入 Agent…"
        if let pairing = projection.detectedHarnesses.first(where: \.needsPairing) {
            subtitle = pairing.manualGuidance.joined(separator: "\n")
            action = "完成 \(pairing.shortLabel) 配对…"
        } else if projection.hasPendingHostRestarts && !projection.hasUnconfiguredLocalHarnesses {
            let names = projection.pendingRestartHarnesses.map(\.shortLabel).joined(separator: "、")
            subtitle = "已写入 \(names) 配置，重启对应 Host 后会话将自动出现。"
            action = "查看接入状态…"
        } else if projection.unconfiguredHarnesses.count == 1, let tool = projection.unconfiguredHarnesses.first {
            subtitle = "检测到 \(tool.displayName) 尚未接入，接入后即可查看它的会话。"
            action = "接入 \(tool.shortLabel)…"
        } else if projection.hasUnconfiguredLocalHarnesses {
            let names = projection.unconfiguredHarnesses.map(\.shortLabel).joined(separator: "、")
            subtitle = "检测到 \(projection.unconfiguredHarnesses.count) 个本地工具尚未接入（\(projection.detectedOnboardingRatioText)：\(names)），接入后即可实时监控。"
        } else if let guidance = projection.harnessesWithManualGuidance.first?.manualGuidance.first {
            subtitle = guidance
            action = "查看接入状态…"
        } else if projection.hasInspectionReport && projection.installedCount == 0 {
            subtitle = "接入本地 Agent 工具后，活跃会话会实时出现在这里。"
        } else {
            subtitle = "启动已接入的 Agent 后，会话会出现在这里。"
        }
        return ColdStartEmptyStatePresentation(
            title: "暂无活跃会话",
            subtitle: subtitle,
            primaryButtonTitle: action,
            primaryButtonTarget: .harnesses
        )
    }
}

/// Lightweight Dashboard prompt presentation shown when live sessions already exist (for example T3)
/// while locally detected Harnesses remain unconfigured or await Host restart, and no #10 card is active.
public struct DashboardOnboardingPromptPresentation: Equatable, Sendable {
    public let title: String
    public let subtitle: String
    public let actionTitle: String
    public let actionTarget: SettingsPane

    public static func make(from projection: HarnessOnboardingProjection) -> DashboardOnboardingPromptPresentation? {
        guard projection.needsOnboardingAttention else { return nil }

        if projection.hasUnconfiguredLocalHarnesses && projection.hasPendingHostRestarts {
            let unconfiguredNames = projection.unconfiguredHarnesses.map(\.shortLabel).joined(separator: "、")
            let restartNames = projection.pendingRestartHarnesses.map(\.shortLabel).joined(separator: "、")
            return DashboardOnboardingPromptPresentation(
                title: "本地工具待接入（\(projection.detectedOnboardingRatioText)）· \(projection.pendingRestartHarnesses.count) 项待重启",
                subtitle: "未接入：\(unconfiguredNames)；重启 \(restartNames) 后将自动连通。",
                actionTitle: "接入 Agent…",
                actionTarget: .harnesses
            )
        }

        if projection.hasUnconfiguredLocalHarnesses {
            let names = projection.unconfiguredHarnesses.map(\.shortLabel).joined(separator: "、")
            let subtitle = projection.hasActiveT3Sessions
                ? "即使已有 T3 会话，\(names) 仍需完成只读接入才会被实时监控。"
                : "完成只读接入后，\(names) 的会话会实时出现在控制台。"
            return DashboardOnboardingPromptPresentation(
                title: "检测到 \(projection.unconfiguredHarnesses.count) 个本地工具尚未接入（\(projection.detectedOnboardingRatioText)）",
                subtitle: subtitle,
                actionTitle: "接入 Agent…",
                actionTarget: .harnesses
            )
        }

        if projection.hasPendingHostRestarts {
            let restartNames = projection.pendingRestartHarnesses.map(\.shortLabel).joined(separator: "、")
            return DashboardOnboardingPromptPresentation(
                title: "等待重启生效：\(restartNames)",
                subtitle: "重启对应 Host 并启动会话后，状态将自动转为已连通。",
                actionTitle: "查看接入状态…",
                actionTarget: .harnesses
            )
        }

        let guidedHarnesses = projection.harnessesWithManualGuidance
        let guidedNames = guidedHarnesses.map(\.shortLabel).joined(separator: "、")
        let guidanceDetail = guidedHarnesses.flatMap(\.manualGuidance).first
            ?? "请前往接入设置查看本机工具状态指引。"
        return DashboardOnboardingPromptPresentation(
            title: "需完成本机操作：\(guidedNames)",
            subtitle: guidanceDetail,
            actionTitle: "查看接入状态…",
            actionTarget: .harnesses
        )
    }
}

/// Pure presentation model for each Harness row inside Settings -> 接入 Agent.
public struct HarnessRowPresentation: Equatable, Sendable {
    public let detectionMessage: String?
    public let showsPersistentRestartReminder: Bool
    public let restartReminderTitle: String?
    public let restartReminderBody: String?
    public let liveHeartbeatBadgeTitle: String?
    public let primaryActionTitle: String?
    /// Per-row setup/update actions are always secondary so top "批量接入" remains the sole solid-blue primary CTA.
    public let usesProminentButtonStyle: Bool
    public let manualGuidance: [String]

    public static func detectionNote(
        for detectionState: HarnessDetectionState,
        inspectionStatus: HarnessHealthStatus
    ) -> String? {
        switch detectionState {
        case .cliAvailable:
            return nil
        case .desktopConfigDetected:
            return inspectionStatus == .installed
                ? nil
                : "已检测到本地桌面端配置目录（无需命令行工具）。"
        case .configDirOnlyWithoutCLI:
            return "未在 PATH 中检测到可执行命令，但已发现本地配置目录；仍可写入只读配置，在工具启动后生效。"
        case .desktopNotDetected:
            return "未检测到桌面端本地配置目录，请先启动一次应用后再接入。"
        case .notDetected:
            return "未检测到本机安装（未发现可执行命令与本地配置目录）。"
        }
    }

    public static func make(
        inspection: HarnessInspection,
        liveStatus: HarnessLiveStatus?,
        catalog: HarnessCatalog
    ) -> HarnessRowPresentation {
        let isPendingRestart = !inspection.needsPairing && liveStatus?.isPendingHostRestart == true
        let activeCount = liveStatus?.activeSessionCount ?? 0
        let liveBadge = (!inspection.needsPairing && !isPendingRestart && activeCount > 0)
            ? "已连通 · \(activeCount) 个活跃会话"
            : nil

        let actionTitle: String?
        if inspection.status == .installed {
            actionTitle = nil
        } else if inspection.status == .outdated {
            actionTitle = "更新"
        } else {
            actionTitle = "接入"
        }

        let restartBody: String?
        if isPendingRestart {
            restartBody = catalog[inspection.harness]?.setupHint
                ?? "请重启对应 Host 并打开一个会话，收到活跃心跳后将自动转为已连通。"
        } else {
            restartBody = nil
        }

        return HarnessRowPresentation(
            detectionMessage: detectionNote(for: inspection.detectionState, inspectionStatus: inspection.status),
            showsPersistentRestartReminder: isPendingRestart,
            restartReminderTitle: isPendingRestart ? "需重启对应 Host 后生效" : nil,
            restartReminderBody: restartBody,
            liveHeartbeatBadgeTitle: liveBadge,
            primaryActionTitle: actionTitle,
            usesProminentButtonStyle: false,
            manualGuidance: inspection.manualGuidance.compactMap(\.nonEmptyTrimmed)
        )
    }
}

/// Pure summary model for the live monitor daemon active sources bar in Settings -> 接入 Agent.
public struct LiveMonitorSourcesSummary: Equatable, Sendable {
    public let headline: String
    public let isConnected: Bool
    public let sources: [ActiveHarnessSourceCount]
    public let detectedRatioLabel: String?

    public static func make(from projection: HarnessOnboardingProjection) -> LiveMonitorSourcesSummary {
        let headline: String
        if !projection.isMonitorConnected {
            headline = "监控守护未连接，等待重连…"
        } else if projection.activeSources.isEmpty {
            headline = "监控守护已连接 · 暂未收到活跃会话"
        } else {
            headline = "监控守护已接收 \(projection.totalActiveSessionCount) 个活跃会话"
        }

        let ratioLabel: String?
        if projection.hasInspectionReport && projection.detectedCount > 0 {
            ratioLabel = "本机已检测 \(projection.detectedOnboardingRatioText) 已接入"
        } else {
            ratioLabel = nil
        }

        return LiveMonitorSourcesSummary(
            headline: headline,
            isConnected: projection.isMonitorConnected,
            sources: projection.activeSources,
            detectedRatioLabel: ratioLabel
        )
    }
}
