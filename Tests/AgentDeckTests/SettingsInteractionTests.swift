import AppKit
import Carbon.HIToolbox
import XCTest

@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI

final class SettingsInteractionTests: XCTestCase {
    @MainActor
    func testFocusingCommandTextOrSearchReturnsDeleteToTheEditor() throws {
        let backend = FakeHotkeyPlatformBackend()
        let fixture = MacMenuBarSettingsFixture(backend: backend)
        let center = fixture.hotkeys
        let store = fixture.store
        store.preferencesChanged = { [weak center] in center?.sync() }
        let c1 = DeckHotkeyTarget.t3HostCommand(store.preferences.commands[0].id)
        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        XCTAssertEqual(center.bind(f14, to: c1), .bound(f14))
        fixture.navigation.navigate(to: .commands)
        let host = fixture.host(size: MacMenuBarSettingsFixture.standard)
        defer { host.teardown() }
        let button = try XCTUnwrap(
            host.findAccessibilityElements(role: .button, labelContains: "录制「C1 ·").first)
        XCTAssertTrue(button.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(center.activeRecordingTarget, c1)
        let editor = try XCTUnwrap(
            host.allViews().compactMap { $0 as? NSTextView }.first {
                $0.string == store.preferences.commands[1].prompt
            })
        XCTAssertTrue(host.makeFirstResponder(editor))
        host.pumpLayout()
        XCTAssertTrue(host.window.firstResponder === editor)
        XCTAssertNil(center.activeRecordingTarget)
        let consumed = backend.sendKeyDown(HotkeyRecordedKeyEvent(keyCode: UInt16(kVK_Delete)))
        host.pumpLayout()
        XCTAssertFalse(consumed, "Delete was consumed by recorder even after C2 received text focus")
        XCTAssertEqual(center.currentShortcut(for: c1), f14)

        let title = try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextField }.first {
            $0.stringValue == store.preferences.commands[1].title
        })
        let search = try XCTUnwrap(host.allViews().compactMap { $0 as? NonAutoFocusingSearchTextField }.first)
        for field in [title, search] {
            XCTAssertTrue(button.accessibilityPerformPress())
            host.pumpLayout()
            XCTAssertEqual(center.activeRecordingTarget, c1)
            if field === search {
                search.focusExplicitly()
            } else {
                XCTAssertTrue(host.makeFirstResponder(field))
            }
            host.pumpLayout()
            XCTAssertNil(center.activeRecordingTarget)
            XCTAssertFalse(backend.sendKeyDown(HotkeyRecordedKeyEvent(keyCode: UInt16(kVK_Delete))))
            XCTAssertEqual(center.currentShortcut(for: c1), f14)
        }
    }

    @MainActor
    func testRetryingRejectedCommandClearsOnlyItsOwnBanner() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
        let prefs = DeckPreferences(projects: [])
        try persistence.saveSynchronously(prefs)
        let store = MacMenuBarSettingsFixture(persistence: persistence).store
        let data = try Data(contentsOf: url)
        try Data("oops".utf8).write(to: url)
        let id = store.preferences.commands[1].id
        XCTAssertFalse(store.edit(.commandPrompt(id, "retry")))
        try data.write(to: url)
        store.retryCommandEdit(id)
        store.flushPersistence()
        XCTAssertEqual(persistence.load(defaultProject: nil).value.commands[1].prompt, "retry")
        XCTAssertNil(store.preferencesSlice.unsavedCommands[id])
        XCTAssertNil(store.feedbackBannerSlice.message)
        try Data("oops".utf8).write(to: url)
        XCTAssertFalse(store.edit(.commandTitle(id, "new title")))
        store.message = "会话已结束"
        try data.write(to: url)
        store.retryCommandEdit(id)
        XCTAssertEqual(store.feedbackBannerSlice.message, "会话已结束")
    }

    @MainActor
    func testRejectedLightChangesRestoreBothSlidersAndShowTheError() throws {
        for (pane, label) in [(SettingsPane.macMenuBar, "整体亮度"), (.made90, "光幕亮度")] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
            var prefs = DeckPreferences(projects: [])
            prefs.menuBarLighting.brightness = 0.80
            prefs.lighting.brightness = 0.80
            try persistence.saveSynchronously(prefs)
            let fixture = MacMenuBarSettingsFixture(persistence: persistence)
            fixture.navigation.navigate(to: pane)
            let host = fixture.host(size: MacMenuBarSettingsFixture.standard)
            defer { host.teardown() }
            let data = try Data(contentsOf: url)
            let slider = try XCTUnwrap(host.findAccessibilityElement(exactLabel: label, role: .slider))
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "80%"))
            try Data("oops".utf8).write(to: url)
            XCTAssertTrue(slider.accessibilityPerformIncrement())
            host.pumpLayout(duration: 0.5)
            XCTAssertNotNil(fixture.store.message)
            XCTAssertNil(host.findAccessibilityElement(exactLabel: "85%"))
            XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "80%"))
            XCTAssertFalse(host.findAccessibilityElements(labelContains: "未保存").isEmpty)
            XCTAssertEqual(try Data(contentsOf: url), Data("oops".utf8))
            try data.write(to: url)
            XCTAssertTrue(slider.accessibilityPerformIncrement())
            host.pumpLayout(duration: 0.5)
            XCTAssertTrue(host.findAccessibilityElements(labelContains: "未保存").isEmpty)
            XCTAssertNil(fixture.store.message)
            fixture.navigation.navigate(to: .general)
            host.pumpLayout()
            fixture.store.flushPersistence()
            let value = persistence.load(defaultProject: nil).value
            let saved = pane == .macMenuBar ? value.menuBarLighting.brightness : value.lighting.brightness
            XCTAssertEqual(saved, 0.85, accuracy: 0.001)
        }
    }

    @MainActor
    func testBothLightingEditorsCanRetryTheLatestBackgroundWrite() throws {
        for pane in [SettingsPane.macMenuBar, .made90] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("preferences.json")
            let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
            let fixture = MacMenuBarSettingsFixture(persistence: persistence)
            fixture.navigation.navigate(to: pane)
            let host = fixture.host()
            defer { host.teardown() }

            // A regular file prevents the background writer from creating the preferences directory.
            try Data("blocked".utf8).write(to: directory)
            for brightness in [0.80, 0.95] {
                var config = AmbientLightingConfig.standard
                config.brightness = brightness
                let edit: PreferenceEdit = pane == .macMenuBar ? .updateMenuBarLighting(config) : .updateLighting(config)
                XCTAssertTrue(fixture.store.edit(edit))
            }
            fixture.store.flushPersistence()
            host.pumpLayout()
            let retry = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "重试保存配置", role: .button))
            try FileManager.default.removeItem(at: directory)
            XCTAssertTrue(retry.accessibilityPerformPress())
            host.pumpLayout()
            XCTAssertNil(fixture.store.feedbackBannerSlice.message)
            XCTAssertNil(host.findAccessibilityElement(exactLabel: "重试保存配置", role: .button))
            let value = persistence.load(defaultProject: nil).value
            let saved = pane == .macMenuBar ? value.menuBarLighting.brightness : value.lighting.brightness
            XCTAssertEqual(saved, 0.95, accuracy: 0.001)
        }
    }

    @MainActor
    func testRejectedSessionColorsStayInAppearanceAndClearAfterRetry() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let persistence = PreferenceStore(url: url)
        try persistence.saveSynchronously(DeckPreferences(projects: []))
        let fixture = MacMenuBarSettingsFixture(persistence: persistence)
        fixture.navigation.navigate(to: .general, highlight: SettingsSearchID.sessionColors)
        let host = fixture.host()
        defer { host.teardown() }
        host.pumpLayout(duration: 0.3)
        let toggle = try XCTUnwrap(host.findControl(exactLabel: "与 MADE90 灯带同步", subrole: .switch))
        let original = try Data(contentsOf: url)
        try Data("bad".utf8).write(to: url)
        XCTAssertTrue(toggle.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "未保存").isEmpty)
        try original.write(to: url)
        XCTAssertTrue(toggle.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "未保存").isEmpty)
        XCTAssertNil(fixture.store.message)
        for edit in [PreferenceEdit.sessionColor(.working, "AABBCC"), .resetColors] {
            let previous = try Data(contentsOf: url)
            try Data("bad".utf8).write(to: url)
            XCTAssertFalse(fixture.store.edit(edit))
            try previous.write(to: url)
            XCTAssertTrue(fixture.store.edit(edit))
            XCTAssertNil(fixture.store.message)
        }
    }

    @MainActor
    func testDeviceConflictReplacesStaleHardwareFrameWithLocalPreview() throws {
        var prefs = DeckPreferences(projects: [])
        prefs.nativeAmbient = true
        prefs.ambientEnabled = true
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: prefs), defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: Made90PresenceProbe(candidateCount: { 2 }))
        var sent = 0
        store.ambientPreviewRequested = { _ in sent += 1 }
        store.ambientLive.update(
            AmbientLiveSnapshot(
                rgb: [UInt8](repeating: 20, count: 603), label: "原设备画面", hardwareActive: true,
                activeState: .error))
        let host = OffscreenViewHost(
            rootView: Made90LightingEditor(store: store), size: NSSize(width: 511, height: 500))
        defer { host.teardown() }
        host.pumpLayout()
        let button = try XCTUnwrap(
            host.findAccessibilityElement(exactLabel: "预览「工作中」灯效", role: .button))
        XCTAssertTrue(store.preferencesSlice.made90Conflict)
        XCTAssertTrue(store.ambientLive.hasHardwareFrame)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "本地预览 · 空闲"))
        XCTAssertTrue(button.accessibilityPerformPress())
        host.pumpLayout(duration: 0.35)
        XCTAssertEqual(sent, 0)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "预览 · 工作中"))
        let strip = try XCTUnwrap(host.allViews().compactMap { $0 as? OpticalLightBarNSView }.first)
        XCTAssertFalse(strip.hasHardwareFrameSubscription)
        XCTAssertTrue(strip.hasLocalPreviewSubscription)
        store.ambientLive.update(.inactive)
        host.pumpLayout(duration: 0.12)
        XCTAssertTrue(button.accessibilityPerformPress())
        host.pumpLayout(duration: 0.35)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "预览 · 工作中"))
    }

    @MainActor
    func testMacTrialRendersTheChosenAnimationWhileDesktopStripIsOff() throws {
        let fixture = MacMenuBarSettingsFixture()
        fixture.navigation.navigate(to: .macMenuBar, highlight: SettingsSearchID.menuBarLightRules)
        let host = fixture.host()
        defer { host.teardown() }
        host.pumpLayout(duration: 0.3)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for key in [AmbientStateKey.working, .error] {
            let label = "预览「\(key.title)」灯效"
            let button = try XCTUnwrap(host.findAccessibilityElement(exactLabel: label, role: .button))
            XCTAssertTrue(button.accessibilityPerformPress())
            host.pumpLayout()
            let strip = try XCTUnwrap(host.allViews().compactMap { $0 as? MenuBarLightBandView }.first)
            let band = strip.band
            XCTAssertGreaterThan(band.bounds.width, 0)
            XCTAssertEqual(band.frame, strip.bounds)
            XCTAssertGreaterThan(band.opacity, 0)
            let sweeping = band.mask?.sublayers?.contains { $0.animation(forKey: "sweep") != nil } == true
            XCTAssertEqual(sweeping, !reduceMotion && key == .working)
            XCTAssertEqual(band.animation(forKey: "pulse") != nil, !reduceMotion && key == .error)
            if key == .error && !reduceMotion {
                // Simulate the end of a finite flash while the same rule is still selected.
                band.removeAnimation(forKey: "pulse")
                XCTAssertTrue(button.accessibilityPerformPress())
                host.pumpLayout()
                XCTAssertNotNil(band.animation(forKey: "pulse"))
            }
            XCTAssertFalse(fixture.store.preferences.menuBarLightEnabled)
        }
    }

    @MainActor
    func testRegisteredHotkeysDeferToSettingsOnlyWhileKey() throws {
        let backend = FakeHotkeyPlatformBackend()
        let paneKey = HotkeyShortcut(keyCode: UInt16(kVK_ANSI_6), modifiers: .command)
        let searchKey = HotkeyShortcut(keyCode: UInt16(kVK_ANSI_F), modifiers: .command)
        var prefs = DeckPreferences(projects: [])
        prefs.globalHotkeys = true
        prefs.hotkeyBindings.quickSwitcher = paneKey
        prefs.hotkeyBindings.toggleDashboard = searchKey
        let fixture = MacMenuBarSettingsFixture(persistence: InMemoryPreferenceStore(initial: prefs), backend: backend)
        let controller = SettingsWindowController(
            store: fixture.store, permissions: fixture.permissions, hotkeyCenter: fixture.hotkeys,
            harnessOnboarding: fixture.onboarding, updater: fixture.updater,
            screenInventory: ScreenInventoryMonitor(), navigation: fixture.navigation,
            loginManager: fixture.login)
        var dispatches = 0
        fixture.hotkeys.onSummonQuickSwitcher = { dispatches += 1 }
        fixture.hotkeys.onToggleDashboard = { dispatches += 1 }
        fixture.hotkeys.sync()
        let trigger = fixture.navigation.focusSearchTrigger
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertTrue(backend.simulatePress(paneKey))
        XCTAssertEqual(controller.currentPane, .made90)
        XCTAssertTrue(backend.simulatePress(searchKey))
        XCTAssertNotEqual(fixture.navigation.focusSearchTrigger, trigger)
        XCTAssertEqual(dispatches, 0)
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        XCTAssertTrue(backend.simulatePress(paneKey))
        XCTAssertTrue(backend.simulatePress(searchKey))
        XCTAssertEqual(dispatches, 2)
    }
}
