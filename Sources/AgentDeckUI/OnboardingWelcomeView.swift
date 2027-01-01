import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

package struct OnboardingWelcomeView: View {
    @ObservedObject private var coordinator: OnboardingCoordinator
    @ObservedObject private var harnesses: HarnessOnboardingController
    @Environment(\.colorScheme) private var scheme

    package init(coordinator: OnboardingCoordinator) {
        self.coordinator = coordinator
        self.harnesses = coordinator.harnesses
    }

    package var body: some View {
        if let step = coordinator.welcomeStep {
            VStack(alignment: .leading, spacing: 16) {
                header(step)
                ViewThatFits(in: .vertical) {
                    content(step).fixedSize(horizontal: false, vertical: true)
                    ScrollView { content(step).padding(4) }
                }
                StudioDivider()
                navigation(step)
            }
            .font(.system(size: 13))
            .foregroundStyle(DeckPalette.textPrimary)
            .padding(.horizontal, 30)
            .padding(.vertical, 24)
            .frame(width: 636)
            .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(SpecularRimBorder(cornerRadius: 24))
            .shadow(color: DeckPalette.cardShadow(for: scheme), radius: 20, y: 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                LinearGradient(
                    colors: [DeckPalette.cobalt.opacity(0.10), .clear, DeckPalette.azure.opacity(0.12)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                .background(DeckPalette.canvas)
                .ignoresSafeArea()
            }
            .task(id: step) {
                guard step == .lighting else { return }
                // The lighting adapter is idle until the user opts in. Probe only while this step is visible.
                while !Task.isCancelled {
                    coordinator.refreshKeyboard()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            .sheet(item: Binding(
                get: { coordinator.setupPreview },
                set: { if $0 == nil { coordinator.dismissSetupPreview() } }
            )) { confirmation in
                HarnessSetupPreviewSheet(
                    confirmation: confirmation,
                    catalog: harnesses.harnessCatalog,
                    isBusy: harnesses.isBusy,
                    errorMessage: harnesses.errorMessage,
                    onCancel: coordinator.dismissSetupPreview,
                    onConfirm: { Task { await coordinator.confirmSetup(confirmation) } }
                )
            }
        }
    }

    private func header(_ step: OnboardingCoordinator.Step) -> some View {
        HStack(spacing: 10) {
            BrandEmblem(size: 48)
                .padding(.leading, -5)
            Text("欢迎使用 AgentDeck")
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .accessibilityIdentifier(DeckAccessibilityID.onboardingTitle)
            Spacer()
            Text("第 \(step.rawValue) 步，共 3 步")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DeckPalette.textSecondary)
            HStack(spacing: 4) {
                ForEach(OnboardingCoordinator.Step.allCases, id: \.rawValue) { item in
                    Capsule()
                        .fill(item.rawValue <= step.rawValue ? DeckPalette.accent : DeckPalette.border)
                        .frame(width: 24, height: 5)
                }
            }
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func content(_ step: OnboardingCoordinator.Step) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            switch step {
            case .harnesses:
                discovery
            case .lighting:
                lighting
            case .installation:
                installation
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var discovery: some View {
        if let message = coordinator.monitorPhase.progressMessage {
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text(message)
            }
            .frame(maxWidth: .infinity, minHeight: 130)
        } else if let message = coordinator.monitorPhase.retryReason {
            Text("暂时无法完成初始化").font(.title2.bold())
            Text(message).foregroundStyle(DeckPalette.textSecondary)
        } else {
            detectedTools
        }
    }

    @ViewBuilder
    private var detectedTools: some View {
        let projection = coordinator.projection
        let choices = projection.unconfiguredHarnesses
        // Leave room for rescanning. A long list uses a single multi-selection menu.
        let useMenu = choices.count > 3
        HStack {
            Text(projection.detectedCount == 0 ? "未检测到需要接入的本机工具" : "选择要接入的工具")
                .font(.system(size: 23, weight: .bold))
            Spacer()
            if useMenu {
                Text("已选 \(coordinator.selectedHarnesses.count) 项")
                    .foregroundStyle(DeckPalette.textSecondary)
                Menu("更改选择") {
                    ForEach(choices.prefix(3)) { selection($0) }
                    Menu("更多工具") {
                        ForEach(choices.dropFirst(3)) { selection($0) }
                    }
                }
                .fixedSize()
                .disabled(harnesses.isBusy)
            }
            if harnesses.isBusy {
                ProgressView().controlSize(.small)
            } else {
                Button("重新检测") { Task { await coordinator.refreshDiscovery() } }
                    .buttonStyle(DeckSecondaryButtonStyle(compact: true))
            }
        }
        if projection.hasUnconfiguredLocalHarnesses {
            Label("仅写入只读 Hook 或插件配置，不修改提示词、工具权限或模型行为。", systemImage: "checkmark.shield")
                .foregroundStyle(DeckPalette.textSecondary)
        } else if projection.detectedCount == 0 {
            Text("可以先试试灯带，安装工具后再从控制台接入。")
                .foregroundStyle(DeckPalette.textSecondary)
        }
        VStack(spacing: 0) {
            ForEach(projection.detectedHarnesses.sorted { $0.needsPairing && !$1.needsPairing }) { item in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        if item.isUnconfiguredLocally && !useMenu {
                            selection(item).toggleStyle(.checkbox)
                        } else {
                            Text(item.displayName)
                        }
                        Spacer()
                        status(item)
                    }
                    .frame(minHeight: 36)
                    ForEach(item.manualGuidance, id: \.self) { guidance in
                        Text(guidance)
                            .font(.system(size: 11.5))
                            .foregroundStyle(DeckPalette.signalAmber)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .padding(.bottom, 6)
                    }
                }
                StudioDivider()
            }
            HStack {
                Text("T3 Code")
                Spacer()
                Text(t3Status).foregroundStyle(DeckPalette.textSecondary)
            }
            .frame(minHeight: 36)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 12))
        .disabled(harnesses.isBusy)
        if let error = harnesses.errorMessage {
            Text(error).foregroundStyle(DeckPalette.signalRed)
        } else if let path = harnesses.lastBackupDirectory {
            Text("原配置已备份到 \(path)").textSelection(.enabled)
                .font(.system(size: 12)).foregroundStyle(DeckPalette.textSecondary)
        }
    }

    private func selection(_ item: HarnessLiveStatus) -> some View {
        Toggle(item.displayName, isOn: Binding(
            get: { coordinator.selectedHarnesses.contains(item.harness) },
            set: { coordinator.setSelected(item.harness, $0) }
        ))
    }

    @ViewBuilder
    private func status(_ item: HarnessLiveStatus) -> some View {
        if item.needsPairing {
            Text("待配对").foregroundStyle(DeckPalette.signalAmber)
        } else if item.isPendingHostRestart {
            Text("需重启 · \(harnesses.harnessCatalog.restartGuidance(for: item.harness))")
                .font(.system(size: 12))
                .foregroundStyle(DeckPalette.signalAmber)
                .fixedSize(horizontal: false, vertical: true)
        } else if item.inspectionStatus == .conflict || item.inspectionStatus == .invalidConfig {
            Text(item.inspectionStatus.title).foregroundStyle(DeckPalette.signalRed)
        } else if item.isUnconfiguredLocally {
            if coordinator.selectedHarnesses.contains(item.harness) {
                Label("待接入", systemImage: "checkmark").foregroundStyle(DeckPalette.accent)
            } else {
                Text("暂不接入").foregroundStyle(DeckPalette.textSecondary)
            }
        } else {
            Text(item.hasLiveHeartbeat ? "已连通 · \(item.activeSessionCount) 个活跃会话" : "已接入")
                .foregroundStyle(DeckPalette.signalGreen)
        }
    }

    private var t3Status: String {
        guard coordinator.t3Availability.isAvailable else { return "未检测到" }
        return coordinator.isT3Enabled ? "已自动接入" : "已检测到，集成已关闭"
    }

    @ViewBuilder
    private var lighting: some View {
        Text("抬眼就能看到会话状态")
            .font(.system(size: 23, weight: .bold))
        if let guidance = coordinator.transparencyGuidance {
            Text(guidance).foregroundStyle(DeckPalette.textSecondary)
            HStack(spacing: 12) {
                Button("使用菜单栏光点") { coordinator.chooseReminder(.menuBarDot) }
                Button("暂不设置提醒") { coordinator.chooseReminder(.skip) }
                if coordinator.reminderChoice == .menuBarDot, coordinator.menuBarStyle?.showsDot == true {
                    Label("已使用光点", systemImage: "checkmark")
                } else if coordinator.reminderChoice == .skip {
                    Text("已跳过")
                }
            }
            .buttonStyle(DeckSecondaryButtonStyle())
        } else {
            Text("灯带贴着屏幕顶边显示，隐藏菜单栏也能看到。点「试灯」可在选中屏幕上同步试灯 3 秒。「设置 → 灯光 → Mac 顶部灯带」中的规则播放按钮只在窗口内预览。")
                .foregroundStyle(DeckPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            DeckPalette.surfaceRecessed
                .frame(height: 44)
                .overlay(alignment: .top) {
                    LinearGradient(colors: [DeckPalette.azure.opacity(0.8), .clear],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: CGFloat(ScreenLightHeight.standard))
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DeckPalette.border))
                .accessibilityHidden(true)
            HStack(spacing: 18) {
                StudioToggleRow(
                    title: "Mac 顶部灯带",
                    subtitle: "无需开启灯带就能试灯。试灯结束后，灯带按最新会话状态和设置显示。",
                    isOn: Binding(
                        get: { coordinator.macLightEnabled },
                        set: { coordinator.setLighting(.mac, enabled: $0) }
                    )
                )
                Button("试灯") { coordinator.previewLighting(.mac) }
                    .buttonStyle(DeckSecondaryButtonStyle())
            }
        }
        if coordinator.lightingOptions.contains(.made90) {
            StudioDivider()
            HStack(spacing: 18) {
                StudioToggleRow(
                    title: "同步到 MADE90 键盘",
                    subtitle: coordinator.made90Conflict
                        ? "请拔下 USB 线或 2.4G 接收器，只保留一个连接。"
                        : "开启后可试灯，在「设置 → 灯光 → MADE90 键盘」调整灯效。退出时恢复原厂灯效。",
                    isOn: Binding(
                        get: { coordinator.made90Enabled },
                        set: { coordinator.setLighting(.made90, enabled: $0) }
                    )
                )
                if coordinator.made90Conflict {
                    Button("重新检测", action: coordinator.refreshKeyboard)
                        .buttonStyle(DeckSecondaryButtonStyle())
                } else {
                    Button("键盘试灯") { coordinator.previewLighting(.made90) }
                        .buttonStyle(DeckSecondaryButtonStyle())
                        .disabled(!coordinator.canPreviewKeyboard)
                }
            }
        }
    }

    private var menuBarIllustration: some View {
        HStack(spacing: 14) {
            Image(systemName: "apple.logo")
            Text("访达").fontWeight(.semibold)
            Text("文件")
            Text("编辑")
            Spacer()
            if let style = coordinator.menuBarStyle {
                HStack(spacing: 4) {
                    MenuBarMarkPreview(tone: .running, style: style, height: 18)
                    if style.showsCount { Text("2").monospacedDigit() }
                }
                .fontWeight(.bold)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DeckPalette.accent, lineWidth: 1.5))
            }
            Image(systemName: "wifi")
            Image(systemName: "magnifyingglass")
            Image(systemName: "switch.2")
            Text("9:41").monospacedDigit()
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(LinearGradient(colors: [DeckPalette.azure.opacity(0.25), .clear],
                                   startPoint: .top, endPoint: .bottom))
        .background(DeckPalette.surfaceRecessed)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DeckPalette.border))
        .accessibilityHidden(true)
    }

    private var reopenInstructions: String {
        let prefix = "关闭窗口后，点击菜单栏中的 AgentDeck 图标即可查看会话。"
        switch coordinator.menuBarStyle {
        case .smartCount: return prefix + "\n光点表示当前优先级最高的状态，数字表示处于该状态的会话数量。"
        case .statusDot: return prefix + "光点表示当前优先级最高的会话状态。"
        case .iconOnly: return prefix
        case nil: return "关闭窗口后，AgentDeck 仍在运行。点击程序坞中的 AgentDeck 图标可重新打开控制台。"
        }
    }

    private var installation: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(coordinator.menuBarStyle == nil ? "随时从程序坞打开 AgentDeck" : "随时从菜单栏打开 AgentDeck")
                .font(.system(size: 23, weight: .bold))
            if coordinator.menuBarStyle != nil { menuBarIllustration }
            Text(reopenInstructions)
                .foregroundStyle(DeckPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if coordinator.installation == .relocate {
                VStack(alignment: .leading, spacing: 10) {
                    Label("建议移入「应用程序」", systemImage: "folder")
                        .fontWeight(.semibold)
                    Text("为确保登录自启和自动更新正常，请将 AgentDeck.app 拖入「应用程序」后重新打开。")
                        .foregroundStyle(DeckPalette.textSecondary)
                    HStack {
                        Button("在访达中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([coordinator.bundleURL])
                        }
                        Button("打开应用程序") {
                            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
                        }
                    }
                    .buttonStyle(DeckSecondaryButtonStyle())
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 12))
            }
            if let manager = coordinator.loginManager {
                manager.welcomeLoginControls()
            }
        }
    }

    private func navigation(_ step: OnboardingCoordinator.Step) -> some View {
        HStack(spacing: 12) {
            Button("跳过", action: coordinator.skipWelcome)
                .buttonStyle(DeckSecondaryButtonStyle())
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier(DeckAccessibilityID.onboardingSkipButton)
            Spacer()
            switch step {
            case .harnesses:
                if coordinator.monitorPhase.retryReason != nil {
                    Button("重试") { Task { await coordinator.retry() } }
                        .buttonStyle(DeckProminentButtonStyle())
                } else if coordinator.monitorPhase == .ready {
                    if coordinator.selectedHarnesses.isEmpty {
                        Button("下一步") { coordinator.showStep(.lighting) }
                            .buttonStyle(DeckProminentButtonStyle())
                            .accessibilityIdentifier(DeckAccessibilityID.onboardingNextButton)
                    } else {
                        Button("稍后接入") { coordinator.showStep(.lighting) }
                            .buttonStyle(DeckSecondaryButtonStyle())
                        Button("预览改动") { Task { await coordinator.previewSetup() } }
                            .buttonStyle(DeckProminentButtonStyle())
                            .disabled(harnesses.isBusy)
                    }
                }
            case .lighting:
                Button("上一步") { coordinator.showStep(.harnesses) }
                    .buttonStyle(DeckSecondaryButtonStyle())
                Button("下一步") { coordinator.showStep(.installation) }
                    .buttonStyle(DeckProminentButtonStyle())
                    .accessibilityIdentifier(DeckAccessibilityID.onboardingNextButton)
            case .installation:
                Button("上一步") { coordinator.showStep(.lighting) }
                    .buttonStyle(DeckSecondaryButtonStyle())
                Button("进入控制台", action: coordinator.finishWelcome)
                    .buttonStyle(DeckProminentButtonStyle())
                    .accessibilityIdentifier(DeckAccessibilityID.onboardingFinishButton)
            }
        }
    }
}
