@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import Combine
import Foundation
import Made90Lighting
import SwiftUI
import XCTest

final class LightingStudioSignalTruthTests: XCTestCase {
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
    private final class SpyDisplaySurface: DisplaySurface {
        let surfaceID = "spy-lighting-truth"
        private(set) var snapshots: [DeckSurfaceSnapshot] = []

        func render(snapshot: DeckSurfaceSnapshot) {
            snapshots.append(snapshot)
        }
    }

    // MARK: - Slice 1: Zero-Device-Open MADE90 Presence Seam & Default Studio Surface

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
        let spy = SpyDisplaySurface()
        store.registerSurface(spy)

        XCTAssertFalse(store.made90Detected)
        XCTAssertFalse(store.preferencesSlice.made90Detected)
        XCTAssertFalse(store.surfaceSnapshot.ambientHardwareDetected)
        XCTAssertEqual(spy.snapshots.last?.ambientHardwareDetected, false)

        // Default Lighting Studio surface focuses Mac Top Light when MADE90 is absent and sync is off.
        XCTAssertEqual(
            LightingStudioSurface.defaultSurface(for: store.surfaceSnapshot),
            .macMenuBar
        )

        // Plugging in MADE90 (detected read-only even while nativeAmbient remains false) updates store, slice & surfaces.
        box.detected = true
        await store.refreshMade90DetectionAsync()

        XCTAssertTrue(store.made90Detected)
        XCTAssertTrue(store.preferencesSlice.made90Detected)
        XCTAssertTrue(store.surfaceSnapshot.ambientHardwareDetected)
        XCTAssertEqual(spy.snapshots.last?.ambientHardwareDetected, true)
        XCTAssertEqual(
            LightingStudioSurface.defaultSurface(for: store.surfaceSnapshot),
            .made90
        )

        // Unplugging MADE90 flips detection back to false without touching hardware sync preference.
        box.detected = false
        await store.refreshMade90DetectionAsync()

