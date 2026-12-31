import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import CoreGraphics
import QuartzCore

/// Keep the menu bar light and badge count aligned with the configured lighting
/// priority order. Neither an attached keyboard nor an open window is required.
struct MenuBarLight: Equatable, Sendable {
    // A higher-priority alert can use exactly the same flash settings.
    let state: AmbientStateKey
    let rule: AmbientStateRule
    let brightness: Double
    let transition: Double

    init?(state key: AmbientStateKey, lighting: AmbientLightingConfig) {
        guard key != .idle else { return nil }
        let normalized = lighting.normalized()
        let rule = normalized.rule(for: key)
        guard rule.enabled, rule.style != .releaseNative else { return nil }
        state = key
        self.rule = rule
        brightness = normalized.brightness
        let urgent = key == .error || key == .waitingInput
        let duration = urgent ? normalized.urgentTransitionSeconds : normalized.transitionSeconds
        transition = normalized.transitionCurve == .none ? 0 : duration
    }

    init?(tone: MenuBarSemanticTone, lighting: AmbientLightingConfig) {
        guard let key = tone.ambientStateKey else { return nil }
        self.init(state: key, lighting: lighting)
    }
}

/// Core Animation uses the same media clock in every window. A display joining
/// during a tint change also needs the original gradient, even after a relayout.
struct MenuBarLightTiming {
    let startedAt: CFTimeInterval
    let fromColors: [CGColor]?
}

@MainActor
final class MenuBarLightController: NSObject {
    struct ScreenGeometry: Equatable, Sendable {
        let id: String
        let frame: NSRect
        let visible: NSRect
    }

    private var light: MenuBarLight?
    private var timing: MenuBarLightTiming?
    private var displayTarget: ScreenLightDisplayTarget { screenInventory.layout.selection }
    private var panels: [MenuBarLightPanel] = []
    let screenInventory: ScreenInventoryMonitor
    private let frameProvider: (@MainActor (ScreenLightDisplayTarget) -> [NSRect])?
    private var reduceMotion = false
    var isVisible: Bool { panels.contains(where: \.isVisible) }
    var visibilityChanged: (() -> Void)?

    init(
        screenInventory: ScreenInventoryMonitor = ScreenInventoryMonitor(),
        frameProvider: (@MainActor (ScreenLightDisplayTarget) -> [NSRect])? = nil
    ) {
        self.screenInventory = screenInventory
        self.frameProvider = frameProvider
        super.init()
        screenInventory.environmentChanged = { [weak self] in self?.environmentChanged() }
    }

    func update(
        _ next: MenuBarLight?,
        displayTarget nextTarget: ScreenLightDisplayTarget = .primary,
        replay: Bool = false,
        at mediaTime: CFTimeInterval = CACurrentMediaTime()
    ) {
        let normalizedTarget = nextTarget.normalized()
        guard replay || next != light || normalizedTarget != displayTarget else { return }
        let lightChanged = next != light
        screenInventory.setSelection(normalizedTarget)
        guard let next else {
            light = nil
            timing = nil
            removePanels()
            return
        }
        // Joining or moving a display never starts a new occurrence.
        if lightChanged || replay {
            timing = MenuBarLightTiming(startedAt: mediaTime, fromColors: panels.first?.currentColors)
        }
        light = next
        refresh(lightChanged: lightChanged, replay: replay)
    }

    private func environmentChanged() {
        let wasVisible = isVisible
        refresh(lightChanged: false)
        if wasVisible != isVisible { visibilityChanged?() }
    }

    /// NSScreen uses global bottom-left coordinates. Only the reserved strip
    /// above the visible frame belongs to the menu bar, including on a notched display.
    nonisolated static func frame(screen: NSRect, visible: NSRect) -> NSRect? {
        let height = screen.maxY - visible.maxY
        guard height >= 16, height <= 64, screen.width > 0 else { return nil }
        return NSRect(x: screen.minX, y: visible.maxY, width: screen.width, height: height)
    }

