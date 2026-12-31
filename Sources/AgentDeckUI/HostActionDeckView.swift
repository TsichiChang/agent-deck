import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

// MARK: - Collapsible Bottom Host Action Dock Presentation Seam

package enum HostActionDeckPresentationMode: Equatable, Sendable {
    /// T3 integration is globally disabled; the Host Action dock is omitted entirely.
    case hidden
    /// T3 integration is enabled, but the current selection/mode cannot accept Host Actions
    /// (read-only Host, stale session, new-session mode, or no selection).
    /// Displays a slim, fixed-height read-only strip with zero Host Action controls (ADR-0002).
    case readOnlyUnavailable(reason: String)
    /// Write-capable T3 session selected and dock is collapsed (default).
    case collapsed
    /// Write-capable T3 session selected and dock is expanded by user.
    case expanded

    package var isVisible: Bool {
        self != .hidden
    }

    package var allowsExpandToggle: Bool {
        self == .collapsed || self == .expanded
    }

    package var showsCommandPads: Bool {
        self == .expanded
    }

    package static func resolve(
        canCreateNewT3Session: Bool,
        isNewMode: Bool,
        selectedSession: DeckSession?,
        canUseQuickCommandsOnSelectedSession: Bool,
        isExpanded: Bool
    ) -> HostActionDeckPresentationMode {
        guard canCreateNewT3Session else { return .hidden }
        if isNewMode {
            return .readOnlyUnavailable(reason: "新建会话模式下请在右侧输入初始指令")
        }
        guard canUseQuickCommandsOnSelectedSession else {
            if let session = selectedSession {
                if !session.isMonitoringAvailable {
                    return .readOnlyUnavailable(reason: "当前会话已离线，暂不可发送快捷命令")
                }
                if session.host.supportsJump {
                    return .readOnlyUnavailable(reason: "\(session.host.displayName) 支持跳转打开，快捷命令仅适用于 T3 会话")
                }
                return .readOnlyUnavailable(reason: "\(session.host.displayName) 仅支持查看状态，选择 T3 会话可使用快捷命令")
            }
            return .readOnlyUnavailable(reason: "选择 T3 会话以使用快捷命令")
        }
        return isExpanded ? .expanded : .collapsed
    }
}

// MARK: - Compact Collapsible Bottom Host Action Dock (C1–C7 + Utility Edit Keycap)

struct HostActionDeckView: View {
    package static let collapsedBarHeight: CGFloat = 42
    package static let expandToggleLabel = "展开快捷命令"
    package static let collapseToggleLabel = "收起快捷命令"
    package static let editCommandsLabel = "编辑快捷命令"
    static let editCommandsHelp = "在「设置 → 工作区与命令 → 快捷命令」编辑 C1–C7"

    let mode: HostActionDeckPresentationMode
    let commands: [DeckCommand]
    let commandHotkeys: [UUID: HotkeyShortcut]
    let showHotkeys: Bool
    let disabled: Bool
    let onToggleExpanded: () -> Void
    let onTriggerCommand: (Int) -> Void
    let onEditCommands: () -> Void

    @State private var isToggleHovered = false
    @State private var isToggleFocused = false
    @State private var isEditHovered = false
    @State private var isEditFocused = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            dockHeaderBar

