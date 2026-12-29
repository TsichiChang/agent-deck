import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import SwiftUI

// MARK: - Appearance Mode

enum DeckAppearance: String, CaseIterable, Identifiable, Sendable {
    static let storageKey = "agentdeck.appearance"

    case system
    case light
    case dark

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var icon: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max.fill"
        case .dark: "moon.stars.fill"
        }
    }

    var next: DeckAppearance {
        switch self {
        case .system: .dark
        case .dark: .light
        case .light: .system
        }
    }
}

// MARK: - Readable Typography & Hit-Target Floors

enum DeckTypography {
    /// Minimum readable point size for critical metadata, timestamps, paths, alerts, and warnings.
    static let minimumMetadataSize: CGFloat = 11
    /// Minimum point size for compact micro badges and keycaps.
    static let minimumBadgeSize: CGFloat = 9.5
}

enum DeckHitTarget {
    /// Minimum interactive click/touch hit-target dimension for micro icon triggers (24×24 pt).
    static let minimumSize: CGFloat = 24
}

// MARK: - Color Hex Conversion

extension Color {
    init(deckHex: String) {
        let (r, g, b) = Self.deckRGBComponents(deckHex)
        self.init(red: r, green: g, blue: b)
    }

    var deckHex: String {
        guard let rgb = NSColor(self).usingColorSpace(.sRGB) ?? NSColor(self).usingColorSpace(.deviceRGB) else { return "51565F" }
        return String(
            format: "%02X%02X%02X",
            Int((rgb.redComponent * 255).rounded()),
            Int((rgb.greenComponent * 255).rounded()),
            Int((rgb.blueComponent * 255).rounded())
        )
    }

    static func deckRGBComponents(_ hex: String) -> (Double, Double, Double) {
        let value = DeckColorHex.rgbValue(hex) ?? 0x51565F
        return (
            Double((value >> 16) & 255) / 255.0,
            Double((value >> 8) & 255) / 255.0,
            Double(value & 255) / 255.0
        )
    }
}

// MARK: - Adaptive WCAG 2.1 AA Palette (Light / Dark / Increase Contrast)

enum DeckPaletteAppearance: String, CaseIterable, Equatable, Sendable {
    case light
    case dark
    case highContrastLight
    case highContrastDark

    var isDark: Bool {
        self == .dark || self == .highContrastDark
    }

    var isHighContrast: Bool {
        self == .highContrastLight || self == .highContrastDark
    }
}

/// Four-mode adaptive color token resolving deterministically across standard and
/// macOS "Increase Contrast" light/dark appearances.
struct DeckAdaptiveColor: @unchecked Sendable {
    let light: NSColor
    let dark: NSColor
    let highContrastLight: NSColor
    let highContrastDark: NSColor
    let nsColor: NSColor
    let color: Color

    init(
        light: NSColor,
        dark: NSColor,
        highContrastLight: NSColor? = nil,
        highContrastDark: NSColor? = nil
    ) {
        let hcLight = highContrastLight ?? light
        let hcDark = highContrastDark ?? dark
        self.light = light
        self.dark = dark
        self.highContrastLight = hcLight
        self.highContrastDark = hcDark
        let dynamic = NSColor(name: nil) { appearance in
            switch DeckPalette.resolveAppearance(
                appearance,
                systemIncreaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            ) {
            case .light: return light
            case .dark: return dark
            case .highContrastLight: return hcLight
            case .highContrastDark: return hcDark
            }
        }
        self.nsColor = dynamic
        self.color = Color(nsColor: dynamic)
    }

    func resolvedNSColor(for mode: DeckPaletteAppearance) -> NSColor {
        switch mode {
        case .light: light
        case .dark: dark
        case .highContrastLight: highContrastLight
        case .highContrastDark: highContrastDark
        }
    }
}

