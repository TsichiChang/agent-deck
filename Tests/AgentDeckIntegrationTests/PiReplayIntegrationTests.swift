@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
import XCTest

@MainActor
final class PiReplayIntegrationTests: XCTestCase {
    func testScenario_piExtensionRetrySuccess() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "pi-extension-retry-success")
        XCTAssertEqual(report.scenarioID, "pi-extension-retry-success")
        XCTAssertEqual(report.entryMethod, "extension")
        XCTAssertTrue(report.countsTowardNativeCoverage)
        XCTAssertEqual(report.failures, [], report.failureSummary)
        // 1 waiting_input prompt notification + 1 final agent_settled completion notification (zero premature/duplicate)
        XCTAssertEqual(report.notificationCountTotal, 2)
        XCTAssertEqual(report.jumpCountTotal, 1)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_piExtensionRetryFailureAndLoss() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "pi-extension-retry-failure-and-loss")
        XCTAssertEqual(report.scenarioID, "pi-extension-retry-failure-and-loss")
        XCTAssertEqual(report.entryMethod, "extension")
        XCTAssertTrue(report.countsTowardNativeCoverage)
        XCTAssertEqual(report.failures, [], report.failureSummary)
        // 1 final retry error notification (Session A) + 1 confirmed finished notification (Session B)
        XCTAssertEqual(report.notificationCountTotal, 2)
        XCTAssertEqual(report.jumpCountTotal, 0)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_piExtensionRetrySuccess_isDeterministicAcrossRepeatedRuns() async throws {
        let first = try await ScenarioReplayEngine.replay(scenarioID: "pi-extension-retry-success")
        let second = try await ScenarioReplayEngine.replay(scenarioID: "pi-extension-retry-success")
        XCTAssertEqual(first.failures, [])
        XCTAssertEqual(second.failures, [])
        XCTAssertEqual(first.stepTraces, second.stepTraces)
        XCTAssertEqual(first.notificationCountTotal, second.notificationCountTotal)
        XCTAssertEqual(first.jumpCountTotal, second.jumpCountTotal)
    }

    func testScenario_piExtensionRetryFailureAndLoss_isDeterministicAcrossRepeatedRuns() async throws {
        let first = try await ScenarioReplayEngine.replay(scenarioID: "pi-extension-retry-failure-and-loss")
        let second = try await ScenarioReplayEngine.replay(scenarioID: "pi-extension-retry-failure-and-loss")
        XCTAssertEqual(first.failures, [])
        XCTAssertEqual(second.failures, [])
        XCTAssertEqual(first.stepTraces, second.stepTraces)
        XCTAssertEqual(first.notificationCountTotal, second.notificationCountTotal)
    }

    func testScenario_piExtensionRetrySuccess_failureDiagnosticsPinpointEntryScenarioAndStep() async throws {
        var scenario = try ScenarioReplayEngine.loadScenario(scenarioID: "pi-extension-retry-success")
        guard let idx = scenario.steps.firstIndex(where: { $0.stepId == "turn-1-attempt-1-agent-end-no-premature-reminder" }) else {
            return XCTFail("Expected step turn-1-attempt-1-agent-end-no-premature-reminder")
        }
        scenario.steps[idx].expect?.store?.hasUnseenFinished = true

        let report = try await ScenarioReplayEngine.replay(scenario: scenario)
        XCTAssertFalse(report.failures.isEmpty)
        let failure = try XCTUnwrap(report.failures.first)
        XCTAssertEqual(failure.entryMethod, "extension")
        XCTAssertEqual(failure.scenarioID, "pi-extension-retry-success")
        XCTAssertEqual(failure.stepID, "turn-1-attempt-1-agent-end-no-premature-reminder")
        XCTAssertEqual(failure.turnID, "turn-1")
        XCTAssertEqual(failure.checkLocation, "adapter_translation")
        XCTAssertTrue(failure.formattedMessage.contains("[entry: extension]"))
        XCTAssertTrue(failure.formattedMessage.contains("[scenario: pi-extension-retry-success]"))
        XCTAssertTrue(failure.formattedMessage.contains("[step: turn-1-attempt-1-agent-end-no-premature-reminder]"))
        XCTAssertTrue(failure.formattedMessage.contains("[turn: turn-1]"))
        XCTAssertTrue(failure.formattedMessage.contains("[checkLocation: adapter_translation]"))
    }
}
