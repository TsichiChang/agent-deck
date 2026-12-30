import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

struct SettingsSessionColors: View {
    @ObservedObject var preferencesSlice: DeckPreferencesSlice
    @Binding var highlightedID: String?
    let edit: (PreferenceEdit) -> Void
    @State private var expanded = false
    private let searchID = "session-colors"

    private var lighting: AmbientLightingConfig { preferencesSlice.preferences.lighting }

    var body: some View {
        let colors = lighting.effectiveKeyColors(overrides: preferencesSlice.preferences.colors)
        VStack(alignment: .leading, spacing: 10) {
            Button {
                expanded.toggle()
                if !expanded && highlightedID == searchID {
                    highlightedID = nil
                }
            } label: {
                HStack(spacing: 6) {
                    Text("会话状态颜色")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DeckPalette.textPrimary)
                    Spacer()
                    if !expanded {
                        ForEach(DeckState.allCases) { state in
                            StatusLEDOrb(hex: colors[state.rawValue] ?? state.hex, size: 8, active: true, pulse: false)
                        }
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DeckPalette.textSecondary)
                }
                .frame(minHeight: DeckHitTarget.minimumSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("会话状态颜色")
            .accessibilityValue(expanded ? "已展开" : "已收起")

            if expanded {
                StudioToggleRow(
                    title: "与 MADE90 灯带同步",
                    subtitle: "会话卡片底部色条与 MADE90 状态按键共用配色。开启后，改色也会更新 MADE90 顶部灯带的对应规则。关闭后沿用独立配色，未设置时用默认色。「状态未知」始终独立，Mac 顶部灯带不受影响。",
                    isOn: Binding(
                        get: { lighting.syncKeyColors },
                        set: { value in
                            var config = lighting
                            config.syncKeyColors = value
                            edit(.updateLighting(config))
                        }
                    )
                )
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(DeckState.allCases) { state in
                        picker(for: state, hex: colors[state.rawValue] ?? state.hex)
                    }
                }
                Button("恢复默认颜色") { edit(.resetColors) }
                    .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                    .help(lighting.syncKeyColors
                          ? "恢复 MADE90 灯带的状态颜色和「状态未知」的默认色，保留其余独立配色。"
                          : "恢复会话卡片和状态按键的默认颜色，保留 MADE90 灯带配色。")
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(8)
        .settingsSearchHighlight([searchID], highlightedID: highlightedID, cornerRadius: 10)
        .padding(-8)
        .onChange(of: highlightedID, initial: true) { _, id in
            if id == searchID { expanded = true }
        }
    }

    private func picker(for state: DeckState, hex: String) -> some View {
        HStack(spacing: 8) {
            ColorPicker("\(state.title)颜色", selection: Binding(
                get: { Color(deckHex: hex) },
                set: { value in
                    var config = lighting
                    if config.syncKeyColors, let key = AmbientStateKey.allCases.first(where: { $0.deckState == state }) {
                        var rule = config.rule(for: key)
                        rule.color = value.deckHex
                        config.setRule(rule, for: key)
                        edit(.updateLighting(config))
                    } else {
                        edit(.color(state, value.deckHex))
                    }
                }
            ), supportsOpacity: false)
            .labelsHidden()
            VStack(alignment: .leading, spacing: 1) {
                Text(state.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DeckPalette.textPrimary)
                Text("#\(hex)")
                    .font(.system(size: DeckTypography.minimumMetadataSize, design: .monospaced))
                    .foregroundStyle(DeckPalette.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(DeckPalette.surfaceRecessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
