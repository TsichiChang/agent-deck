@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
import XCTest

@MainActor
final class QuickSwitcherKeyboardSeamTests: XCTestCase {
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

    private struct RecordedJumpAttempt: Equatable {
        let sessionID: String
        let hostKind: DeckHostKind
        let turnGeneration: Int
        let outcome: String
    }

    @MainActor
    private final class ScriptedRecordingHostRouter: HostRouting, @unchecked Sendable {
        enum ScriptedAction {
            case fail(String)
            case succeed(onBeforeReturn: (@MainActor () -> Void)? = nil)
        }

        private var scriptedActions: [ScriptedAction]
        private(set) var recordedAttempts: [RecordedJumpAttempt] = []

        init(actions: [ScriptedAction] = []) {
            self.scriptedActions = actions
        }

        func jump(to session: DeckSession, t3Enabled: Bool) async -> HostJumpOutcome {
            _ = t3Enabled
            let action = scriptedActions.isEmpty ? .succeed() : scriptedActions.removeFirst()
            switch action {
            case .fail(let message):
                recordedAttempts.append(
                    RecordedJumpAttempt(
                        sessionID: session.sessionId,
                        hostKind: session.host.kind,
                        turnGeneration: session.watermark.turnGeneration,
                        outcome: "failed"
                    )
                )
                return .failed(host: session.host.kind, message: message)
            case .succeed(let onBeforeReturn):
                onBeforeReturn?()
                recordedAttempts.append(
                    RecordedJumpAttempt(
                        sessionID: session.sessionId,
                        hostKind: session.host.kind,
                        turnGeneration: session.watermark.turnGeneration,
                        outcome: "jumped_session"
                    )
                )
                return .jumped(host: session.host.kind, detail: session.sessionId, destination: .session(session.host))
            }
        }

        func jumpToT3Thread(
            threadId: String,
            environmentId: String?,
            fallbackWorkspacePath: String?,
            t3Enabled: Bool
        ) async -> HostJumpOutcome {
            _ = (environmentId, fallbackWorkspacePath, t3Enabled)
            return .jumped(host: .t3, detail: threadId)
        }

        func openNewSessionInHost(
            workspacePath: String,
            preferredHost: DeckHostKind,
            t3Enabled: Bool
        ) async -> HostJumpOutcome {
            _ = t3Enabled
            return .jumped(host: preferredHost, detail: workspacePath, destination: .newSession)
        }
    }