        XCTAssertFalse(store.made90Detected)
        XCTAssertFalse(store.preferencesSlice.made90Detected)
        XCTAssertFalse(store.surfaceSnapshot.ambientHardwareDetected)
        XCTAssertEqual(
            LightingStudioSurface.defaultSurface(for: store.surfaceSnapshot),
            .macMenuBar
        )
    }

    @MainActor
    func testMade90SettingsTrackPlugAndUnplugWhileSyncIsOff() async throws {
        let presence = MutablePresenceBox(false)
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: Made90PresenceProbe { presence.detected }
        )
        let host = OffscreenViewHost(
            rootView: Made90LightingEditor(store: store).environment(\.deckWindowVisible, true),
            size: NSSize(width: 511, height: 500)
        )
        defer { host.teardown() }
        presence.detected = true
        await TestSupport.waitUntil { store.made90Detected }
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "已检测到 MADE90").isEmpty)
        presence.detected = false
        await TestSupport.waitUntil { !store.made90Detected }
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "未连接 MADE90").isEmpty)
        XCTAssertFalse(store.preferences.nativeAmbient)
    }

    @MainActor
    func testMade90OfflineEditsSurviveReconnectAndPreferenceReload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("preferences.json")
        let presence = MutablePresenceBox(false)
        let persistence = PreferenceStore(url: url, writeMode: .asynchronous)
        var initial = DeckPreferences(projects: [])
        initial.menuBarLighting = .menuBarSoft
        try persistence.saveSynchronously(initial)
        let store = DeckStore(
            persistence: persistence, defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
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
            defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(true)
        )
        XCTAssertTrue(reloaded.preferences.nativeAmbient)
        XCTAssertEqual(reloaded.preferences.lighting, edited)
        XCTAssertEqual(reloaded.preferences.menuBarLighting, .menuBarSoft)
    }

    func testLightingStudioDefaultSurfaceTruthTable() {
        // No hardware detected & hardware sync off -> Mac Top Light first
        XCTAssertEqual(
            LightingStudioSurface.defaultSurface(
                made90Detected: false,
                nativeAmbientEnabled: false,
                keyMatrixEnabled: false
            ),
            .macMenuBar
        )
        // MADE90 physically detected -> MADE90 surface
        XCTAssertEqual(
            LightingStudioSurface.defaultSurface(
                made90Detected: true,
                nativeAmbientEnabled: false,
                keyMatrixEnabled: false
            ),
            .made90
        )
        // MADE90 ambient hardware sync enabled -> MADE90 surface
        XCTAssertEqual(
            LightingStudioSurface.defaultSurface(
                made90Detected: false,
                nativeAmbientEnabled: true,
                keyMatrixEnabled: false
            ),
            .made90
        )
        // MADE90 97-key matrix enabled -> MADE90 surface
        XCTAssertEqual(
            LightingStudioSurface.defaultSurface(
                made90Detected: false,
                nativeAmbientEnabled: false,
                keyMatrixEnabled: true
            ),
            .made90
        )
    }

    // MARK: - Slice 2: Mac Top Light Off-State Display Row Status & Unified Dual-Surface Studio

    func testScreenLightDisplayRowStatusNeverShowsActiveGreenWhenMasterSwitchIsOff() {
        // Master switch OFF -> ALWAYS "未开启" and never active green across all display configurations.
        for isTargeted in [true, false] {
            for isPrimary in [true, false] {
                for hasMenuBar in [true, false] {
                    for separateSpaces in [true, false] {
                        let status = ScreenLightDisplayRowStatus.resolve(
                            isLightEnabled: false,
                            isTargeted: isTargeted,
                            isPrimary: isPrimary,
                            hasMenuBar: hasMenuBar,
                            screensHaveSeparateSpaces: separateSpaces
                        )
                        XCTAssertEqual(status, .disabled)
                        XCTAssertEqual(status.badgeTitle, "未开启")
                        XCTAssertFalse(status.isActiveGreen)
                        XCTAssertNotEqual(status.badgeTitle, "展示中")
                    }
                }
            }
        }

        // Master switch ON + targeted + primary + menu bar visible -> green "展示中"
        let activePrimary = ScreenLightDisplayRowStatus.resolve(
            isLightEnabled: true,
            isTargeted: true,
            isPrimary: true,
            hasMenuBar: true,
            screensHaveSeparateSpaces: true
        )
        XCTAssertEqual(activePrimary, .active)
        XCTAssertEqual(activePrimary.badgeTitle, "展示中")
        XCTAssertTrue(activePrimary.isActiveGreen)

        // Master switch ON + secondary without separate spaces -> ineligible (not active green)
        let ineligibleSecondary = ScreenLightDisplayRowStatus.resolve(
            isLightEnabled: true,
            isTargeted: true,
            isPrimary: false,
            hasMenuBar: false,
            screensHaveSeparateSpaces: false
        )
        XCTAssertEqual(ineligibleSecondary, .ineligible)
        XCTAssertFalse(ineligibleSecondary.isActiveGreen)

        // Master switch ON + menu bar hidden -> menuBarHidden (not active green)
        let hiddenMenuBar = ScreenLightDisplayRowStatus.resolve(
            isLightEnabled: true,
            isTargeted: true,
            isPrimary: true,
            hasMenuBar: false,
            screensHaveSeparateSpaces: true
        )
        XCTAssertEqual(hiddenMenuBar, .menuBarHidden)
        XCTAssertFalse(hiddenMenuBar.isActiveGreen)

        // Master switch ON + specific mode unchecked screen -> unselected
        let unselected = ScreenLightDisplayRowStatus.resolve(
            isLightEnabled: true,
            isTargeted: false,
            isPrimary: false,
            hasMenuBar: true,
            screensHaveSeparateSpaces: true
        )
        XCTAssertEqual(unselected, .unselected)
        XCTAssertFalse(unselected.isActiveGreen)
    }

    @MainActor
    func testHostedLightingViewDefaultsToMacTopLightWithoutMade90AndSwitchesCleanlyToMade90() throws {
        var prefs = DeckPreferences(projects: [])
        prefs.menuBarLightEnabled = false
        prefs.nativeAmbient = false
        prefs.lighting.keyMatrixEnabled = false

        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let ui = DeckViewState()

        let host = OffscreenViewHost(
            rootView: LightingView(store: store, ui: ui),
            size: NSSize(width: 920, height: 720),
            appearance: .aqua
        )
        defer { host.teardown() }

        // Without MADE90 hardware or sync enabled, LightingView defaults directly to Mac Top Light controls.
        let macToggle = try XCTUnwrap(
            host.findControl(exactLabel: "启用 Mac 顶部灯带", role: .checkBox, subrole: .switch),
            "Without MADE90 hardware or sync enabled, LightingView must default directly to Mac Top Light controls"
        )
        XCTAssertEqual((macToggle.accessibilityValue() as? NSNumber)?.intValue, 0)
        XCTAssertNil(
            host.findControl(exactLabel: "同步到键盘", role: .checkBox, subrole: .switch),
            "MADE90 hardware controls should not be shown while Mac Top Light surface is selected"
        )
        let macSnapshot = host.renderSnapshotData()
        XCTAssertFalse(macSnapshot.isEmpty)

        // Switching to MADE90 via DeckViewState reveals MADE90 hardware controls directly.
        ui.openLighting(surface: .made90)
        host.pumpLayout()

        let made90Toggle = try XCTUnwrap(
            host.findControl(exactLabel: "同步到键盘", role: .checkBox, subrole: .switch),
            "Switching LightingView surface to MADE90 must present MADE90 hardware controls"
        )
        XCTAssertEqual((made90Toggle.accessibilityValue() as? NSNumber)?.intValue, 0)
        XCTAssertNil(
            host.findControl(exactLabel: "启用 Mac 顶部灯带", role: .checkBox, subrole: .switch)
        )
        let made90Snapshot = host.renderSnapshotData()
        XCTAssertNotEqual(macSnapshot, made90Snapshot)

        // Routing back to .macMenuBar via DeckViewState restores Mac Top Light surface cleanly.
        ui.openLighting(surface: .macMenuBar)
        host.pumpLayout()
        XCTAssertNotNil(
            host.findControl(exactLabel: "启用 Mac 顶部灯带", role: .checkBox, subrole: .switch)
        )
    }

    @MainActor
    func testMade90KeepsKeyboardBacklightButDoesNotDuplicateSessionColorControls() throws {
        let store = DeckStore(persistence: InMemoryPreferenceStore(), defaultProject: nil, made90PresenceProbe: .constant(false))
        let host = OffscreenViewHost(
            rootView: LightingView(store: store, initialSurface: .made90),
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
                    sessions: [TestSupport.aggregate(id: "claude:trial", harness: .claude, state: .working,
                                                     cwd: "/tmp/preview", title: "Working")]
                ))
                XCTAssertEqual(store.surfaceSnapshot.workingCount, 1)
            }
            let original = store.surfaceSnapshot
            fixture.navigation.navigate(to: .macMenuBar, highlight: "menubar-light-rules")
            let host = fixture.host(size: size, appearance: enabled ? .aqua : .darkAqua)
            defer { host.teardown() }
            host.pumpLayout(duration: 0.25)
            let scroll = try XCTUnwrap(host.allViews().compactMap { $0 as? NSScrollView }.max {
                $0.frame.width < $1.frame.width
            })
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
    func testHostedLightingViewDefaultsToMade90WhenKeyboardDetected() throws {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(true)
        )
        let host = OffscreenViewHost(
            rootView: LightingView(store: store),
            size: NSSize(width: 920, height: 720),
            appearance: .aqua
        )
        defer { host.teardown() }

        XCTAssertNotNil(
            host.findControl(exactLabel: "同步到键盘", role: .checkBox, subrole: .switch),
            "When MADE90 is detected read-only, LightingView must default to the MADE90 surface"
        )
    }

    // MARK: - Slice 3: Popover Lighting Tile Signal Truth & Independent Surface Actions

    func testHiddenStripNeverClaimsToBeActiveInPopoverOrOnScreen() {
        var prefs = DeckPreferences.initial(project: nil)
        prefs.menuBarLightEnabled = true
        let tile = PopoverLightingTilePresentation(preferences: prefs, reduceTransparency: true)
        XCTAssertFalse(tile.isActive)
        XCTAssertFalse(tile.isMacLightActive)
        XCTAssertEqual(tile.subtitle, "系统已隐藏")
        let row = ScreenLightDisplayRowStatus.resolve(
            isLightEnabled: true, isTargeted: true, isPrimary: true, hasMenuBar: true,
            screensHaveSeparateSpaces: true, reduceTransparency: true
        )
        XCTAssertFalse(row.isActiveGreen)
        XCTAssertEqual(row.badgeTitle, "系统已隐藏")
        prefs.nativeAmbient = true
        let keyboard = PopoverLightingTilePresentation(preferences: prefs, reduceTransparency: true)
        XCTAssertTrue(keyboard.isMade90Active)
        XCTAssertTrue(keyboard.isActive)
        XCTAssertFalse(keyboard.isMacLightActive)
        XCTAssertFalse(PopoverLightingTilePresentation(
            preferences: prefs, reduceTransparency: true, made90Available: false
        ).isActive)
    }

    func testPopoverLightingTileTruthTableAcrossAllMacAndMade90States() {
        // Default initial preferences: menuBarLightEnabled=false, nativeAmbient=false, ambientEnabled=true
        // MUST be inactive and show "未开启" (never false blue active!).
        let initial = DeckPreferences.initial(project: nil)
        let initialTile = PopoverLightingTilePresentation(preferences: initial)
        XCTAssertFalse(initialTile.isMacLightActive)
        XCTAssertFalse(initialTile.isMade90Active)
        XCTAssertFalse(initialTile.isActive)
        XCTAssertEqual(initialTile.subtitle, "未开启")

        // MADE90 hardware sync ON, but follow session state (ambientEnabled) OFF -> still inactive "未开启"
        var syncWithoutFollow = initial
        syncWithoutFollow.nativeAmbient = true
        syncWithoutFollow.ambientEnabled = false
        let syncOnlyTile = PopoverLightingTilePresentation(preferences: syncWithoutFollow)
        XCTAssertFalse(syncOnlyTile.isMade90Active)
        XCTAssertFalse(syncOnlyTile.isActive)
        XCTAssertEqual(syncOnlyTile.subtitle, "未开启")

        // Mac Top Light ON only -> active blue, subtitle reflects Mac Top Light preset
        var macSoft = initial
        macSoft.menuBarLightEnabled = true
        macSoft.menuBarLighting = macSoft.menuBarLighting.applyingMenuBarPreset(.menuBarSoft)
        let macSoftTile = PopoverLightingTilePresentation(preferences: macSoft)
        XCTAssertTrue(macSoftTile.isMacLightActive)
        XCTAssertFalse(macSoftTile.isMade90Active)
        XCTAssertTrue(macSoftTile.isActive)
        XCTAssertEqual(macSoftTile.subtitle, "柔和护眼")

        // MADE90 sync ON + follow ON only -> active blue, subtitle reflects MADE90 preset
        var made90Focus = initial
        made90Focus.nativeAmbient = true
        made90Focus.ambientEnabled = true
        made90Focus.lighting = made90Focus.lighting.applyingPreset(.focus)
        let made90FocusTile = PopoverLightingTilePresentation(preferences: made90Focus)
        XCTAssertFalse(made90FocusTile.isMacLightActive)
        XCTAssertTrue(made90FocusTile.isMade90Active)
        XCTAssertTrue(made90FocusTile.isActive)
        XCTAssertEqual(made90FocusTile.subtitle, "静谧专注")

        // Both active with identical preset -> shared preset label; different presets -> "双灯带"
        var bothStandard = initial
        bothStandard.menuBarLightEnabled = true
        bothStandard.nativeAmbient = true
        bothStandard.ambientEnabled = true
        XCTAssertEqual(PopoverLightingTilePresentation(preferences: bothStandard).subtitle, "默认")

        var bothDifferent = bothStandard
        bothDifferent.menuBarLighting = bothDifferent.menuBarLighting.applyingMenuBarPreset(.menuBarSoft)
        bothDifferent.lighting = bothDifferent.lighting.applyingPreset(.focus)
        let bothDiffTile = PopoverLightingTilePresentation(preferences: bothDifferent)
        XCTAssertTrue(bothDiffTile.isActive)
        XCTAssertEqual(bothDiffTile.subtitle, "双灯带")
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

        // Switching Mac Top Light preset without MADE90 immediately enables Mac Top Light and updates menuBarLighting.
        PopoverLightingMenuActions.applyMacTopLightPreset(.menuBarSoft, in: store)
        XCTAssertTrue(store.preferences.menuBarLightEnabled)
        XCTAssertTrue(store.surfaceSnapshot.menuBarLightEnabled)
        XCTAssertTrue(store.preferences.menuBarLighting.matchesMenuBarPreset(.menuBarSoft))
        XCTAssertFalse(store.preferences.nativeAmbient, "Mac Top Light preset must not enable MADE90 hardware sync")
        XCTAssertTrue(store.preferences.lighting.matchesPreset(.standard), "Mac Top Light preset must not overwrite MADE90 lighting")

        let activeTile = PopoverLightingTilePresentation(preferences: store.preferences)
        XCTAssertTrue(activeTile.isActive)
        XCTAssertEqual(activeTile.subtitle, "柔和护眼")

        // MenuBarStatusSignature immediately produces a live screen light bar using the new preset brightness.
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

        // Toggling Mac Top Light off returns tile immediately to inactive "未开启".
        PopoverLightingMenuActions.toggleMacTopLight(in: store)
        XCTAssertFalse(store.preferences.menuBarLightEnabled)
        let offTile = PopoverLightingTilePresentation(preferences: store.preferences)
        XCTAssertFalse(offTile.isActive)
        XCTAssertEqual(offTile.subtitle, "未开启")

        // MADE90 section toggle independently controls MADE90 hardware sync without turning Mac Top Light back on.
        PopoverLightingMenuActions.toggleMade90AmbientSync(in: store)
        XCTAssertTrue(store.preferences.nativeAmbient)
        XCTAssertTrue(store.preferences.ambientEnabled)
        XCTAssertFalse(store.preferences.menuBarLightEnabled)
        let made90Tile = PopoverLightingTilePresentation(preferences: store.preferences)
        XCTAssertTrue(made90Tile.isActive)
        XCTAssertEqual(made90Tile.subtitle, "默认")

        // MADE90 preset updates MADE90 lighting independently.
        PopoverLightingMenuActions.applyMade90Preset(.focus, in: store)
        XCTAssertTrue(store.preferences.lighting.matchesPreset(.focus))
        XCTAssertTrue(store.preferences.menuBarLighting.matchesMenuBarPreset(.menuBarSoft))
        XCTAssertEqual(PopoverLightingTilePresentation(preferences: store.preferences).subtitle, "静谧专注")
    }

    // MARK: - Slice 4: Simulated Lightbar Visibility, Light-Mode Amber Breath Floor & Preview Orb Sync

    func testSimulatedLightBarHiddenInDashboardAndPopoverUnlessHardwareLightingEnabled() {
        let project = DeckProject(path: "/tmp/sim-strip")
        let working = DeckSession(sessionId: "claude:w1", state: .working, title: "Active", project: project)

        // Default state: ambientEnabled=true, nativeAmbientEnabled=false -> MUST NOT render simulated keyboard strip.
        let defaultSnap = DeckSurfaceSnapshot(
            sessions: [working],
            attentionQueue: [],
            workingCount: 1,
            ambientEnabled: true,
            nativeAmbientEnabled: false
        )
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: defaultSnap))
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInPopover(snapshot: defaultSnap))

        // Mac Top Light enabled alone (no hardware sync) -> STILL must not render simulated keyboard strip.
        let macOnlySnap = DeckSurfaceSnapshot(
            sessions: [working],
            attentionQueue: [],
            workingCount: 1,
            menuBarLightEnabled: true,
            ambientEnabled: true,
            nativeAmbientEnabled: false
        )
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: macOnlySnap))
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInPopover(snapshot: macOnlySnap))

        // Hardware sync enabled but follow state (ambientEnabled) off -> hidden.
        let syncButOffSnap = DeckSurfaceSnapshot(
            sessions: [working],
            attentionQueue: [],
            workingCount: 1,
            ambientEnabled: false,
            nativeAmbientEnabled: true
        )
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: syncButOffSnap))
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInPopover(snapshot: syncButOffSnap))

        // Hardware sync enabled AND ambientEnabled=true -> visible with concise caption; popover requires sessions.
        let activeHardwareEmptySnap = DeckSurfaceSnapshot(
            sessions: [],
            attentionQueue: [],
            ambientEnabled: true,
            nativeAmbientEnabled: true
        )
        XCTAssertTrue(SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: activeHardwareEmptySnap))
        XCTAssertFalse(SimulatedLightBarVisibility.shouldShowInPopover(snapshot: activeHardwareEmptySnap))

        let activeHardwareSnap = DeckSurfaceSnapshot(
            sessions: [working],
            attentionQueue: [],
            workingCount: 1,
            ambientEnabled: true,
            nativeAmbientEnabled: true
        )
        XCTAssertTrue(SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: activeHardwareSnap))
        XCTAssertTrue(SimulatedLightBarVisibility.shouldShowInPopover(snapshot: activeHardwareSnap))
        XCTAssertEqual(SimulatedLightBarVisibility.dashboardCaption(snapshot: activeHardwareSnap), "MADE90 灯带 · 工作中")
    }

    @MainActor
    func testLightModeWaitingInputAmberBreathLiftsVisualFloorWithoutMutatingHIDRule() throws {
        let waitingRule = AmbientLightingConfig.standard.rule(for: .waitingInput)
        XCTAssertEqual(waitingRule.color, "FFB800")
        XCTAssertEqual(waitingRule.style, .breath)
        XCTAssertEqual(waitingRule.minBrightness, 0.16, accuracy: 0.001, "Underlying HID rule must remain untouched")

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
        XCTAssertGreaterThanOrEqual(lightBounds.low, 0.55, "Light-mode amber breath trough must be lifted to stay crisp and never turn muddy brown")
        XCTAssertLessThan(lightBounds.low, lightBounds.high, "Light-mode breath must still visibly animate")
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

        // Real CALayer GPU breath animation inside OpticalLightBarNSView adopts the lifted light-mode trough.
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

    func testAmbientPreviewHeaderOrbAlwaysMatchesLiveMacroAndPreviewStateColor() {
        let project = DeckProject(path: "/tmp/orb-sync")
        let waiting = DeckSession(sessionId: "claude:wait", state: .waitingInput, title: "Wait", project: project)
        let working = DeckSession(sessionId: "codex:work", harness: .codex, state: .working, title: "Work", project: project)
        let error = DeckSession(sessionId: "pi:err", harness: .pi, state: .error, title: "Err", project: project)

        let waitingSnap = DeckSurfaceSnapshot(
            sessions: [working, waiting],
            attentionQueue: [waiting],
            waitingInputCount: 1,
            workingCount: 1
        )
        // Live local preview with waitingInput highest-priority -> orb MUST be amber FFB800 (not hardcoded blue 4C8DFF!)
        let waitingPresentation = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: true,
            mirrorsKeyboard: false,
            hardwareLabel: "等待连接 MADE90",
            snapshot: waitingSnap,
            lighting: .standard
        )
        XCTAssertEqual(waitingPresentation.activeState, .waitingInput)
        XCTAssertEqual(waitingPresentation.orbHex, "FFB800")
        XCTAssertTrue(waitingPresentation.orbActive)
        XCTAssertFalse(waitingPresentation.orbPulse)

        // Mirrored keyboard with error highest-priority -> orb MUST be red FF1E28 (not hardcoded green 22C55E!)
        let errorSnap = DeckSurfaceSnapshot(
            sessions: [working, waiting, error],
            attentionQueue: [waiting, error],
            waitingInputCount: 1,
            unseenErrorCount: 1,
            workingCount: 1
        )
        let mirroredError = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: true,
            mirrorsKeyboard: true,
            hardwareLabel: "异常 · 闪烁",
            snapshot: errorSnap,
            lighting: .standard
        )
        XCTAssertEqual(mirroredError.activeState, .error)
        XCTAssertEqual(mirroredError.orbHex, "FF1E28")
        XCTAssertTrue(mirroredError.orbActive)
        XCTAssertTrue(mirroredError.orbPulse)
        XCTAssertEqual(mirroredError.statusBadgeText, "异常 · 闪烁")

        // Explicit preview overrides live session state color immediately
        let previewWorking = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: true,
            mirrorsKeyboard: false,
            hardwareLabel: "",
            snapshot: errorSnap,
            lighting: .standard,
            previewState: .finished
        )
        XCTAssertEqual(previewWorking.activeState, .finished)
        XCTAssertEqual(previewWorking.orbHex, "30D158")
        XCTAssertEqual(previewWorking.statusBadgeText, "预览 · 待验收")

        // Idle under Focus preset (.releaseNative) -> inactive muted orb
        let idleSnap = DeckSurfaceSnapshot(sessions: [], attentionQueue: [])
        let focusIdle = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: true,
            mirrorsKeyboard: false,
            hardwareLabel: "",
            snapshot: idleSnap,
            lighting: .focus
        )
        XCTAssertEqual(focusIdle.orbHex, AmbientPreviewHeaderPresentation.inactiveOrbHex)
        XCTAssertFalse(focusIdle.orbActive)

        // Ambient disabled -> inactive muted orb + "已关闭"
        let disabled = AmbientPreviewHeaderPresentation.resolve(
            ambientEnabled: false,
            mirrorsKeyboard: false,
            hardwareLabel: "",
            snapshot: waitingSnap,
            lighting: .standard
        )
        XCTAssertEqual(disabled.orbHex, AmbientPreviewHeaderPresentation.inactiveOrbHex)
        XCTAssertFalse(disabled.orbActive)
        XCTAssertEqual(disabled.statusBadgeText, "已关闭")
    }

    @MainActor
    func testAmbientPreviewHeaderOrbTracksHardwareMirrorFlashExpiryFallback() async throws {
        let clock = SeamTestClock()
        let wiredInterface = Made90HIDInterfaceInfo(
            locationID: 0x1410_0001,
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
            id: "fake-made90-flash-sync",
            interface: wiredInterface,
            identity: Made90DeviceIdentity(interface: wiredInterface)
        )
        let transport = SeamFakeMade90Transport(devices: [descriptor])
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
        defer { adapter.stop() }

        let project = DeckProject(path: "/tmp/orb-hw-flash")
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T10:00:00.000Z",
            sessions: [
                TestSupport.aggregate(
                    id: "pi:err-hw",
                    harness: .pi,
                    state: .error,
                    reason: "failed",
                    cwd: project.path,
                    title: "Error",
                    updatedAt: "2026-12-29T10:00:00.000Z"
                ),
                TestSupport.aggregate(
                    id: "claude:wait-hw",
                    harness: .claude,
                    state: .waitingInput,
                    reason: "approval",
                    cwd: project.path,
                    title: "Waiting",
                    updatedAt: "2026-12-29T10:00:00.000Z"
                )
            ]
        ))
        await adapter.syncAndSendNow()

        // 1. During active error flash burst under hardware mirroring: orb is red FF1E28.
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

        // 2. Advance past error flash burst duration: hardware 201-LED strip falls back to waitingInput,
        //    and the top-left orb MUST immediately switch to amber FFB800 even though the unseen error
        //    is still present in `snapshot.ambientActivity.highestPriority`.
        let flashDuration = store.preferences.lighting.rule(for: .error).flashBurstDuration
        clock.advance(by: .milliseconds(Int((flashDuration + 0.5) * 1000)))
        await adapter.syncAndSendNow()

        XCTAssertEqual(
            store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.lighting),
            .error,
            "Precondition: untimed snapshot still reports unseen error as highest priority"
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

        // 3. Under Focus preset (.idle = .releaseNative) with only an error session, flash expiry
        //    releases the 201-LED strip to native and dims the orb to inactive instead of staying stuck on red.
        XCTAssertTrue(store.edit(.applyLightingPreset(.focus)))
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T10:01:00.000Z",
            sessions: [
                TestSupport.aggregate(
                    id: "pi:err-hw-2",
                    harness: .pi,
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

    // MARK: - Slice 5: Drag-and-Drop & Arrow Priority Reordering Persistence

    func testPriorityReorderSupportsIndexAndTargetDropsForBothMade90AndMacTopLight() {
        // 1. Full 5-state MADE90 priority drag reorder (upward and downward)
        var made90 = AmbientLightingConfig.standard
        XCTAssertEqual(made90.priorityOrder, [.error, .waitingInput, .finished, .working, .idle])

        made90.movePriority(.working, toTarget: .error, activeOnly: false)
        XCTAssertEqual(made90.priorityOrder, [.working, .error, .waitingInput, .finished, .idle])

        made90.movePriority(.working, toTarget: .finished, activeOnly: false)
        XCTAssertEqual(made90.priorityOrder, [.error, .waitingInput, .finished, .working, .idle])

        made90.movePriority(.finished, toIndex: 0)
        XCTAssertEqual(made90.priorityOrder, [.finished, .error, .waitingInput, .working, .idle])

        // 2. Mac Top Light active-only drag reorder keeps .idle pinned at the end
        var macLight = AmbientLightingConfig.standard
        macLight.movePriority(.working, toTarget: .error, activeOnly: true)
        XCTAssertEqual(macLight.priorityOrder, [.working, .error, .waitingInput, .finished, .idle])

        macLight.movePriority(.working, toTarget: .finished, activeOnly: true)
        XCTAssertEqual(macLight.priorityOrder, [.error, .waitingInput, .finished, .working, .idle])

        // Attempting to drag .idle in active-only mode is a safe no-op
        let beforeIdleDrag = macLight.priorityOrder
        macLight.movePriority(.idle, toTarget: .error, activeOnly: true)
        XCTAssertEqual(macLight.priorityOrder, beforeIdleDrag)
    }

    @MainActor
    func testPriorityReorderPersistsImmediatelyAndUpdatesSurfaceMacroAndMenuBarLight() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-ticket17-priority-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let prefURL = dir.appendingPathComponent("preferences.json")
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

        // Ingest competing working + waitingInput sessions
        let project = DeckProject(path: dir.path)
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T10:00:00.000Z",
            sessions: [
                MonitorSessionAggregate(
                    sessionId: "claude:wait",
                    harness: .claude,
                    rootInstanceId: "claude:wait",
                    aggregatedState: .waitingInput,
                    updatedAt: "2026-12-29T10:00:00.000Z",
                    instances: [
                        MonitorInstanceState(
                            instanceId: "claude:wait",
                            sessionId: "claude:wait",
                            harness: .claude,
                            primaryState: .waitingInput,
                            lifecycle: .alive,
                            stateSince: "2026-12-29T10:00:00.000Z",
                            lastSeenAt: "2026-12-29T10:00:00.000Z",
                            metadata: .init(cwd: project.path, title: "Waiting")
                        )
                    ]
                ),
                MonitorSessionAggregate(
                    sessionId: "codex:work",
                    harness: .codex,
                    rootInstanceId: "codex:work",
                    aggregatedState: .working,
                    updatedAt: "2026-12-29T10:00:00.000Z",
                    instances: [
                        MonitorInstanceState(
                            instanceId: "codex:work",
                            sessionId: "codex:work",
                            harness: .codex,
                            primaryState: .working,
                            lifecycle: .alive,
                            stateSince: "2026-12-29T10:00:00.000Z",
                            lastSeenAt: "2026-12-29T10:00:00.000Z",
                            metadata: .init(cwd: project.path, title: "Working")
                        )
                    ]
                )
            ]
        ))

        XCTAssertEqual(store.surfaceSnapshot.macroState, .waitingInput)
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).indicator.tone, .waiting)

        // Drag-reorder MADE90: move .working ahead of .error -> macroState immediately becomes .working
        var reorderedMade90 = store.preferences.lighting
        reorderedMade90.movePriority(.working, toTarget: .error, activeOnly: false)
        XCTAssertTrue(store.edit(.updateLighting(reorderedMade90)))
        XCTAssertEqual(store.surfaceSnapshot.macroState, .working)
        XCTAssertEqual(store.surfaceSnapshot.macroColorHex, reorderedMade90.rule(for: .working).color)

        // Drag-reorder Mac Top Light: move .working ahead of .error -> MenuBarStatusSignature immediately switches to .running
        var reorderedMac = store.preferences.menuBarLighting
        reorderedMac.movePriority(.working, toTarget: .error, activeOnly: true)
        XCTAssertTrue(store.edit(.updateMenuBarLighting(reorderedMac)))
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).indicator.tone, .running)

        // Reload from disk to verify immediate persistence of both priority orders
        store.flushPersistence()
        let reloaded = prefStore.load(defaultProject: nil).value
        XCTAssertEqual(reloaded.lighting.priorityOrder, [.working, .error, .waitingInput, .finished, .idle])
        XCTAssertEqual(reloaded.menuBarLighting.priorityOrder, [.working, .error, .waitingInput, .finished, .idle])
    }

    @MainActor
    func testHostedPriorityListsRetainAccessible24ptArrowsAndPersistOnPress() throws {
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let ui = DeckViewState()

        // Mac Top Light surface (default when no MADE90) exposes >= 24x24 pt arrows and persists reorder.
        let host = OffscreenViewHost(
            rootView: LightingView(store: store, ui: ui),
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

        // Switch to MADE90 surface and verify its arrows also meet >= 24x24 pt and persist reorder independently.
        ui.openLighting(surface: .made90)
        host.pumpLayout()

        let moveUpMade90Waiting = try XCTUnwrap(
            host.findControl(exactLabel: "上移「等待输入或审批」优先级", role: .button)
        )
        XCTAssertGreaterThanOrEqual(moveUpMade90Waiting.bounds.width, DeckHitTarget.minimumSize)
        XCTAssertGreaterThanOrEqual(moveUpMade90Waiting.bounds.height, DeckHitTarget.minimumSize)
        XCTAssertTrue(moveUpMade90Waiting.accessibilityPerformPress())
        host.pumpLayout()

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
                onOpenLighting: { _ in },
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
        XCTAssertNotEqual(
            before,
            after,
            "Applying a Mac Top Light preset without MADE90 must immediately update the popover lighting tile"
        )
    }
}
