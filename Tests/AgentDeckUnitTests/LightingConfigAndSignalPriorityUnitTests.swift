@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
@testable import AgentDeckUI
import AppKit
import Combine
import Foundation
import Made90Lighting
import XCTest

final class LightingConfigAndSignalPriorityUnitTests: XCTestCase {
    private var topStrip: ScreenLightLayout.Target {
        .init(id: 1, frame: NSRect(x: 0, y: 876, width: 1440, height: 24), hiddenInFullScreen: false)
    }

    // MARK: - Screen Light Display Row Status Truth Rules

    func testScreenLightRowsShowDisabledWhenMasterIsOffAndNoScreenTrialIsRunning() {
        for target in [topStrip, nil] {
            let status = ScreenLightDisplayRowStatus.resolve(
                isLightEnabled: false, target: target, reduceTransparency: false, playback: .init(source: .idle)
            )
            XCTAssertEqual(status, .disabled)
            XCTAssertEqual(status.badgeTitle, "未开启")
            XCTAssertFalse(status.isActiveGreen)
        }
    }

    func testScreenLightRowsShowActiveOnlyOnVisibleTargetScreens() throws {
        let frame = try XCTUnwrap(topStrip.frame)
        let active = ScreenLightDisplayRowStatus.resolve(
            isLightEnabled: true, target: topStrip, reduceTransparency: false,
            playback: .init(source: .session, visibleFrames: [frame])
        )
        XCTAssertEqual(active.badgeTitle, "展示中")
        XCTAssertTrue(active.isActiveGreen)
    }

    func testScreenLightRowsShowStandbyOnIdleTargetScreens() {
        let standby = ScreenLightDisplayRowStatus.resolve(
            isLightEnabled: true, target: topStrip, reduceTransparency: false, playback: .init(source: .idle)
        )
        XCTAssertEqual(standby.badgeTitle, "待机")
        XCTAssertFalse(standby.isActiveGreen)
    }

    func testScreenLightRowsDistinguishUnavailableFramesFromIdleAndHiddenScreens() {
        typealias Status = ScreenLightDisplayRowStatus
        let missing = ScreenLightLayout.Target(id: 1, frame: nil, hiddenInFullScreen: false)
        let hidden = ScreenLightLayout.Target(id: 1, frame: nil, hiddenInFullScreen: true)
        let trial = ScreenInventoryMonitor.Playback(source: .trial)
        XCTAssertEqual(Status.resolve(isLightEnabled: true, target: missing, reduceTransparency: false,
                                      playback: .init(source: .idle)), .unavailable)
        XCTAssertEqual(Status.resolve(isLightEnabled: false, target: topStrip, reduceTransparency: false,
                                      playback: trial), .unavailable)
        XCTAssertEqual(Status.resolve(isLightEnabled: false, target: hidden, reduceTransparency: false,
                                      playback: trial), .fullScreenHidden)
        XCTAssertEqual(Status.resolve(isLightEnabled: false, target: hidden, reduceTransparency: true,
                                      playback: trial), .systemHidden)
    }

    func testScreenLightRowsDistinguishUnselectedScreensFromIdleTargets() {
        let unselected = ScreenLightDisplayRowStatus.resolve(
            isLightEnabled: true, target: nil, reduceTransparency: false, playback: .init(source: .idle)
        )
        XCTAssertEqual(unselected, .unselected)
        XCTAssertFalse(unselected.isActiveGreen)
    }

    // MARK: - Popover Tile, Simulated Strip & Preview Header Signal Rules

    func testHiddenStripNeverClaimsToBeActiveInPopoverOrOnScreen() {
        var prefs = DeckPreferences.initial(project: nil)
        prefs.menuBarLightEnabled = true
        let tile = PopoverLightingTilePresentation(preferences: prefs, reduceTransparency: true)
        XCTAssertFalse(tile.isActive)
        XCTAssertFalse(tile.isMacLightActive)
        XCTAssertEqual(tile.subtitle, "系统已隐藏")
        let row = ScreenLightDisplayRowStatus.resolve(
            isLightEnabled: true, target: topStrip, reduceTransparency: true, playback: .init(source: .session)
        )
        XCTAssertFalse(row.isActiveGreen)
        XCTAssertEqual(row.badgeTitle, "系统已隐藏")
        prefs.nativeAmbient = true
        let keyboard = PopoverLightingTilePresentation(preferences: prefs, reduceTransparency: true)
        XCTAssertTrue(keyboard.isMade90Active)
        XCTAssertTrue(keyboard.isActive)
        XCTAssertFalse(keyboard.isMacLightActive)
        XCTAssertFalse(PopoverLightingTilePresentation(
            preferences: prefs, reduceTransparency: true, made90Available: false
        ).isActive)
    }

    func testPopoverLightingTileTruthTableAcrossAllMacAndMade90States() {
        let initial = DeckPreferences.initial(project: nil)
        let initialTile = PopoverLightingTilePresentation(preferences: initial)
        XCTAssertFalse(initialTile.isMacLightActive)
        XCTAssertFalse(initialTile.isMade90Active)
        XCTAssertFalse(initialTile.isActive)
        XCTAssertEqual(initialTile.subtitle, "未开启")

        var syncWithoutFollow = initial
        syncWithoutFollow.nativeAmbient = true
        syncWithoutFollow.ambientEnabled = false
        let syncOnlyTile = PopoverLightingTilePresentation(preferences: syncWithoutFollow)
        XCTAssertFalse(syncOnlyTile.isMade90Active)
        XCTAssertFalse(syncOnlyTile.isActive)
        XCTAssertEqual(syncOnlyTile.subtitle, "未开启")

        var macSoft = initial
        macSoft.menuBarLightEnabled = true
        macSoft.menuBarLighting = macSoft.menuBarLighting.applyingMenuBarPreset(.menuBarSoft)
        let macSoftTile = PopoverLightingTilePresentation(preferences: macSoft)
        XCTAssertTrue(macSoftTile.isMacLightActive)
        XCTAssertFalse(macSoftTile.isMade90Active)
        XCTAssertTrue(macSoftTile.isActive)
        XCTAssertEqual(macSoftTile.subtitle, "柔和护眼")

        var made90Focus = initial
        made90Focus.nativeAmbient = true
        made90Focus.ambientEnabled = true
        made90Focus.lighting = made90Focus.lighting.applyingPreset(.focus)
        let made90FocusTile = PopoverLightingTilePresentation(preferences: made90Focus)
        XCTAssertFalse(made90FocusTile.isMacLightActive)
        XCTAssertTrue(made90FocusTile.isMade90Active)
        XCTAssertTrue(made90FocusTile.isActive)
        XCTAssertEqual(made90FocusTile.subtitle, "静谧专注")

        var bothStandard = initial
        bothStandard.menuBarLightEnabled = true
        bothStandard.nativeAmbient = true
        bothStandard.ambientEnabled = true
        XCTAssertEqual(PopoverLightingTilePresentation(preferences: bothStandard).subtitle, "默认")

        var bothDifferent = bothStandard
        bothDifferent.menuBarLighting = bothDifferent.menuBarLighting.applyingMenuBarPreset(.menuBarSoft)
        bothDifferent.lighting = bothDifferent.lighting.applyingPreset(.focus)
        let bothDiffTile = PopoverLightingTilePresentation(preferences: bothDifferent)
        XCTAssertTrue(bothDiffTile.isActive)
        XCTAssertEqual(bothDiffTile.subtitle, "双灯带")
    }

