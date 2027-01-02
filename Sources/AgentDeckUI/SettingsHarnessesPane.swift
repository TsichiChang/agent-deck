import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import SwiftUI

// MARK: - Pane 2: Managed Setup, Per-Launch Plugins & T3 Host Integration

struct SettingsHarnessesPane: View {
    let store: DeckStore
    @ObservedObject private var preferencesSlice: DeckPreferencesSlice
    @ObservedObject private var onboardingSlice: HarnessOnboardingSlice
    @ObservedObject var navigation: SettingsNavigationState
    @ObservedObject var harnessOnboarding: HarnessOnboardingController

    @MainActor
    init(
        store: DeckStore,
        navigation: SettingsNavigationState,
        harnessOnboarding: HarnessOnboardingController
    ) {
        self.store = store
        self.preferencesSlice = store.preferencesSlice
        self.onboardingSlice = store.onboardingSlice
        self.navigation = navigation
        self.harnessOnboarding = harnessOnboarding
    }

    private var effectiveProjection: HarnessOnboardingProjection {
        let controllerProjection = harnessOnboarding.projection
        let storeProjection = onboardingSlice.projection
        if controllerProjection.hasInspectionReport,
           controllerProjection.isMonitorConnected == storeProjection.isMonitorConnected,
           controllerProjection.activeCountsByHarness == storeProjection.activeCountsByHarness {
            return controllerProjection
        }
        return HarnessOnboardingProjection.build(
            report: harnessOnboarding.report,
            pendingRestartHarnesses: harnessOnboarding.pendingRestartHarnesses,
            snapshot: store.surfaceSnapshot,
            harnessCatalog: harnessOnboarding.harnessCatalog
        )
    }

    private var previewSheetBinding: Binding<HarnessPreviewConfirmation?> {
        Binding(
            get: { harnessOnboarding.activePreviewConfirmation },
            set: { next in
                if next == nil {
                    harnessOnboarding.dismissPreview()
                }
            }
        )
    }

