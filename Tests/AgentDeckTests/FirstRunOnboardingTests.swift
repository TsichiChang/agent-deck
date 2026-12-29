import AgentDeckDomain
import AgentDeckRuntime
import Foundation
import XCTest

@MainActor
final class FirstRunOnboardingTests: XCTestCase {
    private func coordinator(_ preferences: InMemoryPreferenceStore) -> OnboardingCoordinator {
        let store = DeckStore(persistence: preferences, defaultProject: nil)
        return OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController())
    }

    func testOnlyNewUsersAutomaticallySeeWelcomeAndMenuReopeningDoesNotResetHistory() throws {
        let preferences = InMemoryPreferenceStore()
        let first = coordinator(preferences)
        XCTAssertEqual(first.welcomeStep, .harnesses)
        first.skipWelcome()
        XCTAssertNil(first.welcomeStep)
        let next = coordinator(preferences)
        XCTAssertNil(next.welcomeStep)
        next.reopenWelcome()
        XCTAssertEqual(next.welcomeStep, .harnesses)
        XCTAssertNil(coordinator(preferences).welcomeStep)
        next.finishWelcome()
        let data = try JSONEncoder().encode(XCTUnwrap(preferences.currentPreferences))
        let saved = try JSONDecoder().decode(DeckPreferences.self, from: data)
        XCTAssertEqual(saved.onboarding.welcome, .completed)
        XCTAssertNil(coordinator(InMemoryPreferenceStore(initial: saved)).welcomeStep)

        let old = try JSONDecoder().decode(DeckPreferences.self, from: Data(#"{"projects":[]}"#.utf8))
        XCTAssertNil(coordinator(InMemoryPreferenceStore(initial: old)).welcomeStep)
    }
}

extension FirstRunOnboardingTests {
    func testMonitorFailureCanRetryAndOnlyInitialPreconfiguredInspectionAdvances() async {
        let stub = StubSetupService(initialHarnesses: [
            HarnessInspection(harness: .claude, status: .installed),
            HarnessInspection(harness: .pi)
        ])
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController(service: stub))
        XCTAssertEqual(flow.monitorPhase, .syncing)
        await flow.prepare { throw AgentMonitorRuntimeError(message: "同步失败") }
        XCTAssertEqual(flow.monitorPhase, .failed("同步失败"))
        XCTAssertFalse(flow.projection.hasInspectionReport)
        await flow.prepare { .bundledDefault }
        XCTAssertEqual(flow.monitorPhase, .ready)
        XCTAssertEqual(flow.projection, store.onboardingProjection)
        XCTAssertEqual(flow.welcomeStep, .lighting)
        flow.showStep(.harnesses)
        await flow.harnesses.refresh()
        XCTAssertEqual(flow.welcomeStep, .harnesses)
        flow.showStep(.installation)
        flow.skipWelcome()
        XCTAssertNil(flow.welcomeStep)
    }
}

