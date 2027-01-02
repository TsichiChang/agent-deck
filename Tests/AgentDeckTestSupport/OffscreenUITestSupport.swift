import AgentDeckUI
import AppKit
import SwiftUI

package enum OnboardingTestLayout {
    package static let sizes = [
        DeckWindowLayout.minimumContentSize,
        DeckWindowLayout.defaultContentSize,
        NSSize(width: 1040, height: 740)
    ]
}

// MARK: - Offscreen SwiftUI Host Window

/// Borderless offscreen window that still permits key-view / first-responder testing
/// in deterministic headless XCTest runs.
private final class OffscreenHostWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

/// Uniform accessibility wrapper over both AppKit `NSView`/`NSControl` (`NSAccessibilityProtocol`)
/// and SwiftUI `AccessibilityNode` (`NSObject` + `NSAccessibilityElementProtocol`), normalizing
/// `NSAttributedString` menu titles and `AXStaticText` values across macOS releases.
@MainActor
package struct OffscreenAccessibilityElement {
    package let object: AnyObject

    package init(object: AnyObject) {
        self.object = object
    }

    package func isAccessibilityElement() -> Bool {
        if let proto = object as? any NSAccessibilityProtocol {
            return proto.isAccessibilityElement()
        }
        return invokeBool(#selector(NSAccessibilityProtocol.isAccessibilityElement))
    }

    package func accessibilityRole() -> NSAccessibility.Role? {
        if let proto = object as? any NSAccessibilityProtocol {
            return proto.accessibilityRole()
        }
        guard let raw = invokeObject(#selector(NSAccessibilityProtocol.accessibilityRole)) as? String else {
            return nil
        }
        return NSAccessibility.Role(rawValue: raw)
    }

    package func accessibilitySubrole() -> NSAccessibility.Subrole? {
        if let proto = object as? any NSAccessibilityProtocol {
            return proto.accessibilitySubrole()
        }
        guard let raw = invokeObject(#selector(NSAccessibilityProtocol.accessibilitySubrole)) as? String else {
            return nil
        }
        return NSAccessibility.Subrole(rawValue: raw)
    }

    package func rawAccessibilityLabel() -> String? {
        if let proto = object as? any NSAccessibilityProtocol {
            return Self.extractNonEmptyString(proto.accessibilityLabel())
        }
        return Self.extractNonEmptyString(invokeObject(#selector(NSAccessibilityProtocol.accessibilityLabel)))
    }

    package func accessibilityHelp() -> String? {
        if let proto = object as? any NSAccessibilityProtocol { return proto.accessibilityHelp() }
        return invokeObject(#selector(NSAccessibilityProtocol.accessibilityHelp)) as? String
    }

    package func accessibilityTitle() -> String? {
        if let proto = object as? any NSAccessibilityProtocol {
            return Self.extractNonEmptyString(proto.accessibilityTitle())
        }
        return Self.extractNonEmptyString(invokeObject(#selector(NSAccessibilityProtocol.accessibilityTitle)))
    }

    package func accessibilityValue() -> Any? {
        if let proto = object as? any NSAccessibilityProtocol {
            return proto.accessibilityValue()
        }
        return invokeObject(#selector(NSAccessibilityProtocol.accessibilityValue))
    }

    /// Returns the element's primary accessible text, resolving SwiftUI's macOS mappings:
    /// `accessibilityLabel` (buttons/controls) -> `accessibilityTitle` (menus, including `NSAttributedString`)
    /// -> string `accessibilityValue` (for `AXStaticText` nodes).
    package func accessibilityLabel() -> String? {
        if let label = rawAccessibilityLabel() {
            return label
        }
        if let title = accessibilityTitle() {
            return title
        }
        if accessibilityRole() == .staticText {
            return Self.extractNonEmptyString(accessibilityValue())
        }
        return nil
    }

    package func searchableTextCandidates() -> [String] {
        var candidates: [String] = []
        if let label = rawAccessibilityLabel() {
            candidates.append(label)
        }
        if let title = accessibilityTitle(), !candidates.contains(title) {
            candidates.append(title)
        }
        if accessibilityRole() == .staticText,
           let valueText = Self.extractNonEmptyString(accessibilityValue()),
           !candidates.contains(valueText) {
            candidates.append(valueText)
        }
        return candidates
    }

    package func accessibilityIdentifier() -> String? {
        if let proto = object as? any NSAccessibilityProtocol,
           let id = Self.extractNonEmptyString(proto.accessibilityIdentifier()) {
            return id
        }
        if let elem = object as? any NSAccessibilityElementProtocol,
           let id = Self.extractNonEmptyString(elem.accessibilityIdentifier?()) {
            return id
        }
        return Self.extractNonEmptyString(invokeObject(#selector(NSAccessibilityProtocol.accessibilityIdentifier)))
    }

    package func accessibilityChildren() -> [AnyObject] {
        if let proto = object as? any NSAccessibilityProtocol,
           let children = proto.accessibilityChildren() {
            return children.map { $0 as AnyObject }
        }
        if let children = invokeObject(#selector(NSAccessibilityProtocol.accessibilityChildren)) as? [AnyObject] {
            return children
        }
        return []
    }

    package func accessibilityFrame() -> NSRect {
        if let proto = object as? any NSAccessibilityProtocol {
            return proto.accessibilityFrame()
        }
        if let elem = object as? any NSAccessibilityElementProtocol {
            return elem.accessibilityFrame()
        }
        return .zero
    }

    @discardableResult
    package func accessibilityPerformPress() -> Bool {
        let pressed: Bool
        if let proto = object as? any NSAccessibilityProtocol {
            pressed = proto.accessibilityPerformPress()
        } else {
            pressed = invokeBool(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
        }
        if pressed {
            return true
        }
        if accessibilityRole() == .menuButton {
            if let proto = object as? any NSAccessibilityProtocol {
                if proto.accessibilityPerformShowMenu() { return true }
            } else if invokeBool(#selector(NSAccessibilityProtocol.accessibilityPerformShowMenu)) {
                return true
            }
            if performLegacyAction(.showMenu) {
                return true
            }
        }
        return false
    }

    package func accessibilityPerformIncrement() -> Bool {
        let beforeValue = accessibilityValue()
        let incremented: Bool
        if let proto = object as? any NSAccessibilityProtocol {
            incremented = proto.accessibilityPerformIncrement()
        } else {
            incremented = invokeBool(#selector(NSAccessibilityProtocol.accessibilityPerformIncrement))
        }
        if incremented {
            return true
        }
        guard accessibilityRole() == .slider else {
            return false
        }
        // On macOS 26, SwiftUI's slider AccessibilityNode may apply the increment asynchronously
        // while still returning false; let one run-loop turn flush the updated binding value
        // before deciding whether a fallback increment is actually needed.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        if !Self.accessibilityValuesEqual(beforeValue, accessibilityValue()) {
            return true
        }
        if let slider = object as? NSSlider,
           let cell = slider.cell {
            let cellIncremented = cell.accessibilityPerformIncrement()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            if cellIncremented || !Self.accessibilityValuesEqual(beforeValue, accessibilityValue()) {
                return true
            }
        }
        if performLegacyAction(.increment) {
            return true
        }
        for child in accessibilityChildren() {
            if OffscreenAccessibilityElement(object: child).accessibilityPerformIncrement() {
                return true
            }
        }
        return false
    }

    private static func accessibilityValuesEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (l as NSNumber, r as NSNumber):
            return abs(l.doubleValue - r.doubleValue) < 1e-9
        case let (l as String, r as String):
            return l == r
        case let (l as NSObject, r as NSObject):
            return l.isEqual(r)
        default:
            return false
        }
    }

    private func performLegacyAction(_ action: NSAccessibility.Action) -> Bool {
        guard let nsObject = object as? NSObject else { return false }
        let namesSelector = NSSelectorFromString("accessibilityActionNames")
        let performSelector = NSSelectorFromString("accessibilityPerformAction:")
        guard nsObject.responds(to: namesSelector),
              nsObject.responds(to: performSelector),
              let names = nsObject.perform(namesSelector)?.takeUnretainedValue() as? [String],
              names.contains(action.rawValue) else {
            return false
        }
        _ = nsObject.perform(performSelector, with: action.rawValue)
        return true
    }

    private func invokeObject(_ selector: Selector) -> AnyObject? {
        guard let nsObject = object as? NSObject, nsObject.responds(to: selector) else {
            return nil
        }
        return nsObject.perform(selector)?.takeUnretainedValue()
    }

    private func invokeBool(_ selector: Selector) -> Bool {
        guard let nsObject = object as? NSObject, nsObject.responds(to: selector) else {
            return false
        }
        typealias BoolMethod = @convention(c) (AnyObject, Selector) -> ObjCBool
        let imp = nsObject.method(for: selector)
        let fn = unsafeBitCast(imp, to: BoolMethod.self)
        return fn(nsObject, selector).boolValue
    }

    private static func extractNonEmptyString(_ raw: Any?) -> String? {
        if let str = raw as? String, !str.isEmpty {
            return str
        }
        if let attr = raw as? NSAttributedString, !attr.string.isEmpty {
            return attr.string
        }
        return nil
    }
}

/// Hosts a SwiftUI view inside an offscreen `NSWindow` backed by `NSHostingController`
/// so real SwiftUI state invalidation, appearance switching, AppKit accessibility controls,
/// hit-target geometry, focus handling, and rendered pixels can be verified deterministically.
@MainActor
package final class OffscreenViewHost<Content: View> {
    package let window: NSWindow
    package let controller: NSHostingController<Content>

    package init(
        rootView: Content,
        size: NSSize = NSSize(width: 960, height: 680),
        appearance: NSAppearance.Name? = nil
    ) {
        let app = NSApplication.shared
        if app.activationPolicy() == .regular {
            app.setActivationPolicy(.prohibited)
        }
        // Activate macOS SwiftUI's lazy accessibility graph in headless XCTest runs so
        // `NSHostingView.accessibilityChildren()` exposes live `AccessibilityNode` hierarchies.
        let enhancedSelector = NSSelectorFromString("setAccessibilityEnhancedUserInterface:")
        if app.responds(to: enhancedSelector) {
            app.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        }
        let hosting = NSHostingController(rootView: rootView)
        let win = OffscreenHostWindow(
            contentRect: NSRect(x: -16_000, y: -16_000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isReleasedWhenClosed = false
        win.animationBehavior = .none // Avoid queuing AppKit window animations for every offscreen layout.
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

    package var firstResponder: NSResponder? {
        window.firstResponder
    }

    @discardableResult
    package func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        window.makeFirstResponder(responder)
    }

    package func setAppearance(_ name: NSAppearance.Name?) {
        let resolved = name.flatMap { NSAppearance(named: $0) }
        window.appearance = resolved
        controller.view.appearance = resolved
        pumpLayout()
    }

    package func pumpLayout(duration: TimeInterval = 0.04) {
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

    package func renderSnapshotData() -> Data {
        pumpLayout(duration: 0.05)
        let bounds = controller.view.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = controller.view.bitmapImageRepForCachingDisplay(in: bounds) else {
            return Data()
        }
        controller.view.cacheDisplay(in: bounds, to: rep)
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }

    /// Renders ONLY this offscreen host's `controller.view` into an explicit fixed-scale sRGB PNG
    /// (`width * backingScale` × `height * backingScale` pixels), independent of physical display
    /// scale or desktop contents, with AppKit/CoreAnimation transactions disabled.
    package func renderDeterministicPNG(backingScale: CGFloat = 2.0) -> Data {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        NSAnimationContext.current.allowsImplicitAnimation = false
        defer {
            NSAnimationContext.endGrouping()
            CATransaction.commit()
        }

        pumpLayout(duration: 0.05)
        let bounds = controller.view.bounds
        guard bounds.width > 0, bounds.height > 0 else {
            return Data()
        }
        let pixelWidth = max(1, Int((bounds.width * backingScale).rounded()))
        let pixelHeight = max(1, Int((bounds.height * backingScale).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: pixelWidth * 4,
            bitsPerPixel: 32
        ) else {
            return Data()
        }
        rep.size = bounds.size

        let drawBlock = {
            self.controller.view.cacheDisplay(in: bounds, to: rep)
        }
        if let appearance = window.appearance ?? controller.view.appearance {
            appearance.performAsCurrentDrawingAppearance(drawBlock)
        } else {
            drawBlock()
        }

        // Normalize into sRGB CGImage so PNG output never embeds host-monitor ICC profiles.
        guard let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cgSource = rep.cgImage,
              let ctx = CGContext(
                  data: nil,
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bytesPerRow: pixelWidth * 4,
                  space: srgbSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return rep.representation(using: .png, properties: [:]) ?? Data()
        }
        ctx.draw(cgSource, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        guard let normalizedCG = ctx.makeImage() else {
            return rep.representation(using: .png, properties: [:]) ?? Data()
        }
        let normalizedRep = NSBitmapImageRep(cgImage: normalizedCG)
        normalizedRep.size = bounds.size
        return normalizedRep.representation(using: .png, properties: [:]) ?? Data()
    }

    package func allViews() -> [NSView] {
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

    package func accessibleControls() -> [NSControl] {
        allViews().compactMap { view in
            guard let control = view as? NSControl, control.isAccessibilityElement() else {
                return nil
            }
            return control
        }
    }

    package func findControls(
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

    package func findControl(
        exactLabel: String,
        role: NSAccessibility.Role? = nil,
        subrole: NSAccessibility.Subrole? = nil
    ) -> NSControl? {
        findControls(role: role, subrole: subrole).first { control in
            control.accessibilityLabel() == exactLabel || control.accessibilityTitle() == exactLabel
        }
    }

    package func allAccessibilityElements() -> [OffscreenAccessibilityElement] {
        var result: [OffscreenAccessibilityElement] = []
        var visited: Set<ObjectIdentifier> = []
        func visit(_ object: AnyObject) {
            let id = ObjectIdentifier(object)
            guard visited.insert(id).inserted else { return }
            let wrapped = OffscreenAccessibilityElement(object: object)
            result.append(wrapped)
            for child in wrapped.accessibilityChildren() {
                visit(child)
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

    package func findAccessibilityElements(
        role: NSAccessibility.Role? = nil,
        subrole: NSAccessibility.Subrole? = nil,
        labelContains: String? = nil
    ) -> [OffscreenAccessibilityElement] {
        allAccessibilityElements().filter { element in
            guard element.isAccessibilityElement() else { return false }
            if let role, element.accessibilityRole() != role {
                return false
            }
            if let subrole, element.accessibilitySubrole() != subrole {
                return false
            }
            if let labelContains {
                let candidates = element.searchableTextCandidates()
                if !candidates.contains(where: { $0.contains(labelContains) }) {
                    return false
                }
            }
            return true
        }
    }

    package func findAccessibilityElement(
        exactLabel: String,
        role: NSAccessibility.Role? = nil,
        subrole: NSAccessibility.Subrole? = nil
    ) -> OffscreenAccessibilityElement? {
        findAccessibilityElements(role: role, subrole: subrole).first { element in
            element.searchableTextCandidates().contains(exactLabel)
        }
    }

    package func findAccessibilityElement(
        identifier: String,
        role: NSAccessibility.Role? = nil
    ) -> OffscreenAccessibilityElement? {
        allAccessibilityElements().first { element in
            if let role, element.accessibilityRole() != role {
                return false
            }
            return element.accessibilityIdentifier() == identifier
        }
    }

    package func frameInHost(_ view: NSView) -> NSRect {
        view.convert(view.bounds, to: controller.view)
    }

    package func sendClick(to control: NSControl, clickCount: Int = 1) {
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

    package func teardown() {
        window.orderOut(nil)
        window.close()
    }
}

// MARK: - Independent W3C WCAG 2.1 Contrast Calculator

/// Independent W3C WCAG 2.1 relative luminance and contrast ratio calculator for dynamic `NSColor` tokens.
/// Resolves dynamic colors under an explicit `NSAppearance` and alpha-composites translucent foregrounds
/// over their target surfaces.
package enum WCAGContrast {
    package struct RGBA: Sendable, Equatable {
        package let r: Double
        package let g: Double
        package let b: Double
        package let a: Double

        package init(r: Double, g: Double, b: Double, a: Double) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }
    }

    package static func resolve(_ color: NSColor, appearance name: NSAppearance.Name) -> RGBA {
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

    package static func composite(_ foreground: RGBA, over background: RGBA) -> RGBA {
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
    package static func relativeLuminance(_ color: RGBA) -> Double {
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

    package static func ratio(foreground: RGBA, background: RGBA) -> Double {
        let blended = foreground.a < 0.999 ? composite(foreground, over: background) : foreground
        let l1 = relativeLuminance(blended)
        let l2 = relativeLuminance(background)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    package static func ratio(
        _ foreground: NSColor,
        on background: NSColor
    ) -> Double {
        let fg = resolveStatic(foreground)
        let bg = resolveStatic(background)
        return ratio(foreground: fg, background: bg)
    }

    package static func ratio(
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

    package static func resolveStatic(_ color: NSColor) -> RGBA {
        let resolved = color.usingColorSpace(.sRGB) ?? color.usingColorSpace(.deviceRGB) ?? color
        return RGBA(
            r: Double(resolved.redComponent),
            g: Double(resolved.greenComponent),
            b: Double(resolved.blueComponent),
            a: Double(resolved.alphaComponent)
        )
    }

    package static func ratio(
        _ foreground: NSColor,
        on background: NSColor,
        appearance: NSAppearance.Name
    ) -> Double {
        let fg = resolve(foreground, appearance: appearance)
        let bg = resolve(background, appearance: appearance)
        return ratio(foreground: fg, background: bg)
    }

    package static func ratio(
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
