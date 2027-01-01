@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import XCTest

private extension ConnectedDisplayInfo {
    func settingPrimary(_ primary: Bool) -> Self {
        Self(identity: identity, displayID: displayID, name: name, frame: frame,
             isPrimary: primary, isBuiltIn: isBuiltIn, positionLabel: positionLabel)
    }
}

private extension MacLightDisplayFixture {
    static let projector = ConnectedDisplayInfo(
        identity: .init(uuid: "C"), displayID: 3, name: "投影仪",
        frame: NSRect(x: -12900, y: -15000, width: 800, height: 600),
        isPrimary: false, isBuiltIn: false, positionLabel: nil
    )
    static let projectorBar = NSRect(x: -12900, y: -14424, width: 800, height: 24)

    func connect(_ displays: [ConnectedDisplayInfo]) {
        screens.environment.displays = displays
        inventory.refresh()
    }
}

extension OffscreenViewHost where Content == SettingsWindowView {
    func press(_ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let control = try XCTUnwrap(findAccessibilityElement(exactLabel: label), label, file: file, line: line)
        XCTAssertTrue(control.accessibilityPerformPress(), label, file: file, line: line)
        pumpLayout()
    }
}

@MainActor
extension SettingsConsolidationAndFocusTests {
    func testMacLightLegacyTargetsSurviveSavingAndRestartWithDifferentScreens() throws {
        let a = MacLightDisplayFixture.builtIn
        let b = MacLightDisplayFixture.external
        let c = MacLightDisplayFixture.projector
        let barA = MacLightDisplayFixture.builtInBar
        let barB = MacLightDisplayFixture.externalBar
        let barC = MacLightDisplayFixture.projectorBar
        let pair = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["B", "C"],
                                            displayNames: ["B": "工位左屏", "C": "工位右屏"])
        let cases: [(String, ScreenLightDisplayTarget, [NSRect], [NSRect])] = [
            (#"{"projects":[]}"#, .primary, [barA], [barA]),
            (#"{"projects":[],"menuBarLightDisplayTarget":{"mode":"all"}}"#, .all, [barA, barB, barC], [barA, barC]),
            ("""
            {"projects":[],"menuBarLightDisplayTarget":{"mode":"all","displayIDs":["B"],"displayNames":{"B":"工位屏"}}}
            """, .init(mode: .all, displayIDs: ["B"], displayNames: ["B": "工位屏"]), [barA, barB, barC], [barA, barC]),
            ("""
            {"projects":[],"menuBarLightDisplayTarget":{"mode":"specific","displayIDs":["B","C"],
             "displayNames":{"B":"工位左屏","C":"工位右屏"}}}
            """, pair, [barB, barC], [barC])
        ]
        for (json, target, initial, restored) in cases {
            let url = try temporaryPreferencesURL()
            try Data(json.utf8).write(to: url)
            do {
                let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
                defer { fixture.shutdown() }
                fixture.connect([a, b, c])
                fixture.startWork()
                let host = fixture.host()
                defer { host.teardown() }
                try host.press("启用 Mac 顶部灯带")
                XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, target)
                XCTAssertEqual(fixture.visibleFrames, initial)
            }
            let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { restarted.shutdown() }
            restarted.connect([a, c])
            restarted.startWork()
            XCTAssertEqual(restarted.settings.store.preferences.menuBarLightDisplayTarget, target)
            XCTAssertEqual(restarted.visibleFrames, restored)
        }
    }

    func testMacLightFollowsSystemPrimaryWithSettingsClosedAndNoSessionUpdates() async throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let a = MacLightDisplayFixture.builtIn
        let b = MacLightDisplayFixture.external
        let barA = MacLightDisplayFixture.builtInBar
        let barB = MacLightDisplayFixture.externalBar
        do {
            let host = fixture.host()
            defer { host.teardown() }
            let master = try XCTUnwrap(host.findControl(exactLabel: "启用 Mac 顶部灯带", subrole: .switch))
            XCTAssertTrue(master.accessibilityPerformPress())
            fixture.startWork()
            XCTAssertEqual(fixture.visibleFrames, [barA])
        }

