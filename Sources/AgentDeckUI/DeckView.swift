import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import SwiftUI

public enum DeckWindowLayout {
    public static let defaultContentSize = NSSize(width: 1040, height: 660)
    public static let minimumContentSize = NSSize(width: 900, height: 620)
}

// Observable UI state also works with standalone Command Line Tools SDKs without SwiftUI macros.
@MainActor
package final class DeckViewState: ObservableObject {
    enum DraftTarget: Hashable {
        case session(String)
        case newSession(UUID)
    }

    @Published package var tab = 0
    @Published private var drafts: [DraftTarget: String] = [:]
    @Published package var newMode = false
    @Published package var newProject: UUID?
    @Published package var requestedLightingSurface: LightingStudioSurface?
    @Published package var isHostActionDeckExpanded = false

    package init() {}

    // Capture the target at render time so late TextEditor updates stay with the old session.
    func draft(for target: DraftTarget?) -> Binding<String> {
        guard let target else { return .constant("") }
        return Binding(
            get: { self.drafts[target] ?? "" },
            set: { self.drafts[target] = $0.isEmpty ? nil : $0 }
        )
    }

    package func openLighting(surface: LightingStudioSurface? = nil) {
        if let surface {
            requestedLightingSurface = surface
        }
        tab = DeckTab.lighting.rawValue
    }
}

public enum DeckTab: Int, CaseIterable, Identifiable, Sendable {
    case dashboard = 0
    case commands = 1
    case lighting = 2

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .dashboard: "控制台"
        case .commands: "命令"
        case .lighting: "灯光"
        }
    }

    public var icon: String {
        switch self {
        case .dashboard: "square.grid.2x2.fill"
        case .commands: "command"
        case .lighting: "sparkles"
        }
    }

    public static func availableTabs(t3Enabled: Bool) -> [DeckTab] {
        t3Enabled ? [.dashboard, .commands, .lighting] : [.dashboard, .lighting]
    }
}

private struct DeckOnboardingContent<Content: View>: View {
    @ObservedObject var coordinator: OnboardingCoordinator
    @ViewBuilder let workspace: (Bool) -> Content

    var body: some View {
        if coordinator.welcomeStep != nil {
            OnboardingWelcomeView(coordinator: coordinator)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            workspace(coordinator.monitorPhase == .ready)
        }
    }
}

