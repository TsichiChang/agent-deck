import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import Combine
import Foundation
import SwiftUI

/// Pure, testable presentation & keyboard-navigation model for the Quick Switcher floating panel.
@MainActor
public final class QuickSwitcherModel: ObservableObject, DisplaySurface {
    public let surfaceID: String = "quick-switcher"
    public static let panelWidth: CGFloat = 596
    public static let minPanelHeight: CGFloat = 260
    public static let maxPanelHeight: CGFloat = 428

    public static func preferredPanelHeight(
        resultCount: Int,
        hasStatusHint: Bool = false
    ) -> CGFloat {
        let chromeHeight: CGFloat = 98 + (hasStatusHint ? 32 : 0)
        let clampedCount = max(0, resultCount)
        let rowHeight: CGFloat = 54
        let rowSpacing: CGFloat = 4
        let contentHeight: CGFloat = clampedCount == 0
            ? 0
            : CGFloat(clampedCount) * rowHeight + CGFloat(clampedCount - 1) * rowSpacing
        let raw = chromeHeight + contentHeight
        return min(maxPanelHeight, max(minPanelHeight, raw.rounded()))
    }

    static func statusDotToken(for item: Item) -> DeckAdaptiveColor {
        DeckPalette.resolvedStatusDotToken(hex: item.projected.stateColorHex, state: item.session.displayState)
    }

