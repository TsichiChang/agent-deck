import Foundation
import XCTest

@MainActor
final class MenuBarPopoverToDashboardUITests: L4UITestCase {
    private let mainWindowID = "agentdeck.mainWindow"
    private let menuBarStatusItemID = "menuBar.statusItem"
    private let menuBarPopoverPanelID = "menuBar.popover.panel"
    private let popoverOpenDashboardButtonID = "menuBar.popover.openDashboardButton"
    private let popoverFocusHintID = "menuBar.popover.focusHint"

    private let inspectorTitleID = "dashboard.inspector.title"
    private let inspectorWorkspaceID = "dashboard.inspector.workspace"
    private let inspectorHostID = "dashboard.inspector.host"
    private let inspectorMetadataID = "dashboard.inspector.metadata"
    private let inspectorWorkspacePathID = "dashboard.inspector.workspacePath"
    private let inspectorCalloutDetailID = "dashboard.inspector.calloutDetail"

    private let defaultTopID = "claude:default-top"
    private let sameTitleAID = "claude:same-title-a"
    private let sameTitleBID = "claude:same-title-b"
    private let untouchedPendingID = "codex:untouched-pending"
    private let untouchedReadID = "codex:untouched-read"

    private let sharedTitle = "API 鉴权重构"
    private let defaultTopWorkspace = "/tmp/agent-deck-l4-popover/release-check"
    private let twinAWorkspace = "/tmp/agent-deck-l4-popover/twin-a/payments-service"
    private let twinBWorkspace = "/tmp/agent-deck-l4-popover/twin-b/payments-service"
    private let untouchedPendingWorkspace = "/tmp/agent-deck-l4-popover/cache-worker"
    private let untouchedReadWorkspace = "/tmp/agent-deck-l4-popover/log-archiver"

    private var trackedAppForFailureCapture: XCUIApplication?

    override func tearDownWithError() throws {
        if let run = testRun, run.totalFailureCount > 0, let app = trackedAppForFailureCapture,
           app.state == .runningForeground || app.state == .runningBackground {
            let popover = floatingPanelElement(in: app, identifier: menuBarPopoverPanelID)
            if popover.exists {
                _ = captureTestWindowScreenshot(app: app, step: "failure-state-popover", window: popover)
            }
        }
        trackedAppForFailureCapture = nil
        try super.tearDownWithError()
    }

    private func popoverRowID(_ sessionID: String) -> String {
        "menuBar.popover.row.\(sessionID)"
    }

    private func cardID(_ sessionID: String) -> String {
        "session-deck-card-\(sessionID)"
    }

    private func makeMenuBarOnlyPreferencesJSON() -> Data {
        let json = """
        {
          "menuBarIconEnabled": true,
          "onboarding": {
            "firstCloseHintShown": false,
            "pendingRestarts": [],
            "quickStartDismissed": true,
            "welcome": "skipped"
          },
          "openWindowOnLaunch": false
        }
        """
        return Data(json.utf8)
    }

    private func makePresetHosts() -> [String: L4LaunchConfigPayload.MockHostSpec] {
        [
            defaultTopID: .init(
                kind: "cursor",
                workspacePath: defaultTopWorkspace,
                supportsJump: true
            ),
            sameTitleAID: .init(
                kind: "cursor",
                workspacePath: twinAWorkspace,
                supportsJump: true
            ),
            sameTitleBID: .init(
                kind: "codexDesktop",
                workspacePath: twinBWorkspace,
                nativeSessionId: "same-title-b",
                supportsJump: true
            ),
            untouchedPendingID: .init(
                kind: "cursor",
                workspacePath: untouchedPendingWorkspace,
                supportsJump: true
            ),
            untouchedReadID: .init(
                kind: "vscode",
                workspacePath: untouchedReadWorkspace,
                supportsJump: true
            )
        ]
    }

