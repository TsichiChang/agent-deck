import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

/// Shared lightweight pre-write confirmation dialog reused by batch onboarding,
/// single-row onboarding/uninstall in Settings -> 接入 Agent, and Spec #10 onboarding flows.
package struct HarnessSetupPreviewSheet: View {
    let confirmation: HarnessPreviewConfirmation
    let catalog: HarnessCatalog
    let isBusy: Bool
    let errorMessage: String?
    let onCancel: () -> Void
    let onConfirm: () -> Void

    @State private var expandedFileIDs: Set<String> = []

    package init(
        confirmation: HarnessPreviewConfirmation,
        catalog: HarnessCatalog,
        isBusy: Bool,
        errorMessage: String?,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping () -> Void
    ) {
        self.confirmation = confirmation
        self.catalog = catalog
        self.isBusy = isBusy
        self.errorMessage = errorMessage
        self.onCancel = onCancel
        self.onConfirm = onConfirm
    }

    private var titleText: String {
        if confirmation.isUninstall {
            if confirmation.targetHarnesses.count == 1, let target = confirmation.targetHarnesses.first {
                return "确认移除 \(catalog.displayName(for: target)) 接入"
            }
            return "确认移除全部接入配置"
        }
        if confirmation.targetHarnesses.count == 1, let target = confirmation.targetHarnesses.first {
            return "确认接入 \(catalog.displayName(for: target))"
        }
        return "确认批量接入本地 Agent"
    }

    private var subtitleText: String {
        let count = confirmation.changingFiles.count
        if confirmation.plan.hasErrors {
            if count == 0 { return "存在损坏配置，需先修复后再写入" }
            return "将跳过配置损坏的文件，仅修改其余 \(count) 个文件"
        }
        if confirmation.plan.hasConflicts {
            if count == 0 { return "存在配置冲突，本次不会写入或移除任何文件" }
            return "将跳过配置冲突的文件，仅修改其余 \(count) 个文件"
        }
        if count == 0 {
            return confirmation.isUninstall ? "当前没有需要移除的托管配置" : "所有目标配置已是最新，无需写入"
        }
        return confirmation.isUninstall
            ? "将更新或移除 \(count) 个配置文件，取消不会执行任何改动"
            : "将在 \(count) 个文件中写入只读监控配置，取消不会改动文件"
    }

    private var orderedFiles: [HarnessPlannedFile] {
        let changing = confirmation.plan.files.filter { $0.action == .create || $0.action == .update || $0.action == .delete }
        let unchanged = confirmation.plan.files.filter { $0.action == .noop || $0.action == .skip }
        return changing + unchanged
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            readOnlyBoundaryCard
            backupDirectoryCard
            if !confirmation.restartRequiredHarnesses.isEmpty {
                restartRequiredBanner
            }
            plannedFilesSection
            if let errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(DeckPalette.signalRed)
                        .padding(.top, 1)
                    Text(errorMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DeckPalette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            StudioDivider()

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .buttonStyle(DeckSecondaryButtonStyle())
                    .keyboardShortcut(.cancelAction)
                    .disabled(isBusy)

                Button(action: onConfirm) {
                    HStack(spacing: 6) {
                        if isBusy {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: confirmation.isUninstall ? "trash" : "checkmark.circle.fill")
                                .font(.system(size: 12))
                        }
                        Text(confirmation.isUninstall ? "确认移除" : "确认写入")
                    }
                }
                .buttonStyle(DeckProminentButtonStyle(tint: confirmation.isUninstall ? DeckPalette.signalRedFill : DeckPalette.accentFill))
                .disabled(!confirmation.canConfirm || isBusy)
            }
        }
        .padding(22)
        .frame(width: 540)
        .background(DeckPalette.surface)
    }

    private var headerSection: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(DeckPalette.surfaceRecessed)
                Image(systemName: confirmation.isUninstall ? "trash" : "doc.text.magnifyingglass")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(confirmation.isUninstall ? DeckPalette.signalRed : DeckPalette.accent)
            }
            .frame(width: 38, height: 38)
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.8))

            VStack(alignment: .leading, spacing: 2) {
                Text(titleText)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(DeckPalette.textPrimary)
                Text(subtitleText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeckPalette.textSecondary)
            }
            Spacer()
        }
    }

    private var readOnlyBoundaryCard: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(DeckPalette.signalGreen)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("只读接入边界")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(DeckPalette.textPrimary)
                Text(confirmation.readOnlyBoundaryNote)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9.5, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.8))
    }

    private var backupDirectoryCard: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "archivebox.fill")
                .font(.system(size: 12))
                .foregroundStyle(DeckPalette.accent)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(confirmation.plan.needsBackup ? "自动备份目录（写入前备份已有配置）" : "自动备份目录（覆盖原文件时启用）")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(DeckPalette.textPrimary)
                Text(confirmation.backupDirectory)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(DeckPalette.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9.5, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.8))
    }

    private var restartRequiredBanner: some View {
        let instructions = confirmation.restartRequiredHarnesses
            .map { catalog.restartGuidance(for: $0) }
            .joined(separator: "\n")
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(DeckPalette.signalAmber)
                .padding(.top, 1)
            Text("写入后需重启对应工具并打开会话。\n\(instructions)")
                .font(.system(size: 11.5))
                .foregroundStyle(DeckPalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(DeckPalette.signalAmber.opacity(0.10), in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9.5, style: .continuous).strokeBorder(DeckPalette.signalAmber.opacity(0.32), lineWidth: 0.8))
    }

    private var plannedFilesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("拟改配置文件（\(confirmation.plan.files.count)）")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(DeckPalette.textSecondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(orderedFiles) { file in
                        plannedFileRow(file)
                    }
                }
                .padding(10)
            }
            .frame(minHeight: 110, maxHeight: 230)
            .background(DeckPalette.inputWell, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DeckPalette.borderStrong, lineWidth: 0.9))
        }
    }

    private func plannedFileRow(_ file: HarnessPlannedFile) -> some View {
        let isChanged = (file.action == .create || file.action == .update || file.action == .delete)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(file.action.title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(actionTint(for: file.action))
                    .fixedSize()
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(DeckPalette.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(DeckPalette.border, lineWidth: 0.6))

                Text(catalog.shortLabel(for: file.harness))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isChanged ? DeckPalette.textPrimary : DeckPalette.textSecondary)
                    .fixedSize()

                Text(file.path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(isChanged ? DeckPalette.textPrimary : DeckPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                Spacer(minLength: 4)

                if file.content != nil {
                    Button(expandedFileIDs.contains(file.id) ? "收起内容" : "查看内容") {
                        if expandedFileIDs.contains(file.id) {
                            expandedFileIDs.remove(file.id)
                        } else {
                            expandedFileIDs.insert(file.id)
                        }
                    }
                    .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                    .fixedSize()
                }
            }

            if let detail = file.previewDetail {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(file.action == .skip ? DeckPalette.signalRed : DeckPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let content = file.content, expandedFileIDs.contains(file.id) {
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(content)
                        .font(.system(size: DeckTypography.minimumMetadataSize, design: .monospaced))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(maxHeight: 140)
                .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7.5, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.7))
            }
        }
        .padding(8)
        .background(DeckPalette.surfaceRecessed.opacity(isChanged ? 0.75 : 0.4), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func actionTint(for action: HarnessFileAction) -> Color {
        switch action {
        case .create, .update: DeckPalette.accent
        case .delete: DeckPalette.signalRed
        case .noop: DeckPalette.textSecondary
        case .skip: DeckPalette.signalAmber
        }
    }
}
