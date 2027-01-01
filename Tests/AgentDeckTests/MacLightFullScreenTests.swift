@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import XCTest

extension MacLightDisplayFixture {
    // Quartz uses the primary display's top left as its origin. B extends 100 pt above A.
    static let windowA = window(CGRect(x: 0, y: 0, width: 900, height: 700), number: 1)
    static let windowB = window(CGRect(x: 900, y: -100, width: 1200, height: 800), number: 2)
    static let backdropLayer = Int(CGWindowLevelForKey(.desktopWindow)) + 1
    static let backdropA = window(CGRect(x: 0, y: 0, width: 900, height: 700),
                                  layer: backdropLayer, owner: windowManagerPID, number: 80)
    static let backdropB = window(CGRect(x: 900, y: -100, width: 1200, height: 800),
                                  layer: backdropLayer, owner: windowManagerPID, number: 81)

    fileprivate func checkWindows(_ rows: [NSDictionary]?, _ expected: [NSRect], line: UInt = #line) {
        screens.windows = rows
        inventory.refresh()
        XCTAssertEqual(visibleFrames, expected, line: line)
    }

    static func window(_ bounds: CGRect, layer: Int = 0, alpha: Double = 1, onScreen: Bool = true,
                       owner: pid_t = 42, number: CGWindowID = 3) -> NSDictionary {
        [
            kCGWindowOwnerPID as String: owner,
            kCGWindowNumber as String: number,
            kCGWindowBounds as String: bounds.dictionaryRepresentation,
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowIsOnscreen as String: onScreen
        ]
    }
}

@MainActor
extension SettingsConsolidationAndFocusTests {
    func testMacLightDetectsAnotherAppsFullScreenSpaceWithoutPresentationFlag() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = .all
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        let screens = fixture.screens
        screens.fullScreen = false
        screens.environment.displays.append(MacLightDisplayFixture.external)
        screens.environment.displays[0].safeAreaTop = 28
        fixture.startWork()
        let a = MacLightDisplayFixture.builtInBar
        let b = MacLightDisplayFixture.externalBar
        let inset = MacLightDisplayFixture.window(CGRect(x: 0, y: 28, width: 900, height: 672), owner: 43)
        let external = MacLightDisplayFixture.windowB
        let aSpace = MacLightDisplayFixture.backdropA
        let bSpace = MacLightDisplayFixture.backdropB
        fixture.checkWindows([external, inset], [a, b])
        fixture.checkWindows([external, inset, bSpace], [a])
        screens.frontmostPID = 43
        fixture.checkWindows([inset, external, bSpace], [a])
        fixture.checkWindows(nil, [a])
        fixture.checkWindows([inset, external, aSpace, bSpace], [])
        fixture.checkWindows([inset, external, aSpace], [b])
        fixture.checkWindows([inset, external], [a, b])
        fixture.checkWindows([external, aSpace], [a, b])
        let unrelated = MacLightDisplayFixture.window(
            CGRect(x: 900, y: -100, width: 1200, height: 800),
            layer: MacLightDisplayFixture.backdropLayer, owner: 44
        )
        fixture.checkWindows([external, unrelated], [a, b])

