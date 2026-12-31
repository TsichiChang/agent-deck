@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
import XCTest

/// End-to-end UX contract suite for Ticket #19:
/// 1. Quick Switcher default focus prioritizes jumpable Host (most urgent jumpable Session) over read-only terminals.
/// 2. Quick Switcher light-mode idle status dot contrast (>= 3:1) and compact adaptive height (260–428pt).
/// 3. Global hotkey auto-enable on first recorded binding (including Anchors) with explicit feedback and clean Layer-3 revert.
/// 4. Accurate zero-binding copy (eliminating misleading "原有绑定已保留") and Menu Bar popover zero-binding guidance.
final class QuickSwitcherAndHotkeyUXTests: XCTestCase {
    // MARK: - Test Doubles

    private struct StaticHostResolver: SessionHostResolving {
        let hosts: [String: DeckHost]

        func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
            var map: [String: DeckHost] = [:]
            for session in snapshot.sessions {
                map[session.sessionId] = hosts[session.sessionId] ?? .statusOnly(kind: .unknownTerminal)
            }
            return ResolvedSnapshotHosts(hostsBySessionID: map)
        }
    }

    @MainActor
    private final class RecordingHostRouter: HostRouting, @unchecked Sendable {
        var jumpedSessionIDs: [String] = []

        func jump(to session: DeckSession, t3Enabled: Bool) async -> HostJumpOutcome {
            guard session.host.supportsJump else {
                return .statusOnly(hostName: session.host.displayName, message: DeckHost.statusOnlyHint)
            }
            jumpedSessionIDs.append(session.id)
            return .jumped(host: session.host.kind, detail: session.id, destination: .session(session.host))
        }

        func jumpToT3Thread(
            threadId: String,
            environmentId: String?,
            fallbackWorkspacePath: String?,
            t3Enabled: Bool
        ) async -> HostJumpOutcome {
            .jumped(host: .t3, detail: threadId)
        }

        func openNewSessionInHost(
            workspacePath: String,
            preferredHost: DeckHostKind,
            t3Enabled: Bool
        ) async -> HostJumpOutcome {
            .jumped(host: preferredHost, detail: workspacePath)
        }
    }

    // MARK: - Slice 1: Quick Switcher Jumpable-First Default Focus

    @MainActor
    func testQuickSwitcherMixedReadOnlyAndJumpableDefaultsFocusToMostUrgentJumpableAndJumpsOnSubmit() async throws {
        let router = RecordingHostRouter()
        let resolver = StaticHostResolver(hosts: [
            "claude:iterm-wait": .statusOnly(kind: .iterm2),
            "codex:term-err": .statusOnly(kind: .terminalApp),
            "pi:wez-err": .wezterm(paneId: "7", unixSocket: "/tmp/wez.sock"),
            "claude:t3-work": .t3(T3ThreadIdentity(threadId: "t3-1", projectId: "p-1", workspaceRoot: "/tmp/repo-b")),
            "agy:vscode-idle": .vscode(workspacePath: "/tmp/repo-c")
        ])
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: resolver,
            hostRouter: router,
            readStateStore: InMemorySessionReadStateStore()
        )

        let switcher = QuickSwitcherModel(store: store)
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:00:10.000Z",
            sessions: [
                TestSupport.aggregate(
                    id: "claude:iterm-wait",
                    harness: .claude,
                    state: .waitingInput,
                    cwd: "/tmp/repo-ro1",
                    title: "iTerm Approval",
                    updatedAt: "2026-12-29T08:00:09.000Z",
                    blockerSummary: "Approve shell command"
                ),
                TestSupport.aggregate(
                    id: "codex:term-err",
                    harness: .codex,
                    state: .error,
                    reason: "runtime_error",
                    cwd: "/tmp/repo-ro2",
                    title: "Terminal Crash",
                    updatedAt: "2026-12-29T08:00:08.000Z"
                ),
                TestSupport.aggregate(
                    id: "pi:wez-err",
                    harness: .pi,
                    state: .error,
                    reason: "runtime_error",
                    cwd: "/tmp/repo-wez",
                    title: "WezTerm Build Error",
                    updatedAt: "2026-12-29T08:00:07.000Z"
                ),
                TestSupport.aggregate(
                    id: "claude:t3-work",
                    harness: .claude,
                    state: .working,
                    cwd: "/tmp/repo-b",
                    title: "T3 Working",
                    updatedAt: "2026-12-29T08:00:06.000Z"
                ),
                TestSupport.aggregate(
                    id: "agy:vscode-idle",
                    harness: .agy,
                    state: .idle,
                    cwd: "/tmp/repo-c",
                    title: "VS Code Idle",
                    updatedAt: "2026-12-29T08:00:05.000Z"
                )
            ]
        ))

        // Urgent read-only session remains visible at top of urgency-sorted list,
        // while default focus automatically targets the highest-urgency jumpable Host session.
        XCTAssertEqual(switcher.results.first?.id, "claude:iterm-wait")
        XCTAssertEqual(switcher.selectedSessionID, "pi:wez-err")
        XCTAssertEqual(switcher.selectedItem?.id, "pi:wez-err")
        XCTAssertEqual(
            QuickSwitcherModel.defaultSelectionID(in: switcher.results, preferJumpable: true),
            "pi:wez-err"
        )

        // Manually moving to a read-only row is preserved during monitor ticks,
        // and reopening via resetForPresentation() restores jumpable-first focus.
        switcher.select(sessionID: "claude:iterm-wait")
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-wait")
        switcher.render(snapshot: store.surfaceSnapshot)
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-wait")

        switcher.resetForPresentation()
        XCTAssertEqual(switcher.selectedSessionID, "pi:wez-err")
        XCTAssertEqual(switcher.selectedItem?.id, "pi:wez-err")

        // Pressing Return immediately jumps to the jumpable Host, acknowledges its unseen error,
        // and signals dismissal.
        let outcome = await switcher.submitSelection()
        if case .jumpedAndShouldDismiss(let session, let jumpOutcome) = outcome {
            XCTAssertEqual(session.id, "pi:wez-err")
            XCTAssertTrue(jumpOutcome.didJump)
        } else {
            XCTFail("Expected immediate .jumpedAndShouldDismiss, got \(outcome)")
        }
        XCTAssertEqual(router.jumpedSessionIDs, ["pi:wez-err"])

        // Once the jumped error is acknowledged, reopening via resetForPresentation() advances
        // default focus to the next highest-urgency jumpable session instead of a read-only row.
        switcher.select(sessionID: "claude:iterm-wait")
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-wait")
        switcher.resetForPresentation()
        XCTAssertEqual(switcher.selectedSessionID, "claude:t3-work")
        XCTAssertEqual(switcher.selectedItem?.id, "claude:t3-work")
    }

    @MainActor
    func testQuickSwitcherFallsBackToReadOnlyOnlyWhenAllVisibleSessionsAreReadOnlyAndResetsOnQueryClear() async throws {
        let router = RecordingHostRouter()
        let resolver = StaticHostResolver(hosts: [
            "claude:iterm-only": .statusOnly(kind: .iterm2),
            "codex:term-only": .statusOnly(kind: .terminalApp),
            "claude:t3-anchored": .t3(T3ThreadIdentity(threadId: "t3-anchored", projectId: "p-a", workspaceRoot: "/tmp/anchored-repo"))
        ])
        var prefs = DeckPreferences(projects: [])
        prefs.anchors = [
            DeckAnchor(label: "Anchored", target: .workspace(path: "/tmp/anchored-repo", preferredHost: .t3))
        ]
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil,
            hostResolver: resolver,
            hostRouter: router,
            readStateStore: InMemorySessionReadStateStore()
        )
        let switcher = QuickSwitcherModel(store: store)

        // 1. All-read-only snapshot falls back to most urgent read-only session.
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:05:00.000Z",
            sessions: [
                TestSupport.aggregate(
                    id: "claude:iterm-only",
                    harness: .claude,
                    state: .waitingInput,
                    cwd: "/tmp/ro-1",
                    title: "iTerm Wait",
                    updatedAt: "2026-12-29T08:04:59.000Z"
                ),
                TestSupport.aggregate(
                    id: "codex:term-only",
                    harness: .codex,
                    state: .working,
                    cwd: "/tmp/ro-2",
                    title: "Terminal Work",
                    updatedAt: "2026-12-29T08:04:50.000Z"
                )
            ]
        ))

        switcher.resetForPresentation()
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-only")
        let readOnlyOutcome = await switcher.submitSelection()
        guard case .statusOnlyHint(let hint) = readOnlyOutcome else {
            return XCTFail("Expected .statusOnlyHint when all sessions are read-only, got \(readOnlyOutcome)")
        }
        XCTAssertTrue(hint.contains(DeckHost.statusOnlyHint))

        // 2. Adding a jumpable session + reopening shifts default selection to jumpable session.
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:06:00.000Z",
            sessions: [
                TestSupport.aggregate(
                    id: "claude:iterm-only",
                    harness: .claude,
                    state: .waitingInput,
                    cwd: "/tmp/ro-1",
                    title: "iTerm Wait",
                    updatedAt: "2026-12-29T08:05:59.000Z"
                ),
                TestSupport.aggregate(
                    id: "codex:term-only",
                    harness: .codex,
                    state: .working,
                    cwd: "/tmp/ro-2",
                    title: "Terminal Work",
                    updatedAt: "2026-12-29T08:05:50.000Z"
                ),
                TestSupport.aggregate(
                    id: "claude:t3-anchored",
                    harness: .claude,
                    state: .idle,
                    cwd: "/tmp/anchored-repo",
                    title: "T3 Anchored",
                    updatedAt: "2026-12-29T08:05:40.000Z"
                )
            ]
        ))

        switcher.resetForPresentation()
        XCTAssertEqual(switcher.selectedItem?.id, "claude:t3-anchored")

        // 3. Searching explicitly for a read-only session focuses it; clearing query returns focus to jumpable session.
        switcher.query = "iTerm"
        XCTAssertEqual(switcher.results.map(\.id), ["claude:iterm-only"])
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-only")

        switcher.query = ""
        XCTAssertEqual(switcher.selectedItem?.id, "claude:t3-anchored")

        // 4. Switching to `.unboundOnly` removes the anchored jumpable session, falling back cleanly to read-only.
        switcher.scope = .unboundOnly
        XCTAssertEqual(switcher.results.map(\.id), ["claude:iterm-only", "codex:term-only"])
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-only")
    }

    // MARK: - Slice 2: Quick Switcher Compact Adaptive Height & Light-Mode Idle Dot Contrast

    private final class StubDismissBackend: DismissMonitorBackend, @unchecked Sendable {
        func addGlobalMonitor(matching mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> Void) -> Any? { NSObject() }
        @MainActor
        func addLocalMonitor(matching mask: NSEvent.EventTypeMask, handler: @escaping @MainActor (NSEvent) -> NSEvent?) -> Any? { NSObject() }
        func removeEventMonitor(_ monitor: Any) {}
        func addWorkspaceActivationObserver(handler: @escaping @Sendable (pid_t?) -> Void) -> NSObjectProtocol { NSObject() }
        func removeWorkspaceObserver(_ observer: NSObjectProtocol) {}
    }

    @MainActor
    func testQuickSwitcherAdaptiveHeightStaysCompactForOneToThreeSessionsAndCapsAt428() throws {
        XCTAssertEqual(QuickSwitcherModel.panelWidth, 596)
        XCTAssertEqual(QuickSwitcherModel.minPanelHeight, 260)
        XCTAssertEqual(QuickSwitcherModel.maxPanelHeight, 428)

        let h0 = QuickSwitcherModel.preferredPanelHeight(resultCount: 0, hasStatusHint: false)
        let h1 = QuickSwitcherModel.preferredPanelHeight(resultCount: 1, hasStatusHint: false)
        let h2 = QuickSwitcherModel.preferredPanelHeight(resultCount: 2, hasStatusHint: false)
        let h3 = QuickSwitcherModel.preferredPanelHeight(resultCount: 3, hasStatusHint: false)
        let h4 = QuickSwitcherModel.preferredPanelHeight(resultCount: 4, hasStatusHint: false)
        let h5 = QuickSwitcherModel.preferredPanelHeight(resultCount: 5, hasStatusHint: false)
        let h6 = QuickSwitcherModel.preferredPanelHeight(resultCount: 6, hasStatusHint: false)
        let h12 = QuickSwitcherModel.preferredPanelHeight(resultCount: 12, hasStatusHint: false)

        // 0..3 active sessions remain compact (far below legacy hardcoded 428pt).
        XCTAssertEqual(h0, 260)
        XCTAssertEqual(h1, 260)
        XCTAssertEqual(h2, 260)
        XCTAssertGreaterThanOrEqual(h3, 260)
        XCTAssertLessThan(h3, 300)
        XCTAssertGreaterThan(h4, h3)
        XCTAssertGreaterThan(h5, h4)
        XCTAssertEqual(h6, 428)
        XCTAssertEqual(h12, 428)

        // Status hint adds vertical headroom for mid-size lists without exceeding 428pt.
        let h3Hint = QuickSwitcherModel.preferredPanelHeight(resultCount: 3, hasStatusHint: true)
        XCTAssertGreaterThan(h3Hint, h3)
        XCTAssertLessThanOrEqual(h3Hint, 428)
        XCTAssertEqual(QuickSwitcherModel.preferredPanelHeight(resultCount: 8, hasStatusHint: true), 428)

        // Top-anchored frame calculation preserves panel top edge (`maxY`) while clamping within visible screen bounds.
        let screenFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let initialFrame = NSRect(x: 422, y: 400, width: 596, height: 326)
        let shrunkFrame = QuickSwitcherPanelController.topAnchoredFrame(
            currentFrame: initialFrame,
            targetHeight: 260,
            visibleScreenFrame: screenFrame
        )
        XCTAssertEqual(shrunkFrame.width, 596)
        XCTAssertEqual(shrunkFrame.height, 260)
        XCTAssertEqual(shrunkFrame.maxY, initialFrame.maxY, accuracy: 0.5)

        let expandedFrame = QuickSwitcherPanelController.topAnchoredFrame(
            currentFrame: shrunkFrame,
            targetHeight: 428,
            visibleScreenFrame: screenFrame
        )
        XCTAssertEqual(expandedFrame.height, 428)
        XCTAssertEqual(expandedFrame.maxY, initialFrame.maxY, accuracy: 0.5)

        // Live QuickSwitcherPanelController sizes compactly on show() and adapts while open.
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: StaticHostResolver(hosts: [
                "s1": .vscode(workspacePath: "/tmp/r1"),
                "s2": .vscode(workspacePath: "/tmp/r2"),
                "s3": .vscode(workspacePath: "/tmp/r3"),
                "s4": .vscode(workspacePath: "/tmp/r4"),
                "s5": .vscode(workspacePath: "/tmp/r5"),
                "s6": .vscode(workspacePath: "/tmp/r6")
            ]),
            hostRouter: RecordingHostRouter(),
            readStateStore: InMemorySessionReadStateStore()
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:10:00.000Z",
            sessions: [
                TestSupport.aggregate(id: "s1", harness: .claude, state: .working, cwd: "/tmp/r1", title: "Alpha"),
                TestSupport.aggregate(id: "s2", harness: .codex, state: .idle, cwd: "/tmp/r2", title: "Beta")
            ]
        ))

        let controller = QuickSwitcherPanelController(
            store: store,
            monitorBackend: StubDismissBackend(),
            currentProcessIdentifier: { 1001 }
        )
        XCTAssertEqual(controller.model.preferredPanelHeight, 260)
        controller.show()
        defer { controller.close() }

        let openFrame = try XCTUnwrap(controller.currentPanelFrame)
        XCTAssertEqual(openFrame.width, 596, accuracy: 0.5)
        XCTAssertEqual(openFrame.height, 260, accuracy: 0.5)

        // Growing to 6 sessions expands panel to 428pt while preserving top edge.
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:11:00.000Z",
            sessions: (1...6).map { idx in
                TestSupport.aggregate(
                    id: "s\(idx)",
                    harness: .claude,
                    state: idx == 1 ? .working : .idle,
                    cwd: "/tmp/r\(idx)",
                    title: "Session \(idx)",
                    updatedAt: "2026-12-29T08:10:0\(idx).000Z"
                )
            }
        ))
        XCTAssertEqual(controller.model.preferredPanelHeight, 428)
        let expandedLive = try XCTUnwrap(controller.currentPanelFrame)
        XCTAssertEqual(expandedLive.height, 428, accuracy: 0.5)

        // Filtering down to 1 result shrinks back to compact 260pt.
        controller.model.query = "Session 1"
        XCTAssertEqual(controller.model.results.count, 1)
        XCTAssertEqual(controller.model.preferredPanelHeight, 260)
        let filteredLive = try XCTUnwrap(controller.currentPanelFrame)
        XCTAssertEqual(filteredLive.height, 260, accuracy: 0.5)

        controller.close()
        XCTAssertFalse(controller.hasActiveLayoutObserver)
    }

    @MainActor
    func testQuickSwitcherLightModeIdleStatusDotClearsWCAG3To1AndRendersOffscreenAtAdaptiveHeight() throws {
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: StaticHostResolver(hosts: [
                "claude:idle-vscode": .vscode(workspacePath: "/tmp/idle-repo"),
                "codex:ro-wait": .statusOnly(kind: .iterm2)
            ]),
            hostRouter: RecordingHostRouter(),
            readStateStore: InMemorySessionReadStateStore()
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:15:00.000Z",
            sessions: [
                TestSupport.aggregate(
                    id: "codex:ro-wait",
                    harness: .codex,
                    state: .waitingInput,
                    cwd: "/tmp/ro-repo",
                    title: "ReadOnly Waiting",
                    updatedAt: "2026-12-29T08:14:59.000Z"
                ),
                TestSupport.aggregate(
                    id: "claude:idle-vscode",
                    harness: .claude,
                    state: .idle,
                    cwd: "/tmp/idle-repo",
                    title: "Idle VS Code",
                    updatedAt: "2026-12-29T08:14:50.000Z"
                )
            ]
        ))

        let model = QuickSwitcherModel(store: store)
        model.resetForPresentation()
        let idleItem = try XCTUnwrap(model.results.first(where: { $0.id == "claude:idle-vscode" }))

        // Light-mode idle dot (including raw near-white LED colors E0E3E8 / F5F8FF) must clear >= 3.0:1
        // on unselected light panel surfaces AND on the bright 96% white selected row highlight.
        let dotToken = QuickSwitcherModel.statusDotToken(for: idleItem)
        let selectedRowOverlay = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.96)

        for mode: DeckPaletteAppearance in [.light, .highContrastLight] {
            let dotColor = dotToken.resolvedNSColor(for: mode)
            for surface in [DeckPalette.canvasToken, DeckPalette.surfaceToken, DeckPalette.surfaceRecessedToken] {
                let bg = surface.resolvedNSColor(for: mode)
                XCTAssertGreaterThanOrEqual(
                    WCAGContrast.ratio(dotColor, on: bg),
                    3.0,
                    "Idle dot in Quick Switcher must be >= 3.0:1 in \(mode.rawValue)"
                )
            }
            let selectedRatio = WCAGContrast.ratio(
                dotColor,
                onTranslucentOverlay: selectedRowOverlay,
                over: DeckPalette.canvasToken.resolvedNSColor(for: mode)
            )
            XCTAssertGreaterThanOrEqual(
                selectedRatio,
                3.0,
                "Idle dot on selected light row in Quick Switcher must be >= 3.0:1 in \(mode.rawValue)"
            )
        }

        // Dynamic NSAppearance check in .aqua & .darkAqua.
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            XCTAssertGreaterThanOrEqual(
                WCAGContrast.ratio(dotToken.nsColor, on: DeckPalette.canvasNSColor, appearance: appearance),
                3.0
            )
        }

        // Offscreen render in both light and dark modes at compact preferredPanelHeight.
        let visibility = DeckWindowVisibility(isVisible: true)
        let host = OffscreenViewHost(
            rootView: QuickSwitcherView(
                model: model,
                visibility: visibility,
                onActivateItem: { _ in },
                onClose: {}
            ),
            size: NSSize(width: QuickSwitcherModel.panelWidth, height: model.preferredPanelHeight),
            appearance: .aqua
        )
        defer { host.teardown() }

        let lightPNG = host.renderSnapshotData()
        XCTAssertFalse(lightPNG.isEmpty)
        host.setAppearance(.darkAqua)
        let darkPNG = host.renderSnapshotData()
        XCTAssertFalse(darkPNG.isEmpty)
    }

    // MARK: - Slice 3: Auto-Enable Global Hotkeys on First Recorded Binding & Clean Layer-3 Revert

    @MainActor
    private final class ControllableHotkeyBackend: HotkeyPlatformBackend {
        var onHotKeyPressed: ((HotkeyRegistrationToken) -> Void)?
        var symbolicHotKeys: [SystemSymbolicHotKey] = []
        var failingCombos: [HotkeyKeyCombo: OSStatus] = [:]
        private(set) var registeredByToken: [HotkeyRegistrationToken: HotkeyKeyCombo] = [:]
        private(set) var keyDownHandler: (@MainActor (HotkeyRecordedKeyEvent) -> Bool)?

        var registeredCombos: [HotkeyKeyCombo] {
            Array(registeredByToken.values)
        }

        func registerHotKey(token: HotkeyRegistrationToken, keyCode: UInt16, carbonModifiers: UInt32) -> OSStatus {
            let combo = HotkeyKeyCombo(keyCode: keyCode, carbonModifiers: carbonModifiers)
            if let failure = failingCombos[combo] {
                return failure
            }
            registeredByToken[token] = combo
            return noErr
        }

        func unregisterHotKey(token: HotkeyRegistrationToken) {
            registeredByToken.removeValue(forKey: token)
        }

        func unregisterAll() {
            registeredByToken.removeAll()
        }

        func enabledSymbolicHotKeys() -> [SystemSymbolicHotKey] {
            symbolicHotKeys
        }

        func suspendSystemSymbolicHotKeys() {}
        func resumeSystemSymbolicHotKeys() {}

        func installKeyDownMonitor(_ handler: @escaping @MainActor (HotkeyRecordedKeyEvent) -> Bool) {
            keyDownHandler = handler
        }

        func removeKeyDownMonitor() {
            keyDownHandler = nil
        }

        @discardableResult
        func simulateKeyDown(_ event: HotkeyRecordedKeyEvent) -> Bool {
            keyDownHandler?(event) ?? false
        }

        func simulatePress(token: HotkeyRegistrationToken) {
            onHotKeyPressed?(token)
        }
    }

    @MainActor
    func testRecordingReplacingAndClearingCommandPreservesBothSwitchesAndPausedNavigation() throws {
        let navigationKey = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        for t3Enabled in [false, true] {
            for globalEnabled in [false, true] {
                var preferences = DeckPreferences(projects: [])
                preferences.t3IntegrationEnabled = t3Enabled
                preferences.globalHotkeys = globalEnabled
                preferences.hotkeyBindings.quickSwitcher = navigationKey
                let store = DeckStore(
                    t3Host: .noop(availability: .available()),
                    persistence: InMemoryPreferenceStore(initial: preferences),
                    defaultProject: nil,
                    readStateStore: InMemorySessionReadStateStore(),
                    made90PresenceProbe: .constant(false)
                )
                let backend = ControllableHotkeyBackend()
                let center = HotkeyCenter(store: store, backend: backend)
                store.preferencesChanged = { [weak center] in center?.sync() }
                center.sync()
                let target = DeckHotkeyTarget.t3HostCommand(store.preferences.commands[0].id)
                let navigation = globalEnabled ? [navigationKey.combo] : []
                for number in [14, 15] {
                    let key = try XCTUnwrap(HotkeyShortcut.functionKey(number))
                    center.beginRecording(for: target)
                    XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: key.keyCode, specialFunctionNumber: number)))
                    XCTAssertEqual(store.preferences.shortcut(for: target), key)
                    XCTAssertEqual(store.preferences.globalHotkeys, globalEnabled)
                    XCTAssertEqual(store.isT3Enabled, t3Enabled)
                    let expected = navigation + (globalEnabled && t3Enabled ? [key.combo] : [])
                    XCTAssertEqual(Set(backend.registeredCombos), Set(expected))
                    XCTAssertNil(store.intent)
                }
                center.beginRecording(for: target)
                XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: UInt16(kVK_Delete))))
                XCTAssertNil(store.preferences.shortcut(for: target))
                XCTAssertEqual(store.preferences.globalHotkeys, globalEnabled)
                XCTAssertEqual(backend.registeredCombos, navigation)
                XCTAssertNil(store.intent)
            }
        }
    }

    @MainActor
    func testRejectedPreferenceWritesCannotReportCommandBindingOrRemovalSuccess() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let persistence = PreferenceStore(url: dir.appendingPathComponent("preferences.json"), writeMode: .asynchronous)
        var prefs = DeckPreferences(projects: [])
        prefs.t3IntegrationEnabled = false
        let target = DeckHotkeyTarget.t3HostCommand(prefs.commands[1].id)
        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        prefs.hotkeyBindings.t3Commands[prefs.commands[1].id] = f14
        try persistence.saveSynchronously(prefs)
        let store = DeckStore(t3Host: .noop(availability: .available()), persistence: persistence,
                              defaultProject: nil, readStateStore: InMemorySessionReadStateStore(),
                              made90PresenceProbe: .constant(false))
        let backend = ControllableHotkeyBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        let cards = OffscreenViewHost(rootView: ScrollView { CommandsView(store: store, hotkeyCenter: center) })
        defer { cards.teardown() }
        let damaged = Data("{bad json".utf8)
        try damaged.write(to: persistence.url)
        for replacement in [HotkeyShortcut.functionKey(16), nil] {
            let result = center.bind(replacement, to: target)
            if case .rejected = result {} else { XCTFail("写入失败却报告 \(result)") }
            XCTAssertTrue(center.latestNoticeMessage(for: result, target: target).contains("未保存"))
            XCTAssertTrue(store.hotkeyMessage?.contains("未保存") == true)
            cards.pumpLayout()
            let warning = try XCTUnwrap(cards.findAccessibilityElements(role: .staticText, labelContains: "未保存")
                .first?.accessibilityLabel())
            XCTAssertTrue(warning.contains("原快捷键 F14 仍保留"), warning)
            XCTAssertTrue(warning.contains("开启 T3 和全局快捷键后生效"), warning)
            XCTAssertFalse(warning.contains("已保存"), warning)
            XCTAssertEqual(store.preferences.shortcut(for: target), f14)
            XCTAssertTrue(backend.registeredCombos.isEmpty)
            XCTAssertFalse(store.preferences.globalHotkeys)
            store.flushPersistence()
            XCTAssertEqual(try Data(contentsOf: persistence.url), damaged)
        }
        try FileManager.default.removeItem(at: persistence.url)
        XCTAssertEqual(center.bind(f14, to: target), .bound(f14))
        XCTAssertNil(store.feedbackBannerSlice.message)
        store.flushPersistence()
    }

    @MainActor
    func testCommandConflictsIdentifyKeyAndRemedyWithoutReplacingSavedKey() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.t3IntegrationEnabled = false
        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        let f15 = try XCTUnwrap(HotkeyShortcut.functionKey(15))
        preferences.hotkeyBindings.t3Commands[preferences.commands[0].id] = f13
        preferences.hotkeyBindings.t3Commands[preferences.commands[1].id] = f14
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: preferences),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let backend = ControllableHotkeyBackend()
        backend.symbolicHotKeys = [.init(keyCode: f15.keyCode, carbonModifiers: 0)]
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in center?.sync() }
        let target = DeckHotkeyTarget.t3HostCommand(store.preferences.commands[1].id)
        let cmdQ = HotkeyShortcut(keyCode: UInt16(kVK_ANSI_Q), modifiers: .command)
        let cmdTab = HotkeyShortcut(keyCode: UInt16(kVK_Tab), modifiers: .command)
        for (key, reason) in [(f13, "C1"), (f15, "系统快捷键"), (cmdQ, "菜单"), (cmdTab, "系统快捷键")] {
            center.beginRecording(for: target)
            XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: key.keyCode, modifierFlags: key.modifiers)))
            let message = try XCTUnwrap(center.issuesByTarget[target]?.message)
            XCTAssertTrue(message.contains(key.displayString), message)
            XCTAssertTrue(message.contains(reason), message)
            XCTAssertTrue(message.contains("更换"), message)
            XCTAssertEqual(store.preferences.shortcut(for: target), f14)
            XCTAssertFalse(store.preferences.globalHotkeys)
            XCTAssertTrue(backend.registeredCombos.isEmpty)
            XCTAssertNil(store.intent)
        }

        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        XCTAssertTrue(store.edit(.hotkeys(true)))
        let f16 = try XCTUnwrap(HotkeyShortcut.functionKey(16))
        backend.failingCombos[f16.combo] = OSStatus(-1)
        center.beginRecording(for: target)
        XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: f16.keyCode)))
        let failure = try XCTUnwrap(center.issuesByTarget[target]?.message)
        XCTAssertTrue(failure.contains("F16") && failure.contains("更换"), failure)
        XCTAssertEqual(store.preferences.shortcut(for: target), f14)
        XCTAssertEqual(Set(backend.registeredCombos), [f13.combo, f14.combo])
        XCTAssertNil(store.intent)
    }

    @MainActor
    func testRecordingFirstShortcutOnAnchorOrGlobalTargetAutoEnablesGlobalHotkeysWithExplicitFeedback() throws {
        let anchor = DeckAnchor(
            label: "Core",
            target: .workspace(path: "/tmp/core-repo", preferredHost: .t3)
        )
        var initialPrefs = DeckPreferences(projects: [])
        initialPrefs.globalHotkeys = false
        initialPrefs.anchors = [anchor]
        initialPrefs.t3IntegrationEnabled = true

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: initialPrefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let backend = ControllableHotkeyBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in
            center?.sync()
        }

        XCTAssertFalse(store.preferences.globalHotkeys)
        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        let optSpace = HotkeyShortcut(keyCode: UInt16(kVK_Space), modifiers: [.option])
        let f15 = try XCTUnwrap(HotkeyShortcut.functionKey(15))

        // 1. Recording first shortcut on an Anchor while globalHotkeys is OFF automatically turns it ON
        //    and emits explicit auto-enable feedback in a single sync().
        var anchorNotice: String?
        let syncsBeforeAnchor = center.syncExecutionCount
        center.beginRecording(for: .anchor(anchor.id)) { _, outcome in
            anchorNotice = center.latestNoticeMessage(for: outcome, target: .anchor(anchor.id))
        }
        XCTAssertTrue(backend.simulateKeyDown(HotkeyRecordedKeyEvent(keyCode: f13.keyCode, specialFunctionNumber: 13)))

        XCTAssertTrue(store.preferences.globalHotkeys, "First successful bind must auto-enable globalHotkeys")
        XCTAssertTrue(center.lastBindAutoEnabledGlobalHotkeys)
        XCTAssertEqual(center.syncExecutionCount - syncsBeforeAnchor, 1, "Auto-enable + bind must run exactly 1 sync()")
        XCTAssertEqual(backend.registeredCombos, [f13.combo])
        XCTAssertEqual(store.preferences.shortcut(for: .anchor(anchor.id)), f13)

        let unwrappedNotice = try XCTUnwrap(anchorNotice)
        XCTAssertTrue(unwrappedNotice.contains("已绑定"))
        XCTAssertTrue(unwrappedNotice.contains("F13"))
        XCTAssertTrue(unwrappedNotice.contains("Core"))
        XCTAssertTrue(unwrappedNotice.contains("自动启用全局快捷键"))
        XCTAssertTrue(center.lastFeedback?.contains("自动启用全局快捷键") == true)
        XCTAssertTrue(store.hotkeyMessage?.contains("自动启用全局快捷键") == true)

        // 2. Recording a second shortcut while globalHotkeys is already ON does NOT claim auto-enable again.
        var secondNotice: String?
        center.beginRecording(for: .quickSwitcher) { _, outcome in
            secondNotice = center.latestNoticeMessage(for: outcome, target: .quickSwitcher)
        }
        XCTAssertTrue(backend.simulateKeyDown(HotkeyRecordedKeyEvent(
            keyCode: UInt16(kVK_Space),
            modifierFlags: [.option],
            charactersIgnoringModifiers: " "
        )))
        XCTAssertFalse(center.lastBindAutoEnabledGlobalHotkeys)
        XCTAssertEqual(secondNotice, "已绑定 ⌥Space → 搜索会话")

        // 3. After user manually disables globalHotkeys while bindings exist, recording a T3 sidebar shortcut
        //    re-enables globalHotkeys with clear feedback.
        XCTAssertTrue(store.edit(.hotkeys(false)))
        XCTAssertFalse(store.preferences.globalHotkeys)
        XCTAssertTrue(backend.registeredCombos.isEmpty)

        var t3Notice: String?
        center.beginRecording(for: .t3Sidebar(digit: 1)) { _, outcome in
            t3Notice = center.latestNoticeMessage(for: outcome, target: .t3Sidebar(digit: 1))
        }
        XCTAssertTrue(backend.simulateKeyDown(HotkeyRecordedKeyEvent(keyCode: f15.keyCode, specialFunctionNumber: 15)))
        XCTAssertTrue(store.preferences.globalHotkeys)
        XCTAssertTrue(center.lastBindAutoEnabledGlobalHotkeys)
        XCTAssertTrue(t3Notice?.contains("自动启用全局快捷键") == true)
        XCTAssertEqual(Set(backend.registeredCombos), [f13.combo, optSpace.combo, f15.combo])
    }

    @MainActor
    func testFailedFirstBindingRevertsGlobalHotkeysToOffAcrossLayer1Layer2AndLayer3CarbonFailure() throws {
        var initialPrefs = DeckPreferences(projects: [])
        initialPrefs.globalHotkeys = false

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: initialPrefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let backend = ControllableHotkeyBackend()
        backend.symbolicHotKeys = [
            SystemSymbolicHotKey(keyCode: UInt16(kVK_Space), carbonModifiers: UInt32(cmdKey), enabled: true)
        ]
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in
            center?.sync()
        }

        // Layer 1 reserved app menu shortcut (⌘Q) keeps globalHotkeys OFF.
        let cmdQ = HotkeyShortcut(keyCode: UInt16(kVK_ANSI_Q), modifiers: [.command])
        guard case .rejected(.reservedAppMenuShortcut) = center.bind(cmdQ, to: .attentionQueue) else {
            return XCTFail("Expected Layer 1 rejection for ⌘Q")
        }
        XCTAssertFalse(store.preferences.globalHotkeys)
        XCTAssertFalse(center.lastBindAutoEnabledGlobalHotkeys)

        // Layer 2 system symbolic hotkey (⌘Space) keeps globalHotkeys OFF.
        let cmdSpace = HotkeyShortcut(keyCode: UInt16(kVK_Space), modifiers: [.command])
        guard case .rejected(.systemSymbolicHotKey) = center.bind(cmdSpace, to: .attentionQueue) else {
            return XCTFail("Expected Layer 2 rejection for ⌘Space")
        }
        XCTAssertFalse(store.preferences.globalHotkeys)
        XCTAssertFalse(center.lastBindAutoEnabledGlobalHotkeys)

        // Layer 3 Carbon registration failure (-9878) cleanly reverts speculative globalHotkeys enable back to OFF.
        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        backend.failingCombos[f14.combo] = OSStatus(eventHotKeyExistsErr)
        let failOutcome = center.bind(f14, to: .attentionQueue)
        guard case .rejected(.carbonRegistrationFailed(let status, _)) = failOutcome else {
            return XCTFail("Expected Layer 3 Carbon failure, got \(failOutcome)")
        }
        XCTAssertEqual(status, Int32(eventHotKeyExistsErr))
        XCTAssertFalse(
            store.preferences.globalHotkeys,
            "Failed Layer-3 Carbon registration must revert globalHotkeys back to OFF"
        )
        XCTAssertFalse(center.lastBindAutoEnabledGlobalHotkeys)
        XCTAssertNil(store.preferences.hotkeyBindings.attentionQueue)
        XCTAssertTrue(backend.registeredCombos.isEmpty)
        XCTAssertNotNil(center.issuesByTarget[.attentionQueue])
    }

    // MARK: - Slice 4: Accurate Zero-Binding Copy & Menu Bar Popover Guidance

    @MainActor
    func testCommandCardAndGlobalStatusExplainMissingSwitchesAndRegistrationFailure() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.t3IntegrationEnabled = false
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: preferences),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let backend = ControllableHotkeyBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in center?.sync() }
        center.sync()
        let host = OffscreenViewHost(
            rootView: ScrollView { CommandsView(store: store, hotkeyCenter: center) },
            size: NSSize(width: 475, height: 500)
        )
        defer { host.teardown() }
        func check(_ text: String, active: Bool = false) {
            host.pumpLayout()
            let status = host.findAccessibilityElements(role: .staticText, labelContains: text)
            XCTAssertFalse(status.isEmpty, "卡片应显示「\(text)」")
            XCTAssertEqual(host.findAccessibilityElement(exactLabel: "已生效") != nil, active)
            XCTAssertEqual(!backend.registeredCombos.isEmpty, active)
            if !active {
                XCTAssertTrue(store.hotkeyMessage?.contains(text) == true, store.hotkeyMessage ?? "缺少状态")
            }
        }
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "未录制快捷键"))
        let key = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        let target = DeckHotkeyTarget.t3HostCommand(store.preferences.commands[0].id)
        XCTAssertEqual(center.bind(key, to: target), .bound(key))
        check("已保存，开启 T3 和全局快捷键后生效")
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        check("已保存，开启全局快捷键后生效")
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
        XCTAssertTrue(store.edit(.hotkeys(true)))
        check("已保存，开启 T3 后生效")
        backend.failingCombos[key.combo] = OSStatus(eventHotKeyExistsErr)
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        check("其他应用正在使用 F14，请换一个快捷键")
        XCTAssertEqual(store.preferences.shortcut(for: target), key)
        center.beginRecording(for: .t3HostCommand(store.preferences.commands[1].id))
        backend.failingCombos = [:]
        XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: UInt16(kVK_Escape))))
        check("已生效", active: true)
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "其他应用正在使用 F14").isEmpty)
    }

    @MainActor
    func testHotkeySettingsCountOnlyRegistrationsWhenRuntimeMessageIsMissing() throws {
        var prefs = DeckPreferences(projects: [])
        prefs.globalHotkeys = true
        prefs.hotkeyBindings.quickSwitcher = .functionKey(14)
        let fixture = MacMenuBarSettingsFixture(
            persistence: InMemoryPreferenceStore(initial: prefs), backend: ControllableHotkeyBackend()
        )
        fixture.navigation.navigate(to: .workspaces)
        let host = fixture.host()
        defer { host.teardown() }
        func subtitle() throws -> String {
            host.pumpLayout()
            let toggle = try XCTUnwrap(host.findControl(exactLabel: "启用全局快捷键", subrole: .switch))
            return try XCTUnwrap(toggle.accessibilityHelp())
        }
        XCTAssertEqual(try subtitle(), "已有 0 个快捷键生效。")
        fixture.hotkeys.sync()
        XCTAssertEqual(try subtitle(), "已有 1 个快捷键生效。")
    }

    @MainActor
    func testZeroBindingCopyNeverClaimsExistingBindingsRetainedAndPausedWithBindingsShowsClearStatusCue() throws {
        var initialPrefs = DeckPreferences(projects: [])
        initialPrefs.globalHotkeys = false

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: initialPrefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let backend = ControllableHotkeyBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in
            center?.sync()
        }

        // 1. Sync with 0 bindings & globalHotkeys OFF must show accurate zero-binding copy, never "原有绑定已保留".
        center.sync()
        let zeroOffMsg = try XCTUnwrap(store.hotkeyMessage)
        XCTAssertTrue(zeroOffMsg.contains("尚未录制快捷键"), "Unexpected zero-binding OFF message: \(zeroOffMsg)")
        XCTAssertFalse(zeroOffMsg.contains("原有绑定已保留"))

        let zeroOffPresentation = GlobalHotkeysStatusPresentation(
            globalHotkeysEnabled: false,
            configuredBindingCount: 0,
            registeredBindingCount: 0,
            runtimeMessage: nil
        )
        XCTAssertTrue(zeroOffPresentation.subtitle.contains("尚未录制快捷键"))
        XCTAssertFalse(zeroOffPresentation.subtitle.contains("原有绑定已保留"))
        XCTAssertFalse(zeroOffPresentation.subtitle.contains("关闭后保留"))
        XCTAssertNil(zeroOffPresentation.pausedBannerMessage)

        // 2. Sync with 0 bindings & globalHotkeys ON also reports zero-binding guidance cleanly.
        XCTAssertTrue(store.edit(.hotkeys(true)))
        let zeroOnMsg = try XCTUnwrap(store.hotkeyMessage)
        XCTAssertTrue(zeroOnMsg.contains("尚未录制快捷键"))
        XCTAssertFalse(zeroOnMsg.contains("原有绑定已保留"))

        // 3. After binding a shortcut and turning globalHotkeys OFF, show clear paused status cue & quick enable.
        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        XCTAssertEqual(center.bind(f13, to: .attentionQueue), .bound(f13))
        XCTAssertTrue(store.edit(.hotkeys(false)))

        let pausedMsg = try XCTUnwrap(store.hotkeyMessage)
        XCTAssertTrue(pausedMsg.contains("暂停"))
        XCTAssertTrue(pausedMsg.contains("1"))

        let pausedPresentation = GlobalHotkeysStatusPresentation(
            globalHotkeysEnabled: false,
            configuredBindingCount: 1,
            registeredBindingCount: 0,
            runtimeMessage: store.hotkeyMessage
        )
        XCTAssertNotNil(pausedPresentation.pausedBannerMessage)
        XCTAssertTrue(pausedPresentation.pausedBannerMessage?.contains("1") == true)

        // Offscreen SettingsHotkeysSectionView renders "立即开启" quick-enable button when paused with bindings.
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            probes: DeckPermissionProbes(
                checkAccessibility: { true },
                hasBundleIdentifier: { true },
                checkNotifications: { completion in completion(.granted) }
            )
        )
        let navigation = SettingsNavigationState()
        let host = OffscreenViewHost(
            rootView: SettingsHotkeysSectionView(
                store: store,
                permissions: permissions,
                hotkeyCenter: center,
                navigation: navigation,
                openQuickSwitcher: {}
            ),
            size: NSSize(width: 680, height: 640),
            appearance: .aqua
        )
        defer { host.teardown() }

        let quickEnableButton = try XCTUnwrap(
            host.findAccessibilityElement(exactLabel: "立即开启", role: .button),
            "SettingsHotkeysSectionView must render quick-enable button when globalHotkeys is OFF with existing bindings"
        )
        XCTAssertTrue(quickEnableButton.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertTrue(store.preferences.globalHotkeys)
        XCTAssertEqual(backend.registeredCombos, [f13.combo])

        // 4. Clearing all hotkeys and turning OFF returns immediately to accurate zero-binding copy.
        XCTAssertTrue(store.edit(.clearAllHotkeys))
        XCTAssertTrue(store.edit(.hotkeys(false)))
        let clearedMsg = try XCTUnwrap(store.hotkeyMessage)
        XCTAssertTrue(clearedMsg.contains("尚未录制快捷键"))
        XCTAssertFalse(clearedMsg.contains("原有绑定已保留"))
    }

    @MainActor
    func testPopoverShowsSavedCommandUntilRegistrationSucceedsAndReportsFailedKey() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.t3IntegrationEnabled = false
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: preferences), defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let backend = ControllableHotkeyBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in center?.sync() }
        let host = OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store, visibility: DeckWindowVisibility(isVisible: true),
                permissions: DeckPermissionsMonitor(
                    initialSnapshot: .init(accessibility: .granted, notifications: .granted), signingStatus: .adHoc
                ),
                interaction: PopoverInteractionModel(), updater: AppUpdater.live(onTerminateForInstall: {}),
                onOpenDashboard: {}, onInspectSession: { _ in }, onPrepareCommand: { _, _ in },
                onOpenSettings: { _, _ in }, onDismissIfUnpinned: {}, onQuit: {}
            ),
            size: NSSize(width: 376, height: 520)
        )
        defer { host.teardown() }
        func check(_ expected: String) {
            host.pumpLayout()
            let labels = host.findAccessibilityElements(role: .button, labelContains: "快捷键，").compactMap { $0.accessibilityLabel() }
            XCTAssertTrue(labels.contains { $0.contains(expected) }, "应显示「\(expected)」，实际为 \(labels)")
        }
        check("尚未录制")
        let key = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        let target = DeckHotkeyTarget.t3HostCommand(store.preferences.commands[0].id)
        XCTAssertEqual(center.bind(key, to: target), .bound(key))
        check("已保存，开启 T3 和全局快捷键后生效")
        XCTAssertTrue(store.edit(.hotkeys(true)))
        check("已保存，开启 T3 后生效")
        // macOS can reserve a key between offline recording and activation.
        backend.symbolicHotKeys = [.init(keyCode: key.keyCode, carbonModifiers: 0)]
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        check("注册失败，该快捷键（F14）已被 macOS 系统快捷键占用")
        XCTAssertTrue(backend.registeredCombos.isEmpty)
        backend.symbolicHotKeys = []
        backend.failingCombos[key.combo] = OSStatus(eventHotKeyExistsErr)
        center.sync()
        check("注册失败，其他应用正在使用 F14，请换一个快捷键")
        backend.failingCombos = [:]
        center.sync()
        check("已开启，共 1 条绑定")

        let cards = OffscreenViewHost(rootView: ScrollView { CommandsView(store: store, hotkeyCenter: center) })
        defer { cards.teardown() }
        let replacement = try XCTUnwrap(HotkeyShortcut.functionKey(16))
        backend.failingCombos[replacement.combo] = OSStatus(eventHotKeyExistsErr)
        func replaceKey() {
            center.beginRecording(for: target)
            XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: replacement.keyCode)))
            cards.pumpLayout()
            XCTAssertEqual(store.preferences.shortcut(for: target), key)
            XCTAssertFalse(cards.findAccessibilityElements(labelContains: "其他应用正在使用 F16").isEmpty)
        }
        replaceKey()
        XCTAssertEqual(backend.registeredCombos, [key.combo])
        XCTAssertFalse(cards.findAccessibilityElements(labelContains: "F14 仍生效").isEmpty)
        XCTAssertTrue(cards.findAccessibilityElements(labelContains: "注册失败").isEmpty)
        check("已开启，共 1 条绑定")

        backend.failingCombos[key.combo] = OSStatus(eventHotKeyExistsErr)
        replaceKey()
        XCTAssertTrue(backend.registeredCombos.isEmpty)
        XCTAssertFalse(cards.findAccessibilityElements(labelContains: "注册失败，其他应用正在使用 F14").isEmpty)
        XCTAssertTrue(cards.findAccessibilityElements(labelContains: "仍生效").isEmpty)
        check("注册失败，其他应用正在使用 F14")
        XCTAssertEqual(center.bind(nil, to: target), .unbound)
        check("尚未录制")
    }

    @MainActor
    func testMenuBarPopoverHotkeysTileRoutesToWorkspacesSettingsWhenZeroBindingsAndTogglesWhenBound() throws {
        // 1. Pure presentation contract across 0 bindings, T3-disabled/enabled bindings, and active/paused bindings.
        var prefs = DeckPreferences(projects: [])
        prefs.globalHotkeys = false
        let zeroOff = PopoverHotkeysTilePresentation(preferences: prefs, isT3Enabled: false)
        XCTAssertEqual(zeroOff.configuredBindingCount, 0)
        XCTAssertFalse(zeroOff.isActive)
        XCTAssertEqual(zeroOff.subtitle, "未录制")
        XCTAssertEqual(zeroOff.tapAction, .openHotkeySettings)

        prefs.globalHotkeys = true
        let zeroOn = PopoverHotkeysTilePresentation(preferences: prefs, isT3Enabled: false)
        XCTAssertFalse(zeroOn.isActive, "Zero-binding hotkey tile must not light up blue even if globalHotkeys flag is true")
        XCTAssertEqual(zeroOn.subtitle, "未录制")
        XCTAssertEqual(zeroOn.tapAction, .openHotkeySettings)

        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        prefs.hotkeyBindings.t3Sidebar[1] = f13
        let t3OnlyDisabled = PopoverHotkeysTilePresentation(preferences: prefs, isT3Enabled: false)
        XCTAssertEqual(t3OnlyDisabled.configuredBindingCount, 0)
        XCTAssertEqual(t3OnlyDisabled.tapAction, .openHotkeySettings)

        let t3OnlyEnabled = PopoverHotkeysTilePresentation(preferences: prefs, isT3Enabled: true)
        XCTAssertEqual(t3OnlyEnabled.configuredBindingCount, 1)
        XCTAssertTrue(t3OnlyEnabled.isActive)
        XCTAssertEqual(t3OnlyEnabled.subtitle, "已开启")
        XCTAssertEqual(t3OnlyEnabled.tapAction, .toggleGlobalHotkeys(nextEnabled: false))

        prefs.globalHotkeys = false
        let boundOff = PopoverHotkeysTilePresentation(preferences: prefs, isT3Enabled: true)
        XCTAssertFalse(boundOff.isActive)
        XCTAssertEqual(boundOff.subtitle, "已关闭")
        XCTAssertEqual(boundOff.tapAction, .toggleGlobalHotkeys(nextEnabled: true))

        // 2. Live offscreen MenuBarPopoverView click routing with 0 bindings vs >= 1 binding.
        var storePrefs = DeckPreferences(projects: [])
        storePrefs.globalHotkeys = false
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: storePrefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            probes: DeckPermissionProbes(
                checkAccessibility: { true },
                hasBundleIdentifier: { true },
                checkNotifications: { completion in completion(.granted) }
            )
        )
        let visibility = DeckWindowVisibility(isVisible: true)
        let interaction = PopoverInteractionModel()
        let updater = AppUpdater.live(onTerminateForInstall: {})

        var openedEntries: [(SettingsPane?, String?)] = []

        let hostWithEntry = OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store,
                visibility: visibility,
                permissions: permissions,
                interaction: interaction,
                updater: updater,
                onOpenDashboard: {},
                onInspectSession: { _ in },
                onPrepareCommand: { _, _ in },
                onOpenSettings: { pane, entryID in openedEntries.append((pane, entryID)) },
                onDismissIfUnpinned: {},
                onQuit: {}
            ),
            size: NSSize(width: 376, height: 520),
            appearance: .aqua
        )
        defer { hostWithEntry.teardown() }

        let zeroTileButton = try XCTUnwrap(
            hostWithEntry.findAccessibilityElement(exactLabel: "快捷键，尚未录制，前往录制首个快捷键", role: .button),
            "MenuBarPopoverView must expose accessible zero-binding hotkey tile"
        )
        XCTAssertTrue(zeroTileButton.accessibilityPerformPress())
        hostWithEntry.pumpLayout()

        XCTAssertFalse(store.preferences.globalHotkeys, "Clicking zero-binding tile must not silently toggle empty switch")
        XCTAssertEqual(openedEntries.count, 1)
        XCTAssertEqual(openedEntries.first?.0, .workspaces)
        XCTAssertEqual(openedEntries.first?.1, "global-hotkeys")

        // Once a shortcut is bound, clicking the tile toggles globalHotkeys instead of opening Settings.
        XCTAssertTrue(store.edit(.setHotkey(.attentionQueue, f13)))
        XCTAssertTrue(store.edit(.hotkeys(true)))
        hostWithEntry.pumpLayout()

        let activeTileButton = try XCTUnwrap(
            hostWithEntry.findAccessibilityElement(exactLabel: "快捷键，已开启，共 1 条绑定", role: .button),
            "Bound active hotkey tile must expose toggleable state"
        )
        XCTAssertTrue(activeTileButton.accessibilityPerformPress())
        hostWithEntry.pumpLayout()

        XCTAssertFalse(store.preferences.globalHotkeys, "Clicking bound hotkey tile must toggle globalHotkeys OFF")
        XCTAssertEqual(openedEntries.count, 1, "Toggling bound hotkey tile must not reopen Settings")
    }
}
