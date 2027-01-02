import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

// MARK: - Right Session Inspector & Bottom-Pinned Action Dock

package struct SessionInspectorSourceMetadata: Equatable, Sendable {
    package let workspaceLabel: String
    package let hostLabel: String

    package init(item: DeckSurfaceSessionItem) {
        let trimmed = item.workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if item.workspacePath == DeckProject.unspecifiedPath || trimmed.isEmpty {
            self.workspaceLabel = DeckProject.unspecifiedPath
        } else {
            self.workspaceLabel = trimmed
        }
        self.hostLabel = item.session.host.displayName
    }
}

package struct SessionInspectorRenderedMetadataKey: PreferenceKey {
    package static let defaultValue: SessionInspectorSourceMetadata? = nil

    package static func reduce(
        value: inout SessionInspectorSourceMetadata?,
        nextValue: () -> SessionInspectorSourceMetadata?
    ) {
        if let next = nextValue() {
            value = next
        }
    }
}

/// Ensures single-primary-button discipline inside the right inspector.
package enum SessionInspectorPrimaryAction: Equatable, Sendable {
    case openInHost
    case none

    package static func resolve(selectedSession: DeckSession?) -> SessionInspectorPrimaryAction {
        if let session = selectedSession, session.host.supportsJump {
            return .openInHost
        }
        return .none
    }
}

struct SessionInspectorPanel: View {
    @Environment(\.colorScheme) private var scheme
    let selectedItem: DeckSurfaceSessionItem?
    let hasVisibleItems: Bool
    let onToggleFavorite: (DeckSession) -> Void
    let onOpenSelection: () -> Void
    var onAcknowledge: (DeckSession) -> Void = { _ in }

    package static let errorCalloutTitle = "异常"

    package static func explicitAcknowledgeTitle(for session: DeckSession) -> String? {
        if session.hasUnseenError { return "标为已读" }
        if session.hasUnseenFinished { return "标为已验收" }
        return nil
    }

    private var selectedSession: DeckSession? {
        selectedItem?.session
    }

