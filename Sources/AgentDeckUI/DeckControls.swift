import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import SwiftUI

// MARK: - Shared Studio Container & Panel Chrome

/// Default static subtitle view used by `StudioSectionCard` when given a plain `String?`.
struct StudioSectionCardSubtitleText: View {
    let text: String?

    var body: some View {
        if let text {
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(DeckPalette.textSecondary)
        }
    }
}

/// Full-width modern Studio Card replacing legacy macOS GroupBox containers.
struct StudioSectionCard<Subtitle: View, Trailing: View, Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var icon: String? = nil
    @ViewBuilder var subtitleContent: Subtitle
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    init(
        _ title: String,
        icon: String? = nil,
        @ViewBuilder subtitleContent: () -> Subtitle,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() },
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.icon = icon
        self.subtitleContent = subtitleContent()
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 8) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .frame(width: 20, alignment: .center)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DeckPalette.textPrimary)
                    subtitleContent
                }
                Spacer(minLength: 8)
                trailing
            }

            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(DeckPalette.surface)
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(DeckPalette.surfaceSheen(for: scheme))
            }
        )
        .overlay(SpecularRimBorder(cornerRadius: 14, lineWidth: 0.9, emphasis: 1.0))
        .shadow(color: DeckPalette.contactShadow(for: scheme).opacity(0.55), radius: 1, x: 0, y: 0.5)
        .shadow(color: DeckPalette.cardShadow(for: scheme), radius: scheme == .dark ? 8 : 5, x: 0, y: 2)
    }
}

extension StudioSectionCard where Subtitle == StudioSectionCardSubtitleText {
    init(
        _ title: String,
        subtitle: String? = nil,
        icon: String? = nil,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() },
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            title,
            icon: icon,
            subtitleContent: { StudioSectionCardSubtitleText(text: subtitle) },
            trailing: trailing,
            content: content
        )
    }
}

/// Shared translucent vibrancy panel chrome with rounded clipping and directional rim stroke
/// used across floating utility panels (`MenuBarPopoverView`, `QuickSwitcherView`).
struct FrostedPanelChrome: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var cornerRadius: CGFloat = 16
    var material: NSVisualEffectView.Material = .popover
    var state: NSVisualEffectView.State = .active
    var darkTintOpacity: Double = 0.80
    var lightTintOpacity: Double = 0.80
    var showSheen: Bool = false

    func body(content: Content) -> some View {
        content
            .background(
                ZStack {
                    StudioVisualEffectView(material: material, blendingMode: .behindWindow, state: state)
                    (scheme == .dark
                        ? Color(red: 0.11, green: 0.11, blue: 0.125).opacity(darkTintOpacity)
                        : Color(red: 0.968, green: 0.970, blue: 0.980).opacity(lightTintOpacity))
                    if showSheen {
                        LinearGradient(
                            colors: scheme == .dark
                                ? [Color.white.opacity(0.045), Color.clear, Color.black.opacity(0.10)]
                                : [Color.white.opacity(0.55), Color.clear, Color.black.opacity(0.02)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: scheme == .dark
                                ? [Color.white.opacity(0.22), Color.white.opacity(0.08), Color.white.opacity(0.05)]
                                : [Color.white.opacity(0.90), Color.black.opacity(0.08), Color.black.opacity(0.12)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
    }
}

extension View {
    func frostedPanelChrome(
        cornerRadius: CGFloat = 16,
        material: NSVisualEffectView.Material = .popover,
        state: NSVisualEffectView.State = .active,
        darkTintOpacity: Double = 0.80,
        lightTintOpacity: Double = 0.80,
        showSheen: Bool = false
    ) -> some View {
        modifier(
            FrostedPanelChrome(
                cornerRadius: cornerRadius,
                material: material,
                state: state,
                darkTintOpacity: darkTintOpacity,
                lightTintOpacity: lightTintOpacity,
                showSheen: showSheen
            )
        )
    }
}

// MARK: - Segmented Pill Bar & Selectable Option Cards

enum SegmentedPillBarStyle: Equatable, Sendable {
    /// Deep recessed studio track with subtle inner shadow and directional rim (DeckView tabs, Inspector mode bar).
    case recessed
    /// Neutral recessed pill track on opaque studio chrome (DashboardView harness filter).
    case surface
    /// Frosted translucent track on floating vibrancy panels (MenuBarPopoverView, QuickSwitcherView).
    case translucent
}

/// Shared segmented pill track container harmonizing tab bars, scope toggles, and filter strips.
struct SegmentedPillBar<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    var style: SegmentedPillBarStyle = .surface
    var spacing: CGFloat = 2
    var padding: CGFloat = 2.5
    var cornerRadius: CGFloat = 8.5
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: spacing) {
            content()
        }
        .padding(padding)
        .background(trackBackground)
        .overlay(trackBorder)
    }

    @ViewBuilder
    private var trackBackground: some View {
        switch style {
        case .recessed:
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(DeckPalette.surfaceRecessed)
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.black.opacity(scheme == .dark ? 0.22 : 0.045), Color.clear],
                            startPoint: .top,
                            endPoint: .center
                        )
                    )
            }
        case .surface:
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(DeckPalette.surfaceRecessed)
        case .translucent:
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(scheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.052))
        }
    }

    @ViewBuilder
    private var trackBorder: some View {
        if style == .recessed {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: scheme == .dark
                            ? [Color.black.opacity(0.30), Color.white.opacity(0.10)]
                            : [Color.black.opacity(0.10), Color.white.opacity(0.75)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.9
                )
        }
    }
}

