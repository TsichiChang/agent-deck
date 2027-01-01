import Foundation
import XCTest

@MainActor
final class DraftsAndSendUITests: L4UITestCase {
    private let mainWindowID = "agentdeck.mainWindow"
    private let inspectorDraftEditorID = "dashboard.inspector.draftEditor"
    private let inspectorDraftTargetHintID = "dashboard.inspector.draftTargetHint"
    private let inspectorSendButtonID = "dashboard.inspector.sendButton"
    private let confirmationTargetProjectID = "confirmation.targetProject"
    private let confirmationTargetTitleID = "confirmation.targetTitle"
    private let confirmationPromptID = "confirmation.prompt"
    private let confirmationCancelButtonID = "confirmation.cancelButton"
    private let confirmationConfirmButtonID = "confirmation.confirmButton"
    private let dashboardToastMessageID = "dashboard.toast.message"
    private let dashboardToastRetryButtonID = "dashboard.toast.retryButton"

    private let rawSessionA = "claude:draft-session-a"
    private let rawSessionB = "codex:draft-session-b"
    private let threadA = "thread-alpha"
    private let threadB = "thread-beta"

    private let workspaceA = "/tmp/agent-deck-l4-drafts/alpha"
    private let workspaceB = "/tmp/agent-deck-l4-drafts/beta"

    private var cardAID: String { "session-deck-card-t3:\(threadA)" }
    private var cardBID: String { "session-deck-card-t3:\(threadB)" }

    private func makeSkippedOnboardingPreferencesJSON() -> Data {
        let json = """
        {
          "onboarding": {
            "firstCloseHintShown": false,
            "pendingRestarts": [],
            "quickStartDismissed": true,
            "welcome": "skipped"
          }
        }
        """
        return Data(json.utf8)
    }

    private func makePresetHosts() -> [String: L4LaunchConfigPayload.MockHostSpec] {
        [
            rawSessionA: .init(
                kind: "t3",
                workspacePath: workspaceA,
                threadId: threadA,
                environmentId: "env-l4-drafts",
                supportsJump: true
            ),
            rawSessionB: .init(
                kind: "t3",
                workspacePath: workspaceB,
                threadId: threadB,
                environmentId: "env-l4-drafts",
                supportsJump: true
            )
        ]
    }

    private func makeTwoSendCapableSessionsSnapshot() -> L4MonitorSnapshotPayload {
        L4MonitorSnapshotPayload(
            capturedAt: "2026-12-26T10:00:00.000Z",
            sessions: [
                .init(
                    sessionId: rawSessionA,
                    harness: "claude",
                    rootInstanceId: rawSessionA,
                    aggregatedState: "waiting_input",
                    rootState: "waiting_input",
                    rootReason: "waiting_for_user_input",
                    countsByState: .init(waitingInput: 1),
                    attentionInstances: [rawSessionA],
                    updatedAt: "2026-12-26T10:00:00.000Z",
                    instances: [
                        .init(
                            instanceId: rawSessionA,
                            sessionId: rawSessionA,
                            harness: "claude",
                            primaryState: "waiting_input",
                            reason: "waiting_for_user_input",
                            stateSince: "2026-12-26T10:00:00.000Z",
                            lastSeenAt: "2026-12-26T10:00:00.000Z",
                            turnGeneration: 1,
                            pendingBlockers: [
                                .init(
                                    blockerId: "blk-alpha-1",
                                    kind: "user_question",
                                    summary: "Ready for release instruction"
                                )
                            ],
                            metadata: .init(
                                cwd: workspaceA,
                                workspaceRoot: workspaceA,
                                title: "Alpha Draft Session"
                            )
                        )
                    ]
                ),
                .init(
                    sessionId: rawSessionB,
                    harness: "codex",
                    rootInstanceId: rawSessionB,
                    aggregatedState: "working",
                    rootState: "working",
                    rootReason: "tool_running",
                    countsByState: .init(working: 1),
                    attentionInstances: [],
                    updatedAt: "2026-12-26T09:59:00.000Z",
                    instances: [
                        .init(
                            instanceId: rawSessionB,
                            sessionId: rawSessionB,
                            harness: "codex",
                            primaryState: "working",
                            reason: "tool_running",
                            stateSince: "2026-12-26T09:59:00.000Z",
                            lastSeenAt: "2026-12-26T09:59:00.000Z",
                            turnGeneration: 1,
                            metadata: .init(
                                cwd: workspaceB,
                                workspaceRoot: workspaceB,
                                title: "Beta Draft Session"
                            )
                        )
                    ]
                )
            ]
        )
    }

