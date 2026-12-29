import AgentDeckRuntime
import SwiftUI

struct DashboardQuickStart: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var coordinator: OnboardingCoordinator

    var body: some View {
        if let message = coordinator.monitorPhase.progressMessage {
            card { progress(message) }
        } else if let reason = coordinator.monitorPhase.retryReason {
            card {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(DeckPalette.signalAmber)
                Text("初始化失败，\(reason)")
                    .lineLimit(2)
                    .help(reason)
                    .textSelection(.enabled)
                Spacer()
                Button("重试") { Task { await coordinator.retry() } }
                    .buttonStyle(DeckSecondaryButtonStyle(compact: true))
            }
        } else {
            VStack(spacing: 0) {
                switch coordinator.quickStart {
                case .pending:
                    card { checklist }
                case .completed:
                    card {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(DeckPalette.signalGreen)
                            .accessibilityHidden(true)
                        Text("快速开始已完成")
                        Spacer()
                    }
                    .transition(.opacity)
                case .hidden:
                    EmptyView()
                }
            }
            .animation(
                reduceMotion || coordinator.welcomeStep != nil ? nil : .easeInOut(duration: 0.2),
                value: coordinator.quickStart == .hidden
            )
        }
    }

    @ViewBuilder
    private var checklist: some View {
        Image(systemName: "checklist")
            .foregroundStyle(DeckPalette.accent)
            .accessibilityHidden(true)
        Text("快速开始")
            .fontWeight(.semibold)
            .fixedSize()
        Text("\(coordinator.completedCount)/\(coordinator.totalCount)")
            .monospacedDigit()
            .foregroundStyle(DeckPalette.textSecondary)
            .fixedSize()
        HStack(spacing: 7) {
            let connect = coordinator.projection.unconfiguredHarnesses.map(\.shortLabel)
            let restart = coordinator.projection.pendingRestartHarnesses.map(\.shortLabel)
            if let first = connect.first {
                action(connect.count == 1 && first.count <= 14 ? "接入 \(first)" : "接入 \(connect.count) 个本机工具", step: .harnesses)
                    .help("预览并接入 " + connect.joined(separator: "、"))
            }
            if let first = restart.first {
                action(restart.count == 1 && first.count <= 14 ? "\(first) 待重启" : "\(restart.count) 个工具待重启", step: .harnesses)
                    .help(coordinator.projection.pendingRestartHarnesses.map {
                        coordinator.harnesses.harnessCatalog.restartGuidance(for: $0.harness)
                    }.joined(separator: "\n"))
            }
            if coordinator.remaining.contains(.lighting) {
                action(coordinator.made90Detected ? "开启灯带或 MADE90" : "开启 Mac 顶部灯带", step: .lighting)
            }
            if coordinator.remaining.contains(.moveToApplications) {
                action("移入应用程序", step: .installation)
            }
        }
        Spacer(minLength: 4)
        DeckIconButton(accessibilityLabel: "不再提示快速开始", action: coordinator.dismissQuickStart) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DeckPalette.textSecondary)
        }
    }

    private func action(_ title: String, step: OnboardingCoordinator.Step) -> some View {
        Button(title) { coordinator.showStep(step) }
            .buttonStyle(DeckSecondaryButtonStyle(compact: true))
            .fixedSize()
    }

    @ViewBuilder
    private func progress(_ message: String) -> some View {
        ProgressView().controlSize(.small)
        Text(message)
        Spacer()
    }

    private func card(@ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 10, content: content)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(DeckPalette.textPrimary)
            .frame(minHeight: 26)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(DeckPalette.border))
            .padding(.horizontal, 16)
            .padding(.top, 12)
    }
}