    public enum Scope: String, CaseIterable, Identifiable, Sendable {
        case all
        case unboundOnly

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .all: "全部"
            case .unboundOnly: "未设快捷入口"
            }
        }
    }

    public struct Item: Equatable, Identifiable, Sendable {
        public let projected: DeckSurfaceSessionItem
        public var session: DeckSession { projected.session }
        public var id: String { projected.id }
        public let matchingAnchors: [DeckAnchor]
        public var isUnboundFromAnchors: Bool { matchingAnchors.isEmpty }
        public let matchScore: Int
    }

    public enum SubmitOutcome: Equatable, Sendable {
        case jumpedAndShouldDismiss(DeckSession, HostJumpOutcome)
        case jumpFailed(HostJumpOutcome)
        case statusOnlyHint(String)
        case noSelection
    }

    public enum EscapeAction: Equatable, Sendable {
        case shouldDismiss
    }

    // DeckStore holds only weak DisplaySurface references and our Combine sink captures [weak self],
    // so a strong reference here avoids retain cycles while eliminating unowned teardown traps.
    public let store: DeckStore
    @Published public private(set) var snapshot: DeckSurfaceSnapshot = .empty
    @Published public var query: String = "" {
        didSet {
            statusHint = nil
            let clearedToEmpty = isQueryEmpty && !oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            rebuildResults(resetSelection: clearedToEmpty)
        }
    }
    @Published public var scope: Scope = .all {
        didSet {
            statusHint = nil
            rebuildResults()
        }
    }
    @Published public var prioritizeUnbound: Bool = true {
        didSet { rebuildResults() }
    }
    @Published public private(set) var results: [Item] = []
    @Published public private(set) var selectedSessionID: String?
    @Published public private(set) var statusHint: String?
    @Published public private(set) var focusTrigger: Int = 0
    @Published public private(set) var searchFocusRequestCount: Int = 0

    private var preferencesCancellable: AnyCancellable?

    public init(store: DeckStore) {
        self.store = store
        self.snapshot = store.surfaceSnapshot
        store.registerSurface(self)
        rebuildResults()

        preferencesCancellable = store.preferencesSlice.$preferences
            .map(\.anchors)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] anchors in
                self?.rebuildResults(anchors: anchors)
            }
    }

    public func render(snapshot: DeckSurfaceSnapshot) {
        self.snapshot = snapshot
        rebuildResults()
    }

    public static func defaultSelectionID(
        in items: [Item],
        preferJumpable: Bool = true
    ) -> String? {
        if preferJumpable,
           let firstJumpable = items.first(where: { $0.session.host.supportsJump }) {
            return firstJumpable.id
        }
        return items.first?.id
    }

    private var isQueryEmpty: Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var preferredPanelHeight: CGFloat {
        Self.preferredPanelHeight(
            resultCount: results.count,
            hasStatusHint: statusHint != nil
        )
    }

    public var selectedItem: Item? {
        guard !results.isEmpty else { return nil }
        if let id = selectedSessionID, let match = results.first(where: { $0.id == id }) {
            return match
        }
        if let fallbackID = Self.defaultSelectionID(in: results, preferJumpable: isQueryEmpty),
           let fallback = results.first(where: { $0.id == fallbackID }) {
            return fallback
        }
        return results.first
    }

    public func resetForPresentation(defaultScope: Scope? = nil) {
        statusHint = nil
        if let defaultScope {
            scope = defaultScope
        }
        if query != "" {
            query = ""
        } else {
            rebuildResults(resetSelection: true)
        }
        selectedSessionID = Self.defaultSelectionID(in: results, preferJumpable: true)
        focusTrigger &+= 1
        searchFocusRequestCount &+= 1
    }

    package func requestSearchFieldFocus() {
        searchFocusRequestCount &+= 1
    }

    public func toggleScope() {
        scope = (scope == .all) ? .unboundOnly : .all
    }

    public func select(sessionID: String) {
        guard results.contains(where: { $0.id == sessionID }) else { return }
        statusHint = nil
        selectedSessionID = sessionID
    }

    public func moveSelection(by delta: Int) {
        guard !results.isEmpty else {
            selectedSessionID = nil
            return
        }
        statusHint = nil
        guard let current = selectedSessionID,
              let currentIndex = results.firstIndex(where: { $0.id == current }) else {
            selectedSessionID = delta >= 0 ? results.first?.id : results.last?.id
            return
        }
        let count = results.count
        let nextIndex = ((currentIndex + delta) % count + count) % count
        selectedSessionID = results[nextIndex].id
    }

    @discardableResult
    public func submitSelection() async -> SubmitOutcome {
        guard let target = selectedItem?.session else {
            return .noSelection
        }
        return await submit(target)
    }

    fileprivate func submit(_ target: DeckSession) async -> SubmitOutcome {
        guard target.host.supportsJump else {
            let hint = "\(target.host.displayName)：\(DeckHost.statusOnlyHint)"
            statusHint = hint
            return .statusOnlyHint(hint)
        }
        statusHint = nil
        let presentation = focusTrigger
        let outcome = await store.jumpSilently(to: target)
        guard outcome.didJump else {
            if presentation == focusTrigger, selectedSessionID == target.id {
                statusHint = "按回车重试 · \(outcome.userMessage ?? "未能打开会话")"
            }
            return .jumpFailed(outcome)
        }
        return .jumpedAndShouldDismiss(target, outcome)
    }

    public func handleEscape() -> EscapeAction {
        statusHint = nil
        return .shouldDismiss
    }

    // MARK: - Search & Ranking

    private func rebuildResults(
        anchors overrideAnchors: [DeckAnchor]? = nil,
        resetSelection: Bool = false
    ) {
        let anchors = overrideAnchors ?? store.preferencesSlice.preferences.anchors
        let anchorsBySessionID = anchors.isEmpty
            ? [:]
            : AnchorCoordinator().anchorsBySessionID(anchors: anchors, in: snapshot.sessions)
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        var matchedItems: [Item] = []
        matchedItems.reserveCapacity(snapshot.sessions.count)

        for projected in snapshot.projectedItems {
            let session = projected.session
            let matchingAnchors = anchorsBySessionID[session.id] ?? []
            if scope == .unboundOnly && !matchingAnchors.isEmpty {
                continue
            }

            let score: Int
            if tokens.isEmpty {
                score = 0
            } else if let computed = Self.scoreMatch(
                tokens: tokens,
                projected: projected,
                anchors: matchingAnchors
            ) {
                score = computed
            } else {
                continue
            }

            matchedItems.append(
                Item(
                    projected: projected,
                    matchingAnchors: matchingAnchors,
                    matchScore: score
                )
            )
        }

        matchedItems.sort { lhs, rhs in
            if !tokens.isEmpty && lhs.matchScore != rhs.matchScore {
                return lhs.matchScore > rhs.matchScore
            }
            let lTier = DeckStore.anchorUrgencyTier(for: lhs.session)
            let rTier = DeckStore.anchorUrgencyTier(for: rhs.session)
            if lTier != rTier {
                return lTier < rTier
            }
            if prioritizeUnbound && lhs.isUnboundFromAnchors != rhs.isUnboundFromAnchors {
                return lhs.isUnboundFromAnchors && !rhs.isUnboundFromAnchors
            }
            if lhs.session.host.supportsJump != rhs.session.host.supportsJump {
                return lhs.session.host.supportsJump && !rhs.session.host.supportsJump
            }
            let cmp = DeckSession.compareUpdatedAtDescending(lhs.session, rhs.session)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.id < rhs.id
        }

        results = matchedItems
        if !resetSelection,
           let current = selectedSessionID,
           results.contains(where: { $0.id == current }) {
            // Preserve current selection
        } else {
            selectedSessionID = Self.defaultSelectionID(
                in: results,
                preferJumpable: tokens.isEmpty
            )
        }
    }

    private static func scoreMatch(
        tokens: [String],
        projected: DeckSurfaceSessionItem,
        anchors: [DeckAnchor]
    ) -> Int? {
        let session = projected.session
        var fields: [(text: String, weight: Int)] = [
            (session.title.lowercased(), 120),
            ((session.branchLabel ?? "").lowercased(), 90),
            (projected.workspaceName.lowercased(), 105),
            (session.harness.displayName.lowercased(), 85),
            (session.harness.shortLabel.lowercased(), 85),
            (session.harness.rawValue.lowercased(), 85),
            (session.host.displayName.lowercased(), 85),
            (session.host.shortLabel.lowercased(), 85),
            (session.host.kind.rawValue.lowercased(), 85),
            (session.displayStateTitle.lowercased(), 75),
            (session.isCancelled ? "cancelled" : session.displayState.rawValue.lowercased(), 75),
            ((projected.blockingSummary ?? session.summary ?? "").lowercased(), 70),
            (projected.workspacePath.lowercased(), 60)
        ]
        for anchor in anchors {
            fields.append((anchor.label.lowercased(), 95))
        }

        var totalScore = 0
        for token in tokens {
            var bestForToken: Int?
            for (fieldText, weight) in fields where !fieldText.isEmpty {
                if fieldText == token {
                    bestForToken = max(bestForToken ?? 0, weight + 60)
                } else if fieldText.hasPrefix(token) {
                    bestForToken = max(bestForToken ?? 0, weight + 40)
                } else if fieldText.contains(token) {
                    bestForToken = max(bestForToken ?? 0, weight + 20)
                } else if let fuzzyBonus = subsequenceScore(needle: token, haystack: fieldText) {
                    bestForToken = max(bestForToken ?? 0, max(10, weight / 2 + fuzzyBonus))
                }
            }
            guard let matchedScore = bestForToken else {
                return nil
            }
            totalScore += matchedScore
        }
        return totalScore
    }

    private static func subsequenceScore(needle: String, haystack: String) -> Int? {
        guard needle.count >= 2 else { return nil }
        var hIndex = haystack.startIndex
        var consecutive = 0
        var bonus = 0
        for ch in needle {
            guard let found = haystack[hIndex...].firstIndex(of: ch) else {
                return nil
            }
            if found == hIndex {
                consecutive += 1
                bonus += consecutive * 3
            } else {
                consecutive = 0
            }
            hIndex = haystack.index(after: found)
        }
        return bonus
    }
}

