import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import SwiftUI
import XCTest

/// Accessibility, WCAG 2.1 AA contrast, native `Toggle` semantics, and micro-button hit-target
/// contract suite for Ticket #15.
final class AccessibilityContrastBaselineTests: XCTestCase {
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

    // MARK: - Slice 1: WCAG 2.1 AA Dual-Appearance & High-Contrast Palette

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

                // Accent badges (`accent` text on `accentSoft` tinted surface) must also clear 4.5:1.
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

            // Prominent filled white-foreground controls (`accentFill`, `signalRedFill`) must clear 4.5:1 across all modes.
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

        // Also exercise live AppKit dynamic `NSColor` resolution under `.aqua` and `.darkAqua`.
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

    func testSelectedTabContrastInBothAppearances() {
        let ivory = NSColor(DeckPalette.ivory)
        let ink = NSColor(DeckPalette.ink)
        XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(ivory, on: ink), 4.5)
        XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(NSColor(DeckPalette.azure), on: ink), 3)
        XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(NSColor(DeckPalette.cobalt), on: ivory), 3)
    }

    @MainActor
    func testMenuBarPreviewKeepsFaceVisibleWhenAppearanceChangesWithStatusDot() throws {
        let host = OffscreenViewHost(
            rootView: MenuBarMarkPreview(tone: .running, style: .statusDot, height: 18)
                .background(DeckPalette.canvas),
            size: NSSize(width: 21, height: 18),
            appearance: .aqua
        )
        defer { host.teardown() }
        for mode in [DeckPaletteAppearance.light, .dark] {
            host.setAppearance(mode.isDark ? .darkAqua : .aqua)
            let pixels = try XCTUnwrap(NSBitmapImageRep(data: host.renderSnapshotData()))
            let background = DeckPalette.canvasToken.resolvedNSColor(for: mode)
            var visible = 0
            // Inspect the lower half, excluding the colored dot and the tilted cards.
            for y in (pixels.pixelsHigh / 2)..<pixels.pixelsHigh {
                for x in 0..<pixels.pixelsWide {
                    let pixel = try XCTUnwrap(pixels.colorAt(x: x, y: y))
                    if WCAGContrast.ratio(pixel, on: background) >= 3 { visible += 1 }
                }
            }
            XCTAssertGreaterThan(visible, pixels.pixelsWide * pixels.pixelsHigh / 12, mode.rawValue)
        }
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

                // Resolved near-white idle hex (e.g. `DeckState.idle.hex` = "E0E3E8" / ambient "F5F8FF")
                // must also clear 3.0:1 in light mode instead of vanishing against white/recessed surfaces.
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
        // Verify appearance + macOS Increase Contrast system flag resolver routes all 4 combinations accurately.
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

                // Every text & signal token + idle dot + border strengthens under Increase Contrast.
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

                // 3-tier typography hierarchy (primary > secondary > tertiary) and border hierarchy
                // (borderStrong > border) stay intact in both standard and high contrast.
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

            // Filled white-foreground button tints (`accentFill`, `signalRedFill`) also strengthen under Increase Contrast.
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

    // MARK: - Slice 2: Readable Minimum Font Floor & Multi-Appearance Card/Row Rendering

    func testCriticalMetadataFontFloorIsAtLeast11pt() {
        XCTAssertGreaterThanOrEqual(DeckTypography.minimumMetadataSize, 11)
        XCTAssertGreaterThanOrEqual(DeckHitTarget.minimumSize, 24)
    }

    @MainActor
    func testSessionMetadataAndAlertViewsRenderCleanlyInLightAndDarkAppearances() {
        let project = DeckProject(path: "/Users/dev/agent-deck")
        let waitingSession = DeckSession(
            sessionId: "claude:a11y-wait",
            harness: .claude,
            state: .waitingInput,
            reason: "permission_approval",
            title: "审查对比度色板与无障碍语义",
            cwd: project.path,
            workspaceRoot: project.path,
            project: project,
            model: "claude-opus-4",
            updatedAt: "2026-12-21T07:00:00.000Z",
            pendingBlockers: [
                MonitorPendingBlocker(blockerId: "blk-1", kind: "permission", summary: "等待确认执行 Bash 工具", toolName: "Bash")
            ],
            host: .t3(T3ThreadIdentity(threadId: "t3-a11y-1", projectId: "proj-1", workspaceRoot: project.path))
        )
        let item = DeckSurfaceSessionItem(
            session: waitingSession,
            harness: .claude,
            harnessLabel: "Claude",
            workspaceName: project.name,
            workspacePath: project.path,
            state: .waitingInput,
            stateColorHex: DeckState.waitingInput.hex,
            blockingSummary: "等待确认执行 Bash 工具",
            attentionRank: 1,
            anchorLabels: ["A1"],
            isFavorite: true
        )

        let cardHost = OffscreenViewHost(
            rootView: SessionDeckCard(
                item: item,
                selected: true,
                onSelect: {},
                onOpenHost: {}
            )
            .padding(12)
            .frame(width: 280),
            size: NSSize(width: 300, height: 180),
            appearance: .aqua
        )
        defer { cardHost.teardown() }
        let lightPNG = cardHost.renderSnapshotData()
        XCTAssertFalse(lightPNG.isEmpty)

        cardHost.setAppearance(.darkAqua)
        let darkPNG = cardHost.renderSnapshotData()
        XCTAssertFalse(darkPNG.isEmpty)
        XCTAssertNotEqual(lightPNG, darkPNG, "Switching appearance between aqua and darkAqua must visibly update rendered palette pixels")
    }

    // MARK: - Slice 3: Native Toggle Accessibility Semantics & Keyboard Focus Ring

    @MainActor
    func testStudioToggleRowExposesNativeSwitchAccessibilityContractAndFocusRing() throws {
        @MainActor final class ToggleStateBox: ObservableObject {
            @Published var enabled = false
        }
        struct HarnessView: View {
            @ObservedObject var box: ToggleStateBox
            var body: some View {
                VStack(spacing: 12) {
                    StudioToggleRow(
                        title: "启用 Mac 顶部灯带",
                        subtitle: "在屏幕顶部展示当前最高优会话状态。",
                        isOn: $box.enabled
                    )
                    StudioToggleRow(
                        title: "禁用态开关行",
                        subtitle: "需要先开启上游总开关。",
                        isOn: .constant(true),
                        disabled: true
                    )
                }
                .padding(16)
                .frame(width: 420)
            }
        }

        let box = ToggleStateBox()
        let host = OffscreenViewHost(
            rootView: HarnessView(box: box),
            size: NSSize(width: 440, height: 180),
            appearance: .aqua
        )
        defer { host.teardown() }

        let activeControl = try XCTUnwrap(
            host.findControl(exactLabel: "启用 Mac 顶部灯带", role: .checkBox, subrole: .switch),
            "StudioToggleRow must expose an AppKit switch element with role .checkBox and subrole .switch"
        )
        XCTAssertEqual(activeControl.accessibilityTitle(), "启用 Mac 顶部灯带")
        XCTAssertEqual(activeControl.accessibilityLabel(), "启用 Mac 顶部灯带")
        XCTAssertEqual(activeControl.accessibilityHelp(), "在屏幕顶部展示当前最高优会话状态。")
        XCTAssertEqual((activeControl.accessibilityValue() as? NSNumber)?.intValue, 0)
        XCTAssertTrue(activeControl.isAccessibilityEnabled())
        XCTAssertTrue(activeControl.canBecomeKeyView, "Active StudioToggleRow switch must participate in Full Keyboard Navigation")
        XCTAssertFalse(activeControl.focusRingMaskBounds.isEmpty, "Switch must expose a non-empty focus ring mask")
        XCTAssertGreaterThanOrEqual(activeControl.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(activeControl.bounds.height, DeckHitTarget.minimumSize)

        // Focus & toggle via native NSAccessibility action
        XCTAssertTrue(host.makeFirstResponder(activeControl))
        XCTAssertTrue(host.firstResponder === activeControl)
        XCTAssertTrue(activeControl.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertTrue(box.enabled)
        XCTAssertEqual((activeControl.accessibilityValue() as? NSNumber)?.intValue, 1)

        // Decrement turns switch off cleanly
        XCTAssertTrue(activeControl.accessibilityPerformDecrement())
        host.pumpLayout()
        XCTAssertFalse(box.enabled)
        XCTAssertEqual((activeControl.accessibilityValue() as? NSNumber)?.intValue, 0)

        // Disabled toggle row cannot become key view and rejects press without mutating state
        let disabledControl = try XCTUnwrap(
            host.findControl(exactLabel: "禁用态开关行", role: .checkBox, subrole: .switch)
        )
        XCTAssertFalse(disabledControl.isAccessibilityEnabled())
        XCTAssertFalse(disabledControl.canBecomeKeyView)
        XCTAssertFalse(disabledControl.accessibilityPerformPress())
        XCTAssertEqual((disabledControl.accessibilityValue() as? NSNumber)?.intValue, 1)
    }

    @MainActor
    func testStandaloneMiniStudioSwitchExposesAccessibleLabelAndMinimumHitHeight() throws {
        @MainActor final class SwitchBox: ObservableObject {
            @Published var isOn = true
        }
        struct MiniHarness: View {
            @ObservedObject var box: SwitchBox
            var body: some View {
                StudioSwitch(
                    label: "启用「等待输入」灯效",
                    help: "开启或关闭此状态灯效",
                    isOn: $box.isOn,
                    mini: true
                )
                .padding(12)
            }
        }

        let box = SwitchBox()
        let host = OffscreenViewHost(
            rootView: MiniHarness(box: box),
            size: NSSize(width: 120, height: 80),
            appearance: .darkAqua
        )
        defer { host.teardown() }

        let control = try XCTUnwrap(
            host.findControl(exactLabel: "启用「等待输入」灯效", role: .checkBox, subrole: .switch)
        )
        XCTAssertEqual((control.accessibilityValue() as? NSNumber)?.intValue, 1)
        XCTAssertGreaterThanOrEqual(control.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(control.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(control.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertFalse(box.isOn)
        XCTAssertEqual((control.accessibilityValue() as? NSNumber)?.intValue, 0)
    }

    // MARK: - Slice 4: Micro Icon Button Hit Targets (>= 24x24 pt) & Chinese Accessibility Labels

    @MainActor
    func testAmbientStateRuleEditorRowMicroButtonsMeet24x24HitTargetAndLabels() throws {
        var movedUpCount = 0
        var movedDownCount = 0
        var updatedRule = AmbientStateRule(
            enabled: true,
            color: "FF453A",
            style: .flash,
            periodSeconds: 0.8,
            minBrightness: 0.16,
            maxBrightness: 1.0,
            flashCount: 3,
            flashOnSeconds: 0.18,
            flashGapSeconds: 0.18
        )

        @MainActor final class RuleBox: ObservableObject {
            @Published var rule: AmbientStateRule
            init(_ rule: AmbientStateRule) { self.rule = rule }
        }
        struct RowHarness: View {
            @ObservedObject var box: RuleBox
            let onMoveUp: () -> Void
            let onMoveDown: () -> Void
            let onUpdate: (AmbientStateRule) -> Void
            var body: some View {
                AmbientStateRuleEditorRow(
                    rank: 2,
                    total: 5,
                    stateKey: .waitingInput,
                    rule: box.rule,
                    layout: .studio(inactiveLabel: "恢复原厂"),
                    onMoveUp: onMoveUp,
                    onMoveDown: onMoveDown,
                    onChange: {
                        box.rule = $0
                        onUpdate($0)
                    },
                    onStageChange: { box.rule = $0 },
                    onCommitChange: {},
                    onPreview: {}
                )
                .padding(12)
                .frame(width: 780)
            }
        }

        let box = RuleBox(updatedRule)
        let host = OffscreenViewHost(
            rootView: RowHarness(
                box: box,
                onMoveUp: { movedUpCount += 1 },
                onMoveDown: { movedDownCount += 1 },
                onUpdate: { updatedRule = $0 }
            ),
            size: NSSize(width: 820, height: 120),
            appearance: .aqua
        )
        defer { host.teardown() }

        // Mini switch inside row exposes native switch semantics
        let enableSwitch = try XCTUnwrap(
            host.findControl(exactLabel: "启用「等待输入或审批」灯效", role: .checkBox, subrole: .switch)
        )
        XCTAssertEqual((enableSwitch.accessibilityValue() as? NSNumber)?.intValue, 1)
        XCTAssertGreaterThanOrEqual(enableSwitch.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(enableSwitch.bounds.height, DeckHitTarget.minimumSize)

        // Priority up/down arrows + flash minus/plus + expand fine-controls button
        let expectedButtons = [
            "上移「等待输入或审批」优先级",
            "下移「等待输入或审批」优先级",
            "减少「等待输入或审批」闪烁次数",
            "增加「等待输入或审批」闪烁次数",
            "展开「等待输入或审批」精细参数"
        ]
        for label in expectedButtons {
            let button = try XCTUnwrap(
                host.findControl(exactLabel: label, role: .button),
                "Missing accessible micro button '\(label)' in AmbientStateRuleEditorRow"
            )
            XCTAssertGreaterThanOrEqual(button.bounds.width, DeckHitTarget.minimumSize, "\(label) width must be >= 24pt")
            XCTAssertGreaterThanOrEqual(button.bounds.height, DeckHitTarget.minimumSize, "\(label) height must be >= 24pt")
            XCTAssertTrue(button.canBecomeKeyView, "\(label) must be keyboard focusable")
        }

        XCTAssertTrue(try XCTUnwrap(host.findControl(exactLabel: "上移「等待输入或审批」优先级", role: .button)).accessibilityPerformPress())
        XCTAssertTrue(try XCTUnwrap(host.findControl(exactLabel: "下移「等待输入或审批」优先级", role: .button)).accessibilityPerformPress())
        XCTAssertTrue(try XCTUnwrap(host.findControl(exactLabel: "增加「等待输入或审批」闪烁次数", role: .button)).accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(movedUpCount, 1)
        XCTAssertEqual(movedDownCount, 1)
        XCTAssertEqual(updatedRule.flashCount, 4)

        XCTAssertTrue(try XCTUnwrap(host.findControl(exactLabel: "减少「等待输入或审批」闪烁次数", role: .button)).accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(updatedRule.flashCount, 3)
    }

    @MainActor
    func testShortcutRecorderClearAndCardAndPopoverMicroButtonsMeet24x24HitTargets() throws {
        var prefs = DeckPreferences(projects: [])
        prefs.globalHotkeys = true
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let hotkeyCenter = HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend())
        let shortcut = HotkeyShortcut(keyCode: 105, modifiers: []) // F13
        let bindOutcome = hotkeyCenter.bind(shortcut, to: .attentionQueue)
        XCTAssertEqual(bindOutcome, .bound(shortcut))

        let recorderHost = OffscreenViewHost(
            rootView: ShortcutRecorderButton(
                target: .attentionQueue,
                hotkeyCenter: hotkeyCenter
            )
            .padding(12),
            size: NSSize(width: 240, height: 80),
            appearance: .aqua
        )
        defer { recorderHost.teardown() }

        let clearLabel = "解除「\(hotkeyCenter.title(for: .attentionQueue))」快捷键"
        let clearBtn = try XCTUnwrap(
            recorderHost.findControl(exactLabel: clearLabel, role: .button),
            "ShortcutRecorderButton clear control must expose '\(clearLabel)'"
        )
        XCTAssertGreaterThanOrEqual(clearBtn.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(clearBtn.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(clearBtn.accessibilityPerformPress())
        recorderHost.pumpLayout()
        XCTAssertNil(hotkeyCenter.currentShortcut(for: .attentionQueue))

        // SessionDeckCard open-in-host button + PopoverSessionRow quick-command trigger
        let project = DeckProject(path: "/Users/dev/agent-deck")
        let session = DeckSession(
            sessionId: "claude:hit-1",
            harness: .claude,
            state: .working,
            reason: "running",
            title: "验证热区与标签",
            cwd: project.path,
            workspaceRoot: project.path,
            project: project,
            updatedAt: "2026-12-21T07:00:00.000Z",
            host: .t3(T3ThreadIdentity(threadId: "t3-hit-1", projectId: "proj-1", workspaceRoot: project.path))
        )
        let item = DeckSurfaceSessionItem(
            session: session,
            harness: .claude,
            harnessLabel: "Claude",
            workspaceName: project.name,
            workspacePath: project.path,
            state: .working,
            stateColorHex: DeckState.working.hex,
            blockingSummary: nil,
            attentionRank: nil,
            anchorLabels: [],
            isFavorite: false
        )

        var cardSelected = 0
        var cardOpened = 0
        let cardHost = OffscreenViewHost(
            rootView: SessionDeckCard(
                item: item,
                selected: true,
                onSelect: { cardSelected += 1 },
                onOpenHost: { cardOpened += 1 }
            )
            .padding(12)
            .frame(width: 280),
            size: NSSize(width: 300, height: 180),
            appearance: .aqua
        )
        defer { cardHost.teardown() }

        let openBtn = try XCTUnwrap(
            cardHost.findControl(exactLabel: "在 T3 中打开「验证热区与标签」", role: .button)
        )
        XCTAssertGreaterThanOrEqual(openBtn.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(openBtn.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(openBtn.accessibilityPerformPress())
        XCTAssertEqual(cardOpened, 1)
        XCTAssertEqual(cardSelected, 0)

        var toggledQuickCmd = 0
        let rowHost = OffscreenViewHost(
            rootView: PopoverSessionRow(
                item: item,
                emphasized: true,
                focused: true,
                drawerOpen: false,
                canSendCommand: true,
                onOpenSession: {},
                onToggleQuickCommands: { toggledQuickCmd += 1 },
                onInspect: {},
                onToggleFavorite: {}
            )
            .padding(12)
            .frame(width: 360),
            size: NSSize(width: 380, height: 100),
            appearance: .darkAqua
        )
        defer { rowHost.teardown() }

        let quickCmdBtn = try XCTUnwrap(
            rowHost.findControl(exactLabel: "向「验证热区与标签」发送快捷命令", role: .button)
        )
        XCTAssertGreaterThanOrEqual(quickCmdBtn.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(quickCmdBtn.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(quickCmdBtn.accessibilityPerformPress())
        XCTAssertEqual(toggledQuickCmd, 1)
    }

    @MainActor
    func testToastSearchAndQuickSwitcherCloseButtonsMeet24x24HitTargets() throws {
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let ui = DeckViewState()
        let visibility = DeckWindowVisibility(isVisible: true)
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .denied, notifications: .notDetermined),
            signingStatus: .adHoc,
            probes: DeckPermissionProbes(
                checkAccessibility: { false },
                hasBundleIdentifier: { false },
                checkNotifications: { $0(.unavailable) }
            )
        )

        // DeckView toast close button
        let deckHost = OffscreenViewHost(
            rootView: DeckView(
                store: store,
                ui: ui,
                visibility: visibility,
                permissions: permissions
            ),
            size: NSSize(width: 960, height: 680)
        )
        defer { deckHost.teardown() }
        store.message = "已复制诊断信息"
        deckHost.pumpLayout()

        let toastCloseBtn = try XCTUnwrap(
            deckHost.findControl(exactLabel: "关闭提示", role: .button),
            "DeckToastOverlay close button must expose 24x24 accessible button"
        )
        XCTAssertGreaterThanOrEqual(toastCloseBtn.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(toastCloseBtn.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(toastCloseBtn.accessibilityPerformPress())
        deckHost.pumpLayout()
        XCTAssertNil(store.message)

        // QuickSwitcherView search clear button
        let switcherModel = QuickSwitcherModel(store: store)
        switcherModel.query = "Claude"
        let switcherHost = OffscreenViewHost(
            rootView: QuickSwitcherView(
                model: switcherModel,
                visibility: visibility,
                onActivateItem: { _ in },
                onClose: {}
            ),
            size: NSSize(width: 620, height: 460)
        )
        defer { switcherHost.teardown() }
        let clearSearchBtn = try XCTUnwrap(
            switcherHost.findControl(exactLabel: "清空搜索内容", role: .button),
            "QuickSwitcher search clear button must expose 24x24 accessible button"
        )
        XCTAssertGreaterThanOrEqual(clearSearchBtn.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(clearSearchBtn.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(clearSearchBtn.accessibilityPerformPress())
        switcherHost.pumpLayout()
        XCTAssertEqual(switcherModel.query, "")

        // SettingsWindowView search clear & inline notice dismiss buttons
        let navigation = SettingsNavigationState()
        navigation.searchQuery = "灯带"
        navigation.showNotice("已保存设置")
        let hotkeyCenter = HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend())
        let loginManager = LaunchAtLoginManager()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("a11y-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let runtime = AgentMonitorRuntime(
            configuration: .init(
                runtimeSync: .init(destinationDirectory: tempDir.appendingPathComponent("runtime", isDirectory: true)),
                homeDir: tempDir.path,
                probeLoginShellPath: false
            )
        )
        let onboarding = HarnessOnboardingController(
            service: runtime.makeSetupService(options: .init(isolateEnvironment: true, pathEnvOverride: ""))
        )
        let updater = AppUpdater.live(onTerminateForInstall: {})

        let settingsHost = OffscreenViewHost(
            rootView: SettingsWindowView(
                store: store,
                permissions: permissions,
                hotkeyCenter: hotkeyCenter,
                navigation: navigation,
                loginManager: loginManager,
                harnessOnboarding: onboarding,
                updater: updater,
                visibility: visibility,
                openLighting: { _ in }
            ),
            size: NSSize(width: 840, height: 660)
        )
        defer { settingsHost.teardown() }

        let settingsClearBtn = try XCTUnwrap(
            settingsHost.findControl(exactLabel: "清空设置搜索", role: .button)
        )
        XCTAssertGreaterThanOrEqual(settingsClearBtn.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(settingsClearBtn.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(settingsClearBtn.accessibilityPerformPress())
        settingsHost.pumpLayout()
        XCTAssertEqual(navigation.searchQuery, "")

        let noticeCloseBtn = try XCTUnwrap(
            settingsHost.findControl(exactLabel: "关闭通知", role: .button)
        )
        XCTAssertGreaterThanOrEqual(noticeCloseBtn.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(noticeCloseBtn.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(noticeCloseBtn.accessibilityPerformPress())
        settingsHost.pumpLayout()
        XCTAssertNil(navigation.inlineNotice)
    }

    @MainActor
    func testPopoverUpdateDismissAndQuickCommandSendMeet24x24HitTargets() async throws {
        final class FakeUpdateTransport: AppUpdateTransport, @unchecked Sendable {
            let releaseJSON: Data
            init(releaseJSON: Data) { self.releaseJSON = releaseJSON }
            func fetch(url: URL, accept: String?, ifNoneMatch: String?) async throws -> AppUpdateHTTPResponse {
                AppUpdateHTTPResponse(statusCode: 200, data: releaseJSON)
            }
            func download(url: URL, to destinationURL: URL, onProgress: @escaping @Sendable (Double?) -> Void) async throws -> Int {
                404
            }
        }
        final class FakeUpdateInstaller: AppUpdateInstaller, @unchecked Sendable {
            func stagingDirectory() throws -> URL { FileManager.default.temporaryDirectory }
            func extractAndValidate(archiveURL: URL, stagingRootURL: URL, expectedVersion: AppVersion, expectedBundleID: String) async throws -> StagedAppUpdate {
                StagedAppUpdate(stagingRootURL: stagingRootURL, appBundleURL: stagingRootURL, version: expectedVersion, buildNumber: "1")
            }
            func scheduleReplacementAndRelaunch(stagedAppURL: URL, targetAppURL: URL, stagingRootURL: URL, currentPID: Int32) throws {}
        }

        let releaseJSON = Data("""
        {
          "tag_name": "v9.9.9",
          "name": "AgentDeck v9.9.9",
          "body": "Test update",
          "html_url": "https://github.com/TsichiChang/agent-deck/releases/tag/v9.9.9",
          "published_at": "2026-12-25T08:00:00Z",
          "draft": false,
          "prerelease": false,
          "assets": []
        }
        """.utf8)
        let suiteName = "org.agentdeck.tests.a11y.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let updater = AppUpdater(
            currentVersion: AppVersion(major: 0, minor: 4, patch: 0),
            transport: FakeUpdateTransport(releaseJSON: releaseJSON),
            installer: FakeUpdateInstaller(),
            defaults: defaults,
            onTerminateForInstall: {}
        )
        await updater.checkForUpdates(manual: true)
        XCTAssertTrue(updater.hasUnignoredUpdate)

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let interaction = PopoverInteractionModel()
        store.registerSurface(interaction)
        let visibility = DeckWindowVisibility(isVisible: true)
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            signingStatus: .adHoc,
            probes: DeckPermissionProbes(
                checkAccessibility: { true },
                hasBundleIdentifier: { true },
                checkNotifications: { $0(.granted) }
            )
        )

        let popoverHost = OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store,
                visibility: visibility,
                permissions: permissions,
                interaction: interaction,
                updater: updater,
                onOpenDashboard: {},
                onInspectSession: { _ in },
                onPrepareCommand: { _, _ in },
                onOpenSettings: { _, _ in },
                onOpenLighting: { _ in },
                onDismissIfUnpinned: {},
                onQuit: {}
            ),
            size: NSSize(width: 396, height: 640),
            appearance: .aqua
        )
        defer { popoverHost.teardown() }

        let dismissBtn = try XCTUnwrap(
            popoverHost.findControl(exactLabel: "忽略此版本提醒", role: .button),
            "MenuBarPopoverView update strip dismiss button must expose 24x24 accessible button"
        )
        XCTAssertGreaterThanOrEqual(dismissBtn.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(dismissBtn.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(dismissBtn.accessibilityPerformPress())
        popoverHost.pumpLayout()
        XCTAssertFalse(updater.hasUnignoredUpdate)

        // QuickCommandDrawerView send button exposes 24x24 accessible trigger
        @MainActor final class PromptBox: ObservableObject {
            @Published var text = "继续执行测试"
        }
        struct DrawerHarness: View {
            @ObservedObject var box: PromptBox
            let session: DeckSession
            let preferencesSlice: DeckPreferencesSlice
            let onSend: (String) -> Void
            var body: some View {
                QuickCommandDrawerView(
                    session: session,
                    preferencesSlice: preferencesSlice,
                    promptText: $box.text,
                    disabled: false,
                    onSelectCommand: onSend,
                    onInspectInDeck: {}
                )
                .padding(12)
                .frame(width: 350)
            }
        }

        let project = DeckProject(path: "/Users/dev/agent-deck")
        let session = DeckSession(
            sessionId: "claude:drawer-1",
            harness: .claude,
            state: .working,
            reason: "running",
            title: "测试抽屉发送",
            cwd: project.path,
            workspaceRoot: project.path,
            project: project,
            updatedAt: "2026-12-21T07:00:00.000Z",
            host: .t3(T3ThreadIdentity(threadId: "t3-drawer-1", projectId: "proj-1", workspaceRoot: project.path))
        )
        var sentPrompt: String?
        let promptBox = PromptBox()
        let drawerHost = OffscreenViewHost(
            rootView: DrawerHarness(box: promptBox, session: session, preferencesSlice: store.preferencesSlice, onSend: { sentPrompt = $0 }),
            size: NSSize(width: 380, height: 150),
            appearance: .darkAqua
        )
        defer { drawerHost.teardown() }

        let sendBtn = try XCTUnwrap(
            drawerHost.findControl(exactLabel: "发送自定义指令", role: .button)
        )
        XCTAssertGreaterThanOrEqual(sendBtn.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(sendBtn.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(sendBtn.accessibilityPerformPress())
        XCTAssertEqual(sentPrompt, "继续执行测试")
    }
}
