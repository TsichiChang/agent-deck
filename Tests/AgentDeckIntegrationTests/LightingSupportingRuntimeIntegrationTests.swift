@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
@testable import AgentDeckUI
import Carbon.HIToolbox
import Combine
import Foundation
import XCTest

private final class CountingHotkeyBackend: HotkeyPlatformBackend {
    var onHotKeyPressed: ((HotkeyRegistrationToken) -> Void)?
    var registerCalls: [(token: HotkeyRegistrationToken, keyCode: UInt16, modifiers: UInt32)] = []
    var unregisterCalls: [HotkeyRegistrationToken] = []
    var unregisterAllCalls: Int = 0
    var failingCombos: [HotkeyKeyCombo: OSStatus] = [:]

    func registerHotKey(token: HotkeyRegistrationToken, keyCode: UInt16, carbonModifiers: UInt32) -> OSStatus {
        registerCalls.append((token, keyCode, carbonModifiers))
        let combo = HotkeyKeyCombo(keyCode: keyCode, carbonModifiers: carbonModifiers)
        return failingCombos[combo] ?? noErr
    }

    func unregisterHotKey(token: HotkeyRegistrationToken) {
        unregisterCalls.append(token)
    }

    func unregisterAll() {
        unregisterAllCalls += 1
    }

    func enabledSymbolicHotKeys() -> [SystemSymbolicHotKey] { [] }
    func suspendSystemSymbolicHotKeys() {}
    func resumeSystemSymbolicHotKeys() {}
    func installKeyDownMonitor(_ handler: @escaping @MainActor (HotkeyRecordedKeyEvent) -> Bool) {}
    func removeKeyDownMonitor() {}
}

final class LightingSupportingRuntimeIntegrationTests: XCTestCase {

    // MARK: - AmbientLiveState & Local Preview Timer Hygiene

    @MainActor
    func testAmbientLiveStateIsolates25HzRGBFramesFromLowFrequencyStatusObservers() {
        let live = AmbientLiveState()
        var statusEmissions = 0
        var frameEmissions = 0
        var hardwareActiveHistory: [Bool] = []

        let statusSub = live.objectWillChange.sink { _ in statusEmissions += 1 }
        let frameSub = live.frame.objectWillChange.sink { _ in frameEmissions += 1 }
        let hwSub = live.$snapshot
            .map(\.hardwareActive)
            .removeDuplicates()
            .dropFirst()
            .sink { hardwareActiveHistory.append($0) }
        defer {
            statusSub.cancel()
            frameSub.cancel()
            hwSub.cancel()
        }

        let frame0 = [UInt8](repeating: 10, count: 603)
        live.update(AmbientLiveSnapshot(rgb: frame0, label: "工作中 · 左右往返", hardwareActive: true))
        XCTAssertEqual(statusEmissions, 1)
        XCTAssertEqual(frameEmissions, 1)
        XCTAssertEqual(hardwareActiveHistory, [true])
        XCTAssertEqual(live.label, "工作中 · 左右往返")
        XCTAssertTrue(live.hardwareActive)
        XCTAssertTrue(live.hasHardwareFrame)
        XCTAssertEqual(live.rgb, frame0)
        XCTAssertEqual(live.snapshot.rgb, frame0)

        for step in 1...25 {
            let nextRGB = [UInt8](repeating: UInt8(step * 5), count: 603)
            live.update(AmbientLiveSnapshot(rgb: nextRGB, label: "工作中 · 左右往返", hardwareActive: true))
        }
        XCTAssertEqual(statusEmissions, 1)
        XCTAssertEqual(frameEmissions, 26)
        XCTAssertEqual(hardwareActiveHistory, [true])
        XCTAssertEqual(live.rgb?.first, 125)
        XCTAssertEqual(live.snapshot.rgb?.first, 125)

        live.update(AmbientLiveSnapshot(rgb: live.rgb, label: "等待输入 · 呼吸", hardwareActive: true))
        XCTAssertEqual(statusEmissions, 2)
        XCTAssertEqual(frameEmissions, 26)

        live.update(AmbientLiveSnapshot(rgb: nil, label: "等待输入 · 呼吸", hardwareActive: true))
        XCTAssertEqual(statusEmissions, 3)
        XCTAssertEqual(frameEmissions, 27)
        XCTAssertFalse(live.hasHardwareFrame)
        XCTAssertNil(live.rgb)
        XCTAssertNil(live.snapshot.rgb)
    }

    @MainActor
    func testLocalAmbientPreviewModelDrivesTimerOnlyWhenVisibleAndAnimating() {
        let model = LocalAmbientPreviewModel()
        let project = DeckProject(path: "/tmp/preview")
        let working = DeckSession(sessionId: "w1", state: .working, title: "W1", project: project)

        model.configure(
            activity: AmbientActivity([working]),
            config: .minimal,
            visible: true,
            frameInterval: 1.0 / 30.0
        )
        XCTAssertTrue(model.hasRendered)
        XCTAssertFalse(model.isAnimating)
        XCTAssertFalse(model.hasActiveTimer)

        model.configure(
            activity: AmbientActivity([working]),
            config: .standard,
            visible: true,
            frameInterval: 1.0 / 30.0
        )
        XCTAssertTrue(model.isAnimating)
        XCTAssertTrue(model.hasActiveTimer)

        model.setVisible(false)
        XCTAssertFalse(model.hasActiveTimer)
    }

