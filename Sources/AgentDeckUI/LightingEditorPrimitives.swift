import AgentDeckDomain
import AgentDeckRuntime
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Debounced Preference Draft State Machine

/// Reusable debounced draft-editing & persistence state machine for preference editors
/// (sliders, color pickers, and text fields).
///
/// Built strictly on `Combine`/`ObservableObject` (no `@Observable` macros) so it stays
/// CLT-safe under Swift 6.
///
/// Guarantees:
/// - Rapid edits via `stage(_:)` coalesce into a single `onCommit` after `debounceInterval`.
/// - External store updates via `syncExternal(_:)` never clobber an active user edit, while
///   still tracking the latest committed baseline so a subsequent edit or flush stays accurate.
/// - `flush()` cancels any pending debounce task and persists immediately (e.g. on `onDisappear`
///   or slider drag completion), with idempotent no-op behavior if already clean.
/// - `deinit` cancels any in-flight debounce task without firing `onCommit` (task captures `weak self`).
@MainActor
public final class DebouncedPreferenceDraft<Value: Equatable>: ObservableObject {
    @Published public private(set) var value: Value
    @Published public private(set) var isDirty: Bool = false

    public let debounceInterval: Duration
    private var persist: (Value) -> Bool

    /// Preserve the public callback for editors whose writes cannot be rejected.
    public var onCommit: (Value) -> Void {
        get { { [persist] value in _ = persist(value) } }
        set { persist = Self.accepting(newValue) }
    }

    private static func accepting(_ commit: @escaping (Value) -> Void) -> (Value) -> Bool {
        { value in
            commit(value)
            return true
        }
    }

    private var baseline: Value
    private let normalize: (Value) -> Value
    nonisolated(unsafe) private var saveTask: Task<Void, Never>?

    /// `true` while a debounced save task is currently scheduled.
    public var hasPendingSave: Bool { saveTask != nil }

    public convenience init(
        initialValue: Value,
        debounceInterval: Duration = .milliseconds(220),
        normalize: @escaping (Value) -> Value = { $0 },
        onCommit: @escaping (Value) -> Void
    ) {
        self.init(
            initialValue: initialValue,
            debounceInterval: debounceInterval,
            normalize: normalize,
            persist: Self.accepting(onCommit)
        )
    }

    init(
        initialValue: Value,
        debounceInterval: Duration,
        normalize: @escaping (Value) -> Value,
        persist: @escaping (Value) -> Bool
    ) {
        let initial = normalize(initialValue)
        self.value = initial
        self.baseline = initial
        self.debounceInterval = debounceInterval
        self.normalize = normalize
        self.persist = persist
    }

    deinit {
        saveTask?.cancel()
    }

    /// Stages a new draft value and schedules (or resets) the debounced commit timer.
    /// Staging back to the committed baseline cancels any pending save and clears `isDirty`.
    public func stage(_ next: Value) {
        let normalized = normalize(next)
        if normalized == baseline {
            cancelPendingSave()
            if value != normalized {
                value = normalized
            }
            if isDirty {
                isDirty = false
            }
            return
        }
        guard normalized != value || saveTask == nil else { return }
        if value != normalized {
            value = normalized
        }
        if !isDirty {
            isDirty = true
        }
        scheduleSave()
    }

    /// Stages an in-place mutation of the current draft value.
    public func stage(_ mutate: (inout Value) -> Void) {
        var next = value
        mutate(&next)
        stage(next)
    }

    /// Cancels any pending debounced save and immediately commits `next` if it differs from baseline.
    public func commit(_ next: Value) {
        let normalized = normalize(next)
        if value != normalized { value = normalized }
        flush()
    }

    /// Applies an immediate mutation on top of the current draft value and commits it at once.
    public func commit(_ mutate: (inout Value) -> Void) {
        var next = value
        mutate(&next)
        commit(next)
    }

    /// Only advance the baseline after acceptance. A rejected write restores the last saved value.
    @discardableResult
    public func flush() -> Bool {
        cancelPendingSave()
        let next = value
        guard next != baseline, persist(next) else {
            discard()
            return false
        }
        baseline = next
        if isDirty { isDirty = false }
        return true
    }

    /// Cancels any pending save and reverts the draft to the last committed baseline.
    public func discard() {
        cancelPendingSave()
        if value != baseline {
            value = baseline
        }
        if isDirty {
            isDirty = false
        }
    }

