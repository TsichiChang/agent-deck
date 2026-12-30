import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

// MARK: - Pure Global Hotkeys Status Presentation

/// Single source of truth for the Global Hotkeys toggle subtitle and paused-with-bindings cue
/// inside `SettingsHotkeysSectionView`. Guarantees accurate zero-binding guidance copy whenever
/// 0 shortcuts are configured (never misleadingly claiming "原有绑定已保留").
public struct GlobalHotkeysStatusPresentation: Equatable, Sendable {
    public let configuredBindingCount: Int
    public let subtitle: String
    public let pausedBannerMessage: String?

    public init(
        globalHotkeysEnabled: Bool,
        configuredBindingCount: Int,
        registeredBindingCount: Int,
        runtimeMessage: String?
    ) {
        self.configuredBindingCount = configuredBindingCount
        if let runtimeMessage, !runtimeMessage.isEmpty {
            self.subtitle = runtimeMessage
        } else {
            self.subtitle = HotkeyCenter.statusMessage(
                globalHotkeysEnabled: globalHotkeysEnabled,
                configuredBindingCount: configuredBindingCount,
                activeCount: registeredBindingCount
            )
        }
        if !globalHotkeysEnabled && configuredBindingCount > 0 {
            self.pausedBannerMessage = "全局快捷键已关闭，已保留 \(configuredBindingCount) 条绑定暂未生效。"
        } else {
            self.pausedBannerMessage = nil
        }
    }
}

// MARK: - Merged Hotkeys Sections (Inside Workspaces & Hotkeys Pane)

struct SettingsHotkeysSectionView: View {
    let store: DeckStore
    @ObservedObject private var preferencesSlice: DeckPreferencesSlice
    @ObservedObject private var feedbackBannerSlice: FeedbackBannerSlice
    @ObservedObject var permissions: DeckPermissionsMonitor
    @ObservedObject var hotkeyCenter: HotkeyCenter
    @ObservedObject var navigation: SettingsNavigationState
    let openQuickSwitcher: () -> Void

    @State private var confirmClearHotkeys = false

    @MainActor
    init(
        store: DeckStore,
        permissions: DeckPermissionsMonitor,
        hotkeyCenter: HotkeyCenter,
        navigation: SettingsNavigationState,
        openQuickSwitcher: @escaping () -> Void
    ) {
        self.store = store
        self.preferencesSlice = store.preferencesSlice
        self.feedbackBannerSlice = store.feedbackBannerSlice
        self.permissions = permissions
        self.hotkeyCenter = hotkeyCenter
        self.navigation = navigation
        self.openQuickSwitcher = openQuickSwitcher
    }

    private var preferences: DeckPreferences {
        preferencesSlice.preferences
    }

    private var statusPresentation: GlobalHotkeysStatusPresentation {
        let summary = hotkeyCenter.bindingSummary
        return GlobalHotkeysStatusPresentation(
            globalHotkeysEnabled: preferences.globalHotkeys,
            configuredBindingCount: summary.configuredCount,
            registeredBindingCount: hotkeyCenter.activeTargetsByToken.count,
            runtimeMessage: feedbackBannerSlice.hotkeyMessage ?? summary.pendingCommandMessage
        )
    }

