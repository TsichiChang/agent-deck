import AppKit

/// Only public window metadata. Do not read titles, capture pixels or query accessibility.
struct ScreenFullScreenWindow {
    struct ID: Hashable, Sendable {
        let owner: pid_t
        let number: CGWindowID
    }

    let id: ID
    let frame: CGRect

    init?(_ info: NSDictionary) {
        guard info[kCGWindowIsOnscreen] as? Bool == true,
              info[kCGWindowLayer] as? Int == 0,
              let alpha = info[kCGWindowAlpha] as? Double, alpha > 0,
              let owner = info[kCGWindowOwnerPID] as? pid_t,
              let number = info[kCGWindowNumber] as? CGWindowID,
              let bounds = info[kCGWindowBounds] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds), !frame.isEmpty else { return nil }
        id = ID(owner: owner, number: number)
        self.frame = frame
    }

    static func covering(_ screen: CGRect, in windows: [Self]) -> Set<ID>? {
        let fullHeight = windows.filter {
            abs($0.frame.minY - screen.minY) <= 0.5 && abs($0.frame.maxY - screen.maxY) <= 0.5 &&
            $0.frame.minX >= screen.minX - 0.5 && $0.frame.maxX <= screen.maxX + 0.5
        }
        guard let first = fullHeight.first else { return nil }
        let left = abs(first.frame.minX - screen.minX) <= 0.5
        let right = abs(first.frame.maxX - screen.maxX) <= 0.5
        if left && right { return [first.id] }
        // Split View has two full-height panes, with at most a narrow divider.
        guard left || right else { return nil }
        for other in fullHeight.dropFirst() {
            let (lhs, rhs) = left ? (first, other) : (other, first)
            let divider = rhs.frame.minX - lhs.frame.maxX
            if abs(lhs.frame.minX - screen.minX) <= 0.5, abs(rhs.frame.maxX - screen.maxX) <= 0.5,
               (-0.5...12).contains(divider) {
                return [first.id, other.id]
            }
        }
        return nil
    }
}

/// Remember only confirmed window IDs. The presentation flag is meaningful while
/// the application is frontmost, which can be before the user opens Settings.
struct ScreenFullScreenHistory {
    private var confirmed: ScreenEnvironment.FullScreenWindows = [:]

    func needsObservation(_ presentation: (pid_t?, Bool)) -> Bool {
        let (pid, fullScreen) = presentation
        return fullScreen || confirmed.values.contains { ids in ids.contains { $0.owner == pid } }
    }

    @MainActor
    mutating func observe(
        in environment: inout ScreenEnvironment, hide: Bool, presentation: (pid_t?, Bool),
        readWindows: () -> [NSDictionary]?
    ) -> Bool {
        // A transient empty inventory during wake has no window evidence.
        // Revalidate the last IDs once a drawable desktop returns.
        guard !environment.displays.isEmpty else { return false }
        let desktops = Set(environment.displays.map(\.desktopID))
        confirmed = confirmed.filter { desktops.contains($0.key) }
        let shouldHide = hide && !environment.reduceTransparency
        guard shouldHide || needsObservation(presentation) else { return true }
        guard let primary = environment.primary, !primary.frame.isEmpty, let metadata = readWindows() else {
            // Missing data is not evidence that the window closed.
            if shouldHide { environment.fullScreenWindows = confirmed }
            return false
        }

        let (frontmostPID, fullScreen) = presentation
        // Quartz lists windows front to back. The system presentation option belongs
        // only to the active application, not to every screen or all its windows.
        let windows = metadata.compactMap(ScreenFullScreenWindow.init)
        let front = windows.first { $0.id.owner == frontmostPID }
        for display in environment.displays where !display.frame.isEmpty {
            let frame = display.frame
            let screen = CGRect(x: frame.minX - primary.frame.minX, y: primary.frame.maxY - frame.maxY,
                                width: frame.width, height: frame.height)
            let desktop = display.desktopID
            var areas = [screen]
            if display.safeAreaTop > 0, display.safeAreaTop < screen.height {
                areas.append(screen.divided(atDistance: display.safeAreaTop, from: .minYEdge).remainder)
            }
            guard let ids = areas.lazy.compactMap({ ScreenFullScreenWindow.covering($0, in: windows) }).first
            else {
                confirmed[desktop] = nil
                continue
            }
            if let front, ids.contains(front.id) {
                confirmed[desktop] = fullScreen ? ids : nil
            } else if confirmed[desktop] != ids {
                // Focus may move to another display, but a replacement window must not inherit the state.
                confirmed[desktop] = nil
            }
        }
        if shouldHide { environment.fullScreenWindows = confirmed }
        return true
    }
}