/// Shared selectable tactile option card used for appearance modes, menu bar styles, and lighting presets.
struct SelectableOptionCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    let selected: Bool
    var cornerRadius: CGFloat = 11
    var horizontalPadding: CGFloat = 8.5
    var verticalPadding: CGFloat = 8.5
    var useSurfaceWhenInactive: Bool = false
    var expandHeight: Bool = false
    var showShadow: Bool = true
    var pressScale: CGFloat = 0.98
    let action: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        Button(action: action) {
            content()
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)
                .frame(maxWidth: .infinity, maxHeight: expandHeight ? .infinity : nil, alignment: .topLeading)
                .background(
                    ZStack {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(
                                selected
                                    ? DeckPalette.surfaceElevated
                                    : (useSurfaceWhenInactive ? DeckPalette.surface : DeckPalette.surfaceRecessed.opacity(0.62))
                            )
                        if selected || useSurfaceWhenInactive {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .fill(DeckPalette.surfaceSheen(for: scheme, elevated: selected))
                        }
                    }
                )
                .overlay(
                    Group {
                        if selected {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(DeckPalette.accent, lineWidth: 1.5)
                        } else if useSurfaceWhenInactive || showShadow {
                            SpecularRimBorder(cornerRadius: cornerRadius, lineWidth: 0.85, emphasis: useSurfaceWhenInactive ? 1.0 : 0.9)
                        } else {
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(DeckPalette.border, lineWidth: 0.8)
                        }
                    }
                )
                .shadow(
                    color: showShadow && useSurfaceWhenInactive ? DeckPalette.contactShadow(for: scheme).opacity(0.55) : .clear,
                    radius: 1,
                    x: 0,
                    y: 0.8
                )
                .shadow(
                    color: showShadow
                        ? (selected
                            ? DeckPalette.accent.opacity(scheme == .dark ? 0.22 : 0.14)
                            : (useSurfaceWhenInactive ? DeckPalette.cardShadow(for: scheme) : .clear))
                        : .clear,
                    radius: selected ? 7 : 4,
                    x: 0,
                    y: 2
                )
        }
        .buttonStyle(TactilePadStyle(scale: pressScale))
    }
}

// MARK: - LED Indicators, Badges & Quiet Status Labels