    var body: some View {
        let status = statusPresentation
        return VStack(alignment: .leading, spacing: 14) {
            StudioSectionCard(
                "全局快捷键",
                subtitle: "支持组合键、功能键和数字小键盘。MADE90 改键建议使用 F13–F20。",
                icon: "command.square.fill",
                trailing: {
                    if !hotkeyCenter.allConfiguredBindings(includingDisabledT3: true).isEmpty {
                        Button("解除全部") {
                            confirmClearHotkeys = true
                        }
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true, destructive: true))
                    }
                }
            ) {
                VStack(alignment: .leading, spacing: 11) {
                    StudioToggleRow(
                        title: "启用全局快捷键",
                        subtitle: status.subtitle,
                        isOn: Binding(
                            get: { preferences.globalHotkeys },
                            set: { value in
                                _ = store.edit(.hotkeys(value))
                            }
                        )
                    )

                    if let pausedMessage = status.pausedBannerMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "pause.circle.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(DeckPalette.signalAmber)
                            Text(pausedMessage)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(DeckPalette.textPrimary)
                            Spacer(minLength: 6)
                            Button("立即开启") {
                                _ = store.edit(.hotkeys(true))
                                navigation.showNotice("已启用全局快捷键")
                            }
                            .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                            .accessibilityLabel("立即开启")
                        }
                        .padding(9.5)
                        .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(DeckPalette.border, lineWidth: 0.75)
                        )
                    }

                    StudioDivider()

                    SettingsHotkeyBindingRow(
                        title: "下一条待处理",
                        subtitle: "按优先级打开会话，重复按下可依次切换。",
                        target: .attentionQueue,
                        hotkeyCenter: hotkeyCenter,
                        onNotice: { navigation.showNotice($0) },
                        extraControl: {
                            if Made90IndicatorPickerVisibility.shouldShow(
                                made90Detected: preferencesSlice.made90Detected,
                                keyMatrixEnabled: preferences.lighting.keyMatrixEnabled,
                                indicatorMode: preferences.hotkeyBindings.attentionQueueIndicatorMode
                            ) {
                                Made90PhysicalKeyPicker(
                                    mode: preferences.hotkeyBindings.attentionQueueIndicatorMode,
                                    inferredKey: preferences.hotkeyBindings.attentionQueue?.inferredKeyCode,
                                    accessibilityLabelText: "「下一条待处理」MADE90 指示键",
                                    onSelectMode: { mode in
                                        _ = store.edit(.setAttentionIndicatorMode(mode))
                                    }
                                )
                            }
                        }
                    )

                    SettingsHotkeyBindingRow(
                        title: "搜索会话",
                        subtitle: "输入关键词，按回车打开会话。",
                        target: .quickSwitcher,
                        hotkeyCenter: hotkeyCenter,
                        onNotice: { navigation.showNotice($0) },
                        extraControl: {
                            Button("试用") {
                                openQuickSwitcher()
                            }
                            .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                        }
                    )

                    SettingsHotkeyBindingRow(
                        title: "显示或隐藏控制台",
                        target: .toggleDashboard,
                        hotkeyCenter: hotkeyCenter,
                        onNotice: { navigation.showNotice($0) }
                    )

                    StudioDivider()

                    HStack {
                        Text("在 C1–C7 命令卡片上录制或解除快捷键。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DeckPalette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("前往快捷命令") {
                            navigation.navigate(to: .commands, highlight: SettingsSearchID.commandHotkeys)
                        }
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                        .fixedSize()
                    }
                }
            }
            .settingsSearchHighlight([SettingsSearchID.globalHotkeys, SettingsSearchID.quickSwitcher], highlightedID: navigation.highlightedEntryID)

            if preferencesSlice.isT3Enabled {
                t3HotkeysSection
            } else {
                StudioSectionCard(
                    "T3 侧边栏导航",
                    icon: "macwindow"
                ) {
                    HStack {
                        Text("开启 T3 集成后，可为侧边栏会话绑定快捷键。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DeckPalette.textSecondary)
                        Spacer()
                        Button("设置 T3…") {
                            navigation.navigate(to: .harnesses, highlight: SettingsSearchID.t3HostIntegration)
                        }
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                    }
                }
            }
        }
        .alert("清空全局快捷键", isPresented: $confirmClearHotkeys) {
            Button("取消", role: .cancel) {}
            Button("全部解除", role: .destructive) {
                if store.edit(.clearAllHotkeys) {
                    navigation.showNotice("已清空全局快捷键")
                }
            }
        } message: {
            Text("这会清除所有已录制的快捷键，包括快捷入口和 T3 快捷键。")
        }
    }

    private var t3HotkeysSection: some View {
        StudioSectionCard(
            "T3 侧边栏导航",
            subtitle: "按 T3 侧边栏中的位置切换会话。",
            icon: "macwindow.badge.plus"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if preferences.hotkeyBindings.hasAnyT3SidebarShortcut && !permissions.snapshot.accessibility.isGranted {
                    HStack(spacing: 8) {
                        Image(systemName: "accessibility")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DeckPalette.signalAmber)
                        Text("切换 T3 侧边栏会话需要「辅助功能」权限。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DeckPalette.textPrimary)
                        Spacer()
                        Button("立即授权") {
                            navigation.navigate(to: .permissions, highlight: SettingsSearchID.permAccessibility)
                        }
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                    }
                    .padding(10)
                    .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }

                Text("侧边栏会话（⌘1–9）")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DeckPalette.textSecondary)

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(1...9, id: \.self) { digit in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("⌘\(digit)")
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(DeckPalette.textPrimary)
                                Spacer()
                            }
                            ShortcutRecorderButton(
                                target: .t3Sidebar(digit: digit),
                                hotkeyCenter: hotkeyCenter,
                                compact: true,
                                onNotice: { navigation.showNotice($0) }
                            )
                            if let issue = hotkeyCenter.issuesByTarget[.t3Sidebar(digit: digit)] {
                                Text(issue.message)
                                    .font(.system(size: DeckTypography.minimumMetadataSize))
                                    .foregroundStyle(DeckPalette.signalRed)
                                    .lineLimit(2)
                            }
                        }
                        .padding(9)
                        .background(DeckPalette.surfaceRecessed.opacity(0.6), in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9.5, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.75))
                    }
                }
            }
        }
        .settingsSearchHighlight([SettingsSearchID.t3SidebarHotkeys], highlightedID: navigation.highlightedEntryID)
    }
}