enum DeckPalette {
    /// Resolves an `NSAppearance` plus macOS's `accessibilityDisplayShouldIncreaseContrast`
    /// preference into one of the four deterministic palette modes.
    static func resolveAppearance(
        _ appearance: NSAppearance,
        systemIncreaseContrast: Bool
    ) -> DeckPaletteAppearance {
        let matched = appearance.bestMatch(from: [
            .accessibilityHighContrastDarkAqua,
            .accessibilityHighContrastAqua,
            .accessibilityHighContrastVibrantDark,
            .accessibilityHighContrastVibrantLight,
            .darkAqua,
            .vibrantDark,
            .aqua,
            .vibrantLight
        ])
        switch matched {
        case .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark:
            return .highContrastDark
        case .accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight:
            return .highContrastLight
        case .darkAqua, .vibrantDark:
            return systemIncreaseContrast ? .highContrastDark : .dark
        default:
            return systemIncreaseContrast ? .highContrastLight : .light
        }
    }

    static func dynamic(
        light: NSColor,
        dark: NSColor,
        highContrastLight: NSColor? = nil,
        highContrastDark: NSColor? = nil
    ) -> Color {
        DeckAdaptiveColor(
            light: light,
            dark: dark,
            highContrastLight: highContrastLight,
            highContrastDark: highContrastDark
        ).color
    }

    static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> NSColor {
        NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
    }

    // MARK: Surfaces (Adaptive Tokens + SwiftUI Color)

    /// Window canvas background (authentic macOS neutral graphite / system light)
    static let canvasToken = DeckAdaptiveColor(
        light: rgba(245, 245, 247),
        dark: rgba(24, 24, 26)
    )
    static let canvasNSColor = canvasToken.nsColor
    static let canvas = canvasToken.color

    /// Elevated primary card surface
    static let surfaceToken = DeckAdaptiveColor(
        light: rgba(255, 255, 255),
        dark: rgba(34, 34, 37)
    )
    static let surfaceNSColor = surfaceToken.nsColor
    static let surface = surfaceToken.color

    /// Slightly lifted surface (selected controls, hover cards, active pills)
    static let surfaceElevatedToken = DeckAdaptiveColor(
        light: rgba(255, 255, 255),
        dark: rgba(45, 45, 49)
    )
    static let surfaceElevatedNSColor = surfaceElevatedToken.nsColor
    static let surfaceElevated = surfaceElevatedToken.color

    /// Recessed container / tray surface
    static let surfaceRecessedToken = DeckAdaptiveColor(
        light: rgba(236, 236, 240),
        dark: rgba(28, 28, 31)
    )
    static let surfaceRecessedNSColor = surfaceRecessedToken.nsColor
    static let surfaceRecessed = surfaceRecessedToken.color

    /// Input / editor well surface
    static let inputWellToken = DeckAdaptiveColor(
        light: rgba(248, 248, 250),
        dark: rgba(21, 21, 24)
    )
    static let inputWellNSColor = inputWellToken.nsColor
    static let inputWell = inputWellToken.color

    /// Right inspector panel surface
    static let inspectorToken = DeckAdaptiveColor(
        light: rgba(248, 248, 250),
        dark: rgba(28, 28, 31)
    )
    static let inspectorNSColor = inspectorToken.nsColor
    static let inspector = inspectorToken.color

    /// Top bar / bottom bar chrome
    static let chromeToken = DeckAdaptiveColor(
        light: rgba(247, 247, 249, 0.94),
        dark: rgba(30, 30, 33, 0.94)
    )
    static let chromeNSColor = chromeToken.nsColor
    static let chrome = chromeToken.color

    // MARK: Borders & Specular Highlights

    /// Hairline border (strengthens under macOS Increase Contrast)
    static let borderToken = DeckAdaptiveColor(
        light: rgba(0, 0, 0, 0.10),
        dark: rgba(255, 255, 255, 0.10),
        highContrastLight: rgba(0, 0, 0, 0.28),
        highContrastDark: rgba(255, 255, 255, 0.30)
    )
    static let borderNSColor = borderToken.nsColor
    static let border = borderToken.color