    nonisolated static func frames(
        screens: [ScreenGeometry],
        separateSpaces: Bool,
        menuBarVisible: Bool,
        target: ScreenLightDisplayTarget = .primary
    ) -> [NSRect] {
        ScreenLightLayout(
            screens: screens, separateSpaces: separateSpaces, menuBarVisible: menuBarVisible, selection: target
        ).frames
    }

    nonisolated static func frames(
        screens: [(frame: NSRect, visible: NSRect)], separateSpaces: Bool, menuBarVisible: Bool
    ) -> [NSRect] {
        let geometries = screens.enumerated().map { index, item in
            ScreenGeometry(id: "screen-\(index)", frame: item.frame, visible: item.visible)
        }
        return frames(
            screens: geometries,
            separateSpaces: separateSpaces,
            menuBarVisible: menuBarVisible,
            target: .all
        )
    }

    private func refresh(lightChanged: Bool, replay: Bool = false) {
        guard let light else { return }
        let frames = frameProvider?(displayTarget) ?? screenInventory.layout.frames
        let motionChanged = reduceMotion != screenInventory.environment.reduceMotion
        reduceMotion = screenInventory.environment.reduceMotion

        // Reuse existing panels whose frame is unchanged to avoid flickering active animations
        // when another screen is toggled or plugged in.
        var remaining = panels
        var nextPanels: [MenuBarLightPanel] = []
        var createdIDs = Set<ObjectIdentifier>()
        for rect in frames {
            if let idx = remaining.firstIndex(where: { $0.frame == rect }) {
                nextPanels.append(remaining.remove(at: idx))
            } else {
                let panel = MenuBarLightPanel(frame: rect)
                nextPanels.append(panel)
                createdIDs.insert(ObjectIdentifier(panel))
            }
        }
        for obsolete in remaining {
            obsolete.orderOut(nil)
        }
        panels = nextPanels

        for panel in panels {
            if replay || lightChanged || motionChanged || createdIDs.contains(ObjectIdentifier(panel)) {
                panel.display(light, reduceMotion: reduceMotion, timing: timing)
            }
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
        screenInventory.recordVisibleFrames(panels.filter(\.isVisible).map(\.frame))
    }

    private func removePanels() {
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
        screenInventory.recordVisibleFrames([])
    }
}

/// The menu bar keeps all mouse and keyboard input at either window level.
/// Core Animation moves the diffuser without a display link or an app-side timer.
@MainActor
final class MenuBarLightPanel: NSPanel {
    private let strip: MenuBarLightBandView

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    init(frame: NSRect, macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) {
        // Before macOS 26 the menu bar background can hide a window behind it.
        // Keep the full height but use a lighter tint over the menu text and icons.
        let overlaysMenuBar = macOSMajorVersion < 26
        strip = MenuBarLightBandView(frame: NSRect(origin: .zero, size: frame.size), overlaysMenuBar: overlaysMenuBar)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = overlaysMenuBar ? .statusBar : .init(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        canHide = false
        setAccessibilityElement(false)
        contentView = strip
        setFrame(frame, display: false)
    }

    fileprivate var currentColors: [CGColor]? { strip.currentColors }

    func display(_ light: MenuBarLight, reduceMotion: Bool, timing: MenuBarLightTiming? = nil) {
        strip.display(light, reduceMotion: reduceMotion, timing: timing)
    }
}

/// The settings preview and desktop panel use the same animation, brightness and motion rules.
@MainActor
final class MenuBarLightBandView: NSView {
    let band = CAGradientLayer()
    private let gradientAlphas: [CGFloat]
    private var currentLight: MenuBarLight?
    private var timing: MenuBarLightTiming?
    private var currentTrialID: UUID?
    private var reduceMotion = false

    init(frame: NSRect, overlaysMenuBar: Bool) {
        gradientAlphas = overlaysMenuBar ? [0.60, 0.35, 0.20, 0.05] : [0.94, 0.72, 0.46, 0.08]
        super.init(frame: frame)
        wantsLayer = true
        band.frame = bounds
        band.startPoint = CGPoint(x: 0.5, y: 1)
        band.endPoint = CGPoint(x: 0.5, y: 0)
        band.locations = [0, 0.14, 0.55, 1]
        layer?.addSublayer(band)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        guard band.frame != bounds else { return }
        if let currentLight { render(currentLight) }
    }

