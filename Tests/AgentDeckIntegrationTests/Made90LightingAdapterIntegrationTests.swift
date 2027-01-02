@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
@testable import AgentDeckUI
import Foundation
import Made90Lighting
import os
import XCTest

final class Made90LightingAdapterIntegrationTests: XCTestCase {
    private final class MutablePresenceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool

        init(_ initial: Bool) {
            self.value = initial
        }

        var detected: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    @MainActor
    private final class RecordingDisplaySurface: DisplaySurface {
        let surfaceID: String
        private(set) var snapshots: [DeckSurfaceSnapshot] = []
        var lastSnapshot: DeckSurfaceSnapshot? { snapshots.last }

        init(surfaceID: String = "recording-surface") {
            self.surfaceID = surfaceID
        }

        func render(snapshot: DeckSurfaceSnapshot) {
            snapshots.append(snapshot)
        }
    }

    // MARK: - MADE90 Presence, Priority & Surface Broadcast Integration

    @MainActor
    func testMade90PresenceProbePropagatesToStoreSliceAndSurfaceSnapshotWithoutOpeningHardware() async {
        let box = MutablePresenceBox(false)
        let probe = Made90PresenceProbe { box.detected }
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: probe
        )
        let spy = RecordingDisplaySurface(surfaceID: "spy-lighting-truth")
        store.registerSurface(spy)

        XCTAssertFalse(store.made90Detected)
        XCTAssertFalse(store.preferencesSlice.made90Detected)
        XCTAssertFalse(store.surfaceSnapshot.ambientHardwareDetected)
        XCTAssertEqual(spy.snapshots.last?.ambientHardwareDetected, false)

        box.detected = true
        await store.refreshMade90DetectionAsync()

        XCTAssertTrue(store.made90Detected)
        XCTAssertTrue(store.preferencesSlice.made90Detected)
        XCTAssertTrue(store.surfaceSnapshot.ambientHardwareDetected)
        XCTAssertEqual(spy.snapshots.last?.ambientHardwareDetected, true)

        box.detected = false
        await store.refreshMade90DetectionAsync()