    func testSimulatedLightBarHiddenInDashboardAndPopoverUnlessHardwareLightingEnabled() {
        let project = DeckProject(path: "/tmp/sim-strip")
        let working = DeckSession(sessionId: "claude:w1", state: .working, title: "Active", project: project)

        let defaultSnap = DeckSurfaceSnapshot(
            sessions: [working],
            attentionQueue: [],
            workingCount: 1,
            ambientEnabled: true,
            nativeAmbientEnabled: false
        )
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: defaultSnap))
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInPopover(snapshot: defaultSnap))

        let macOnlySnap = DeckSurfaceSnapshot(
            sessions: [working],
            attentionQueue: [],
            workingCount: 1,
            menuBarLightEnabled: true,
            ambientEnabled: true,
            nativeAmbientEnabled: false
        )
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: macOnlySnap))
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInPopover(snapshot: macOnlySnap))

        let syncButOffSnap = DeckSurfaceSnapshot(
            sessions: [working],
            attentionQueue: [],
            workingCount: 1,
            ambientEnabled: false,
            nativeAmbientEnabled: true
        )
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: syncButOffSnap))
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInPopover(snapshot: syncButOffSnap))

        let activeHardwareEmptySnap = DeckSurfaceSnapshot(
            sessions: [],
            attentionQueue: [],
            ambientEnabled: true,
            nativeAmbientEnabled: true
        )
        XCTAssertTrue(SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: activeHardwareEmptySnap))
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInPopover(snapshot: activeHardwareEmptySnap))

        let activeHardwareSnap = DeckSurfaceSnapshot(
            sessions: [working],
            attentionQueue: [],
            workingCount: 1,
            ambientEnabled: true,
            nativeAmbientEnabled: true
        )
        XCTAssertTrue(SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: activeHardwareSnap))
        XCTAssertTrue(SimulatedLightBarVisibility.shouldShowInPopover(snapshot: activeHardwareSnap))
        XCTAssertEqual(SimulatedLightBarVisibility.dashboardCaption(snapshot: activeHardwareSnap), "MADE90 灯带 · 工作中")
    }

    func testAmbientPreviewHeaderOrbAlwaysMatchesLiveMacroAndPreviewStateColor() {
        let project = DeckProject(path: "/tmp/orb-sync")
        let waiting = DeckSession(sessionId: "claude:wait", state: .waitingInput, title: "Wait", project: project)
        let working = DeckSession(sessionId: "codex:work", harness: TestHarnessFixtures.codex, state: .working, title: "Work", project: project)
        let error = DeckSession(sessionId: "pi:err", harness: TestHarnessFixtures.pi, state: .error, title: "Err", project: project)

        let waitingSnap = DeckSurfaceSnapshot(
            sessions: [working, waiting],
            attentionQueue: [waiting],
            waitingInputCount: 1,
            workingCount: 1
        )
        let waitingPresentation = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: true,
            mirrorsKeyboard: false,
            hardwareLabel: "等待连接 MADE90",
            snapshot: waitingSnap,
            lighting: .standard
        )
        XCTAssertEqual(waitingPresentation.activeState, .waitingInput)
        XCTAssertEqual(waitingPresentation.orbHex, "FFB800")
        XCTAssertTrue(waitingPresentation.orbActive)
        XCTAssertFalse(waitingPresentation.orbPulse)

        let errorSnap = DeckSurfaceSnapshot(
            sessions: [working, waiting, error],
            attentionQueue: [waiting, error],
            waitingInputCount: 1,
            unseenErrorCount: 1,
            workingCount: 1
        )
        let mirroredError = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: true,
            mirrorsKeyboard: true,
            hardwareLabel: "异常 · 闪烁",
            snapshot: errorSnap,
            lighting: .standard
        )
        XCTAssertEqual(mirroredError.activeState, .error)
        XCTAssertEqual(mirroredError.orbHex, "FF1E28")
        XCTAssertTrue(mirroredError.orbActive)
        XCTAssertTrue(mirroredError.orbPulse)
        XCTAssertEqual(mirroredError.statusBadgeText, "异常 · 闪烁")

        let previewWorking = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: true,
            mirrorsKeyboard: false,
            hardwareLabel: "",
            snapshot: errorSnap,
            lighting: .standard,
            previewState: .finished
        )
        XCTAssertEqual(previewWorking.activeState, .finished)
        XCTAssertEqual(previewWorking.orbHex, "30D158")
        XCTAssertEqual(previewWorking.statusBadgeText, "预览 · 待验收")

        let idleSnap = DeckSurfaceSnapshot(sessions: [], attentionQueue: [])
        let focusIdle = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: true,
            mirrorsKeyboard: false,
            hardwareLabel: "",
            snapshot: idleSnap,
            lighting: .focus
        )
        XCTAssertEqual(focusIdle.orbHex, AmbientPreviewHeaderPresentation.inactiveOrbHex)
        XCTAssertFalse(focusIdle.orbActive)

        let disabled = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: false,
            mirrorsKeyboard: false,
            hardwareLabel: "",
            snapshot: waitingSnap,
            lighting: .standard
        )
        XCTAssertEqual(disabled.orbHex, AmbientPreviewHeaderPresentation.inactiveOrbHex)
        XCTAssertFalse(disabled.orbActive)
        XCTAssertEqual(disabled.statusBadgeText, "已关闭")
    }

    // MARK: - Priority Ordering, Disabled-Rule Fallthrough & Tone Mapping

    func testPriorityReorderSupportsIndexAndTargetDropsForBothMade90AndMacTopLight() {
        var made90 = AmbientLightingConfig.standard
        XCTAssertEqual(made90.priorityOrder, [.error, .waitingInput, .finished, .working, .idle])

        made90.movePriority(.working, toTarget: .error, activeOnly: false)
        XCTAssertEqual(made90.priorityOrder, [.working, .error, .waitingInput, .finished, .idle])

        made90.movePriority(.working, toTarget: .finished, activeOnly: false)
        XCTAssertEqual(made90.priorityOrder, [.error, .waitingInput, .finished, .working, .idle])

        made90.movePriority(.finished, toIndex: 0)
        XCTAssertEqual(made90.priorityOrder, [.finished, .error, .waitingInput, .working, .idle])

        var macLight = AmbientLightingConfig.standard
        macLight.movePriority(.working, toTarget: .error, activeOnly: true)
        XCTAssertEqual(macLight.priorityOrder, [.working, .error, .waitingInput, .finished, .idle])

        macLight.movePriority(.working, toTarget: .finished, activeOnly: true)
        XCTAssertEqual(macLight.priorityOrder, [.error, .waitingInput, .finished, .working, .idle])

        let beforeIdleDrag = macLight.priorityOrder
        macLight.movePriority(.idle, toTarget: .error, activeOnly: true)
        XCTAssertEqual(macLight.priorityOrder, beforeIdleDrag)
    }

    func testMenuBarIconAndScreenLightStripAreIndependentAndMigrateLegacyLightBarStyle() throws {
        let original = DeckPreferences.initial(project: nil)
        XCTAssertTrue(original.menuBarIconEnabled)
        XCTAssertEqual(original.menuBarStyle, .smartCount)
        XCTAssertFalse(original.menuBarLightEnabled)
        XCTAssertEqual(original.menuBarLightDisplayTarget, .primary)

        for (iconOn, lightOn, style) in [
            (true, true, MenuBarDisplayStyle.iconOnly),
            (true, false, MenuBarDisplayStyle.statusDot),
            (false, true, MenuBarDisplayStyle.smartCount),
            (false, false, MenuBarDisplayStyle.smartCount)
        ] {
            var prefs = original
            prefs.menuBarIconEnabled = iconOn
            prefs.menuBarLightEnabled = lightOn
            prefs.menuBarStyle = style
            let data = try JSONEncoder().encode(prefs)
            let decoded = try JSONDecoder().decode(DeckPreferences.self, from: data)
            XCTAssertEqual(decoded.menuBarIconEnabled, iconOn)
            XCTAssertEqual(decoded.menuBarLightEnabled, lightOn)
            XCTAssertEqual(decoded.menuBarStyle, style)

            let sig = MenuBarStatusSignature(
                running: 2,
                pending: 0,
                errors: 0,
                hasSyncError: false,
                iconEnabled: iconOn,
                style: style,
                lightBarEnabled: lightOn,
                ambientActive: false
            )
            XCTAssertEqual(sig.iconEnabled, iconOn)
            XCTAssertEqual(sig.lightBar != nil, lightOn)
            XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: sig), style.showsCount ? " 2" : "")
        }

        let legacyJSON = Data("""
        {
          "projects": [],
          "menuBarStyle": "lightBar"
        }
        """.utf8)
        let migrated = try JSONDecoder().decode(DeckPreferences.self, from: legacyJSON)
        XCTAssertTrue(migrated.menuBarIconEnabled)
        XCTAssertEqual(migrated.menuBarStyle, .smartCount)
        XCTAssertTrue(migrated.menuBarLightEnabled)
        XCTAssertEqual(migrated.menuBarLightHeight, 24)
        XCTAssertEqual(migrated.menuBarLightDisplayTarget, .primary)

        for query in ["菜单栏灯带", "灯箱", "屏幕顶部", "menu bar light"] {
            XCTAssertTrue(SettingsSearchIndex.search(query).contains { $0.id == "menubar-light" && $0.pane == .macMenuBar }, query)
        }
        for query in ["多屏", "指定屏幕", "外接", "display", "跟随主屏幕", "主显示器", "临时接替", "手动取消"] {
            XCTAssertTrue(SettingsSearchIndex.search(query).contains { $0.id == "menubar-light-displays" && $0.pane == .macMenuBar }, query)
        }
        for query in ["隐藏菜单栏", "菜单栏图标"] {
            XCTAssertTrue(SettingsSearchIndex.search(query).contains { $0.id == "menubar-style" && $0.pane == .general }, query)
        }
        XCTAssertTrue(SettingsSearchIndex.search("MADE90").contains { $0.id == "made90-ambient" && $0.pane == .made90 })
        XCTAssertNotEqual(SettingsPane.macMenuBar, SettingsPane.made90)
    }

    func testMenuBarLightingIsIndependentFromMade90LightingAndMigratesLegacyPreferences() throws {
        var legacy = DeckPreferences.initial(project: nil)
        legacy.lighting.brightness = 0.65
        var workingRule = legacy.lighting.rule(for: .working)
        workingRule.color = "11AAFF"
        legacy.lighting.setRule(workingRule, for: .working)
        let encoded = try JSONEncoder().encode(legacy)
        var rawObj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        rawObj.removeValue(forKey: "menuBarLighting")
        let legacyData = try JSONSerialization.data(withJSONObject: rawObj)
        let decoded = try JSONDecoder().decode(DeckPreferences.self, from: legacyData)
        XCTAssertEqual(decoded.menuBarLighting.brightness, 0.65, accuracy: 0.001)
        XCTAssertEqual(decoded.menuBarLighting.rule(for: .working).color, "11AAFF")

        let prefStore = InMemoryPreferenceStore()
        var prefs = DeckPreferences.initial(project: nil)
        prefs = try prefStore.apply(.applyMenuBarLightingPreset(.menuBarSoft), to: prefs)
        XCTAssertEqual(prefs.menuBarLighting.brightness, 0.72, accuracy: 0.001)
        XCTAssertEqual(prefs.lighting.brightness, 1.0, accuracy: 0.001)

        var made90Only = prefs.lighting
        made90Only.brightness = 0.40
        var errRule = made90Only.rule(for: .error)
        errRule.color = "AA00FF"
        made90Only.setRule(errRule, for: .error)
        prefs = try prefStore.apply(.updateLighting(made90Only), to: prefs)
        XCTAssertEqual(prefs.lighting.rule(for: .error).color, "AA00FF")
        XCTAssertEqual(prefs.menuBarLighting.rule(for: .error).color, "FF1E28")
        XCTAssertEqual(prefs.menuBarLighting.brightness, 0.72, accuracy: 0.001)

        let snap = DeckSurfaceSnapshot(
            sessions: [],
            attentionQueue: [],
            unseenErrorCount: 1,
            menuBarIconEnabled: false,
            menuBarStyle: .iconOnly,
            menuBarLightEnabled: true,
            ambientEnabled: false,
            lighting: prefs.lighting,
            menuBarLighting: prefs.menuBarLighting
        )
        let sig = MenuBarStatusSignature(snapshot: snap)
        XCTAssertFalse(sig.iconEnabled)
        XCTAssertEqual(sig.lightBar?.rule.color, "FF1E28")
        XCTAssertEqual(sig.lightBar?.brightness ?? 0, 0.72, accuracy: 0.001)
    }

    func testLightingPresetSwitchAndRestoreDefaultsPreserveDeviceIndependence() throws {
        let prefStore = InMemoryPreferenceStore()
        var prefs = DeckPreferences.initial(project: nil)
        prefs.lighting.syncKeyColors = false

        // Switch both surfaces to non-default presets & customized priority orders.
        prefs = try prefStore.apply(.applyLightingPreset(.focus), to: prefs)
        var customMade90 = prefs.lighting
        customMade90.movePriority(.working, by: -3)
        customMade90.keyMatrixEnabled = true
        customMade90.keyMatrixBackgroundColor = "112233"
        prefs = try prefStore.apply(.updateLighting(customMade90), to: prefs)

        prefs = try prefStore.apply(.applyMenuBarLightingPreset(.menuBarSoft), to: prefs)
        var customMac = prefs.menuBarLighting
        customMac.movePriority(.waitingInput, by: -1)
        prefs = try prefStore.apply(.updateMenuBarLighting(customMac), to: prefs)

        // Restoring MADE90 defaults resets MADE90 rules/brightness/priority/keyMatrix while preserving syncKeyColors
        // and leaving Mac Top Light completely untouched.
        prefs = try prefStore.apply(.resetLighting, to: prefs)
        XCTAssertEqual(prefs.lighting.brightness, AmbientLightingConfig.standard.brightness, accuracy: 0.0001)
        XCTAssertEqual(prefs.lighting.priorityOrder, AmbientLightingConfig.standard.priorityOrder)
        XCTAssertFalse(prefs.lighting.keyMatrixEnabled)
        XCTAssertFalse(prefs.lighting.syncKeyColors, "Resetting MADE90 lighting must preserve syncKeyColors flag")
        XCTAssertEqual(prefs.menuBarLighting, customMac.normalized())

        // Restoring Mac Top Light defaults resets menuBarLighting to .standard while leaving MADE90 lighting intact.
        prefs = try prefStore.apply(.applyLightingPreset(.minimal), to: prefs)
        let minimalMade90 = prefs.lighting
        prefs = try prefStore.apply(.resetMenuBarLighting, to: prefs)
        XCTAssertEqual(prefs.menuBarLighting, AmbientLightingConfig.standard)
        XCTAssertEqual(prefs.lighting, minimalMade90)
    }

    func testLightAndMenuCountFollowConfiguredLightingPriorityOrder() {
        let defaultSig = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
            sessions: [], attentionQueue: [], waitingInputCount: 0, unseenErrorCount: 0,
            workingCount: 3, unseenFinishedCount: 2, menuBarStyle: .smartCount, menuBarLightEnabled: true, lighting: .standard
        ))
        XCTAssertEqual(StatusBarIconSurface.tone(for: defaultSig), .finished)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: defaultSig), " 2")
        XCTAssertEqual(defaultSig.lightBar?.rule, AmbientLightingConfig.standard.rule(for: .finished))

        let afterReadSig = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
            sessions: [], attentionQueue: [], waitingInputCount: 0, unseenErrorCount: 0,
            workingCount: 3, unseenFinishedCount: 0, menuBarStyle: .smartCount, menuBarLightEnabled: true, lighting: .standard
        ))
        XCTAssertEqual(StatusBarIconSurface.tone(for: afterReadSig), .running)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: afterReadSig), " 3")
        XCTAssertEqual(afterReadSig.lightBar?.rule, AmbientLightingConfig.standard.rule(for: .working))

        var config = AmbientLightingConfig.standard
        config.priorityOrder = [.finished, .working, .waitingInput, .error, .idle]
        config.brightness = 0.65
        var working = config.rule(for: .working)
        working.color = "7048FF"
        working.style = .flowRight
        config.setRule(working, for: .working)

        func check(_ errors: Int, _ pending: Int, _ running: Int, _ finished: Int, key: AmbientStateKey, badge: String) {
            let signature = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
                sessions: [], attentionQueue: [], waitingInputCount: pending, unseenErrorCount: errors,
                workingCount: running, unseenFinishedCount: finished, menuBarStyle: .smartCount, menuBarLightEnabled: true, lighting: config
            ))
            XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: signature), badge)
            XCTAssertEqual(signature.lightBar?.rule, config.rule(for: key))
            XCTAssertEqual(signature.lightBar?.brightness, 0.65)
            XCTAssertFalse(signature.ambientActive)
        }
        check(1, 2, 3, 4, key: .finished, badge: " 4")
        check(1, 2, 3, 0, key: .working, badge: " 3")
        check(1, 2, 0, 0, key: .waitingInput, badge: " 2")
        check(1, 0, 0, 0, key: .error, badge: " 1")
    }

    func testQuietStatesAndDisabledLightsDoNotCreateABackdrop() {
        func status(
            style: MenuBarDisplayStyle = .smartCount,
            lightEnabled: Bool = true,
            running: Int = 1,
            enabled: Bool = true,
            config: AmbientLightingConfig = .standard
        ) -> MenuBarStatusSignature {
            MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
                sessions: [.init(sessionId: "old", state: .stale)], attentionQueue: [],
                workingCount: running, menuBarStyle: style, menuBarLightEnabled: lightEnabled,
                ambientEnabled: enabled, lighting: .standard, menuBarLighting: config
            ))
        }
        for style in MenuBarDisplayStyle.allCases {
            XCTAssertNil(status(style: style, lightEnabled: false).lightBar)
            XCTAssertNotNil(status(style: style, lightEnabled: true).lightBar)
        }
        XCTAssertNil(status(running: 0).lightBar)
        XCTAssertNotNil(status(enabled: false).lightBar)
        var config = AmbientLightingConfig.standard
        config.rules[AmbientStateKey.working.rawValue]?.enabled = false
        XCTAssertNil(status(config: config).lightBar)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: status(config: config)), " 1")
        XCTAssertNotNil(status().lightBar)
        XCTAssertEqual(status().lightBar, status(running: 2).lightBar)
    }

    func testMenuBarLightDisabledTopRuleFallsThroughToNextEnabledState() throws {
        var config = AmbientLightingConfig.standard
        var errorRule = config.rule(for: .error)
        errorRule.enabled = false
        config.setRule(errorRule, for: .error)

        let errAndWait = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
            sessions: [],
            attentionQueue: [],
            waitingInputCount: 2,
            unseenErrorCount: 1,
            workingCount: 3,
            unseenFinishedCount: 1,
            menuBarLightEnabled: true,
            lighting: .standard,
            menuBarLighting: config
        ))
        XCTAssertEqual(errAndWait.lightBar?.rule, config.rule(for: .waitingInput))
        XCTAssertEqual(StatusBarIconSurface.tone(for: errAndWait), .waiting)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: errAndWait), " 2")

        var waitRule = config.rule(for: .waitingInput)
        waitRule.enabled = false
        config.setRule(waitRule, for: .waitingInput)

        let fallthroughFinished = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
            sessions: [],
            attentionQueue: [],
            waitingInputCount: 2,
            unseenErrorCount: 1,
            workingCount: 3,
            unseenFinishedCount: 4,
            menuBarLightEnabled: true,
            lighting: .standard,
            menuBarLighting: config
        ))
        XCTAssertEqual(fallthroughFinished.lightBar?.rule, config.rule(for: .finished))
        XCTAssertEqual(StatusBarIconSurface.tone(for: fallthroughFinished), .finished)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: fallthroughFinished), " 4")

        var finishedRule = config.rule(for: .finished)
        finishedRule.enabled = false
        config.setRule(finishedRule, for: .finished)

        let fallthroughWorking = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
            sessions: [],
            attentionQueue: [],
            waitingInputCount: 2,
            unseenErrorCount: 1,
            workingCount: 3,
            unseenFinishedCount: 4,
            menuBarLightEnabled: true,
            lighting: .standard,
            menuBarLighting: config
        ))
        XCTAssertEqual(fallthroughWorking.lightBar?.rule, config.rule(for: .working))
        XCTAssertEqual(StatusBarIconSurface.tone(for: fallthroughWorking), .running)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: fallthroughWorking), " 3")

        var workingRule = config.rule(for: .working)
        workingRule.enabled = false
        config.setRule(workingRule, for: .working)

        let allDisabled = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
            sessions: [],
            attentionQueue: [],
            waitingInputCount: 2,
            unseenErrorCount: 1,
            workingCount: 3,
            unseenFinishedCount: 4,
            menuBarLightEnabled: true,
            lighting: .standard,
            menuBarLighting: config
        ))
        XCTAssertNil(allDisabled.lightBar)
        XCTAssertEqual(StatusBarIconSurface.tone(for: allDisabled), .error)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: allDisabled), " 1")
    }

    func testMenuBarSemanticToneAndAmbientStateKeyRoundTrip() {
        for key in [AmbientStateKey.error, .waitingInput, .finished, .working] {
            let tone = MenuBarSemanticTone(ambientState: key)
            XCTAssertEqual(tone.ambientStateKey, key)
            XCTAssertNotNil(MenuBarLight(state: key, lighting: .standard))
            XCTAssertEqual(MenuBarLight(state: key, lighting: .standard), MenuBarLight(tone: tone, lighting: .standard))
        }
        XCTAssertEqual(MenuBarSemanticTone(ambientState: .idle), .idle)
        XCTAssertNil(MenuBarSemanticTone.idle.ambientStateKey)
        XCTAssertNil(MenuBarSemanticTone.syncWarning.ambientStateKey)
        XCTAssertNil(MenuBarLight(state: .idle, lighting: .standard))
    }

    // MARK: - Lighting Presets, Speed Quantization & Draft Coalescing Primitives

    func testLightingTransitionPresetCanonicalValuesAndRoundTrip() {
        let standard = AmbientLightingConfig.standard
        XCTAssertEqual(LightingTransitionPreset.matching(standard), .soft)
        XCTAssertTrue(LightingTransitionPreset.soft.matchesExactly(standard))
        XCTAssertEqual(LightingTransitionPreset.soft.transitionSeconds, standard.transitionSeconds, accuracy: 0.0001)
        XCTAssertEqual(LightingTransitionPreset.soft.urgentTransitionSeconds, standard.urgentTransitionSeconds, accuracy: 0.0001)
        XCTAssertEqual(LightingTransitionPreset.soft.transitionCurve, standard.transitionCurve)

        XCTAssertEqual(LightingTransitionPreset.extraSoft.transitionSeconds, 1.40, accuracy: 0.0001)
        XCTAssertEqual(LightingTransitionPreset.extraSoft.urgentTransitionSeconds, 0.26, accuracy: 0.0001)
        XCTAssertEqual(LightingTransitionPreset.extraSoft.transitionCurve, .smootherstep)

        for preset in LightingTransitionPreset.allCases {
            var config = AmbientLightingConfig.standard
            preset.apply(to: &config)
            let applied = preset.applying(to: .standard)
            XCTAssertEqual(config.normalized(), applied)
            XCTAssertEqual(LightingTransitionPreset.matching(applied), preset, "Round-trip mismatch for \(preset)")
            XCTAssertTrue(preset.matchesExactly(applied), "Exact match failed for \(preset)")

            let urgentGridSteps = preset.urgentTransitionSeconds / 0.02
            XCTAssertEqual(
                urgentGridSteps,
                urgentGridSteps.rounded(),
                accuracy: 1e-9,
                "Preset \(preset) urgentTransitionSeconds (\(preset.urgentTransitionSeconds)) must lie on the 0.02s slider grid"
            )
        }

        XCTAssertEqual(LightingTransitionPreset.matching(.minimal), .brisk)
        XCTAssertEqual(LightingTransitionPreset.matching(.focus), .extraSoft)
        XCTAssertEqual(LightingTransitionPreset.matching(.menuBarSoft), .extraSoft)

        var noneCurveLongDuration = AmbientLightingConfig.standard
        noneCurveLongDuration.transitionCurve = .none
        noneCurveLongDuration.transitionSeconds = 1.40
        XCTAssertEqual(LightingTransitionPreset.matching(noneCurveLongDuration), .instant)

        var nearZero = AmbientLightingConfig.standard
        nearZero.transitionCurve = .smoothstep
        nearZero.transitionSeconds = 0.04
        XCTAssertEqual(LightingTransitionPreset.matching(nearZero), .instant)

        var briskUpper = AmbientLightingConfig.standard
        briskUpper.transitionSeconds = 0.59
        XCTAssertEqual(LightingTransitionPreset.matching(briskUpper), .brisk)

        var softLower = AmbientLightingConfig.standard
        softLower.transitionSeconds = 0.60
        XCTAssertEqual(LightingTransitionPreset.matching(softLower), .soft)

        var softUpper = AmbientLightingConfig.standard
        softUpper.transitionSeconds = 1.14
        XCTAssertEqual(LightingTransitionPreset.matching(softUpper), .soft)

        var extraSoftLower = AmbientLightingConfig.standard
        extraSoftLower.transitionSeconds = 1.15
        XCTAssertEqual(LightingTransitionPreset.matching(extraSoftLower), .extraSoft)
    }

    func testAmbientSpeedPresetQuantizationRoundTripAndLabels() {
        XCTAssertEqual(AmbientSpeedPreset.slow.title, "慢")
        XCTAssertEqual(AmbientSpeedPreset.medium.title, "中")
        XCTAssertEqual(AmbientSpeedPreset.fast.title, "快")

        for style in AmbientMotionStyle.allCases {
            for preset in AmbientSpeedPreset.allCases {
                let period = preset.periodSeconds(for: style)
                XCTAssertEqual(
                    AmbientSpeedPreset.matching(periodSeconds: period, style: style),
                    preset,
                    "Expected \(preset) for style \(style) at \(period)s"
                )

                var rule = AmbientLightingConfig.standard.rule(for: .working)
                rule.style = style
                let updated = preset.applying(to: rule)
                XCTAssertEqual(updated.periodSeconds, period, accuracy: 0.0001)
                XCTAssertEqual(AmbientSpeedPreset.matching(rule: updated), preset)
            }
        }

        XCTAssertEqual(AmbientSpeedPreset.matching(periodSeconds: 1.4, style: .pingPong), .fast)
        XCTAssertEqual(AmbientSpeedPreset.matching(periodSeconds: 2.6, style: .pingPong), .fast)
        XCTAssertEqual(AmbientSpeedPreset.matching(periodSeconds: 2.61, style: .pingPong), .medium)
        XCTAssertEqual(AmbientSpeedPreset.matching(periodSeconds: 4.0, style: .flowRight), .medium)
        XCTAssertEqual(AmbientSpeedPreset.matching(periodSeconds: 4.01, style: .flowRight), .slow)

        XCTAssertEqual(AmbientSpeedPreset.matching(periodSeconds: 0.4, style: .breath), .fast)
        XCTAssertEqual(AmbientSpeedPreset.matching(periodSeconds: 1.575, style: .breath), .fast)
        XCTAssertEqual(AmbientSpeedPreset.matching(periodSeconds: 1.58, style: .breath), .medium)
        XCTAssertEqual(AmbientSpeedPreset.matching(periodSeconds: 3.3, style: .breath), .medium)
        XCTAssertEqual(AmbientSpeedPreset.matching(periodSeconds: 3.31, style: .breath), .slow)

        let std = AmbientLightingConfig.standard
        XCTAssertEqual(AmbientSpeedPreset.matching(rule: std.rule(for: .waitingInput)), .fast)
        XCTAssertEqual(AmbientSpeedPreset.matching(rule: std.rule(for: .working)), .medium)
        XCTAssertEqual(AmbientSpeedPreset.matching(rule: std.rule(for: .finished)), .medium)
        XCTAssertEqual(AmbientSpeedPreset.matching(rule: std.rule(for: .idle)), .slow)

        XCTAssertEqual(AmbientSpeedPreset.adjustedPeriod(0.8, for: .pingPong), 1.4, accuracy: 0.0001)
        XCTAssertEqual(AmbientSpeedPreset.adjustedPeriod(6.0, for: .flowRight), 5.0, accuracy: 0.0001)
        XCTAssertEqual(AmbientSpeedPreset.adjustedPeriod(3.0, for: .pingPong), 3.0, accuracy: 0.0001)
        XCTAssertEqual(AmbientSpeedPreset.adjustedPeriod(0.8, for: .breath), 0.8, accuracy: 0.0001)
    }

    @MainActor
    func testDebouncedPreferenceDraftCoalescesRapidEditsIntoSingleCommit() async throws {
        var commits: [Int] = []
        let draft = DebouncedPreferenceDraft(
            initialValue: 0,
            debounceInterval: .milliseconds(160)
        ) { value in
            commits.append(value)
        }

        XCTAssertEqual(draft.value, 0)
        XCTAssertFalse(draft.isDirty)
        XCTAssertFalse(draft.hasPendingSave)

        draft.stage(1)
        XCTAssertEqual(draft.value, 1)
        XCTAssertTrue(draft.isDirty)
        XCTAssertTrue(draft.hasPendingSave)
        XCTAssertTrue(commits.isEmpty)

        try await Task.sleep(for: .milliseconds(20))
        draft.stage(2)
        try await Task.sleep(for: .milliseconds(20))
        draft.stage(3)
        draft.stage(3)

        XCTAssertEqual(draft.value, 3)
        XCTAssertTrue(draft.isDirty)
        XCTAssertTrue(commits.isEmpty)

        let deadline = Date().addingTimeInterval(0.8)
        while commits.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(commits, [3], "Rapid staged edits must coalesce into one commit of the final value")
        XCTAssertFalse(draft.isDirty)
        XCTAssertFalse(draft.hasPendingSave)
    }

    @MainActor
    func testDebouncedPreferenceDraftRevertingToBaselineCancelsPendingSaveWithoutCommit() async throws {
        var commits: [String] = []
        let draft = DebouncedPreferenceDraft(
            initialValue: "original",
            debounceInterval: .milliseconds(40)
        ) { value in
            commits.append(value)
        }

        draft.stage("edited")
        XCTAssertTrue(draft.isDirty)
        XCTAssertTrue(draft.hasPendingSave)

        draft.stage("original")
        XCTAssertEqual(draft.value, "original")
        XCTAssertFalse(draft.isDirty)
        XCTAssertFalse(draft.hasPendingSave)

        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(commits.isEmpty, "Reverting back to baseline before debounce fires must not write")
    }

    @MainActor
    func testDebouncedPreferenceDraftGatesExternalSyncWhileEditingAndAdoptsWhenClean() async throws {
        var commits: [String] = []
        let draft = DebouncedPreferenceDraft(
            initialValue: "v0",
            debounceInterval: .milliseconds(50)
        ) { value in
            commits.append(value)
        }

        draft.syncExternal("v1")
        XCTAssertEqual(draft.value, "v1")
        XCTAssertFalse(draft.isDirty)
        XCTAssertFalse(draft.hasPendingSave)

        draft.stage("user-typing")
        draft.syncExternal("external-other")
        XCTAssertEqual(draft.value, "user-typing", "External updates must not clobber active edits")
        XCTAssertTrue(draft.isDirty)
        XCTAssertTrue(draft.hasPendingSave)

        let deadline = Date().addingTimeInterval(0.6)
        while commits.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(commits, ["user-typing"])
        XCTAssertFalse(draft.isDirty)

        draft.stage("converged")
        XCTAssertTrue(draft.hasPendingSave)
        draft.syncExternal("converged")
        XCTAssertEqual(draft.value, "converged")
        XCTAssertFalse(draft.isDirty)
        XCTAssertFalse(draft.hasPendingSave)

        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(commits, ["user-typing"], "Matching external sync must cancel redundant pending commit")

        draft.stage("draft-a")
        draft.syncExternal("external-x")
        draft.stage("converged")
        XCTAssertTrue(draft.isDirty)
        XCTAssertTrue(draft.flush())
        XCTAssertEqual(commits, ["user-typing", "converged"])
    }

    @MainActor
    func testDebouncedPreferenceDraftImmediateFlushAndCommitAreIdempotent() async throws {
        struct Pair: Equatable {
            var title: String
            var count: Int
        }

        var commits: [Pair] = []
        let draft = DebouncedPreferenceDraft(
            initialValue: Pair(title: "Init", count: 1),
            debounceInterval: .seconds(30)
        ) { value in
            commits.append(value)
        }

        draft.stagedBinding(\.title).wrappedValue = "Edited"
        XCTAssertEqual(draft.value.title, "Edited")
        XCTAssertTrue(draft.isDirty)
        XCTAssertTrue(draft.hasPendingSave)

        XCTAssertTrue(draft.flush())
        XCTAssertEqual(commits, [Pair(title: "Edited", count: 1)])
        XCTAssertFalse(draft.isDirty)
        XCTAssertFalse(draft.hasPendingSave)

        XCTAssertFalse(draft.flush())
        XCTAssertEqual(commits.count, 1)

        draft.stage { $0.title = "Combined" }
        draft.committedBinding(\.count).wrappedValue = 5
        XCTAssertEqual(commits, [
            Pair(title: "Edited", count: 1),
            Pair(title: "Combined", count: 5)
        ])
        XCTAssertFalse(draft.isDirty)
        XCTAssertFalse(draft.hasPendingSave)

        draft.stage { $0.title = "Uncommitted" }
        draft.discard()
        XCTAssertEqual(draft.value, Pair(title: "Combined", count: 5))
        XCTAssertFalse(draft.isDirty)
        XCTAssertFalse(draft.hasPendingSave)

        draft.stage { $0.title = "PendingReset" }
        draft.reset(to: Pair(title: "Default", count: 0))
        XCTAssertEqual(draft.value, Pair(title: "Default", count: 0))
        XCTAssertFalse(draft.isDirty)
        XCTAssertFalse(draft.hasPendingSave)
        XCTAssertEqual(commits.count, 2)
    }

    @MainActor
    func testDebouncedPreferenceDraftCancelsPendingSaveOnDeinit() async throws {
        var commits: [Int] = []
        weak var weakDraft: DebouncedPreferenceDraft<Int>?

        do {
            let draft = DebouncedPreferenceDraft(
                initialValue: 0,
                debounceInterval: .milliseconds(45)
            ) { value in
                commits.append(value)
            }
            weakDraft = draft
            draft.stage(42)
            XCTAssertTrue(draft.hasPendingSave)
        }

        XCTAssertNil(weakDraft, "Pending debounce task must not strongly retain DebouncedPreferenceDraft")

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(commits.isEmpty, "Deallocated draft must cancel its pending save task and never commit")
    }

    // MARK: - DeckKeyCode / Made90Key 97-Key Wire Bijection

    func testDeckKeyCodeAndPreferencesLegacyMade90KeyJSONRoundTrip() throws {
        let legacyJSON = """
        {
          "ambientEnabled": true,
          "anchors": [
            {
              "id": "11111111-2222-3333-4444-555555555555",
              "label": "LegacyIntAnchor",
              "made90IndicatorKey": 82,
              "made90IndicatorMode": "explicit",
              "target": {
                "kind": "workspace",
                "path": "/tmp/legacy-repo",
                "preferredHost": "codexDesktop"
              }
            },
            {
              "id": "22222222-3333-4444-5555-666666666666",
              "label": "StringIdentifierAnchor",
              "made90IndicatorKey": "f12",
              "made90IndicatorMode": "explicit",
              "target": {
                "kind": "workspace",
                "path": "/tmp/string-repo",
                "preferredHost": "vscode"
              }
            },
            {
              "id": "33333333-4444-5555-6666-777777777777",
              "label": "DisabledAnchor",
              "made90IndicatorMode": "disabled",
              "target": {
                "kind": "session",
                "sessionId": "claude:s1",
                "titleHint": "Pinned"
              }
            }
          ],
          "hotkeyBindings": {
            "attentionQueueIndicatorKey": 94,
            "attentionQueueIndicatorMode": "explicit",
            "t3Commands": {},
            "t3Sidebar": {}
          },
          "lighting": {
            "keyMatrixBackgroundColor": "0A0E14",
            "keyMatrixEnabled": true
          },
          "projects": []
        }
        """

        let decoded = try JSONDecoder().decode(DeckPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.hotkeyBindings.attentionQueueIndicatorMode, .explicit(.numpad0))
        XCTAssertEqual(decoded.hotkeyBindings.attentionQueueIndicatorKey, .numpad0)
        XCTAssertEqual(decoded.hotkeyBindings.resolvedAttentionIndicatorKey, .numpad0)

        let intAnchor = try XCTUnwrap(decoded.anchors.first { $0.label == "LegacyIntAnchor" })
        XCTAssertEqual(intAnchor.indicatorKeyMode, .explicit(.numpad1))
        XCTAssertEqual(intAnchor.indicatorKey, .numpad1)
        XCTAssertEqual(intAnchor.resolvedKeyCode, .numpad1)
        XCTAssertEqual(intAnchor.resolvedMade90Key, .numpad1)

        let stringAnchor = try XCTUnwrap(decoded.anchors.first { $0.label == "StringIdentifierAnchor" })
        XCTAssertEqual(stringAnchor.indicatorKeyMode, .explicit(.f12))
        XCTAssertEqual(stringAnchor.resolvedMade90Key, .f12)

        let disabledAnchor = try XCTUnwrap(decoded.anchors.first { $0.label == "DisabledAnchor" })
        XCTAssertEqual(disabledAnchor.indicatorKeyMode, .disabled)
        XCTAssertNil(disabledAnchor.resolvedKeyCode)

        XCTAssertEqual(decoded.lighting.resolvedKeyMatrixBackgroundColor, DeckColor(r: 0x0A, g: 0x0E, b: 0x14))

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let reencoded = try encoder.encode(decoded)
        let rootObject = try XCTUnwrap(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        let bindingsObject = try XCTUnwrap(rootObject["hotkeyBindings"] as? [String: Any])
        XCTAssertEqual(bindingsObject["attentionQueueIndicatorKey"] as? Int, Made90Key.numpad0.rawValue)
        XCTAssertEqual(bindingsObject["attentionQueueIndicatorMode"] as? String, "explicit")

        let anchorsArray = try XCTUnwrap(rootObject["anchors"] as? [[String: Any]])
        let encodedIntAnchor = try XCTUnwrap(anchorsArray.first { ($0["label"] as? String) == "LegacyIntAnchor" })
        XCTAssertEqual(encodedIntAnchor["made90IndicatorKey"] as? Int, Made90Key.numpad1.rawValue)
        let encodedStringAnchor = try XCTUnwrap(anchorsArray.first { ($0["label"] as? String) == "StringIdentifierAnchor" })
        XCTAssertEqual(encodedStringAnchor["made90IndicatorKey"] as? Int, Made90Key.f12.rawValue)

        let encodedKeyData = try JSONEncoder().encode(DeckKeyCode.numpad1)
        let decodedLegacyMade90Key = try JSONDecoder().decode(Made90Key.self, from: encodedKeyData)
        XCTAssertEqual(decodedLegacyMade90Key, .numpad1)
    }

    func testDeckKeyCodeAndMade90KeyExhaustive97KeyBijection() throws {
        XCTAssertEqual(DeckKeyCode.allCases.count, 97)
        XCTAssertEqual(Made90Key.allCases.count, 97)

        for made90Key in Made90Key.allCases {
            let domainKey = try XCTUnwrap(DeckKeyCode(rawValue: made90Key.rawValue))
            XCTAssertEqual(DeckKeyCode(made90Key), domainKey)
            XCTAssertEqual(domainKey.made90Key, made90Key)
            XCTAssertEqual(domainKey.made90LEDIndex, made90Key.ledIndex)
            XCTAssertEqual(domainKey.identifier, made90Key.identifier)
            XCTAssertEqual(domainKey.legend, made90Key.legend)
            XCTAssertEqual(domainKey.defaultMacVirtualKeyCode, made90Key.defaultMacVirtualKeyCode)
            XCTAssertEqual(DeckKeyCode(identifier: made90Key.identifier), domainKey)

            if let vk = made90Key.defaultMacVirtualKeyCode {
                XCTAssertEqual(
                    DeckKeyCode.defaultLogicalKey(forMacVirtualKeyCode: vk)?.made90Key,
                    Made90Key.defaultPhysicalKey(forMacVirtualKeyCode: vk)
                )
            }
        }
        XCTAssertEqual(
            DeckKeyCode.defaultLogicalKey(forMacVirtualKeyCode: 0x3D)?.made90Key,
            Made90Key.defaultPhysicalKey(forMacVirtualKeyCode: 0x3D)
        )
    }
}