    fileprivate var currentColors: [CGColor]? {
        (band.presentation()?.colors ?? band.colors) as? [CGColor]
    }

    func display(_ light: MenuBarLight, reduceMotion: Bool, trialID: UUID? = nil, timing: MenuBarLightTiming? = nil) {
        let newTrial = trialID != nil && trialID != currentTrialID
        currentTrialID = trialID
        guard timing != nil || newTrial || currentLight != light ||
                self.reduceMotion != reduceMotion || band.frame != bounds else { return }
        self.timing = timing ?? MenuBarLightTiming(startedAt: CACurrentMediaTime(), fromColors: currentColors)
        currentLight = light
        self.reduceMotion = reduceMotion
        render(light)
    }

    private func render(_ light: MenuBarLight) {
        guard let timing, let (r, g, b) = DeckColorHex.rgbBytes(light.rule.color) else { return }
        let color = NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        let rule = light.rule
        let peak = Float(light.brightness * rule.maxBrightness)
        let floor = max(0.19, Float(rule.minBrightness / rule.maxBrightness))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        band.frame = bounds
        band.removeAllAnimations()
        band.mask = nil
        band.colors = gradientAlphas.map { color.withAlphaComponent($0).cgColor }
        band.opacity = peak
        guard !reduceMotion else { return }

        if let oldColors = timing.fromColors, light.transition > 0 {
            let fade = CABasicAnimation(keyPath: "colors")
            fade.beginTime = band.convertTime(timing.startedAt, from: nil)
            fade.fromValue = oldColors
            fade.toValue = band.colors
            fade.duration = light.transition
            band.add(fade, forKey: "tint")
        }
        switch rule.style {
        case .pingPong, .flowRight:
            let returns = rule.style == .pingPong
            let mask = CALayer()
            mask.frame = band.bounds
            mask.backgroundColor = NSColor.white.withAlphaComponent(CGFloat(floor)).cgColor
            let beam = CAGradientLayer()
            let width = band.bounds.width
            beam.frame = CGRect(x: 0, y: 0, width: width * 0.96, height: band.bounds.height)
            beam.startPoint = CGPoint(x: 0, y: 0.5)
            beam.endPoint = CGPoint(x: 1, y: 0.5)
            beam.colors = [0, 0.12, 0.61, 1, 0.61, 0.12, 0].map { NSColor.white.withAlphaComponent($0).cgColor }
            mask.addSublayer(beam)
            band.mask = mask
            let sweep = CABasicAnimation(keyPath: "position.x")
            sweep.beginTime = beam.convertTime(timing.startedAt, from: nil)
            sweep.fromValue = width * (returns ? 0.06 : -0.48)
            sweep.toValue = width * (returns ? 0.94 : 1.48)
            sweep.duration = max(3, rule.periodSeconds) / (returns ? 2 : 1)
            sweep.timingFunction = CAMediaTimingFunction(name: returns ? .easeInEaseOut : .linear)
            sweep.autoreverses = returns
            sweep.repeatCount = .infinity
            beam.add(sweep, forKey: "sweep")
        case .breath, .flash:
            // A screen-wide flash uses a gentle, bounded pulse, then holds its color.
            let flash = rule.style == .flash
            let minPulseRatio: Float = (!flash && OpticalLightBarBreathFloor.isWarmAmber(hex: rule.color)) ? 0.50 : 0.36
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.beginTime = band.convertTime(timing.startedAt, from: nil)
            pulse.fromValue = peak
            pulse.toValue = peak * max(floor, minPulseRatio)
            pulse.duration = max(1.5, flash ? rule.flashCycleSeconds : rule.periodSeconds) / 2
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.autoreverses = true
            pulse.repeatCount = flash ? Float(rule.flashCount) : .infinity
            band.add(pulse, forKey: "pulse")
        case .steady, .releaseNative:
            break
        }
    }
}