/// Luminous physical-style LED indicator orb with bezel rim & optional GPU pulse halo.
struct StatusLEDOrb: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.deckWindowVisible) private var windowVisible
    let hex: String
    var size: CGFloat = 9
    var active: Bool = true
    var pulse: Bool = false

    private var ledColor: Color { Color(deckHex: hex) }
    private var ledNSColor: NSColor {
        let (r, g, b) = Color.deckRGBComponents(hex)
        return NSColor(srgbRed: r, green: g, blue: b, alpha: scheme == .dark ? 0.35 : 0.28)
    }
    private var isNearWhite: Bool {
        let (r, g, b) = Color.deckRGBComponents(hex)
        return (0.2126 * r + 0.7152 * g + 0.0722 * b) > 0.82
    }

    var body: some View {
        ZStack {
            if active && pulse && windowVisible {
                PulseHaloLayerView(color: ledNSColor, size: size, active: true)
                    .allowsHitTesting(false)
            }

            if active && (!isNearWhite || scheme == .dark) {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                ledColor.opacity(scheme == .dark ? 0.24 : 0.15),
                                ledColor.opacity(0)
                            ],
                            center: .center,
                            startRadius: size * 0.30,
                            endRadius: size * 0.88
                        )
                    )
                    .frame(width: size * 1.65, height: size * 1.65)
            }

            Circle()
                .fill(active ? ledColor : DeckPalette.statusIdleDot)
                .frame(width: size, height: size)
                .overlay(
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [.white.opacity(active ? 0.65 : 0.15), .clear],
                                center: UnitPoint(x: 0.32, y: 0.30),
                                startRadius: 0,
                                endRadius: size * 0.65
                            )
                        )
                )
                .overlay(
                    Circle()
                        .strokeBorder(
                            isNearWhite && scheme == .light
                                ? DeckPalette.statusIdleDot
                                : Color.black.opacity(scheme == .dark ? 0.35 : 0.12),
                            lineWidth: isNearWhite && scheme == .light ? 1.0 : 0.75
                        )
                )
        }
        .frame(width: size * 1.8, height: size * 1.8)
    }
}