extension FirstRunOnboardingTests {
    func testOnlyConfirmedSelectionIsWrittenAndDSHReminderSurvivesRestartUntilHeartbeat() async throws {
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop"))
        let stub = StubSetupService(initialHarnesses: [
            HarnessInspection(harness: .claude, hasConfigDir: true, defaultSelected: true),
            HarnessInspection(harness: dsh, usesCLI: false, hasConfigDir: true, defaultSelected: true),
            HarnessInspection(harness: .codex, status: .installed)
        ])
        let preferences = InMemoryPreferenceStore()
        let first = OnboardingCoordinator(
            store: DeckStore(persistence: preferences, defaultProject: nil),
            harnesses: HarnessOnboardingController(service: stub)
        )
        await first.prepare { .bundledDefault }
        XCTAssertEqual(first.selectedHarnesses, [.claude, dsh])
        first.setSelected(.claude, false)
        first.setSelected(dsh, false)
        await first.previewSetup()
        XCTAssertNil(first.setupPreview, "An empty RPC target list would mean all Harnesses")
        first.setSelected(dsh, true)
        await first.previewSetup()
        let plan = try XCTUnwrap(first.setupPreview)
        XCTAssertEqual(plan.changingFiles.map(\.harness), [dsh])
        XCTAssertEqual(plan.backupDirectory, stub.backupDir)
        first.setSelected(.claude, true)
        XCTAssertNil(first.setupPreview)
        let stale = await first.confirmSetup(plan)
        XCTAssertFalse(stale)
        XCTAssertTrue(stub.applySetupCalls.isEmpty)
        first.setSelected(.claude, false)
        await first.previewSetup()
        let applied = await first.confirmSetup(try XCTUnwrap(first.setupPreview))
        XCTAssertTrue(applied)
        XCTAssertEqual(first.projection.pendingRestartHarnesses.map(\.harness), [dsh])
        XCTAssertEqual(first.harnesses.lastBackupDirectory, stub.backupDir)
        first.skipWelcome()

        let store = DeckStore(persistence: preferences, defaultProject: nil)
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController(service: stub))
        await flow.prepare { .bundledDefault }
        XCTAssertEqual(flow.projection.pendingRestartHarnesses.map(\.harness), [dsh])
        XCTAssertEqual(flow.projection.unconfiguredHarnesses.map(\.harness), [.claude])
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:06:00.000Z", sessions: [
            TestSupport.aggregate(id: "dsh-desktop:live", harness: dsh, state: .working, cwd: "/tmp/alpha", title: "DSH", updatedAt: Date().addingTimeInterval(2).ISO8601Format())
        ]))
        XCTAssertTrue(flow.projection.pendingRestartHarnesses.isEmpty)
        XCTAssertTrue(flow.projection.status(for: dsh)?.hasLiveHeartbeat == true)
        XCTAssertTrue(coordinator(preferences).projection.pendingRestartHarnesses.isEmpty)
    }
}

extension FirstRunOnboardingTests {
    func testSkippedWelcomeShowsLocalGapsAlongsideLiveT3AndDismissalPersists() async {
        let preferences = InMemoryPreferenceStore()
        let resolver = StaticHostResolver(hostBySessionID: [
            "claude:t3": .t3(T3ThreadIdentity(threadId: "t3", workspaceRoot: "/tmp/alpha"))
        ])
        let store = DeckStore(t3Host: .noop(), persistence: preferences, defaultProject: nil, hostResolver: resolver)
        let stub = StubSetupService(initialHarnesses: [HarnessInspection(harness: .claude, hasConfigDir: true)])
        let flow = OnboardingCoordinator(
            store: store, harnesses: HarnessOnboardingController(service: stub),
            bundleURL: URL(fileURLWithPath: "/Volumes/Deck/AgentDeck.app")
        )
        flow.skipWelcome()
        XCTAssertEqual(flow.quickStart, .hidden)
        await flow.prepare { .bundledDefault }
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:05:00.000Z", sessions: [
            TestSupport.aggregate(id: "claude:t3", harness: .claude, state: .working, cwd: "/tmp/alpha", title: "T3")
        ]))
        XCTAssertTrue(flow.projection.hasActiveT3Sessions)
        XCTAssertTrue(flow.t3Availability.isAvailable)
        XCTAssertTrue(flow.isT3Enabled)
        XCTAssertEqual(flow.quickStart, .pending)
        XCTAssertEqual(flow.remaining, [.connect(.claude), .lighting, .moveToApplications])
        XCTAssertEqual(flow.completedCount, 0)
        store.edit(.menuBarLightEnabled(true))
        XCTAssertEqual(flow.remaining, [.connect(.claude), .moveToApplications])
        XCTAssertEqual(flow.completedCount, 1)
        flow.dismissQuickStart()
        XCTAssertEqual(flow.quickStart, .hidden)
        let next = coordinator(preferences)
        XCTAssertTrue(next.quickStartDismissed)
        next.reopenWelcome()
        XCTAssertEqual(next.welcomeStep, .harnesses)
    }
}

