@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import XCTest

final class MenuBarLightTests: XCTestCase {
    func testMenuBarIconAndScreenLightStripAreIndependentAndMigrateLegacyLightBarStyle() throws {
        let original = DeckPreferences.initial(project: nil)
        XCTAssertTrue(original.menuBarIconEnabled)
        XCTAssertEqual(original.menuBarStyle, .smartCount)
        XCTAssertFalse(original.menuBarLightEnabled)
        XCTAssertEqual(original.menuBarLightDisplayTarget, .primary)

        // All four combinations of (menuBarIconEnabled, menuBarLightEnabled) persist cleanly.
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

        // Legacy v0.3.x JSON with `"menuBarStyle": "lightBar"` and omitted `menuBarIconEnabled`/`menuBarLightEnabled`
        // migrates seamlessly to menuBarIconEnabled=true, menuBarStyle=.smartCount, menuBarLightEnabled=true.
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

        // Search entries remain discoverable for both the menu bar icon and the separate light strip settings.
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
        // Legacy JSON without `menuBarLighting` migrates seamlessly from `lighting`.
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

        // Editing menuBarLighting leaves MADE90 lighting untouched, and vice versa.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentdeck-menubar-light-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefStore = PreferenceStore(url: dir.appendingPathComponent("preferences.json"))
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

        // Snapshot routes menuBarLighting to MenuBarLight even when MADE90 ambientEnabled is false and icon is hidden.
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

    func testLightAndMenuCountFollowConfiguredLightingPriorityOrder() {
        // Default priority puts unseen finished (green) above working (blue) so completed
        // sessions alert immediately even while another session is still running.
        let defaultSig = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
            sessions: [], attentionQueue: [], waitingInputCount: 0, unseenErrorCount: 0,
            workingCount: 3, unseenFinishedCount: 2, menuBarStyle: .smartCount, menuBarLightEnabled: true, lighting: .standard
        ))
        XCTAssertEqual(StatusBarIconSurface.tone(for: defaultSig), .finished)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: defaultSig), " 2")
        XCTAssertEqual(defaultSig.lightBar?.rule, AmbientLightingConfig.standard.rule(for: .finished))

        // After the finished sessions are read, the light and count fall back to working (blue).
        let afterReadSig = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
            sessions: [], attentionQueue: [], waitingInputCount: 0, unseenErrorCount: 0,
            workingCount: 3, unseenFinishedCount: 0, menuBarStyle: .smartCount, menuBarLightEnabled: true, lighting: .standard
        ))
        XCTAssertEqual(StatusBarIconSurface.tone(for: afterReadSig), .running)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: afterReadSig), " 3")
        XCTAssertEqual(afterReadSig.lightBar?.rule, AmbientLightingConfig.standard.rule(for: .working))

        // Customizing lighting.priorityOrder controls both the badge count and light strip in sync.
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
        // Disabling MADE90 ambientEnabled does NOT turn off the independent Mac menu bar light bar.
        XCTAssertNotNil(status(enabled: false).lightBar)
        var config = AmbientLightingConfig.standard
        config.rules[AmbientStateKey.working.rawValue]?.enabled = false
        XCTAssertNil(status(config: config).lightBar)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: status(config: config)), " 1")
        XCTAssertNotNil(status().lightBar)
        XCTAssertEqual(status().lightBar, status(running: 2).lightBar)
    }

    private func frames(
        screens: [(frame: NSRect, visible: NSRect)], separateSpaces: Bool, menuBarVisible: Bool,
        target: ScreenLightDisplayTarget = .all
    ) -> [NSRect] {
        let displays = screens.enumerated().map { index, screen in
            ConnectedDisplayInfo(
                id: "screen-\(index)", displayID: UInt32(index + 1), name: "显示器 \(index + 1)",
                frame: screen.frame, visibleFrame: screen.visible,
                isPrimary: index == 0, isBuiltIn: false, positionLabel: nil
            )
        }
        let environment = ScreenEnvironment(
            displays: displays, screensHaveSeparateSpaces: separateSpaces, menuBarVisible: menuBarVisible
        )
        return ScreenLightLayout(environment: environment, selection: target).frames
    }

    @MainActor
    func testTopLightUses24PointsAcrossTheFullScreenWidthRegardlessOfMenuBarHeight() {
        let laptop = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        let work = NSRect(x: 0, y: 58, width: 1728, height: 1026)
        let external = NSRect(x: -1920, y: -120, width: 1920, height: 1080)
        let leftDock = NSRect(x: -1850, y: -120, width: 1850, height: 1056)
        for available in [leftDock, external] {
            XCTAssertEqual(frames(
                screens: [(laptop, work), (external, available)], separateSpaces: true, menuBarVisible: true
            ), [NSRect(x: 0, y: 1093, width: 1728, height: 24), NSRect(x: -1920, y: 936, width: 1920, height: 24)])
        }
        XCTAssertNil(MenuBarLightController.frame(screen: .zero))
    }

    @MainActor
    func testIndependentDisplaysKeepBothStripsWhenEitherMenuBarIsHidden() {
        let main = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        let above = NSRect(x: -180, y: 1117, width: 2560, height: 1440)
        let mainWork = NSRect(x: 0, y: 0, width: 1728, height: 1084)
        let aboveWork = NSRect(x: -180, y: 1117, width: 2560, height: 1416)
        let mainBar = NSRect(x: 0, y: 1093, width: 1728, height: 24)
        let aboveBar = NSRect(x: -180, y: 2533, width: 2560, height: 24)

        XCTAssertEqual(frames(
            screens: [(main, mainWork), (above, aboveWork)], separateSpaces: true, menuBarVisible: true
        ), [mainBar, aboveBar])
        XCTAssertEqual(frames(
            screens: [(main, main), (above, aboveWork)], separateSpaces: true, menuBarVisible: false
        ), [mainBar, aboveBar])
        XCTAssertEqual(frames(
            screens: [(main, mainWork), (above, above)], separateSpaces: true, menuBarVisible: true
        ), [mainBar, aboveBar])
        XCTAssertEqual(frames(
            screens: [(main, main), (above, above)], separateSpaces: true, menuBarVisible: false
        ), [mainBar, aboveBar])
    }

    @MainActor
    func testSharedSpacesIncludeAllScreensAndMirrorsDoNotDuplicateTheLight() {
        let laptop = (NSRect(x: 0, y: 0, width: 1728, height: 1117), NSRect(x: 0, y: 0, width: 1728, height: 1084))
        let external = (NSRect(x: -1920, y: 0, width: 1920, height: 1080), NSRect(x: -1920, y: 0, width: 1920, height: 1056))
        let laptopBar = NSRect(x: 0, y: 1093, width: 1728, height: 24)
        let externalBar = NSRect(x: -1920, y: 1056, width: 1920, height: 24)
        XCTAssertEqual(frames(
            screens: [laptop, laptop], separateSpaces: true, menuBarVisible: true
        ), [laptopBar])
        XCTAssertEqual(frames(
            screens: [laptop, external], separateSpaces: false, menuBarVisible: true
        ), [laptopBar, externalBar])
        XCTAssertEqual(frames(
            screens: [external, laptop], separateSpaces: false, menuBarVisible: false
        ), [externalBar, laptopBar])
        XCTAssertEqual(frames(
            screens: [laptop], separateSpaces: true, menuBarVisible: false
        ), [laptopBar])
    }

    func testMultiScreenDisplayTargetFiltersSpecificScreensAllScreensAndNormalizes() throws {
        let primary = (
            NSRect(x: 0, y: 0, width: 1728, height: 1117),
            NSRect(x: 0, y: 0, width: 1728, height: 1084)
        )
        let leftExternal = (
            NSRect(x: -2560, y: 0, width: 2560, height: 1440),
            NSRect(x: -2560, y: 0, width: 2560, height: 1416)
        )
        let rightExternal = (
            NSRect(x: 1728, y: 0, width: 2560, height: 1440),
            NSRect(x: 1728, y: 0, width: 2560, height: 1416)
        )
        let primaryBar = NSRect(x: 0, y: 1093, width: 1728, height: 24)
        let leftBar = NSRect(x: -2560, y: 1416, width: 2560, height: 24)
        let rightBar = NSRect(x: 1728, y: 1416, width: 2560, height: 24)
        let screens = [primary, leftExternal, rightExternal]

        // .all displays on all 3 screens
        XCTAssertEqual(
            frames(screens: screens, separateSpaces: true, menuBarVisible: true, target: .all),
            [primaryBar, leftBar, rightBar]
        )

        // .specific with 1 external display shows only on that display
        let onlyRight = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["screen-2"])
        XCTAssertEqual(
            frames(screens: screens, separateSpaces: true, menuBarVisible: true, target: onlyRight),
            [rightBar]
        )

        // .specific with a subset (2 of 3) displays only on the selected pair
        let pair = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["screen-0", "screen-1"])
        XCTAssertEqual(
            frames(screens: screens, separateSpaces: true, menuBarVisible: true, target: pair),
            [primaryBar, leftBar]
        )

        // With every chosen display disconnected, only the primary takes over.
        let unplugged = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["UUID-HOME-TV"])
        XCTAssertEqual(
            frames(screens: screens, separateSpaces: true, menuBarVisible: true, target: unplugged),
            [primaryBar]
        )

        // Clearing the last selection returns to the primary display.
        let noneSelected = ScreenLightDisplayTarget(mode: .specific, displayIDs: [])
        XCTAssertEqual(
            frames(screens: screens, separateSpaces: true, menuBarVisible: true, target: noneSelected),
            [primaryBar]
        )

        // A display without its own menu bar can be selected alone or as part of a group.
        XCTAssertEqual(
            frames(screens: screens, separateSpaces: false, menuBarVisible: true, target: onlyRight),
            [rightBar]
        )
        XCTAssertEqual(
            frames(screens: screens, separateSpaces: false, menuBarVisible: true, target: pair),
            [primaryBar, leftBar]
        )

        // Normalization deduplicates IDs, trims whitespace, prunes orphan names, and round-trips through JSON.
        let messy = ScreenLightDisplayTarget(
            mode: .specific,
            displayIDs: [" UUID-A ", "", "UUID-A", "UUID-B"],
            displayNames: ["UUID-A": " Studio Display ", "UUID-ORPHAN": "Old Monitor", "UUID-B": "   "]
        ).normalized()
        XCTAssertEqual(messy.displayIDs, ["UUID-A", "UUID-B"])
        XCTAssertEqual(messy.displayNames, ["UUID-A": "Studio Display"])

        let encoded = try JSONEncoder().encode(messy)
        XCTAssertEqual(try JSONDecoder().decode(ScreenLightDisplayTarget.self, from: encoded), messy)

        // Position labels disambiguate identical display names spatially.
        let horizontalLabels = ScreenDisplayIdentity.positionLabels(for: [
            ("DELL U2723QE", NSRect(x: 1920, y: 0, width: 1920, height: 1080)),
            ("Built-in Retina Display", NSRect(x: 0, y: 0, width: 1728, height: 1117)),
            ("DELL U2723QE", NSRect(x: -1920, y: 0, width: 1920, height: 1080))
        ])
        XCTAssertEqual(horizontalLabels, ["右侧", nil, "左侧"])

        let verticalLabels = ScreenDisplayIdentity.positionLabels(for: [
            ("LG UltraFine", NSRect(x: 0, y: 0, width: 2560, height: 1440)),
            ("LG UltraFine", NSRect(x: 0, y: 1440, width: 2560, height: 1440))
        ])
        XCTAssertEqual(verticalLabels, ["下方", "上方"])
    }

    @MainActor
    func testStatusBarIconHonorsOrthogonalStyleAndMenuBarControllerTogglesStatusItemVisibility() {
        _ = NSApplication.shared

        // Status icon style operates independently of whether the screen light bar is active.
        let smartCountWithLight = MenuBarStatusSignature(
            running: 3, pending: 0, errors: 0, hasSyncError: false,
            iconEnabled: true, style: .smartCount, lightBarEnabled: true, ambientActive: false
        )
        XCTAssertFalse(StatusBarIconSurface.makeIcon(for: smartCountWithLight, lightVisible: true).isTemplate)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: smartCountWithLight), " 3")

        let iconOnlyWithLight = MenuBarStatusSignature(
            running: 3, pending: 0, errors: 0, hasSyncError: false,
            iconEnabled: true, style: .iconOnly, lightBarEnabled: true, ambientActive: false
        )
        XCTAssertTrue(StatusBarIconSurface.makeIcon(for: iconOnlyWithLight, lightVisible: true).isTemplate)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: iconOnlyWithLight), "")

        let warning = MenuBarStatusSignature(
            running: 0, pending: 0, errors: 0, hasSyncError: true,
            iconEnabled: true, style: .smartCount, lightBarEnabled: true, ambientActive: false
        )
        XCTAssertNil(warning.lightBar)
        XCTAssertFalse(StatusBarIconSurface.makeIcon(for: warning).isTemplate)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: warning), "")

        // MenuBarController hides/shows NSStatusItem cleanly while keeping screen light strip independent.
        var prefs = DeckPreferences(projects: [])
        prefs.menuBarIconEnabled = false
        prefs.menuBarLightEnabled = true
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let controller = MenuBarController(
            store: store,
            permissions: DeckPermissionsMonitor(
                initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                signingStatus: .adHoc
            ),
            updater: AppUpdater.live(onTerminateForInstall: {}),
            actions: .init(
                openDashboard: {},
                openQuickSwitcher: {},
                inspectSession: { _ in },
                prepareCommand: { _, _ in },
                openSettings: { _, _ in },
                openUpdates: { _ in },
                quit: {}
            )
        )
        defer { controller.shutdown() }

        XCTAssertFalse(controller.isStatusItemVisible, "Status item must start hidden when menuBarIconEnabled is false")
        controller.openPanel()
        XCTAssertFalse(controller.isPanelVisible, "Opening popover must safely no-op while status item is hidden")

        XCTAssertTrue(store.edit(.menuBarIconEnabled(true)))
        XCTAssertTrue(controller.isStatusItemVisible, "Enabling menuBarIconEnabled must reveal NSStatusItem")

        XCTAssertTrue(store.edit(.menuBarIconEnabled(false)))
        XCTAssertFalse(controller.isStatusItemVisible, "Disabling menuBarIconEnabled must hide NSStatusItem again")
    }

    @MainActor
    func testFullHeightMenuBarLightUsesLighterOverlayBeforeMacOS26() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 100, width: 900, height: 24)
        let light = try XCTUnwrap(MenuBarLight(tone: .running, lighting: .standard))
        let behindMenu = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
        let overlay: [CGFloat] = [0.60, 0.35, 0.20, 0.05]
        let backdrop: [CGFloat] = [0.94, 0.72, 0.46, 0.08]
        let cases: [(Int, NSWindow.Level, [CGFloat])] = [
            (14, .statusBar, overlay), (15, .statusBar, overlay),
            (26, behindMenu, backdrop), (27, behindMenu, backdrop)
        ]
        for (version, level, alphas) in cases {
            let panel = MenuBarLightPanel(frame: frame, macOSMajorVersion: version)
            XCTAssertEqual(panel.animationBehavior, .none, "窗口应从第一帧起占满屏宽，动画仅作用于灯效图层")
            panel.display(light, reduceMotion: false)
            XCTAssertEqual(panel.level, level, "macOS \(version)")
            XCTAssertTrue(panel.ignoresMouseEvents)
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertFalse(panel.canBecomeMain)
            XCTAssertEqual(panel.frame, frame)
            let band = try XCTUnwrap(panel.contentView?.layer?.sublayers?.first as? CAGradientLayer)
            XCTAssertEqual(band.frame, NSRect(origin: .zero, size: frame.size))
            XCTAssertEqual(band.startPoint, CGPoint(x: 0.5, y: 1))
            XCTAssertEqual(band.endPoint, CGPoint(x: 0.5, y: 0))
            XCTAssertEqual(band.locations, [0, 0.14, 0.55, 1])
            let colors = try XCTUnwrap(band.colors as? [CGColor])
            XCTAssertEqual(colors.count, alphas.count)
            for (color, alpha) in zip(colors, alphas) {
                XCTAssertEqual(color.alpha, alpha, accuracy: 0.001, "macOS \(version)")
            }
        }
    }

    @MainActor
    func testPanelLeavesMenuInputAloneAndHonorsReduceMotion() throws {
        _ = NSApplication.shared
        let panel = MenuBarLightPanel(frame: NSRect(x: 0, y: 100, width: 900, height: 24))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertFalse(panel.isOpaque)
        if #available(macOS 26, *) {
            XCTAssertLessThan(panel.level.rawValue, NSWindow.Level.mainMenu.rawValue)
        } else {
            XCTAssertEqual(panel.level, .statusBar)
        }
        XCTAssertTrue(panel.collectionBehavior.contains(.ignoresCycle))
        XCTAssertTrue(panel.collectionBehavior.contains([.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary]))
        XCTAssertFalse(panel.collectionBehavior.contains(.fullScreenNone))
        let light = try XCTUnwrap(MenuBarLight(tone: .running, lighting: .standard))
        panel.display(light, reduceMotion: false)
        let band = try XCTUnwrap(panel.contentView?.layer?.sublayers?.first as? CAGradientLayer)
        XCTAssertNotNil(band.mask?.sublayers?.first?.animation(forKey: "sweep"))
        let error = try XCTUnwrap(MenuBarLight(tone: .error, lighting: .standard))
        panel.display(error, reduceMotion: false)
        XCTAssertNil(band.mask)
        XCTAssertEqual(band.animation(forKey: "pulse")?.repeatCount, Float(error.rule.flashCount))
        panel.display(light, reduceMotion: true)
        XCTAssertNil(band.mask)
        XCTAssertTrue(band.animationKeys()?.isEmpty ?? true)
        XCTAssertGreaterThan(band.opacity, 0)
    }

    @MainActor
    func testOpticalLightBarNSViewRunsPureGPUAnimationsWithoutTimersAndSwitchesToDirectFrameStreaming() {
        let view = OpticalLightBarNSView(frame: NSRect(x: 0, y: 0, width: 420, height: 15))
        view.layoutSubtreeIfNeeded()

        let live = AmbientLiveState()
        let preview = LocalAmbientPreviewModel()
        let project = DeckProject(path: "/tmp/gpu-bar")
        let working = DeckSession(sessionId: "w1", state: .working, title: "Working", project: project)
        let activity = AmbientActivity([working])

        // 1. Steady-state local animation runs on GPU CALayer with ZERO LocalAmbientPreviewModel timers!
        view.configure(
            live: live,
            hasHardwareFrame: false,
            activity: activity,
            config: .standard,
            ambientEnabled: true,
            fallbackHex: "2484FF",
            localPreview: preview,
            windowVisible: true,
            barHeight: 9,
            cornerRadius: 5,
            showFallbackLabel: false,
            showBezel: true,
            ambientGlow: true
        )
        XCTAssertEqual(view.activeRenderMode, .gpuAmbient)
        XCTAssertTrue(view.hasActiveGPUAnimation, "Working pingPong must run via Core Animation on GPU")
        XCTAssertFalse(preview.hasActiveTimer, "previewOnly local preview must not start a steady-state CPU timer")
        XCTAssertFalse(view.hasHardwareFrameSubscription)

        // 2. Hiding the window immediately stops GPU animations and enters static hidden mode.
        view.configure(
            live: live,
            hasHardwareFrame: false,
            activity: activity,
            config: .standard,
            ambientEnabled: true,
            fallbackHex: "2484FF",
            localPreview: preview,
            windowVisible: false,
            barHeight: 9,
            cornerRadius: 5,
            showFallbackLabel: false,
            showBezel: true,
            ambientGlow: true
        )
        XCTAssertEqual(view.activeRenderMode, .hiddenStatic)
        XCTAssertFalse(view.hasActiveGPUAnimation, "Hiding the window must stop GPU animations")
        XCTAssertFalse(preview.hasActiveTimer)

        // 3. Re-showing and triggering an explicit transition demo streams frames directly to CALayer,
        //    then returns cleanly to GPU mode when the preview ends.
        view.configure(
            live: live,
            hasHardwareFrame: false,
            activity: activity,
            config: .standard,
            ambientEnabled: true,
            fallbackHex: "2484FF",
            localPreview: preview,
            windowVisible: true,
            barHeight: 36,
            cornerRadius: 9,
            showFallbackLabel: true,
            showBezel: false,
            ambientGlow: true
        )
        preview.trigger(.state(.waitingInput), config: .standard)
        XCTAssertTrue(preview.isPreviewActive)
        XCTAssertTrue(preview.hasActiveTimer)
        XCTAssertEqual(view.activeRenderMode, .localPreviewDemo)
        XCTAssertTrue(view.hasLocalPreviewSubscription)

        // 4. Hardware frames subscribe directly to live.frame.$rgb without emitting low-frequency status churn.
        let hwRGB = [UInt8](repeating: 0x60, count: Made90LightbarRowGeometry.totalLEDs * 3)
        live.update(AmbientLiveSnapshot(rgb: hwRGB, label: "工作中 · 左右往返", hardwareActive: true))
        view.configure(
            live: live,
            hasHardwareFrame: true,
            activity: activity,
            config: .standard,
            ambientEnabled: true,
            fallbackHex: "2484FF",
            localPreview: preview,
            windowVisible: true,
            barHeight: 36,
            cornerRadius: 9,
            showFallbackLabel: true,
            showBezel: false,
            ambientGlow: true
        )
        XCTAssertEqual(view.activeRenderMode, .hardwareFrames)
        XCTAssertTrue(view.hasHardwareFrameSubscription)
        XCTAssertFalse(preview.hasActiveTimer, "Hardware mirroring must stop local preview timers")

        // 5. Minimal steady style needs neither GPU animation nor CPU timer.
        view.configure(
            live: live,
            hasHardwareFrame: false,
            activity: activity,
            config: .minimal,
            ambientEnabled: true,
            fallbackHex: "2484FF",
            localPreview: nil,
            windowVisible: true,
            barHeight: 9,
            cornerRadius: 5,
            showFallbackLabel: false,
            showBezel: true,
            ambientGlow: true
        )
        XCTAssertEqual(view.activeRenderMode, .gpuAmbient)
        XCTAssertFalse(view.hasActiveGPUAnimation, "Steady style must not attach continuous CAAnimations")
    }
}
