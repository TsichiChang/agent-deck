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
final class MenuBarPopoverToDashboardSeamTests: XCTestCase {
    private let defaultTopID = "claude:default-top"
    private let sameTitleAID = "claude:same-title-a"
    private let sameTitleBID = "claude:same-title-b"
    private let untouchedPendingID = "codex:untouched-pending"
    private let untouchedReadID = "codex:untouched-read"

    private let defaultTopWorkspace = "/tmp/agent-deck-popover-seam/release-check"
    private let twinAWorkspace = "/tmp/agent-deck-popover-seam/twin-a/payments-service"
    private let twinBWorkspace = "/tmp/agent-deck-popover-seam/twin-b/payments-service"
    private let untouchedPendingWorkspace = "/tmp/agent-deck-popover-seam/cache-worker"
    private let untouchedReadWorkspace = "/tmp/agent-deck-popover-seam/log-archiver"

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

    private func makeDefaultHosts() -> [String: DeckHost] {
        [
            defaultTopID: .cursor(workspacePath: defaultTopWorkspace),
            sameTitleAID: .cursor(workspacePath: twinAWorkspace),
            sameTitleBID: .codexDesktop(
                nativeSessionId: "same-title-b",
                workspacePath: twinBWorkspace
            ),
            untouchedPendingID: .cursor(workspacePath: untouchedPendingWorkspace),
            untouchedReadID: .vscode(workspacePath: untouchedReadWorkspace)
        ]
    }

