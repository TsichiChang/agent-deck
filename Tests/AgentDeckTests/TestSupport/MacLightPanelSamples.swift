@testable import AgentDeckUI
import AppKit
import QuartzCore
import XCTest

@MainActor
enum MacLightPanelSamples {
    static let area = NSRect(x: -16000, y: -16000, width: 5000, height: 5000)

    static var visibleFrames: [NSRect] {
        NSApp.windows.filter { $0 is MenuBarLightPanel && $0.isVisible && area.intersects($0.frame) }
            .map(\.frame).sorted { $0.minX < $1.minX }
    }

    private static func strip(at frame: NSRect) throws -> MenuBarLightBandView {
        let panel = NSApp.windows.first { $0 is MenuBarLightPanel && $0.isVisible && $0.frame == frame }
        return try XCTUnwrap(panel?.contentView as? MenuBarLightBandView)
    }

    static func model(at frame: NSRect) throws -> CAGradientLayer {
        try strip(at: frame).band
    }

    /// Freeze all requested windows in one transaction so each sample sees the
    /// same instant. Reading the model alone misses pulses and tint transitions.
    static func withPresentation<Result>(
        frames: [NSRect], at time: CFTimeInterval, sample: ([CAGradientLayer]) throws -> Result
    ) throws -> Result {
        let strips = try frames.map { try strip(at: $0) }
        let clocks = try strips.map { strip in
            let root = try XCTUnwrap(strip.layer)
            return (root: root, speed: root.speed, offset: root.timeOffset)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for clock in clocks {
            clock.root.speed = 0
            clock.root.timeOffset = time
        }
        CATransaction.commit()
        CATransaction.flush()
        defer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for clock in clocks {
                clock.root.speed = clock.speed
                clock.root.timeOffset = clock.offset
            }
            CATransaction.commit()
        }
        return try sample(strips.map { try XCTUnwrap($0.band.presentation()) })
    }
}
