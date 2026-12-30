import AgentDeckDomain
import AgentDeckRuntime
import SwiftUI

extension DeckSurfaceSnapshot {
    var made90PreviewHint: String {
        let conditions = "在键盘上试灯需连接 MADE90、开启同步并选择「跟随会话状态」。"
        return ambientEnabled && nativeAmbientEnabled && ambientHardwareDetected
            ? conditions : "当前仅在窗口内预览。" + conditions
    }

    func made90Status(conflictingDevices: Bool) -> (title: String, dotColor: Color, subtitle: String) {
        if conflictingDevices {
            return ("检测到多个接口", DeckPalette.signalAmber, "检测到多个 MADE90 接口。请只保留一条连接，当前仅在窗口内预览。")
        }
        guard ambientHardwareDetected else {
            return ("未连接 · 本地预览", DeckPalette.statusIdleDot,
                    "未连接 MADE90。可离线编辑并在窗口内预览，通过 USB 或 2.4 GHz 接收器连接后沿用已保存的设置。")
        }
        let advice = ambientEnabled && nativeAmbientEnabled ? "" : made90PreviewHint
        switch keyboardLightStatus {
        case .waiting:
            return ("键盘灯未就绪", DeckPalette.signalAmber, "已检测到 MADE90，键盘灯尚未就绪。可先在窗口内预览。" + advice)
        case .connected:
            return ("键盘灯已连接", DeckPalette.signalGreen, "键盘灯已连接。光幕和按键背光独立于 Mac 顶部灯带。" + advice)
        case .factory:
            return ("原厂灯效", DeckPalette.statusIdleDot, "键盘正在使用原厂灯效。" + advice)
        case .disabled:
            return ("已检测到 MADE90", DeckPalette.signalBlue, "已检测到 MADE90。" + advice)
        }
    }
}

/// Narrow leaf observer for MADE90 master-card hardware status subtitle so parent lighting editors
/// remain insulated from unrelated monitor and feedback ticks.
struct Made90KeyboardLightSubtitleView: View {
    @ObservedObject var surface: DashboardSurfaceModel
    let conflictingDevices: Bool

    var body: some View {
        Text(surface.snapshot.made90Status(conflictingDevices: conflictingDevices).subtitle)
            .font(.system(size: 11.5))
            .foregroundStyle(DeckPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// MADE90 97-key matrix and quiet background controls.
struct Made90KeyMatrixSectionCard: View {
    static let backgroundPresets: [(title: String, hex: String)] = [
        ("纯黑", "000000"),
        ("深灰", "0E1117"),
        ("深蓝", "0B1320"),
        ("暖灰", "171412")
    ]

    @Binding var isEnabled: Bool
    let backgroundColorHex: String
    let surface: DashboardSurfaceModel
    let onSelectPresetHex: (String) -> Void
    let onPickCustomHex: (String) -> Void

    var body: some View {
        StudioSectionCard(
            "97 键背光",
            subtitle: "关闭按键背光控制或退出应用后，恢复原厂背光。",
            icon: "keyboard.fill",
            trailing: {
                Made90BoundKeyCountBadge(surface: surface, isEnabled: isEnabled)
            }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                StudioToggleRow(
                    title: "用按键显示状态",
                    subtitle: "在「工作区与快捷键」为快捷入口和下一条待处理指定指示键。其余按键使用下方底色。",
                    isOn: $isEnabled
                )

                StudioDivider()

                WrappingFlowLayout(horizontalSpacing: 10, verticalSpacing: 8) {
                    Text("其他按键底色")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DeckPalette.textSecondary)

                    ForEach(Self.backgroundPresets, id: \.hex) { preset in
                        let active = backgroundColorHex.caseInsensitiveCompare(preset.hex) == .orderedSame
                        Button {
                            onSelectPresetHex(preset.hex)
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(Color(deckHex: preset.hex))
                                    .frame(width: 8, height: 8)
                                    .overlay(Circle().strokeBorder(DeckPalette.borderStrong, lineWidth: 0.75))
                                Text(preset.title)
                                    .font(.system(size: 11, weight: active ? .semibold : .medium))
                                    .foregroundStyle(active ? DeckPalette.textPrimary : DeckPalette.textSecondary)
                            }
                            .padding(.horizontal, 8.5)
                            .padding(.vertical, 5)
                            .background(
                                active ? DeckPalette.surfaceElevated : DeckPalette.surfaceRecessed.opacity(0.65),
                                in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                    .strokeBorder(active ? DeckPalette.accent : DeckPalette.border, lineWidth: active ? 1.2 : 0.75)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 8) {
                        ColorPicker("自定义底色", selection: Binding(
                            get: { Color(deckHex: backgroundColorHex) },
                            set: { value in onPickCustomHex(value.deckHex) }
                        ), supportsOpacity: false)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DeckPalette.textSecondary)

                        Text("#\(backgroundColorHex)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(DeckPalette.textSecondary)
                    }
                }
            }
        }
    }
}

private struct Made90BoundKeyCountBadge: View {
    @ObservedObject var surface: DashboardSurfaceModel
    let isEnabled: Bool

    var body: some View {
        QuietStatusLabel(
            title: isEnabled ? "已绑定 \(surface.snapshot.keyColors.count) 个按键" : "原厂背光",
            dotColor: isEnabled ? DeckPalette.signalGreen : DeckPalette.statusIdleDot,
            textColor: DeckPalette.textSecondary
        )
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(DeckPalette.surfaceRecessed, in: Capsule())
        .overlay(Capsule().strokeBorder(DeckPalette.border, lineWidth: 0.75))
    }
}
