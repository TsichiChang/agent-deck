import AppKit
import SwiftUI
import XCTest

// MARK: - Offscreen SwiftUI Host Window

/// Borderless offscreen window that still permits key-view / first-responder testing
/// in deterministic headless XCTest runs.
private final class OffscreenHostWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// Hosts a SwiftUI view inside an offscreen `NSWindow` backed by `NSHostingController`
/// so real SwiftUI state invalidation, appearance switching, AppKit accessibility controls,
/// hit-target geometry, focus handling, and rendered pixels can be verified deterministically.
@MainActor
final class OffscreenViewHost<Content: View> {
    let window: NSWindow
    let controller: NSHostingController<Content>

    init(
        rootView: Content,
        size: NSSize = NSSize(width: 960, height: 680),
        appearance: NSAppearance.Name? = nil
    ) {
        let app = NSApplication.shared
        if app.activationPolicy() == .regular {
            app.setActivationPolicy(.prohibited)
        }
        let hosting = NSHostingController(rootView: rootView)
        let win = OffscreenHostWindow(
            contentRect: NSRect(x: -16_000, y: -16_000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        if let appearance, let resolved = NSAppearance(named: appearance) {
            win.appearance = resolved
            hosting.view.appearance = resolved
        }
        win.contentViewController = hosting
        win.setContentSize(size)
        win.orderBack(nil)
        self.window = win
        self.controller = hosting
        pumpLayout()
    }

    var firstResponder: NSResponder? {
        window.firstResponder
    }

    @discardableResult
    func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        window.makeFirstResponder(responder)
    }

    func setAppearance(_ name: NSAppearance.Name?) {
        let resolved = name.flatMap { NSAppearance(named: $0) }
        window.appearance = resolved
        controller.view.appearance = resolved
        pumpLayout()
    }

    func pumpLayout(duration: TimeInterval = 0.04) {
        let size = window.contentLayoutRect.size
        if controller.view.frame.size != size {
            controller.view.frame = NSRect(origin: .zero, size: size)
        }
        controller.view.needsLayout = true
        controller.view.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: duration))
        controller.view.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
    }

    func renderSnapshotData() -> Data {
        pumpLayout(duration: 0.05)
        let bounds = controller.view.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = controller.view.bitmapImageRepForCachingDisplay(in: bounds) else {
            return Data()
        }
        controller.view.cacheDisplay(in: bounds, to: rep)
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }

    func allViews() -> [NSView] {
        var result: [NSView] = []
        func walk(_ view: NSView) {
            result.append(view)
            for subview in view.subviews {
                walk(subview)
            }
        }
        walk(controller.view)
        return result
    }

    func accessibleControls() -> [NSControl] {
        allViews().compactMap { view in
            guard let control = view as? NSControl, control.isAccessibilityElement() else {
                return nil
            }
            return control
        }
    }

    func findControls(
        role: NSAccessibility.Role? = nil,
        subrole: NSAccessibility.Subrole? = nil,
        labelContains: String? = nil
    ) -> [NSControl] {
        accessibleControls().filter { control in
            if let role, control.accessibilityRole() != role {
                return false
            }
            if let subrole, control.accessibilitySubrole() != subrole {
                return false
            }
            if let labelContains {
                let label = control.accessibilityLabel() ?? ""
                let title = control.accessibilityTitle() ?? ""
                if !label.contains(labelContains) && !title.contains(labelContains) {
                    return false
                }
            }
            return true
        }
    }

    func findControl(
        exactLabel: String,
        role: NSAccessibility.Role? = nil,
        subrole: NSAccessibility.Subrole? = nil
    ) -> NSControl? {
        findControls(role: role, subrole: subrole).first { control in
            control.accessibilityLabel() == exactLabel || control.accessibilityTitle() == exactLabel
        }
    }

    func allAccessibilityElements() -> [any NSAccessibilityProtocol] {
        var result: [any NSAccessibilityProtocol] = []
        var visited: Set<ObjectIdentifier> = []
        func visit(_ object: AnyObject) {
            let id = ObjectIdentifier(object)
            guard visited.insert(id).inserted else { return }
            if let element = object as? any NSAccessibilityProtocol {
                result.append(element)
                if let children = element.accessibilityChildren() {
                    for child in children {
                        visit(child as AnyObject)
                    }
                }
            }
            if let view = object as? NSView {
                for subview in view.subviews {
                    visit(subview)
                }
            }
        }
        visit(controller.view)
        return result
    }

    func findAccessibilityElements(
        role: NSAccessibility.Role? = nil,
        subrole: NSAccessibility.Subrole? = nil,
        labelContains: String? = nil
    ) -> [any NSAccessibilityProtocol] {
        allAccessibilityElements().filter { element in
            guard element.isAccessibilityElement() else { return false }
            if let role, element.accessibilityRole() != role {
                return false
            }
            if let subrole, element.accessibilitySubrole() != subrole {
                return false
            }
            if let labelContains {
                let label = element.accessibilityLabel() ?? ""
                let title = element.accessibilityTitle() ?? ""
                if !label.contains(labelContains) && !title.contains(labelContains) {
                    return false
                }
            }
            return true
        }
    }

    func findAccessibilityElement(
        exactLabel: String,
        role: NSAccessibility.Role? = nil,
        subrole: NSAccessibility.Subrole? = nil
    ) -> (any NSAccessibilityProtocol)? {
        findAccessibilityElements(role: role, subrole: subrole).first { element in
            element.accessibilityLabel() == exactLabel || element.accessibilityTitle() == exactLabel
        }
    }

    func frameInHost(_ view: NSView) -> NSRect {
        view.convert(view.bounds, to: controller.view)
    }

    func sendClick(to control: NSControl, clickCount: Int = 1) {
        let centerInControl = NSPoint(x: control.bounds.midX, y: control.bounds.midY)
        let locationInWindow = control.convert(centerInControl, to: nil)
        guard let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: locationInWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: clickCount,
            pressure: 1
        ),
        let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: locationInWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: clickCount,
            pressure: 0
        ) else {
            return
        }
        control.mouseDown(with: down)
        control.mouseUp(with: up)
        pumpLayout()
    }

    func teardown() {
        window.orderOut(nil)
        window.close()
    }
}