// MARK: - Non-Activating Spotlight-Style Floating Panel Controller

@MainActor
package final class QuickSwitcherPanelController: NSObject {
    package let model: QuickSwitcherModel
    private let userDefaults: UserDefaults
    private let panelHost: FloatingPanelHost<NSHostingController<AnyView>>
    private var layoutCancellable: AnyCancellable?

    var hasActiveLayoutObserver: Bool {
        layoutCancellable != nil
    }

    var currentPanelFrame: NSRect? {
        panelHost.panel?.frame
    }

    package static func topAnchoredFrame(
        currentFrame: NSRect,
        targetHeight: CGFloat,
        visibleScreenFrame: NSRect?
    ) -> NSRect {
        let clampedHeight = min(
            QuickSwitcherModel.maxPanelHeight,
            max(QuickSwitcherModel.minPanelHeight, targetHeight.rounded())
        )
        let topEdge = currentFrame.maxY
        var nextY = topEdge - clampedHeight
        if let visible = visibleScreenFrame {
            nextY = max(visible.minY + 24, min(visible.maxY - clampedHeight - 24, nextY))
        }
        return NSRect(
            x: currentFrame.origin.x,
            y: nextY.rounded(),
            width: currentFrame.width,
            height: clampedHeight
        )
    }

    package var onVisibilityChanged: ((Bool) -> Void)? {
        get { panelHost.onVisibilityChanged }
        set { panelHost.onVisibilityChanged = newValue }
    }

    package var visibility: DeckWindowVisibility {
        panelHost.visibility
    }

    package convenience init(store: DeckStore, userDefaults: UserDefaults = .standard) {
        self.init(
            store: store,
            userDefaults: userDefaults,
            monitorBackend: LiveDismissMonitorBackend.shared,
            currentProcessIdentifier: { ProcessInfo.processInfo.processIdentifier }
        )
    }

    init(
        store: DeckStore,
        userDefaults: UserDefaults = .standard,
        monitorBackend: any DismissMonitorBackend = LiveDismissMonitorBackend.shared,
        currentProcessIdentifier: @escaping @Sendable () -> pid_t = { ProcessInfo.processInfo.processIdentifier }
    ) {
        self.model = QuickSwitcherModel(store: store)
        self.userDefaults = userDefaults
        self.panelHost = FloatingPanelHost(
            configuration: .spotlightUtility,
            monitorBackend: monitorBackend,
            currentProcessIdentifier: currentProcessIdentifier
        )
        super.init()
    }

    package var isVisible: Bool {
        panelHost.isVisible
    }

    package func toggle() {
        if isVisible {
            close()
        } else {
            show()
        }
    }

    package func show() {
        model.resetForPresentation()
        presentPanel()
    }

    private func presentPanel() {
        ensurePanel()
        let size = NSSize(
            width: QuickSwitcherModel.panelWidth,
            height: model.preferredPanelHeight
        )
        // Show without calling NSApp.activate so the active Host app stays active underneath!
        panelHost.show(frame: centeredTopThirdFrame(size: size))
        model.requestSearchFieldFocus()
        installLayoutObserver()
        installMonitors()
    }

    package func close() {
        layoutCancellable = nil
        panelHost.close()
    }

    private func ensurePanel() {
        let panel = panelHost.ensurePanel(
            initialRect: NSRect(
                x: 0,
                y: 0,
                width: QuickSwitcherModel.panelWidth,
                height: model.preferredPanelHeight
            )
        ) {
            NSHostingController(rootView: AnyView(makeView().defaultAppStorage(userDefaults)))
        }
        panel.title = "搜索会话"
        panel.setAccessibilityIdentifier(DeckAccessibilityID.quickSwitcherPanel)
    }

    private func installLayoutObserver() {
        layoutCancellable = Publishers.CombineLatest(
            model.$results.map(\.count).removeDuplicates(),
            model.$statusHint.map { $0 != nil }.removeDuplicates()
        )
        .dropFirst()
        .sink { [weak self] count, hasHint in
            self?.resizePanelToPreferredHeight(
                QuickSwitcherModel.preferredPanelHeight(
                    resultCount: count,
                    hasStatusHint: hasHint
                )
            )
        }
    }

    private func resizePanelToPreferredHeight(_ targetHeight: CGFloat) {
        guard isVisible || panelHost.visibility.isVisible,
              let panel = panelHost.panel else { return }
        guard abs(panel.frame.height - targetHeight) > 0.5 else { return }
        let visibleFrame = (panel.screen ?? FloatingPanelHost<NSHostingController<AnyView>>.activeScreen())?.visibleFrame
        let nextFrame = Self.topAnchoredFrame(
            currentFrame: panel.frame,
            targetHeight: targetHeight,
            visibleScreenFrame: visibleFrame
        )
        panel.setFrame(nextFrame, display: true)
    }

    private func makeView() -> QuickSwitcherView {
        QuickSwitcherView(
            model: model,
            visibility: panelHost.visibility,
            onActivateItem: { [weak self] item in
                self?.activateItem(item)
            },
            onClose: { [weak self] in
                self?.close()
            }
        )
    }

    private func activateItem(_ item: QuickSwitcherModel.Item) {
        model.select(sessionID: item.id)
        submitCurrentSelection()
    }

    private func submitCurrentSelection() {
        guard let target = model.selectedItem?.session else { return }
        let presentation = model.focusTrigger
        // Release focus before the jump. On failure keep the search and the original target.
        if target.host.supportsJump { close() }
        Task { @MainActor [weak self, model] in
            guard case .jumpFailed = await model.submit(target),
                  model.focusTrigger == presentation, model.selectedSessionID == target.id else { return }
            self?.presentPanel()
        }
    }

    private func centeredTopThirdFrame(size: NSSize) -> NSRect {
        guard let screen = FloatingPanelHost<NSHostingController<AnyView>>.activeScreen() else {
            return NSRect(origin: .zero, size: size)
        }
        let visible = screen.visibleFrame
        let x = visible.midX - size.width * 0.5
        let topAnchor = visible.minY + visible.height * 0.78
        let y = max(visible.minY + 24, min(visible.maxY - size.height - 24, topAnchor - size.height))
        return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    private func installMonitors() {
        panelHost.dismissMonitors.install(
            globalMask: DismissMonitorToken.defaultMouseMask,
            onGlobalEvent: { [weak self] in
                guard let self, self.isVisible || self.panelHost.visibility.isVisible else { return }
                if self.panelHost.isPointOutsidePanel(NSEvent.mouseLocation) {
                    self.close()
                }
            },
            localMask: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown],
            onLocalEvent: { [weak self] event in
                guard let self, self.isVisible, let panel = self.panelHost.panel else {
                    return event
                }
                if event.type != .keyDown {
                    if event.window !== panel {
                        self.close()
                    }
                    return event
                }
                guard event.window === panel else {
                    return event
                }
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

                switch event.keyCode {
                case 53: // Escape
                    if self.model.handleEscape() == .shouldDismiss {
                        self.close()
                    }
                    return nil
                case 125: // Down Arrow
                    self.model.moveSelection(by: 1)
                    return nil
                case 126: // Up Arrow
                    self.model.moveSelection(by: -1)
                    return nil
                case 48: // Tab -> toggle All / Unbound scope
                    if !mods.contains(.command) && !mods.contains(.option) && !mods.contains(.control) {
                        self.model.toggleScope()
                        return nil
                    }
                case 36, 76: // Return / Keypad Enter
                    self.submitCurrentSelection()
                    return nil
                default:
                    if mods == [.control], let ch = event.charactersIgnoringModifiers?.lowercased() {
                        if ch == "n" {
                            self.model.moveSelection(by: 1)
                            return nil
                        } else if ch == "p" {
                            self.model.moveSelection(by: -1)
                            return nil
                        }
                    }
                }
                return event
            },
            onOtherApplicationActivated: { [weak self] in
                guard let self, self.isVisible || self.panelHost.visibility.isVisible else { return }
                self.close()
            }
        )
    }
}

