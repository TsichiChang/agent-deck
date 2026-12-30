import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

struct CommandsView: View {
    let store: DeckStore
    let highlightedEntryID: String?
    @ObservedObject private var preferencesSlice: DeckPreferencesSlice

    @MainActor
    init(store: DeckStore, highlightedEntryID: String? = nil) {
        self.highlightedEntryID = highlightedEntryID
        self.store = store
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
                         ? "在「工作区与快捷键」录制快捷键。从控制台或菜单栏选择 T3 会话，确认目标和正文后发送。"
                         : "未开启 T3 时也可以编辑命令。开启后，在控制台或菜单栏选择 T3 会话，确认目标和正文后发送。")
                        .font(.system(size: 12))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button("恢复默认") {
                    store.edit(.resetCommands)
                }
                .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                .fixedSize()
                .help("恢复全部七条命令的默认名称和正文")
            }
            ForEach(Array(preferences.commands.enumerated()), id: \.element.id) { index, command in
                // PreferenceStore coalesces writes in the background. Publish the edit immediately
                // so closing, switching profiles or sending never races a pending card draft.
                CommandEditorCard(
                    index: index,
                    hotkeyDisplay: preferences.hotkeyBindings.t3Commands[command.id]?.displayString,
                    title: Binding(
                        get: { preferences.commands[index].title },
                        set: { store.edit(.commandTitle(command.id, $0)) }
                    ),
                    prompt: Binding(
                        get: { preferences.commands[index].prompt },
                        set: { store.edit(.commandPrompt(command.id, $0)) }
                    )
                )
                .settingsSearchHighlight(index == 0 ? ["quick-commands"] : [], highlightedID: highlightedEntryID)
            }
        }
    }
}

private struct CommandEditorCard: View {
    @Environment(\.colorScheme) private var scheme
    let index: Int
    let hotkeyDisplay: String?
    @Binding var title: String
    @Binding var prompt: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                KeycapBadge(text: "C\(index + 1)", highlighted: false, fontSize: 11)
                Spacer()
                Text(hotkeyDisplay ?? "未录制快捷键")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(DeckPalette.textSecondary)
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