    private func makeConfusingSessionsSnapshot() -> MonitorSnapshot {
        let claude = DeckHarness(rawValue: "claude")!
        let codex = DeckHarness(rawValue: "codex")!
        return MonitorSnapshot(
            schemaVersion: "1.0",
            capturedAt: "2026-12-21T07:05:00.000Z",
            sessions: [
                MonitorSessionAggregate(
                    sessionId: defaultTopID,
                    harness: claude,
                    rootInstanceId: defaultTopID,
                    aggregatedState: .waitingInput,
                    rootState: .waitingInput,
                    rootReason: "waiting_for_user_input",
                    countsByState: MonitorStateCounts(waitingInput: 1),
                    attentionInstances: [defaultTopID],
                    updatedAt: "2026-12-21T07:05:00.000Z",
                    instances: [
                        MonitorInstanceState(
                            instanceId: defaultTopID,
                            sessionId: defaultTopID,
                            harness: claude,
                            primaryState: .waitingInput,
                            reason: "waiting_for_user_input",
                            lifecycle: .alive,
                            stateSince: "2026-12-21T07:05:00.000Z",
                            lastSeenAt: "2026-12-21T07:05:00.000Z",
                            turnGeneration: 1,
                            pendingBlockers: [
                                MonitorPendingBlocker(
                                    blockerId: "blk-default-top",
                                    kind: "user_question",
                                    summary: "确认本次发布版本号"
                                )
                            ],
                            metadata: MonitorInstanceMetadata(
                                cwd: defaultTopWorkspace,
                                workspaceRoot: defaultTopWorkspace,
                                title: "发布前检查",
                                model: "claude-opus-4"
                            )
                        )
                    ]
                ),
                MonitorSessionAggregate(
                    sessionId: sameTitleAID,
                    harness: claude,
                    rootInstanceId: sameTitleAID,
                    aggregatedState: .waitingInput,
                    rootState: .waitingInput,
                    rootReason: "waiting_for_user_input",
                    countsByState: MonitorStateCounts(waitingInput: 1),
                    attentionInstances: [sameTitleAID],
                    updatedAt: "2026-12-21T07:04:00.000Z",
                    instances: [
                        MonitorInstanceState(
                            instanceId: sameTitleAID,
                            sessionId: sameTitleAID,
                            harness: claude,
                            primaryState: .waitingInput,
                            reason: "waiting_for_user_input",
                            lifecycle: .alive,
                            stateSince: "2026-12-21T07:04:00.000Z",
                            lastSeenAt: "2026-12-21T07:04:00.000Z",
                            turnGeneration: 2,
                            pendingBlockers: [
                                MonitorPendingBlocker(
                                    blockerId: "blk-twin-a",
                                    kind: "user_question",
                                    summary: "确认测试环境回调地址"
                                )
                            ],
                            metadata: MonitorInstanceMetadata(
                                cwd: twinAWorkspace,
                                workspaceRoot: twinAWorkspace,
                                title: "API 鉴权重构",
                                model: "claude-sonnet-4-twin-a"
                            )
                        )
                    ]
                ),
                MonitorSessionAggregate(
                    sessionId: sameTitleBID,
                    harness: claude,
                    rootInstanceId: sameTitleBID,
                    aggregatedState: .waitingInput,
                    rootState: .waitingInput,
                    rootReason: "waiting_for_user_input",
                    countsByState: MonitorStateCounts(waitingInput: 1),
                    attentionInstances: [sameTitleBID],
                    updatedAt: "2026-12-21T07:03:00.000Z",
                    instances: [
                        MonitorInstanceState(
                            instanceId: sameTitleBID,
                            sessionId: sameTitleBID,
                            harness: claude,
                            primaryState: .waitingInput,
                            reason: "waiting_for_user_input",
                            lifecycle: .alive,
                            stateSince: "2026-12-21T07:03:00.000Z",
                            lastSeenAt: "2026-12-21T07:03:00.000Z",
                            turnGeneration: 3,
                            pendingBlockers: [
                                MonitorPendingBlocker(
                                    blockerId: "blk-twin-b",
                                    kind: "permission_approval",
                                    summary: "批准生产密钥轮换"
                                )
                            ],
                            metadata: MonitorInstanceMetadata(
                                cwd: twinBWorkspace,
                                workspaceRoot: twinBWorkspace,
                                title: "API 鉴权重构",
                                model: "claude-sonnet-4-twin-b"
                            )
                        )
                    ]
                ),
                MonitorSessionAggregate(
                    sessionId: untouchedPendingID,
                    harness: codex,
                    rootInstanceId: untouchedPendingID,
                    aggregatedState: .finished,
                    rootState: .finished,
                    rootReason: "turn_completed",
                    countsByState: MonitorStateCounts(finished: 1),
                    attentionInstances: [untouchedPendingID],
                    updatedAt: "2026-12-21T07:02:00.000Z",
                    instances: [
                        MonitorInstanceState(
                            instanceId: untouchedPendingID,
                            sessionId: untouchedPendingID,
                            harness: codex,
                            primaryState: .finished,
                            reason: "turn_completed",
                            lifecycle: .alive,
                            stateSince: "2026-12-21T07:02:00.000Z",
                            lastSeenAt: "2026-12-21T07:02:00.000Z",
                            turnGeneration: 1,
                            metadata: MonitorInstanceMetadata(
                                cwd: untouchedPendingWorkspace,
                                workspaceRoot: untouchedPendingWorkspace,
                                title: "缓存预热脚本",
                                model: "gpt-5-codex"
                            )
                        )
                    ]
                ),
                MonitorSessionAggregate(
                    sessionId: untouchedReadID,
                    harness: codex,
                    rootInstanceId: untouchedReadID,
                    aggregatedState: .finished,
                    rootState: .finished,
                    rootReason: "turn_completed",
                    countsByState: MonitorStateCounts(finished: 1),
                    attentionInstances: [],
                    updatedAt: "2026-12-21T07:01:00.000Z",
                    instances: [
                        MonitorInstanceState(
                            instanceId: untouchedReadID,
                            sessionId: untouchedReadID,
                            harness: codex,
                            primaryState: .finished,
                            reason: "turn_completed",
                            lifecycle: .alive,
                            stateSince: "2026-12-21T07:01:00.000Z",
                            lastSeenAt: "2026-12-21T07:01:00.000Z",
                            turnGeneration: 1,
                            metadata: MonitorInstanceMetadata(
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

    private func makeStore() -> DeckStore {
        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: StaticHostResolver(hosts: makeDefaultHosts()),
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        store.ingestSnapshot(makeConfusingSessionsSnapshot())
        return store
    }

    // MARK: - Slice 1: Accessibility IDs & Selection Feedback on Popover and Dashboard Inspector

    func testPopoverAndDashboardExposeCanonicalLeafAccessibilityIDsAndSelectionFeedback() throws {
        XCTAssertEqual(DeckAccessibilityID.menuBarStatusItem, "menuBar.statusItem")
        XCTAssertEqual(DeckAccessibilityID.menuBarPopoverPanel, "menuBar.popover.panel")
        XCTAssertEqual(DeckAccessibilityID.popoverSessionRow(sameTitleBID), "menuBar.popover.row.claude:same-title-b")
        XCTAssertEqual(DeckAccessibilityID.popoverOpenDashboardButton, "menuBar.popover.openDashboardButton")
        XCTAssertEqual(DeckAccessibilityID.popoverFocusHint, "menuBar.popover.focusHint")
        XCTAssertEqual(DeckAccessibilityID.dashboardSessionCard(sameTitleBID), "session-deck-card-claude:same-title-b")
        XCTAssertEqual(DeckAccessibilityID.dashboardInspectorTitle, "dashboard.inspector.title")
        XCTAssertEqual(DeckAccessibilityID.dashboardInspectorStatus, "dashboard.inspector.status")
        XCTAssertEqual(DeckAccessibilityID.dashboardInspectorWorkspace, "dashboard.inspector.workspace")
        XCTAssertEqual(DeckAccessibilityID.dashboardInspectorHost, "dashboard.inspector.host")
        XCTAssertEqual(DeckAccessibilityID.dashboardInspectorMetadata, "dashboard.inspector.metadata")
        XCTAssertEqual(DeckAccessibilityID.dashboardInspectorWorkspacePath, "dashboard.inspector.workspacePath")
        XCTAssertEqual(DeckAccessibilityID.dashboardInspectorCalloutDetail, "dashboard.inspector.calloutDetail")

        let store = makeStore()
        let interaction = PopoverInteractionModel()
        store.registerSurface(interaction)
        interaction.render(snapshot: store.surfaceSnapshot)

        // Focus non-default same-title session Twin B (row 2, NOT row 0 and NOT Twin A).
        interaction.focusedSessionID = sameTitleBID

        let popoverHost = makeDashboardPopoverHost(store: store, interaction: interaction, height: 560)
        defer { popoverHost.teardown() }

        let row0 = try XCTUnwrap(
            popoverHost.findAccessibilityElement(identifier: DeckAccessibilityID.popoverSessionRow(defaultTopID), role: .button)
        )
        let twinARow = try XCTUnwrap(
            popoverHost.findAccessibilityElement(identifier: DeckAccessibilityID.popoverSessionRow(sameTitleAID), role: .button)
        )
        let twinBRow = try XCTUnwrap(
            popoverHost.findAccessibilityElement(identifier: DeckAccessibilityID.popoverSessionRow(sameTitleBID), role: .button)
        )

        XCTAssertEqual(row0.accessibilityValue() as? String, "未选中")
        XCTAssertEqual(twinARow.accessibilityValue() as? String, "未选中")
        XCTAssertEqual(twinBRow.accessibilityValue() as? String, "已选中")
        XCTAssertTrue(try XCTUnwrap(twinBRow.accessibilityLabel()).contains("API 鉴权重构"))
        XCTAssertTrue(try XCTUnwrap(twinBRow.accessibilityLabel()).contains("批准生产密钥轮换"))
        XCTAssertTrue(try XCTUnwrap(twinARow.accessibilityLabel()).contains("确认测试环境回调地址"))

        let openDashboardButton = try XCTUnwrap(
            popoverHost.findAccessibilityElement(identifier: DeckAccessibilityID.popoverOpenDashboardButton, role: .button)
        )
        XCTAssertEqual(openDashboardButton.accessibilityLabel(), "控制台")

        let focusHint = try XCTUnwrap(
            popoverHost.findAccessibilityElement(identifier: DeckAccessibilityID.popoverFocusHint, role: .staticText)
        )
        XCTAssertTrue(try XCTUnwrap(focusHint.accessibilityLabel()).contains("打开会话"))

        // Dashboard card & inspector leaf IDs reflect exact canonical selection (Twin B).
        store.selectSession(sameTitleBID, acknowledge: false)
        let ui = DeckViewState()
        let dashboardHost = OffscreenViewHost(
            rootView: DashboardView(store: store, ui: ui, editCommands: {}),
            size: DeckWindowLayout.defaultContentSize
        )
        defer { dashboardHost.teardown() }

        let card0 = try XCTUnwrap(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(defaultTopID), role: .button)
        )
        let cardTwinA = try XCTUnwrap(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(sameTitleAID), role: .button)
        )
        let cardTwinB = try XCTUnwrap(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(sameTitleBID), role: .button)
        )
        XCTAssertEqual(card0.accessibilityValue() as? String, "未选中")
        XCTAssertEqual(cardTwinA.accessibilityValue() as? String, "未选中")
        XCTAssertEqual(cardTwinB.accessibilityValue() as? String, "已选中")

        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardInspectorTitle)?.accessibilityLabel(),
            "API 鉴权重构"
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardInspectorWorkspacePath)?.accessibilityLabel(),
            twinBWorkspace
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardInspectorHost)?.accessibilityLabel(),
            "来源宿主：Codex Desktop"
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardInspectorWorkspace)?.accessibilityLabel(),
            "工作区：payments-service"
        )
        let metadataLabel = try XCTUnwrap(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardInspectorMetadata)?.accessibilityLabel()
        )
        XCTAssertTrue(metadataLabel.contains("claude-sonnet-4-twin-b"), metadataLabel)
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardInspectorCalloutDetail)?.accessibilityLabel(),
            "批准生产密钥轮换"
        )
    }

    // MARK: - Slice 2: Popover Focus -> Dashboard Canonical Disambiguation, Switching & Untouched State Preservation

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
        func sendKeyDown(
            keyCode: UInt16,
            characters: String = "",
            modifierFlags: NSEvent.ModifierFlags = [],
            windowNumber: Int
        ) -> NSEvent? {
            guard let handler = localHandler,
                  let event = NSEvent.keyEvent(
                      with: .keyDown,
                      location: .zero,
                      modifierFlags: modifierFlags,
                      timestamp: ProcessInfo.processInfo.systemUptime,
                      windowNumber: windowNumber,
                      context: nil,
                      characters: characters,
                      charactersIgnoringModifiers: characters,
                      isARepeat: false,
                      keyCode: keyCode
                  ) else {
                return nil
            }
            return handler(event)
        }
    }

    private func makePermissionsMonitor() -> DeckPermissionsMonitor {
        DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .unavailable),
            probes: DeckPermissionProbes(
                checkAccessibility: { true },
                hasBundleIdentifier: { false },
                checkNotifications: { $0(.unavailable) }
            ),
            allowTCCReset: false
        )
    }

    private func findElement(
        in root: NSView,
        identifier: String,
        role: NSAccessibility.Role? = nil
    ) -> OffscreenAccessibilityElement? {
        var visited = Set<ObjectIdentifier>()
        var queue: [AnyObject] = [root]
        while !queue.isEmpty {
            let object = queue.removeFirst()
            guard visited.insert(ObjectIdentifier(object)).inserted else { continue }
            let wrapped = OffscreenAccessibilityElement(object: object)
            if wrapped.accessibilityIdentifier() == identifier,
               role == nil || wrapped.accessibilityRole() == role {
                return wrapped
            }
            for child in wrapped.accessibilityChildren() {
                queue.append(child)
            }
            if let view = object as? NSView {
                queue.append(contentsOf: view.subviews)
            }
        }
        return nil
    }

    func testPopoverSelectNonDefaultSameTitleSessionOpensDashboardWithExactIdentityThenSwitchesCleanly() throws {
        ensureHeadlessTestAppPolicy()
        let suiteName = "com.agentdeck.tests.popover-dashboard-seam.\(UUID().uuidString.lowercased())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let store = makeStore()
        // Initial board selection defaults to Row 0 (claude:default-top).
        XCTAssertEqual(store.selectedID, defaultTopID)
        XCTAssertEqual(store.attentionQueue.map(\.id), [defaultTopID, sameTitleAID, sameTitleBID, untouchedPendingID])
        XCTAssertTrue(try XCTUnwrap(store.sessions.first(where: { $0.id == untouchedPendingID })).hasUnseenFinished)
        XCTAssertFalse(try XCTUnwrap(store.sessions.first(where: { $0.id == untouchedReadID })).hasUnseenFinished)

        let ui = DeckViewState()
        ui.newMode = true
        var plainOpenDashboardCount = 0
        var inspectedSessionIDs: [String] = []

        let backend = MockDismissMonitorBackend()
        let menuBar = MenuBarController(
            store: store,
            permissions: makePermissionsMonitor(),
            updater: AppUpdater.disabled(defaults: defaults),
            actions: .init(
                openDashboard: {
                    plainOpenDashboardCount += 1
                },
                openQuickSwitcher: {},
                inspectSession: { target in
                    inspectedSessionIDs.append(target.id)
                    store.selectSession(target.id, acknowledge: false)
                    ui.newMode = false
                },
                prepareCommand: { _, _ in },
                openSettings: { _, _ in },
                openUpdates: { _ in },
                quit: {}
            ),
            userDefaults: defaults,
            monitorBackend: backend
        )
        defer { menuBar.shutdown() }

        // 1. Open popover -> navigate via Down Arrow 3 times to Row 2 (same-title Twin B, NOT Row 0 and NOT Twin A).
        menuBar.openPanel()
        XCTAssertTrue(menuBar.isPanelVisible)
        let panel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? NonActivatingFloatingPanel }
                .first { $0.accessibilityIdentifier() == DeckAccessibilityID.menuBarPopoverPanel && $0.isVisible },
            "MenuBarController must expose DeckAccessibilityID.menuBarPopoverPanel on its popover panel"
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        XCTAssertNil(backend.sendKeyDown(keyCode: UInt16(kVK_DownArrow), windowNumber: panel.windowNumber)) // Row 0
        XCTAssertNil(backend.sendKeyDown(keyCode: UInt16(kVK_DownArrow), windowNumber: panel.windowNumber)) // Row 1 (Twin A)
        XCTAssertNil(backend.sendKeyDown(keyCode: UInt16(kVK_DownArrow), windowNumber: panel.windowNumber)) // Row 2 (Twin B)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        // Trigger "控制台" (Cmd+O) while Twin B is focused -> must inspect Twin B by canonical ID, NOT Row 0 / Twin A!
        XCTAssertNil(
            backend.sendKeyDown(
                keyCode: UInt16(kVK_ANSI_O),
                characters: "o",
                modifierFlags: .command,
                windowNumber: panel.windowNumber
            )
        )
        XCTAssertFalse(menuBar.isPanelVisible, "Opening Dashboard from popover must close the popover")
        XCTAssertEqual(inspectedSessionIDs, [sameTitleBID], "Popover -> Dashboard must route exact canonical Twin B ID")
        XCTAssertEqual(plainOpenDashboardCount, 0)
        XCTAssertEqual(store.selectedID, sameTitleBID)
        XCTAssertFalse(ui.newMode)

        // Render Dashboard offscreen and verify Twin B card + Inspector details.
        let dashboardHost = OffscreenViewHost(
            rootView: DashboardView(store: store, ui: ui, editCommands: {}),
            size: DeckWindowLayout.defaultContentSize
        )
        defer { dashboardHost.teardown() }

        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(sameTitleBID), role: .button)?.accessibilityValue() as? String,
            "已选中"
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(defaultTopID), role: .button)?.accessibilityValue() as? String,
            "未选中"
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(sameTitleAID), role: .button)?.accessibilityValue() as? String,
            "未选中"
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardInspectorWorkspacePath)?.accessibilityLabel(),
            twinBWorkspace
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardInspectorCalloutDetail)?.accessibilityLabel(),
            "批准生产密钥轮换"
        )

        // 2. Reopen popover -> select ANOTHER session (same-title Twin A, Row 1) -> click footer "控制台" button -> Dashboard switches cleanly!
        menuBar.openPanel()
        XCTAssertTrue(menuBar.isPanelVisible)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        XCTAssertNil(backend.sendKeyDown(keyCode: UInt16(kVK_DownArrow), windowNumber: panel.windowNumber)) // Row 0
        XCTAssertNil(backend.sendKeyDown(keyCode: UInt16(kVK_DownArrow), windowNumber: panel.windowNumber)) // Row 1 (Twin A)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        let contentView = try XCTUnwrap(panel.contentView)
        let openDashboardButton = try XCTUnwrap(
            findElement(in: contentView, identifier: DeckAccessibilityID.popoverOpenDashboardButton),
            "Popover panel must expose DeckAccessibilityID.popoverOpenDashboardButton"
        )
        XCTAssertTrue(openDashboardButton.accessibilityPerformPress())
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(menuBar.isPanelVisible)
        XCTAssertEqual(inspectedSessionIDs, [sameTitleBID, sameTitleAID])
        XCTAssertEqual(store.selectedID, sameTitleAID)

        dashboardHost.pumpLayout()
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(sameTitleAID), role: .button)?.accessibilityValue() as? String,
            "已选中"
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(sameTitleBID), role: .button)?.accessibilityValue() as? String,
            "未选中"
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(defaultTopID), role: .button)?.accessibilityValue() as? String,
            "未选中"
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardInspectorWorkspacePath)?.accessibilityLabel(),
            twinAWorkspace
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardInspectorHost)?.accessibilityLabel(),
            "来源宿主：Cursor"
        )
        XCTAssertEqual(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardInspectorCalloutDetail)?.accessibilityLabel(),
            "确认测试环境回调地址"
        )

        // 3. Untouched sessions retain exact original reminders & read-state!
        XCTAssertEqual(store.attentionQueue.map(\.id), [defaultTopID, sameTitleAID, sameTitleBID, untouchedPendingID])
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.pendingCount, 3)
        XCTAssertTrue(try XCTUnwrap(store.sessions.first(where: { $0.id == untouchedPendingID })).hasUnseenFinished)
        XCTAssertFalse(try XCTUnwrap(store.sessions.first(where: { $0.id == untouchedReadID })).hasUnseenFinished)

        let untouchedPendingCard = try XCTUnwrap(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(untouchedPendingID), role: .button)
        )
        let untouchedReadCard = try XCTUnwrap(
            dashboardHost.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSessionCard(untouchedReadID), role: .button)
        )
        XCTAssertTrue(try XCTUnwrap(untouchedPendingCard.accessibilityLabel()).contains("待验收"))
        let readLabel = try XCTUnwrap(untouchedReadCard.accessibilityLabel())
        XCTAssertTrue(readLabel.contains("已完成"), readLabel)
        XCTAssertFalse(readLabel.contains("待验收"), readLabel)

        // 4. Opening Dashboard from popover with NO focused session preserves plain openDashboard() without mutating selection!
        menuBar.openPanel()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(
            backend.sendKeyDown(
                keyCode: UInt16(kVK_ANSI_O),
                characters: "o",
                modifierFlags: .command,
                windowNumber: panel.windowNumber
            )
        )
        XCTAssertEqual(plainOpenDashboardCount, 1)
        XCTAssertEqual(inspectedSessionIDs, [sameTitleBID, sameTitleAID])
        XCTAssertEqual(store.selectedID, sameTitleAID)
    }

    func testPresetConfusingSessionsWireJSONDecodesWithExactSameTitleDistinctIDsAndReadStates() throws {
        let wireJSON = """
        {
          "schema_version": "1.0",
          "captured_at": "2026-12-21T07:05:00.000Z",
          "sessions": [
            {
              "session_id": "claude:same-title-a",
              "harness": "claude",
              "root_instance_id": "claude:same-title-a",
              "aggregated_state": "waiting_input",
              "root_state": "waiting_input",
              "root_reason": "waiting_for_user_input",
              "has_degraded_nodes": false,
              "counts_by_state": { "idle": 0, "working": 0, "waiting_input": 1, "finished": 0, "error": 0, "stale": 0 },
              "attention_instances": ["claude:same-title-a"],
              "archived": false,
              "updated_at": "2026-12-21T07:04:00.000Z",
              "instances": [
                {
                  "instance_id": "claude:same-title-a",
                  "session_id": "claude:same-title-a",
                  "harness": "claude",
                  "primary_state": "waiting_input",
                  "reason": "waiting_for_user_input",
                  "lifecycle": "alive",
                  "state_since": "2026-12-21T07:04:00.000Z",
                  "last_seen_at": "2026-12-21T07:04:00.000Z",
                  "turn_generation": 2,
                  "pending_blockers": [{ "blocker_id": "blk-twin-a", "kind": "user_question", "summary": "确认测试环境回调地址" }],
                  "background_task_count": 0,
                  "background_tasks": [],
                  "confidence": "authoritative",
                  "blind_spots": [],
                  "participation": "participant",
                  "parent_lost": false,
                  "metadata": {
                    "cwd": "/tmp/agent-deck-l4-popover/twin-a/payments-service",
                    "workspace_root": "/tmp/agent-deck-l4-popover/twin-a/payments-service",
                    "title": "API 鉴权重构",
                    "model": "claude-sonnet-4-twin-a"
                  }
                }
              ]
            },
            {
              "session_id": "claude:same-title-b",
              "harness": "claude",
              "root_instance_id": "claude:same-title-b",
              "aggregated_state": "waiting_input",
              "root_state": "waiting_input",
              "root_reason": "waiting_for_user_input",
              "has_degraded_nodes": false,
              "counts_by_state": { "idle": 0, "working": 0, "waiting_input": 1, "finished": 0, "error": 0, "stale": 0 },
              "attention_instances": ["claude:same-title-b"],
              "archived": false,
              "updated_at": "2026-12-21T07:03:00.000Z",
              "instances": [
                {
                  "instance_id": "claude:same-title-b",
                  "session_id": "claude:same-title-b",
                  "harness": "claude",
                  "primary_state": "waiting_input",
                  "reason": "waiting_for_user_input",
                  "lifecycle": "alive",
                  "state_since": "2026-12-21T07:03:00.000Z",
                  "last_seen_at": "2026-12-21T07:03:00.000Z",
                  "turn_generation": 3,
                  "pending_blockers": [{ "blocker_id": "blk-twin-b", "kind": "permission_approval", "summary": "批准生产密钥轮换" }],
                  "background_task_count": 0,
                  "background_tasks": [],
                  "confidence": "authoritative",
                  "blind_spots": [],
                  "participation": "participant",
                  "parent_lost": false,
                  "metadata": {
                    "cwd": "/tmp/agent-deck-l4-popover/twin-b/payments-service",
                    "workspace_root": "/tmp/agent-deck-l4-popover/twin-b/payments-service",
                    "title": "API 鉴权重构",
                    "model": "claude-sonnet-4-twin-b"
                  }
                }
              ]
            },
            {
              "session_id": "codex:untouched-read",
              "harness": "codex",
              "root_instance_id": "codex:untouched-read",
              "aggregated_state": "finished",
              "root_state": "finished",
              "root_reason": "turn_completed",
              "has_degraded_nodes": false,
              "counts_by_state": { "idle": 0, "working": 0, "waiting_input": 0, "finished": 1, "error": 0, "stale": 0 },
              "attention_instances": [],
              "archived": false,
              "updated_at": "2026-12-21T07:01:00.000Z",
              "instances": [
                {
                  "instance_id": "codex:untouched-read",
                  "session_id": "codex:untouched-read",
                  "harness": "codex",
                  "primary_state": "finished",
                  "reason": "turn_completed",
                  "lifecycle": "alive",
                  "state_since": "2026-12-21T07:01:00.000Z",
                  "last_seen_at": "2026-12-21T07:01:00.000Z",
                  "turn_generation": 1,
                  "pending_blockers": [],
                  "background_task_count": 0,
                  "background_tasks": [],
                  "confidence": "authoritative",
                  "blind_spots": [],
                  "participation": "participant",
                  "parent_lost": false,
                  "metadata": {
                    "completion_read": true,
                    "cwd": "/tmp/agent-deck-l4-popover/log-archiver",
                    "workspace_root": "/tmp/agent-deck-l4-popover/log-archiver",
                    "title": "日志归档检查",
                    "model": "gpt-5-mini"
                  }
                }
              ]
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(MonitorSnapshot.self, from: Data(wireJSON.utf8))
        XCTAssertEqual(decoded.sessions.map(\.sessionId), [sameTitleAID, sameTitleBID, untouchedReadID])
        XCTAssertEqual(decoded.sessions[0].instances.first?.metadata.title, "API 鉴权重构")
        XCTAssertEqual(decoded.sessions[1].instances.first?.metadata.title, "API 鉴权重构")
        XCTAssertEqual(decoded.sessions[2].instances.first?.metadata.completionRead, true)
    }
}