/// Miniature sculpted hardware keycap legend pill (e.g. A1, C1, ⌘1, ⌃⌥⌘Q).
struct KeycapBadge: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var highlighted: Bool = false
    var accent: Color = DeckPalette.accentFill
    var darkSurface: Bool = false
    var fontSize: CGFloat = 11

    var body: some View {
        Text(text)
            .font(.system(size: fontSize, weight: .semibold, design: .monospaced))
            .foregroundStyle(foreground)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 3)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(background)
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(highlighted ? 0.18 : (scheme == .dark || darkSurface ? 0.08 : 0.70)),
                                    Color.clear,
                                    Color.black.opacity(highlighted ? 0.12 : (scheme == .dark || darkSurface ? 0.16 : 0.04))
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(borderGradient, lineWidth: 0.85)
            )
            .shadow(
                color: darkSurface ? .black.opacity(0.55) : Color.black.opacity(scheme == .dark ? 0.42 : 0.09),
                radius: 0.5, x: 0, y: 1.2
            )
    }

    private var foreground: Color {
        if highlighted { return .white }
        if darkSurface { return Color.white.opacity(0.90) }
        return DeckPalette.textPrimary
    }

    private var background: Color {
        if highlighted { return accent }
        if darkSurface { return Color(red: 0.19, green: 0.20, blue: 0.22) }
        return scheme == .dark ? Color(red: 0.20, green: 0.205, blue: 0.225) : Color(red: 0.945, green: 0.95, blue: 0.965)
    }

    private var borderGradient: LinearGradient {
        if highlighted {
            return LinearGradient(
                colors: [Color.white.opacity(0.34), Color.white.opacity(0.08)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        if darkSurface || scheme == .dark {
            return LinearGradient(
                colors: [Color.white.opacity(0.20), Color.white.opacity(0.05)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        return LinearGradient(
            colors: [Color.black.opacity(0.08), Color.black.opacity(0.16)],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

/// Shared spatial anchor capsule badge used across Dashboard cards, Inspector, Popover rows, and Quick Switcher.
struct AnchorBadge: View {
    let label: String
    var icon: String? = nil
    var fontSize: CGFloat = 9.5
    var horizontalPadding: CGFloat = 5.5
    var verticalPadding: CGFloat = 1.5

    var body: some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: max(7.5, fontSize - 1.5)))
            }
            Text(label)
                .font(.system(size: fontSize, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(DeckPalette.accent)
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(DeckPalette.accentSoft, in: Capsule())
    }
}

/// Pure macOS Control Center-style quiet status indicator: crisp 6pt dot + restrained label, zero pill noise.
struct QuietStatusLabel: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let dotColor: Color
    var textColor: Color? = nil

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(textColor ?? DeckPalette.textSecondary)
                .lineLimit(1)
        }
    }
}

// MARK: - Buttons & Toggles

/// Tactile pressable button style for cards and deck pads.
struct TactilePadStyle: ButtonStyle {
    var scale: CGFloat = 0.982

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .brightness(configuration.isPressed ? -0.02 : 0)
            .animation(.spring(response: 0.20, dampingFraction: 0.74), value: configuration.isPressed)
    }
}

/// Crisp, top-lit macOS primary action button that stays unmistakable in active & inactive windows.
struct DeckProminentButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    var tint: Color = DeckPalette.accentFill
    var fullWidth: Bool = false
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let radius: CGFloat = compact ? 7.5 : 8.5
        return configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .semibold))
            .foregroundStyle(isEnabled ? Color.white : DeckPalette.textTertiary)
            .padding(.horizontal, compact ? 11.5 : 14)
            .padding(.vertical, compact ? 6 : 8)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(isEnabled ? tint : DeckPalette.surfaceRecessed)
                    if isEnabled {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(configuration.isPressed ? 0.04 : 0.17),
                                        Color.clear,
                                        Color.black.opacity(0.10)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(
                        isEnabled
                            ? LinearGradient(
                                colors: [Color.white.opacity(0.32), Color.white.opacity(0.06)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            : DeckPalette.specularStroke(for: scheme, emphasis: 0.8),
                        lineWidth: 0.85
                    )
            )
            .shadow(
                color: isEnabled ? Color.black.opacity(configuration.isPressed ? 0.08 : 0.18) : .clear,
                radius: configuration.isPressed ? 1 : 2,
                x: 0,
                y: 1
            )
            .shadow(
                color: isEnabled && !configuration.isPressed ? tint.opacity(scheme == .dark ? 0.24 : 0.20) : .clear,
                radius: 6,
                x: 0,
                y: 2.5
            )
            .scaleEffect(configuration.isPressed ? 0.982 : 1.0)
            .animation(.spring(response: 0.18, dampingFraction: 0.78), value: configuration.isPressed)
    }
}

/// Tactile machined secondary button with top specular edge and subtle contact shadow.
struct DeckSecondaryButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    var compact: Bool = false
    var destructive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let radius: CGFloat = compact ? 7.5 : 8.5
        return configuration.label
            .font(.system(size: compact ? 11.5 : 12.5, weight: .medium))
            .foregroundStyle(
                !isEnabled
                    ? DeckPalette.textTertiary
                    : (destructive ? DeckPalette.signalRed : DeckPalette.textPrimary)
            )
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.vertical, compact ? 5.5 : 7)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill((!isEnabled || configuration.isPressed) ? DeckPalette.surfaceRecessed : DeckPalette.surfaceElevated)
                    if isEnabled && !configuration.isPressed {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(DeckPalette.surfaceSheen(for: scheme, elevated: true))
                    }
                }
            )
            .overlay(
                Group {
                    if destructive && isEnabled {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(DeckPalette.signalRed.opacity(0.32), lineWidth: 0.9)
                    } else {
                        SpecularRimBorder(cornerRadius: radius, lineWidth: 0.9, emphasis: isEnabled ? 1.15 : 0.85)
                    }
                }
            )
            .shadow(
                color: isEnabled && !configuration.isPressed ? DeckPalette.contactShadow(for: scheme).opacity(0.65) : .clear,
                radius: 1.2,
                x: 0,
                y: 1
            )
            .scaleEffect(configuration.isPressed ? 0.982 : 1.0)
            .animation(.spring(response: 0.18, dampingFraction: 0.78), value: configuration.isPressed)
    }
}

