import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

package struct DashboardHarnessPillFramesKey: PreferenceKey {
    package static let defaultValue: [String: CGRect] = [:]

    package static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

package struct DashboardLayoutMetrics: Equatable, Sendable {
    package var dashboardBounds: CGRect = .zero
    package var toolbarFrame: CGRect = .zero
    package var sessionStageFrame: CGRect = .zero
    package var hostActionDeckFrame: CGRect = .zero
    package var inspectorFooterFrame: CGRect = .zero

    package init() {}
}

package struct DashboardLayoutMetricsKey: PreferenceKey {
    package static let defaultValue = DashboardLayoutMetrics()

    package static func reduce(value: inout DashboardLayoutMetrics, nextValue: () -> DashboardLayoutMetrics) {
        let next = nextValue()
        if next.dashboardBounds != .zero { value.dashboardBounds = next.dashboardBounds }
        if next.toolbarFrame != .zero { value.toolbarFrame = next.toolbarFrame }
        if next.sessionStageFrame != .zero { value.sessionStageFrame = next.sessionStageFrame }
        if next.hostActionDeckFrame != .zero { value.hostActionDeckFrame = next.hostActionDeckFrame }
        if next.inspectorFooterFrame != .zero { value.inspectorFooterFrame = next.inspectorFooterFrame }
    }
}

struct DashboardView: View {
    @Environment(\.colorScheme) private var scheme
    let store: DeckStore
    @ObservedObject var surface: DashboardSurfaceModel
    @ObservedObject var ui: DeckViewState
    @ObservedObject private var preferencesSlice: DeckPreferencesSlice
    @ObservedObject private var commandGateSlice: CommandGateSlice
    @ObservedObject private var monitorStatusSlice: MonitorStatusSlice
    @ObservedObject private var onboardingSlice: HarnessOnboardingSlice
    let editCommands: () -> Void
    var openWorkspacesSettings: () -> Void = {}
    var openHarnessesSettings: () -> Void = {}
    private let onboarding: OnboardingCoordinator?
    private let monitorReady: Bool
    var isExternalOnboardingCardPresented: Bool = false
    @State private var dismissedOnboardingPrompt = false

    @MainActor
    init(
        store: DeckStore,
        surface: DashboardSurfaceModel? = nil,
        ui: DeckViewState,
        editCommands: @escaping () -> Void,
        openWorkspacesSettings: @escaping () -> Void = {},
        openHarnessesSettings: @escaping () -> Void = {},
        onboarding: OnboardingCoordinator? = nil,
        monitorReady: Bool = true,
        isExternalOnboardingCardPresented: Bool = false
    ) {
        self.store = store
        self.surface = surface ?? store.dashboardSurface
        self.ui = ui
        self.preferencesSlice = store.preferencesSlice
        self.commandGateSlice = store.commandGateSlice
        self.monitorStatusSlice = store.monitorStatusSlice
        self.onboardingSlice = store.onboardingSlice
        self.editCommands = editCommands
        self.openWorkspacesSettings = openWorkspacesSettings
        self.openHarnessesSettings = openHarnessesSettings
        self.onboarding = onboarding
        self.monitorReady = monitorReady
        self.isExternalOnboardingCardPresented = onboarding != nil || isExternalOnboardingCardPresented
    }

    private var preferences: DeckPreferences {
        preferencesSlice.preferences
    }

    private var allProjects: [DeckProject] {
        var result = preferences.projects
        var seen = Set(result.map(\.path))
        if preferencesSlice.isT3Enabled && preferences.watchAllT3Projects {
            for project in preferencesSlice.discoveredProjects where seen.insert(project.path).inserted {
                result.append(project)
            }
        }
        for session in surface.snapshot.sessions where seen.insert(session.project.path).inserted {
            result.append(session.project)
        }
        return result
    }

    var selectedItem: DeckSurfaceSessionItem? {
        if let selectedID = surface.selectedSessionID,
           let match = surface.items.first(where: { $0.id == selectedID }) {
            return match
        }
        return surface.board.selection.map { surface.snapshot.projectedItem(for: $0) }
    }

    private var selectedSession: DeckSession? {
        selectedItem?.session ?? surface.board.selection
    }

    private var canCreateNewT3Session: Bool {
        commandGateSlice.enabledActionHosts.contains(.t3)
    }

    private var canUseQuickCommandsOnSelectedSession: Bool {
        guard let session = selectedSession, !session.isStale else { return false }
        return commandGateSlice.enabledActionHosts.contains(session.host.kind)
            && session.host.supportsSessionHostAction
    }

    private let sessionColumns = Array(repeating: GridItem(.flexible(), spacing: 11), count: 3)

    private var showsEmptySessionsBanner: Bool {
        monitorReady && surface.snapshot.sessions.isEmpty && monitorStatusSlice.lastRefresh != nil && monitorStatusSlice.errors.isEmpty
    }

    private var onboardingBannerMode: DashboardOnboardingBannerMode {
        DashboardOnboardingBannerMode.resolve(
            projection: onboardingSlice.projection,
            hasActiveSessions: !surface.snapshot.sessions.isEmpty,
            showsEmptyState: showsEmptySessionsBanner,
            isExternalQuickStartCardPresented: isExternalOnboardingCardPresented,
            isPromptDismissed: dismissedOnboardingPrompt
        )
    }

    private var hostActionDeckMode: HostActionDeckPresentationMode {
        HostActionDeckPresentationMode.resolve(
            canCreateNewT3Session: canCreateNewT3Session,
            isNewMode: ui.newMode,
            selectedSession: selectedSession,
            canUseQuickCommandsOnSelectedSession: canUseQuickCommandsOnSelectedSession,
            isExpanded: ui.isHostActionDeckExpanded
        )
    }

    private func emitMetric(_ keyPath: WritableKeyPath<DashboardLayoutMetrics, CGRect>) -> some View {
        GeometryReader { proxy in
            var metrics = DashboardLayoutMetrics()
            let _ = { metrics[keyPath: keyPath] = proxy.frame(in: .named("dashboardRoot")) }()
            Color.clear.preference(key: DashboardLayoutMetricsKey.self, value: metrics)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let onboarding {
                DashboardQuickStart(coordinator: onboarding)
            }
            dashboard
        }
    }

    private var dashboard: some View {
        HStack(spacing: 0) {
            // Left Unbounded Active Session Stage + Bottom-Pinned Collapsible Host Action Dock
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 13) {
                        toolbarRow
                            .background(emitMetric(\.toolbarFrame))
                        if !surface.snapshot.sessions.isEmpty || SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: surface.snapshot) {
                            activeSessionStage
                                .background(emitMetric(\.sessionStageFrame))
                        }
                        if onboardingBannerMode == .lightweightPrompt,
                           let prompt = DashboardOnboardingPromptPresentation.make(from: onboardingSlice.projection) {
                            lightweightOnboardingPrompt(prompt)
                        }
                        if showsEmptySessionsBanner {
                            emptySessionsBanner
                        }
                    }
                    .padding(16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if hostActionDeckMode.isVisible {
                    StudioDivider()
                    HostActionDeckView(
                        mode: hostActionDeckMode,
                        commands: preferences.commands,
                        commandHotkeys: preferences.hotkeyBindings.t3Commands,
                        showHotkeys: preferences.globalHotkeys,
                        disabled: selectedSession == nil || selectedSession?.isStale == true || commandGateSlice.isSending,
                        onToggleExpanded: {
                            ui.isHostActionDeckExpanded.toggle()
                        },
                        onTriggerCommand: { store.input(.command($0)) },
                        onEditCommands: editCommands
                    )
                    .background(emitMetric(\.hostActionDeckFrame))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(DeckPalette.border)
                .frame(width: 1)

            // Right Session Inspector & Bottom-Pinned Action / Composer Dock
            SessionInspectorPanel(
                ui: ui,
                selectedItem: selectedItem,
                hasVisibleItems: !surface.items.isEmpty,
                projectFilter: surface.projectFilter,
                allProjects: allProjects,
                canCreateNewT3Session: canCreateNewT3Session,
                canUseQuickCommandsOnSelectedSession: canUseQuickCommandsOnSelectedSession,
                isSending: commandGateSlice.isSending,
                onToggleFavorite: { store.toggleFavorite($0) },
                onOpenSelection: { store.openSelection() },
                onAcknowledge: { store.acknowledgeSession($0) },
                onOpenNewSessionInHost: { path in
                    Task {
                        await store.openNewSessionInHost(workspacePath: path, preferredHost: .t3)
                    }
                },
                onPrepareNew: { project, prompt in
                    store.prepareNew(project: project, prompt: prompt)
                },
                onPrepareSend: { prompt in
                    store.prepareSend(prompt)
                }
            )
            .frame(width: 332)
            .frame(maxHeight: .infinity)
            .background(DeckPalette.inspector, ignoresSafeAreaEdges: [])
            .clipped()
        }
        .coordinateSpace(name: "dashboardRoot")
        .background(emitMetric(\.dashboardBounds))
    }

    // MARK: - Top Filter, Attention Queue & Sort Row

    private var toolbarRow: some View {
        let showHostFilter = surface.activeHostKinds.count > 1 || surface.hostFilter != nil
        let showHarnessFilter = surface.activeHarnesses.count > 1 || surface.harnessFilter != nil

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                workspaceFilterMenu
                if showHostFilter {
                    hostFilterMenu
                }
                if showHarnessFilter {
                    harnessFilterBar
                }
                Spacer(minLength: 6)
                attentionAndSortGroup
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    workspaceFilterMenu
                    if showHostFilter {
                        hostFilterMenu
                    }
                    Spacer(minLength: 6)
                    attentionAndSortGroup
                }

                if showHarnessFilter {
                    ScrollView(.horizontal, showsIndicators: false) {
                        harnessFilterBar
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .coordinateSpace(name: "dashboardToolbar")
    }

    private var workspaceFilterMenu: some View {
        let count = surface.visibleSessions.count
        let total = surface.snapshot.sessions.count
        return Menu {
            Button {
                store.filter = nil
            } label: {
                HStack {
                    Text("全部工作区")
                    if surface.projectFilter == nil { Image(systemName: "checkmark") }
                }
            }
            if !allProjects.isEmpty {
                Divider()
                ForEach(allProjects) { project in
                    Button {
                        store.filter = project.id
                    } label: {
                        HStack {
                            Text(project.name)
                            if surface.projectFilter == project.id { Image(systemName: "checkmark") }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeckPalette.textSecondary)
                Text(activeProjectName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DeckPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 118, alignment: .leading)
                Text(count == total ? "\(count)" : "\(count)/\(total)")
                    .help("显示 \(count) 个会话，共 \(total) 个")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(DeckPalette.surfaceRecessed, in: Capsule())
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(DeckPalette.textTertiary)
            }
            .padding(.horizontal, 9.5)
            .padding(.vertical, 6)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(DeckPalette.surfaceElevated)
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(DeckPalette.surfaceSheen(for: scheme, elevated: true))
                }
            )
            .overlay(SpecularRimBorder(cornerRadius: 9, lineWidth: 0.9, emphasis: 1.15))
            .shadow(color: DeckPalette.contactShadow(for: scheme).opacity(0.5), radius: 1, x: 0, y: 0.8)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var hostFilterMenu: some View {
        Menu {
            Button {
                store.hostFilter = nil
            } label: {
                HStack {
                    Text("全部来源")
                    if surface.hostFilter == nil { Image(systemName: "checkmark") }
                }
            }
            Divider()
            ForEach(surface.activeHostKinds) { hostKind in
                Button {
                    store.hostFilter = hostKind
                } label: {
                    HStack {
                        Text(hostKind.displayName)
                        if surface.hostFilter == hostKind { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "macwindow")
                    .font(.system(size: 11))
                    .foregroundStyle(DeckPalette.textSecondary)
                Text(surface.hostFilter?.displayName ?? "全部来源")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DeckPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 96, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(DeckPalette.textTertiary)
            }
            .padding(.horizontal, 9.5)
            .padding(.vertical, 6)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(DeckPalette.surfaceElevated)
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(DeckPalette.surfaceSheen(for: scheme, elevated: true))
                }
            )
            .overlay(SpecularRimBorder(cornerRadius: 9, lineWidth: 0.9, emphasis: 1.15))
            .shadow(color: DeckPalette.contactShadow(for: scheme).opacity(0.5), radius: 1, x: 0, y: 0.8)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var harnessFilterBar: some View {
        SegmentedPillBar(style: .surface, spacing: 2.5, padding: 2.5, cornerRadius: 8.5) {
            harnessFilterPill(id: "all", title: "全部", selected: surface.harnessFilter == nil) {
                store.harnessFilter = nil
            }
            ForEach(surface.activeHarnesses) { harness in
                harnessFilterPill(
                    id: harness.rawValue,
                    title: surface.snapshot.harnessCatalog.shortLabel(for: harness),
                    selected: surface.harnessFilter == harness
                ) {
                    store.harnessFilter = (surface.harnessFilter == harness) ? nil : harness
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var attentionAndSortGroup: some View {
        HStack(spacing: 7) {
            if !surface.snapshot.attentionQueue.isEmpty {
                Button {
                    _ = store.activateNextAttentionSession()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(surface.snapshot.unseenErrorCount > 0 ? DeckPalette.signalRed : DeckPalette.signalAmber)
                            .frame(width: 5.5, height: 5.5)
                        Text("下一条待处理 (\(surface.snapshot.attentionQueue.count))")
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                .fixedSize(horizontal: true, vertical: false)
                .help("打开下一条待处理会话")
            }

            Button {
                store.prioritize()
            } label: {
                HStack(spacing: 4.5) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("排序")
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(DeckSecondaryButtonStyle(compact: true))
            .fixedSize(horizontal: true, vertical: false)
            .help("按置顶、待处理与工作中优先级重新排列")
            .accessibilityLabel("按优先级排序")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func harnessFilterPill(id: String, title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        DeckIconButton(
            accessibilityLabel: "筛选 Harness：\(title)",
            help: "按 \(title) 筛选会话",
            focusCornerRadius: 6,
            action: action
        ) {
            Text(title)
                .font(.system(size: DeckTypography.minimumMetadataSize, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? DeckPalette.textPrimary : DeckPalette.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: DashboardHarnessPillFramesKey.self,
                            value: [id: proxy.frame(in: .named("dashboardToolbar"))]
                        )
                    }
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    selected ? DeckPalette.surfaceElevated : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var activeProjectName: String {
        guard let filter = surface.projectFilter,
              let project = allProjects.first(where: { $0.id == filter }) else {
            return "全部工作区"
        }
        return project.name
    }

    // MARK: - Unbounded Active Session Stage

    private var activeSessionStage: some View {
        let snapshot = surface.snapshot
        let projectedItems = surface.items
        return VStack(alignment: .leading, spacing: 11) {
            if SimulatedLightBarVisibility.shouldShowInDashboard(snapshot: snapshot) {
                HStack(spacing: 8) {
                    Text(SimulatedLightBarVisibility.dashboardCaption(snapshot: snapshot))
                        .font(.system(size: DeckTypography.minimumMetadataSize, weight: .medium))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .lineLimit(1)
                        .fixedSize()
                    AmbientLightBarView(
                        live: store.ambientLive,
                        snapshot: snapshot,
                        height: 9,
                        showBezel: true,
                        ambientGlow: true
                    )
                }
            }

            if !projectedItems.isEmpty {
                LazyVGrid(columns: sessionColumns, spacing: 11) {
                    ForEach(projectedItems) { item in
                        let selected = item.id == surface.selectedSessionID

                        SessionDeckCard(
                            item: item,
                            selected: selected,
                            onSelect: {
                                ui.newMode = false
                                store.selectSession(item.id, acknowledge: false)
                            },
                            onOpenHost: {
                                ui.newMode = false
                                store.selectSession(item.id, acknowledge: false)
                                store.openSession(item.session)
                            }
                        )
                    }
                }
            } else if !snapshot.sessions.isEmpty {
                Text("当前筛选下没有会话")
                    .font(.system(size: 12))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
        }
        .padding(12)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(scheme == .dark ? DeckPalette.surfaceRecessed : DeckPalette.surfaceRecessed.opacity(0.75))
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.black.opacity(scheme == .dark ? 0.24 : 0.045),
                                Color.clear,
                                Color.white.opacity(scheme == .dark ? 0.015 : 0.25)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: scheme == .dark
                            ? [Color.black.opacity(0.32), Color.white.opacity(0.09)]
                            : [Color.black.opacity(0.10), Color.white.opacity(0.80)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.95
                )
        )
    }

    private func lightweightOnboardingPrompt(_ prompt: DashboardOnboardingPromptPresentation) -> some View {
        HStack(spacing: 10) {
            Image(systemName: onboardingSlice.projection.hasPendingHostRestarts && !onboardingSlice.projection.hasUnconfiguredLocalHarnesses
                  ? "arrow.clockwise.circle.fill"
                  : "point.3.connected.trianglepath.dotted")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(DeckPalette.signalAmber)

            VStack(alignment: .leading, spacing: 2) {
                Text(prompt.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DeckPalette.textPrimary)
                Text(prompt.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button(prompt.actionTitle, action: openHarnessesSettings)
                .buttonStyle(DeckSecondaryButtonStyle(compact: true))

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    dismissedOnboardingPrompt = true
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("暂不提示")
            .accessibilityLabel("暂不提示本地工具接入状态")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 11.5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11.5, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.9))
    }

    private var emptySessionsBanner: some View {
        let showSetup = onboardingBannerMode == .integratedInEmptyState
        let presentation = ColdStartEmptyStatePresentation.make(from: showSetup ? onboardingSlice.projection : .empty)
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(DeckPalette.accentSoft)
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(DeckPalette.accent)
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DeckPalette.textPrimary)
                Text(presentation.subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if showSetup {
                Button(presentation.primaryButtonTitle, action: openHarnessesSettings)
                    .buttonStyle(DeckProminentButtonStyle(compact: true))
            }
            Button("刷新") { store.input(.refresh) }
                .buttonStyle(DeckSecondaryButtonStyle(compact: true))
        }
        .padding(14)
        .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 1))
    }
}
