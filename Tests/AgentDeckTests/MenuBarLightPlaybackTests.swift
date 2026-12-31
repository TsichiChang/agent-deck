@testable import AgentDeckDomain
@testable import AgentDeckUI
import AppKit
import QuartzCore
import XCTest

@MainActor
final class MenuBarLightPlaybackTests: XCTestCase {
    private let a = NSRect(x: -16000, y: -16000, width: 1728, height: 33)
    private let b = NSRect(x: -17920, y: -16000, width: 1920, height: 24)
    private let c = NSRect(x: -14272, y: -16000, width: 2560, height: 24)
    private var frames: [NSRect] = []
    // Start ahead of the real clock so animations cannot expire before we sample them.
    private lazy var now = CACurrentMediaTime() + 60
    private lazy var controller = MenuBarLightController(frameProvider: { [unowned self] target in
        frames.enumerated().compactMap { index, frame in
            target.includes(displayID: "screen-\(index)") ? frame : nil
        }
    })

    override func setUp() async throws {
        _ = NSApplication.shared
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "System motion is disabled")
    }

    override func tearDown() async throws {
        controller.update(nil)
    }

    private func connect(_ frames: NSRect...) {
        self.frames = frames
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    // Freeze only these windows' Core Animation clocks to sample the actual presentation
    // layers at the requested instant, without sleeping or waiting for a display refresh.
    private func checkBands(_ expected: NSRect..., check: (CAGradientLayer) throws -> Void) async throws {
        var panels: [NSWindow] { NSApp.windows.filter { $0 is MenuBarLightPanel && $0.isVisible } }
        await TestSupport.waitUntil {
            let visible = panels.map(\.frame)
            return visible.count == expected.count && expected.allSatisfy(visible.contains)
        }
        XCTAssertEqual(panels.count, expected.count)
        let roots = try expected.map { frame in
            try XCTUnwrap(panels.first { $0.frame == frame }?.contentView?.layer)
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

    func testJoiningAndLeavingDuringBreathingKeepsEveryScreenInPhase() async throws {
        var config = AmbientLightingConfig.menuBarSoft
        config.brightness = 1
        config.rules["working"]?.periodSeconds = 4
        connect(a, b)
        let light = try XCTUnwrap(MenuBarLight(state: .working, lighting: config))
        controller.update(light, at: now)
        now += 2
        connect(a, b, c)
        try await checkBands(a, b, c) { band in
            XCTAssertEqual(band.opacity, 0.36, accuracy: 0.001)
        }
        now += 1
        let pair = ScreenLightDisplayTarget(mode: .specific, displayIDs: ["screen-0", "screen-2"])
        controller.update(light, displayTarget: pair, at: now)
        try await checkBands(a, c) { XCTAssertEqual($0.opacity, 0.68, accuracy: 0.001) }
        controller.update(light, displayTarget: .all, at: now)
        try await checkBands(a, b, c) { XCTAssertEqual($0.opacity, 0.68, accuracy: 0.001) }
        now += 3
        connect(a, c)
        try await checkBands(a, c) { XCTAssertEqual($0.opacity, 0.36, accuracy: 0.001) }
    }

    func testSweepUsesRelativePositionAfterResizingMovingAndRestoringScreens() async throws {
        var config = AmbientLightingConfig.standard
        config.rules["working"]?.style = .flowRight
        config.rules["working"]?.periodSeconds = 4
        connect(a, b)
        controller.update(try XCTUnwrap(MenuBarLight(state: .working, lighting: config)), at: now)
        now += 1.5
        let moved = NSRect(x: -16000, y: -14560, width: 2560, height: 24)
        connect(a, moved)
        try await checkBands(a, moved) { band in
            let beam = try XCTUnwrap(band.mask?.sublayers?.first)
            XCTAssertEqual(beam.position.x / band.bounds.width, 0.255, accuracy: 0.001)
        }
        connect()
        try await checkBands() { _ in XCTFail("All displays are hidden") }
        now += 1
        connect(a, b)
        try await checkBands(a, b) { band in
            let beam = try XCTUnwrap(band.mask?.sublayers?.first)
            XCTAssertEqual(beam.position.x / band.bounds.width, 0.745, accuracy: 0.001)
        }
    }

    func testFlashFinishesOnceAcrossReconnectsUntilANewQuestionOrHigherPriorityAlert() async throws {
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
            controller.update(status.lightBar, replay: status.shouldReplayWaitingFlash(after: previous), at: now)
            previous = status
        }

        connect(a)
        show("first")
        // Two gentle 1.5 s pulses. Join at the second minimum and sample one cycle later.
        now += 2.25
        connect(a, c)
        try await checkBands(a, c) { XCTAssertEqual($0.opacity, 0.36, accuracy: 0.001) }
        now += 1.5
        try await checkBands(a, c) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }
        connect(a)
        try await checkBands(a) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }
        connect(a, c)
        now += 0.75
        try await checkBands(a, c) { XCTAssertEqual($0.opacity, 1, accuracy: 0.001) }

        show("second")
        now += 0.75
        try await checkBands(a, c) { XCTAssertEqual($0.opacity, 0.36, accuracy: 0.001) }
        now += 3
        show("second", errors: 1)
        now += 0.75
        try await checkBands(a, c) { XCTAssertEqual($0.opacity, 0.36, accuracy: 0.001) }
    }

    func testNewScreenJoinsTheTransitionToTheHighestEnabledState() async throws {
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
            controller.update(status.lightBar, at: now)
        }
        func tint(_ band: CAGradientLayer) throws -> NSColor {
            let color = try XCTUnwrap((band.colors as? [CGColor])?.first)
            return try XCTUnwrap(NSColor(cgColor: color)?.usingColorSpace(.sRGB))
        }
        connect(a, b)
        show()
        try await checkBands(a, b) { XCTAssertEqual(try tint($0).redComponent, 1, accuracy: 0.001) }
        now += 1
        config.brightness = 0.65
        config.rules["error"]?.enabled = true
        show()
        now += 0.25
        connect(a, b, c)
        try await checkBands(a, b, c) { band in
            let color = try tint(band)
            XCTAssertEqual(color.redComponent, color.blueComponent, accuracy: 0.01)
            XCTAssertGreaterThan(color.blueComponent, 0.25)
            XCTAssertEqual(band.opacity, 0.65, accuracy: 0.001)
        }
        now += 0.5
        try await checkBands(a, b, c) { XCTAssertEqual(try tint($0).blueComponent, 1, accuracy: 0.001) }
    }
}
