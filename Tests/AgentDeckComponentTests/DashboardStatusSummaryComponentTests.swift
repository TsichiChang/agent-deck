@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import SwiftUI
import XCTest

@MainActor
final class DashboardStatusSummaryComponentTests: XCTestCase {
    private let scenario = DashboardStatusSummaryScenario.default

    func testTopBarStatusButtonsNavigateToMatchingSessionsAndPreviewErrorWithoutClearingUnreadCount() throws {
        let (store, router) = scenario.makeIngestedStore()
        store.selectSession(scenario.errorCanonicalSessionID, acknowledge: false)

        let ui = DeckViewState()
        let host = OffscreenViewHost(
            rootView: DeckView(
                store: store,
                ui: ui,
                visibility: DeckWindowVisibility(isVisible: true),
                permissions: DeckPermissionsMonitor(
                    initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                    signingStatus: .adHoc
                )
            ),
            size: NSSize(width: 1040, height: 740),
            appearance: .aqua
        )
        defer { host.teardown() }

        // Offscreen host never activates foreground windows or switches app into regular activation policy.
        XCTAssertNotEqual(NSApplication.shared.activationPolicy(), .regular)
        XCTAssertLessThan(host.window.frame.origin.x, -10_000)

        let errorPillBtn = try XCTUnwrap(host.findControl(exactLabel: "1 个未查看的异常会话（点击定位）", role: .button))
        let waitingPillBtn = try XCTUnwrap(host.findControl(exactLabel: "1 个等待回复会话（点击定位）", role: .button))
        let workingPillBtn = try XCTUnwrap(host.findControl(exactLabel: "1 个工作中会话（点击定位）", role: .button))
        XCTAssertTrue(host.findControls(role: .button, labelContains: "失败").isEmpty)
        XCTAssertTrue(host.findControls(role: .button, labelContains: "等待输入会话").isEmpty)

        // Click waiting_input -> working -> error in sequence and verify selection & unread error retention.
        XCTAssertTrue(waitingPillBtn.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.selectedID, scenario.waitingSessionID)

        XCTAssertTrue(workingPillBtn.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.selectedID, scenario.workingSessionID)

        XCTAssertTrue(errorPillBtn.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(store.selectedID, scenario.errorCanonicalSessionID)
        XCTAssertEqual(store.errorCount, 1, "Top-bar error locator previews without clearing unread error")

        // Previewing via top-bar locator buttons never triggers real or mock host jumps.
        XCTAssertTrue(router.jumpedSessionIDs.isEmpty)
    }
}
