@testable import AgentDeckDomain
@testable import AgentDeckUI
import AppKit
import QuartzCore
import XCTest

@MainActor
final class MenuBarLightPlaybackTests: XCTestCase {
    private let testArea = NSRect(x: -16000, y: -16000, width: 5000, height: 5000)
    private var a: ConnectedDisplayInfo { MacLightDisplayFixture.builtIn }
    private var b: ConnectedDisplayInfo { MacLightDisplayFixture.external }
    private let c = ConnectedDisplayInfo(
        id: "C", displayID: 3, name: "另一块外接屏幕",
        frame: NSRect(x: -12900, y: -15000, width: 1728, height: 1117),
        visibleFrame: NSRect(x: -12900, y: -15000, width: 1728, height: 1093),
        isPrimary: false, isBuiltIn: false, positionLabel: nil
    )
    private lazy var screens = MacLightDisplayFixture.Screens()
    private lazy var controller = MenuBarLightController(
        screenInventory: ScreenInventoryMonitor(
            readEnvironment: { [screens] in screens.environment }, readWindows: { [screens] in screens.windows }
        )
    )
    // Start ahead of the real clock so animations cannot expire before we sample them.
    private lazy var now = CACurrentMediaTime() + 60

    override func setUp() async throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSScreen.screens.contains { testArea.intersects($0.frame) }, "需要一块不会覆盖真实屏幕的测试区域")
    }

    override func tearDown() async throws {
        controller.update(nil)
    }

    private func connect(_ displays: ConnectedDisplayInfo...) {
        screens.environment.displays = displays
        controller.screenInventory.refresh()
    }

    // Freeze only these windows' Core Animation clocks to sample the actual presentation
    // layers at the requested instant, without sleeping or waiting for a display refresh.
    private func checkBands(
        _ expected: ConnectedDisplayInfo..., check: (CAGradientLayer) throws -> Void = { _ in }
    ) throws {
        let panels = NSApp.windows.filter { $0 is MenuBarLightPanel && $0.isVisible && testArea.intersects($0.frame) }
        XCTAssertEqual(panels.count, expected.count)
        let roots = try expected.map { display in
            let screen = display.frame
            let frame = NSRect(x: screen.minX, y: screen.maxY - 24, width: screen.width, height: 24)
            return try XCTUnwrap(panels.first { $0.frame == frame }?.contentView?.layer)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for root in roots {
            root.speed = 0
            root.timeOffset = now
        }
        CATransaction.commit()
        CATransaction.flush()
        defer {
            for root in roots {
                root.speed = 1
                root.timeOffset = 0
            }
        }
        for root in roots {
            try check(XCTUnwrap(root.presentation()?.sublayers?.first as? CAGradientLayer))
        }
    }

    func testJoiningAndLeavingDuringBreathingKeepsEveryScreenInPhase() throws {
        var config = AmbientLightingConfig.menuBarSoft
        config.brightness = 1
        config.rules["working"]?.periodSeconds = 4
        connect(a, b)
        let light = try XCTUnwrap(MenuBarLight(state: .working, lighting: config))
        controller.update(light, displayTarget: .all, at: now)
        now += 2
        connect(a, b, c)
        try checkBands(a, b, c) { band in
            XCTAssertEqual(band.opacity, 0.36, accuracy: 0.001)
        }
        now += 1
        let pair = ScreenLightDisplayTarget(mode: .specific, displayIDs: [a.id, c.id])
        controller.update(light, displayTarget: pair, at: now)
        try checkBands(a, c) { XCTAssertEqual($0.opacity, 0.68, accuracy: 0.001) }
        controller.update(light, displayTarget: .all, at: now)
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
        let light = try XCTUnwrap(MenuBarLight(state: .working, lighting: config))
        controller.update(light, displayTarget: .all, at: now)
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
        controller.update(try XCTUnwrap(MenuBarLight(state: .working, lighting: config)), displayTarget: .all, at: now)
        now += 1.5
        let moved = ConnectedDisplayInfo(
            id: b.id, displayID: b.displayID, name: b.name,
            frame: NSRect(x: -15400, y: -14200, width: 2560, height: 1440),
            visibleFrame: NSRect(x: -15400, y: -14200, width: 2560, height: 1416),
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
                menuBarLightEnabled: true, menuBarLighting: config
            ))
            controller.update(
                status.lightBar, displayTarget: .all, replay: status.shouldReplayWaitingFlash(after: previous), at: now
            )
            previous = status
        }

        connect(a)
        show("first")
        // Two gentle 1.5 s pulses. Join at the second minimum and sample one cycle later.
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
        let light = try XCTUnwrap(MenuBarLight(state: .waitingInput, lighting: config))
        connect(a, b)
        controller.update(light, displayTarget: .all, hideInFullScreen: true, at: now)
        now += 0.75
        screens.windows = [MacLightDisplayFixture.windowB]
        controller.screenInventory.refresh()
        try checkBands(a) { XCTAssertEqual($0.opacity, 0.36, accuracy: 0.001) }

        // The Space notification can arrive while both windows still cover the displays.
        screens.windows = [MacLightDisplayFixture.windowA, MacLightDisplayFixture.windowB]
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await TestSupport.waitUntil { !self.controller.isVisible }
        try checkBands()
        now += 3
        screens.windows = []
        await TestSupport.waitUntil { self.controller.isVisible }
        try checkBands(a, b) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }

        screens.windows = [MacLightDisplayFixture.windowB]
        controller.screenInventory.refresh()
        try checkBands(a)
        controller.update(light, displayTarget: .all, hideInFullScreen: false, at: now)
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
                menuBarLightEnabled: true, menuBarLighting: config
            ))
            controller.update(status.lightBar, displayTarget: .all, at: now)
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
}