// MARK: - Auto-Focusing AppKit Search TextField + Quick Switcher SwiftUI View

@MainActor
private final class AutoFocusingNSTextField: NSTextField {
    var pendingFocus = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if pendingFocus, window != nil {
            scheduleFocus()
        }
    }

    func scheduleFocus() {
        pendingFocus = true
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            self.pendingFocus = false
            window.makeFirstResponder(self)
            if let editor = self.currentEditor() {
                editor.selectedRange = NSRange(location: self.stringValue.utf16.count, length: 0)
            }
        }
    }
}

private struct AutoFocusingSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusRequestCount: Int

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AutoFocusingSearchField
        var lastFocusRequestCount: Int = -1

        init(_ parent: AutoFocusingSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> AutoFocusingNSTextField {
        let field = AutoFocusingNSTextField(frame: .zero)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 15, weight: .medium)
        field.textColor = .labelColor
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.identifier = NSUserInterfaceItemIdentifier(DeckAccessibilityID.quickSwitcherSearchField)
        field.setAccessibilityIdentifier(DeckAccessibilityID.quickSwitcherSearchField)
        field.setAccessibilityLabel("搜索会话")
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: AutoFocusingNSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if context.coordinator.lastFocusRequestCount != focusRequestCount {
            context.coordinator.lastFocusRequestCount = focusRequestCount
            nsView.scheduleFocus()
        }
    }
}

