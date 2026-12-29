import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import SwiftUI

// MARK: - Unbounded Active Session Card

struct SessionDeckCard: View {
    @Environment(\.colorScheme) private var scheme
    let item: DeckSurfaceSessionItem
    let selected: Bool
    let onSelect: () -> Void
    let onOpenHost: () -> Void

    @State private var isHovered = false
    @State private var openHovered = false
    @State private var isPressed = false

    private var session: DeckSession { item.session }
    private var anchorLabels: [String] { item.anchorLabels }
    private var isFavorite: Bool { item.isFavorite }
    private var ledColor: Color { Color(deckHex: item.stateColorHex) }
    private var isNearWhiteLED: Bool {
        let (r, g, b) = Color.deckRGBComponents(item.stateColorHex)
        return (0.2126 * r + 0.7152 * g + 0.0722 * b) > 0.82
    }

    private var signal: DeckSessionSignal {
        DeckSessionSignal(session: session)
    }

    private var statusBarFill: Color {
        if session.state == .idle || session.state == .stale || (isNearWhiteLED && scheme == .light) {
            return DeckPalette.statusIdleDot
        }
        return ledColor
    }

    private var cardAccessibilityLabel: String {
        [item.harnessLabel, session.title, item.subtitle, signal.compactLabel]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private var cardHelp: String {
        session.host.supportsJump
            ? "\(item.sessionHelp) · 双击在 \(session.host.shortLabel) 中打开"
            : item.sessionHelp
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            cardSurface
                .scaleEffect(isPressed ? 0.982 : 1.0)
                .brightness(isPressed ? -0.02 : 0)
                .animation(.spring(response: 0.20, dampingFraction: 0.74), value: isPressed)
                .overlay(
                    SessionCardInteractiveBridge(
                        accessibilityIdentifier: "session-deck-card-\(session.id)",
                        accessibilityLabel: cardAccessibilityLabel,
                        help: cardHelp,
                        supportsDoubleClickOpen: session.host.supportsJump,
                        onSelect: onSelect,
                        onDoubleClick: onOpenHost,
                        onPressedChanged: { isPressed = $0 },
                        onHoverChanged: { isHovered = $0 }
                    )
                )

            if (isHovered || openHovered || selected) && session.host.supportsJump {
                DeckIconButton(
                    accessibilityLabel: "在 \(session.host.shortLabel) 中打开「\(session.title)」",
                    help: "在 \(session.host.shortLabel) 中打开",
                    focusCornerRadius: 6,
                    onHoverChanged: { openHovered = $0 },
                    action: onOpenHost
                ) {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(openHovered ? DeckPalette.accent : DeckPalette.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(
                            openHovered ? DeckPalette.accentSoft : DeckPalette.surfaceRecessed.opacity(0.85),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(openHovered ? DeckPalette.accent.opacity(0.35) : DeckPalette.border, lineWidth: 0.75)
                        )
                }
                .padding(.trailing, 11.5)
                .padding(.bottom, 22)
                .transition(.opacity)
            }
        }
        .onHover { hovering in
            if !hovering {
                isHovered = false
            } else {
                isHovered = true
            }
        }
    }

    private var cardSurface: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Top Row: Harness Badge + Attention Rank + Anchor + Relative Time + Pin
            HStack(spacing: 6) {
                KeycapBadge(
                    text: item.harnessLabel,
                    highlighted: selected,
                    accent: DeckPalette.accentFill,
                    fontSize: 10
                )

                if let rank = item.attentionRank {
                    Text("#\(rank)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(session.state == .error ? DeckPalette.signalRed : DeckPalette.signalAmber)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(DeckPalette.surfaceRecessed, in: Capsule())
                }

                if let firstAnchor = anchorLabels.first {
                    AnchorBadge(
                        label: anchorLabels.count > 1 ? "\(firstAnchor) +\(anchorLabels.count - 1)" : firstAnchor
                    )
                }

                if let rel = DeckTimeFormatter.shortRelative(session.updatedAt) {
                    Text(rel)
                        .font(.system(size: DeckTypography.minimumMetadataSize, weight: .medium, design: .monospaced))
                        .foregroundStyle(DeckPalette.textTertiary)
                }

                Spacer(minLength: 4)

                if isFavorite {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(DeckPalette.textTertiary)
                }
            }

            // Title, Workspace & Optional Blocking Summary
            VStack(alignment: .leading, spacing: 3) {
                Text(session.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(DeckPalette.textPrimary)
                    .lineLimit(2)
                    .lineSpacing(1.5)

                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .lineLimit(1)
                }

                if let blocking = item.blockingSummary {
                    Text(blocking)
                        .font(.system(size: DeckTypography.minimumMetadataSize))
                        .foregroundStyle(
                            session.state == .error
                                ? DeckPalette.signalRed
                                : (session.state == .waitingInput ? DeckPalette.signalAmber : DeckPalette.textTertiary)
                        )
                        .lineLimit(1)
                }
            }
            .frame(minHeight: 46, alignment: .topLeading)

            Spacer(minLength: 0)

            // Bottom Quiet Status Row (reserves 24x24 trailing slot for the sibling DeckIconButton)
            HStack(spacing: 6) {
                if signal.hasActiveSignal {
                    QuietStatusLabel(title: signal.compactLabel, dotColor: signal.dotColor, textColor: signal.textColor)
                } else {
                    Text(signal.compactLabel)
                        .font(.system(size: DeckTypography.minimumMetadataSize, weight: .medium))
                        .foregroundStyle(DeckPalette.textTertiary)
                }

                Spacer(minLength: 2)

                Color.clear.frame(width: DeckHitTarget.minimumSize, height: DeckHitTarget.minimumSize)
            }

            Capsule()
                .fill(statusBarFill)
                .frame(height: 2.5)
                .opacity(0.92)
                .shadow(
                    color: statusBarFill.opacity(scheme == .dark ? 0.50 : 0.30),
                    radius: 3.5,
                    x: 0,
                    y: -1
                )
        }
        .padding(11.5)
        .frame(maxWidth: .infinity, minHeight: 132, alignment: .leading)
        .background(
            ZStack {
                selected ? DeckPalette.surfaceElevated : DeckPalette.surface
                DeckPalette.surfaceSheen(for: scheme, elevated: selected || isHovered || openHovered)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 11.5, style: .continuous))
        .overlay(
            Group {
                if selected {
                    RoundedRectangle(cornerRadius: 11.5, style: .continuous)
                        .strokeBorder(DeckPalette.accent, lineWidth: 1.5)
                } else {
                    SpecularRimBorder(cornerRadius: 11.5, lineWidth: 0.9, emphasis: (isHovered || openHovered) ? 1.35 : 1.0)
                }
            }
        )
        .shadow(color: DeckPalette.contactShadow(for: scheme).opacity(0.65), radius: 1.2, x: 0, y: 0.8)
        .shadow(
            color: selected
                ? DeckPalette.accent.opacity(scheme == .dark ? 0.22 : 0.16)
                : DeckPalette.cardShadow(for: scheme),
            radius: selected ? 9 : ((isHovered || openHovered) ? 6 : 3),
            x: 0,
            y: selected ? 2.5 : 1.5
        )
    }
}