    // MARK: - HotkeyCenter, Popover, QuickSwitcher, MacAppActivation & T3 Slice

    @MainActor
    func testHotkeyCenterBindPerformsSingleSyncWithoutReentrancyStorm() throws {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let backend = CountingHotkeyBackend()
        let center = HotkeyCenter(store: store, backend: backend)

        store.preferencesChanged = { [weak center] in
            center?.sync()
        }

        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        XCTAssertFalse(store.preferences.globalHotkeys)
        XCTAssertEqual(center.bind(f13, to: .attentionQueue), .bound(f13))
        XCTAssertEqual(center.syncExecutionCount, 1)
        XCTAssertEqual(backend.registerCalls.count, 1)

        XCTAssertEqual(center.bind(nil, to: .attentionQueue), .unbound)
        XCTAssertEqual(center.syncExecutionCount, 2)
        XCTAssertEqual(backend.unregisterCalls.count, 1)

        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        backend.failingCombos[f14.combo] = OSStatus(eventHotKeyExistsErr)
        let failOutcome = center.bind(f14, to: .quickSwitcher)
        if case .rejected(.carbonRegistrationFailed(let status, _)) = failOutcome {
            XCTAssertEqual(status, Int32(eventHotKeyExistsErr))
        } else {
            XCTFail("Expected carbonRegistrationFailed, got \(failOutcome)")
        }
        XCTAssertEqual(center.syncExecutionCount, 4)
        XCTAssertEqual(backend.registerCalls.count, 2)
        XCTAssertNotNil(center.issuesByTarget[.quickSwitcher])
    }

