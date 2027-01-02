@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import Carbon.HIToolbox
import Combine
import Foundation
import Made90Lighting
import XCTest

private extension DeckHarness {
    static let claude = TestHarnessFixtures.claude
    static let codex = TestHarnessFixtures.codex
}

final class SettingsAndCoreRuntimeIntegrationTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-settings-core-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makePreferencesURL() throws -> URL {
        try makeTempDir().appendingPathComponent("preferences.json")
    }

    // MARK: - Legacy Preference Stripping

    func testLegacyPreferencesWithRemovedCodexKeysDecodeAndStripRetiredKeysOnSave() throws {
        let prefsURL = try makePreferencesURL()
        let legacyJSON = """
        {
          "favorites": ["sess-42"],
          "globalHotkeys": true,
          "menuBarStyle": "statusDot",
          "nativeAmbient": false,
          "nativeCommands": true,
          "nativeKeyboard": true,
          "openWindowOnLaunch": false,
          "projects": [],
          "refreshSeconds": 10
        }
        """
        try Data(legacyJSON.utf8).write(to: prefsURL)

        let store = PreferenceStore(url: prefsURL)
        let loaded = store.load(defaultProject: nil)
        XCTAssertNil(loaded.warning)
        XCTAssertTrue(loaded.value.globalHotkeys)
        XCTAssertEqual(loaded.value.favorites, ["sess-42"])
        XCTAssertEqual(loaded.value.menuBarStyle, .statusDot)
        XCTAssertFalse(loaded.value.openWindowOnLaunch)
        XCTAssertFalse(loaded.value.nativeAmbient)

        let updated = try store.apply(.nativeAmbient(true), to: loaded.value)
        XCTAssertTrue(updated.nativeAmbient)

        let rawSaved = try Data(contentsOf: prefsURL)
        let savedObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: rawSaved) as? [String: Any]
        )
        XCTAssertEqual(savedObject["nativeAmbient"] as? Bool, true)
        XCTAssertNil(savedObject["refreshSeconds"], "Retired refreshSeconds key must be stripped on save")
        XCTAssertNil(savedObject["nativeKeyboard"], "Retired nativeKeyboard key must be stripped on save")
        XCTAssertNil(savedObject["nativeCommands"], "Retired nativeCommands key must be stripped on save")
    }

    func testLegacyPreferencesWithRetiredCommandKeysLoadSilentlyPreserveSettingsAllowWriteBackAndStripOnDisk() throws {
        let prefsURL = try makePreferencesURL()
        let cmdID = "11111111-1111-1111-1111-111111111111"
        let profileID = "22222222-2222-2222-2222-222222222222"
        let legacyJSON = """
        {
          "projects": [{"id": "00000000-0000-0000-0000-000000000001", "path": "/tmp/legacy-project", "name": "legacy-project"}],
          "favorites": ["sess-99"],
          "ambientEnabled": true,
          "globalHotkeys": true,
          "t3IntegrationEnabled": true,
          "notifications": true,
          "colors": {
            "working": "3B82F6",
            "waiting_input": "F59E0B"
          },
          "commands": [
            {"id": "\(cmdID)", "title": "继续执行", "prompt": "Continue working."}
          ],
          "hotkeyBindings": {
            "attentionQueue": {"keyCode": 105, "modifiers": 0},
            "t3Sidebar": {
              "2": {"keyCode": 113, "modifiers": 0}
            },
            "t3Commands": {
              "\(cmdID)": {"keyCode": 107, "modifiers": 0}
            }
          },
          "profiles": [
            {
              "id": "\(profileID)",
              "name": "Focus",
              "ambientEnabled": true,
              "colors": {
                "working": "3B82F6",
                "waiting_input": "F59E0B"
              },
              "lighting": {
                "brightness": 0.72,
                "keyMatrixEnabled": true,
                "keyMatrixBackgroundColor": "101828"
              },
              "menuBarLighting": {
                "brightness": 0.90
              },
              "commands": [
                {"id": "\(cmdID)", "title": "旧指令", "prompt": "Old prompt"}
              ]
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: prefsURL)

        let store = PreferenceStore(url: prefsURL)
        let loaded = store.load(defaultProject: nil)
        XCTAssertNil(loaded.warning, "Legacy preferences with retired command keys must load silently without corrupt-file warning")
        XCTAssertEqual(loaded.value.projects.map(\.path), ["/tmp/legacy-project"])
        XCTAssertEqual(loaded.value.favorites, ["sess-99"])
        XCTAssertTrue(loaded.value.ambientEnabled)
        XCTAssertTrue(loaded.value.globalHotkeys)
        XCTAssertEqual(loaded.value.t3IntegrationEnabled, true)
        XCTAssertEqual(loaded.value.hotkeyBindings.t3Sidebar[2]?.keyCode, 113)
        XCTAssertTrue(loaded.value.notifications)
        XCTAssertEqual(loaded.value.hotkeyBindings.attentionQueue?.keyCode, 105)
        XCTAssertEqual(loaded.value.profiles.map(\.name), ["Focus"])

        let legacyProfile = try XCTUnwrap(loaded.value.profiles.first)

        // Mutate colors, ambientEnabled, keyboard lighting, and menuBarLighting away from the legacy profile,
        // then apply the legacy-decoded profile and verify every surface setting restores and persists cleanly.
        var mutated = try store.apply(.nativeAmbient(true), to: loaded.value)
        mutated = try store.apply(.color(.working, "#000000"), to: mutated)
        mutated = try store.apply(.ambientEnabled(false), to: mutated)
        var alteredLighting = mutated.lighting
        alteredLighting.brightness = 0.25
        alteredLighting.keyMatrixEnabled = false
        mutated = try store.apply(.updateLighting(alteredLighting), to: mutated)
        var alteredMenuBarLighting = mutated.menuBarLighting
        alteredMenuBarLighting.brightness = 0.30
        mutated = try store.apply(.updateMenuBarLighting(alteredMenuBarLighting), to: mutated)
        XCTAssertFalse(legacyProfile.matches(mutated))

        let updated = try store.apply(.applyProfile(legacyProfile.id), to: mutated)
        XCTAssertTrue(updated.nativeAmbient)
        XCTAssertEqual(updated.favorites, ["sess-99"])
        XCTAssertEqual(updated.profiles.map(\.name), ["Focus"])
        XCTAssertEqual(updated.colors[DeckState.working.rawValue], "3B82F6")
        XCTAssertEqual(updated.colors[DeckState.waitingInput.rawValue], "F59E0B")
        XCTAssertTrue(updated.ambientEnabled)
        XCTAssertEqual(updated.lighting.brightness, 0.72, accuracy: 0.001)
        XCTAssertTrue(updated.lighting.keyMatrixEnabled)
        XCTAssertEqual(updated.lighting.keyMatrixBackgroundColor, "101828")
        XCTAssertEqual(updated.menuBarLighting.brightness, 0.90, accuracy: 0.001)
        XCTAssertTrue(legacyProfile.matches(updated))

        let reloaded = store.load(defaultProject: nil)
        XCTAssertNil(reloaded.warning)
        XCTAssertEqual(reloaded.value.menuBarLighting.brightness, 0.90, accuracy: 0.001)
        XCTAssertEqual(reloaded.value.lighting.brightness, 0.72, accuracy: 0.001)

        let rawSaved = try Data(contentsOf: prefsURL)
        let savedObject = try XCTUnwrap(JSONSerialization.jsonObject(with: rawSaved) as? [String: Any])
        XCTAssertEqual(savedObject["nativeAmbient"] as? Bool, true)
        XCTAssertNil(savedObject["commands"], "Retired commands key must be stripped from disk on save")
        let savedHotkeys = try XCTUnwrap(savedObject["hotkeyBindings"] as? [String: Any])
        XCTAssertNil(savedHotkeys["t3Commands"], "Retired hotkeyBindings.t3Commands key must be stripped from disk on save")
        let savedProfiles = try XCTUnwrap(savedObject["profiles"] as? [[String: Any]])
        XCTAssertEqual(savedProfiles.count, 1)
        XCTAssertNil(savedProfiles[0]["commands"], "Retired profiles[].commands key must be stripped from disk on save")
    }

    // MARK: - MADE90 Lighting Adapter & CLI Diagnostics

    @MainActor
    func testMade90LightingAdapterDrivesAmbientWaveformsReleaseNativeLiveMirrorAndSynchronousStop() async throws {
        let clock = SeamTestClock()
        let wiredInterface = Made90HIDInterfaceInfo(
            locationID: 0x1410_0000,
            vendorID: 0x3854,
            productID: 0x0101,
            manufacturer: "MelGeek",
            product: "MADE90 PW-USB",
            transport: "USB",
            usagePage: 0xFF60,
            usage: 0x61,
            maxInputReportSize: 64,
            maxOutputReportSize: 64,
            maxFeatureReportSize: 0
        )
        let descriptor = Made90DeviceDescriptor(
            id: "fake-made90-wired",
            interface: wiredInterface,
            identity: Made90DeviceIdentity(interface: wiredInterface)
        )
        let transport = SeamFakeMade90Transport(devices: [descriptor])
        let adapter = Made90LightingAdapter(
            transport: transport,
            keepaliveInterval: .milliseconds(600),
            nowProvider: clock.now
        )

        let project = DeckProject(path: "/tmp/project")
        let runningSession = DeckSession(
            sessionId: "claude:run-1",
            harness: .claude,
            state: .working,
            title: "Running",
            project: project,
            updatedAt: "2026-12-21T00:00:00Z"
        )

        var currentSource: Made90AmbientSource = .dynamic(sessions: [runningSession], config: .focus)
        var statusLog: [String] = []
        var latestLive: AmbientLiveSnapshot = .inactive
        var windowVisible = true

        adapter.start(
            source: { currentSource },
            status: { statusLog.append($0) },
            live: { latestLive = $0 },
            isWindowVisible: { windowVisible }
        )

        await adapter.syncAndSendNow()
        let firstSnap = adapter.snapshot()
        XCTAssertTrue(firstSnap.connected)
        XCTAssertTrue(firstSnap.active)
        XCTAssertEqual(firstSnap.framesSent, 1)
        XCTAssertEqual(firstSnap.ackTakeoverCount, 1)
        XCTAssertEqual(firstSnap.ackZonesCount, 1)
        XCTAssertEqual(firstSnap.ackFrameCount, 1)
        XCTAssertEqual(firstSnap.writeFailures, 0)
        XCTAssertTrue(firstSnap.message.contains("顶部 201 颗氛围灯已接管"))
        XCTAssertTrue(latestLive.hardwareActive)
        XCTAssertEqual(latestLive.rgb?.count, 201 * 3)

        let connection = try XCTUnwrap(transport.currentConnection())
        let initialWrites = connection.snapshotWrites()
        XCTAssertEqual(initialWrites.count, 14)
        XCTAssertEqual(initialWrites[0], Made90Protocol.takeoverPacket(enabled: true, target: .wired))
        XCTAssertEqual(initialWrites[1], Made90Protocol.setZonesPacket(zone: .ambientOnly, target: .wired))
        XCTAssertTrue(initialWrites.dropFirst(2).allSatisfy { $0[1] == Made90Protocol.cmdRGBChunk })

        windowVisible = false
        clock.advance(by: .milliseconds(250))
        await adapter.syncAndSendNow()
        XCTAssertEqual(adapter.snapshot().framesSent, 2)
        XCTAssertTrue(latestLive.hardwareActive)
        XCTAssertNil(latestLive.rgb)

        windowVisible = true
        currentSource = .dynamic(sessions: [], config: .focus)
        clock.advance(by: .milliseconds(250))
        await adapter.syncAndSendNow()
        let releasedSnap = adapter.snapshot()
        XCTAssertTrue(releasedSnap.connected)
        XCTAssertFalse(releasedSnap.active)
        XCTAssertFalse(latestLive.hardwareActive)
        XCTAssertNil(latestLive.rgb)
        XCTAssertEqual(connection.snapshotWrites().last, Made90Protocol.takeoverPacket(enabled: false, target: .wired))

        currentSource = .solid("112233")
        clock.advance(by: .milliseconds(100))
        await adapter.syncAndSendNow()
        XCTAssertTrue(adapter.snapshot().active)
        XCTAssertEqual(adapter.snapshot().framesSent, 3)
        XCTAssertEqual(latestLive.rgb?.count, 201 * 3)
        XCTAssertEqual(Array(latestLive.rgb?.prefix(3) ?? []), [0x11, 0x22, 0x33])

        clock.advance(by: .milliseconds(650))
        await adapter.syncAndSendNow()
        XCTAssertEqual(adapter.snapshot().framesSent, 4, "Stationary frame must refresh once keepalive window elapses")

        adapter.stopSynchronously(timeoutMilliseconds: 400)
        XCTAssertTrue(connection.closedState())
        XCTAssertEqual(connection.snapshotWrites().last, Made90Protocol.takeoverPacket(enabled: false, target: .wired))
        XCTAssertFalse(statusLog.isEmpty)
    }

    @MainActor
    func testCLIDiagnosticsAndAmbientSelfCheckUseMade90LightingAndRejectRemovedCodexFlags() async throws {
        XCTAssertEqual(AgentDeckCLI.parseAction(arguments: ["AgentDeck"]), .launchApp(.init()))
        XCTAssertEqual(
            AgentDeckCLI.parseAction(arguments: ["AgentDeck", "--project", "/tmp/demo"]),
            .launchApp(.init(projectPath: "/tmp/demo"))
        )
        XCTAssertEqual(AgentDeckCLI.parseAction(arguments: ["AgentDeck", "--made90-doctor"]), .made90Doctor)
        XCTAssertEqual(AgentDeckCLI.parseAction(arguments: ["AgentDeck", "--list-hid"]), .listHID)
        XCTAssertEqual(
            AgentDeckCLI.parseAction(arguments: ["AgentDeck", "--made90-ambient-check", "--seconds", "10"]),
            .ambientCheck(try XCTUnwrap(Made90AmbientCheck.Options(arguments: ["--made90-ambient-check", "--seconds", "10"])))
        )
        XCTAssertNil(Made90AmbientCheck.Options(arguments: ["--made90-ambient-check", "--seconds", "0"]))
        XCTAssertNil(Made90AmbientCheck.Options(arguments: ["--made90-ambient-check", "--seconds", "25"]))

        for retired in [
            ["AgentDeck", "--made90-check"],
            ["AgentDeck", "--replay-codex-reports", "scenario.json", "--project", "/tmp/p"],
            ["AgentDeck", "--replay-signals", "trace.json", "--project", "/tmp/p"]
        ] {
            if case .invalidUsage = AgentDeckCLI.parseAction(arguments: retired) {
                // Expected rejection without launching NSApplication
            } else {
                XCTFail("Retired flag \(retired) must be rejected instead of launching NSApplication")
            }
        }

        let interfaces = [
            Made90HIDInterfaceInfo(
                locationID: 1,
                vendorID: 0x303A,
                productID: 0x8360,
                manufacturer: "Work Louder",
                product: "Codex Micro",
                transport: "USB",
                usagePage: 0xFF60,
                usage: 0x61,
                maxInputReportSize: 64,
                maxOutputReportSize: 64,
                maxFeatureReportSize: 0
            ),
            Made90HIDInterfaceInfo(
                locationID: 2,
                vendorID: 0x3854,
                productID: 0x0303,
                manufacturer: "MelGeek",
                product: "MADE90 PW-2.4G",
                transport: "USB",
                usagePage: 0xFF60,
                usage: 0x61,
                maxInputReportSize: 64,
                maxOutputReportSize: 64,
                maxFeatureReportSize: 0
            )
        ]
        let doctorData = try Made90HIDDiagnostics.diagnoseJSON(interfaces: interfaces)
        let report = try JSONDecoder().decode(Made90DiagnosticReport.self, from: doctorData)
        XCTAssertEqual(report.openedDevices, 0)
        XCTAssertEqual(report.candidateCount, 1)
        XCTAssertEqual(report.interfaces.first { $0.matches }?.target, .wireless24G)

        let wirelessInterface = interfaces[1]
        let descriptor = Made90DeviceDescriptor(
            id: "fake-24g",
            interface: wirelessInterface,
            identity: Made90DeviceIdentity(interface: wirelessInterface)
        )
        let checkClock = SeamTestClock()
        let transport = SeamFakeMade90Transport(devices: [descriptor])
        let options = try XCTUnwrap(Made90AmbientCheck.Options(arguments: ["--made90-ambient-check", "--seconds", "4"]))
        let exitCode = await Made90AmbientCheck.run(
            options,
            transport: transport,
            nowProvider: checkClock.now,
            stepSleep: { checkClock.advance(by: $0) }
        )
        XCTAssertEqual(exitCode, 0)
        let conn = try XCTUnwrap(transport.currentConnection())
        XCTAssertTrue(conn.closedState())
        XCTAssertEqual(conn.snapshotWrites().count, 51)
        XCTAssertEqual(conn.snapshotWrites().last, Made90Protocol.takeoverPacket(enabled: false, target: .wireless24G))
    }

    // MARK: - Store Snapshot Churn, Surface Memoization & Discovery Generation Guards

    @MainActor
    func testNoOpSnapshotDoesNotPublishLastRefreshChurn() throws {
        let prefsURL = try makePreferencesURL()
        let store = DeckStore(
            persistence: PreferenceStore(url: prefsURL),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        store.isWindowVisible = { true }

        let initialSnapshot = MonitorSnapshot(
            capturedAt: "2026-12-25T05:00:00Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "claude:steady",
                    harness: .claude,
                    state: .working,
                    cwd: "/tmp/repo-steady",
                    title: "Steady Thread"
                )
            ]
        )

        XCTAssertNil(store.lastRefresh)
        store.ingestSnapshot(initialSnapshot)
        let firstRefresh = try XCTUnwrap(store.lastRefresh)

        var objectChanges = 0
        var lastRefreshChanges = 0
        let cancellable1 = store.objectWillChange.sink { _ in objectChanges += 1 }
        let cancellable2 = store.$lastRefresh.dropFirst().sink { _ in lastRefreshChanges += 1 }
        defer {
            cancellable1.cancel()
            cancellable2.cancel()
        }

        for _ in 0..<5 {
            store.ingestSnapshot(initialSnapshot)
        }
        XCTAssertEqual(store.lastRefresh, firstRefresh)
        XCTAssertEqual(lastRefreshChanges, 0)
        XCTAssertEqual(objectChanges, 0)

        let changedSnapshot = MonitorSnapshot(
            capturedAt: "2026-12-25T05:00:05Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "claude:steady",
                    harness: .claude,
                    state: .waitingInput,
                    cwd: "/tmp/repo-steady",
                    title: "Steady Thread"
                )
            ]
        )
        store.ingestSnapshot(changedSnapshot)
        XCTAssertEqual(lastRefreshChanges, 1)
        XCTAssertGreaterThan(objectChanges, 0)
        XCTAssertNotNil(store.lastRefresh)
    }

    @MainActor
    func testPrecomputedSnapshotAnchorsFavoritesAndDashboardSurfaceMemoization() throws {
        @MainActor
        final class SpyDisplaySurface: DisplaySurface {
            let surfaceID: String
            private(set) var snapshots: [DeckSurfaceSnapshot] = []
            init(surfaceID: String) { self.surfaceID = surfaceID }
            func render(snapshot: DeckSurfaceSnapshot) { snapshots.append(snapshot) }
        }

        let dir = try makeTempDir()
        let repoA = dir.appendingPathComponent("repo-alpha", isDirectory: true)
        let repoB = dir.appendingPathComponent("repo-beta", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)

        let prefsURL = dir.appendingPathComponent("preferences.json")
        let workspaceAnchor = DeckAnchor(
            label: "Alpha",
            target: .workspace(path: repoA.path, preferredHost: .t3),
            indicatorKey: .numpad1
        )
        let pinnedAnchor = DeckAnchor(
            label: "Pinned",
            target: .session(sessionId: "claude:a", titleHint: "Alpha Session"),
            indicatorKey: .numpad2
        )

        var initialPrefs = DeckPreferences(projects: [DeckProject(path: repoA.path), DeckProject(path: repoB.path)])
        initialPrefs.anchors = [workspaceAnchor, pinnedAnchor]
        initialPrefs.favorites = ["claude:a"]
        try JSONEncoder().encode(initialPrefs).write(to: prefsURL)

        let store = DeckStore(
            persistence: PreferenceStore(url: prefsURL),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let spySurface = SpyDisplaySurface(surfaceID: "spy-menubar")
        store.registerSurface(spySurface)
        let rendersAfterRegister = spySurface.snapshots.count

        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-25T05:10:00Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "claude:a",
                    harness: .claude,
                    state: .working,
                    cwd: repoA.path,
                    title: "Alpha Session"
                ),
                MonitorFixtureFactory.aggregate(
                    id: "codex:b",
                    harness: .codex,
                    state: .waitingInput,
                    cwd: repoB.path,
                    title: "Beta Session"
                )
            ]
        )
        store.ingestSnapshot(snapshot)

        let surfaceSnap = store.surfaceSnapshot
        XCTAssertEqual(surfaceSnap.anchorLabelsBySessionID["claude:a"], ["Alpha", "Pinned"])
        XCTAssertNil(surfaceSnap.anchorLabelsBySessionID["codex:b"])
        XCTAssertEqual(surfaceSnap.favoriteSessionIDs, ["claude:a"])
        XCTAssertEqual(surfaceSnap.attentionRankMap, ["codex:b": 1])
        XCTAssertEqual(surfaceSnap.keyIndicators[.numpad1], .state(.working))
        XCTAssertEqual(surfaceSnap.keyIndicators[.numpad2], .state(.working))

        let itemA = try XCTUnwrap(surfaceSnap.projectedItems.first(where: { $0.id == "claude:a" }))
        let itemB = try XCTUnwrap(surfaceSnap.projectedItems.first(where: { $0.id == "codex:b" }))
        XCTAssertEqual(itemA.anchorLabels, ["Alpha", "Pinned"])
        XCTAssertTrue(itemA.isFavorite)
        XCTAssertNil(itemA.attentionRank)
        XCTAssertEqual(itemB.anchorLabels, [])
        XCTAssertFalse(itemB.isFavorite)
        XCTAssertEqual(itemB.attentionRank, 1)
        XCTAssertEqual(surfaceSnap.projectedAttentionItems, [itemB])

        XCTAssertEqual(store.dashboardSurface.items, surfaceSnap.projectedItems)
        XCTAssertEqual(store.dashboardSurface.attentionItems, [itemB])

        let rendersBeforeFilter = spySurface.snapshots.count
        XCTAssertGreaterThan(rendersBeforeFilter, rendersAfterRegister)

        store.setHarnessFilter(.codex)
        XCTAssertEqual(store.dashboardSurface.items, [itemB])
        XCTAssertEqual(store.dashboardSurface.attentionItems, [itemB])
        XCTAssertEqual(spySurface.snapshots.count, rendersBeforeFilter, "Filter-only changes must not rebroadcast DeckSurfaceSnapshot")

        store.setHarnessFilter(nil)
        XCTAssertEqual(store.dashboardSurface.items, surfaceSnap.projectedItems)

        store.toggleFavorite(itemB.session)
        XCTAssertTrue(store.surfaceSnapshot.favoriteSessionIDs.contains("codex:b"))
        XCTAssertEqual(store.dashboardSurface.items.first(where: { $0.id == "codex:b" })?.isFavorite, true)
        XCTAssertGreaterThan(spySurface.snapshots.count, rendersBeforeFilter)

        let rendersBeforeMenuStyle = spySurface.snapshots.count
        XCTAssertTrue(store.edit(.menuBarLightEnabled(true)))
        XCTAssertEqual(spySurface.snapshots.count, rendersBeforeMenuStyle + 1)
        XCTAssertEqual(spySurface.snapshots.last?.menuBarLightEnabled, true)

        XCTAssertTrue(store.edit(.menuBarIconEnabled(false)))
        XCTAssertEqual(spySurface.snapshots.count, rendersBeforeMenuStyle + 2)
        XCTAssertEqual(spySurface.snapshots.last?.menuBarIconEnabled, false)

        let target = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["disp-a"], displayNames: ["disp-a": "Studio Display"])
        XCTAssertTrue(store.edit(.menuBarLightDisplayTarget(target)))
        XCTAssertEqual(spySurface.snapshots.count, rendersBeforeMenuStyle + 3)
        XCTAssertEqual(spySurface.snapshots.last?.menuBarLightDisplayTarget, target)

        var customMenuBarLighting = store.preferences.menuBarLighting
        customMenuBarLighting.brightness = 0.55
        XCTAssertTrue(store.edit(.updateMenuBarLighting(customMenuBarLighting)))
        XCTAssertEqual(spySurface.snapshots.count, rendersBeforeMenuStyle + 4)
        XCTAssertEqual(spySurface.snapshots.last?.menuBarLighting.brightness, 0.55)
    }

    @MainActor
    func testRefreshDiscoveredProjectsIgnoresOutOfOrderAndStopMonitoringCancelsInFlight() async throws {
        actor AsyncProjectRefreshGate {
            private var callCounter = 0
            private var arrivalWaiters: [Int: CheckedContinuation<Int, Never>] = [:]
            private var arrivedCalls: Set<Int> = []
            private var batchContinuations: [Int: CheckedContinuation<[DeckProject], Never>] = [:]
            private var cancelledCalls: Set<Int> = []
            private var cancellationWaiters: [Int: CheckedContinuation<Bool, Never>] = [:]

            func nextBatch() async -> [DeckProject] {
                callCounter += 1
                let myCall = callCounter
                arrivedCalls.insert(myCall)
                if let waiter = arrivalWaiters.removeValue(forKey: myCall) {
                    waiter.resume(returning: myCall)
                }
                return await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        batchContinuations[myCall] = continuation
                    }
                } onCancel: {
                    Task { await self.markCancelled(callNumber: myCall) }
                }
            }

            private func markCancelled(callNumber: Int) {
                cancelledCalls.insert(callNumber)
                if let waiter = cancellationWaiters.removeValue(forKey: callNumber) {
                    waiter.resume(returning: true)
                }
            }

            func waitForArrival(callNumber: Int) async -> Int {
                if arrivedCalls.contains(callNumber) {
                    return callNumber
                }
                return await withCheckedContinuation { continuation in
                    arrivalWaiters[callNumber] = continuation
                }
            }

            func waitForCancellation(callNumber: Int) async -> Bool {
                if cancelledCalls.contains(callNumber) {
                    return true
                }
                return await withCheckedContinuation { continuation in
                    cancellationWaiters[callNumber] = continuation
                }
            }

            func resume(callNumber: Int, with projects: [DeckProject]) {
                if let cont = batchContinuations.removeValue(forKey: callNumber) {
                    cont.resume(returning: projects)
                }
            }
        }

        let prefsURL = try makePreferencesURL()
        let store = DeckStore(
            persistence: PreferenceStore(url: prefsURL),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        XCTAssertTrue(store.edit(.watchAllT3Projects(true)))

        let staleProject = DeckProject(path: "/tmp/stale-project")
        let freshProject = DeckProject(path: "/tmp/fresh-project")

        let gate = AsyncProjectRefreshGate()
        store.discoverProjectsOverride = {
            await gate.nextBatch()
        }

        let call1 = Task { @MainActor in
            await store.refreshDiscoveredProjects()
        }
        let call1Index = await gate.waitForArrival(callNumber: 1)
        XCTAssertEqual(call1Index, 1)

        let call2 = Task { @MainActor in
            await store.refreshDiscoveredProjects()
        }
        _ = await gate.waitForArrival(callNumber: 2)
        await gate.resume(callNumber: 2, with: [freshProject])
        await call2.value
        XCTAssertEqual(store.discoveredProjects, [freshProject])

        await gate.resume(callNumber: 1, with: [staleProject])
        await call1.value
        XCTAssertEqual(store.discoveredProjects, [freshProject])

        let postStopProject = DeckProject(path: "/tmp/post-stop-project")
        store.startMonitoring()
        _ = await gate.waitForArrival(callNumber: 3)
        store.stopMonitoring(synchronously: false)
        let wasCancelled = await gate.waitForCancellation(callNumber: 3)
        XCTAssertTrue(wasCancelled)
        await gate.resume(callNumber: 3, with: [postStopProject])
        await Task.yield()
        XCTAssertEqual(store.discoveredProjects, [freshProject])
    }

    // MARK: - Hotkey Deferral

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
            store: fixture.store,
            permissions: fixture.permissions,
            hotkeyCenter: fixture.hotkeys,
            harnessOnboarding: fixture.onboarding,
            updater: fixture.updater,
            screenInventory: ScreenInventoryMonitor(),
            navigation: fixture.navigation,
            loginManager: fixture.login,
            presentWindow: OnboardingSettingsTestFactories.offscreenSettingsWindowPresenter
        )
        var dispatches = 0
        fixture.hotkeys.onSummonQuickSwitcher = { dispatches += 1 }
        fixture.hotkeys.onToggleDashboard = { dispatches += 1 }
        fixture.hotkeys.sync()
        let trigger = fixture.navigation.focusSearchTrigger
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertTrue(backend.simulatePress(paneKey))
        XCTAssertEqual(controller.currentPane, .profiles)
        XCTAssertTrue(backend.simulatePress(searchKey))
        XCTAssertNotEqual(fixture.navigation.focusSearchTrigger, trigger)
        XCTAssertEqual(dispatches, 0)
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        XCTAssertTrue(backend.simulatePress(paneKey))
        XCTAssertTrue(backend.simulatePress(searchKey))
        XCTAssertEqual(dispatches, 2)
    }
}