    private func makeConfusingSessionsSnapshot() -> L4MonitorSnapshotPayload {
        L4MonitorSnapshotPayload(
            capturedAt: "2026-12-21T07:05:00.000Z",
            sessions: [
                .init(
                    sessionId: defaultTopID,
                    harness: "claude",
                    rootInstanceId: defaultTopID,
                    aggregatedState: "waiting_input",
                    rootState: "waiting_input",
                    rootReason: "waiting_for_user_input",
                    countsByState: .init(waitingInput: 1),
                    attentionInstances: [defaultTopID],
                    updatedAt: "2026-12-21T07:05:00.000Z",
                    instances: [
                        .init(
                            instanceId: defaultTopID,
                            sessionId: defaultTopID,
                            harness: "claude",
                            primaryState: "waiting_input",
                            reason: "waiting_for_user_input",
                            stateSince: "2026-12-21T07:05:00.000Z",
                            lastSeenAt: "2026-12-21T07:05:00.000Z",
                            turnGeneration: 1,
                            pendingBlockers: [
                                .init(
                                    blockerId: "blk-default-top",
                                    kind: "user_question",
                                    summary: "确认本次发布版本号"
                                )
                            ],
                            metadata: .init(
                                cwd: defaultTopWorkspace,
                                workspaceRoot: defaultTopWorkspace,
                                title: "发布前检查",
                                model: "claude-opus-4"
                            )
                        )
                    ]
                ),
                .init(
                    sessionId: sameTitleAID,
                    harness: "claude",
                    rootInstanceId: sameTitleAID,
                    aggregatedState: "waiting_input",
                    rootState: "waiting_input",
                    rootReason: "waiting_for_user_input",
                    countsByState: .init(waitingInput: 1),
                    attentionInstances: [sameTitleAID],
                    updatedAt: "2026-12-21T07:04:00.000Z",
                    instances: [
                        .init(
                            instanceId: sameTitleAID,
                            sessionId: sameTitleAID,
                            harness: "claude",
                            primaryState: "waiting_input",
                            reason: "waiting_for_user_input",
                            stateSince: "2026-12-21T07:04:00.000Z",
                            lastSeenAt: "2026-12-21T07:04:00.000Z",
                            turnGeneration: 2,
                            pendingBlockers: [
                                .init(
                                    blockerId: "blk-twin-a",
                                    kind: "user_question",
                                    summary: "确认测试环境回调地址"
                                )
                            ],
                            metadata: .init(
                                cwd: twinAWorkspace,
                                workspaceRoot: twinAWorkspace,
                                title: sharedTitle,
                                model: "claude-sonnet-4-twin-a"
                            )
                        )
                    ]
                ),
                .init(
                    sessionId: sameTitleBID,
                    harness: "claude",
                    rootInstanceId: sameTitleBID,
                    aggregatedState: "waiting_input",
                    rootState: "waiting_input",
                    rootReason: "waiting_for_user_input",
                    countsByState: .init(waitingInput: 1),
                    attentionInstances: [sameTitleBID],
                    updatedAt: "2026-12-21T07:03:00.000Z",
                    instances: [
                        .init(
                            instanceId: sameTitleBID,
                            sessionId: sameTitleBID,
                            harness: "claude",
                            primaryState: "waiting_input",
                            reason: "waiting_for_user_input",
                            stateSince: "2026-12-21T07:03:00.000Z",
                            lastSeenAt: "2026-12-21T07:03:00.000Z",
                            turnGeneration: 3,
                            pendingBlockers: [
                                .init(
                                    blockerId: "blk-twin-b",
                                    kind: "permission_approval",
                                    summary: "批准生产密钥轮换"
                                )
                            ],
                            metadata: .init(
                                cwd: twinBWorkspace,
                                workspaceRoot: twinBWorkspace,
                                title: sharedTitle,
                                model: "claude-sonnet-4-twin-b"
                            )
                        )
                    ]
                ),
                .init(
                    sessionId: untouchedPendingID,
                    harness: "codex",
                    rootInstanceId: untouchedPendingID,
                    aggregatedState: "finished",
                    rootState: "finished",
                    rootReason: "turn_completed",
                    countsByState: .init(finished: 1),
                    attentionInstances: [untouchedPendingID],
                    updatedAt: "2026-12-21T07:02:00.000Z",
                    instances: [
                        .init(
                            instanceId: untouchedPendingID,
                            sessionId: untouchedPendingID,
                            harness: "codex",
                            primaryState: "finished",
                            reason: "turn_completed",
                            stateSince: "2026-12-21T07:02:00.000Z",
                            lastSeenAt: "2026-12-21T07:02:00.000Z",
                            turnGeneration: 1,
                            metadata: .init(
                                cwd: untouchedPendingWorkspace,
                                workspaceRoot: untouchedPendingWorkspace,
                                title: "缓存预热脚本",
                                model: "gpt-5-codex"
                            )
                        )
                    ]
                ),
                .init(
                    sessionId: untouchedReadID,
                    harness: "codex",
                    rootInstanceId: untouchedReadID,
                    aggregatedState: "finished",
                    rootState: "finished",
                    rootReason: "turn_completed",
                    countsByState: .init(finished: 1),
                    attentionInstances: [],
                    updatedAt: "2026-12-21T07:01:00.000Z",
                    instances: [
                        .init(
                            instanceId: untouchedReadID,
                            sessionId: untouchedReadID,
                            harness: "codex",
                            primaryState: "finished",
                            reason: "turn_completed",
                            stateSince: "2026-12-21T07:01:00.000Z",
                            lastSeenAt: "2026-12-21T07:01:00.000Z",
                            turnGeneration: 1,
                            metadata: .init(
                                completionRead: true,
                                cwd: untouchedReadWorkspace,
                                workspaceRoot: untouchedReadWorkspace,
                                title: "日志归档检查",
                                model: "gpt-5-mini"
                            )
                        )
                    ]
                )
            ]
        )
    }