    /// Stronger interactive border (strengthens under macOS Increase Contrast)
    static let borderStrongToken = DeckAdaptiveColor(
        light: rgba(0, 0, 0, 0.18),
        dark: rgba(255, 255, 255, 0.18),
        highContrastLight: rgba(0, 0, 0, 0.45),
        highContrastDark: rgba(255, 255, 255, 0.48)
    )
    static let borderStrongNSColor = borderStrongToken.nsColor
    static let borderStrong = borderStrongToken.color

    /// Top specular highlight
    static let specular = dynamic(
        light: rgba(255, 255, 255, 0.90),
        dark: rgba(255, 255, 255, 0.08),
        highContrastLight: rgba(255, 255, 255, 1.0),
        highContrastDark: rgba(255, 255, 255, 0.18)
    )

    // MARK: Typography Inks (All >= 4.5:1 WCAG 2.1 AA across canvas/surface/elevated/recessed)

    /// Primary ink
    static let textPrimaryToken = DeckAdaptiveColor(
        light: rgba(24, 24, 27),
        dark: rgba(244, 244, 247),
        highContrastLight: rgba(8, 8, 10),
        highContrastDark: rgba(255, 255, 255)
    )
    static let textPrimaryNSColor = textPrimaryToken.nsColor
    static let textPrimary = textPrimaryToken.color

    /// Secondary ink
    static let textSecondaryToken = DeckAdaptiveColor(
        light: rgba(72, 72, 80),
        dark: rgba(184, 184, 194),
        highContrastLight: rgba(44, 44, 52),
        highContrastDark: rgba(220, 220, 230)
    )
    static let textSecondaryNSColor = textSecondaryToken.nsColor
    static let textSecondary = textSecondaryToken.color

    /// Tertiary / muted metadata ink (calibrated to clear >= 4.5:1 on all surfaces while preserving 3-tier hierarchy)
    static let textTertiaryToken = DeckAdaptiveColor(
        light: rgba(98, 98, 108),
        dark: rgba(152, 152, 164),
        highContrastLight: rgba(68, 68, 78),
        highContrastDark: rgba(186, 186, 198)
    )
    static let textTertiaryNSColor = textTertiaryToken.nsColor
    static let textTertiary = textTertiaryToken.color

    // MARK: Accent & Semantic Signals

    /// Foreground accent blue for links, active icons, badges, and focus rings (>= 4.5:1 on all surfaces & accentSoft)
    static let accentToken = DeckAdaptiveColor(
        light: rgba(0, 90, 204),
        dark: rgba(102, 176, 255),
        highContrastLight: rgba(0, 68, 170),
        highContrastDark: rgba(132, 196, 255)
    )
    static let accentNSColor = accentToken.nsColor
    static let accent = accentToken.color

    /// Filled accent surface for prominent buttons, active keycaps, and switches (white text >= 4.5:1)
    static let accentFillToken = DeckAdaptiveColor(
        light: rgba(0, 90, 204),
        dark: rgba(10, 108, 228),
        highContrastLight: rgba(0, 68, 170),
        highContrastDark: rgba(0, 94, 212)
    )
    static let accentFillNSColor = accentFillToken.nsColor
    static let accentFill = accentFillToken.color

    static let accentSoftToken = DeckAdaptiveColor(
        light: rgba(0, 90, 204, 0.09),
        dark: rgba(102, 176, 255, 0.13),
        highContrastLight: rgba(0, 68, 170, 0.12),
        highContrastDark: rgba(132, 196, 255, 0.17)
    )
    static let accentSoftNSColor = accentSoftToken.nsColor
    static let accentSoft = accentSoftToken.color

