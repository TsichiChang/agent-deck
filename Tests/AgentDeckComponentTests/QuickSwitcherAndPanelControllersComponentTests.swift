@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
import XCTest

private final class StubDismissMonitorBackend: DismissMonitorBackend, @unchecked Sendable {
    func addGlobalMonitor(matching mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> Void) -> Any? { NSObject() }
    @MainActor
    func addLocalMonitor(matching mask: NSEvent.EventTypeMask, handler: @escaping @MainActor (NSEvent) -> NSEvent?) -> Any? { NSObject() }
    func removeEventMonitor(_ monitor: Any) {}
    func addWorkspaceActivationObserver(handler: @escaping @Sendable (pid_t?) -> Void) -> NSObjectProtocol { NSObject() }
    func removeWorkspaceObserver(_ observer: NSObjectProtocol) {}
}

@MainActor
final class QuickSwitcherAndPanelControllersComponentTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() async throws {
        for dir in tempDirs { try? FileManager.default.removeItem(at: dir) }
        tempDirs.removeAll()
        try await super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-comp-qs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeStore(
        projects: [DeckProject] = [],
        anchors: [DeckAnchor] = [],
        favorites: Set<String> = [],
        t3Host: T3HostAdapter = .noop()
    ) throws -> DeckStore {
        let dir = try makeTempDir()
        let prefsURL = dir.appendingPathComponent("preferences.json")
        var prefs = DeckPreferences(projects: projects)
        prefs.anchors = anchors
        prefs.favorites = favorites
        try JSONEncoder().encode(prefs).write(to: prefsURL)
        return DeckStore(
            t3Host: t3Host,
            persistence: PreferenceStore(url: prefsURL),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
    }

    // MARK: - Quick Switcher & Hotkey UX Components (from QuickSwitcherAndHotkeyUXTests, 8 tests)

    func testQuickSwitcherAdaptiveHeightStaysCompactForOneToThreeSessionsAndCapsAt428() throws {
        ensureHeadlessTestAppPolicy()
        XCTAssertEqual(QuickSwitcherModel.panelWidth, 596)
        XCTAssertEqual(QuickSwitcherModel.minPanelHeight, 260)
        XCTAssertEqual(QuickSwitcherModel.maxPanelHeight, 428)

        let h0 = QuickSwitcherModel.preferredPanelHeight(resultCount: 0, hasStatusHint: false)
        let h1 = QuickSwitcherModel.preferredPanelHeight(resultCount: 1, hasStatusHint: false)
        let h2 = QuickSwitcherModel.preferredPanelHeight(resultCount: 2, hasStatusHint: false)
        let h3 = QuickSwitcherModel.preferredPanelHeight(resultCount: 3, hasStatusHint: false)
        let h4 = QuickSwitcherModel.preferredPanelHeight(resultCount: 4, hasStatusHint: false)
        let h5 = QuickSwitcherModel.preferredPanelHeight(resultCount: 5, hasStatusHint: false)
        let h6 = QuickSwitcherModel.preferredPanelHeight(resultCount: 6, hasStatusHint: false)
        let h12 = QuickSwitcherModel.preferredPanelHeight(resultCount: 12, hasStatusHint: false)

        XCTAssertEqual(h0, 260)
        XCTAssertEqual(h1, 260)
        XCTAssertEqual(h2, 260)
        XCTAssertGreaterThanOrEqual(h3, 260)
        XCTAssertLessThan(h3, 300)
        XCTAssertGreaterThan(h4, h3)
        XCTAssertGreaterThan(h5, h4)
        XCTAssertEqual(h6, 428)
        XCTAssertEqual(h12, 428)

        let h3Hint = QuickSwitcherModel.preferredPanelHeight(resultCount: 3, hasStatusHint: true)
        XCTAssertGreaterThan(h3Hint, h3)
        XCTAssertLessThanOrEqual(h3Hint, 428)
        XCTAssertEqual(QuickSwitcherModel.preferredPanelHeight(resultCount: 8, hasStatusHint: true), 428)

        let screenFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let initialFrame = NSRect(x: 422, y: 400, width: 596, height: 326)
        let shrunkFrame = QuickSwitcherPanelController.topAnchoredFrame(currentFrame: initialFrame, targetHeight: 260, visibleScreenFrame: screenFrame)
        XCTAssertEqual(shrunkFrame.width, 596)
        XCTAssertEqual(shrunkFrame.height, 260)
        XCTAssertEqual(shrunkFrame.maxY, initialFrame.maxY, accuracy: 0.5)

        let expandedFrame = QuickSwitcherPanelController.topAnchoredFrame(currentFrame: shrunkFrame, targetHeight: 428, visibleScreenFrame: screenFrame)
        XCTAssertEqual(expandedFrame.height, 428)
        XCTAssertEqual(expandedFrame.maxY, initialFrame.maxY, accuracy: 0.5)

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: StaticHostResolver(map: [
                "s1": .vscode(workspacePath: "/tmp/r1"), "s2": .vscode(workspacePath: "/tmp/r2"),
                "s3": .vscode(workspacePath: "/tmp/r3"), "s4": .vscode(workspacePath: "/tmp/r4"),
                "s5": .vscode(workspacePath: "/tmp/r5"), "s6": .vscode(workspacePath: "/tmp/r6")
            ]),
            hostRouter: RecordingHostRouter(),
            readStateStore: InMemorySessionReadStateStore()
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:10:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "s1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/r1", title: "Alpha"),
                DashboardHostTestHelpers.aggregate(id: "s2", harness: TestHarnessFixtures.codex, state: .idle, cwd: "/tmp/r2", title: "Beta")
            ]
        ))

        let controller = QuickSwitcherPanelController(store: store, monitorBackend: StubDismissMonitorBackend(), currentProcessIdentifier: { 1001 })
        XCTAssertEqual(controller.model.preferredPanelHeight, 260)
        controller.show()
        defer { controller.close() }

        let openFrame = try XCTUnwrap(controller.currentPanelFrame)
        XCTAssertEqual(openFrame.width, 596, accuracy: 0.5)
        XCTAssertEqual(openFrame.height, 260, accuracy: 0.5)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:11:00.000Z",
            sessions: (1...6).map { idx in
                DashboardHostTestHelpers.aggregate(
                    id: "s\(idx)", harness: TestHarnessFixtures.claude,
                    state: idx == 1 ? .working : .idle, cwd: "/tmp/r\(idx)", title: "Session \(idx)",
                    updatedAt: "2026-12-29T08:10:0\(idx).000Z"
                )
            }
        ))
        XCTAssertEqual(controller.model.preferredPanelHeight, 428)
        let expandedLive = try XCTUnwrap(controller.currentPanelFrame)
        XCTAssertEqual(expandedLive.height, 428, accuracy: 0.5)

        controller.model.query = "Session 1"
        XCTAssertEqual(controller.model.results.count, 1)
        XCTAssertEqual(controller.model.preferredPanelHeight, 260)
        let filteredLive = try XCTUnwrap(controller.currentPanelFrame)
        XCTAssertEqual(filteredLive.height, 260, accuracy: 0.5)

        controller.close()
        XCTAssertFalse(controller.hasActiveLayoutObserver)
    }

    func testQuickSwitcherLightModeIdleStatusDotClearsWCAG3To1AndRendersOffscreenAtAdaptiveHeight() throws {
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: StaticHostResolver(map: [
                "claude:idle-vscode": .vscode(workspacePath: "/tmp/idle-repo"),
                "codex:ro-wait": .statusOnly(kind: .iterm2)
            ]),
            hostRouter: RecordingHostRouter(),
            readStateStore: InMemorySessionReadStateStore()
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:15:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "codex:ro-wait", harness: TestHarnessFixtures.codex, state: .waitingInput, cwd: "/tmp/ro-repo", title: "ReadOnly Waiting", updatedAt: "2026-12-29T08:14:59.000Z"),
                DashboardHostTestHelpers.aggregate(id: "claude:idle-vscode", harness: TestHarnessFixtures.claude, state: .idle, cwd: "/tmp/idle-repo", title: "Idle VS Code", updatedAt: "2026-12-29T08:14:50.000Z")
            ]
        ))

        let model = QuickSwitcherModel(store: store)
        model.resetForPresentation()
        let idleItem = try XCTUnwrap(model.results.first(where: { $0.id == "claude:idle-vscode" }))

        let dotToken = QuickSwitcherModel.statusDotToken(for: idleItem)
        let selectedRowOverlay = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96)

        for mode: DeckPaletteAppearance in [.light, .highContrastLight] {
            let dotColor = dotToken.resolvedNSColor(for: mode)
            for surface in [DeckPalette.canvasToken, DeckPalette.surfaceToken, DeckPalette.surfaceRecessedToken] {
                let bg = surface.resolvedNSColor(for: mode)
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(dotColor, on: bg), 3.0)
            }
            let selectedRatio = WCAGContrast.ratio(dotColor, onTranslucentOverlay: selectedRowOverlay, over: DeckPalette.canvasToken.resolvedNSColor(for: mode))
            XCTAssertGreaterThanOrEqual(selectedRatio, 3.0)
        }

        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(dotToken.nsColor, on: DeckPalette.canvasNSColor, appearance: appearance), 3.0)
        }

        let visibility = DeckWindowVisibility(isVisible: true)
        let host = OffscreenViewHost(
            rootView: QuickSwitcherView(model: model, visibility: visibility, onActivateItem: { _ in }, onClose: {}),
            size: NSSize(width: QuickSwitcherModel.panelWidth, height: model.preferredPanelHeight),
            appearance: .aqua
        )
        defer { host.teardown() }

        XCTAssertFalse(host.renderSnapshotData().isEmpty)
        host.setAppearance(.darkAqua)
        XCTAssertFalse(host.renderSnapshotData().isEmpty)
    }

    func testRejectedPreferenceWritesCannotReportCommandBindingOrRemovalSuccess() throws {
        let dir = try makeTempDir()
        let persistence = PreferenceStore(url: dir.appendingPathComponent("preferences.json"), writeMode: .asynchronous)
        var prefs = DeckPreferences(projects: [])
        prefs.t3IntegrationEnabled = false
        let target = DeckHotkeyTarget.t3HostCommand(prefs.commands[1].id)
        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        prefs.hotkeyBindings.t3Commands[prefs.commands[1].id] = f14
        try persistence.saveSynchronously(prefs)
        let store = DeckStore(
            t3Host: .noop(availability: .available()), persistence: persistence,
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let backend = FakeHotkeyPlatformBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        let cards = OffscreenViewHost(rootView: ScrollView { CommandsView(store: store, hotkeyCenter: center) })
        defer { cards.teardown() }
        let damaged = Data("{bad json".utf8)
        try damaged.write(to: persistence.url)
        for replacement in [HotkeyShortcut.functionKey(16), nil] {
            let result = center.bind(replacement, to: target)
            if case .rejected = result {} else { XCTFail("写入失败却报告 \(result)") }
            XCTAssertTrue(center.latestNoticeMessage(for: result, target: target).contains("未保存"))
            XCTAssertTrue(store.hotkeyMessage?.contains("未保存") == true)
            cards.pumpLayout()
            let warning = try XCTUnwrap(cards.findAccessibilityElements(role: .staticText, labelContains: "未保存").first?.accessibilityLabel())
            XCTAssertTrue(warning.contains("原快捷键 F14 仍保留"), warning)
            XCTAssertTrue(warning.contains("开启 T3 和全局快捷键后生效"), warning)
            XCTAssertFalse(warning.contains("已保存"), warning)
            XCTAssertEqual(store.preferences.shortcut(for: target), f14)
            XCTAssertTrue(backend.registeredCombos.isEmpty)
            XCTAssertFalse(store.preferences.globalHotkeys)
            store.flushPersistence()
            XCTAssertEqual(try Data(contentsOf: persistence.url), damaged)
        }
        try FileManager.default.removeItem(at: persistence.url)
        XCTAssertEqual(center.bind(f14, to: target), .bound(f14))
        XCTAssertNil(store.feedbackBannerSlice.message)
        store.flushPersistence()
    }

    func testCommandCardAndGlobalStatusExplainMissingSwitchesAndRegistrationFailure() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.t3IntegrationEnabled = false
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: preferences),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let backend = FakeHotkeyPlatformBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in center?.sync() }
        center.sync()
        let host = OffscreenViewHost(
            rootView: ScrollView { CommandsView(store: store, hotkeyCenter: center) },
            size: NSSize(width: 475, height: 500)
        )
        defer { host.teardown() }
        func check(_ text: String, active: Bool = false) {
            host.pumpLayout()
            let status = host.findAccessibilityElements(role: .staticText, labelContains: text)
            XCTAssertFalse(status.isEmpty, "卡片应显示「\(text)」")
            XCTAssertEqual(host.findAccessibilityElement(exactLabel: "已生效") != nil, active)
            XCTAssertEqual(!backend.registeredCombos.isEmpty, active)
            if !active {
                XCTAssertTrue(store.hotkeyMessage?.contains(text) == true, store.hotkeyMessage ?? "缺少状态")
            }
        }
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "未录制快捷键"))
        let key = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        let target = DeckHotkeyTarget.t3HostCommand(store.preferences.commands[0].id)
        XCTAssertEqual(center.bind(key, to: target), .bound(key))
        check("已保存，开启 T3 和全局快捷键后生效")
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        check("已保存，开启全局快捷键后生效")
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
        XCTAssertTrue(store.edit(.hotkeys(true)))
        check("已保存，开启 T3 后生效")
        backend.stubStatus(OSStatus(eventHotKeyExistsErr), for: key.combo)
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        check("其他应用正在使用 F14，请换一个快捷键")
        XCTAssertEqual(store.preferences.shortcut(for: target), key)
        center.beginRecording(for: .t3HostCommand(store.preferences.commands[1].id))
        backend.clearStubbedStatuses()
        XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: UInt16(kVK_Escape))))
        check("已生效", active: true)
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "其他应用正在使用 F14").isEmpty)
    }

    func testHotkeySettingsCountOnlyRegistrationsWhenRuntimeMessageIsMissing() throws {
        var prefs = DeckPreferences(projects: [])
        prefs.globalHotkeys = true
        prefs.hotkeyBindings.quickSwitcher = .functionKey(14)
        let fixture = DashboardSettingsWindowFixture(
            persistence: InMemoryPreferenceStore(initial: prefs), backend: FakeHotkeyPlatformBackend()
        )
        fixture.navigation.navigate(to: .workspaces)
        let host = fixture.host()
        defer { host.teardown() }
        func subtitle() throws -> String {
            host.pumpLayout()
            let toggle = try XCTUnwrap(host.findControl(exactLabel: "启用全局快捷键", subrole: .switch))
            return try XCTUnwrap(toggle.accessibilityHelp())
        }
        XCTAssertEqual(try subtitle(), "已有 0 个快捷键生效。")
        fixture.hotkeys.sync()
        XCTAssertEqual(try subtitle(), "已有 1 个快捷键生效。")
    }

    func testZeroBindingCopyNeverClaimsExistingBindingsRetainedAndPausedWithBindingsShowsClearStatusCue() throws {
        var initialPrefs = DeckPreferences(projects: [])
        initialPrefs.globalHotkeys = false

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: initialPrefs),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let backend = FakeHotkeyPlatformBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in center?.sync() }

        center.sync()
        let zeroOffMsg = try XCTUnwrap(store.hotkeyMessage)
        XCTAssertTrue(zeroOffMsg.contains("尚未录制快捷键"))
        XCTAssertFalse(zeroOffMsg.contains("原有绑定已保留"))

        let zeroOffPresentation = GlobalHotkeysStatusPresentation(
            globalHotkeysEnabled: false, configuredBindingCount: 0, registeredBindingCount: 0, runtimeMessage: nil
        )
        XCTAssertTrue(zeroOffPresentation.subtitle.contains("尚未录制快捷键"))
        XCTAssertFalse(zeroOffPresentation.subtitle.contains("原有绑定已保留"))
        XCTAssertFalse(zeroOffPresentation.subtitle.contains("关闭后保留"))
        XCTAssertNil(zeroOffPresentation.pausedBannerMessage)

        XCTAssertTrue(store.edit(.hotkeys(true)))
        let zeroOnMsg = try XCTUnwrap(store.hotkeyMessage)
        XCTAssertTrue(zeroOnMsg.contains("尚未录制快捷键"))
        XCTAssertFalse(zeroOnMsg.contains("原有绑定已保留"))

        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        XCTAssertEqual(center.bind(f13, to: .attentionQueue), .bound(f13))
        XCTAssertTrue(store.edit(.hotkeys(false)))

        let pausedMsg = try XCTUnwrap(store.hotkeyMessage)
        XCTAssertTrue(pausedMsg.contains("暂停"))
        XCTAssertTrue(pausedMsg.contains("1"))

        let pausedPresentation = GlobalHotkeysStatusPresentation(
            globalHotkeysEnabled: false, configuredBindingCount: 1, registeredBindingCount: 0, runtimeMessage: store.hotkeyMessage
        )
        XCTAssertNotNil(pausedPresentation.pausedBannerMessage)
        XCTAssertTrue(pausedPresentation.pausedBannerMessage?.contains("1") == true)

        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            probes: DeckPermissionProbes(checkAccessibility: { true }, hasBundleIdentifier: { true }, checkNotifications: { $0(.granted) })
        )
        let navigation = SettingsNavigationState()
        let host = OffscreenViewHost(
            rootView: SettingsHotkeysSectionView(store: store, permissions: permissions, hotkeyCenter: center, navigation: navigation, openQuickSwitcher: {}),
            size: NSSize(width: 680, height: 640), appearance: .aqua
        )
        defer { host.teardown() }

        let quickEnableButton = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "立即开启", role: .button))
        XCTAssertTrue(quickEnableButton.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertTrue(store.preferences.globalHotkeys)
        XCTAssertEqual(backend.registeredCombos, [f13.combo])

        XCTAssertTrue(store.edit(.clearAllHotkeys))
        XCTAssertTrue(store.edit(.hotkeys(false)))
        let clearedMsg = try XCTUnwrap(store.hotkeyMessage)
        XCTAssertTrue(clearedMsg.contains("尚未录制快捷键"))
        XCTAssertFalse(clearedMsg.contains("原有绑定已保留"))
    }

    func testPopoverShowsSavedCommandUntilRegistrationSucceedsAndReportsFailedKey() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.t3IntegrationEnabled = false
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: preferences), defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let backend = FakeHotkeyPlatformBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in center?.sync() }
        let host = OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store, visibility: DeckWindowVisibility(isVisible: true),
                permissions: DeckPermissionsMonitor(initialSnapshot: .init(accessibility: .granted, notifications: .granted), signingStatus: .adHoc),
                interaction: PopoverInteractionModel(), updater: AppUpdater.live(onTerminateForInstall: {}),
                onOpenDashboard: {}, onInspectSession: { _ in }, onPrepareCommand: { _, _ in },
                onOpenSettings: { _, _ in }, onDismissIfUnpinned: {}, onQuit: {}
            ),
            size: NSSize(width: 376, height: 520)
        )
        defer { host.teardown() }
        func check(_ expected: String) {
            host.pumpLayout()
            let labels = host.findAccessibilityElements(role: .button, labelContains: "快捷键，").compactMap { $0.accessibilityLabel() }
            XCTAssertTrue(labels.contains { $0.contains(expected) }, "应显示「\(expected)」，实际为 \(labels)")
        }
        check("尚未录制")
        let key = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        let target = DeckHotkeyTarget.t3HostCommand(store.preferences.commands[0].id)
        XCTAssertEqual(center.bind(key, to: target), .bound(key))
        check("已保存，开启 T3 和全局快捷键后生效")
        XCTAssertTrue(store.edit(.hotkeys(true)))
        check("已保存，开启 T3 后生效")
        backend.symbolicHotKeys = [.init(keyCode: key.keyCode, carbonModifiers: 0)]
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        check("注册失败，该快捷键（F14）已被 macOS 系统快捷键占用")
        XCTAssertTrue(backend.registeredCombos.isEmpty)
        backend.symbolicHotKeys = []
        backend.stubStatus(OSStatus(eventHotKeyExistsErr), for: key.combo)
        center.sync()
        check("注册失败，其他应用正在使用 F14，请换一个快捷键")
        backend.clearStubbedStatuses()
        center.sync()
        check("已开启，共 1 条绑定")

        let cards = OffscreenViewHost(rootView: ScrollView { CommandsView(store: store, hotkeyCenter: center) })
        defer { cards.teardown() }
        let replacement = try XCTUnwrap(HotkeyShortcut.functionKey(16))
        backend.stubStatus(OSStatus(eventHotKeyExistsErr), for: replacement.combo)
        func replaceKey() {
            center.beginRecording(for: target)
            XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: replacement.keyCode)))
            cards.pumpLayout()
            XCTAssertEqual(store.preferences.shortcut(for: target), key)
            XCTAssertFalse(cards.findAccessibilityElements(labelContains: "其他应用正在使用 F16").isEmpty)
        }
        replaceKey()
        XCTAssertEqual(backend.registeredCombos, [key.combo])
        XCTAssertFalse(cards.findAccessibilityElements(labelContains: "F14 仍生效").isEmpty)
        XCTAssertTrue(cards.findAccessibilityElements(labelContains: "注册失败").isEmpty)
        check("已开启，共 1 条绑定")

        backend.stubStatus(OSStatus(eventHotKeyExistsErr), for: key.combo)
        replaceKey()
        XCTAssertTrue(backend.registeredCombos.isEmpty)
        XCTAssertFalse(cards.findAccessibilityElements(labelContains: "注册失败，其他应用正在使用 F14").isEmpty)
        XCTAssertTrue(cards.findAccessibilityElements(labelContains: "仍生效").isEmpty)
        check("注册失败，其他应用正在使用 F14")
        XCTAssertEqual(center.bind(nil, to: target), .unbound)
        check("尚未录制")
    }

    func testMenuBarPopoverHotkeysTileRoutesToWorkspacesSettingsWhenZeroBindingsAndTogglesWhenBound() throws {
        var prefs = DeckPreferences(projects: [])
        prefs.globalHotkeys = false
        let zeroOff = PopoverHotkeysTilePresentation(preferences: prefs, isT3Enabled: false)
        XCTAssertEqual(zeroOff.configuredBindingCount, 0)
        XCTAssertFalse(zeroOff.isActive)
        XCTAssertEqual(zeroOff.subtitle, "未录制")
        XCTAssertEqual(zeroOff.tapAction, .openHotkeySettings)

        prefs.globalHotkeys = true
        let zeroOn = PopoverHotkeysTilePresentation(preferences: prefs, isT3Enabled: false)
        XCTAssertFalse(zeroOn.isActive)
        XCTAssertEqual(zeroOn.subtitle, "未录制")
        XCTAssertEqual(zeroOn.tapAction, .openHotkeySettings)

        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        prefs.hotkeyBindings.t3Sidebar[1] = f13
        let t3OnlyDisabled = PopoverHotkeysTilePresentation(preferences: prefs, isT3Enabled: false)
        XCTAssertEqual(t3OnlyDisabled.configuredBindingCount, 0)
        XCTAssertEqual(t3OnlyDisabled.tapAction, .openHotkeySettings)

        let t3OnlyEnabled = PopoverHotkeysTilePresentation(preferences: prefs, isT3Enabled: true)
        XCTAssertEqual(t3OnlyEnabled.configuredBindingCount, 1)
        XCTAssertTrue(t3OnlyEnabled.isActive)
        XCTAssertEqual(t3OnlyEnabled.subtitle, "已开启")
        XCTAssertEqual(t3OnlyEnabled.tapAction, .toggleGlobalHotkeys(nextEnabled: false))

        prefs.globalHotkeys = false
        let boundOff = PopoverHotkeysTilePresentation(preferences: prefs, isT3Enabled: true)
        XCTAssertFalse(boundOff.isActive)
        XCTAssertEqual(boundOff.subtitle, "已关闭")
        XCTAssertEqual(boundOff.tapAction, .toggleGlobalHotkeys(nextEnabled: true))

        var storePrefs = DeckPreferences(projects: [])
        storePrefs.globalHotkeys = false
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: storePrefs),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            probes: DeckPermissionProbes(checkAccessibility: { true }, hasBundleIdentifier: { true }, checkNotifications: { $0(.granted) })
        )
        let visibility = DeckWindowVisibility(isVisible: true)
        let interaction = PopoverInteractionModel()
        let updater = AppUpdater.live(onTerminateForInstall: {})
        var openedEntries: [(SettingsPane?, String?)] = []

        let hostWithEntry = OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store, visibility: visibility, permissions: permissions,
                interaction: interaction, updater: updater,
                onOpenDashboard: {}, onInspectSession: { _ in }, onPrepareCommand: { _, _ in },
                onOpenSettings: { pane, entryID in openedEntries.append((pane, entryID)) },
                onDismissIfUnpinned: {}, onQuit: {}
            ),
            size: NSSize(width: 376, height: 520), appearance: .aqua
        )
        defer { hostWithEntry.teardown() }

        let zeroTileButton = try XCTUnwrap(hostWithEntry.findAccessibilityElement(exactLabel: "快捷键，尚未录制，前往录制首个快捷键", role: .button))
        XCTAssertTrue(zeroTileButton.accessibilityPerformPress())
        hostWithEntry.pumpLayout()

        XCTAssertFalse(store.preferences.globalHotkeys)
        XCTAssertEqual(openedEntries.count, 1)
        XCTAssertEqual(openedEntries.first?.0, .workspaces)
        XCTAssertEqual(openedEntries.first?.1, "global-hotkeys")

        XCTAssertTrue(store.edit(.setHotkey(.attentionQueue, f13)))
        XCTAssertTrue(store.edit(.hotkeys(true)))
        hostWithEntry.pumpLayout()

        let activeTileButton = try XCTUnwrap(hostWithEntry.findAccessibilityElement(exactLabel: "快捷键，已开启，共 1 条绑定", role: .button))
        XCTAssertTrue(activeTileButton.accessibilityPerformPress())
        hostWithEntry.pumpLayout()

        XCTAssertFalse(store.preferences.globalHotkeys)
        XCTAssertEqual(openedEntries.count, 1)
    }

    // MARK: - Panel Host & Controllers (from Wave2UIPanelsTests, 4 tests)

    func testFloatingPanelHostNonActivatingInvariantsAndVisibilityTracking() {
        ensureHeadlessTestAppPolicy()
        let menuBarPanel = NonActivatingFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 376, height: 420), configuration: .menuBarPopover)
        XCTAssertTrue(menuBarPanel.canBecomeKey)
        XCTAssertFalse(menuBarPanel.canBecomeMain)
        XCTAssertTrue(menuBarPanel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(menuBarPanel.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(menuBarPanel.styleMask.contains(.borderless))
        XCTAssertTrue(menuBarPanel.isFloatingPanel)
        XCTAssertFalse(menuBarPanel.isOpaque)
        XCTAssertEqual(menuBarPanel.backgroundColor, .clear)
        XCTAssertTrue(menuBarPanel.hasShadow)
        XCTAssertFalse(menuBarPanel.hidesOnDeactivate)
        XCTAssertFalse(menuBarPanel.isMovableByWindowBackground)
        XCTAssertEqual(menuBarPanel.level, .popUpMenu)
        XCTAssertEqual(menuBarPanel.collectionBehavior, [.canJoinAllSpaces, .fullScreenAuxiliary, .transient])
        XCTAssertEqual(menuBarPanel.animationBehavior, .none)

        let spotlightPanel = NonActivatingFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 596, height: 428), configuration: .spotlightUtility)
        XCTAssertTrue(spotlightPanel.canBecomeKey)
        XCTAssertFalse(spotlightPanel.canBecomeMain)
        XCTAssertEqual(spotlightPanel.level, .floating)
        XCTAssertEqual(spotlightPanel.collectionBehavior, [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle])
        XCTAssertEqual(spotlightPanel.animationBehavior, .utilityWindow)

        let backend = InteractiveDismissBackend()
        let host = FloatingPanelHost<NSViewController>(configuration: .spotlightUtility, monitorBackend: backend)
        var visibilityHistory: [Bool] = []
        host.onVisibilityChanged = { visibilityHistory.append($0) }

        XCTAssertFalse(host.visibility.isVisible)
        let firstPanel = host.ensurePanel(initialRect: NSRect(x: 100, y: 100, width: 400, height: 300)) { NSViewController() }
        let secondPanel = host.ensurePanel(initialRect: NSRect(x: 0, y: 0, width: 10, height: 10)) {
            XCTFail("ensurePanel must reuse existing panel")
            return NSViewController()
        }
        XCTAssertTrue(firstPanel === secondPanel)

        let panelRect = NSRect(x: 200, y: 200, width: 400, height: 300)
        let exemptRect = NSRect(x: 650, y: 800, width: 32, height: 24)
        XCTAssertFalse(host.isPointOutsidePanel(NSPoint(x: 250, y: 250), panelFrame: panelRect, exemptRects: [exemptRect]))
        XCTAssertFalse(host.isPointOutsidePanel(NSPoint(x: 660, y: 810), panelFrame: panelRect, exemptRects: [exemptRect]))
        XCTAssertTrue(host.isPointOutsidePanel(NSPoint(x: 50, y: 50), panelFrame: panelRect, exemptRects: [exemptRect]))

        host.show(frame: panelRect)
        host.dismissMonitors.install(onGlobalEvent: {}, onOtherApplicationActivated: {})
        XCTAssertTrue(host.visibility.isVisible)
        XCTAssertEqual(visibilityHistory, [true])
        XCTAssertEqual(backend.totalActiveCount, 2)

        host.close()
        XCTAssertFalse(host.visibility.isVisible)
        XCTAssertEqual(visibilityHistory, [true, false])
        XCTAssertEqual(backend.totalActiveCount, 0)

        host.close()
        XCTAssertEqual(visibilityHistory, [true, false])
    }

    func testCommandConfirmationPanelDismissesAndCancelsIntentOnOtherAppActivation() async throws {
        ensureHeadlessTestAppPolicy()
        let dir = try makeTempDir()
        let repo = dir.appendingPathComponent("confirm-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        let project = DeckProject(path: repo.path)
        let t3Host = T3HostAdapter.noop(availability: .available())
        let store = try makeStore(projects: [project], t3Host: t3Host)
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T10:00:00.000Z",
            sessions: [DashboardHostTestHelpers.aggregate(id: "claude:t3-confirm", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repo.path, title: "Confirm Target")]
        ))
        store.prepareNew(project: project, prompt: "Run full build")
        let intent = try XCTUnwrap(store.intent)

        let backend = InteractiveDismissBackend()
        let ownPID: pid_t = 5150
        var visibilityEvents: [Bool] = []

        do {
            let controller = CommandConfirmationPanelController(store: store, monitorBackend: backend, currentProcessIdentifier: { ownPID })
            controller.onVisibilityChanged = { visibilityEvents.append($0) }

            XCTAssertFalse(controller.hasActiveStoreSubscription)
            XCTAssertFalse(controller.hasActiveDismissMonitors)

            controller.present(intent: intent)
            XCTAssertTrue(controller.visibility.isVisible)
            XCTAssertTrue(controller.hasActiveStoreSubscription)
            XCTAssertTrue(controller.hasActiveDismissMonitors)
            XCTAssertEqual(backend.activeWorkspaceCount, 1)
            XCTAssertEqual(visibilityEvents, [true])

            backend.fireWorkspaceActivation(pid: ownPID)
            await Task.yield()
            XCTAssertNotNil(store.intent)
            XCTAssertTrue(controller.visibility.isVisible)

            backend.fireWorkspaceActivation(pid: 9001)
            await Task.yield()
            XCTAssertNil(store.intent)
            XCTAssertFalse(controller.visibility.isVisible)
            XCTAssertFalse(controller.hasActiveStoreSubscription)
            XCTAssertFalse(controller.hasActiveDismissMonitors)
            XCTAssertEqual(backend.totalActiveCount, 0)
            XCTAssertEqual(visibilityEvents, [true, false])

            store.prepareNew(project: project, prompt: "Second prompt")
            let secondIntent = try XCTUnwrap(store.intent)
            controller.present(intent: secondIntent)
            XCTAssertEqual(backend.totalActiveCount, 3)
        }

        XCTAssertEqual(backend.totalActiveCount, 0)
    }

    func testQuickSwitcherModelHasNoRetainCycleAndSurvivesStoreScopeExit() async throws {
        ensureHeadlessTestAppPolicy()
        weak var weakPureStore: DeckStore?
        weak var weakPureModel: QuickSwitcherModel?

        do {
            let dir = try makeTempDir()
            let repo = dir.appendingPathComponent("qs-pure-repo", isDirectory: true)
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

            let model: QuickSwitcherModel
            do {
                let store = try makeStore(projects: [DeckProject(path: repo.path)])
                weakPureStore = store
                store.ingestSnapshot(MonitorSnapshot(
                    capturedAt: "2026-12-25T10:00:00.000Z",
                    sessions: [DashboardHostTestHelpers.aggregate(id: "claude:qs-1", harness: TestHarnessFixtures.claude, state: .working, cwd: repo.path, title: "Safe Teardown")]
                ))
                model = QuickSwitcherModel(store: store)
                weakPureModel = model
            }

            model.resetForPresentation()
            model.query = "Safe"
            XCTAssertEqual(model.results.map(\.id), ["claude:qs-1"])
            _ = await model.submitSelection()
        }

        XCTAssertNil(weakPureModel)
        XCTAssertNil(weakPureStore)

        weak var weakController: QuickSwitcherPanelController?
        let backend = InteractiveDismissBackend()

        do {
            let dir = try makeTempDir()
            let repo = dir.appendingPathComponent("qs-panel-repo", isDirectory: true)
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

            let store = try makeStore(projects: [DeckProject(path: repo.path)])
            let controller = QuickSwitcherPanelController(store: store, monitorBackend: backend, currentProcessIdentifier: { 1001 })
            weakController = controller

            controller.show()
            XCTAssertTrue(controller.visibility.isVisible)
            XCTAssertEqual(backend.totalActiveCount, 3)

            backend.fireWorkspaceActivation(pid: 2002)
            await Task.yield()
            XCTAssertFalse(controller.visibility.isVisible)
            XCTAssertEqual(backend.totalActiveCount, 0)
        }

        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 1.0)

        XCTAssertNil(weakController)
        XCTAssertEqual(backend.totalActiveCount, 0)
    }

    func testDashboardViewAndPopoverConsumePrecomputedAnchorsFavoritesAndSurfaceReads() throws {
        let dir = try makeTempDir()
        let repoA = dir.appendingPathComponent("alpha", isDirectory: true)
        let repoB = dir.appendingPathComponent("beta", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)

        let projA = DeckProject(path: repoA.path)
        let projB = DeckProject(path: repoB.path)
        let wsAnchor = DeckAnchor(label: "AlphaWS", target: .workspace(path: repoA.path, preferredHost: .t3))
        let sessionAnchor = DeckAnchor(label: "Hotfix", target: .session(sessionId: "claude:s1", titleHint: "Alpha Task"))

        let store = try makeStore(projects: [projA, projB], anchors: [wsAnchor, sessionAnchor], favorites: ["claude:s1"])
        let popover = PopoverInteractionModel()
        store.registerSurface(popover)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T10:15:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:s1", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: repoA.path, title: "Alpha Task"),
                DashboardHostTestHelpers.aggregate(id: "codex:s2", harness: TestHarnessFixtures.codex, state: .working, cwd: repoB.path, title: "Beta Task")
            ]
        ))

        let dashItem1 = try XCTUnwrap(store.dashboardSurface.items.first(where: { $0.id == "claude:s1" }))
        let dashItem2 = try XCTUnwrap(store.dashboardSurface.items.first(where: { $0.id == "codex:s2" }))
        XCTAssertEqual(dashItem1.anchorLabels, ["AlphaWS", "Hotfix"])
        XCTAssertTrue(dashItem1.isFavorite)
        XCTAssertEqual(dashItem2.anchorLabels, [])
        XCTAssertFalse(dashItem2.isFavorite)

        let popoverParts = popover.partitionItems(in: store)
        XCTAssertEqual(popoverParts.attention.map(\.id), ["claude:s1"])
        XCTAssertEqual(popoverParts.attention.first?.anchorLabels, ["AlphaWS", "Hotfix"])
        XCTAssertEqual(popoverParts.attention.first?.isFavorite, true)
        XCTAssertEqual(popoverParts.secondary.map(\.id), ["codex:s2"])
        XCTAssertEqual(popoverParts.secondary.first?.anchorLabels, [])
        XCTAssertEqual(popoverParts.secondary.first?.isFavorite, false)

        let emptyPrefsStore = try makeStore(projects: [projA])
        let syntheticSession = DeckSession(sessionId: "claude:synthetic", state: .waitingInput, title: "Synthetic Session", project: projA)
        let syntheticSnapshot = DeckSurfaceSnapshot(
            sessions: [syntheticSession], attentionQueue: [syntheticSession], waitingInputCount: 1,
            anchorLabelsBySessionID: ["claude:synthetic": ["InjectedAnchor"]], favoriteSessionIDs: ["claude:synthetic"]
        )

        let customSurface = DashboardSurfaceModel()
        customSurface.render(board: SessionStateEngine.boardState(from: syntheticSnapshot), snapshot: syntheticSnapshot)
        let dashboardView = DashboardView(store: emptyPrefsStore, surface: customSurface, ui: DeckViewState(), editCommands: {})

        let resolvedSelected = try XCTUnwrap(dashboardView.selectedItem)
        XCTAssertEqual(resolvedSelected.id, "claude:synthetic")
        XCTAssertEqual(resolvedSelected.anchorLabels, ["InjectedAnchor"])
        XCTAssertTrue(resolvedSelected.isFavorite)

        let standalonePopover = PopoverInteractionModel()
        standalonePopover.render(snapshot: syntheticSnapshot)
        let standaloneAttention = standalonePopover.partitionItems().attention
        XCTAssertEqual(standaloneAttention.count, 1)
        XCTAssertEqual(standaloneAttention.first?.anchorLabels, ["InjectedAnchor"])
        XCTAssertEqual(standaloneAttention.first?.isFavorite, true)
    }

    // MARK: - CommandConfirmationPanelController Narrow Slice Subscription (from Wave3UIViewsTests)

    func testCommandConfirmationPanelControllerIgnoresUnrelatedMonitorTicksAndReactsToIntentClear() throws {
        ensureHeadlessTestAppPolicy()
        let project = DeckProject(path: "/tmp/wave3-confirm")
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [project])),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
        )
        store.prepareNew(project: project, prompt: "Ship Wave 3A")
        let intent = try XCTUnwrap(store.commandGateSlice.intent)

        let backend = InteractiveDismissBackend()
        let controller = CommandConfirmationPanelController(store: store, monitorBackend: backend)

        XCTAssertFalse(controller.hasActiveStoreSubscription)
        controller.present(intent: intent)
        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(controller.hasActiveStoreSubscription)
        XCTAssertEqual(controller.intentSignalCount, 0)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T12:01:00.000Z",
            sessions: [DashboardHostTestHelpers.aggregate(id: "claude:tick-1", harness: TestHarnessFixtures.claude, state: .working, cwd: project.path, title: "Tick 1")]
        ))
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-25T12:02:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:tick-1", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: project.path, title: "Tick 1"),
                DashboardHostTestHelpers.aggregate(id: "codex:tick-2", harness: TestHarnessFixtures.codex, state: .working, cwd: project.path, title: "Tick 2")
            ]
        ))
        store.message = "Background sync info"
        store.ambientMessage = "灯带运行中"
        _ = store.edit(.notifications(true))

        XCTAssertEqual(controller.intentSignalCount, 0)
        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(controller.hasActiveStoreSubscription)
        XCTAssertNotNil(store.commandGateSlice.intent)

        store.cancelIntent()
        XCTAssertEqual(controller.intentSignalCount, 1)
        XCTAssertFalse(controller.isVisible)
        XCTAssertFalse(controller.hasActiveStoreSubscription)
        XCTAssertEqual(backend.totalActiveCount, 0)
    }
}