    /// Cancels any pending save and unconditionally resets both draft and baseline to `external`
    /// (used after explicit actions like applying a preset or clicking Reset).
    public func reset(to external: Value) {
        cancelPendingSave()
        let normalized = normalize(external)
        baseline = normalized
        if value != normalized {
            value = normalized
        }
        if isDirty {
            isDirty = false
        }
    }

    /// Reconciles an external store update without clobbering active user edits.
    /// - If idle (`!isDirty && !hasPendingSave`), adopts `external` immediately.
    /// - If editing and `external` already equals the staged `value`, clears the pending save and dirty state.
    /// - If editing and `external` differs, preserves the active draft and pending save while advancing
    ///   `baseline` so flushing still persists the user's edit over the external value.
    public func syncExternal(_ external: Value) {
        let normalized = normalize(external)
        if !isDirty && saveTask == nil {
            baseline = normalized
            if value != normalized {
                value = normalized
            }
            return
        }
        if normalized == value {
            cancelPendingSave()
            baseline = normalized
            if isDirty {
                isDirty = false
            }
            return
        }
        baseline = normalized
    }

    /// Creates a SwiftUI `Binding` to a field of `value` that stages edits via the debounce timer.
    public func stagedBinding<Field>(
        _ keyPath: WritableKeyPath<Value, Field>
    ) -> Binding<Field> {
        Binding(
            get: { self.value[keyPath: keyPath] },
            set: { newField in
                self.stage { $0[keyPath: keyPath] = newField }
            }
        )
    }

    /// Creates a SwiftUI `Binding` to a field of `value` that commits edits immediately.
    public func committedBinding<Field>(
        _ keyPath: WritableKeyPath<Value, Field>
    ) -> Binding<Field> {
        Binding(
            get: { self.value[keyPath: keyPath] },
            set: { newField in
                self.commit { $0[keyPath: keyPath] = newField }
            }
        )
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let delay = debounceInterval
        saveTask = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self else { return }
            self.flush()
        }
    }

    private func cancelPendingSave() {
        saveTask?.cancel()
        saveTask = nil
    }
}

// MARK: - Canonical Lighting Transition Presets

/// Unified transition timing & easing presets shared by MADE90 (`Made90LightingEditor`) and
/// Mac Menu Bar Light Strip (`MacMenuBarLightStudioContent`).
///
/// Resolves the former `0.25s` vs `0.26s` `urgentTransitionSeconds` drift on `.extraSoft`:
/// `0.26s` is canonical because it aligns to the `0.02s` fine-tuning slider step grid
/// (`0.00`, `0.10`, `0.18` matching `AmbientLightingConfig.standard`, `0.26`).
public enum LightingTransitionPreset: String, CaseIterable, Identifiable, Sendable, Equatable {
    case instant
    case brisk
    case soft
    case extraSoft

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .instant: "立即"
        case .brisk: "轻快"
        case .soft: "柔和"
        case .extraSoft: "极柔"
        }
    }

    public var detail: String {
        switch self {
        case .instant: "0s"
        case .brisk: "0.35s"
        case .soft: "0.85s"
        case .extraSoft: "1.40s"
        }
    }

    public var transitionSeconds: Double {
        switch self {
        case .instant: 0.0
        case .brisk: 0.35
        case .soft: 0.85
        case .extraSoft: 1.40
        }
    }

    public var urgentTransitionSeconds: Double {
        switch self {
        case .instant: 0.0
        case .brisk: 0.10
        case .soft: 0.18
        case .extraSoft: 0.26
        }
    }

    public var transitionCurve: TransitionCurve {
        switch self {
        case .instant: .none
        case .brisk: .smoothstep
        case .soft: .smootherstep
        case .extraSoft: .smootherstep
        }
    }

    public func apply(to config: inout AmbientLightingConfig) {
        config.transitionSeconds = transitionSeconds
        config.urgentTransitionSeconds = urgentTransitionSeconds
        config.transitionCurve = transitionCurve
    }

    public func applying(to config: AmbientLightingConfig) -> AmbientLightingConfig {
        var next = config
        apply(to: &next)
        return next.normalized()
    }

    public func matchesExactly(_ config: AmbientLightingConfig) -> Bool {
        let normalized = config.normalized()
        return abs(normalized.transitionSeconds - transitionSeconds) < 0.001
            && abs(normalized.urgentTransitionSeconds - urgentTransitionSeconds) < 0.001
            && normalized.transitionCurve == transitionCurve
    }

    /// Maps any lighting config (including custom fine-tuned durations or scenario presets)
    /// to its active pill bucket.
    public static func matching(_ config: AmbientLightingConfig) -> LightingTransitionPreset {
        if config.transitionCurve == .none || config.transitionSeconds < 0.05 {
            return .instant
        }
        if config.transitionSeconds < 0.6 {
            return .brisk
        }
        if config.transitionSeconds < 1.15 {
            return .soft
        }
        return .extraSoft
    }
}

