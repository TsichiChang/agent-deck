@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import Carbon.HIToolbox
import Foundation
import ServiceManagement
import SwiftUI
import XCTest

final class SettingsConsolidationAndFocusTests: XCTestCase {
    @MainActor
    private func commandKey(_ key: String, code: Int, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: key, charactersIgnoringModifiers: key,
            isARepeat: false, keyCode: UInt16(code)
        ))
    }

    @MainActor
    func testSidebarGroupsAndWindowShortcutsSelectTheSameEightPagesRegardlessOfConnections() throws {
        let fixture = MacMenuBarSettingsFixture()
        let host = fixture.host()
        defer { host.teardown() }
        let dashboard = OffscreenViewHost(rootView: DeckView(store: fixture.store, permissions: fixture.permissions))
        defer { dashboard.teardown() }
        let rows: [(String?, String, Int)] = [
            ("常规与接入", "通用与更新", kVK_ANSI_1), (nil, "接入 Agent", kVK_ANSI_2),
            ("工作区与命令", "工作区与快捷键", kVK_ANSI_3), (nil, "快捷命令", kVK_ANSI_4),
            ("灯光", "Mac 顶部灯带", kVK_ANSI_5), (nil, "MADE90 键盘", kVK_ANSI_6),
            ("系统", "配置方案", kVK_ANSI_7), (nil, "权限与安全", kVK_ANSI_8)
        ]

        var previousY = host.window.frame.maxY
        for (group, title, _) in rows {
            if let group {
                let heading = try XCTUnwrap(host.findAccessibilityElement(exactLabel: group, role: .staticText))
                XCTAssertLessThan(heading.accessibilityFrame().midY, previousY)
                previousY = heading.accessibilityFrame().midY
            }
            let button = try XCTUnwrap(host.findAccessibilityElement(exactLabel: title, role: .button), title)
            XCTAssertLessThan(button.accessibilityFrame().midY, previousY, title)
            previousY = button.accessibilityFrame().midY
            XCTAssertTrue(host.window.frame.contains(button.accessibilityFrame()), title)
            XCTAssertTrue(button.accessibilityPerformPress(), title)
            host.pumpLayout()
            XCTAssertEqual(fixture.navigation.selectedPane.title, title)
        }

        for enabled in [false, true] {
            XCTAssertTrue(fixture.store.edit(.t3IntegrationEnabled(enabled)))
            for (index, row) in rows.enumerated() {
                let key = String(index + 1)
                let dashboardEvent = try commandKey(key, code: row.2, in: dashboard.window)
                XCTAssertFalse(dashboard.window.performKeyEquivalent(with: dashboardEvent))
                fixture.navigation.searchQuery = "通知"
                host.pumpLayout()
                let event = try commandKey(key, code: row.2, in: host.window)
                XCTAssertTrue(host.window.performKeyEquivalent(with: event), key)
                host.pumpLayout()
                XCTAssertEqual(fixture.navigation.selectedPane.title, row.1)
                XCTAssertTrue(fixture.navigation.searchQuery.isEmpty)
                XCTAssertFalse(fixture.navigation.isSearchFocused)
                let hint = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "⌘" + key, role: .staticText), row.1)
                XCTAssertTrue(host.window.frame.contains(hint.accessibilityFrame()))
            }
        }
    }

    @MainActor
    func testSwitchingPagesWhileRecordingDoesNotBindTheNavigationShortcutOrTheNextKey() throws {
        let backend = FakeHotkeyPlatformBackend()
        let fixture = MacMenuBarSettingsFixture(backend: backend)
        fixture.navigation.navigate(to: .workspaces, highlight: "quick-switcher")
        let host = fixture.host()
        defer { host.teardown() }
        host.pumpLayout(duration: 0.25)
        let record = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "录制「搜索会话」快捷键", role: .button))
        XCTAssertTrue(record.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(fixture.hotkeys.activeRecordingTarget, .quickSwitcher)

        // The application's recording monitor receives keyDown before the window's shortcuts.
        let event = try commandKey("6", code: kVK_ANSI_6, in: host.window)
        if !backend.sendKeyDown(HotkeyRecordedKeyEvent(event: event)) {
            XCTAssertTrue(host.window.performKeyEquivalent(with: event))
        }
        host.pumpLayout()
        XCTAssertEqual(fixture.navigation.selectedPane, .made90)
        XCTAssertNil(fixture.hotkeys.activeRecordingTarget)
        XCTAssertFalse(backend.sendKeyDown(HotkeyRecordedKeyEvent(keyCode: UInt16(kVK_F14))))
        XCTAssertNil(fixture.hotkeys.currentShortcut(for: .quickSwitcher))
    }

    @MainActor
    func testRecordingCommandKeypadSixBindsThePhysicalKeyInsteadOfSwitchingPages() throws {
        let backend = FakeHotkeyPlatformBackend()
        let fixture = MacMenuBarSettingsFixture(backend: backend)
        fixture.navigation.navigate(to: .workspaces, highlight: "quick-switcher")
        let host = fixture.host()
        defer { host.teardown() }
        let record = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "录制「搜索会话」快捷键", role: .button))
        XCTAssertTrue(record.accessibilityPerformPress())
        host.pumpLayout()
        let event = try commandKey("6", code: kVK_ANSI_Keypad6, in: host.window)
        XCTAssertTrue(backend.sendKeyDown(HotkeyRecordedKeyEvent(event: event)))
        host.pumpLayout()
        XCTAssertEqual(fixture.navigation.selectedPane, .workspaces)
        XCTAssertNil(fixture.hotkeys.activeRecordingTarget)
        XCTAssertEqual(fixture.hotkeys.currentShortcut(for: .quickSwitcher),
                       HotkeyShortcut(keyCode: UInt16(kVK_ANSI_Keypad6), modifiers: .command))
    }

    @MainActor
    func testSettingsSearchPreservesHistoricalKeywordsAndRoutesToSettingsPanes() throws {
        // 1. MADE90 historical queries route to the keyboard settings pane
        for query in ["MADE90", "0xFF60", "光幕", "201"] {
            let results = SettingsSearchIndex.search(query)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == "made90-ambient" }),
                "Expected query '\(query)' to match made90-ambient"
            )
            XCTAssertEqual(entry.pane, .made90)
        }
        for query in ["97 键", "按键灯", "按键背光", "made90"] {
            let results = SettingsSearchIndex.search(query)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == "made90-key-matrix" }),
                "Expected query '\(query)' to match made90-key-matrix"
            )
            XCTAssertEqual(entry.pane, .made90)
        }

        // 2. Mac Top Light queries keep the user in Settings.
        for query in ["Mac 顶部灯带", "Mac顶部灯带", "菜单栏灯带", "屏幕顶部", "menu bar light"] {
            let results = SettingsSearchIndex.search(query)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == "menubar-light" }),
                "Expected query '\(query)' to match menubar-light"
            )
            XCTAssertEqual(entry.pane, .macMenuBar)
        }
        for query in ["多屏", "指定屏幕", "外接", "display"] {
            let results = SettingsSearchIndex.search(query)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == "menubar-light-displays" }),
                "Expected query '\(query)' to match menubar-light-displays"
            )
            XCTAssertEqual(entry.pane, .macMenuBar)
        }

        // 3. Notifications moved cleanly into General (.general)
        for query in ["通知", "系统通知", "notification", "横幅"] {
            let results = SettingsSearchIndex.search(query)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == "notifications" }),
                "Expected query '\(query)' to match notifications"
            )
            XCTAssertEqual(entry.pane, .general)
        }

        // 4. Workspaces, Anchors, Global Hotkeys, Quick Switcher & T3 Hotkeys converged under .workspaces
        for (query, expectedID) in [
            ("工作区", "manual-projects"),
            ("自动发现", "watch-all-t3"),
            ("Anchor", "anchors"),
            ("快捷键", "global-hotkeys"),
            ("F13", "global-hotkeys"),
            ("Attention Queue", "global-hotkeys"),
            ("速切", "quick-switcher"),
            ("T3快捷键", "t3-sidebar-hotkeys"),
            ("侧边栏", "t3-sidebar-hotkeys")
        ] {
            let results = SettingsSearchIndex.search(query, includeT3: true)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == expectedID }),
                "Expected query '\(query)' to match \(expectedID)"
            )
            XCTAssertEqual(entry.pane, .workspaces)
        }

        // T3-only search entries still respect includeT3 == false
        let excludedT3IDs = Set(SettingsSearchIndex.search("t3", includeT3: false).map(\.id))
        XCTAssertFalse(excludedT3IDs.contains("watch-all-t3"))
        XCTAssertFalse(excludedT3IDs.contains("t3-sidebar-hotkeys"))

        // 5. Lighting searches select and highlight the matching Settings control without opening the main window.
        let nav = SettingsNavigationState()

        let made90Entry = try XCTUnwrap(SettingsSearchIndex.search("MADE90").first(where: { $0.id == "made90-ambient" }))
        nav.activate(made90Entry)
        XCTAssertEqual(nav.selectedPane, .made90)
        XCTAssertEqual(nav.highlightedEntryID, "made90-ambient")

        let macLightEntry = try XCTUnwrap(SettingsSearchIndex.search("Mac 顶部灯带").first(where: { $0.id == "menubar-light" }))
        nav.activate(macLightEntry)
        XCTAssertEqual(nav.selectedPane, .macMenuBar)
        XCTAssertEqual(nav.highlightedEntryID, "menubar-light")

        let hotkeyEntry = try XCTUnwrap(SettingsSearchIndex.search("快捷键").first(where: { $0.id == "global-hotkeys" }))
        nav.activate(hotkeyEntry)
        XCTAssertEqual(nav.selectedPane, .workspaces)
        XCTAssertEqual(nav.highlightedEntryID, "global-hotkeys")

        let notifEntry = try XCTUnwrap(SettingsSearchIndex.search("系统通知").first(where: { $0.id == "notifications" }))
        nav.activate(notifEntry)
        XCTAssertEqual(nav.selectedPane, .general)
        XCTAssertEqual(nav.highlightedEntryID, "notifications")
    }

    func testHistoricalPreferenceJSONDecodesWithFullBackwardCompatibility() throws {
        // 1. Legacy v0.1 JSON with retired `followSlot: -1` and omitted newer keys
        let v01Data = Data("""
        {
          "projects": [{"id": "00000000-0000-0000-0000-000000000001", "path": "/tmp/legacy-repo", "name": "legacy-repo"}],
          "followSlot": -1,
          "notifications": true
        }
        """.utf8)
        let v01 = try JSONDecoder().decode(DeckPreferences.self, from: v01Data)
        XCTAssertEqual(v01.projects.map(\.path), ["/tmp/legacy-repo"])
        XCTAssertFalse(v01.ambientEnabled)
        XCTAssertTrue(v01.notifications)
        XCTAssertTrue(v01.menuBarIconEnabled)
        XCTAssertFalse(v01.menuBarLightEnabled)
        XCTAssertEqual(v01.menuBarLighting, v01.lighting)

        // 2. Legacy v0.3 JSON with `menuBarStyle: "lightBar"` and custom MADE90 lighting but omitted `menuBarLighting`
        let v03Data = Data("""
        {
          "projects": [],
          "menuBarStyle": "lightBar",
          "nativeAmbient": true,
          "globalHotkeys": true,
          "lighting": {
            "brightness": 0.75,
            "keyMatrixEnabled": true,
            "keyMatrixBackgroundColor": "101828"
          }
        }
        """.utf8)
        let v03 = try JSONDecoder().decode(DeckPreferences.self, from: v03Data)
        XCTAssertTrue(v03.menuBarIconEnabled)
        XCTAssertEqual(v03.menuBarStyle, .smartCount)
        XCTAssertTrue(v03.menuBarLightEnabled)
        XCTAssertTrue(v03.nativeAmbient)
        XCTAssertTrue(v03.globalHotkeys)
        XCTAssertTrue(v03.lighting.keyMatrixEnabled)
        XCTAssertEqual(v03.lighting.brightness, 0.75, accuracy: 0.001)
        XCTAssertEqual(v03.menuBarLighting.brightness, 0.75, accuracy: 0.001)

        // 3. v0.4 JSON with separate lighting/menuBarLighting, anchors with explicit made90IndicatorKey,
        //    hotkeyBindings attentionQueueIndicatorKey, and unknown extra keys
        let v04Data = Data("""
        {
          "projects": [],
          "menuBarIconEnabled": false,
          "menuBarLightEnabled": true,
          "menuBarLightDisplayTarget": {
            "mode": "specific",
            "displayIDs": ["DISPLAY-1"],
            "displayNames": {"DISPLAY-1": "Studio Display"}
          },
          "notifications": true,
          "hotkeyBindings": {
            "attentionQueueIndicatorKey": 82
          },
          "anchors": [
            {
              "id": "00000000-0000-0000-0000-000000000002",
              "label": "AgentDeck",
              "target": {"kind": "workspace", "path": "/tmp/agent-deck", "preferredHost": "t3"},
              "made90IndicatorKey": 82
            }
          ],
          "retiredUnknownField": "ignored-safely"
        }
        """.utf8)
        let v04 = try JSONDecoder().decode(DeckPreferences.self, from: v04Data)
        XCTAssertFalse(v04.menuBarIconEnabled)
        XCTAssertTrue(v04.menuBarLightEnabled)
        XCTAssertEqual(v04.menuBarLightDisplayTarget.mode, .specific)
        XCTAssertEqual(v04.menuBarLightDisplayTarget.displayIDs, ["DISPLAY-1"])
        XCTAssertEqual(v04.hotkeyBindings.attentionQueueIndicatorMode, .explicit(.numpad1))
        XCTAssertEqual(v04.anchors.count, 1)
        XCTAssertEqual(v04.anchors[0].indicatorKeyMode, .explicit(.numpad1))
    }

    @MainActor
    func testCommandSettingsOpenFromSidebarAndSearchWithOrWithoutT3() throws {
        let dir = try makeTempDir(prefix: "settings-commands")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let navigation = SettingsNavigationState()
        let host = OffscreenViewHost(
            rootView: SettingsWindowView(
                store: store,
                permissions: makePermissions(accessibility: .granted, notifications: .granted),
                hotkeyCenter: HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend()),
                navigation: navigation,
                loginManager: LaunchAtLoginManager(statusProvider: { .notRegistered }),
                harnessOnboarding: makeOnboarding(in: dir),
                updater: AppUpdater.live(onTerminateForInstall: {}),
                visibility: DeckWindowVisibility(isVisible: true)
            ),
            size: NSSize(width: 740, height: 560)
        )
        defer { host.teardown() }

        XCTAssertTrue(store.edit(.setHotkey(.t3HostCommand(store.preferences.commands[0].id), .functionKey(14))))
        for enabled in [false, true] {
            XCTAssertTrue(store.edit(.t3IntegrationEnabled(enabled)))
            navigation.searchQuery = ""
            navigation.navigate(to: .general)
            host.pumpLayout()
            let sidebar = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "快捷命令", role: .button))
            XCTAssertTrue(sidebar.accessibilityPerformPress())
            host.pumpLayout(duration: 0.2)
            let recorder = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "录制「C1 ·").first)
            XCTAssertEqual(recorder.accessibilityValue() as? String, "F14")
            XCTAssertEqual(navigation.selectedPane.shortcutNumber, 4)
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "C7 命令正文", role: .textArea))

            navigation.navigate(to: .general)
            navigation.searchQuery = "快捷命令"
            host.pumpLayout()
            let result = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "快捷命令").first)
            XCTAssertTrue(result.accessibilityPerformPress())
            host.pumpLayout(duration: 0.25)
            XCTAssertEqual(navigation.selectedPane.title, "快捷命令")
            XCTAssertEqual(navigation.highlightedEntryID, "quick-commands")
            let first = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "C1 命令正文", role: .textArea))
            XCTAssertTrue(host.window.convertToScreen(host.window.contentLayoutRect).contains(first.accessibilityFrame()))

            navigation.searchQuery = ""
            navigation.navigate(to: .workspaces, highlight: enabled ? "t3-sidebar-hotkeys" : "global-hotkeys")
            host.pumpLayout(duration: 0.25)
            XCTAssertTrue(host.findAccessibilityElements(role: .button, labelContains: "录制「C").isEmpty)
            for label in ["下一条待处理", "搜索会话", "控制台"] {
                XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "录制「\(label)」快捷键", role: .button))
            }
            let sidebarRecorder = host.findAccessibilityElement(exactLabel: "录制「T3 侧边栏 ⌘1」快捷键", role: .button)
            XCTAssertEqual(sidebarRecorder != nil, enabled)
            let link = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "前往快捷命令", role: .button))
            XCTAssertTrue(link.accessibilityPerformPress())
            host.pumpLayout(duration: 0.25)
            XCTAssertEqual(navigation.selectedPane, .commands)
            XCTAssertEqual(navigation.highlightedEntryID, "command-hotkeys")
            let linked = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "录制「C1 ·").first)
            XCTAssertTrue(host.window.convertToScreen(host.window.contentLayoutRect).contains(linked.accessibilityFrame()))
        }

        for size in [NSSize(width: 740, height: 560), NSSize(width: 820, height: 640), NSSize(width: 960, height: 720)] {
            host.window.setContentSize(size)
            navigation.navigate(to: .general)
            navigation.searchQuery = "更新"
            host.pumpLayout()
            let shortcut = try commandKey("4", code: kVK_ANSI_4, in: host.window)
            XCTAssertTrue(host.window.performKeyEquivalent(with: shortcut))
            host.pumpLayout()
            XCTAssertEqual(navigation.selectedPane, .commands)
            XCTAssertTrue(navigation.searchQuery.isEmpty)

            let detail = try XCTUnwrap(host.allViews().compactMap { $0 as? NSScrollView }.max {
                $0.frame.width < $1.frame.width
            })
            let document = try XCTUnwrap(detail.documentView)
            XCTAssertLessThanOrEqual(document.frame.width, detail.contentSize.width + 1)
            let bottom = document.isFlipped ? document.bounds.maxY - detail.contentSize.height : 0
            document.scroll(NSPoint(x: 0, y: bottom))
            host.pumpLayout()
            let viewport = host.window.convertToScreen(detail.convert(detail.bounds, to: nil))
            let last = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "C7 命令正文", role: .textArea))
            XCTAssertTrue(viewport.contains(last.accessibilityFrame()), "C7 正文需完整可见，窗口大小 \(size)")
        }
    }

    @MainActor
    func testNumberedCommandSearchRevealsTheRequestedCardOrRecorder() throws {
        let fixture = MacMenuBarSettingsFixture()
        let host = fixture.host()
        defer { host.teardown() }
        for (query, resultTitle, expectedHighlight, control) in [
            ("C7", "快捷命令", "quick-commands-c7", "C7 命令正文"),
            ("c3 录制", "录制命令快捷键", "command-hotkeys-c3", "录制「C3 ·"),
            ("C7 录制", "录制命令快捷键", "command-hotkeys-c7", "录制「C7 ·"),
            ("快捷命令", "快捷命令", "quick-commands", "C1 命令正文")
        ] {
            fixture.navigation.searchQuery = query
            host.pumpLayout()
            let button = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: resultTitle).first, query)
            XCTAssertTrue(button.accessibilityPerformPress())
            host.pumpLayout(duration: 0.3)
            XCTAssertEqual(fixture.navigation.highlightedEntryID, expectedHighlight)
            let target = try XCTUnwrap(host.findAccessibilityElements(labelContains: control).first, query)
            XCTAssertFalse(target.accessibilityFrame().isEmpty)
            XCTAssertTrue(host.window.frame.contains(target.accessibilityFrame()), "\(query) 未定位到 \(control)")
        }
    }

    @MainActor
    func testNativeSettingsWindowUsesTheNewDefaultAndKeepsItsSizeAndSelectionOnReopen() throws {
        _ = NSApplication.shared
        let fixture = MacMenuBarSettingsFixture()
        let autosaveName = UUID().uuidString
        defer { NSWindow.removeFrame(usingName: autosaveName) }
        func makeController() -> SettingsWindowController {
            SettingsWindowController(
                store: fixture.store, permissions: fixture.permissions, hotkeyCenter: fixture.hotkeys,
                harnessOnboarding: fixture.onboarding, updater: fixture.updater, loginManager: fixture.login,
                frameAutosaveName: autosaveName
            )
        }
        let controller = makeController()
        defer { controller.close() }

        controller.open()
        let window = try XCTUnwrap(controller.settingsWindow)
        XCTAssertEqual(window.frame.size, NSSize(width: 960, height: 720))
        XCTAssertEqual(window.minSize, NSSize(width: 740, height: 560))
        XCTAssertEqual(controller.currentPane, .general)
        window.setContentSize(NSSize(width: 820, height: 640))
        controller.open(pane: .made90)
        controller.close()
        controller.open()
        XCTAssertTrue(window === controller.settingsWindow)
        XCTAssertEqual(window.frame.size, NSSize(width: 820, height: 640))
        XCTAssertEqual(controller.currentPane, .made90)

        window.saveFrame(usingName: autosaveName)
        window.setFrameAutosaveName("")
        controller.close()
        let relaunched = makeController()
        defer { relaunched.close() }
        relaunched.open()
        let restored = try XCTUnwrap(relaunched.settingsWindow)
        XCTAssertEqual(restored.frame.size, NSSize(width: 820, height: 640))
        let pages: [(String, Int, SettingsPane)] = [
            ("4", kVK_ANSI_4, .commands), ("5", kVK_ANSI_5, .macMenuBar), ("6", kVK_ANSI_6, .made90)
        ]
        for size in [MacMenuBarSettingsFixture.standard, MacMenuBarSettingsFixture.legacy, MacMenuBarSettingsFixture.minimum] {
            restored.setContentSize(size)
            for (key, code, pane) in pages {
                let event = try commandKey(key, code: code, in: restored)
                XCTAssertTrue(restored.performKeyEquivalent(with: event), key)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
                restored.layoutIfNeeded()
                XCTAssertEqual(relaunched.currentPane, pane)
                XCTAssertEqual(restored.frame.size, size, pane.title)
            }
        }
    }

    // MARK: - Slice 2: Offscreen 820x640 Settings Search Explicit-Focus Contract

    @MainActor
    func testOffscreenSettingsWindowDoesNotAutoFocusSearchOnOpenOrPaneSwitchAndFocusesOnCmdF() throws {
        let dir = try makeTempDir(prefix: "settings-focus")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let permissions = makePermissions(accessibility: .granted, notifications: .granted)
        let hotkeyCenter = HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend())
        let navigation = SettingsNavigationState()
        let loginManager = LaunchAtLoginManager(statusProvider: { .notRegistered })
        let onboarding = makeOnboarding(in: dir)
        let updater = AppUpdater.live(onTerminateForInstall: {})
        let visibility = DeckWindowVisibility(isVisible: true)

        let host = OffscreenViewHost(
            rootView: SettingsWindowView(
                store: store,
                permissions: permissions,
                hotkeyCenter: hotkeyCenter,
                navigation: navigation,
                loginManager: loginManager,
                harnessOnboarding: onboarding,
                updater: updater,
                visibility: visibility
            ),
            size: NSSize(width: 820, height: 640),
            appearance: .aqua
        )
        defer { host.teardown() }

        // Simulate window becoming key on first open at canonical 820x640 dimensions.
        host.window.makeKey()
        host.pumpLayout(duration: 0.05)

        let searchField = try XCTUnwrap(
            host.allViews().compactMap { $0 as? NonAutoFocusingSearchTextField }.first,
            "SettingsWindowView must host NonAutoFocusingSearchTextField"
        )
        XCTAssertFalse(
            isSearchFocused(searchField, in: host),
            "Search field must NOT become first responder on initial 820x640 open"
        )
        XCTAssertFalse(host.firstResponder is NSTextField)
        XCTAssertFalse(host.firstResponder is NSTextView)
        XCTAssertFalse(navigation.isSearchFocused, "⌘F hint pill stays visible when unfocused")
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "⌘F"), "⌘F shortcut pill must be visible on initial open")
        XCTAssertFalse(searchField.acceptsFirstResponder)
        XCTAssertFalse(searchField.canBecomeKeyView)

        // Switching across every sidebar pane must NEVER auto-focus the search field.
        for pane in SettingsPane.allCases {
            navigation.navigate(to: pane)
            host.pumpLayout(duration: 0.03)
            XCTAssertFalse(
                isSearchFocused(searchField, in: host),
                "Switching to pane '\(pane.rawValue)' must NOT auto-focus search field"
            )
            XCTAssertFalse(navigation.isSearchFocused)
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "⌘F"))
            XCTAssertFalse(searchField.acceptsFirstResponder)
        }

        // Explicit ⌘F request focuses the search field cleanly.
        let find = try commandKey("f", code: kVK_ANSI_F, in: host.window)
        XCTAssertTrue(host.window.performKeyEquivalent(with: find))
        host.pumpLayout(duration: 0.05)
        XCTAssertTrue(
            isSearchFocused(searchField, in: host),
            "Pressing ⌘F must focus the Settings search text field as first responder"
        )
        XCTAssertTrue(navigation.isSearchFocused)
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "⌘F"), "⌘F hint pill hides while search is actively focused")

        // Switching panes after focusing search must release search focus and restore ⌘F pill.
        navigation.navigate(to: .profiles)
        host.pumpLayout(duration: 0.05)
        XCTAssertFalse(
            isSearchFocused(searchField, in: host),
            "Switching panes must release search first responder"
        )
        XCTAssertFalse(navigation.isSearchFocused)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "⌘F"))
        XCTAssertFalse(searchField.acceptsFirstResponder)
    }

    @MainActor
    func testDashboardCommandEditButtonsReuseSettingsAndPreserveSessionFilterAndDraft() throws {
        let project = DeckProject(path: "/tmp/command-edit")
        let id = "claude:command-edit"
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [project])),
            defaultProject: nil,
            hostResolver: StaticHostResolver(hostBySessionID: [
                id: .t3(T3ThreadIdentity(threadId: "edit", workspaceRoot: project.path))
            ]),
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T08:00:00.000Z", sessions: [
            TestSupport.aggregate(id: id, harness: .claude, state: .working, cwd: project.path, title: "当前会话")
        ]))
        store.filter = project.id
        store.selectSession(id, acknowledge: false)
        let permissions = makePermissions(accessibility: .granted, notifications: .granted)
        let settings = SettingsWindowController(
            store: store, permissions: permissions,
            hotkeyCenter: HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend()),
            harnessOnboarding: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
            updater: AppUpdater.live(onTerminateForInstall: {}),
            loginManager: LaunchAtLoginManager(statusProvider: { .notRegistered })
        )
        let host = OffscreenViewHost(rootView: DeckView(
            store: store, permissions: permissions, onOpenSettings: { settings.open(pane: $0) }
        ))
        defer { settings.close(); host.teardown() }
        let editor = try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextView }.first { $0.isEditable })
        editor.insertText("保留草稿", replacementRange: NSRange(location: 0, length: 0))
        host.pumpLayout()

        func press(_ label: String) throws {
            let button = try XCTUnwrap(host.findControl(exactLabel: label, role: .button))
            XCTAssertTrue(button.accessibilityPerformPress())
            host.pumpLayout()
        }
        try press("编辑快捷命令")
        let window = try XCTUnwrap(settings.settingsWindow)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(settings.currentPane, .commands)

        settings.open(pane: .general)
        settings.navigation.searchQuery = "软件更新"
        try press("展开快捷命令")
        try press("编辑命令")
        XCTAssertTrue(settings.settingsWindow === window)
        XCTAssertEqual(settings.currentPane, .commands)
        XCTAssertTrue(settings.navigation.searchQuery.isEmpty)
        XCTAssertNotNil(host.findControl(exactLabel: "收起快捷命令", role: .button))
        XCTAssertEqual(store.selectedID, id)
        XCTAssertEqual(store.filter, project.id)
        XCTAssertTrue(host.allViews().compactMap { $0 as? NSTextView }.contains { $0.string == "保留草稿" })
        XCTAssertNil(store.commandGateSlice.intent)
    }

    // MARK: - Slice 3: Settings Entry Buttons Never Hijacked by Missing Permissions

    @MainActor
    func testMainToolbarAndPopoverSettingsButtonsAreNotHijackedWhenPermissionsMissing() throws {
        let dir = try makeTempDir(prefix: "settings-no-hijack")
        defer { try? FileManager.default.removeItem(at: dir) }

        var prefs = DeckPreferences(projects: [])
        prefs.notifications = true
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let permissions = makePermissions(accessibility: .granted, notifications: .denied)
        let summary = permissions.requirementsSummary(for: store.preferences, t3DetectedAvailable: true)
        XCTAssertEqual(summary.missingCount, 1, "Precondition: 1 missing permission must be active")

        let visibility = DeckWindowVisibility(isVisible: true)
        let ui = DeckViewState()
        var deckOpenedPanes: [SettingsPane?] = []

        let deckHost = OffscreenViewHost(
            rootView: DeckView(
                store: store,
                ui: ui,
                visibility: visibility,
                permissions: permissions,
                onOpenSettings: { pane in deckOpenedPanes.append(pane) }
            ),
            size: NSSize(width: 1040, height: 740),
            appearance: .aqua
        )
        defer { deckHost.teardown() }

        let gearButton = try XCTUnwrap(
            deckHost.findAccessibilityElements(role: .button, labelContains: "打开设置").first,
            "DeckView toolbar gear button must be accessible"
        )
        XCTAssertTrue(gearButton.accessibilityPerformPress())
        deckHost.pumpLayout()
        XCTAssertEqual(
            deckOpenedPanes,
            [nil],
            "Main window gear button must pass nil (regular/last-visited pane) even when permissions are missing"
        )

        // Dedicated status-bar badge still explicitly opens .permissions.
        let statusBadge = try XCTUnwrap(
            deckHost.findAccessibilityElements(role: .button, labelContains: "待授权").first,
            "DeckStatusBar missing-permission badge must remain available"
        )
        XCTAssertTrue(statusBadge.accessibilityPerformPress())
        deckHost.pumpLayout()
        XCTAssertEqual(deckOpenedPanes, [nil, .permissions])

        // Menu Bar Popover footer "设置…" must also pass nil, while alert strip "前往授权" opens .permissions.
        let interaction = PopoverInteractionModel()
        store.registerSurface(interaction)
        let updater = AppUpdater.live(onTerminateForInstall: {})
        var popoverOpenedPanes: [SettingsPane?] = []

        let popoverHost = OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store,
                visibility: visibility,
                permissions: permissions,
                interaction: interaction,
                updater: updater,
                onOpenDashboard: {},
                onInspectSession: { _ in },
                onPrepareCommand: { _, _ in },
                onOpenSettings: { pane, _ in popoverOpenedPanes.append(pane) },
                onDismissIfUnpinned: {},
                onQuit: {}
            ),
            size: NSSize(width: 396, height: 540),
            appearance: .aqua
        )
        defer { popoverHost.teardown() }

        let popoverSettingsButton = try XCTUnwrap(
            popoverHost.findAccessibilityElement(exactLabel: "设置…", role: .button),
            "MenuBarPopoverView footer '设置…' button must be accessible"
        )
        XCTAssertTrue(popoverSettingsButton.accessibilityPerformPress())
        popoverHost.pumpLayout()
        XCTAssertEqual(
            popoverOpenedPanes,
            [nil],
            "Popover '设置…' button must pass nil (regular/last-visited pane) even when permissions are missing"
        )

        let alertAuthorizeButton = try XCTUnwrap(
            popoverHost.findAccessibilityElement(exactLabel: "前往授权", role: .button),
            "Popover alert strip '前往授权' button must remain available"
        )
        XCTAssertTrue(alertAuthorizeButton.accessibilityPerformPress())
        popoverHost.pumpLayout()
        XCTAssertEqual(popoverOpenedPanes, [nil, .permissions])

        // SettingsWindowController receiving nil opens .general initially and preserves last-visited pane thereafter.
        let hotkeyCenter = HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend())
        let onboarding = makeOnboarding(in: dir)
        let controller = SettingsWindowController(
            store: store,
            permissions: permissions,
            hotkeyCenter: hotkeyCenter,
            harnessOnboarding: onboarding,
            updater: updater,
            loginManager: LaunchAtLoginManager(statusProvider: { .notRegistered })
        )
        defer { controller.close() }

        controller.open(pane: nil)
        XCTAssertEqual(controller.currentPane, .general, "First regular open lands on .general even with missing permissions")
        XCTAssertFalse(controller.navigation.isSearchFocused)
        if let win = controller.settingsWindow {
            XCTAssertFalse(win.firstResponder is NSTextField)
            XCTAssertFalse(win.firstResponder is NSTextView)
        }

        controller.open(pane: .workspaces)
        XCTAssertEqual(controller.currentPane, .workspaces)
        controller.close()

        controller.open(pane: nil)
        XCTAssertEqual(controller.currentPane, .workspaces, "Subsequent regular open resumes last-visited pane instead of hijacking to .permissions")
    }

    // MARK: - MADE90 settings

    @MainActor
    private func makeMade90SettingsHost(
        store: DeckStore, navigation: SettingsNavigationState, directory: URL, size: NSSize
    ) -> OffscreenViewHost<SettingsWindowView> {
        OffscreenViewHost(
            rootView: SettingsWindowView(
                store: store,
                permissions: makePermissions(accessibility: .granted, notifications: .granted),
                hotkeyCenter: HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend()),
                navigation: navigation,
                loginManager: LaunchAtLoginManager(statusProvider: { .notRegistered }),
                harnessOnboarding: makeOnboarding(in: directory),
                updater: AppUpdater.live(onTerminateForInstall: {}),
                visibility: DeckWindowVisibility(isVisible: true)
            ),
            size: size
        )
    }

    @MainActor
    func testMade90HeaderAndPreviewAdviceAgreeForFactoryModeAndMultipleInterfaces() throws {
        let dir = try makeTempDir(prefix: "made90-status")
        defer { try? FileManager.default.removeItem(at: dir) }
        for (count, badge, advice) in [(0, "未连接 · 本地预览", "未连接 MADE90"),
                                       (1, "原厂灯效", "键盘正在使用原厂灯效"),
                                       (2, "检测到多个接口", "请只保留一条连接")] {
            var preferences = DeckPreferences(projects: [])
            preferences.nativeAmbient = true
            preferences.ambientEnabled = false
            let store = DeckStore(
                persistence: InMemoryPreferenceStore(initial: preferences),
                defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
                made90PresenceProbe: Made90PresenceProbe(candidateCount: { count })
            )
            let navigation = SettingsNavigationState()
            navigation.navigate(to: .made90)
            let host = makeMade90SettingsHost(store: store, navigation: navigation, directory: dir,
                                               size: NSSize(width: 740, height: 560))
            defer { host.teardown() }
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: badge), badge)
            XCTAssertFalse(host.findAccessibilityElements(role: .staticText, labelContains: advice).isEmpty, advice)
        }
    }

    @MainActor
    func testMade90SidebarOpensKeyboardSettingsWithoutHardwareOrT3() throws {
        let dir = try makeTempDir(prefix: "made90-sidebar")
        defer { try? FileManager.default.removeItem(at: dir) }
        let navigation = SettingsNavigationState()
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let host = makeMade90SettingsHost(
            store: store, navigation: navigation, directory: dir, size: NSSize(width: 740, height: 560)
        )
        defer { host.teardown() }
        let sidebar = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "MADE90 键盘", role: .button))
        XCTAssertTrue(sidebar.accessibilityPerformPress())
        host.pumpLayout(duration: 0.2)
        XCTAssertEqual(navigation.selectedPane.title, "MADE90 键盘")
        XCTAssertNotNil(host.findControl(exactLabel: "同步到键盘", subrole: .switch))
        XCTAssertNotNil(host.findControl(exactLabel: "用按键显示状态", subrole: .switch))
        XCTAssertNil(host.findControl(exactLabel: "启用 Mac 顶部灯带", subrole: .switch))
    }

    @MainActor
    func testMade90DashboardBadgePopoverStripAndMenuOpenTheSameSettingsWindow() throws {
        let dir = try makeTempDir(prefix: "made90-routes")
        defer { try? FileManager.default.removeItem(at: dir) }
        var preferences = DeckPreferences(projects: [DeckProject(path: dir.path)])
        preferences.nativeAmbient = true
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: preferences),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T15:00:00.000Z",
            sessions: [TestSupport.aggregate(id: "claude:light", harness: .claude, state: .working, cwd: dir.path, title: "Active")]
        ))
        let permissions = makePermissions(accessibility: .granted, notifications: .granted)
        let updater = AppUpdater.live(onTerminateForInstall: {})
        let controller = SettingsWindowController(
            store: store, permissions: permissions,
            hotkeyCenter: HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend()),
            harnessOnboarding: makeOnboarding(in: dir), updater: updater,
            loginManager: LaunchAtLoginManager(statusProvider: { .notRegistered })
        )
        defer { controller.close() }
        let visibility = DeckWindowVisibility(isVisible: true)
        let dashboard = OffscreenViewHost(
            rootView: DeckView(
                store: store, ui: DeckViewState(), visibility: visibility, permissions: permissions,
                onOpenSettings: { controller.open(pane: $0) }
            )
        )
        defer { dashboard.teardown() }
        let badge = try XCTUnwrap(dashboard.findAccessibilityElement(exactLabel: "键盘灯未就绪", role: .button))
        XCTAssertTrue(badge.accessibilityPerformPress())
        dashboard.pumpLayout()
        XCTAssertEqual(controller.currentPane, .made90)
        let window = try XCTUnwrap(controller.settingsWindow)
        controller.open(pane: .general)
        controller.navigation.searchQuery = "通知"
        controller.close()
        dashboard.window.orderOut(nil)

        let interaction = PopoverInteractionModel()
        store.registerSurface(interaction)
        let popover = OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store, visibility: visibility, permissions: permissions, interaction: interaction,
                updater: updater, onOpenDashboard: { XCTFail("不应打开控制台") },
                onInspectSession: { _ in }, onPrepareCommand: { _, _ in },
                onOpenSettings: { controller.open(pane: $0, highlight: $1) },
                onDismissIfUnpinned: {}, onQuit: {}
            ), size: NSSize(width: 396, height: 540)
        )
        defer { popover.teardown() }
        let strip = try XCTUnwrap(popover.findAccessibilityElement(exactLabel: "打开 MADE90 键盘设置", role: .button))
        XCTAssertTrue(strip.accessibilityPerformPress())
        popover.pumpLayout()
        XCTAssertTrue(controller.settingsWindow === window)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(controller.currentPane, .made90)
        XCTAssertTrue(controller.navigation.searchQuery.isEmpty)
        XCTAssertFalse(dashboard.window.isVisible)

        // Capture the native menu from the popover and dismiss it before choosing a command.
        @MainActor final class MenuProbe: NSObject {
            var menu: NSMenu?

            @objc func opened(_ notification: Notification) {
                guard let menu = notification.object as? NSMenu else { return }
                self.menu = menu
                perform(#selector(cancel), with: nil, afterDelay: 0, inModes: [.eventTracking, .default])
            }

            @objc func cancel() { menu?.cancelTracking() }
        }

        func choose(_ title: String) throws {
            let button = try XCTUnwrap(popover.findAccessibilityElements(role: .menuButton, labelContains: "灯效").first)
            let probe = MenuProbe()
            NotificationCenter.default.addObserver(
                probe, selector: #selector(MenuProbe.opened(_:)), name: NSMenu.didBeginTrackingNotification, object: nil
            )
            defer { NotificationCenter.default.removeObserver(probe) }
            XCTAssertTrue(button.accessibilityPerformPress())
            popover.pumpLayout()
            let menu = try XCTUnwrap(probe.menu)
            let index = try XCTUnwrap(menu.items.firstIndex { $0.title == title }, title)
            menu.performActionForItem(at: index)
            popover.pumpLayout()
        }

        controller.open(pane: .general)
        controller.close()
        try choose("静谧专注")
        XCTAssertTrue(store.preferences.lighting.matchesPreset(.focus))
        XCTAssertFalse(window.isVisible)
        try choose("同步到 MADE90 键盘")
        XCTAssertFalse(store.preferences.nativeAmbient)
        XCTAssertFalse(window.isVisible)
        try choose("MADE90 键盘设置…")
        XCTAssertTrue(controller.settingsWindow === window)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(controller.currentPane, .made90)
        XCTAssertFalse(dashboard.window.isVisible)
    }

    private let made90WindowSizes = [
        NSSize(width: 960, height: 720), NSSize(width: 820, height: 640), NSSize(width: 740, height: 560)
    ]

    @MainActor
    func testMade90NarrowModeAndBackgroundControlsRemainAvailableWhenFollowIsOff() throws {
        let dir = try makeTempDir(prefix: "made90-background")
        defer { try? FileManager.default.removeItem(at: dir) }
        var initial = DeckPreferences(projects: [])
        initial.ambientEnabled = false
        initial.lighting.brightness = 0.65
        let navigation = SettingsNavigationState()
        navigation.navigate(to: .made90)
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: initial),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let host = makeMade90SettingsHost(
            store: store, navigation: navigation, directory: dir, size: NSSize(width: 740, height: 560)
        )
        defer { host.teardown() }
        let slider = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "光幕亮度", role: .slider))
        XCTAssertGreaterThan(slider.accessibilityFrame().width, 100)
        XCTAssertTrue(slider.accessibilityPerformIncrement())
        navigation.navigate(to: .made90, highlight: "made90-key-matrix")
        host.pumpLayout(duration: 0.25)
        XCTAssertGreaterThan(store.preferences.lighting.brightness, 0.65)
        let frame = host.window.frame
        for label in ["纯黑", "深灰", "深蓝", "暖灰", "自定义底色"] {
            let item = try XCTUnwrap(host.findAccessibilityElement(exactLabel: label), label)
            XCTAssertTrue(frame.contains(item.accessibilityFrame()), label)
        }
        let keyToggle = try XCTUnwrap(host.findControl(exactLabel: "用按键显示状态", subrole: .switch))
        XCTAssertTrue(keyToggle.accessibilityHelp()?.contains("工作区与快捷键") == true)
        XCTAssertFalse(store.preferences.ambientEnabled)
    }

    // AppKit can animate scrollToVisible. Measure the offset only after the entire
    // target is visible and the clip view has stopped moving across successive frames.
    @MainActor
    private func waitForSettledScroll(
        in host: OffscreenViewHost<SettingsWindowView>,
        clip: NSClipView,
        targetFrame: () -> NSRect,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = ContinuousClock.now + .seconds(2)
        var previous: NSPoint?
        var stableSince = ContinuousClock.now
        repeat {
            host.pumpLayout()
            let viewport = host.window.convertToScreen(clip.convert(clip.bounds, to: nil))
            let frame = targetFrame()
            let origin = clip.bounds.origin
            if frame.isEmpty || !viewport.contains(frame) {
                previous = nil
            } else if previous != origin {
                previous = origin
                stableSince = .now
            } else if ContinuousClock.now - stableSince >= .milliseconds(100) {
                return
            }
        } while ContinuousClock.now < deadline
        XCTFail("Scroll did not settle with \(targetFrame()) visible in \(host.window.frame.size), offset \(clip.bounds.origin)",
                file: file, line: line)
    }

    @MainActor
    func testMacAdvancedControlsFitBelowFixedPreviewAndPersistAtAllSettingsSizes() throws {
        let dir = try makeTempDir(prefix: "mac-advanced")
        defer { try? FileManager.default.removeItem(at: dir) }
        for size in [MacMenuBarSettingsFixture.standard, MacMenuBarSettingsFixture.legacy, MacMenuBarSettingsFixture.minimum] {
            let url = dir.appendingPathComponent("preferences-\(size.width).json")
            let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
            var prefs = DeckPreferences(projects: [])
            prefs.menuBarLightEnabled = false
            var working = prefs.menuBarLighting.rule(for: .working)
            working.maxBrightness = 0.70
            prefs.menuBarLighting.setRule(working, for: .working)
            try persistence.saveSynchronously(prefs)
            let fixture = MacMenuBarSettingsFixture(persistence: persistence)
            fixture.navigation.navigate(to: .macMenuBar)
            let host = fixture.host(size: size)
            defer { host.teardown() }

            for state in ["工作中", "异常"] {
                let expand = try XCTUnwrap(host.findControl(exactLabel: "展开「\(state)」精细参数"))
                let scroll = try XCTUnwrap(expand.enclosingScrollView)
                let clip = scroll.contentView
                let viewport = host.window.convertToScreen(clip.convert(clip.bounds, to: nil))
                expand.scrollToVisible(expand.bounds.insetBy(dx: 0, dy: -120))
                waitForSettledScroll(in: host, clip: clip, targetFrame: expand.accessibilityFrame)
                XCTAssertTrue(expand.accessibilityPerformPress())
                host.pumpLayout(duration: 0.35)
                XCTAssertLessThanOrEqual(try XCTUnwrap(scroll.documentView).frame.width, clip.bounds.width + 1)
                let slider = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "最高亮度", role: .slider))
                XCTAssertGreaterThan(slider.accessibilityFrame().width, 100)
                XCTAssertTrue(viewport.contains(slider.accessibilityFrame()), "\(state) \(size) \(slider.accessibilityFrame())")
                if state == "工作中" {
                    let slow = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "慢", role: .button))
                    XCTAssertTrue(viewport.contains(slow.accessibilityFrame()))
                    XCTAssertTrue(slow.accessibilityPerformPress())
                    host.pumpLayout()
                    XCTAssertTrue(slider.accessibilityPerformIncrement())
                } else {
                    let stepper = try XCTUnwrap(host.findAccessibilityElements(role: .incrementor).first)
                    XCTAssertTrue(viewport.contains(stepper.accessibilityFrame()))
                    XCTAssertEqual((stepper.accessibilityValue() as? NSNumber)?.intValue, 5)
                    // NSStepperCell can return false after incrementing. Verify the displayed and reloaded values.
                    _ = stepper.accessibilityPerformIncrement()
                    host.pumpLayout()
                    XCTAssertEqual((stepper.accessibilityValue() as? NSNumber)?.intValue, 6)
                }
                host.pumpLayout()
                let offset = clip.bounds.origin.y
                XCTAssertGreaterThan(offset, 0)
                let demo = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "预览「\(state)」灯效", role: .button))
                XCTAssertTrue(viewport.contains(demo.accessibilityFrame()))
                XCTAssertTrue(demo.accessibilityPerformPress())
                host.pumpLayout()
                let preview = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "Mac 顶部灯带预览"))
                XCTAssertTrue(host.window.frame.contains(preview.accessibilityFrame()))
                XCTAssertGreaterThanOrEqual(preview.accessibilityFrame().minY, viewport.maxY)
                XCTAssertEqual(clip.bounds.origin.y, offset, accuracy: 0.5)
                XCTAssertFalse(fixture.store.preferences.menuBarLightEnabled)
                let collapse = try XCTUnwrap(host.findControl(exactLabel: "收起「\(state)」精细参数"))
                XCTAssertTrue(collapse.accessibilityPerformPress())
                host.pumpLayout(duration: 0.35)
            }
            fixture.navigation.navigate(to: .general)
            host.pumpLayout()
            fixture.store.flushPersistence()
            let saved = PreferenceStore(url: url).load(defaultProject: nil).value
            XCTAssertGreaterThan(saved.menuBarLighting.rule(for: .working).maxBrightness, 0.70)
            XCTAssertEqual(saved.menuBarLighting.rule(for: .working).periodSeconds, 4.6)
            XCTAssertEqual(saved.menuBarLighting.rule(for: .error).flashCount, 6)
            XCTAssertEqual(saved.lighting, .standard)
        }
    }

    @MainActor
    func testMade90RulesAndAdvancedSlidersFitTheSettingsColumn() throws {
        let dir = try makeTempDir(prefix: "made90-rules")
        defer { try? FileManager.default.removeItem(at: dir) }
        for size in made90WindowSizes {
            let navigation = SettingsNavigationState()
            navigation.navigate(to: .made90)
            let store = DeckStore(
                persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
                defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
                made90PresenceProbe: .constant(false)
            )
            let host = makeMade90SettingsHost(store: store, navigation: navigation, directory: dir, size: size)
            defer { host.teardown() }
            let scroll = try XCTUnwrap(host.allViews().compactMap { $0 as? NSScrollView }.max {
                $0.frame.width < $1.frame.width
            })
            let clip = scroll.contentView
            let viewport = host.window.convertToScreen(clip.convert(clip.bounds, to: nil))
            XCTAssertEqual(host.window.frame.width, size.width, accuracy: 1)
            XCTAssertLessThanOrEqual(viewport.width, size.width, "\(viewport)")
            XCTAssertLessThanOrEqual(try XCTUnwrap(scroll.documentView).frame.width, clip.bounds.width + 1, "\(size)")
            for (state, titles) in [("异常", ["亮灯时长", "灭灯间隔"]), ("工作中", ["完整周期", "最低亮度"])] {
                let expand = try XCTUnwrap(host.findControl(exactLabel: "展开「\(state)」精细参数"))
                expand.scrollToVisible(expand.bounds.insetBy(dx: 0, dy: -150))
                waitForSettledScroll(in: host, clip: clip, targetFrame: expand.accessibilityFrame)
                XCTAssertTrue(viewport.contains(expand.accessibilityFrame()), "\(size) \(state) \(expand.accessibilityFrame())")
                XCTAssertTrue(expand.accessibilityPerformPress())
                host.pumpLayout(duration: 0.3)
                for title in titles {
                    let slider = try XCTUnwrap(host.findAccessibilityElement(exactLabel: title, role: .slider), title)
                    let frame = slider.accessibilityFrame()
                    XCTAssertGreaterThan(frame.width, 100)
                    XCTAssertTrue(viewport.contains(frame), "\(size) \(title) \(frame)")
                    XCTAssertTrue(slider.accessibilityPerformIncrement())
                    host.pumpLayout()
                }
            }
            navigation.navigate(to: .general)
            host.pumpLayout()
            let lighting = store.preferences.lighting
            XCTAssertGreaterThan(lighting.rule(for: .error).flashOnSeconds, 0.50)
            XCTAssertGreaterThan(lighting.rule(for: .error).flashGapSeconds, 0.25)
            XCTAssertGreaterThan(lighting.rule(for: .working).periodSeconds, 3.4)
            XCTAssertGreaterThan(lighting.rule(for: .working).minBrightness, 0.16)
        }
    }

    @MainActor
    func testMade90OfflinePreviewStaysAboveScrolledRulesWithoutChangingSyncOrMode() throws {
        let dir = try makeTempDir(prefix: "made90-preview")
        defer { try? FileManager.default.removeItem(at: dir) }
        for size in made90WindowSizes {
            let navigation = SettingsNavigationState()
            navigation.navigate(to: .made90)
            var preferences = DeckPreferences(projects: [])
            preferences.nativeAmbient = true
            preferences.ambientEnabled = size.width != 740
            let store = DeckStore(
                persistence: InMemoryPreferenceStore(initial: preferences),
                defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
                made90PresenceProbe: .constant(false)
            )
            store.ambientPreviewRequested = { _ in XCTFail("未连接键盘时应只在窗口内预览") }
            let host = makeMade90SettingsHost(store: store, navigation: navigation, directory: dir, size: size)
            defer { host.teardown() }
            let clip = try XCTUnwrap(host.allViews().compactMap { $0 as? NSScrollView }.max {
                $0.frame.width < $1.frame.width
            }?.contentView)
            let move = try XCTUnwrap(host.findControl(exactLabel: "上移「工作中」优先级"))
            move.scrollToVisible(move.bounds.insetBy(dx: 0, dy: -60))
            let preview = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "预览「工作中」灯效", role: .button))
            waitForSettledScroll(in: host, clip: clip, targetFrame: preview.accessibilityFrame)
            let offset = clip.bounds.origin.y
            XCTAssertGreaterThan(offset, 0)
            let viewport = host.window.convertToScreen(clip.convert(clip.bounds, to: nil))
            XCTAssertTrue(viewport.contains(preview.accessibilityFrame()))
            XCTAssertTrue(preview.accessibilityPerformPress())
            for _ in 0..<6 {
                host.pumpLayout()
                XCTAssertEqual(clip.bounds.origin.y, offset, accuracy: 0.5)
            }
            XCTAssertTrue(viewport.contains(preview.accessibilityFrame()))
            for label in ["MADE90 顶部光幕预览", "预览 · 工作中", "预览过渡", "重置灯光"] {
                let frame = try XCTUnwrap(host.findAccessibilityElement(exactLabel: label), label).accessibilityFrame()
                XCTAssertFalse(frame.isEmpty)
                XCTAssertTrue(host.window.frame.contains(frame), "\(label) \(size)")
                XCTAssertGreaterThanOrEqual(frame.minY, viewport.maxY)
            }
            XCTAssertEqual(clip.bounds.origin.y, offset, accuracy: 0.5)
            XCTAssertEqual(store.preferences.ambientEnabled, preferences.ambientEnabled)
            XCTAssertTrue(store.preferences.nativeAmbient)
        }
    }

    @MainActor
    func testMade90SearchRevealsAndHighlightsTheMatchingControl() throws {
        let dir = try makeTempDir(prefix: "made90-search")
        defer { try? FileManager.default.removeItem(at: dir) }
        let navigation = SettingsNavigationState()
        navigation.navigate(to: .macMenuBar)
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let host = makeMade90SettingsHost(
            store: store, navigation: navigation, directory: dir, size: NSSize(width: 740, height: 560)
        )
        defer { host.teardown() }
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "Mac 顶部灯带预览"))
        host.window.makeKey()
        let field = try XCTUnwrap(host.allViews().compactMap { $0 as? NonAutoFocusingSearchTextField }.first)
        for (query, entryID, label) in [
            ("97 键", "made90-key-matrix", "用按键显示状态"),
            ("光幕", "made90-ambient", "同步到键盘"),
            ("背光", "made90-key-matrix", "用按键显示状态"),
            ("状态指示键", "made90-key-matrix", "用按键显示状态"),
            ("201", "made90-ambient", "同步到键盘")
        ] {
            let find = try commandKey("f", code: kVK_ANSI_F, in: host.window)
            XCTAssertTrue(host.window.performKeyEquivalent(with: find))
            host.pumpLayout()
            XCTAssertTrue(field.isCurrentlyFocused)
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText(query, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            let first = try XCTUnwrap(SettingsSearchIndex.search(query, includeT3: false).first)
            XCTAssertEqual(first.id, entryID, query)
            host.pumpLayout()
            let button = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: first.title).first, query)
            XCTAssertTrue(button.accessibilityPerformPress())
            host.pumpLayout(duration: 0.25)
            XCTAssertFalse(field.isCurrentlyFocused, query)
            XCTAssertEqual(navigation.selectedPane, .made90)
            XCTAssertNil(host.findAccessibilityElement(exactLabel: "Mac 顶部灯带预览"))
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "MADE90 顶部光幕预览"))
            XCTAssertEqual(navigation.highlightedEntryID, entryID)
            let clip = try XCTUnwrap(host.allViews().compactMap { $0 as? NSScrollView }.max {
                $0.frame.width < $1.frame.width
            }?.contentView)
            let viewport = host.window.convertToScreen(clip.convert(clip.bounds, to: nil))
            let target = try XCTUnwrap(host.findControl(exactLabel: label, subrole: .switch))
            XCTAssertTrue(viewport.contains(target.accessibilityFrame()), query)
        }
        let shortcut = try commandKey("5", code: kVK_ANSI_5, in: host.window)
        XCTAssertTrue(host.window.performKeyEquivalent(with: shortcut))
        host.pumpLayout()
        XCTAssertNil(navigation.highlightedEntryID, "Switching panes must discard the old search highlight")
    }

    // MARK: - Slice 4: Progressive Hiding of MADE90 Physical Indicator-Key Picker

    func testMade90IndicatorPickerVisibilityTruthTable() {
        XCTAssertFalse(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: false,
                keyMatrixEnabled: false,
                indicatorMode: .automatic
            )
        )
        XCTAssertFalse(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: false,
                keyMatrixEnabled: false,
                indicatorMode: .disabled
            )
        )
        XCTAssertTrue(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: false,
                keyMatrixEnabled: false,
                indicatorMode: .explicit(.numpad1)
            )
        )
        XCTAssertTrue(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: true,
                keyMatrixEnabled: false,
                indicatorMode: .automatic
            )
        )
        XCTAssertTrue(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: false,
                keyMatrixEnabled: true,
                indicatorMode: .automatic
            )
        )
        XCTAssertTrue(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: true,
                keyMatrixEnabled: true,
                indicatorMode: .disabled
            )
        )
    }

    @MainActor
    func testHostedWorkspacesAndHotkeysPaneProgressivelyShowsAndHidesMade90IndicatorPickers() throws {
        let dir = try makeTempDir(prefix: "settings-indicator-visibility")
        defer { try? FileManager.default.removeItem(at: dir) }

        let repoA = dir.appendingPathComponent("alpha", isDirectory: true)
        let repoB = dir.appendingPathComponent("beta", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)

        let anchorAuto = DeckAnchor(
            label: "Alpha",
            target: .workspace(path: repoA.path, preferredHost: .t3),
            indicatorKeyMode: .automatic
        )
        let anchorExplicit = DeckAnchor(
            label: "Beta",
            target: .workspace(path: repoB.path, preferredHost: .t3),
            indicatorKeyMode: .explicit(.numpad2)
        )

        // Scenario A: No MADE90 detected, 97-key backlight OFF, no explicit key bindings -> 0 pickers visible
        var prefsA = DeckPreferences(projects: [])
        prefsA.lighting.keyMatrixEnabled = false
        prefsA.anchors = [anchorAuto]
        prefsA.hotkeyBindings.attentionQueueIndicatorMode = .automatic

        let storeA = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefsA),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let permissions = makePermissions(accessibility: .granted, notifications: .granted)
        let hotkeyCenterA = HotkeyCenter(store: storeA, backend: NoopHotkeyPlatformBackend())
        let navA = SettingsNavigationState()

        let hostA = OffscreenViewHost(
            rootView: SettingsWorkspacesAndAnchorsPane(
                store: storeA,
                permissions: permissions,
                hotkeyCenter: hotkeyCenterA,
                navigation: navA
            ),
            size: NSSize(width: 760, height: 960),
            appearance: .aqua
        )
        defer { hostA.teardown() }

        XCTAssertTrue(
            hostA.findAccessibilityElements(labelContains: "MADE90 指示键").isEmpty,
            "No MADE90 indicator pickers should appear when hardware is absent, 97-key matrix is off, and no explicit binding exists"
        )

        // Scenario B: Adding a row with an explicit key binding reveals ONLY that row's picker
        XCTAssertTrue(storeA.edit(.upsertAnchor(anchorExplicit)))
        hostA.pumpLayout(duration: 0.05)
        let explicitOnlyLabels = Set(
            hostA.findAccessibilityElements(labelContains: "MADE90 指示键").compactMap { $0.accessibilityLabel() }
        )
        XCTAssertEqual(
            explicitOnlyLabels,
            ["「Beta」MADE90 指示键"],
            "Only the anchor row with an explicit indicator binding should show the picker"
        )

        // Scenario C: Enabling 97-key backlight reveals pickers for ALL anchors AND Attention Queue (3 total)
        XCTAssertTrue(storeA.edit(.keyMatrixEnabled(true)))
        hostA.pumpLayout(duration: 0.05)
        let matrixEnabledLabels = Set(
            hostA.findAccessibilityElements(labelContains: "MADE90 指示键").compactMap { $0.accessibilityLabel() }
        )
        XCTAssertEqual(
            matrixEnabledLabels,
            [
                "「Alpha」MADE90 指示键",
                "「Beta」MADE90 指示键",
                "「下一条待处理」MADE90 指示键"
            ],
            "Enabling 97-key matrix backlight must reveal MADE90 indicator pickers for both anchors and Attention Queue"
        )

        // Scenario D: MADE90 hardware detected with 97-key backlight OFF and all automatic modes -> reveals all pickers
        let storeDetected = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefsA),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(true)
        )
        let hotkeyCenterDetected = HotkeyCenter(store: storeDetected, backend: NoopHotkeyPlatformBackend())
        let navDetected = SettingsNavigationState()
        let hostDetected = OffscreenViewHost(
            rootView: SettingsWorkspacesAndAnchorsPane(
                store: storeDetected,
                permissions: permissions,
                hotkeyCenter: hotkeyCenterDetected,
                navigation: navDetected
            ),
            size: NSSize(width: 760, height: 960),
            appearance: .aqua
        )
        defer { hostDetected.teardown() }

        let detectedLabels = Set(
            hostDetected.findAccessibilityElements(labelContains: "MADE90 指示键").compactMap { $0.accessibilityLabel() }
        )
        XCTAssertEqual(
            detectedLabels,
            [
                "「Alpha」MADE90 指示键",
                "「下一条待处理」MADE90 指示键"
            ],
            "When MADE90 is detected, both the Anchor row and Attention Queue row must show the indicator-key picker"
        )
    }

    // MARK: - Slice 5: Auto-Discovered T3 Workspace Chip Flow-Wrap (Zero Right-Edge Clipping)

    func testWrappingFlowLayoutWrapsChipsWithinDefaultAndMinimumWidthsWithoutClipping() {
        let chipSizes: [CGSize] = [
            CGSize(width: 112, height: 22),
            CGSize(width: 138, height: 22),
            CGSize(width: 126, height: 22),
            CGSize(width: 144, height: 22),
            CGSize(width: 118, height: 22),
            CGSize(width: 132, height: 22),
            CGSize(width: 560, height: 22) // Oversized single workspace name must clamp, never overflow
        ]

        for containerWidth in [CGFloat(520), CGFloat(440)] {
            let arranged = WrappingFlowLayout.arrange(
                itemSizes: chipSizes,
                maxWidth: containerWidth,
                horizontalSpacing: 6,
                verticalSpacing: 6
            )
            XCTAssertEqual(arranged.frames.count, chipSizes.count)
            for (index, frame) in arranged.frames.enumerated() {
                XCTAssertGreaterThanOrEqual(frame.minX, 0, "Chip \(index) must not clip on leading edge at width \(containerWidth)")
                XCTAssertLessThanOrEqual(
                    frame.maxX,
                    containerWidth + 0.001,
                    "Chip \(index) must never clip past trailing edge at width \(containerWidth)"
                )
            }
            // Must wrap into multiple rows instead of overflowing onto a single clipped horizontal line
            let distinctRows = Set(arranged.frames.map { Int($0.minY.rounded()) })
            XCTAssertGreaterThanOrEqual(distinctRows.count, 3)
            XCTAssertGreaterThan(arranged.totalSize.height, 22)
        }
    }

    @MainActor
    func testAutoDiscoveredT3WorkspaceChipsRenderWithoutHorizontalClippingAtDefaultAndMinimumWidths() async throws {
        let dir = try makeTempDir(prefix: "settings-t3-chips")
        defer { try? FileManager.default.removeItem(at: dir) }

        let discovered = [
            "agent-deck",
            "swift-melgeek-made90",
            "agent-monitor-runtime",
            "workspace-analytics-core",
            "design-tokens-library",
            "desktop-shell-integration",
            "long-monorepo-workspace-name-for-minimum-width-check"
        ].map { DeckProject(path: "/tmp/t3/\($0)") }

        var prefs = DeckPreferences(projects: [])
        prefs.watchAllT3Projects = true
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        store.discoverProjectsOverride = { discovered }
        await store.refreshDiscoveredProjects()
        XCTAssertEqual(store.preferencesSlice.discoveredProjects.count, discovered.count)

        let permissions = makePermissions(accessibility: .granted, notifications: .granted)
        let hotkeyCenter = HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend())
        let loginManager = LaunchAtLoginManager(statusProvider: { .notRegistered })
        let onboarding = makeOnboarding(in: dir)
        let updater = AppUpdater.live(onTerminateForInstall: {})
        let visibility = DeckWindowVisibility(isVisible: true)

        for size in [NSSize(width: 820, height: 640), NSSize(width: 740, height: 560)] {
            let navigation = SettingsNavigationState()
            navigation.navigate(to: .workspaces)
            let host = OffscreenViewHost(
                rootView: SettingsWindowView(
                    store: store,
                    permissions: permissions,
                    hotkeyCenter: hotkeyCenter,
                    navigation: navigation,
                    loginManager: loginManager,
                    harnessOnboarding: onboarding,
                    updater: updater,
                    visibility: visibility
                ),
                size: size,
                appearance: .aqua
            )
            defer { host.teardown() }

            let snapshot = host.renderSnapshotData()
            XCTAssertFalse(snapshot.isEmpty, "Workspaces pane with flow-wrapped T3 chips must render cleanly at \(size)")

            let chips = host.findAccessibilityElements(labelContains: "已发现 T3 工作区")
            XCTAssertEqual(chips.count, discovered.count, "All discovered T3 workspace chips must render at \(size)")
            let windowFrame = host.window.frame
            var rowYBuckets: Set<Int> = []
            for chip in chips {
                let chipFrame = chip.accessibilityFrame()
                XCTAssertGreaterThan(chipFrame.width, 0)
                XCTAssertGreaterThanOrEqual(chipFrame.minX, windowFrame.minX - 0.5)
                XCTAssertLessThanOrEqual(
                    chipFrame.maxX,
                    windowFrame.maxX + 0.5,
                    "Workspace chip '\(chip.accessibilityLabel() ?? "")' must not clip past trailing window edge at \(size)"
                )
                rowYBuckets.insert(Int(chipFrame.minY.rounded()))
            }
            XCTAssertGreaterThanOrEqual(
                rowYBuckets.count,
                2,
                "Auto-discovered T3 workspace chips should wrap naturally across multiple rows at \(size)"
            )
        }
    }

    @MainActor
    func testSettingsSearchScrollsBelowTheFoldEntriesIntoViewAt820x640() throws {
        let dir = try makeTempDir(prefix: "settings-scroll-to-entry")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let permissions = makePermissions(accessibility: .granted, notifications: .granted)
        let hotkeyCenter = HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend())
        let navigation = SettingsNavigationState()
        let loginManager = LaunchAtLoginManager(statusProvider: { .notRegistered })
        let onboarding = makeOnboarding(in: dir)
        let updater = AppUpdater.live(onTerminateForInstall: {})
        let visibility = DeckWindowVisibility(isVisible: true)

        let host = OffscreenViewHost(
            rootView: SettingsWindowView(
                store: store,
                permissions: permissions,
                hotkeyCenter: hotkeyCenter,
                navigation: navigation,
                loginManager: loginManager,
                harnessOnboarding: onboarding,
                updater: updater,
                visibility: visibility
            ),
            size: NSSize(width: 820, height: 640),
            appearance: .aqua
        )
        defer { host.teardown() }

        func detailScrollOffset(showing label: String? = nil) throws -> CGFloat {
            let scrollView = try XCTUnwrap(
                host.allViews()
                    .compactMap { $0 as? NSScrollView }
                    .max(by: { $0.frame.width < $1.frame.width }),
                "Settings detail column must host an NSScrollView"
            )
            let clip = scrollView.contentView
            if let label {
                let viewport = host.window.convertToScreen(clip.convert(clip.bounds, to: nil))
                let targets = host.findAccessibilityElements(labelContains: label)
                XCTAssertTrue(
                    targets.contains { element in
                        let frame = element.accessibilityFrame()
                        return !frame.isEmpty && viewport.contains(frame)
                    },
                    "Expected a visible control for ‘\(label)’ in the settings detail pane"
                )
            }
            return clip.bounds.origin.y
        }

        // 1. Verify both scroll position and control visibility in the General pane.
        let generalTopY = try detailScrollOffset()
        let updatesEntry = try XCTUnwrap(
            SettingsSearchIndex.entries().first(where: { $0.id == "software-updates" })
        )
        navigation.activate(updatesEntry)
        host.pumpLayout(duration: 0.28)
        let updatesY = try detailScrollOffset(showing: "自动检查更新")
        XCTAssertNotEqual(
            updatesY,
            generalTopY,
            "Selecting 'software-updates' must scroll the General pane below the fold at 820x640"
        )

        let notificationsEntry = try XCTUnwrap(
            SettingsSearchIndex.entries().first(where: { $0.id == "notifications" })
        )
        navigation.activate(notificationsEntry)
        host.pumpLayout(duration: 0.28)
        let notificationsY = try detailScrollOffset(showing: "接收会话通知")
        XCTAssertNotEqual(
            notificationsY,
            generalTopY,
            "Selecting 'notifications' must scroll the General pane to reveal the notifications section"
        )

        // 2. Workspaces & Hotkeys pane: multi-ID highlight sections ("quick-switcher" inside
        //    ["global-hotkeys", "quick-switcher"] and "t3-sidebar-hotkeys") must scroll cleanly.
        let workspacesEntry = try XCTUnwrap(
            SettingsSearchIndex.entries().first(where: { $0.id == "manual-projects" })
        )
        navigation.activate(workspacesEntry)
        host.pumpLayout(duration: 0.28)
        let workspacesTopY = try detailScrollOffset()

        let quickSwitcherEntry = try XCTUnwrap(
            SettingsSearchIndex.entries().first(where: { $0.id == "quick-switcher" })
        )
        navigation.activate(quickSwitcherEntry)
        host.pumpLayout(duration: 0.28)
        let quickSwitcherY = try detailScrollOffset(showing: "搜索会话")
        XCTAssertNotEqual(
            quickSwitcherY,
            workspacesTopY,
            "Selecting secondary multi-ID entry 'quick-switcher' must scroll into view"
        )

        let t3HotkeysEntry = try XCTUnwrap(
            SettingsSearchIndex.entries().first(where: { $0.id == "t3-sidebar-hotkeys" })
        )
        navigation.activate(t3HotkeysEntry)
        host.pumpLayout(duration: 0.28)
        let t3HotkeysY = try detailScrollOffset(showing: "⌘1")
        XCTAssertNotEqual(
            t3HotkeysY,
            workspacesTopY,
            "Selecting 't3-sidebar-hotkeys' must scroll to the bottom section"
        )

        // Search still reaches the recorder while T3 is off. Sidebar navigation stays in Workspaces.
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
        for query in ["命令录制", "录制命令快捷键", "快捷命令快捷键", "command hotkey"] {
            XCTAssertEqual(SettingsSearchIndex.search(query, includeT3: false).first?.pane, .commands, query)
        }
        navigation.searchQuery = "命令录制"
        host.pumpLayout()
        let record = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "录制命令快捷键").first)
        XCTAssertTrue(record.accessibilityPerformPress())
        host.pumpLayout(duration: 0.28)
        XCTAssertEqual(navigation.selectedPane, .commands)
        XCTAssertEqual(navigation.highlightedEntryID, "command-hotkeys")
        _ = try detailScrollOffset(showing: "录制「C1 ·")

        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        navigation.searchQuery = "T3 侧边栏导航"
        host.pumpLayout()
        let sidebar = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "T3 侧边栏导航").first)
        XCTAssertTrue(sidebar.accessibilityPerformPress())
        host.pumpLayout(duration: 0.28)
        XCTAssertEqual(navigation.selectedPane, .workspaces)
        XCTAssertEqual(navigation.highlightedEntryID, "t3-sidebar-hotkeys")
        _ = try detailScrollOffset(showing: "录制「T3 侧边栏 ⌘1」")

        // 3. A quick change of results across panes must leave the latest target visible.
        navigation.activate(quickSwitcherEntry)
        navigation.activate(updatesEntry)
        host.pumpLayout(duration: 0.28)
        XCTAssertEqual(navigation.selectedPane, .general)
        _ = try detailScrollOffset(showing: "自动检查更新")
    }

    @MainActor
    func testAppearanceEditsSyncedSessionColorAndIndicatorWithoutAKeyboard() throws {
        let dir = try makeTempDir(prefix: "session-colors")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("preferences.json")
        var prefs = DeckPreferences(projects: [DeckProject(path: dir.path)])
        prefs.anchors = [
            DeckAnchor(label: "Test", target: .workspace(path: dir.path, preferredHost: .t3), indicatorKey: .numpad1)
        ]
        prefs.lighting.keyMatrixEnabled = true
        prefs.colors["working"] = "123456"
        prefs.menuBarLighting = .menuBarSoft
        try JSONEncoder().encode(prefs).write(to: url)
        let store = DeckStore(persistence: PreferenceStore(url: url), defaultProject: nil, made90PresenceProbe: .constant(false))
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T10:00:00.000Z",
            sessions: [TestSupport.aggregate(id: "claude:color", harness: .claude, state: .working, cwd: dir.path, title: "Test")]
        ))
        let host = colorSettingsHost(store: store, in: dir)
        defer { host.teardown() }
        let expand = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "会话状态颜色", role: .button))
        XCTAssertTrue(expand.accessibilityPerformPress())
        host.pumpLayout()
        let sync = try XCTUnwrap(host.findControl(exactLabel: "与 MADE90 灯带同步", role: .checkBox))
        XCTAssertEqual((sync.accessibilityValue() as? NSNumber)?.boolValue, true)
        let help = try XCTUnwrap(sync.accessibilityHelp())
        for term in ["底部色条", "状态按键", "MADE90 顶部灯带", "独立配色", "默认色", "状态未知", "Mac 顶部灯带"] {
            XCTAssertTrue(help.contains(term), "Explain \(term) alongside the sync switch")
        }
        let well = try XCTUnwrap(host.findControl(exactLabel: "工作中颜色") as? NSColorWell)
        well.color = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        XCTAssertTrue(well.sendAction(well.action, to: well.target))
        host.pumpLayout()
        XCTAssertEqual(store.dashboardSurface.items.first?.stateColorHex, "FF00FF")
        XCTAssertEqual(store.surfaceSnapshot.keyColors[.numpad1], DeckColor(r: 255, g: 0, b: 255))
        let saved = PreferenceStore(url: url).load(defaultProject: nil).value
        XCTAssertEqual(saved.lighting.rule(for: .working).color, "FF00FF")
        XCTAssertEqual(saved.colors["working"], "123456")
        XCTAssertEqual(saved.menuBarLighting, .menuBarSoft)
    }

    @MainActor
    func testIndependentSessionColorsSurviveSyncChangesAndMade90PresetsAfterRestart() throws {
        let dir = try makeTempDir(prefix: "independent-colors")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("preferences.json")
        let legacy = """
        {
            "colors": { "running": "#123456" },
            "lighting": { "syncKeyColors": false },
            "menuBarLighting": { "brightness": 0.60 }
        }
        """
        try Data(legacy.utf8).write(to: url)
        let store = DeckStore(persistence: PreferenceStore(url: url), defaultProject: nil, made90PresenceProbe: .constant(false))
        store.setKeyIndicatorStates([.numpad1: .working, .numpad2: .stale])
        let host = colorSettingsHost(store: store, in: dir)
        defer { host.teardown() }
        let expand = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "会话状态颜色", role: .button))
        XCTAssertTrue(expand.accessibilityPerformPress())
        host.pumpLayout()
        let sync = try XCTUnwrap(host.findControl(exactLabel: "与 MADE90 灯带同步", role: .checkBox))
        XCTAssertEqual((sync.accessibilityValue() as? NSNumber)?.boolValue, false)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "#123456"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "#FFBF58"), "Unconfigured states use their independent defaults")

        let working = try XCTUnwrap(host.findControl(exactLabel: "工作中颜色") as? NSColorWell)
        working.color = NSColor(srgbRed: 0, green: 1, blue: 1, alpha: 1)
        XCTAssertTrue(working.sendAction(working.action, to: working.target))
        host.pumpLayout()
        XCTAssertEqual(store.surfaceSnapshot.keyColors[.numpad1], DeckColor(r: 0, g: 255, b: 255))
        XCTAssertEqual(store.preferences.lighting.rule(for: .working).color, "2484FF")

        XCTAssertTrue(sync.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.surfaceSnapshot.colorHex(for: .working), "2484FF")
        let unknown = try XCTUnwrap(host.findControl(exactLabel: "状态未知颜色") as? NSColorWell)
        unknown.color = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        XCTAssertTrue(unknown.sendAction(unknown.action, to: unknown.target))
        host.pumpLayout()
        XCTAssertEqual(store.surfaceSnapshot.keyColors[.numpad2], DeckColor(r: 255, g: 0, b: 0))
        XCTAssertEqual(store.preferences.lighting.rules, AmbientLightingConfig.standard.rules)
        XCTAssertTrue(sync.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.surfaceSnapshot.colorHex(for: .working), "00FFFF")
        XCTAssertTrue(store.edit(.applyLightingPreset(.focus)))

        let restarted = DeckStore(persistence: PreferenceStore(url: url), defaultProject: nil, made90PresenceProbe: .constant(false))
        XCTAssertFalse(restarted.preferences.lighting.syncKeyColors)
        XCTAssertEqual(restarted.surfaceSnapshot.colorHex(for: .working), "00FFFF")
        XCTAssertEqual(restarted.surfaceSnapshot.colorHex(for: .stale), "FF0000")
        XCTAssertEqual(restarted.preferences.lighting.rule(for: .idle).style, .releaseNative)
        XCTAssertEqual(restarted.preferences.menuBarLighting, AmbientLightingConfig(brightness: 0.60))

        XCTAssertTrue(restarted.edit(.resetLighting))
        XCTAssertFalse(restarted.preferences.lighting.syncKeyColors, "Resetting keyboard lighting must not turn on color sync in Appearance")
        XCTAssertEqual(restarted.surfaceSnapshot.colorHex(for: .working), "00FFFF")
        XCTAssertEqual(restarted.preferences.lighting.rule(for: .idle).style, .breath)
    }

    @MainActor
    func testResettingSessionColorsResetsOnlyTheVisiblePalette() throws {
        let dir = try makeTempDir(prefix: "reset-session-colors")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("preferences.json")
        var prefs = DeckPreferences(projects: [])
        prefs.colors = ["working": "123456", "stale": "112233"]
        prefs.lighting = .focus
        var working = prefs.lighting.rule(for: .working)
        working.color = "876543"
        prefs.lighting.setRule(working, for: .working)
        prefs.menuBarLighting = .menuBarSoft
        try JSONEncoder().encode(prefs).write(to: url)
        let store = DeckStore(persistence: PreferenceStore(url: url), defaultProject: nil)
        let host = colorSettingsHost(store: store, in: dir)
        defer { host.teardown() }
        let expand = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "会话状态颜色", role: .button))
        XCTAssertTrue(expand.accessibilityPerformPress())
        host.pumpLayout()

        let reset = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "恢复默认颜色", role: .button))
        XCTAssertTrue(reset.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.preferences.lighting, .focus, "Restore the five rule colors without resetting motion or brightness")
        XCTAssertEqual(store.surfaceSnapshot.colorHex(for: .stale), "9BA2AD")
        let sync = try XCTUnwrap(host.findControl(exactLabel: "与 MADE90 灯带同步", role: .checkBox))
        XCTAssertTrue(sync.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.surfaceSnapshot.colorHex(for: .working), "123456")

        XCTAssertTrue(reset.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.surfaceSnapshot.colorHex(for: .working), "58A7FF")
        let reloaded = PreferenceStore(url: url).load(defaultProject: nil).value
        XCTAssertEqual(reloaded.lighting.rule(for: .working).color, "2484FF")
        XCTAssertEqual(reloaded.menuBarLighting, .menuBarSoft)
    }

    @MainActor
    func testSessionColorSearchExpandsAndRevealsAllPickersAtSettingsWindowSizes() throws {
        let dir = try makeTempDir(prefix: "session-color-search")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, made90PresenceProbe: .constant(false))
        for (width, height, query) in [(740, 560, "状态颜色"), (820, 640, "会话状态颜色"), (960, 720, "状态颜色")] {
            let navigation = SettingsNavigationState()
            let host = colorSettingsHost(store: store, in: dir, navigation: navigation, size: NSSize(width: width, height: height))
            defer { host.teardown() }
            if width == 820 {
                navigation.navigate(to: .profiles)
            } else {
                navigation.navigate(to: .general, highlight: "software-updates")
            }
            host.pumpLayout(duration: 0.28)
            navigation.requestSearchFocus()
            navigation.searchQuery = query
            host.pumpLayout()
            let result = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "会话状态颜色")
                .first { $0.searchableTextCandidates().contains { $0.contains("通用与更新") } })
            XCTAssertTrue(result.accessibilityPerformPress())
            host.pumpLayout(duration: 0.28)
            XCTAssertEqual(navigation.selectedPane, .general)
            let entry = try XCTUnwrap(SettingsSearchIndex.search(query, includeT3: false).first)
            XCTAssertEqual(navigation.highlightedEntryID, entry.id)
            let sync = try XCTUnwrap(host.findControl(exactLabel: "与 MADE90 灯带同步", role: .checkBox))
            let clip = try XCTUnwrap(sync.enclosingScrollView?.contentView)
            let viewport = host.window.convertToScreen(clip.convert(clip.bounds, to: nil))
            XCTAssertTrue(viewport.contains(sync.accessibilityFrame()))
            for name in ["工作中", "等待输入", "已完成", "异常", "空闲", "状态未知"] {
                let well = try XCTUnwrap(host.findControl(exactLabel: "\(name)颜色", role: .colorWell))
                XCTAssertTrue(viewport.contains(well.accessibilityFrame()), "\(name) at \(width) × \(height)")
                let label = try XCTUnwrap(host.findAccessibilityElement(exactLabel: name, role: .staticText))
                XCTAssertTrue(viewport.contains(label.accessibilityFrame()), "\(name) at \(width) × \(height)")
            }
            if width == 740 {
                let collapse = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "会话状态颜色", role: .button))
                XCTAssertTrue(collapse.accessibilityPerformPress())
                host.pumpLayout()
                XCTAssertNil(host.findControl(exactLabel: "工作中颜色", role: .colorWell))
                XCTAssertTrue(result.accessibilityPerformPress())
                host.pumpLayout(duration: 0.28)
                XCTAssertNotNil(host.findControl(exactLabel: "工作中颜色", role: .colorWell))
            }
        }
    }

    @MainActor
    private func colorSettingsHost(
        store: DeckStore,
        in dir: URL,
        navigation: SettingsNavigationState = SettingsNavigationState(),
        size: NSSize = NSSize(width: 740, height: 560)
    ) -> OffscreenViewHost<SettingsWindowView> {
        OffscreenViewHost(
            rootView: SettingsWindowView(
                store: store,
                permissions: makePermissions(accessibility: .granted, notifications: .granted),
                hotkeyCenter: HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend()),
                navigation: navigation,
                loginManager: LaunchAtLoginManager(statusProvider: { .notRegistered }),
                harnessOnboarding: makeOnboarding(in: dir),
                updater: AppUpdater.live(onTerminateForInstall: {}),
                visibility: DeckWindowVisibility(isVisible: true)
            ),
            size: size
        )
    }

    @MainActor
    private func isSearchFocused(
        _ field: NonAutoFocusingSearchTextField,
        in host: OffscreenViewHost<SettingsWindowView>
    ) -> Bool {
        if host.firstResponder === field {
            return true
        }
        if let editor = field.currentEditor(), host.firstResponder === editor {
            return true
        }
        if let textView = host.firstResponder as? NSTextView, textView.delegate === field {
            return true
        }
        return false
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor
    private func makePermissions(
        accessibility: DeckPermissionStatus,
        notifications: DeckPermissionStatus
    ) -> DeckPermissionsMonitor {
        DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(
                accessibility: accessibility,
                notifications: notifications
            ),
            signingStatus: .adHoc,
            probes: DeckPermissionProbes(
                checkAccessibility: { accessibility.isGranted },
                hasBundleIdentifier: { true },
                checkNotifications: { $0(notifications) }
            )
        )
    }

    @MainActor
    private func makeOnboarding(in dir: URL) -> HarnessOnboardingController {
        let runtime = AgentMonitorRuntime(
            configuration: .init(
                runtimeSync: .init(destinationDirectory: dir.appendingPathComponent("runtime", isDirectory: true)),
                homeDir: dir.path,
                probeLoginShellPath: false
            )
        )
        return HarnessOnboardingController(
            service: runtime.makeSetupService(options: .init(isolateEnvironment: true, pathEnvOverride: ""))
        )
    }
}