package struct DeckView: View {
    @Environment(\.colorScheme) private var scheme
    let store: DeckStore
    let onboarding: OnboardingCoordinator?
    @ObservedObject private var preferencesSlice: DeckPreferencesSlice
    @ObservedObject private var commandGateSlice: CommandGateSlice
    @ObservedObject var ui: DeckViewState
    @ObservedObject var visibility: DeckWindowVisibility
    @ObservedObject var permissions: DeckPermissionsMonitor
    let onOpenSettings: (SettingsPane?) -> Void
    @AppStorage(DeckAppearance.storageKey) private var appearanceRaw = DeckAppearance.system.rawValue
    @Namespace private var tabNamespace
    @State private var hoveredTab: DeckTab?

    @MainActor package init(
        store: DeckStore,
        onboarding: OnboardingCoordinator? = nil,
        ui: DeckViewState? = nil,
        visibility: DeckWindowVisibility? = nil,
        permissions: DeckPermissionsMonitor? = nil,
        initialTab: Int = 0,
        onOpenSettings: @escaping (SettingsPane?) -> Void = { _ in }
    ) {
        self.store = store
        self.onboarding = onboarding
        self.preferencesSlice = store.preferencesSlice
        self.commandGateSlice = store.commandGateSlice
        if let ui {
            self.ui = ui
        } else {
            let state = DeckViewState()
            state.tab = initialTab
            self.ui = state
        }
        self.visibility = visibility ?? DeckWindowVisibility()
        self.permissions = permissions ?? DeckPermissionsMonitor()
        self.onOpenSettings = onOpenSettings
    }

    private var missingPermissionCount: Int {
        permissions.requirementsSummary(
            for: preferencesSlice.preferences,
            t3DetectedAvailable: preferencesSlice.t3Available
        ).missingCount
    }

    private var appearance: DeckAppearance {
        DeckAppearance(rawValue: appearanceRaw) ?? .system
    }

    private var availableTabs: [DeckTab] {
        DeckTab.availableTabs(t3Enabled: preferencesSlice.isT3Enabled)
    }

    package var body: some View {
        ZStack {
            DeckPalette.canvas
                .ignoresSafeArea()

            if let onboarding {
                DeckOnboardingContent(coordinator: onboarding) { ready in
                    workspace(monitorReady: ready)
                }
            } else {
                workspace(monitorReady: true)
            }
        }
        .frame(
            minWidth: DeckWindowLayout.minimumContentSize.width,
            minHeight: DeckWindowLayout.minimumContentSize.height
        )
        .environment(\.deckWindowVisible, visibility.isVisible)
        .preferredColorScheme(appearance.colorScheme)
        .sheet(item: Binding(get: { commandGateSlice.intent }, set: { if $0 == nil { store.cancelIntent() } })) { intent in
            ConfirmationSheet(intent: intent, onCancel: { store.cancelIntent() }, onConfirm: { store.confirm(intent) })
                .preferredColorScheme(appearance.colorScheme)
        }
        .onChange(of: preferencesSlice.isT3Enabled) { _, enabled in
            if !enabled {
                ui.newMode = false
                if ui.tab == DeckTab.commands.rawValue {
                    ui.tab = DeckTab.dashboard.rawValue
                }
            }
        }
    }

    private func workspace(monitorReady: Bool) -> some View {
        VStack(spacing: 0) {
            topBar
                .zIndex(10)
            StudioDivider()
                .zIndex(10)

            ZStack(alignment: .bottom) {
                activeTabContent(monitorReady: monitorReady)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()

                DeckToastOverlay(
                    feedbackBannerSlice: store.feedbackBannerSlice,
                    monitorStatusSlice: store.monitorStatusSlice,
                    onRetryJump: store.retryFailedJump,
                    onDismissMessage: { store.message = nil }
                )
            }
            .clipped()

            DeckStatusBar(
                surface: store.dashboardSurface,
                monitorStatusSlice: store.monitorStatusSlice,
                feedbackBannerSlice: store.feedbackBannerSlice,
                missingPermissionCount: missingPermissionCount,
                onRefresh: { store.input(.refresh) },
                onOpenPermissions: { onOpenSettings(.permissions) },
                onOpenLighting: {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        ui.openLighting(surface: .made90)
                    }
                }
            )
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    // MARK: - Active Tab Content

    @ViewBuilder
    private func activeTabContent(monitorReady: Bool) -> some View {
        let requested = DeckTab(rawValue: ui.tab) ?? .dashboard
        let effective = (!preferencesSlice.isT3Enabled && requested == .commands) ? .dashboard : requested
        switch effective {
        case .dashboard:
            DashboardView(
                store: store,
                ui: ui,
                editCommands: { withAnimation(.easeInOut(duration: 0.16)) { ui.tab = DeckTab.commands.rawValue } },
                openWorkspacesSettings: { onOpenSettings(.workspaces) },
                openHarnessesSettings: { onOpenSettings(.harnesses) },
                onboarding: onboarding,
                monitorReady: monitorReady
            )
        case .commands:
            CommandsView(store: store)
        case .lighting:
            LightingView(store: store, ui: ui)
        }
    }

    // MARK: - Unified Top Navigation Bar

    private var topBar: some View {
        // Keep tabs centered as counters appear, yielding space to the controls on narrow windows.
        HStack(spacing: 8) {
            DeckWordmark()
                .fixedSize(horizontal: true, vertical: false)
                .padding(.leading, 78)
                .frame(maxWidth: .infinity, alignment: .leading)
            tabPillBar
                .fixedSize(horizontal: true, vertical: false)
            telemetryAndActions
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, 14)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .frame(height: 52)
        .background(DeckPalette.chrome)
    }

    private var tabPillBar: some View {
        let activeFill = scheme == .dark ? DeckPalette.ivory : DeckPalette.ink
        let activeText = scheme == .dark ? DeckPalette.ink : DeckPalette.ivory
        let activeIcon = scheme == .dark ? DeckPalette.cobalt : DeckPalette.azure
        return SegmentedPillBar(style: .surface, spacing: 2, padding: 3, cornerRadius: 18) {
            ForEach(availableTabs) { tab in
                let active = ui.tab == tab.rawValue
                let hovered = hoveredTab == tab
                Button {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                        ui.tab = tab.rawValue
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? activeIcon : (hovered ? DeckPalette.accent : DeckPalette.textSecondary))
                        Text(tab.title)
                            .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? activeText : (hovered ? DeckPalette.textPrimary : DeckPalette.textSecondary))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 29)
                    .background {
                        if active {
                            Capsule()
                                .fill(activeFill)
                                .matchedGeometryEffect(id: "activeDeckTab", in: tabNamespace)
                        } else if hovered {
                            Capsule().fill(DeckPalette.surfaceElevated.opacity(0.6))
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
                .onHover { isHovering in
                    hoveredTab = isHovering ? tab : (hoveredTab == tab ? nil : hoveredTab)
                }
            }
        }
    }

    private var telemetryAndActions: some View {
        HStack(spacing: 8) {
            DeckTopBarTelemetry(
                surface: store.dashboardSurface,
                onSelectError: {
                    if store.selectNextSession(matching: \.hasUnseenError) != nil {
                        ui.newMode = false
                        withAnimation(.easeInOut(duration: 0.14)) { ui.tab = DeckTab.dashboard.rawValue }
                    }
                },
                onSelectPending: {
                    if store.selectNextSession(matching: { $0.state == .waitingInput }) != nil {
                        ui.newMode = false
                        withAnimation(.easeInOut(duration: 0.14)) { ui.tab = DeckTab.dashboard.rawValue }
                    }
                },
                onSelectRunning: {
                    if store.selectNextSession(matching: { $0.state == .working }) != nil {
                        ui.newMode = false
                        withAnimation(.easeInOut(duration: 0.14)) { ui.tab = DeckTab.dashboard.rawValue }
                    }
                }
            )

            // Appearance quick cycle
            Button {
                appearanceRaw = appearance.next.rawValue
            } label: {
                toolbarSquareIcon(systemName: appearance.icon, foreground: DeckPalette.textSecondary)
            }
            .buttonStyle(TactilePadStyle(scale: 0.94))
            .help("外观：\(appearance.title)（点击切换）")
            .accessibilityLabel("切换外观，当前为\(appearance.title)")

            // Refresh trigger
            Button {
                store.input(.refresh)
            } label: {
                toolbarSquareIcon(
                    systemName: "arrow.clockwise",
                    foreground: DeckPalette.textPrimary,
                    weight: .semibold
                )
            }
            .buttonStyle(TactilePadStyle(scale: 0.94))
            .help("刷新会话和工作区（⌘R）")
            .accessibilityLabel("刷新会话和工作区")

            // Dedicated Settings Window button (⌘,) — opens regular/last-visited pane (never hijacked to Permissions)
            Button {
                onOpenSettings(nil)
            } label: {
                ZStack(alignment: .topTrailing) {
                    toolbarSquareIcon(systemName: "gearshape", foreground: DeckPalette.textSecondary)
                    if missingPermissionCount > 0 {
                        Circle()
                            .fill(DeckPalette.signalAmber)
                            .frame(width: 6.5, height: 6.5)
                            .overlay(Circle().strokeBorder(DeckPalette.chrome, lineWidth: 1.2))
                            .offset(x: 2, y: -2)
                    }
                }
            }
            .buttonStyle(TactilePadStyle(scale: 0.94))
            .help(missingPermissionCount > 0 ? "打开设置（有 \(missingPermissionCount) 项权限待处理 · ⌘,）" : "设置（⌘,）")
            .accessibilityLabel(missingPermissionCount > 0 ? "打开设置，有 \(missingPermissionCount) 项权限待处理" : "打开设置")
        }
    }

    private var toolbarButtonBackground: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(DeckPalette.surfaceElevated)
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(DeckPalette.surfaceSheen(for: scheme, elevated: true))
        }
    }

    private func toolbarSquareIcon(systemName: String, foreground: Color, weight: Font.Weight = .medium) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 12, weight: weight))
            .foregroundStyle(foreground)
            .frame(width: 28, height: 28)
            .background(toolbarButtonBackground)
            .overlay(SpecularRimBorder(cornerRadius: 8, lineWidth: 0.85, emphasis: 1.1))
            .shadow(color: DeckPalette.contactShadow(for: scheme).opacity(0.5), radius: 1, x: 0, y: 0.8)
    }
}

