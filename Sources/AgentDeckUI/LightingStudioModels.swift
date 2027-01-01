import AgentDeckDomain
import AgentDeckRuntime
import Foundation

// MARK: - Mac Top Light Display Row Status Truth

/// Single source of truth for per-display status badges in the Mac Top Light display list.
/// A screen trial can temporarily light the selected screens with the master switch off.
public enum ScreenLightDisplayRowStatus: Equatable, Sendable {
    case disabled
    case standby
    case active
    case systemHidden
    case fullScreenHidden
    case unavailable
    case unselected

    public var badgeTitle: String {
        switch self {
        case .disabled: "未开启"
        case .standby: "待机"
        case .active: "展示中"
        case .systemHidden: "系统已隐藏"
        case .fullScreenHidden: "全屏已隐藏"
        case .unavailable: "画面暂不可用"
        case .unselected: "未选中"
        }
    }

    public var isActiveGreen: Bool {
        self == .active
    }

    static func resolve(
        isLightEnabled: Bool,
        target: ScreenLightLayout.Target?,
        reduceTransparency: Bool,
        playback: ScreenInventoryMonitor.Playback
    ) -> Self {
        guard isLightEnabled || playback.source == .trial else { return .disabled }
        guard let target else { return .unselected }
        if reduceTransparency { return .systemHidden }
        if target.hiddenInFullScreen { return .fullScreenHidden }
        guard let frame = target.frame else { return .unavailable }
        if playback.source == .idle { return .standby }
        return playback.visibleFrames.contains(frame) ? .active : .unavailable
    }
}

// MARK: - Menu Bar Popover Lighting Tile Truth & Split Dual-Surface Actions

/// Single source of truth for the Menu Bar Popover bottom "灯效" control tile.
/// Saved preferences can remain enabled while the OS hides the strip or the keyboard is offline.
public struct PopoverLightingTilePresentation: Equatable, Sendable {
    public let isMacLightActive: Bool
    public let isMade90Active: Bool
    public let isActive: Bool
    public let subtitle: String
    public let macPresetTitle: String
    public let made90PresetTitle: String

    public static func presetTitle(for lighting: AmbientLightingConfig, isMenuBar: Bool) -> String {
        if isMenuBar {
            if lighting.matchesMenuBarPreset(.standard) { return "默认" }
            if lighting.matchesMenuBarPreset(.menuBarSoft) { return "柔和护眼" }
            if lighting.matchesMenuBarPreset(.minimal) { return "极简纯色" }
            return "自定义"
        } else {
            if lighting.matchesPreset(.standard) { return "默认" }
            if lighting.matchesPreset(.focus) { return "静谧专注" }
            if lighting.matchesPreset(.minimal) { return "极简纯色" }
            return "自定义"
        }
    }

    public init(preferences: DeckPreferences, reduceTransparency: Bool = false, made90Available: Bool = true) {
        let macActive = preferences.menuBarLightEnabled && !reduceTransparency
        let made90Active = made90Available && preferences.nativeAmbient && preferences.ambientEnabled
        let anyActive = macActive || made90Active
        let macPreset = Self.presetTitle(for: preferences.menuBarLighting, isMenuBar: true)
        let made90Preset = Self.presetTitle(for: preferences.lighting, isMenuBar: false)

        self.isMacLightActive = macActive
        self.isMade90Active = made90Active
        self.isActive = anyActive
        self.macPresetTitle = macPreset
        self.made90PresetTitle = made90Preset

        switch (macActive, made90Active) {
        case (false, false):
            self.subtitle = preferences.menuBarLightEnabled && reduceTransparency ? "系统已隐藏" : "未开启"
        case (true, false):
            self.subtitle = macPreset
        case (false, true):
            self.subtitle = made90Preset
        case (true, true):
            self.subtitle = macPreset == made90Preset ? macPreset : "双灯带"
        }
    }
}

/// Pure, testable action router for the Menu Bar Popover split lighting menu.
public enum PopoverLightingMenuActions {
    @MainActor
    public static func toggleMacTopLight(in store: DeckStore) {
        _ = store.edit(.menuBarLightEnabled(!store.preferences.menuBarLightEnabled))
    }

