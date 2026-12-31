@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import Combine
import QuartzCore
import XCTest

@MainActor
struct MacLightDisplayFixture {
    static let builtIn = ConnectedDisplayInfo(
        id: "A", displayID: 1, name: "内置屏幕",
        frame: NSRect(x: -15000, y: -15000, width: 900, height: 700),
        visibleFrame: NSRect(x: -15000, y: -15000, width: 900, height: 676),
        isPrimary: true, isBuiltIn: true, positionLabel: nil
    )
    static let external = ConnectedDisplayInfo(
        id: "B", displayID: 2, name: "外接屏幕",
        frame: NSRect(x: -14100, y: -15000, width: 1200, height: 800),
        visibleFrame: NSRect(x: -14100, y: -15000, width: 1200, height: 776),
        isPrimary: false, isBuiltIn: false, positionLabel: nil
    )
    static let externalBar = NSRect(x: -14100, y: -14224, width: 1200, height: 24)
    static let builtInBar = NSRect(x: -15000, y: -14324, width: 900, height: 24)

    @MainActor
    final class Screens {
        var environment = ScreenEnvironment(displays: [MacLightDisplayFixture.builtIn])
        var windows: [NSDictionary]? = []
        var frontmostPID: pid_t? = 42
        var fullScreen = true

        func makeInventory() -> ScreenInventoryMonitor {
            ScreenInventoryMonitor(
                readEnvironment: { self.environment },
                readPresentation: { (self.frontmostPID, self.fullScreen) },
                readWindows: { self.windows }
            )
        }
    }

    private static let testArea = NSRect(x: -16000, y: -16000, width: 5000, height: 5000)
    let screens: Screens
    let settings: MacMenuBarSettingsFixture
    let inventory: ScreenInventoryMonitor
    let controller: MenuBarLightController
    let subscription: AnyCancellable

    init(
        persistence: any PreferenceStoring = InMemoryPreferenceStore(),
        mediaTime: @escaping () -> CFTimeInterval = CACurrentMediaTime
    ) throws {
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(Self.testArea) }) else {
            throw XCTSkip("需要一块不会覆盖真实屏幕的测试区域")
        }
        let screens = Screens()
        self.screens = screens
        settings = MacMenuBarSettingsFixture(persistence: persistence)
        inventory = screens.makeInventory()
        controller = MenuBarLightController(screenInventory: inventory)
        inventory.trackSelection(in: settings.store)
        var previous: MenuBarStatusSignature?
        subscription = settings.store.$surfaceSnapshot.sink { [controller] snapshot in
            let status = MenuBarStatusSignature(snapshot: snapshot)
            controller.update(status, replay: status.shouldReplayWaitingFlash(after: previous), at: mediaTime())
            previous = status
        }
        settings.navigation.navigate(to: .macMenuBar)
    }

    func host() -> OffscreenViewHost<SettingsWindowView> {
        settings.host(size: MacMenuBarSettingsFixture.standard, screenInventory: inventory)
    }

    func startWork() {
        settings.store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T10:00:00Z", sessions: [
            TestSupport.aggregate(id: "claude:work", harness: .claude, state: .working, cwd: "/tmp", title: "Working")
        ]))
    }

    var visibleFrames: [NSRect] {
        NSApp.windows
            .filter { $0 is MenuBarLightPanel && $0.isVisible && Self.testArea.intersects($0.frame) }
            .map(\.frame)
            .sorted { $0.minX < $1.minX }
    }

    func shutdown() {
        subscription.cancel()
        controller.update(nil)
    }
}

