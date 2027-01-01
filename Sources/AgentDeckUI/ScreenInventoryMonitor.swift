import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import Combine

struct ScreenEnvironment: Equatable, Sendable {
    typealias FullScreenWindows = [CGDirectDisplayID: Set<ScreenFullScreenWindow.ID>]

    var displays: [ConnectedDisplayInfo]
    var reduceTransparency = false
    var reduceMotion = false
    var fullScreenWindows: FullScreenWindows = [:]
    var primary: ConnectedDisplayInfo? { displays.first(where: \.isPrimary) }

    static func sample(_ read: () -> Self) -> Self {
        let first = read()
        // CGMainDisplayID and the online list can straddle a display change.
        return first.primary == nil && !first.displays.isEmpty ? read() : first
    }

    @MainActor
    static func current() -> Self {
        ScreenEnvironment(
            displays: ScreenDisplayIdentity.connectedDisplays(),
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
        var selected = environment.displays.filter { screen in
            saved.includes(isPrimary: screen.isPrimary) { saved.matches($0, display: screen) }
        }
        // Only disconnection changes the target. A hidden or idle display is still connected.
        isUsingPrimaryFallback = saved.mode == .specific && selected.isEmpty && environment.primary != nil
        if isUsingPrimaryFallback, let primary = environment.primary { selected.append(primary) }
        // Checkboxes follow devices, while all members of a mirror set share one desktop.
        var desktops = Set<CGDirectDisplayID>()
        for screen in selected {
            guard desktops.insert(screen.desktopID).inserted else { continue }
            let fullScreen = environment.fullScreenWindows[screen.desktopID] != nil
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
    private let readPresentation: @MainActor () -> (pid_t?, Bool)
    private let readWindows: @MainActor () -> [NSDictionary]?
    private var conflicts = ScreenIdentityConflicts()
    private var fullScreenHistory = ScreenFullScreenHistory()
    private var sampleRetry: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private weak var store: DeckStore?

    var displays: [ConnectedDisplayInfo] { environment.displays }

    init(
        readEnvironment: @escaping @MainActor () -> ScreenEnvironment = ScreenEnvironment.current,
        readPresentation: @escaping @MainActor () -> (pid_t?, Bool) = {
            (NSWorkspace.shared.frontmostApplication?.processIdentifier,
             NSApplication.shared.currentSystemPresentationOptions.contains(.fullScreen))
        },
        readWindows: @escaping @MainActor () -> [NSDictionary]? = {
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [NSDictionary]
        }
    ) {
        self.readPresentation = readPresentation
        self.readWindows = readWindows
        self.readEnvironment = readEnvironment
        var environment = ScreenEnvironment.sample(readEnvironment)
        conflicts.observe(&environment.displays)
        fullScreenHistory.observe(in: &environment, hide: false, presentation: readPresentation(), readWindows: readWindows)
        self.environment = environment
        layout = ScreenLightLayout(environment: environment, selection: .primary)
        observe(NSApplication.didChangeScreenParametersNotification, in: .default)
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidWakeNotification, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification] {
            observe(name, in: NSWorkspace.shared.notificationCenter)
        }
        // Space changes can precede the end of a transition. Recheck once after
        // the burst, when the frontmost app and window bounds have settled.
        let workspace = NSWorkspace.shared.notificationCenter
        let presentationChanges = workspace.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .map { _ in () }
            .merge(with: NSApplication.shared.publisher(for: \.currentSystemPresentationOptions, options: [.new]).map { _ in () })
        presentationChanges.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, readPresentation().1 else { return }
                refresh()
            }
            .store(in: &cancellables)
        presentationChanges
            .merge(with: workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification).map { _ in () })
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, hideInFullScreen || fullScreenHistory.needsObservation(readPresentation()) else { return }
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

    private func currentEnvironment(allowRetry: Bool = true) -> ScreenEnvironment {
        sampleRetry?.cancel()
        sampleRetry = nil
        var next = ScreenEnvironment.sample(readEnvironment)
        conflicts.observe(&next.displays)
        let complete = fullScreenHistory.observe(
            in: &next, hide: hideInFullScreen, presentation: readPresentation(), readWindows: readWindows
        )
        // A display change can temporarily make Quartz metadata unavailable.
        // Retry once, even when no further Space or application notification arrives.
        if !complete, allowRetry {
            sampleRetry = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                self?.refresh(allowRetry: false)
            }
        }
        return next
    }

    func trackSelection(in store: DeckStore) {
        self.store = store
        let target = store.preferences.menuBarLightDisplayTarget
        for record in target.identities.values { conflicts.remember(record) }
        conflicts.observe(&environment.displays)
        let updated = target.observing(displays)
        if updated != target { store.edit(.menuBarLightDisplayTarget(updated)) }
    }

    func selectionWithObservedIdentities(_ target: ScreenLightDisplayTarget) -> ScreenLightDisplayTarget {
        var current = target
        for id in target.displayIDs {
            if let observed = layout.selection.identities[id] {
                current.identities[id] = observed
            }
        }
        return current
    }

    private func saveObservedIdentities() {
        guard let store else { return }
        // Only supplement the current keys. A late screen event must never restore
        // a different mode, an old name, or a device the user has already removed.
        let target = store.preferences.menuBarLightDisplayTarget
        let updated = selectionWithObservedIdentities(target)
        if target != updated { store.edit(.menuBarLightDisplayTarget(updated)) }
    }

    func refresh() {
        refresh(allowRetry: true)
    }

    private func refresh(allowRetry: Bool) {
        let next = currentEnvironment(allowRetry: allowRetry)
        if next != environment {
            environment = next
            layout = ScreenLightLayout(environment: next, selection: layout.selection, height: layout.height)
            saveObservedIdentities()
        }
        environmentChanged?()
    }

    func recordPlayback(_ next: Playback) {
        if playback != next { playback = next }
    }

    func apply(_ settings: ScreenLightSettings, trialActive: Bool, trialChanged: Bool) -> Bool {
        // Only active output is hidden. Foreground evidence survives a switch to Settings.
        let hideInFullScreen = settings.hideInFullScreen && (settings.enabled || trialActive)
        let selection = settings.target
        let height = settings.height
        // A three-second trial can start while a Space change is still settling.
        if self.hideInFullScreen != hideInFullScreen || (trialChanged && trialActive && hideInFullScreen) {
            self.hideInFullScreen = hideInFullScreen
            environment = currentEnvironment()
        } else if layout.selection == selection && layout.height == height {
            return false
        }
        layout = ScreenLightLayout(environment: environment, selection: selectionWithObservedIdentities(selection),
                                   height: height)
        if layout.selection != selection {
            // A trial may be the first observation of a collision. Finish delivering
            // the current DeckStore snapshot before publishing the additional evidence.
            Task { @MainActor [weak self] in self?.saveObservedIdentities() }
        }
        return true
    }

    func status(for display: ConnectedDisplayInfo, isLightEnabled: Bool) -> ScreenLightDisplayRowStatus {
        let target = layout.targets.first { $0.id == display.desktopID }
        return ScreenLightDisplayRowStatus.resolve(
            isLightEnabled: isLightEnabled || playback.source == .trial,
            isTargeted: target != nil,
            reduceTransparency: environment.reduceTransparency,
            hiddenInFullScreen: target?.hiddenInFullScreen == true,
            isVisible: target?.frame.map(playback.visibleFrames.contains) ?? false,
            hasDrawableFrame: target?.frame != nil,
            isPlaying: playback.source != .idle
        )
    }
}