extension FirstRunOnboardingTests {
    func testInstallationCheckAndQuickStartCompletionOnlyAfterOutstandingWork() async {
        let paths: [(String, OnboardingCoordinator.Installation)] = [
            ("/Applications/Tools/AgentDeck.app", .installed),
            ("/Users/test/Applications/AgentDeck.app", .installed),
            ("/Users/test/.build/debug/AgentDeck", .development),
            ("/Users/test/DerivedData/App/Build/Products/Debug/AgentDeck.app", .development),
            ("/Applications-old/AgentDeck.app", .relocate),
            ("/Users/test/Downloads/AgentDeck.app", .relocate),
            ("/private/var/folders/AppTranslocation/r/AgentDeck.app", .relocate)
        ]
        for (path, expected) in paths {
            let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
            let flow = OnboardingCoordinator(
                store: store, harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
                bundleURL: URL(fileURLWithPath: path), homeURL: URL(fileURLWithPath: "/Users/test"),
                completionDuration: .milliseconds(30)
            )
            XCTAssertEqual(flow.installation, expected, path)
            await flow.prepare { .bundledDefault }
            XCTAssertEqual(flow.welcomeStep, .harnesses)
            flow.showStep(.lighting)
            flow.finishWelcome()
            XCTAssertEqual(flow.quickStart, .pending)
            store.edit(.menuBarLightEnabled(true))
            if expected == .relocate {
                XCTAssertEqual(flow.remaining, [.moveToApplications])
                continue
            }
            XCTAssertEqual(flow.quickStart, .completed)
            XCTAssertEqual(flow.completedCount, flow.totalCount)
            await TestSupport.waitUntil { flow.quickStart == .hidden }
            XCTAssertEqual(flow.quickStart, .hidden)
            XCTAssertFalse(flow.quickStartDismissed)
            store.edit(.menuBarLightEnabled(false))
            XCTAssertEqual(flow.quickStart, .pending)
        }
    }
}

extension FirstRunOnboardingTests {
    func testOnlyFirstActualMenuBarCloseConsumesTheHint() throws {
        let preferences = InMemoryPreferenceStore()
        let store = DeckStore(persistence: preferences, defaultProject: nil)
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController())
        store.edit(.menuBarIconEnabled(false))
        XCTAssertFalse(flow.consumeFirstCloseHint())
        store.edit(.menuBarIconEnabled(true))
        XCTAssertTrue(flow.consumeFirstCloseHint())
        XCTAssertFalse(flow.consumeFirstCloseHint())
        let data = try JSONEncoder().encode(XCTUnwrap(preferences.currentPreferences))
        let decoded = try JSONDecoder().decode(DeckPreferences.self, from: data)
        XCTAssertFalse(coordinator(InMemoryPreferenceStore(initial: decoded)).consumeFirstCloseHint())
    }
}