    private func textValue(_ element: XCUIElement) -> String {
        if let value = element.value as? String, !value.isEmpty {
            return value
        }
        if !element.label.isEmpty {
            return element.label
        }
        return (element.value as? String) ?? ""
    }

    private func recordedSendRequests(at url: URL) -> [L4RecordedRequest] {
        readRecordedRequests(at: url).filter { $0.kind == "sendPrompt" }
    }

    private func draftEditor(in mainWindow: XCUIElement) -> XCUIElement {
        mainWindow.textViews[inspectorDraftEditorID]
    }

    private func typeDraft(
        _ text: String,
        in mainWindow: XCUIElement,
        scenario: String,
        step: String,
        reproduce: String
    ) {
        let editor = waitForElement(
            draftEditor(in: mainWindow),
            scenario: scenario,
            step: "\(step)-locate-editor",
            expected: "Inspector draft editor '\(inspectorDraftEditorID)' is visible"
        )
        editor.click()
        editor.typeText(text)
        waitForCondition(
            scenario: scenario,
            step: "\(step)-verify-typed-text",
            expected: "Inspector draft editor displays exact typed draft '\(text)'",
            reproduceCommand: reproduce,
            describeActual: { "editorValue='\(self.textValue(editor))'" }
        ) {
            self.textValue(editor) == text
        }
    }

    private func verifyConfirmationDialog(
        in mainWindow: XCUIElement,
        expectedProject: String,
        expectedTitle: String,
        expectedPrompt: String,
        scenario: String,
        step: String,
        reproduce: String
    ) -> (cancelButton: XCUIElement, confirmButton: XCUIElement) {
        let cancelButton = waitForElement(
            mainWindow.buttons[confirmationCancelButtonID],
            scenario: scenario,
            step: "\(step)-wait-cancel-button",
            expected: "Confirmation dialog Cancel button is visible"
        )
        let confirmButton = waitForElement(
            mainWindow.buttons[confirmationConfirmButtonID],
            scenario: scenario,
            step: "\(step)-wait-confirm-button",
            expected: "Confirmation dialog Confirm button is visible"
        )
        let targetProject = waitForElement(
            mainWindow.staticTexts[confirmationTargetProjectID],
            scenario: scenario,
            step: "\(step)-locate-target-project",
            expected: "Confirmation dialog target project text is visible"
        )
        let targetTitle = waitForElement(
            mainWindow.staticTexts[confirmationTargetTitleID],
            scenario: scenario,
            step: "\(step)-locate-target-title",
            expected: "Confirmation dialog target session title is visible"
        )
        let promptElement = waitForElement(
            mainWindow.staticTexts[confirmationPromptID],
            scenario: scenario,
            step: "\(step)-locate-prompt-body",
            expected: "Confirmation dialog draft body text is visible"
        )

        XCTAssertEqual(
            textValue(targetProject),
            expectedProject,
            "[scenario: \(scenario)] [step: \(step)-verify-project] Expected confirmation project '\(expectedProject)' | Actual: '\(textValue(targetProject))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            textValue(targetTitle),
            expectedTitle,
            "[scenario: \(scenario)] [step: \(step)-verify-title] Expected confirmation target title '\(expectedTitle)' | Actual: '\(textValue(targetTitle))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            textValue(promptElement),
            expectedPrompt,
            "[scenario: \(scenario)] [step: \(step)-verify-prompt] Expected confirmation prompt '\(expectedPrompt)' | Actual: '\(textValue(promptElement))' | Reproduce: \(reproduce)"
        )
        return (cancelButton, confirmButton)
    }

    // MARK: - P0 Workflow 1: Cross-Session Draft Preservation, Cancel = 0 Sends, Rapid Double-Confirm = 1 Send