/// Native AppKit `NSControl` overlay for `SessionDeckCard` decoupling immediate single-click preview
/// from double-click Host jump (zero single-click latency, crisp exterior focus ring, full VoiceOver semantics).
@MainActor
private final class SessionCardInteractiveControl: NSControl {
    var supportsDoubleClickOpen = false
    var onSelect: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    var onPressedChanged: ((Bool) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?

    private var isTrackingPress = false
    private var trackedClickCount = 0
    private var hoverTrackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .exterior
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 11.5, yRadius: 11.5).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        isTrackingPress = true
        trackedClickCount = event.clickCount
        onPressedChanged?(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isTrackingPress else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        onPressedChanged?(inside)
    }

    override func mouseUp(with event: NSEvent) {
        guard isTrackingPress else { return }
        isTrackingPress = false
        let clickCount = trackedClickCount
        trackedClickCount = 0
        onPressedChanged?(false)
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location) else { return }
        if clickCount == 2 && supportsDoubleClickOpen {
            onDoubleClick?()
        } else {
            onSelect?()
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.characters == " " || event.keyCode == 49 {
            onSelect?()
        } else if event.keyCode == 36 || event.keyCode == 76 {
            if supportsDoubleClickOpen {
                onDoubleClick?()
            } else {
                onSelect?()
            }
        } else {
            super.keyDown(with: event)
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }

    override func accessibilityPerformPress() -> Bool {
        onSelect?()
        return true
    }
}

private struct SessionCardInteractiveBridge: NSViewRepresentable {
    let accessibilityIdentifier: String
    let accessibilityLabel: String
    let help: String
    let supportsDoubleClickOpen: Bool
    let onSelect: () -> Void
    let onDoubleClick: () -> Void
    let onPressedChanged: (Bool) -> Void
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> SessionCardInteractiveControl {
        let control = SessionCardInteractiveControl()
        configure(control)
        return control
    }

    func updateNSView(_ nsView: SessionCardInteractiveControl, context: Context) {
        configure(nsView)
    }

    private func configure(_ control: SessionCardInteractiveControl) {
        control.supportsDoubleClickOpen = supportsDoubleClickOpen
        control.onSelect = onSelect
        control.onDoubleClick = onDoubleClick
        control.onPressedChanged = onPressedChanged
        control.onHoverChanged = onHoverChanged
        control.toolTip = help
        control.setAccessibilityIdentifier(accessibilityIdentifier)
        control.setAccessibilityLabel(accessibilityLabel)
        control.setAccessibilityTitle(accessibilityLabel)
        control.setAccessibilityHelp(help)
    }
}