/// Native AppKit `NSControl` backing `StudioSwitch` / `StudioToggleRow` so macOS VoiceOver,
/// Full Keyboard Navigation, exterior focus rings, and offscreen accessibility contract tests
/// all observe authentic native switch semantics (`AXCheckBox` / `AXSwitch`).
@MainActor
final class StudioSwitchControl: NSControl {
    var isOn: Bool = false {
        didSet {
            guard oldValue != isOn else { return }
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }
    var capsuleSize: CGSize = CGSize(width: 36, height: 20)
    var onToggle: (() -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    private var isTrackingPress = false

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled }

    override var focusRingMaskBounds: NSRect {
        let w = min(bounds.width, capsuleSize.width)
        let h = min(bounds.height, capsuleSize.height)
        return NSRect(
            x: (bounds.width - w) * 0.5,
            y: (bounds.height - h) * 0.5,
            width: w,
            height: h
        )
    }

    override func drawFocusRingMask() {
        let rect = focusRingMaskBounds
        let radius = rect.height * 0.5
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocusChanged?(true)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            onFocusChanged?(false)
        }
        return resigned
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isTrackingPress = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isTrackingPress else { return }
        isTrackingPress = false
        guard isEnabled else { return }
        let location = convert(event.locationInWindow, from: nil)
        if bounds.contains(location) {
            onToggle?()
        }
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled else {
            super.keyDown(with: event)
            return
        }
        if event.characters == " " || event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76 {
            onToggle?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .switch }
    override func accessibilityValue() -> Any? { NSNumber(value: isOn ? 1 : 0) }
    override func isAccessibilityEnabled() -> Bool { isEnabled }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onToggle?()
        return true
    }

    override func accessibilityPerformIncrement() -> Bool {
        guard isEnabled, !isOn else { return false }
        onToggle?()
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        guard isEnabled, isOn else { return false }
        onToggle?()
        return true
    }
}

private struct StudioSwitchAccessibilityBridge: NSViewRepresentable {
    let title: String
    let help: String?
    let isOn: Bool
    let isEnabled: Bool
    let capsuleSize: CGSize
    let onToggle: () -> Void
    let onFocusChanged: (Bool) -> Void

    func makeNSView(context: Context) -> StudioSwitchControl {
        let control = StudioSwitchControl(frame: .zero)
        control.focusRingType = .exterior
        apply(to: control)
        return control
    }

    func updateNSView(_ nsView: StudioSwitchControl, context: Context) {
        apply(to: nsView)
    }

    private func apply(to control: StudioSwitchControl) {
        control.capsuleSize = capsuleSize
        control.isOn = isOn
        control.isEnabled = isEnabled
        control.setAccessibilityTitle(title)
        control.setAccessibilityLabel(title)
        control.setAccessibilityHelp(help)
        control.setAccessibilityEnabled(isEnabled)
        control.toolTip = help
        control.onToggle = onToggle
        control.onFocusChanged = onFocusChanged
    }
}