        func change(_ displays: [ConnectedDisplayInfo], expected: [NSRect], line: UInt = #line) async {
            fixture.screens.environment.displays = displays
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
            await TestSupport.waitUntil { fixture.inventory.displays == displays }
            XCTAssertEqual(fixture.visibleFrames, expected, line: line)
        }
        await change([a, b], expected: [barA])
        await change([a.settingPrimary(false), b.settingPrimary(true)], expected: [barB])
        await change([a], expected: [barA])
        await change([], expected: [])
        await change([a, b], expected: [barA])
    }

    func testMacLightRecoversMissingPrimaryWithoutFullScreenSamplingOrAnotherNotification() async throws {
        for target in [ScreenLightDisplayTarget.primary, .init(mode: .specific, displayIDs: ["A"])] {
            var preferences = DeckPreferences(projects: [])
            preferences.menuBarLightEnabled = true
            preferences.menuBarLightDisplayTarget = target
            let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
            defer { fixture.shutdown() }
            fixture.screens.fullScreen = false
            fixture.screens.windowReadsAllowed = false
            fixture.startWork()
            let b = MacLightDisplayFixture.external
            fixture.connect([b])
            XCTAssertTrue(fixture.visibleFrames.isEmpty)
            fixture.screens.environment.displays = [b.settingPrimary(true)]
            await TestSupport.waitUntil { !fixture.visibleFrames.isEmpty }
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
            XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, target)
        }
    }

    func testMacLightWaitsForSystemPrimaryBeforeFollowingFallingBackOrConvertingWindowCoordinates() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let host = fixture.host()
        defer { host.teardown() }
        let b = MacLightDisplayFixture.external
        fixture.startWork()
        try host.press("启用 Mac 顶部灯带")
        fixture.connect([b])
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        fixture.connect([MacLightDisplayFixture.builtIn, b])
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        try host.press("指定屏幕")
        fixture.connect([b])
        host.pumpLayout()
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "外接屏幕，主屏幕临时接替"))
        fixture.connect([b.settingPrimary(true)])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，主屏幕临时接替"))

        try host.press("所有屏幕")
        try host.press("全屏时隐藏灯带")
        fixture.screens.windows = [MacLightDisplayFixture.window(CGRect(origin: .zero, size: b.frame.size))]
        fixture.connect([b])
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
        fixture.connect([b.settingPrimary(true)])
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
    }

    func testMacLightUsesCurrentPrimaryOnlyWhileEveryChosenDisplayIsDisconnected() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let a = MacLightDisplayFixture.builtIn
        let b = MacLightDisplayFixture.external
        let c = MacLightDisplayFixture.projector
        let d = ConnectedDisplayInfo(
            identity: .init(uuid: "D"), displayID: 4, name: "会议屏",
            frame: NSRect(x: -12100, y: -15000, width: 900, height: 700),
            isPrimary: false, isBuiltIn: false, positionLabel: nil
        )
        let barA = MacLightDisplayFixture.builtInBar
        let barB = MacLightDisplayFixture.externalBar
        let barC = MacLightDisplayFixture.projectorBar
        let barD = NSRect(x: -12100, y: -14324, width: 900, height: 24)
        fixture.connect([a, b, c])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("指定屏幕")
        try host.press("在「外接屏幕」展示顶部灯带")
        try host.press("在「投影仪」展示顶部灯带")
        try host.press("在「内置屏幕」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [barB, barC])

        func change(_ displays: [ConnectedDisplayInfo], expected: [NSRect], line: UInt = #line) {
            fixture.connect(displays)
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, expected, line: line)
            XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget.displayIDs, ["B", "C"], line: line)
        }
        change([a, b, d], expected: [barB])
        change([a, d], expected: [barA])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：展示中"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：未连接"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "投影仪，屏幕状态：未连接"))
        let checkA = try XCTUnwrap(host.findControl(exactLabel: "在「内置屏幕」展示顶部灯带", subrole: .switch))
        XCTAssertEqual((checkA.accessibilityValue() as? NSNumber)?.boolValue, false)
        change([a.settingPrimary(false), d.settingPrimary(true)], expected: [barD])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "会议屏，主屏幕临时接替"))
        change([], expected: [])
        change([a, c], expected: [barC])
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：未选中"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "投影仪，屏幕状态：展示中"))
    }

    func testMacLightIdleOrHiddenChosenDisplayDoesNotTriggerTakeover() throws {
        var preferences = DeckPreferences.initial(project: nil)
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightDisplayTarget = .init(mode: .specific, displayIDs: ["B"])
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        fixture.connect([MacLightDisplayFixture.builtIn, MacLightDisplayFixture.external])
        let host = fixture.host()
        defer { host.teardown() }
        func check(_ status: String, line: UInt = #line) {
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [], line: line)
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：\(status)"), line: line)
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：未选中"), line: line)
            XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"), line: line)
        }
        check("待机")
        fixture.startWork()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
        fixture.screens.environment.reduceTransparency = true
        fixture.inventory.refresh()
        check("系统已隐藏")
        fixture.screens.environment.reduceTransparency = false
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
    }

    func testMacLightModeChangesKeepOfflineSelectionAndLeaveLightingSettingsAlone() throws {
        var preferences = DeckPreferences.initial(project: nil)
        preferences.menuBarLighting = .menuBarSoft
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        let a = MacLightDisplayFixture.builtIn
        let b = MacLightDisplayFixture.external
        let c = MacLightDisplayFixture.projector
        let store = fixture.settings.store
        let rules = store.preferences.menuBarLighting
        fixture.connect([a.settingPrimary(false), b.settingPrimary(true)])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("指定屏幕")
        let chosen = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["B"], displayNames: ["B": "外接屏幕"])
        XCTAssertEqual(store.preferences.menuBarLightDisplayTarget, chosen)
        XCTAssertFalse(store.preferences.menuBarLightEnabled)
        try host.press("启用 Mac 顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
        fixture.connect([a])
        host.pumpLayout()
        try host.press("所有屏幕")
        fixture.connect([a, c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar, MacLightDisplayFixture.projectorBar])
        try host.press("跟随主屏幕")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertNil(host.findControl(exactLabel: "在「内置屏幕」展示顶部灯带", subrole: .switch))
        try host.press("指定屏幕")
        XCTAssertEqual(store.preferences.menuBarLightDisplayTarget, chosen)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        fixture.connect([a, b, c])
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
        XCTAssertTrue(store.preferences.menuBarLightEnabled)
        XCTAssertEqual(store.preferences.menuBarLighting, rules)
    }

    func testMacLightRemovingOrUncheckingTheLastChoiceReturnsToPrimaryEvenAfterReconnect() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let a = MacLightDisplayFixture.builtIn
        let b = MacLightDisplayFixture.external
        fixture.connect([a, b])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")

        for removeOffline in [true, false] {
            try host.press("指定屏幕")
            try host.press("在「外接屏幕」展示顶部灯带")
            try host.press("在「内置屏幕」展示顶部灯带")
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
            if removeOffline {
                fixture.connect([a])
                host.pumpLayout()
                XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
                try host.press("移除「外接屏幕」")
            } else {
                try host.press("在「外接屏幕」展示顶部灯带")
            }
            XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, .primary)
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
            fixture.connect([a])
            fixture.connect([a, b])
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：未选中"))
        }
    }
}