    private func makePresetPendingAcceptanceSnapshot(
        targetTurnGeneration: Int = 2,
        targetStateSince: String = "2026-12-21T07:00:31.000Z"
    ) -> MonitorSnapshot {
        let workspace = "/tmp/agent-deck-quickswitcher-seam"
        let claude = DeckHarness(rawValue: "claude")!
        let codex = DeckHarness(rawValue: "codex")!
        return MonitorSnapshot(
            schemaVersion: "1.0",
            capturedAt: targetStateSince,
            sessions: [
                MonitorSessionAggregate(
                    sessionId: "claude:cross-turn-peer",
                    harness: claude,
                    rootInstanceId: "claude:cross-turn-peer",
                    aggregatedState: .waitingInput,
                    rootState: .waitingInput,
                    rootReason: "waiting_for_user_input",
                    countsByState: MonitorStateCounts(waitingInput: 1),
                    attentionInstances: ["claude:cross-turn-peer"],
                    updatedAt: "2026-12-21T07:00:32.000Z",
                    instances: [
                        MonitorInstanceState(
                            instanceId: "claude:cross-turn-peer",
                            sessionId: "claude:cross-turn-peer",
                            harness: claude,
                            primaryState: .waitingInput,
                            reason: "waiting_for_user_input",
                            lifecycle: .alive,
                            stateSince: "2026-12-21T07:00:32.000Z",
                            lastSeenAt: "2026-12-21T07:00:32.000Z",
                            turnGeneration: 1,
                            pendingBlockers: [
                                MonitorPendingBlocker(
                                    blockerId: "blk-1",
                                    kind: "user_question",
                                    summary: "Choose target branch"
                                )
                            ],
                            metadata: MonitorInstanceMetadata(
                                cwd: workspace,
                                workspaceRoot: workspace,
                                title: "Cross-Turn Peer Question"
                            )
                        )
                    ]
                ),
                MonitorSessionAggregate(
                    sessionId: "codex:cross-turn-1",
                    harness: codex,
                    rootInstanceId: "codex:cross-turn-1",
                    aggregatedState: .finished,
                    rootState: .finished,
                    rootReason: "turn_completed",
                    countsByState: MonitorStateCounts(finished: 1),
                    attentionInstances: ["codex:cross-turn-1"],
                    updatedAt: targetStateSince,
                    instances: [
                        MonitorInstanceState(
                            instanceId: "codex:cross-turn-1",
                            sessionId: "codex:cross-turn-1",
                            harness: codex,
                            primaryState: .finished,
                            reason: "turn_completed",
                            lifecycle: .alive,
                            stateSince: targetStateSince,
                            lastSeenAt: targetStateSince,
                            turnGeneration: targetTurnGeneration,
                            metadata: MonitorInstanceMetadata(
                                cwd: workspace,
                                workspaceRoot: workspace,
                                title: "Cross-Turn Delayed Receipt"
                            )
                        )
                    ]
                ),
                MonitorSessionAggregate(
                    sessionId: "claude:other-pending",
                    harness: claude,
                    rootInstanceId: "claude:other-pending",
                    aggregatedState: .finished,
                    rootState: .finished,
                    rootReason: "turn_completed",
                    countsByState: MonitorStateCounts(finished: 1),
                    attentionInstances: ["claude:other-pending"],
                    updatedAt: "2026-12-21T07:00:25.000Z",
                    instances: [
                        MonitorInstanceState(
                            instanceId: "claude:other-pending",
                            sessionId: "claude:other-pending",
                            harness: claude,
                            primaryState: .finished,
                            reason: "turn_completed",
                            lifecycle: .alive,
                            stateSince: "2026-12-21T07:00:25.000Z",
                            lastSeenAt: "2026-12-21T07:00:25.000Z",
                            turnGeneration: 1,
                            metadata: MonitorInstanceMetadata(
                                cwd: "/tmp/other-workspace",
                                workspaceRoot: "/tmp/other-workspace",
                                title: "Other Pending Acceptance"
                            )
                        )
                    ]
                )
            ]
        )
    }

    private func makeDefaultHosts() -> [String: DeckHost] {
        [
            "claude:cross-turn-peer": .cursor(workspacePath: "/tmp/agent-deck-quickswitcher-seam"),
            "codex:cross-turn-1": .codexDesktop(
                nativeSessionId: "cross-turn-1",
                workspacePath: "/tmp/agent-deck-quickswitcher-seam"
            ),
            "claude:other-pending": .cursor(workspacePath: "/tmp/other-workspace")
        ]
    }

    private final class MockDismissMonitorBackend: DismissMonitorBackend, @unchecked Sendable {
        private var localHandler: (@MainActor (NSEvent) -> NSEvent?)?
        private(set) var activeLocalCount = 0

        func addGlobalMonitor(matching mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> Void) -> Any? {
            NSObject()
        }

        @MainActor
        func addLocalMonitor(matching mask: NSEvent.EventTypeMask, handler: @escaping @MainActor (NSEvent) -> NSEvent?) -> Any? {
            localHandler = handler
            activeLocalCount += 1
            return NSObject()
        }

        func removeEventMonitor(_ monitor: Any) {
            if activeLocalCount > 0 {
                activeLocalCount -= 1
                if activeLocalCount == 0 {
                    localHandler = nil
                }
            }
        }

        func addWorkspaceActivationObserver(handler: @escaping @Sendable (pid_t?) -> Void) -> NSObjectProtocol {
            NSObject()
        }

        func removeWorkspaceObserver(_ observer: NSObjectProtocol) {}

