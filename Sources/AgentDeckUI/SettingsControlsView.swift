import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import SwiftUI

// MARK: - Explicit-Focus Settings Search TextField

/// AppKit search input for the Settings sidebar that refuses automatic initial/key-view focus
/// when the Settings window opens or switches panes, accepting first responder only on explicit
/// user click, accessibility focus, or `⌘F`.
final class NonAutoFocusingSearchTextField: NSTextField {
    var allowsFocusAcquisition: Bool = false
    var onFocusStateChanged: (() -> Void)?

    override var acceptsFirstResponder: Bool {
        allowsFocusAcquisition
    }

    override var canBecomeKeyView: Bool {
        allowsFocusAcquisition
    }

    var isCurrentlyFocused: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === self { return true }
        if let editor = currentEditor(), responder === editor { return true }
        if let textView = responder as? NSTextView, textView.delegate === self { return true }
        return false
    }

    override func mouseDown(with event: NSEvent) {
        allowsFocusAcquisition = true
        if !isCurrentlyFocused {
            window?.makeFirstResponder(self)
        }
        super.mouseDown(with: event)
        onFocusStateChanged?()
    }

    override func becomeFirstResponder() -> Bool {
        let acquired = super.becomeFirstResponder()
        if acquired {
            onFocusStateChanged?()
        }
        return acquired
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        allowsFocusAcquisition = false
        onFocusStateChanged?()
    }

    override func setAccessibilityFocused(_ flag: Bool) {
        if flag {
            focusExplicitly()
        } else {
            resignExplicitFocus()
        }
        super.setAccessibilityFocused(flag)
    }

    func focusExplicitly() {
        allowsFocusAcquisition = true
        guard let window else { return }
        if !isCurrentlyFocused {
            if window.makeFirstResponder(self), let editor = currentEditor() {
                editor.selectedRange = NSRange(location: 0, length: stringValue.utf16.count)
            }
        }
        onFocusStateChanged?()
    }

    func resignExplicitFocus() {
        allowsFocusAcquisition = false
        if isCurrentlyFocused {
            window?.makeFirstResponder(nil)
        }
        onFocusStateChanged?()
    }
}

struct SettingsSearchTextField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    @Binding var isFocused: Bool
    let focusTrigger: Int
    let blurTrigger: Int
    let onSubmit: () -> Void
    let onEscape: () -> Void

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SettingsSearchTextField
        var lastFocusTrigger: Int
        var lastBlurTrigger: Int

        init(_ parent: SettingsSearchTextField) {
            self.parent = parent
            self.lastFocusTrigger = parent.focusTrigger
            self.lastBlurTrigger = parent.blurTrigger
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onEscape()
                return true
            }
            return false
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NonAutoFocusingSearchTextField {
        let field = NonAutoFocusingSearchTextField(frame: .zero)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12)
        field.textColor = DeckPalette.textPrimaryNSColor
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: DeckPalette.textTertiaryNSColor
            ]
        )
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        field.setAccessibilityLabel("搜索设置")
        field.identifier = NSUserInterfaceItemIdentifier(DeckAccessibilityID.settingsSearchField)
        field.setAccessibilityIdentifier(DeckAccessibilityID.settingsSearchField)
        field.delegate = context.coordinator
        field.onFocusStateChanged = { [weak field, weak coordinator = context.coordinator] in
            DispatchQueue.main.async {
                guard let field, let coordinator else { return }
                let focused = field.isCurrentlyFocused
                if coordinator.parent.isFocused != focused {
                    coordinator.parent.isFocused = focused
                }
            }
        }
        return field
    }

    func updateNSView(_ nsView: NonAutoFocusingSearchTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastBlurTrigger != blurTrigger {
            context.coordinator.lastBlurTrigger = blurTrigger
            nsView.resignExplicitFocus()
        }
        if context.coordinator.lastFocusTrigger != focusTrigger {
            context.coordinator.lastFocusTrigger = focusTrigger
            if nsView.window != nil {
                nsView.focusExplicitly()
            } else {
                DispatchQueue.main.async {
                    nsView.focusExplicitly()
                }
            }
        }
    }
}

// MARK: - Shared Settings Chrome

