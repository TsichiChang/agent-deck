import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import Combine

struct ScreenEnvironment: Equatable, Sendable {
    var displays: [ConnectedDisplayInfo]
    var screensHaveSeparateSpaces = true
    var menuBarVisible = true
    var reduceTransparency = false
    var reduceMotion = false
    private(set) var fullScreenFrames: [NSRect] = []
    var primary: ConnectedDisplayInfo? { displays.first(where: \.isPrimary) }

    static func sample(_ read: () -> Self) -> Self {
        let first = read()
        // CGMainDisplayID and the online list can straddle a display change.
        return first.primary == nil && !first.displays.isEmpty ? read() : first
    }

    mutating func updateFullScreenFrames(from windows: [NSDictionary]) {
        fullScreenFrames = []
        guard let primary, !primary.frame.isEmpty else { return }
        // Ignore the desktop, overlays (including our panels), and invisible windows.
        let bounds = windows.compactMap { info -> CGRect? in
            guard info[kCGWindowIsOnscreen] as? Bool == true,
                  info[kCGWindowLayer] as? Int == 0,
                  let alpha = info[kCGWindowAlpha] as? Double, alpha > 0,
                  let rect = info[kCGWindowBounds] as? NSDictionary else { return nil }
            return CGRect(dictionaryRepresentation: rect)
        }
        // Quartz measures from the primary screen's top left. Both APIs use points.
        // Allow pixel rounding, but exclude maximized windows and windows spanning displays.
        fullScreenFrames = displays.map(\.frame).filter { frame in
            guard !frame.isEmpty else { return false }
            let screen = CGRect(x: frame.minX - primary.frame.minX, y: primary.frame.maxY - frame.maxY,
                                width: frame.width, height: frame.height)
            return bounds.contains { window in
                abs(window.minX - screen.minX) <= 0.5 && abs(window.maxX - screen.maxX) <= 0.5 &&
                abs(window.minY - screen.minY) <= 0.5 && abs(window.maxY - screen.maxY) <= 0.5
            }
        }
    }

    @MainActor
    static func current() -> Self {
        ScreenEnvironment(
            displays: ScreenDisplayIdentity.connectedDisplays(),
            screensHaveSeparateSpaces: NSScreen.screensHaveSeparateSpaces,
            menuBarVisible: NSMenu.menuBarVisible(),
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
    }
}

/// Keep a target even when its strip is hidden. Visibility must never change the saved selection.
struct ScreenLightLayout {
    struct Target {
        let id: CGDirectDisplayID
        let frame: NSRect?
        let hiddenInFullScreen: Bool
    }

    let selection: ScreenLightDisplayTarget
    let height: Int
    let isUsingPrimaryFallback: Bool
    private(set) var targets: [Target] = []
    private(set) var frames: [NSRect] = []