struct QuickSwitcherView: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var model: QuickSwitcherModel
    @ObservedObject var visibility: DeckWindowVisibility
    let onActivateItem: (QuickSwitcherModel.Item) -> Void
    let onClose: () -> Void
    @AppStorage(DeckAppearance.storageKey) private var appearanceRaw = DeckAppearance.system.rawValue

    private var appearance: DeckAppearance {
        DeckAppearance(rawValue: appearanceRaw) ?? .system
    }

    var body: some View {
        VStack(spacing: 0) {
            searchHeader
            Rectangle()
                .fill(scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.08))
                .frame(height: 1)

            if let hint = model.statusHint {
                HStack(spacing: 7) {
                    Image(systemName: "eye")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DeckPalette.signalAmber)
                    Text(hint)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DeckPalette.textPrimary)
                        .lineLimit(1)
                        .accessibilityIdentifier(DeckAccessibilityID.quickSwitcherStatusHint)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7.5)
                .background(DeckPalette.surfaceRecessed.opacity(0.75))
            }

            resultsList

            Rectangle()
                .fill(scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07))
                .frame(height: 1)
            footerHints
        }
        .frame(width: QuickSwitcherModel.panelWidth, height: model.preferredPanelHeight)
        .frostedPanelChrome(
            cornerRadius: 16,
            darkTintOpacity: 0.82,
            lightTintOpacity: 0.82
        )
        .environment(\.deckWindowVisible, visibility.isVisible)
        .preferredColorScheme(appearance.colorScheme)
    }

    private var searchHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DeckPalette.accent)

            AutoFocusingSearchField(
                text: $model.query,
                placeholder: "搜索会话、工作区或应用…",
                focusRequestCount: model.searchFocusRequestCount
            )
            .frame(maxWidth: .infinity, minHeight: 24, maxHeight: 24)

            if !model.query.isEmpty {
                DeckIconButton(
                    accessibilityLabel: "清空搜索内容",
                    help: "清空搜索（Esc）",
                    focusCornerRadius: 12
                ) {
                    model.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(DeckPalette.textTertiary)
                }
            }

            SegmentedPillBar(style: .translucent, spacing: 2, padding: 2, cornerRadius: 8) {
                ForEach(QuickSwitcherModel.Scope.allCases) { itemScope in
                    let active = model.scope == itemScope
                    Button {
                        model.scope = itemScope
                    } label: {
                        Text(itemScope.title)
                            .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? DeckPalette.accent : DeckPalette.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                active ? DeckPalette.surfaceElevated : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var resultsList: some View {
        Group {
            if model.results.isEmpty {
                QuickSwitcherEmptyStateView(
                    monitorStatusSlice: model.store.monitorStatusSlice,
                    hasSessions: !model.snapshot.sessions.isEmpty,
                    hasMonitorError: model.snapshot.hasMonitorError,
                    isUnboundScope: model.scope == .unboundOnly,
                    onSwitchToAll: { model.scope = .all }
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 4) {
                            ForEach(model.results) { item in
                                quickRow(item)
                                    .id(item.id)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    }
                    .onAppear {
                        if let currentID = model.selectedSessionID {
                            proxy.scrollTo(currentID, anchor: .center)
                        }
                    }
                    .onChange(of: model.focusTrigger) { _, _ in
                        if let currentID = model.selectedSessionID {
                            proxy.scrollTo(currentID, anchor: .center)
                        }
                    }
                    .onChange(of: model.selectedSessionID) { _, nextID in
                        if let nextID {
                            withAnimation(.easeOut(duration: 0.1)) {
                                proxy.scrollTo(nextID, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func quickRow(_ item: QuickSwitcherModel.Item) -> some View {
        let session = item.session
        let selected = (model.selectedItem?.id == item.id)
        let signal = DeckSessionSignal(session: session)

        return Button {
            onActivateItem(item)
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(QuickSwitcherModel.statusDotToken(for: item).color)
                    .frame(width: 7.5, height: 7.5)

                KeycapBadge(
                    text: item.projected.harnessLabel,
                    highlighted: selected,
                    accent: DeckPalette.accentFill,
                    fontSize: 9.5
                )

                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 6) {
                        Text(session.title)
                            .font(.system(size: 13, weight: selected ? .semibold : .medium))
                            .foregroundStyle(DeckPalette.textPrimary)
                            .lineLimit(1)

                        ForEach(item.matchingAnchors) { anchor in
                            AnchorBadge(label: anchor.label, icon: "pin.fill")
                        }
                    }

                    let subtitle = [item.projected.subtitle, item.projected.blockingSummary]
                        .compactMap { $0 }.joined(separator: " · ")
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(DeckPalette.textSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                if !session.host.supportsJump {
                    Text("仅查看")
                        .font(.system(size: DeckTypography.minimumMetadataSize, weight: .medium))
                        .foregroundStyle(DeckPalette.textTertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DeckPalette.surfaceRecessed, in: Capsule())
                }
                if session.host.supportsJump || session.confirmedResult != nil || session.displayState == .stale {
                    QuietStatusLabel(
                        title: signal.compactLabel,
                        dotColor: signal.dotColor,
                        textColor: signal.textColor
                    )
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8.5)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        selected ? DeckPalette.surfaceElevated : Color.clear
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? DeckPalette.accent.opacity(0.75) : .clear, lineWidth: 1.15)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(item.projected.sessionHelp)
        .accessibilityIdentifier(DeckAccessibilityID.quickSwitcherRow(session.id))
        .accessibilityValue(selected ? "已选中" : "未选中")
    }

    private var footerHints: some View {
        HStack(spacing: 12) {
            Text("↑↓ 选择")
            Text("↩ 打开会话")
            Text("⇥ 切换范围")
            Spacer()
            Text("\(model.results.count) 个会话")
                .monospacedDigit()
                .accessibilityIdentifier(DeckAccessibilityID.quickSwitcherResultCount)
            Button("Esc 关闭", action: onClose)
                .buttonStyle(.plain)
                .accessibilityIdentifier(DeckAccessibilityID.quickSwitcherCloseButton)
        }
        .font(.system(size: DeckTypography.minimumMetadataSize, weight: .medium))
        .foregroundStyle(DeckPalette.textTertiary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

private struct QuickSwitcherEmptyStateView: View {
    @ObservedObject var monitorStatusSlice: MonitorStatusSlice
    let hasSessions: Bool
    let hasMonitorError: Bool
    let isUnboundScope: Bool
    let onSwitchToAll: () -> Void

    private var title: String {
        if hasSessions { return "没有匹配的会话" }
        if hasMonitorError { return "会话同步失败" }
        return monitorStatusSlice.lastRefresh == nil ? "正在同步会话…" : "暂无活跃会话"
    }

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "sparkle.magnifyingglass")
                .font(.system(size: 22))
                .foregroundStyle(DeckPalette.textTertiary)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(DeckPalette.textPrimary)
            if isUnboundScope && hasSessions {
                Button("切换到全部（⇥）", action: onSwitchToAll)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(DeckPalette.accent)
                    .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