extension View {
    func settingsSearchHighlight(_ entryIDs: [String], highlightedID: String?, cornerRadius: CGFloat = 14) -> some View {
        let active = highlightedID.map { entryIDs.contains($0) } ?? false
        return self
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(active ? DeckPalette.accent.opacity(0.65) : .clear, lineWidth: 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            )
            .background(
                ZStack {
                    ForEach(entryIDs, id: \.self) { entryID in
                        Color.clear.id(entryID)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            )
    }
}

struct SettingsHotkeyBindingRow<Extra: View>: View {
    let title: String
    var subtitle: String? = nil
    let target: DeckHotkeyTarget
    @ObservedObject var hotkeyCenter: HotkeyCenter
    var onNotice: (String) -> Void = { _ in }
    @ViewBuilder var extraControl: () -> Extra

    init(
        title: String,
        subtitle: String? = nil,
        target: DeckHotkeyTarget,
        hotkeyCenter: HotkeyCenter,
        onNotice: @escaping (String) -> Void = { _ in },
        @ViewBuilder extraControl: @escaping () -> Extra = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.target = target
        self.hotkeyCenter = hotkeyCenter
        self.onNotice = onNotice
        self.extraControl = extraControl
    }

    var body: some View {
        let issue = hotkeyCenter.issuesByTarget[target]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(DeckPalette.textPrimary)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(DeckPalette.textSecondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                extraControl()
                ShortcutRecorderButton(
                    target: target,
                    hotkeyCenter: hotkeyCenter,
                    onNotice: onNotice
                )
            }
            if let issue {
                Text(issue.message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DeckPalette.signalRed)
            }
        }
        .padding(10)
        .background(DeckPalette.surfaceRecessed.opacity(0.58), in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                .strokeBorder(issue != nil ? DeckPalette.signalRed.opacity(0.65) : DeckPalette.border, lineWidth: issue != nil ? 1.1 : 0.75)
        )
    }
}

// MARK: - Stateless Global Shortcut Recorder

/// Thin, stateless recorder control backed completely by `HotkeyCenter`'s owned recording state machine.
struct ShortcutRecorderButton: View {
    let target: DeckHotkeyTarget
    @ObservedObject var hotkeyCenter: HotkeyCenter
    var compact: Bool = false
    var onNotice: (String) -> Void = { _ in }

    private var isRecording: Bool {
        hotkeyCenter.activeRecordingTarget == target
    }

    private var currentShortcut: HotkeyShortcut? {
        hotkeyCenter.currentShortcut(for: target)
    }

    private var rejectionMessage: String? {
        hotkeyCenter.recordingRejection(for: target)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 4) {
                Button {
                    if isRecording {
                        hotkeyCenter.endRecording(for: target)
                    } else {
                        hotkeyCenter.beginRecording(for: target, passingThrough: SettingsWindowShortcut.matches) { _, outcome in
                            onNotice(hotkeyCenter.latestNoticeMessage(for: outcome, target: target))
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isRecording {
                            Circle()
                                .fill(DeckPalette.signalRed)
                                .frame(width: 6, height: 6)
                            Text("按键录制中…")
                                .font(.system(size: compact ? 10.5 : 11, weight: .semibold))
                                .foregroundStyle(DeckPalette.accent)
                        } else if let shortcut = currentShortcut {
                            Text(shortcut.displayString)
                                .font(.system(size: compact ? 11 : 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(DeckPalette.textPrimary)
                        } else {
                            Image(systemName: "record.circle")
                                .font(.system(size: 10.5))
                                .foregroundStyle(DeckPalette.textTertiary)
                            Text("录制")
                                .font(.system(size: compact ? 10.5 : 11, weight: .medium))
                                .foregroundStyle(DeckPalette.textSecondary)
                        }
                    }
                    .padding(.horizontal, compact ? 8 : 10)
                    .padding(.vertical, compact ? 5 : 6)
                    .background(
                        isRecording ? DeckPalette.accentSoft : DeckPalette.surface,
                        in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .strokeBorder(
                                isRecording ? DeckPalette.accent : DeckPalette.borderStrong,
                                lineWidth: isRecording ? 1.35 : 0.85
                            )
                    )
                }
                .buttonStyle(.plain)
                .help("按下快捷键进行录制，Delete 清除，Esc 取消。")
                .accessibilityLabel("录制「\(hotkeyCenter.title(for: target))」快捷键")
                .accessibilityValue(currentShortcut?.displayString ?? "未绑定")

                if currentShortcut != nil && !isRecording {
                    DeckIconButton(
                        accessibilityLabel: "解除「\(hotkeyCenter.title(for: target))」快捷键",
                        help: "解除快捷键绑定",
                        focusCornerRadius: 12
                    ) {
                        let outcome = hotkeyCenter.bind(nil, to: target)
                        onNotice(hotkeyCenter.noticeMessage(for: outcome, target: target))
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(DeckPalette.textTertiary)
                    }
                }
            }

            if let rejectionMessage {
                Text(rejectionMessage)
                    .font(.system(size: DeckTypography.minimumMetadataSize, weight: .medium))
                    .foregroundStyle(DeckPalette.signalAmber)
                    .lineLimit(2)
            }
        }
        .onDisappear {
            hotkeyCenter.endRecording(for: target)
        }
    }
}

// MARK: - MADE90 97-Key Physical Indicator Picker

/// Progressive visibility contract for the MADE90 physical indicator-key picker on
/// `Anchor` and `Attention Queue` shortcut rows.
public enum Made90IndicatorPickerVisibility {
    public static func shouldShow(
        made90Detected: Bool,
        keyMatrixEnabled: Bool,
        indicatorMode: DeckKeyIndicatorMode
    ) -> Bool {
        made90Detected || keyMatrixEnabled || indicatorMode.explicitKey != nil
    }
}

struct Made90PhysicalKeyPicker: View {
    let mode: DeckKeyIndicatorMode
    let inferredKey: DeckKeyCode?
    var accessibilityLabelText: String = "MADE90 指示键"
    let onSelectMode: (DeckKeyIndicatorMode) -> Void

