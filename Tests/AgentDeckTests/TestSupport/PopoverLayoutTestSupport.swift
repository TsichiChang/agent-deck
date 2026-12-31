@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import SwiftUI
import XCTest

@MainActor
final class PopoverRowLayoutProbe {
    struct Line: Equatable {
        let frame: CGRect
        let truncated: Bool?
    }

    var titleWidths: [String: CGFloat] = [:]
    fileprivate var lines: [Line] = []

    // Accessibility frames use screen coordinates. SwiftUI's text origins are relative to the host.
    func row(for button: OffscreenAccessibilityElement, in host: OffscreenViewHost<some View>)
        -> (bounds: CGRect, lines: [Line]) {
        let rect = host.window.convertFromScreen(button.accessibilityFrame())
        let bounds = host.controller.view.convert(rect, from: nil)
        return (bounds, lines.filter { bounds.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) })
    }
}

extension OffscreenViewHost {
    func popoverButton(for session: DeckSession) throws -> OffscreenAccessibilityElement {
        // The quick-command button also contains the session title when focused.
        try XCTUnwrap(findAccessibilityElements(role: .button, labelContains: session.title)
            .first { $0.accessibilityLabel()?.contains(session.harness.shortLabel) == true }, session.title)
    }
}

@MainActor
func makePopoverHost(
    store: DeckStore = DeckStore(
        t3Host: .noop(availability: .available()),
        persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
        defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
    ),
    interaction: PopoverInteractionModel, height: CGFloat = 520,
    probe: PopoverRowLayoutProbe? = nil
) -> OffscreenViewHost<some View> {
    let size = NSSize(width: 376, height: height)
    return OffscreenViewHost(
        rootView: MenuBarPopoverView(
            store: store,
            visibility: DeckWindowVisibility(isVisible: true),
            permissions: DeckPermissionsMonitor(
                initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                signingStatus: .adHoc
            ),
            interaction: interaction, updater: AppUpdater.live(onTerminateForInstall: {}),
            onOpenDashboard: {}, onInspectSession: { _ in }, onPrepareCommand: { _, _ in },
            onOpenSettings: { _, _ in }, onDismissIfUnpinned: {}, onQuit: {}
        )
        .frame(width: size.width, height: size.height)
        .onPreferenceChange(PopoverRowTitleWidthKey.self) { widths in
            probe?.titleWidths = widths
        }
        // The combined accessibility label includes clipped characters. Measure visible glyphs separately.
        .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            GeometryReader { proxy in
                let lines = layouts.flatMap { text in
                    let origin = proxy[text.origin]
                    let truncated: Bool? = if #available(macOS 15.0, *) { text.layout.isTruncated } else { nil }
                    return text.layout.map { line in
                        PopoverRowLayoutProbe.Line(
                            frame: line.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y),
                            truncated: truncated
                        )
                    }
                }
                Color.clear.onChange(of: lines, initial: true) { _, value in probe?.lines = value }
            }
        },
        size: size, appearance: .aqua
    )
}