            if mode.showsCommandPads {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(Array(commands.enumerated()), id: \.element.id) { index, command in
                        HostActionPad(
                            index: index,
                            hotkeyDisplay: commandHotkeys[command.id]?.displayString,
                            showHotkey: showHotkeys,
                            title: command.title,
                            promptPreview: command.prompt,
                            disabled: disabled,
                            action: { onTriggerCommand(index) }
                        )
                    }

                    // 8th pad: symmetric Edit Host Actions utility keycap
                    EditCommandsPad(action: onEditCommands)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DeckPalette.inspector)
    }

    @ViewBuilder
    private var dockHeaderBar: some View {
        HStack(spacing: 8) {
            switch mode {
            case .hidden:
                EmptyView()

            case .readOnlyUnavailable(let reason):
                HStack(spacing: 6) {
                    Image(systemName: "command")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DeckPalette.textTertiary)
                    Text("快捷命令")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .fixedSize()
                    Text("·")
                        .font(.system(size: 11))
                        .foregroundStyle(DeckPalette.textTertiary)
                    Text(reason)
                        .font(.system(size: DeckTypography.minimumMetadataSize))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)

            case .collapsed, .expanded:
                let expanded = mode == .expanded
                let toggleHighlighted = isToggleHovered || isToggleFocused
                DeckIconButton(
                    accessibilityLabel: expanded ? Self.collapseToggleLabel : Self.expandToggleLabel,
                    help: expanded
                        ? "收起快捷命令面板"
                        : "展开 \(commands.count) 个 T3 快捷命令（C1–C\(commands.count)）",
                    focusCornerRadius: 7,
                    onHoverChanged: { isToggleHovered = $0 },
                    onFocusChanged: { isToggleFocused = $0 },
                    action: onToggleExpanded
                ) {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.up")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(toggleHighlighted ? DeckPalette.accent : DeckPalette.textSecondary)
                        Image(systemName: "command")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle((expanded || toggleHighlighted) ? DeckPalette.accent : DeckPalette.textSecondary)
                        Text("快捷命令")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(DeckPalette.textPrimary)
                        Text("\(commands.count)")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(DeckPalette.textSecondary)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(DeckPalette.surfaceRecessed, in: Capsule())
                        Text(expanded ? "收起" : "展开")
                            .font(.system(size: DeckTypography.minimumMetadataSize, weight: .medium))
                            .foregroundStyle(toggleHighlighted ? DeckPalette.accent : DeckPalette.textSecondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        toggleHighlighted ? DeckPalette.accentSoft : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(toggleHighlighted ? DeckPalette.accent.opacity(0.32) : Color.clear, lineWidth: 0.85)
                    )
                }
                .fixedSize(horizontal: true, vertical: false)

                if !expanded {
                    Text("点击展开 C1–C\(commands.count) 预设指令")
                        .font(.system(size: DeckTypography.minimumMetadataSize))
                        .foregroundStyle(DeckPalette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                if !expanded {
                    let editHighlighted = isEditHovered || isEditFocused
                    DeckIconButton(
                        accessibilityLabel: Self.editCommandsLabel,
                        help: Self.editCommandsHelp,
                        focusCornerRadius: 7,
                        onHoverChanged: { isEditHovered = $0 },
                        onFocusChanged: { isEditFocused = $0 },
                        action: onEditCommands
                    ) {
                        HStack(spacing: 4.5) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("编辑")
                                .font(.system(size: DeckTypography.minimumMetadataSize, weight: .medium))
                        }
                        .foregroundStyle(editHighlighted ? DeckPalette.accent : DeckPalette.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            editHighlighted ? DeckPalette.accentSoft : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(editHighlighted ? DeckPalette.accent.opacity(0.32) : Color.clear, lineWidth: 0.85)
                        )
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.leading, mode.allowsExpandToggle ? 8 : 16)
        .padding(.trailing, mode == .collapsed ? 8 : 16)
        .frame(height: Self.collapsedBarHeight)
    }
}

private struct HostActionPad: View {
    @Environment(\.colorScheme) private var scheme
    let index: Int
    let hotkeyDisplay: String?
    let showHotkey: Bool
    let title: String
    let promptPreview: String
    let disabled: Bool
    let action: () -> Void
    @State private var isHovered = false
    @State private var isFocused = false

    private var highlighted: Bool {
        (isHovered || isFocused) && !disabled
    }

    var body: some View {
        DeckIconButton(
            accessibilityLabel: "快捷命令 C\(index + 1)：\(title)",
            help: promptPreview,
            focusCornerRadius: 10,
            onHoverChanged: { isHovered = $0 },
            onFocusChanged: { isFocused = $0 },
            action: action
        ) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    KeycapBadge(text: "C\(index + 1)", fontSize: 10)
                    Spacer()
                    if highlighted {
                        if showHotkey, let hotkeyDisplay {
                            Text(hotkeyDisplay)
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(DeckPalette.textSecondary)
                        } else {
                            Image(systemName: "paperplane")
                                .font(.system(size: 9.5))
                                .foregroundStyle(DeckPalette.accent)
                        }
                    }
                }
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(disabled ? DeckPalette.textTertiary : DeckPalette.textPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(disabled ? DeckPalette.surfaceRecessed : (highlighted ? DeckPalette.surfaceElevated : DeckPalette.surface))
                    if !disabled {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(DeckPalette.surfaceSheen(for: scheme, elevated: highlighted))
                    }
                }
            )
            .overlay(
                Group {
                    if highlighted {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(DeckPalette.accent.opacity(0.55), lineWidth: 1.05)
                    } else {
                        SpecularRimBorder(cornerRadius: 10, lineWidth: 0.9, emphasis: 1.0)
                    }
                }
            )
            .shadow(
                color: disabled ? .clear : DeckPalette.contactShadow(for: scheme).opacity(0.55),
                radius: 1,
                x: 0,
                y: 0.8
            )
            .shadow(
                color: disabled ? .clear : DeckPalette.cardShadow(for: scheme),
                radius: highlighted ? 6 : 3,
                x: 0,
                y: 1.5
            )
        }
        .disabled(disabled)
    }
}

private struct EditCommandsPad: View {
    let action: () -> Void
    @State private var isHovered = false
    @State private var isFocused = false

    private var highlighted: Bool {
        isHovered || isFocused
    }

    var body: some View {
        DeckIconButton(
            accessibilityLabel: "编辑命令",
            help: HostActionDeckView.editCommandsHelp,
            focusCornerRadius: 10,
            onHoverChanged: { isHovered = $0 },
            onFocusChanged: { isFocused = $0 },
            action: action
        ) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(highlighted ? DeckPalette.accent : DeckPalette.textSecondary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(DeckPalette.textTertiary)
                }
                Text("编辑命令…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(highlighted ? DeckPalette.accent : DeckPalette.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(highlighted ? DeckPalette.accentSoft.opacity(0.55) : DeckPalette.surfaceRecessed.opacity(0.5))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        highlighted ? DeckPalette.accent.opacity(0.45) : DeckPalette.borderStrong,
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
            )
        }
    }
}
