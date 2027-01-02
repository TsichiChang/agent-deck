import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

// MARK: - Right Session Inspector & Bottom-Pinned Prompt Composer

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

/// Ensures single-primary-button discipline inside the right inspector across all session modes.
package enum SessionInspectorPrimaryAction: Equatable, Sendable {
    case openInHost
    case sendPrompt
    case createSession
    case none

    package static func resolve(
        newMode: Bool,
        canCreateNewT3Session: Bool,
        selectedSession: DeckSession?,
        canUseQuickCommandsOnSelectedSession: Bool,
        prompt: String
    ) -> SessionInspectorPrimaryAction {
        if newMode && canCreateNewT3Session {
            return .createSession
        }
        let hasDraftPrompt = !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if canUseQuickCommandsOnSelectedSession && hasDraftPrompt {
            return .sendPrompt
        }
        if let session = selectedSession, session.host.supportsJump {
            return .openInHost
        }
        return .none
    }
}

struct SessionInspectorPanel: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var ui: DeckViewState
    let selectedItem: DeckSurfaceSessionItem?
    let hasVisibleItems: Bool
    let projectFilter: UUID?
    let allProjects: [DeckProject]
    let canCreateNewT3Session: Bool
    let canUseQuickCommandsOnSelectedSession: Bool
    let isSending: Bool
    let onToggleFavorite: (DeckSession) -> Void
    let onOpenSelection: () -> Void
    var onAcknowledge: (DeckSession) -> Void = { _ in }
    let onOpenNewSessionInHost: (String) -> Void
    let onPrepareNew: (DeckProject, String) -> Void
    let onPrepareSend: (String, String) -> Void

    package static let errorCalloutTitle = "异常"

    package static func explicitAcknowledgeTitle(for session: DeckSession) -> String? {
        if session.hasUnseenError { return "标为已读" }
        if session.hasUnseenFinished { return "标为已验收" }
        return nil
    }

    private var selectedSession: DeckSession? {
        selectedItem?.session
    }

    private var draftTarget: DeckViewState.DraftTarget? {
        if newMode { return newProject.map(DeckViewState.DraftTarget.newSession) }
        return selectedSession.map { .session($0.id) }
    }

    private var newMode: Bool {
        get { ui.newMode }
        nonmutating set { ui.newMode = newValue }
    }

    private var newProject: UUID? {
        get { ui.newProject }
        nonmutating set { ui.newProject = newValue }
    }

    private var showsComposer: Bool {
        (newMode && canCreateNewT3Session)
            || (!newMode && canUseQuickCommandsOnSelectedSession)
    }

    private var showsPinnedFooter: Bool {
        showsComposer || (!newMode && selectedItem != nil)
    }

    private var primaryAction: SessionInspectorPrimaryAction {
        SessionInspectorPrimaryAction.resolve(
            newMode: newMode,
            canCreateNewT3Session: canCreateNewT3Session,
            selectedSession: selectedSession,
            canUseQuickCommandsOnSelectedSession: canUseQuickCommandsOnSelectedSession,
            prompt: ui.draft(for: draftTarget).wrappedValue
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            if canCreateNewT3Session {
                inspectorModeBar
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 12)
                StudioDivider()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if newMode && canCreateNewT3Session {
                        newSessionCard
                    } else if let item = selectedItem {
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

            if showsPinnedFooter {
                StudioDivider()
                pinnedFooterDock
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

    // MARK: - Top Mode Bar

    private var inspectorModeBar: some View {
        SegmentedPillBar(style: .recessed, spacing: 3, padding: 3, cornerRadius: 10.5) {
            inspectorModePill(title: "当前会话", icon: "cpu", active: !newMode) {
                withAnimation(.easeInOut(duration: 0.16)) { newMode = false }
            }
            inspectorModePill(title: "新建会话", icon: "plus.circle", active: newMode) {
                withAnimation(.easeInOut(duration: 0.16)) {
                    newMode = true
                    if newProject == nil {
                        newProject = selectedSession?.project.id ?? projectFilter ?? allProjects.first?.id
                    }
                }
            }
            .keyboardShortcut("n", modifiers: .command)
            .help("新建 T3 会话（⌘N）")
        }
    }

    private func inspectorModePill(title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: active ? .semibold : .medium))
            }
            .foregroundStyle(active ? DeckPalette.accent : DeckPalette.textSecondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background {
                if active {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .fill(DeckPalette.surfaceElevated)
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .fill(DeckPalette.surfaceSheen(for: scheme, elevated: true))
                    }
                    .overlay(SpecularRimBorder(cornerRadius: 7.5, lineWidth: 0.85, emphasis: 1.2))
                    .shadow(color: DeckPalette.contactShadow(for: scheme).opacity(0.55), radius: 1.2, x: 0, y: 1)
                }
            }
        }
        .buttonStyle(.plain)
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

    // MARK: - Solidly Bottom-Pinned Action & Quick-Send Dock

    private var pinnedFooterDock: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !newMode, let item = selectedItem {
                sessionFooterActions(item)
            }

            if showsComposer {
                composerCard
            }
        }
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

    private var newSessionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("目标工作区")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DeckPalette.textSecondary)

            Menu {
                Button("选择工作区") { ui.newProject = nil }
                if !allProjects.isEmpty {
                    Divider()
                    ForEach(allProjects) { project in
                        Button {
                            ui.newProject = project.id
                        } label: {
                            HStack {
                                Text(project.name)
                                if ui.newProject == project.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 12.5))
                        .foregroundStyle(DeckPalette.accent)
                    Text(allProjects.first(where: { $0.id == ui.newProject })?.name ?? "选择 T3 工作区…")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(ui.newProject == nil ? DeckPalette.textTertiary : DeckPalette.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DeckPalette.textTertiary)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DeckPalette.borderStrong, lineWidth: 1))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)

            if let selectedProject = allProjects.first(where: { $0.id == ui.newProject }) {
                Button {
                    onOpenNewSessionInHost(selectedProject.path)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11.5))
                        Text("在 T3 中打开工作区")
                    }
                }
                .buttonStyle(DeckSecondaryButtonStyle(compact: true))
            }

            Text("创建前需确认工作区和指令。")
                .font(.system(size: 11.5))
                .foregroundStyle(DeckPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 1))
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

    private var composerCard: some View {
        let target = draftTarget
        let draft = ui.draft(for: target)
        let prompt = draft.wrappedValue
        let canSend = !isSending
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (newMode
                ? allProjects.contains(where: { $0.id == newProject })
                : selectedSession?.isMonitoringAvailable == true)

        return VStack(alignment: .leading, spacing: 8) {
            if !prompt.isEmpty, !newMode, let session = selectedSession {
                Text("将发送到 \(session.project.name) · \(session.title)")
                    .font(.system(size: DeckTypography.minimumMetadataSize, weight: .medium))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("\(session.project.path) · \(session.title)")
                    .accessibilityIdentifier(DeckAccessibilityID.inspectorDraftTargetHint)
            }
            ZStack(alignment: .topLeading) {
                if prompt.isEmpty {
                    Text(target == nil ? "请先选择工作区" : (newMode ? "描述要完成的任务…" : "输入指令…"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(DeckPalette.textTertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 9)
                        .allowsHitTesting(false)
                }
                TextEditor(text: draft)
                    .id(target)
                    .disabled(target == nil)
                    .accessibilityLabel(newMode ? "初始指令" : "发送指令")
                    .accessibilityIdentifier(DeckAccessibilityID.inspectorDraftEditor)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DeckPalette.textPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: 80, maxHeight: 116)
            }
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                        .fill(DeckPalette.inputWell)
                    RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.black.opacity(scheme == .dark ? 0.22 : 0.035), Color.clear],
                                startPoint: .top,
                                endPoint: .center
                            )
                        )
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: scheme == .dark
                                ? [Color.black.opacity(0.32), Color.white.opacity(0.11)]
                                : [Color.black.opacity(0.13), Color.black.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.95
                    )
            )

            HStack(spacing: 10) {
                if !prompt.isEmpty {
                    Button("清空") { draft.wrappedValue = "" }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(DeckAccessibilityID.inspectorClearDraftButton)
                }
                Button {
                    guard target == draftTarget else { return }
                    switch target {
                    case .newSession(let id):
                        if let project = allProjects.first(where: { $0.id == id }) {
                            onPrepareNew(project, draft.wrappedValue)
                        }
                    case .session(let id):
                        onPrepareSend(id, draft.wrappedValue)
                    case nil:
                        break
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: newMode ? "sparkles" : "paperplane.fill")
                            .font(.system(size: 11.5))
                        Text(newMode ? "创建会话…" : "发送指令…")
                        Spacer(minLength: 4)
                        Text("⌘↩")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .opacity(0.75)
                    }
                }
                .buttonStyle(DeckProminentButtonStyle(
                    tint: DeckPalette.accentFill,
                    fullWidth: true,
                    compact: true
                ))
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier(DeckAccessibilityID.inspectorSendButton)
            }
        }
    }
}