// MARK: - Narrowly Observed Top-Bar Telemetry, Toast & Status Bar

package struct DeckTopBarTelemetryPill: Equatable, Identifiable, Sendable {
    package enum Kind: String, Equatable, Sendable {
        case error
        case waitingInput
        case working
    }

    package let kind: Kind
    package let label: String
    package let count: Int
    package let tooltip: String
    package var id: String { kind.rawValue }
}

package enum DeckTopBarTelemetryModel {
    package static func pills(
        errorCount: Int,
        waitingInputCount: Int,
        workingCount: Int
    ) -> [DeckTopBarTelemetryPill] {
        var items: [DeckTopBarTelemetryPill] = []
        if errorCount > 0 {
            items.append(DeckTopBarTelemetryPill(
                kind: .error,
                label: "异常",
                count: errorCount,
                tooltip: "\(errorCount) 个未查看的异常会话（点击定位）"
            ))
        }
        if waitingInputCount > 0 {
            items.append(DeckTopBarTelemetryPill(
                kind: .waitingInput,
                label: "等待回复",
                count: waitingInputCount,
                tooltip: "\(waitingInputCount) 个等待回复会话（点击定位）"
            ))
        }
        if workingCount > 0 {
            items.append(DeckTopBarTelemetryPill(
                kind: .working,
                label: "工作中",
                count: workingCount,
                tooltip: "\(workingCount) 个工作中会话（点击定位）"
            ))
        }
        return items
    }

    @MainActor
    package static func pills(for surface: DashboardSurfaceModel) -> [DeckTopBarTelemetryPill] {
        pills(
            errorCount: surface.errorCount,
            waitingInputCount: surface.pendingCount,
            workingCount: surface.runningCount
        )
    }

    package static func pills(for snapshot: DeckSurfaceSnapshot) -> [DeckTopBarTelemetryPill] {
        pills(
            errorCount: snapshot.unseenErrorCount,
            waitingInputCount: snapshot.waitingInputCount,
            workingCount: snapshot.workingCount
        )
    }
}