    @MainActor
    func testMacHotkeyPlatformBackendCallbackBoxIsSafeAfterBackendDeallocation() async {
        var receivedTokens: [HotkeyRegistrationToken] = []
        var liveBox: MacHotkeyPlatformBackend.CallbackBox?

        do {
            let backend = MacHotkeyPlatformBackend()
            backend.onHotKeyPressed = { token in
                receivedTokens.append(token)
            }
            let box = backend.makeCallbackBoxForTesting()
            liveBox = box

            box.dispatchPress(token: 7)
            await Task.yield()
            let delivered = expectation(description: "live press delivered")
            DispatchQueue.main.async { delivered.fulfill() }
            await fulfillment(of: [delivered], timeout: 1.0)
            XCTAssertEqual(receivedTokens, [7])
        }

        XCTAssertNil(liveBox?.snapshotOwner())
        liveBox?.dispatchPress(token: 99)
        let drained = expectation(description: "post-deinit dispatch drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 1.0)
        XCTAssertEqual(receivedTokens, [7])
    }

    @MainActor
    func testPopoverInteractionModelMemoizesPartitionsAndMatchesRenderedListWhenProjectFilterStales() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-w1-popover-\(UUID().uuidString)", isDirectory: true)
        let projA = dir.appendingPathComponent("proj-a", isDirectory: true)
        let projB = dir.appendingPathComponent("proj-b", isDirectory: true)
        try FileManager.default.createDirectory(at: projA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: projA.path,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        XCTAssertTrue(store.addProject(projB.path))

        let popover = PopoverInteractionModel()
        store.registerSurface(popover)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T10:00:01.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "claude:wait-a", harness: TestHarnessFixtures.claude,
                    state: .waitingInput, cwd: projA.path, title: "Wait A",
                    updatedAt: "2026-12-25T10:00:00.000Z"
                ),
                MonitorFixtureFactory.aggregate(
                    id: "claude:work-b", harness: TestHarnessFixtures.claude,
                    state: .working, cwd: projB.path, title: "Work B",
                    updatedAt: "2026-12-25T10:00:00.000Z"
                )
            ]
        ))

        let p1 = popover.partitionItems(in: store)
        let rebuildsAfterFirst = popover.partitionRebuildCount
        XCTAssertEqual(p1.attention.map(\.id), ["claude:wait-a"])
        XCTAssertEqual(p1.secondary.map(\.id), ["claude:work-b"])

        _ = popover.partitionItems(in: store)
        _ = popover.focusedSession(in: store)
        popover.moveFocus(by: 1, store: store)
        popover.moveFocus(by: 1, store: store)
        XCTAssertEqual(popover.partitionRebuildCount, rebuildsAfterFirst)

        popover.render(snapshot: store.surfaceSnapshot)
        _ = popover.partitionItems(in: store)
        XCTAssertEqual(popover.partitionRebuildCount, rebuildsAfterFirst)

        popover.selectedProjectID = UUID()
        popover.focusedSessionID = nil
        let renderedIDs = popover.visibleSessions(in: store).map(\.id)
        XCTAssertEqual(renderedIDs, ["claude:wait-a", "claude:work-b"])

        popover.moveFocus(by: 1, store: store)
        XCTAssertEqual(popover.focusedSession(in: store)?.id, "claude:wait-a")
        popover.moveFocus(by: 1, store: store)
        XCTAssertEqual(popover.focusedSession(in: store)?.id, "claude:work-b")

        popover.filter = .running
        let runningOnly = popover.partitionItems(in: store)
        XCTAssertTrue(runningOnly.attention.isEmpty)
        XCTAssertEqual(runningOnly.secondary.map(\.id), ["claude:work-b"])
        XCTAssertGreaterThan(popover.partitionRebuildCount, rebuildsAfterFirst)
    }

    @MainActor
    func testQuickSwitcherFocusTriggerIncrementsOnPresentationAndConfirmationControllerHasNoIdleSubscription() {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let switcher = QuickSwitcherModel(store: store)
        XCTAssertEqual(switcher.focusTrigger, 0)

        switcher.resetForPresentation()
        XCTAssertEqual(switcher.focusTrigger, 1)

        switcher.query = "abc"
        switcher.resetForPresentation()
        XCTAssertEqual(switcher.query, "")
        XCTAssertEqual(switcher.focusTrigger, 2)

        let confirmationController = CommandConfirmationPanelController(store: store)
        XCTAssertFalse(confirmationController.isVisible)
        XCTAssertFalse(confirmationController.hasActiveStoreSubscription)
    }

    func testMacAppActivationSkipsRunningApplicationsOffMainAndFallsBackToLaunchServicesAndApplicationsScan() async throws {
        var runningLookupCalledOffMain = false
        var queriedLaunchServicesIDs: [String] = []
        let expectedLSURL = URL(fileURLWithPath: "/Applications/Codex.app")

        let resolvedOffMain = MacAppActivation.resolveSystemInstalledAppURL(
            bundleIdentifiers: ["com.openai.codex"],
            isMainThread: false,
            runningAppLookup: { _, _ in
                runningLookupCalledOffMain = true
                return URL(fileURLWithPath: "/ShouldNotBeCalledOffMain.app")
            },
            launchServicesLookup: { id in
                queriedLaunchServicesIDs.append(id)
                return expectedLSURL
            }
        )
        XCTAssertFalse(runningLookupCalledOffMain)
        XCTAssertEqual(queriedLaunchServicesIDs, ["com.openai.codex"])
        XCTAssertEqual(resolvedOffMain?.path, "/Applications/Codex.app")

        var runningLookupCalledOnMain = false
        var launchServicesCalledOnMain = false
        let runningURL = URL(fileURLWithPath: "/Applications/T3 Code (Beta).app")
        let resolvedOnMain = MacAppActivation.resolveSystemInstalledAppURL(
            bundleIdentifiers: ["com.t3tools.t3code"],
            isMainThread: true,
            runningAppLookup: { _, _ in
                runningLookupCalledOnMain = true
                return runningURL
            },
            launchServicesLookup: { _ in
                launchServicesCalledOnMain = true
                return nil
            }
        )
        XCTAssertTrue(runningLookupCalledOnMain)
        XCTAssertFalse(launchServicesCalledOnMain)
        XCTAssertEqual(resolvedOnMain?.path, "/Applications/T3 Code (Beta).app")

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-wave3b-apps-\(UUID().uuidString)", isDirectory: true)
        let fakeApp = sandbox.appendingPathComponent("T3 Code (Beta).app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let scannedURL = await Task.detached(priority: .utility) { () -> URL? in
            XCTAssertFalse(Thread.isMainThread)
            let unknown = MacAppActivation.resolveSystemInstalledAppURL(
                bundleIdentifiers: ["org.agentdeck.nonexistent.\(UUID().uuidString)"]
            )
            XCTAssertNil(unknown)

            return MacAppActivation.resolveAppBundleURL(
                for: DeckHostKind.t3.descriptor,
                homeDirectory: sandbox.path,
                applicationDirectories: [sandbox.path],
                systemAppResolver: { ids in
                    MacAppActivation.resolveSystemInstalledAppURL(
                        bundleIdentifiers: ids,
                        isMainThread: Thread.isMainThread,
                        runningAppLookup: { _, _ in
                            XCTFail("runningAppLookup must not be called off-main")
                            return nil
                        },
                        launchServicesLookup: { _ in nil }
                    )
                }
            )
        }.value

        XCTAssertEqual(scannedURL?.path, PathNormalizer.normalize(fakeApp.path))
    }

    @MainActor
    func testT3EnabledStateReachesThePreferencesSlice() {
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        XCTAssertFalse(store.isT3Enabled)
        XCTAssertEqual(store.preferencesSlice.isT3Enabled, store.isT3Enabled)

        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        XCTAssertTrue(store.isT3Enabled)
        XCTAssertEqual(store.preferencesSlice.isT3Enabled, store.isT3Enabled)

        XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
        XCTAssertFalse(store.isT3Enabled)
        XCTAssertEqual(store.preferencesSlice.isT3Enabled, store.isT3Enabled)
    }
}