    var body: some View {
        let projection = effectiveProjection
        let liveSummary = LiveMonitorSourcesSummary.make(from: projection)

        VStack(alignment: .leading, spacing: 14) {
            StudioSectionCard(
                "会话监控",
                subtitle: "点击接入前均会先展示拟改文件路径与备份位置，确认后再写入。",
                icon: "point.3.connected.trianglepath.dotted",
                trailing: {
                    Button("批量接入") {
                        Task { await harnessOnboarding.previewSetup() }
                    }
                    .buttonStyle(DeckProminentButtonStyle(compact: true))
                    .disabled(harnessOnboarding.isBusy)
                }
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    liveMonitorSourcesBar(liveSummary, projection: projection)

                    if let error = harnessOnboarding.errorMessage, harnessOnboarding.activePreviewConfirmation == nil {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.octagon.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(DeckPalette.signalRed)
                            Text(error)
                                .font(.system(size: 11.5))
                                .foregroundStyle(DeckPalette.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                        }
                        .padding(10)
                        .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }

                    if let backupDir = harnessOnboarding.lastBackupDirectory {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "archivebox.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(DeckPalette.signalGreen)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("已备份 \(harnessOnboarding.lastBackups.count) 个文件")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(DeckPalette.textPrimary)
                                Text(backupDir)
                                    .font(.system(size: DeckTypography.minimumMetadataSize, design: .monospaced))
                                    .foregroundStyle(DeckPalette.textSecondary)
                                    .textSelection(.enabled)
                            }
                            Spacer(minLength: 6)
                            Button("在访达中打开") {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: backupDir)
                            }
                            .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                        }
                        .padding(10)
                        .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9.5, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.75))
                    }

                    if let report = harnessOnboarding.report {
                        VStack(spacing: 9) {
                            ForEach(report.harnesses) { item in
                                harnessStatusRow(
                                    item,
                                    liveStatus: projection.status(for: item.harness),
                                    runtime: report.repo.repoDir
                                )
                            }
                        }

                        if report.harnesses.contains(where: \.hasManagedConfig) {
                            HStack {
                                Text("移除接入时会保留你的自定义配置，并在修改前预览确认。")
                                    .font(.system(size: 11))
                                    .foregroundStyle(DeckPalette.textTertiary)
                                Spacer()
                                Button("移除全部接入") {
                                    Task { await harnessOnboarding.previewUninstall() }
                                }
                                .buttonStyle(DeckSecondaryButtonStyle(compact: true, destructive: true))
                                .disabled(harnessOnboarding.isBusy)
                            }
                            .padding(.top, 2)
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在检查接入状态…")
                                .font(.system(size: 12))
                                .foregroundStyle(DeckPalette.textSecondary)
                        }
                        .padding(.vertical, 12)
                    }
                }
            }
            .settingsSearchHighlight([SettingsSearchID.harnessOnboarding], highlightedID: navigation.highlightedEntryID)

            if let report = harnessOnboarding.report {
                ForEach(harnessOnboarding.harnessCatalog.definitions) { definition in
                    if !report.harnesses.contains(where: { $0.harness == definition.id }),
                       let command = definition.launchCommand(runtime: report.repo.repoDir) {
                        pluginCard(definition, command: command)
                    }
                }
            }
            t3HostIntegrationCard
        }
        .sheet(item: previewSheetBinding) { confirmation in
            HarnessSetupPreviewSheet(
                confirmation: confirmation,
                catalog: harnessOnboarding.harnessCatalog,
                isBusy: harnessOnboarding.isBusy,
                errorMessage: harnessOnboarding.errorMessage,
                onCancel: { harnessOnboarding.dismissPreview() },
                onConfirm: {
                    Task {
                        let isUninstall = confirmation.isUninstall
                        let hadRestartTargets = !confirmation.restartRequiredHarnesses.isEmpty
                        let succeeded = await harnessOnboarding.confirmActivePreview()
                        if succeeded {
                            if isUninstall {
                                navigation.showNotice("已移除接入配置")
                            } else if hadRestartTargets {
                                navigation.showNotice("已写入接入配置，请重启对应 Host 后生效")
                            } else {
                                navigation.showNotice("已写入接入配置")
                            }
                        }
                    }
                }
            )
        }
        .task {
            if harnessOnboarding.report == nil {
                await harnessOnboarding.refresh()
            }
        }
    }

    private func liveMonitorSourcesBar(
        _ summary: LiveMonitorSourcesSummary,
        projection: HarnessOnboardingProjection
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                QuietStatusLabel(
                    title: summary.headline,
                    dotColor: summary.isConnected ? DeckPalette.signalGreen : DeckPalette.signalAmber,
                    textColor: DeckPalette.textPrimary
                )
                Spacer(minLength: 8)
                if let ratioLabel = summary.detectedRatioLabel {
                    Text(ratioLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(
                            projection.hasUnconfiguredLocalHarnesses
                                ? DeckPalette.signalAmber
                                : DeckPalette.signalGreen
                        )
                }
            }

            if !summary.sources.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(summary.sources) { source in
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(DeckPalette.signalGreen)
                                    .frame(width: 5.5, height: 5.5)
                                Text(source.shortLabel)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(DeckPalette.textPrimary)
                                Text("\(source.sessionCount)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(DeckPalette.textSecondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(DeckPalette.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(DeckPalette.border, lineWidth: 0.75))
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9.5, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.75))
    }

    private func pluginCard(_ definition: HarnessDefinition, command: String) -> some View {
        StudioSectionCard(
            "\(definition.displayName) · 只读插件",
            subtitle: "在项目目录中运行下方命令，仅本次启动生效。批量接入不会修改此工具的配置。",
            icon: "puzzlepiece.extension",
            trailing: {
                Button("复制启动命令") {
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(command, forType: .string) {
                        navigation.showNotice("已复制 \(harnessOnboarding.harnessCatalog.shortLabel(for: definition.id)) 启动命令")
                    }
                }
                .buttonStyle(DeckSecondaryButtonStyle(compact: true))
            }
        ) {
            Text(command)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var t3HostIntegrationCard: some View {
        let detected = preferencesSlice.t3Availability
        let isAuto = (preferencesSlice.preferences.t3IntegrationEnabled == nil)

        return StudioSectionCard(
            "T3 集成",
            subtitle: "只读观测会话状态与已读回执，支持深链跳转与可选 ⌘1–9 侧边栏快切。",
            icon: "macwindow.badge.plus",
            trailing: {
                HStack(spacing: 6) {
                    if !isAuto {
                        Button("恢复自动检测") {
                            if store.edit(.t3IntegrationEnabled(nil)) {
                                navigation.showNotice("已恢复自动检测 T3")
                            }
                        }
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                    }
                    Button("重新检测") {
                        Task {
                            await store.refreshT3AvailabilityAsync()
                            navigation.showNotice(preferencesSlice.t3Availability.isAvailable ? "已检测到 T3" : "未检测到 T3")
                        }
                    }
                    .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 11) {
                StudioToggleRow(
                    title: "启用 T3 集成",
                    subtitle: isAuto
                        ? (detected.isAvailable ? "已检测到 T3，自动开启。" : "未检测到 T3，可手动开启。")
                        : (preferencesSlice.isT3Enabled ? "已手动开启。" : "已手动关闭 T3 集成。"),
                    isOn: Binding(
                        get: { preferencesSlice.isT3Enabled },
                        set: { value in
                            if store.edit(.t3IntegrationEnabled(value)) {
                                navigation.showNotice(value ? "已开启 T3 集成" : "已关闭 T3 集成")
                            }
                        }
                    )
                )

                StudioDivider()

                HStack(spacing: 12) {
                    QuietStatusLabel(
                        title: detected.hasCLI ? "命令行可用" : "未找到命令行工具",
                        dotColor: detected.hasCLI ? DeckPalette.signalGreen : DeckPalette.textTertiary,
                        textColor: DeckPalette.textSecondary
                    )
                    QuietStatusLabel(
                        title: detected.hasAppBundle ? "应用已安装" : "未找到应用",
                        dotColor: detected.hasAppBundle ? DeckPalette.signalGreen : DeckPalette.textTertiary,
                        textColor: DeckPalette.textSecondary
                    )
                    QuietStatusLabel(
                        title: detected.hasUserdata ? "会话数据可用" : "未找到会话数据",
                        dotColor: detected.hasUserdata ? DeckPalette.signalGreen : DeckPalette.textTertiary,
                        textColor: DeckPalette.textSecondary
                    )
                    Spacer()
                }
            }
        }
        .settingsSearchHighlight([SettingsSearchID.t3HostIntegration], highlightedID: navigation.highlightedEntryID)
    }

    private func harnessStatusColor(_ status: HarnessHealthStatus) -> Color {
        switch status {
        case .installed: DeckPalette.signalGreen
        case .notInstalled: DeckPalette.textTertiary
        case .outdated, .partial: DeckPalette.signalAmber
        case .conflict, .invalidConfig: DeckPalette.signalRed
        }
    }

    private func harnessStatusRow(
        _ item: HarnessInspection,
        liveStatus: HarnessLiveStatus?,
        runtime: String
    ) -> some View {
        let color = item.needsPairing ? DeckPalette.signalAmber : harnessStatusColor(item.status)
        let presentation = HarnessRowPresentation.make(
            inspection: item,
            liveStatus: liveStatus,
            catalog: harnessOnboarding.harnessCatalog
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(harnessOnboarding.harnessCatalog.displayName(for: item.harness))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(DeckPalette.textPrimary)

                        QuietStatusLabel(
                            title: item.needsPairing ? "待配对" : item.status.title,
                            dotColor: color,
                            textColor: item.status == .notInstalled ? DeckPalette.textSecondary : color
                        )

                        if presentation.showsPersistentRestartReminder {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text("需重启生效")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(DeckPalette.signalAmber)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(DeckPalette.signalAmber.opacity(0.14), in: Capsule())
                        } else if let liveHeartbeatBadge = presentation.liveHeartbeatBadgeTitle {
                            QuietStatusLabel(
                                title: liveHeartbeatBadge,
                                dotColor: DeckPalette.signalGreen,
                                textColor: DeckPalette.signalGreen
                            )
                        }
                    }
                    if let detectionMessage = presentation.detectionMessage {
                        Text(detectionMessage)
                            .font(.system(size: DeckTypography.minimumMetadataSize))
                            .foregroundStyle(DeckPalette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if let actionTitle = presentation.primaryActionTitle {
                        Button(actionTitle) {
                            Task { await harnessOnboarding.previewSetup(for: [item.harness]) }
                        }
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                        .disabled(
                            harnessOnboarding.isBusy
                                || item.status == .invalidConfig
                                || (item.status == .conflict && item.files.allSatisfy { $0.status == .conflict })
                        )
                    }

                    if item.hasManagedConfig {
                        Button("移除接入") {
                            Task { await harnessOnboarding.previewUninstall(for: [item.harness]) }
                        }
                        .buttonStyle(DeckSecondaryButtonStyle(compact: true, destructive: true))
                        .disabled(harnessOnboarding.isBusy)
                    }
                }
            }

            if presentation.showsPersistentRestartReminder,
               let reminderTitle = presentation.restartReminderTitle,
               let reminderBody = presentation.restartReminderBody {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(DeckPalette.signalAmber)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(reminderTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(DeckPalette.textPrimary)
                        Text(reminderBody)
                            .font(.system(size: 11))
                            .foregroundStyle(DeckPalette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("监控首次捕获到该工具的活跃会话后将自动转为已连通状态。")
                            .font(.system(size: 11))
                            .foregroundStyle(DeckPalette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(9)
                .background(DeckPalette.signalAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8.5, style: .continuous).strokeBorder(DeckPalette.signalAmber.opacity(0.32), lineWidth: 0.75))
            } else if let hint = item.harness.definition(in: harnessOnboarding.harnessCatalog)?.setupHint {
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(item.files, id: \.path) { file in
                if let reason = file.reason {
                    Text("\(URL(fileURLWithPath: file.path).lastPathComponent) · \(reason)")
                        .font(.system(size: 11))
                        .foregroundStyle(DeckPalette.signalRed)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if item.executablePath != nil || !item.files.isEmpty {
                DisclosureGroup("配置详情") {
                    VStack(alignment: .leading, spacing: 4) {
                        if let path = item.executablePath {
                            Text("命令行工具  \(path)")
                        }
                        ForEach(item.files, id: \.path) { file in
                            Text("\(file.role)  \(file.path)")
                        }
                        if item.status == .notInstalled,
                           let command = item.harness.definition(in: harnessOnboarding.harnessCatalog)?.launchCommand(runtime: runtime) {
                            Button("复制仅本次生效的启动命令") {
                                NSPasteboard.general.clearContents()
                                if NSPasteboard.general.setString(command, forType: .string) {
                                    navigation.showNotice("已复制 \(harnessOnboarding.harnessCatalog.shortLabel(for: item.harness)) 临时启动命令")
                                }
                            }
                            .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                        }
                    }
                    .font(.system(size: DeckTypography.minimumMetadataSize, design: .monospaced))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.system(size: 11))
            }

            ForEach(item.manualGuidance, id: \.self) { guidance in
                Text(guidance)
                    .font(.system(size: DeckTypography.minimumMetadataSize))
                    .foregroundStyle(DeckPalette.signalAmber)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(11)
        .background(DeckPalette.surfaceRecessed.opacity(0.65), in: RoundedRectangle(cornerRadius: 10.5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10.5, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.8))
    }
}
