import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

struct CommandsView: View {
    let store: DeckStore
    let hotkeyCenter: HotkeyCenter
    let highlightedEntryID: String?
    @ObservedObject private var preferencesSlice: DeckPreferencesSlice
    @State private var resetError: String?

    @MainActor
    init(store: DeckStore, hotkeyCenter: HotkeyCenter, highlightedEntryID: String? = nil) {
        self.highlightedEntryID = highlightedEntryID
        self.store = store
        self.hotkeyCenter = hotkeyCenter
        self.preferencesSlice = store.preferencesSlice
    }

    private var preferences: DeckPreferences {
        preferencesSlice.preferences
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("名称和正文自动保存，已保存的方案保持不变。")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DeckPalette.textPrimary)
                    Text(preferencesSlice.isT3Enabled
                         ? "从控制台、菜单栏或快捷键发起发送，确认目标会话和正文后才会发送。"
                         : "未开启 T3 时也可以编辑命令和录制快捷键。录制不会自动开启全局快捷键。")
                        .font(.system(size: 12))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button("恢复默认") {
                    resetError = store.edit(.resetCommands) ? nil : store.message
                }
                .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                .fixedSize()
                .help("恢复全部七条命令的默认名称和正文")
            }
            if let failure = preferencesSlice.backgroundWriteFailure {
                HStack {
                    Text(failure)
                        .foregroundStyle(DeckPalette.signalRed)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("重试保存配置", action: store.retryPreferenceWrite)
                        .fixedSize()
                }
            }
            if let resetError {
                Text("恢复默认失败。\(resetError)")
                    .foregroundStyle(DeckPalette.signalRed)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: preferences.commands) { self.resetError = nil }
            }
            ForEach(Array(preferences.commands.enumerated()), id: \.element.id) { index, command in
                // PreferenceStore coalesces writes in the background. Publish the edit immediately
                // so closing, switching profiles or sending never races a pending card draft.
                CommandEditorCard(
                    index: index,
                    saveError: preferencesSlice.unsavedCommands[command.id]?.message,
                    retry: { store.retryCommandEdit(command.id) },
                    title: Binding(
                        get: { preferencesSlice.unsavedCommands[command.id]?.title ?? preferences.commands[index].title },
                        set: { store.edit(.commandTitle(command.id, $0)) }
                    ),
                    prompt: Binding(
                        get: { preferencesSlice.unsavedCommands[command.id]?.prompt ?? preferences.commands[index].prompt },
                        set: { store.edit(.commandPrompt(command.id, $0)) }
                    )
                ) {
                    CommandShortcutRecorder(
                        target: .t3HostCommand(command.id),
                        hotkeyCenter: hotkeyCenter,
                        highlightedEntryID: highlightedEntryID,
                        number: index + 1
                    )
                }
                .settingsSearchHighlight(
                    [SettingsSearchID.command(SettingsSearchID.quickCommands, number: index + 1)],
                    highlightedID: highlightedEntryID
                )
            }
        }
    }
}

private struct CommandShortcutRecorder: View {
    let target: DeckHotkeyTarget
    @ObservedObject var hotkeyCenter: HotkeyCenter
    let highlightedEntryID: String?
    let number: Int

    private var status: String {
        let issue = hotkeyCenter.issuesByTarget[target]
        if let failure = hotkeyCenter.registrationFailures[target] {
            let attempt = issue == failure ? "" : (issue?.message ?? "")
            return "\(attempt)注册失败，\(failure.message)"
        }
        guard let shortcut = hotkeyCenter.currentShortcut(for: target) else {
            return issue?.message ?? "未录制快捷键"
        }
        let summary = hotkeyCenter.bindingSummary
        if let issue, let requirement = summary.pendingCommandRequirement {
            return "\(issue.message)原快捷键 \(shortcut.displayString) 仍保留，\(requirement)。"
        }
        if let pending = summary.pendingCommandMessage { return pending }
        guard hotkeyCenter.isRegistered(target) else { return "暂未生效" }
        if let issue { return "\(issue.message)\(shortcut.displayString) 仍生效。" }
        return "已生效"
    }

    var body: some View {
        if hotkeyCenter.activeRecordingTarget != target {
            Text(status)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hotkeyCenter.issuesByTarget[target] == nil ? DeckPalette.textSecondary : DeckPalette.signalRed)
                .fixedSize(horizontal: false, vertical: true)
        }
        ShortcutRecorderButton(target: target, hotkeyCenter: hotkeyCenter)
            .settingsSearchHighlight(
                [SettingsSearchID.command(SettingsSearchID.commandHotkeys, number: number)],
                highlightedID: highlightedEntryID, cornerRadius: 8
            )
            .layoutPriority(1)
    }
}

private struct CommandEditorCard<Shortcut: View>: View {
    @Environment(\.colorScheme) private var scheme
    let index: Int
    let saveError: String?
    let retry: () -> Void
    @Binding var title: String
    @Binding var prompt: String
    @ViewBuilder let shortcut: () -> Shortcut

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                KeycapBadge(text: "C\(index + 1)", highlighted: false, fontSize: 11)
                Spacer()
                shortcut()
            }

            // Title input
            HStack(spacing: 6) {
                Image(systemName: "tag")
                    .font(.system(size: 10.5))
                    .foregroundStyle(DeckPalette.textTertiary)
                TextField("命令名称", text: $title)
                    .accessibilityLabel("C\(index + 1) 命令名称")
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(DeckPalette.textPrimary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(DeckPalette.inputWell, in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8.5, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 1))

            // Prompt input
            TextEditor(text: $prompt)
                .accessibilityLabel("C\(index + 1) 命令正文")
                .font(.system(size: 12))
                .foregroundStyle(DeckPalette.textPrimary)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 76)
                .background(DeckPalette.inputWell, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 1))

            if let saveError {
                HStack {
                    Text(saveError)
                        .font(.system(size: 12))
                        .foregroundStyle(DeckPalette.signalRed)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("重试保存", action: retry)
                        .accessibilityLabel("重试保存 C\(index + 1)")
                        .fixedSize()
                }
            }
        }
        .padding(14)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(DeckPalette.surface)
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(DeckPalette.surfaceSheen(for: scheme))
            }
        )
        .overlay(SpecularRimBorder(cornerRadius: 14, lineWidth: 0.9, emphasis: 1.0))
        .shadow(color: DeckPalette.contactShadow(for: scheme).opacity(0.5), radius: 1, x: 0, y: 0.6)
        .shadow(color: DeckPalette.cardShadow(for: scheme), radius: scheme == .dark ? 8 : 5, x: 0, y: 2)
    }
}
