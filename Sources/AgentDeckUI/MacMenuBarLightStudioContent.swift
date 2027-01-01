import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import SwiftUI

// MARK: - Mac Menu Bar Light Strip Studio Content

private struct WindowLightPreview: Identifiable {
    let id = UUID()
    let state: AmbientStateKey
}

/// The preview stays fixed while the settings window scrolls to a matching control.
struct MacMenuBarLightStudioContent: View {
    let store: DeckStore
    @ObservedObject private var preferencesSlice: DeckPreferencesSlice
    let cardSpacing: CGFloat
    let highlightedEntryID: String?

    @StateObject private var lightingDraft: DebouncedPreferenceDraft<AmbientLightingConfig>
    @ObservedObject private var screenInventory: ScreenInventoryMonitor
    @State private var choosingFirstDisplay = false
    @State private var windowPreview: WindowLightPreview?
    @State private var previewResetTask: Task<Void, Never>?
    @State private var draggingStateKey: AmbientStateKey?
    @State private var dropTargetStateKey: AmbientStateKey?

    @MainActor
    init(
        store: DeckStore,
        screenInventory: ScreenInventoryMonitor,
        cardSpacing: CGFloat = 13,
        highlightedEntryID: String? = nil
    ) {
        self.store = store
        self.screenInventory = screenInventory
        self.preferencesSlice = store.preferencesSlice
        self.cardSpacing = cardSpacing
        self.highlightedEntryID = highlightedEntryID
        _lightingDraft = StateObject(wrappedValue: DebouncedPreferenceDraft(
            initialValue: store.preferencesSlice.preferences.menuBarLighting,
            debounceInterval: .milliseconds(160),
            normalize: { $0.normalized() },
            persist: { [weak store] updated in
                store?.edit(.updateMenuBarLighting(updated)) ?? false
            }
        ))
    }

    private var preferences: DeckPreferences {
        preferencesSlice.preferences
    }

    private var menuBarLighting: AmbientLightingConfig {
        lightingDraft.value
    }

    private var isEnabled: Bool {
        preferences.menuBarLightEnabled
    }

    private var displayTarget: ScreenLightDisplayTarget {
        screenInventory.selectionWithObservedIdentities(preferences.menuBarLightDisplayTarget)
    }