private struct DeckTopBarTelemetry: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var surface: DashboardSurfaceModel
    let onSelectError: () -> Void
    let onSelectPending: () -> Void
    let onSelectRunning: () -> Void

    var body: some View {
        let pills = DeckTopBarTelemetryModel.pills(for: surface)
        HStack(spacing: 5) {
            ForEach(pills) { pill in
                telemetryCounter(
                    label: pill.label,
                    dotColor: dotColor(for: pill.kind),
                    count: pill.count,
                    tooltip: pill.tooltip,
                    action: action(for: pill.kind)
                )
            }
        }
    }

    private func dotColor(for kind: DeckTopBarTelemetryPill.Kind) -> Color {
        switch kind {
        case .error: DeckPalette.signalRed
        case .waitingInput: DeckPalette.signalAmber
        case .working: DeckPalette.signalBlue
        }
    }

    private func action(for kind: DeckTopBarTelemetryPill.Kind) -> () -> Void {
        switch kind {
        case .error: onSelectError
        case .waitingInput: onSelectPending
        case .working: onSelectRunning
        }
    }

    private func telemetryCounter(label: String, dotColor: Color, count: Int, tooltip: String, action: @escaping () -> Void) -> some View {
        DeckIconButton(
            accessibilityLabel: tooltip,
            help: tooltip,
            focusCornerRadius: 12,
            action: action
        ) {
            HStack(spacing: 4.5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5.5, height: 5.5)
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .lineLimit(1)
                Text("\(count)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .contentTransition(.numericText())
                    .foregroundStyle(DeckPalette.textPrimary)
                    .lineLimit(1)
            }
            .fixedSize()
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4.5)
            .background(
                ZStack {
                    Capsule().fill(DeckPalette.surfaceElevated)
                    Capsule().fill(DeckPalette.surfaceSheen(for: scheme, elevated: true))
                }
            )
            .overlay(
                Capsule()
                    .strokeBorder(DeckPalette.specularStroke(for: scheme, emphasis: 1.05), lineWidth: 0.85)
            )
            .shadow(color: DeckPalette.contactShadow(for: scheme).opacity(0.45), radius: 1, x: 0, y: 0.8)
        }
        .fixedSize()
    }
}

private struct DeckToastOverlay: View {
    @ObservedObject var feedbackBannerSlice: FeedbackBannerSlice
    @ObservedObject var monitorStatusSlice: MonitorStatusSlice
    let onRetryJump: () -> Void
    let onDismissMessage: () -> Void