extension FirstRunOnboardingTests {
    func testLightingPreviewReachesDisplayWithoutChangingPreferencesOrSessionCounts() async {
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
        let flow = OnboardingCoordinator(
            store: store, harnesses: HarnessOnboardingController(), reduceTransparency: { false }
        )
        XCTAssertEqual(flow.lightingOptions, [.mac])
        flow.setLighting(.made90, enabled: true)
        let previous = store.preferences
        XCTAssertFalse(previous.nativeAmbient)
        flow.previewLighting(.mac, duration: .milliseconds(40))
        XCTAssertEqual(store.surfaceSnapshot.menuBarLightPreview, .working)
        XCTAssertEqual(store.surfaceSnapshot.workingCount, 0)
        XCTAssertEqual(store.preferences, previous)
        flow.setLighting(.mac, enabled: true)
        XCTAssertTrue(flow.macLightEnabled)
        await TestSupport.waitUntil { store.surfaceSnapshot.menuBarLightPreview == nil }
        XCTAssertNil(store.surfaceSnapshot.menuBarLightPreview)
        XCTAssertTrue(store.surfaceSnapshot.menuBarLightEnabled)
        XCTAssertFalse(store.surfaceSnapshot.nativeAmbientEnabled)

        let keyboard = DeckStore(
            persistence: InMemoryPreferenceStore(), defaultProject: nil, made90PresenceProbe: .constant(true)
        )
        let both = OnboardingCoordinator(
            store: keyboard, harnesses: HarnessOnboardingController(), reduceTransparency: { true }
        )
        XCTAssertEqual(both.lightingOptions, [.mac, .made90])
        XCTAssertTrue(both.transparencyGuidance?.contains("菜单栏") == true)
        both.previewLighting(.mac)
        XCTAssertNil(keyboard.surfaceSnapshot.menuBarLightPreview)
        var preview: AmbientPreviewRequest?
        keyboard.ambientPreviewRequested = { preview = $0 }
        keyboard.edit(.ambientEnabled(false))
        both.setLighting(.made90, enabled: true)
        both.previewLighting(.made90)
        XCTAssertTrue(both.made90Enabled)
        XCTAssertNotNil(preview)
        XCTAssertFalse(both.remaining.contains(.lighting))
        XCTAssertFalse(keyboard.preferences.menuBarLightEnabled)
    }
}

extension FirstRunOnboardingTests {
    func testLoginApprovalFollowsSharedManagerAndDoesNotBlockChecklist() {
        let manager = LoginManagerStub()
        let flow = coordinator(InMemoryPreferenceStore())
        let previous = flow.remaining
        flow.bindLoginManager(manager)
        XCTAssertTrue(flow.loginManager === manager)
        XCTAssertFalse(manager.isEnabled)
        manager.setEnabled(true)
        XCTAssertTrue(manager.isEnabled)
        XCTAssertTrue(manager.requiresApproval)
        XCTAssertEqual(manager.statusNote, "待批准")
        manager.openLoginItemsSettings()
        XCTAssertTrue(manager.openedSettings)
        manager.approved = true
        manager.refresh()
        XCTAssertFalse(manager.requiresApproval)
        XCTAssertEqual(flow.remaining, previous)
    }

    private final class LoginManagerStub: OnboardingLoginManaging {
        var isEnabled = false
        var requiresApproval = false
        var statusNote: String? { requiresApproval ? "待批准" : nil }
        var approved = false
        var openedSettings = false

        func refresh() { requiresApproval = isEnabled && !approved }
        func setEnabled(_ enabled: Bool) {
            isEnabled = enabled
            refresh()
        }
        func openLoginItemsSettings() { openedSettings = true }
    }
}

extension FirstRunOnboardingTests {
    func testRefreshDiscoveryPicksUpNewHarnessWithoutResettingUserSelection() async {
        let claude = HarnessInspection(harness: .claude, executablePath: "/bin/claude", defaultSelected: true)
        let stub = StubSetupService(initialHarnesses: [claude])
        let store = DeckStore(t3Host: .unavailable(), persistence: InMemoryPreferenceStore(), defaultProject: nil)
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController(service: stub))
        await flow.prepare { .bundledDefault }
        XCTAssertFalse(flow.isT3Enabled)
        store.edit(.t3IntegrationEnabled(true))
        XCTAssertTrue(flow.isT3Enabled)
        XCTAssertFalse(flow.t3Availability.isAvailable)
        flow.setSelected(.claude, false)
        stub.setHarnesses([claude, HarnessInspection(harness: .pi, executablePath: "/bin/pi", defaultSelected: true)])
        await flow.refreshDiscovery()
        XCTAssertEqual(flow.selectedHarnesses, [.pi])
        XCTAssertEqual(flow.projection.detectedCount, 2)
        XCTAssertEqual(flow.welcomeStep, .harnesses)
    }
}

