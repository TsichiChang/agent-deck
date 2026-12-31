import AgentDeckDomain
import AppKit
import Combine

struct ScreenEnvironment: Equatable, Sendable {
    var displays: [ConnectedDisplayInfo]
    var screensHaveSeparateSpaces = true
    var menuBarVisible = true
    var reduceTransparency = false
    var reduceMotion = false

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
    }

    let selection: ScreenLightDisplayTarget
    let height: Int
    let isUsingPrimaryFallback: Bool
    private(set) var targets: [Target] = []
    private(set) var frames: [NSRect] = []

    init(environment: ScreenEnvironment, selection: ScreenLightDisplayTarget, height: Int = ScreenLightHeight.standard) {
        let saved = selection.normalized()
        self.selection = saved
        self.height = height
        let screens = environment.displays
        let primaryIndex = screens.firstIndex(where: \.isPrimary) ?? 0
        var selected = screens.indices.filter { index in
            switch saved.mode {
            case .primary: index == primaryIndex
            case .all: true
            case .specific: saved.displayIDs.contains(where: screens[index].matches)
            }
        }
        // Only disconnection changes the target. A hidden or idle display is still connected.
        isUsingPrimaryFallback = saved.mode == .specific && selected.isEmpty && screens.indices.contains(primaryIndex)
        if isUsingPrimaryFallback { selected.append(primaryIndex) }
        // Checkboxes follow devices, while all members of a mirror set share one desktop.
        var desktops = Set<CGDirectDisplayID>()
        for index in selected {
            let screen = screens[index]
            guard desktops.insert(screen.desktopID).inserted else { continue }
            let frame = environment.reduceTransparency ? nil : MenuBarLightController.frame(screen: screen.frame, height: height)
            targets.append(Target(id: screen.desktopID, frame: frame))
            if let frame, !frames.contains(frame) { frames.append(frame) }
        }
    }
}

@MainActor
package final class ScreenInventoryMonitor: ObservableObject {
    private(set) var environment: ScreenEnvironment
    @Published private(set) var layout: ScreenLightLayout
    // nil means no effect. An empty array means a session light or screen trial is currently hidden.
    @Published private var visibleFrames: [NSRect]?
    var environmentChanged: (() -> Void)?
    private let readEnvironment: @MainActor () -> ScreenEnvironment
    private var cancellables: Set<AnyCancellable> = []

    var displays: [ConnectedDisplayInfo] { environment.displays }

    init(readEnvironment: @escaping @MainActor () -> ScreenEnvironment = ScreenEnvironment.current) {
        self.readEnvironment = readEnvironment
        let environment = readEnvironment()
        self.environment = environment
        layout = ScreenLightLayout(environment: environment, selection: .primary)
        observe(NSApplication.didChangeScreenParametersNotification, in: .default)
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidWakeNotification, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification] {
            observe(name, in: NSWorkspace.shared.notificationCenter)
        }
    }

    private func observe(_ name: Notification.Name, in center: NotificationCenter) {
        center.publisher(for: name)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    func refresh() {
        let next = readEnvironment()
        if next != environment {
            environment = next
            layout = ScreenLightLayout(environment: next, selection: layout.selection, height: layout.height)
        }
        environmentChanged?()
    }

    func recordVisibleFrames(_ frames: [NSRect]?) {
        if visibleFrames != frames { visibleFrames = frames }
    }

    func setSelection(_ selection: ScreenLightDisplayTarget, height: Int) {
        guard layout.selection != selection || layout.height != height else { return }
        layout = ScreenLightLayout(environment: environment, selection: selection, height: height)
    }

    func status(for display: ConnectedDisplayInfo, isLightEnabled: Bool) -> ScreenLightDisplayRowStatus {
        let target = layout.targets.first { $0.id == display.desktopID }
        return .resolve(
            isLightEnabled: isLightEnabled || visibleFrames != nil,
            isTargeted: target != nil,
            reduceTransparency: environment.reduceTransparency,
            isVisible: target?.frame.map { visibleFrames?.contains($0) == true } ?? false
        )
    }
}
