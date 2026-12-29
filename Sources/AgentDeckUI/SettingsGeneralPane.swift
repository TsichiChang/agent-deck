import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import SwiftUI

extension OnboardingLoginManaging {
    // Erase the concrete manager type at the Runtime / SwiftUI boundary only.
    func welcomeLoginControls() -> AnyView {
        AnyView(LaunchAtLoginControls(manager: self, subtitle: "登录 Mac 后自动开始监控会话。"))
    }
}

struct LaunchAtLoginControls<Manager: OnboardingLoginManaging>: View {
    @ObservedObject var manager: Manager
    var subtitle: String? = nil

    var body: some View {
        StudioToggleRow(
            title: "登录时自动启动",
            subtitle: subtitle,
            isOn: Binding(get: { manager.isEnabled }, set: manager.setEnabled)
        )
        .onAppear { manager.refresh() }

        if manager.requiresApproval || manager.statusNote != nil {
            HStack(spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeckPalette.accent)
                Text(manager.statusNote ?? "请在系统设置的「登录项」中允许 AgentDeck。")
                    .font(.system(size: 12))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if manager.requiresApproval {
                    Button("打开登录项", action: manager.openLoginItemsSettings)
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                }
            }
            .padding(10)
            .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }
}

// MARK: - Pane 1: General, Notifications & Updates

struct SettingsGeneralPane: View {
    let store: DeckStore
    @ObservedObject private var preferencesSlice: DeckPreferencesSlice
    @ObservedObject var permissions: DeckPermissionsMonitor
    @ObservedObject var navigation: SettingsNavigationState
    @ObservedObject var loginManager: LaunchAtLoginManager
    @ObservedObject var updater: AppUpdater
    @Binding var appearanceRaw: String
    let openLightingSurface: (LightingStudioSurface) -> Void

    @MainActor
    init(
        store: DeckStore,
        permissions: DeckPermissionsMonitor,
        navigation: SettingsNavigationState,
        loginManager: LaunchAtLoginManager,
        updater: AppUpdater,
        appearanceRaw: Binding<String>,
        openLightingSurface: @escaping (LightingStudioSurface) -> Void = { _ in }
    ) {
        self.store = store
        self.preferencesSlice = store.preferencesSlice
        self.permissions = permissions
        self.navigation = navigation
        self.loginManager = loginManager
        self.updater = updater
        self._appearanceRaw = appearanceRaw
        self.openLightingSurface = openLightingSurface
    }

    private var preferences: DeckPreferences {
        preferencesSlice.preferences
    }