extension FirstRunOnboardingTests {
    func testWelcomeWaitsForConcurrentSettingsInspectionBeforeReportingReady() async {
        let stub = StubSetupService(initialHarnesses: [HarnessInspection(harness: .claude, status: .installed)])
        let gate = AsyncStream<Void>.makeStream()
        let service = DelayedInspection(stub: stub, gate: gate.stream)
        let controller = HarnessOnboardingController(service: service)
        let flow = OnboardingCoordinator(
            store: DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil), harnesses: controller
        )
        let settings = Task { await controller.refresh() }
        await TestSupport.waitUntil { controller.isBusy }
        let startup = Task { await flow.prepare { .bundledDefault } }
        await TestSupport.waitUntil { flow.monitorPhase != .syncing }
        XCTAssertEqual(flow.monitorPhase, .inspecting)
        gate.continuation.finish()
        await settings.value
        await startup.value
        XCTAssertEqual(flow.monitorPhase, .ready)
        XCTAssertEqual(flow.welcomeStep, .lighting)
    }

    private struct DelayedInspection: AgentMonitorSetupServing {
        let stub: StubSetupService
        let gate: AsyncStream<Void>
        func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
            try await stub.apply(confirmation)
        }
        func inspect(harnesses: [DeckHarness]) async throws -> HarnessEnvironmentReport {
            for await _ in gate {}
            return try await stub.inspect(harnesses: harnesses)
        }
        func planSetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan {
            try await stub.planSetup(harnesses: harnesses, sync: sync)
        }
        func applySetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
            try await stub.applySetup(harnesses: harnesses, sync: sync)
        }
        func planUninstall(harnesses: [DeckHarness]) async throws -> HarnessOperationPlan {
            try await stub.planUninstall(harnesses: harnesses)
        }
        func applyUninstall(harnesses: [DeckHarness]) async throws -> HarnessApplyOutcome {
            try await stub.applyUninstall(harnesses: harnesses)
        }
    }
}

extension FirstRunOnboardingTests {
    func testUnknownOperationCannotBeConfirmed() {
        let plan = HarnessOperationPlan(
            operation: "unexpected", homeDir: "/tmp", repoDir: "/tmp", backupDir: "/tmp/backup",
            files: [], hasChanges: true, needsBackup: false, hasConflicts: false, hasErrors: false
        )
        XCTAssertFalse(HarnessPreviewConfirmation(plan: plan, targetHarnesses: [.claude]).canConfirm)
    }
}

extension FirstRunOnboardingTests {
    func testExternalSetupAdvancesFirstStepAfterReturningUnlessPreviewIsOpen() async throws {
        let stub = StubSetupService(initialHarnesses: [HarnessInspection(harness: .claude, defaultSelected: true)])
        let flow = OnboardingCoordinator(
            store: DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil),
            harnesses: HarnessOnboardingController(service: stub)
        )
        await flow.prepare { .bundledDefault }
        await flow.previewSetup()
        let preview = try XCTUnwrap(flow.setupPreview)
        stub.setHarnesses([HarnessInspection(harness: .claude, status: .installed)])
        await flow.refreshExternalSetup()
        XCTAssertEqual(flow.setupPreview, preview)
        XCTAssertEqual(flow.welcomeStep, .harnesses)
        flow.dismissSetupPreview()
        await flow.refreshExternalSetup()
        XCTAssertEqual(flow.welcomeStep, .lighting)
        flow.showStep(.harnesses)
        await flow.refreshDiscovery()
        XCTAssertEqual(flow.welcomeStep, .harnesses)
    }
}

extension FirstRunOnboardingTests {
    func testOnlyMissingPreferencesStartWelcomeAndBrokenFilesRetainRepairWarning() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let persistence = PreferenceStore(url: url)
        XCTAssertEqual(persistence.load(defaultProject: nil).value.onboarding.welcome, .new)
        let broken = Data("{broken".utf8)
        try broken.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let result = persistence.load(defaultProject: nil)
        XCTAssertNotNil(result.warning)
        XCTAssertNil(coordinator(InMemoryPreferenceStore(initial: result.value)).welcomeStep)
        XCTAssertEqual(try Data(contentsOf: url), broken)
    }
}

