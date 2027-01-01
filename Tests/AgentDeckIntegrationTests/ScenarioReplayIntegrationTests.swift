@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
import XCTest

@MainActor
final class ScenarioReplayIntegrationTests: XCTestCase {
    func testScenario_crossTurnDelayedReceipt() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "cross-turn-delayed-receipt")
        XCTAssertEqual(report.scenarioID, "cross-turn-delayed-receipt")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertEqual(report.notificationCountTotal, 2)
        XCTAssertEqual(report.jumpCountTotal, 2)
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_coreLifecycleTransitions() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "core-lifecycle-transitions")
        XCTAssertEqual(report.scenarioID, "core-lifecycle-transitions")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_crossTurnDelayedReceipt_isDeterministicAcrossRepeatedRuns() async throws {
        let first = try await ScenarioReplayEngine.replay(scenarioID: "cross-turn-delayed-receipt")
        let second = try await ScenarioReplayEngine.replay(scenarioID: "cross-turn-delayed-receipt")
        XCTAssertEqual(first.failures, [])
        XCTAssertEqual(second.failures, [])
        XCTAssertEqual(first.stepTraces, second.stepTraces)
        XCTAssertEqual(first.notificationCountTotal, second.notificationCountTotal)
        XCTAssertEqual(first.jumpCountTotal, second.jumpCountTotal)
    }

    func testScenario_failureDiagnosticsPinpointStepTurnAndCheckLocation() async throws {
        var scenario = try ScenarioReplayEngine.loadScenario(scenarioID: "cross-turn-delayed-receipt")
        guard let idx = scenario.steps.firstIndex(where: { $0.stepId == "turn-1-delayed-receipt-arrives" }) else {
            return XCTFail("Expected step turn-1-delayed-receipt-arrives")
        }
        scenario.steps[idx].expect?.store?.hasUnseenFinished = false

        let report = try await ScenarioReplayEngine.replay(scenario: scenario)
        XCTAssertFalse(report.failures.isEmpty)
        let failure = try XCTUnwrap(report.failures.first)
        XCTAssertEqual(failure.scenarioID, "cross-turn-delayed-receipt")
        XCTAssertEqual(failure.stepID, "turn-1-delayed-receipt-arrives")
        XCTAssertEqual(failure.turnID, "turn-1")
        XCTAssertEqual(failure.checkLocation, "host_action")
        XCTAssertTrue(failure.formattedMessage.contains("[scenario: cross-turn-delayed-receipt]"))
        XCTAssertTrue(failure.formattedMessage.contains("[step: turn-1-delayed-receipt-arrives]"))
        XCTAssertTrue(failure.formattedMessage.contains("[turn: turn-1]"))
        XCTAssertTrue(failure.formattedMessage.contains("[checkLocation: host_action]"))
    }
}
