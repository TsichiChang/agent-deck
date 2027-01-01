@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
@testable import AgentDeckUI
import AppKit
import XCTest

private typealias OnlineDevice = ScreenDisplayIdentity.OnlineDisplay

@MainActor
private enum IdentityDesk {
    static let a = OnlineDevice(
        displayID: 1, vendor: 1, model: 2, serial: 100, isBuiltIn: true,
        name: "内置屏幕", frame: MacLightDisplayFixture.builtIn.frame
    )
    static let b = OnlineDevice(
        displayID: 2, vendor: 3, model: 4, serial: 200, uuid: UUID(),
        name: "工位屏", frame: MacLightDisplayFixture.external.frame
    )
    static let c = OnlineDevice(
        displayID: 3, vendor: 3, model: 4, serial: 300, uuid: UUID(),
        name: "工位屏", frame: NSRect(x: -12900, y: -15000, width: 1200, height: 800)
    )
    static let leftBar = MacLightDisplayFixture.externalBar
    static let rightBar = NSRect(x: -12900, y: -14224, width: 1200, height: 24)
}

@MainActor
final class MacLightIdentityComponentTests: XCTestCase {
    private func temporaryPreferencesURL() throws -> URL {
        try LightingTemporaryFiles.makePreferencesURL(prefix: "mac-light-id") { block in
            self.addTeardownBlock(block)
        }
    }