// MARK: - Canonical Ambient Speed Presets

/// Unified animation speed quantization and labels shared across MADE90 and Mac Menu Bar
/// lighting rule editors.
public enum AmbientSpeedPreset: Int, CaseIterable, Identifiable, Sendable, Equatable {
    case slow = 0
    case medium = 1
    case fast = 2

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .slow: "慢"
        case .medium: "中"
        case .fast: "快"
        }
    }

    public func periodSeconds(for style: AmbientMotionStyle) -> Double {
        switch style {
        case .pingPong, .flowRight:
            switch self {
            case .slow: 4.6
            case .medium: 3.4
            case .fast: 1.8
            }
        default:
            switch self {
            case .slow: 4.4
            case .medium: 2.2
            case .fast: 0.95
            }
        }
    }

    public func apply(to rule: inout AmbientStateRule) {
        rule.periodSeconds = periodSeconds(for: rule.style)
    }

    public func applying(to rule: AmbientStateRule) -> AmbientStateRule {
        var next = rule
        apply(to: &next)
        return next
    }

    /// Clamps a rule's period into the smooth sweep window when switching into spatial styles.
    public static func adjustedPeriod(_ periodSeconds: Double, for style: AmbientMotionStyle) -> Double {
        if style == .pingPong || style == .flowRight {
            return max(1.4, min(5.0, periodSeconds))
        }
        return periodSeconds
    }

    /// Quantizes `periodSeconds` to the nearest preset for `style` (ties favor faster presets).
    public static func matching(periodSeconds: Double, style: AmbientMotionStyle) -> AmbientSpeedPreset {
        let dSlow = abs(periodSeconds - AmbientSpeedPreset.slow.periodSeconds(for: style))
        let dMed = abs(periodSeconds - AmbientSpeedPreset.medium.periodSeconds(for: style))
        let dFast = abs(periodSeconds - AmbientSpeedPreset.fast.periodSeconds(for: style))
        let epsilon = 1e-9
        if dFast <= dMed + epsilon && dFast <= dSlow + epsilon { return .fast }
        if dMed <= dSlow + epsilon { return .medium }
        return .slow
    }

    public static func matching(rule: AmbientStateRule) -> AmbientSpeedPreset {
        matching(periodSeconds: rule.periodSeconds, style: rule.style)
    }
}

// MARK: - Shared Transition Preset Picker

struct LightingTransitionPresetPicker: View {
    enum Style: Equatable, Sendable {
        case studio
        case compact
    }

    @Environment(\.colorScheme) private var scheme
    let selected: LightingTransitionPreset
    var style: Style = .studio
    let onSelect: (LightingTransitionPreset) -> Void

    private var cornerRadius: CGFloat { style == .studio ? 9.5 : 9 }
    private var verticalPadding: CGFloat { style == .studio ? 8 : 7.5 }
    private var inactiveBorderWidth: CGFloat { style == .studio ? 0.85 : 0.8 }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(LightingTransitionPreset.allCases) { preset in
                pill(for: preset)
            }
        }
    }

    private func pill(for preset: LightingTransitionPreset) -> some View {
        let active = selected == preset
        return Button {
            onSelect(preset)
        } label: {
            VStack(spacing: 2) {
                Text(preset.title)
                    .font(.system(size: 12, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? DeckPalette.textPrimary : DeckPalette.textSecondary)
                Text(preset.detail)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(active ? DeckPalette.textSecondary : DeckPalette.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, verticalPadding)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(active ? DeckPalette.surfaceElevated : DeckPalette.surfaceRecessed.opacity(0.65))
                    if active && style == .studio {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(DeckPalette.surfaceSheen(for: scheme, elevated: true))
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        active ? DeckPalette.accent : DeckPalette.border,
                        lineWidth: active ? 1.35 : inactiveBorderWidth
                    )
            )
        }
        .buttonStyle(TactilePadStyle(scale: 0.98))
    }
}

