@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import Carbon.HIToolbox
import Combine
import Darwin
import Foundation
import Made90Lighting
import SwiftUI
import XCTest

private final class WorkflowMutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) { self.current = start }
    func now() -> Date { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private final class WorkflowAtomicBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ initial: T) { self.value = initial }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
    @discardableResult
    func mutate<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

private final class TrackingDismissMonitorBackend: DismissMonitorBackend, @unchecked Sendable {
    private final class HandleToken: NSObject {
        let id: Int
        let kind: String
        init(id: Int, kind: String) { self.id = id; self.kind = kind }
    }

    private let lock = NSLock()
    private var nextID = 0
    private var globalHandlers: [Int: (NSEvent) -> Void] = [:]
    private var localHandlers: [Int: @MainActor (NSEvent) -> NSEvent?] = [:]
    private var workspaceHandlers: [Int: @Sendable (pid_t?) -> Void] = [:]

    private(set) var removedEventMonitorIDs: [Int] = []
    private(set) var removedWorkspaceObserverIDs: [Int] = []

    var totalActiveCount: Int { lock.withLock { globalHandlers.count + localHandlers.count + workspaceHandlers.count } }

    func addGlobalMonitor(matching mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> Void) -> Any? {
        lock.withLock { nextID += 1; let id = nextID; globalHandlers[id] = handler; return HandleToken(id: id, kind: "global") }
    }

    @MainActor
    func addLocalMonitor(matching mask: NSEvent.EventTypeMask, handler: @escaping @MainActor (NSEvent) -> NSEvent?) -> Any? {
        lock.withLock { nextID += 1; let id = nextID; localHandlers[id] = handler; return HandleToken(id: id, kind: "local") }
    }

    func removeEventMonitor(_ monitor: Any) {
        guard let token = monitor as? HandleToken else { return }
        lock.withLock {
            removedEventMonitorIDs.append(token.id)
            globalHandlers.removeValue(forKey: token.id)
            localHandlers.removeValue(forKey: token.id)
        }
    }

    func addWorkspaceActivationObserver(handler: @escaping @Sendable (_ activatedProcessIdentifier: pid_t?) -> Void) -> NSObjectProtocol {
        lock.withLock { nextID += 1; let id = nextID; workspaceHandlers[id] = handler; return HandleToken(id: id, kind: "workspace") }
    }

    func removeWorkspaceObserver(_ observer: NSObjectProtocol) {
        guard let token = observer as? HandleToken else { return }
        lock.withLock {
            removedWorkspaceObserverIDs.append(token.id)
            workspaceHandlers.removeValue(forKey: token.id)
        }
    }

    @MainActor
    func triggerGlobalMouseDown() {
        let handlers = lock.withLock { Array(globalHandlers.values) }
        guard let event = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
        for handler in handlers { handler(event) }
    }

    @MainActor
    func triggerLocalKeyDown(keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) -> NSEvent? {
        let handlers = lock.withLock { Array(localHandlers.values) }
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode) else { return nil }
        var current: NSEvent? = event
        for handler in handlers {
            guard let next = current else { break }
            current = handler(next)
        }
        return current
    }

    func triggerWorkspaceActivation(pid: pid_t?) {
        let handlers = lock.withLock { Array(workspaceHandlers.values) }
        for handler in handlers { handler(pid) }
    }
}

final class DeckStoreWorkflowIntegrationTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(prefix: String = "agentdeck-int-wf") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    @MainActor
    private func commandStore(in dir: URL, performer: RecordingHostActionPerformer) -> DeckStore {
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: PreferenceStore(url: dir.appendingPathComponent("preferences.json"), writeMode: .asynchronous),
            defaultProject: dir.path,
            hostResolver: StaticMapHostResolver(hosts: [
                "claude:alpha": .t3(.init(threadId: "thread-A", workspaceRoot: dir.path)),
                "codex:beta": .t3(.init(threadId: "thread-B", workspaceRoot: dir.path))
            ]),
            hostRouter: RecordingInteractiveHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            actionPerformers: [performer]
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T12:10:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:alpha", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: dir.path, title: "Alpha"),
                DashboardHostTestHelpers.aggregate(id: "codex:beta", harness: TestHarnessFixtures.codex, state: .working, cwd: dir.path, title: "Beta")
            ]
        ))
        store.selectSession("claude:alpha", acknowledge: false)
        return store
    }

    // MARK: - 1. Slice & Surface Reactivity Parity (from InteractiveFunctionalTests)

    @MainActor
    func testEveryDeckStoreMutationFiresExactSlicesAndSurfaces() async throws {
        let dir = try makeTempDir(prefix: "e2e-j1")
        let repoA = dir.appendingPathComponent("alpha", isDirectory: true)
        let repoB = dir.appendingPathComponent("beta", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)

        let projA = DeckProject(path: repoA.path)
        let projB = DeckProject(path: repoB.path)
        let appsDir = dir.appendingPathComponent("Apps", isDirectory: true)
        let fakeT3App = appsDir.appendingPathComponent("T3 Code.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeT3App, withIntermediateDirectories: true)

        let stream = RecordingMonitorStream()
        let router = RecordingInteractiveHostRouter()
        let performer = RecordingHostActionPerformer(hostKind: .t3, isAvailable: true)
        let t3System = MutableT3SystemBackend(appBundleURL: fakeT3App)
        let t3Host = T3HostAdapter(
            homeDirectory: dir.path, environment: [:],
            userdataDirectoryPath: dir.appendingPathComponent("t3-ud").path,
            stateDatabasePath: dir.appendingPathComponent("t3-ud/statev2.sqlite").path,
            executable: "/nonexistent/t3", applicationDirectories: [appsDir.path],
            cliSearchPaths: [], system: t3System
        )
        let resolver = ThreadTrackingHostResolver { [repoA, repoB] snapshot, t3Enabled in
            var map: [String: DeckHost] = [:]
            var persistent = Set<String>()
            for agg in snapshot.sessions {
                if agg.sessionId == "claude:a1" && t3Enabled {
                    map[agg.sessionId] = .t3(T3ThreadIdentity(threadId: "t3-a1", workspaceRoot: repoA.path, environmentId: "env-1"))
                    persistent.insert(agg.sessionId)
                } else if agg.sessionId == "codex:b1" {
                    map[agg.sessionId] = .codexDesktop(nativeSessionId: "b1", workspacePath: repoB.path)
                } else {
                    map[agg.sessionId] = .cursor(workspacePath: repoA.path)
                }
            }
            return ResolvedSnapshotHosts(hostsBySessionID: map, persistentHostSessionIDs: persistent)
        }

        let store = DeckStore(
            monitor: stream, t3Host: t3Host,
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [projA, projB])),
            defaultProject: nil, hostResolver: resolver, hostRouter: router,
            readStateStore: InMemorySessionReadStateStore(), actionPerformers: [performer]
        )

        let popover = PopoverInteractionModel()
        store.registerSurface(popover)
        let switcher = QuickSwitcherModel(store: store)

        var prefsCount = 0; var gateCount = 0; var bannerCount = 0; var monitorCount = 0
        var dashCount = 0; var popoverCount = 0; var switcherCount = 0
        var ambientStatusCount = 0; var ambientFrameCount = 0
        var cancellables: Set<AnyCancellable> = []

        store.preferencesSlice.objectWillChange.sink { _ in prefsCount += 1 }.store(in: &cancellables)
        store.commandGateSlice.objectWillChange.sink { _ in gateCount += 1 }.store(in: &cancellables)
        store.feedbackBannerSlice.objectWillChange.sink { _ in bannerCount += 1 }.store(in: &cancellables)
        store.monitorStatusSlice.objectWillChange.sink { _ in monitorCount += 1 }.store(in: &cancellables)
        store.dashboardSurface.objectWillChange.sink { _ in dashCount += 1 }.store(in: &cancellables)
        popover.objectWillChange.sink { _ in popoverCount += 1 }.store(in: &cancellables)
        switcher.objectWillChange.sink { _ in switcherCount += 1 }.store(in: &cancellables)
        store.ambientLive.objectWillChange.sink { _ in ambientStatusCount += 1 }.store(in: &cancellables)
        store.ambientLive.frame.objectWillChange.sink { _ in ambientFrameCount += 1 }.store(in: &cancellables)

        func resetCounts() {
            prefsCount = 0; gateCount = 0; bannerCount = 0; monitorCount = 0
            dashCount = 0; popoverCount = 0; switcherCount = 0
            ambientStatusCount = 0; ambientFrameCount = 0
        }

        store.startMonitoring()
        XCTAssertEqual(store.monitorStatusSlice.connectionState, .connecting)
        XCTAssertGreaterThan(monitorCount, 0)
        resetCounts()

        stream.yield(.connected)
        await DashboardHostTestHelpers.waitUntil { store.monitorStatusSlice.isMonitorConnected }
        XCTAssertEqual(store.monitorStatusSlice.connectionState, .connected)
        XCTAssertGreaterThan(monitorCount, 0)
        XCTAssertGreaterThan(dashCount, 0)
        XCTAssertEqual(prefsCount, 0)
        resetCounts()

        let snap1 = MonitorSnapshot(
            capturedAt: "2026-12-25T14:00:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:a1", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repoA.path, title: "Alpha T3", updatedAt: "2026-12-25T14:00:00.000Z"),
                DashboardHostTestHelpers.aggregate(id: "codex:b1", harness: TestHarnessFixtures.codex, state: .working, cwd: repoB.path, title: "Beta Codex", updatedAt: "2026-12-25T13:59:00.000Z")
            ]
        )
        store.ingestSnapshot(snap1)
        XCTAssertGreaterThan(dashCount, 0)
        XCTAssertGreaterThan(popoverCount, 0)
        XCTAssertGreaterThan(switcherCount, 0)
        XCTAssertNotNil(store.monitorStatusSlice.lastRefresh)
        XCTAssertGreaterThan(monitorCount, 0)
        XCTAssertTrue(store.commandGateSlice.canUseQuickCommandsOnSelection)
        XCTAssertGreaterThan(gateCount, 0)
        XCTAssertEqual(prefsCount, 0)
        XCTAssertEqual(bannerCount, 0)
        resetCounts()

        store.filter = projB.id
        XCTAssertGreaterThan(dashCount, 0)
        XCTAssertEqual(store.dashboardSurface.visibleSessions.map(\.id), ["codex:b1"])
        XCTAssertFalse(store.commandGateSlice.canUseQuickCommandsOnSelection)
        XCTAssertGreaterThan(gateCount, 0)
        XCTAssertEqual(prefsCount, 0)
        XCTAssertEqual(bannerCount, 0)
        XCTAssertEqual(monitorCount, 0)
        resetCounts()

        store.filter = nil
        store.hostFilter = .t3
        XCTAssertEqual(store.dashboardSurface.visibleSessions.map(\.id), ["t3:t3-a1"])
        XCTAssertGreaterThan(dashCount, 0)
        resetCounts()

        store.hostFilter = nil
        store.harnessFilter = TestHarnessFixtures.codex
        XCTAssertEqual(store.dashboardSurface.visibleSessions.map(\.id), ["codex:b1"])
        XCTAssertGreaterThan(dashCount, 0)
        store.harnessFilter = nil
        store.selectSession("t3:t3-a1", acknowledge: false)
        XCTAssertEqual(store.dashboardSurface.selectedSessionID, "t3:t3-a1")
        resetCounts()

        XCTAssertTrue(store.edit(.notifications(true)))
        XCTAssertGreaterThan(prefsCount, 0)
        XCTAssertEqual(gateCount, 0)
        XCTAssertEqual(bannerCount, 0)
        XCTAssertEqual(monitorCount, 0)
        resetCounts()

        store.toggleFavorite(try XCTUnwrap(store.sessions.first(where: { $0.id == "codex:b1" })))
        XCTAssertGreaterThan(prefsCount, 0)
        XCTAssertGreaterThan(dashCount, 0)
        XCTAssertGreaterThan(popoverCount, 0)
        XCTAssertTrue(store.dashboardSurface.items.first(where: { $0.id == "codex:b1" })?.isFavorite == true)
        resetCounts()

        let anchor = DeckAnchor(label: "AlphaPin", target: .workspace(path: repoA.path, preferredHost: .t3), indicatorKey: .numpad1)
        XCTAssertTrue(store.edit(.upsertAnchor(anchor)))
        XCTAssertGreaterThan(prefsCount, 0)
        XCTAssertGreaterThan(dashCount, 0)
        XCTAssertGreaterThan(switcherCount, 0)
        XCTAssertEqual(store.dashboardSurface.items.first(where: { $0.id == "t3:t3-a1" })?.anchorLabels, ["AlphaPin"])
        XCTAssertEqual(switcher.results.first(where: { $0.id == "t3:t3-a1" })?.matchingAnchors.map(\.label), ["AlphaPin"])
        resetCounts()

        store.selectSession("t3:t3-a1", acknowledge: false)
        resetCounts()
        store.prepareSend("Run smoke check")
        XCTAssertNotNil(store.commandGateSlice.intent)
        XCTAssertGreaterThan(gateCount, 0)
        XCTAssertEqual(prefsCount, 0)
        XCTAssertEqual(monitorCount, 0)
        resetCounts()

        store.cancelIntent()
        XCTAssertNil(store.commandGateSlice.intent)
        XCTAssertGreaterThan(gateCount, 0)
        resetCounts()

        store.prepareSend("Execute verified check")
        let pending = try XCTUnwrap(store.commandGateSlice.intent)
        store.confirm(pending)
        await DashboardHostTestHelpers.waitUntil { !store.commandGateSlice.isSending && !store.commandGateSlice.recentActions.isEmpty }
        XCTAssertEqual(performer.snapshotPerformedIntents().count, 1)
        XCTAssertEqual(store.commandGateSlice.recentActions.first?.succeeded, true)
        XCTAssertEqual(store.feedbackBannerSlice.message, "操作已发送。")
        XCTAssertGreaterThan(gateCount, 0)
        XCTAssertGreaterThan(bannerCount, 0)
        resetCounts()

        store.message = "Banner A"
        XCTAssertEqual(store.feedbackBannerSlice.message, "Banner A")
        store.hotkeyMessage = "Hotkey B"
        XCTAssertEqual(store.feedbackBannerSlice.hotkeyMessage, "Hotkey B")
        store.ambientMessage = "Ambient C"
        XCTAssertEqual(store.feedbackBannerSlice.ambientMessage, "Ambient C")
        XCTAssertGreaterThanOrEqual(bannerCount, 3)
        XCTAssertEqual(prefsCount, 0)
        XCTAssertEqual(gateCount, 0)
        XCTAssertEqual(monitorCount, 0)
        resetCounts()

        let discoveredDir = dir.appendingPathComponent("discovered-t3", isDirectory: true)
        try FileManager.default.createDirectory(at: discoveredDir, withIntermediateDirectories: true)
        let discoveredProj = DeckProject(path: discoveredDir.path)
        store.discoverProjectsOverride = { [discoveredProj] }
        await store.refreshDiscoveredProjects()
        XCTAssertEqual(store.preferencesSlice.discoveredProjects, [discoveredProj])
        XCTAssertGreaterThan(prefsCount, 0)
        XCTAssertTrue(store.allProjects.contains(where: { $0.path == discoveredProj.path }))
        resetCounts()

        store.hostFilter = .t3
        store.prepareSend("Should cancel on T3 disable")
        XCTAssertNotNil(store.commandGateSlice.intent)
        resetCounts()

        try FileManager.default.removeItem(at: fakeT3App)
        performer.setAvailable(false)
        await store.refreshT3AvailabilityAsync()
        XCTAssertFalse(store.preferencesSlice.t3Available)
        XCTAssertFalse(store.preferencesSlice.isT3Enabled)
        XCTAssertFalse(store.preferencesSlice.availableHosts.contains(.t3))
        XCTAssertNil(store.commandGateSlice.intent)
        XCTAssertFalse(store.commandGateSlice.enabledActionHosts.contains(.t3))
        XCTAssertNil(store.dashboardSurface.hostFilter)
        XCTAssertGreaterThan(prefsCount, 0)
        XCTAssertGreaterThan(gateCount, 0)
        XCTAssertGreaterThan(dashCount, 0)
        resetCounts()

        try FileManager.default.createDirectory(at: fakeT3App, withIntermediateDirectories: true)
        performer.setAvailable(true)
        await store.refreshT3AvailabilityAsync()
        XCTAssertTrue(store.preferencesSlice.t3Available)
        XCTAssertTrue(store.preferencesSlice.isT3Enabled)
        XCTAssertTrue(store.preferencesSlice.availableHosts.contains(.t3))
        XCTAssertGreaterThan(prefsCount, 0)
        resetCounts()

        stream.yield(.disconnected(reason: "agent-monitor socket lost"))
        await DashboardHostTestHelpers.waitUntil { store.monitorStatusSlice.monitorError != nil }
        XCTAssertEqual(store.monitorStatusSlice.connectionState, .error("agent-monitor socket lost"))
        XCTAssertEqual(store.monitorStatusSlice.errors, ["agent-monitor socket lost"])
        XCTAssertGreaterThan(monitorCount, 0)
        resetCounts()

        XCTAssertTrue(store.edit(.nativeAmbient(true)))
        resetCounts()

        let rgbFrame0 = Array(repeating: UInt8(10), count: 201 * 3)
        store.ambientLive.update(AmbientLiveSnapshot(rgb: rgbFrame0, label: "工作中", hardwareActive: true))
        XCTAssertEqual(ambientStatusCount, 1)
        XCTAssertEqual(ambientFrameCount, 1)
        XCTAssertTrue(store.surfaceSnapshot.ambientHardwareActive)
        XCTAssertGreaterThan(dashCount, 0)
        resetCounts()

        for tick in 1...25 {
            let nextRGB = Array(repeating: UInt8((tick * 9) % 255), count: 201 * 3)
            store.ambientLive.update(AmbientLiveSnapshot(rgb: nextRGB, label: "工作中", hardwareActive: true))
        }
        XCTAssertEqual(ambientFrameCount, 25)
        XCTAssertEqual(ambientStatusCount, 0)
        XCTAssertEqual(dashCount, 0)
        XCTAssertEqual(prefsCount, 0)

        store.stopMonitoring(synchronously: true)
    }

    // MARK: - 2. QuickSwitcher Anchor Updates & Rapid T3 Refresh Cancellation

    @MainActor
    func testQuickSwitcherModelUpdatesMatchingAnchorsEvenWhenAnchorLabelIsUnchanged() throws {
        let dir = try makeTempDir(prefix: "e2e-reg-qs-willset")
        let repo = dir.appendingPathComponent("alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        let oldAnchor = DeckAnchor(label: "Main", target: .workspace(path: repo.path, preferredHost: .t3))
        var prefs = DeckPreferences(projects: [DeckProject(path: repo.path)])
        prefs.anchors = [oldAnchor]

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T15:06:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:ws", harness: TestHarnessFixtures.claude, state: .working, cwd: repo.path, title: "Alpha")
            ]
        ))

        let model = QuickSwitcherModel(store: store)
        XCTAssertEqual(model.results.first?.matchingAnchors.map(\.id), [oldAnchor.id])

        var updatedAnchor = oldAnchor
        updatedAnchor.shortcut = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        XCTAssertTrue(store.edit(.upsertAnchor(updatedAnchor)))

        XCTAssertEqual(model.results.first?.matchingAnchors.first?.shortcut, updatedAnchor.shortcut)
    }

    @MainActor
    func testRapidT3AvailabilityRefreshCancellationMustNotDropHostReResolutionOrCallbacks() async throws {
        let dir = try makeTempDir(prefix: "e2e-reg-t3-cancel")
        let repo = dir.appendingPathComponent("alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let appsDir = dir.appendingPathComponent("Apps", isDirectory: true)
        let fakeT3App = appsDir.appendingPathComponent("T3 Code.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeT3App, withIntermediateDirectories: true)

        let t3System = MutableT3SystemBackend(appBundleURL: fakeT3App)
        let t3Host = T3HostAdapter(
            homeDirectory: dir.path, environment: [:],
            userdataDirectoryPath: dir.appendingPathComponent("t3-ud").path,
            stateDatabasePath: dir.appendingPathComponent("t3-ud/statev2.sqlite").path,
            executable: "/nonexistent/t3", applicationDirectories: [appsDir.path],
            cliSearchPaths: [], system: t3System
        )

        let enterResolveSem = DispatchSemaphore(value: 0)
        let releaseResolveSem = DispatchSemaphore(value: 0)
        let resolveCallNumber = WorkflowAtomicBox(0)

        let blockingResolver = ThreadTrackingHostResolver { [repo] snapshot, t3Enabled in
            let currentCall = resolveCallNumber.mutate { val -> Int in
                val += 1
                return val
            }
            if currentCall == 2 {
                enterResolveSem.signal()
                _ = releaseResolveSem.wait(timeout: .now() + 2.0)
            }
            var map: [String: DeckHost] = [:]
            for agg in snapshot.sessions {
                map[agg.sessionId] = t3Enabled
                    ? .t3(T3ThreadIdentity(threadId: "t3-live", workspaceRoot: repo.path))
                    : .statusOnly(kind: .unknownTerminal, terminalName: "T3 Code（未启用集成）")
            }
            return ResolvedSnapshotHosts(hostsBySessionID: map)
        }

        let store = DeckStore(
            t3Host: t3Host,
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [DeckProject(path: repo.path)])),
            defaultProject: nil, hostResolver: blockingResolver,
            readStateStore: InMemorySessionReadStateStore()
        )
        var preferencesChangedCount = 0
        store.preferencesChanged = { preferencesChangedCount += 1 }

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T15:07:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:t3-1", harness: TestHarnessFixtures.claude, state: .working, cwd: repo.path, title: "T3 Session")
            ]
        ))
        XCTAssertEqual(store.sessions.first?.host.kind, .t3)
        store.hostFilter = .t3

        try FileManager.default.removeItem(at: fakeT3App)
        store.refreshT3Availability()

        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enterResolveSem.wait(timeout: .now() + 2.0) == .success)
            }
        }
        XCTAssertTrue(entered)

        let refresh2Task = Task { @MainActor in
            await store.refreshT3AvailabilityAsync()
        }
        releaseResolveSem.signal()
        await refresh2Task.value

        XCTAssertFalse(store.isT3Enabled)
        XCTAssertNotEqual(store.sessions.first?.host.kind, .t3)
        XCTAssertNil(store.hostFilter)
        XCTAssertGreaterThan(preferencesChangedCount, 0)
    }

    // MARK: - 3. Dashboard Filters, Selection, Read State, Favorites, Anchors & Attention Queue

    @MainActor
    func testMainWindowDashboardFiltersSelectionReadStateFavoritesAnchorsAndAttentionQueue() async throws {
        let dir = try makeTempDir(prefix: "e2e-j2")
        let repoA = dir.appendingPathComponent("alpha", isDirectory: true)
        let repoB = dir.appendingPathComponent("beta", isDirectory: true)
        let repoEmpty = dir.appendingPathComponent("empty-ws", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoEmpty, withIntermediateDirectories: true)

        let projA = DeckProject(path: repoA.path)
        let projB = DeckProject(path: repoB.path)
        let readStateStore = InMemorySessionReadStateStore()
        let router = RecordingInteractiveHostRouter()
        let resolver = ThreadTrackingHostResolver { [repoA, repoB] snapshot, t3Enabled in
            var hosts: [String: DeckHost] = [:]
            for agg in snapshot.sessions {
                switch agg.sessionId {
                case "claude:a-wait":
                    hosts[agg.sessionId] = t3Enabled ? .t3(T3ThreadIdentity(threadId: "t3-aw", workspaceRoot: repoA.path)) : .cursor(workspacePath: repoA.path)
                case "codex:a-err":
                    hosts[agg.sessionId] = .codexDesktop(nativeSessionId: "a-err", workspacePath: repoA.path)
                case "agy:b-fin":
                    hosts[agg.sessionId] = .cursor(workspacePath: repoB.path)
                case "claude:b-work":
                    hosts[agg.sessionId] = .vscode(workspacePath: repoB.path)
                default:
                    hosts[agg.sessionId] = .cursor(workspacePath: repoA.path)
                }
            }
            return ResolvedSnapshotHosts(hostsBySessionID: hosts)
        }

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [projA, projB])),
            defaultProject: nil, hostResolver: resolver, hostRouter: router, readStateStore: readStateStore
        )

        XCTAssertTrue(store.preferencesSlice.isT3Enabled)
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
        XCTAssertFalse(store.preferencesSlice.isT3Enabled)
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(nil)))
        XCTAssertTrue(store.preferencesSlice.isT3Enabled)

        let initialSessions = [
            DashboardHostTestHelpers.aggregate(id: "claude:a-wait", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repoA.path, title: "A Wait", updatedAt: "2026-12-25T10:00:00.000Z", blockerSummary: "Need approval"),
            DashboardHostTestHelpers.aggregate(id: "codex:a-err", harness: TestHarnessFixtures.codex, state: .error, cwd: repoA.path, title: "A Error", updatedAt: "2026-12-25T10:01:00.000Z", errorMessage: "Build failed"),
            DashboardHostTestHelpers.aggregate(id: "agy:b-fin", harness: TestHarnessFixtures.agy, state: .finished, cwd: repoB.path, title: "B Finished", updatedAt: "2026-12-25T10:02:00.000Z"),
            DashboardHostTestHelpers.aggregate(id: "claude:b-work", harness: TestHarnessFixtures.claude, state: .working, cwd: repoB.path, title: "B Working", updatedAt: "2026-12-25T10:03:00.000Z")
        ]
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-25T10:03:00.000Z", sessions: initialSessions))

        XCTAssertEqual(store.dashboardSurface.pendingCount, 1)
        XCTAssertEqual(store.dashboardSurface.errorCount, 1)
        XCTAssertEqual(store.dashboardSurface.finishedCount, 1)
        XCTAssertEqual(store.dashboardSurface.runningCount, 1)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-aw", "codex:a-err", "agy:b-fin"])

        store.filter = projB.id
        XCTAssertEqual(Set(store.dashboardSurface.visibleSessions.map(\.id)), ["agy:b-fin", "claude:b-work"])
        XCTAssertEqual(store.dashboardSurface.selectedSessionID, "claude:b-work")

        store.harnessFilter = TestHarnessFixtures.agy
        XCTAssertEqual(store.dashboardSurface.visibleSessions.map(\.id), ["agy:b-fin"])
        XCTAssertEqual(store.dashboardSurface.selectedSessionID, "agy:b-fin")
        XCTAssertTrue(try XCTUnwrap(store.sessions.first(where: { $0.id == "agy:b-fin" })).hasUnseenFinished)

        store.harnessFilter = TestHarnessFixtures.claude
        XCTAssertEqual(store.dashboardSurface.visibleSessions.map(\.id), ["claude:b-work"])
        store.hostFilter = .vscode
        XCTAssertEqual(store.dashboardSurface.visibleSessions.map(\.id), ["claude:b-work"])
        store.hostFilter = .codexDesktop
        XCTAssertTrue(store.dashboardSurface.visibleSessions.isEmpty)
        XCTAssertNil(store.dashboardSurface.selectedSessionID)

        store.filter = nil
        store.hostFilter = nil
        store.harnessFilter = nil
        store.selectSession("codex:a-err", acknowledge: false)
        XCTAssertEqual(store.selectedID, "codex:a-err")
        XCTAssertTrue(try XCTUnwrap(store.sessions.first(where: { $0.id == "codex:a-err" })).hasUnseenError)

        store.acknowledgeSession("codex:a-err")
        store.flushPersistence()
        XCTAssertFalse(try XCTUnwrap(store.sessions.first(where: { $0.id == "codex:a-err" })).hasUnseenError)
        XCTAssertNotNil(readStateStore.watermarks["codex:a-err"])
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-aw", "agy:b-fin"])

        let workSession = try XCTUnwrap(store.sessions.first(where: { $0.id == "claude:b-work" }))
        store.toggleFavorite(workSession)
        XCTAssertEqual(store.dashboardSurface.visibleSessions.first?.id, "claude:b-work")
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:t3-aw", "agy:b-fin"])

        let wsAnchor = DeckAnchor(label: "RepoA", target: .workspace(path: repoA.path, preferredHost: .t3), indicatorKey: .numpad1)
        let emptyAnchor = DeckAnchor(label: "EmptyWS", target: .workspace(path: repoEmpty.path, preferredHost: .codexDesktop))
        let offlineAnchor = DeckAnchor(label: "Gone", target: .session(sessionId: "claude:offline", titleHint: "Old Thread"))
        XCTAssertTrue(store.edit(.upsertAnchor(wsAnchor)))
        XCTAssertTrue(store.edit(.upsertAnchor(emptyAnchor)))
        XCTAssertTrue(store.edit(.upsertAnchor(offlineAnchor)))

        XCTAssertEqual(store.primarySession(for: wsAnchor)?.id, "t3:t3-aw")
        XCTAssertEqual(store.surfaceSnapshot.keyIndicators[.numpad1], .state(.waitingInput))
        let jumpOutcome = await store.activateAnchor(wsAnchor)
        XCTAssertEqual(jumpOutcome?.didJump, true)
        XCTAssertEqual(router.snapshotJumpedSessionIDs().last, "t3:t3-aw")

        let launchOutcome = await store.activateAnchor(emptyAnchor)
        XCTAssertEqual(launchOutcome?.didJump, true)
        XCTAssertEqual(router.snapshotOpenedWorkspaces().last?.path, DeckProject.normalizePath(repoEmpty.path))
        XCTAssertEqual(router.snapshotOpenedWorkspaces().last?.host, .codexDesktop)

        let offlineOutcome = await store.activateAnchor(offlineAnchor)
        XCTAssertNil(offlineOutcome)
        XCTAssertTrue(store.feedbackBannerSlice.message?.contains("已离线") == true)

        let q1 = DashboardHostTestHelpers.aggregate(id: "claude:q1", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repoA.path, title: "Q1", updatedAt: "2026-12-25T11:03:00.000Z")
        let q2 = DashboardHostTestHelpers.aggregate(id: "claude:q2", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repoA.path, title: "Q2", updatedAt: "2026-12-25T11:02:00.000Z")
        let q3 = DashboardHostTestHelpers.aggregate(id: "claude:q3", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repoA.path, title: "Q3", updatedAt: "2026-12-25T11:01:00.000Z")
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-25T11:03:00.000Z", sessions: [q1, q2, q3]))
        XCTAssertEqual(store.attentionQueue.map(\.id), ["claude:q1", "claude:q2", "claude:q3"])

        XCTAssertEqual(store.activateNextAttentionSession()?.id, "claude:q1")
        XCTAssertEqual(store.activateNextAttentionSession()?.id, "claude:q2")

        let urgentPreempt = MonitorSessionAggregate(
            sessionId: "claude:q0-urgent", harness: TestHarnessFixtures.claude,
            rootInstanceId: "claude:q0-urgent", aggregatedState: .waitingInput,
            updatedAt: "2026-12-25T11:05:00.000Z",
            instances: [
                MonitorInstanceState(
                    instanceId: "claude:q0-urgent", sessionId: "claude:q0-urgent",
                    harness: TestHarnessFixtures.claude, primaryState: .waitingInput,
                    lifecycle: .alive, stateSince: "2026-12-25T11:05:00.000Z",
                    lastSeenAt: "2026-12-25T11:05:00.000Z",
                    pendingBlockers: [
                        MonitorPendingBlocker(blockerId: "b1", kind: "approval", summary: "B1"),
                        MonitorPendingBlocker(blockerId: "b2", kind: "approval", summary: "B2")
                    ],
                    metadata: .init(cwd: repoA.path, title: "Q0 Urgent")
                )
            ]
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-25T11:05:00.000Z", sessions: [urgentPreempt, q1, q2, q3]))
        XCTAssertEqual(store.attentionQueue.first?.id, "claude:q0-urgent")
        XCTAssertEqual(store.activateNextAttentionSession()?.id, "claude:q0-urgent")
        XCTAssertEqual(store.activateNextAttentionSession()?.id, "claude:q1")
        XCTAssertEqual(store.activateNextAttentionSession()?.id, "claude:q2")
        XCTAssertEqual(store.activateNextAttentionSession()?.id, "claude:q3")
        XCTAssertEqual(store.activateNextAttentionSession()?.id, "claude:q0-urgent")
    }

    // MARK: - 4. Command Shortcuts, Profile Changes, Offline Acceptance & Dispatch Cancellation

    @MainActor
    func testLegacyCommandShortcutsFollowPositionsAcrossProfileChanges() throws {
        let dir = try makeTempDir(prefix: "command-profiles")
        let url = dir.appendingPathComponent("preferences.json")
        let ids = (1...7).map { _ in UUID().uuidString }
        let commands = ids.enumerated().map { index, id in
            ["id": id, "title": index == 1 ? "运行测试" : "检查差异", "prompt": "Original C\(index + 1)"]
        }
        let legacy: [String: Any] = [
            "commands": commands,
            "globalHotkeys": true,
            "hotkeyBindings": ["t3Commands": [
                ids[0]: ["keyCode": 105, "modifiers": 0],
                ids[1]: ["keyCode": 107, "modifiers": 0],
                ids[6]: ["keyCode": 90, "modifiers": 0]
            ]],
            "profiles": [["name": "Diff", "commands": Array(commands.reversed())]]
        ]
        try JSONSerialization.data(withJSONObject: legacy).write(to: url)
        let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
        let store = DeckStore(t3Host: .noop(availability: .available()), persistence: persistence, defaultProject: nil)
        let backend = FakeHotkeyPlatformBackend()
        let hotkeys = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak hotkeys] in hotkeys?.sync() }
        hotkeys.sync()

        func checkPositions(_ prefs: DeckPreferences, line: UInt = #line) {
            let labels = prefs.commands.map { prefs.shortcut(for: .t3HostCommand($0.id))?.displayString }
            XCTAssertEqual(labels, ["F13", "F14", nil, nil, nil, nil, "F20"], line: line)
        }
        checkPositions(store.preferences)
        let diff = try XCTUnwrap(store.preferences.profiles.first)
        XCTAssertTrue(store.edit(.saveProfile("Tests")))
        let tests = try XCTUnwrap(store.preferences.profiles.last)
        checkPositions(store.preferences)
        let c2 = store.preferences.commands[1]
        XCTAssertTrue(store.edit(.commandTitle(c2.id, "检查差异")))
        XCTAssertTrue(store.edit(.commandPrompt(c2.id, "Updated tests")))
        XCTAssertEqual(store.preferences.profiles.last?.commands[1].prompt, "Original C2")
        XCTAssertTrue(store.edit(.updateProfile(tests.id)))
        checkPositions(store.preferences)

        let lateEdit = PreferenceEdit.commandPrompt(c2.id, "Late autosave")
        XCTAssertTrue(store.edit(.applyProfile(diff.id)))
        XCTAssertFalse(store.edit(lateEdit))
        checkPositions(store.preferences)
        XCTAssertEqual(store.preferences.commands[1].prompt, "Original C6")
        XCTAssertTrue(store.edit(.applyProfile(tests.id)))
        XCTAssertEqual(store.preferences.commands[1].prompt, "Updated tests")
        checkPositions(store.preferences)

        XCTAssertTrue(store.edit(.applyLightingPreset(.focus)))
        XCTAssertTrue(store.edit(.applyProfile(tests.id)))
        checkPositions(store.preferences)
        XCTAssertNil(store.intent)
        XCTAssertEqual(backend.registeredCombos.count, 3)
        persistence.flush()
        let reloaded = PreferenceStore(url: url).load(defaultProject: nil)
        XCTAssertNil(reloaded.warning)
        checkPositions(reloaded.value)
        XCTAssertEqual(reloaded.value.commands[1].prompt, "Updated tests")
    }

    @MainActor
    func testAcceptedSessionCanJumpButCannotReceiveCommandsUntilMonitoringResumes() async throws {
        let dir = try makeTempDir(prefix: "accepted-offline")
        let performer = RecordingHostActionPerformer()
        let router = RecordingInteractiveHostRouter()
        let id = "claude:alpha"
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: PreferenceStore(url: dir.appendingPathComponent("preferences.json")),
            defaultProject: dir.path,
            hostResolver: ThreadTrackingHostResolver { _, _ in
                ResolvedSnapshotHosts(
                    hostsBySessionID: [id: .t3(.init(threadId: "thread-A", workspaceRoot: dir.path))],
                    persistentHostSessionIDs: [id]
                )
            },
            hostRouter: router, readStateStore: InMemorySessionReadStateStore(), actionPerformers: [performer]
        )
        let completed = DashboardHostTestHelpers.aggregate(id: id, harness: TestHarnessFixtures.claude, state: .finished, reason: "turn_completed", cwd: dir.path, title: "Alpha")
        let live = MonitorSnapshot(capturedAt: completed.updatedAt, sessions: [completed])
        let command = try XCTUnwrap(store.preferences.commands.first)
        for reason in ["process_lost", "exited"] {
            store.ingestSnapshot(live)
            store.acknowledgeSession(id)
            store.input(.command(0))
            let draft = try XCTUnwrap(store.intent)
            var lost = DashboardHostTestHelpers.aggregate(
                id: id, harness: TestHarnessFixtures.claude, state: reason == "exited" ? .finished : .stale,
                lifecycle: reason == "exited" ? .ended : .alive, reason: reason, cwd: dir.path, title: "Alpha",
                updatedAt: "2026-12-21T07:02:00Z"
            )
            store.ingestSnapshot(.init(capturedAt: lost.updatedAt, sessions: [lost]))
            let target = try XCTUnwrap(store.selection)
            XCTAssertEqual(target.displayState, .finished)
            XCTAssertEqual(target.stateSince, completed.updatedAt)
            XCTAssertFalse(store.commandGateSlice.canUseQuickCommandsOnSelection)
            store.confirm(draft)
            await DashboardHostTestHelpers.waitUntil { !store.isSending }
            XCTAssertNil(store.intent)
            XCTAssertTrue(performer.snapshotPerformedIntents().isEmpty)
            let outcome = await store.jumpSilently(to: target)
            XCTAssertTrue(outcome.didJump)
            XCTAssertEqual(router.snapshotJumpedSessionIDs().last, "t3:thread-A")
            store.prepareSend(to: target, prompt: command.prompt)
            XCTAssertNil(store.intent)
            XCTAssertFalse(store.triggerT3HostCommandShortcut(id: command.id))
            XCTAssertNil(store.intent)
            lost.archived = true
            store.ingestSnapshot(.init(capturedAt: lost.updatedAt, sessions: [lost]))
            XCTAssertTrue(store.sessions.isEmpty)
            XCTAssertTrue(store.attentionQueue.isEmpty)
        }

        store.ingestSnapshot(live)
        XCTAssertTrue(store.commandGateSlice.canUseQuickCommandsOnSelection)
        XCTAssertTrue(store.triggerT3HostCommandShortcut(id: command.id))
        store.confirm(try XCTUnwrap(store.intent))
        await DashboardHostTestHelpers.waitUntil { !store.isSending }
        XCTAssertEqual(performer.snapshotPerformedIntents().map(\.prompt), [command.prompt])
    }

    @MainActor
    func testLostMonitoringBetweenConfirmationAndDispatchCancelsTheSend() async throws {
        let dir = try makeTempDir(prefix: "command-dispatch")
        let performer = RecordingHostActionPerformer()
        let store = commandStore(in: dir, performer: performer)
        store.input(.command(0))
        store.confirm(try XCTUnwrap(store.intent))
        let lost = DashboardHostTestHelpers.aggregate(id: "claude:alpha", harness: TestHarnessFixtures.claude, state: .stale, reason: "process_lost", cwd: dir.path, title: "Alpha")
        store.ingestSnapshot(.init(capturedAt: lost.updatedAt, sessions: [lost]))
        await DashboardHostTestHelpers.waitUntil { !store.isSending }
        XCTAssertFalse(store.isSending)
        XCTAssertTrue(performer.snapshotPerformedIntents().isEmpty)
    }

    @MainActor
    func testF14ConfirmsCurrentC2AfterProfileResetAndRestart() async throws {
        let dir = try makeTempDir(prefix: "command-restart")
        let performer = RecordingHostActionPerformer()
        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        do {
            let store = commandStore(in: dir, performer: performer)
            let backend = FakeHotkeyPlatformBackend()
            let hotkeys = HotkeyCenter(store: store, backend: backend)
            store.preferencesChanged = { [weak hotkeys] in hotkeys?.sync() }
            let c2 = store.preferences.commands[1]
            XCTAssertTrue(store.edit(.commandTitle(c2.id, "检查差异")))
            XCTAssertTrue(store.edit(.commandPrompt(c2.id, "Check the latest diff.")))
            XCTAssertTrue(store.edit(.saveProfile("Diff")))
            let diff = try XCTUnwrap(store.preferences.profiles.first)
            XCTAssertTrue(store.edit(.commandTitle(c2.id, "运行测试")))
            XCTAssertTrue(store.edit(.commandPrompt(c2.id, "Run tests.")))
            XCTAssertTrue(store.edit(.hotkeys(true)))
            XCTAssertEqual(hotkeys.bind(f14, to: .t3HostCommand(c2.id)), .bound(f14))
            XCTAssertTrue(store.edit(.applyProfile(diff.id)))
            XCTAssertNil(store.intent)

            var presented: [ActionIntent] = []
            hotkeys.onPresentCommandConfirmation = { presented.append($0) }
            XCTAssertTrue(backend.simulatePress(f14))
            let intent = try XCTUnwrap(presented.first)
            XCTAssertEqual(intent.title, "发送给：Alpha")
            XCTAssertEqual(intent.prompt, "Check the latest diff.")
            store.cancelIntent()
            store.confirm(intent)
            XCTAssertTrue(performer.snapshotPerformedIntents().isEmpty)

            XCTAssertTrue(store.edit(.resetCommands))
            XCTAssertNil(store.intent)
            XCTAssertEqual(backend.registeredCombos, [f14.combo])
            store.flushPersistence()
        }

        let store = commandStore(in: dir, performer: performer)
        let backend = FakeHotkeyPlatformBackend()
        let hotkeys = HotkeyCenter(store: store, backend: backend)
        hotkeys.sync()
        XCTAssertNil(store.preferences.shortcut(for: .t3HostCommand(store.preferences.commands[2].id)))
        XCTAssertTrue(backend.simulatePress(f14))
        let intent = try XCTUnwrap(store.intent)
        XCTAssertEqual(intent.title, "发送给：Alpha")
        XCTAssertEqual(intent.prompt, "Run the project's relevant existing tests and report the results.")
        store.selectSession("codex:beta")
        store.confirm(intent)
        store.confirm(intent)
        await DashboardHostTestHelpers.waitUntil { !store.isSending }
        let sent = performer.snapshotPerformedIntents()
        XCTAssertEqual(sent.map(\.prompt), [intent.prompt])
        guard case let .existing(threadID, _, _) = sent.first?.target else { return XCTFail("Missing target") }
        XCTAssertEqual(threadID, "thread-A")

        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-25T12:11:00.000Z", sessions: []))
        XCTAssertTrue(backend.simulatePress(f14))
        XCTAssertNil(store.intent)
        XCTAssertEqual(performer.snapshotPerformedIntents().count, 1)
    }

    // MARK: - 5. Session Color Edits & Draft Editors Persistence Round-Trip

    @MainActor
    func testSessionColorEditsUseTheCurrentSyncModeAndPreserveTheIndependentPalette() throws {
        let url = try makeTempDir().appendingPathComponent("preferences.json")
        let persistence = PreferenceStore(url: url)
        var initial = DeckPreferences(projects: [])
        initial.colors["working"] = "ABCDEF"
        initial.menuBarLighting = .menuBarSoft
        try persistence.saveSynchronously(initial)
        let store = DeckStore(persistence: persistence, defaultProject: nil, readStateStore: InMemorySessionReadStateStore(), made90PresenceProbe: .constant(false))
        XCTAssertTrue(store.edit(.sessionColor(.working, "#11aa33")))
        XCTAssertTrue(store.edit(.sessionColor(.stale, "005599")))
        XCTAssertFalse(store.edit(.sessionColor(.working, "bad")))
        XCTAssertEqual(store.surfaceSnapshot.colorHex(for: .working), "11AA33")
        var lighting = store.preferences.lighting
        lighting.syncKeyColors = false
        XCTAssertTrue(store.edit(.updateLighting(lighting)))
        XCTAssertEqual(store.surfaceSnapshot.colorHex(for: .working), "ABCDEF")
        XCTAssertTrue(store.edit(.sessionColor(.working, "#fedcba")))
        let saved = PreferenceStore(url: url).load(defaultProject: nil).value
        XCTAssertEqual(saved.colors["working"], "FEDCBA")
        XCTAssertEqual(saved.colors["stale"], "005599")
        XCTAssertEqual(saved.lighting.rule(for: .working).color, "11AA33")
        XCTAssertEqual(saved.menuBarLighting, .menuBarSoft)
    }

    @MainActor
    func testDraftEditorsCoalescingExternalProtectionAndPersistenceRoundTripWithLegacyMade90Key() async throws {
        let dir = try makeTempDir(prefix: "e2e-j5-persist")
        let asyncPrefsURL = dir.appendingPathComponent("async-preferences.json")
        let syncPrefsURL = dir.appendingPathComponent("sync-preferences.json")

        let asyncPersistence = PreferenceStore(url: asyncPrefsURL, writeMode: .asynchronous)
        let store = DeckStore(
            t3Host: .noop(availability: .available()), persistence: asyncPersistence,
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )

        var made90Commits = 0
        let made90Draft = DebouncedPreferenceDraft<AmbientLightingConfig>(
            initialValue: store.preferences.lighting, debounceInterval: .milliseconds(60),
            normalize: { $0.normalized() },
            onCommit: { updated in made90Commits += 1; _ = store.edit(.updateLighting(updated)) }
        )

        made90Draft.stage { $0.brightness = 0.55 }
        made90Draft.stage { $0.brightness = 0.65 }
        made90Draft.stage {
            $0.brightness = 0.75
            $0.keyMatrixEnabled = true
            $0.keyMatrixBackgroundColor = "171412"
            var workRule = $0.rule(for: .working)
            workRule.color = "00AAFF"
            workRule.style = .flowRight
            $0.setRule(workRule, for: .working)
        }
        XCTAssertTrue(made90Draft.isDirty)
        XCTAssertTrue(made90Draft.hasPendingSave)
        XCTAssertEqual(made90Commits, 0)

        var externalLighting = AmbientLightingConfig.standard
        externalLighting.brightness = 0.40
        made90Draft.syncExternal(externalLighting)
        XCTAssertEqual(made90Draft.value.brightness, 0.75)
        XCTAssertTrue(made90Draft.isDirty)

        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(1)) { made90Commits == 1 }
        XCTAssertEqual(made90Commits, 1)
        XCTAssertFalse(made90Draft.isDirty)
        XCTAssertEqual(store.preferences.lighting.brightness, 0.75, accuracy: 0.001)
        XCTAssertEqual(store.preferences.lighting.rule(for: .working).color, "00AAFF")
        XCTAssertTrue(store.preferences.lighting.keyMatrixEnabled)

        var menuBarCommits = 0
        let menuBarDraft = DebouncedPreferenceDraft<AmbientLightingConfig>(
            initialValue: store.preferences.menuBarLighting, debounceInterval: .seconds(5),
            normalize: { $0.normalized() },
            onCommit: { updated in menuBarCommits += 1; _ = store.edit(.updateMenuBarLighting(updated)) }
        )
        menuBarDraft.stage {
            $0.brightness = 0.68
            LightingTransitionPreset.extraSoft.apply(to: &$0)
        }
        XCTAssertTrue(menuBarDraft.flush())
        XCTAssertFalse(menuBarDraft.flush())
        XCTAssertEqual(menuBarCommits, 1)
        XCTAssertEqual(store.preferences.menuBarLighting.brightness, 0.68, accuracy: 0.001)
        XCTAssertEqual(store.preferences.menuBarLighting.urgentTransitionSeconds, 0.26, accuracy: 0.001)

        let firstCmd = try XCTUnwrap(store.preferences.commands.first)
        struct CommandDraft: Equatable { var title: String; var prompt: String }
        var cmdCommits = 0
        let cmdDraft = DebouncedPreferenceDraft<CommandDraft>(
            initialValue: CommandDraft(title: firstCmd.title, prompt: firstCmd.prompt),
            debounceInterval: .seconds(5),
            onCommit: { updated in
                cmdCommits += 1
                _ = store.edit(.commandTitle(firstCmd.id, updated.title))
                _ = store.edit(.commandPrompt(firstCmd.id, updated.prompt))
            }
        )
        cmdDraft.stage { $0.title = "Deep Review" }
        cmdDraft.stage { $0.prompt = "Audit edge cases and regression parity." }
        XCTAssertTrue(cmdDraft.flush())
        XCTAssertEqual(cmdCommits, 1)

        let anchor = DeckAnchor(
            label: "Numpad1Anchor", target: .workspace(path: dir.path, preferredHost: .t3),
            shortcut: try XCTUnwrap(HotkeyShortcut.functionKey(13)), indicatorKeyMode: .explicit(.numpad1)
        )
        XCTAssertTrue(store.edit(.upsertAnchor(anchor)))
        XCTAssertTrue(store.edit(.setAttentionIndicatorMode(.explicit(.f12))))

        store.flushPersistence()
        let rawJSON = try String(contentsOf: asyncPrefsURL, encoding: .utf8)
        XCTAssertTrue(rawJSON.contains("\"made90IndicatorKey\" : \(Made90Key.numpad1.rawValue)"))
        XCTAssertTrue(rawJSON.contains("\"attentionQueueIndicatorKey\" : \(Made90Key.f12.rawValue)"))

        let reloadedAsync = PreferenceStore(url: asyncPrefsURL, writeMode: .synchronous).load(defaultProject: nil)
        XCTAssertNil(reloadedAsync.warning)
        XCTAssertEqual(reloadedAsync.value.lighting, store.preferences.lighting)
        XCTAssertEqual(reloadedAsync.value.menuBarLighting, store.preferences.menuBarLighting)
        XCTAssertEqual(reloadedAsync.value.commands.first?.title, "Deep Review")
        XCTAssertEqual(reloadedAsync.value.commands.first?.prompt, "Audit edge cases and regression parity.")
        XCTAssertEqual(reloadedAsync.value.anchors.first?.indicatorKeyMode, .explicit(.numpad1))
        XCTAssertEqual(reloadedAsync.value.hotkeyBindings.attentionQueueIndicatorMode, .explicit(.f12))

        let syncStore = PreferenceStore(url: syncPrefsURL, writeMode: .synchronous)
        try syncStore.saveSynchronously(store.preferences)
        let reloadedSync = syncStore.load(defaultProject: nil)
        XCTAssertNil(reloadedSync.warning)
        XCTAssertEqual(reloadedSync.value, reloadedAsync.value)

        let legacyURL = dir.appendingPathComponent("legacy-a5525fc.json")
        let legacyJSON = """
        {
          "followSlot": 0,
          "globalHotkeys": true,
          "hotkeyBindings": {
            "attentionQueueIndicatorMode": "explicit",
            "attentionQueueIndicatorKey": \(Made90Key.numpad9.rawValue)
          },
          "anchors": [
            {
              "id": "\(UUID().uuidString)",
              "label": "LegacyAnchor",
              "target": { "kind": "workspace", "path": "\(dir.path)", "preferredHost": "t3" },
              "made90IndicatorMode": "explicit",
              "made90IndicatorKey": \(Made90Key.f1.rawValue)
            }
          ],
          "lighting": {
            "brightness": 0.85,
            "priorityOrder": ["error", "waiting", "done", "running", "idle"],
            "rules": {
              "running": {
                "enabled": true, "color": "112233", "style": "steady",
                "periodSeconds": 2.0, "minBrightness": 0.2, "maxBrightness": 0.9,
                "flashCount": 2, "flashOnSeconds": 0.3, "flashGapSeconds": 0.2
              }
            }
          }
        }
        """
        try legacyJSON.write(to: legacyURL, atomically: true, encoding: .utf8)
        let loadedLegacy = PreferenceStore(url: legacyURL, writeMode: .synchronous).load(defaultProject: nil)
        XCTAssertNil(loadedLegacy.warning)
        XCTAssertTrue(loadedLegacy.value.ambientEnabled)
        XCTAssertEqual(loadedLegacy.value.hotkeyBindings.attentionQueueIndicatorMode, .explicit(.numpad9))
        XCTAssertEqual(loadedLegacy.value.anchors.first?.indicatorKeyMode, .explicit(.f1))
        XCTAssertEqual(loadedLegacy.value.lighting.rule(for: .working).color, "112233")
        XCTAssertEqual(loadedLegacy.value.menuBarLighting, loadedLegacy.value.lighting)
    }

    // MARK: - 6. Settings Navigation, Hotkeys, Permissions & HarnessCatalog Sync (dup #1 removed!)

    /// Drops duplicate T3-disabled settings search assertions (legacy `InteractiveFunctionalTests.swift:3075-3078`)
    /// per docs/test-suite-review.md (#83 / #84 dup reduction #1); preserves SettingsPane shortcuts, navigation,
    /// custom harness search, SettingsWindowController lifecycle, HotkeyCenter, PermissionsMonitor, and runtime catalog sync.
    @MainActor
    func testSettingsNavigationHotkeysPermissionsAndHarnessCatalogRuntimeSync() async throws {
        ensureHeadlessTestAppPolicy()
        let dir = try makeTempDir(prefix: "e2e-j6-settings")
        let repo = dir.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [DeckProject(path: repo.path)])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )

        XCTAssertEqual(SettingsPane.general.shortcutNumber, 1)
        XCTAssertEqual(SettingsPane.harnesses.shortcutNumber, 2)
        XCTAssertEqual(SettingsPane.workspaces.shortcutNumber, 3)
        XCTAssertEqual(SettingsPane.macMenuBar.shortcutNumber, 4)
        XCTAssertEqual(SettingsPane.made90.shortcutNumber, 5)
        XCTAssertEqual(SettingsPane.profiles.shortcutNumber, 6)
        XCTAssertEqual(SettingsPane.permissions.shortcutNumber, 7)

        let nav = SettingsNavigationState()
        for pane in SettingsPane.allCases {
            nav.navigate(to: pane, highlight: "entry-\(pane.shortcutNumber)")
            XCTAssertEqual(nav.selectedPane, pane)
            XCTAssertEqual(nav.highlightedEntryID, "entry-\(pane.shortcutNumber)")
        }

        let customHarness = try XCTUnwrap(DeckHarness(rawValue: "myagent"))
        let customCatalog = HarnessCatalog(definitions: [
            HarnessDefinition(id: customHarness, displayName: "MyAgent", shortLabel: "MYA", setupHint: nil, launch: nil, hostMetadata: .observerDefault)
        ])
        let customSearch = SettingsSearchIndex.search("myagent", includeT3: true, catalog: customCatalog)
        XCTAssertEqual(customSearch.map(\.id), ["harness-onboarding"])

        let hotkeyBackend = FakeHotkeyPlatformBackend()
        let hotkeyCenter = HotkeyCenter(store: store, backend: hotkeyBackend)
        let permissionsClock = WorkflowMutableClock()
        let axGranted = WorkflowAtomicBox(false)
        let notifCalls = WorkflowAtomicBox(0)
        let notifCompletions = WorkflowAtomicBox<[@Sendable (DeckPermissionStatus) -> Void]>([])
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .notDetermined, notifications: .notDetermined),
            signingStatus: .adHoc,
            coalescingInterval: 0.25,
            now: { permissionsClock.now() },
            probes: DeckPermissionProbes(
                checkAccessibility: { axGranted.get() },
                hasBundleIdentifier: { true },
                checkNotifications: { completion in
                    notifCalls.mutate { $0 += 1 }
                    notifCompletions.mutate { $0.append(completion) }
                }
            )
        )
        let isolatedRuntime = AgentMonitorRuntime(
            configuration: .init(
                runtimeSync: .init(destinationDirectory: dir.appendingPathComponent("settings-runtime", isDirectory: true)),
                homeDir: dir.path,
                probeLoginShellPath: false
            )
        )
        let onboarding = HarnessOnboardingController(
            service: isolatedRuntime.makeSetupService(options: .init(isolateEnvironment: true, pathEnvOverride: ""))
        )
        let updater = AppUpdater.live(onTerminateForInstall: {})
        let suiteName = "agentdeck.test.settings-nav.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }
        let settingsController = SettingsWindowController(
            store: store, permissions: permissions, hotkeyCenter: hotkeyCenter,
            harnessOnboarding: onboarding, updater: updater, screenInventory: ScreenInventoryMonitor(),
            userDefaults: isolatedDefaults, frameAutosaveName: ""
        )
        settingsController.open(pane: .workspaces, highlight: "global-hotkeys")
        settingsController.open(pane: .permissions)
        settingsController.close()

        store.preferencesChanged = { [weak hotkeyCenter] in hotkeyCenter?.sync() }

        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        let f15 = try XCTUnwrap(HotkeyShortcut.functionKey(15))
        let f16 = try XCTUnwrap(HotkeyShortcut.functionKey(16))

        var recordedOutcome: HotkeyBindOutcome?
        let syncBeforeRecord = hotkeyCenter.syncExecutionCount
        hotkeyCenter.beginRecording(for: .quickSwitcher) { _, outcome in recordedOutcome = outcome }
        XCTAssertTrue(hotkeyCenter.isRecordingSuspended)
        XCTAssertEqual(hotkeyBackend.suspendSymbolicCount, 1)
        XCTAssertTrue(hotkeyBackend.hasKeyDownMonitor)

        XCTAssertTrue(hotkeyBackend.simulateKeyDown(HotkeyRecordedKeyEvent(keyCode: UInt16(kVK_ANSI_A))))
        XCTAssertNotNil(hotkeyCenter.recordingRejection(for: .quickSwitcher))
        XCTAssertEqual(hotkeyCenter.activeRecordingTarget, .quickSwitcher)

        XCTAssertTrue(hotkeyBackend.simulateKeyDown(HotkeyRecordedKeyEvent(keyCode: f13.keyCode, specialFunctionNumber: 13)))
        XCTAssertEqual(recordedOutcome, .bound(f13))
        XCTAssertFalse(hotkeyCenter.isRecordingSuspended)
        XCTAssertEqual(hotkeyBackend.resumeSymbolicCount, 1)
        XCTAssertFalse(hotkeyBackend.hasKeyDownMonitor)
        XCTAssertEqual(hotkeyCenter.syncExecutionCount - syncBeforeRecord, 1)
        XCTAssertEqual(store.preferences.hotkeyBindings.quickSwitcher, f13)

        var summoned = 0
        hotkeyCenter.onSummonQuickSwitcher = { summoned += 1 }
        let qsToken = try XCTUnwrap(hotkeyCenter.activeTargetsByToken.first(where: { $0.value == .quickSwitcher })?.key)
        hotkeyBackend.simulateHotKeyPress(token: qsToken)
        XCTAssertEqual(summoned, 1)

        guard case .rejected(.inAppDuplicate(.quickSwitcher, _)) = hotkeyCenter.bind(f13, to: .toggleDashboard) else {
            return XCTFail("Expected inAppDuplicate")
        }
        let cmdQ = HotkeyShortcut(keyCode: UInt16(kVK_ANSI_Q), modifiers: [.command])
        guard case .rejected(.reservedAppMenuShortcut) = hotkeyCenter.bind(cmdQ, to: .toggleDashboard) else {
            return XCTFail("Expected reservedAppMenuShortcut")
        }
        hotkeyBackend.symbolicHotKeys = [SystemSymbolicHotKey(keyCode: f14.keyCode, carbonModifiers: 0, enabled: true)]
        guard case .rejected(.systemSymbolicHotKey) = hotkeyCenter.bind(f14, to: .toggleDashboard) else {
            return XCTFail("Expected systemSymbolicHotKey")
        }

        let syncBeforeBindF15 = hotkeyCenter.syncExecutionCount
        XCTAssertEqual(hotkeyCenter.bind(f15, to: .toggleDashboard), .bound(f15))
        XCTAssertEqual(hotkeyCenter.syncExecutionCount - syncBeforeBindF15, 1)

        hotkeyBackend.stubStatus(OSStatus(eventHotKeyExistsErr), for: f16.combo)
        let carbonFail = hotkeyCenter.bind(f16, to: .toggleDashboard)
        guard case .rejected(.carbonRegistrationFailed(let status, _)) = carbonFail else {
            return XCTFail("Expected carbonRegistrationFailed, got \(carbonFail)")
        }
        XCTAssertEqual(status, Int32(eventHotKeyExistsErr))
        XCTAssertEqual(store.preferences.hotkeyBindings.toggleDashboard, f15)
        XCTAssertNotNil(hotkeyCenter.issuesByTarget[.toggleDashboard])

        let syncBeforeClear = hotkeyCenter.syncExecutionCount
        XCTAssertEqual(hotkeyCenter.bind(nil, to: .toggleDashboard), .unbound)
        XCTAssertEqual(hotkeyCenter.syncExecutionCount - syncBeforeClear, 1)
        XCTAssertNil(store.preferences.hotkeyBindings.toggleDashboard)

        permissions.refresh(force: true)
        let callsAfterForce = notifCalls.get()
        permissionsClock.advance(by: 0.05)
        permissions.refresh(force: false)
        XCTAssertEqual(notifCalls.get(), callsAfterForce)

        axGranted.set(true)
        permissions.refresh(force: true)
        XCTAssertEqual(notifCalls.get(), callsAfterForce + 1)
        XCTAssertEqual(permissions.snapshot.accessibility, .granted)
        notifCompletions.get().last?(.granted)
        await Task.yield()
        XCTAssertEqual(permissions.snapshot.notifications, .granted)

        XCTAssertTrue(store.edit(.notifications(true)))
        XCTAssertEqual(permissions.requirementsSummary(for: store).missingCount, 0)

        let runtimeDest = dir.appendingPathComponent("runtime", isDirectory: true)
        let runtime = AgentMonitorRuntime(
            configuration: .init(
                runtimeSync: AgentMonitorRuntimeSync(destinationDirectory: runtimeDest),
                homeDir: dir.path,
                probeLoginShellPath: false
            )
        )
        let prepared = try await runtime.prepareAsync()
        XCTAssertFalse(prepared.harnessCatalog.definitions.isEmpty)

        store.updateHarnessCatalog(customCatalog)
        XCTAssertEqual(store.surfaceSnapshot.harnessCatalog, customCatalog)
        XCTAssertEqual(store.dashboardSurface.snapshot.harnessCatalog.shortLabel(for: customHarness), "MYA")
        store.updateHarnessCatalog(prepared.harnessCatalog)
        XCTAssertEqual(store.surfaceSnapshot.harnessCatalog, prepared.harnessCatalog)
    }

    // MARK: - 7. Live Node Monitor, Async Host Resolution & Zero Orphans

    @MainActor
    func testLiveNodeMonitorAsyncHostResolutionReadStateFlushAndZeroOrphans() async throws {
        guard let realNode = NodeRuntimeResolver.resolve(probeLoginShellPath: false) else {
            throw XCTSkip("Node.js >= 22.5 not available in environment")
        }

        let dir = try makeTempDir(prefix: "e2e-j7-live-node")
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let runtimeDest = dir.appendingPathComponent("runtime", isDirectory: true)
        let repo = dir.appendingPathComponent("live-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        let socketDir = URL(fileURLWithPath: "/tmp/ad-e2e-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: socketDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: socketDir) }
        let socketURL = socketDir.appendingPathComponent("ingest.sock")

        let runtime = AgentMonitorRuntime(
            configuration: .init(
                runtimeSync: AgentMonitorRuntimeSync(destinationDirectory: runtimeDest),
                homeDir: fakeHome.path, nodeOverride: realNode, probeLoginShellPath: false
            )
        )
        let service = runtime.makeMonitorService(options: .init(
            socketPath: socketURL.path, watchedHarnesses: [], scanIntervalMilliseconds: 250,
            initialRestartBackoff: .milliseconds(200), maxRestartBackoff: .seconds(1), enableT3AcpScan: false
        ))

        let prefsURL = dir.appendingPathComponent("preferences.json")
        let readStateStore = FileSessionReadStateStore(preferencesURL: prefsURL)
        let resolver = ThreadTrackingHostResolver { snapshot, _ in
            var map: [String: DeckHost] = [:]
            for agg in snapshot.sessions { map[agg.sessionId] = .cursor(workspacePath: agg.preferredWorkspacePath) }
            return ResolvedSnapshotHosts(hostsBySessionID: map)
        }

        let store = DeckStore(
            monitor: service, t3Host: .noop(availability: .unavailable),
            persistence: PreferenceStore(url: prefsURL, writeMode: .asynchronous),
            defaultProject: repo.path, hostResolver: resolver, readStateStore: readStateStore,
            harnessCatalog: runtime.harnessCatalog, harnessCatalogProvider: { [runtime] in runtime.harnessCatalog }
        )
        defer { store.stopMonitoring(synchronously: true) }

        store.startMonitoring()
        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(6)) {
            store.monitorStatusSlice.isMonitorConnected && store.monitorStatusSlice.lastRefresh != nil
        }
        XCTAssertTrue(store.monitorStatusSlice.isMonitorConnected)
        XCTAssertNotNil(store.monitorStatusSlice.lastRefresh)
        XCTAssertGreaterThan(resolver.offMainCalls, 0)
        XCTAssertEqual(resolver.onMainCalls, 0)

        let firstChildPID = try XCTUnwrap(service.currentChildPID())
        XCTAssertEqual(Darwin.kill(firstChildPID, 0), 0)

        await store.ingestSnapshotAsync(MonitorSnapshot(
            capturedAt: "2026-12-25T16:00:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:live-fin", harness: TestHarnessFixtures.claude, state: .finished, cwd: repo.path, title: "Live Finished", updatedAt: "2026-12-25T16:00:00.000Z")
            ]
        ))
        XCTAssertEqual(store.finishedCount, 1)
        store.acknowledgeSession("claude:live-fin")
        XCTAssertEqual(store.finishedCount, 0)

        let nonBlockingStart = ContinuousClock.now
        store.stopMonitoring(synchronously: false)
        XCTAssertLessThan(nonBlockingStart.duration(to: .now), .milliseconds(150))
        XCTAssertFalse(store.monitorStatusSlice.isMonitorConnected)

        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(2)) { Darwin.kill(firstChildPID, 0) != 0 }
        XCTAssertNotEqual(Darwin.kill(firstChildPID, 0), 0)

        store.startMonitoring()
        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(6)) {
            store.monitorStatusSlice.isMonitorConnected && service.currentChildPID() != nil
        }
        let secondChildPID = try XCTUnwrap(service.currentChildPID())
        XCTAssertNotEqual(secondChildPID, firstChildPID)
        XCTAssertEqual(Darwin.kill(secondChildPID, 0), 0)

        store.stopMonitoring(synchronously: true)
        XCTAssertNil(service.currentChildPID())
        XCTAssertNotEqual(Darwin.kill(secondChildPID, 0), 0)

        let reloadedWatermarks = readStateStore.load()
        XCTAssertNotNil(reloadedWatermarks["claude:live-fin"])
        var freshEngine = SessionStateEngine(readStateStore: readStateStore)
        freshEngine.ingest(snapshot: MonitorSnapshot(
            capturedAt: "2026-12-25T16:00:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:live-fin", harness: TestHarnessFixtures.claude, state: .finished, cwd: repo.path, title: "Live Finished", updatedAt: "2026-12-25T16:00:00.000Z")
            ]
        ))
        XCTAssertEqual(freshEngine.finishedCount, 0)
    }

    // MARK: - 8. DismissMonitorToken & PermissionsMonitor (from Wave2UIPanelsTests)

    @MainActor
    func testDismissMonitorTokenLifecycleAndDeinitCleanup() async {
        let backend = TrackingDismissMonitorBackend()
        let ownPID: pid_t = 4242
        var globalHits = 0
        var localConsumedCount = 0
        var otherAppHits = 0

        do {
            let token = DismissMonitorToken(backend: backend, currentProcessIdentifier: { ownPID })
            XCTAssertFalse(token.isActive)

            token.install(
                onGlobalEvent: { globalHits += 1 },
                localMask: [.keyDown],
                onLocalEvent: { event in
                    if event.keyCode == UInt16(kVK_Escape) { localConsumedCount += 1; return nil }
                    return event
                },
                onOtherApplicationActivated: { otherAppHits += 1 }
            )

            XCTAssertTrue(token.isActive)
            XCTAssertTrue(token.hasGlobalMonitor)
            XCTAssertTrue(token.hasLocalMonitor)
            XCTAssertTrue(token.hasWorkspaceObserver)
            XCTAssertEqual(backend.totalActiveCount, 3)

            backend.triggerGlobalMouseDown()
            await Task.yield()
            XCTAssertEqual(globalHits, 1)

            XCTAssertNil(backend.triggerLocalKeyDown(keyCode: UInt16(kVK_Escape)))
            XCTAssertEqual(localConsumedCount, 1)
            XCTAssertNotNil(backend.triggerLocalKeyDown(keyCode: UInt16(kVK_ANSI_A)))
            XCTAssertEqual(localConsumedCount, 1)

            backend.triggerWorkspaceActivation(pid: ownPID)
            await Task.yield()
            XCTAssertEqual(otherAppHits, 0)

            backend.triggerWorkspaceActivation(pid: 9999)
            await Task.yield()
            XCTAssertEqual(otherAppHits, 1)

            token.install(onGlobalEvent: { globalHits += 10 }, localMask: [.keyDown], onLocalEvent: { $0 }, onOtherApplicationActivated: { otherAppHits += 10 })
            XCTAssertEqual(backend.totalActiveCount, 3)
            XCTAssertEqual(backend.removedEventMonitorIDs.count, 2)
            XCTAssertEqual(backend.removedWorkspaceObserverIDs.count, 1)

            backend.triggerWorkspaceActivation(pid: 7777)
            token.invalidate()
            await Task.yield()
            XCTAssertFalse(token.isActive)
            XCTAssertEqual(backend.totalActiveCount, 0)
            XCTAssertEqual(otherAppHits, 1)

            let removedEventsAfterFirst = backend.removedEventMonitorIDs.count
            let removedWorkspaceAfterFirst = backend.removedWorkspaceObserverIDs.count
            token.invalidate()
            XCTAssertEqual(backend.removedEventMonitorIDs.count, removedEventsAfterFirst)
            XCTAssertEqual(backend.removedWorkspaceObserverIDs.count, removedWorkspaceAfterFirst)

            token.install(onGlobalEvent: {}, localMask: [.keyDown], onLocalEvent: { $0 }, onOtherApplicationActivated: {})
            XCTAssertEqual(backend.totalActiveCount, 3)
        }

        XCTAssertEqual(backend.totalActiveCount, 0)
    }

    @MainActor
    func testPermissionsMonitorUnifiedEvaluationAndRefreshCoalescing() async throws {
        let clock = WorkflowMutableClock()
        let accessibilityGranted = WorkflowAtomicBox(false)
        let hasBundleID = WorkflowAtomicBox(true)
        let axProbeCalls = WorkflowAtomicBox(0)
        let notifProbeCalls = WorkflowAtomicBox(0)
        let pendingNotifCallbacks = WorkflowAtomicBox<[@Sendable (DeckPermissionStatus) -> Void]>([])

        let probes = DeckPermissionProbes(
            checkAccessibility: { axProbeCalls.mutate { $0 += 1 }; return accessibilityGranted.get() },
            hasBundleIdentifier: { hasBundleID.get() },
            checkNotifications: { completion in
                notifProbeCalls.mutate { $0 += 1 }
                pendingNotifCallbacks.mutate { $0.append(completion) }
            }
        )

        let monitor = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .notDetermined, notifications: .notDetermined),
            signingStatus: .adHoc, coalescingInterval: 0.25, now: { clock.now() }, probes: probes
        )

        monitor.refresh()
        XCTAssertEqual(axProbeCalls.get(), 1)
        XCTAssertEqual(notifProbeCalls.get(), 1)
        XCTAssertEqual(monitor.snapshot.accessibility, .denied)
        XCTAssertEqual(monitor.lastChecked, clock.now())

        clock.advance(by: 0.01); monitor.refresh()
        clock.advance(by: 0.04); monitor.refresh()
        clock.advance(by: 0.15); monitor.refresh()
        XCTAssertEqual(axProbeCalls.get(), 1)
        XCTAssertEqual(notifProbeCalls.get(), 1)

        accessibilityGranted.set(true)
        monitor.refresh(force: true)
        XCTAssertEqual(axProbeCalls.get(), 2)
        XCTAssertEqual(notifProbeCalls.get(), 2)
        XCTAssertEqual(monitor.snapshot.accessibility, .granted)

        let callbacks = pendingNotifCallbacks.get()
        XCTAssertEqual(callbacks.count, 2)
        callbacks[0](.denied)
        await Task.yield()
        XCTAssertEqual(monitor.snapshot.notifications, .notDetermined)
        callbacks[1](.granted)
        await Task.yield()
        XCTAssertEqual(monitor.snapshot.notifications, .granted)

        clock.advance(by: 0.30)
        accessibilityGranted.set(false)
        hasBundleID.set(false)
        monitor.refresh()
        XCTAssertEqual(axProbeCalls.get(), 3)
        XCTAssertEqual(notifProbeCalls.get(), 2)
        XCTAssertEqual(monitor.snapshot.accessibility, .denied)
        XCTAssertEqual(monitor.snapshot.notifications, .unavailable)

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(), defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let initialSummary = monitor.requirementsSummary(for: store)
        XCTAssertEqual(
            initialSummary.requirements,
            DeckPermissionRequirement.evaluate(snapshot: monitor.snapshot, preferences: store.preferences, t3DetectedAvailable: store.t3Availability.isAvailable)
        )
        XCTAssertEqual(initialSummary.missingCount, 0)
        XCTAssertFalse(initialSummary.hasMissing)

        XCTAssertTrue(store.edit(.notifications(true)))
        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        XCTAssertTrue(store.edit(.setHotkey(.t3Sidebar(digit: 1), f13)))

        let bothMissing = monitor.requirementsSummary(for: store)
        XCTAssertEqual(bothMissing.missingCount, 2)
        XCTAssertTrue(bothMissing.hasMissing)
        XCTAssertEqual(bothMissing.missing.map(\.kind), [.accessibility, .notifications])

        XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
        let notifOnly = monitor.requirementsSummary(for: store)
        XCTAssertEqual(notifOnly.missingCount, 1)
        XCTAssertEqual(notifOnly.missing.map(\.kind), [.notifications])
    }

    // MARK: - 9. Narrow Slice T3 Override & Snapshot Tick Silence (from Wave3UIViewsTests)

    @MainActor
    func testPreferencesSliceReflectsManualT3Overrides() {
        let storeWithT3 = DeckStore(t3Host: .noop(availability: .available()), persistence: InMemoryPreferenceStore(), defaultProject: nil, readStateStore: InMemorySessionReadStateStore())
        XCTAssertTrue(storeWithT3.preferencesSlice.t3Available)
        XCTAssertTrue(storeWithT3.preferencesSlice.isT3Enabled)

        XCTAssertTrue(storeWithT3.edit(.t3IntegrationEnabled(false)))
        XCTAssertTrue(storeWithT3.preferencesSlice.t3Available)
        XCTAssertFalse(storeWithT3.preferencesSlice.isT3Enabled)

        let storeWithoutT3 = DeckStore(t3Host: .noop(availability: .unavailable), persistence: InMemoryPreferenceStore(), defaultProject: nil, readStateStore: InMemorySessionReadStateStore())
        XCTAssertFalse(storeWithoutT3.preferencesSlice.t3Available)
        XCTAssertFalse(storeWithoutT3.preferencesSlice.isT3Enabled)

        XCTAssertTrue(storeWithoutT3.edit(.t3IntegrationEnabled(true)))
        XCTAssertTrue(storeWithoutT3.preferencesSlice.isT3Enabled)
    }

    @MainActor
    func testSettingsAndCommandsSlicesStaySilentAcrossMonitorSnapshotTicks() {
        let project = DeckProject(path: "/tmp/wave3-isolation")
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [project])),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )

        let ui = DeckViewState()
        let visibility = DeckWindowVisibility(isVisible: true)
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            signingStatus: .adHoc
        )
        let navigation = SettingsNavigationState()
        let loginManager = LaunchAtLoginManager()
        let hotkeyCenter = HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend())
        let onboarding = HarnessOnboardingController(service: NoopDashboardSetupService())
        let updater = AppUpdater.live(onTerminateForInstall: {})
        let popoverInteraction = PopoverInteractionModel()

        _ = DeckView(store: store, ui: ui, visibility: visibility, permissions: permissions)
        _ = DashboardView(store: store, ui: ui, editCommands: {})
        _ = Made90LightingEditor(store: store)
        _ = MenuBarPopoverView(
            store: store, visibility: visibility, permissions: permissions,
            interaction: popoverInteraction, updater: updater,
            onOpenDashboard: {}, onInspectSession: { _ in }, onPrepareCommand: { _, _ in },
            onOpenSettings: { _, _ in }, onDismissIfUnpinned: {}, onQuit: {}
        )
        _ = SettingsWindowView(
            store: store, permissions: permissions, hotkeyCenter: hotkeyCenter,
            navigation: navigation, loginManager: loginManager, harnessOnboarding: onboarding,
            updater: updater, visibility: visibility, screenInventory: ScreenInventoryMonitor()
        )
        _ = SettingsGeneralPane(
            store: store, permissions: permissions, navigation: navigation,
            loginManager: loginManager, updater: updater, appearanceRaw: .constant(DeckAppearance.system.rawValue)
        )
        _ = MacMenuBarLightStudioContent(store: store, screenInventory: ScreenInventoryMonitor())
        _ = SettingsWorkspacesAndAnchorsPane(
            store: store, permissions: permissions, hotkeyCenter: hotkeyCenter,
            navigation: navigation, openQuickSwitcher: {}
        )
        _ = SettingsHotkeysSectionView(
            store: store, permissions: permissions, hotkeyCenter: hotkeyCenter,
            navigation: navigation, openQuickSwitcher: {}
        )
        _ = SettingsHarnessesPane(store: store, navigation: navigation, harnessOnboarding: onboarding)
        _ = SettingsProfilesPane(store: store, navigation: navigation)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T12:00:00.000Z",
            sessions: [DashboardHostTestHelpers.aggregate(id: "claude:s1", harness: TestHarnessFixtures.claude, state: .working, cwd: project.path, title: "Initial")]
        ))

        var storeBroadChanges = 0; var preferencesSliceChanges = 0
        var commandGateSliceChanges = 0; var feedbackBannerSliceChanges = 0
        var cancellables: Set<AnyCancellable> = []

        store.objectWillChange.sink { _ in storeBroadChanges += 1 }.store(in: &cancellables)
        store.preferencesSlice.objectWillChange.sink { _ in preferencesSliceChanges += 1 }.store(in: &cancellables)
        store.commandGateSlice.objectWillChange.sink { _ in commandGateSliceChanges += 1 }.store(in: &cancellables)
        store.feedbackBannerSlice.objectWillChange.sink { _ in feedbackBannerSliceChanges += 1 }.store(in: &cancellables)

        for tick in 1...5 {
            let state: DeckState = (tick % 2 == 0) ? .waitingInput : .working
            store.ingestSnapshot(MonitorSnapshot(
                capturedAt: "2026-12-25T12:0\(tick):00.000Z",
                sessions: [
                    DashboardHostTestHelpers.aggregate(id: "claude:s1", harness: TestHarnessFixtures.claude, state: state, cwd: project.path, title: "Tick \(tick)", updatedAt: "2026-12-25T12:0\(tick):00.000Z"),
                    DashboardHostTestHelpers.aggregate(id: "codex:s2", harness: TestHarnessFixtures.codex, state: .finished, cwd: project.path, title: "Worker \(tick)", updatedAt: "2026-12-25T12:0\(tick):00.000Z")
                ]
            ))
        }

        XCTAssertGreaterThan(storeBroadChanges, 0)
        XCTAssertEqual(preferencesSliceChanges, 0)
        XCTAssertEqual(commandGateSliceChanges, 0)
        XCTAssertEqual(feedbackBannerSliceChanges, 0)

        let toggledHotkeys = !store.preferencesSlice.preferences.globalHotkeys
        XCTAssertTrue(store.edit(.hotkeys(toggledHotkeys)))
        XCTAssertGreaterThan(preferencesSliceChanges, 0)
        XCTAssertEqual(commandGateSliceChanges, 0)
        XCTAssertEqual(feedbackBannerSliceChanges, 0)

        store.prepareNew(project: project, prompt: "Verify narrow slice")
        XCTAssertGreaterThan(commandGateSliceChanges, 0)
    }
}