    private var primaryAction: SessionInspectorPrimaryAction {
        SessionInspectorPrimaryAction.resolve(selectedSession: selectedSession)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let item = selectedItem {
                        selectedSessionDetails(item)
                    } else if hasVisibleItems {
                        noSelectionCard
                    } else {
                        emptyInspectorCard
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let item = selectedItem {
                StudioDivider()
                pinnedFooterDock(item)
                    .background(
                        GeometryReader { proxy in
                            var metrics = DashboardLayoutMetrics()
                            let _ = { metrics.inspectorFooterFrame = proxy.frame(in: .named("dashboardRoot")) }()
                            Color.clear.preference(key: DashboardLayoutMetricsKey.self, value: metrics)
                        }
                    )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Scrollable Middle Details

    private func selectedSessionDetails(_ item: DeckSurfaceSessionItem) -> some View {
        let session = item.session
        let isFav = item.isFavorite
        let isWaiting = session.displayState == .waitingInput
        let isFailed = session.hasUnseenError || session.displayState == .error
        let signal = DeckSessionSignal(session: session)
        let sourceMeta = SessionInspectorSourceMetadata(item: item)

        let metaItems = [
            session.branchLabel,
            session.model,
            DeckTimeFormatter.shortRelative(session.updatedAt)
        ].compactMap { $0 }

        return VStack(alignment: .leading, spacing: 11) {
            // Status + Harness + Constant Anchor Badges + Pin
            HStack(spacing: 8) {
                QuietStatusLabel(title: isWaiting ? signal.compactLabel : signal.detailLabel, dotColor: signal.dotColor, textColor: signal.textColor)
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 4)
                    .background(DeckPalette.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(DeckPalette.border, lineWidth: 0.8))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier(DeckAccessibilityID.dashboardInspectorStatus)

                KeycapBadge(text: item.harnessLabel, fontSize: 10)

                ForEach(Array(item.anchorLabels.enumerated()), id: \.offset) { _, label in
                    AnchorBadge(
                        label: label,
                        icon: "pin.square.fill",
                        fontSize: 10,
                        horizontalPadding: 6.5,
                        verticalPadding: 2.5
                    )
                }

                Spacer()

                Button {
                    onToggleFavorite(session)
                } label: {
                    Image(systemName: isFav ? "pin.fill" : "pin")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isFav ? DeckPalette.accent : DeckPalette.textSecondary)
                        .frame(width: 26, height: 26)
                        .background(
                            isFav ? DeckPalette.accentSoft : DeckPalette.surfaceRecessed,
                            in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                .strokeBorder(isFav ? DeckPalette.accent.opacity(0.35) : DeckPalette.border, lineWidth: 0.9)
                        )
                }
                .buttonStyle(TactilePadStyle(scale: 0.94))
                .help(isFav ? "取消置顶" : "置顶该会话")
                .accessibilityLabel(isFav ? "取消置顶「\(session.title)」" : "置顶「\(session.title)」")
            }

            // Title + Structured Source Metadata + Compact Inline Metadata
            VStack(alignment: .leading, spacing: 6) {
                Text(session.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DeckPalette.textPrimary)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier(DeckAccessibilityID.dashboardInspectorTitle)

                HStack(spacing: 6) {
                    sourceMetadataTag(
                        icon: "folder",
                        text: sourceMeta.workspaceLabel,
                        accessibilityLabel: "工作区：\(sourceMeta.workspaceLabel)",
                        accessibilityID: DeckAccessibilityID.dashboardInspectorWorkspace,
                        truncatesMiddle: true
                    )
                    sourceMetadataTag(
                        icon: "macwindow",
                        text: sourceMeta.hostLabel,
                        accessibilityLabel: "来源宿主：\(sourceMeta.hostLabel)",
                        accessibilityID: DeckAccessibilityID.dashboardInspectorHost,
                        truncatesMiddle: false
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }
                .preference(key: SessionInspectorRenderedMetadataKey.self, value: sourceMeta)

                if !metaItems.isEmpty {
                    Text(metaItems.joined(separator: " · "))
                        .font(.system(size: 11.5))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .lineLimit(2)
                        .help("上次更新 \(DeckTimeFormatter.compact(session.updatedAt))")
                        .accessibilityIdentifier(DeckAccessibilityID.dashboardInspectorMetadata)
                }

                if let workspacePath = session.workspacePath {
                    Text(workspacePath)
                        .font(.system(size: DeckTypography.minimumMetadataSize, design: .monospaced))
                        .foregroundStyle(DeckPalette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .accessibilityIdentifier(DeckAccessibilityID.dashboardInspectorWorkspacePath)
                }
            }

            // Critical-Moment Contextual Banner (hidden when session is calm/running normally)
            if isWaiting {
                inspectorCallout(
                    icon: "exclamationmark.triangle.fill",
                    iconColor: DeckPalette.signalAmber,
                    title: signal.detailLabel,
                    detail: session.displaySummary ?? "请在原会话中处理。AgentDeck 不会自动批准。"
                )
            } else if isFailed {
                inspectorCallout(
                    icon: "exclamationmark.octagon.fill",
                    iconColor: DeckPalette.signalRed,
                    title: Self.errorCalloutTitle,
                    detail: session.displaySummary ?? "打开原会话查看异常详情。"
                )
            }
        }
    }

    // MARK: - Solidly Bottom-Pinned Action Dock

    private func pinnedFooterDock(_ item: DeckSurfaceSessionItem) -> some View {
        sessionFooterActions(item)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DeckPalette.inspector)
    }

    @ViewBuilder
    private func sessionFooterActions(_ item: DeckSurfaceSessionItem) -> some View {
        let session = item.session
        let acknowledgeTitle = Self.explicitAcknowledgeTitle(for: session)
        let openIsPrimary = primaryAction == .openInHost

        if session.host.supportsJump {
            HStack(spacing: 8) {
                openHostButton(
                    shortLabel: session.host.shortLabel,
                    prominent: openIsPrimary
                )

                if let acknowledgeTitle {
                    acknowledgeButton(
                        session: session,
                        title: acknowledgeTitle,
                        fullWidth: false
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let acknowledgeTitle {
                    acknowledgeButton(
                        session: session,
                        title: acknowledgeTitle,
                        fullWidth: true
                    )
                }

                HStack(spacing: 6) {
                    Image(systemName: "eye")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DeckPalette.textTertiary)
                    Text("\(session.host.displayName) 仅支持查看状态，请在原应用中打开。")
                        .font(.system(size: DeckTypography.minimumMetadataSize))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private func openHostButton(shortLabel: String, prominent: Bool) -> some View {
        let label = HStack(spacing: 6) {
            Image(systemName: prominent ? "arrow.up.right.square.fill" : "arrow.up.right.square")
                .font(.system(size: 12))
            Text("在 \(shortLabel) 中打开")
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)

        if prominent {
            Button(action: onOpenSelection) {
                label
            }
            .buttonStyle(DeckProminentButtonStyle(fullWidth: true, compact: true))
        } else {
            Button(action: onOpenSelection) {
                label
            }
            .buttonStyle(DeckSecondaryButtonStyle(compact: true))
        }
    }

    private func acknowledgeButton(
        session: DeckSession,
        title: String,
        fullWidth: Bool
    ) -> some View {
        DeckIconButton(
            accessibilityLabel: title,
            help: session.hasUnseenError ? "清除该会话的未读异常提醒" : "将已完成会话标为已验收",
            focusCornerRadius: 7.5,
            action: { onAcknowledge(session) }
        ) {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 11.5, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(DeckPalette.textPrimary)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(DeckPalette.surfaceElevated)
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(DeckPalette.surfaceSheen(for: scheme, elevated: true))
                }
            )
            .overlay(SpecularRimBorder(cornerRadius: 7.5, lineWidth: 0.9, emphasis: 1.15))
            .shadow(color: DeckPalette.contactShadow(for: scheme).opacity(0.65), radius: 1.2, x: 0, y: 1)
        }
    }

    private func sourceMetadataTag(
        icon: String,
        text: String,
        accessibilityLabel: String,
        accessibilityID: String,
        truncatesMiddle: Bool
    ) -> some View {
        HStack(spacing: 4.5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(DeckPalette.textSecondary)
            Text(text)
                .font(.system(size: DeckTypography.minimumMetadataSize, weight: .medium))
                .foregroundStyle(DeckPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(truncatesMiddle ? .middle : .tail)
        }
        .padding(.horizontal, 7.5)
        .padding(.vertical, 3.5)
        .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .strokeBorder(DeckPalette.border, lineWidth: 0.75)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityID)
    }

    private func inspectorCallout(icon: String, iconColor: Color, title: String, detail: String) -> some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(iconColor)
                .frame(width: 2.5)
                .padding(.vertical, 9)
                .padding(.leading, 9)

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11.5))
                    .foregroundStyle(iconColor)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DeckPalette.textPrimary)
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(DeckAccessibilityID.dashboardInspectorCalloutDetail)
                }
            }
            .padding(.leading, 9)
            .padding(.trailing, 11)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(DeckPalette.surface)
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(DeckPalette.surfaceSheen(for: scheme))
            }
        )
        .overlay(SpecularRimBorder(cornerRadius: 11, lineWidth: 0.85, emphasis: 1.05))
        .shadow(color: DeckPalette.contactShadow(for: scheme).opacity(0.45), radius: 1.5, x: 0, y: 1)
    }

    private var noSelectionCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 22))
                .foregroundStyle(DeckPalette.textTertiary)
            Text("选择左侧会话查看详情。")
                .font(.system(size: 11.5))
                .foregroundStyle(DeckPalette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(.vertical, 26)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 1))
    }

    private var emptyInspectorCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 20))
                .foregroundStyle(DeckPalette.textTertiary)
            Text("暂无选中会话")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DeckPalette.textSecondary)
            Text("选择会话后，可在这里查看详情和打开原应用。")
                .font(.system(size: DeckTypography.minimumMetadataSize))
                .foregroundStyle(DeckPalette.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 24)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 1))
    }
}