// MARK: - Shared Lighting Slider Row

struct LightingSliderRow: View {
    let title: String
    let value: Binding<Double>
    let range: ClosedRange<Double>
    let step: Double
    let readout: String
    var titleWidth: CGFloat = 72
    var titleFontSize: CGFloat = 11.5
    var readoutWidth: CGFloat = 44
    var readoutFontSize: CGFloat = 11
    var readoutWeight: Font.Weight = .semibold
    var readoutColor: Color = DeckPalette.textPrimary
    var spacing: CGFloat = 10
    var readoutAccessibilityIdentifier: String? = nil
    let onCommit: () -> Void

    var body: some View {
        HStack(spacing: spacing) {
            Text(title)
                .font(.system(size: titleFontSize))
                .foregroundStyle(DeckPalette.textSecondary)
                .frame(width: titleWidth, alignment: .leading)
            Slider(value: value, in: range, step: step) { editing in
                if !editing { onCommit() }
            }
            .accessibilityLabel(title)
            if let readoutAccessibilityIdentifier {
                Text(readout)
                    .font(.system(size: readoutFontSize, weight: readoutWeight, design: .monospaced))
                    .foregroundStyle(readoutColor)
                    .frame(width: readoutWidth, alignment: .trailing)
                    .accessibilityIdentifier(readoutAccessibilityIdentifier)
            } else {
                Text(readout)
                    .font(.system(size: readoutFontSize, weight: readoutWeight, design: .monospaced))
                    .foregroundStyle(readoutColor)
                    .frame(width: readoutWidth, alignment: .trailing)
            }
        }
    }
}

// MARK: - Shared Ambient State Rule Editor Row

enum AmbientStateRuleRowLayout: Equatable, Sendable {
    /// Wide Lighting Studio row (MADE90 201-LED): full state title + hex subtitle,
    /// allows `.releaseNative`, inline speed/flash quick controls, and full fine-tuning sliders.
    case studio(inactiveLabel: String)

    /// Compact Settings column row (Mac Menu Bar Light Strip): short state title,
    /// excludes `.releaseNative`, icon-only preview button, and compact expanded controls.
    case compact
}

/// Configurable per-state lighting rule editor shared by `Made90LightingEditor` and `MacMenuBarLightStudioContent`.
struct AmbientStateRuleEditorRow: View {
    @Environment(\.colorScheme) private var scheme
    let rank: Int
    let total: Int
    let stateKey: AmbientStateKey
    let rule: AmbientStateRule
    let layout: AmbientStateRuleRowLayout
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onChange: (AmbientStateRule) -> Void
    let onStageChange: (AmbientStateRule) -> Void
    let onCommitChange: () -> Void
    let onPreview: () -> Void
    var showDragHandle: Bool = false
    var isDropTargeted: Bool = false
    @State private var expanded = false

    private var isStudio: Bool {
        if case .studio = layout { return true }
        return false
    }

    private var inactiveLabel: String {
        switch layout {
        case .studio(let label): return label
        case .compact: return AmbientMotionStyle.releaseNative.title
        }
    }

    private var motionOptions: [AmbientMotionStyle] {
        let base = AmbientMotionStyle.options(for: stateKey)
        return isStudio ? base : base.filter { $0 != .releaseNative }
    }

    private var activeSpeedPreset: AmbientSpeedPreset {
        AmbientSpeedPreset.matching(rule: rule)
    }

    private var canExpandFineControls: Bool {
        rule.enabled && (!isStudio || rule.style != .releaseNative)
    }