    private var appearance: DeckAppearance {
        DeckAppearance(rawValue: appearanceRaw) ?? .system
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            StudioSectionCard(
                "外观",
                icon: "paintbrush.fill"
            ) {
                HStack(spacing: 10) {
                    ForEach(DeckAppearance.allCases) { mode in
                        appearanceOptionCard(mode)
                    }
                }
            }
            .settingsSearchHighlight(["appearance"], highlightedID: navigation.highlightedEntryID)

            StudioSectionCard(
                "菜单栏与屏幕灯带",
                subtitle: "菜单栏图标与屏幕顶部灯带相互独立，可同时启用或单独开启。",
                icon: "menubar.rectangle"
            ) {
                SettingsMenuBarStyleSectionContent(
                    surface: store.dashboardSurface,
                    menuBarIconEnabled: preferences.menuBarIconEnabled,
                    menuBarStyle: preferences.menuBarStyle,
                    menuBarLightEnabled: preferences.menuBarLightEnabled,
                    menuBarLightDisplayTarget: preferences.menuBarLightDisplayTarget,
                    menuBarLighting: preferences.menuBarLighting,
                    onToggleIcon: { enabled in
                        if store.edit(.menuBarIconEnabled(enabled)) {
                            navigation.showNotice(enabled ? "已开启菜单栏图标" : "已隐藏菜单栏图标，并在程序坞显示")
                        }
                    },
                    onSelectStyle: { style in
                        _ = store.edit(.menuBarStyle(style))
                    },
                    onToggleLightBar: { enabled in
                        if store.edit(.menuBarLightEnabled(enabled)) {
                            navigation.showNotice(enabled ? "已开启 Mac 顶部灯带" : "已关闭 Mac 顶部灯带")
                        }
                    },
                    onConfigureLightBar: {
                        openLightingSurface(.macMenuBar)
                    }
                )
            }
            .settingsSearchHighlight(["menubar-style"], highlightedID: navigation.highlightedEntryID)

            StudioSectionCard(
                "启动",
                icon: "power.circle.fill"
            ) {
                VStack(alignment: .leading, spacing: 11) {
                    StudioToggleRow(
                        title: "启动时打开控制台",
                        subtitle: preferences.menuBarIconEnabled
                            ? "关闭此选项后，启动时只显示菜单栏图标。"
                            : "关闭此选项后，启动时在后台运行，可通过程序坞或快捷键打开控制台。",
                        isOn: Binding(
                            get: { preferences.openWindowOnLaunch },
                            set: { value in
                                if store.edit(.openWindowOnLaunch(value)) {
                                    navigation.showNotice(value ? "已设为启动时打开控制台" : "启动时不自动打开控制台")
                                }
                            }
                        )
                    )

                    StudioDivider()

                    LaunchAtLoginControls(manager: loginManager)
                }
            }
            .settingsSearchHighlight(["launch-window", "login-item"], highlightedID: navigation.highlightedEntryID)

            notificationsCard
                .settingsSearchHighlight(["notifications"], highlightedID: navigation.highlightedEntryID)

            softwareUpdatesCard
                .settingsSearchHighlight(["software-updates"], highlightedID: navigation.highlightedEntryID)
        }
    }

    private var notificationsCard: some View {
        StudioSectionCard(
            "系统通知",
            icon: "bell.badge.fill",
            trailing: {
                if preferences.notifications && permissions.snapshot.notifications.isGranted {
                    Button("测试通知") {
                        permissions.sendTestNotification { feedback in
                            navigation.showNotice(feedback)
                        }
                    }
                    .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 10) {
                StudioToggleRow(
                    title: "接收会话通知",
                    subtitle: "在需要回复、完成或异常时提醒。通知不含会话标题。",
                    isOn: Binding(
                        get: { preferences.notifications },
                        set: { value in store.edit(.notifications(value)) }
                    )
                )

                if preferences.notifications && !permissions.snapshot.notifications.isGranted {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DeckPalette.signalAmber)
                        Text("请允许 AgentDeck 发送通知。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DeckPalette.textSecondary)
                        Spacer()
                        Button("前往授权") {
                            navigation.navigate(to: .permissions, highlight: "perm-notifications")
                        }
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                    }
                    .padding(10)
                    .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.75))
                }
            }
        }
    }

    private var softwareUpdatesCard: some View {
        StudioSectionCard(
            "软件更新",
            subtitle: "当前版本 v\(updater.currentVersion.description)（build \(updater.currentBuildNumber)）· GitHub Releases",
            icon: "arrow.down.circle.fill"
        ) {
            VStack(alignment: .leading, spacing: 11) {
                StudioToggleRow(
                    title: "自动检查更新",
                    subtitle: "启动后与后台定期检查 GitHub Releases 新版本。",
                    isOn: Binding(
                        get: { preferences.autoCheckUpdates },
                        set: { value in
                            if store.edit(.autoCheckUpdates(value)) {
                                navigation.showNotice(value ? "已开启自动检查更新" : "已关闭自动检查更新")
                            }
                        }
                    )
                )

                StudioDivider()

                updateStatusContent

                HStack(spacing: 8) {
                    if case .available(let update) = updater.state {
                        if update.canInstallAutomatically {
                            Button {
                                Task { await updater.downloadAndInstallUpdate() }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.down.to.line")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text("下载并更新到 v\(update.version.description)")
                                }
                            }
                            .buttonStyle(DeckProminentButtonStyle(compact: true))
                        } else {
                            Button("前往 GitHub 下载") {
                                updater.openReleasePage()
                            }
                            .buttonStyle(DeckProminentButtonStyle(compact: true))
                        }

                        if updater.skippedVersion != update.version.description {
                            Button("跳过此版本") {
                                updater.skipAvailableVersion()
                                navigation.showNotice("已忽略 v\(update.version.description) 提醒")
                            }
                            .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                        }
                    } else {
                        Button {
                            Task { await updater.checkForUpdates(manual: true) }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text(updater.state == .checking ? "正在检查…" : "检查更新")
                            }
                        }
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                        .disabled(updater.isBusy)
                    }

                    Spacer(minLength: 4)

                    Button("发行说明") {
                        updater.openReleasePage()
                    }
                    .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                }
            }
        }
    }

    @ViewBuilder
    private var updateStatusContent: some View {
        switch updater.state {
        case .idle:
            HStack(spacing: 6) {
                Text(updater.lastCheckedAt.map { "上次检查：\($0.formatted(date: .abbreviated, time: .shortened))" } ?? "尚未检查更新。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeckPalette.textSecondary)
                Spacer(minLength: 4)
            }

        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在连接 GitHub Releases 检查最新版本…")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeckPalette.textSecondary)
            }

        case .upToDate(let checkedAt, _):
            HStack(spacing: 7) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(DeckPalette.signalGreen)
                Text("已是最新版本（\(checkedAt.formatted(date: .abbreviated, time: .shortened))）")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeckPalette.textSecondary)
            }

        case .available(let update):
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(DeckPalette.signalGreen)
                        .frame(width: 6, height: 6)
                    Text("发现新版本 \(update.tagName)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DeckPalette.textPrimary)
                    if let size = update.formattedSize {
                        Text(size)
                            .font(.system(size: DeckTypography.minimumMetadataSize, design: .monospaced))
                            .foregroundStyle(DeckPalette.textTertiary)
                    }
                    Spacer(minLength: 4)
                    if let published = update.publishedAt {
                        Text(published.formatted(date: .abbreviated, time: .omitted))
                            .font(.system(size: DeckTypography.minimumMetadataSize))
                            .foregroundStyle(DeckPalette.textTertiary)
                    }
                }
                if !update.notes.isEmpty {
                    ScrollView {
                        Text(update.notes)
                            .font(.system(size: 11))
                            .foregroundStyle(DeckPalette.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 96)
                }
                if !update.canInstallAutomatically {
                    Text("该版本未附带适配当前架构或 SHA-256 校验包，请点击下方按钮前往 GitHub 手动下载。")
                        .font(.system(size: DeckTypography.minimumMetadataSize))
                        .foregroundStyle(DeckPalette.signalAmber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DeckPalette.signalGreen.opacity(0.35), lineWidth: 0.9))

        case .downloading(let update, let progress):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("正在下载 AgentDeck \(update.tagName)…")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DeckPalette.textPrimary)
                    Spacer()
                    if let progress {
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(DeckPalette.textSecondary)
                    }
                }
                if let progress {
                    ProgressView(value: progress, total: 1.0)
                        .progressViewStyle(.linear)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(10)
            .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

        case .verifying(let update):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在校验 \(update.tagName) 的 SHA-256 与代码签名…")
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeckPalette.textSecondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

        case .installing(let update):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在替换为 \(update.tagName) 并重启 AgentDeck…")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(DeckPalette.textPrimary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

        case .failed(let message, _):
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(DeckPalette.signalAmber)
                    .padding(.top, 1)
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
            }
            .padding(10)
            .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }

    private func appearanceOptionCard(_ mode: DeckAppearance) -> some View {
        let selected = appearance == mode
        return SelectableOptionCard(
            selected: selected,
            cornerRadius: 11,
            horizontalPadding: 8,
            verticalPadding: 8
        ) {
            appearanceRaw = mode.rawValue
        } content: {
            VStack(alignment: .leading, spacing: 7) {
                ZStack {
                    switch mode {
                    case .light:
                        appearanceThumbnail(dark: false)
                    case .dark:
                        appearanceThumbnail(dark: true)
                    case .system:
                        GeometryReader { geo in
                            HStack(spacing: 0) {
                                appearanceThumbnail(dark: false)
                                    .frame(width: geo.size.width * 0.5)
                                    .clipped()
                                appearanceThumbnail(dark: true)
                                    .frame(width: geo.size.width * 0.5)
                                    .clipped()
                            }
                        }
                    }
                }
                .frame(height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .strokeBorder(selected ? DeckPalette.accent : DeckPalette.borderStrong, lineWidth: selected ? 1.5 : 0.8)
                )

                HStack(spacing: 5) {
                    Image(systemName: mode.icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(selected ? DeckPalette.accent : DeckPalette.textSecondary)
                    Text(mode.title)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(DeckPalette.textPrimary)
                    Spacer()
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(DeckPalette.accent)
                    }
                }
            }
        }
    }

    private func appearanceThumbnail(dark: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            Color(dark ? NSColor(srgbRed: 0.13, green: 0.13, blue: 0.145, alpha: 1) : NSColor(srgbRed: 0.95, green: 0.95, blue: 0.96, alpha: 1))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 3) {
                    Circle().fill(dark ? Color.white.opacity(0.24) : Color.black.opacity(0.18)).frame(width: 4, height: 4)
                    Circle().fill(dark ? Color.white.opacity(0.24) : Color.black.opacity(0.18)).frame(width: 4, height: 4)
                    Circle().fill(dark ? Color.white.opacity(0.24) : Color.black.opacity(0.18)).frame(width: 4, height: 4)
                    Spacer()
                }
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(dark ? Color.white.opacity(0.10) : Color.white)
                        .frame(height: 18)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(dark ? Color.white.opacity(0.16) : Color.black.opacity(0.08))
                        .frame(height: 18)
                }
            }
            .padding(6)
        }
    }
}

