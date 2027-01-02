@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
@testable import AgentDeckUI
import AppKit
import XCTest

@MainActor
final class MacMenuBarSettingsComponentTests: XCTestCase {
    private func temporaryPreferencesURL() throws -> URL {
        try LightingTemporaryFiles.makePreferencesURL(prefix: "mac-strip") { block in
            self.addTeardownBlock(block)
        }
    }

    func testSidebarOpensMacStripEditorWithoutT3OrKeyboard() throws {
        let fixture = MacMenuBarSettingsFixture()
        let host = fixture.host()
        defer { host.teardown() }
        let sidebar = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "Mac 顶部灯带", role: .button))
        XCTAssertTrue(sidebar.accessibilityPerformPress())
        host.pumpLayout(duration: 0.2)
        XCTAssertEqual(fixture.navigation.selectedPane, .macMenuBar)
        XCTAssertNotNil(host.findControl(exactLabel: "启用 Mac 顶部灯带", subrole: .switch))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "Mac 顶部灯带预览"))
        XCTAssertEqual(host.findAccessibilityElements(role: .button, labelContains: "Mac 顶部灯带").count, 1)
    }

    func testGeneralEditsOnlyTheMenuBarIconAndMacStripSwitchPersistsIndependently() throws {
        let url = try temporaryPreferencesURL()
        let fixture = MacMenuBarSettingsFixture(persistence: PreferenceStore(url: url))
        let store = fixture.store
        let navigation = fixture.navigation
        let host = fixture.host()
        defer { host.teardown() }

        XCTAssertNil(host.findControl(exactLabel: "启用 Mac 顶部灯带", subrole: .switch))
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "配置灯带与屏幕…"))
        let style = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "图标与光点", role: .button))
        XCTAssertTrue(style.accessibilityPerformPress())
        host.pumpLayout()
        let icon = try XCTUnwrap(host.findControl(exactLabel: "显示菜单栏图标", subrole: .switch))
        XCTAssertTrue(icon.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertFalse(store.preferences.menuBarIconEnabled)
        XCTAssertFalse(store.preferences.menuBarLightEnabled)

        navigation.navigate(to: .macMenuBar)
        host.pumpLayout()
        let strip = try XCTUnwrap(host.findControl(exactLabel: "启用 Mac 顶部灯带", subrole: .switch))
        XCTAssertTrue(strip.accessibilityPerformPress())
        host.pumpLayout()
        let saved = PreferenceStore(url: url).load(defaultProject: nil).value
        XCTAssertTrue(saved.menuBarLightEnabled)
        XCTAssertFalse(saved.menuBarIconEnabled)
        XCTAssertEqual(saved.menuBarStyle, .statusDot)
        XCTAssertTrue(store.surfaceSnapshot.menuBarLightEnabled)
        XCTAssertFalse(store.surfaceSnapshot.menuBarIconEnabled)
    }

    func testMacStripEditorPersistsPresetScreenPriorityAndTransitionWithoutKeyboard() throws {
        let url = try temporaryPreferencesURL()
        let fixture = MacMenuBarSettingsFixture(persistence: PreferenceStore(url: url))
        let store = fixture.store
        let navigation = fixture.navigation
        let fakeScreens = MacLightDisplayFixture.Screens()
        fakeScreens.environment.displays = [MacLightDisplayFixture.builtIn, MacLightDisplayFixture.external]
        navigation.navigate(to: .macMenuBar)
        let host = fixture.host(screenInventory: fakeScreens.makeInventory())
        defer { host.teardown() }

        func press(_ label: String) throws {
            let button = try XCTUnwrap(host.findAccessibilityElement(exactLabel: label, role: .button), label)
            XCTAssertTrue(host.window.frame.contains(button.accessibilityFrame()), label)
            XCTAssertTrue(button.accessibilityPerformPress(), label)
            host.pumpLayout()
        }
        try press("柔和护眼")
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "整体亮度", role: .slider))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "72%"))
        navigation.navigate(to: .macMenuBar, highlight: "menubar-light-displays")
        host.pumpLayout(duration: 0.25)
        try press("指定屏幕")
        let chosen = store.surfaceSnapshot.menuBarLightDisplayTarget
        XCTAssertEqual(chosen.mode, .specific)
        XCTAssertEqual(chosen.displayIDs, ["A"])
        navigation.navigate(to: .macMenuBar, highlight: "menubar-light-rules")
        host.pumpLayout(duration: 0.25)
        try press("上移「等待输入或审批」优先级")
        navigation.navigate(to: .macMenuBar, highlight: "menubar-light-transition")
        host.pumpLayout(duration: 0.25)
        let instant = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "立即").first)
        XCTAssertTrue(instant.accessibilityPerformPress())
        navigation.navigate(to: .general)
        host.pumpLayout()

        let saved = PreferenceStore(url: url).load(defaultProject: nil).value
        XCTAssertEqual(saved.menuBarLightDisplayTarget, chosen)
        XCTAssertEqual(saved.menuBarLighting.brightness, 0.72, accuracy: 0.001)
        XCTAssertEqual(saved.menuBarLighting.rule(for: .working).style, .breath)
        XCTAssertEqual(saved.menuBarLighting.priorityOrder.first, .waitingInput)
        XCTAssertEqual(saved.menuBarLighting.transitionSeconds, 0)
        XCTAssertEqual(saved.menuBarLighting, store.surfaceSnapshot.menuBarLighting)
        XCTAssertEqual(saved.lighting, .standard)
    }

    func testReselectingHighlightedSearchResultScrollsToItAgain() throws {
        let fixture = MacMenuBarSettingsFixture()
        fixture.navigation.searchQuery = "多屏"
        let inventory = ScreenInventoryMonitor(readEnvironment: {
            ScreenEnvironment(displays: ScreenDisplayIdentity.connectedDisplays(), reduceTransparency: false, reduceMotion: false)
        })
        let host = fixture.host(screenInventory: inventory)
        defer { host.teardown() }
        let result = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "顶部灯带显示屏幕").first)
        XCTAssertTrue(result.accessibilityPerformPress())
        host.pumpLayout(duration: 0.3)
        let target = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "指定屏幕", role: .button))
        let lowerControl = try XCTUnwrap(host.findControl(exactLabel: "上移「工作中」优先级"))
        let clip = try XCTUnwrap(lowerControl.enclosingScrollView?.contentView)
        let viewport = host.window.convertToScreen(clip.convert(clip.bounds, to: nil))
        XCTAssertTrue(viewport.contains(target.accessibilityFrame()))
        let bottomY = clip.isFlipped ? clip.documentRect.maxY - clip.bounds.height : clip.documentRect.minY
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: bottomY))
        clip.enclosingScrollView?.reflectScrolledClipView(clip)
        host.pumpLayout(duration: 0.4)
        if viewport.intersects(target.accessibilityFrame()) {
            lowerControl.scrollToVisible(lowerControl.bounds)
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: bottomY))
            clip.enclosingScrollView?.reflectScrolledClipView(clip)
            host.pumpLayout(duration: 0.4)
        }
        XCTAssertFalse(viewport.intersects(target.accessibilityFrame()))
        XCTAssertEqual(fixture.navigation.highlightedEntryID, "menubar-light-displays")
        XCTAssertTrue(result.accessibilityPerformPress())
        host.pumpLayout(duration: 0.3)
        XCTAssertTrue(viewport.contains(target.accessibilityFrame()), "仍停留在 \(clip.bounds.origin)")
        XCTAssertEqual(fixture.navigation.highlightedEntryID, "menubar-light-displays")
    }

    func testMacStripSearchHighlightsVisibleControlsBelowFixedPreviewAtAllSettingsSizes() throws {
        let sizes = [MacMenuBarSettingsFixture.standard, MacMenuBarSettingsFixture.legacy, MacMenuBarSettingsFixture.minimum]
        for size in sizes {
            let fixture = MacMenuBarSettingsFixture()
            let navigation = fixture.navigation
            let host = fixture.host(size: size)
            defer { host.teardown() }
            for (query, id, label) in [
                ("灯带高度", "menubar-light-height", "灯带高度"),
                ("全屏", "menubar-light-full-screen", "全屏时隐藏灯带"),
                ("临时接替", "menubar-light-displays", "跟随主屏幕"),
                ("多屏", "menubar-light-displays", "指定屏幕"),
                ("试灯", "menubar-light-displays", "在选中屏幕试灯"),
                ("窗口预览", "menubar-light-rules", "预览「工作中」灯效"),
                ("颜色过渡", "menubar-light-transition", "极柔"),
                ("顶部灯带", "menubar-light", "启用 Mac 顶部灯带"),
                ("屏幕灯带", "menubar-light", "启用 Mac 顶部灯带"),
                ("菜单栏与屏幕灯带", "menubar-light", "启用 Mac 顶部灯带"),
                ("指定屏幕", "menubar-light-displays", "所有屏幕"),
                ("状态优先级", "menubar-light-rules", "预览「等待输入或审批」灯效")
            ] {
                navigation.searchQuery = query
                host.pumpLayout()
                let entry = try XCTUnwrap(SettingsSearchIndex.search(query, includeT3: false).first, query)
                XCTAssertEqual(entry.id, id)
                let button = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: entry.title).first, query)
                XCTAssertTrue(button.accessibilityPerformPress())
                host.pumpLayout(duration: 0.25)
                XCTAssertEqual(navigation.selectedPane, .macMenuBar)
                XCTAssertEqual(navigation.highlightedEntryID, id)
                let scroll = try host.settingsDetailScrollView(containing: "启用 Mac 顶部灯带")
                let clip = scroll.contentView
                let viewport = host.window.convertToScreen(clip.convert(clip.bounds, to: nil))
                let preview = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "Mac 顶部灯带预览")).accessibilityFrame()
                XCTAssertTrue(host.window.frame.contains(preview), "\(query) at \(size): \(preview) outside \(host.window.frame)")
                XCTAssertGreaterThanOrEqual(preview.minY, viewport.maxY)
                let frames = host.findAccessibilityElements(labelContains: label).map { $0.accessibilityFrame() }
                XCTAssertTrue(frames.contains { !$0.isEmpty && viewport.contains($0) }, "\(query) at \(size): \(frames) outside \(viewport)")
            }
        }
    }

    func testPopoverMacStripSettingsReusesSettingsWindowWithoutOpeningDashboard() throws {
        let suiteName = "agentdeck.test.mac-strip-reuse.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let fixture = MacMenuBarSettingsFixture()
        let store = fixture.store
        let fakeScreens = MacLightDisplayFixture.Screens()
        var presentedCount = 0
        let settings = SettingsWindowController(
            store: store,
            permissions: fixture.permissions,
            hotkeyCenter: fixture.hotkeys,
            harnessOnboarding: fixture.onboarding,
            updater: fixture.updater,
            screenInventory: fakeScreens.makeInventory(),
            loginManager: fixture.login,
            frameAutosaveName: "",
            userDefaults: isolatedDefaults,
            presentWindow: { window in
                presentedCount += 1
                window.setFrameOrigin(NSPoint(x: -15500, y: -15500))
                window.orderBack(nil)
            }
        )
        defer { settings.close() }
        let interaction = PopoverInteractionModel()
        store.registerSurface(interaction)
        let host = OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store, visibility: DeckWindowVisibility(isVisible: true),
                permissions: fixture.permissions, interaction: interaction, updater: fixture.updater,
                onOpenDashboard: { XCTFail("Unexpected dashboard") },
                onInspectSession: { _ in }, onPrepareCommand: { _, _ in },
                onOpenSettings: { settings.open(pane: $0, highlight: $1) },
                onDismissIfUnpinned: {}, onQuit: {}
            ),
            size: NSSize(width: 376, height: 540)
        )
        defer { host.teardown() }
        settings.open(pane: .general)
        let window = try XCTUnwrap(settings.settingsWindow)
        settings.navigation.searchQuery = "软件更新"
        settings.close()
        host.pumpLayout()
        let menu = try host.openLightingMenu()
        let title = "Mac 顶部灯带设置…"
        _ = try XCTUnwrap(menu.item(withTitle: title), "\(menu.items.map(\.title))")
        menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
        host.pumpLayout()
        XCTAssertTrue(window === settings.settingsWindow)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(presentedCount, 2)
        XCTAssertEqual(settings.currentPane, .macMenuBar)
        XCTAssertEqual(settings.navigation.searchQuery, "")
    }
}
