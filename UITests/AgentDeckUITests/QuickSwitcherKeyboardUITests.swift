import Foundation
import XCTest

@MainActor
final class QuickSwitcherKeyboardUITests: L4UITestCase {
    private let mainWindowID = "agentdeck.mainWindow"
    private let dashboardQuickSwitcherButtonID = "dashboard.toolbar.quickSwitcherButton"
    private let dashboardAttentionJumpButtonID = "dashboard.attention.jumpButton"

    private let quickSwitcherPanelID = "quickSwitcher.panel"
    private let quickSwitcherSearchFieldID = "quickSwitcher.searchField"
    private let quickSwitcherStatusHintID = "quickSwitcher.statusHint"
    private let quickSwitcherResultCountID = "quickSwitcher.resultCount"

    private let peerSessionID = "claude:cross-turn-peer"
    private let targetSessionID = "codex:cross-turn-1"
    private let otherPendingSessionID = "claude:other-pending"

    private let workspacePath = "/tmp/agent-deck-l4-quickswitcher"
    private let otherWorkspacePath = "/tmp/agent-deck-l4-other"

    private func rowID(_ sessionID: String) -> String {
        "quickSwitcher.row.\(sessionID)"
    }

    private func cardID(_ sessionID: String) -> String {
        "session-deck-card-\(sessionID)"
    }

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
            peerSessionID: .init(
                kind: "cursor",
                workspacePath: workspacePath,
                supportsJump: true
            ),
            targetSessionID: .init(
                kind: "codexDesktop",
                workspacePath: workspacePath,
                nativeSessionId: "cross-turn-1",
                supportsJump: true
            ),
            otherPendingSessionID: .init(
                kind: "cursor",
                workspacePath: otherWorkspacePath,
                supportsJump: true
            )
        ]
    }

    private func makePresetPendingAcceptanceSnapshot(
        targetTurnGeneration: Int,
        targetStateSince: String,
        includePeerQuestion: Bool = true
    ) -> L4MonitorSnapshotPayload {
        var sessions: [L4MonitorSnapshotPayload.SessionAggregate] = []
        if includePeerQuestion {
            sessions.append(
                .init(
                    sessionId: peerSessionID,
                    harness: "claude",
                    rootInstanceId: peerSessionID,
                    aggregatedState: "waiting_input",
                    rootState: "waiting_input",
                    rootReason: "waiting_for_user_input",
                    countsByState: .init(waitingInput: 1),
                    attentionInstances: [peerSessionID],
                    updatedAt: "2026-12-21T07:00:32.000Z",
                    instances: [
                        .init(
                            instanceId: peerSessionID,
                            sessionId: peerSessionID,
                            harness: "claude",
                            primaryState: "waiting_input",
                            reason: "waiting_for_user_input",
                            stateSince: "2026-12-21T07:00:32.000Z",
                            lastSeenAt: "2026-12-21T07:00:32.000Z",
                            turnGeneration: 1,
                            pendingBlockers: [
                                .init(
                                    blockerId: "blk-peer-1",
                                    kind: "user_question",
                                    summary: "Choose target branch"
                                )
                            ],
                            metadata: .init(
                                cwd: workspacePath,
                                workspaceRoot: workspacePath,
                                title: "Cross-Turn Peer Question"
                            )
                        )
                    ]
                )
            )
        }

        sessions.append(
            .init(
                sessionId: targetSessionID,
                harness: "codex",
                rootInstanceId: targetSessionID,
                aggregatedState: "finished",
                rootState: "finished",
                rootReason: "turn_completed",
                countsByState: .init(finished: 1),
                attentionInstances: [targetSessionID],
                updatedAt: targetStateSince,
                instances: [
                    .init(
                        instanceId: targetSessionID,
                        sessionId: targetSessionID,
                        harness: "codex",
                        primaryState: "finished",
                        reason: "turn_completed",
                        stateSince: targetStateSince,
                        lastSeenAt: targetStateSince,
                        turnGeneration: targetTurnGeneration,
                        metadata: .init(
                            cwd: workspacePath,
                            workspaceRoot: workspacePath,
                            title: "Cross-Turn Delayed Receipt"
                        )
                    )
                ]
            )
        )

        sessions.append(
            .init(
                sessionId: otherPendingSessionID,
                harness: "claude",
                rootInstanceId: otherPendingSessionID,
                aggregatedState: "finished",
                rootState: "finished",
                rootReason: "turn_completed",
                countsByState: .init(finished: 1),
                attentionInstances: [otherPendingSessionID],
                updatedAt: "2026-12-21T07:00:25.000Z",
                instances: [
                    .init(
                        instanceId: otherPendingSessionID,
                        sessionId: otherPendingSessionID,
                        harness: "claude",
                        primaryState: "finished",
                        reason: "turn_completed",
                        stateSince: "2026-12-21T07:00:25.000Z",
                        lastSeenAt: "2026-12-21T07:00:25.000Z",
                        turnGeneration: 1,
                        metadata: .init(
                            cwd: otherWorkspacePath,
                            workspaceRoot: otherWorkspacePath,
                            title: "Other Pending Acceptance"
                        )
                    )
                ]
            )
        )

        return L4MonitorSnapshotPayload(
            capturedAt: targetStateSince,
            sessions: sessions
        )
    }

    private func staticTextValue(_ element: XCUIElement) -> String {
        (element.value as? String) ?? element.label
    }

    private func recordedJumps(at url: URL) -> [L4RecordedRequest] {
        readRecordedRequests(at: url).filter { $0.kind == "jump" }
    }

    private func locateQuickSwitcherPanel(
        app: XCUIApplication,
        scenario: String,
        step: String,
        reproduce: String
    ) -> XCUIElement {
        waitForCondition(
            scenario: scenario,
            step: step,
            expected: "Quick Switcher floating panel '\(quickSwitcherPanelID)' opens and becomes visible",
            reproduceCommand: reproduce,
            describeActual: { self.describeTopLevelSurfaces(in: app) }
        ) {
            self.floatingPanelElement(in: app, identifier: self.quickSwitcherPanelID).exists
        }
        return floatingPanelElement(in: app, identifier: quickSwitcherPanelID)
    }

    // MARK: - P0 Workflow: Keyboard Filter -> Arrow Select -> Failed Jump Preserves State -> Retry Clears Only Target Turn

    func testQuickSwitcherKeyboardFilterArrowSelectFailThenRetryClearsOnlyTargetTurn() throws {
        let scenario = "quick-switcher-keyboard-fail-then-retry"
        let reproduce = "./test.sh --layer L4 --filter '^xcuitest:AgentDeckUITests/QuickSwitcherKeyboardUITests/testQuickSwitcherKeyboardFilterArrowSelectFailThenRetryClearsOnlyTargetTurn$'"

        let run = try launchBlankIsolatedApp(
            t3Available: false,
            made90Detected: false,
            presetSnapshot: makePresetPendingAcceptanceSnapshot(
                targetTurnGeneration: 2,
                targetStateSince: "2026-12-21T07:00:31.000Z",
                includePeerQuestion: true
            ),
            presetHosts: makePresetHosts(),
            jumpRules: [
                .init(
                    sessionID: targetSessionID,
                    hostKind: "codexDesktop",
                    outcome: "failed",
                    message: "模拟宿主窗口未响应，请重试。"
                ),
                .init(
                    sessionID: targetSessionID,
                    hostKind: "codexDesktop",
                    outcome: "jumped_session",
                    detail: "codex:cross-turn-1:turn-2"
                )
            ],
            initialPreferencesJSON: makeSkippedOnboardingPreferencesJSON()
        )
        let app = run.app

        // 1. Verify Dashboard renders both preset pending-acceptance cards with "待验收".
        let mainWindow = waitForElement(
            app.windows[mainWindowID],
            scenario: scenario,
            step: "wait-dashboard-main-window",
            expected: "AgentDeckTestApp main Dashboard window opens with preset pending-acceptance sessions"
        )
        let targetCard = waitForElement(
            mainWindow.buttons[cardID(targetSessionID)],
            scenario: scenario,
            step: "locate-target-pending-card",
            expected: "Target session card '\(targetSessionID)' is visible on Dashboard"
        )
        let otherCard = waitForElement(
            mainWindow.buttons[cardID(otherPendingSessionID)],
            scenario: scenario,
            step: "locate-other-pending-card",
            expected: "Unrelated pending-acceptance session card '\(otherPendingSessionID)' is visible on Dashboard"
        )
        waitForPredicate(
            "label CONTAINS '待验收'",
            object: targetCard,
            scenario: scenario,
            step: "verify-initial-target-pending-acceptance",
            expected: "Target session card initially displays pending-acceptance label '待验收'"
        )
        waitForPredicate(
            "label CONTAINS '待验收'",
            object: otherCard,
            scenario: scenario,
            step: "verify-initial-other-pending-acceptance",
            expected: "Other session card initially displays pending-acceptance label '待验收'"
        )
        _ = waitForElement(
            mainWindow.buttons[dashboardAttentionJumpButtonID],
            scenario: scenario,
            step: "verify-dashboard-attention-button",
            expected: "Dashboard attention queue button is visible for pending sessions"
        )

        // 2. Open Quick Switcher from Dashboard via real toolbar search button.
        let openSwitcherButton = waitForElement(
            mainWindow.buttons[dashboardQuickSwitcherButtonID],
            scenario: scenario,
            step: "locate-dashboard-quickswitcher-button",
            expected: "Dashboard toolbar Quick Switcher button is visible"
        )
        openSwitcherButton.click()

        let panel = locateQuickSwitcherPanel(
            app: app,
            scenario: scenario,
            step: "wait-quickswitcher-panel-open",
            reproduce: reproduce
        )
        let searchField = waitForElement(
            panel.textFields[quickSwitcherSearchFieldID],
            scenario: scenario,
            step: "locate-quickswitcher-search-field",
            expected: "Quick Switcher search field is exposed inside floating panel"
        )
        let resultCount = waitForElement(
            panel.staticTexts[quickSwitcherResultCountID],
            scenario: scenario,
            step: "locate-quickswitcher-result-count",
            expected: "Quick Switcher result count text is visible"
        )
        waitForPredicate(
            "value == '3 个会话'",
            object: resultCount,
            scenario: scenario,
            step: "verify-initial-unfiltered-count",
            expected: "Quick Switcher initially lists all 3 preset sessions"
        )

        // 3. WITHOUT clicking the search box first, type search query directly via keyboard -> list filters immediately.
        app.typeText("cross-turn")

        let peerRow = waitForElement(
            panel.buttons[rowID(peerSessionID)],
            scenario: scenario,
            step: "verify-peer-row-after-typing",
            expected: "Filtered list contains matching peer session '\(peerSessionID)'"
        )
        let targetRow = waitForElement(
            panel.buttons[rowID(targetSessionID)],
            scenario: scenario,
            step: "verify-target-row-after-typing",
            expected: "Filtered list contains matching target session '\(targetSessionID)'"
        )
        waitForPredicate(
            "value == '2 个会话'",
            object: resultCount,
            scenario: scenario,
            step: "verify-filtered-count-without-clicking-search",
            expected: "Typing without clicking search box immediately filters list to 2 matching sessions"
        )
        waitForDisappearance(
            panel.buttons[rowID(otherPendingSessionID)],
            scenario: scenario,
            step: "verify-other-session-filtered-out",
            expected: "Unrelated pending-acceptance session '\(otherPendingSessionID)' is filtered out"
        )
        XCTAssertEqual(
            searchField.value as? String,
            "cross-turn",
            "[scenario: \(scenario)] [step: verify-typed-query-without-click] Expected search field value 'cross-turn' | Actual: '\(String(describing: searchField.value))' | Reproduce: \(reproduce)"
        )

        // 4. Press Down/Up arrow keys to change selection -> select target session.
        waitForPredicate(
            "value == '已选中'",
            object: peerRow,
            scenario: scenario,
            step: "verify-initial-filtered-selection",
            expected: "Top matching peer row is initially selected"
        )
        app.typeKey(.downArrow, modifierFlags: [])
        waitForPredicate(
            "value == '已选中'",
            object: targetRow,
            scenario: scenario,
            step: "verify-down-arrow-selects-target",
            expected: "Down arrow moves selection to target pending-acceptance row '\(targetSessionID)'"
        )
        app.typeKey(.upArrow, modifierFlags: [])
        waitForPredicate(
            "value == '已选中'",
            object: peerRow,
            scenario: scenario,
            step: "verify-up-arrow-returns-to-peer",
            expected: "Up arrow moves selection back to peer row '\(peerSessionID)'"
        )
        app.typeKey(.downArrow, modifierFlags: [])
        waitForPredicate(
            "value == '已选中'",
            object: targetRow,
            scenario: scenario,
            step: "verify-down-arrow-reselects-target",
            expected: "Second Down arrow selects target row '\(targetSessionID)' for submission"
        )
        captureTestWindowScreenshot(app: app, step: "filtered-and-selected", window: panel)

        // 5. Press Return -> first jump FAILS on mock host -> preserves query, selection, retry feedback, and reminders!
        app.typeKey(.return, modifierFlags: [])

        let statusHint = waitForElement(
            panel.staticTexts[quickSwitcherStatusHintID],
            scenario: scenario,
            step: "wait-retry-feedback-after-first-failure",
            expected: "Quick Switcher re-presents with retryable status hint after first jump failure"
        )
        waitForCondition(
            scenario: scenario,
            step: "verify-retry-hint-copy",
            expected: "Status hint contains '按回车重试'",
            reproduceCommand: reproduce,
            describeActual: { "statusHint='\(self.staticTextValue(statusHint))'" }
        ) {
            self.staticTextValue(statusHint).contains("按回车重试")
        }
        XCTAssertEqual(
            searchField.value as? String,
            "cross-turn",
            "[scenario: \(scenario)] [step: verify-query-preserved-on-failure] Expected search query 'cross-turn' preserved | Actual: '\(String(describing: searchField.value))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            targetRow.value as? String,
            "已选中",
            "[scenario: \(scenario)] [step: verify-selection-preserved-on-failure] Expected target row to remain selected ('已选中') | Actual: '\(String(describing: targetRow.value))' | Reproduce: \(reproduce)"
        )

        waitForCondition(
            scenario: scenario,
            step: "verify-first-failed-host-request-recorded",
            expected: "Mock host records exact 1 failed jump request targeting '\(targetSessionID)' turn 2",
            reproduceCommand: reproduce,
            describeActual: { "jumps=\(self.recordedJumps(at: run.recordedRequestsURL))" }
        ) {
            let jumps = self.recordedJumps(at: run.recordedRequestsURL)
            guard jumps.count == 1, let first = jumps.first else { return false }
            return first.sessionID == self.targetSessionID
                && first.hostKind == "codexDesktop"
                && first.turnGeneration == 2
                && first.outcome == "failed"
        }

        // Verify neither target nor other session had its pending-acceptance reminder cleared after failure.
        XCTAssertTrue(
            targetCard.label.contains("待验收"),
            "[scenario: \(scenario)] [step: verify-target-reminder-retained-on-failure] Expected target card to retain '待验收' | Actual: '\(targetCard.label)' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            otherCard.label.contains("待验收"),
            "[scenario: \(scenario)] [step: verify-other-reminder-retained-on-failure] Expected other card to retain '待验收' | Actual: '\(otherCard.label)' | Reproduce: \(reproduce)"
        )
        captureTestWindowScreenshot(app: app, step: "failure-retry-preserved", window: panel)

        // 6. Press Return a SECOND time WITHOUT re-typing or clicking -> retry succeeds!
        app.typeKey(.return, modifierFlags: [])

        waitForDisappearance(
            panel,
            scenario: scenario,
            step: "wait-panel-dismiss-on-retry-success",
            expected: "Quick Switcher dismisses after retry jump succeeds"
        )
        waitForCondition(
            scenario: scenario,
            step: "verify-exact-two-host-requests-and-turns",
            expected: "Mock host records exact 2 jump requests for '\(targetSessionID)' turn 2 (failed then jumped_session)",
            reproduceCommand: reproduce,
            describeActual: { "jumps=\(self.recordedJumps(at: run.recordedRequestsURL))" }
        ) {
            let jumps = self.recordedJumps(at: run.recordedRequestsURL)
            guard jumps.count == 2 else { return false }
            return jumps[0].sessionID == self.targetSessionID
                && jumps[0].hostKind == "codexDesktop"
                && jumps[0].turnGeneration == 2
                && jumps[0].outcome == "failed"
                && jumps[1].sessionID == self.targetSessionID
                && jumps[1].hostKind == "codexDesktop"
                && jumps[1].turnGeneration == 2
                && jumps[1].outcome == "jumped_session"
        }

        // Only target turn's pending-acceptance reminder clears; unrelated session remains "待验收".
        waitForPredicate(
            "label CONTAINS '已完成' AND NOT (label CONTAINS '待验收')",
            object: targetCard,
            scenario: scenario,
            step: "verify-target-reminder-cleared-after-retry-success",
            expected: "Target session card updates from '待验收' to '已完成' after matching turn succeeds"
        )
        XCTAssertTrue(
            otherCard.label.contains("待验收"),
            "[scenario: \(scenario)] [step: verify-other-session-reminder-still-intact] Expected other session card to keep '待验收' | Actual: '\(otherCard.label)' | Reproduce: \(reproduce)"
        )
        captureTestWindowScreenshot(app: app, step: "dashboard-after-retry-success", window: mainWindow)
    }

    // MARK: - Cross-Turn Protection: Stale Turn 1 Success Must Not Clear Newer Turn 2 or Other Session

    func testQuickSwitcherStaleTurnJumpSuccessDoesNotClearNewerTurnReminder() throws {
        let scenario = "quick-switcher-cross-turn-stale-receipt-protection"
        let reproduce = "./test.sh --layer L4 --filter '^xcuitest:AgentDeckUITests/QuickSwitcherKeyboardUITests/testQuickSwitcherStaleTurnJumpSuccessDoesNotClearNewerTurnReminder$'"

        let turn1Snapshot = makePresetPendingAcceptanceSnapshot(
            targetTurnGeneration: 1,
            targetStateSince: "2026-12-21T07:00:15.000Z",
            includePeerQuestion: false
        )
        let turn2Snapshot = makePresetPendingAcceptanceSnapshot(
            targetTurnGeneration: 2,
            targetStateSince: "2026-12-21T07:00:45.000Z",
            includePeerQuestion: false
        )

        let run = try launchBlankIsolatedApp(
            t3Available: false,
            made90Detected: false,
            presetSnapshot: turn1Snapshot,
            presetHosts: makePresetHosts(),
            jumpRules: [
                .init(
                    sessionID: targetSessionID,
                    hostKind: "codexDesktop",
                    outcome: "jumped_session",
                    detail: "codex:cross-turn-1:turn-1-stale",
                    emitSnapshotBeforeReturn: turn2Snapshot,
                    delayMilliseconds: 200
                ),
                .init(
                    sessionID: targetSessionID,
                    hostKind: "codexDesktop",
                    outcome: "jumped_session",
                    detail: "codex:cross-turn-1:turn-2-confirmed"
                )
            ],
            initialPreferencesJSON: makeSkippedOnboardingPreferencesJSON()
        )
        let app = run.app

        let mainWindow = waitForElement(
            app.windows[mainWindowID],
            scenario: scenario,
            step: "wait-dashboard-window",
            expected: "Dashboard opens with Turn 1 target and unrelated pending-acceptance session"
        )
        let targetCard = waitForElement(
            mainWindow.buttons[cardID(targetSessionID)],
            scenario: scenario,
            step: "locate-target-card",
            expected: "Target session card is visible"
        )
        let otherCard = waitForElement(
            mainWindow.buttons[cardID(otherPendingSessionID)],
            scenario: scenario,
            step: "locate-other-card",
            expected: "Other pending-acceptance card is visible"
        )
        waitForPredicate(
            "label CONTAINS '待验收'",
            object: targetCard,
            scenario: scenario,
            step: "verify-turn1-pending",
            expected: "Target card shows '待验收' on Turn 1"
        )

        // Attempt 1: Jump to Turn 1 -> while in flight, Turn 2 completes -> Turn 1 receipt must NOT clear Turn 2!
        let openSwitcherButton = waitForElement(
            mainWindow.buttons[dashboardQuickSwitcherButtonID],
            scenario: scenario,
            step: "locate-quickswitcher-button-turn1",
            expected: "Dashboard Quick Switcher button is visible"
        )
        openSwitcherButton.click()

        let panel1 = locateQuickSwitcherPanel(
            app: app,
            scenario: scenario,
            step: "wait-panel-turn1",
            reproduce: reproduce
        )
        app.typeText("cross-turn")
        let targetRow1 = waitForElement(
            panel1.buttons[rowID(targetSessionID)],
            scenario: scenario,
            step: "wait-target-row-turn1",
            expected: "Target row appears after typing without clicking search box"
        )
        waitForPredicate(
            "value == '已选中'",
            object: targetRow1,
            scenario: scenario,
            step: "verify-target-selected-turn1",
            expected: "Target row is selected for Turn 1 jump"
        )
        app.typeKey(.return, modifierFlags: [])
        waitForDisappearance(
            panel1,
            scenario: scenario,
            step: "wait-panel-close-turn1",
            expected: "Quick Switcher closes after Turn 1 jump completes"
        )

        waitForCondition(
            scenario: scenario,
            step: "verify-turn1-jump-recorded",
            expected: "Mock host records Turn 1 jump request",
            reproduceCommand: reproduce,
            describeActual: { "jumps=\(self.recordedJumps(at: run.recordedRequestsURL))" }
        ) {
            let jumps = self.recordedJumps(at: run.recordedRequestsURL)
            guard jumps.count == 1, let first = jumps.first else { return false }
            return first.sessionID == self.targetSessionID
                && first.turnGeneration == 1
                && first.outcome == "jumped_session"
        }

        // Turn 2's reminder MUST remain intact on Dashboard after Turn 1's stale success receipt!
        XCTAssertTrue(
            targetCard.label.contains("待验收"),
            "[scenario: \(scenario)] [step: verify-turn2-not-cleared-by-turn1-success] Expected Turn 2 reminder to remain '待验收' | Actual: '\(targetCard.label)' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            otherCard.label.contains("待验收"),
            "[scenario: \(scenario)] [step: verify-other-session-untouched-after-turn1] Expected other session to keep '待验收' | Actual: '\(otherCard.label)' | Reproduce: \(reproduce)"
        )
        captureTestWindowScreenshot(app: app, step: "turn2-preserved-after-turn1-receipt", window: mainWindow)

        // Attempt 2: Re-open Quick Switcher, filter without clicking, press Return for Turn 2 -> NOW Turn 2 clears!
        openSwitcherButton.click()
        let panel2 = locateQuickSwitcherPanel(
            app: app,
            scenario: scenario,
            step: "wait-panel-turn2",
            reproduce: reproduce
        )
        app.typeText("cross-turn")
        let targetRow2 = waitForElement(
            panel2.buttons[rowID(targetSessionID)],
            scenario: scenario,
            step: "wait-target-row-turn2",
            expected: "Target row appears for Turn 2"
        )
        waitForPredicate(
            "value == '已选中'",
            object: targetRow2,
            scenario: scenario,
            step: "verify-target-selected-turn2",
            expected: "Target row is selected for Turn 2 jump"
        )
        app.typeKey(.return, modifierFlags: [])
        waitForDisappearance(
            panel2,
            scenario: scenario,
            step: "wait-panel-close-turn2",
            expected: "Quick Switcher closes after Turn 2 jump completes"
        )

        waitForCondition(
            scenario: scenario,
            step: "verify-two-turn-correlated-jumps",
            expected: "Mock host records exact 2 jump requests (turn 1 then turn 2)",
            reproduceCommand: reproduce,
            describeActual: { "jumps=\(self.recordedJumps(at: run.recordedRequestsURL))" }
        ) {
            let jumps = self.recordedJumps(at: run.recordedRequestsURL)
            guard jumps.count == 2 else { return false }
            return jumps[0].sessionID == self.targetSessionID
                && jumps[0].turnGeneration == 1
                && jumps[0].outcome == "jumped_session"
                && jumps[1].sessionID == self.targetSessionID
                && jumps[1].turnGeneration == 2
                && jumps[1].outcome == "jumped_session"
        }

        waitForPredicate(
            "label CONTAINS '已完成' AND NOT (label CONTAINS '待验收')",
            object: targetCard,
            scenario: scenario,
            step: "verify-turn2-cleared-after-matching-success",
            expected: "Target card clears to '已完成' only after matching Turn 2 jump succeeds"
        )
        XCTAssertTrue(
            otherCard.label.contains("待验收"),
            "[scenario: \(scenario)] [step: verify-other-session-still-pending-after-turn2] Expected other session to keep '待验收' | Actual: '\(otherCard.label)' | Reproduce: \(reproduce)"
        )
        captureTestWindowScreenshot(app: app, step: "turn2-cleared-other-intact", window: mainWindow)
    }
}
