@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
@testable import AgentDeckUI
import AppKit
import Combine
import Foundation
import Made90Lighting
import SwiftUI
import XCTest

final class LightingStudioComponentTests: XCTestCase {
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

    // MARK: - MADE90 & Mac Lighting Studio Offscreen Controls

    @MainActor
    func testMade90SettingsTrackPlugAndUnplugWhileSyncIsOff() async throws {
        let presence = MutablePresenceBox(false)
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: Made90PresenceProbe { presence.detected }
        )
        let host = OffscreenViewHost(
            rootView: Made90LightingEditor(store: store).environment(\.deckWindowVisible, true),
            size: NSSize(width: 511, height: 500)
        )
        defer { host.teardown() }
        presence.detected = true
        await LightingTestWaiter.waitUntil { store.made90Detected }
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "已检测到 MADE90").isEmpty)
        presence.detected = false
        await LightingTestWaiter.waitUntil { !store.made90Detected }
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "未连接 MADE90").isEmpty)
        XCTAssertFalse(store.preferences.nativeAmbient)
    }

    @MainActor
    func testMade90PreviewExplainsAndHonorsBothSwitchesOnDetectedKeyboard() async throws {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(true)
        )
        await store.refreshMade90DetectionAsync()
        var previews = 0
        store.ambientPreviewRequested = { _ in previews += 1 }
        let host = OffscreenViewHost(rootView: Made90LightingEditor(store: store), size: NSSize(width: 511, height: 500))
        defer { host.teardown() }
        for (sync, follow) in [(false, true), (true, false), (true, true)] {
            XCTAssertTrue(store.edit(.nativeAmbient(sync)))
            XCTAssertTrue(store.edit(.ambientEnabled(follow)))
            host.pumpLayout()
            let demo = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "预览过渡", role: .button))
            let hint = try XCTUnwrap(demo.accessibilityHelp())
            XCTAssertTrue(hint.contains("跟随会话状态") && hint.contains("同步") && hint.contains("连接"), hint)
            if !sync || !follow {
                XCTAssertFalse(host.findAccessibilityElements(role: .staticText, labelContains: "跟随会话状态").isEmpty)
                if !follow {
                    XCTAssertTrue(hint.contains("仅在窗口内预览"))
                    XCTAssertFalse(host.findAccessibilityElements(role: .staticText, labelContains: "仅在窗口内预览").isEmpty)
                }
            }
            XCTAssertTrue(demo.accessibilityPerformPress())
            XCTAssertEqual(previews, sync && follow ? 1 : 0)
            XCTAssertEqual(store.preferences.nativeAmbient, sync)
            XCTAssertEqual(store.preferences.ambientEnabled, follow)
        }
    }

    @MainActor
    func testMade90OfflineEditsSurviveReconnectAndPreferenceReload() async throws {
        let url = try LightingTemporaryFiles.makePreferencesURL(prefix: "made90-offline") { block in
            self.addTeardownBlock(block)
        }
        let presence = MutablePresenceBox(false)
        let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
        var initial = DeckPreferences(projects: [])
        initial.menuBarLighting = .menuBarSoft
        try persistence.saveSynchronously(initial)
        let store = DeckStore(
            persistence: persistence,
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: Made90PresenceProbe { presence.detected }
        )
        let host = OffscreenViewHost(rootView: Made90LightingEditor(store: store), size: NSSize(width: 511, height: 500))
        defer { host.teardown() }
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "未连接 MADE90").isEmpty)
        for label in ["同步到键盘", "用按键显示状态"] {
            let toggle = try XCTUnwrap(host.findControl(exactLabel: label, subrole: .switch))
            XCTAssertTrue(toggle.isEnabled)
            XCTAssertTrue(toggle.accessibilityPerformPress())
            host.pumpLayout()
        }
        for label in ["深蓝", "静谧专注", "上移「工作中」优先级"] {
            let button = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: label).first, label)
            XCTAssertTrue(button.accessibilityPerformPress())
            host.pumpLayout()
        }
        let edited = store.preferences.lighting
        XCTAssertEqual(edited.brightness, 0.8, accuracy: 0.001)
        XCTAssertEqual(edited.priorityOrder, [.error, .waitingInput, .working, .finished, .idle])
        XCTAssertTrue(edited.keyMatrixEnabled)
        XCTAssertEqual(edited.keyMatrixBackgroundColor, "0B1320")

        presence.detected = true
        await store.refreshMade90DetectionAsync()
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "已检测到 MADE90").isEmpty)
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "灯带同步已关闭").isEmpty)
        store.ambientLive.update(AmbientLiveSnapshot(rgb: nil, label: "已接管", hardwareActive: true))
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "键盘灯已连接").isEmpty)
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "未连接 MADE90").isEmpty)
        XCTAssertEqual(store.preferences.lighting, edited)

        presence.detected = false
        store.ambientLive.update(.inactive)
        await store.refreshMade90DetectionAsync()
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "未连接 MADE90").isEmpty)
        XCTAssertTrue(store.preferences.nativeAmbient)
        XCTAssertEqual(store.preferences.lighting, edited)
        store.flushPersistence()
        let reloaded = DeckStore(
            persistence: PreferenceStore(url: url, writeMode: .synchronous),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(true)
        )
        XCTAssertTrue(reloaded.preferences.nativeAmbient)
        XCTAssertEqual(reloaded.preferences.lighting, edited)
        XCTAssertEqual(reloaded.preferences.menuBarLighting, .menuBarSoft)
    }

    @MainActor
    func testLightingSettingsShowOnlyTheSelectedDeviceAndKeepTheirOwnControls() throws {
        var prefs = DeckPreferences(projects: [])
        prefs.menuBarLightEnabled = false
        prefs.nativeAmbient = false
        prefs.lighting.keyMatrixEnabled = false

        let fixture = MacMenuBarSettingsFixture(persistence: InMemoryPreferenceStore(initial: prefs))
        fixture.navigation.navigate(to: .macMenuBar)
        let host = fixture.host(size: NSSize(width: 920, height: 720), appearance: .aqua)
        defer { host.teardown() }

        for title in ["Mac 顶部灯带", "MADE90 键盘"] {
            XCTAssertEqual(host.findAccessibilityElements(role: .button).filter { $0.accessibilityLabel() == title }.count, 1)
        }
        let macToggle = try XCTUnwrap(
            host.findControl(exactLabel: "启用 Mac 顶部灯带", role: .checkBox, subrole: .switch)
        )
        XCTAssertEqual((macToggle.accessibilityValue() as? NSNumber)?.intValue, 0)
        XCTAssertNil(host.findControl(exactLabel: "同步到键盘", role: .checkBox, subrole: .switch))
        let macSnapshot = host.renderSnapshotData()
        XCTAssertFalse(macSnapshot.isEmpty)

        let keyboard = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "MADE90 键盘", role: .button))
        XCTAssertTrue(keyboard.accessibilityPerformPress())
        host.pumpLayout()

        let made90Toggle = try XCTUnwrap(
            host.findControl(exactLabel: "同步到键盘", role: .checkBox, subrole: .switch)
        )
        XCTAssertEqual((made90Toggle.accessibilityValue() as? NSNumber)?.intValue, 0)
        XCTAssertNil(host.findControl(exactLabel: "启用 Mac 顶部灯带", role: .checkBox, subrole: .switch))
        let made90Snapshot = host.renderSnapshotData()
        XCTAssertNotEqual(macSnapshot, made90Snapshot)

        let mac = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "Mac 顶部灯带", role: .button))
        XCTAssertTrue(mac.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertNotNil(host.findControl(exactLabel: "启用 Mac 顶部灯带", role: .checkBox, subrole: .switch))
    }

    @MainActor
    func testMade90KeepsKeyboardBacklightButDoesNotDuplicateSessionColorControls() throws {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let host = OffscreenViewHost(
            rootView: Made90LightingEditor(store: store),
            size: NSSize(width: 740, height: 560)
        )
        defer { host.teardown() }
        XCTAssertNotNil(host.findControl(exactLabel: "用按键显示状态", role: .checkBox))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "其他按键底色"))
        for label in ["状态颜色", "会话状态颜色", "与顶部灯带同步", "与 MADE90 灯带同步"] {
            XCTAssertNil(host.findAccessibilityElement(exactLabel: label), label)
        }
    }

    @MainActor
    func testMacLightPreviewStaysVisibleWhilePlayingRulesInScrolledWindow() throws {
        let scenarios = [
            (MacMenuBarSettingsFixture.standard, true, false, "当前无活跃状态，灯带熄灭"),
            (MacMenuBarSettingsFixture.legacy, true, true, "当前预览：工作中"),
            (MacMenuBarSettingsFixture.minimum, false, true, "Mac 顶部灯带未开启")
        ]
        for (size, enabled, hasSession, expected) in scenarios {
            var prefs = DeckPreferences(projects: [])
            prefs.menuBarLightEnabled = enabled
            let fixture = MacMenuBarSettingsFixture(persistence: InMemoryPreferenceStore(initial: prefs))
            let store = fixture.store
            if hasSession {
                store.ingestSnapshot(MonitorSnapshot(
                    capturedAt: "2026-12-29T10:00:00.000Z",
                    sessions: [MonitorFixtureFactory.aggregate(
                        id: "claude:trial", harness: TestHarnessFixtures.claude, state: .working,
                        cwd: "/tmp/preview", title: "Working"
                    )]
                ))
                XCTAssertEqual(store.surfaceSnapshot.workingCount, 1)
            }
            let original = store.surfaceSnapshot
            fixture.navigation.navigate(to: .macMenuBar, highlight: "menubar-light-rules")
            let host = fixture.host(size: size, appearance: enabled ? .aqua : .darkAqua)
            defer { host.teardown() }
            host.pumpLayout(duration: 0.25)
            let scroll = try host.settingsDetailScrollView(containing: "上移「工作中」优先级")
            let clip = scroll.contentView
            let offset = clip.bounds.origin.y
            XCTAssertGreaterThan(offset, 0)
            let viewport = host.window.convertToScreen(clip.convert(clip.bounds, to: nil))
            let bar = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "Mac 顶部灯带预览"))
            XCTAssertFalse(bar.accessibilityFrame().isEmpty)
            XCTAssertTrue(host.window.frame.contains(bar.accessibilityFrame()))
            let buttons = host.findAccessibilityElements(role: .button, labelContains: "预览「")
            for state in [AmbientStateKey.working, .finished, .waitingInput, .error] {
                let button = try XCTUnwrap(buttons.first { $0.accessibilityLabel() == "预览「\(state.title)」灯效" })
                XCTAssertTrue(viewport.contains(button.accessibilityFrame()))
                XCTAssertTrue(button.accessibilityPerformPress())
                host.pumpLayout()

                let caption = try XCTUnwrap(host.findAccessibilityElements(labelContains: "当前预览：\(state.title)").first)
                XCTAssertTrue(host.window.frame.contains(caption.accessibilityFrame()))
                XCTAssertGreaterThanOrEqual(caption.accessibilityFrame().minY, viewport.maxY)
                XCTAssertEqual(clip.bounds.origin.y, offset, accuracy: 0.5)
                XCTAssertEqual(store.surfaceSnapshot, original)
            }
            host.pumpLayout(duration: 3.15)
            XCTAssertFalse(host.findAccessibilityElements(labelContains: expected).isEmpty, expected)
            XCTAssertTrue(host.findAccessibilityElements(labelContains: "当前预览：异常").isEmpty)
            XCTAssertEqual(clip.bounds.origin.y, offset, accuracy: 0.5)
            XCTAssertEqual(store.surfaceSnapshot, original)
            XCTAssertEqual(store.preferences.menuBarLightEnabled, enabled)
        }
    }

    @MainActor
    func testOffscreenLightingEditorsRestoreDefaultsIndependentlyViaButtons() throws {
        var initial = DeckPreferences(projects: [])
        initial.menuBarLighting = .menuBarSoft
        initial.lighting = .focus
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: initial),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )

        // 1. Offscreen Mac Top Light editor: press "恢复默认" -> resets menuBarLighting, keeps MADE90 .focus.
        let macHost = OffscreenViewHost(
            rootView: MacMenuBarLightStudioContent(
                store: store,
                screenInventory: MacLightDisplayFixture.Screens().makeInventory()
            ),
            size: NSSize(width: 920, height: 1200),
            appearance: .aqua
        )
        defer { macHost.teardown() }
        let resetMac = try XCTUnwrap(macHost.findAccessibilityElement(exactLabel: "恢复默认", role: .button))
        XCTAssertTrue(resetMac.accessibilityPerformPress())
        macHost.pumpLayout()
        XCTAssertEqual(store.preferences.menuBarLighting, AmbientLightingConfig.standard)
        XCTAssertEqual(store.preferences.lighting, AmbientLightingConfig.focus)

        // 2. Customize Mac again, then press "恢复默认" in offscreen MADE90 editor -> resets lighting, keeps Mac.
        XCTAssertTrue(store.edit(.applyMenuBarLightingPreset(.menuBarSoft)))
        let made90Host = OffscreenViewHost(
            rootView: Made90LightingEditor(store: store),
            size: NSSize(width: 920, height: 1200),
            appearance: .aqua
        )
        defer { made90Host.teardown() }
        let resetMade90 = try XCTUnwrap(made90Host.findAccessibilityElement(exactLabel: "重置灯光", role: .button))
        XCTAssertTrue(resetMade90.accessibilityPerformPress())
        made90Host.pumpLayout()
        XCTAssertEqual(store.preferences.lighting, AmbientLightingConfig.standard)
        XCTAssertEqual(store.preferences.menuBarLighting, AmbientLightingConfig.menuBarSoft)
    }

    @MainActor
    func testLightModeWaitingInputAmberBreathLiftsVisualFloorWithoutMutatingHIDRule() throws {
        let waitingRule = AmbientLightingConfig.standard.rule(for: .waitingInput)
        XCTAssertEqual(waitingRule.color, "FFB800")
        XCTAssertEqual(waitingRule.style, .breath)
        XCTAssertEqual(waitingRule.minBrightness, 0.16, accuracy: 0.001)

        let darkBounds = OpticalLightBarBreathFloor.resolvedBounds(
            state: .waitingInput,
            rule: waitingRule,
            masterBrightness: 1.0,
            isLightAppearance: false
        )
        let lightBounds = OpticalLightBarBreathFloor.resolvedBounds(
            state: .waitingInput,
            rule: waitingRule,
            masterBrightness: 1.0,
            isLightAppearance: true
        )

        XCTAssertEqual(darkBounds.low, 0.16, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(lightBounds.low, 0.55)
        XCTAssertLessThan(lightBounds.low, lightBounds.high)
        XCTAssertNotNil(
            OpticalLightBarBreathFloor.lightModeAmberUnderlayRGB(
                state: .waitingInput,
                rule: waitingRule,
                masterBrightness: 1.0,
                isLightAppearance: true
            )
        )
        XCTAssertNil(
            OpticalLightBarBreathFloor.lightModeAmberUnderlayRGB(
                state: .waitingInput,
                rule: waitingRule,
                masterBrightness: 1.0,
                isLightAppearance: false
            )
        )

        let view = OpticalLightBarNSView(frame: NSRect(x: 0, y: 0, width: 420, height: 36))
        view.layoutSubtreeIfNeeded()
        let live = AmbientLiveState()
        let project = DeckProject(path: "/tmp/amber-floor")
        let waiting = DeckSession(sessionId: "claude:wait", state: .waitingInput, title: "Waiting", project: project)

        view.configure(
            live: live,
            hasHardwareFrame: false,
            activity: AmbientActivity([waiting]),
            config: .standard,
            ambientEnabled: true,
            fallbackHex: waitingRule.color,
            localPreview: nil,
            windowVisible: true,
            barHeight: 36,
            cornerRadius: 9,
            showFallbackLabel: false,
            showBezel: false,
            ambientGlow: true,
            isLightAppearance: true
        )
        let appliedBounds = try XCTUnwrap(view.currentBreathOpacityBounds)
        XCTAssertGreaterThanOrEqual(appliedBounds.low, 0.55)
        XCTAssertEqual(appliedBounds.high, 1.0, accuracy: 0.01)
    }

    @MainActor
    func testHostedPriorityListsRetainAccessible24ptArrowsAndPersistOnPress() throws {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let host = OffscreenViewHost(
            rootView: MacMenuBarLightStudioContent(
                store: store,
                screenInventory: MacLightDisplayFixture.Screens().makeInventory()
            ),
            size: NSSize(width: 920, height: 1200),
            appearance: .aqua
        )
        defer { host.teardown() }

        let moveUpWaiting = try XCTUnwrap(
            host.findControl(exactLabel: "上移「等待输入或审批」优先级", role: .button)
        )
        XCTAssertGreaterThanOrEqual(moveUpWaiting.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(moveUpWaiting.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(moveUpWaiting.accessibilityPerformPress())
        host.pumpLayout()

        XCTAssertEqual(
            store.preferences.menuBarLighting.priorityOrder,
            [.waitingInput, .error, .finished, .working, .idle]
        )

        let keyboard = OffscreenViewHost(
            rootView: Made90LightingEditor(store: store),
            size: NSSize(width: 920, height: 1200),
            appearance: .aqua
        )
        defer { keyboard.teardown() }
        let moveUpMade90Waiting = try XCTUnwrap(
            keyboard.findControl(exactLabel: "上移「等待输入或审批」优先级", role: .button)
        )
        XCTAssertGreaterThanOrEqual(moveUpMade90Waiting.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(moveUpMade90Waiting.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(moveUpMade90Waiting.accessibilityPerformPress())
        keyboard.pumpLayout()

        XCTAssertEqual(
            store.preferences.lighting.priorityOrder,
            [.waitingInput, .error, .finished, .working, .idle]
        )
    }

    @MainActor
    func testHostedPopoverLightingTileUpdatesVisuallyWhenMacTopLightPresetApplied() {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let interaction = PopoverInteractionModel()
        store.registerSurface(interaction)
        let visibility = DeckWindowVisibility(isVisible: true)
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            signingStatus: .adHoc,
            probes: DeckPermissionProbes(
                checkAccessibility: { true },
                hasBundleIdentifier: { true },
                checkNotifications: { $0(.granted) }
            )
        )
        let updater = AppUpdater.live(onTerminateForInstall: {})

        let host = OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store,
                visibility: visibility,
                permissions: permissions,
                interaction: interaction,
                updater: updater,
                onOpenDashboard: {},
                onInspectSession: { _ in },
                onPrepareCommand: { _, _ in },
                onOpenSettings: { _, _ in },
                onDismissIfUnpinned: {},
                onQuit: {}
            ),
            size: NSSize(width: 396, height: 420),
            appearance: .aqua
        )
        defer { host.teardown() }

        let before = host.renderSnapshotData()
        XCTAssertFalse(before.isEmpty)

        PopoverLightingMenuActions.applyMacTopLightPreset(.menuBarSoft, in: store)
        let after = host.renderSnapshotData()
        XCTAssertNotEqual(before, after)
    }

    // MARK: - Panel Rendering, Optical LightBar GPU Mode & View Compatibility

    @MainActor
    func testFullHeightMenuBarLightUsesLighterOverlayBeforeMacOS26() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 100, width: 900, height: 24)
        let light = try XCTUnwrap(MenuBarLight(tone: .running, lighting: .standard))
        let behindMenu = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
        let overlay: [CGFloat] = [0.60, 0.35, 0.20, 0.05]
        let backdrop: [CGFloat] = [0.94, 0.72, 0.46, 0.08]
        let cases: [(Int, NSWindow.Level, [CGFloat])] = [
            (14, .statusBar, overlay), (15, .statusBar, overlay),
            (26, behindMenu, backdrop), (27, behindMenu, backdrop)
        ]
        for (version, level, alphas) in cases {
            let panel = MenuBarLightPanel(frame: frame, macOSMajorVersion: version)
            XCTAssertEqual(panel.animationBehavior, .none)
            panel.display(light, reduceMotion: false)
            XCTAssertEqual(panel.level, level, "macOS \(version)")
            XCTAssertTrue(panel.ignoresMouseEvents)
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertFalse(panel.canBecomeMain)
            XCTAssertEqual(panel.frame, frame)
            let band = try XCTUnwrap(panel.contentView?.layer?.sublayers?.first as? CAGradientLayer)
            XCTAssertEqual(band.frame, NSRect(origin: .zero, size: frame.size))
            XCTAssertEqual(band.startPoint, CGPoint(x: 0.5, y: 1))
            XCTAssertEqual(band.endPoint, CGPoint(x: 0.5, y: 0))
            XCTAssertEqual(band.locations, [0, 0.14, 0.55, 1])
            let colors = try XCTUnwrap(band.colors as? [CGColor])
            XCTAssertEqual(colors.count, alphas.count)
            for (color, alpha) in zip(colors, alphas) {
                XCTAssertEqual(color.alpha, alpha, accuracy: 0.001, "macOS \(version)")
            }
        }
    }

    @MainActor
    func testPanelLeavesMenuInputAloneAndHonorsReduceMotion() throws {
        _ = NSApplication.shared
        let panel = MenuBarLightPanel(frame: NSRect(x: 0, y: 100, width: 900, height: 24))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertFalse(panel.hasShadow)
        XCTAssertFalse(panel.isOpaque)
        if #available(macOS 26, *) {
            XCTAssertLessThan(panel.level.rawValue, NSWindow.Level.mainMenu.rawValue)
        } else {
            XCTAssertEqual(panel.level, .statusBar)
        }
        XCTAssertTrue(panel.collectionBehavior.contains(.ignoresCycle))
        XCTAssertTrue(panel.collectionBehavior.contains([.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary]))
        XCTAssertFalse(panel.collectionBehavior.contains(.fullScreenNone))
        let light = try XCTUnwrap(MenuBarLight(tone: .running, lighting: .standard))
        panel.display(light, reduceMotion: false)
        let band = try XCTUnwrap(panel.contentView?.layer?.sublayers?.first as? CAGradientLayer)
        XCTAssertNotNil(band.mask?.sublayers?.first?.animation(forKey: "sweep"))
        let error = try XCTUnwrap(MenuBarLight(tone: .error, lighting: .standard))
        panel.display(error, reduceMotion: false)
        XCTAssertNil(band.mask)
        XCTAssertEqual(band.animation(forKey: "pulse")?.repeatCount, Float(error.rule.flashCount))
        panel.display(light, reduceMotion: true)
        XCTAssertNil(band.mask)
        XCTAssertTrue(band.animationKeys()?.isEmpty ?? true)
        XCTAssertGreaterThan(band.opacity, 0)
    }

    @MainActor
    func testOpticalLightBarNSViewRunsPureGPUAnimationsWithoutTimersAndSwitchesToDirectFrameStreaming() {
        let view = OpticalLightBarNSView(frame: NSRect(x: 0, y: 0, width: 420, height: 15))
        view.layoutSubtreeIfNeeded()

        let live = AmbientLiveState()
        let preview = LocalAmbientPreviewModel()
        let project = DeckProject(path: "/tmp/gpu-bar")
        let working = DeckSession(sessionId: "w1", state: .working, title: "Working", project: project)
        let activity = AmbientActivity([working])

        view.configure(
            live: live,
            hasHardwareFrame: false,
            activity: activity,
            config: .standard,
            ambientEnabled: true,
            fallbackHex: "2484FF",
            localPreview: preview,
            windowVisible: true,
            barHeight: 9,
            cornerRadius: 5,
            showFallbackLabel: false,
            showBezel: true,
            ambientGlow: true
        )
        XCTAssertEqual(view.activeRenderMode, .gpuAmbient)
        XCTAssertTrue(view.hasActiveGPUAnimation)
        XCTAssertFalse(preview.hasActiveTimer)
        XCTAssertFalse(view.hasHardwareFrameSubscription)

        view.configure(
            live: live,
            hasHardwareFrame: false,
            activity: activity,
            config: .standard,
            ambientEnabled: true,
            fallbackHex: "2484FF",
            localPreview: preview,
            windowVisible: false,
            barHeight: 9,
            cornerRadius: 5,
            showFallbackLabel: false,
            showBezel: true,
            ambientGlow: true
        )
        XCTAssertEqual(view.activeRenderMode, .hiddenStatic)
        XCTAssertFalse(view.hasActiveGPUAnimation)
        XCTAssertFalse(preview.hasActiveTimer)

        view.configure(
            live: live,
            hasHardwareFrame: false,
            activity: activity,
            config: .standard,
            ambientEnabled: true,
            fallbackHex: "2484FF",
            localPreview: preview,
            windowVisible: true,
            barHeight: 36,
            cornerRadius: 9,
            showFallbackLabel: true,
            showBezel: false,
            ambientGlow: true
        )
        preview.trigger(.state(.waitingInput), config: .standard)
        XCTAssertTrue(preview.isPreviewActive)
        XCTAssertTrue(preview.hasActiveTimer)
        XCTAssertEqual(view.activeRenderMode, .localPreviewDemo)
        XCTAssertTrue(view.hasLocalPreviewSubscription)

        let hwRGB = [UInt8](repeating: 0x60, count: Made90LightbarRowGeometry.totalLEDs * 3)
        live.update(AmbientLiveSnapshot(rgb: hwRGB, label: "工作中 · 左右往返", hardwareActive: true))
        view.configure(
            live: live,
            hasHardwareFrame: true,
            activity: activity,
            config: .standard,
            ambientEnabled: true,
            fallbackHex: "2484FF",
            localPreview: preview,
            windowVisible: true,
            barHeight: 36,
            cornerRadius: 9,
            showFallbackLabel: true,
            showBezel: false,
            ambientGlow: true
        )
        XCTAssertEqual(view.activeRenderMode, .hardwareFrames)
        XCTAssertTrue(view.hasHardwareFrameSubscription)
        XCTAssertFalse(preview.hasActiveTimer)

        view.configure(
            live: live,
            hasHardwareFrame: false,
            activity: activity,
            config: .minimal,
            ambientEnabled: true,
            fallbackHex: "2484FF",
            localPreview: nil,
            windowVisible: true,
            barHeight: 9,
            cornerRadius: 5,
            showFallbackLabel: false,
            showBezel: true,
            ambientGlow: true
        )
        XCTAssertEqual(view.activeRenderMode, .gpuAmbient)
        XCTAssertFalse(view.hasActiveGPUAnimation)
    }

    @MainActor
    func testViewInitializersRemainCompatibleAndDraftAvoidsSpuriousEmissions() {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        _ = Made90LightingEditor(store: store)
        _ = MacMenuBarLightStudioContent(
            store: store,
            screenInventory: MacLightDisplayFixture.Screens().makeInventory()
        )
        _ = CommandsView(store: store, hotkeyCenter: HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend()))

        let draft = DebouncedPreferenceDraft(
            initialValue: AmbientLightingConfig.standard,
            debounceInterval: .milliseconds(50),
            normalize: { $0.normalized() },
            onCommit: { _ in }
        )
        var emissions = 0
        let sub = draft.objectWillChange.sink { _ in emissions += 1 }
        defer { sub.cancel() }

        draft.syncExternal(.standard)
        XCTAssertEqual(emissions, 0)
    }
}