    private func readableText(_ element: XCUIElement) -> String {
        if let value = element.value as? String, !value.isEmpty {
            return value
        }
        return element.label
    }

    private func recordedJumps(at url: URL) -> [L4RecordedRequest] {
        readRecordedRequests(at: url).filter { $0.kind == "jump" }
    }

    private func openPopoverViaRealStatusItem(
        app: XCUIApplication,
        scenario: String,
        stepPrefix: String,
        reproduce: String
    ) -> XCUIElement {
        let statusItem = app.statusItems[menuBarStatusItemID]
        waitForCondition(
            scenario: scenario,
            step: "\(stepPrefix)-locate-status-item",
            expected: "AgentDeckTestApp menu bar status item '\(menuBarStatusItemID)' exists",
            reproduceCommand: reproduce,
            describeActual: { "statusItems=\(app.statusItems.allElementsBoundByIndex.map(\.identifier))" }
        ) {
            statusItem.exists
        }

        statusItem.click()

        waitForCondition(
            scenario: scenario,
            step: "\(stepPrefix)-wait-popover-open",
            expected: "Menu Bar Popover panel '\(menuBarPopoverPanelID)' opens after clicking real status item",
            reproduceCommand: reproduce,
            describeActual: { self.describeTopLevelSurfaces(in: app) }
        ) {
            self.floatingPanelElement(in: app, identifier: self.menuBarPopoverPanelID).exists
        }
        return floatingPanelElement(in: app, identifier: menuBarPopoverPanelID)
    }

    // MARK: - P1 Workflow: Menu Bar Popover Select Non-Default Same-Title Session -> Enter Dashboard -> Switch Session -> Preserve Untouched State

