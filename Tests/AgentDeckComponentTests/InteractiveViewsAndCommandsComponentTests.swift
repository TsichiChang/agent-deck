@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import Carbon.HIToolbox
import Foundation
import ServiceManagement
import SwiftUI
import XCTest

private final class ComponentAtomicBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ initial: T) { self.value = initial }
    func get() -> T { lock.withLock { value } }
    func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
}

@MainActor
final class InteractiveViewsAndCommandsComponentTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() async throws {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
    }

    private func makeTempDir(prefix: String = "agentdeck-comp-int") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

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

    private func commandMenu(store: DeckStore, interaction: PopoverInteractionModel) -> OffscreenViewHost<MenuBarPopoverView> {
        store.registerSurface(interaction)
        return OffscreenViewHost(rootView: MenuBarPopoverView(
            store: store, visibility: DeckWindowVisibility(isVisible: true),
            permissions: DeckPermissionsMonitor(initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted), signingStatus: .adHoc),
            interaction: interaction, updater: AppUpdater.live(onTerminateForInstall: {}),
            onOpenDashboard: {}, onInspectSession: { _ in },
            onPrepareCommand: store.prepareSend(to:prompt:),
            onOpenSettings: { _, _ in }, onDismissIfUnpinned: {}, onQuit: {}
        ))
    }

    // MARK: - 1. Primary Views Layout & Live Reactivity (8 tests)

    func testAllPrimarySwiftUIViewsHostAndPumpLayoutAcrossStateTransitions() throws {
        let dir = try makeTempDir(prefix: "e2e-j1-views")
        let repo = dir.appendingPathComponent("workspace-ui", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let project = DeckProject(path: repo.path)

        let t3Host = T3HostAdapter.noop(availability: .available())
        let resolver = ThreadTrackingHostResolver { [repo] snapshot, t3Enabled in
            var map: [String: DeckHost] = [:]
            for agg in snapshot.sessions {
                map[agg.sessionId] = t3Enabled
                    ? .t3(T3ThreadIdentity(threadId: "t3-\(agg.sessionId)", workspaceRoot: repo.path, environmentId: "env"))
                    : .cursor(workspacePath: repo.path)
            }
            return ResolvedSnapshotHosts(hostsBySessionID: map)
        }
        let store = DeckStore(
            t3Host: t3Host,
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [project])),
            defaultProject: nil, hostResolver: resolver, readStateStore: InMemorySessionReadStateStore()
        )

        let ui = DeckViewState()
        let visibility = DeckWindowVisibility(isVisible: true)
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .denied, notifications: .notDetermined),
            signingStatus: .adHoc,
            probes: DeckPermissionProbes(checkAccessibility: { false }, hasBundleIdentifier: { false }, checkNotifications: { $0(.unavailable) })
        )
        let navigation = SettingsNavigationState()
        let loginManager = LaunchAtLoginManager()
        let hotkeyCenter = HotkeyCenter(store: store, backend: FakeHotkeyPlatformBackend())
        let onboarding = HarnessOnboardingController(service: NoopDashboardSetupService())
        let updater = AppUpdater.live(onTerminateForInstall: {})
        let popoverInteraction = PopoverInteractionModel()
        store.registerSurface(popoverInteraction)
        let switcherModel = QuickSwitcherModel(store: store)

        let deckHost = OffscreenViewHost(rootView: DeckView(store: store, ui: ui, visibility: visibility, permissions: permissions))
        defer { deckHost.teardown() }

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T14:10:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:ui-1", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repo.path, title: "Waiting Approval", blockerSummary: "Approve bash"),
                DashboardHostTestHelpers.aggregate(id: "codex:ui-2", harness: TestHarnessFixtures.codex, state: .working, cwd: repo.path, title: "Building Module"),
                DashboardHostTestHelpers.aggregate(id: "agy:ui-3", harness: TestHarnessFixtures.agy, state: .error, cwd: repo.path, title: "Failed Task", errorMessage: "Exit 1")
            ]
        ))
        store.message = "Transient toast"
        deckHost.pumpLayout()

        for enabled in [false, true] {
            XCTAssertTrue(store.edit(.t3IntegrationEnabled(enabled)))
            deckHost.pumpLayout()
            for title in ["控制台", "命令", "灯光"] {
                XCTAssertNil(deckHost.findAccessibilityElement(exactLabel: title, role: .button), title)
            }
            for label in ["搜索会话", "刷新会话和工作区", "切换外观", "打开设置"] {
                XCTAssertFalse(deckHost.findAccessibilityElements(role: .button, labelContains: label).isEmpty, label)
            }
            let running = try XCTUnwrap(deckHost.findControl(exactLabel: "1 个工作中会话（点击定位）", role: .button))
            XCTAssertTrue(running.accessibilityPerformPress())
            deckHost.pumpLayout()
            XCTAssertEqual(store.selectedID, enabled ? "t3:t3-codex:ui-2" : "codex:ui-2")
        }

        let dashHost = OffscreenViewHost(rootView: DashboardView(store: store, ui: ui, editCommands: {}))
        defer { dashHost.teardown() }
        ui.newMode = true; dashHost.pumpLayout()
        ui.newMode = false; dashHost.pumpLayout()

        let commandsHost = OffscreenViewHost(rootView: CommandsView(store: store, hotkeyCenter: hotkeyCenter))
        defer { commandsHost.teardown() }
        commandsHost.pumpLayout()

        let lightingHost = OffscreenViewHost(rootView: Made90LightingEditor(store: store))
        defer { lightingHost.teardown() }
        _ = store.edit(.applyLightingPreset(.focus))
        _ = store.edit(.keyMatrixEnabled(true))
        lightingHost.pumpLayout()

        let popoverHost = OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store, visibility: visibility, permissions: permissions,
                interaction: popoverInteraction, updater: updater,
                onOpenDashboard: {}, onInspectSession: { _ in }, onPrepareCommand: { _, _ in },
                onOpenSettings: { _, _ in }, onDismissIfUnpinned: {}, onQuit: {}
            ),
            size: NSSize(width: 396, height: 640)
        )
        defer { popoverHost.teardown() }
        popoverInteraction.toggleQuickCommands(for: "claude:ui-1"); popoverHost.pumpLayout()
        popoverInteraction.filter = .attention; popoverHost.pumpLayout()
        popoverInteraction.filter = .all; popoverHost.pumpLayout()

        let switcherHost = OffscreenViewHost(
            rootView: QuickSwitcherView(model: switcherModel, visibility: visibility, onActivateItem: { _ in }, onClose: {}),
            size: NSSize(width: 620, height: 460)
        )
        defer { switcherHost.teardown() }
        switcherModel.query = "Waiting"; switcherHost.pumpLayout()
        switcherModel.toggleScope(); switcherHost.pumpLayout()
        switcherModel.resetForPresentation(); switcherHost.pumpLayout()

        let settingsHost = OffscreenViewHost(
            rootView: SettingsWindowView(
                store: store, permissions: permissions, hotkeyCenter: hotkeyCenter,
                navigation: navigation, loginManager: loginManager, harnessOnboarding: onboarding,
                updater: updater, visibility: visibility, screenInventory: ScreenInventoryMonitor()
            ),
            size: NSSize(width: 840, height: 660)
        )
        defer { settingsHost.teardown() }
        for pane in SettingsPane.allCases {
            navigation.navigate(to: pane)
            settingsHost.pumpLayout(duration: 0.02)
        }
        navigation.searchQuery = "灯带"; settingsHost.pumpLayout(duration: 0.02)
        navigation.searchQuery = ""; settingsHost.pumpLayout(duration: 0.02)
    }

    func testHostedDashboardViewPositiveControlReactsToLiveSessionIngest() throws {
        let dir = try makeTempDir(prefix: "e2e-ctrl-dashboard")
        let repo = dir.appendingPathComponent("alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        var prefs = DeckPreferences(projects: [DeckProject(path: repo.path)])
        prefs.ambientEnabled = false
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let ui = DeckViewState()
        let size = NSSize(width: 960, height: 640)
        let liveHost = OffscreenViewHost(rootView: DashboardView(store: store, ui: ui, editCommands: {}).environment(\.deckWindowVisible, false), size: size)
        defer { liveHost.teardown() }

        let before = liveHost.renderSnapshotData()
        XCTAssertFalse(before.isEmpty)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T15:00:00.000Z",
            sessions: [DashboardHostTestHelpers.aggregate(id: "claude:ctrl-1", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repo.path, title: "Live Card")]
        ))

        let afterLive = liveHost.renderSnapshotData()
        let freshHost = OffscreenViewHost(rootView: DashboardView(store: store, ui: ui, editCommands: {}).environment(\.deckWindowVisible, false), size: size)
        defer { freshHost.teardown() }
        let expectedFresh = freshHost.renderSnapshotData()

        XCTAssertNotEqual(before, expectedFresh)
        XCTAssertNotEqual(before, afterLive)
        XCTAssertEqual(afterLive, expectedFresh)
    }

    func testHostedLightingViewReactsToLiveKeyMatrixBoundCount() throws {
        let dir = try makeTempDir(prefix: "e2e-reg-lighting")
        let repo = dir.appendingPathComponent("alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        var prefs = DeckPreferences(projects: [DeckProject(path: repo.path)])
        prefs.ambientEnabled = false
        prefs.lighting.keyMatrixEnabled = true
        prefs.anchors = [DeckAnchor(label: "Alpha", target: .workspace(path: repo.path, preferredHost: .t3), indicatorKey: .numpad1)]

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let liveHost = OffscreenViewHost(rootView: Made90LightingEditor(store: store).environment(\.deckWindowVisible, false), size: NSSize(width: 900, height: 900))
        defer { liveHost.teardown() }

        XCTAssertEqual(store.surfaceSnapshot.keyColors.count, 0)
        XCTAssertNotNil(liveHost.findAccessibilityElement(exactLabel: "已绑定 0 个按键"))

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T15:00:00.000Z",
            sessions: [DashboardHostTestHelpers.aggregate(id: "claude:k1", harness: TestHarnessFixtures.claude, state: .working, cwd: repo.path, title: "Active Key")]
        ))
        XCTAssertEqual(store.surfaceSnapshot.keyColors.count, 1)

        liveHost.pumpLayout()
        XCTAssertNotNil(liveHost.findAccessibilityElement(exactLabel: "已绑定 1 个按键"))
        XCTAssertNil(liveHost.findAccessibilityElement(exactLabel: "已绑定 0 个按键"))
    }

    func testHostedSettingsGeneralPaneReactsToLiveMenuBarIconCount() throws {
        let dir = try makeTempDir(prefix: "e2e-reg-general")
        let repo = dir.appendingPathComponent("alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        var prefs = DeckPreferences(projects: [DeckProject(path: repo.path)])
        prefs.menuBarLightEnabled = true
        var errRule = prefs.menuBarLighting.rule(for: .error)
        errRule.enabled = false
        prefs.menuBarLighting.setRule(errRule, for: .error)

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let nav = SettingsNavigationState()
        let login = LaunchAtLoginManager()
        let updater = AppUpdater.live(onTerminateForInstall: {})
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            signingStatus: .adHoc,
            probes: DeckPermissionProbes(checkAccessibility: { true }, hasBundleIdentifier: { true }, checkNotifications: { $0(.granted) })
        )
        let size = NSSize(width: 720, height: 900)
        let makeView = {
            SettingsGeneralPane(
                store: store, permissions: permissions, navigation: nav,
                loginManager: login, updater: updater, appearanceRaw: .constant(DeckAppearance.system.rawValue)
            ).environment(\.deckWindowVisible, false)
        }

        let liveHost = OffscreenViewHost(rootView: makeView(), size: size)
        defer { liveHost.teardown() }
        let before = liveHost.renderSnapshotData()

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T15:01:00.000Z",
            sessions: [DashboardHostTestHelpers.aggregate(id: "claude:err1", harness: TestHarnessFixtures.claude, state: .error, cwd: repo.path, title: "Boom")]
        ))
        let liveSig = MenuBarStatusSignature(snapshot: store.surfaceSnapshot)
        XCTAssertEqual(liveSig.indicator.count, 1)
        XCTAssertNil(liveSig.lightBar)

        let afterLive = liveHost.renderSnapshotData()
        let freshHost = OffscreenViewHost(rootView: makeView(), size: size)
        defer { freshHost.teardown() }
        let expectedFresh = freshHost.renderSnapshotData()

        XCTAssertNotEqual(before, expectedFresh)
        XCTAssertNotEqual(before, afterLive)
    }

    func testHostedHardwareLightingSubtitleReactsToKeyboardLightStatusTransition() throws {
        let dir = try makeTempDir(prefix: "e2e-reg-hw-subtitle")
        let repo = dir.appendingPathComponent("alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        var prefs = DeckPreferences(projects: [DeckProject(path: repo.path)])
        prefs.ambientEnabled = true
        prefs.nativeAmbient = true
        prefs.lighting = .focus

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        store.ambientMessage = "等待接入 MADE90 键盘（测试提示）"
        let size = NSSize(width: 760, height: 700)
        let makeLighting = { Made90LightingEditor(store: store).environment(\.deckWindowVisible, false) }

        let liveLighting = OffscreenViewHost(rootView: makeLighting(), size: size)
        defer { liveLighting.teardown() }

        XCTAssertEqual(store.surfaceSnapshot.keyboardLightStatus, .factory)
        let lightingBefore = liveLighting.renderSnapshotData()

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T15:02:30.000Z",
            sessions: [DashboardHostTestHelpers.aggregate(id: "claude:focus-1", harness: TestHarnessFixtures.claude, state: .working, cwd: repo.path, title: "Focus Active")]
        ))
        XCTAssertEqual(store.surfaceSnapshot.keyboardLightStatus, .waiting)

        let lightingWaiting = liveLighting.renderSnapshotData()
        let freshLightingWaiting = OffscreenViewHost(rootView: makeLighting(), size: size)
        defer { freshLightingWaiting.teardown() }
        XCTAssertNotEqual(lightingBefore, lightingWaiting)
        XCTAssertEqual(lightingWaiting, freshLightingWaiting.renderSnapshotData())

        store.ambientLive.update(AmbientLiveSnapshot(rgb: nil, label: "MADE90 已连接", hardwareActive: true))
        XCTAssertEqual(store.surfaceSnapshot.keyboardLightStatus, .connected)

        let lightingConnected = liveLighting.renderSnapshotData()
        let freshLightingConnected = OffscreenViewHost(rootView: makeLighting(), size: size)
        defer { freshLightingConnected.teardown() }
        XCTAssertNotEqual(lightingWaiting, lightingConnected)
        XCTAssertEqual(lightingConnected, freshLightingConnected.renderSnapshotData())
    }

    func testHostedMacMenuBarLightStudioReactsToLiveSessionState() throws {
        let dir = try makeTempDir(prefix: "e2e-reg-menubar-light")
        let repo = dir.appendingPathComponent("alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        var prefs = DeckPreferences(projects: [DeckProject(path: repo.path)])
        prefs.menuBarLightEnabled = true

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let size = NSSize(width: 720, height: 800)
        let inventory = ScreenInventoryMonitor(readEnvironment: {
            ScreenEnvironment(displays: ScreenDisplayIdentity.connectedDisplays(), reduceTransparency: false, reduceMotion: false)
        })
        let makeView = { MacMenuBarLightStudioContent(store: store, screenInventory: inventory).environment(\.deckWindowVisible, false) }

        let liveHost = OffscreenViewHost(rootView: makeView(), size: size)
        defer { liveHost.teardown() }
        let before = liveHost.renderSnapshotData()

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T15:03:00.000Z",
            sessions: [DashboardHostTestHelpers.aggregate(id: "claude:w1", harness: TestHarnessFixtures.claude, state: .working, cwd: repo.path, title: "Working Now")]
        ))

        let afterLive = liveHost.renderSnapshotData()
        let freshHost = OffscreenViewHost(rootView: makeView(), size: size)
        defer { freshHost.teardown() }
        let expectedFresh = freshHost.renderSnapshotData()

        XCTAssertNotEqual(before, expectedFresh)
        XCTAssertNotEqual(before, afterLive)
    }

    func testHostedSettingsWorkspacesPaneReactsToLiveSessionDerivedProjects() throws {
        let dir = try makeTempDir(prefix: "e2e-reg-workspaces")
        let repo = dir.appendingPathComponent("live-derived-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        var prefs = DeckPreferences(projects: [])
        prefs.watchAllT3Projects = false

        let store = DeckStore(
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let nav = SettingsNavigationState()
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            signingStatus: .adHoc,
            probes: DeckPermissionProbes(checkAccessibility: { true }, hasBundleIdentifier: { true }, checkNotifications: { $0(.granted) })
        )
        let hotkeyCenter = HotkeyCenter(store: store, backend: FakeHotkeyPlatformBackend())
        let size = NSSize(width: 760, height: 800)
        let makeView = {
            SettingsWorkspacesAndAnchorsPane(store: store, permissions: permissions, hotkeyCenter: hotkeyCenter, navigation: nav)
                .environment(\.deckWindowVisible, false)
        }

        let liveHost = OffscreenViewHost(rootView: makeView(), size: size)
        defer { liveHost.teardown() }
        XCTAssertTrue(store.allProjects.isEmpty)
        let before = liveHost.renderSnapshotData()

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T15:04:00.000Z",
            sessions: [DashboardHostTestHelpers.aggregate(id: "claude:ws1", harness: TestHarnessFixtures.claude, state: .working, cwd: repo.path, title: "Live WS")]
        ))
        XCTAssertEqual(store.allProjects.count, 1)

        let afterLive = liveHost.renderSnapshotData()
        let freshHost = OffscreenViewHost(rootView: makeView(), size: size)
        defer { freshHost.teardown() }
        let expectedFresh = freshHost.renderSnapshotData()

        XCTAssertNotEqual(before, expectedFresh)
        XCTAssertEqual(afterLive, expectedFresh)
    }

    func testHostedQuickSwitcherViewUpdatesEmptyTitleAfterFirstEmptySnapshot() async throws {
        let stream = RecordingMonitorStream()
        let store = DeckStore(
            monitor: stream, t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let model = QuickSwitcherModel(store: store)
        let visibility = DeckWindowVisibility(isVisible: false)

        store.startMonitoring()
        stream.yield(.connected)
        await DashboardHostTestHelpers.waitUntil { store.monitorStatusSlice.isMonitorConnected }

        let size = NSSize(width: 596, height: 428)
        let makeView = { QuickSwitcherView(model: model, visibility: visibility, onActivateItem: { _ in }, onClose: {}) }
        let liveHost = OffscreenViewHost(rootView: makeView(), size: size)
        defer {
            liveHost.teardown()
            store.stopMonitoring(synchronously: true)
        }

        XCTAssertNil(store.monitorStatusSlice.lastRefresh)
        let before = liveHost.renderSnapshotData()

        stream.yield(.snapshot(MonitorSnapshot(capturedAt: "2026-12-25T15:05:00.000Z", sessions: [])))
        await DashboardHostTestHelpers.waitUntil { store.monitorStatusSlice.lastRefresh != nil }

        let afterLive = liveHost.renderSnapshotData()
        let freshHost = OffscreenViewHost(rootView: makeView(), size: size)
        defer { freshHost.teardown() }
        let expectedFresh = freshHost.renderSnapshotData()

        XCTAssertNotEqual(before, expectedFresh)
        XCTAssertNotEqual(before, afterLive)
    }

    // MARK: - 2. Settings Window Login Manager & MenuBar Popover / QuickSwitcher Flows (4 tests)

    func testSettingsWindowRefreshesLoginManagerOnAppBecomeActiveWhenVisibleWithoutDuplicatingPermissions() throws {
        ensureHeadlessTestAppPolicy()
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let hotkeyCenter = HotkeyCenter(store: store, backend: FakeHotkeyPlatformBackend())

        let permProbes = ComponentAtomicBox(0)
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            signingStatus: .adHoc, coalescingInterval: 0,
            probes: DeckPermissionProbes(
                checkAccessibility: { permProbes.mutate { $0 += 1 }; return true },
                hasBundleIdentifier: { true }, checkNotifications: { $0(.granted) }
            )
        )

        var currentLoginStatus: SMAppService.Status = .requiresApproval
        var loginRefreshCalls = 0
        let loginManager = LaunchAtLoginManager {
            loginRefreshCalls += 1
            return currentLoginStatus
        }
        let center = NotificationCenter()
        let onboarding = HarnessOnboardingController(service: NoopDashboardSetupService())
        let updater = AppUpdater.live(onTerminateForInstall: {})
        let suiteName = "agentdeck.test.login-active.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let controller = SettingsWindowController(
            store: store, permissions: permissions, hotkeyCenter: hotkeyCenter,
            harnessOnboarding: onboarding, updater: updater, screenInventory: ScreenInventoryMonitor(),
            loginManager: loginManager, notificationCenter: center,
            frameAutosaveName: "", userDefaults: isolatedDefaults
        )
        defer { controller.close() }

        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(loginRefreshCalls, 0)

        controller.open(pane: .general)
        let loginCallsAfterOpen = loginRefreshCalls
        let permCallsAfterOpen = permProbes.get()
        XCTAssertGreaterThanOrEqual(loginCallsAfterOpen, 1)
        XCTAssertTrue(loginManager.isEnabled)
        XCTAssertTrue(loginManager.requiresApproval)

        currentLoginStatus = .enabled
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(loginRefreshCalls, loginCallsAfterOpen + 1)
        XCTAssertTrue(loginManager.isEnabled)
        XCTAssertFalse(loginManager.requiresApproval)
        XCTAssertEqual(permProbes.get(), permCallsAfterOpen)

        controller.close()
        currentLoginStatus = .notRegistered
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(loginRefreshCalls, loginCallsAfterOpen + 1)
        XCTAssertTrue(loginManager.isEnabled)
    }

    func testMenuBarPopoverPinningKeyboardNavAndStaleProjectFilter() async throws {
        ensureHeadlessTestAppPolicy()
        let dir = try makeTempDir(prefix: "e2e-j3-popover")
        let repoA = dir.appendingPathComponent("alpha", isDirectory: true)
        let repoB = dir.appendingPathComponent("beta", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        let projA = DeckProject(path: repoA.path)
        let projB = DeckProject(path: repoB.path)

        let router = RecordingInteractiveHostRouter()
        let resolver = ThreadTrackingHostResolver { [repoA, repoB] snapshot, _ in
            var map: [String: DeckHost] = [:]
            for agg in snapshot.sessions {
                if agg.sessionId == "claude:p1" {
                    map[agg.sessionId] = .t3(T3ThreadIdentity(threadId: "t3-p1", workspaceRoot: repoA.path))
                } else {
                    map[agg.sessionId] = .cursor(workspacePath: repoB.path)
                }
            }
            return ResolvedSnapshotHosts(hostsBySessionID: map)
        }
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [projA, projB])),
            defaultProject: nil, hostResolver: resolver, hostRouter: router,
            readStateStore: InMemorySessionReadStateStore()
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T12:00:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:p1", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repoA.path, title: "Urgent T3", updatedAt: "2026-12-25T12:00:00.000Z"),
                DashboardHostTestHelpers.aggregate(id: "codex:p2", harness: TestHarnessFixtures.codex, state: .working, cwd: repoB.path, title: "Working Secondary", updatedAt: "2026-12-25T11:59:00.000Z")
            ]
        ))

        let backend = InteractiveDismissBackend()
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            signingStatus: .adHoc,
            probes: DeckPermissionProbes(checkAccessibility: { true }, hasBundleIdentifier: { true }, checkNotifications: { $0(.granted) })
        )
        let updater = AppUpdater.live(onTerminateForInstall: {})
        var preparedCommands: [(String, String)] = []
        var visibilityLog: [Bool] = []

        let menuBar = MenuBarController(
            store: store, permissions: permissions, updater: updater,
            actions: .init(
                openDashboard: {}, openQuickSwitcher: {}, inspectSession: { _ in },
                prepareCommand: { session, prompt in preparedCommands.append((session.id, prompt)) },
                openSettings: { _, _ in }, openUpdates: { _ in }, quit: {}
            ),
            monitorBackend: backend
        )
        defer { menuBar.shutdown() }
        menuBar.onVisibilityChanged = { visibilityLog.append($0) }

        menuBar.openPanel()
        XCTAssertTrue(menuBar.isPanelVisible)
        XCTAssertEqual(backend.totalActiveCount, 3)
        XCTAssertEqual(visibilityLog, [true])

        let popoverPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NonActivatingFloatingPanel }
                .first { $0.configuration == .menuBarPopover && $0.isVisible }
        )

        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_ANSI_P), modifiers: [.command], characters: "p", windowNumber: popoverPanel.windowNumber))
        XCTAssertTrue(menuBar.isPinned)
        backend.fireGlobalMouseDown()
        backend.fireWorkspaceActivation(pid: 99_999)
        await Task.yield()
        XCTAssertTrue(menuBar.isPanelVisible)

        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_DownArrow), windowNumber: popoverPanel.windowNumber))
        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_DownArrow), windowNumber: popoverPanel.windowNumber))
        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_UpArrow), windowNumber: popoverPanel.windowNumber))

        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_ANSI_K), modifiers: [.command], characters: "k", windowNumber: popoverPanel.windowNumber))
        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_Escape), windowNumber: popoverPanel.windowNumber))
        XCTAssertTrue(menuBar.isPanelVisible)

        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_Tab), windowNumber: popoverPanel.windowNumber))
        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_Escape), windowNumber: popoverPanel.windowNumber))
        XCTAssertTrue(menuBar.isPanelVisible)

        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_ANSI_P), modifiers: [.command], characters: "p", windowNumber: popoverPanel.windowNumber))
        XCTAssertFalse(menuBar.isPinned)
        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_Return), windowNumber: popoverPanel.windowNumber))
        XCTAssertFalse(menuBar.isPanelVisible)
        XCTAssertEqual(backend.totalActiveCount, 0)
        await DashboardHostTestHelpers.waitUntil { !router.snapshotJumpedSessionIDs().isEmpty }
        XCTAssertEqual(router.snapshotJumpedSessionIDs().last, "t3:t3-p1")

        menuBar.openPanel()
        XCTAssertTrue(menuBar.isPanelVisible)
        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_Escape), windowNumber: popoverPanel.windowNumber))
        XCTAssertFalse(menuBar.isPanelVisible)
        XCTAssertEqual(backend.totalActiveCount, 0)

        let standaloneInteraction = PopoverInteractionModel()
        store.registerSurface(standaloneInteraction)
        standaloneInteraction.selectedProjectID = UUID()
        XCTAssertNil(standaloneInteraction.effectiveProjectID(in: store))
        let rendered = standaloneInteraction.partitionItems(in: store)
        XCTAssertEqual((rendered.attention + rendered.secondary).map(\.id), ["t3:t3-p1", "codex:p2"])
        standaloneInteraction.moveFocus(by: 1, store: store)
        XCTAssertEqual(standaloneInteraction.focusedSession(in: store)?.id, "t3:t3-p1")
        standaloneInteraction.moveFocus(by: 1, store: store)
        XCTAssertEqual(standaloneInteraction.focusedSession(in: store)?.id, "codex:p2")
        standaloneInteraction.moveFocus(by: -1, store: store)
        XCTAssertEqual(standaloneInteraction.focusedSession(in: store)?.id, "t3:t3-p1")
        XCTAssertTrue(preparedCommands.isEmpty)
    }

    func testQuickCommandPrepareAndConfirmationPanelFullLifecycle() async throws {
        ensureHeadlessTestAppPolicy()
        let dir = try makeTempDir(prefix: "e2e-j3-confirm")
        let repo = dir.appendingPathComponent("confirm-ws", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let project = DeckProject(path: repo.path)

        let router = RecordingInteractiveHostRouter()
        let performer = RecordingHostActionPerformer(hostKind: .t3, isAvailable: true)
        let resolver = ThreadTrackingHostResolver { [repo] snapshot, _ in
            var map: [String: DeckHost] = [:]
            for agg in snapshot.sessions {
                map[agg.sessionId] = .t3(T3ThreadIdentity(threadId: "t3-thread-1", workspaceRoot: repo.path, environmentId: "env-1"))
            }
            return ResolvedSnapshotHosts(hostsBySessionID: map)
        }
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [project])),
            defaultProject: nil, hostResolver: resolver, hostRouter: router,
            readStateStore: InMemorySessionReadStateStore(), actionPerformers: [performer]
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T12:10:00.000Z",
            sessions: [DashboardHostTestHelpers.aggregate(id: "claude:t3-1", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repo.path, title: "Confirm Target")]
        ))

        let backend = InteractiveDismissBackend()
        let ownPID: pid_t = 4444
        let controller = CommandConfirmationPanelController(store: store, monitorBackend: backend, currentProcessIdentifier: { ownPID })

        store.prepareSend("Check test status")
        let intent1 = try XCTUnwrap(store.commandGateSlice.intent)
        controller.present(intent: intent1)
        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(controller.handleKeyEquivalent(keyCode: UInt16(kVK_Escape), modifiers: []))
        XCTAssertFalse(controller.isVisible)
        XCTAssertNil(store.commandGateSlice.intent)
        XCTAssertEqual(backend.totalActiveCount, 0)

        store.prepareSend("Ship verified patch")
        let intent2 = try XCTUnwrap(store.commandGateSlice.intent)
        controller.present(intent: intent2)
        XCTAssertTrue(controller.handleKeyEquivalent(keyCode: UInt16(kVK_Return), modifiers: [.command]))
        XCTAssertFalse(controller.isVisible)
        await DashboardHostTestHelpers.waitUntil { !store.commandGateSlice.isSending && !store.commandGateSlice.recentActions.isEmpty }
        XCTAssertEqual(performer.snapshotPerformedIntents().map(\.prompt), ["Ship verified patch"])
        XCTAssertEqual(router.snapshotJumpedT3Threads(), ["t3-thread-1"])
        XCTAssertEqual(store.commandGateSlice.recentActions.first?.succeeded, true)

        store.prepareSend("Cancel on switch")
        let intent3 = try XCTUnwrap(store.commandGateSlice.intent)
        controller.present(intent: intent3)
        backend.fireWorkspaceActivation(pid: ownPID)
        await Task.yield()
        XCTAssertTrue(controller.isVisible)
        XCTAssertNotNil(store.commandGateSlice.intent)

        backend.fireWorkspaceActivation(pid: 8888)
        await Task.yield()
        XCTAssertFalse(controller.isVisible)
        XCTAssertNil(store.commandGateSlice.intent)
        XCTAssertEqual(backend.totalActiveCount, 0)

        store.prepareSend("Cancel on outside click")
        let intent4 = try XCTUnwrap(store.commandGateSlice.intent)
        controller.present(intent: intent4)
        let panelFrame = NSRect(x: 400, y: 400, width: 500, height: 360)
        XCTAssertFalse(controller.handleOutsideClick(atScreenPoint: NSPoint(x: 450, y: 450), panelFrame: panelFrame))
        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(controller.handleOutsideClick(atScreenPoint: NSPoint(x: 50, y: 50), panelFrame: panelFrame))
        XCTAssertFalse(controller.isVisible)
        XCTAssertNil(store.commandGateSlice.intent)
    }

    func testQuickSwitcherEndToEndSearchNavJumpReopenAndEscDismiss() async throws {
        ensureHeadlessTestAppPolicy()
        let dir = try makeTempDir(prefix: "e2e-j4-qs")
        let repoA = dir.appendingPathComponent("alpha", isDirectory: true)
        let repoB = dir.appendingPathComponent("beta", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)

        let router = RecordingInteractiveHostRouter()
        let resolver = ThreadTrackingHostResolver { [repoA, repoB] snapshot, _ in
            var map: [String: DeckHost] = [:]
            for agg in snapshot.sessions {
                switch agg.sessionId {
                case "claude:alpha-1": map[agg.sessionId] = .cursor(workspacePath: repoA.path)
                case "codex:alpha-2": map[agg.sessionId] = .codexDesktop(nativeSessionId: "alpha-2", workspacePath: repoA.path)
                case "agy:beta-statusonly": map[agg.sessionId] = .statusOnly(kind: .observer)
                default: map[agg.sessionId] = .cursor(workspacePath: repoB.path)
                }
            }
            return ResolvedSnapshotHosts(hostsBySessionID: map)
        }
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [DeckProject(path: repoA.path), DeckProject(path: repoB.path)])),
            defaultProject: nil, hostResolver: resolver, hostRouter: router,
            readStateStore: InMemorySessionReadStateStore()
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T13:00:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:alpha-1", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repoA.path, title: "Alpha First", updatedAt: "2026-12-25T13:02:00.000Z"),
                DashboardHostTestHelpers.aggregate(id: "codex:alpha-2", harness: TestHarnessFixtures.codex, state: .finished, reason: "turn_completed", cwd: repoA.path, title: "Alpha Second", updatedAt: "2026-12-25T13:01:00.000Z"),
                DashboardHostTestHelpers.aggregate(id: "agy:beta-statusonly", harness: TestHarnessFixtures.agy, state: .working, cwd: repoB.path, title: "Beta Observer", updatedAt: "2026-12-25T13:00:00.000Z")
            ]
        ))

        let backend = InteractiveDismissBackend()
        let controller = QuickSwitcherPanelController(store: store, monitorBackend: backend, currentProcessIdentifier: { 7777 })
        defer { controller.close() }

        controller.show()
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.model.focusTrigger, 1)
        XCTAssertEqual(controller.model.query, "")
        XCTAssertEqual(backend.totalActiveCount, 3)

        let qsPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NonActivatingFloatingPanel }
                .first { $0.configuration == .spotlightUtility && $0.isVisible }
        )
        let initialHostingController = try XCTUnwrap(qsPanel.contentViewController)

        controller.model.query = "alpha"
        XCTAssertEqual(controller.model.results.map(\.id), ["claude:alpha-1", "codex:alpha-2"])
        XCTAssertEqual(controller.model.selectedSessionID, "claude:alpha-1")

        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_DownArrow), windowNumber: qsPanel.windowNumber))
        XCTAssertEqual(controller.model.selectedSessionID, "codex:alpha-2")
        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_UpArrow), windowNumber: qsPanel.windowNumber))
        XCTAssertEqual(controller.model.selectedSessionID, "claude:alpha-1")
        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_DownArrow), windowNumber: qsPanel.windowNumber))
        XCTAssertEqual(controller.model.selectedSessionID, "codex:alpha-2")

        router.simulateNextJumpFailure()
        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_Return), windowNumber: qsPanel.windowNumber))
        XCTAssertFalse(controller.isVisible)
        await DashboardHostTestHelpers.waitUntil { controller.isVisible }
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(backend.totalActiveCount, 3)
        XCTAssertEqual(controller.model.query, "alpha")
        XCTAssertEqual(controller.model.selectedSessionID, "codex:alpha-2")
        XCTAssertTrue(controller.model.statusHint?.contains("按回车重试") == true)
        XCTAssertEqual(store.finishedCount, 1)

        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_Return), windowNumber: qsPanel.windowNumber))
        XCTAssertFalse(controller.isVisible)
        XCTAssertEqual(backend.totalActiveCount, 0)
        await DashboardHostTestHelpers.waitUntil { store.finishedCount == 0 }
        XCTAssertEqual(router.snapshotJumpedSessionIDs(), ["codex:alpha-2", "codex:alpha-2"])
        XCTAssertFalse(try XCTUnwrap(store.sessions.first(where: { $0.id == "codex:alpha-2" })).hasUnseenFinished)

        controller.show()
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.model.focusTrigger, 2)
        XCTAssertEqual(controller.model.query, "")
        XCTAssertEqual(controller.model.results.count, 3)
        XCTAssertTrue(qsPanel.contentViewController === initialHostingController)

        controller.model.query = "Observer"
        XCTAssertEqual(controller.model.selectedSessionID, "agy:beta-statusonly")
        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_Return), windowNumber: qsPanel.windowNumber))
        await DashboardHostTestHelpers.waitUntil { controller.model.statusHint != nil }
        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(controller.model.statusHint?.contains(DeckHost.statusOnlyHint) == true)

        XCTAssertNil(backend.fireLocalKeyDown(keyCode: UInt16(kVK_Escape), windowNumber: qsPanel.windowNumber))
        XCTAssertFalse(controller.isVisible)
        XCTAssertEqual(backend.totalActiveCount, 0)
    }

    // MARK: - 3. Command Targets, Confirmation Sheets & Command Settings Editing (10 tests)

    func testDashboardCommandRejectsTheOldButtonAfterSelectionFallsBack() throws {
        let dir = try makeTempDir(prefix: "dashboard-missing-target")
        let performer = RecordingHostActionPerformer()
        let store = commandStore(in: dir, performer: performer)
        let ui = DeckViewState()
        ui.isHostActionDeckExpanded = true
        let dashboard = OffscreenViewHost(rootView: DashboardView(store: store, ui: ui, editCommands: {}))
        defer { dashboard.teardown() }
        XCTAssertEqual(store.selection?.id, "t3:thread-A")
        let oldButton = try XCTUnwrap(dashboard.findControl(exactLabel: "快捷命令 C1：代码审查", role: .button))
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-25T12:11:00.000Z", sessions: [
            DashboardHostTestHelpers.aggregate(id: "codex:beta", harness: TestHarnessFixtures.codex, state: .working, cwd: dir.path, title: "Beta")
        ]))
        XCTAssertEqual(store.selection?.id, "t3:thread-B")
        XCTAssertTrue(oldButton.accessibilityPerformPress())
        XCTAssertNil(store.intent)
        XCTAssertEqual(store.selection?.id, "t3:thread-B")
        XCTAssertTrue(performer.snapshotPerformedIntents().isEmpty)
    }

    func testMenuCommandDoesNotFallBackToSelectedSessionWhenItsTargetDisappears() throws {
        let dir = try makeTempDir(prefix: "command-missing-target")
        let performer = RecordingHostActionPerformer()
        let store = commandStore(in: dir, performer: performer)
        let interaction = PopoverInteractionModel()
        interaction.toggleQuickCommands(for: "t3:thread-B")
        let menu = commandMenu(store: store, interaction: interaction)
        defer { menu.teardown() }
        let button = try XCTUnwrap(menu.findAccessibilityElement(exactLabel: "快捷命令 C2：运行测试", role: .button))
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T12:11:00.000Z",
            sessions: [DashboardHostTestHelpers.aggregate(id: "claude:alpha", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: dir.path, title: "Alpha")]
        ))
        XCTAssertEqual(store.selection?.id, "t3:thread-A")
        XCTAssertTrue(button.accessibilityPerformPress())
        XCTAssertNil(store.intent)
        XCTAssertTrue(performer.snapshotPerformedIntents().isEmpty)
    }

    func testCancelledShortcutPanelCannotConfirmANewerDashboardCommand() async throws {
        ensureHeadlessTestAppPolicy()
        let dir = try makeTempDir(prefix: "command-panel")
        let performer = RecordingHostActionPerformer()
        let store = commandStore(in: dir, performer: performer)
        let panel = CommandConfirmationPanelController(store: store, monitorBackend: InteractiveDismissBackend())
        XCTAssertTrue(store.triggerT3HostCommandShortcut(id: store.preferences.commands[1].id))
        panel.present(intent: try XCTUnwrap(store.intent))
        panel.cancelPending()

        store.selectSession("codex:beta")
        store.input(.command(0))
        let pending = try XCTUnwrap(store.intent)
        panel.confirmAndSend()
        await DashboardHostTestHelpers.waitUntil { !store.isSending }
        XCTAssertTrue(performer.snapshotPerformedIntents().isEmpty)
        XCTAssertEqual(store.intent?.id, pending.id)
    }

    func testEditedCommandsRequireConfirmationForTheDashboardOrMenuBarTarget() async throws {
        let repo = DeckProject(path: try makeTempDir().path)
        let performer = RecordingHostActionPerformer()
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [repo])),
            defaultProject: nil,
            hostResolver: StaticMapHostResolver(hosts: [
                "claude:a": .t3(T3ThreadIdentity(threadId: "thread-a", workspaceRoot: repo.path)),
                "codex:b": .t3(T3ThreadIdentity(threadId: "thread-b", workspaceRoot: repo.path))
            ]),
            hostRouter: RecordingInteractiveHostRouter(), readStateStore: InMemorySessionReadStateStore(),
            actionPerformers: [performer], made90PresenceProbe: .constant(false)
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T08:00:00.000Z", sessions: [
            DashboardHostTestHelpers.aggregate(id: "claude:a", harness: TestHarnessFixtures.claude, state: .working, cwd: repo.path, title: "控制台目标"),
            DashboardHostTestHelpers.aggregate(id: "codex:b", harness: TestHarnessFixtures.codex, state: .working, cwd: repo.path, title: "菜单栏目标")
        ]))
        store.selectSession("t3:thread-a", acknowledge: false)
        let ui = DeckViewState()
        ui.isHostActionDeckExpanded = true
        let dashboard = OffscreenViewHost(rootView: DashboardView(store: store, ui: ui, editCommands: {}))
        let interaction = PopoverInteractionModel()
        let menu = commandMenu(store: store, interaction: interaction)
        let settings = OffscreenViewHost(rootView: ScrollView { CommandsView(store: store, hotkeyCenter: HotkeyCenter(store: store)) })
        defer { settings.teardown(); menu.teardown(); dashboard.teardown() }
        let editor = try XCTUnwrap(settings.allViews().compactMap { $0 as? NSTextView }.first {
            $0.string == DeckCommand.defaults[0].prompt
        })
        func edit(_ prompt: String) {
            editor.insertText(prompt, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            XCTAssertNil(store.commandGateSlice.intent)
            XCTAssertTrue(performer.snapshotPerformedIntents().isEmpty)
        }
        func inspectConfirmation(target: String, prompt: String, action: String) throws {
            let intent = try XCTUnwrap(store.commandGateSlice.intent)
            let sheet = OffscreenViewHost(rootView: ConfirmationSheet(
                intent: intent, onCancel: store.cancelIntent, onConfirm: { store.confirm(intent) }
            ))
            defer { sheet.teardown() }
            XCTAssertNotNil(sheet.findAccessibilityElement(exactLabel: target))
            XCTAssertNotNil(sheet.findAccessibilityElement(exactLabel: prompt))
            XCTAssertTrue(performer.snapshotPerformedIntents().isEmpty)
            let button = try XCTUnwrap(sheet.findAccessibilityElements(role: .button, labelContains: action).first)
            XCTAssertTrue(button.accessibilityPerformPress())
        }

        edit("核对当前改动")
        let pad = try XCTUnwrap(dashboard.findControl(exactLabel: "快捷命令 C1：代码审查", role: .button))
        XCTAssertTrue(pad.accessibilityPerformPress())
        try inspectConfirmation(target: "控制台目标", prompt: "核对当前改动", action: "取消")
        XCTAssertNil(store.commandGateSlice.intent)
        XCTAssertTrue(performer.snapshotPerformedIntents().isEmpty)

        interaction.focusedSessionID = "t3:thread-b"
        menu.pumpLayout()
        let drawer = try XCTUnwrap(menu.findControl(exactLabel: "向「菜单栏目标」发送快捷命令", role: .button))
        XCTAssertTrue(drawer.accessibilityPerformPress())
        menu.pumpLayout()
        let command = try XCTUnwrap(menu.findAccessibilityElement(exactLabel: "快捷命令 C1：代码审查", role: .button))
        edit("只列出本次改动的风险")
        XCTAssertTrue(command.accessibilityPerformPress())
        try inspectConfirmation(target: "菜单栏目标", prompt: "只列出本次改动的风险", action: "确认发送")
        await DashboardHostTestHelpers.waitUntil { !store.commandGateSlice.isSending }
        let sent = performer.snapshotPerformedIntents()
        XCTAssertEqual(sent.map(\.prompt), ["只列出本次改动的风险"])
        guard case .existing(let id, _, _) = sent.first?.target else { return XCTFail("需要明确的目标会话") }
        XCTAssertEqual(id, "thread-b")
    }

    func testOfflineCommandCardsRecordThroughRestartAndOnlyRegisteredKeyRequestsConfirmation() throws {
        let dir = try makeTempDir()
        let url = dir.appendingPathComponent("preferences.json")
        let repo = DeckProject(path: dir.path)
        var preferences = DeckPreferences(projects: [repo])
        preferences.t3IntegrationEnabled = false
        preferences.globalHotkeys = true
        preferences.commands[0].prompt = "列出未通过的测试"
        try PreferenceStore(url: url).saveSynchronously(preferences)
        let performer = RecordingHostActionPerformer()
        func load() -> (DeckStore, HotkeyCenter, FakeHotkeyPlatformBackend) {
            let store = DeckStore(
                t3Host: .noop(availability: .available()),
                persistence: PreferenceStore(url: url, writeMode: .asynchronous),
                defaultProject: nil,
                hostResolver: StaticMapHostResolver(hosts: [
                    "claude:one": .t3(.init(threadId: "thread-one", workspaceRoot: repo.path))
                ]),
                hostRouter: RecordingInteractiveHostRouter(), readStateStore: InMemorySessionReadStateStore(),
                actionPerformers: [performer], made90PresenceProbe: .constant(false)
            )
            let backend = FakeHotkeyPlatformBackend()
            let center = HotkeyCenter(store: store, backend: backend)
            store.preferencesChanged = { [weak center] in center?.sync() }
            center.sync()
            return (store, center, backend)
        }
        let (store, center, backend) = load()
        let navigation = SettingsNavigationState()
        navigation.navigate(to: .commands)
        let host = OffscreenViewHost(
            rootView: SettingsWindowView(
                store: store,
                permissions: DeckPermissionsMonitor(initialSnapshot: .init(accessibility: .granted, notifications: .granted), signingStatus: .adHoc),
                hotkeyCenter: center, navigation: navigation,
                loginManager: LaunchAtLoginManager(statusProvider: { .notRegistered }),
                harnessOnboarding: HarnessOnboardingController(service: NoopDashboardSetupService()),
                updater: AppUpdater.live(onTerminateForInstall: {}), visibility: DeckWindowVisibility(isVisible: true),
                screenInventory: ScreenInventoryMonitor()
            ),
            size: NSSize(width: 740, height: 560)
        )
        defer { host.teardown() }
        let buttons = host.findAccessibilityElements(role: .button, labelContains: "录制「C")
        for position in 1...7 {
            XCTAssertTrue(buttons.contains { $0.accessibilityLabel()?.contains("录制「C\(position) ·") == true })
        }
        func press(_ action: String) throws {
            let button = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "\(action)「C1 ·").first)
            XCTAssertTrue(button.accessibilityPerformPress())
            host.pumpLayout()
        }
        func record(_ number: Int) throws {
            try press("录制")
            let key = try XCTUnwrap(HotkeyShortcut.functionKey(number))
            XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: key.keyCode, specialFunctionNumber: number)))
            host.pumpLayout()
            let recorder = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "录制「C1 ·").first)
            XCTAssertEqual(recorder.accessibilityValue() as? String, "F\(number)")
        }
        try record(13)
        try press("解除")
        XCTAssertTrue(host.findAccessibilityElements(role: .button, labelContains: "解除「C1").isEmpty)
        try record(14)
        try record(15)
        try press("录制")
        navigation.navigate(to: .general)
        host.pumpLayout()
        XCTAssertFalse(backend.simulateKeyDown(.init(keyCode: UInt16(kVK_Delete))))
        XCTAssertTrue(backend.registeredByToken.isEmpty)
        XCTAssertNil(store.intent)
        store.flushPersistence()

        let (reopened, liveCenter, liveBackend) = load()
        XCTAssertTrue(liveBackend.registeredByToken.isEmpty)
        XCTAssertTrue(reopened.edit(.t3IntegrationEnabled(true)))
        let f15 = try XCTUnwrap(HotkeyShortcut.functionKey(15))
        XCTAssertEqual(Array(liveBackend.registeredByToken.values), [f15.combo])
        reopened.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T08:00:00.000Z", sessions: [
            DashboardHostTestHelpers.aggregate(id: "claude:one", harness: TestHarnessFixtures.claude, state: .working, cwd: repo.path, title: "测试项目")
        ]))
        reopened.selectSession("claude:one", acknowledge: false)
        var presented: ActionIntent?
        liveCenter.onPresentCommandConfirmation = { presented = $0 }
        liveBackend.simulateHotKeyPress(token: try XCTUnwrap(liveBackend.registeredByToken.keys.first))
        let confirmation = try XCTUnwrap(presented)
        XCTAssertEqual(confirmation.prompt, "列出未通过的测试")
        guard case .existing(let target, _, _) = confirmation.target else { return XCTFail("应确认目标会话") }
        XCTAssertEqual(target, "thread-one")
        reopened.cancelIntent()
        XCTAssertNil(reopened.intent)
        XCTAssertTrue(performer.snapshotPerformedIntents().isEmpty)
    }

    func testRejectedCommandEditsSurviveReopeningAndRetryOnlyTheCurrentInput() throws {
        let url = try makeTempDir().appendingPathComponent("preferences.json")
        let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
        try persistence.saveSynchronously(DeckPreferences(projects: []))
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable), persistence: persistence,
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let center = HotkeyCenter(store: store)
        func openEditor() -> OffscreenViewHost<some View> {
            OffscreenViewHost(rootView: ScrollView { CommandsView(store: store, hotkeyCenter: center) })
        }
        let original = try Data(contentsOf: url)
        let damaged = Data("{invalid".utf8)
        try damaged.write(to: url)
        let c2 = store.preferences.commands[1]
        let host = openEditor()
        let editor = try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextView }.first { $0.string == c2.prompt })
        for text in ["临时正文", "最后的正文"] {
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            host.pumpLayout()
            XCTAssertEqual(editor.string, text)
        }
        let name = try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextField }.first { $0.stringValue == c2.title })
        XCTAssertTrue(host.makeFirstResponder(name))
        let input = try XCTUnwrap(name.currentEditor() as? NSTextView)
        input.insertText("新名称", replacementRange: NSRange(location: 0, length: input.string.utf16.count))
        host.teardown()
        let reopened = openEditor()
        defer { reopened.teardown() }
        XCTAssertTrue(reopened.allViews().compactMap { $0 as? NSTextView }.contains { $0.string == "最后的正文" })
        XCTAssertTrue(reopened.allViews().compactMap { $0 as? NSTextField }.contains { $0.stringValue == "新名称" })
        XCTAssertFalse(reopened.findAccessibilityElements(labelContains: "未保存").isEmpty)
        XCTAssertEqual(store.preferences.commands[1], c2)
        store.flushPersistence()
        XCTAssertEqual(try Data(contentsOf: url), damaged)
        try original.write(to: url)
        let retry = try XCTUnwrap(reopened.findAccessibilityElement(exactLabel: "重试保存 C2", role: .button))
        XCTAssertTrue(retry.accessibilityPerformPress())
        store.flushPersistence()
        reopened.pumpLayout()
        let saved = persistence.load(defaultProject: nil).value.commands[1]
        XCTAssertEqual(saved.title, "新名称")
        XCTAssertEqual(saved.prompt, "最后的正文")
        XCTAssertTrue(reopened.findAccessibilityElements(labelContains: "重试保存").isEmpty)
        XCTAssertNil(store.intent)
    }

    func testBackgroundCommandWriteFailureOffersRetryWithLatestValues() throws {
        let dir = try makeTempDir().appendingPathComponent("settings")
        let url = dir.appendingPathComponent("preferences.json")
        let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
        let store = DeckStore(
            persistence: persistence, defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(), made90PresenceProbe: .constant(false)
        )
        let center = HotkeyCenter(store: store)
        try Data("blocked".utf8).write(to: dir)
        let host = OffscreenViewHost(rootView: ScrollView { CommandsView(store: store, hotkeyCenter: center) })
        defer { host.teardown() }
        let editor = try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextView }.first {
            $0.string == DeckCommand.defaults[0].prompt
        })
        for value in ["原输入", "最新输入"] {
            editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            store.flushPersistence()
            host.pumpLayout()
            XCTAssertEqual(editor.string, value)
            XCTAssertFalse(host.findAccessibilityElements(labelContains: "未保存").isEmpty)
        }
        let retry = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "重试保存配置", role: .button))
        XCTAssertEqual(try Data(contentsOf: dir), Data("blocked".utf8))
        try FileManager.default.removeItem(at: dir)
        XCTAssertTrue(retry.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "重试保存配置").isEmpty)
        XCTAssertEqual(PreferenceStore(url: url).load(defaultProject: nil).value.commands.first?.prompt, "最新输入")
        XCTAssertNil(store.intent)
    }

    func testRejectedResetAndStaleRetryCannotReplaceNewCommands() throws {
        let url = try makeTempDir().appendingPathComponent("preferences.json")
        let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
        var prefs = DeckPreferences(projects: [])
        prefs.commands[0].prompt = "方案内容"
        try persistence.saveSynchronously(prefs)
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable), persistence: persistence,
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        XCTAssertTrue(store.edit(.saveProfile("原方案")))
        let profile = try XCTUnwrap(store.preferences.profiles.first)
        let center = HotkeyCenter(store: store)
        let host = OffscreenViewHost(rootView: ScrollView { CommandsView(store: store, hotkeyCenter: center) })
        defer { host.teardown() }
        let reset = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "恢复默认", role: .button))
        for next in ["正常保存", DeckCommand.defaults[0].prompt, "方案内容"] {
            store.flushPersistence()
            let original = try Data(contentsOf: url)
            try Data("{bad json".utf8).write(to: url)
            let current = store.preferences.commands[0]
            XCTAssertTrue(reset.accessibilityPerformPress())
            host.pumpLayout()
            XCTAssertFalse(host.findAccessibilityElements(labelContains: "恢复默认失败").isEmpty)
            let editor = try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextView }.first { $0.string == current.prompt })
            editor.insertText("待保存", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            host.pumpLayout()
            let retry = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "重试保存 C1", role: .button))
            try original.write(to: url)
            if next == "正常保存" {
                editor.insertText(next, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            } else if next == "方案内容" {
                XCTAssertTrue(store.edit(.applyProfile(profile.id)))
            } else {
                XCTAssertTrue(reset.accessibilityPerformPress())
            }
            _ = retry.accessibilityPerformPress()
            host.pumpLayout()
            XCTAssertTrue(host.findAccessibilityElements(labelContains: "重试保存").isEmpty)
            XCTAssertEqual(persistence.load(defaultProject: nil).value.commands[0].prompt, next)
            XCTAssertNil(store.intent)
        }
    }

    func testCommandEditsSurviveImmediatePaneSwitchAndWindowCloseWithoutT3() throws {
        ensureHeadlessTestAppPolicy()
        let url = try makeTempDir().appendingPathComponent("preferences.json")
        let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
        func loadStore() -> DeckStore {
            DeckStore(
                t3Host: .noop(availability: .unavailable),
                persistence: PreferenceStore(url: url, writeMode: .asynchronous),
                defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
                made90PresenceProbe: .constant(false)
            )
        }
        try persistence.saveSynchronously(DeckPreferences(projects: []))
        let store = loadStore()
        XCTAssertFalse(store.isT3Enabled)
        XCTAssertTrue(store.edit(.saveProfile("原有方案")))
        let suiteName = "agentdeck.test.cmd-edits.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsWindowController(
            store: store,
            permissions: DeckPermissionsMonitor(
                initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                signingStatus: .adHoc,
                probes: DeckPermissionProbes(checkAccessibility: { true }, hasBundleIdentifier: { false }, checkNotifications: { $0(.unavailable) })
            ),
            hotkeyCenter: HotkeyCenter(store: store, backend: FakeHotkeyPlatformBackend()),
            harnessOnboarding: HarnessOnboardingController(service: NoopDashboardSetupService()),
            updater: AppUpdater.live(onTerminateForInstall: {}),
            screenInventory: ScreenInventoryMonitor(),
            loginManager: LaunchAtLoginManager(statusProvider: { .notRegistered }),
            frameAutosaveName: "", userDefaults: isolatedDefaults
        )
        defer { settings.close() }
        settings.open(pane: .commands)
        let window = try XCTUnwrap(settings.settingsWindow)
        func fields<T: NSView>(_ type: T.Type) -> [T] {
            window.layoutIfNeeded()
            func collect(_ view: NSView) -> [T] {
                if let field = view as? T { return [field] }
                return view.subviews.flatMap(collect)
            }
            return window.contentView.map(collect) ?? []
        }
        func settle() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08)) }
        settle()
        let field = try XCTUnwrap(fields(NSTextField.self).first { $0.stringValue == "代码审查" })
        XCTAssertTrue(window.makeFirstResponder(field))
        let input = try XCTUnwrap(field.currentEditor() as? NSTextView)
        settings.open()
        settle()
        XCTAssertTrue(window.firstResponder === input)
        input.insertText("发布自检", replacementRange: NSRange(location: 0, length: input.string.utf16.count))
        settings.open(pane: .general)
        store.flushPersistence()
        XCTAssertEqual(loadStore().preferences.commands[0].title, "发布自检")
        settle()

        settings.open(pane: .commands)
        settle()
        let editor = try XCTUnwrap(fields(NSTextView.self).first { $0.string == DeckCommand.defaults[0].prompt })
        let prompt = "检查改动\n列出尚未运行的测试。"
        editor.insertText(prompt, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        settings.close()
        store.flushPersistence()
        let saved = loadStore().preferences
        XCTAssertEqual(saved.commands[0].title, "发布自检")
        XCTAssertEqual(saved.commands[0].prompt, prompt)
        XCTAssertEqual(saved.profiles.first?.commands.first?.title, "代码审查")
        XCTAssertEqual(saved.profiles.first?.commands.first?.prompt, DeckCommand.defaults[0].prompt)
        settings.open()
        settle()
        XCTAssertEqual(settings.currentPane, .commands)
        XCTAssertTrue(fields(NSTextView.self).contains { $0.string == prompt })
        XCTAssertNil(store.commandGateSlice.intent)
    }

    func testCommandResetAndProfileSwitchReplaceActiveEditsWithoutSending() throws {
        let url = try makeTempDir().appendingPathComponent("preferences.json")
        let performer = RecordingHostActionPerformer()
        let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
        var preferences = DeckPreferences(projects: [])
        preferences.commands = (1...7).map { DeckCommand(title: "方案名称\($0)", prompt: "方案正文\($0)") }
        try persistence.saveSynchronously(preferences)
        let store = DeckStore(
            t3Host: .noop(availability: .available()), persistence: persistence,
            defaultProject: nil, hostRouter: RecordingInteractiveHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            actionPerformers: [performer], made90PresenceProbe: .constant(false)
        )
        XCTAssertTrue(store.edit(.saveProfile("已保存")))
        let profile = try XCTUnwrap(store.preferences.profiles.first)
        let host = OffscreenViewHost(rootView: ScrollView { CommandsView(store: store, hotkeyCenter: HotkeyCenter(store: store)) })
        defer { host.teardown() }
        func typeOver(_ text: String) throws {
            let editor = try XCTUnwrap(host.allViews().compactMap { $0 as? NSTextView }.first { $0.string == text })
            XCTAssertTrue(host.makeFirstResponder(editor))
            editor.insertText("临时输入", replacementRange: NSRange(location: 0, length: text.utf16.count))
            XCTAssertEqual(editor.string, "临时输入")
            XCTAssertNil(store.commandGateSlice.intent)
        }
        func checkContent(_ expected: [DeckCommand]) {
            host.pumpLayout(duration: 0.4)
            let editors = host.allViews().compactMap { $0 as? NSTextView }
            let names = host.allViews().compactMap { $0 as? NSTextField }
            for command in expected {
                XCTAssertTrue(names.contains { $0.stringValue == command.title })
                XCTAssertTrue(editors.contains { $0.string == command.prompt })
            }
            let saved = persistence.load(defaultProject: nil).value
            XCTAssertEqual(saved.commands.map(\.title), expected.map(\.title))
            XCTAssertEqual(saved.commands.map(\.prompt), expected.map(\.prompt))
            XCTAssertEqual(saved.profiles.first?.commands.map(\.prompt), preferences.commands.map(\.prompt))
            XCTAssertNil(store.commandGateSlice.intent)
            XCTAssertTrue(performer.snapshotPerformedIntents().isEmpty)
        }

        XCTAssertFalse(host.findAccessibilityElements(labelContains: "已保存的方案").isEmpty)
        let reset = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "恢复默认", role: .button))
        try typeOver("方案正文1")
        XCTAssertTrue(reset.accessibilityPerformPress())
        checkContent(DeckCommand.defaults)
        try typeOver(DeckCommand.defaults[0].prompt)
        XCTAssertTrue(store.edit(.applyProfile(profile.id)))
        checkContent(preferences.commands)
    }
}