        @MainActor
        func sendKeyDown(keyCode: UInt16, windowNumber: Int) -> NSEvent? {
            guard let handler = localHandler,
                  let event = NSEvent.keyEvent(
                      with: .keyDown,
                      location: .zero,
                      modifierFlags: [],
                      timestamp: ProcessInfo.processInfo.systemUptime,
                      windowNumber: windowNumber,
                      context: nil,
                      characters: "",
                      charactersIgnoringModifiers: "",
                      isARepeat: false,
                      keyCode: keyCode
                  ) else {
                return nil
            }
            return handler(event)
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 2.0,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }

    private func findNSTextField(in root: NSView, identifier: String) -> NSTextField? {
        if let field = root as? NSTextField,
           field.accessibilityIdentifier() == identifier || field.identifier?.rawValue == identifier {
            return field
        }
        for subview in root.subviews {
            if let found = findNSTextField(in: subview, identifier: identifier) {
                return found
            }
        }
        return nil
    }

    // MARK: - Slice 1: Accessibility IDs & Initial Auto-Focus Without Clicking

    func testQuickSwitcherExposesStableAccessibilityIDsAndAutoFocusesSearchFieldWithoutClicking() throws {
        XCTAssertEqual(DeckAccessibilityID.quickSwitcherPanel, "quickSwitcher.panel")
        XCTAssertEqual(DeckAccessibilityID.quickSwitcherSearchField, "quickSwitcher.searchField")
        XCTAssertEqual(DeckAccessibilityID.quickSwitcherStatusHint, "quickSwitcher.statusHint")
        XCTAssertEqual(DeckAccessibilityID.quickSwitcherResultCount, "quickSwitcher.resultCount")
        XCTAssertEqual(DeckAccessibilityID.quickSwitcherCloseButton, "quickSwitcher.closeButton")
        XCTAssertEqual(DeckAccessibilityID.quickSwitcherRow("codex:cross-turn-1"), "quickSwitcher.row.codex:cross-turn-1")
        XCTAssertEqual(DeckAccessibilityID.dashboardAttentionJumpButton, "dashboard.attention.jumpButton")

        let router = ScriptedRecordingHostRouter()
        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: StaticHostResolver(hosts: makeDefaultHosts()),
            hostRouter: router,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        store.ingestSnapshot(makePresetPendingAcceptanceSnapshot())

        let model = QuickSwitcherModel(store: store)
        model.resetForPresentation()
        let visibility = DeckWindowVisibility(isVisible: true)

        let host = OffscreenViewHost(
            rootView: QuickSwitcherView(
                model: model,
                visibility: visibility,
                onActivateItem: { _ in },
                onClose: {}
            ),
            size: NSSize(width: QuickSwitcherModel.panelWidth, height: model.preferredPanelHeight)
        )
        defer { host.teardown() }

        // Pump main runloop so DispatchQueue.main.async focus handoff completes without any user click.
        host.pumpLayout(duration: 0.08)

        let searchFieldElement = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.quickSwitcherSearchField),
            "Quick Switcher must expose stable accessibility ID on search field"
        )
        XCTAssertEqual(searchFieldElement.accessibilityLabel(), "搜索会话")

        let contentView = try XCTUnwrap(host.window.contentView)
        let searchTextField = try XCTUnwrap(
            findNSTextField(in: contentView, identifier: DeckAccessibilityID.quickSwitcherSearchField),
            "Quick Switcher search field must be backed by an AppKit NSTextField"
        )
        let isFocused = (host.window.firstResponder === searchTextField)
            || (searchTextField.currentEditor() != nil && host.window.firstResponder === searchTextField.currentEditor())
        XCTAssertTrue(
            isFocused,
            "Quick Switcher search field must receive keyboard focus automatically on presentation without clicking"
        )

