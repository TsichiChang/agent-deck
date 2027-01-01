@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import XCTest

private typealias Device = ScreenDisplayIdentity.OnlineDisplay

@MainActor
private enum Desk {
    static let a = Device(displayID: 1, vendor: 1, model: 2, serial: 100, isBuiltIn: true,
                          name: "内置屏幕", frame: MacLightDisplayFixture.builtIn.frame)
    static let b = Device(displayID: 2, vendor: 3, model: 4, serial: 200, uuid: UUID(),
                          name: "工位屏", frame: MacLightDisplayFixture.external.frame)
    static let c = Device(displayID: 3, vendor: 3, model: 4, serial: 300, uuid: UUID(),
                          name: "工位屏", frame: NSRect(x: -12900, y: -15000, width: 1200, height: 800))
    static let leftBar = MacLightDisplayFixture.externalBar
    static let rightBar = NSRect(x: -12900, y: -14224, width: 1200, height: 24)
}

private extension MacLightDisplayFixture {
    func connect(_ devices: [Device], primary: UInt32 = 1) {
        screens.environment.displays = ScreenDisplayIdentity.connectedDisplays(online: devices, primary: primary)
        inventory.refresh()
    }
}

private extension OffscreenViewHost where Content == SettingsWindowView {
    func isChecked(_ name: String, line: UInt = #line) throws -> Bool? {
        let label = "在「\(name)」展示顶部灯带"
        let toggle = try XCTUnwrap(findControl(exactLabel: label, subrole: .switch), label, line: line)
        return (toggle.accessibilityValue() as? NSNumber)?.boolValue
    }
}