// MARK: - Independent W3C WCAG 2.1 Contrast Calculator

/// Independent W3C WCAG 2.1 relative luminance and contrast ratio calculator for dynamic `NSColor` tokens.
/// Resolves dynamic colors under an explicit `NSAppearance` and alpha-composites translucent foregrounds
/// over their target surfaces.
enum WCAGContrast {
    struct RGBA: Sendable, Equatable {
        let r: Double
        let g: Double
        let b: Double
        let a: Double
    }

    static func resolve(_ color: NSColor, appearance name: NSAppearance.Name) -> RGBA {
        let resolved: NSColor
        if let appearance = NSAppearance(named: name) {
            var captured: NSColor = color
            appearance.performAsCurrentDrawingAppearance {
                captured = color.usingColorSpace(.sRGB) ?? color.usingColorSpace(.deviceRGB) ?? color
            }
            resolved = captured
        } else {
            resolved = color.usingColorSpace(.sRGB) ?? color.usingColorSpace(.deviceRGB) ?? color
        }
        return RGBA(
            r: Double(resolved.redComponent),
            g: Double(resolved.greenComponent),
            b: Double(resolved.blueComponent),
            a: Double(resolved.alphaComponent)
        )
    }

    static func composite(_ foreground: RGBA, over background: RGBA) -> RGBA {
        let alpha = max(0.0, min(1.0, foreground.a))
        let inv = 1.0 - alpha
        return RGBA(
            r: foreground.r * alpha + background.r * inv,
            g: foreground.g * alpha + background.g * inv,
            b: foreground.b * alpha + background.b * inv,
            a: 1.0
        )
    }

    /// W3C WCAG 2.1 relative luminance definition (https://www.w3.org/TR/WCAG21/#dfn-relative-luminance).
    static func relativeLuminance(_ color: RGBA) -> Double {
        func linearize(_ channel: Double) -> Double {
            let clamped = max(0.0, min(1.0, channel))
            return clamped <= 0.04045
                ? clamped / 12.92
                : pow((clamped + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(color.r)
            + 0.7152 * linearize(color.g)
            + 0.0722 * linearize(color.b)
    }

    static func ratio(foreground: RGBA, background: RGBA) -> Double {
        let blended = foreground.a < 0.999 ? composite(foreground, over: background) : foreground
        let l1 = relativeLuminance(blended)
        let l2 = relativeLuminance(background)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    static func ratio(
        _ foreground: NSColor,
        on background: NSColor
    ) -> Double {
        let fg = resolveStatic(foreground)
        let bg = resolveStatic(background)
        return ratio(foreground: fg, background: bg)
    }

    static func ratio(
        _ foreground: NSColor,
        onTranslucentOverlay overlay: NSColor,
        over base: NSColor
    ) -> Double {
        let fg = resolveStatic(foreground)
        let ov = resolveStatic(overlay)
        let baseBG = resolveStatic(base)
        let effectiveBG = composite(ov, over: baseBG)
        return ratio(foreground: fg, background: effectiveBG)
    }

    static func resolveStatic(_ color: NSColor) -> RGBA {
        let resolved = color.usingColorSpace(.sRGB) ?? color.usingColorSpace(.deviceRGB) ?? color
        return RGBA(
            r: Double(resolved.redComponent),
            g: Double(resolved.greenComponent),
            b: Double(resolved.blueComponent),
            a: Double(resolved.alphaComponent)
        )
    }

    static func ratio(
        _ foreground: NSColor,
        on background: NSColor,
        appearance: NSAppearance.Name
    ) -> Double {
        let fg = resolve(foreground, appearance: appearance)
        let bg = resolve(background, appearance: appearance)
        return ratio(foreground: fg, background: bg)
    }

    static func ratio(
        _ foreground: NSColor,
        onTranslucentOverlay overlay: NSColor,
        over base: NSColor,
        appearance: NSAppearance.Name
    ) -> Double {
        let fg = resolve(foreground, appearance: appearance)
        let ov = resolve(overlay, appearance: appearance)
        let baseBG = resolve(base, appearance: appearance)
        let effectiveBG = composite(ov, over: baseBG)
        return ratio(foreground: fg, background: effectiveBG)
    }
}
