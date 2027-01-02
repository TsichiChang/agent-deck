@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import Foundation
import SwiftUI
import XCTest

@MainActor
final class SettingsModifyRestartSeamTests: XCTestCase {
    private final class StubSetupService: AgentMonitorSetupServing, @unchecked Sendable {
        private func emptyReport() -> HarnessEnvironmentReport {
            HarnessEnvironmentReport(
                repo: .init(status: "ready", repoDir: "/tmp/stub-monitor", hasNodeModules: true, hasValidators: true),
                nodePath: "/usr/bin/env",
                harnesses: []
            )
        }

        private func emptyPlan(_ operation: String) -> HarnessOperationPlan {
            HarnessOperationPlan(
                operation: operation,
                homeDir: "/tmp/stub-home",
                repoDir: "/tmp/stub-monitor",
                backupDir: "/tmp/stub-backup",
                files: [],
                hasChanges: false,
                needsBackup: false,
                hasConflicts: false,
                hasErrors: false
            )
        }

        func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
            let plan = emptyPlan(confirmation.operation?.rawValue ?? "setup")
            return HarnessApplyOutcome(
                plan: plan,
                applied: .init(operation: plan.operation, dryRun: false),
                inspection: emptyReport()
            )
        }

        func inspect(harnesses: [DeckHarness]) async throws -> HarnessEnvironmentReport { emptyReport() }
        func planSetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan { emptyPlan("setup") }
        func applySetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
            let plan = emptyPlan("setup")
            return HarnessApplyOutcome(
                plan: plan,
                applied: .init(operation: "setup", dryRun: false),
                inspection: emptyReport()
            )
        }
        func planUninstall(harnesses: [DeckHarness]) async throws -> HarnessOperationPlan { emptyPlan("uninstall") }
        func applyUninstall(harnesses: [DeckHarness]) async throws -> HarnessApplyOutcome {
            let plan = emptyPlan("uninstall")
            return HarnessApplyOutcome(
                plan: plan,
                applied: .init(operation: "uninstall", dryRun: false),
                inspection: emptyReport()
            )
        }
    }

    @MainActor
    private final class RecordingHotkeyBackend: HotkeyPlatformBackend {
        var onHotKeyPressed: ((HotkeyRegistrationToken) -> Void)?
        private(set) var registerCalls = 0
        private(set) var unregisterAllCalls = 0

        func registerHotKey(token: HotkeyRegistrationToken, keyCode: UInt16, carbonModifiers: UInt32) -> OSStatus {
            registerCalls += 1
            return noErr
        }

        func unregisterHotKey(token: HotkeyRegistrationToken) {}

        func unregisterAll() {
            unregisterAllCalls += 1
        }

        func enabledSymbolicHotKeys() -> [SystemSymbolicHotKey] { [] }
        func suspendSystemSymbolicHotKeys() {}
        func resumeSystemSymbolicHotKeys() {}
        func installKeyDownMonitor(_ handler: @escaping @MainActor (HotkeyRecordedKeyEvent) -> Bool) {}
        func removeKeyDownMonitor() {}
    }

    private struct SettingsHarness {
        let store: DeckStore
        let navigation: SettingsNavigationState
        let permissions: DeckPermissionsMonitor
        let hotkeyCenter: HotkeyCenter
        let loginManager: LaunchAtLoginManager
        let harnessOnboarding: HarnessOnboardingController
        let updater: AppUpdater
        let host: OffscreenViewHost<SettingsWindowView>

        @MainActor
        static func make(
            persistence: any PreferenceStoring,
            defaults: UserDefaults,
            hotkeyBackend: any HotkeyPlatformBackend = NoopHotkeyPlatformBackend()
        ) -> SettingsHarness {
            let store = DeckStore(
                monitor: NoopAgentMonitorStream(),
                t3Host: .noop(availability: .unavailable),
                persistence: persistence,
                defaultProject: nil,
                hostRouter: NoopHostRouter(),
                readStateStore: InMemorySessionReadStateStore(),
                made90PresenceProbe: .constant(false)
            )
            let navigation = SettingsNavigationState()
            let permissions = DeckPermissionsMonitor(
                initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                signingStatus: .adHoc,
                probes: DeckPermissionProbes(
                    checkAccessibility: { true },
                    hasBundleIdentifier: { true },
                    checkNotifications: { $0(.granted) }
                )
            )
            let hotkeyCenter = HotkeyCenter(store: store, backend: hotkeyBackend)
            let loginManager = LaunchAtLoginManager(statusProvider: { .notRegistered }, mutationEnabled: false)
            let harnessOnboarding = HarnessOnboardingController(service: StubSetupService())
            let updater = AppUpdater.disabled(defaults: defaults)
            let host = OffscreenViewHost(
                rootView: SettingsWindowView(
                    store: store,
                    permissions: permissions,
                    hotkeyCenter: hotkeyCenter,
                    navigation: navigation,
                    loginManager: loginManager,
                    harnessOnboarding: harnessOnboarding,
                    updater: updater,
                    visibility: DeckWindowVisibility(isVisible: true),
                    screenInventory: ScreenInventoryMonitor()
                ),
                size: NSSize(width: 960, height: 720)
            )
            return SettingsHarness(
                store: store,
                navigation: navigation,
                permissions: permissions,
                hotkeyCenter: hotkeyCenter,
                loginManager: loginManager,
                harnessOnboarding: harnessOnboarding,
                updater: updater,
                host: host
            )
        }
    }

    private func makeIsolatedTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeIsolatedDefaults() throws -> UserDefaults {
        let suiteName = "com.agentdeck.tests.settings-restart.\(UUID().uuidString.lowercased())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            let plistURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suiteName).plist")
            try? FileManager.default.removeItem(at: plistURL)
        }
        return defaults
    }

    private func readOnDiskBoolPreference(key: String, at url: URL) throws -> Bool? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return json[key] as? Bool
    }

    private func verifyPersistedPreferenceMatches(
        expected: Bool,
        key: String,
        preferencesURL: URL
    ) throws -> Bool {
        guard let rawValue = try readOnDiskBoolPreference(key: key, at: preferencesURL),
              rawValue == expected else {
            return false
        }
        let reloaded = PreferenceStore(url: preferencesURL, writeMode: .synchronous)
            .load(defaultProject: nil)
            .value
        return reloaded.menuBarLightHideInFullScreen == expected
    }

    // MARK: - Slice 1 & 2: Search-to-control navigation, modify, restart reload, and independent disk check

    func testSettingsSearchNavigatesToControlModifiesAndPersistsAcrossRestart() throws {
        let profileDir = try makeIsolatedTempDirectory(prefix: "agentdeck-settings-restart")
        let prefsURL = profileDir.appendingPathComponent("preferences.json")
        let defaults = try makeIsolatedDefaults()

        // Verify test profile never targets personal user Application Support preferences.
        XCTAssertNotEqual(prefsURL.standardizedFileURL, PreferenceStore.standard().url.standardizedFileURL)

        // Session 1: Open Settings on default `.general` pane, search "fullscreen", click matching result, toggle switch.
        do {
            let persistence = PreferenceStore(url: prefsURL, writeMode: .synchronous)
            let harness = SettingsHarness.make(persistence: persistence, defaults: defaults)
            defer { harness.host.teardown() }

            // Offscreen host never activates foreground window or switches activation policy.
            XCTAssertNotEqual(NSApplication.shared.activationPolicy(), .regular)
            XCTAssertLessThan(harness.host.window.frame.origin.x, -10_000)

            XCTAssertEqual(harness.navigation.selectedPane, .general)

            // Locate real search field by stable accessibility ID.
            let searchElement = try XCTUnwrap(
                harness.host.findAccessibilityElement(identifier: DeckAccessibilityID.settingsSearchField),
                "Settings search input must expose stable identifier \(DeckAccessibilityID.settingsSearchField)"
            )
            let searchField = try XCTUnwrap(searchElement.object as? NonAutoFocusingSearchTextField)
            searchField.focusExplicitly()
            harness.navigation.searchQuery = "fullscreen"
            harness.host.pumpLayout(duration: 0.1)

            // Locate and press matching search result by stable accessibility ID.
            let resultButton = try XCTUnwrap(
                harness.host.findAccessibilityElement(
                    identifier: DeckAccessibilityID.settingsMenuBarLightFullScreenSearchResult,
                    role: .button
                ),
                "Search result for 'fullscreen' must expose stable button identifier"
            )
            XCTAssertTrue(resultButton.accessibilityPerformPress())
            harness.host.pumpLayout(duration: 0.2)

            XCTAssertEqual(harness.navigation.selectedPane, .macMenuBar)
            XCTAssertEqual(harness.navigation.highlightedEntryID, SettingsSearchID.menuBarLightFullScreen)

            // Locate the real leaf switch control (`AXCheckBox`/`AXSwitch`) by stable accessibility ID
            // — this is the exact 38×26pt `StudioSwitchControl` hit by XCUIAutomation `switches[id].click()`.
            let nativeSwitchBefore = try XCTUnwrap(
                harness.host.findControls(role: .checkBox, subrole: .switch).first {
                    $0.accessibilityIdentifier() == DeckAccessibilityID.settingsMenuBarLightHideInFullScreenToggle
                },
                "Target switch must expose leaf accessibility identifier \(DeckAccessibilityID.settingsMenuBarLightHideInFullScreenToggle)"
            )
            let switchFrame = harness.host.frameInHost(nativeSwitchBefore)
            XCTAssertGreaterThan(switchFrame.width, 20)
            XCTAssertLessThanOrEqual(switchFrame.width, 60, "Switch control frame must be the compact pill hit target")
            let originalUIValue = (nativeSwitchBefore.accessibilityValue() as? NSNumber)?.boolValue
            XCTAssertEqual(originalUIValue, false, "Original hide-in-fullscreen toggle must start OFF")
            XCTAssertEqual(harness.store.preferences.menuBarLightHideInFullScreen, false)

            // Operate real switch via real mouse click and assert immediate UI update.
            harness.host.sendClick(to: nativeSwitchBefore)
            harness.host.pumpLayout(duration: 0.1)

            let nativeSwitchAfter = try XCTUnwrap(
                harness.host.findControls(role: .checkBox, subrole: .switch).first {
                    $0.accessibilityIdentifier() == DeckAccessibilityID.settingsMenuBarLightHideInFullScreenToggle
                }
            )
            let updatedUIValue = (nativeSwitchAfter.accessibilityValue() as? NSNumber)?.boolValue
            XCTAssertEqual(updatedUIValue, true, "Updated hide-in-fullscreen toggle must immediately reflect ON in UI")
            XCTAssertEqual(harness.store.preferences.menuBarLightHideInFullScreen, true)
        }

        // Independent on-disk verification before relaunching UI.
        XCTAssertTrue(
            try verifyPersistedPreferenceMatches(
                expected: true,
                key: "menuBarLightHideInFullScreen",
                preferencesURL: prefsURL
            ),
            "Independent on-disk preferences.json verification must confirm menuBarLightHideInFullScreen == true"
        )

        // Session 2: Simulate full termination & relaunch using the exact same temporary profile directory.
        do {
            let reloadedPersistence = PreferenceStore(url: prefsURL, writeMode: .synchronous)
            let relaunched = SettingsHarness.make(persistence: reloadedPersistence, defaults: defaults)
            defer { relaunched.host.teardown() }

            XCTAssertEqual(relaunched.store.preferences.menuBarLightHideInFullScreen, true)

            relaunched.navigation.searchQuery = "fullscreen"
            relaunched.host.pumpLayout(duration: 0.1)

            let resultButton = try XCTUnwrap(
                relaunched.host.findAccessibilityElement(
                    identifier: DeckAccessibilityID.settingsMenuBarLightFullScreenSearchResult,
                    role: .button
                )
            )
            XCTAssertTrue(resultButton.accessibilityPerformPress())
            relaunched.host.pumpLayout(duration: 0.2)

            let toggleAfterRestart = try XCTUnwrap(
                relaunched.host.findAccessibilityElement(
                    identifier: DeckAccessibilityID.settingsMenuBarLightHideInFullScreenToggle
                )
            )
            let restartedUIValue = (toggleAfterRestart.accessibilityValue() as? NSNumber)?.boolValue
            XCTAssertEqual(
                restartedUIValue,
                true,
                "Relaunched Settings UI on same temporary profile must display persisted ON value"
            )
        }
    }

    // MARK: - Slice 3: Negative guard — in-memory-only mutation MUST fail disk persistence verification

    func testInMemoryOnlyMutationFailsIndependentPersistenceVerification() throws {
        let profileDir = try makeIsolatedTempDirectory(prefix: "agentdeck-settings-inmemory-negative")
        let prefsURL = profileDir.appendingPathComponent("preferences.json")
        let defaults = try makeIsolatedDefaults()

        // Seed initial default preferences on disk (menuBarLightHideInFullScreen = false).
        let diskStore = PreferenceStore(url: prefsURL, writeMode: .synchronous)
        try diskStore.saveSynchronously(DeckPreferences(projects: []))

        // Wire UI against InMemoryPreferenceStore (simulating a broken in-memory-only write that never hits disk).
        let inMemoryStore = InMemoryPreferenceStore(initial: DeckPreferences(projects: []))
        let harness = SettingsHarness.make(persistence: inMemoryStore, defaults: defaults)
        defer { harness.host.teardown() }

        harness.navigation.searchQuery = "fullscreen"
        harness.host.pumpLayout(duration: 0.1)
        let resultButton = try XCTUnwrap(
            harness.host.findAccessibilityElement(
                identifier: DeckAccessibilityID.settingsMenuBarLightFullScreenSearchResult,
                role: .button
            )
        )
        XCTAssertTrue(resultButton.accessibilityPerformPress())
        harness.host.pumpLayout(duration: 0.2)

        let toggle = try XCTUnwrap(
            harness.host.findAccessibilityElement(
                identifier: DeckAccessibilityID.settingsMenuBarLightHideInFullScreenToggle
            )
        )
        XCTAssertTrue(toggle.accessibilityPerformPress())
        harness.host.pumpLayout(duration: 0.1)

        // UI & in-memory store changed to true...
        XCTAssertEqual((toggle.accessibilityValue() as? NSNumber)?.boolValue, true)
        XCTAssertEqual(harness.store.preferences.menuBarLightHideInFullScreen, true)

        // ...but independent on-disk verification MUST FAIL (return false) because disk still has false!
        XCTAssertFalse(
            try verifyPersistedPreferenceMatches(
                expected: true,
                key: "menuBarLightHideInFullScreen",
                preferencesURL: prefsURL
            ),
            "An in-memory-only mutation MUST fail independent on-disk persistence verification"
        )
        XCTAssertEqual(try readOnDiskBoolPreference(key: "menuBarLightHideInFullScreen", at: prefsURL), false)
    }

    // MARK: - Slice 4: Fresh profile isolation + zero hotkey leakage

    func testFreshProfileDoesNotInheritModificationAndIsolatedProfileRegistersZeroHotkeys() throws {
        let profileADir = try makeIsolatedTempDirectory(prefix: "agentdeck-settings-profile-a")
        let profileBDir = try makeIsolatedTempDirectory(prefix: "agentdeck-settings-profile-b")
        let prefsAURL = profileADir.appendingPathComponent("preferences.json")
        let prefsBURL = profileBDir.appendingPathComponent("preferences.json")
        let defaultsA = try makeIsolatedDefaults()
        let defaultsB = try makeIsolatedDefaults()

        // Profile A modifies menuBarLightHideInFullScreen -> true and persists to disk.
        do {
            let storeA = PreferenceStore(url: prefsAURL, writeMode: .synchronous)
            let harnessA = SettingsHarness.make(persistence: storeA, defaults: defaultsA)
            defer { harnessA.host.teardown() }

            XCTAssertTrue(harnessA.store.edit(.menuBarLightHideInFullScreen(true)))
            XCTAssertEqual(try readOnDiskBoolPreference(key: "menuBarLightHideInFullScreen", at: prefsAURL), true)
        }

        // Profile B starts fresh in a distinct temporary profile directory and MUST NOT inherit Profile A's change.
        do {
            let storeB = PreferenceStore(url: prefsBURL, writeMode: .synchronous)
            let hotkeyBackend = RecordingHotkeyBackend()
            let harnessB = SettingsHarness.make(
                persistence: storeB,
                defaults: defaultsB,
                hotkeyBackend: hotkeyBackend
            )
            defer { harnessB.host.teardown() }

            harnessB.navigation.searchQuery = "fullscreen"
            harnessB.host.pumpLayout(duration: 0.1)
            let resultButton = try XCTUnwrap(
                harnessB.host.findAccessibilityElement(
                    identifier: DeckAccessibilityID.settingsMenuBarLightFullScreenSearchResult,
                    role: .button
                )
            )
            XCTAssertTrue(resultButton.accessibilityPerformPress())
            harnessB.host.pumpLayout(duration: 0.2)

            let toggleB = try XCTUnwrap(
                harnessB.host.findAccessibilityElement(
                    identifier: DeckAccessibilityID.settingsMenuBarLightHideInFullScreenToggle
                )
            )
            XCTAssertEqual(
                (toggleB.accessibilityValue() as? NSNumber)?.boolValue,
                false,
                "Fresh profile must start with default OFF and never inherit modifications from another profile"
            )
            XCTAssertEqual(harnessB.store.preferences.menuBarLightHideInFullScreen, false)
            XCTAssertFalse(FileManager.default.fileExists(atPath: prefsBURL.path))
            XCTAssertEqual(hotkeyBackend.registerCalls, 0, "Opening Settings in isolated profile must not register global hotkeys")
        }
    }

    // MARK: - Slice 5: General pane persistable toggles & Settings window accessibility ID contract

    func testSettingsGeneralPaneTogglesAndWindowExposeStableAccessibilityIdentifiers() throws {
        let profileDir = try makeIsolatedTempDirectory(prefix: "agentdeck-settings-ids")
        let prefsURL = profileDir.appendingPathComponent("preferences.json")
        let defaults = try makeIsolatedDefaults()
        let persistence = PreferenceStore(url: prefsURL, writeMode: .synchronous)
        let harness = SettingsHarness.make(persistence: persistence, defaults: defaults)
        defer { harness.host.teardown() }

        XCTAssertNotNil(
            harness.host.findAccessibilityElement(identifier: DeckAccessibilityID.settingsNotificationsToggle),
            "Notifications toggle must expose stable leaf identifier"
        )
        XCTAssertNotNil(
            harness.host.findAccessibilityElement(identifier: DeckAccessibilityID.settingsAutoCheckUpdatesToggle),
            "Auto-check-updates toggle must expose stable leaf identifier"
        )

        // Verify SettingsWindowController assigns the stable window identifier without activating foreground window.
        let controller = SettingsWindowController(
            store: harness.store,
            permissions: harness.permissions,
            hotkeyCenter: harness.hotkeyCenter,
            harnessOnboarding: harness.harnessOnboarding,
            updater: harness.updater,
            screenInventory: ScreenInventoryMonitor(),
            userDefaults: defaults,
            frameAutosaveName: "",
            loginItemMutationEnabled: false
        )
        controller.ensureWindow()
        let settingsWindow = try XCTUnwrap(controller.settingsWindow)
        defer { settingsWindow.close() }
        XCTAssertEqual(settingsWindow.accessibilityIdentifier(), DeckAccessibilityID.settingsWindow)
        XCTAssertFalse(settingsWindow.isVisible, "Preparing settings window offscreen must not show or activate it")
    }

    func testHighlightedSettingsSearchToggleReceivesWindowHitTestedClick() throws {
        let profileDir = try makeIsolatedTempDirectory(prefix: "agentdeck-settings-highlight-hit")
        let prefsURL = profileDir.appendingPathComponent("preferences.json")
        let defaults = try makeIsolatedDefaults()
        let persistence = PreferenceStore(url: prefsURL, writeMode: .synchronous)
        let harness = SettingsHarness.make(persistence: persistence, defaults: defaults)
        defer { harness.host.teardown() }

        harness.navigation.searchQuery = "fullscreen"
        harness.host.pumpLayout(duration: 0.1)

        let resultButton = try XCTUnwrap(
            harness.host.findAccessibilityElement(
                identifier: DeckAccessibilityID.settingsMenuBarLightFullScreenSearchResult,
                role: .button
            )
        )
        XCTAssertTrue(resultButton.accessibilityPerformPress())
        harness.host.pumpLayout(duration: 0.2)

        XCTAssertEqual(
            harness.navigation.highlightedEntryID,
            SettingsSearchID.menuBarLightFullScreen,
            "Search highlight must still be active when testing immediate click on highlighted toggle"
        )

        let nativeSwitch = try XCTUnwrap(
            harness.host.findControls(role: .checkBox, subrole: .switch).first {
                $0.accessibilityIdentifier() == DeckAccessibilityID.settingsMenuBarLightHideInFullScreenToggle
            }
        )
        let centerInControl = NSPoint(x: nativeSwitch.bounds.midX, y: nativeSwitch.bounds.midY)
        let locationInWindow = nativeSwitch.convert(centerInControl, to: nil)
        let hitView = harness.host.window.contentView?.hitTest(locationInWindow)
        XCTAssertTrue(
            hitView === nativeSwitch,
            "Window hitTest at highlighted switch center must resolve to StudioSwitchControl (not a search highlight overlay); got \(String(describing: hitView))"
        )

        guard let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: locationInWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: harness.host.window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ),
        let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: locationInWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.01,
            windowNumber: harness.host.window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ) else {
            XCTFail("Failed to construct synthetic window mouse events")
            return
        }

        hitView?.mouseDown(with: down)
        hitView?.mouseUp(with: up)
        harness.host.pumpLayout(duration: 0.1)

        XCTAssertEqual(
            harness.store.preferences.menuBarLightHideInFullScreen,
            true,
            "Immediate window hit-tested click on highlighted hide-in-fullscreen switch must toggle preference ON"
        )
    }
}