        // Both signals confirmed B. Its window can still fill the desktop after
        // leaving full screen while the user works on A.
        screens.frontmostPID = 42
        screens.fullScreen = true
        fixture.checkWindows([external, bSpace], [a])
        screens.frontmostPID = 43
        screens.fullScreen = false
        fixture.checkWindows([inset, external, bSpace], [a])
        fixture.checkWindows([inset, external], [a, b])
    }

    func testMacLightTrialStaysOnSelectedScreenWhenAnotherAppExitsFullScreen() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = false
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["B"])
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        let clock = TestReminderClock()
        let store = fixture.settings.store
        store.reminderClock = clock
        let screens = fixture.screens
        screens.environment.displays.append(MacLightDisplayFixture.external)
        screens.fullScreen = false
        screens.windows = [MacLightDisplayFixture.windowB, MacLightDisplayFixture.backdropB]
        store.previewMenuBarLight(.working)
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertEqual(fixture.inventory.status(for: MacLightDisplayFixture.external, isLightEnabled: false),
                       .fullScreenHidden)
        clock.advance(by: 1)
        screens.windows = [MacLightDisplayFixture.windowB]
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
        clock.advance(by: 2)
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertFalse(store.preferences.menuBarLightEnabled)
        XCTAssertEqual(store.preferences.menuBarLightDisplayTarget.displayIDs, ["B"])
    }

    func testMacLightHidesBackgroundPresentationWhenSwitchOrTrialStartsOnOtherScreen() throws {
        for trial in [false, true] {
            var preferences = DeckPreferences(projects: [])
            preferences.menuBarLightDisplayTarget = .all
            preferences.menuBarLightEnabled = !trial
            preferences.menuBarLightHideInFullScreen = trial
            let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
            defer { fixture.shutdown() }
            fixture.startWork()
            let screens = fixture.screens
            screens.environment.displays.append(MacLightDisplayFixture.external)
            screens.windows = [MacLightDisplayFixture.windowB]
            fixture.inventory.refresh()
            let a = MacLightDisplayFixture.builtInBar
            let both = [a, MacLightDisplayFixture.externalBar]
            XCTAssertEqual(fixture.visibleFrames, trial ? [] : both)

            // Clicking Settings on A changes the frontmost process, but B is still presenting.
            screens.frontmostPID = 43
            screens.fullScreen = false
            fixture.inventory.refresh()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press(trial ? "在选中屏幕试灯" : "全屏时隐藏灯带")
            XCTAssertEqual(fixture.visibleFrames, [a])
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：全屏已隐藏"))
            screens.windows = []
            fixture.inventory.refresh()
            XCTAssertEqual(fixture.visibleFrames, both)
        }
    }

    func testMacLightRemembersPresentationStartedWhileTransparencyWasReduced() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = .all
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        fixture.startWork()
        let screens = fixture.screens
        screens.environment.displays.append(MacLightDisplayFixture.external)
        screens.environment.reduceTransparency = true
        screens.windows = [MacLightDisplayFixture.windowB]
        fixture.inventory.refresh()
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        screens.frontmostPID = 43
        screens.fullScreen = false
        fixture.inventory.refresh()
        screens.environment.reduceTransparency = false
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
    }

    func testMacLightRevalidatesBackgroundPresentationAfterIncompleteSample() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = .all
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        fixture.startWork()
        let screens = fixture.screens
        let a = MacLightDisplayFixture.builtInBar
        let both = [a, MacLightDisplayFixture.externalBar]
        screens.environment.displays.append(MacLightDisplayFixture.external)
        screens.windows = [MacLightDisplayFixture.windowB]
        fixture.inventory.refresh()
        screens.frontmostPID = 43
        screens.fullScreen = false
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])

        screens.windows = nil
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])
        screens.windows = [MacLightDisplayFixture.windowB]
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])
        screens.environment.displays.removeFirst()
        fixture.inventory.refresh()
        screens.environment.displays.insert(MacLightDisplayFixture.builtIn, at: 0)
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])
        let connected = screens.environment.displays
        screens.environment.displays = []
        fixture.inventory.refresh()
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        screens.environment.displays = connected
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])
        screens.windows = []
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, both)
        screens.windows = [MacLightDisplayFixture.windowB]
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, both, "确认消失的窗口不能再沿用先前的全屏状态")
    }

    func testMacLightRetriesMissingWindowListWithoutAnotherSpaceChange() async throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        fixture.startWork()
        fixture.screens.windows = [MacLightDisplayFixture.windowA]
        fixture.inventory.refresh()
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        fixture.screens.windows = nil
        fixture.inventory.refresh()
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        fixture.screens.windows = []
        await TestSupport.waitUntil { !fixture.visibleFrames.isEmpty }
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
    }

    func testMacLightFullScreenNeedsPresentationAndWindowEvidenceOnTheSameScreen() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let screens = fixture.screens
        screens.environment.displays.append(MacLightDisplayFixture.external)
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("所有屏幕")
        try host.press("启用 Mac 顶部灯带")
        try host.press("全屏时隐藏灯带")
        let a = MacLightDisplayFixture.builtInBar
        let b = MacLightDisplayFixture.externalBar
        let ordinary = MacLightDisplayFixture.window(CGRect(x: 0, y: 0, width: 900, height: 700), owner: 43)
        screens.windows = [ordinary, MacLightDisplayFixture.windowB]
        screens.fullScreen = false
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a, b], "无边框窗口铺满桌面不代表进入全屏")
        screens.fullScreen = true
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])
        screens.frontmostPID = 43
        screens.fullScreen = false
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a], "切到另一个应用后，B 仍是同一扇全屏窗口")
        screens.windows = [ordinary, MacLightDisplayFixture.window(
            CGRect(x: 900, y: -100, width: 1200, height: 800), number: 4
        )]
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a, b], "替换窗口不能继承全屏判断")
        screens.frontmostPID = 42
        screens.fullScreen = true
        screens.windows = [MacLightDisplayFixture.windowB, MacLightDisplayFixture.windowA]
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a], "同一应用还有一扇铺满 A 的普通窗口")
        screens.fullScreen = false
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a, b])
    }

    func testMacLightFullScreenRechecksTheBackgroundWindowAfterSamplingResumes() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let clock = TestReminderClock()
        fixture.settings.store.reminderClock = clock
        let screens = fixture.screens
        screens.environment.displays.append(MacLightDisplayFixture.external)
        let ordinary = MacLightDisplayFixture.window(CGRect(x: 0, y: 0, width: 600, height: 500), owner: 43)
        screens.windows = [ordinary, MacLightDisplayFixture.windowB]
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        let a = MacLightDisplayFixture.builtInBar
        let both = [a, MacLightDisplayFixture.externalBar]
        try host.press("所有屏幕")
        try host.press("启用 Mac 顶部灯带")
        try host.press("全屏时隐藏灯带")
        XCTAssertEqual(fixture.visibleFrames, [a])
        screens.frontmostPID = 43
        screens.fullScreen = false
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])

        screens.windowReadsAllowed = false
        screens.environment.reduceTransparency = true
        fixture.inventory.refresh()
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        screens.environment.reduceTransparency = false
        screens.windowReadsAllowed = true
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])
        try host.press("在选中屏幕试灯")
        XCTAssertEqual(fixture.visibleFrames, [a])
        screens.windowReadsAllowed = false
        try host.press("全屏时隐藏灯带")
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, both)
        screens.windowReadsAllowed = true
        try host.press("全屏时隐藏灯带")
        XCTAssertEqual(fixture.visibleFrames, [a])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：全屏已隐藏"))
        clock.advance(by: 3)
        XCTAssertEqual(fixture.visibleFrames, [a])

        try host.press("全屏时隐藏灯带")
        screens.windows = [ordinary]
        try host.press("全屏时隐藏灯带")
        XCTAssertEqual(fixture.visibleFrames, both)
        screens.windows = [ordinary, MacLightDisplayFixture.windowB]
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, both, "窗口消失后不能沿用旧的全屏判断")
    }

    func testMacLightFullScreenRecognizesCameraInsetAndSplitViewWithoutHidingTiledDesktops() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = .all
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        let screens = fixture.screens
        screens.environment.displays[0].safeAreaTop = 32
        screens.environment.displays.append(MacLightDisplayFixture.external)
        fixture.startWork()
        let a = MacLightDisplayFixture.builtInBar
        let b = MacLightDisplayFixture.externalBar
        let inset = MacLightDisplayFixture.window(CGRect(x: 0, y: 32, width: 900, height: 668))
        let left = MacLightDisplayFixture.window(CGRect(x: 0, y: 32, width: 396, height: 668), number: 4)
        let right = MacLightDisplayFixture.window(CGRect(x: 404, y: 32, width: 496, height: 668), owner: 43, number: 5)
        let outer = MacLightDisplayFixture.window(CGRect(x: 900, y: -100, width: 600, height: 800), number: 6)
        let inner = MacLightDisplayFixture.window(CGRect(x: 1500, y: -100, width: 600, height: 800), owner: 43, number: 7)
        fixture.checkWindows([inset], [b])
        fixture.checkWindows([left, right], [b])
        fixture.checkWindows([right, left], [b])
        fixture.checkWindows([left], [a, b])
        fixture.checkWindows([outer, inner], [a])
        screens.fullScreen = false
        fixture.checkWindows([outer, inner], [a, b])
        fixture.checkWindows([inset], [a, b])
        screens.fullScreen = true
        fixture.checkWindows([MacLightDisplayFixture.window(CGRect(x: 0, y: 24, width: 900, height: 676))], [a, b])
        fixture.checkWindows([MacLightDisplayFixture.window(CGRect(x: 900, y: -68, width: 1200, height: 768))], [a, b])
    }

    func testMacLightFullScreenSettingAlsoAppliesDuringThreeSecondTrial() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.screens.environment.displays.append(MacLightDisplayFixture.external)
        let clock = TestReminderClock()
        fixture.settings.store.reminderClock = clock
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("所有屏幕")
        try host.press("启用 Mac 顶部灯带")
        try host.press("全屏时隐藏灯带")
        fixture.screens.windows = [MacLightDisplayFixture.windowB]
        try host.press("在选中屏幕试灯")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        clock.advance(by: 1)
        try host.press("全屏时隐藏灯带")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar, MacLightDisplayFixture.externalBar])
        clock.advance(by: 1)
        try host.press("全屏时隐藏灯带")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        clock.advance(by: 1)
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
    }

    func testMacLightFullScreenIsCheckedWhenStartingScreenTrialWithMasterOff() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = .all
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        fixture.screens.environment.displays.append(MacLightDisplayFixture.external)
        let host = fixture.host()
        defer { host.teardown() }
        let flow = OnboardingCoordinator(
            store: fixture.settings.store, harnesses: fixture.settings.onboarding, reduceTransparency: { false }
        )
        // A trial can start before the Space change notification reaches the app.
        fixture.screens.windows = [MacLightDisplayFixture.windowB]
        flow.previewLighting(.mac, duration: .seconds(60))
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        host.pumpLayout()
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：全屏已隐藏"))
        fixture.screens.windows = [MacLightDisplayFixture.windowA]
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
        XCTAssertFalse(fixture.settings.store.preferences.menuBarLightEnabled)
    }

    func testMacLightFullScreenOnOnlySelectedDisplayNeverFallsBackWithSettingsClosed() async throws {
        var preferences = DeckPreferences(projects: [])
        let chosen = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["B"], displayNames: ["B": "外接屏幕"])
        preferences.menuBarLightDisplayTarget = chosen
        preferences.menuBarLightEnabled = true
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        fixture.screens.environment.displays.append(MacLightDisplayFixture.external)
        fixture.startWork()
        let external = [MacLightDisplayFixture.externalBar]
        do {
            let host = fixture.host()
            defer { host.teardown() }
            let toggle = try XCTUnwrap(host.findControl(exactLabel: "全屏时隐藏灯带", subrole: .switch))
            XCTAssertTrue(toggle.accessibilityPerformPress())
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, external)
        }

        func change(_ name: Notification.Name, windows: [NSDictionary], expected: [NSRect], line: UInt = #line) async {
            fixture.screens.windows = windows
            NSWorkspace.shared.notificationCenter.post(name: name, object: nil)
            await TestSupport.waitUntil { fixture.visibleFrames == expected }
            XCTAssertEqual(fixture.visibleFrames, expected, line: line)
            XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, chosen, line: line)
        }
        let full = [MacLightDisplayFixture.windowB]
        await change(NSWorkspace.didActivateApplicationNotification, windows: full, expected: [])
        await change(NSWorkspace.activeSpaceDidChangeNotification, windows: [], expected: external)
        await change(NSWorkspace.activeSpaceDidChangeNotification, windows: full, expected: [])

        let reopened = fixture.host()
        defer { reopened.teardown() }
        XCTAssertNotNil(reopened.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：全屏已隐藏"))
        XCTAssertNotNil(reopened.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：未选中"))
        XCTAssertNil(reopened.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        let selection = try XCTUnwrap(reopened.findControl(exactLabel: "在「外接屏幕」展示顶部灯带", subrole: .switch))
        XCTAssertEqual((selection.accessibilityValue() as? NSNumber)?.boolValue, true)
        fixture.settings.store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T10:01:00Z", sessions: []))
        fixture.screens.windows = []
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await TestSupport.waitUntil {
            reopened.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：待机") != nil
        }
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertNotNil(reopened.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：待机"))
    }

    func testMacLightFullScreenUsesVisibleApplicationBoundsInPointsAcrossDisplays() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = .all
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        let left = ConnectedDisplayInfo(
            identity: .init(uuid: "B"), displayID: 2, name: "外接屏幕",
            frame: NSRect(x: -15800, y: -14300, width: 800, height: 600),
            isPrimary: false, isBuiltIn: false, positionLabel: nil
        )
        let leftBar = NSRect(x: -15800, y: -13724, width: 800, height: 24)
        let primaryBar = MacLightDisplayFixture.builtInBar
        fixture.screens.environment = ScreenEnvironment(
            displays: [left, MacLightDisplayFixture.builtIn]
        )
        fixture.startWork()
        let full = CGRect(x: -800, y: -600, width: 800, height: 600)
        let leftWindow = MacLightDisplayFixture.window(full)
        let primary = MacLightDisplayFixture.windowA
        fixture.checkWindows([], [leftBar, primaryBar])
        fixture.checkWindows([leftWindow], [primaryBar])
        fixture.checkWindows([primary, leftWindow], [])
        fixture.checkWindows([primary], [leftBar])
        // A half-point rounding difference can occur on Retina displays.
        fixture.checkWindows([MacLightDisplayFixture.window(full.insetBy(dx: 0.5, dy: 0.5))], [primaryBar])
        fixture.checkWindows([
            MacLightDisplayFixture.window(full, alpha: 0),
            MacLightDisplayFixture.window(full, layer: -1),
            MacLightDisplayFixture.window(full, layer: 24),
            MacLightDisplayFixture.window(full, onScreen: false),
            MacLightDisplayFixture.window(CGRect(x: 0, y: 24, width: 900, height: 676)),
            MacLightDisplayFixture.window(CGRect(x: -800, y: -600, width: 1700, height: 1300))
        ], [leftBar, primaryBar])
        fixture.checkWindows([primary], [leftBar])
        fixture.checkWindows(nil, [leftBar]) // A failed read keeps the last confirmed window until revalidation.
    }

    func testMacLightFullScreenSwitchImmediatelyHidesOnlyTheCoveredScreen() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.screens.environment.displays.append(MacLightDisplayFixture.external)
        fixture.screens.windows = [MacLightDisplayFixture.windowB]
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        let all = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "所有屏幕", role: .button))
        XCTAssertTrue(all.accessibilityPerformPress())
        let master = try XCTUnwrap(host.findControl(exactLabel: "启用 Mac 顶部灯带", subrole: .switch))
        XCTAssertTrue(master.accessibilityPerformPress())
        host.pumpLayout()
        let both = [MacLightDisplayFixture.builtInBar, MacLightDisplayFixture.externalBar]
        XCTAssertEqual(fixture.visibleFrames, both)

        let toggle = try XCTUnwrap(host.findControl(exactLabel: "全屏时隐藏灯带", subrole: .switch))
        XCTAssertTrue(toggle.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：展示中"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：全屏已隐藏"))
        XCTAssertTrue(toggle.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, both)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：展示中"))
    }

    func testMacLightFullScreenSwitchDefaultsOffAndSurvivesRestartWithOtherPreferences() throws {
        let url = try temporaryPreferencesURL()
        let saved = """
        {"projects":[],"menuBarLightEnabled":true,"menuBarLightHeight":36,
         "menuBarLightDisplayTarget":{"mode":"specific","displayIDs":["B"],"displayNames":{"B":"外接屏幕"}}}
        """
        try Data(saved.utf8).write(to: url)
        for afterRestart in [false, true] {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            let host = fixture.host()
            defer { host.teardown() }
            let toggle = try XCTUnwrap(host.findControl(exactLabel: "全屏时隐藏灯带", subrole: .switch))
            XCTAssertEqual((toggle.accessibilityValue() as? NSNumber)?.boolValue, afterRestart)
            if !afterRestart {
                XCTAssertTrue(toggle.accessibilityPerformPress())
                host.pumpLayout()
                XCTAssertEqual((toggle.accessibilityValue() as? NSNumber)?.boolValue, true)
                fixture.settings.store.flushPersistence()
            }
            let preferences = fixture.settings.store.preferences
            XCTAssertTrue(preferences.menuBarLightEnabled)
            XCTAssertEqual(preferences.menuBarLightHeight, 36)
            XCTAssertEqual(preferences.menuBarLightDisplayTarget,
                           .init(mode: .specific, displayIDs: ["B"], displayNames: ["B": "外接屏幕"]))
        }
    }
}