    func testMacLightKeepsConflictSeenBeforeSelectionAcrossReconnectAndRestart() throws {
        let url = try temporaryPreferencesURL()
        var c = IdentityDesk.c
        c.serial = IdentityDesk.b.serial
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("所有屏幕")
            fixture.connect([IdentityDesk.b, IdentityDesk.a, c])
            fixture.connect([IdentityDesk.b, IdentityDesk.a])
            host.pumpLayout()
            try host.press("仅此屏幕")
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
            fixture.connect([IdentityDesk.a])
            fixture.connect([IdentityDesk.a, c])
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            XCTAssertEqual(try host.isChecked("工位屏"), false)
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏，屏幕状态：未连接"))
            fixture.settings.store.flushPersistence()
        }
        let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { restarted.shutdown() }
        restarted.connect([IdentityDesk.a, c])
        restarted.startWork()
        XCTAssertEqual(restarted.visibleFrames, [MacLightDisplayFixture.builtInBar])
        restarted.connect([IdentityDesk.a, c, IdentityDesk.b])
        XCTAssertEqual(restarted.visibleFrames, [IdentityDesk.leftBar])
    }

    func testMacLightRecoversOriginalUniqueUUIDOnlyWhenSerialIsMissingAndUnclaimed() throws {
        let url = try temporaryPreferencesURL()
        var b = IdentityDesk.b
        b.serial = 0
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([b, IdentityDesk.a])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("仅此屏幕")
            fixture.connect([IdentityDesk.a, IdentityDesk.b])
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
            fixture.settings.store.flushPersistence()
        }
        let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { fixture.shutdown() }
        fixture.connect([IdentityDesk.a, b])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
        XCTAssertEqual(try host.isChecked("工位屏"), true)
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "设备标识重复，无法确认"))
        var moved = IdentityDesk.b
        moved.uuid = nil
        moved.frame = IdentityDesk.c.frame
        moved.displayID = 4
        fixture.connect([IdentityDesk.a, b, moved])
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar], "已按序列号确认的设备优先")
    }

    func testMacLightRejectsUUIDFallbackAfterADifferentSerialUsedThatUUID() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.connect([IdentityDesk.b, IdentityDesk.a])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("仅此屏幕")
        var other = IdentityDesk.c
        other.uuid = IdentityDesk.b.uuid
        fixture.connect([IdentityDesk.a, other])
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        other.serial = 0
        fixture.connect([IdentityDesk.a, other])
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        fixture.connect([IdentityDesk.a, IdentityDesk.b])
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
    }

    func testMacLightCanSelectNewScreenReusingOldUUIDWhileOriginalScreenIsOnline() throws {
        let url = try temporaryPreferencesURL()
        let uuid = try XCTUnwrap(IdentityDesk.b.uuid?.uuidString)
        try Data("""
            {"projects":[],"menuBarLightEnabled":true,"menuBarLightDisplayTarget":{"mode":"specific",
             "displayIDs":["\(uuid)"],"displayNames":{"\(uuid)":"原工位屏"}}}
            """.utf8).write(to: url)
        var moved = IdentityDesk.b
        moved.uuid = UUID()
        var c = IdentityDesk.c
        c.serial = 0
        c.uuid = IdentityDesk.b.uuid
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([IdentityDesk.a, IdentityDesk.b])
            fixture.startWork()
            fixture.connect([IdentityDesk.a, moved, c])
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("在「工位屏（右侧）」展示顶部灯带")
            XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar, IdentityDesk.rightBar])
            fixture.settings.store.flushPersistence()
        }
        do {
            let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { restarted.shutdown() }
            restarted.connect([c, moved, IdentityDesk.a])
            restarted.startWork()
            XCTAssertEqual(restarted.visibleFrames, [IdentityDesk.leftBar, IdentityDesk.rightBar])
            restarted.connect([IdentityDesk.a, IdentityDesk.b])
            XCTAssertEqual(restarted.visibleFrames, [IdentityDesk.leftBar])
            restarted.connect([c, IdentityDesk.a])
            XCTAssertEqual(restarted.visibleFrames, [IdentityDesk.rightBar])
            let host = restarted.host()
            defer { host.teardown() }
            try host.press("在「工位屏」展示顶部灯带")
            XCTAssertEqual(restarted.visibleFrames, [MacLightDisplayFixture.builtInBar])
            XCTAssertEqual(restarted.settings.store.preferences.menuBarLightDisplayTarget.displayIDs, [uuid])
            try host.press("在「工位屏」展示顶部灯带")
            XCTAssertEqual(restarted.visibleFrames, [IdentityDesk.rightBar])
            try host.press("在「工位屏」展示顶部灯带")
            restarted.connect([c, moved, IdentityDesk.a])
            host.pumpLayout()
            XCTAssertEqual(restarted.visibleFrames, [IdentityDesk.leftBar])
            try host.press("所有屏幕")
            try host.press("仅此屏幕")
            XCTAssertEqual(restarted.visibleFrames, [IdentityDesk.rightBar])
            restarted.connect([IdentityDesk.a, moved])
            XCTAssertEqual(restarted.visibleFrames, [MacLightDisplayFixture.builtInBar])
            restarted.settings.store.flushPersistence()
        }
        let single = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { single.shutdown() }
        single.connect([IdentityDesk.a, IdentityDesk.b])
        single.startWork()
        XCTAssertEqual(single.visibleFrames, [MacLightDisplayFixture.builtInBar])
        single.connect([IdentityDesk.a, moved, c])
        XCTAssertEqual(single.visibleFrames, [IdentityDesk.rightBar])
    }

    func testMacLightKeepsReusedUUIDUntrustedWhenSelectingOtherSerialOrSwitchingPortsBack() throws {
        for selectReplacement in [false, true] {
            let fixture = try MacLightDisplayFixture()
            defer { fixture.shutdown() }
            fixture.connect([IdentityDesk.b, IdentityDesk.a])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("仅此屏幕")
            var c = IdentityDesk.c
            c.uuid = IdentityDesk.b.uuid
            var moved = IdentityDesk.b
            moved.uuid = UUID()
            var unknown = selectReplacement ? IdentityDesk.b : c
            unknown.serial = 0
            if selectReplacement {
                fixture.connect([c, IdentityDesk.a])
                host.pumpLayout()
                try host.press("所有屏幕")
                try host.press("仅此屏幕")
                XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
            } else {
                fixture.connect([IdentityDesk.a, moved, c])
                fixture.connect([IdentityDesk.a, IdentityDesk.b])
                XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
            }
            fixture.connect([IdentityDesk.a, unknown])
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            fixture.connect([IdentityDesk.a, selectReplacement ? c : IdentityDesk.b])
            XCTAssertEqual(fixture.visibleFrames, [selectReplacement ? IdentityDesk.rightBar : IdentityDesk.leftBar])
        }
    }

    func testMacLightRetainsUUIDConflictWhenRestartingOnAnotherPort() throws {
        try checkReusedPortAfterRestart(moveFirst: false)
    }

    func testMacLightRetainsConflictWhenAnotherScreenReusesTheOldPortAfterTheMove() throws {
        try checkReusedPortAfterRestart(moveFirst: true)
    }

    private func checkReusedPortAfterRestart(moveFirst: Bool) throws {
        let url = try temporaryPreferencesURL()
        var c = IdentityDesk.c
        c.uuid = IdentityDesk.b.uuid
        var moved = IdentityDesk.b
        moved.uuid = UUID()
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([IdentityDesk.b, IdentityDesk.a])
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("仅此屏幕")
            if moveFirst { fixture.connect([IdentityDesk.a, moved]) }
            fixture.connect([IdentityDesk.a, moved, c])
            fixture.settings.store.flushPersistence()
        }
        let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { restarted.shutdown() }
        restarted.connect([IdentityDesk.a, IdentityDesk.b])
        restarted.startWork()
        XCTAssertEqual(restarted.visibleFrames, [IdentityDesk.leftBar])
        c.serial = 0
        restarted.connect([IdentityDesk.a, c])
        XCTAssertEqual(restarted.visibleFrames, [MacLightDisplayFixture.builtInBar])
    }

    func testMacLightExcludesFormerPortOwnerWhenChoosingReplacementWhileOwnerIsOffline() throws {
        var moved = IdentityDesk.b
        moved.uuid = UUID()
        var c = IdentityDesk.c
        c.uuid = IdentityDesk.b.uuid
        c.serial = 0
        for addFirst in [false, true] {
            let fixture = try MacLightDisplayFixture()
            defer { fixture.shutdown() }
            fixture.connect([IdentityDesk.b, IdentityDesk.a])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("仅此屏幕")
            fixture.connect([IdentityDesk.a, moved])
            fixture.connect([c, IdentityDesk.a])
            host.pumpLayout()
            if addFirst {
                try host.press("在「工位屏」展示顶部灯带")
                fixture.connect([c, IdentityDesk.a, moved])
                host.pumpLayout()
                XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar, IdentityDesk.rightBar])
            }
            try host.press("所有屏幕")
            try host.press("仅此屏幕")
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
            fixture.connect([IdentityDesk.a, IdentityDesk.b])
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            fixture.connect([IdentityDesk.a, moved, c])
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
        }
    }

    func testMacLightTracksMirrorMembersButDrawsOnlyOnceOnTheSourceUntilExtendedAgain() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.connect([IdentityDesk.a, IdentityDesk.b, IdentityDesk.c])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("指定屏幕")
        try host.press("在「工位屏（左侧）」展示顶部灯带")
        try host.press("在「内置屏幕」展示顶部灯带")
        let single = fixture.settings.store.preferences.menuBarLightDisplayTarget
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])

        var b = IdentityDesk.b
        var c = IdentityDesk.c
        swap(&b.frame, &c.frame)
        fixture.connect([IdentityDesk.a, c, b])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        b.serial = 0
        b.uuid = nil
        fixture.connect([IdentityDesk.a, c, b])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏（左侧），屏幕状态：未连接"))

        var member = IdentityDesk.b
        member.name = ""
        member.frame = .zero
        fixture.connect([IdentityDesk.a, member])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [])
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "暂时没有可用画面"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "显示器 2，屏幕状态：画面暂不可用"))
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "显示器 2，屏幕状态：待机"))
        member.mirrorSource = IdentityDesk.c.displayID
        fixture.connect([IdentityDesk.a, member, IdentityDesk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "工位屏（左侧），屏幕状态：未连接"))
        XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, single)
        let source = "工位屏（镜像组 1，源屏）"
        let mirrored = "显示器 2（镜像组 1，副屏 1）"
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "\(source)，屏幕状态：展示中"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "\(mirrored)，屏幕状态：展示中"))
        XCTAssertEqual(try host.isChecked(source), false)
        XCTAssertEqual(try host.isChecked(mirrored), true)
        fixture.screens.windows = [MacLightDisplayFixture.window(CGRect(x: 2100, y: -100, width: 1200, height: 800))]
        try host.press("全屏时隐藏灯带")
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "\(source)，屏幕状态：全屏已隐藏"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "\(mirrored)，屏幕状态：全屏已隐藏"))
        XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, single)
        fixture.screens.windows = []
        fixture.connect([IdentityDesk.a, IdentityDesk.b, IdentityDesk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), false)

        member = IdentityDesk.b
        member.mirrorSource = IdentityDesk.c.displayID
        fixture.connect([IdentityDesk.a, member, IdentityDesk.c])
        host.pumpLayout()
        try host.press("在「\(source)」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
        XCTAssertEqual(try host.isChecked(source), true)
        XCTAssertEqual(try host.isChecked("工位屏（镜像组 1，副屏 1）"), true)
        let pair = fixture.settings.store.preferences.menuBarLightDisplayTarget
        fixture.connect([IdentityDesk.a, IdentityDesk.b, IdentityDesk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar, IdentityDesk.rightBar])
        XCTAssertEqual(try host.isChecked("工位屏（左侧）"), true)
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, pair)
    }

    func testMacLightWaitsForFirstSpecificChoiceWhenThePrimaryCannotBeIdentified() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        var primary = IdentityDesk.a
        primary.serial = 0
        fixture.connect([primary, IdentityDesk.b])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("所有屏幕")
        try host.press("指定屏幕")
        XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, .all)
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar, IdentityDesk.leftBar])
        try host.press("在「工位屏」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
        XCTAssertEqual(try host.isChecked("工位屏"), true)
        try host.press("在「工位屏」展示顶部灯带")
        XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, .primary)
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
    }

    func testMacLightTracksUniqueUUIDWhenHardwareDetailsAreMissingAndRejectsUnidentifiedScreens() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.startWork()
        var b = IdentityDesk.b
        b.serial = 0
        var c = IdentityDesk.c
        c.serial = .max
        c.uuid = UUID(uuidString: "00000000-0000-0000-0000-000000000000")
        fixture.connect([IdentityDesk.a, b, c])
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("指定屏幕")
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "无法识别设备"))
        XCTAssertNil(host.findControl(exactLabel: "在「工位屏（右侧）」展示顶部灯带", subrole: .switch))
        try host.press("在「工位屏（左侧）」展示顶部灯带")
        try host.press("在「内置屏幕」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])

        b.displayID = 20
        b.serial = 200
        fixture.connect([IdentityDesk.a, b])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
        XCTAssertEqual(try host.isChecked("工位屏"), true)
        b.serial = 0
        b.displayID = IdentityDesk.b.displayID
        b.uuid = nil
        fixture.connect([IdentityDesk.a, b])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏（左侧），屏幕状态：未连接"))
        try host.press("所有屏幕")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar, IdentityDesk.leftBar])
    }

    func testMacLightTracksLegacyUUIDAndHardwareChoicesWithoutRestoringTemporaryNumbers() throws {
        let url = try temporaryPreferencesURL()
        let uuid = try XCTUnwrap(IdentityDesk.b.uuid?.uuidString)
        let json = """
        {"projects":[],"menuBarLightEnabled":true,"menuBarLightDisplayTarget":{"mode":"specific",
         "displayIDs":["\(uuid)","cg-3-4-300-999","cg-1","screen-index-0","cg-1-2-0-1"],
         "displayNames":{"\(uuid)":"原左屏","cg-3-4-300-999":"原右屏","cg-1":"旧编号",
                         "screen-index-0":"旧位置","cg-1-2-0-1":"无序列号"}}}
        """
        try Data(json.utf8).write(to: url)
        let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { fixture.shutdown() }
        fixture.connect([IdentityDesk.a, IdentityDesk.b, IdentityDesk.c])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar, IdentityDesk.rightBar])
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
        var duplicate = IdentityDesk.c
        duplicate.uuid = IdentityDesk.b.uuid
        fixture.connect([IdentityDesk.a, IdentityDesk.b, duplicate])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar, IdentityDesk.rightBar])
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "原左屏，屏幕状态：未连接"))
        XCTAssertEqual(try host.isChecked("工位屏（左侧）"), true)
        fixture.connect([IdentityDesk.a, IdentityDesk.b, IdentityDesk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar, IdentityDesk.rightBar])
        try host.press("在「工位屏（左侧）」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
        try host.press("在「工位屏（右侧）」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        let saved = PreferenceStore(url: url).load(defaultProject: nil).value
        XCTAssertEqual(saved.menuBarLightDisplayTarget.displayIDs, ["cg-1", "screen-index-0", "cg-1-2-0-1"])
    }

    func testMacLightTracksOnlyUnambiguousDevicesThenTemporarilyUsesPrimaryUntilRecovery() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.connect([IdentityDesk.a, IdentityDesk.b, IdentityDesk.c])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("指定屏幕")
        try host.press("在「工位屏（左侧）」展示顶部灯带")
        try host.press("在「工位屏（右侧）」展示顶部灯带")
        try host.press("在「内置屏幕」展示顶部灯带")
        let saved = fixture.settings.store.preferences.menuBarLightDisplayTarget
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar, IdentityDesk.rightBar])

        var duplicate = IdentityDesk.b
        duplicate.displayID = 4
        duplicate.name = "备用屏"
        duplicate.frame.origin.y += 800
        fixture.connect([IdentityDesk.a, IdentityDesk.b, duplicate, IdentityDesk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏（左侧），屏幕状态：未连接"))
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "备用屏，屏幕状态：未选中"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏（左侧），屏幕状态：未选中"))

        fixture.connect([IdentityDesk.a, duplicate, IdentityDesk.b])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertEqual(try host.isChecked("内置屏幕"), false)
        fixture.connect([IdentityDesk.a, IdentityDesk.b])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertEqual(try host.isChecked("工位屏"), false)
        fixture.connect([IdentityDesk.a, IdentityDesk.b, IdentityDesk.c])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        let retained = fixture.settings.store.preferences.menuBarLightDisplayTarget
        XCTAssertEqual(retained.displayIDs, saved.displayIDs)
        XCTAssertEqual(retained.displayNames, saved.displayNames)
    }

    func testMacLightRemembersHardwareConflictWhenOnlyTheOtherDisplayReturnsAfterRestart() throws {
        let url = try temporaryPreferencesURL()
        var other = IdentityDesk.c
        other.serial = IdentityDesk.b.serial
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([IdentityDesk.a, IdentityDesk.b])
            fixture.startWork()
            do {
                let host = fixture.host()
                defer { host.teardown() }
                try host.press("启用 Mac 顶部灯带")
                try host.press("指定屏幕")
                try host.press("在「工位屏」展示顶部灯带")
                try host.press("在「内置屏幕」展示顶部灯带")
                XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
            }
            fixture.connect([IdentityDesk.a, IdentityDesk.b, other])
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
            fixture.connect([IdentityDesk.a, other])
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        }
        let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { fixture.shutdown() }
        fixture.connect([IdentityDesk.a, other])
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        XCTAssertEqual(try host.isChecked("工位屏"), false)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏，屏幕状态：未连接"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        try host.press("在「工位屏」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
        XCTAssertEqual(try host.isChecked("工位屏"), true)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏，屏幕状态：未连接"))
        try host.press("在「工位屏」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        var mirror = IdentityDesk.b
        mirror.mirrorSource = other.displayID
        fixture.connect([IdentityDesk.a, mirror, other])
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
        fixture.connect([IdentityDesk.a, IdentityDesk.b, other])
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
        XCTAssertEqual(try host.isChecked("工位屏（左侧）"), true)
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), false)
    }

    func testMacLightOnlyThisScreenReplacesTheOfflineChoiceWithTheSameSerialAcrossRestart() throws {
        let url = try temporaryPreferencesURL()
        var other = IdentityDesk.c
        other.serial = IdentityDesk.b.serial
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([IdentityDesk.a, IdentityDesk.b])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("指定屏幕")
            try host.press("在「工位屏」展示顶部灯带")
            try host.press("在「内置屏幕」展示顶部灯带")
            fixture.connect([IdentityDesk.a, IdentityDesk.b, other])
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
            fixture.connect([other, IdentityDesk.a])
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            try host.press("所有屏幕")
            try host.press("仅此屏幕")
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
            XCTAssertEqual(try host.isChecked("工位屏"), true)
            XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
            fixture.connect([IdentityDesk.a, IdentityDesk.b])
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            fixture.connect([IdentityDesk.a, IdentityDesk.b, other])
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
            XCTAssertEqual(try host.isChecked("工位屏（左侧）"), false)
            XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        }
        let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { restarted.shutdown() }
        restarted.connect([IdentityDesk.a, IdentityDesk.b])
        restarted.startWork()
        XCTAssertEqual(restarted.visibleFrames, [MacLightDisplayFixture.builtInBar])
        restarted.connect([IdentityDesk.a, IdentityDesk.b, other])
        XCTAssertEqual(restarted.visibleFrames, [IdentityDesk.rightBar])
    }

    func testMacLightRemembersACollisionFirstSeenWhileCheckingFullScreenForATrial() throws {
        let url = try temporaryPreferencesURL()
        var other = IdentityDesk.c
        other.serial = IdentityDesk.b.serial
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([IdentityDesk.a, IdentityDesk.b])
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("全屏时隐藏灯带")
            try host.press("指定屏幕")
            try host.press("在「工位屏」展示顶部灯带")
            try host.press("在「内置屏幕」展示顶部灯带")
            fixture.screens.environment.displays = ScreenDisplayIdentity.connectedDisplays(
                online: [IdentityDesk.a, IdentityDesk.b, other], primary: 1
            )
            try host.press("在选中屏幕试灯")
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
            XCTAssertEqual(try host.isChecked("工位屏（左侧）"), true)
        }
        let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { fixture.shutdown() }
        fixture.connect([IdentityDesk.a, other])
        fixture.startWork()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
    }

    func testMacLightOnlyAssociatesLegacyUUIDWithConfirmedHardwareBeforePortSwap() throws {
        let uuid = try XCTUnwrap(IdentityDesk.b.uuid?.uuidString)
        var other = IdentityDesk.c
        other.uuid = IdentityDesk.b.uuid
        var moved = IdentityDesk.b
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
                    fixture.connect([IdentityDesk.a, IdentityDesk.b])
                    XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
                } else {
                    fixture.connect([IdentityDesk.a, other, IdentityDesk.b])
                    XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
                }
            }
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([IdentityDesk.a, other, moved])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            XCTAssertEqual(fixture.visibleFrames, [confirmed ? IdentityDesk.leftBar : MacLightDisplayFixture.builtInBar])
            XCTAssertEqual(try host.isChecked("工位屏（左侧）"), confirmed)
            XCTAssertEqual(try host.isChecked("工位屏（右侧）"), false)
            fixture.connect([IdentityDesk.a, other])
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "原工位屏，屏幕状态：未连接"))
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
            XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget.displayIDs, [uuid])
        }
    }

    func testMacLightTracksSameModelDisplayAfterSwappingPortsPrimaryAndRestarting() throws {
        let url = try temporaryPreferencesURL()
        var movedB = IdentityDesk.b
        movedB.displayID = 9
        movedB.frame = IdentityDesk.c.frame
        movedB.uuid = UUID()
        var movedC = IdentityDesk.c
        movedC.displayID = IdentityDesk.b.displayID
        movedC.frame = IdentityDesk.b.frame
        movedC.uuid = IdentityDesk.b.uuid
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.connect([IdentityDesk.a, IdentityDesk.b, IdentityDesk.c])
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            try host.press("启用 Mac 顶部灯带")
            try host.press("指定屏幕")
            try host.press("在「工位屏（左侧）」展示顶部灯带")
            try host.press("在「内置屏幕」展示顶部灯带")
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.leftBar])
            fixture.connect([movedC, movedB, IdentityDesk.a], primary: movedC.displayID)
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [IdentityDesk.rightBar])
            XCTAssertEqual(try host.isChecked("工位屏（左侧）"), false)
            XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        }
        let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { restarted.shutdown() }
        restarted.connect([IdentityDesk.a, movedC, movedB])
        restarted.startWork()
        let host = restarted.host()
        defer { host.teardown() }
        XCTAssertEqual(restarted.visibleFrames, [IdentityDesk.rightBar])
        XCTAssertEqual(try host.isChecked("工位屏（右侧）"), true)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "工位屏（右侧），屏幕状态：展示中"))
    }
}
