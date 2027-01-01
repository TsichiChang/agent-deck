@testable import AgentDeckDomain
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import XCTest

final class AccessibilityPaletteUnitTests: XCTestCase {
    private static let allSurfaces: [(name: String, token: DeckAdaptiveColor)] = [
        ("canvas", DeckPalette.canvasToken),
        ("surface", DeckPalette.surfaceToken),
        ("surfaceElevated", DeckPalette.surfaceElevatedToken),
        ("surfaceRecessed", DeckPalette.surfaceRecessedToken),
        ("inputWell", DeckPalette.inputWellToken),
        ("inspector", DeckPalette.inspectorToken)
    ]

    private static let textAndSignalTokens: [(name: String, token: DeckAdaptiveColor)] = [
        ("textPrimary", DeckPalette.textPrimaryToken),
        ("textSecondary", DeckPalette.textSecondaryToken),
        ("textTertiary", DeckPalette.textTertiaryToken),
        ("accent", DeckPalette.accentToken),
        ("signalRed", DeckPalette.signalRedToken),
        ("signalAmber", DeckPalette.signalAmberToken),
        ("signalBlue", DeckPalette.signalBlueToken),
        ("signalGreen", DeckPalette.signalGreenToken)
    ]

    func testLightAndDarkTextAndSignalTokensMeetWCAG21AAAcrossAllSurfaces() {
        for mode in DeckPaletteAppearance.allCases {
            for surface in Self.allSurfaces {
                let surfaceColor = surface.token.resolvedNSColor(for: mode)
                for entry in Self.textAndSignalTokens {
                    let ratio = WCAGContrast.ratio(
                        entry.token.resolvedNSColor(for: mode),
                        on: surfaceColor
                    )
                    XCTAssertGreaterThanOrEqual(
                        ratio,
                        4.5,
                        "\(mode.rawValue): \(entry.name) on \(surface.name) contrast \(String(format: "%.2f", ratio)):1 must be >= 4.5:1"
                    )
                }

                let accentSoftRatio = WCAGContrast.ratio(
                    DeckPalette.accentToken.resolvedNSColor(for: mode),
                    onTranslucentOverlay: DeckPalette.accentSoftToken.resolvedNSColor(for: mode),
                    over: surfaceColor
                )
                XCTAssertGreaterThanOrEqual(
                    accentSoftRatio,
                    4.5,
                    "\(mode.rawValue): accent on accentSoft over \(surface.name) contrast \(String(format: "%.2f", accentSoftRatio)):1 must be >= 4.5:1"
                )
            }

            for (fillName, fillToken) in [
                ("accentFill", DeckPalette.accentFillToken),
                ("signalRedFill", DeckPalette.signalRedFillToken)
            ] {
                let buttonRatio = WCAGContrast.ratio(
                    NSColor.white,
                    on: fillToken.resolvedNSColor(for: mode)
                )
                XCTAssertGreaterThanOrEqual(
                    buttonRatio,
                    4.5,
                    "\(mode.rawValue): white label on \(fillName) contrast \(String(format: "%.2f", buttonRatio)):1 must be >= 4.5:1"
                )
            }
        }

        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            for surface in Self.allSurfaces {
                for entry in Self.textAndSignalTokens {
                    let ratio = WCAGContrast.ratio(entry.token.nsColor, on: surface.token.nsColor, appearance: appearance)
                    XCTAssertGreaterThanOrEqual(
                        ratio,
                        4.5,
                        "Dynamic \(appearance.rawValue): \(entry.name) on \(surface.name) contrast \(String(format: "%.2f", ratio)):1 must be >= 4.5:1"
                    )
                }
            }
            for (fillName, fillToken) in [
                ("accentFill", DeckPalette.accentFillToken),
                ("signalRedFill", DeckPalette.signalRedFillToken)
            ] {
                let fillRatio = WCAGContrast.ratio(NSColor.white, on: fillToken.nsColor, appearance: appearance)
                XCTAssertGreaterThanOrEqual(
                    fillRatio,
                    4.5,
                    "Dynamic \(appearance.rawValue): white label on \(fillName) contrast \(String(format: "%.2f", fillRatio)):1 must be >= 4.5:1"
                )
            }
        }
    }

    func testIvoryAndInkControlsContrastInBothAppearances() {
        let ivory = NSColor(DeckPalette.ivory)
        let ink = NSColor(DeckPalette.ink)
        XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(ivory, on: ink), 4.5)
        XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(NSColor(DeckPalette.azure), on: ink), 3)
        XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(NSColor(DeckPalette.cobalt), on: ivory), 3)
    }

    func testNonTextIdleAndStatusIndicatorsMeetWCAG3To1AcrossLightAndDarkSurfaces() {
        for mode in DeckPaletteAppearance.allCases {
            for surface in Self.allSurfaces {
                let surfaceColor = surface.token.resolvedNSColor(for: mode)
                let idleDotRatio = WCAGContrast.ratio(
                    DeckPalette.statusIdleDotToken.resolvedNSColor(for: mode),
                    on: surfaceColor
                )
                XCTAssertGreaterThanOrEqual(
                    idleDotRatio,
                    3.0,
                    "\(mode.rawValue): statusIdleDot on \(surface.name) contrast \(String(format: "%.2f", idleDotRatio)):1 must be >= 3.0:1"
                )

                for nearWhiteHex in [DeckState.idle.hex, "F5F8FF"] {
                    let resolvedDot = DeckPalette.resolvedStatusDotToken(hex: nearWhiteHex, state: .idle)
                        .resolvedNSColor(for: mode)
                    let ratio = WCAGContrast.ratio(resolvedDot, on: surfaceColor)
                    XCTAssertGreaterThanOrEqual(
                        ratio,
                        3.0,
                        "\(mode.rawValue): resolved idle dot (#\(nearWhiteHex)) on \(surface.name) contrast \(String(format: "%.2f", ratio)):1 must be >= 3.0:1"
                    )
                }
            }
        }
    }

    func testIncreaseContrastStrengthensTextBordersAndSignalsWhilePreservingHierarchy() {
        if let aqua = NSAppearance(named: .aqua) {
            XCTAssertEqual(DeckPalette.resolveAppearance(aqua, systemIncreaseContrast: false), .light)
            XCTAssertEqual(DeckPalette.resolveAppearance(aqua, systemIncreaseContrast: true), .highContrastLight)
        }
        if let darkAqua = NSAppearance(named: .darkAqua) {
            XCTAssertEqual(DeckPalette.resolveAppearance(darkAqua, systemIncreaseContrast: false), .dark)
            XCTAssertEqual(DeckPalette.resolveAppearance(darkAqua, systemIncreaseContrast: true), .highContrastDark)
        }

        let pairs: [(standard: DeckPaletteAppearance, highContrast: DeckPaletteAppearance)] = [
            (.light, .highContrastLight),
            (.dark, .highContrastDark)
        ]

        for pair in pairs {
            for surface in Self.allSurfaces {
                let stdBG = surface.token.resolvedNSColor(for: pair.standard)
                let hcBG = surface.token.resolvedNSColor(for: pair.highContrast)

                let checkedTokens: [(String, DeckAdaptiveColor)] = Self.textAndSignalTokens + [
                    ("statusIdleDot", DeckPalette.statusIdleDotToken),
                    ("border", DeckPalette.borderToken),
                    ("borderStrong", DeckPalette.borderStrongToken)
                ]

                for (name, token) in checkedTokens {
                    let standardRatio = WCAGContrast.ratio(token.resolvedNSColor(for: pair.standard), on: stdBG)
                    let highRatio = WCAGContrast.ratio(token.resolvedNSColor(for: pair.highContrast), on: hcBG)
                    XCTAssertGreaterThan(
                        highRatio,
                        standardRatio,
                        "\(name) on \(surface.name): Increase Contrast (\(String(format: "%.2f", highRatio)):1) must exceed standard (\(String(format: "%.2f", standardRatio)):1)"
                    )
                }

                for mode in [pair.standard, pair.highContrast] {
                    let bg = surface.token.resolvedNSColor(for: mode)
                    let primary = WCAGContrast.ratio(DeckPalette.textPrimaryToken.resolvedNSColor(for: mode), on: bg)
                    let secondary = WCAGContrast.ratio(DeckPalette.textSecondaryToken.resolvedNSColor(for: mode), on: bg)
                    let tertiary = WCAGContrast.ratio(DeckPalette.textTertiaryToken.resolvedNSColor(for: mode), on: bg)
                    XCTAssertGreaterThan(primary, secondary)
                    XCTAssertGreaterThan(secondary, tertiary)

                    let subtleBorder = WCAGContrast.ratio(DeckPalette.borderToken.resolvedNSColor(for: mode), on: bg)
                    let strongBorder = WCAGContrast.ratio(DeckPalette.borderStrongToken.resolvedNSColor(for: mode), on: bg)
                    XCTAssertGreaterThan(strongBorder, subtleBorder)
                }
            }

            for (fillName, fillToken) in [
                ("accentFill", DeckPalette.accentFillToken),
                ("signalRedFill", DeckPalette.signalRedFillToken)
            ] {
                let standardRatio = WCAGContrast.ratio(NSColor.white, on: fillToken.resolvedNSColor(for: pair.standard))
                let highRatio = WCAGContrast.ratio(NSColor.white, on: fillToken.resolvedNSColor(for: pair.highContrast))
                XCTAssertGreaterThan(
                    highRatio,
                    standardRatio,
                    "white on \(fillName): Increase Contrast (\(String(format: "%.2f", highRatio)):1) must exceed standard (\(String(format: "%.2f", standardRatio)):1)"
                )
            }
        }
    }

    func testCriticalMetadataFontFloorIsAtLeast11pt() {
        XCTAssertGreaterThanOrEqual(DeckTypography.minimumMetadataSize, 11)
        XCTAssertGreaterThanOrEqual(DeckHitTarget.minimumSize, 24)
    }
}
