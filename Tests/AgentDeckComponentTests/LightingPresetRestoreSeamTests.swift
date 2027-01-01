@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import SwiftUI
import XCTest

@MainActor
final class LightingPresetRestoreSeamTests: XCTestCase {
    private final class StubSetupService: AgentMonitorSetupServing, @unchecked Sendable {
        private func report() -> HarnessEnvironmentReport {
            HarnessEnvironmentReport(
                repo: .init(status: "ready", repoDir: "/tmp/stub-monitor", hasNodeModules: true, hasValidators: true),
                nodePath: "/usr/bin/env",
                harnesses: []
            )
        }

        private func plan(_ op: String) -> HarnessOperationPlan {
            HarnessOperationPlan(
                operation: op,
                homeDir: "/tmp/stub-home",
                repoDir: "/tmp/stub-monitor",
                backupDir: "/tmp/stub-backups",
                files: [],
                hasChanges: false,
                needsBackup: false,
                hasConflicts: false,
                hasErrors: false
            )
        }

        func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
            let op = confirmation.operation?.rawValue ?? "setup"
            return HarnessApplyOutcome(plan: plan(op), applied: .init(operation: op, dryRun: false), inspection: report())
        }

        func inspect(harnesses: [DeckHarness]) async throws -> HarnessEnvironmentReport { report() }
        func planSetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan { plan("setup") }
        func applySetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
            HarnessApplyOutcome(plan: plan("setup"), applied: .init(operation: "setup", dryRun: false), inspection: report())
        }
        func planUninstall(harnesses: [DeckHarness]) async throws -> HarnessOperationPlan { plan("uninstall") }
        func applyUninstall(harnesses: [DeckHarness]) async throws -> HarnessApplyOutcome {
            HarnessApplyOutcome(plan: plan("uninstall"), applied: .init(operation: "uninstall", dryRun: false), inspection: report())
        }
    }

    private struct RecordedMockAmbientRender: Equatable {
        let preset: String
        let ambientEnabled: Bool
        let nativeAmbientEnabled: Bool
        let brightness: Double
        let transitionSeconds: Double
        let transitionCurve: TransitionCurve
        let idleStyle: AmbientMotionStyle
        let workingStyle: AmbientMotionStyle
        let errorFlashCount: Int
        let macroColorHex: String?
        let outputMode: String
    }

    @MainActor
    private final class MockRecordingAmbientDevice: DeckAmbientControlling, DisplaySurface {
        let surfaceID = "made90_mock"
        private weak var boundStore: DeckStore?
        private(set) var renderedEvents: [RecordedMockAmbientRender] = []
        private(set) var previewRequests: [(AmbientPreviewRequest, AmbientLightingConfig)] = []

        func bind(to store: DeckStore, isWindowVisible: @escaping () -> Bool) {
            _ = isWindowVisible
            boundStore = store
            store.registerSurface(self)
        }

        func render(snapshot: DeckSurfaceSnapshot) {
            let config = snapshot.lighting.normalized()
            let preset: String
            switch PopoverLightingTilePresentation.presetTitle(for: config, isMenuBar: false) {
            case "默认": preset = "standard"
            case "静谧专注": preset = "focus"
            case "极简纯色": preset = "minimal"
            default: preset = "custom"
            }
            let outputMode: String
            if !snapshot.nativeAmbientEnabled && !config.keyMatrixEnabled {
                outputMode = "disabled"
            } else if !snapshot.ambientEnabled {
                outputMode = "off"
            } else if snapshot.macroColorHex == nil {
                outputMode = "release_native"
            } else {
                outputMode = "frame"
            }
            let event = RecordedMockAmbientRender(
                preset: preset,
                ambientEnabled: snapshot.ambientEnabled,
                nativeAmbientEnabled: snapshot.nativeAmbientEnabled,
                brightness: config.brightness,
                transitionSeconds: config.transitionSeconds,
                transitionCurve: config.transitionCurve,
                idleStyle: config.rule(for: .idle).style,
                workingStyle: config.rule(for: .working).style,
                errorFlashCount: config.rule(for: .error).flashCount,
                macroColorHex: snapshot.macroColorHex,
                outputMode: outputMode
            )
            if renderedEvents.last != event {
                renderedEvents.append(event)
            }
        }

        func syncNow() {}

        func triggerPreview(_ request: AmbientPreviewRequest, config: AmbientLightingConfig) {
            previewRequests.append((request, config.normalized()))
        }

        func stopSynchronously() {
            boundStore?.unregisterSurface(id: surfaceID)
            boundStore = nil
        }
    }

    private func writeInitialFocusPreferences(to url: URL) throws {
        let json = """
        {
          "ambientEnabled": true,
          "lighting": {
            "brightness": 0.8,
            "rules": {
              "idle": {
                "color": "F5F8FF",
                "enabled": true,
                "flashCount": 2,
                "flashGapSeconds": 0.25,
                "flashOnSeconds": 0.4,
                "maxBrightness": 0.7,
                "minBrightness": 0.15,
                "periodSeconds": 4.4,
                "style": "releaseNative"
              }
            },
            "transitionCurve": "smootherstep",
            "transitionSeconds": 1.15,
            "urgentTransitionSeconds": 0.18
          },
          "nativeAmbient": true,
          "onboarding": {
            "firstCloseHintShown": false,
            "pendingRestarts": [],
            "quickStartDismissed": true,
            "welcome": "skipped"
          }
        }
        """
        try Data(json.utf8).write(to: url, options: .atomic)
    }

    private func makeSettingsHost(
        store: DeckStore,
        defaults: UserDefaults
    ) -> (host: OffscreenViewHost<AnyView>, navigation: SettingsNavigationState) {
        let navigation = SettingsNavigationState()
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .unavailable),
            probes: DeckPermissionProbes(
                checkAccessibility: { true },
                hasBundleIdentifier: { false },
                checkNotifications: { $0(.unavailable) }
            ),
            allowTCCReset: false
        )
        let hotkeyCenter = HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend())
        let loginManager = LaunchAtLoginManager(mutationEnabled: false)
        let harnessOnboarding = HarnessOnboardingController(service: StubSetupService())
        let updater = AppUpdater.disabled(defaults: defaults)
        let visibility = DeckWindowVisibility(isVisible: true)
        let screenInventory = ScreenInventoryMonitor(
            readEnvironment: { ScreenEnvironment(displays: []) }
        )

        let rootView = AnyView(
            SettingsWindowView(
                store: store,
                permissions: permissions,
                hotkeyCenter: hotkeyCenter,
                navigation: navigation,
                loginManager: loginManager,
                harnessOnboarding: harnessOnboarding,
                updater: updater,
                visibility: visibility,
                screenInventory: screenInventory
            )
            .defaultAppStorage(defaults)
        )
        let host = OffscreenViewHost(rootView: rootView, size: NSSize(width: 960, height: 720))
        return (host, navigation)
    }

    func testLightingPresetSwitchPreviewAndRestoreDefaultsSyncMockDeviceAndPersistAcrossReopen() throws {
        let suiteName = "com.agentdeck.tests.lighting-preset-restore.\(UUID().uuidString.lowercased())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-lighting-seam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let prefsURL = tempDir.appendingPathComponent("preferences.json")
        try writeInitialFocusPreferences(to: prefsURL)

        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
            defaultProject: nil,
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let mockDevice = MockRecordingAmbientDevice()
        mockDevice.bind(to: store, isWindowVisible: { true })
        defer { mockDevice.stopSynchronously() }

        // No physical MADE90 connected, yet initial preset is cleanly loaded & pushed to mock device.
        XCTAssertFalse(store.made90Detected)
        XCTAssertTrue(store.preferences.lighting.matchesPreset(.focus))
        XCTAssertEqual(mockDevice.renderedEvents.count, 1)
        XCTAssertEqual(mockDevice.renderedEvents.last?.preset, "focus")
        XCTAssertEqual(mockDevice.renderedEvents.last?.outputMode, "release_native")
        XCTAssertEqual(mockDevice.renderedEvents.last?.brightness, 0.8)

        let (host, _) = makeSettingsHost(store: store, defaults: defaults)
        defer { host.teardown() }

        // 1. Navigate to MADE90 Lighting Studio via real sidebar button
        let made90PaneButton = try XCTUnwrap(
            host.findAccessibilityElement(
                identifier: DeckAccessibilityID.settingsSidebarPane(SettingsPane.made90.rawValue),
                role: .button
            ),
            "Settings sidebar must expose stable accessibility ID for MADE90 pane"
        )
        XCTAssertTrue(made90PaneButton.accessibilityPerformPress())
        host.pumpLayout()

        // Verify initial Focus preset UI selection, preview, and brightness readout
        let focusPreset = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetFocus, role: .button)
        )
        let minimalPreset = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetMinimal, role: .button)
        )
        let standardPreset = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetStandard, role: .button)
        )
        XCTAssertEqual(focusPreset.accessibilityValue() as? String, "已选中")
        XCTAssertEqual(minimalPreset.accessibilityValue() as? String, "未选中")
        XCTAssertEqual(standardPreset.accessibilityValue() as? String, "未选中")

        let initialPreviewStatus = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PreviewStatus, role: .staticText)
        )
        XCTAssertEqual(initialPreviewStatus.accessibilityLabel(), "本地预览 · 原厂灯效")

        let initialPreviewBar = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PreviewBar, role: .staticText)
        )
        XCTAssertEqual(initialPreviewBar.accessibilityLabel(), "MADE90 顶部光幕预览")
        XCTAssertEqual(initialPreviewBar.accessibilityValue() as? String, "空闲 · 原厂灯效 · 80%")

        let initialBrightness = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90BrightnessReadout, role: .staticText)
        )
        XCTAssertEqual(initialBrightness.accessibilityLabel(), "80%")

        // 2. Switch from Focus -> Minimal preset via real preset card click
        XCTAssertTrue(minimalPreset.accessibilityPerformPress())
        host.pumpLayout()

        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetMinimal, role: .button)?.accessibilityValue() as? String,
            "已选中"
        )
        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetFocus, role: .button)?.accessibilityValue() as? String,
            "未选中"
        )
        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetStandard, role: .button)?.accessibilityValue() as? String,
            "未选中"
        )
        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PreviewStatus)?.accessibilityLabel(),
            "本地预览 · 空闲"
        )
        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PreviewBar)?.accessibilityValue() as? String,
            "空闲 · 常亮 · #F5F8FF · 100%"
        )
        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90BrightnessReadout)?.accessibilityLabel(),
            "100%"
        )

        // Verify live preview playback works without physical MADE90
        let demoButton = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PreviewDemoButton, role: .button)
        )
        XCTAssertTrue(demoButton.accessibilityPerformPress())
        host.pumpLayout()

        let demoStatus = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PreviewStatus)?.accessibilityLabel()
        )
        XCTAssertTrue(demoStatus.hasPrefix("预览 · "), "Expected active live preview badge, got \(demoStatus)")
        let demoBarValue = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PreviewBar)?.accessibilityValue() as? String
        )
        XCTAssertTrue(demoBarValue.hasPrefix("预览 · "), "Expected preview bar accessibility value to reflect active demo, got \(demoBarValue)")

        // Verify saved preferences.json reflects Minimal preset
        let savedMinimal = try JSONDecoder().decode(DeckPreferences.self, from: Data(contentsOf: prefsURL))
        XCTAssertTrue(savedMinimal.lighting.matchesPreset(.minimal))
        XCTAssertEqual(savedMinimal.lighting.brightness, 1.0)
        XCTAssertEqual(savedMinimal.lighting.transitionSeconds, 0.45)
        XCTAssertEqual(savedMinimal.lighting.transitionCurve, .smoothstep)
        XCTAssertEqual(savedMinimal.lighting.rule(for: .idle).style, .steady)
        XCTAssertEqual(savedMinimal.lighting.rule(for: .working).style, .steady)
        XCTAssertEqual(savedMinimal.lighting.rule(for: .error).flashCount, 3)

        // Verify mock device received Minimal preset render request
        XCTAssertEqual(mockDevice.renderedEvents.last?.preset, "minimal")
        XCTAssertEqual(mockDevice.renderedEvents.last?.outputMode, "frame")
        XCTAssertEqual(mockDevice.renderedEvents.last?.idleStyle, .steady)
        XCTAssertEqual(mockDevice.renderedEvents.last?.workingStyle, .steady)
        XCTAssertEqual(mockDevice.renderedEvents.last?.errorFlashCount, 3)
        XCTAssertEqual(mockDevice.renderedEvents.last?.macroColorHex, "F5F8FF")

        // 3. Click Restore Defaults via real reset button
        let resetButton = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90ResetButton, role: .button)
        )
        XCTAssertTrue(resetButton.accessibilityPerformPress())
        host.pumpLayout()

        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetStandard, role: .button)?.accessibilityValue() as? String,
            "已选中"
        )
        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetMinimal, role: .button)?.accessibilityValue() as? String,
            "未选中"
        )
        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetFocus, role: .button)?.accessibilityValue() as? String,
            "未选中"
        )
        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PreviewStatus)?.accessibilityLabel(),
            "本地预览 · 空闲"
        )
        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PreviewBar)?.accessibilityValue() as? String,
            "空闲 · 呼吸 · #F5F8FF · 100%"
        )
        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90BrightnessReadout)?.accessibilityLabel(),
            "100%"
        )

        // Verify saved preferences.json reflects default (.standard) lighting
        let savedDefault = try JSONDecoder().decode(DeckPreferences.self, from: Data(contentsOf: prefsURL))
        XCTAssertTrue(savedDefault.lighting.matchesPreset(.standard))
        XCTAssertEqual(savedDefault.lighting.brightness, 1.0)
        XCTAssertEqual(savedDefault.lighting.transitionSeconds, 0.85)
        XCTAssertEqual(savedDefault.lighting.transitionCurve, .smootherstep)
        XCTAssertEqual(savedDefault.lighting.rule(for: .idle).style, .breath)
        XCTAssertEqual(savedDefault.lighting.rule(for: .working).style, .pingPong)
        XCTAssertEqual(savedDefault.lighting.rule(for: .error).flashCount, 5)

        // Verify mock device received default (.standard) lighting render request
        XCTAssertEqual(mockDevice.renderedEvents.last?.preset, "standard")
        XCTAssertEqual(mockDevice.renderedEvents.last?.outputMode, "frame")
        XCTAssertEqual(mockDevice.renderedEvents.last?.idleStyle, .breath)
        XCTAssertEqual(mockDevice.renderedEvents.last?.workingStyle, .pingPong)
        XCTAssertEqual(mockDevice.renderedEvents.last?.errorFlashCount, 5)
        XCTAssertEqual(mockDevice.renderedEvents.last?.macroColorHex, "F5F8FF")

        // 4. Close & reopen Settings from the SAME isolated preferences.json -> default persists!
        host.teardown()

        let reopenedStore = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
            defaultProject: nil,
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let (reopenedHost, _) = makeSettingsHost(store: reopenedStore, defaults: defaults)
        defer { reopenedHost.teardown() }

        let reopenedMade90PaneButton = try XCTUnwrap(
            reopenedHost.findAccessibilityElement(
                identifier: DeckAccessibilityID.settingsSidebarPane(SettingsPane.made90.rawValue),
                role: .button
            )
        )
        XCTAssertTrue(reopenedMade90PaneButton.accessibilityPerformPress())
        reopenedHost.pumpLayout()

        XCTAssertEqual(
            reopenedHost.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetStandard, role: .button)?.accessibilityValue() as? String,
            "已选中"
        )
        XCTAssertEqual(
            reopenedHost.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetFocus, role: .button)?.accessibilityValue() as? String,
            "未选中"
        )
        XCTAssertEqual(
            reopenedHost.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PresetMinimal, role: .button)?.accessibilityValue() as? String,
            "未选中"
        )
        XCTAssertEqual(
            reopenedHost.findAccessibilityElement(identifier: DeckAccessibilityID.lightingMade90PreviewBar)?.accessibilityValue() as? String,
            "空闲 · 呼吸 · #F5F8FF · 100%"
        )
    }

    func testSettingsWindowControllerExposesStableSettingsWindowIdentifier() throws {
        let suiteName = "com.agentdeck.tests.settings-window-id.\(UUID().uuidString.lowercased())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        XCTAssertEqual(DeckAccessibilityID.settingsWindow, "agentdeck.settingsWindow")
    }
}
