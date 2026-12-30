import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

// MARK: - Inline Quick Command Drawer for Menu Bar Popover

struct QuickCommandDrawerView: View {
    @Environment(\.colorScheme) private var scheme
    let session: DeckSession
    let commands: () -> [DeckCommand]
    @Binding var promptText: String
    let disabled: Bool
    let onSelectCommand: (String) -> Void
    let onInspectInDeck: () -> Void

    private var canSubmitCustom: Bool {
        !disabled && !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("快捷命令")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DeckPalette.textSecondary)
                Spacer()
                Button("在控制台展开") { onInspectInDeck() }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DeckPalette.accent)
                    .buttonStyle(.plain)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(Array(commands().enumerated()), id: \.element.id) { idx, cmd in
                        Button {
                            // Settings may have changed this slot since the drawer was rendered.
                            let latest = commands()
                            guard latest.indices.contains(idx) else { return }
                            onSelectCommand(latest[idx].prompt)
                        } label: {
                            HStack(spacing: 4) {
                                Text("C\(idx + 1)")
                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(DeckPalette.textTertiary)
                                Text(cmd.title)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(DeckPalette.textPrimary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 4.5)
                            .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DeckPalette.borderStrong, lineWidth: 0.75))
                        }
                        .buttonStyle(TactilePadStyle(scale: 0.96))
                        .disabled(disabled)
                        .accessibilityLabel("快捷命令 C\(idx + 1)：\(cmd.title)")
                        .help(cmd.prompt)
                    }
                }
                .padding(.trailing, 14)
            }
            .mask(
                HStack(spacing: 0) {
                    Rectangle().fill(.black)
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 18)
                }
            )

            HStack(spacing: 6) {
                TextField("输入指令…", text: $promptText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(DeckPalette.textPrimary)
                    .onSubmit {
                        if canSubmitCustom {
                            onSelectCommand(promptText)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5.5)
                    .background(DeckPalette.inputWell, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7.5, style: .continuous).strokeBorder(DeckPalette.borderStrong, lineWidth: 0.8))

                DeckIconButton(
                    accessibilityLabel: "发送自定义指令",
                    help: "发送自定义指令",
                    focusCornerRadius: 7
                ) {
                    onSelectCommand(promptText)
                } label: {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(canSubmitCustom ? Color.white : DeckPalette.textTertiary)
                        .frame(width: 26, height: 24)
                        .background(
                            canSubmitCustom ? DeckPalette.accentFill : DeckPalette.surfaceRecessed,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                }
                .disabled(!canSubmitCustom)
            }
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(scheme == .dark ? Color.black.opacity(0.24) : Color.black.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(DeckPalette.borderStrong, lineWidth: 0.75)
        )
        .padding(.top, 4)
    }
}