    func testCrossSessionDraftPreservationCancelAndRapidDoubleConfirmProducesSingleDelivery() throws {
        let scenario = "drafts-preservation-cancel-and-double-confirm"
        let reproduce = "./test.sh --layer L4 --filter '^xcuitest:AgentDeckUITests/DraftsAndSendUITests/testCrossSessionDraftPreservationCancelAndRapidDoubleConfirmProducesSingleDelivery$'"

        let draftA = "Alpha draft: ship verified release candidate 102."
        let draftB = "Beta draft: preserve untouched while Alpha sends."

        let run = try launchBlankIsolatedApp(
            t3Available: true,
            made90Detected: false,
            presetSnapshot: makeTwoSendCapableSessionsSnapshot(),
            presetHosts: makePresetHosts(),
            actionRules: [
                .init(
                    kind: "sendPrompt",
                    sessionID: threadA,
                    shouldFail: false,
                    errorMessage: nil,
                    delayMilliseconds: 200
                )
            ],
            initialPreferencesJSON: makeSkippedOnboardingPreferencesJSON()
        )
        let app = run.app

        let mainWindow = waitForElement(
            app.windows[mainWindowID],
            scenario: scenario,
            step: "wait-dashboard-main-window",
            expected: "Isolated AgentDeckTestApp main Dashboard window opens"
        )
        let cardA = waitForElement(
            mainWindow.buttons[cardAID],
            scenario: scenario,
            step: "locate-session-a-card",
            expected: "Send-capable Session A card '\(cardAID)' is visible"
        )
        let cardB = waitForElement(
            mainWindow.buttons[cardBID],
            scenario: scenario,
            step: "locate-session-b-card",
            expected: "Send-capable Session B card '\(cardBID)' is visible"
        )

        // 1. Select Session A and enter distinct draft A.
        cardA.click()
        typeDraft(draftA, in: mainWindow, scenario: scenario, step: "type-draft-a", reproduce: reproduce)
        _ = waitForElement(
            mainWindow.staticTexts[inspectorDraftTargetHintID],
            scenario: scenario,
            step: "verify-draft-a-target-hint",
            expected: "Draft target hint appears for Session A"
        )

        // 2. Switch to Session B -> starts empty -> enter distinct draft B.
        cardB.click()
        let editor = draftEditor(in: mainWindow)
        waitForCondition(
            scenario: scenario,
            step: "verify-session-b-starts-empty",
            expected: "Switching to Session B shows empty draft editor",
            reproduceCommand: reproduce,
            describeActual: { "editorValue='\(self.textValue(editor))'" }
        ) {
            self.textValue(editor).isEmpty
        }
        typeDraft(draftB, in: mainWindow, scenario: scenario, step: "type-draft-b", reproduce: reproduce)

        // 3. Switch back and forth between Session A and Session B -> each restores exact draft text!
        cardA.click()
        waitForCondition(
            scenario: scenario,
            step: "verify-session-a-restores-exact-draft",
            expected: "Switching back to Session A restores exact draft '\(draftA)'",
            reproduceCommand: reproduce,
            describeActual: { "editorValue='\(self.textValue(editor))'" }
        ) {
            self.textValue(editor) == draftA
        }

        cardB.click()
        waitForCondition(
            scenario: scenario,
            step: "verify-session-b-restores-exact-draft",
            expected: "Switching back to Session B restores exact draft '\(draftB)'",
            reproduceCommand: reproduce,
            describeActual: { "editorValue='\(self.textValue(editor))'" }
        ) {
            self.textValue(editor) == draftB
        }

        cardA.click()
        waitForCondition(
            scenario: scenario,
            step: "verify-session-a-restored-before-send",
            expected: "Returning to Session A restores exact draft '\(draftA)' before confirmation",
            reproduceCommand: reproduce,
            describeActual: { "editorValue='\(self.textValue(editor))'" }
        ) {
            self.textValue(editor) == draftA
        }
        captureTestWindowScreenshot(app: app, step: "drafts-restored-across-switches", window: mainWindow)

        // 4. Open Confirmation dialog -> verify exact target & body -> Cancel -> 0 host requests!
        let sendButton = waitForElement(
            mainWindow.buttons[inspectorSendButtonID],
            scenario: scenario,
            step: "locate-send-button-before-cancel",
            expected: "Inspector Send button is visible"
        )
        sendButton.click()

        let (cancelButton, _) = verifyConfirmationDialog(
            in: mainWindow,
            expectedProject: "alpha",
            expectedTitle: "Alpha Draft Session",
            expectedPrompt: draftA,
            scenario: scenario,
            step: "verify-confirmation-before-cancel",
            reproduce: reproduce
        )
        captureTestWindowScreenshot(app: app, step: "confirmation-dialog-open", window: mainWindow)
        cancelButton.click()

        waitForDisappearance(
            cancelButton,
            scenario: scenario,
            step: "wait-confirmation-dismiss-on-cancel",
            expected: "Confirmation dialog dismisses after clicking Cancel"
        )
        XCTAssertEqual(
            recordedSendRequests(at: run.recordedRequestsURL).count,
            0,
            "[scenario: \(scenario)] [step: verify-zero-requests-on-cancel] Expected 0 host send requests after Cancel | Actual: \(recordedSendRequests(at: run.recordedRequestsURL)) | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            textValue(editor),
            draftA,
            "[scenario: \(scenario)] [step: verify-draft-a-preserved-after-cancel] Expected draft A preserved after Cancel | Actual: '\(textValue(editor))' | Reproduce: \(reproduce)"
        )

        // 5. Re-open Confirmation dialog -> rapid double-click Confirm -> strictly 1 delivery!
        sendButton.click()
        let (_, confirmButton) = verifyConfirmationDialog(
            in: mainWindow,
            expectedProject: "alpha",
            expectedTitle: "Alpha Draft Session",
            expectedPrompt: draftA,
            scenario: scenario,
            step: "verify-confirmation-before-double-confirm",
            reproduce: reproduce
        )
        confirmButton.doubleClick()

        waitForDisappearance(
            confirmButton,
            scenario: scenario,
            step: "wait-confirmation-dismiss-on-confirm",
            expected: "Confirmation dialog dismisses after rapid double-confirm"
        )

        let toastMessage = waitForElement(
            mainWindow.staticTexts[dashboardToastMessageID],
            scenario: scenario,
            step: "wait-sent-toast-after-confirm",
            expected: "Dashboard toast announces send completion"
        )
        waitForCondition(
            scenario: scenario,
            step: "verify-sent-toast-copy",
            expected: "Toast message says '操作已发送。'",
            reproduceCommand: reproduce,
            describeActual: { "toast='\(self.textValue(toastMessage))'" }
        ) {
            self.textValue(toastMessage).contains("操作已发送")
        }

        waitForCondition(
            scenario: scenario,
            step: "verify-single-delivered-host-request",
            expected: "Mock host records strictly 1 sendPrompt request for '\(threadA)' with exact draft body",
            reproduceCommand: reproduce,
            describeActual: { "requests=\(self.recordedSendRequests(at: run.recordedRequestsURL))" }
        ) {
            let sends = self.recordedSendRequests(at: run.recordedRequestsURL)
            guard sends.count == 1, let first = sends.first else { return false }
            return first.sessionID == self.threadA
                && first.hostKind == "t3"
                && first.prompt == draftA
                && first.outcome == "delivered"
        }

        waitForCondition(
            scenario: scenario,
            step: "verify-session-a-draft-cleared-on-success",
            expected: "Session A draft editor clears after successful send",
            reproduceCommand: reproduce,
            describeActual: { "editorValue='\(self.textValue(editor))'" }
        ) {
            self.textValue(editor).isEmpty
        }

        // Switch to Session B -> verify Session B draft is completely untouched!
        cardB.click()
        waitForCondition(
            scenario: scenario,
            step: "verify-session-b-draft-untouched-after-a-send",
            expected: "Session B retains exact draft '\(draftB)' after Session A sends",
            reproduceCommand: reproduce,
            describeActual: { "editorValue='\(self.textValue(editor))'" }
        ) {
            self.textValue(editor) == draftB
        }

        // Final sanity assertion: still strictly 1 request (no delayed duplicate delivery).
        XCTAssertEqual(
            recordedSendRequests(at: run.recordedRequestsURL).count,
            1,
            "[scenario: \(scenario)] [step: verify-still-single-request] Expected strictly 1 host send request | Actual: \(recordedSendRequests(at: run.recordedRequestsURL)) | Reproduce: \(reproduce)"
        )
        captureTestWindowScreenshot(app: app, step: "after-double-confirm-beta-untouched", window: mainWindow)
    }

