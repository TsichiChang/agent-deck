@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
import XCTest

@MainActor
final class HermesReplayIntegrationTests: XCTestCase {
    func testScenario_hermesTerminalPluginNative() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "hermes-terminal-plugin-native")
        XCTAssertEqual(report.scenarioID, "hermes-terminal-plugin-native")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertEqual(report.notificationCountTotal, 3)
        XCTAssertEqual(report.jumpCountTotal, 1)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_hermesClarifySubagentNonInteractive() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "hermes-clarify-subagent-non-interactive")
        XCTAssertEqual(report.scenarioID, "hermes-clarify-subagent-non-interactive")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertEqual(report.notificationCountTotal, 3)
        XCTAssertEqual(report.jumpCountTotal, 2)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_hermesNativeReplay_isDeterministicAcrossRepeatedRuns() async throws {
        for scenarioID in [
            "hermes-terminal-plugin-native",
            "hermes-clarify-subagent-non-interactive",
        ] {
            let first = try await ScenarioReplayEngine.replay(scenarioID: scenarioID)
            let second = try await ScenarioReplayEngine.replay(scenarioID: scenarioID)
            XCTAssertEqual(first.failures, [], first.failureSummary)
            XCTAssertEqual(second.failures, [], second.failureSummary)
            XCTAssertEqual(first.stepTraces, second.stepTraces)
            XCTAssertEqual(first.notificationCountTotal, second.notificationCountTotal)
            XCTAssertEqual(first.jumpCountTotal, second.jumpCountTotal)
        }
    }

    func testScenario_hermesFailureDiagnosticsPinpointEntryPointScenarioAndStep() async throws {
        var scenario = try ScenarioReplayEngine.loadScenario(scenarioID: "hermes-terminal-plugin-native")
        guard let idx = scenario.steps.firstIndex(where: { $0.stepId == "tool-long-wait-stays-working" }) else {
            return XCTFail("Expected step tool-long-wait-stays-working")
        }
        scenario.steps[idx].expect?.store?.displayState = "waiting_input"

        let report = try await ScenarioReplayEngine.replay(scenario: scenario)
        XCTAssertFalse(report.failures.isEmpty)
        let failure = try XCTUnwrap(report.failures.first)
        XCTAssertEqual(failure.entryPoint, "hermes:interactive_terminal_plugin")
        XCTAssertEqual(failure.scenarioID, "hermes-terminal-plugin-native")
        XCTAssertEqual(failure.stepID, "tool-long-wait-stays-working")
        XCTAssertEqual(failure.turnID, "hm-t1")
        XCTAssertEqual(failure.checkLocation, "adapter_translation")
        XCTAssertTrue(failure.formattedMessage.contains("[entry: hermes:interactive_terminal_plugin]"))
        XCTAssertTrue(failure.formattedMessage.contains("[scenario: hermes-terminal-plugin-native]"))
        XCTAssertTrue(failure.formattedMessage.contains("[step: tool-long-wait-stays-working]"))
        XCTAssertTrue(failure.formattedMessage.contains("[turn: hm-t1]"))
        XCTAssertTrue(failure.formattedMessage.contains("[checkLocation: adapter_translation]"))
    }
}