    private var orderedActiveStates: [AmbientStateKey] {
        menuBarLighting.priorityOrder.filter { $0 != .idle }
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsTopLightPreview(
                surface: store.dashboardSurface,
                height: CGFloat(preferences.menuBarLightHeight),
                reduceMotion: screenInventory.environment.reduceMotion,
                reduceTransparency: screenInventory.environment.reduceTransparency,
                menuBarLighting: menuBarLighting,
                isEnabled: isEnabled,
                windowPreview: windowPreview
            )
            .padding(.horizontal, 20)
            .padding(.vertical, 7)
            .background(DeckPalette.chrome.opacity(0.65))
            PreferenceWriteNotice(store: store, editor: .macMenuBar)
                .padding(.horizontal, 18)
            StudioDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: cardSpacing) {
                    masterCard
                        .settingsSearchHighlight([SettingsSearchID.menuBarLight], highlightedID: highlightedEntryID)
                    displayTargetCard
                        .settingsSearchHighlight([SettingsSearchID.menuBarLightDisplays], highlightedID: highlightedEntryID)
                    stateRulesCard
                        .settingsSearchHighlight([SettingsSearchID.menuBarLightRules], highlightedID: highlightedEntryID)
                    transitionCard
                        .settingsSearchHighlight([SettingsSearchID.menuBarLightTransition], highlightedID: highlightedEntryID)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
        }
        .onAppear {
            lightingDraft.syncExternal(preferences.menuBarLighting)
            screenInventory.refresh()
        }
        .onChange(of: preferences.menuBarLighting) { _, updated in
            lightingDraft.syncExternal(updated)
        }
        .onDisappear {
            lightingDraft.flush()
            previewResetTask?.cancel()
            windowPreview = nil
        }
    }

    // MARK: - Master Switch & Presets

    private var masterCard: some View {
        StudioSectionCard(
            "屏幕顶部灯带",
            subtitle: "灯带贴着屏幕顶边显示。隐藏菜单栏或关闭菜单栏图标后，灯带仍能正常显示。",
            icon: "rectangle.topthird.inset.filled",
            trailing: {
                Button("恢复默认") {
                    lightingDraft.discard()
                    if store.edit(.resetMenuBarLighting) {
                        lightingDraft.reset(to: preferencesSlice.preferences.menuBarLighting)
                    }
                }
                .buttonStyle(DeckSecondaryButtonStyle(compact: true))
            }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                StudioToggleRow(
                    title: "启用 Mac 顶部灯带",
                    subtitle: "灯带随会话状态变色，空闲时自动熄灭。",
                    isOn: Binding(
                        get: { isEnabled },
                        set: { enabled in
                            _ = store.edit(.menuBarLightEnabled(enabled))
                        }
                    )
                )

                StudioToggleRow(
                    title: "全屏时隐藏灯带",
                    subtitle: "全屏所在屏幕会隐藏灯带和试灯。后台应用、自定义全屏和部分分屏可能识别不准，演示前请核对下方状态。",
                    isOn: Binding(
                        get: { preferences.menuBarLightHideInFullScreen },
                        set: { _ = store.edit(.menuBarLightHideInFullScreen($0)) }
                    ),
                    accessibilityIdentifier: DeckAccessibilityID.settingsMenuBarLightHideInFullScreenToggle
                )
                .settingsSearchHighlight([SettingsSearchID.menuBarLightFullScreen], highlightedID: highlightedEntryID, cornerRadius: 6)

                if let accessibilityNotice {
                    inlineNoticeRow(icon: "info.circle.fill", color: DeckPalette.signalAmber, text: accessibilityNotice)
                }

                StudioDivider()

                // Presets
                VStack(alignment: .leading, spacing: 7) {
                    Text("灯效预设")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DeckPalette.textSecondary)

                    HStack(spacing: 8) {
                        presetCard(
                            title: "默认",
                            subtitle: "工作往返，异常脉冲",
                            preset: .standard
                        )
                        presetCard(
                            title: "柔和护眼",
                            subtitle: "72% 亮度，轻柔呼吸",
                            preset: .menuBarSoft
                        )
                        presetCard(
                            title: "极简纯色",
                            subtitle: "常亮显示，减少动态",
                            preset: .minimal
                        )
                    }
                }

                StudioDivider()

                // Brightness
                HStack(spacing: 10) {
                    Text("整体亮度")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .frame(width: 64, alignment: .leading)

                    Image(systemName: "sun.min")
                        .font(.system(size: 11))
                        .foregroundStyle(DeckPalette.textTertiary)

                    Slider(value: Binding(
                        get: { menuBarLighting.brightness },
                        set: { value in stageLighting { $0.brightness = value } }
                    ), in: 0.20...1.0, step: 0.05) { editing in
                        if !editing { flushDraft() }
                    }
                    .accessibilityLabel("整体亮度")
                    .accessibilityValue("\(Int((menuBarLighting.brightness * 100).rounded()))%")

                    Image(systemName: "sun.max.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DeckPalette.textSecondary)

                    Text("\(Int((menuBarLighting.brightness * 100).rounded()))%")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(DeckPalette.textPrimary)
                        .frame(width: 38, alignment: .trailing)
                }

                HStack(spacing: 10) {
                    Text("灯带高度")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .frame(width: 64, alignment: .leading)
                    Slider(value: Binding(
                        get: { Double(preferences.menuBarLightHeight) },
                        set: { _ = store.edit(.menuBarLightHeight(Int($0.rounded()))) }
                    ), in: Double(ScreenLightHeight.range.lowerBound)...Double(ScreenLightHeight.range.upperBound), step: 1)
                    .accessibilityLabel("灯带高度")
                    .accessibilityValue("\(preferences.menuBarLightHeight) pt")

                    Text("\(preferences.menuBarLightHeight) pt")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(DeckPalette.textPrimary)
                        .frame(width: 42, alignment: .trailing)
                }
                .settingsSearchHighlight([SettingsSearchID.menuBarLightHeight], highlightedID: highlightedEntryID, cornerRadius: 6)
            }
        }
    }

    // MARK: - Multi-Display Target Selection

    private var displayTargetCard: some View {
        let displays = screenInventory.displays
        let offlineSavedIDs = displayTarget.mode == .specific
            ? displayTarget.displayIDs.filter { id in !displays.contains { displayTarget.matches(id, display: $0) } }
            : []

        return StudioSectionCard(
            "显示屏幕",
            subtitle: displayTarget.mode == .specific
                ? "全部断开时由主屏幕临时接替。取消勾选或移除最后一项会切回「跟随主屏幕」。"
                : "默认跟随 macOS 主显示器，切换窗口不会改变灯带位置。",
            icon: "display.2",
            trailing: {
                Text("已连接 \(displays.count) 台")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(DeckPalette.surfaceRecessed, in: Capsule())
                    .overlay(Capsule().strokeBorder(DeckPalette.border, lineWidth: 0.75))
            }
        ) {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    ForEach(ScreenLightDisplayTarget.Mode.allCases) { mode in
                        displayModeCard(mode)
                    }
                }

                HStack(spacing: 10) {
                    Button("在选中屏幕试灯") { store.previewMenuBarLight(.working) }
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                        .disabled(screenInventory.environment.reduceTransparency)
                    Text(screenInventory.environment.reduceTransparency
                         ? "已开启「降低透明度」，暂时无法试灯。"
                         : "在目标屏幕上同步播放 3 秒，无需开启灯带。结束后按最新会话状态显示。")
                        .font(.system(size: 11))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if choosingFirstDisplay {
                    inlineNoticeRow(
                        icon: "info.circle.fill",
                        color: DeckPalette.signalAmber,
                        text: "请勾选要展示灯带的屏幕。选定前仍使用「\(displayTarget.mode.title)」。"
                    )
                }
                if displayTarget.mode == .specific && displays.isEmpty {
                    inlineNoticeRow(
                        icon: "info.circle.fill",
                        color: DeckPalette.signalAmber,
                        text: "已指定的显示器当前未连接，选择已保留。"
                    )
                }

                if !displays.isEmpty || !offlineSavedIDs.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(displays, id: \.displayID) { display in
                            connectedDisplayRow(display, totalCount: displays.count)
                        }

                        ForEach(offlineSavedIDs, id: \.self) { savedID in
                            offlineDisplayRow(id: savedID)
                        }
                    }
                }
            }
        }
    }

    private func displayModeCard(_ mode: ScreenLightDisplayTarget.Mode) -> some View {
        let selected = displayTarget.mode == mode
        let icon = switch mode {
        case .primary: "display"
        case .all: "rectangle.split.2x1"
        case .specific: "checkmark.rectangle.stack"
        }
        return SelectableOptionCard(
            selected: selected,
            cornerRadius: 9,
            horizontalPadding: 10,
            verticalPadding: 8.5,
            showShadow: false
        ) {
            if let target = displayTarget.switching(to: mode, displays: screenInventory.displays) {
                saveDisplayTarget(target)
            } else {
                choosingFirstDisplay = true
            }
        } content: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(selected ? DeckPalette.accent : DeckPalette.textSecondary)
                    Text(mode.title)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(DeckPalette.textPrimary)
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DeckPalette.accent)
                    }
                }
                Text(mode.subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityLabel(mode.title)
        .accessibilityHint(mode.subtitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func connectedDisplayRow(_ display: ConnectedDisplayInfo, totalCount: Int) -> some View {
        let rowStatus = screenInventory.status(for: display, isLightEnabled: isEnabled)
        let highlightActive = rowStatus == .active || rowStatus == .standby

        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(highlightActive ? DeckPalette.accentSoft : DeckPalette.surfaceRecessed)
                Image(systemName: display.isBuiltIn ? "laptopcomputer" : "display")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(highlightActive ? DeckPalette.accent : DeckPalette.textSecondary)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(display.displayLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DeckPalette.textPrimary)
                        .lineLimit(1)

                    if display.isPrimary {
                        let temporary = screenInventory.layout.isUsingPrimaryFallback
                        Text(temporary ? "主屏幕临时接替" : "主屏幕")
                            .accessibilityLabel(temporary ? "\(display.displayLabel)，主屏幕临时接替" : "主屏幕")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(DeckPalette.accent)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(DeckPalette.accentSoft, in: Capsule())
                    }
                }

                Text(display.resolutionText)
                    .font(.system(size: DeckTypography.minimumMetadataSize, design: .monospaced))
                    .foregroundStyle(DeckPalette.textTertiary)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                displayStatusBadge(rowStatus, display: display)

                if display.identity.hardwareID == nil && display.identity.uuid == nil {
                    Text("无法识别设备")
                        .font(.system(size: DeckTypography.minimumMetadataSize))
                        .foregroundStyle(DeckPalette.signalAmber)
                } else if displayTarget.mode != .specific && !choosingFirstDisplay {
                    if totalCount > 1 {
                        let single = displayTarget.only(display)
                        Button("仅此屏幕") {
                            if let single { saveDisplayTarget(single) }
                        }
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                        .disabled(single == nil)
                    }
                } else {
                    let blocked = !displayTarget.isChecked(display) && displayTarget.availableID(for: display) == nil
                    if blocked {
                        Text("设备标识重复，无法确认")
                            .font(.system(size: DeckTypography.minimumMetadataSize))
                            .foregroundStyle(DeckPalette.signalAmber)
                    }
                    StudioSwitch(
                        label: "在「\(display.displayLabel)」展示顶部灯带",
                        help: "控制是否在「\(display.displayLabel)」显示 Mac 顶部灯带",
                        isOn: Binding(
                            get: { displayTarget.isChecked(display) },
                            set: { checked in saveDisplayTarget(displayTarget.setting(display, selected: checked)) }
                        ),
                        mini: true
                    )
                    .disabled(blocked)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(DeckPalette.surfaceRecessed.opacity(0.65), in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                .strokeBorder(
                    displayTarget.mode == .specific && highlightActive ? DeckPalette.accent.opacity(0.45) : DeckPalette.border,
                    lineWidth: 0.8
                )
        )
    }

    private func displayStatusBadge(_ status: ScreenLightDisplayRowStatus, display: ConnectedDisplayInfo) -> some View {
        let color: Color = switch status {
        case .active: DeckPalette.signalGreen
        case .systemHidden, .fullScreenHidden, .unavailable: DeckPalette.signalAmber
        case .disabled, .standby, .unselected: DeckPalette.textSecondary
        }
        return Text(status.badgeTitle)
            .font(.system(size: DeckTypography.minimumMetadataSize, weight: status.isActiveGreen ? .semibold : .medium))
            .foregroundStyle(color)
            .accessibilityLabel("\(display.displayLabel)，屏幕状态：\(status.badgeTitle)")
    }

    private func offlineDisplayRow(id: String) -> some View {
        let name = displayTarget.displayNames[id] ?? "已保存的显示器"
        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    .fill(DeckPalette.surfaceRecessed)
                Image(systemName: "display.trianglebadge.exclamationmark")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DeckPalette.textTertiary)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .lineLimit(1)
                    Text("未连接")
                        .accessibilityLabel("\(name)，屏幕状态：未连接")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(DeckPalette.textTertiary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(DeckPalette.surfaceRecessed, in: Capsule())
                }
                Text("重新接入后仍会选中这台显示器")
                    .font(.system(size: DeckTypography.minimumMetadataSize))
                    .foregroundStyle(DeckPalette.textTertiary)
            }

            Spacer(minLength: 8)

            Button("移除") {
                saveDisplayTarget(displayTarget.removing(id))
            }
            .buttonStyle(DeckSecondaryButtonStyle(compact: true))
            .accessibilityLabel("移除「\(name)」")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(DeckPalette.surfaceRecessed.opacity(0.45), in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9.5, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.75))
    }

    private func saveDisplayTarget(_ target: ScreenLightDisplayTarget) {
        if store.edit(.menuBarLightDisplayTarget(target.observing(screenInventory.displays))) {
            choosingFirstDisplay = false
        }
    }

    private func inlineNoticeRow(icon: String, color: Color, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11.5))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(DeckPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
    }

    private var accessibilityNotice: String? {
        if screenInventory.environment.reduceTransparency {
            return "系统已开启「降低透明度」，屏幕顶部灯带暂不可用。"
        }
        if screenInventory.environment.reduceMotion {
            return "系统已开启「减少动态效果」，顶部灯带将以静态纯色呈现。"
        }
        return nil
    }

    private func presetCard(title: String, subtitle: String, preset: AmbientLightingConfig) -> some View {
        let selected = menuBarLighting.matchesMenuBarPreset(preset)
        return SelectableOptionCard(
            selected: selected,
            cornerRadius: 9,
            horizontalPadding: 10,
            verticalPadding: 8,
            showShadow: false
        ) {
            lightingDraft.discard()
            if store.edit(.applyMenuBarLightingPreset(preset)) {
                lightingDraft.reset(to: preferencesSlice.preferences.menuBarLighting)
            }
        } content: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(DeckPalette.textPrimary)
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DeckPalette.accent)
                    }
                }
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Per-State Priority & Rules

    private var stateRulesCard: some View {
        StudioSectionCard(
            "状态优先级与灯效",
            subtitle: "拖动规则或点上下箭头调整优先级。灯带显示排在最前的已启用活跃状态。点播放按钮只在设置窗口内预览。",
            icon: "list.number"
        ) {
            VStack(spacing: 8) {
                ForEach(Array(orderedActiveStates.enumerated()), id: \.element) { idx, key in
                    AmbientStateRuleEditorRow(
                        rank: idx + 1,
                        total: orderedActiveStates.count,
                        stateKey: key,
                        rule: menuBarLighting.rule(for: key),
                        layout: .compact,
                        onMoveUp: { moveActivePriority(key, by: -1) },
                        onMoveDown: { moveActivePriority(key, by: 1) },
                        onChange: { updated in mutateLighting { $0.setRule(updated, for: key) } },
                        onStageChange: { updated in stageLighting { $0.setRule(updated, for: key) } },
                        onCommitChange: { flushDraft() },
                        onPreview: { triggerPreview(for: key) },
                        showDragHandle: true,
                        isDropTargeted: dropTargetStateKey == key && draggingStateKey != key
                    )
                    .ambientPriorityReorderable(
                        key: key,
                        draggingKey: $draggingStateKey,
                        dropTargetKey: $dropTargetStateKey
                    ) { source, target in
                        mutateLighting { $0.movePriority(source, toTarget: target, activeOnly: true) }
                    }
                }
            }
        }
    }

    // MARK: - Transition Speed

    private var transitionCard: some View {
        StudioSectionCard(
            "颜色过渡",
            subtitle: "控制状态切换时屏幕顶部灯带的颜色渐变速度。",
            icon: "waveform.path.ecg"
        ) {
            LightingTransitionPresetPicker(
                selected: LightingTransitionPreset.matching(menuBarLighting),
                style: .compact
            ) { preset in
                mutateLighting { preset.apply(to: &$0) }
            }
        }
    }

    // MARK: - Helpers

    private func moveActivePriority(_ key: AmbientStateKey, by delta: Int) {
        mutateLighting { cfg in
            var active = cfg.priorityOrder.filter { $0 != .idle }
            guard let current = active.firstIndex(of: key) else { return }
            let target = min(active.count - 1, max(0, current + delta))
            guard target != current else { return }
            active.remove(at: current)
            active.insert(key, at: target)
            cfg.priorityOrder = active + [.idle]
        }
    }

    private func mutateLighting(_ transform: (inout AmbientLightingConfig) -> Void) {
        lightingDraft.commit(transform)
    }

    private func stageLighting(_ transform: (inout AmbientLightingConfig) -> Void) {
        lightingDraft.stage(transform)
    }

    private func flushDraft() {
        lightingDraft.flush()
    }

    private func triggerPreview(for key: AmbientStateKey) {
        windowPreview = WindowLightPreview(state: key)
        previewResetTask?.cancel()
        previewResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.0))
            guard !Task.isCancelled else { return }
            windowPreview = nil
        }
    }
}