    private var hasExplicitCustomization: Bool {
        mode != .automatic
    }

    private var labelText: String {
        switch mode {
        case .explicit(let key):
            return "指示键 \(key.legend)"
        case .disabled:
            return "不点亮"
        case .automatic:
            if let inferredKey {
                return "自动 \(inferredKey.legend)"
            }
            return "指示键"
        }
    }

    var body: some View {
        Menu {
            Button {
                onSelectMode(.automatic)
            } label: {
                HStack {
                    Text(inferredKey.map { "自动跟随单键（\($0.legend)）" } ?? "自动（无对应按键时不点亮）")
                    if mode == .automatic { Image(systemName: "checkmark") }
                }
            }

            Button {
                onSelectMode(.disabled)
            } label: {
                HStack {
                    Text("不点亮")
                    if mode == .disabled { Image(systemName: "checkmark") }
                }
            }

            Divider()

            Menu("数字小键盘") {
                ForEach(DeckKeyCode.numpadDigits + DeckKeyCode.numpadOperators, id: \.self) { key in
                    keyMenuItem(key)
                }
            }

            Menu("功能键（F1–F12）") {
                ForEach(DeckKeyCode.functionRowKeys, id: \.self) { key in
                    keyMenuItem(key)
                }
            }

            Menu("数字键（1–0）") {
                ForEach(DeckKeyCode.numberRowDigits, id: \.self) { key in
                    keyMenuItem(key)
                }
            }

            Menu("导航键和方向键") {
                ForEach(DeckKeyCode.navigationColumn + DeckKeyCode.arrowCluster, id: \.self) { key in
                    keyMenuItem(key)
                }
            }

            Menu("全部按键") {
                ForEach(Array(DeckKeyCode.allCases), id: \.self) { key in
                    keyMenuItem(key)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: mode == .disabled ? "lightbulb.slash" : "lightbulb.led")
                    .font(.system(size: 9.5))
                Text(labelText)
                    .font(.system(size: 10.5, weight: hasExplicitCustomization ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(mode.explicitKey != nil ? DeckPalette.accent : DeckPalette.textSecondary)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 5)
            .background(
                mode.explicitKey != nil ? DeckPalette.accentSoft : DeckPalette.surface,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(mode.explicitKey != nil ? DeckPalette.accent.opacity(0.45) : DeckPalette.border, lineWidth: 0.8)
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("选择 MADE90 上显示状态的按键。组合键和 F13–F20 需手动指定。")
        .accessibilityLabel(accessibilityLabelText)
    }

    private func keyMenuItem(_ key: DeckKeyCode) -> some View {
        Button {
            onSelectMode(.explicit(key))
        } label: {
            HStack {
                Text("\(key.legend)  (LED #\(key.made90LEDIndex ?? key.rawValue))")
                if mode == .explicit(key) { Image(systemName: "checkmark") }
            }
        }
    }
}

struct PreferenceWriteNotice: View {
    let store: DeckStore
    let editor: DeckPreferencesSlice.Editor?
    @ObservedObject private var preferences: DeckPreferencesSlice

    init(store: DeckStore, editor: DeckPreferencesSlice.Editor? = nil) {
        self.store = store
        self.editor = editor
        self.preferences = store.preferencesSlice
    }

    var body: some View {
        if let editor, let failure = preferences.rejectedEdits[editor] {
            Text(failure)
                .foregroundStyle(DeckPalette.signalRed)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let failure = preferences.backgroundWriteFailure {
            HStack {
                Text(failure)
                    .foregroundStyle(DeckPalette.signalRed)
                    .fixedSize(horizontal: false, vertical: true)
                Button("重试保存配置", action: store.retryPreferenceWrite)
                    .fixedSize()
            }
        }
    }
}