/// Custom `ToggleStyle` backing `StudioSwitch` and `StudioToggleRow` with authentic native
/// macOS switch semantics, Full Keyboard Access focus rings, and inactive-window legibility.
struct StudioToggleStyle: ToggleStyle {
    let accessibilityTitle: String
    var accessibilityHelp: String? = nil
    var mini: Bool = false
    var tint: Color = DeckPalette.accentFill
    var showsLabel: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        BodyView(
            configuration: configuration,
            accessibilityTitle: accessibilityTitle,
            accessibilityHelp: accessibilityHelp,
            mini: mini,
            tint: tint,
            showsLabel: showsLabel
        )
    }

    private struct BodyView: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.isEnabled) private var isEnabled
        let configuration: Configuration
        let accessibilityTitle: String
        let accessibilityHelp: String?
        let mini: Bool
        let tint: Color
        let showsLabel: Bool
        @State private var isKeyboardFocused = false

        private var width: CGFloat { mini ? 30 : 36 }
        private var height: CGFloat { mini ? 17 : 20 }
        private var knobSize: CGFloat { height - 4 }
        private var hitWidth: CGFloat { max(width, DeckHitTarget.minimumSize) }
        private var hitHeight: CGFloat { max(height, DeckHitTarget.minimumSize) }

        private var offTrackColor: Color {
            if scheme == .dark {
                return Color.white.opacity(contrast == .increased ? 0.30 : 0.18)
            }
            return contrast == .increased
                ? Color(red: 0.52, green: 0.54, blue: 0.60)
                : Color(red: 0.72, green: 0.74, blue: 0.79)
        }

        private func toggleAnimated() {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.80)) {
                configuration.isOn.toggle()
            }
        }

        var body: some View {
            if showsLabel {
                HStack(alignment: .center, spacing: 14) {
                    configuration.label
                        .accessibilityHidden(true)
                    Spacer(minLength: 12)
                    switchPill
                }
            } else {
                switchPill
            }
        }

        private var switchPill: some View {
            ZStack {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule()
                        .fill(configuration.isOn ? tint : offTrackColor)
                        .overlay(
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color.black.opacity(configuration.isOn ? 0.08 : 0.10),
                                            Color.clear,
                                            Color.white.opacity(configuration.isOn ? 0.08 : 0.04)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    configuration.isOn
                                        ? (contrast == .increased ? Color.white.opacity(0.45) : Color.white.opacity(0.20))
                                        : DeckPalette.borderStrong,
                                    lineWidth: contrast == .increased ? 1.1 : 0.8
                                )
                        )

                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Color.white, Color(red: 0.94, green: 0.95, blue: 0.97)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: knobSize, height: knobSize)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5))
                        .shadow(color: Color.black.opacity(0.26), radius: 1.8, x: 0, y: 1)
                        .padding(2)
                }
                .frame(width: width, height: height)
                .overlay(
                    Capsule()
                        .strokeBorder(DeckPalette.accent, lineWidth: isKeyboardFocused ? 2 : 0)
                        .padding(-2.5)
                        .opacity(isKeyboardFocused ? 1 : 0)
                )
                .opacity(isEnabled ? 1 : 0.62)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .frame(width: hitWidth, height: hitHeight)
            .overlay(
                StudioSwitchAccessibilityBridge(
                    title: accessibilityTitle,
                    help: accessibilityHelp,
                    isOn: configuration.isOn,
                    isEnabled: isEnabled,
                    capsuleSize: CGSize(width: width, height: height),
                    onToggle: toggleAnimated,
                    onFocusChanged: { focused in
                        if isKeyboardFocused != focused {
                            isKeyboardFocused = focused
                        }
                    }
                )
            )
        }
    }
}

/// Crisp tactile toggle switch backed by native SwiftUI `Toggle` + AppKit `AXSwitch` semantics.
struct StudioSwitch: View {
    var label: String
    var help: String? = nil
    @Binding var isOn: Bool
    var mini: Bool = false
    var tint: Color = DeckPalette.accentFill

    var body: some View {
        Toggle(label, isOn: $isOn)
            .toggleStyle(
                StudioToggleStyle(
                    accessibilityTitle: label,
                    accessibilityHelp: help,
                    mini: mini,
                    tint: tint,
                    showsLabel: false
                )
            )
    }
}

/// Helper row for settings toggles backed by native SwiftUI `Toggle` + AppKit `AXSwitch` semantics.
struct StudioToggleRow: View {
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool
    var disabled: Bool = false

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2.5) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(disabled ? DeckPalette.textTertiary : DeckPalette.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(disabled ? DeckPalette.textTertiary : DeckPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(
            StudioToggleStyle(
                accessibilityTitle: title,
                accessibilityHelp: subtitle,
                showsLabel: true
            )
        )
        .disabled(disabled)
    }
}

// MARK: - Accessible Micro Icon Button (>= 24×24 pt Hit Target)