extension FirstRunOnboardingTests {
    func testExistingReadStateWithoutPreferencesSkipsWelcome() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("preferences.json")
        let store = PreferenceStore(url: url)
        XCTAssertEqual(store.load(defaultProject: nil).value.onboarding.welcome, .new)
        try FileSessionReadStateStore(preferencesURL: url).save([:])
        let loaded = store.load(defaultProject: nil)
        XCTAssertNil(loaded.warning)
        XCTAssertEqual(loaded.value.onboarding.welcome, .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testExternalSetupRefreshesChecklistAndManualStepsWithoutAutoAdvancing() async throws {
        let missing = HarnessInspection(harness: .claude, defaultSelected: true)
        let installed = HarnessInspection(harness: .claude, status: .installed)
        let stub = StubSetupService(initialHarnesses: [missing])
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController(service: stub))
        await flow.prepare { .bundledDefault }
        flow.skipWelcome()
        stub.setHarnesses([installed])
        await flow.refreshExternalSetup()
        XCTAssertFalse(flow.remaining.contains(.connect(.claude)))
        XCTAssertNil(flow.welcomeStep)

        stub.setHarnesses([missing])
        store.input(.refresh)
        await TestSupport.waitUntil { flow.remaining.contains(.connect(.claude)) }
        XCTAssertTrue(flow.remaining.contains(.connect(.claude)))
        flow.reopenWelcome()
        await flow.previewSetup()
        let preview = try XCTUnwrap(flow.setupPreview)
        stub.setHarnesses([installed])
        store.input(.refresh)
        await flow.refreshExternalSetup()
        await Task.yield()
        XCTAssertEqual(flow.setupPreview, preview)
        flow.dismissSetupPreview()
        await flow.refreshExternalSetup()
        XCTAssertEqual(flow.welcomeStep, .harnesses)
        XCTAssertTrue(flow.projection.unconfiguredHarnesses.isEmpty)

        await flow.harnesses.previewUninstall(for: [.claude])
        let settingsPreview = try XCTUnwrap(flow.harnesses.activePreviewConfirmation)
        stub.setHarnesses([missing])
        await flow.refreshExternalSetup()
        XCTAssertEqual(flow.harnesses.activePreviewConfirmation, settingsPreview)
        XCTAssertTrue(flow.projection.unconfiguredHarnesses.isEmpty)
        flow.harnesses.dismissPreview()
        await flow.refreshExternalSetup()
        XCTAssertTrue(flow.remaining.contains(.connect(.claude)))
    }