    init(environment: ScreenEnvironment, selection: ScreenLightDisplayTarget, height: Int = ScreenLightHeight.standard) {
        let saved = selection.normalized().observing(environment.displays)
        self.selection = saved
        self.height = height
        let screens = environment.displays
        var selected = screens.filter { screen in
            switch saved.mode {
            case .primary: screen.isPrimary
            case .all: true
            case .specific: saved.isChecked(screen)
            }
        }
        // Only disconnection changes the target. A hidden or idle display is still connected.
        isUsingPrimaryFallback = saved.mode == .specific && selected.isEmpty && environment.primary != nil
        if isUsingPrimaryFallback, let primary = environment.primary { selected.append(primary) }
        // Checkboxes follow devices, while all members of a mirror set share one desktop.
        var desktops = Set<CGDirectDisplayID>()
        for screen in selected {
            guard desktops.insert(screen.desktopID).inserted else { continue }
            let fullScreen = environment.fullScreenFrames.contains(screen.frame)
            let frame = environment.reduceTransparency || fullScreen ? nil
                : MenuBarLightController.frame(screen: screen.frame, height: height)
            targets.append(Target(id: screen.desktopID, frame: frame, hiddenInFullScreen: fullScreen))
            if let frame, !frames.contains(frame) { frames.append(frame) }
        }
    }
}

@MainActor
package final class ScreenInventoryMonitor: ObservableObject {
    private(set) var environment: ScreenEnvironment
    private(set) var hideInFullScreen = false
    @Published private(set) var layout: ScreenLightLayout
    struct Playback: Equatable {
        enum Source { case idle, session, trial }
        let source: Source
        var visibleFrames: [NSRect] = []
    }
    @Published private var playback = Playback(source: .idle)
    var environmentChanged: (() -> Void)?
    private let readEnvironment: @MainActor () -> ScreenEnvironment
    private let readWindows: @MainActor () -> [NSDictionary]?
    private var cancellables: Set<AnyCancellable> = []
    private weak var store: DeckStore?

    var displays: [ConnectedDisplayInfo] { environment.displays }

    init(
        readEnvironment: @escaping @MainActor () -> ScreenEnvironment = ScreenEnvironment.current,
        readWindows: @escaping @MainActor () -> [NSDictionary]? = {
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [NSDictionary]
        }
    ) {
        self.readWindows = readWindows
        self.readEnvironment = readEnvironment
        let environment = ScreenEnvironment.sample(readEnvironment)
        self.environment = environment
        layout = ScreenLightLayout(environment: environment, selection: .primary)
        observe(NSApplication.didChangeScreenParametersNotification, in: .default)
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidWakeNotification, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification] {
            observe(name, in: NSWorkspace.shared.notificationCenter)
        }
        // Space changes can precede the end of a transition. Recheck once after
        // the burst, using the active app only as a signal to sample all screens.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
            .map { _ in () }
            .merge(with: NSApplication.shared.publisher(for: \.currentSystemPresentationOptions, options: [.new]).map { _ in () })
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, hideInFullScreen else { return }
                refresh()
            }
            .store(in: &cancellables)
    }

    private func observe(_ name: Notification.Name, in center: NotificationCenter) {
        center.publisher(for: name)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    private func currentEnvironment() -> ScreenEnvironment {
        var next = ScreenEnvironment.sample(readEnvironment)
        if hideInFullScreen, !next.reduceTransparency, !next.displays.isEmpty {
            next.updateFullScreenFrames(from: readWindows() ?? [])
        }
        return next
    }

    func trackSelection(in store: DeckStore) {
        self.store = store
        let target = store.preferences.menuBarLightDisplayTarget
        let updated = target.observing(displays)
        if updated != target { store.edit(.menuBarLightDisplayTarget(updated)) }
    }

    func refresh() {
        let next = currentEnvironment()
        if next != environment {
            environment = next
            layout = ScreenLightLayout(environment: next, selection: layout.selection, height: layout.height)
            if let store, store.preferences.menuBarLightDisplayTarget != layout.selection {
                store.edit(.menuBarLightDisplayTarget(layout.selection))
            }
        }
        environmentChanged?()
    }

    func recordPlayback(_ next: Playback) {
        if playback != next { playback = next }
    }

    func setSelection(_ selection: ScreenLightDisplayTarget, height: Int, hideInFullScreen: Bool, startingTrial: Bool) {
        // A three-second trial can start while a Space change is still settling.
        if self.hideInFullScreen != hideInFullScreen || (startingTrial && hideInFullScreen) {
            self.hideInFullScreen = hideInFullScreen
            environment = currentEnvironment()
        } else if layout.selection == selection && layout.height == height {
            return
        }
        layout = ScreenLightLayout(environment: environment, selection: selection, height: height)
    }

    func status(for display: ConnectedDisplayInfo, isLightEnabled: Bool) -> ScreenLightDisplayRowStatus {
        let target = layout.targets.first { $0.id == display.desktopID }
        let status = ScreenLightDisplayRowStatus.resolve(
            isLightEnabled: isLightEnabled || playback.source == .trial,
            isTargeted: target != nil,
            reduceTransparency: environment.reduceTransparency,
            hiddenInFullScreen: target?.hiddenInFullScreen == true,
            isVisible: target?.frame.map(playback.visibleFrames.contains) ?? false
        )
        if status == .standby, target?.frame == nil || playback.source != .idle { return .unavailable }
        return status
    }
}