/// Native AppKit `NSControl` backing `DeckIconButton` so micro icon triggers guarantee a
/// `>= 24×24 pt` interactive hit area, explicit VoiceOver button semantics, native exterior
/// focus rings, and keyboard Space/Return activation.
@MainActor
final class DeckIconButtonControl: NSControl {
    var focusCornerRadius: CGFloat = 6
    var onAction: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var onFocusChanged: ((Bool) -> Void)?
    var onPressedChanged: ((Bool) -> Void)?

    private var isTrackingPress = false
    private var hoverTrackingArea: NSTrackingArea?

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: focusCornerRadius, yRadius: focusCornerRadius).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isEnabled {
            onHoverChanged?(true)
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocusChanged?(true)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            onFocusChanged?(false)
        }
        return resigned
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isTrackingPress = true
        onPressedChanged?(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTrackingPress else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        onPressedChanged?(inside)
    }

    override func mouseUp(with event: NSEvent) {
        guard isTrackingPress else { return }
        isTrackingPress = false
        onPressedChanged?(false)
        guard isEnabled else { return }
        let location = convert(event.locationInWindow, from: nil)
        if bounds.contains(location) {
            onAction?()
        }
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled else {
            super.keyDown(with: event)
            return
        }
        if event.characters == " " || event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76 {
            onAction?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func isAccessibilityEnabled() -> Bool { isEnabled }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onAction?()
        return true
    }
}

private struct DeckIconButtonBridge: NSViewRepresentable {
    let accessibilityLabel: String
    let help: String
    let isEnabled: Bool
    let focusCornerRadius: CGFloat
    let onAction: () -> Void
    let onHoverChanged: ((Bool) -> Void)?
    let onFocusChanged: (Bool) -> Void
    let onPressedChanged: (Bool) -> Void

    func makeNSView(context: Context) -> DeckIconButtonControl {
        let control = DeckIconButtonControl(frame: .zero)
        control.focusRingType = .exterior
        apply(to: control)
        return control
    }

    func updateNSView(_ nsView: DeckIconButtonControl, context: Context) {
        apply(to: nsView)
    }

    private func apply(to control: DeckIconButtonControl) {
        control.isEnabled = isEnabled
        control.focusCornerRadius = focusCornerRadius
        control.setAccessibilityLabel(accessibilityLabel)
        control.setAccessibilityTitle(accessibilityLabel)
        control.setAccessibilityHelp(help)
        control.setAccessibilityEnabled(isEnabled)
        control.toolTip = help
        control.onAction = onAction
        control.onHoverChanged = onHoverChanged
        control.onFocusChanged = onFocusChanged
        control.onPressedChanged = onPressedChanged
    }
}

/// Shared accessible micro icon button guaranteeing a `>= 24×24 pt` interactive hit target,
/// mandatory Chinese VoiceOver label, hover/press feedback, and Full Keyboard Access focus ring.
struct DeckIconButton<Label: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    let accessibilityLabel: String
    var help: String? = nil
    var minHitSize: CGFloat = DeckHitTarget.minimumSize
    var focusCornerRadius: CGFloat = 6
    var onHoverChanged: ((Bool) -> Void)? = nil
    var onFocusChanged: ((Bool) -> Void)? = nil
    let action: () -> Void
    @ViewBuilder var label: () -> Label

    @State private var isKeyboardFocused = false
    @State private var isPressed = false

    private var enforcedHitSize: CGFloat {
        max(DeckHitTarget.minimumSize, minHitSize)
    }

    var body: some View {
        label()
            .frame(minWidth: enforcedHitSize, minHeight: enforcedHitSize)
            .contentShape(Rectangle())
            .scaleEffect(isPressed ? 0.94 : 1.0)
            .animation(.easeOut(duration: 0.12), value: isPressed)
            .overlay(
                RoundedRectangle(cornerRadius: focusCornerRadius, style: .continuous)
                    .strokeBorder(DeckPalette.accent, lineWidth: isKeyboardFocused ? 1.8 : 0)
                    .padding(-1.5)
                    .opacity(isKeyboardFocused ? 1 : 0)
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay(
                DeckIconButtonBridge(
                    accessibilityLabel: accessibilityLabel,
                    help: help ?? accessibilityLabel,
                    isEnabled: isEnabled,
                    focusCornerRadius: focusCornerRadius,
                    onAction: action,
                    onHoverChanged: onHoverChanged,
                    onFocusChanged: { focused in
                        if isKeyboardFocused != focused {
                            isKeyboardFocused = focused
                        }
                        onFocusChanged?(focused)
                    },
                    onPressedChanged: { pressed in
                        if isPressed != pressed {
                            isPressed = pressed
                        }
                    }
                )
            )
    }
}