    /// Restrained Apple-calibrated semantic signals (all >= 4.5:1 text contrast on light & dark surfaces)
    static let signalRedToken = DeckAdaptiveColor(
        light: rgba(192, 32, 28),
        dark: rgba(255, 108, 100),
        highContrastLight: rgba(158, 16, 16),
        highContrastDark: rgba(255, 138, 132)
    )
    static let signalRedNSColor = signalRedToken.nsColor
    static let signalRed = signalRedToken.color

    /// Filled destructive red surface for prominent removal buttons (white text >= 4.5:1 across all appearances)
    static let signalRedFillToken = DeckAdaptiveColor(
        light: rgba(192, 32, 28),
        dark: rgba(198, 40, 36),
        highContrastLight: rgba(158, 16, 16),
        highContrastDark: rgba(174, 24, 22)
    )
    static let signalRedFillNSColor = signalRedFillToken.nsColor
    static let signalRedFill = signalRedFillToken.color

    static let signalAmberToken = DeckAdaptiveColor(
        light: rgba(146, 82, 0),
        dark: rgba(245, 174, 48),
        highContrastLight: rgba(118, 62, 0),
        highContrastDark: rgba(255, 196, 88)
    )
    static let signalAmberNSColor = signalAmberToken.nsColor
    static let signalAmber = signalAmberToken.color

    static let signalBlueToken = DeckAdaptiveColor(
        light: rgba(0, 94, 214),
        dark: rgba(84, 164, 255),
        highContrastLight: rgba(0, 70, 174),
        highContrastDark: rgba(120, 188, 255)
    )
    static let signalBlueNSColor = signalBlueToken.nsColor
    static let signalBlue = signalBlueToken.color

    static let signalGreenToken = DeckAdaptiveColor(
        light: rgba(18, 114, 52),
        dark: rgba(62, 206, 114),
        highContrastLight: rgba(10, 90, 38),
        highContrastDark: rgba(98, 228, 146)
    )
    static let signalGreenNSColor = signalGreenToken.nsColor
    static let signalGreen = signalGreenToken.color

    /// Non-text idle / inactive status dot calibrated for >= 3.0:1 visibility on both light & dark surfaces.
    static let statusIdleDotToken = DeckAdaptiveColor(
        light: rgba(112, 112, 122),
        dark: rgba(142, 142, 154),
        highContrastLight: rgba(76, 76, 86),
        highContrastDark: rgba(176, 176, 188)
    )
    static let statusIdleDotNSColor = statusIdleDotToken.nsColor
    static let statusIdleDot = statusIdleDotToken.color

    /// Resolves a projected status hex color into a contrast-safe adaptive status dot token so
    /// idle/near-white LED colors (`E0E3E8`, `F5F8FF`) remain >= 3.0:1 legible on light surfaces.
    static func resolvedStatusDotToken(hex: String, state: DeckState?) -> DeckAdaptiveColor {
        if state == .idle || state == .stale {
            return statusIdleDotToken
        }
        let (r, g, b) = Color.deckRGBComponents(hex)
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let rawColor = NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        if luminance > 0.72 {
            return DeckAdaptiveColor(
                light: rgba(112, 112, 122),
                dark: rawColor,
                highContrastLight: rgba(76, 76, 86),
                highContrastDark: rawColor
            )
        }
        return DeckAdaptiveColor(light: rawColor, dark: rawColor)
    }

    static func resolvedStatusDotNSColor(hex: String, state: DeckState?) -> NSColor {
        resolvedStatusDotToken(hex: hex, state: state).nsColor
    }

    static func resolvedStatusDot(hex: String, state: DeckState?) -> Color {
        resolvedStatusDotToken(hex: hex, state: state).color
    }

    /// Hardware anodized dark bezel (stays dark in both themes so LED optics pop)
    static let hardwareStage = Color(red: 0.085, green: 0.088, blue: 0.098)
    static let hardwareBezel = Color(red: 0.115, green: 0.120, blue: 0.132)
    static let hardwareKeyBase = Color(red: 0.135, green: 0.140, blue: 0.154)
    static let hardwareKeyDish = Color(red: 0.165, green: 0.172, blue: 0.188)

