import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import SwiftUI

// MARK: - Two-Tier Progressive Popover Session Row

package struct PopoverRowTitleWidthKey: PreferenceKey {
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

    private var showQuickCommandTrigger: Bool {
        canSendCommand && (hovered || focused || drawerOpen)
    }

    private var signalDotColor: Color { signal.dotColor }
    private var statusText: String { signal.compactLabel }
    private var statusTextColor: Color { signal.textColor }

    var body: some View {
        HStack(spacing: 7) {
            Button(action: onOpenSession) {
                HStack(spacing: 8) {
                    harnessIndicator

                    rowContent
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(DeckAccessibilityID.popoverSessionRow(session.id))
            .accessibilityValue(focused ? "已选中" : "未选中")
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
        .padding(.vertical, 8)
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
    private var rowContent: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 4) {
                Text(session.title)
                    .font(.system(size: 12, weight: emphasized ? .semibold : .medium))
                    .foregroundStyle(DeckPalette.textPrimary)
                    .lineLimit(1)
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: PopoverRowTitleWidthKey.self,
                                value: [session.id: proxy.size.width]
                            )
                        }
                    )
                if let firstAnchor = anchorLabels.first {
                    AnchorBadge(label: firstAnchor, fontSize: 9, horizontalPadding: 5, verticalPadding: 1)
                }
                if isFavorite {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(DeckPalette.textTertiary)
                        .accessibilityLabel("已置顶")
                        .fixedSize()
                }
                Spacer(minLength: 0)
                if session.displayState == .finished && !signal.hasActiveSignal {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(statusTextColor)
                        .accessibilityLabel("已完成（已读）")
                        .fixedSize()
                } else {
                    QuietStatusLabel(title: statusText, dotColor: signalDotColor, textColor: statusTextColor)
                        .fixedSize()
                }
            }

            HStack(spacing: 3) {
                let time = DeckTimeFormatter.shortRelative(session.updatedAt)
                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .truncationMode(.middle)
                    if let time {
                        Text("· \(time)")
                            .fixedSize()
                    }
                } else {
                    Text(time ?? "")
                        .lineLimit(1, reservesSpace: true)
                }
            }
            .font(.system(size: DeckTypography.minimumMetadataSize))
            .foregroundStyle(DeckPalette.textSecondary)
            .lineLimit(1)

            if session.displayState == .waitingInput || session.displayState == .error, let blocking = item.blockingSummary {
                Text(blocking)
                    .font(.system(size: DeckTypography.minimumMetadataSize))
                    .foregroundStyle(session.displayState == .error ? DeckPalette.signalRed : DeckPalette.signalAmber)
                    .lineLimit(1)
            }
        }
    }

    private static let harnessFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)

    static func harnessLabelWidth(for labels: Set<String>) -> CGFloat {
        let widest = labels.map { ($0 as NSString).size(withAttributes: [.font: harnessFont]).width }.max() ?? 0
        // Allow 16 monospaced characters while leaving room for the title and status at 376 pt.
        return min(ceil(widest), 90)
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