        XCTAssertFalse(store.made90Detected)
        XCTAssertFalse(store.preferencesSlice.made90Detected)
        XCTAssertFalse(store.surfaceSnapshot.ambientHardwareDetected)
    }

    @MainActor
    func testPopoverMacTopLightPresetActionImmediatelyActivatesAndUpdatesMacLightWithoutMade90() {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        XCTAssertFalse(store.preferences.menuBarLightEnabled)
        XCTAssertFalse(store.preferences.nativeAmbient)
        XCTAssertFalse(PopoverLightingTilePresentation(preferences: store.preferences).isActive)

        PopoverLightingMenuActions.applyMacTopLightPreset(.menuBarSoft, in: store)
        XCTAssertTrue(store.preferences.menuBarLightEnabled)
        XCTAssertTrue(store.surfaceSnapshot.menuBarLightEnabled)
        XCTAssertTrue(store.preferences.menuBarLighting.matchesMenuBarPreset(.menuBarSoft))
        XCTAssertFalse(store.preferences.nativeAmbient, "Mac Top Light preset must not enable MADE90 hardware sync")
        XCTAssertTrue(store.preferences.lighting.matchesPreset(.standard), "Mac Top Light preset must not overwrite MADE90 lighting")

        let activeTile = PopoverLightingTilePresentation(preferences: store.preferences)
        XCTAssertTrue(activeTile.isActive)
        XCTAssertEqual(activeTile.subtitle, "柔和护眼")

        let workingSnap = DeckSurfaceSnapshot(
            sessions: [],
            attentionQueue: [],
            workingCount: 1,
            menuBarLightEnabled: store.surfaceSnapshot.menuBarLightEnabled,
            lighting: store.surfaceSnapshot.lighting,
            menuBarLighting: store.surfaceSnapshot.menuBarLighting
        )
        let sig = MenuBarStatusSignature(snapshot: workingSnap)
        XCTAssertEqual(sig.lightBar?.brightness ?? 0, 0.72, accuracy: 0.001)

        PopoverLightingMenuActions.toggleMacTopLight(in: store)
        XCTAssertFalse(store.preferences.menuBarLightEnabled)
        let offTile = PopoverLightingTilePresentation(preferences: store.preferences)
        XCTAssertFalse(offTile.isActive)
        XCTAssertEqual(offTile.subtitle, "未开启")

        PopoverLightingMenuActions.toggleMade90AmbientSync(in: store)
        XCTAssertTrue(store.preferences.nativeAmbient)
        XCTAssertTrue(store.preferences.ambientEnabled)
        XCTAssertFalse(store.preferences.menuBarLightEnabled)
        let made90Tile = PopoverLightingTilePresentation(preferences: store.preferences)
        XCTAssertTrue(made90Tile.isActive)
        XCTAssertEqual(made90Tile.subtitle, "默认")

        PopoverLightingMenuActions.applyMade90Preset(.focus, in: store)
        XCTAssertTrue(store.preferences.lighting.matchesPreset(.focus))
        XCTAssertTrue(store.preferences.menuBarLighting.matchesMenuBarPreset(.menuBarSoft))
        XCTAssertEqual(PopoverLightingTilePresentation(preferences: store.preferences).subtitle, "静谧专注")
    }

    @MainActor
    func testAmbientPreviewHeaderOrbTracksHardwareMirrorFlashExpiryFallback() async throws {
        let clock = LightingTestClock()
        let transport = MockMade90HIDTransport.wired(locationID: 0x1410_0001, idPrefix: "fake-made90-flash-sync")
        let adapter = Made90LightingAdapter(
            transport: transport,
            keepaliveInterval: .milliseconds(600),
            nowProvider: clock.now
        )

        var prefs = DeckPreferences(projects: [])
        prefs.nativeAmbient = true
        prefs.ambientEnabled = true
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(true)
        )
        adapter.bind(to: store, isWindowVisible: { true })
        defer { adapter.stopSynchronously() }

        let project = DeckProject(path: "/tmp/orb-hw-flash")
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T10:00:00.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "pi:err-hw",
                    harness: TestHarnessFixtures.pi,
                    state: .error,
                    reason: "failed",
                    cwd: project.path,
                    title: "Error",
                    updatedAt: "2026-12-29T10:00:00.000Z"
                ),
                MonitorFixtureFactory.aggregate(
                    id: "claude:wait-hw",
                    harness: TestHarnessFixtures.claude,
                    state: .waitingInput,
                    reason: "approval",
                    cwd: project.path,
                    title: "Waiting",
                    updatedAt: "2026-12-29T10:00:00.000Z"
                )
            ]
        ))
        await adapter.syncAndSendNow()

        XCTAssertTrue(store.ambientLive.hardwareActive)
        XCTAssertTrue(store.ambientLive.hasHardwareFrame)
        XCTAssertEqual(store.ambientLive.activeState, .error)
        let duringFlash = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: true,
            mirrorsKeyboard: store.ambientLive.hardwareActive && store.ambientLive.hasHardwareFrame,
            hardwareLabel: store.ambientLive.label,
            snapshot: store.surfaceSnapshot,
            lighting: store.preferences.lighting,
            hardwareActiveState: store.ambientLive.activeState
        )
        XCTAssertEqual(duringFlash.activeState, .error)
        XCTAssertEqual(duringFlash.orbHex, "FF1E28")
        XCTAssertTrue(duringFlash.orbActive)
        XCTAssertTrue(duringFlash.orbPulse)

        let flashDuration = store.preferences.lighting.rule(for: .error).flashBurstDuration
        clock.advance(by: .milliseconds(Int((flashDuration + 0.5) * 1000)))
        await adapter.syncAndSendNow()

        XCTAssertEqual(
            store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.lighting),
            .error
        )
        XCTAssertTrue(store.ambientLive.hardwareActive)
        XCTAssertTrue(store.ambientLive.hasHardwareFrame)
        XCTAssertEqual(store.ambientLive.activeState, .waitingInput)
        let afterFlashFallback = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: true,
            mirrorsKeyboard: store.ambientLive.hardwareActive && store.ambientLive.hasHardwareFrame,
            hardwareLabel: store.ambientLive.label,
            snapshot: store.surfaceSnapshot,
            lighting: store.preferences.lighting,
            hardwareActiveState: store.ambientLive.activeState
        )
        XCTAssertEqual(afterFlashFallback.activeState, .waitingInput)
        XCTAssertEqual(afterFlashFallback.orbHex, "FFB800")
        XCTAssertTrue(afterFlashFallback.orbActive)
        XCTAssertTrue(afterFlashFallback.orbPulse)

        XCTAssertTrue(store.edit(.applyLightingPreset(.focus)))
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T10:01:00.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "pi:err-hw-2",
                    harness: TestHarnessFixtures.pi,
                    state: .error,
                    reason: "failed",
                    cwd: project.path,
                    title: "Error Only",
                    updatedAt: "2026-12-29T10:01:00.000Z"
                )
            ]
        ))
        await adapter.syncAndSendNow()
        XCTAssertEqual(store.ambientLive.activeState, .error)

        let focusFlashDuration = store.preferences.lighting.rule(for: .error).flashBurstDuration
        clock.advance(by: .milliseconds(Int((focusFlashDuration + 0.5) * 1000)))
        await adapter.syncAndSendNow()

        XCTAssertEqual(store.ambientLive.activeState, .idle)
        XCTAssertFalse(store.ambientLive.hasHardwareFrame)
        let focusExpired = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: true,
            mirrorsKeyboard: store.ambientLive.hardwareActive && store.ambientLive.hasHardwareFrame,
            hardwareLabel: store.ambientLive.label,
            snapshot: store.surfaceSnapshot,
            lighting: store.preferences.lighting,
            hardwareActiveState: store.ambientLive.activeState
        )
        XCTAssertEqual(focusExpired.activeState, .idle)
        XCTAssertEqual(focusExpired.orbHex, AmbientPreviewHeaderPresentation.inactiveOrbHex)
        XCTAssertFalse(focusExpired.orbActive)
    }

    @MainActor
    func testPriorityReorderPersistsImmediatelyAndUpdatesSurfaceMacroAndMenuBarLight() throws {
        let prefURL = try LightingTemporaryFiles.makePreferencesURL(prefix: "priority-reorder") { block in
            self.addTeardownBlock(block)
        }
        let prefStore = PreferenceStore(url: prefURL, writeMode: .synchronous)
        var initial = DeckPreferences(projects: [])
        initial.menuBarLightEnabled = true
        initial.nativeAmbient = true
        try prefStore.saveSynchronously(initial)

        let store = DeckStore(
            persistence: prefStore,
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(true)
        )

        let project = DeckProject(path: prefURL.deletingLastPathComponent().path)
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T10:00:00.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "claude:wait",
                    harness: TestHarnessFixtures.claude,
                    state: .waitingInput,
                    cwd: project.path,
                    title: "Waiting",
                    updatedAt: "2026-12-29T10:00:00.000Z"
                ),
                MonitorFixtureFactory.aggregate(
                    id: "codex:work",
                    harness: TestHarnessFixtures.codex,
                    state: .working,
                    cwd: project.path,
                    title: "Working",
                    updatedAt: "2026-12-29T10:00:00.000Z"
                )
            ]
        ))

        XCTAssertEqual(store.surfaceSnapshot.macroState, .waitingInput)
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).indicator.tone, .waiting)

        var reorderedMade90 = store.preferences.lighting
        reorderedMade90.movePriority(.working, toTarget: .error, activeOnly: false)
        XCTAssertTrue(store.edit(.updateLighting(reorderedMade90)))
        XCTAssertEqual(store.surfaceSnapshot.macroState, .working)
        XCTAssertEqual(store.surfaceSnapshot.macroColorHex, reorderedMade90.rule(for: .working).color)

        var reorderedMac = store.preferences.menuBarLighting
        reorderedMac.movePriority(.working, toTarget: .error, activeOnly: true)
        XCTAssertTrue(store.edit(.updateMenuBarLighting(reorderedMac)))
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).indicator.tone, .running)

        store.flushPersistence()
        let reloaded = prefStore.load(defaultProject: nil).value
        XCTAssertEqual(reloaded.lighting.priorityOrder, [.working, .error, .waitingInput, .finished, .idle])
        XCTAssertEqual(reloaded.menuBarLighting.priorityOrder, [.working, .error, .waitingInput, .finished, .idle])
    }

    // MARK: - DisplaySurface Broadcast & Legacy followSlot Migration

    @MainActor
    func testDeckStoreBroadcastsUnifiedSnapshotToDisplaySurfacesAndMigratesLegacyFollowSlot() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t4-seam1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let legacyOffURL = tempDir.appendingPathComponent("legacy-off.json")
        try Data("""
        {"followSlot": -1, "projects": []}
        """.utf8).write(to: legacyOffURL)
        let loadedOff = PreferenceStore(url: legacyOffURL).load(defaultProject: nil)
        XCTAssertNil(loadedOff.warning)
        XCTAssertFalse(loadedOff.value.ambientEnabled)

        let prefsURL = tempDir.appendingPathComponent("preferences.json")
        let legacySlotJSON = """
        {
          "followSlot": 3,
          "nativeAmbient": true,
          "projects": [],
          "profiles": [
            {
              "id": "11111111-2222-3333-4444-555555555555",
              "name": "Legacy Slot Profile",
              "commands": [],
              "colors": {},
              "followSlot": -2
            }
          ]
        }
        """
        try Data(legacySlotJSON.utf8).write(to: prefsURL)

        let prefStore = PreferenceStore(url: prefsURL)
        let store = DeckStore(
            persistence: prefStore,
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        XCTAssertNil(store.message)
        XCTAssertTrue(store.preferences.ambientEnabled)
        XCTAssertEqual(store.preferences.profiles.first?.ambientEnabled, true)

        XCTAssertTrue(store.edit(.ambientEnabled(false)))
        XCTAssertFalse(store.preferences.ambientEnabled)
        XCTAssertTrue(store.edit(.applyLightingPreset(.standard)))
        XCTAssertTrue(store.preferences.ambientEnabled)

        let savedJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: prefsURL)) as? [String: Any]
        )
        XCTAssertEqual(savedJSON["ambientEnabled"] as? Bool, true)
        XCTAssertNil(savedJSON["followSlot"], "Retired followSlot key must be stripped on save")
        let savedProfiles = try XCTUnwrap(savedJSON["profiles"] as? [[String: Any]])
        XCTAssertEqual(savedProfiles.first?["ambientEnabled"] as? Bool, true)
        XCTAssertNil(savedProfiles.first?["followSlot"], "Retired profile followSlot key must be stripped on save")

        let surface = RecordingDisplaySurface(surfaceID: "test-surface-1")
        store.registerSurface(surface)
        XCTAssertEqual(surface.snapshots.count, 1)
        XCTAssertEqual(surface.lastSnapshot?.sessions.count, 0)
        XCTAssertEqual(surface.lastSnapshot?.macroState, .idle)

        let monitorSnapshot = MonitorSnapshot(
            capturedAt: "2026-12-21T07:00:00.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(id: "claude:w1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/ws-1", title: "Work 1", updatedAt: "2026-12-21T06:59:01.000Z"),
                MonitorFixtureFactory.aggregate(id: "claude:w2", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/ws-2", title: "Work 2", updatedAt: "2026-12-21T06:59:02.000Z"),
                MonitorFixtureFactory.aggregate(id: "codex:w3", harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/ws-3", title: "Work 3", updatedAt: "2026-12-21T06:59:03.000Z"),
                MonitorFixtureFactory.aggregate(id: "agy:w4", harness: TestHarnessFixtures.agy, state: .working, cwd: "/tmp/ws-4", title: "Work 4", updatedAt: "2026-12-21T06:59:04.000Z"),
                MonitorFixtureFactory.aggregate(
                    id: "pi:1001:wait1", harness: TestHarnessFixtures.pi, state: .waitingInput,
                    reason: "permission_approval", cwd: "/tmp/ws-5", title: "Wait Pi",
                    updatedAt: "2026-12-21T06:59:20.000Z",
                    pendingBlockers: [.init(blockerId: "blk-1", kind: "permission_approval", summary: "Approve bash test", toolName: "Bash")]
                ),
                MonitorFixtureFactory.aggregate(id: "codex:err1", harness: TestHarnessFixtures.codex, state: .error, reason: "runtime_error", cwd: "/tmp/ws-6", title: "Err Codex", updatedAt: "2026-12-21T06:59:15.000Z", errorMessage: "Build failed"),
                MonitorFixtureFactory.aggregate(id: "agy:fin1", harness: TestHarnessFixtures.agy, state: .finished, reason: "turn_completed", cwd: "/tmp/ws-7", title: "Done AGY", updatedAt: "2026-12-21T06:59:10.000Z"),
                MonitorFixtureFactory.aggregate(id: "claude:idle1", harness: TestHarnessFixtures.claude, state: .idle, reason: "initialized", cwd: "/tmp/ws-8", title: "Idle Claude", updatedAt: "2026-12-21T06:58:00.000Z"),
                MonitorFixtureFactory.aggregate(id: "codex:stale1", harness: TestHarnessFixtures.codex, state: .stale, reason: "heartbeat_timeout", cwd: "/tmp/ws-9", title: "Stale Codex", updatedAt: "2026-12-21T06:57:00.000Z")
            ]
        )
        store.ingestSnapshot(monitorSnapshot)

        let postIngest = try XCTUnwrap(surface.lastSnapshot)
        XCTAssertEqual(postIngest.sessions.count, 9)
        XCTAssertEqual(postIngest.attentionQueue.map(\.id), ["pi:1001:wait1", "codex:err1", "agy:fin1"])
        XCTAssertEqual(postIngest.macroState, .error)

        store.acknowledgeSession("codex:err1")
        XCTAssertEqual(surface.lastSnapshot?.macroState, .waitingInput)
        XCTAssertEqual(surface.lastSnapshot?.attentionQueue.map(\.id), ["pi:1001:wait1", "agy:fin1"])

        let finishedOverWorking = DeckSurfaceSnapshot.resolveMacroState(
            sessions: postIngest.sessions.filter { $0.id == "claude:w1" || $0.id == "agy:fin1" }
        )
        XCTAssertEqual(finishedOverWorking, .finished)

        var customLighting = store.preferences.lighting
        customLighting.movePriority(.working, by: -2)
        XCTAssertTrue(store.edit(.updateLighting(customLighting)))
        XCTAssertEqual(surface.lastSnapshot?.macroState, .working)

        store.setKeyIndicatorStates([
            .f12: .waitingInput,
            .numpad1: .working
        ])
        XCTAssertEqual(surface.lastSnapshot?.keyColors[.f12], DeckColor(r: 0xFF, g: 0xB8, b: 0x00))
        XCTAssertEqual(surface.lastSnapshot?.keyColors[.numpad1], DeckColor(r: 0x24, g: 0x84, b: 0xFF))

        store.setKeyIndicators([
            .escape: .color(DeckColor(r: 0x12, g: 0x34, b: 0x56)),
            .numpad2: .state(.finished)
        ])
        XCTAssertEqual(surface.lastSnapshot?.keyColors[.escape], DeckColor(r: 0x12, g: 0x34, b: 0x56))
        XCTAssertEqual(surface.lastSnapshot?.keyColors[.numpad2], DeckColor(r: 0x30, g: 0xD1, b: 0x58))

        let countBeforeUnregister = surface.snapshots.count
        store.unregisterSurface(id: surface.surfaceID)
        store.acknowledgeSession("agy:fin1")
        XCTAssertEqual(surface.snapshots.count, countBeforeUnregister)
    }

    // MARK: - MADE90 Conflict Probe, Transition Demo & Mock Device Requests

    @MainActor
    func testCachedSingleDeviceFrameCannotClearNewPresenceConflict() async {
        var prefs = DeckPreferences(projects: [])
        prefs.nativeAmbient = true
        prefs.ambientEnabled = true
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: prefs), defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: Made90PresenceProbe(candidateCount: { 2 })
        )
        let adapter = Made90LightingAdapter(transport: MockMade90HIDTransport.wired())
        defer { adapter.stopSynchronously() }
        adapter.bind(to: store)
        await adapter.syncAndSendNow()
        XCTAssertEqual(adapter.snapshot().candidateCount, 1)
        await store.refreshMade90DetectionAsync()
        XCTAssertFalse(store.preferencesSlice.made90Available)
        adapter.syncNow()
        XCTAssertFalse(store.preferencesSlice.made90Available)
    }

    @MainActor
    func testFreshSingleInterfaceProbeClearsCachedConflictDuringNativeIdle() async {
        let count = OSAllocatedUnfairLock(initialState: 2)
        var prefs = DeckPreferences(projects: [])
        prefs.nativeAmbient = true
        prefs.lighting.keyMatrixEnabled = false
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: prefs), defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: Made90PresenceProbe(candidateCount: { count.withLock { $0 } })
        )
        let adapter = Made90LightingAdapter(transport: MockMade90HIDTransport.wired(deviceCount: 2))
        defer { adapter.stopSynchronously() }
        adapter.bind(to: store)
        await adapter.syncAndSendNow()
        XCTAssertEqual(adapter.snapshot().candidateCount, 2)
        XCTAssertFalse(store.preferencesSlice.made90Available)
        XCTAssertTrue(store.edit(.applyLightingPreset(.focus)))
        await adapter.syncAndSendNow()
        XCTAssertFalse(adapter.snapshot().active)

        count.withLock { $0 = 1 }
        await store.refreshMade90DetectionAsync()
        adapter.syncNow()
        XCTAssertEqual(adapter.snapshot().candidateCount, 2)
        XCTAssertTrue(store.preferencesSlice.made90Available)
    }

    @MainActor
    func testTransitionDemoAdvancesFromNativeIdleWithoutAnOpenKeyboardConnection() async {
        let clock = LightingTestClock()
        let transport = MockMade90HIDTransport.wired()
        let adapter = Made90LightingAdapter(transport: transport, nowProvider: clock.now)
        defer { adapter.stopSynchronously() }
        adapter.start(source: { .dynamic(sessions: [], config: .focus) }, status: { _ in })
        await adapter.syncAndSendNow()
        XCTAssertNil(transport.currentConnection(), "Idle should preserve onboard lighting without opening HID")
        adapter.triggerPreview(.transitionDemo(), config: .focus)
        clock.advance(by: .milliseconds(1300))
        await LightingTestWaiter.waitUntil(timeout: .seconds(1)) { adapter.snapshot().active }
        XCTAssertTrue(adapter.snapshot().active)
        XCTAssertTrue(adapter.snapshot().currentMode?.contains("预览") == true)
        clock.advance(by: .seconds(12))
        await LightingTestWaiter.waitUntil(timeout: .seconds(1)) { !adapter.snapshot().active }
        XCTAssertFalse(adapter.snapshot().active)
        XCTAssertEqual(
            transport.currentConnection()?.snapshotWrites().last,
            Made90Protocol.takeoverPacket(enabled: false, target: .wired)
        )
    }

    @MainActor
    func testMade90AmbientDisplaySurfaceProjectsSingleGlobalPriorityStateAndConfigurableFinishedRule() async throws {
        let clock = LightingTestClock()
        let transport = MockMade90HIDTransport.wired()
        let adapter = Made90LightingAdapter(
            transport: transport,
            keepaliveInterval: .milliseconds(600),
            nowProvider: clock.now
        )

        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(true)
        )

        var config = AmbientLightingConfig.standard
        config.brightness = 1.0
        config.transitionSeconds = 0.0
        config.urgentTransitionSeconds = 0.0
        config.transitionCurve = .none
        config.setRule(
            AmbientStateRule(
                enabled: true, color: "FFAA00", style: .steady,
                periodSeconds: 1.0, minBrightness: 0.2, maxBrightness: 1.0,
                flashCount: 2, flashOnSeconds: 0.3, flashGapSeconds: 0.2
            ),
            for: .waitingInput
        )
        config.setRule(
            AmbientStateRule(
                enabled: true, color: "0088FF", style: .pingPong,
                periodSeconds: 2.0, minBrightness: 0.2, maxBrightness: 1.0,
                flashCount: 2, flashOnSeconds: 0.3, flashGapSeconds: 0.2
            ),
            for: .working
        )
        config.setRule(
            AmbientStateRule(
                enabled: true, color: "00CC66", style: .steady,
                periodSeconds: 1.5, minBrightness: 0.2, maxBrightness: 1.0,
                flashCount: 2, flashOnSeconds: 0.3, flashGapSeconds: 0.2
            ),
            for: .finished
        )
        config.setRule(
            AmbientStateRule(
                enabled: true, color: "F5F8FF", style: .releaseNative,
                periodSeconds: 4.0, minBrightness: 0.15, maxBrightness: 0.7,
                flashCount: 2, flashOnSeconds: 0.3, flashGapSeconds: 0.2
            ),
            for: .idle
        )
        XCTAssertTrue(store.edit(.updateLighting(config)))
        XCTAssertTrue(store.edit(.nativeAmbient(true)))

        adapter.bind(to: store)
        XCTAssertTrue(store.registeredSurfaceIDs.contains(adapter.surfaceID))

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T08:00:00.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "pi:2001:wait", harness: TestHarnessFixtures.pi, state: .waitingInput,
                    reason: "permission_approval", cwd: "/tmp/a", title: "Wait",
                    pendingBlockers: [.init(blockerId: "blk-1", kind: "permission_approval", summary: "Approve cmd", toolName: "Bash")]
                ),
                MonitorFixtureFactory.aggregate(id: "claude:work1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/b", title: "Work 1"),
                MonitorFixtureFactory.aggregate(id: "codex:work2", harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/c", title: "Work 2"),
                MonitorFixtureFactory.aggregate(id: "agy:fin1", harness: TestHarnessFixtures.agy, state: .finished, reason: "turn_completed", cwd: "/tmp/d", title: "Fin 1"),
                MonitorFixtureFactory.aggregate(id: "claude:fin2", harness: TestHarnessFixtures.claude, state: .finished, reason: "turn_completed", cwd: "/tmp/e", title: "Fin 2"),
                MonitorFixtureFactory.aggregate(id: "codex:idle1", harness: TestHarnessFixtures.codex, state: .idle, reason: "initialized", cwd: "/tmp/f", title: "Idle 1")
            ]
        ))
        await adapter.syncAndSendNow()

        let conn = try XCTUnwrap(transport.currentConnection())
        XCTAssertEqual(transport.openCount(), 1)
        XCTAssertEqual(adapter.snapshot().activeZone, .ambientOnly)
        let waitingAmbientColors = try Made90ReportParser.extractLatestAmbientColors(from: conn.snapshotWrites())
        XCTAssertEqual(waitingAmbientColors.count, 201)
        XCTAssertTrue(waitingAmbientColors.allSatisfy { $0 == Made90Color(r: 0xFF, g: 0xAA, b: 0x00) })

        var updated = config.rule(for: .waitingInput)
        updated.color = "00AAFF"
        config.setRule(updated, for: .waitingInput)
        XCTAssertTrue(store.edit(.updateLighting(config)))
        XCTAssertEqual(store.ambientLive.snapshot.rgb.map { Array($0.prefix(3)) }, [0x00, 0xAA, 0xFF])

        clock.advance(by: .milliseconds(350))
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T08:00:10.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(id: "claude:work1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/b", title: "Work 1"),
                MonitorFixtureFactory.aggregate(id: "codex:work2", harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/c", title: "Work 2"),
                MonitorFixtureFactory.aggregate(id: "agy:fin1", harness: TestHarnessFixtures.agy, state: .finished, reason: "turn_completed", cwd: "/tmp/d", title: "Fin 1"),
                MonitorFixtureFactory.aggregate(id: "claude:fin2", harness: TestHarnessFixtures.claude, state: .finished, reason: "turn_completed", cwd: "/tmp/e", title: "Fin 2")
            ]
        ))
        await adapter.syncAndSendNow()
        let finishedAmbientColors = try Made90ReportParser.extractLatestAmbientColors(from: conn.snapshotWrites())
        XCTAssertEqual(finishedAmbientColors.count, 201)
        XCTAssertTrue(finishedAmbientColors.allSatisfy { $0 == Made90Color(r: 0x00, g: 0xCC, b: 0x66) })

        store.acknowledgeSession("agy:fin1")
        store.acknowledgeSession("claude:fin2")
        clock.advance(by: .milliseconds(250))
        await adapter.syncAndSendNow()
        let workingAmbientColors = try Made90ReportParser.extractLatestAmbientColors(from: conn.snapshotWrites())
        XCTAssertEqual(workingAmbientColors.count, 201)
        XCTAssertTrue(workingAmbientColors.allSatisfy { $0.r == 0 && $0.b > $0.g })
        let maxBlue = workingAmbientColors.map(\.b).max() ?? 0
        let minBlue = workingAmbientColors.map(\.b).min() ?? 255
        XCTAssertGreaterThan(maxBlue, minBlue)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T08:00:20.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(id: "agy:fin1", harness: TestHarnessFixtures.agy, state: .finished, reason: "turn_completed", cwd: "/tmp/d", title: "Fin 1"),
                MonitorFixtureFactory.aggregate(id: "codex:idle1", harness: TestHarnessFixtures.codex, state: .idle, reason: "initialized", cwd: "/tmp/f", title: "Idle 1")
            ]
        ))
        clock.advance(by: .milliseconds(100))
        await adapter.syncAndSendNow()
        XCTAssertFalse(adapter.snapshot().active)
        XCTAssertNil(adapter.snapshot().activeZone)
        XCTAssertEqual(conn.snapshotWrites().last, Made90Protocol.takeoverPacket(enabled: false, target: .wired))

        adapter.stopSynchronously()
        let writesAtStop = conn.writeCount()
        XCTAssertTrue(conn.closedState())
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T08:00:30.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(id: "claude:after-stop", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/z", title: "After Stop")
            ]
        ))
        XCTAssertEqual(conn.writeCount(), writesAtStop, "Mock device must receive zero writes after adapter stops")
    }

    @MainActor
    func testMockMade90AdapterRecordsExactRequestCountPresetSwitchRestoreDefaultsAndZeroPostStopWrites() async throws {
        let clock = LightingTestClock()
        let transport = MockMade90HIDTransport.wired(locationID: 0x1450_0000, idPrefix: "fake-made90-contract")
        let adapter = Made90LightingAdapter(
            transport: transport,
            keepaliveInterval: .milliseconds(600),
            nowProvider: clock.now
        )

        var custom = AmbientLightingConfig.standard
        custom.brightness = 1.0
        custom.transitionSeconds = 0.0
        custom.urgentTransitionSeconds = 0.0
        custom.transitionCurve = .none
        var workRule = custom.rule(for: .working)
        workRule.color = "112233"
        workRule.style = .steady
        custom.setRule(workRule, for: .working)

        var initial = DeckPreferences(projects: [])
        initial.nativeAmbient = true
        initial.ambientEnabled = true
        initial.lighting = custom

        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: initial),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(true)
        )
        adapter.bind(to: store)

        // 1. Initial steady working frame: exact 1 takeover(true) + 1 setZones(.ambientOnly) + 12 ambient RGB chunks = 14 packets.
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T11:00:00.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(id: "claude:w1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/work", title: "Work")
            ]
        ))
        await adapter.syncAndSendNow()

        let conn = try XCTUnwrap(transport.currentConnection())
        XCTAssertEqual(transport.openCount(), 1)
        let initialBatch = conn.snapshotWrites()
        XCTAssertEqual(initialBatch.count, 14, "Initial ambient-only takeover must emit takeover + setZones + 12 RGB chunks")
        XCTAssertEqual(initialBatch[0], Made90Protocol.takeoverPacket(enabled: true, target: .wired))
        XCTAssertEqual(initialBatch[1], Made90Protocol.setZonesPacket(zone: .ambientOnly, target: .wired))
        let initialColors = try Made90ReportParser.extractLatestAmbientColors(from: initialBatch)
        XCTAssertTrue(initialColors.allSatisfy { $0 == Made90Color(r: 0x11, g: 0x22, b: 0x33) })

        // 2. Switch preset to .minimal (steady 2484FF at 85% brightness) -> exactly 12 new RGB chunk packets (no extra takeover).
        let writesBeforePreset = conn.writeCount()
        XCTAssertTrue(store.edit(.applyLightingPreset(.minimal)))
        clock.advance(by: .milliseconds(500))
        await adapter.syncAndSendNow()

        let presetBatch = Array(conn.snapshotWrites().dropFirst(writesBeforePreset))
        XCTAssertGreaterThanOrEqual(presetBatch.count, 12)
        XCTAssertTrue(presetBatch.allSatisfy { $0[1] == Made90Protocol.cmdRGBChunk }, "Preset change within active zone should send only RGB chunks")
        let minimalColors = try Made90ReportParser.extractLatestAmbientColors(from: presetBatch)
        XCTAssertTrue(minimalColors.allSatisfy { $0.b > $0.g && $0.g > $0.r })

        // 3. Restore defaults via .resetLighting -> lighting returns to .standard and writes default working blue.
        XCTAssertTrue(store.edit(.resetLighting))
        XCTAssertEqual(store.preferences.lighting, AmbientLightingConfig.standard)
        clock.advance(by: .milliseconds(1500))
        await adapter.syncAndSendNow()
        let resetColors = try Made90ReportParser.extractLatestAmbientColors(from: conn.snapshotWrites())
        XCTAssertTrue(resetColors.allSatisfy { $0.b >= $0.g && $0.b > $0.r })

        // 4. Stop synchronously -> sends final takeover(false), closes connection, and ignores subsequent edits/snapshots.
        let writesBeforeStop = conn.writeCount()
        adapter.stopSynchronously(timeoutMilliseconds: 400)
        let stopBatch = Array(conn.snapshotWrites().dropFirst(writesBeforeStop))
        XCTAssertEqual(stopBatch, [Made90Protocol.takeoverPacket(enabled: false, target: .wired)])
        XCTAssertTrue(conn.closedState())
        XCTAssertFalse(store.registeredSurfaceIDs.contains(adapter.surfaceID))

        let countAfterStop = conn.writeCount()
        XCTAssertTrue(store.edit(.applyLightingPreset(.focus)))
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T11:01:00.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(id: "claude:err", harness: TestHarnessFixtures.claude, state: .error, cwd: "/tmp/work", title: "Err")
            ]
        ))
        XCTAssertEqual(conn.writeCount(), countAfterStop, "Zero HID writes allowed after stopSynchronously()")
    }

    @MainActor
    func testOptionalMade90KeyMatrixModeDrivesBoundIndicatorKeysQuietBackgroundAndRestoresFactoryBacklight() async throws {
        let prefsURL = try LightingTemporaryFiles.makePreferencesURL(prefix: "t4-seam3") { block in
            self.addTeardownBlock(block)
        }
        let clock = LightingTestClock()
        let transport = MockMade90HIDTransport.wired(locationID: 0x1430_0000, idPrefix: "fake-made90-seam3")
        let adapter = Made90LightingAdapter(
            transport: transport,
            keepaliveInterval: .milliseconds(600),
            nowProvider: clock.now
        )

        let prefStore = PreferenceStore(url: prefsURL)
        let store = DeckStore(
            persistence: prefStore,
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(true)
        )

        XCTAssertFalse(store.preferences.lighting.keyMatrixEnabled)
        XCTAssertFalse(store.surfaceSnapshot.keyMatrixEnabled)
        XCTAssertTrue(store.edit(.nativeAmbient(true)))
        adapter.bind(to: store)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T09:00:00.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(id: "claude:w1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/a", title: "Work")
            ]
        ))
        store.setKeyIndicators([
            .f12: .state(.waitingInput),
            .numpad1: .state(.working),
            .escape: .color(DeckColor(r: 0x99, g: 0x11, b: 0xEE))
        ])
        await adapter.syncAndSendNow()

        let conn = try XCTUnwrap(transport.currentConnection())
        XCTAssertEqual(adapter.snapshot().activeZone, .ambientOnly)
        XCTAssertNil(Made90ReportParser.extractLatestKeyMatrixColors(from: conn.snapshotWrites()))

        XCTAssertTrue(store.edit(.keyMatrixBackgroundColor(" #0a0E14 ")))
        XCTAssertFalse(store.edit(.keyMatrixBackgroundColor("invalid-hex")))
        XCTAssertEqual(store.preferences.lighting.keyMatrixBackgroundColor, "0A0E14")
        XCTAssertEqual(store.surfaceSnapshot.keyMatrixBackgroundColor, DeckColor(r: 0x0A, g: 0x0E, b: 0x14))

        XCTAssertTrue(store.edit(.keyMatrixEnabled(true)))
        XCTAssertTrue(store.preferences.lighting.keyMatrixEnabled)
        XCTAssertTrue(store.surfaceSnapshot.keyMatrixEnabled)
        XCTAssertEqual(prefStore.load(defaultProject: nil).value.lighting.keyMatrixEnabled, true)
        XCTAssertEqual(prefStore.load(defaultProject: nil).value.lighting.keyMatrixBackgroundColor, "0A0E14")

        clock.advance(by: .milliseconds(100))
        await adapter.syncAndSendNow()
        XCTAssertEqual(adapter.snapshot().activeZone, .full)

        let keyColors = try XCTUnwrap(Made90ReportParser.extractLatestKeyMatrixColors(from: conn.snapshotWrites()))
        XCTAssertEqual(keyColors.count, 97)
        XCTAssertEqual(keyColors[Made90Key.f12.ledIndex], Made90Color(r: 0xFF, g: 0xB8, b: 0x00))
        XCTAssertEqual(keyColors[Made90Key.numpad1.ledIndex], Made90Color(r: 0x24, g: 0x84, b: 0xFF))
        XCTAssertEqual(keyColors[Made90Key.escape.ledIndex], Made90Color(r: 0x99, g: 0x11, b: 0xEE))

        let boundIndices: Set<Int> = [
            Made90Key.f12.ledIndex,
            Made90Key.numpad1.ledIndex,
            Made90Key.escape.ledIndex
        ]
        for ledIndex in 0..<Made90Geometry.keyLampCount where !boundIndices.contains(ledIndex) {
            XCTAssertEqual(keyColors[ledIndex], Made90Color(r: 0x0A, g: 0x0E, b: 0x14))
        }

        let writesBeforeDowngrade = conn.snapshotWrites().count
        XCTAssertTrue(store.edit(.keyMatrixEnabled(false)))
        clock.advance(by: .milliseconds(100))
        await adapter.syncAndSendNow()
        XCTAssertEqual(adapter.snapshot().activeZone, .ambientOnly)

        let downgradeBatch = Array(conn.snapshotWrites().dropFirst(writesBeforeDowngrade))
        XCTAssertGreaterThanOrEqual(downgradeBatch.count, 15)
        XCTAssertEqual(downgradeBatch[0], Made90Protocol.takeoverPacket(enabled: false, target: .wired))
        XCTAssertEqual(downgradeBatch[1], Made90Protocol.takeoverPacket(enabled: true, target: .wired))
        XCTAssertEqual(downgradeBatch[2], Made90Protocol.setZonesPacket(zone: .ambientOnly, target: .wired))

        XCTAssertTrue(store.edit(.keyMatrixEnabled(true)))
        clock.advance(by: .milliseconds(100))
        await adapter.syncAndSendNow()
        XCTAssertEqual(adapter.snapshot().activeZone, .full)

        adapter.stopSynchronously(timeoutMilliseconds: 400)
        XCTAssertFalse(store.registeredSurfaceIDs.contains(adapter.surfaceID))
        XCTAssertFalse(store.isAmbientHardwareActive)
        XCTAssertTrue(conn.closedState())
        XCTAssertEqual(conn.snapshotWrites().last, Made90Protocol.takeoverPacket(enabled: false, target: .wired))

        XCTAssertTrue(SettingsSearchIndex.search("97").contains { $0.id == "made90-key-matrix" && $0.pane == .made90 })
        XCTAssertTrue(SettingsSearchIndex.search("按键灯").contains { $0.id == "made90-key-matrix" })
    }

    @MainActor
    func testGraphicalDisplaySurfacesProjectTwelveConcurrentCrossHarnessSessionsWithoutSixItemTruncation() throws {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )

        let popoverSurface = PopoverInteractionModel()
        store.registerSurface(popoverSurface)
        let dashboardSurface = store.dashboardSurface
        XCTAssertTrue(store.registeredSurfaceIDs.contains(popoverSurface.surfaceID))
        XCTAssertTrue(store.registeredSurfaceIDs.contains(dashboardSurface.surfaceID))

        let aggregates: [MonitorSessionAggregate] = [
            MonitorFixtureFactory.aggregate(
                id: "pi:3001:wait-a", harness: TestHarnessFixtures.pi, state: .waitingInput, reason: "permission_approval",
                cwd: "/Users/dev/Repos/Alpha/sub", workspaceRoot: "/Users/dev/Repos/Alpha",
                title: "Pi Approval Alpha", updatedAt: "2026-12-21T10:00:12.000Z",
                pendingBlockers: [.init(blockerId: "blk-a", kind: "permission_approval", summary: "Approve bash: rm -rf build", toolName: "Bash")]
            ),
            MonitorFixtureFactory.aggregate(
                id: "claude:wait-b", harness: TestHarnessFixtures.claude, state: .waitingInput, reason: "user_question",
                cwd: "/Users/dev/Repos/Beta",
                title: "Claude Question Beta", updatedAt: "2026-12-21T10:00:11.000Z",
                pendingBlockers: [.init(blockerId: "blk-b", kind: "user_question", summary: "Select target database schema", toolName: nil)]
            ),
            MonitorFixtureFactory.aggregate(
                id: "codex:err-a", harness: TestHarnessFixtures.codex, state: .error, reason: "runtime_error",
                cwd: "/Users/dev/Repos/Alpha",
                title: "Codex Crash Alpha", updatedAt: "2026-12-21T10:00:10.000Z",
                errorMessage: "Sandbox network timeout"
            ),
            MonitorFixtureFactory.aggregate(
                id: "agy:fin-a", harness: TestHarnessFixtures.agy, state: .finished, reason: "turn_completed",
                cwd: "/Users/dev/Repos/Gamma",
                title: "AGY Completed Gamma", updatedAt: "2026-12-21T10:00:09.000Z"
            ),
            MonitorFixtureFactory.aggregate(id: "claude:work-1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/Users/dev/Repos/Alpha", title: "Claude Work 1", updatedAt: "2026-12-21T10:00:08.000Z"),
            MonitorFixtureFactory.aggregate(id: "codex:work-2", harness: TestHarnessFixtures.codex, state: .working, cwd: "/Users/dev/Repos/Beta", title: "Codex Work 2", updatedAt: "2026-12-21T10:00:07.000Z"),
            MonitorFixtureFactory.aggregate(id: "agy:work-3", harness: TestHarnessFixtures.agy, state: .working, cwd: "/Users/dev/Repos/Gamma", title: "AGY Work 3", updatedAt: "2026-12-21T10:00:06.000Z"),
            MonitorFixtureFactory.aggregate(id: "pi:3002:work-4", harness: TestHarnessFixtures.pi, state: .working, cwd: "/Users/dev/Repos/Delta", title: "Pi Work 4", updatedAt: "2026-12-21T10:00:05.000Z"),
            MonitorFixtureFactory.aggregate(id: "claude:work-5", harness: TestHarnessFixtures.claude, state: .working, cwd: "/Users/dev/Repos/Epsilon", title: "Claude Work 5", updatedAt: "2026-12-21T10:00:04.000Z"),
            MonitorFixtureFactory.aggregate(id: "codex:idle-1", harness: TestHarnessFixtures.codex, state: .idle, reason: "initialized", cwd: "/Users/dev/Repos/Zeta", title: "Codex Idle 1", updatedAt: "2026-12-21T10:00:03.000Z"),
            MonitorFixtureFactory.aggregate(id: "agy:idle-2", harness: TestHarnessFixtures.agy, state: .idle, reason: "initialized", cwd: "/Users/dev/Repos/Eta", title: "AGY Idle 2", updatedAt: "2026-12-21T10:00:02.000Z"),
            MonitorFixtureFactory.aggregate(id: "claude:stale-1", harness: TestHarnessFixtures.claude, state: .stale, reason: "heartbeat_timeout", cwd: "/Users/dev/Repos/Theta", title: "Claude Stale 1", updatedAt: "2026-12-21T10:00:01.000Z")
        ]

        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-21T10:00:15.000Z", sessions: aggregates))

        let menuSignature = MenuBarStatusSignature(snapshot: store.surfaceSnapshot)
        XCTAssertEqual(menuSignature.errors, 1)
        XCTAssertEqual(menuSignature.pending, 2)
        XCTAssertEqual(menuSignature.running, 5)
        XCTAssertEqual(menuSignature.finished, 1)
        XCTAssertEqual(StatusBarIconSurface.tone(for: menuSignature), .error)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: menuSignature), " 1")
        let tip = StatusBarIconSurface.tooltip(for: menuSignature)
        XCTAssertTrue(tip.contains("1 个异常"))
        XCTAssertTrue(tip.contains("2 个等待回复"))
        XCTAssertTrue(tip.contains("5 个工作中"))

        let popoverParts = popoverSurface.partitionItems()
        XCTAssertEqual(popoverParts.attention.map(\.id), ["pi:3001:wait-a", "claude:wait-b", "codex:err-a", "agy:fin-a"])
        XCTAssertEqual(popoverParts.secondary.count, 8)
        XCTAssertEqual(popoverSurface.visibleItems.count, 12)

        let piWaitItem = try XCTUnwrap(popoverParts.attention.first { $0.id == "pi:3001:wait-a" })
        XCTAssertEqual(piWaitItem.harness, TestHarnessFixtures.pi)
        XCTAssertEqual(piWaitItem.harnessLabel, "Pi")
        XCTAssertEqual(piWaitItem.workspaceName, "Alpha")
        XCTAssertEqual(piWaitItem.workspacePath, "/Users/dev/Repos/Alpha")
        XCTAssertEqual(piWaitItem.state, .waitingInput)
        XCTAssertEqual(piWaitItem.blockingSummary, "Approve bash: rm -rf build")
        XCTAssertEqual(piWaitItem.attentionRank, 1)

        let codexErrItem = try XCTUnwrap(popoverParts.attention.first { $0.id == "codex:err-a" })
        XCTAssertEqual(codexErrItem.harnessLabel, "Codex")
        XCTAssertEqual(codexErrItem.blockingSummary, "Sandbox network timeout")
        XCTAssertEqual(codexErrItem.attentionRank, 3)

        popoverSurface.toggleFilter(.running)
        XCTAssertEqual(popoverSurface.visibleItems.count, 5)
        popoverSurface.toggleFilter(.running)
        XCTAssertEqual(popoverSurface.visibleItems.count, 12)

        XCTAssertEqual(dashboardSurface.items.count, 12)
        XCTAssertEqual(dashboardSurface.attentionItems.count, 4)
        XCTAssertEqual(Set(dashboardSurface.activeHarnesses), Set([TestHarnessFixtures.claude, TestHarnessFixtures.codex, TestHarnessFixtures.agy, TestHarnessFixtures.pi]))

        store.harnessFilter = TestHarnessFixtures.claude
        XCTAssertEqual(dashboardSurface.harnessFilter, TestHarnessFixtures.claude)
        XCTAssertEqual(dashboardSurface.items.map(\.id), ["claude:wait-b", "claude:work-1", "claude:work-5", "claude:stale-1"])
        store.harnessFilter = nil
        XCTAssertNil(dashboardSurface.harnessFilter)

        let alphaProject = try XCTUnwrap(store.allProjects.first { $0.name == "Alpha" })
        store.filter = alphaProject.id
        XCTAssertEqual(dashboardSurface.projectFilter, alphaProject.id)
        XCTAssertEqual(Set(dashboardSurface.items.map(\.id)), Set(["pi:3001:wait-a", "codex:err-a", "claude:work-1"]))
        store.filter = nil
        XCTAssertNil(dashboardSurface.projectFilter)
        XCTAssertEqual(dashboardSurface.items.count, 12)
    }

    @MainActor
    func testDeviceAgnosticDeckSurfaceSnapshotRoundTripsThroughMade90LightingAdapter() async throws {
        let transport = MockMade90HIDTransport.wired(locationID: 0x1499_0000, idPrefix: "fake-made90-wave3b")
        let adapter = Made90LightingAdapter(transport: transport)

        var lighting = AmbientLightingConfig.standard
        lighting.keyMatrixEnabled = true
        lighting.keyMatrixBackgroundColor = "101820"
        var workingRule = lighting.rule(for: .working)
        workingRule.style = .steady
        workingRule.color = "3366FF"
        lighting.setRule(workingRule, for: .working)

        let explicitAccent = DeckColor(r: 0xAA, g: 0x22, b: 0xCC)
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(true)
        )
        XCTAssertTrue(store.edit(.updateLighting(lighting)))
        XCTAssertTrue(store.edit(.nativeAmbient(true)))
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T12:00:00.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(id: "claude:w1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/proj", title: "Work")
            ]
        ))
        store.setKeyIndicators([
            .f12: .state(.waitingInput),
            .escape: .color(explicitAccent)
        ])

        let snap = store.surfaceSnapshot
        XCTAssertEqual(snap.keyMatrixBackgroundColor, DeckColor(r: 0x10, g: 0x18, b: 0x20))
        XCTAssertEqual(snap.keyColors[.f12], DeckColorHex.deckColor(snap.colorHex(for: .waitingInput)))
        XCTAssertEqual(snap.keyColors[.escape], explicitAccent)

        adapter.bind(to: store)
        await adapter.syncAndSendNow()

        let conn = try XCTUnwrap(transport.currentConnection())
        XCTAssertEqual(adapter.snapshot().activeZone, .full)

        let matrixColors = try XCTUnwrap(Made90ReportParser.extractLatestKeyMatrixColors(from: conn.snapshotWrites()))
        XCTAssertEqual(matrixColors[Made90Key.f12.ledIndex], snap.keyColors[.f12]?.made90Color)
        XCTAssertEqual(matrixColors[Made90Key.escape.ledIndex], explicitAccent.made90Color)
        XCTAssertEqual(matrixColors[Made90Key.space.ledIndex], Made90Color(r: 0x10, g: 0x18, b: 0x20))

        let ambientColors = try Made90ReportParser.extractLatestAmbientColors(from: conn.snapshotWrites())
        XCTAssertEqual(ambientColors.count, 201)
        XCTAssertTrue(ambientColors.allSatisfy { $0 == Made90Color(r: 0x33, g: 0x66, b: 0xFF) })

        adapter.stopSynchronously()
    }

    @MainActor
    func testDebouncedPreferenceDraftNormalizesLightingConfigAndPersistsViaDeckStore() throws {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let draft = DebouncedPreferenceDraft(
            initialValue: store.preferences.lighting,
            debounceInterval: .seconds(10),
            normalize: { $0.normalized() },
            onCommit: { [weak store] updated in
                store?.edit(.updateLighting(updated))
            }
        )

        draft.stage { $0.brightness = 5.0 }
        XCTAssertEqual(draft.value.brightness, 1.0, accuracy: 0.0001)
        XCTAssertFalse(draft.isDirty, "Clamped value equals default brightness 1.0 so no write is needed")

        draft.stage { $0.brightness = 0.05 }
        XCTAssertEqual(draft.value.brightness, 0.20, accuracy: 0.0001)
        XCTAssertTrue(draft.isDirty)
        XCTAssertTrue(draft.flush())
        XCTAssertEqual(store.preferences.lighting.brightness, 0.20, accuracy: 0.0001)
    }
}
