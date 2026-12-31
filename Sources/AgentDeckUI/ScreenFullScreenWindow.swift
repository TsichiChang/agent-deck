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

extension ScreenEnvironment {
    mutating func updateFullScreenWindows(
        _ metadata: [NSDictionary], frontmostPID: pid_t?, fullScreen: Bool, previous: Self
    ) {
        fullScreenWindows = [:]
        guard let primary, !primary.frame.isEmpty else { return }
        // Quartz lists windows front to back. The system presentation option belongs
        // only to the active application, not to every screen or all its windows.
        let windows = metadata.compactMap(ScreenFullScreenWindow.init)
        let front = windows.first { $0.id.owner == frontmostPID }
        for display in displays where !display.frame.isEmpty {
            let frame = display.frame
            let screen = CGRect(x: frame.minX - primary.frame.minX, y: primary.frame.maxY - frame.maxY,
                                width: frame.width, height: frame.height)
            let desktop = display.desktopID
            var areas = [screen]
            if display.safeAreaTop > 0, display.safeAreaTop < screen.height {
                areas.append(screen.divided(atDistance: display.safeAreaTop, from: .minYEdge).remainder)
            }
            guard let ids = areas.lazy.compactMap({ ScreenFullScreenWindow.covering($0, in: windows) }).first
            else { continue }
            if let front, ids.contains(front.id) {
                if fullScreen { fullScreenWindows[desktop] = ids }
            } else if previous.fullScreenWindows[desktop] == ids {
                // Switching focus to another screen does not end this full-screen Space.
                fullScreenWindows[desktop] = ids
            }
        }
    }
}