    private var accentBarColor: Color {
        if rule.style == .releaseNative || !rule.enabled {
            return DeckPalette.statusIdleDot
        }
        let (r, g, b) = Color.deckRGBComponents(rule.color)
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        if lum > 0.72 && scheme == .light {
            return DeckPalette.statusIdleDot
        }
        return Color(deckHex: rule.color)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isStudio ? 10 : 8) {
            if isStudio {
                WrappingFlowLayout(horizontalSpacing: 16, verticalSpacing: 8) {
                    HStack(spacing: 8) {
                        priorityControls
                        trailingActions
                    }
                    HStack(spacing: 10) {
                        colorControl
                        stylePicker
                        studioQuickControl
                    }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        priorityControls
                        colorControl
                        stylePicker
                        Spacer(minLength: 4)
                        trailingActions
                    }
                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            priorityControls
                            Spacer(minLength: 4)
                            trailingActions
                        }
                        HStack(spacing: 8) {
                            colorControl
                            stylePicker
                            Spacer(minLength: 4)
                        }
                        .padding(.leading, 22)
                    }
                }
            }

            if expanded && canExpandFineControls {
                StudioDivider()
                expandedControls
                    .padding(.leading, isStudio ? 14 : 12)
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, isStudio ? 12 : 10)
        .padding(.vertical, isStudio ? 10 : 8.5)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: isStudio ? 11 : 10, style: .continuous)
                    .fill(DeckPalette.surfaceRecessed.opacity(scheme == .dark ? 0.72 : 0.60))
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: isStudio ? 11 : 10, style: .continuous)
                        .fill(DeckPalette.accentSoft.opacity(0.65))
                }
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: isStudio ? 11 : 10, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? DeckPalette.accent : DeckPalette.border,
                    lineWidth: isDropTargeted ? 1.5 : (isStudio ? 1 : 0.9)
                )
        )
    }

    // MARK: - Row Header Components

    @ViewBuilder
    private var priorityControls: some View {
        if showDragHandle {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isDropTargeted ? DeckPalette.accent : DeckPalette.textTertiary)
                .frame(width: 14, height: isStudio ? 24 : 22)
                .accessibilityHidden(true)
                .help("拖拽调整状态优先级顺序")
        }
        accentBar
        rankControls
        enableSwitch
        stateTitleView
    }

    private var accentBar: some View {
        RoundedRectangle(cornerRadius: 2, style: .continuous)
            .fill(accentBarColor)
            .frame(width: 3, height: isStudio ? 28 : 24)
            .shadow(
                color: isStudio && rule.enabled && rule.style != .releaseNative ? accentBarColor.opacity(0.45) : .clear,
                radius: 3,
                x: 0,
                y: 0
            )
    }

    private var rankControls: some View {
        HStack(spacing: isStudio ? 4 : 3) {
            Text("\(rank)")
                .font(.system(size: DeckTypography.minimumMetadataSize, weight: .bold, design: .monospaced))
                .foregroundStyle(DeckPalette.textSecondary)
                .frame(width: isStudio ? 20 : 18, height: isStudio ? 20 : 18)
                .background(DeckPalette.surface, in: Circle())
                .overlay(Circle().strokeBorder(DeckPalette.border, lineWidth: 0.75))

            HStack(spacing: 0) {
                DeckIconButton(
                    accessibilityLabel: "上移「\(stateKey.title)」优先级",
                    help: "提高「\(stateKey.title)」优先级",
                    focusCornerRadius: 5,
                    action: onMoveUp
                ) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: isStudio ? 9 : 8.5, weight: .bold))
                        .foregroundStyle(rank == 1 ? DeckPalette.textTertiary : DeckPalette.textSecondary)
                }
                .disabled(rank == 1)

                DeckIconButton(
                    accessibilityLabel: "下移「\(stateKey.title)」优先级",
                    help: "降低「\(stateKey.title)」优先级",
                    focusCornerRadius: 5,
                    action: onMoveDown
                ) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: isStudio ? 9 : 8.5, weight: .bold))
                        .foregroundStyle(rank == total ? DeckPalette.textTertiary : DeckPalette.textSecondary)
                }
                .disabled(rank == total)
            }
            .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.75))
        }
    }

    private var enableSwitch: some View {
        StudioSwitch(
            label: "启用「\(stateKey.title)」灯效",
            help: "开启或关闭「\(stateKey.title)」状态灯效",
            isOn: Binding(
                get: { rule.enabled },
                set: { var next = rule; next.enabled = $0; onChange(next) }
            ),
            mini: true
        )
    }

    @ViewBuilder
    private var stateTitleView: some View {
        if isStudio {
            VStack(alignment: .leading, spacing: 1) {
                Text(stateKey.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(rule.enabled ? DeckPalette.textPrimary : DeckPalette.textTertiary)
                    .lineLimit(1)
                if rule.style != .releaseNative {
                    Text("#\(rule.color)")
                        .font(.system(size: DeckTypography.minimumMetadataSize, design: .monospaced))
                        .foregroundStyle(DeckPalette.textTertiary)
                }
            }
            .frame(width: 118, alignment: .leading)
        } else {
            Text(stateKey.shortTitle)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(rule.enabled ? DeckPalette.textPrimary : DeckPalette.textTertiary)
                .frame(width: 68, alignment: .leading)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var colorControl: some View {
        if isStudio && rule.style == .releaseNative {
            Image(systemName: "keyboard")
                .font(.system(size: 13))
                .foregroundStyle(DeckPalette.textTertiary)
                .frame(width: 30)
        } else {
            ColorPicker("", selection: Binding(
                get: { Color(deckHex: rule.color) },
                set: { var next = rule; next.color = $0.deckHex; onStageChange(next) }
            ), supportsOpacity: false)
            .labelsHidden()
            .frame(width: isStudio ? 30 : 48)
        }
    }

    private var stylePicker: some View {
        Picker("", selection: Binding(
            get: { rule.style },
            set: { style in
                var next = rule
                next.style = style
                next.periodSeconds = AmbientSpeedPreset.adjustedPeriod(next.periodSeconds, for: style)
                onChange(next)
            }
        )) {
            ForEach(motionOptions) { style in
                Text(style == .releaseNative ? inactiveLabel : style.title).tag(style)
            }
        }
        .labelsHidden()
        .frame(width: isStudio ? 128 : 108)
    }

    private var trailingActions: some View {
        HStack(spacing: isStudio ? 6 : 8) {
            if isStudio {
                Button(action: onPreview) {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 9))
                        Text("预览")
                    }
                }
                .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                .disabled(!rule.enabled)
                .accessibilityLabel("预览「\(stateKey.title)」灯效")
            } else {
                Button(action: onPreview) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 9))
                }
                .buttonStyle(DeckSecondaryButtonStyle(compact: true))
                .disabled(!rule.enabled)
                .help("在顶部预览栏查看此状态")
                .accessibilityLabel("预览「\(stateKey.title)」灯效")
            }

            if canExpandFineControls {
                DeckIconButton(
                    accessibilityLabel: expanded ? "收起「\(stateKey.title)」精细参数" : "展开「\(stateKey.title)」精细参数",
                    help: isStudio ? "调整灯效参数" : "微调速度与亮度",
                    minHitSize: isStudio ? 26 : DeckHitTarget.minimumSize,
                    focusCornerRadius: isStudio ? 7 : 6.5
                ) {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
                        expanded.toggle()
                    }
                } label: {
                    Image(systemName: expanded ? "chevron.up" : "slider.horizontal.3")
                        .font(.system(size: isStudio ? 10.5 : 10, weight: .semibold))
                        .foregroundStyle(expanded ? DeckPalette.accent : DeckPalette.textSecondary)
                        .frame(width: isStudio ? 26 : 24, height: isStudio ? 26 : 24)
                        .background(
                            expanded ? DeckPalette.accentSoft : DeckPalette.surface,
                            in: RoundedRectangle(cornerRadius: isStudio ? 7 : 6.5, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: isStudio ? 7 : 6.5, style: .continuous)
                                .strokeBorder(expanded ? DeckPalette.accent.opacity(0.4) : DeckPalette.border, lineWidth: 0.8)
                        )
                }
            }
        }
    }

    // MARK: - Studio Inline Quick Control

    @ViewBuilder
    private var studioQuickControl: some View {
        if !rule.enabled || rule.style == .steady || rule.style == .releaseNative {
            EmptyView()
        } else if rule.style == .flash {
            HStack(spacing: 6) {
                HStack(spacing: 0) {
                    DeckIconButton(
                        accessibilityLabel: "减少「\(stateKey.title)」闪烁次数",
                        help: "减少闪烁次数",
                        focusCornerRadius: 6
                    ) {
                        if rule.flashCount > 1 {
                            var next = rule
                            next.flashCount -= 1
                            onChange(next)
                        }
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(rule.flashCount <= 1 ? DeckPalette.textTertiary : DeckPalette.textSecondary)
                    }
                    .disabled(rule.flashCount <= 1)

                    Text("\(rule.flashCount) 次")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(DeckPalette.textPrimary)
                        .frame(minWidth: 34)

                    DeckIconButton(
                        accessibilityLabel: "增加「\(stateKey.title)」闪烁次数",
                        help: "增加闪烁次数",
                        focusCornerRadius: 6
                    ) {
                        if rule.flashCount < 10 {
                            var next = rule
                            next.flashCount += 1
                            onChange(next)
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(rule.flashCount >= 10 ? DeckPalette.textTertiary : DeckPalette.textSecondary)
                    }
                    .disabled(rule.flashCount >= 10)
                }
                .padding(.horizontal, 2)
                .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.75))

                Text(String(format: "%.2fs / %.2fs", rule.flashOnSeconds, rule.flashGapSeconds))
                    .font(.system(size: DeckTypography.minimumMetadataSize, design: .monospaced))
                    .foregroundStyle(DeckPalette.textTertiary)
            }
        } else {
            HStack(spacing: 6) {
                HStack(spacing: 2) {
                    ForEach(AmbientSpeedPreset.allCases) { preset in
                        studioSpeedPill(preset)
                    }
                }
                .padding(2)
                .background(DeckPalette.surface, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7.5, style: .continuous).strokeBorder(DeckPalette.border, lineWidth: 0.75))

                Text(String(format: "%.1fs", rule.periodSeconds))
                    .font(.system(size: DeckTypography.minimumMetadataSize, weight: .medium, design: .monospaced))
                    .foregroundStyle(DeckPalette.textTertiary)
                    .frame(width: 32, alignment: .trailing)
            }
        }
    }

    private func studioSpeedPill(_ preset: AmbientSpeedPreset) -> some View {
        let active = activeSpeedPreset == preset
        return Button {
            onChange(preset.applying(to: rule))
        } label: {
            Text(preset.title)
                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? DeckPalette.textPrimary : DeckPalette.textSecondary)
                .frame(width: 28, height: 20)
                .background(
                    active ? DeckPalette.surfaceElevated : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                )
                .shadow(color: active ? Color.black.opacity(scheme == .dark ? 0.25 : 0.08) : .clear, radius: 1, x: 0, y: 0.5)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Expanded Fine Controls

    @ViewBuilder
    private var expandedControls: some View {
        if isStudio {
            studioFineControls
        } else {
            compactFineControls
        }
    }

    private var studioFineControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if rule.style.usesPeriod {
                LightingSliderRow(
                    title: "完整周期",
                    value: Binding(
                        get: { rule.periodSeconds },
                        set: { var next = rule; next.periodSeconds = $0; onStageChange(next) }
                    ),
                    range: 0.4...6.0,
                    step: 0.05,
                    readout: String(format: "%.2fs", rule.periodSeconds),
                    onCommit: onCommitChange
                )
            }
            if rule.style == .flash {
                LightingSliderRow(
                    title: "亮灯时长",
                    value: Binding(
                        get: { rule.flashOnSeconds },
                        set: { var next = rule; next.flashOnSeconds = $0; onStageChange(next) }
                    ),
                    range: 0.10...1.50,
                    step: 0.05,
                    readout: String(format: "%.2fs", rule.flashOnSeconds),
                    onCommit: onCommitChange
                )
                LightingSliderRow(
                    title: "灭灯间隔",
                    value: Binding(
                        get: { rule.flashGapSeconds },
                        set: { var next = rule; next.flashGapSeconds = $0; onStageChange(next) }
                    ),
                    range: 0.10...1.00,
                    step: 0.05,
                    readout: String(format: "%.2fs", rule.flashGapSeconds),
                    onCommit: onCommitChange
                )
            }
            if rule.style.usesPeriod {
                LightingSliderRow(
                    title: "最低亮度",
                    value: Binding(
                        get: { rule.minBrightness },
                        set: { var next = rule; next.minBrightness = $0; onStageChange(next) }
                    ),
                    range: 0.05...0.70,
                    step: 0.05,
                    readout: "\(Int((rule.minBrightness * 100).rounded()))%",
                    onCommit: onCommitChange
                )
            }
            LightingSliderRow(
                title: rule.style == .steady ? "常亮亮度" : "最高亮度",
                value: Binding(
                    get: { rule.maxBrightness },
                    set: { var next = rule; next.maxBrightness = $0; onStageChange(next) }
                ),
                range: 0.20...1.00,
                step: 0.05,
                readout: "\(Int((rule.maxBrightness * 100).rounded()))%",
                onCommit: onCommitChange
            )
        }
    }

    private var compactFineControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if rule.style == .flash {
                HStack(spacing: 8) {
                    Text("脉冲次数")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .frame(width: 64, alignment: .leading)
                    Stepper("\(rule.flashCount) 次", value: Binding(
                        get: { rule.flashCount },
                        set: { var next = rule; next.flashCount = $0; onChange(next) }
                    ), in: 1...10)
                    .font(.system(size: 11.5, design: .monospaced))
                }
            } else if rule.style.usesPeriod {
                HStack(spacing: 8) {
                    Text("动效速度")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DeckPalette.textSecondary)
                        .frame(width: 64, alignment: .leading)
                    HStack(spacing: 6) {
                        ForEach(AmbientSpeedPreset.allCases) { preset in
                            compactSpeedChip(preset)
                        }
                    }
                }
            }

            LightingSliderRow(
                title: "最高亮度",
                value: Binding(
                    get: { rule.maxBrightness },
                    set: { var next = rule; next.maxBrightness = $0; onStageChange(next) }
                ),
                range: 0.20...1.0,
                step: 0.05,
                readout: "\(Int((rule.maxBrightness * 100).rounded()))%",
                titleWidth: 64,
                readoutWidth: 34,
                readoutWeight: .regular,
                readoutColor: DeckPalette.textSecondary,
                spacing: 8,
                onCommit: onCommitChange
            )
        }
    }

    private func compactSpeedChip(_ preset: AmbientSpeedPreset) -> some View {
        let active = activeSpeedPreset == preset
        return Button(preset.title) {
            onChange(preset.applying(to: rule))
        }
        .font(.system(size: 11, weight: active ? .semibold : .medium))
        .foregroundStyle(active ? DeckPalette.accent : DeckPalette.textSecondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            active ? DeckPalette.accentSoft : DeckPalette.surface,
            in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .strokeBorder(active ? DeckPalette.accent.opacity(0.45) : DeckPalette.border, lineWidth: 0.8)
        )
        .buttonStyle(.plain)
    }
}