private struct SettingsTopLightPreview: View {
    @ObservedObject var surface: DashboardSurfaceModel
    let height: CGFloat
    let reduceMotion: Bool
    let reduceTransparency: Bool
    let menuBarLighting: AmbientLightingConfig
    let isEnabled: Bool
    let windowPreview: WindowLightPreview?

    private func caption(for state: AmbientStateKey, light: MenuBarLight?) -> String {
        if reduceTransparency { return "已开启「降低透明度」，系统已隐藏灯带" }
        if !isEnabled && windowPreview == nil {
            return "Mac 顶部灯带未开启，可在下方预览各状态的灯效"
        }
        guard state != .idle else {
            return surface.snapshot.screenLightTrial == nil ? "当前无活跃状态，灯带熄灭" : "当前无活跃状态"
        }
        guard let light else { return "当前预览：\(state.title)已关闭，灯带熄灭" }
        let style = reduceMotion ? "静态" : light.rule.style.title
        return "当前预览：\(state.title)（\(style) · \(Int((light.brightness * 100).rounded()))%）"
    }

    var body: some View {
        let indicator = MenuBarStatusSignature(snapshot: surface.snapshot).indicator
        let state = windowPreview?.state ?? indicator.tone.ambientStateKey ?? .idle
        let light = isEnabled || windowPreview != nil ? MenuBarLight(state: state, lighting: menuBarLighting) : nil

        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .top) {
                DeckPalette.surfaceRecessed
                if !reduceTransparency, let light {
                    MenuBarLightPreviewBand(reduceMotion: reduceMotion, light: light, previewID: windowPreview?.id)
                        .frame(height: height)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: max(30, height))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(DeckPalette.borderStrong, lineWidth: 0.75)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Mac 顶部灯带预览")
            .accessibilityValue("\(Int(height)) pt")

            HStack {
                Text(caption(for: state, light: light))
                    .font(.system(size: 10.5))
                    .foregroundStyle(DeckPalette.textTertiary)
                Spacer()
                if !reduceTransparency, surface.snapshot.screenLightTrial != nil {
                    Text("屏幕试灯中")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DeckPalette.accent)
                }
                Text("窗口预览 · \(Int(height)) pt")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DeckPalette.textSecondary)
            }
        }
    }
}

private struct MenuBarLightPreviewBand: NSViewRepresentable {
    let reduceMotion: Bool
    let light: MenuBarLight
    let previewID: UUID?

    func makeNSView(context: Context) -> MenuBarLightBandView {
        MenuBarLightBandView(frame: .zero, overlaysMenuBar: false)
    }

    func updateNSView(_ view: MenuBarLightBandView, context: Context) {
        view.display(light, reduceMotion: reduceMotion, previewID: previewID)
    }
}