    static func cardShadow(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.32) : Color.black.opacity(0.055)
    }

    static func contactShadow(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.42) : Color.black.opacity(0.07)
    }

    /// Overhead-lit directional rim stroke (Linear / Things 3 / Apple Control Center craft).
    static func specularStroke(
        for scheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard,
        emphasis: Double = 1.0
    ) -> LinearGradient {
        let boost = contrast == .increased ? 2.4 : 1.0
        if scheme == .dark {
            return LinearGradient(
                colors: [
                    Color.white.opacity(min(0.55, 0.14 * emphasis * boost)),
                    Color.white.opacity(min(0.40, 0.065 * emphasis * boost)),
                    Color.white.opacity(min(0.32, 0.045 * emphasis * boost))
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            return LinearGradient(
                colors: [
                    Color.black.opacity(min(0.42, 0.065 * emphasis * boost)),
                    Color.black.opacity(min(0.46, 0.085 * emphasis * boost)),
                    Color.black.opacity(min(0.52, 0.115 * emphasis * boost))
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    /// Subtle overhead surface luminance wash giving elevated cards physical mass.
    static func surfaceSheen(for scheme: ColorScheme, elevated: Bool = false) -> LinearGradient {
        if scheme == .dark {
            return LinearGradient(
                colors: [
                    Color.white.opacity(elevated ? 0.055 : 0.032),
                    Color.clear,
                    Color.black.opacity(elevated ? 0.06 : 0.04)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            return LinearGradient(
                colors: [
                    Color.white.opacity(elevated ? 0.70 : 0.45),
                    Color.clear,
                    Color.black.opacity(elevated ? 0.018 : 0.012)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}

// MARK: - Surface & Emblem Primitives

/// Directional overhead-lit specular border overlay for cards, panels, and tactile controls.
struct SpecularRimBorder: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    var cornerRadius: CGFloat = 14
    var lineWidth: CGFloat = 1
    var emphasis: Double = 1.0

    var body: some View {
        ZStack {
            if scheme == .light && contrast == .standard {
                // Crisp subtle white inner top rim on light cards (Things 3 / Apple craft)
                RoundedRectangle(cornerRadius: max(0, cornerRadius - 0.5), style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.85), Color.clear],
                            startPoint: .top,
                            endPoint: .center
                        ),
                        lineWidth: 0.8
                    )
                    .padding(0.5)
            }
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    DeckPalette.specularStroke(for: scheme, contrast: contrast, emphasis: emphasis),
                    lineWidth: contrast == .increased ? max(1.1, lineWidth) : lineWidth
                )
        }
        .allowsHitTesting(false)
    }
}

/// Shared precision-machined AgentDeck brand emblem squircle.
struct BrandEmblem: View {
    @Environment(\.colorScheme) private var scheme
    var size: CGFloat = 26

    private var radius: CGFloat { (size * 0.29).rounded() }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: scheme == .dark
                            ? [Color(red: 0.22, green: 0.225, blue: 0.245), Color(red: 0.145, green: 0.15, blue: 0.165)]
                            : [Color.white, Color(red: 0.92, green: 0.93, blue: 0.95)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            Image(systemName: "command")
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(DeckPalette.textPrimary)
        }
        .frame(width: size, height: size)
        .overlay(SpecularRimBorder(cornerRadius: radius, lineWidth: 0.85, emphasis: 1.25))
        .shadow(color: DeckPalette.contactShadow(for: scheme), radius: 1.5, x: 0, y: 1)
    }
}

/// Clean divider tuned for studio surfaces.
struct StudioDivider: View {
    var body: some View {
        Rectangle()
            .fill(DeckPalette.border)
            .frame(height: 1)
    }
}