// MARK: - Natural Flow-Wrap Layout

/// Reusable horizontal flow-wrap `Layout` so compact pill/chip lists wrap onto subsequent rows
/// instead of harshly clipping text at the trailing edge of narrow windows.
public struct WrappingFlowLayout: Layout, Sendable {
    public var horizontalSpacing: CGFloat
    public var verticalSpacing: CGFloat

    public init(horizontalSpacing: CGFloat = 6, verticalSpacing: CGFloat = 6) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    public struct ArrangedResult: Equatable, Sendable {
        public let totalSize: CGSize
        public let frames: [CGRect]
    }

    public static func arrange(
        itemSizes: [CGSize],
        maxWidth: CGFloat,
        horizontalSpacing: CGFloat = 6,
        verticalSpacing: CGFloat = 6
    ) -> ArrangedResult {
        guard !itemSizes.isEmpty else {
            return ArrangedResult(totalSize: .zero, frames: [])
        }
        let effectiveMaxWidth = (maxWidth.isFinite && maxWidth > 0) ? maxWidth : .greatestFiniteMagnitude
        var frames: [CGRect] = []
        frames.reserveCapacity(itemSizes.count)

        var cursorX: CGFloat = 0
        var cursorY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for rawSize in itemSizes {
            let clampedWidth = min(max(0, rawSize.width), effectiveMaxWidth)
            let itemHeight = max(0, rawSize.height)
            if cursorX > 0 && cursorX + clampedWidth > effectiveMaxWidth {
                maxRowWidth = max(maxRowWidth, cursorX - horizontalSpacing)
                cursorX = 0
                cursorY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            frames.append(CGRect(x: cursorX, y: cursorY, width: clampedWidth, height: itemHeight))
            cursorX += clampedWidth + horizontalSpacing
            rowHeight = max(rowHeight, itemHeight)
        }

        if cursorX > 0 {
            maxRowWidth = max(maxRowWidth, cursorX - horizontalSpacing)
        }
        let totalHeight = cursorY + rowHeight
        let finalWidth = (maxWidth.isFinite && maxWidth > 0) ? maxWidth : maxRowWidth
        return ArrangedResult(
            totalSize: CGSize(width: finalWidth, height: totalHeight),
            frames: frames
        )
    }

    public func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        let childProposal = ProposedViewSize(width: proposal.width, height: nil)
        let sizes = subviews.map { subview in
            let ideal = subview.sizeThatFits(.unspecified)
            if maxWidth.isFinite && ideal.width > maxWidth {
                return subview.sizeThatFits(childProposal)
            }
            return ideal
        }
        return Self.arrange(
            itemSizes: sizes,
            maxWidth: maxWidth,
            horizontalSpacing: horizontalSpacing,
            verticalSpacing: verticalSpacing
        ).totalSize
    }

    public func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let maxWidth = bounds.width > 0 ? bounds.width : (proposal.width ?? .greatestFiniteMagnitude)
        let childProposal = ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil)
        let sizes = subviews.map { subview in
            let ideal = subview.sizeThatFits(.unspecified)
            if maxWidth.isFinite && ideal.width > maxWidth {
                return subview.sizeThatFits(childProposal)
            }
            return ideal
        }
        let arranged = Self.arrange(
            itemSizes: sizes,
            maxWidth: maxWidth,
            horizontalSpacing: horizontalSpacing,
            verticalSpacing: verticalSpacing
        )
        for (subview, frame) in zip(subviews, arranged.frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: frame.height)
            )
        }
    }
}
