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
        let id: String
        let frame: NSRect?
    }

    let selection: ScreenLightDisplayTarget
    private(set) var targets: [Target] = []
    private(set) var frames: [NSRect] = []

    init(environment: ScreenEnvironment, selection: ScreenLightDisplayTarget) {
        self.init(
            screens: environment.displays.map { .init(id: $0.id, frame: $0.frame, visible: $0.visibleFrame) },
            separateSpaces: environment.screensHaveSeparateSpaces,
            menuBarVisible: environment.menuBarVisible,
            reduceTransparency: environment.reduceTransparency,
            selection: selection
        )
    }

    init(
        screens: [MenuBarLightController.ScreenGeometry],
        separateSpaces: Bool,
        menuBarVisible: Bool,
        reduceTransparency: Bool = false,
        selection: ScreenLightDisplayTarget
    ) {
        self.selection = selection.normalized()
        // With independent Spaces the app-wide visibility flag cannot describe each screen.
        let independent = separateSpaces && screens.count > 1
        for (index, screen) in screens.enumerated() where self.selection.includes(displayID: screen.id) {
            let eligible = independent || (index == 0 && menuBarVisible)
            let frame = eligible && !reduceTransparency
                ? MenuBarLightController.frame(screen: screen.frame, visible: screen.visible)
                : nil
            targets.append(Target(id: screen.id, frame: frame))
            if let frame, !frames.contains(frame) { frames.append(frame) }
        }
    }
}

@MainActor
package final class ScreenInventoryMonitor: ObservableObject {
    private(set) var environment: ScreenEnvironment
    @Published private(set) var layout: ScreenLightLayout
    @Published private var visibleFrames: [NSRect] = []
    var environmentChanged: (() -> Void)?
    private let readEnvironment: @MainActor () -> ScreenEnvironment
    private var cancellables: Set<AnyCancellable> = []

    var displays: [ConnectedDisplayInfo] { environment.displays }
    var screensHaveSeparateSpaces: Bool { environment.screensHaveSeparateSpaces }

    init(readEnvironment: @escaping @MainActor () -> ScreenEnvironment = ScreenEnvironment.current) {
        self.readEnvironment = readEnvironment
        let environment = readEnvironment()
        self.environment = environment
        layout = ScreenLightLayout(environment: environment, selection: .all)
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
            layout = ScreenLightLayout(environment: next, selection: layout.selection)
        }
        environmentChanged?()
    }

    func recordVisibleFrames(_ frames: [NSRect]) {
        if visibleFrames != frames { visibleFrames = frames }
    }

    func setSelection(_ selection: ScreenLightDisplayTarget) {
        guard layout.selection != selection else { return }
        layout = ScreenLightLayout(environment: environment, selection: selection)
    }

    func status(for display: ConnectedDisplayInfo, isLightEnabled: Bool) -> ScreenLightDisplayRowStatus {
        let target = layout.targets.first { $0.id == display.id }
        return .resolve(
            isLightEnabled: isLightEnabled,
            isTargeted: target != nil,
            isPrimary: display.isPrimary,
            hasMenuBar: target?.frame != nil,
            screensHaveSeparateSpaces: screensHaveSeparateSpaces,
            reduceTransparency: environment.reduceTransparency,
            isVisible: target?.frame.map(visibleFrames.contains) ?? false
        )
    }
}