@MainActor
extension SettingsConsolidationAndFocusTests {
    func testMacLightHeightAppliesToAllTargetsImmediatelyAndAfterRestart() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let both = [MacLightDisplayFixture.builtIn, MacLightDisplayFixture.external]
        let taller = [
            NSRect(x: -15000, y: -14325, width: 900, height: 25),
            NSRect(x: -14100, y: -14225, width: 1200, height: 25)
        ]
        do {
            let fixture = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
            defer { fixture.shutdown() }
            fixture.screens.environment.displays = both
            fixture.startWork()
            let host = fixture.host()
            defer { host.teardown() }
            let store = fixture.settings.store
            let mode = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "所有屏幕", role: .button))
            XCTAssertTrue(mode.accessibilityPerformPress())
            let master = try XCTUnwrap(host.findControl(exactLabel: "启用 Mac 顶部灯带", subrole: .switch))
            XCTAssertTrue(master.accessibilityPerformPress())
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar, MacLightDisplayFixture.externalBar])
            let before = store.preferences
            let height = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "灯带高度", role: .slider))
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "24 pt"))
            XCTAssertTrue(height.accessibilityPerformIncrement())
            host.pumpLayout()
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "25 pt"))
            XCTAssertEqual(fixture.visibleFrames, taller)
            XCTAssertEqual(store.preferences.menuBarLightDisplayTarget, before.menuBarLightDisplayTarget)
            XCTAssertEqual(store.preferences.menuBarLighting, before.menuBarLighting)
            XCTAssertTrue(store.preferences.menuBarLightEnabled)
            store.flushPersistence()
        }
        let restarted = try MacLightDisplayFixture(persistence: PreferenceStore(url: url))
        defer { restarted.shutdown() }
        restarted.screens.environment.displays = both
        restarted.inventory.refresh()
        restarted.startWork()
        XCTAssertEqual(restarted.visibleFrames, taller)
    }

    func testMacLightWindowPreviewFollowsHeightWithoutTurningOnDesktopLight() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let host = fixture.host()
        defer { host.teardown() }
        let height = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "灯带高度", role: .slider))
        XCTAssertTrue(height.accessibilityPerformIncrement())
        host.pumpLayout()
        let preview = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "预览「工作中」灯效", role: .button))
        XCTAssertTrue(preview.accessibilityPerformPress())
        host.pumpLayout()
        let strip = try XCTUnwrap(host.allViews().compactMap { $0 as? MenuBarLightBandView }.first)
        XCTAssertEqual(strip.band.frame.height, 25)
        XCTAssertFalse(fixture.settings.store.preferences.menuBarLightEnabled)
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertNil(fixture.settings.store.surfaceSnapshot.menuBarLightPreview)
    }

    func testMacLightRowsFollowVisiblePanelsWithoutChangingSelection() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let host = fixture.host()
        defer { host.teardown() }
        let mode = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "指定屏幕", role: .button))
        XCTAssertTrue(mode.accessibilityPerformPress())

        func check(_ status: String, visible: Bool, line: UInt = #line) throws {
            host.pumpLayout()
            let selection = try XCTUnwrap(host.findControl(exactLabel: "在「内置屏幕」展示顶部灯带", subrole: .switch))
            XCTAssertEqual((selection.accessibilityValue() as? NSNumber)?.boolValue, true, line: line)
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：\(status)"), status, line: line)
            XCTAssertEqual(fixture.visibleFrames, visible ? [MacLightDisplayFixture.builtInBar] : [], line: line)
        }

        try check("未开启", visible: false)
        let master = try XCTUnwrap(host.findControl(exactLabel: "启用 Mac 顶部灯带", subrole: .switch))
        XCTAssertTrue(master.accessibilityPerformPress())
        try check("待机", visible: false)
        fixture.startWork()
        try check("展示中", visible: true)
        XCTAssertTrue(master.accessibilityPerformPress())
        try check("未开启", visible: false)
        XCTAssertTrue(master.accessibilityPerformPress())
        try check("展示中", visible: true)
        fixture.settings.store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T10:01:00Z", sessions: []))
        try check("待机", visible: false)
    }

    func testMacLightRowsAndPanelsFollowAccessibilityChangesWithoutSessionUpdates() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        let master = try XCTUnwrap(host.findControl(exactLabel: "启用 Mac 顶部灯带", subrole: .switch))
        XCTAssertTrue(master.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])

        func windowPreview() -> MenuBarLightBandView? {
            host.allViews().compactMap { $0 as? MenuBarLightBandView }.first
        }
        func changeAccessibility() {
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                      object: nil)
            host.pumpLayout()
        }
        fixture.screens.environment.reduceMotion = true
        changeAccessibility()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "减少动态效果").isEmpty)
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "当前预览：工作中（静态").isEmpty)
        let staticPreview = try XCTUnwrap(windowPreview())
        XCTAssertNil(staticPreview.band.mask)
        XCTAssertTrue(staticPreview.band.animationKeys()?.isEmpty ?? true)
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])

        fixture.screens.environment.reduceTransparency = true
        changeAccessibility()
        XCTAssertEqual(fixture.visibleFrames, [])
        XCTAssertNil(windowPreview())
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "当前预览：工作中").isEmpty)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：系统已隐藏"))
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：展示中"))
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "降低透明度").isEmpty)

        fixture.screens.environment.reduceMotion = false
        fixture.screens.environment.reduceTransparency = false
        changeAccessibility()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：展示中"))
        XCTAssertNotNil(windowPreview()?.band.mask)
    }

    func testMacLightOnboardingTrialRespondsToAccessibilityWhileSessionLightsAreOff() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let store = fixture.settings.store
        let flow = OnboardingCoordinator(
            store: store, harnesses: fixture.settings.onboarding,
            reduceTransparency: { fixture.screens.environment.reduceTransparency }
        )
        let host = fixture.host()
        defer { host.teardown() }
        let saved = store.preferences
        flow.previewLighting(.mac, duration: .seconds(60))

        func update(reduceMotion: Bool, reduceTransparency: Bool) {
            fixture.screens.environment.reduceMotion = reduceMotion
            fixture.screens.environment.reduceTransparency = reduceTransparency
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                      object: nil)
            host.pumpLayout()
        }
        func checkTrial(animated: Bool, line: UInt = #line) throws {
            let frame = MacLightDisplayFixture.builtInBar
            XCTAssertEqual(fixture.visibleFrames, [frame], line: line)
            let panel = NSApp.windows.first { $0 is MenuBarLightPanel && $0.frame == frame && $0.isVisible }
            let band = try XCTUnwrap((panel?.contentView as? MenuBarLightBandView)?.band)
            XCTAssertGreaterThan(band.opacity, 0, line: line)
            XCTAssertEqual(band.mask != nil, animated, line: line)
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：展示中"), line: line)
        }

        host.pumpLayout()
        try checkTrial(animated: true)
        update(reduceMotion: true, reduceTransparency: false)
        try checkTrial(animated: false)
        update(reduceMotion: true, reduceTransparency: true)
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：系统已隐藏"))
        update(reduceMotion: false, reduceTransparency: false)
        try checkTrial(animated: true)
        XCTAssertEqual(store.preferences, saved)
    }

    func testMacLightRowsDistinguishUnselectedAndOfflineAndKeepRemovalAvailableWithoutScreens() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        func press(_ label: String) throws {
            let control = try XCTUnwrap(host.findAccessibilityElement(exactLabel: label), label)
            XCTAssertTrue(control.accessibilityPerformPress(), label)
            host.pumpLayout()
        }
        func connect(_ displays: [ConnectedDisplayInfo]) {
            fixture.screens.environment.displays = displays
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
            host.pumpLayout()
        }

        let both = [MacLightDisplayFixture.builtIn, MacLightDisplayFixture.external]
        let bars = [MacLightDisplayFixture.builtInBar, MacLightDisplayFixture.externalBar]
        try press("启用 Mac 顶部灯带")
        try press("所有屏幕")
        connect(both)
        XCTAssertEqual(fixture.visibleFrames, bars)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：展示中"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：展示中"))

        try press("指定屏幕")
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：未选中"))
        try press("在「外接屏幕」展示顶部灯带")
        XCTAssertEqual(fixture.visibleFrames, bars)
        connect([])
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget.displayIDs, ["A", "B"])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：未连接"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：未连接"))
        try press("移除「外接屏幕」")
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：未连接"))

        connect(both)
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：展示中"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：未选中"))
        try press("所有屏幕")
        XCTAssertEqual(fixture.visibleFrames, bars)
    }

    func testMacLightRowsReopenWithCurrentPlacementAfterSpaceAndWakeChanges() async throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.startWork()
        let resized = ConnectedDisplayInfo(
            id: "A", displayID: 1, name: "内置屏幕",
            frame: NSRect(x: -13200, y: -14200, width: 1100, height: 900),
            visibleFrame: NSRect(x: -13200, y: -14200, width: 1100, height: 876),
            isPrimary: true, isBuiltIn: true, positionLabel: nil
        )
        let resizedBar = NSRect(x: -13200, y: -13324, width: 1100, height: 24)
        let original = MacLightDisplayFixture.builtIn
        let originalBar = MacLightDisplayFixture.builtInBar
        func change(_ name: Notification.Name, _ displays: [ConnectedDisplayInfo], expected: [NSRect],
                    line: UInt = #line) async {
            fixture.screens.environment.displays = displays
            NSWorkspace.shared.notificationCenter.post(name: name, object: nil)
            await TestSupport.waitUntil { fixture.visibleFrames == expected }
            XCTAssertEqual(fixture.visibleFrames, expected, line: line)
        }
        do {
            let host = fixture.host()
            defer { host.teardown() }
            let master = try XCTUnwrap(host.findControl(exactLabel: "启用 Mac 顶部灯带", subrole: .switch))
            XCTAssertTrue(master.accessibilityPerformPress())
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [originalBar])
            await change(NSWorkspace.activeSpaceDidChangeNotification, [resized], expected: [resizedBar])
            host.pumpLayout()
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "1100 × 900"))
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：展示中"))
        }

        await change(NSWorkspace.didWakeNotification, [], expected: [])
        await change(NSWorkspace.screensDidWakeNotification, [original], expected: [originalBar])
        let reopened = fixture.host()
        defer { reopened.teardown() }
        XCTAssertNotNil(reopened.findAccessibilityElement(exactLabel: "900 × 700"))
        XCTAssertNotNil(reopened.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：展示中"))
        XCTAssertEqual(fixture.visibleFrames, [originalBar])
    }

    func testMacLightStaysOnBothScreensWithoutMenuBarsOrSeparateSpaces() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.screens.environment.displays.append(MacLightDisplayFixture.external)
        fixture.startWork()
        let host = fixture.host()
        defer { host.teardown() }
        let master = try XCTUnwrap(host.findControl(exactLabel: "启用 Mac 顶部灯带", subrole: .switch))
        XCTAssertTrue(master.accessibilityPerformPress())
        let all = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "所有屏幕", role: .button))
        XCTAssertTrue(all.accessibilityPerformPress())
        XCTAssertTrue(fixture.settings.store.edit(.menuBarIconEnabled(false)))
        for (visible, separate) in [(true, true), (false, true), (false, false), (true, false)] {
            fixture.screens.environment.menuBarVisible = visible
            fixture.screens.environment.screensHaveSeparateSpaces = separate
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
            host.pumpLayout()
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar, MacLightDisplayFixture.externalBar])
            for name in ["内置屏幕", "外接屏幕"] {
                XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "\(name)，屏幕状态：展示中"))
            }
            XCTAssertTrue(host.findAccessibilityElements(labelContains: "副屏无法展示").isEmpty)
            XCTAssertTrue(host.findAccessibilityElements(labelContains: "无独立菜单栏").isEmpty)
        }
    }
}
