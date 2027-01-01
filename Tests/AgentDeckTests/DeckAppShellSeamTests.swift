import AgentDeckDomain
import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import SwiftUI
import XCTest

@MainActor
final class DeckAppShellSeamTests: XCTestCase {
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

        func inspect(harnesses: [DeckHarness]) async throws -> HarnessEnvironmentReport {
            emptyReport()
        }

        func planSetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan {
            emptyPlan("setup")
        }

        func applySetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
            let plan = emptyPlan("setup")
            return HarnessApplyOutcome(
                plan: plan,
                applied: .init(operation: "setup", dryRun: false),
                inspection: emptyReport()
            )
        }

        func planUninstall(harnesses: [DeckHarness]) async throws -> HarnessOperationPlan {
            emptyPlan("uninstall")
        }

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
    private final class RecordingAmbientController: DeckAmbientControlling {
        private(set) var didBind = false
        private(set) var syncCount = 0
        private(set) var previewRequests: [AmbientPreviewRequest] = []
        private(set) var didStop = false

        func bind(to store: DeckStore, isWindowVisible: @escaping () -> Bool) {
            didBind = true
            _ = (store, isWindowVisible)
        }

        func syncNow() {
            syncCount += 1
        }

        func triggerPreview(_ request: AmbientPreviewRequest, config: AmbientLightingConfig) {
            previewRequests.append(request)
            _ = config
        }

        func stopSynchronously() {
            didStop = true
        }
    }

    func testDeckAppRuntimeDependenciesWiresSharedAppDelegateWithoutTouchingPersonalEnvironment() throws {
        let suiteName = "com.agentdeck.tests.appshell.\(UUID().uuidString.lowercased())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-appshell-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let ambient = RecordingAmbientController()
        var cleanedUp = false

        let dependencies = DeckAppRuntimeDependencies(
            isIsolatedProfile: true,
            autoUpdateEnabled: false,
            loginItemMutationEnabled: false,
            settingsWindowFrameAutosaveName: "",
            userDefaults: defaults,
            homeDirectory: tempHome.path,
            defaultProjectPath: nil,
            monitorService: NoopAgentMonitorStream(),
            setT3AcpScanEnabled: { _ in },
            setupService: StubSetupService(),
            prepareOnboardingCatalog: { .bundledDefault },
            t3Host: .noop(),
            hostResolver: PassthroughHostResolver(),
            hostRouter: NoopHostRouter(),
            actionPerformers: nil,
            preferenceStore: InMemoryPreferenceStore(),
            harnessCatalog: .bundledDefault,
            harnessCatalogProvider: nil,
            made90PresenceProbe: .constant(false),
            hotkeyBackend: NoopHotkeyPlatformBackend(),
            systemPermissionsEnabled: false,
            makeUpdater: { _ in AppUpdater.disabled(defaults: defaults) },
            ambientController: ambient,
            cleanup: { cleanedUp = true }
        )

        let delegate = DeckAppDelegate(dependencies: dependencies)
        delegate.teardownForTesting()

        XCTAssertTrue(ambient.didStop)
        XCTAssertTrue(cleanedUp)
    }

    func testOnboardingAndDashboardExposeStableAccessibilityIdentifiersForL4Automation() throws {
        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let onboarding = OnboardingCoordinator(
            store: store,
            harnesses: HarnessOnboardingController(service: StubSetupService()),
            reduceTransparency: { false }
        )
        let host = OffscreenViewHost(
            rootView: DeckView(store: store, onboarding: onboarding),
            size: DeckWindowLayout.defaultContentSize
        )
        defer { host.teardown() }

        let skipByLabel = host.findAccessibilityElement(exactLabel: "跳过", role: .button)
        XCTAssertNotNil(skipByLabel, "Welcome view must expose Skip button")
        let skipByID = host.findAccessibilityElement(identifier: DeckAccessibilityID.onboardingSkipButton)
        XCTAssertNotNil(
            skipByID,
            "Welcome view must expose stable skip button identifier (label button id=\(String(describing: skipByLabel?.accessibilityIdentifier())), all ids=\(host.allAccessibilityElements().compactMap { $0.accessibilityIdentifier() }))"
        )

        onboarding.skipWelcome()
        host.pumpLayout()

        XCTAssertNotNil(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardAppearanceButton),
            "Dashboard toolbar must expose stable appearance toggle identifier"
        )
        XCTAssertNotNil(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardQuickSwitcherButton),
            "Dashboard toolbar must expose stable quick switcher button identifier"
        )
        XCTAssertNotNil(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSettingsButton),
            "Dashboard toolbar must expose stable settings button identifier"
        )
    }

    func testBlankProfileSkipWelcomeTransitionsToDashboardAndUpdatesAppearanceWithoutPersonalLeak() throws {
        let suiteName = "com.agentdeck.tests.firstlaunch.\(UUID().uuidString.lowercased())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-firstlaunch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let prefsURL = tempDir.appendingPathComponent("preferences.json")
        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
            defaultProject: nil,
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let onboarding = OnboardingCoordinator(
            store: store,
            harnesses: HarnessOnboardingController(service: StubSetupService()),
            reduceTransparency: { false }
        )
        let host = OffscreenViewHost(
            rootView: DeckView(store: store, onboarding: onboarding).defaultAppStorage(defaults),
            size: DeckWindowLayout.defaultContentSize
        )
        defer { host.teardown() }

        let skipButton = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.onboardingSkipButton, role: .button)
        )
        XCTAssertTrue(skipButton.accessibilityPerformPress())
        host.pumpLayout()

        XCTAssertNil(onboarding.welcomeStep)
        XCTAssertNil(host.findAccessibilityElement(identifier: DeckAccessibilityID.onboardingSkipButton))

        let appearanceBefore = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardAppearanceButton, role: .button)
        )
        XCTAssertTrue(appearanceBefore.accessibilityLabel()?.contains("跟随系统") == true)
        XCTAssertTrue(appearanceBefore.accessibilityPerformPress())
        host.pumpLayout()

        let appearanceAfter = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardAppearanceButton, role: .button)
        )
        XCTAssertTrue(appearanceAfter.accessibilityLabel()?.contains("深色") == true)

        let savedText = try String(contentsOf: prefsURL, encoding: .utf8)
        XCTAssertTrue(savedText.contains("\"welcome\" : \"skipped\"") || savedText.contains("\"welcome\":\"skipped\""))
    }
}
