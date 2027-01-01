@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
@testable import AgentDeckUI
import AppKit
import XCTest

@MainActor
final class MacLightFullScreenComponentTests: XCTestCase {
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
        let clock = LightingReminderClock()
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

    func testMacLightFullScreenSettingAlsoAppliesDuringThreeSecondTrial() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.screens.environment.displays.append(MacLightDisplayFixture.external)
        let clock = LightingReminderClock()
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
            await LightingTestWaiter.waitUntil { fixture.visibleFrames == expected }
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
        await LightingTestWaiter.waitUntil {
            reopened.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：待机") != nil
        }
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertNotNil(reopened.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：待机"))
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
        let url = try LightingTemporaryFiles.makePreferencesURL(prefix: "mac-light-fs") { block in
            self.addTeardownBlock(block)
        }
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
            XCTAssertEqual(
                preferences.menuBarLightDisplayTarget,
                .init(mode: .specific, displayIDs: ["B"], displayNames: ["B": "外接屏幕"])
            )
        }
    }
}