private struct SettingsMenuBarStyleSectionContent: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var surface: DashboardSurfaceModel
    let menuBarIconEnabled: Bool
    let menuBarStyle: MenuBarDisplayStyle
    let menuBarLightEnabled: Bool
    let menuBarLightDisplayTarget: ScreenLightDisplayTarget
    let menuBarLighting: AmbientLightingConfig
    let onToggleIcon: (Bool) -> Void
    let onSelectStyle: (MenuBarDisplayStyle) -> Void
    let onToggleLightBar: (Bool) -> Void
    let onConfigureLightBar: () -> Void

    var body: some View {
        let status = MenuBarStatusSignature(snapshot: surface.snapshot)
        VStack(alignment: .leading, spacing: 11) {
            StudioToggleRow(
                title: "显示菜单栏图标",
                subtitle: menuBarIconEnabled
                    ? "在 macOS 菜单栏显示状态图标与快捷浮窗。"
                    : "已隐藏菜单栏图标，并在程序坞中显示以便随时打开控制台。",
                isOn: Binding(
                    get: { menuBarIconEnabled },
                    set: { onToggleIcon($0) }
                )
            )

            if menuBarIconEnabled {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(MenuBarDisplayStyle.allCases) { style in
                        menuBarStyleCard(style, status: status)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            StudioDivider()

            StudioToggleRow(
                title: "启用 Mac 顶部灯带",
                subtitle: "在屏幕顶部菜单栏后方显示会话状态光效，无需开启菜单栏图标也可独立使用。",
                isOn: Binding(
                    get: { menuBarLightEnabled },
                    set: { onToggleLightBar($0) }
                )
            )

            HStack(spacing: 8) {
                Text(lightBarHint(status))
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeckPalette.textSecondary)
                Spacer(minLength: 4)
                Button("配置灯带与屏幕…", action: onConfigureLightBar)
                    .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                    .help("在主窗口灯光工作室中配置 Mac 顶部灯带")
            }
        }
    }

    private func lightBarHint(_ status: MenuBarStatusSignature) -> String {
        if !menuBarLightEnabled {
            return "开启后可单独配置亮度、颜色、动效及多显示器展示范围。"
        }
        if reduceTransparency { return "系统已开启「降低透明度」，屏幕顶部灯带暂不可用。" }
        if status.indicator.count > 0 && status.lightBar == nil {
            return "当前状态的顶部灯带已关闭。"
        }
        let targetText: String
        switch menuBarLightDisplayTarget.mode {
        case .all:
            targetText = "所有屏幕"
        case .specific:
            let count = menuBarLightDisplayTarget.displayIDs.count
            targetText = count > 0 ? "已指定 \(count) 个屏幕" : "未选择屏幕"
        }
        return "展示范围：\(targetText) · 随会话状态变色，独立于 MADE90 键盘。"
    }

    private func menuBarStyleCard(_ style: MenuBarDisplayStyle, status: MenuBarStatusSignature) -> some View {
        let selected = menuBarStyle == style
        let (tone, count) = status.indicator
        let previewTone: MenuBarSemanticTone = count > 0 ? tone : .running
        let previewLight = MenuBarLight(tone: previewTone, lighting: menuBarLighting)
        let tint = Color(deckHex: previewLight?.rule.color ?? "2484FF")

        return SelectableOptionCard(
            selected: selected,
            cornerRadius: 11,
            horizontalPadding: 8.5,
            verticalPadding: 8.5,
            expandHeight: true
        ) {
            onSelectStyle(style)
        } content: {
            VStack(alignment: .leading, spacing: 7) {
                // Realistic mini macOS Menu Bar slice preview
                HStack(spacing: 5) {
                    Spacer(minLength: 0)
                    HStack(spacing: 3) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: previewTone == .error || previewTone == .waiting ? "command.square.fill" : "command.square")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(DeckPalette.textPrimary)
                            if style.showsDot {
                                Circle()
                                    .fill(Color(nsColor: previewTone.dotColor ?? .systemBlue))
                                    .frame(width: 4.8, height: 4.8)
                                    .offset(x: 2, y: -1.5)
                            }
                        }
                        if style.showsCount {
                            Text(count > 0 ? "\(count)" : "2")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(DeckPalette.textPrimary)
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(DeckPalette.surface)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(DeckPalette.borderStrong, lineWidth: 0.7))

                    Text("19:42")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(DeckPalette.textSecondary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6.5)
                .background {
                    ZStack {
                        scheme == .dark ? Color.black.opacity(0.35) : Color.black.opacity(0.055)
                        if menuBarLightEnabled {
                            LinearGradient(
                                colors: [tint.opacity(0.94), tint.opacity(0.45), tint.opacity(0.08)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .mask(
                                LinearGradient(
                                    colors: [.white.opacity(0.3), .white, .white.opacity(0.3)],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(style.title)
                            .font(.system(size: 12, weight: selected ? .semibold : .medium))
                            .foregroundStyle(DeckPalette.textPrimary)
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(DeckPalette.accent)
                        }
                    }
                    Text(style.subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }
        }
        .accessibilityLabel(style.title)
        .accessibilityHint(style.subtitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
