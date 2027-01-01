@testable import AgentDeckDomain
import AgentDeckTestSupport
@testable import AgentDeckUI
import AppKit
import XCTest

final class ScreenDisplayLayoutAndIdentityUnitTests: XCTestCase {
    private typealias Device = ScreenDisplayIdentity.OnlineDisplay

    @MainActor
    private enum Desk {
        static let a = Device(
            displayID: 1, vendor: 1, model: 2, serial: 100, isBuiltIn: true,
            name: "内置屏幕", frame: MacLightDisplayFixture.builtIn.frame
        )
        static let b = Device(
            displayID: 2, vendor: 3, model: 4, serial: 200, uuid: UUID(),
            name: "工位屏", frame: MacLightDisplayFixture.external.frame
        )
        static let c = Device(
            displayID: 3, vendor: 3, model: 4, serial: 300, uuid: UUID(),
            name: "工位屏", frame: NSRect(x: -12900, y: -15000, width: 1200, height: 800)
        )
        static let leftBar = MacLightDisplayFixture.externalBar
        static let rightBar = NSRect(x: -12900, y: -14224, width: 1200, height: 24)
    }

    private func frames(screens: [NSRect], target: ScreenLightDisplayTarget = .all) -> [NSRect] {
        let displays = screens.enumerated().map { index, frame in
            ConnectedDisplayInfo(
                identity: .init(uuid: "screen-\(index)"), displayID: UInt32(index + 1), name: "显示器 \(index + 1)",
                frame: frame, isPrimary: index == 0, isBuiltIn: false, positionLabel: nil
            )
        }
        return ScreenLightLayout(environment: ScreenEnvironment(displays: displays), selection: target).frames
    }

    @MainActor
    func testTopLightUses24PointsAcrossTheFullScreenWidthRegardlessOfMenuBarHeight() {
        let laptop = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        let external = NSRect(x: -1920, y: -120, width: 1920, height: 1080)
        let above = NSRect(x: -180, y: 1117, width: 2560, height: 1440)
        XCTAssertEqual(frames(screens: [laptop, external, above]), [
            NSRect(x: 0, y: 1093, width: 1728, height: 24),
            NSRect(x: -1920, y: 936, width: 1920, height: 24),
            NSRect(x: -180, y: 2533, width: 2560, height: 24)
        ])
        XCTAssertNil(MenuBarLightController.frame(screen: .zero))
    }

    func testAllScreensDeduplicatesIdenticalDesktopsAndPreservesEachTopEdge() {
        let laptop = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        let external = NSRect(x: -1920, y: 0, width: 1920, height: 1080)
        let laptopBar = NSRect(x: 0, y: 1093, width: 1728, height: 24)
        let externalBar = NSRect(x: -1920, y: 1056, width: 1920, height: 24)
        XCTAssertEqual(frames(screens: [laptop, laptop]), [laptopBar])
        XCTAssertEqual(frames(screens: [external, laptop]), [externalBar, laptopBar])
        XCTAssertEqual(frames(screens: [laptop]), [laptopBar])
    }

    func testMultiScreenDisplayTargetFiltersSpecificScreensAllScreensAndNormalizes() throws {
        let primary = NSRect(x: 0, y: 0, width: 1728, height: 1117)
        let leftExternal = NSRect(x: -2560, y: 0, width: 2560, height: 1440)
        let rightExternal = NSRect(x: 1728, y: 0, width: 2560, height: 1440)
        let primaryBar = NSRect(x: 0, y: 1093, width: 1728, height: 24)
        let leftBar = NSRect(x: -2560, y: 1416, width: 2560, height: 24)
        let rightBar = NSRect(x: 1728, y: 1416, width: 2560, height: 24)
        let screens = [primary, leftExternal, rightExternal]

        XCTAssertEqual(frames(screens: screens, target: .all), [primaryBar, leftBar, rightBar])

        let onlyRight = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["screen-2"])
        XCTAssertEqual(frames(screens: screens, target: onlyRight), [rightBar])

        let pair = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["screen-0", "screen-1"])
        XCTAssertEqual(frames(screens: screens, target: pair), [primaryBar, leftBar])

        let unplugged = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["UUID-HOME-TV"])
        XCTAssertEqual(frames(screens: screens, target: unplugged), [primaryBar])

        let noneSelected = ScreenLightDisplayTarget(mode: .specific, displayIDs: [])
        XCTAssertEqual(frames(screens: screens, target: noneSelected), [primaryBar])

        let messy = ScreenLightDisplayTarget(
            mode: .specific,
            displayIDs: [" UUID-A ", "", "UUID-A", "UUID-B"],
            displayNames: ["UUID-A": " Studio Display ", "UUID-ORPHAN": "Old Monitor", "UUID-B": "   "]
        ).normalized()
        XCTAssertEqual(messy.displayIDs, ["UUID-A", "UUID-B"])
        XCTAssertEqual(messy.displayNames, ["UUID-A": "Studio Display"])

        let encoded = try JSONEncoder().encode(messy)
        XCTAssertEqual(try JSONDecoder().decode(ScreenLightDisplayTarget.self, from: encoded), messy)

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

    @MainActor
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
}