    // MARK: - P0 Workflow 2: First Send Rejected -> Draft Preserved & Retry Succeeds With Single New Request

    func testSendFailurePreservesDraftOffersRetryAndRetryAddsSingleRequestLeavingOtherDraftUntouched() throws {
        let scenario = "drafts-send-failure-preserve-and-retry"
        let reproduce = "./test.sh --layer L4 --filter '^xcuitest:AgentDeckUITests/DraftsAndSendUITests/testSendFailurePreservesDraftOffersRetryAndRetryAddsSingleRequestLeavingOtherDraftUntouched$'"

        let draftA = "Alpha retry draft: run verification gate."
        let draftB = "Beta draft: untouched through Alpha failure and retry."
        let rejectionMessage = "模拟宿主拒绝本次发送，请重试。"

        let run = try launchBlankIsolatedApp(
            t3Available: true,
            made90Detected: false,
            presetSnapshot: makeTwoSendCapableSessionsSnapshot(),
            presetHosts: makePresetHosts(),
            actionRules: [
                .init(
                    kind: "sendPrompt",
                    sessionID: threadA,
                    shouldFail: true,
                    errorMessage: rejectionMessage,
                    delayMilliseconds: 80
                ),
                .init(
                    kind: "sendPrompt",
                    sessionID: threadA,
                    shouldFail: false,
                    errorMessage: nil,
                    delayMilliseconds: 80
                )
            ],
            initialPreferencesJSON: makeSkippedOnboardingPreferencesJSON()
        )
        let app = run.app

        let mainWindow = waitForElement(
            app.windows[mainWindowID],
            scenario: scenario,
            step: "wait-dashboard-main-window",
            expected: "Isolated AgentDeckTestApp main Dashboard window opens"
        )
        let cardA = waitForElement(
            mainWindow.buttons[cardAID],
            scenario: scenario,
            step: "locate-session-a-card",
            expected: "Session A card is visible"
        )
        let cardB = waitForElement(
            mainWindow.buttons[cardBID],
            scenario: scenario,
            step: "locate-session-b-card",
            expected: "Session B card is visible"
        )

        // 1. Seed distinct drafts in Session A and Session B, then return to Session A.
        cardA.click()
        typeDraft(draftA, in: mainWindow, scenario: scenario, step: "seed-draft-a", reproduce: reproduce)

        cardB.click()
        let editor = draftEditor(in: mainWindow)
        waitForCondition(
            scenario: scenario,
            step: "wait-empty-editor-on-b",
            expected: "Session B editor starts empty",
            reproduceCommand: reproduce,
            describeActual: { "editorValue='\(self.textValue(editor))'" }
        ) {
            self.textValue(editor).isEmpty
        }
        typeDraft(draftB, in: mainWindow, scenario: scenario, step: "seed-draft-b", reproduce: reproduce)

        cardA.click()
        waitForCondition(
            scenario: scenario,
            step: "verify-draft-a-restored",
            expected: "Session A restores exact draft '\(draftA)'",
            reproduceCommand: reproduce,
            describeActual: { "editorValue='\(self.textValue(editor))'" }
        ) {
            self.textValue(editor) == draftA
        }

        // 2. Open Confirmation -> confirm -> mock host rejects first send!
        let sendButton = waitForElement(
            mainWindow.buttons[inspectorSendButtonID],
            scenario: scenario,
            step: "locate-send-button",
            expected: "Inspector Send button is visible"
        )
        sendButton.click()

        let (_, confirmButton) = verifyConfirmationDialog(
            in: mainWindow,
            expectedProject: "alpha",
            expectedTitle: "Alpha Draft Session",
            expectedPrompt: draftA,
            scenario: scenario,
            step: "verify-confirmation-before-first-fail",
            reproduce: reproduce
        )
        confirmButton.click()
        waitForDisappearance(
            confirmButton,
            scenario: scenario,
            step: "wait-confirmation-dismiss-on-first-attempt",
            expected: "Confirmation dialog dismisses after confirming first attempt"
        )

        // 3. Verify failure toast + Retry affordance + preserved draft A + exact 1 failed request.
        let toastMessage = waitForElement(
            mainWindow.staticTexts[dashboardToastMessageID],
            scenario: scenario,
            step: "wait-failure-toast-message",
            expected: "Failure toast appears after host rejects first send"
        )
        waitForCondition(
            scenario: scenario,
            step: "verify-failure-toast-copy",
            expected: "Failure toast contains rejection message '\(rejectionMessage)'",
            reproduceCommand: reproduce,
            describeActual: { "toast='\(self.textValue(toastMessage))'" }
        ) {
            self.textValue(toastMessage).contains(rejectionMessage)
        }
        let retryButton = waitForElement(
            mainWindow.buttons[dashboardToastRetryButtonID],
            scenario: scenario,
            step: "wait-retry-affordance-button",
            expected: "Retry affordance button '\(dashboardToastRetryButtonID)' is shown in toast"
        )
        XCTAssertEqual(
            textValue(editor),
            draftA,
            "[scenario: \(scenario)] [step: verify-draft-a-preserved-on-failure] Expected draft A preserved after rejection | Actual: '\(textValue(editor))' | Reproduce: \(reproduce)"
        )
        waitForCondition(
            scenario: scenario,
            step: "verify-first-failed-request-recorded",
            expected: "Mock host records exact 1 failed sendPrompt request for '\(threadA)'",
            reproduceCommand: reproduce,
            describeActual: { "requests=\(self.recordedSendRequests(at: run.recordedRequestsURL))" }
        ) {
            let sends = self.recordedSendRequests(at: run.recordedRequestsURL)
            guard sends.count == 1, let first = sends.first else { return false }
            return first.sessionID == self.threadA
                && first.hostKind == "t3"
                && first.prompt == draftA
                && first.outcome == "failed"
        }
        captureTestWindowScreenshot(app: app, step: "failure-draft-preserved-and-retry-visible", window: mainWindow)

        // 4. Click Retry -> succeeds adding strictly 1 new matching request!
        retryButton.click()

        waitForDisappearance(
            retryButton,
            scenario: scenario,
            step: "wait-retry-button-disappear-on-success",
            expected: "Retry button disappears after retry succeeds"
        )
        waitForCondition(
            scenario: scenario,
            step: "verify-success-toast-after-retry",
            expected: "Toast updates to '操作已发送。' after retry succeeds",
            reproduceCommand: reproduce,
            describeActual: { "toast='\(self.textValue(toastMessage))'" }
        ) {
            self.textValue(toastMessage).contains("操作已发送")
        }
        waitForCondition(
            scenario: scenario,
            step: "verify-exact-two-requests-failed-then-delivered",
            expected: "Mock host records exact 2 requests (failed then delivered) matching '\(threadA)' and '\(draftA)'",
            reproduceCommand: reproduce,
            describeActual: { "requests=\(self.recordedSendRequests(at: run.recordedRequestsURL))" }
        ) {
            let sends = self.recordedSendRequests(at: run.recordedRequestsURL)
            guard sends.count == 2 else { return false }
            return sends[0].sessionID == self.threadA
                && sends[0].hostKind == "t3"
                && sends[0].prompt == draftA
                && sends[0].outcome == "failed"
                && sends[1].sessionID == self.threadA
                && sends[1].hostKind == "t3"
                && sends[1].prompt == draftA
                && sends[1].outcome == "delivered"
        }

        waitForCondition(
            scenario: scenario,
            step: "verify-session-a-draft-cleared-after-retry-success",
            expected: "Session A draft clears after retry succeeds",
            reproduceCommand: reproduce,
            describeActual: { "editorValue='\(self.textValue(editor))'" }
        ) {
            self.textValue(editor).isEmpty
        }

        // 5. Switch to Session B -> confirm Session B's draft remained completely untouched!
        cardB.click()
        waitForCondition(
            scenario: scenario,
            step: "verify-session-b-draft-untouched-after-retry",
            expected: "Session B draft remains exact '\(draftB)' after Session A fails and retries",
            reproduceCommand: reproduce,
            describeActual: { "editorValue='\(self.textValue(editor))'" }
        ) {
            self.textValue(editor) == draftB
        }
        captureTestWindowScreenshot(app: app, step: "retry-succeeded-beta-draft-untouched", window: mainWindow)
    }
}