    var body: some View {
        Group {
            if feedbackBannerSlice.message != nil || !monitorStatusSlice.errors.isEmpty {
                VStack(spacing: 6) {
                    if let message = feedbackBannerSlice.message {
                        HStack(spacing: 10) {
                            Image(systemName: "info.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(DeckPalette.accent)
                            Text(message)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(DeckPalette.textPrimary)
                                .textSelection(.enabled)
                                .lineLimit(2)
                            Spacer(minLength: 8)
                            if feedbackBannerSlice.retrySessionID != nil {
                                Button("重试", action: onRetryJump)
                                    .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                            }
                            DeckIconButton(
                                accessibilityLabel: "关闭提示",
                                help: "关闭提示",
                                focusCornerRadius: 12,
                                action: onDismissMessage
                            ) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(DeckPalette.textSecondary)
                                    .frame(width: 22, height: 22)
                                    .background(DeckPalette.surfaceRecessed, in: Circle())
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(DeckPalette.surfaceElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(DeckPalette.accent.opacity(0.28), lineWidth: 1)
                        )
                        .shadow(color: Color.black.opacity(0.14), radius: 10, x: 0, y: 4)
                    }

                    if !monitorStatusSlice.errors.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(DeckPalette.signalAmber)
                            Text(monitorStatusSlice.errors.joined(separator: "  ·  "))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(DeckPalette.textPrimary)
                                .lineLimit(2)
                                .textSelection(.enabled)
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(DeckPalette.surfaceElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(DeckPalette.signalAmber.opacity(0.45), lineWidth: 1)
                        )
                        .shadow(color: Color.black.opacity(0.14), radius: 10, x: 0, y: 4)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: feedbackBannerSlice.message)
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: monitorStatusSlice.errors)
    }
}

private struct DeckStatusBar: View {
    @ObservedObject var surface: DashboardSurfaceModel
    @ObservedObject var monitorStatusSlice: MonitorStatusSlice
    @ObservedObject var feedbackBannerSlice: FeedbackBannerSlice
    let missingPermissionCount: Int
    let onRefresh: () -> Void
    let onOpenPermissions: () -> Void
    let onOpenLighting: () -> Void

    private var showsKeyboardStatus: Bool {
        let status = surface.snapshot.keyboardLightStatus
        return status == .waiting || status == .connected
    }

    private var isVisible: Bool {
        !monitorStatusSlice.errors.isEmpty
            || monitorStatusSlice.lastRefresh == nil
            || missingPermissionCount > 0
            || showsKeyboardStatus
    }

    var body: some View {
        if isVisible {
            VStack(spacing: 0) {
                StudioDivider()
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        if !monitorStatusSlice.errors.isEmpty {
                            Button(action: onRefresh) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(DeckPalette.signalAmber)
                                        .frame(width: 6, height: 6)
                                    Text("同步失败，点击重试")
                                        .foregroundStyle(DeckPalette.signalAmber)
                                }
                            }
                            .buttonStyle(.plain)
                        } else if monitorStatusSlice.lastRefresh == nil {
                            Text("正在同步会话…")
                                .foregroundStyle(DeckPalette.textTertiary)
                        }
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        if missingPermissionCount > 0 {
                            statusBadge(
                                "待授权 \(missingPermissionCount)",
                                dotColor: DeckPalette.signalAmber,
                                prominent: true,
                                help: "点击打开权限与安全设置",
                                action: onOpenPermissions
                            )
                        }
                        if showsKeyboardStatus {
                            let status = surface.snapshot.keyboardLightStatus
                            let ready = status == .connected
                            statusBadge(
                                status.title,
                                dotColor: ready ? DeckPalette.signalGreen : DeckPalette.signalAmber,
                                prominent: !ready,
                                help: feedbackBannerSlice.ambientMessage,
                                action: onOpenLighting
                            )
                        }
                    }
                }
                .font(.system(size: 11))
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(DeckPalette.chrome)
            }
        }
    }

    private func statusBadge(_ label: String, dotColor: Color, prominent: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4.5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5.5, height: 5.5)
                Text(label)
                    .font(.system(size: DeckTypography.minimumMetadataSize, weight: prominent ? .medium : .regular))
                    .foregroundStyle(prominent ? DeckPalette.textPrimary : DeckPalette.textSecondary)
            }
            .padding(.horizontal, prominent ? 7.5 : 4)
            .padding(.vertical, 2)
            .background(prominent ? DeckPalette.surfaceRecessed : Color.clear, in: Capsule())
            .overlay(Capsule().strokeBorder(prominent ? DeckPalette.border : .clear, lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
    }
}