    @MainActor
    public static func applyMacTopLightPreset(_ preset: AmbientLightingConfig, in store: DeckStore) {
        _ = store.edit(.applyMenuBarLightingPreset(preset))
        if !store.preferences.menuBarLightEnabled {
            _ = store.edit(.menuBarLightEnabled(true))
        }
    }

    @MainActor
    public static func toggleMade90AmbientSync(in store: DeckStore) {
        if store.preferences.nativeAmbient && store.preferences.ambientEnabled {
            _ = store.edit(.nativeAmbient(false))
        } else {
            if !store.preferences.ambientEnabled {
                _ = store.edit(.ambientEnabled(true))
            }
            if !store.preferences.nativeAmbient {
                _ = store.edit(.nativeAmbient(true))
            }
        }
    }

    @MainActor
    public static func applyMade90Preset(_ preset: AmbientLightingConfig, in store: DeckStore) {
        _ = store.edit(.applyLightingPreset(preset))
        if store.made90Detected && !store.preferences.nativeAmbient {
            _ = store.edit(.nativeAmbient(true))
        }
    }
}

// MARK: - Simulated Lightbar Visibility Gating

/// Visibility contract ensuring unexplained simulated MADE90 keyboard lightbar strips are never
/// rendered in the Dashboard card stage or Menu Bar Popover top when hardware lighting is off.
public enum SimulatedLightBarVisibility {
    public static func shouldShowInDashboard(snapshot: DeckSurfaceSnapshot) -> Bool {
        snapshot.nativeAmbientEnabled && snapshot.ambientEnabled
    }

    public static func shouldShowInPopover(snapshot: DeckSurfaceSnapshot) -> Bool {
        snapshot.nativeAmbientEnabled && snapshot.ambientEnabled && !snapshot.sessions.isEmpty
    }

    public static func dashboardCaption(snapshot: DeckSurfaceSnapshot) -> String {
        guard let macroState = snapshot.macroState else {
            return "MADE90 灯带"
        }
        if snapshot.macroColorHex != nil {
            return "MADE90 灯带 · \(macroState.shortTitle)"
        }
        return "MADE90 灯带 · \(snapshot.lighting.inactiveLightBarLabel)"
    }
}

// MARK: - Light-Mode Breath Floor & Preview Header Color Synchronization

/// Visual breath trough safeguard for software/GPU optical lightbar previews in light mode.
/// Keeps warm waiting-input amber luminous and crisp at the breathing trough without altering
/// `AmbientStateRule` or MADE90 `0xFF60` HID wire frames.
public enum OpticalLightBarBreathFloor {
    public static let lightModeGeneralMinimumRatio: Double = 0.36
    public static let lightModeAmberMinimumRatio: Double = 0.58

    public static func isWarmAmber(hex: String) -> Bool {
        guard let (r, g, b) = DeckColorHex.rgbBytes(hex) else { return false }
        let rf = Double(r) / 255.0
        let gf = Double(g) / 255.0
        let bf = Double(b) / 255.0
        return rf >= 0.72 && gf >= 0.40 && gf <= 0.88 && bf <= 0.35
    }

    public static func resolvedBounds(
        state: AmbientStateKey,
        rule: AmbientStateRule,
        masterBrightness: Double,
        isLightAppearance: Bool
    ) -> (low: Float, high: Float) {
        let gain = min(1.0, max(0.0, masterBrightness))
        let high = min(1.0, max(0.0, rule.maxBrightness * gain))
        var low = min(high, max(0.0, rule.minBrightness * gain))

        if isLightAppearance {
            let isAmber = (state == .waitingInput) || isWarmAmber(hex: rule.color)
            let ratio = isAmber ? lightModeAmberMinimumRatio : lightModeGeneralMinimumRatio
            let lifted = min(high * 0.86, max(low, high * ratio))
            low = lifted
        }
        return (Float(low), Float(high))
    }

    public static func lightModeAmberUnderlayRGB(
        state: AmbientStateKey,
        rule: AmbientStateRule,
        masterBrightness: Double,
        isLightAppearance: Bool
    ) -> (r: Double, g: Double, b: Double)? {
        guard isLightAppearance else { return nil }
        guard state == .waitingInput || isWarmAmber(hex: rule.color) else { return nil }
        let gain = min(1.0, max(0.0, masterBrightness))
        let scale = min(1.0, max(0.35, rule.maxBrightness * gain))
        return (0.62 * scale, 0.44 * scale, 0.08 * scale)
    }
}

