import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import SwiftUI

// MARK: - Two-Tier Progressive Popover Session Row

package struct PopoverQuietRowTitleWidthKey: PreferenceKey {
    package static let defaultValue: [String: CGFloat] = [:]

    package static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

struct PopoverSessionRow: View {
    @Environment(\.colorScheme) private var scheme
    let item: DeckSurfaceSessionItem
    var harnessLabelWidth: CGFloat? = nil
    let emphasized: Bool
    let focused: Bool
    let drawerOpen: Bool
    let canSendCommand: Bool
    let onOpenSession: () -> Void
    let onToggleQuickCommands: () -> Void
    let onInspect: () -> Void
    let onToggleFavorite: () -> Void
    var onPinSessionAnchor: () -> Void = {}

    @State private var hovered = false
    @State private var cmdHovered = false

    private var session: DeckSession { item.session }
    private var anchorLabels: [String] { item.anchorLabels }
    private var isFavorite: Bool { item.isFavorite }

    private var signal: DeckSessionSignal {
        DeckSessionSignal(session: session, mutedTextColor: DeckPalette.textTertiary)
    }

    private var isActiveOrUrgent: Bool {
        emphasized || signal.hasActiveSignal || session.isStale
    }

    private var isCompactQuietRow: Bool {
        !isActiveOrUrgent && !focused && !drawerOpen && item.blockingSummary == nil
    }

    private var showQuickCommandTrigger: Bool {
        canSendCommand && (hovered || focused || drawerOpen)
    }

    private var signalDotColor: Color { signal.dotColor }
    private var statusText: String { signal.compactLabel }
    private var statusTextColor: Color { signal.textColor }

    private var subtitleLine: String? {
        [item.subtitle, DeckTimeFormatter.shortRelative(session.updatedAt)]
            .compactMap { $0 }.joined(separator: " · ").nonEmptyTrimmed
    }

    var body: some View {
        HStack(spacing: 7) {
            Button(action: onOpenSession) {
                HStack(spacing: 8) {
                    harnessIndicator

                    if isCompactQuietRow {
                        compactRowContent
                    } else {
                        expandedRowContent
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(
                session.host.supportsJump
                    ? item.sessionHelp
                    : "\(item.sessionHelp) · 仅可查看状态"
            )

            if showQuickCommandTrigger {
                DeckIconButton(
                    accessibilityLabel: drawerOpen
                        ? "收起「\(session.title)」快捷命令"
                        : "向「\(session.title)」发送快捷命令",
                    help: drawerOpen ? "收起快捷命令（Esc）" : "发送快捷命令（⌘K）",
                    focusCornerRadius: 6,
                    onHoverChanged: { cmdHovered = $0 },
                    action: onToggleQuickCommands
                ) {
                    Image(systemName: drawerOpen ? "chevron.up" : "paperplane")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle((drawerOpen || cmdHovered) ? DeckPalette.accent : DeckPalette.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(
                            (drawerOpen || cmdHovered)
                                ? DeckPalette.accentSoft
                                : (scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, isCompactQuietRow ? 6 : 8)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                    .fill(rowBackground)
                if emphasized || focused {
                    RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                        .fill(DeckPalette.surfaceSheen(for: scheme, elevated: focused))
                }
            }
        )
        .overlay(
            Group {
                if focused {
                    RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                        .strokeBorder(DeckPalette.accent.opacity(0.80), lineWidth: 1.2)
                } else if emphasized {
                    SpecularRimBorder(cornerRadius: 10.5, lineWidth: 0.8, emphasis: 1.0)
                }
            }
        )
        .shadow(
            color: (emphasized || focused) ? DeckPalette.contactShadow(for: scheme).opacity(0.45) : .clear,
            radius: focused ? 4 : 2,
            x: 0,
            y: 1
        )
        .onHover { hovered = $0 }
        .contextMenu {
            if session.host.supportsJump {
                Button("在 \(session.host.shortLabel) 中打开", action: onOpenSession)
            } else {
                Button("\(session.host.displayName) 仅可查看状态", action: {}).disabled(true)
            }
            if canSendCommand {
                Button("发送快捷命令…", action: onToggleQuickCommands)
            }
            Button("在控制台查看", action: onInspect)
            Divider()
            Button(isFavorite ? "取消置顶" : "置顶会话", action: onToggleFavorite)
            Button("添加到快捷入口", action: onPinSessionAnchor)
            Button("复制会话标题") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.title, forType: .string)
            }
        }
    }

    @ViewBuilder
    private var compactRowContent: some View {
        Group {
            if let subtitle = item.subtitle {
                ViewThatFits(in: .horizontal) {
                    // Preserve ultra-compact single-line height only when full title and subtitle both fit cleanly.
                    HStack(spacing: 5) {
                        compactTitleLabel(untruncated: true)
                        if let firstAnchor = anchorLabels.first {
                            AnchorBadge(label: firstAnchor, fontSize: 9, horizontalPadding: 5, verticalPadding: 1)
                                .fixedSize()
                        }
                        Text("· \(subtitle)")
                            .font(.system(size: DeckTypography.minimumMetadataSize))
                            .foregroundStyle(DeckPalette.textTertiary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        if isFavorite {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 7.5))
                                .foregroundStyle(DeckPalette.textTertiary)
                                .fixedSize()
                        }
                    }

                    // Otherwise give the title full horizontal priority on line 1 and place muted workspace/source below.
                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 4) {
                            compactTitleLabel(untruncated: false)
                                .layoutPriority(2)
                            if let firstAnchor = anchorLabels.first {
                                AnchorBadge(label: firstAnchor, fontSize: 9, horizontalPadding: 5, verticalPadding: 1)
                                    .fixedSize()
                            }
                            if isFavorite {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 7.5))
                                    .foregroundStyle(DeckPalette.textTertiary)
                                    .fixedSize()
                            }
                        }

                        Text(subtitle)
                            .font(.system(size: DeckTypography.minimumMetadataSize))
                            .foregroundStyle(DeckPalette.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            } else {
                HStack(spacing: 4) {
                    compactTitleLabel(untruncated: false)
                        .layoutPriority(2)
                    if let firstAnchor = anchorLabels.first {
                        AnchorBadge(label: firstAnchor, fontSize: 9, horizontalPadding: 5, verticalPadding: 1)
                            .fixedSize()
                    }
                    if isFavorite {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 7.5))
                            .foregroundStyle(DeckPalette.textTertiary)
                            .fixedSize()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .layoutPriority(1)

        Spacer(minLength: 4)

        if !showQuickCommandTrigger {
            HStack(spacing: 3.5) {
                if session.state == .finished {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(DeckPalette.textTertiary)
                }
                Text(DeckTimeFormatter.shortRelative(session.updatedAt) ?? session.state.title)
                    .font(.system(size: DeckTypography.minimumMetadataSize, design: .monospaced))
                    .foregroundStyle(DeckPalette.textTertiary)
            }
            .fixedSize()
        }
    }

    private func compactTitleLabel(untruncated: Bool) -> some View {
        Text(session.title)
            .font(.system(size: 12, weight: .regular))
            .foregroundStyle(DeckPalette.textPrimary.opacity(0.92))
            .lineLimit(1)
            .truncationMode(.tail)
            .fixedSize(horizontal: untruncated, vertical: false)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: PopoverQuietRowTitleWidthKey.self,
                        value: [session.id: proxy.size.width]
                    )
                }
            )
    }

    @ViewBuilder
    private var expandedRowContent: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 4) {
                Text(session.title)
                    .font(.system(size: 12, weight: emphasized ? .semibold : .medium))
                    .foregroundStyle(DeckPalette.textPrimary)
                    .lineLimit(1)
                if let firstAnchor = anchorLabels.first {
                    AnchorBadge(label: firstAnchor, fontSize: 9, horizontalPadding: 5, verticalPadding: 1)
                }
                if isFavorite {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(DeckPalette.textTertiary)
                }
            }

            if let subtitleLine {
                Text(subtitleLine)
                    .font(.system(size: DeckTypography.minimumMetadataSize))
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

        Spacer(minLength: 4)

        QuietStatusLabel(title: statusText, dotColor: signalDotColor, textColor: statusTextColor)
    }

    private static let harnessFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)

    static func harnessLabelWidth(for labels: Set<String>) -> CGFloat {
        let widest = labels.map { ($0 as NSString).size(withAttributes: [.font: harnessFont]).width }.max() ?? 0
        // DSH Desktop needs 62 pt. Bound custom catalog labels so they cannot displace the title.
        return min(ceil(widest), 64)
    }

    private var harnessIndicator: some View {
        HStack(spacing: 3.5) {
            Circle()
                .fill(signalDotColor)
                .frame(width: 5.5, height: 5.5)
            Text(item.harnessLabel)
                .font(Font(Self.harnessFont))
                .foregroundStyle(focused ? .white : (emphasized ? DeckPalette.textPrimary : DeckPalette.textSecondary))
                .lineLimit(1)
                .frame(width: harnessLabelWidth, alignment: .leading)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 5.5)
        .frame(height: 19)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(
                    focused
                        ? DeckPalette.accentFill
                        : (scheme == .dark ? Color.white.opacity(0.065) : Color.black.opacity(0.045))
                )
        )
    }

    private var rowBackground: Color {
        if focused {
            return scheme == .dark ? Color.white.opacity(0.11) : Color.white.opacity(0.95)
        }
        if hovered {
            return scheme == .dark ? Color.white.opacity(0.075) : Color.black.opacity(0.045)
        }
        if emphasized {
            return scheme == .dark ? Color.white.opacity(0.05) : Color.white.opacity(0.78)
        }
        return Color.clear
    }
}