    func testMenuBarPopoverSelectNonDefaultSameTitleSessionOpensDashboardAndSwitchesCleanly() throws {
        let scenario = "menubar-popover-to-dashboard-same-title-disambiguation"
        let reproduce = "./test.sh --layer L4 --filter '^xcuitest:AgentDeckUITests/MenuBarPopoverToDashboardUITests/testMenuBarPopoverSelectNonDefaultSameTitleSessionOpensDashboardAndSwitchesCleanly$'"

        let run = try launchBlankIsolatedApp(
            t3Available: false,
            made90Detected: false,
            presetSnapshot: makeConfusingSessionsSnapshot(),
            presetHosts: makePresetHosts(),
            initialPreferencesJSON: makeMenuBarOnlyPreferencesJSON()
        )
        let app = run.app
        trackedAppForFailureCapture = app

        // 1. Launch starts menu-bar-only (Dashboard window closed) -> open popover via real status item.
        XCTAssertFalse(
            app.windows[mainWindowID].exists,
            "[scenario: \(scenario)] [step: verify-dashboard-initially-closed] Expected Dashboard window closed on launch when openWindowOnLaunch == false | Actual: window already open | Reproduce: \(reproduce)"
        )

        let popover1 = openPopoverViaRealStatusItem(
            app: app,
            scenario: scenario,
            stepPrefix: "first-open",
            reproduce: reproduce
        )

        let row0First = waitForElement(
            popover1.buttons[popoverRowID(defaultTopID)],
            scenario: scenario,
            step: "verify-row0-visible-in-popover",
            expected: "Default Row 0 session '\(defaultTopID)' appears in Menu Bar Popover"
        )
        let twinARowFirst = waitForElement(
            popover1.buttons[popoverRowID(sameTitleAID)],
            scenario: scenario,
            step: "verify-twin-a-visible-in-popover",
            expected: "Same-title Twin A session '\(sameTitleAID)' appears in Menu Bar Popover"
        )
        let twinBRowFirst = waitForElement(
            popover1.buttons[popoverRowID(sameTitleBID)],
            scenario: scenario,
            step: "verify-twin-b-visible-in-popover",
            expected: "Same-title Twin B session '\(sameTitleBID)' appears in Menu Bar Popover"
        )
        let untouchedPendingRow = waitForElement(
            popover1.buttons[popoverRowID(untouchedPendingID)],
            scenario: scenario,
            step: "verify-untouched-pending-visible-in-popover",
            expected: "Untouched pending-acceptance session '\(untouchedPendingID)' appears in Menu Bar Popover"
        )
        let untouchedReadRow = waitForElement(
            popover1.buttons[popoverRowID(untouchedReadID)],
            scenario: scenario,
            step: "verify-untouched-read-visible-in-popover",
            expected: "Untouched already-read session '\(untouchedReadID)' appears in Menu Bar Popover"
        )

        // Verify row content distinguishes the two identical-title, identical-project sessions.
        XCTAssertTrue(
            twinARowFirst.label.contains(sharedTitle) && twinARowFirst.label.contains("确认测试环境回调地址"),
            "[scenario: \(scenario)] [step: verify-twin-a-row-content] Expected Twin A row content to show '\(sharedTitle)' + '确认测试环境回调地址' | Actual: '\(twinARowFirst.label)' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            twinBRowFirst.label.contains(sharedTitle) && twinBRowFirst.label.contains("批准生产密钥轮换"),
            "[scenario: \(scenario)] [step: verify-twin-b-row-content] Expected Twin B row content to show '\(sharedTitle)' + '批准生产密钥轮换' | Actual: '\(twinBRowFirst.label)' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            untouchedPendingRow.label.contains("待验收"),
            "[scenario: \(scenario)] [step: verify-untouched-pending-popover-label] Expected untouched pending row to show '待验收' | Actual: '\(untouchedPendingRow.label)' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            untouchedReadRow.label.contains("已完成（已读）") && !untouchedReadRow.label.contains("待验收"),
            "[scenario: \(scenario)] [step: verify-untouched-read-popover-label] Expected untouched read row to show '已完成（已读）' without '待验收' | Actual: '\(untouchedReadRow.label)' | Reproduce: \(reproduce)"
        )

        // 2. Select non-default Row 2 (same-title Twin B, NOT Row 0 and NOT Twin A) via keyboard arrow navigation.
        app.typeKey(.downArrow, modifierFlags: [])
        waitForPredicate(
            "value == '已选中'",
            object: row0First,
            scenario: scenario,
            step: "verify-first-arrow-focuses-row0",
            expected: "First Down Arrow focuses Row 0 '\(defaultTopID)'"
        )
        app.typeKey(.downArrow, modifierFlags: [])
        waitForPredicate(
            "value == '已选中'",
            object: twinARowFirst,
            scenario: scenario,
            step: "verify-second-arrow-focuses-twin-a",
            expected: "Second Down Arrow focuses Twin A '\(sameTitleAID)'"
        )
        app.typeKey(.downArrow, modifierFlags: [])
        waitForPredicate(
            "value == '已选中'",
            object: twinBRowFirst,
            scenario: scenario,
            step: "verify-third-arrow-focuses-twin-b",
            expected: "Third Down Arrow focuses non-default Twin B '\(sameTitleBID)'"
        )
        XCTAssertEqual(
            row0First.value as? String,
            "未选中",
            "[scenario: \(scenario)] [step: verify-row0-unselected-when-twin-b-focused] Expected Row 0 unselected | Actual: '\(String(describing: row0First.value))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            twinARowFirst.value as? String,
            "未选中",
            "[scenario: \(scenario)] [step: verify-twin-a-unselected-when-twin-b-focused] Expected Twin A unselected | Actual: '\(String(describing: twinARowFirst.value))' | Reproduce: \(reproduce)"
        )
        let focusHint1 = waitForElement(
            popover1.staticTexts[popoverFocusHintID],
            scenario: scenario,
            step: "verify-popover-focus-hint-visible",
            expected: "Contextual selection feedback hint appears when a popover session row is selected"
        )
        XCTAssertTrue(
            readableText(focusHint1).contains("打开会话"),
            "[scenario: \(scenario)] [step: verify-popover-focus-hint-copy] Expected focus hint copy containing '打开会话' | Actual: '\(readableText(focusHint1))' | Reproduce: \(reproduce)"
        )
        captureTestWindowScreenshot(app: app, step: "popover-selected-twin-b", window: popover1)

        // 3. Click real "控制台" button in popover footer -> Dashboard opens in foreground on Twin B (NOT Row 0 / Twin A).
        let openDashboardButton1 = waitForElement(
            popover1.buttons[popoverOpenDashboardButtonID],
            scenario: scenario,
            step: "locate-popover-open-dashboard-button-1",
            expected: "Menu Bar Popover footer '控制台' button is visible"
        )
        openDashboardButton1.click()

        waitForDisappearance(
            popover1,
            scenario: scenario,
            step: "wait-popover-dismiss-after-opening-dashboard-1",
            expected: "Menu Bar Popover dismisses after clicking '控制台'"
        )
        let mainWindow = waitForElement(
            app.windows[mainWindowID],
            scenario: scenario,
            step: "wait-dashboard-window-foreground",
            expected: "Dashboard main window '\(mainWindowID)' opens in foreground"
        )
        waitForCondition(
            scenario: scenario,
            step: "verify-app-foreground-after-entering-dashboard",
            expected: "AgentDeckTestApp is running foreground with Dashboard window visible",
            reproduceCommand: reproduce,
            describeActual: { "app.state=\(app.state.rawValue), mainWindow.exists=\(mainWindow.exists)" }
        ) {
            app.state == .runningForeground && mainWindow.exists
        }

        let card0 = waitForElement(
            mainWindow.buttons[cardID(defaultTopID)],
            scenario: scenario,
            step: "locate-dashboard-card-row0",
            expected: "Row 0 session card exists on Dashboard"
        )
        let cardTwinA = waitForElement(
            mainWindow.buttons[cardID(sameTitleAID)],
            scenario: scenario,
            step: "locate-dashboard-card-twin-a",
            expected: "Same-title Twin A session card exists on Dashboard"
        )
        let cardTwinB = waitForElement(
            mainWindow.buttons[cardID(sameTitleBID)],
            scenario: scenario,
            step: "locate-dashboard-card-twin-b",
            expected: "Same-title Twin B session card exists on Dashboard"
        )
        let cardUntouchedPending = waitForElement(
            mainWindow.buttons[cardID(untouchedPendingID)],
            scenario: scenario,
            step: "locate-dashboard-card-untouched-pending",
            expected: "Untouched pending-acceptance session card exists on Dashboard"
        )
        let cardUntouchedRead = waitForElement(
            mainWindow.buttons[cardID(untouchedReadID)],
            scenario: scenario,
            step: "locate-dashboard-card-untouched-read",
            expected: "Untouched read session card exists on Dashboard"
        )

        waitForPredicate(
            "value == '已选中'",
            object: cardTwinB,
            scenario: scenario,
            step: "verify-dashboard-selected-twin-b",
            expected: "Dashboard selects exact canonical Twin B card '\(sameTitleBID)'"
        )
        XCTAssertEqual(
            card0.value as? String,
            "未选中",
            "[scenario: \(scenario)] [step: verify-dashboard-did-not-select-row0] Expected Row 0 card unselected | Actual: '\(String(describing: card0.value))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            cardTwinA.value as? String,
            "未选中",
            "[scenario: \(scenario)] [step: verify-dashboard-did-not-select-twin-a] Expected Twin A card unselected | Actual: '\(String(describing: cardTwinA.value))' | Reproduce: \(reproduce)"
        )

        // Verify Inspector details match Twin B specifically (title, workspace, full path, host, model, blocker detail).
        let inspectorTitle = waitForElement(
            mainWindow.staticTexts[inspectorTitleID],
            scenario: scenario,
            step: "locate-inspector-title-twin-b",
            expected: "Dashboard Inspector renders selected session title"
        )
        let inspectorWorkspacePath = waitForElement(
            mainWindow.staticTexts[inspectorWorkspacePathID],
            scenario: scenario,
            step: "locate-inspector-workspace-path-twin-b",
            expected: "Dashboard Inspector renders selected session workspacePath"
        )
        let inspectorHost = waitForElement(
            mainWindow.descendants(matching: .any)[inspectorHostID],
            scenario: scenario,
            step: "locate-inspector-host-twin-b",
            expected: "Dashboard Inspector renders selected session host tag"
        )
        let inspectorWorkspace = waitForElement(
            mainWindow.descendants(matching: .any)[inspectorWorkspaceID],
            scenario: scenario,
            step: "locate-inspector-workspace-twin-b",
            expected: "Dashboard Inspector renders selected session workspace tag"
        )
        let inspectorMetadata = waitForElement(
            mainWindow.staticTexts[inspectorMetadataID],
            scenario: scenario,
            step: "locate-inspector-metadata-twin-b",
            expected: "Dashboard Inspector renders selected session metadata"
        )
        let inspectorCalloutDetail = waitForElement(
            mainWindow.staticTexts[inspectorCalloutDetailID],
            scenario: scenario,
            step: "locate-inspector-callout-twin-b",
            expected: "Dashboard Inspector renders Twin B blocker detail"
        )

        XCTAssertEqual(
            readableText(inspectorTitle),
            sharedTitle,
            "[scenario: \(scenario)] [step: verify-inspector-title-twin-b] Expected '\(sharedTitle)' | Actual: '\(readableText(inspectorTitle))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            readableText(inspectorWorkspacePath),
            twinBWorkspace,
            "[scenario: \(scenario)] [step: verify-inspector-workspace-path-twin-b] Expected Twin B path '\(twinBWorkspace)' | Actual: '\(readableText(inspectorWorkspacePath))' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            readableText(inspectorWorkspace).contains("payments-service"),
            "[scenario: \(scenario)] [step: verify-inspector-workspace-twin-b] Expected 'payments-service' | Actual: '\(readableText(inspectorWorkspace))' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            readableText(inspectorHost).contains("Codex Desktop"),
            "[scenario: \(scenario)] [step: verify-inspector-host-twin-b] Expected 'Codex Desktop' | Actual: '\(readableText(inspectorHost))' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            readableText(inspectorMetadata).contains("claude-sonnet-4-twin-b"),
            "[scenario: \(scenario)] [step: verify-inspector-metadata-twin-b] Expected model 'claude-sonnet-4-twin-b' | Actual: '\(readableText(inspectorMetadata))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            readableText(inspectorCalloutDetail),
            "批准生产密钥轮换",
            "[scenario: \(scenario)] [step: verify-inspector-callout-twin-b] Expected Twin B blocker '批准生产密钥轮换' | Actual: '\(readableText(inspectorCalloutDetail))' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            recordedJumps(at: run.recordedRequestsURL).isEmpty,
            "[scenario: \(scenario)] [step: verify-no-unintended-host-jump-1] Inspecting in Dashboard must not dispatch host jumps | Actual: \(recordedJumps(at: run.recordedRequestsURL)) | Reproduce: \(reproduce)"
        )
        captureTestWindowScreenshot(app: app, step: "dashboard-selected-twin-b", window: mainWindow)

        // 4. Reopen Menu Bar Popover via real status item -> select ANOTHER session (same-title Twin A) -> Dashboard switches cleanly!
        let popover2 = openPopoverViaRealStatusItem(
            app: app,
            scenario: scenario,
            stepPrefix: "second-open",
            reproduce: reproduce
        )
        let row0Second = waitForElement(
            popover2.buttons[popoverRowID(defaultTopID)],
            scenario: scenario,
            step: "verify-row0-visible-in-popover-2",
            expected: "Row 0 appears in reopened popover"
        )
        let twinARowSecond = waitForElement(
            popover2.buttons[popoverRowID(sameTitleAID)],
            scenario: scenario,
            step: "verify-twin-a-visible-in-popover-2",
            expected: "Twin A appears in reopened popover"
        )
        let twinBRowSecond = waitForElement(
            popover2.buttons[popoverRowID(sameTitleBID)],
            scenario: scenario,
            step: "verify-twin-b-visible-in-popover-2",
            expected: "Twin B appears in reopened popover"
        )

        app.typeKey(.downArrow, modifierFlags: [])
        waitForPredicate(
            "value == '已选中'",
            object: row0Second,
            scenario: scenario,
            step: "verify-second-pass-arrow-row0",
            expected: "First Down Arrow in reopened popover focuses Row 0"
        )
        app.typeKey(.downArrow, modifierFlags: [])
        waitForPredicate(
            "value == '已选中'",
            object: twinARowSecond,
            scenario: scenario,
            step: "verify-second-pass-arrow-twin-a",
            expected: "Second Down Arrow in reopened popover focuses Twin A '\(sameTitleAID)'"
        )
        XCTAssertEqual(
            twinBRowSecond.value as? String,
            "未选中",
            "[scenario: \(scenario)] [step: verify-twin-b-unselected-in-popover-2] Expected Twin B unselected | Actual: '\(String(describing: twinBRowSecond.value))' | Reproduce: \(reproduce)"
        )
        captureTestWindowScreenshot(app: app, step: "popover-selected-twin-a", window: popover2)

        let openDashboardButton2 = waitForElement(
            popover2.buttons[popoverOpenDashboardButtonID],
            scenario: scenario,
            step: "locate-popover-open-dashboard-button-2",
            expected: "Menu Bar Popover footer '控制台' button is visible on second pass"
        )
        openDashboardButton2.click()

        waitForDisappearance(
            popover2,
            scenario: scenario,
            step: "wait-popover-dismiss-after-opening-dashboard-2",
            expected: "Menu Bar Popover dismisses after switching session to Dashboard"
        )

        // 5. Verify Dashboard switches cleanly to Twin A while untouched sessions retain exact reminders & read-state.
        waitForPredicate(
            "value == '已选中'",
            object: cardTwinA,
            scenario: scenario,
            step: "verify-dashboard-switched-to-twin-a",
            expected: "Dashboard switches selection to exact canonical Twin A card '\(sameTitleAID)'"
        )
        waitForPredicate(
            "value == '未选中'",
            object: cardTwinB,
            scenario: scenario,
            step: "verify-dashboard-unselected-twin-b",
            expected: "Previously selected Twin B card becomes unselected"
        )
        XCTAssertEqual(
            card0.value as? String,
            "未选中",
            "[scenario: \(scenario)] [step: verify-row0-still-unselected] Expected Row 0 unselected | Actual: '\(String(describing: card0.value))' | Reproduce: \(reproduce)"
        )

        waitForCondition(
            scenario: scenario,
            step: "verify-inspector-switched-to-twin-a-path",
            expected: "Inspector workspacePath updates to Twin A '\(twinAWorkspace)'",
            reproduceCommand: reproduce,
            describeActual: { "workspacePath='\(self.readableText(inspectorWorkspacePath))'" }
        ) {
            self.readableText(inspectorWorkspacePath) == self.twinAWorkspace
        }
        XCTAssertEqual(
            readableText(inspectorTitle),
            sharedTitle,
            "[scenario: \(scenario)] [step: verify-inspector-title-twin-a] Expected '\(sharedTitle)' | Actual: '\(readableText(inspectorTitle))' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            readableText(inspectorHost).contains("Cursor"),
            "[scenario: \(scenario)] [step: verify-inspector-host-twin-a] Expected 'Cursor' | Actual: '\(readableText(inspectorHost))' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            readableText(inspectorMetadata).contains("claude-sonnet-4-twin-a"),
            "[scenario: \(scenario)] [step: verify-inspector-metadata-twin-a] Expected model 'claude-sonnet-4-twin-a' | Actual: '\(readableText(inspectorMetadata))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            readableText(inspectorCalloutDetail),
            "确认测试环境回调地址",
            "[scenario: \(scenario)] [step: verify-inspector-callout-twin-a] Expected Twin A blocker '确认测试环境回调地址' | Actual: '\(readableText(inspectorCalloutDetail))' | Reproduce: \(reproduce)"
        )

        // Untouched sessions retain exact original reminders & read-state!
        XCTAssertTrue(
            card0.label.contains("等待回复"),
            "[scenario: \(scenario)] [step: verify-row0-reminder-intact] Expected Row 0 to retain '等待回复' | Actual: '\(card0.label)' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            cardTwinB.label.contains("等待回复"),
            "[scenario: \(scenario)] [step: verify-twin-b-reminder-intact] Expected Twin B to retain '等待回复' | Actual: '\(cardTwinB.label)' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            cardUntouchedPending.label.contains("待验收"),
            "[scenario: \(scenario)] [step: verify-untouched-pending-reminder-intact] Expected untouched pending card to retain '待验收' | Actual: '\(cardUntouchedPending.label)' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            cardUntouchedRead.label.contains("已完成") && !cardUntouchedRead.label.contains("待验收"),
            "[scenario: \(scenario)] [step: verify-untouched-read-state-intact] Expected untouched read card to retain '已完成' without '待验收' | Actual: '\(cardUntouchedRead.label)' | Reproduce: \(reproduce)"
        )
        XCTAssertTrue(
            recordedJumps(at: run.recordedRequestsURL).isEmpty,
            "[scenario: \(scenario)] [step: verify-no-unintended-host-jump-2] Switching sessions via popover -> Dashboard must not trigger host jumps | Actual: \(recordedJumps(at: run.recordedRequestsURL)) | Reproduce: \(reproduce)"
        )
        captureTestWindowScreenshot(app: app, step: "dashboard-switched-twin-a", window: mainWindow)
    }
}