/// Synchronized presentation for `AmbientLivePreviewHeader` so the top-left status orb ALWAYS
/// matches the single highest-priority macro/preview state color rendered on the 201-LED strip.
public struct AmbientPreviewHeaderPresentation: Equatable, Sendable {
    public static let inactiveOrbHex = "9BA2AD"

    public let activeState: AmbientStateKey?
    public let orbHex: String
    public let orbActive: Bool
    public let orbPulse: Bool
    public let statusBadgeText: String

    public static func resolve(
        ambientEnabled: Bool,
        mirrorsKeyboard: Bool,
        hardwareLabel: String,
        snapshot: DeckSurfaceSnapshot,
        lighting: AmbientLightingConfig,
        previewState: AmbientStateKey? = nil,
        hardwareActiveState: AmbientStateKey? = nil,
        expiredFlashOverrideState: AmbientStateKey? = nil
    ) -> AmbientPreviewHeaderPresentation {
        let normalized = lighting.normalized()
        guard ambientEnabled else {
            return AmbientPreviewHeaderPresentation(
                activeState: nil,
                orbHex: Self.inactiveOrbHex,
                orbActive: false,
                orbPulse: false,
                statusBadgeText: "已关闭"
            )
        }

        let resolvedState: AmbientStateKey?
        if mirrorsKeyboard {
            resolvedState = hardwareActiveState
                ?? expiredFlashOverrideState
                ?? snapshot.ambientActivity.highestPriority(in: normalized)
        } else {
            resolvedState = previewState
                ?? hardwareActiveState
                ?? expiredFlashOverrideState
                ?? snapshot.ambientActivity.highestPriority(in: normalized)
        }

        let resolvedHex: String? = resolvedState.flatMap { state in
            let rule = normalized.rule(for: state)
            guard rule.enabled, rule.style != .releaseNative else { return nil }
            return rule.color
        }

        let badge: String
        if mirrorsKeyboard {
            badge = hardwareLabel
        } else if let previewState {
            badge = "预览 · \(previewState.shortTitle)"
        } else if let resolvedState {
            let rule = normalized.rule(for: resolvedState)
            if rule.enabled, rule.style != .releaseNative {
                badge = "本地预览 · \(resolvedState.shortTitle)"
            } else {
                badge = "本地预览 · \(normalized.inactiveLightBarLabel)"
            }
        } else {
            badge = "本地预览"
        }

        return AmbientPreviewHeaderPresentation(
            activeState: resolvedState,
            orbHex: resolvedHex ?? Self.inactiveOrbHex,
            orbActive: resolvedHex != nil,
            orbPulse: mirrorsKeyboard && resolvedHex != nil,
            statusBadgeText: badge
        )
    }

    public static func previewBarAccessibilityValue(
        ambientEnabled: Bool,
        snapshot: DeckSurfaceSnapshot,
        lighting: AmbientLightingConfig,
        previewState: AmbientStateKey? = nil,
        hardwareActiveState: AmbientStateKey? = nil,
        expiredFlashOverrideState: AmbientStateKey? = nil
    ) -> String {
        let normalized = lighting.normalized()
        let brightnessPercent = Int((normalized.brightness * 100).rounded())
        guard ambientEnabled else {
            return "已关闭"
        }

        let resolvedState = previewState
            ?? hardwareActiveState
            ?? expiredFlashOverrideState
            ?? snapshot.ambientActivity.highestPriority(in: normalized)

        guard let state = resolvedState else {
            return "待机 · \(brightnessPercent)%"
        }

        let rule = normalized.rule(for: state)
        let prefix = previewState != nil ? "预览 · " : ""
        if !rule.enabled || rule.style == .releaseNative {
            return "\(prefix)\(state.shortTitle) · \(normalized.inactiveLightBarLabel) · \(brightnessPercent)%"
        }
        return "\(prefix)\(state.shortTitle) · \(rule.style.title) · #\(rule.color) · \(brightnessPercent)%"
    }
}
