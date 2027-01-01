@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import Foundation
import SwiftUI
import XCTest

@MainActor
final class DraftsAndSendSeamTests: XCTestCase {
    private struct StaticHostResolver: SessionHostResolving {
        let hosts: [String: DeckHost]

        func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
            _ = t3Enabled
            var map: [String: DeckHost] = [:]
            for session in snapshot.sessions {
                map[session.sessionId] = hosts[session.sessionId] ?? .statusOnly(kind: .unknownTerminal)
            }
            return ResolvedSnapshotHosts(hostsBySessionID: map)
        }
    }

    private struct RecordedActionRequest: Equatable {
        let hostKind: DeckHostKind
        let targetSessionID: String?
        let prompt: String
        let outcome: String
    }

    private final class ScriptedActionPerformer: HostActionPerforming, @unchecked Sendable {
        enum Behavior: Sendable {
            case succeed(delayMilliseconds: Int = 0)
            case fail(message: String, delayMilliseconds: Int = 0)
        }

        let hostKind: DeckHostKind
        let isActionAvailable: Bool
        private let lock = NSLock()
        private var behaviors: [Behavior]
        private var recorded: [RecordedActionRequest] = []

        init(
            hostKind: DeckHostKind = .t3,
            isActionAvailable: Bool = true,
            behaviors: [Behavior] = []
        ) {
            self.hostKind = hostKind
            self.isActionAvailable = isActionAvailable
            self.behaviors = behaviors
        }

        func snapshotRequests() -> [RecordedActionRequest] {
            lock.withLock { recorded }
        }

        func performAction(_ intent: ActionIntent) async throws -> HostActionReceipt {
            let targetSessionID: String?
            switch intent.target {
            case .existing(let id, _, _):
                targetSessionID = id
            case .new:
                targetSessionID = nil
            }

            let nextBehavior: Behavior = lock.withLock {
                if behaviors.isEmpty {
                    return .succeed()
                }
                return behaviors.removeFirst()
            }

            switch nextBehavior {
            case .succeed(let delayMs):
                if delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }
                lock.withLock {
                    recorded.append(
                        RecordedActionRequest(
                            hostKind: hostKind,
                            targetSessionID: targetSessionID,
                            prompt: intent.prompt,
                            outcome: "delivered"
                        )
                    )
                }
                return HostActionReceipt(
                    hostKind: hostKind,
                    targetSessionId: targetSessionID,
                    delivery: "mock-delivered"
                )

            case .fail(let message, let delayMs):
                if delayMs > 0 {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }
                lock.withLock {
                    recorded.append(
                        RecordedActionRequest(
                            hostKind: hostKind,
                            targetSessionID: targetSessionID,
                            prompt: intent.prompt,
                            outcome: "failed"
                        )
                    )
                }
                throw NSError(
                    domain: "DraftsAndSendSeamTests.ScriptedActionPerformer",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: message]
                )
            }
        }
    }

    private let rawSessionA = "claude:draft-a"
    private let rawSessionB = "codex:draft-b"
    private let threadA = "thread-alpha"
    private let threadB = "thread-beta"
    private var canonicalSessionA: String { "t3:\(threadA)" }
    private var canonicalSessionB: String { "t3:\(threadB)" }

    private let workspaceA = "/tmp/agent-deck-seam-drafts/alpha"
    private let workspaceB = "/tmp/agent-deck-seam-drafts/beta"

    private func makeTwoSendCapableSessionsStore(
        performer: ScriptedActionPerformer
    ) -> DeckStore {
        let projectA = DeckProject(path: workspaceA)
        let projectB = DeckProject(path: workspaceB)
        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [projectA, projectB])),
            defaultProject: nil,
            hostResolver: StaticHostResolver(hosts: [
                rawSessionA: .t3(.init(threadId: threadA, workspaceRoot: workspaceA)),
                rawSessionB: .t3(.init(threadId: threadB, workspaceRoot: workspaceB))
            ]),
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            actionPerformers: [performer],
            made90PresenceProbe: .constant(false)
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-26T10:00:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(
                    id: rawSessionA,
                    harness: TestHarnessFixtures.claude,
                    state: .waitingInput,
                    cwd: workspaceA,
                    title: "Alpha Draft Session",
                    updatedAt: "2026-12-26T10:00:00.000Z"
                ),
                DashboardHostTestHelpers.aggregate(
                    id: rawSessionB,
                    harness: TestHarnessFixtures.codex,
                    state: .working,
                    cwd: workspaceB,
                    title: "Beta Draft Session",
                    updatedAt: "2026-12-26T09:59:00.000Z"
                )
            ]
        ))
        store.selectSession(canonicalSessionA, acknowledge: false)
        return store
    }

    private func findDraftTextView(in host: OffscreenViewHost<DeckView>) -> NSTextView? {
        host.allViews().compactMap { $0 as? NSTextView }.first {
            $0.accessibilityIdentifier() == DeckAccessibilityID.inspectorDraftEditor
                || $0.enclosingScrollView?.accessibilityIdentifier() == DeckAccessibilityID.inspectorDraftEditor
        } ?? host.allViews().compactMap { $0 as? NSTextView }.first
    }

    // MARK: - Slice 1: Accessibility IDs & Per-Session Draft Preservation Across Switches

    func testPerSessionDraftsExposeStableAccessibilityIDsAndPreserveExactTextAcrossSwitches() throws {
        XCTAssertEqual(DeckAccessibilityID.dashboardSessionCard(canonicalSessionA), "session-deck-card-t3:thread-alpha")
        XCTAssertEqual(DeckAccessibilityID.inspectorDraftEditor, "dashboard.inspector.draftEditor")
        XCTAssertEqual(DeckAccessibilityID.inspectorDraftTargetHint, "dashboard.inspector.draftTargetHint")
        XCTAssertEqual(DeckAccessibilityID.inspectorClearDraftButton, "dashboard.inspector.clearDraftButton")
        XCTAssertEqual(DeckAccessibilityID.inspectorSendButton, "dashboard.inspector.sendButton")
        XCTAssertEqual(DeckAccessibilityID.confirmationSheet, "confirmation.sheet")
        XCTAssertEqual(DeckAccessibilityID.confirmationTargetProject, "confirmation.targetProject")
        XCTAssertEqual(DeckAccessibilityID.confirmationTargetTitle, "confirmation.targetTitle")
        XCTAssertEqual(DeckAccessibilityID.confirmationPrompt, "confirmation.prompt")
        XCTAssertEqual(DeckAccessibilityID.confirmationCancelButton, "confirmation.cancelButton")
        XCTAssertEqual(DeckAccessibilityID.confirmationConfirmButton, "confirmation.confirmButton")
        XCTAssertEqual(DeckAccessibilityID.dashboardToastMessage, "dashboard.toast.message")
        XCTAssertEqual(DeckAccessibilityID.dashboardToastRetryButton, "dashboard.toast.retryButton")
        XCTAssertEqual(DeckAccessibilityID.dashboardToastDismissButton, "dashboard.toast.dismissButton")

        let performer = ScriptedActionPerformer()
        let store = makeTwoSendCapableSessionsStore(performer: performer)
        let ui = DeckViewState()
        let host = OffscreenViewHost(
            rootView: DeckView(store: store, ui: ui, visibility: DeckWindowVisibility(isVisible: true)),
            size: NSSize(width: 1080, height: 680)
        )
        defer { host.teardown() }
        host.pumpLayout(duration: 0.06)

        let cardA = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(canonicalSessionA), role: .button)
        )
        let cardB = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(canonicalSessionB), role: .button)
        )

        // Verify composer editor & send button expose stable IDs.
        XCTAssertNotNil(host.findAccessibilityElement(identifier: DeckAccessibilityID.inspectorDraftEditor))
        XCTAssertNotNil(host.findAccessibilityElement(identifier: DeckAccessibilityID.inspectorSendButton, role: .button))

        // Type distinct draft into Session A.
        let draftA = "Alpha draft: verify release checklist\nLine 2 for Alpha."
        let editorA = try XCTUnwrap(findDraftTextView(in: host))
        XCTAssertTrue(host.makeFirstResponder(editorA))
        editorA.insertText(draftA, replacementRange: NSRange(location: 0, length: editorA.string.utf16.count))
        host.pumpLayout(duration: 0.06)
        XCTAssertEqual(ui.draft(for: .session(canonicalSessionA)).wrappedValue, draftA)
        XCTAssertNotNil(host.findAccessibilityElement(identifier: DeckAccessibilityID.inspectorDraftTargetHint))

        // Switch to Session B via real session card button -> editor starts empty for Session B.
        XCTAssertTrue(cardB.accessibilityPerformPress())
        host.pumpLayout(duration: 0.06)
        XCTAssertEqual(store.selectedID, canonicalSessionB)
        let editorB = try XCTUnwrap(findDraftTextView(in: host))
        XCTAssertEqual(editorB.string, "")

        // Type distinct draft into Session B.
        let draftB = "Beta draft: keep canary logs untouched."
        XCTAssertTrue(host.makeFirstResponder(editorB))
        editorB.insertText(draftB, replacementRange: NSRange(location: 0, length: editorB.string.utf16.count))
        host.pumpLayout(duration: 0.06)
        XCTAssertEqual(ui.draft(for: .session(canonicalSessionB)).wrappedValue, draftB)

        // Switch back to Session A -> exact draft A restored!
        XCTAssertTrue(cardA.accessibilityPerformPress())
        host.pumpLayout(duration: 0.06)
        XCTAssertEqual(store.selectedID, canonicalSessionA)
        let restoredA = try XCTUnwrap(findDraftTextView(in: host))
        XCTAssertEqual(restoredA.string, draftA)

        // Switch back to Session B -> exact draft B restored!
        XCTAssertTrue(cardB.accessibilityPerformPress())
        host.pumpLayout(duration: 0.06)
        XCTAssertEqual(store.selectedID, canonicalSessionB)
        let restoredB = try XCTUnwrap(findDraftTextView(in: host))
        XCTAssertEqual(restoredB.string, draftB)

        XCTAssertTrue(performer.snapshotRequests().isEmpty, "Draft typing and switching must never send host actions")
    }

    // MARK: - Slice 2: Confirmation Target/Body, Cancel = 0 Requests, Rapid Double-Confirm = 1 Request

    func testConfirmationDialogCancelProducesZeroRequestsAndRapidDoubleConfirmProducesSingleDelivery() async throws {
        let performer = ScriptedActionPerformer(behaviors: [
            .succeed(delayMilliseconds: 120),
            .succeed(delayMilliseconds: 120)
        ])
        let store = makeTwoSendCapableSessionsStore(performer: performer)
        let ui = DeckViewState()
        let host = OffscreenViewHost(
            rootView: DeckView(store: store, ui: ui, visibility: DeckWindowVisibility(isVisible: true)),
            size: NSSize(width: 1080, height: 680)
        )
        defer { host.teardown() }
        host.pumpLayout(duration: 0.06)

        // Seed distinct drafts on Session A and Session B.
        let draftA = "Deploy release candidate 1.4.2 to staging."
        let draftB = "Hold Beta draft until Alpha completes."
        ui.draft(for: .session(canonicalSessionA)).wrappedValue = draftA
        ui.draft(for: .session(canonicalSessionB)).wrappedValue = draftB
        host.pumpLayout(duration: 0.06)

        // Click real inspector Send button on Session A -> opens Confirmation intent.
        let sendButton = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.inspectorSendButton, role: .button)
        )
        XCTAssertTrue(sendButton.accessibilityPerformPress())
        host.pumpLayout(duration: 0.04)

        let cancelIntent = try XCTUnwrap(store.commandGateSlice.intent)
        XCTAssertEqual(cancelIntent.prompt, draftA)
        guard case .existing(let cancelTargetID, let cancelTitle, _) = cancelIntent.target else {
            return XCTFail("Expected existing session target in confirmation intent")
        }
        XCTAssertEqual(cancelTargetID, threadA)
        XCTAssertEqual(cancelTitle, "Alpha Draft Session")

        // Render ConfirmationSheet offscreen -> verify exact target & draft body -> click Cancel -> 0 requests!
        let cancelSheet = OffscreenViewHost(
            rootView: ConfirmationSheet(
                intent: cancelIntent,
                onCancel: { store.cancelIntent() },
                onConfirm: { store.confirm(cancelIntent) }
            ),
            size: NSSize(width: 540, height: 420)
        )
        defer { cancelSheet.teardown() }
        cancelSheet.pumpLayout(duration: 0.04)

        let targetProjectEl = try XCTUnwrap(
            cancelSheet.findAccessibilityElement(identifier: DeckAccessibilityID.confirmationTargetProject)
        )
        let targetTitleEl = try XCTUnwrap(
            cancelSheet.findAccessibilityElement(identifier: DeckAccessibilityID.confirmationTargetTitle)
        )
        let promptEl = try XCTUnwrap(
            cancelSheet.findAccessibilityElement(identifier: DeckAccessibilityID.confirmationPrompt)
        )
        XCTAssertEqual(targetProjectEl.accessibilityLabel(), "alpha")
        XCTAssertEqual(targetTitleEl.accessibilityLabel(), "Alpha Draft Session")
        XCTAssertEqual(promptEl.accessibilityLabel(), draftA)

        let cancelButton = try XCTUnwrap(
            cancelSheet.findAccessibilityElement(identifier: DeckAccessibilityID.confirmationCancelButton, role: .button)
        )
        XCTAssertTrue(cancelButton.accessibilityPerformPress())
        host.pumpLayout(duration: 0.04)

        XCTAssertNil(store.commandGateSlice.intent, "Canceling confirmation must dismiss pending intent")
        XCTAssertTrue(performer.snapshotRequests().isEmpty, "Canceling confirmation must produce 0 host requests")
        XCTAssertEqual(ui.draft(for: .session(canonicalSessionA)).wrappedValue, draftA, "Cancel must preserve Session A draft")
        XCTAssertEqual(ui.draft(for: .session(canonicalSessionB)).wrappedValue, draftB, "Cancel must leave Session B draft untouched")

        // Re-open confirmation -> rapid double-click Confirm -> strictly 1 host send request!
        XCTAssertTrue(sendButton.accessibilityPerformPress())
        host.pumpLayout(duration: 0.04)
        let confirmIntent = try XCTUnwrap(store.commandGateSlice.intent)

        let confirmSheet = OffscreenViewHost(
            rootView: ConfirmationSheet(
                intent: confirmIntent,
                onCancel: { store.cancelIntent() },
                onConfirm: { store.confirm(confirmIntent) }
            ),
            size: NSSize(width: 540, height: 420)
        )
        defer { confirmSheet.teardown() }
        confirmSheet.pumpLayout(duration: 0.04)

        let confirmButton = try XCTUnwrap(
            confirmSheet.findAccessibilityElement(identifier: DeckAccessibilityID.confirmationConfirmButton, role: .button)
        )
        // Fire rapid consecutive presses + direct store.confirm duplicate while in-flight.
        XCTAssertTrue(confirmButton.accessibilityPerformPress())
        _ = confirmButton.accessibilityPerformPress()
        store.confirm(confirmIntent)

        XCTAssertTrue(store.commandGateSlice.isSending, "First confirm must enter sending state synchronously")
        await DashboardHostTestHelpers.waitUntil {
            !store.commandGateSlice.isSending && !store.commandGateSlice.recentActions.isEmpty
        }
        host.pumpLayout(duration: 0.06)

        XCTAssertEqual(
            performer.snapshotRequests(),
            [
                RecordedActionRequest(
                    hostKind: .t3,
                    targetSessionID: threadA,
                    prompt: draftA,
                    outcome: "delivered"
                )
            ],
            "Rapid double-confirm must deliver strictly 1 host request with exact target session ID and exact body"
        )
        XCTAssertEqual(store.feedbackBannerSlice.message, "操作已发送。")
        XCTAssertEqual(
            ui.draft(for: .session(canonicalSessionA)).wrappedValue,
            "",
            "Successful send must clear the sent draft for Session A"
        )
        XCTAssertEqual(
            ui.draft(for: .session(canonicalSessionB)).wrappedValue,
            draftB,
            "Sending Session A must leave Session B's draft completely untouched"
        )
    }

    // MARK: - Slice 3: Send Failure Preserves Draft & Surfaces Retry Affordance -> Retry Adds Exactly 1 Request, Other Session Untouched

    func testSendFailurePreservesDraftShowsRetryAffordanceAndRetrySucceedsWithSingleRequestWhileOtherDraftUntouched() async throws {
        let performer = ScriptedActionPerformer(behaviors: [
            .fail(message: "模拟宿主拒绝本次发送，请重试。", delayMilliseconds: 40),
            .succeed(delayMilliseconds: 60)
        ])
        let store = makeTwoSendCapableSessionsStore(performer: performer)
        let ui = DeckViewState()
        let host = OffscreenViewHost(
            rootView: DeckView(store: store, ui: ui, visibility: DeckWindowVisibility(isVisible: true)),
            size: NSSize(width: 1080, height: 680)
        )
        defer { host.teardown() }
        host.pumpLayout(duration: 0.06)

        let draftA = "Retry me: apply hotfix to staging."
        let draftB = "Session B draft must stay untouched through A's failure and retry."
        ui.draft(for: .session(canonicalSessionA)).wrappedValue = draftA
        ui.draft(for: .session(canonicalSessionB)).wrappedValue = draftB
        host.pumpLayout(duration: 0.06)

        // Trigger Send on Session A -> confirm -> first send fails!
        let sendButton = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.inspectorSendButton, role: .button)
        )
        XCTAssertTrue(sendButton.accessibilityPerformPress())
        host.pumpLayout(duration: 0.04)
        let pending = try XCTUnwrap(store.commandGateSlice.intent)
        store.confirm(pending)

        await DashboardHostTestHelpers.waitUntil {
            !store.commandGateSlice.isSending && store.commandGateSlice.recentActions.count == 1
        }
        host.pumpLayout(duration: 0.08)

        // Verify failure recorded, draft A preserved, draft B preserved, and toast shows error + retry affordance!
        XCTAssertEqual(
            performer.snapshotRequests(),
            [
                RecordedActionRequest(
                    hostKind: .t3,
                    targetSessionID: threadA,
                    prompt: draftA,
                    outcome: "failed"
                )
            ]
        )
        XCTAssertEqual(ui.draft(for: .session(canonicalSessionA)).wrappedValue, draftA, "Failed send must preserve Session A draft")
        XCTAssertEqual(ui.draft(for: .session(canonicalSessionB)).wrappedValue, draftB, "Failed send must preserve Session B draft")
        let editorAfterFail = try XCTUnwrap(findDraftTextView(in: host))
        XCTAssertEqual(editorAfterFail.string, draftA)

        let toastMessage = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardToastMessage),
            "Failed send must surface error toast message"
        )
        XCTAssertTrue(
            toastMessage.searchableTextCandidates().contains { $0.contains("模拟宿主拒绝本次发送，请重试。") },
            "Toast message must include host rejection reason, got \(toastMessage.searchableTextCandidates())"
        )
        let retryButton = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardToastRetryButton, role: .button),
            "Failed send must show a Retry affordance button"
        )

        // Click Retry (plus rapid duplicate press) -> must add strictly 1 matching request and succeed!
        XCTAssertTrue(retryButton.accessibilityPerformPress())
        _ = retryButton.accessibilityPerformPress()

        await DashboardHostTestHelpers.waitUntil {
            !store.commandGateSlice.isSending && store.commandGateSlice.recentActions.count == 2
        }
        host.pumpLayout(duration: 0.08)

        XCTAssertEqual(
            performer.snapshotRequests(),
            [
                RecordedActionRequest(
                    hostKind: .t3,
                    targetSessionID: threadA,
                    prompt: draftA,
                    outcome: "failed"
                ),
                RecordedActionRequest(
                    hostKind: .t3,
                    targetSessionID: threadA,
                    prompt: draftA,
                    outcome: "delivered"
                )
            ],
            "Retry must add strictly 1 new matching request with exact target session ID and exact draft body"
        )
        XCTAssertNil(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardToastRetryButton, role: .button),
            "Retry button must disappear after retry succeeds"
        )
        XCTAssertEqual(store.feedbackBannerSlice.message, "操作已发送。")
        XCTAssertEqual(
            ui.draft(for: .session(canonicalSessionA)).wrappedValue,
            "",
            "Successful retry must consume Session A draft"
        )
        XCTAssertEqual(
            ui.draft(for: .session(canonicalSessionB)).wrappedValue,
            draftB,
            "Session B draft must remain completely untouched after Session A fails and retries"
        )

        // Switch to Session B via real card button -> confirm UI editor still displays exact Session B draft!
        let cardB = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(canonicalSessionB), role: .button)
        )
        XCTAssertTrue(cardB.accessibilityPerformPress())
        host.pumpLayout(duration: 0.06)
        let editorB = try XCTUnwrap(findDraftTextView(in: host))
        XCTAssertEqual(editorB.string, draftB)
    }

    func testPresetTwoSendCapableSessionsWireJSONDecodesWithZeroDroppedSessions() throws {
        let wireJSON = """
        {
          "schema_version": "1.0",
          "captured_at": "2026-12-26T10:00:00.000Z",
          "sessions": [
            {
              "session_id": "claude:draft-session-a",
              "harness": "claude",
              "root_instance_id": "claude:draft-session-a",
              "aggregated_state": "waiting_input",
              "root_state": "waiting_input",
              "root_reason": "waiting_for_user_input",
              "has_degraded_nodes": false,
              "counts_by_state": { "idle": 0, "working": 0, "waiting_input": 1, "finished": 0, "error": 0, "stale": 0 },
              "attention_instances": ["claude:draft-session-a"],
              "archived": false,
              "updated_at": "2026-12-26T10:00:00.000Z",
              "instances": [
                {
                  "instance_id": "claude:draft-session-a",
                  "session_id": "claude:draft-session-a",
                  "harness": "claude",
                  "primary_state": "waiting_input",
                  "reason": "waiting_for_user_input",
                  "lifecycle": "alive",
                  "state_since": "2026-12-26T10:00:00.000Z",
                  "last_seen_at": "2026-12-26T10:00:00.000Z",
                  "turn_generation": 1,
                  "pending_blockers": [{ "blocker_id": "blk-alpha-1", "kind": "user_question", "summary": "Ready for release instruction" }],
                  "background_task_count": 0,
                  "background_tasks": [],
                  "confidence": "authoritative",
                  "blind_spots": [],
                  "participation": "participant",
                  "parent_lost": false,
                  "metadata": { "cwd": "/tmp/agent-deck-l4-drafts/alpha", "workspace_root": "/tmp/agent-deck-l4-drafts/alpha", "title": "Alpha Draft Session" }
                }
              ]
            },
            {
              "session_id": "codex:draft-session-b",
              "harness": "codex",
              "root_instance_id": "codex:draft-session-b",
              "aggregated_state": "working",
              "root_state": "working",
              "root_reason": "tool_running",
              "has_degraded_nodes": false,
              "counts_by_state": { "idle": 0, "working": 1, "waiting_input": 0, "finished": 0, "error": 0, "stale": 0 },
              "attention_instances": [],
              "archived": false,
              "updated_at": "2026-12-26T09:59:00.000Z",
              "instances": [
                {
                  "instance_id": "codex:draft-session-b",
                  "session_id": "codex:draft-session-b",
                  "harness": "codex",
                  "primary_state": "working",
                  "reason": "tool_running",
                  "lifecycle": "alive",
                  "state_since": "2026-12-26T09:59:00.000Z",
                  "last_seen_at": "2026-12-26T09:59:00.000Z",
                  "turn_generation": 1,
                  "pending_blockers": [],
                  "background_task_count": 0,
                  "background_tasks": [],
                  "confidence": "authoritative",
                  "blind_spots": [],
                  "participation": "participant",
                  "parent_lost": false,
                  "metadata": { "cwd": "/tmp/agent-deck-l4-drafts/beta", "workspace_root": "/tmp/agent-deck-l4-drafts/beta", "title": "Beta Draft Session" }
                }
              ]
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(MonitorSnapshot.self, from: Data(wireJSON.utf8))
        XCTAssertEqual(decoded.sessions.count, 2, "Preset L4 snapshot wire schema must decode with zero dropped sessions")
        XCTAssertEqual(decoded.sessions.map(\.sessionId), ["claude:draft-session-a", "codex:draft-session-b"])
    }
}