        // Verify rows expose stable IDs and selection state ("已选中" / "未选中")
        let peerRow = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.quickSwitcherRow("claude:cross-turn-peer"), role: .button)
        )
        let targetRow = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.quickSwitcherRow("codex:cross-turn-1"), role: .button)
        )
        let otherRow = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.quickSwitcherRow("claude:other-pending"), role: .button)
        )
        XCTAssertEqual(peerRow.accessibilityValue() as? String, "已选中")
        XCTAssertEqual(targetRow.accessibilityValue() as? String, "未选中")
        XCTAssertEqual(otherRow.accessibilityValue() as? String, "未选中")

        let countElement = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.quickSwitcherResultCount, role: .staticText)
        )
        XCTAssertEqual(countElement.accessibilityLabel(), "3 个会话")

        // Type directly into the already-focused search field editor (no click!) -> list filters immediately.
        let editor = try XCTUnwrap(searchTextField.currentEditor() as? NSTextView)
        editor.insertText("cross-turn", replacementRange: NSRange(location: NSNotFound, length: 0))
        host.pumpLayout(duration: 0.06)

        XCTAssertEqual(model.query, "cross-turn")
        XCTAssertEqual(model.results.map(\.id), ["claude:cross-turn-peer", "codex:cross-turn-1"])
        XCTAssertNil(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.quickSwitcherRow("claude:other-pending")),
            "Unrelated pending-acceptance session must be filtered out immediately when typing"
        )
        XCTAssertEqual(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.quickSwitcherResultCount, role: .staticText)?.accessibilityLabel(),
            "2 个会话"
        )
    }

    // MARK: - Slice 2: Arrow Selection, Scripted Fail-Then-Retry, Preserved Query/Selection/Reminders & Request Correlation

    func testQuickSwitcherKeyboardArrowSelectFailThenRetryPreservesQuerySelectionAndOtherSessionReminder() async throws {
        let router = ScriptedRecordingHostRouter(actions: [
            .fail("模拟宿主窗口未响应，请重试。"),
            .succeed()
        ])
        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: StaticHostResolver(hosts: makeDefaultHosts()),
            hostRouter: router,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        store.ingestSnapshot(makePresetPendingAcceptanceSnapshot(targetTurnGeneration: 2))

        XCTAssertEqual(store.finishedCount, 2)
        XCTAssertTrue(try XCTUnwrap(store.sessions.first(where: { $0.id == "codex:cross-turn-1" })).hasUnseenFinished)
        XCTAssertTrue(try XCTUnwrap(store.sessions.first(where: { $0.id == "claude:other-pending" })).hasUnseenFinished)

        let backend = MockDismissMonitorBackend()
        let controller = QuickSwitcherPanelController(
            store: store,
            monitorBackend: backend,
            currentProcessIdentifier: { 4242 }
        )
        defer { controller.close() }

        // Open Quick Switcher -> verify stable panel accessibility identifier & initial search focus request.
        controller.show()
        XCTAssertTrue(controller.isVisible)
        let initialFocusRequestCount = controller.model.searchFocusRequestCount
        XCTAssertGreaterThanOrEqual(initialFocusRequestCount, 1)

        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NonActivatingFloatingPanel }
                .first { $0.accessibilityIdentifier() == DeckAccessibilityID.quickSwitcherPanel && $0.isVisible },
            "Quick Switcher floating panel must expose DeckAccessibilityID.quickSwitcherPanel"
        )

        // Filter query narrows to the two "cross-turn" sessions (excluding claude:other-pending).
        controller.model.query = "cross-turn"
        XCTAssertEqual(controller.model.results.map(\.id), ["claude:cross-turn-peer", "codex:cross-turn-1"])
        XCTAssertEqual(controller.model.selectedSessionID, "claude:cross-turn-peer")

        // Arrow navigation: Down -> target, Up -> peer, Down -> target again.
        XCTAssertNil(backend.sendKeyDown(keyCode: UInt16(kVK_DownArrow), windowNumber: panel.windowNumber))
        XCTAssertEqual(controller.model.selectedSessionID, "codex:cross-turn-1")
        XCTAssertNil(backend.sendKeyDown(keyCode: UInt16(kVK_UpArrow), windowNumber: panel.windowNumber))
        XCTAssertEqual(controller.model.selectedSessionID, "claude:cross-turn-peer")
        XCTAssertNil(backend.sendKeyDown(keyCode: UInt16(kVK_DownArrow), windowNumber: panel.windowNumber))
        XCTAssertEqual(controller.model.selectedSessionID, "codex:cross-turn-1")

        // First Return -> host jump fails -> panel re-presents with preserved query, selection, retry feedback, and refocus request!
        XCTAssertNil(backend.sendKeyDown(keyCode: UInt16(kVK_Return), windowNumber: panel.windowNumber))
        let reappeared = await waitUntil {
            controller.isVisible && controller.model.statusHint != nil
        }
        XCTAssertTrue(reappeared, "Quick Switcher must re-present with retry feedback after jump failure")
        XCTAssertEqual(controller.model.query, "cross-turn", "Search query must be preserved after jump failure")
        XCTAssertEqual(controller.model.selectedSessionID, "codex:cross-turn-1", "Selected row must be preserved after jump failure")
        XCTAssertTrue(
            controller.model.statusHint?.contains("按回车重试") == true,
            "Expected retryable statusHint containing '按回车重试', got \(String(describing: controller.model.statusHint))"
        )
        XCTAssertGreaterThan(
            controller.model.searchFocusRequestCount,
            initialFocusRequestCount,
            "Re-presenting Quick Switcher after failure must request search field focus again"
        )

        // Verify offscreen view exposes the retry statusHint & preserved selection/query in accessibility tree.
        let retryViewHost = OffscreenViewHost(
            rootView: QuickSwitcherView(
                model: controller.model,
                visibility: DeckWindowVisibility(isVisible: true),
                onActivateItem: { _ in },
                onClose: {}
            ),
            size: NSSize(width: QuickSwitcherModel.panelWidth, height: controller.model.preferredPanelHeight)
        )
        defer { retryViewHost.teardown() }
        retryViewHost.pumpLayout(duration: 0.06)
        let hintElement = try XCTUnwrap(
            retryViewHost.findAccessibilityElement(identifier: DeckAccessibilityID.quickSwitcherStatusHint, role: .staticText)
        )
        XCTAssertTrue(hintElement.accessibilityLabel()?.contains("按回车重试") == true)
        XCTAssertEqual(
            retryViewHost.findAccessibilityElement(identifier: DeckAccessibilityID.quickSwitcherRow("codex:cross-turn-1"), role: .button)?.accessibilityValue() as? String,
            "已选中"
        )

        // After first failure: exact 1 attempt recorded, NEITHER target NOR other session cleared!
        XCTAssertEqual(
            router.recordedAttempts,
            [
                RecordedJumpAttempt(
                    sessionID: "codex:cross-turn-1",
                    hostKind: .codexDesktop,
                    turnGeneration: 2,
                    outcome: "failed"
                )
            ]
        )
        XCTAssertEqual(store.finishedCount, 2)
        XCTAssertTrue(try XCTUnwrap(store.sessions.first(where: { $0.id == "codex:cross-turn-1" })).hasUnseenFinished)
        XCTAssertTrue(try XCTUnwrap(store.sessions.first(where: { $0.id == "claude:other-pending" })).hasUnseenFinished)

        // Second Return WITHOUT re-typing or clicking -> host jump succeeds -> target cleared, other session intact!
        XCTAssertNil(backend.sendKeyDown(keyCode: UInt16(kVK_Return), windowNumber: panel.windowNumber))
        let clearedTarget = await waitUntil {
            !controller.isVisible && store.finishedCount == 1
        }
        XCTAssertTrue(clearedTarget, "Retry success must dismiss panel and clear only the target session's reminder")
        XCTAssertEqual(
            router.recordedAttempts,
            [
                RecordedJumpAttempt(
                    sessionID: "codex:cross-turn-1",
                    hostKind: .codexDesktop,
                    turnGeneration: 2,
                    outcome: "failed"
                ),
                RecordedJumpAttempt(
                    sessionID: "codex:cross-turn-1",
                    hostKind: .codexDesktop,
                    turnGeneration: 2,
                    outcome: "jumped_session"
                )
            ],
            "Mock host must record exact 2 jump requests targeting the same session and turn"
        )
        XCTAssertFalse(
            try XCTUnwrap(store.sessions.first(where: { $0.id == "codex:cross-turn-1" })).hasUnseenFinished,
            "Target session pending-acceptance reminder must clear after matching turn succeeds"
        )
        XCTAssertTrue(
            try XCTUnwrap(store.sessions.first(where: { $0.id == "claude:other-pending" })).hasUnseenFinished,
            "Other pending-acceptance session must NOT be cleared"
        )
    }

    func testQuickSwitcherStaleTurnJumpSuccessDoesNotClearNewerTurnOrOtherSessionReminder() async throws {
        var storeRef: DeckStore?
        let turn2Snapshot = makePresetPendingAcceptanceSnapshot(
            targetTurnGeneration: 2,
            targetStateSince: "2026-12-21T07:00:45.000Z"
        )
        let router = ScriptedRecordingHostRouter(actions: [
            .succeed(onBeforeReturn: {
                // Newer Turn 2 completes while Turn 1 jump receipt is in flight.
                storeRef?.ingestSnapshot(turn2Snapshot)
            }),
            .succeed()
        ])
        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: StaticHostResolver(hosts: makeDefaultHosts()),
            hostRouter: router,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        storeRef = store
        store.ingestSnapshot(
            makePresetPendingAcceptanceSnapshot(
                targetTurnGeneration: 1,
                targetStateSince: "2026-12-21T07:00:15.000Z"
            )
        )

        let model = QuickSwitcherModel(store: store)
        model.resetForPresentation()
        model.query = "cross-turn"
        model.moveSelection(by: 1)
        XCTAssertEqual(model.selectedSessionID, "codex:cross-turn-1")
        XCTAssertEqual(model.selectedItem?.session.watermark.turnGeneration, 1)

        // Submit Turn 1 -> while in flight, Turn 2 finishes -> stale Turn 1 success MUST NOT clear Turn 2 or other session!
        let firstOutcome = await model.submitSelection()
        guard case .jumpedAndShouldDismiss(let firstTarget, _) = firstOutcome else {
            return XCTFail("Expected Turn 1 jump to return .jumpedAndShouldDismiss, got \(firstOutcome)")
        }
        XCTAssertEqual(firstTarget.id, "codex:cross-turn-1")
        XCTAssertEqual(store.finishedCount, 2, "Stale Turn 1 jump success must preserve Turn 2 and other session reminders")
        let targetAfterStale = try XCTUnwrap(store.sessions.first(where: { $0.id == "codex:cross-turn-1" }))
        XCTAssertEqual(targetAfterStale.watermark.turnGeneration, 2)
        XCTAssertTrue(targetAfterStale.hasUnseenFinished, "Turn 2 pending-acceptance reminder must remain active")
        XCTAssertTrue(try XCTUnwrap(store.sessions.first(where: { $0.id == "claude:other-pending" })).hasUnseenFinished)

        // Submit Turn 2 -> matching Turn 2 success clears ONLY Turn 2 while other session remains pending!
        XCTAssertEqual(model.selectedItem?.session.watermark.turnGeneration, 2)
        let secondOutcome = await model.submitSelection()
        guard case .jumpedAndShouldDismiss(let secondTarget, _) = secondOutcome else {
            return XCTFail("Expected Turn 2 jump to return .jumpedAndShouldDismiss, got \(secondOutcome)")
        }
        XCTAssertEqual(secondTarget.id, "codex:cross-turn-1")
        XCTAssertEqual(
            router.recordedAttempts,
            [
                RecordedJumpAttempt(
                    sessionID: "codex:cross-turn-1",
                    hostKind: .codexDesktop,
                    turnGeneration: 1,
                    outcome: "jumped_session"
                ),
                RecordedJumpAttempt(
                    sessionID: "codex:cross-turn-1",
                    hostKind: .codexDesktop,
                    turnGeneration: 2,
                    outcome: "jumped_session"
                )
            ]
        )
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertFalse(try XCTUnwrap(store.sessions.first(where: { $0.id == "codex:cross-turn-1" })).hasUnseenFinished)
        XCTAssertTrue(try XCTUnwrap(store.sessions.first(where: { $0.id == "claude:other-pending" })).hasUnseenFinished)
    }

    func testPresetPendingAcceptanceSnapshotWireJSONDecodesWithZeroDroppedSessions() throws {
        let wireJSON = """
        {
          "schema_version": "1.0",
          "captured_at": "2026-12-21T07:00:31.000Z",
          "sessions": [
            {
              "session_id": "claude:cross-turn-peer",
              "harness": "claude",
              "root_instance_id": "claude:cross-turn-peer",
              "aggregated_state": "waiting_input",
              "root_state": "waiting_input",
              "root_reason": "waiting_for_user_input",
              "has_degraded_nodes": false,
              "counts_by_state": { "idle": 0, "working": 0, "waiting_input": 1, "finished": 0, "error": 0, "stale": 0 },
              "attention_instances": ["claude:cross-turn-peer"],
              "archived": false,
              "updated_at": "2026-12-21T07:00:32.000Z",
              "instances": [
                {
                  "instance_id": "claude:cross-turn-peer",
                  "session_id": "claude:cross-turn-peer",
                  "harness": "claude",
                  "primary_state": "waiting_input",
                  "reason": "waiting_for_user_input",
                  "lifecycle": "alive",
                  "state_since": "2026-12-21T07:00:32.000Z",
                  "last_seen_at": "2026-12-21T07:00:32.000Z",
                  "turn_generation": 1,
                  "pending_blockers": [{ "blocker_id": "blk-peer-1", "kind": "user_question", "summary": "Choose target branch" }],
                  "background_task_count": 0,
                  "background_tasks": [],
                  "confidence": "authoritative",
                  "blind_spots": [],
                  "participation": "participant",
                  "parent_lost": false,
                  "metadata": { "cwd": "/tmp/ws", "workspace_root": "/tmp/ws", "title": "Cross-Turn Peer Question" }
                }
              ]
            },
            {
              "session_id": "codex:cross-turn-1",
              "harness": "codex",
              "root_instance_id": "codex:cross-turn-1",
              "aggregated_state": "finished",
              "root_state": "finished",
              "root_reason": "turn_completed",
              "has_degraded_nodes": false,
              "counts_by_state": { "idle": 0, "working": 0, "waiting_input": 0, "finished": 1, "error": 0, "stale": 0 },
              "attention_instances": ["codex:cross-turn-1"],
              "archived": false,
              "updated_at": "2026-12-21T07:00:31.000Z",
              "instances": [
                {
                  "instance_id": "codex:cross-turn-1",
                  "session_id": "codex:cross-turn-1",
                  "harness": "codex",
                  "primary_state": "finished",
                  "reason": "turn_completed",
                  "lifecycle": "alive",
                  "state_since": "2026-12-21T07:00:31.000Z",
                  "last_seen_at": "2026-12-21T07:00:31.000Z",
                  "turn_generation": 2,
                  "pending_blockers": [],
                  "background_task_count": 0,
                  "background_tasks": [],
                  "confidence": "authoritative",
                  "blind_spots": [],
                  "participation": "participant",
                  "parent_lost": false,
                  "metadata": { "cwd": "/tmp/ws", "workspace_root": "/tmp/ws", "title": "Cross-Turn Delayed Receipt" }
                }
              ]
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(MonitorSnapshot.self, from: Data(wireJSON.utf8))
        XCTAssertEqual(decoded.sessions.count, 2, "Preset L4 snapshot wire schema must decode with zero dropped sessions")
        XCTAssertEqual(decoded.sessions.map(\.sessionId), ["claude:cross-turn-peer", "codex:cross-turn-1"])
        XCTAssertEqual(decoded.sessions[1].instances.first?.turnGeneration, 2)
    }
}
