import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

struct Made90LightingEditor: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.deckWindowVisible) private var windowVisible
    let store: DeckStore
    let highlightedEntryID: String?
    @ObservedObject private var preferencesSlice: DeckPreferencesSlice
    @StateObject private var localPreview = LocalAmbientPreviewModel()
    @StateObject private var lightingDraft: DebouncedPreferenceDraft<AmbientLightingConfig>
    @State private var draggingStateKey: AmbientStateKey?
    @State private var dropTargetStateKey: AmbientStateKey?
    @State private var showFineTransition = false

    init(store: DeckStore, highlightedEntryID: String? = nil) {
        self.highlightedEntryID = highlightedEntryID
        self.store = store
        self.preferencesSlice = store.preferencesSlice
        let initialLighting = store.preferencesSlice.preferences.lighting
        _lightingDraft = StateObject(wrappedValue: DebouncedPreferenceDraft(
            initialValue: initialLighting,
            debounceInterval: .milliseconds(220),
            normalize: { $0.normalized() },
            persist: { [weak store] updated in
                store?.edit(.updateLighting(updated)) ?? false
            }
        ))
    }

    private var preferences: DeckPreferences { preferencesSlice.preferences }
    private var lighting: AmbientLightingConfig { lightingDraft.value }

    private var canPreviewOnKeyboard: Bool {
        preferencesSlice.made90Available && preferences.nativeAmbient && preferences.ambientEnabled
    }

    var body: some View {
        VStack(spacing: 0) {
            opticalPreviewStage
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            PreferenceWriteNotice(store: store, editor: .made90)
                .padding(.horizontal, 18)
            StudioDivider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    scenarioPresets
                    masterSection
                        .settingsSearchHighlight([SettingsSearchID.made90Ambient], highlightedID: highlightedEntryID)
                    stateRulesSection
                    transitionSection
                    keyMatrixSection
                        .settingsSearchHighlight([SettingsSearchID.made90KeyMatrix], highlightedID: highlightedEntryID)
                }
                .padding(18)
            }
        }
        .onAppear { lightingDraft.syncExternal(preferences.lighting) }
        .task(id: windowVisible) {
            guard windowVisible else { return }
            // The hardware adapter is idle until sync is enabled. Presence checks open no HID handles.
            while !Task.isCancelled {
                await store.refreshMade90DetectionAsync()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onChange(of: preferences.lighting) { _, updated in
            lightingDraft.syncExternal(updated)
        }
        .onDisappear {
            lightingDraft.flush()
        }
    }

    // MARK: - Hero Optical Lightbar Stage & Visual Presets

    private var opticalPreviewStage: some View {
        VStack(alignment: .leading, spacing: 12) {
            AmbientLivePreviewHeader(
                live: store.ambientLive,
                canMirrorHardware: canPreviewOnKeyboard,
                surface: store.dashboardSurface,
                localPreview: localPreview,
                lighting: lighting,
                localActive: preferences.ambientEnabled,
                onDemo: { triggerPreview(.transitionDemo()) },
                onReset: {
                    localPreview.clearPreview()
                    lightingDraft.discard()
                    store.edit(.resetLighting)
                    lightingDraft.reset(to: preferencesSlice.preferences.lighting)
                }
            )

            Made90PreviewBarStage(
                surface: store.dashboardSurface,
                live: store.ambientLive,
                localPreview: localPreview,
                canMirrorHardware: canPreviewOnKeyboard,
                lighting: lighting,
                localActive: preferences.ambientEnabled
            )
        }
        .padding(14)
        .background(
            ZStack {
                DeckPalette.hardwareStage
                LinearGradient(
                    colors: [Color.white.opacity(0.065), Color.clear, Color.black.opacity(0.24)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.22), Color.white.opacity(0.06)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: Color.black.opacity(scheme == .dark ? 0.55 : 0.20), radius: 14, x: 0, y: 5)
    }

    private var scenarioPresets: some View {
        HStack(spacing: 10) {
            scenarioPresetCard(
                title: "默认",
                subtitle: "工作时蓝光往返，异常时红灯闪烁",
                dots: ["FF1E28", "FFB800", "2484FF", "30D158", "F5F8FF"],
                preset: .standard,
                accessibilityIdentifier: DeckAccessibilityID.lightingMade90PresetStandard
            )
            scenarioPresetCard(
                title: "静谧专注",
                subtitle: lighting.keyMatrixEnabled ? "亮度 80%，空闲时灯带熄灭" : "亮度 80%，空闲时恢复原厂灯效",
                dots: ["FF1E28", "FFB800", "2484FF", "30D158"],
                preset: .focus,
                nativeIdle: true,
                accessibilityIdentifier: DeckAccessibilityID.lightingMade90PresetFocus
            )
            scenarioPresetCard(
                title: "极简纯色",
                subtitle: "平时常亮，异常时闪烁 3 次",
                dots: ["FF1E28", "FFB800", "2484FF", "30D158", "F5F8FF"],
                preset: .minimal,
                accessibilityIdentifier: DeckAccessibilityID.lightingMade90PresetMinimal
            )
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func scenarioPresetCard(
        title: String,
        subtitle: String,
        dots: [String],
        preset: AmbientLightingConfig,
        nativeIdle: Bool = false,
        accessibilityIdentifier: String
    ) -> some View {
        let isActive = preferences.ambientEnabled && lighting.matchesPreset(preset)
        return SelectableOptionCard(
            selected: isActive,
            cornerRadius: 12.5,
            horizontalPadding: 12,
            verticalPadding: 12,
            useSurfaceWhenInactive: true,
            expandHeight: true,
            pressScale: 0.982
        ) {
            applyPreset(preset)
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        ForEach(Array(dots.enumerated()), id: \.offset) { _, hex in
                            StatusLEDOrb(hex: hex, size: 7, active: true, pulse: false)
                                .frame(width: 10, height: 10)
                        }
                        if nativeIdle {
                            Image(systemName: "keyboard")
                                .font(.system(size: 9.5))
                                .foregroundStyle(DeckPalette.textTertiary)
                        }
                    }
                    Spacer()
                    if isActive {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(DeckPalette.accent)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DeckPalette.textPrimary)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
        .accessibilityValue(isActive ? "已选中" : "未选中")
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private func applyPreset(_ preset: AmbientLightingConfig) {
        lightingDraft.discard()
        store.edit(.applyLightingPreset(preset))
        lightingDraft.reset(to: preferencesSlice.preferences.lighting)
    }

    // MARK: - Master Control

    private var masterSection: some View {
        StudioSectionCard(
            "顶部光幕（201 颗灯）",
            icon: "dial.medium.fill",
            subtitleContent: {
                Made90KeyboardLightSubtitleView(
                    surface: store.dashboardSurface,
                    conflictingDevices: preferencesSlice.made90Conflict
                )
            }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                StudioToggleRow(
                    title: "同步到键盘",
                    subtitle: lighting.lightBarSyncHint,
                    isOn: Binding(
                        get: { preferences.nativeAmbient },
                        set: { store.edit(.nativeAmbient($0)) }
                    )
                )

                StudioDivider()

                HStack(spacing: 10) {
                    Text("灯效模式")
                        .font(.system(size: 12))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .frame(width: 72, alignment: .leading)
                    Picker("灯效模式", selection: Binding(
                        get: { preferences.ambientEnabled },
                        set: { store.edit(.ambientEnabled($0)) }
                    )) {
                        Text("跟随会话状态").tag(true)
                        Text("关闭灯效").tag(false)
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }

                LightingSliderRow(
                    title: "光幕亮度",
                    value: lightingDraft.stagedBinding(\.brightness),
                    range: 0.25...1,
                    step: 0.05,
                    readout: "\(Int((lighting.brightness * 100).rounded()))%",
                    titleFontSize: 12,
                    readoutAccessibilityIdentifier: DeckAccessibilityID.lightingMade90BrightnessReadout,
                    onCommit: { flushLightingDraft() }
                )
            }
        }
    }

    // MARK: - Per-State Priority & Rules

    private var stateRulesSection: some View {
        StudioSectionCard(
            "状态优先级",
            subtitle: "多个会话同时运行时，灯带显示排在最前的状态。可拖拽或用上下箭头调整顺序。",
            icon: "list.number"
        ) {
            VStack(spacing: 9) {
                ForEach(Array(lighting.priorityOrder.enumerated()), id: \.element) { rank, key in
                    AmbientStateRuleEditorRow(
                        rank: rank + 1,
                        total: lighting.priorityOrder.count,
                        stateKey: key,
                        rule: lighting.rule(for: key),
                        layout: .studio(inactiveLabel: lighting.inactiveLightBarLabel),
                        onMoveUp: { mutateLighting { $0.movePriority(key, by: -1) } },
                        onMoveDown: { mutateLighting { $0.movePriority(key, by: 1) } },
                        onChange: { updated in mutateLighting { $0.setRule(updated, for: key) } },
                        onStageChange: { updated in stageLighting { $0.setRule(updated, for: key) } },
                        onCommitChange: { flushLightingDraft() },
                        onPreview: { triggerPreview(.state(key)) },
                        showDragHandle: true,
                        isDropTargeted: dropTargetStateKey == key && draggingStateKey != key
                    )
                    .ambientPriorityReorderable(
                        key: key,
                        draggingKey: $draggingStateKey,
                        dropTargetKey: $dropTargetStateKey
                    ) { source, target in
                        mutateLighting { $0.movePriority(source, toTarget: target, activeOnly: false) }
                    }
                }
            }
        }
    }

    // MARK: - State Transitions

    private var transitionSection: some View {
        StudioSectionCard(
            "灯效过渡",
            icon: "waveform.path.ecg",
            trailing: {
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        showFineTransition.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(showFineTransition ? "收起微调" : "微调")
                        Image(systemName: showFineTransition ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9.5, weight: .bold))
                    }
                }
                .buttonStyle(DeckSecondaryButtonStyle(compact: true))
            }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                LightingTransitionPresetPicker(
                    selected: LightingTransitionPreset.matching(lighting),
                    style: .studio
                ) { preset in
                    mutateLighting { preset.apply(to: &$0) }
                }

                if showFineTransition {
                    StudioDivider()
                    VStack(alignment: .leading, spacing: 10) {
                        LightingSliderRow(
                            title: "切换时长",
                            value: Binding(
                                get: { lighting.transitionSeconds },
                                set: { value in stageLighting { $0.transitionSeconds = value } }
                            ),
                            range: 0.0...2.0,
                            step: 0.05,
                            readout: String(format: "%.2fs", lighting.transitionSeconds),
                            titleWidth: 96,
                            titleFontSize: 12,
                            readoutWidth: 48,
                            readoutFontSize: 11.5,
                            onCommit: { flushLightingDraft() }
                        )
                        LightingSliderRow(
                            title: "切入闪烁时长",
                            value: Binding(
                                get: { lighting.urgentTransitionSeconds },
                                set: { value in stageLighting { $0.urgentTransitionSeconds = value } }
                            ),
                            range: 0.0...0.5,
                            step: 0.02,
                            readout: String(format: "%.2fs", lighting.urgentTransitionSeconds),
                            titleWidth: 96,
                            titleFontSize: 12,
                            readoutWidth: 48,
                            readoutFontSize: 11.5,
                            onCommit: { flushLightingDraft() }
                        )
                        HStack {
                            Text("缓动曲线")
                                .font(.system(size: 12))
                                .foregroundStyle(DeckPalette.textSecondary)
                                .frame(width: 96, alignment: .leading)
                            Picker("", selection: Binding(
                                get: { lighting.transitionCurve },
                                set: { value in mutateLighting { $0.transitionCurve = value } }
                            )) {
                                ForEach(TransitionCurve.allCases) { curve in
                                    Text(curve.title).tag(curve)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 240)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    // MARK: - Optional MADE90 97-Key Matrix Status Light Mode

    private var keyMatrixSection: some View {
        Made90KeyMatrixSectionCard(
            isEnabled: Binding(
                get: { lighting.keyMatrixEnabled },
                set: { value in mutateLighting { $0.keyMatrixEnabled = value } }
            ),
            backgroundColorHex: lighting.keyMatrixBackgroundColor,
            surface: store.dashboardSurface,
            onSelectPresetHex: { hex in
                mutateLighting { $0.keyMatrixBackgroundColor = hex }
            },
            onPickCustomHex: { hex in
                stageLighting { $0.keyMatrixBackgroundColor = hex }
            }
        )
    }

    private func mutateLighting(_ transform: (inout AmbientLightingConfig) -> Void) {
        lightingDraft.commit(transform)
    }

    private func stageLighting(_ transform: (inout AmbientLightingConfig) -> Void) {
        lightingDraft.stage(transform)
    }

    private func flushLightingDraft() {
        lightingDraft.flush()
    }

    private func triggerPreview(_ request: AmbientPreviewRequest) {
        lightingDraft.flush()
        // A local preview must never enable hardware sync or change the saved light mode.
        if canPreviewOnKeyboard {
            store.previewAmbient(request)
        }
        if !canPreviewOnKeyboard || !store.ambientLive.isMirroringHardware {
            localPreview.trigger(request, config: lighting)
        }
    }
}

struct Made90StudioHeaderStatusBadge: View {
    @ObservedObject var surface: DashboardSurfaceModel
    let conflictingDevices: Bool

    var body: some View {
        let status = surface.snapshot.made90Status(conflictingDevices: conflictingDevices)
        QuietStatusLabel(
            title: status.title,
            dotColor: status.dotColor,
            textColor: DeckPalette.textSecondary
        )
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(DeckPalette.surfaceRecessed, in: Capsule())
        .overlay(Capsule().strokeBorder(DeckPalette.border, lineWidth: 0.75))
    }
}

private struct Made90PreviewBarStage: View {
    @ObservedObject var surface: DashboardSurfaceModel
    @ObservedObject var live: AmbientLiveState
    @ObservedObject var localPreview: LocalAmbientPreviewModel
    let canMirrorHardware: Bool
    let lighting: AmbientLightingConfig
    let localActive: Bool

    private var accessibilityValueText: String {
        let expiredFallback = localPreview.resolvedExpiredFlashState(
            for: surface.snapshot.ambientActivity,
            config: lighting
        )
        return AmbientPreviewHeaderPresentation.previewBarAccessibilityValue(
            ambientEnabled: localActive || localPreview.isPreviewActive,
            snapshot: surface.snapshot,
            lighting: lighting,
            previewState: localPreview.activePreviewState,
            hardwareActiveState: canMirrorHardware ? live.activeState : nil,
            expiredFlashOverrideState: expiredFallback
        )
    }

    var body: some View {
        SurfaceDrivenAmbientLightBar(
            surface: surface,
            live: live,
            canMirrorHardware: canMirrorHardware,
            lightingOverride: lighting,
            localPreview: localPreview,
            height: 36,
            showFallbackLabel: true,
            showBezel: false,
            ambientGlow: true
        )
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel("MADE90 顶部光幕预览")
        .accessibilityValue(accessibilityValueText)
        .accessibilityIdentifier(DeckAccessibilityID.lightingMade90PreviewBar)
    }
}
