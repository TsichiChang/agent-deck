@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
@testable import AgentDeckUI
import AppKit
import QuartzCore
import XCTest

@MainActor
final class MacLightPlaybackAndFullScreenIntegrationTests: XCTestCase {
    private var a: ConnectedDisplayInfo { MacLightDisplayFixture.builtIn }
    private var b: ConnectedDisplayInfo { MacLightDisplayFixture.external }
    private let c = ConnectedDisplayInfo(
        identity: .init(uuid: "C"), displayID: 3, name: "另一块外接屏幕",
        frame: NSRect(x: -12900, y: -15000, width: 1728, height: 1117),
        isPrimary: false, isBuiltIn: false, positionLabel: nil
    )
    private lazy var screens = MacLightDisplayFixture.Screens()
    private lazy var controller = MenuBarLightController(
        screenInventory: screens.makeInventory()
    )
    // Start ahead of the real clock so animations cannot expire before we sample them.
    private lazy var now = CACurrentMediaTime() + 60

    override func setUp() async throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSScreen.screens.contains { MacLightPanelSamples.area.intersects($0.frame) }, "需要一块不会覆盖真实屏幕的测试区域")
    }

    override func tearDown() async throws {
        controller.stop()
    }

    private func connect(_ displays: ConnectedDisplayInfo...) {
        screens.environment.displays = displays
        controller.screenInventory.refresh()
    }

    private func showWork(_ config: AmbientLightingConfig, on target: ScreenLightDisplayTarget = .all) {
        let snapshot = DeckSurfaceSnapshot(
            sessions: [], attentionQueue: [], workingCount: 1, menuBarLightEnabled: true,
            menuBarLightDisplayTarget: target, menuBarLighting: config
        )
        controller.update(MenuBarStatusSignature(snapshot: snapshot), at: now)
    }

    private func checkBands(
        _ expected: ConnectedDisplayInfo..., check: (CAGradientLayer) throws -> Void = { _ in }
    ) throws {
        let frames = expected.map { display in
            let screen = display.frame
            return NSRect(x: screen.minX, y: screen.maxY - 24, width: screen.width, height: 24)
        }
        XCTAssertEqual(MacLightPanelSamples.visibleFrames.count, frames.count)
        try MacLightPanelSamples.withPresentation(frames: frames, at: now) { try $0.forEach(check) }
    }

    // MARK: - Multi-Screen Playback Phase & Animation Continuity

    func testJoiningAndLeavingDuringBreathingKeepsEveryScreenInPhase() throws {
        var config = AmbientLightingConfig.menuBarSoft
        config.brightness = 1
        config.rules["working"]?.periodSeconds = 4
        connect(a, b)
        showWork(config)
        now += 2
        connect(a, b, c)
        try checkBands(a, b, c) { band in
            XCTAssertEqual(band.opacity, 0.36, accuracy: 0.001)
        }
        now += 1
        let pair = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["A", "C"])
        showWork(config, on: pair)
        try checkBands(a, c) { XCTAssertEqual($0.opacity, 0.68, accuracy: 0.001) }
        showWork(config)
        try checkBands(a, b, c) { XCTAssertEqual($0.opacity, 0.68, accuracy: 0.001) }
        now += 3
        connect(a, c)
        try checkBands(a, c) { XCTAssertEqual($0.opacity, 0.36, accuracy: 0.001) }
    }

    func testReduceMotionKeepsAllScreensStaticAndResumesAtTheCurrentPhase() throws {
        var config = AmbientLightingConfig.menuBarSoft
        config.brightness = 1
        config.rules["working"]?.periodSeconds = 4
        connect(a, b)
        showWork(config)
        now += 1
        screens.environment.reduceMotion = true
        controller.screenInventory.refresh()
        connect(a, b, c)
        now += 1
        try checkBands(a, b, c) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }
        now += 1
        try checkBands(a, b, c) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }
        screens.environment.reduceMotion = false
        controller.screenInventory.refresh()
        try checkBands(a, b, c) { XCTAssertEqual($0.opacity, 0.68, accuracy: 0.001) }
    }

    func testSweepUsesRelativePositionAfterResizingMovingAndRestoringScreens() throws {
        var config = AmbientLightingConfig.standard
        config.rules["working"]?.style = .flowRight
        config.rules["working"]?.periodSeconds = 4
        connect(a, b)
        showWork(config)
        now += 1.5
        let moved = ConnectedDisplayInfo(
            identity: b.identity, displayID: b.displayID, name: b.name,
            frame: NSRect(x: -15400, y: -14200, width: 2560, height: 1440),
            isPrimary: false, isBuiltIn: false, positionLabel: nil
        )
        connect(a, moved)
        try checkBands(a, moved) { band in
            let beam = try XCTUnwrap(band.mask?.sublayers?.first)
            XCTAssertEqual(beam.position.x / band.bounds.width, 0.255, accuracy: 0.001)
        }
        connect()
        try checkBands()
        now += 1
        connect(a, b)
        try checkBands(a, b) { band in
            let beam = try XCTUnwrap(band.mask?.sublayers?.first)
            XCTAssertEqual(beam.position.x / band.bounds.width, 0.745, accuracy: 0.001)
        }
    }

    func testFlashFinishesOnceAcrossReconnectsUntilANewQuestionOrHigherPriorityAlert() throws {
        var config = AmbientLightingConfig.standard
        var flash = config.rule(for: .waitingInput)
        flash.style = .flash
        flash.flashCount = 2
        config.setRule(flash, for: .waitingInput)
        config.setRule(flash, for: .error)
        var previous: MenuBarStatusSignature?
        func show(_ question: String, errors: Int = 0) {
            let session = DeckSession(sessionId: question, state: .waitingInput)
            let status = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
                sessions: [session], attentionQueue: [session], waitingInputCount: 1, unseenErrorCount: errors,
                menuBarLightEnabled: true, menuBarLightDisplayTarget: .all, menuBarLighting: config
            ))
            controller.update(status, replay: status.shouldReplayWaitingFlash(after: previous), at: now)
            previous = status
        }

        connect(a)
        show("first")
        now += 2.25
        connect(a, c)
        try checkBands(a, c) { XCTAssertEqual($0.opacity, 0.36, accuracy: 0.001) }
        now += 1.5
        try checkBands(a, c) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }
        connect(a)
        try checkBands(a) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }
        connect(a, c)
        now += 0.75
        try checkBands(a, c) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }

        show("second")
        now += 0.75
        try checkBands(a, c) { XCTAssertEqual($0.opacity, 0.36, accuracy: 0.001) }
        now += 3
        show("second", errors: 1)
        now += 0.75
        try checkBands(a, c) { XCTAssertEqual($0.opacity, 0.36, accuracy: 0.001) }
    }

    func testFullScreenAndBrightnessChangesDoNotRestartFlashesEvenWithOnlyCounts() throws {
        var config = AmbientLightingConfig.standard
        config.rules["waiting_input"]?.style = .flash
        config.rules["waiting_input"]?.flashCount = 1
        func show(_ errors: Int, question: String? = nil) {
            let sessions = question.map { [DeckSession(sessionId: $0, state: .waitingInput)] } ?? []
            let signature = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
                sessions: sessions, attentionQueue: sessions, waitingInputCount: 1, unseenErrorCount: errors,
                menuBarLightEnabled: true, menuBarLightHideInFullScreen: true, menuBarLighting: config
            ))
            controller.update(signature, at: now)
        }
        for question in [nil, "first"] {
            show(0, question: question)
            now += 2
            screens.windows = [MacLightDisplayFixture.windowA]
            controller.screenInventory.refresh()
            try checkBands()
            show(1, question: question)
            now += 1
            show(0, question: question)
            screens.windows = []
            controller.screenInventory.refresh()
            now += 0.75
            try checkBands(a) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }
            config.brightness = 0.65
            now += 1
            show(0, question: question)
            now += 0.75
            try checkBands(a) { XCTAssertEqual($0.opacity, 0.65, accuracy: 0.001) }
            config.brightness = 1
        }
        show(1, question: "first")
        now += 2
        show(1, question: "replacement")
        now += 0.25
        show(0, question: "replacement")
        now += 0.5
        try checkBands(a) { XCTAssertEqual($0.opacity, 0.36, accuracy: 0.001) }
    }

    func testMacLightFullScreenTransitionSettlesWithoutReplayingAFinishedFlash() async throws {
        var config = AmbientLightingConfig.standard
        var flash = config.rule(for: .waitingInput)
        flash.style = .flash
        flash.flashCount = 2
        config.setRule(flash, for: .waitingInput)
        func show(hideInFullScreen: Bool) {
            let snapshot = DeckSurfaceSnapshot(
                sessions: [], attentionQueue: [], waitingInputCount: 1, menuBarLightEnabled: true,
                menuBarLightHideInFullScreen: hideInFullScreen, menuBarLightDisplayTarget: .all, menuBarLighting: config
            )
            controller.update(MenuBarStatusSignature(snapshot: snapshot), at: now)
        }
        connect(a, b)
        show(hideInFullScreen: true)
        now += 0.75
        screens.windows = [MacLightDisplayFixture.windowB]
        controller.screenInventory.refresh()
        try checkBands(a) { XCTAssertEqual($0.opacity, 0.36, accuracy: 0.001) }

        screens.windows = [MacLightDisplayFixture.windowA, MacLightDisplayFixture.windowB]
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await LightingTestWaiter.waitUntil { !self.controller.isVisible }
        try checkBands()
        now += 3
        screens.windows = []
        await LightingTestWaiter.waitUntil { self.controller.isVisible }
        try checkBands(a, b) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }

        screens.windows = [MacLightDisplayFixture.windowB]
        controller.screenInventory.refresh()
        try checkBands(a)
        show(hideInFullScreen: false)
        now += 0.75
        try checkBands(a, b) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }
    }

    func testNewScreenJoinsTheTransitionToTheHighestEnabledState() throws {
        var config = AmbientLightingConfig.minimal
        config.urgentTransitionSeconds = 0.5
        config.rules["working"]?.color = "FF0000"
        config.rules["error"]?.color = "0000FF"
        config.rules["error"]?.style = .steady
        config.rules["error"]?.enabled = false
        func show() {
            let status = MenuBarStatusSignature(snapshot: DeckSurfaceSnapshot(
                sessions: [], attentionQueue: [], unseenErrorCount: 1, workingCount: 1,
                menuBarLightEnabled: true, menuBarLightDisplayTarget: .all, menuBarLighting: config
            ))
            controller.update(status, at: now)
        }
        func tint(_ band: CAGradientLayer) throws -> NSColor {
            let color = try XCTUnwrap((band.colors as? [CGColor])?.first)
            return try XCTUnwrap(NSColor(cgColor: color)?.usingColorSpace(.sRGB))
        }
        connect(a, b)
        show()
        try checkBands(a, b) { XCTAssertEqual(try tint($0).redComponent, 1, accuracy: 0.001) }
        now += 1
        config.brightness = 0.65
        config.rules["error"]?.enabled = true
        show()
        now += 0.25
        connect(a, b, c)
        try checkBands(a, b, c) { band in
            let color = try tint(band)
            XCTAssertEqual(color.redComponent, color.blueComponent, accuracy: 0.01)
            XCTAssertGreaterThan(color.blueComponent, 0.25)
            XCTAssertEqual(band.opacity, 0.65, accuracy: 0.001)
        }
        now += 0.5
        try checkBands(a, b, c) { XCTAssertEqual(try tint($0).blueComponent, 1, accuracy: 0.001) }
    }

    // MARK: - Full-Screen Detection, Primary Recovery & Monotonic Trial Deadline

    func testMacLightDetectsAnotherAppsFullScreenSpaceWithoutPresentationFlag() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = .all
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        let screens = fixture.screens
        screens.fullScreen = false
        screens.environment.displays.append(MacLightDisplayFixture.external)
        screens.environment.displays[0].safeAreaTop = 28
        fixture.startWork()
        let a = MacLightDisplayFixture.builtInBar
        let b = MacLightDisplayFixture.externalBar
        let inset = MacLightDisplayFixture.window(CGRect(x: 0, y: 28, width: 900, height: 672), owner: 43)
        let external = MacLightDisplayFixture.windowB
        let aSpace = MacLightDisplayFixture.backdropA
        let bSpace = MacLightDisplayFixture.backdropB
        fixture.checkWindows([external, inset], [a, b])
        fixture.checkWindows([external, inset, bSpace], [a])
        screens.frontmostPID = 43
        fixture.checkWindows([inset, external, bSpace], [a])
        fixture.checkWindows(nil, [a])
        fixture.checkWindows([inset, external, aSpace, bSpace], [])
        fixture.checkWindows([inset, external, aSpace], [b])
        fixture.checkWindows([inset, external], [a, b])
        fixture.checkWindows([external, aSpace], [a, b])
        let unrelated = MacLightDisplayFixture.window(
            CGRect(x: 900, y: -100, width: 1200, height: 800),
            layer: MacLightDisplayFixture.backdropLayer, owner: 44
        )
        fixture.checkWindows([external, unrelated], [a, b])

        screens.frontmostPID = 42
        screens.fullScreen = true
        fixture.checkWindows([external, bSpace], [a])
        screens.frontmostPID = 43
        screens.fullScreen = false
        fixture.checkWindows([inset, external, bSpace], [a])
        fixture.checkWindows([inset, external], [a, b])
    }

    func testMacLightTrialStaysOnSelectedScreenWhenAnotherAppExitsFullScreen() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = false
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["B"])
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        let clock = LightingReminderClock()
        let store = fixture.settings.store
        store.reminderClock = clock
        let screens = fixture.screens
        screens.environment.displays.append(MacLightDisplayFixture.external)
        screens.fullScreen = false
        screens.windows = [MacLightDisplayFixture.windowB, MacLightDisplayFixture.backdropB]
        store.previewMenuBarLight(.working)
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertEqual(fixture.inventory.status(for: MacLightDisplayFixture.external, isLightEnabled: false),
                       .fullScreenHidden)
        clock.advance(by: 1)
        screens.windows = [MacLightDisplayFixture.windowB]
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
        clock.advance(by: 2)
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        XCTAssertFalse(store.preferences.menuBarLightEnabled)
        XCTAssertEqual(store.preferences.menuBarLightDisplayTarget.displayIDs, ["B"])
    }

    func testMacLightRemembersPresentationStartedWhileTransparencyWasReduced() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = .all
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        fixture.startWork()
        let screens = fixture.screens
        screens.environment.displays.append(MacLightDisplayFixture.external)
        screens.environment.reduceTransparency = true
        screens.windows = [MacLightDisplayFixture.windowB]
        fixture.inventory.refresh()
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        screens.frontmostPID = 43
        screens.fullScreen = false
        fixture.inventory.refresh()
        screens.environment.reduceTransparency = false
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
    }

    func testMacLightRevalidatesBackgroundPresentationAfterIncompleteSample() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = .all
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        fixture.startWork()
        let screens = fixture.screens
        let a = MacLightDisplayFixture.builtInBar
        let both = [a, MacLightDisplayFixture.externalBar]
        screens.environment.displays.append(MacLightDisplayFixture.external)
        screens.windows = [MacLightDisplayFixture.windowB]
        fixture.inventory.refresh()
        screens.frontmostPID = 43
        screens.fullScreen = false
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])

        screens.windows = nil
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])
        screens.windows = [MacLightDisplayFixture.windowB]
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])
        screens.environment.displays.removeFirst()
        fixture.inventory.refresh()
        screens.environment.displays.insert(MacLightDisplayFixture.builtIn, at: 0)
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])
        let connected = screens.environment.displays
        screens.environment.displays = []
        fixture.inventory.refresh()
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        screens.environment.displays = connected
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [a])
        screens.windows = []
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, both)
        screens.windows = [MacLightDisplayFixture.windowB]
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, both, "确认消失的窗口不能再沿用先前的全屏状态")
    }

    func testMacLightRetriesMissingWindowListWithoutAnotherSpaceChange() async throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        fixture.startWork()
        fixture.screens.windows = [MacLightDisplayFixture.windowA]
        fixture.inventory.refresh()
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        fixture.screens.windows = nil
        fixture.inventory.refresh()
        XCTAssertTrue(fixture.visibleFrames.isEmpty)
        fixture.screens.windows = []
        await LightingTestWaiter.waitUntil { !fixture.visibleFrames.isEmpty }
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
    }

    func testMacLightFullScreenRecognizesCameraInsetAndSplitViewWithoutHidingTiledDesktops() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = .all
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        let screens = fixture.screens
        screens.environment.displays[0].safeAreaTop = 32
        screens.environment.displays.append(MacLightDisplayFixture.external)
        fixture.startWork()
        let a = MacLightDisplayFixture.builtInBar
        let b = MacLightDisplayFixture.externalBar
        let inset = MacLightDisplayFixture.window(CGRect(x: 0, y: 32, width: 900, height: 668))
        let left = MacLightDisplayFixture.window(CGRect(x: 0, y: 32, width: 396, height: 668), number: 4)
        let right = MacLightDisplayFixture.window(CGRect(x: 404, y: 32, width: 496, height: 668), owner: 43, number: 5)
        let outer = MacLightDisplayFixture.window(CGRect(x: 900, y: -100, width: 600, height: 800), number: 6)
        let inner = MacLightDisplayFixture.window(CGRect(x: 1500, y: -100, width: 600, height: 800), owner: 43, number: 7)
        fixture.checkWindows([inset], [b])
        fixture.checkWindows([left, right], [b])
        fixture.checkWindows([right, left], [b])
        fixture.checkWindows([left], [a, b])
        fixture.checkWindows([outer, inner], [a])
        screens.fullScreen = false
        fixture.checkWindows([outer, inner], [a, b])
        fixture.checkWindows([inset], [a, b])
        screens.fullScreen = true
        fixture.checkWindows([MacLightDisplayFixture.window(CGRect(x: 0, y: 24, width: 900, height: 676))], [a, b])
        fixture.checkWindows([MacLightDisplayFixture.window(CGRect(x: 900, y: -68, width: 1200, height: 768))], [a, b])
    }

    func testMacLightFullScreenUsesVisibleApplicationBoundsInPointsAcrossDisplays() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightHideInFullScreen = true
        preferences.menuBarLightDisplayTarget = .all
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        let left = ConnectedDisplayInfo(
            identity: .init(uuid: "B"), displayID: 2, name: "外接屏幕",
            frame: NSRect(x: -15800, y: -14300, width: 800, height: 600),
            isPrimary: false, isBuiltIn: false, positionLabel: nil
        )
        let leftBar = NSRect(x: -15800, y: -13724, width: 800, height: 24)
        let primaryBar = MacLightDisplayFixture.builtInBar
        fixture.screens.environment = ScreenEnvironment(
            displays: [left, MacLightDisplayFixture.builtIn]
        )
        fixture.startWork()
        let full = CGRect(x: -800, y: -600, width: 800, height: 600)
        let leftWindow = MacLightDisplayFixture.window(full)
        let primary = MacLightDisplayFixture.windowA
        fixture.checkWindows([], [leftBar, primaryBar])
        fixture.checkWindows([leftWindow], [primaryBar])
        fixture.checkWindows([primary, leftWindow], [])
        fixture.checkWindows([primary], [leftBar])
        fixture.checkWindows([MacLightDisplayFixture.window(full.insetBy(dx: 0.5, dy: 0.5))], [primaryBar])
        fixture.checkWindows([
            MacLightDisplayFixture.window(full, alpha: 0),
            MacLightDisplayFixture.window(full, layer: -1),
            MacLightDisplayFixture.window(full, layer: 24),
            MacLightDisplayFixture.window(full, onScreen: false),
            MacLightDisplayFixture.window(CGRect(x: 0, y: 24, width: 900, height: 676)),
            MacLightDisplayFixture.window(CGRect(x: -800, y: -600, width: 1700, height: 1300))
        ], [leftBar, primaryBar])
        fixture.checkWindows([primary], [leftBar])
        fixture.checkWindows(nil, [leftBar])
    }

    func testMacLightRecoversMissingPrimaryWithoutFullScreenSamplingOrAnotherNotification() async throws {
        for target in [ScreenLightDisplayTarget.primary, .init(mode: .specific, displayIDs: ["A"])] {
            var preferences = DeckPreferences(projects: [])
            preferences.menuBarLightEnabled = true
            preferences.menuBarLightDisplayTarget = target
            let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
            defer { fixture.shutdown() }
            fixture.screens.fullScreen = false
            fixture.screens.windowReadsAllowed = false
            fixture.startWork()
            let b = MacLightDisplayFixture.external
            fixture.connect([b])
            XCTAssertTrue(fixture.visibleFrames.isEmpty)
            fixture.screens.environment.displays = [MacLightDisplayFixture.settingPrimary(b, true)]
            await LightingTestWaiter.waitUntil { !fixture.visibleFrames.isEmpty }
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.externalBar])
            XCTAssertEqual(fixture.settings.store.preferences.menuBarLightDisplayTarget, target)
        }
    }

    func testMacLightTrialEndsAfterElapsedSecondsDespiteWallClockAdjustments() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let clock = LightingReminderClock()
        let store = fixture.settings.store
        store.reminderClock = clock
        for jump in [3600.0, -3600.0] {
            store.previewMenuBarLight(.working)
            clock.advance(by: 1)
            clock.now.addTimeInterval(jump)
            clock.advance(by: 1.99)
            XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar])
            clock.advance(by: 0.01)
            XCTAssertTrue(fixture.visibleFrames.isEmpty)
        }
    }

    func testStatusBarIconHonorsOrthogonalStyleAndMenuBarControllerTogglesStatusItemVisibility() {
        _ = NSApplication.shared

        let smartCountWithLight = MenuBarStatusSignature(
            running: 3, pending: 0, errors: 0, hasSyncError: false,
            iconEnabled: true, style: .smartCount, lightBarEnabled: true, ambientActive: false
        )
        XCTAssertFalse(StatusBarIconSurface.makeIcon(for: smartCountWithLight, lightVisible: true).isTemplate)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: smartCountWithLight), " 3")

        let iconOnlyWithLight = MenuBarStatusSignature(
            running: 3, pending: 0, errors: 0, hasSyncError: false,
            iconEnabled: true, style: .iconOnly, lightBarEnabled: true, ambientActive: false
        )
        XCTAssertTrue(StatusBarIconSurface.makeIcon(for: iconOnlyWithLight, lightVisible: true).isTemplate)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: iconOnlyWithLight), "")

        let warning = MenuBarStatusSignature(
            running: 0, pending: 0, errors: 0, hasSyncError: true,
            iconEnabled: true, style: .smartCount, lightBarEnabled: true, ambientActive: false
        )
        XCTAssertNil(warning.lightBar)
        XCTAssertFalse(StatusBarIconSurface.makeIcon(for: warning).isTemplate)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: warning), "")

        var prefs = DeckPreferences(projects: [])
        prefs.menuBarIconEnabled = false
        prefs.menuBarLightEnabled = true
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let fakeScreens = MacLightDisplayFixture.Screens()
        let lightController = MenuBarLightController(screenInventory: fakeScreens.makeInventory())
        let menuController = MenuBarController(
            store: store,
            permissions: DeckPermissionsMonitor(
                initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                signingStatus: .adHoc
            ),
            updater: AppUpdater.live(onTerminateForInstall: {}),
            actions: .init(
                openDashboard: {},
                openQuickSwitcher: {},
                inspectSession: { _ in },
                prepareCommand: { _, _ in },
                openSettings: { _, _ in },
                openUpdates: { _ in },
                quit: {}
            ),
            lightBar: lightController
        )
        defer { menuController.shutdown() }

        XCTAssertFalse(menuController.isStatusItemVisible)
        menuController.openPanel()
        XCTAssertFalse(menuController.isPanelVisible)

        XCTAssertTrue(store.edit(.menuBarIconEnabled(true)))
        XCTAssertTrue(menuController.isStatusItemVisible)

        XCTAssertTrue(store.edit(.menuBarIconEnabled(false)))
        XCTAssertFalse(menuController.isStatusItemVisible)
    }
}