    func testLegacyRestartIDsKeepWelcomeHistoryAndWaitForFreshHeartbeat() throws {
        let data = Data(#"""
        {"projects":[],"onboarding":{"welcome":"skipped","quickStartDismissed":false,
        "firstCloseHintShown":true,"pendingRestarts":["dsh","dsh"]}}
        """#.utf8)
        let saved = try JSONDecoder().decode(DeckPreferences.self, from: data)
        let store = DeckStore(persistence: InMemoryPreferenceStore(initial: saved), defaultProject: nil)
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController())
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh"))
        XCTAssertNil(flow.welcomeStep)
        XCTAssertFalse(flow.consumeFirstCloseHint())
        XCTAssertEqual(flow.harnesses.pendingRestartHarnesses, [dsh])
        XCTAssertNotNil(store.preferences.onboarding.pendingRestarts.first?.writtenAt)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2020-01-01T00:00:00Z", sessions: [
            TestSupport.aggregate(id: "dsh:old", harness: dsh, state: .idle, cwd: "/tmp", title: "Old",
                                  updatedAt: "2020-01-01T00:00:00Z")
        ]))
        XCTAssertTrue(flow.remaining.contains(.restart(dsh)))
    }

    func testRemovingRestoredDSHConfigurationDoesNotEarnRestartCredit() async throws {
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh"))
        let preferences = InMemoryPreferenceStore()
        let service = StubSetupService(initialHarnesses: [HarnessInspection(harness: dsh, hasConfigDir: true)])
        let store = DeckStore(persistence: preferences, defaultProject: nil)
        let controller = HarnessOnboardingController(service: service)
        let setup = OnboardingCoordinator(store: store, harnesses: controller)
        await setup.prepare { .bundledDefault }
        await controller.applySetup(for: [dsh])
        setup.skipWelcome()
        XCTAssertEqual(controller.pendingRestartHarnesses, [dsh])
        service.setHarnesses([HarnessInspection(harness: dsh, hasConfigDir: true)])
        for _ in 0..<2 {
            let flow = OnboardingCoordinator(
                store: DeckStore(persistence: preferences, defaultProject: nil),
                harnesses: HarnessOnboardingController(service: service),
                bundleURL: URL(fileURLWithPath: "/tmp/.build/debug/AgentDeck")
            )
            await flow.prepare { .bundledDefault }
            XCTAssertEqual(flow.remaining, [.connect(dsh), .lighting])
            XCTAssertEqual(flow.completedCount, 0)
            XCTAssertEqual(flow.totalCount, 2)
        }
    }

    func testOnlyPostSetupHeartbeatClearsDSHRestartAcrossDisplayUpdatesAndRelaunch() async throws {
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh"))
        let service = StubSetupService(initialHarnesses: [
            HarnessInspection(harness: dsh, hasConfigDir: true, defaultSelected: true, status: .outdated)
        ])
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil)
        let flow = OnboardingCoordinator(
            store: store, harnesses: HarnessOnboardingController(service: service), reduceTransparency: { false }
        )
        func snapshot(seenAt: String, state: DeckState = .working) -> MonitorSnapshot {
            MonitorSnapshot(capturedAt: seenAt, sessions: [
                TestSupport.aggregate(id: "dsh:existing", harness: dsh, state: state, cwd: "/tmp", title: "DSH", updatedAt: seenAt)
            ])
        }
        let old = snapshot(seenAt: "2020-01-01T00:00:00.000Z")
        store.ingestSnapshot(old)
        await flow.prepare { .bundledDefault }
        await flow.previewSetup()
        let confirmation = try XCTUnwrap(flow.setupPreview)
        let applied = await flow.confirmSetup(confirmation)
        XCTAssertTrue(applied)
        XCTAssertEqual(flow.harnesses.pendingRestartHarnesses, [dsh])
        let saved = try JSONEncoder().encode(store.preferences)
        flow.showStep(.lighting)
        flow.previewLighting(.mac)
        flow.setLighting(.mac, enabled: true)
        XCTAssertEqual(flow.harnesses.pendingRestartHarnesses, [dsh])
        XCTAssertFalse(store.preferences.onboarding.pendingRestarts.isEmpty)

        let reloaded = try JSONDecoder().decode(DeckPreferences.self, from: saved)
        let next = DeckStore(persistence: InMemoryPreferenceStore(initial: reloaded), defaultProject: nil)
        let resumed = OnboardingCoordinator(store: next, harnesses: HarnessOnboardingController(service: service))
        await resumed.prepare { .bundledDefault }
        let fresh = Date().addingTimeInterval(2).ISO8601Format()
        var replay = old
        replay.capturedAt = fresh
        next.ingestSnapshot(replay)
        XCTAssertTrue(resumed.remaining.contains(.restart(dsh)))
        next.ingestSnapshot(snapshot(seenAt: fresh, state: .stale))
        XCTAssertTrue(resumed.remaining.contains(.restart(dsh)))
        next.ingestSnapshot(snapshot(seenAt: fresh))
        XCTAssertFalse(resumed.remaining.contains(.restart(dsh)))
        XCTAssertTrue(next.preferences.onboarding.pendingRestarts.isEmpty)
    }
}