// MARK: - Priority Drag-and-Drop Delegate

/// Shared drag-and-drop reorder delegate for both Mac Top Light and MADE90 state priority lists.
/// Persists immediately via `onReorder` when a dragged row is dropped onto another row.
struct AmbientPriorityDropDelegate: DropDelegate {
    let targetKey: AmbientStateKey
    @Binding var draggingKey: AmbientStateKey?
    @Binding var dropTargetKey: AmbientStateKey?
    let onReorder: @MainActor @Sendable (AmbientStateKey, AmbientStateKey) -> Void

    func dropEntered(info: DropInfo) {
        guard draggingKey != targetKey else { return }
        if dropTargetKey != targetKey {
            dropTargetKey = targetKey
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if dropTargetKey == targetKey {
            dropTargetKey = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let target = targetKey
        if let source = draggingKey {
            draggingKey = nil
            dropTargetKey = nil
            guard source != target else { return false }
            let reorder = onReorder
            MainActor.assumeIsolated {
                reorder(source, target)
            }
            return true
        }
        dropTargetKey = nil
        guard let provider = info.itemProviders(for: [UTType.plainText]).first else {
            return false
        }
        let reorder = onReorder
        provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
            let raw: String?
            if let text = item as? String {
                raw = text
            } else if let data = item as? Data {
                raw = String(data: data, encoding: .utf8)
            } else if let nsString = item as? NSString {
                raw = nsString as String
            } else {
                raw = nil
            }
            guard let raw, let source = AmbientStateKey(rawValue: raw), source != target else { return }
            Task { @MainActor in
                reorder(source, target)
            }
        }
        return true
    }
}

extension View {
    /// Shared drag-and-drop priority reordering behavior for both MADE90 and Mac Top Light lists.
    func ambientPriorityReorderable(
        key: AmbientStateKey,
        draggingKey: Binding<AmbientStateKey?>,
        dropTargetKey: Binding<AmbientStateKey?>,
        onReorder: @escaping @MainActor @Sendable (AmbientStateKey, AmbientStateKey) -> Void
    ) -> some View {
        self
            .onDrag {
                draggingKey.wrappedValue = key
                return NSItemProvider(object: key.rawValue as NSString)
            }
            .onDrop(
                of: [UTType.plainText],
                delegate: AmbientPriorityDropDelegate(
                    targetKey: key,
                    draggingKey: draggingKey,
                    dropTargetKey: dropTargetKey,
                    onReorder: { source, target in
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                            onReorder(source, target)
                        }
                    }
                )
            )
    }
}
