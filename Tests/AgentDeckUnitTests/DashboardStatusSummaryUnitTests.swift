@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import XCTest

final class DashboardStatusSummaryUnitTests: XCTestCase {
    private let scenario = DashboardStatusSummaryScenario.default

    @MainActor
    func testSingleWaitingSessionDisplaysBlockerCountAndAnomalyTerminology() throws {
        let waitingSession = scenario.makeWaitingCodexSession()
        let waitingSignal = DeckSessionSignal(session: waitingSession)
        XCTAssertEqual(waitingSignal.compactLabel, "等待回复 2")

        let errorSession = scenario.makeErrorClaudeSession()
        let errorSignal = DeckSessionSignal(session: errorSession)
        XCTAssertEqual(errorSignal.compactLabel, "异常")
        XCTAssertEqual(DeckState.error.title, "异常")

        XCTAssertEqual(PopoverFilter.attention.title, "待处理")

        XCTAssertTrue(DeckPermissionKind.notifications.scopeSummary.contains("异常"))
        XCTAssertFalse(DeckPermissionKind.notifications.scopeSummary.contains("失败"))

        let notifEntry = try XCTUnwrap(SettingsSearchIndex.all.first { $0.id == "notifications" })
        XCTAssertTrue(notifEntry.subtitle.contains("异常"))
        XCTAssertFalse(notifEntry.subtitle.contains("失败"))

        let errorCalloutTitle = SessionInspectorPanel.errorCalloutTitle
        XCTAssertEqual(errorCalloutTitle, "异常")
    }

    func testTopBarTelemetryLabelsAndTooltipsMatchEachStatus() {
        let pills = DeckTopBarTelemetryModel.pills(
            errorCount: 1,
            waitingInputCount: 1,
            workingCount: 1
        )

        XCTAssertEqual(pills.map(\.kind), [.error, .waitingInput, .working])
        XCTAssertEqual(pills.map(\.label), ["异常", "等待回复", "工作中"])
        XCTAssertEqual(pills.map(\.count), [1, 1, 1])
        XCTAssertEqual(pills.map(\.tooltip), [
            "1 个未查看的异常会话（点击定位）",
            "1 个等待回复会话（点击定位）",
            "1 个工作中会话（点击定位）"
        ])
    }
}