@MainActor
extension SettingsConsolidationAndFocusTests {
    func testMacLightKeepsConflictSeenBeforeSelectionAcrossReconnectAndRestart() throws {
        let url = try temporaryPreferencesURL()
        var c = Desk.c
        c.serial = Desk.b.serial
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("所有屏幕")
            fixture.connect([Desk.b, Desk.a, c])
            fixture.connect([Desk.b, Desk.a])
            host.pumpLayout()
            try host.press("仅此屏幕")
            XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
            fixture.connect([Desk.a])
            fixture.connect([Desk.a, c])
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            XCTAssertEqual(try host.isChecked("工位屏"), false)
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏，屏幕状态：未连接"))
            fixture.settings.store.flushPersistence()
        }
        let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { restarted.shutdown() }
        restarted.connect([Desk.a, c])
        restarted.startWork()
        XCTAssertEqual(restarted.visibleFrames, [MacLightDisplayFixture.builtInBar])
        restarted.connect([Desk.a, c, Desk.b])
        XCTAssertEqual(restarted.visibleFrames, [Desk.leftBar])
    }

    func testMacLightRecoversOriginalUniqueUUIDOnlyWhenSerialIsMissingAndUnclaimed() throws {
        let url = try temporaryPreferencesURL()
        var b = Desk.b
        b.serial = 0
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([b, Desk.a])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("仅此屏幕")
            fixture.connect([Desk.a, Desk.b])
            XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
            fixture.settings.store.flushPersistence()
        }
        let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { fixture.shutdown() }
        fixture.connect([Desk.a, b])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
        XCTAssertEqual(try host.isChecked("工位屏"), true)
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "设备标识重复，无法确认"))
        var moved = Desk.b
        moved.uuid = nil
        moved.frame = Desk.c.frame
        moved.displayID = 4
        fixture.connect([Desk.a, b, moved])
        XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar], "已按序列号确认的设备优先")
    }

    func testMacLightRejectsUUIDFallbackAfterADifferentSerialUsedThatUUID() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.connect([Desk.b, Desk.a])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("仅此屏幕")
        var other = Desk.c
        other.uuid = Desk.b.uuid
        fixture.connect([Desk.a, other])
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        other.serial = 0
        fixture.connect([Desk.a, other])
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        fixture.connect([Desk.a, Desk.b])
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
    }

    func testMacLightCanSelectNewScreenReusingOldUUIDWhileOriginalScreenIsOnline() throws {
        let url = try temporaryPreferencesURL()
        let uuid = try XCTUnwrap(Desk.b.uuid?.uuidString)
        try Data("""
            {"projects":[],"menuBarLightEnabled":true,"menuBarLightDisplayTarget":{"mode":"specific",
             "displayIDs":["\(uuid)"],"displayNames":{"\(uuid)":"原工位屏"}}}
            """.utf8).write(to: url)
        var moved = Desk.b
        moved.uuid = UUID()
        var c = Desk.c
        c.serial = 0
        c.uuid = Desk.b.uuid
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([Desk.a, Desk.b])
            fixture.startWork()
            fixture.connect([Desk.a, moved, c])
            XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("在「工位屏（右侧）」展示顶部灯带")
            XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
            XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar, Desk.rightBar])
            fixture.settings.store.flushPersistence()
        }
        do {
            let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { restarted.shutdown() }
            restarted.connect([c, moved, Desk.a])
            restarted.startWork()
            XCTAssertEqual(restarted.visibleFrames, [Desk.leftBar, Desk.rightBar])
            // B returns to its old port while C is away. C must not learn B's serial.
            restarted.connect([Desk.a, Desk.b])
            XCTAssertEqual(restarted.visibleFrames, [Desk.leftBar])
            restarted.connect([c, Desk.a])
            XCTAssertEqual(restarted.visibleFrames, [Desk.rightBar])
            let host = restarted.host()
            defer { host.teardown() }
            try host.press("在「工位屏」展示顶部灯带")
            XCTAssertEqual(restarted.visibleFrames, [MacLightDisplayFixture.builtInBar])
            XCTAssertEqual(restarted.settings.store.preferences.menuBarLightDisplayTarget.displayIDs, [uuid])
            try host.press("在「工位屏」展示顶部灯带")
            XCTAssertEqual(restarted.visibleFrames, [Desk.rightBar])
            try host.press("在「工位屏」展示顶部灯带")
            restarted.connect([c, moved, Desk.a])
            host.pumpLayout()
            XCTAssertEqual(restarted.visibleFrames, [Desk.leftBar])
            try host.press("所有屏幕")
            try host.press("仅此屏幕")
            XCTAssertEqual(restarted.visibleFrames, [Desk.rightBar])
            restarted.connect([Desk.a, moved])
            XCTAssertEqual(restarted.visibleFrames, [MacLightDisplayFixture.builtInBar])
            restarted.settings.store.flushPersistence()
        }
        let single = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { single.shutdown() }
        single.connect([Desk.a, Desk.b])
        single.startWork()
        XCTAssertEqual(single.visibleFrames, [MacLightDisplayFixture.builtInBar])
        single.connect([Desk.a, moved, c])
        XCTAssertEqual(single.visibleFrames, [Desk.rightBar])
    }

    func testMacLightKeepsReusedUUIDUntrustedWhenSelectingOtherSerialOrSwitchingPortsBack() throws {
        for selectReplacement in [false, true] {
            let fixture = try MacLightDisplayFixture()
            defer { fixture.shutdown() }
            fixture.connect([Desk.b, Desk.a])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("仅此屏幕")
            var c = Desk.c
            c.uuid = Desk.b.uuid
            var moved = Desk.b
            moved.uuid = UUID()
            var unknown = selectReplacement ? Desk.b : c
            unknown.serial = 0
            if selectReplacement {
                fixture.connect([c, Desk.a])
                host.pumpLayout()
                try host.press("所有屏幕")
                try host.press("仅此屏幕")
                XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
            } else {
                fixture.connect([Desk.a, moved, c])
                fixture.connect([Desk.a, Desk.b])
                XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
            }
            fixture.connect([Desk.a, unknown])
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            fixture.connect([Desk.a, selectReplacement ? c : Desk.b])
            XCTAssertEqual(fixture.visibleFrames, [selectReplacement ? Desk.rightBar : Desk.leftBar])
        }
    }

    func testMacLightRetainsUUIDConflictWhenRestartingOnAnotherPort() throws {
        try checkReusedPortAfterRestart(moveFirst: false)
    }

    func testMacLightRetainsConflictWhenAnotherScreenReusesTheOldPortAfterTheMove() throws {
        try checkReusedPortAfterRestart(moveFirst: true)
    }

    func testMacLightOnlyRejectsFormerPortAfterConfirmedReuseWhileOffline() throws {
        var moved = Desk.b
        moved.uuid = UUID()
        var replacement = Desk.c
        replacement.uuid = Desk.b.uuid
        var missingSerial = Desk.b
        missingSerial.serial = 0
        func environment(_ device: Device) -> ScreenEnvironment {
            .init(displays: ScreenDisplayIdentity.connectedDisplays(online: [Desk.a, device], primary: 1))
        }
        let selected = try XCTUnwrap(ScreenLightDisplayTarget.all.only(environment(Desk.b).displays[1]))
        let saved = selected.observing(environment(moved).displays)
        let restored = try JSONDecoder().decode(ScreenLightDisplayTarget.self, from: JSONEncoder().encode(saved))
        for reuse in [false, true] {
            let other = reuse ? replacement : missingSerial
            let observed = restored.observing(environment(other).displays)
            let returned = observed.observing(environment(Desk.b).displays)
            let layout = ScreenLightLayout(environment: environment(missingSerial), selection: returned)
            XCTAssertEqual(layout.frames, reuse ? [MacLightDisplayFixture.builtInBar] : [Desk.leftBar])
        }
    }

    private func checkReusedPortAfterRestart(moveFirst: Bool) throws {
        let url = try temporaryPreferencesURL()
        var c = Desk.c
        c.uuid = Desk.b.uuid
        var moved = Desk.b
        moved.uuid = UUID()
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([Desk.b, Desk.a])
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("仅此屏幕")
            if moveFirst { fixture.connect([Desk.a, moved]) }
            fixture.connect([Desk.a, moved, c])
            fixture.settings.store.flushPersistence()
        }
        let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { restarted.shutdown() }
        restarted.connect([Desk.a, Desk.b])
        restarted.startWork()
        XCTAssertEqual(restarted.visibleFrames, [Desk.leftBar])
        c.serial = 0
        restarted.connect([Desk.a, c])
        XCTAssertEqual(restarted.visibleFrames, [MacLightDisplayFixture.builtInBar])
    }

    func testMacLightExcludesFormerPortOwnerWhenChoosingReplacementWhileOwnerIsOffline() throws {
        var moved = Desk.b
        moved.uuid = UUID()
        var c = Desk.c
        c.uuid = Desk.b.uuid
        c.serial = 0
        for addFirst in [false, true] {
            let fixture = try MacLightDisplayFixture()
            defer { fixture.shutdown() }
            fixture.connect([Desk.b, Desk.a])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("仅此屏幕")
            fixture.connect([Desk.a, moved])
            fixture.connect([c, Desk.a])
            host.pumpLayout()
            if addFirst {
                try host.press("在「工位屏」展示顶部灯带")
                fixture.connect([c, Desk.a, moved])
                host.pumpLayout()
                XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar, Desk.rightBar])
            }
            try host.press("所有屏幕")
            try host.press("仅此屏幕")
            XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
            fixture.connect([Desk.a, Desk.b])
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            fixture.connect([Desk.a, moved, c])
            XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
        }
    }

    func testMacLightUsesSavedPortOwnerWhenSelectingReplacementAfterRestart() throws {
        let uuid = try XCTUnwrap(Desk.b.uuid?.uuidString)
        let original = ScreenLightDisplayTarget(mode: .specific, displayIDs: [uuid])
        var moved = Desk.b
        moved.uuid = UUID()
        var c = Desk.c
        c.uuid = Desk.b.uuid
        c.serial = 0
        func environment(_ screen: Device) -> ScreenEnvironment {
            .init(displays: ScreenDisplayIdentity.connectedDisplays(online: [Desk.a, screen], primary: 1))
        }
        let learned = ScreenLightLayout(environment: environment(Desk.b), selection: original).selection
        let saved = ScreenLightLayout(environment: environment(moved), selection: learned).selection
        let restored = try JSONDecoder().decode(ScreenLightDisplayTarget.self, from: JSONEncoder().encode(saved))
        let replacement = try XCTUnwrap(restored.only(environment(c).displays[1]))
        let layout = ScreenLightLayout(environment: environment(Desk.b), selection: replacement)
        XCTAssertTrue(layout.isUsingPrimaryFallback)
        XCTAssertEqual(layout.frames, [MacLightDisplayFixture.builtInBar])
        XCTAssertEqual(ScreenLightLayout(environment: environment(c), selection: layout.selection).frames, [Desk.rightBar])
    }

    func testMacLightTracksMirrorMembersButDrawsOnlyOnceOnTheSourceUntilExtendedAgain() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.connect([Desk.a, Desk.b, Desk.c])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("指定屏幕")
        try host.press("在「工位屏（左侧）」展示顶部灯带")
        try host.press("在「内置屏幕」展示顶部灯带")
        let single = fixture.settings.store.preferences.menuBarLightDisplayTarget
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])

        var b = Desk.b
        var c = Desk.c
        swap(&b.frame, &c.frame)
        fixture.connect([Desk.a, c, b])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        b.serial = 0
        b.uuid = nil
        fixture.connect([Desk.a, c, b])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏（左侧），屏幕状态：未连接"))

        // In hardware mirroring AppKit only supplies a desktop for C. B remains online.
        var member = Desk.b
        member.name = ""
        member.frame = .zero
        // The device is identifiable again before the drawable desktop arrives.
        fixture.connect([Desk.a, member])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [])
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "暂时没有可用画面"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "显示器 2，屏幕状态：画面暂不可用"))
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "显示器 2，屏幕状态：待机"))
        member.mirrorSource = Desk.c.displayID
        fixture.connect([Desk.a, member, Desk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "工位屏（左侧），屏幕状态：未连接"))
        XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, single)
        let source = "工位屏（镜像组 1，源屏）"
        let mirrored = "显示器 2（镜像组 1，副屏 1）"
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "\(source)，屏幕状态：展示中"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "\(mirrored)，屏幕状态：展示中"))
        XCTAssertEqual(try host.isChecked(source), false)
        XCTAssertEqual(try host.isChecked(mirrored), true)
        // Only the mirror member is selected. Both rows reflect the source's full-screen window.
        fixture.screens.windows = [MacLightDisplayFixture.window(CGRect(x: 2100, y: -100, width: 1200, height: 800))]
        try host.press("全屏时隐藏灯带")
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "\(source)，屏幕状态：全屏已隐藏"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "\(mirrored)，屏幕状态：全屏已隐藏"))
        XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, single)
        fixture.screens.windows = []
        fixture.connect([Desk.a, Desk.b, Desk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), false)

        // Even when both desktops report different frames, only draw on C.
        member = Desk.b
        member.mirrorSource = Desk.c.displayID
        fixture.connect([Desk.a, member, Desk.c])
        host.pumpLayout()
        try host.press("在「\(source)」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
        XCTAssertEqual(try host.isChecked(source), true)
        XCTAssertEqual(try host.isChecked("工位屏（镜像组 1，副屏 1）"), true)
        let pair = fixture.settings.store.preferences.menuBarLightDisplayTarget
        fixture.connect([Desk.a, Desk.b, Desk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar, Desk.rightBar])
        XCTAssertEqual(try host.isChecked("工位屏（左侧）"), true)
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, pair)
    }

    func testMacLightWaitsForFirstSpecificChoiceWhenThePrimaryCannotBeIdentified() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        var primary = Desk.a
        primary.serial = 0
        fixture.connect([primary, Desk.b])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("所有屏幕")
        try host.press("指定屏幕")
        XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, .all)
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar, Desk.leftBar])
        try host.press("在「工位屏」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
        XCTAssertEqual(try host.isChecked("工位屏"), true)
        try host.press("在「工位屏」展示顶部灯带")
        XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, .primary)
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
    }

    func testMacLightTracksUniqueUUIDWhenHardwareDetailsAreMissingAndRejectsUnidentifiedScreens() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.startWork()
        var b = Desk.b
        b.serial = 0
        var c = Desk.c
        c.serial = .max
        c.uuid = UUID(uuidString: "00000000-0000-0000-0000-000000000000")
        fixture.connect([Desk.a, b, c])
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("指定屏幕")
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "无法识别设备"))
        XCTAssertNil(host.findControl(exactLabel: "在「工位屏（右侧）」展示顶部灯带", subrole: .switch))
        try host.press("在「工位屏（左侧）」展示顶部灯带")
        try host.press("在「内置屏幕」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])

        b.displayID = 20
        b.serial = 200
        fixture.connect([Desk.a, b])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
        XCTAssertEqual(try host.isChecked("工位屏"), true)
        b.serial = 0
        b.displayID = Desk.b.displayID
        b.uuid = nil
        fixture.connect([Desk.a, b])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏（左侧），屏幕状态：未连接"))
        try host.press("所有屏幕")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar, Desk.leftBar])
    }

    func testMacLightTracksLegacyUUIDAndHardwareChoicesWithoutRestoringTemporaryNumbers() throws {
        let url = try temporaryPreferencesURL()
        let uuid = try XCTUnwrap(Desk.b.uuid?.uuidString)
        let json = """
        {"projects":[],"menuBarLightEnabled":true,"menuBarLightDisplayTarget":{"mode":"specific",
         "displayIDs":["\(uuid)","cg-3-4-300-999","cg-1","screen-index-0","cg-1-2-0-1"],
         "displayNames":{"\(uuid)":"原左屏","cg-3-4-300-999":"原右屏","cg-1":"旧编号",
                         "screen-index-0":"旧位置","cg-1-2-0-1":"无序列号"}}}
        """
        try Data(json.utf8).write(to: url)
        let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { fixture.shutdown() }
        fixture.connect([Desk.a, Desk.b, Desk.c])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar, Desk.rightBar])
        XCTAssertEqual(try host.isChecked("工位屏（左侧）"), true)
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        XCTAssertEqual(try host.isChecked("内置屏幕"), false)
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "原右屏，屏幕状态：未连接"))
        let selection = fixture.settings.store.preferences.menuBarLightDisplayTarget
        XCTAssertTrue(selection.includes(displayID: "cg-3-4-300"))
        XCTAssertTrue(selection.includes(displayID: "cg-3-4-200"))
        XCTAssertFalse(selection.includes(displayID: "cg-1-2-100"))
        for name in ["旧编号", "旧位置", "无序列号"] {
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "\(name)，屏幕状态：未连接"))
        }
        var duplicate = Desk.c
        duplicate.uuid = Desk.b.uuid
        fixture.connect([Desk.a, Desk.b, duplicate])
        host.pumpLayout()
        // A previously confirmed serial still identifies B when C reports the same UUID.
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar, Desk.rightBar])
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "原左屏，屏幕状态：未连接"))
        XCTAssertEqual(try host.isChecked("工位屏（左侧）"), true)
        fixture.connect([Desk.a, Desk.b, Desk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar, Desk.rightBar])
        try host.press("在「工位屏（左侧）」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
        try host.press("在「工位屏（右侧）」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        let saved = PreferenceStore(url: url).load(defaultProject: nil).value
        XCTAssertEqual(saved.menuBarLightDisplayTarget.displayIDs, ["cg-1", "screen-index-0", "cg-1-2-0-1"])
    }

    func testMacLightTracksOnlyUnambiguousDevicesThenTemporarilyUsesPrimaryUntilRecovery() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.connect([Desk.a, Desk.b, Desk.c])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("指定屏幕")
        try host.press("在「工位屏（左侧）」展示顶部灯带")
        try host.press("在「工位屏（右侧）」展示顶部灯带")
        try host.press("在「内置屏幕」展示顶部灯带")
        let saved = fixture.settings.store.preferences.menuBarLightDisplayTarget
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar, Desk.rightBar])

        var duplicate = Desk.b
        duplicate.displayID = 4
        duplicate.name = "备用屏"
        duplicate.frame.origin.y += 800
        fixture.connect([Desk.a, Desk.b, duplicate, Desk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏（左侧），屏幕状态：未连接"))
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "备用屏，屏幕状态：未选中"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏（左侧），屏幕状态：未选中"))

        fixture.connect([Desk.a, duplicate, Desk.b])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertEqual(try host.isChecked("内置屏幕"), false)
        fixture.connect([Desk.a, Desk.b])
        host.pumpLayout()
        // Both the hardware ID and UUID were identical. A remaining device alone
        // cannot prove it was B. A reliably identified C still resumes normally.
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertEqual(try host.isChecked("工位屏"), false)
        fixture.connect([Desk.a, Desk.b, Desk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        let retained = fixture.settings.store.preferences.menuBarLightDisplayTarget
        XCTAssertEqual(retained.displayIDs, saved.displayIDs)
        XCTAssertEqual(retained.displayNames, saved.displayNames)
    }

    func testMacLightRemembersHardwareConflictWhenOnlyTheOtherDisplayReturnsAfterRestart() throws {
        let url = try temporaryPreferencesURL()
        var other = Desk.c
        other.serial = Desk.b.serial
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([Desk.a, Desk.b])
            fixture.startWork()
            do {
                let host = fixture.host()
                defer { host.teardown() }
                try host.press("启用 Mac 顶部灯带")
                try host.press("指定屏幕")
                try host.press("在「工位屏」展示顶部灯带")
                try host.press("在「内置屏幕」展示顶部灯带")
                XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
            }
            // Settings is closed. The UUID corroborates which of two identical serials was selected.
            fixture.connect([Desk.a, Desk.b, other])
            XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
            fixture.connect([Desk.a, other])
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        }
        let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { fixture.shutdown() }
        fixture.connect([Desk.a, other])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        XCTAssertEqual(try host.isChecked("工位屏"), false)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏，屏幕状态：未连接"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        // Choosing C explicitly while B is offline must not overwrite B's record.
        try host.press("在「工位屏」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
        XCTAssertEqual(try host.isChecked("工位屏"), true)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏，屏幕状态：未连接"))
        try host.press("在「工位屏」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        var mirror = Desk.b
        mirror.mirrorSource = other.displayID
        fixture.connect([Desk.a, mirror, other])
        XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
        fixture.connect([Desk.a, Desk.b, other])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
        XCTAssertEqual(try host.isChecked("工位屏（左侧）"), true)
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), false)
    }

    func testMacLightOnlyThisScreenReplacesTheOfflineChoiceWithTheSameSerialAcrossRestart() throws {
        let url = try temporaryPreferencesURL()
        var other = Desk.c
        other.serial = Desk.b.serial
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([Desk.a, Desk.b])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("指定屏幕")
            try host.press("在「工位屏」展示顶部灯带")
            try host.press("在「内置屏幕」展示顶部灯带")
            fixture.connect([Desk.a, Desk.b, other])
            XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
            fixture.connect([other, Desk.a])
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            try host.press("所有屏幕")
            // C is the first online row. Its serial is also the key of offline B.
            try host.press("仅此屏幕")
            XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
            XCTAssertEqual(try host.isChecked("工位屏"), true)
            XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
            fixture.connect([Desk.a, Desk.b])
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            fixture.connect([Desk.a, Desk.b, other])
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
            XCTAssertEqual(try host.isChecked("工位屏（左侧）"), false)
            XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        }
        let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { restarted.shutdown() }
        restarted.connect([Desk.a, Desk.b])
        restarted.startWork()
        XCTAssertEqual(restarted.visibleFrames, [MacLightDisplayFixture.builtInBar])
        restarted.connect([Desk.a, Desk.b, other])
        XCTAssertEqual(restarted.visibleFrames, [Desk.rightBar])
    }

    func testMacLightRemembersACollisionFirstSeenWhileCheckingFullScreenForATrial() throws {
        let url = try temporaryPreferencesURL()
        var other = Desk.c
        other.serial = Desk.b.serial
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([Desk.a, Desk.b])
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("全屏时隐藏灯带")
            try host.press("指定屏幕")
            try host.press("在「工位屏」展示顶部灯带")
            try host.press("在「内置屏幕」展示顶部灯带")
            fixture.screens.environment.displays = ScreenDisplayIdentity.connectedDisplays(
                online: [Desk.a, Desk.b, other], primary: 1
            )
            try host.press("在选中屏幕试灯")
            XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
            XCTAssertEqual(try host.isChecked("工位屏（左侧）"), true)
        }
        let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { fixture.shutdown() }
        fixture.connect([Desk.a, other])
        fixture.startWork()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
    }

    func testMacLightOnlyAssociatesLegacyUUIDWithConfirmedHardwareBeforePortSwap() throws {
        let uuid = try XCTUnwrap(Desk.b.uuid?.uuidString)
        var other = Desk.c
        other.uuid = Desk.b.uuid
        var moved = Desk.b
        moved.uuid = UUID()
        for confirmed in [true, false] {
            let url = try temporaryPreferencesURL()
            try Data("""
                {"projects":[],"menuBarLightEnabled":true,"menuBarLightDisplayTarget":{"mode":"specific",
                 "displayIDs":["\(uuid)"],"displayNames":{"\(uuid)":"原工位屏"}}}
                """.utf8).write(to: url)
            do {
                let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
                defer { fixture.shutdown() }
                fixture.startWork()
                if confirmed {
                    fixture.connect([Desk.a, Desk.b])
                    XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
                } else {
                    fixture.connect([Desk.a, other, Desk.b])
                    XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
                }
            }
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([Desk.a, other, moved])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            XCTAssertEqual(fixture.visibleFrames, [confirmed ? Desk.leftBar : MacLightDisplayFixture.builtInBar])
            XCTAssertEqual(try host.isChecked("工位屏（左侧）"), confirmed)
            XCTAssertEqual(try host.isChecked("工位屏（右侧）"), false)
            fixture.connect([Desk.a, other])
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "原工位屏，屏幕状态：未连接"))
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
            XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget.displayIDs, [uuid])
        }
    }

    func testMacLightTracksSameModelDisplayAfterSwappingPortsPrimaryAndRestarting() throws {
        let url = try temporaryPreferencesURL()
        var movedB = Desk.b
        movedB.displayID = 9
        movedB.frame = Desk.c.frame
        movedB.uuid = UUID()
        var movedC = Desk.c
        movedC.displayID = Desk.b.displayID
        movedC.frame = Desk.b.frame
        movedC.uuid = Desk.b.uuid
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([Desk.a, Desk.b, Desk.c])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("指定屏幕")
            try host.press("在「工位屏（左侧）」展示顶部灯带")
            try host.press("在「内置屏幕」展示顶部灯带")
            XCTAssertEqual(fixture.visibleFrames, [Desk.leftBar])
            fixture.connect([movedC, movedB, Desk.a], primary: movedC.displayID)
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [Desk.rightBar])
            XCTAssertEqual(try host.isChecked("工位屏（左侧）"), false)
            XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        }
        let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { restarted.shutdown() }
        restarted.connect([Desk.a, movedC, movedB])
        restarted.startWork()
        let host = restarted.host()
        defer { host.teardown() }
        XCTAssertEqual(restarted.visibleFrames, [Desk.rightBar])
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏（右侧），屏幕状态：展示中"))
    }
}
