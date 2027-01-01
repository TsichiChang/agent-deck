@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
import XCTest

@MainActor
final class ClaudeCodeReplayIntegrationTests: XCTestCase {
    func testScenario_claudeCodeHookNative() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "claude-code-hook-native")
        XCTAssertEqual(report.scenarioID, "claude-code-hook-native")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertEqual(report.notificationCountTotal, 3)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_claudeCodeScanNative() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "claude-code-scan-native")
        XCTAssertEqual(report.scenarioID, "claude-code-scan-native")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertEqual(report.notificationCountTotal, 1)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))
    }

    func testScenario_claudeCodeCombinedApprovals() async throws {
        let report = try await ScenarioReplayEngine.replay(scenarioID: "claude-code-combined-approvals")
        XCTAssertEqual(report.scenarioID, "claude-code-combined-approvals")
        XCTAssertEqual(report.failures, [], report.failureSummary)
        XCTAssertEqual(report.notificationCountTotal, 2)
        XCTAssertTrue(report.verifiedCheckLocations.contains("adapter_translation"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(report.verifiedCheckLocations.contains("host_action"))

        let dualTrace = try XCTUnwrap(report.stepTraces.first { $0.stepID == "combined-two-approvals-pending" })
        XCTAssertEqual(dualTrace.attentionQueueIDs, ["claude:cc-combined-1"])
        XCTAssertEqual(dualTrace.pendingCount, 1)

        let partialTrace = try XCTUnwrap(report.stepTraces.first { $0.stepID == "combined-resolve-first-approval-leaves-second" })
        XCTAssertEqual(partialTrace.attentionQueueIDs, ["claude:cc-combined-1"])
        XCTAssertEqual(partialTrace.pendingCount, 1)

        let clearedTrace = try XCTUnwrap(report.stepTraces.first { $0.stepID == "combined-resolve-last-approval-clears-waiting" })
        XCTAssertEqual(clearedTrace.attentionQueueIDs, [])
        XCTAssertEqual(clearedTrace.pendingCount, 0)
        XCTAssertEqual(clearedTrace.runningCount, 1)
    }

    func testScenario_claudeCodeCombinedApprovals_disablingHookInputFailsEvenWhenScanDiscoversSession() async throws {
        let scenario = try ScenarioReplayEngine.loadScenario(scenarioID: "claude-code-combined-approvals")
        let url = ScenarioReplayEngine.scenarioURL(for: "claude-code-combined-approvals")
        do {
            _ = try await ScenarioReplayEngine.replay(
                scenario: scenario,
                scenarioFileURL: url,
                extraEmitterArguments: ["--disable-hook-input"]
            )
            XCTFail("Disabling Hook input must fail Hook verification even when independent_scan discovers the session")
        } catch let ScenarioReplayError.monitorReplayFailed(_, stderr) {
            XCTAssertTrue(stderr.contains("[entry: hook]"), "Expected [entry: hook] in stderr: \(stderr)")
            XCTAssertTrue(stderr.contains("[scenario: claude-code-combined-approvals]"), "Expected scenario ID in stderr: \(stderr)")
            XCTAssertTrue(stderr.contains("[step: combined-hook-starts-turn-1]"), "Expected step ID in stderr: \(stderr)")
        }
    }

    func testScenario_claudeCodeFailureDiagnosticsPinpointEntryScenarioAndStep() async throws {
        var hookScenario = try ScenarioReplayEngine.loadScenario(scenarioID: "claude-code-hook-native")
        let hookIdx = try XCTUnwrap(hookScenario.steps.firstIndex { $0.stepId == "hook-turn-1-finished" })
        hookScenario.steps[hookIdx].expect?.store?.hasUnseenFinished = false

        let hookReport = try await ScenarioReplayEngine.replay(scenario: hookScenario)
        let hookFailure = try XCTUnwrap(hookReport.failures.first)
        XCTAssertEqual(hookFailure.entry, "hook")
        XCTAssertEqual(hookFailure.scenarioID, "claude-code-hook-native")
        XCTAssertEqual(hookFailure.stepID, "hook-turn-1-finished")
        XCTAssertTrue(hookFailure.formattedMessage.contains("[entry: hook]"))
        XCTAssertTrue(hookFailure.formattedMessage.contains("[scenario: claude-code-hook-native]"))
        XCTAssertTrue(hookFailure.formattedMessage.contains("[step: hook-turn-1-finished]"))

        var scanScenario = try ScenarioReplayEngine.loadScenario(scenarioID: "claude-code-scan-native")
        let scanIdx = try XCTUnwrap(scanScenario.steps.firstIndex { $0.stepId == "scan-session-waiting-unknown-no-guess" })
        scanScenario.steps[scanIdx].expect?.store?.displayState = "idle"

        let scanReport = try await ScenarioReplayEngine.replay(scenario: scanScenario)
        let scanFailure = try XCTUnwrap(scanReport.failures.first)
        XCTAssertEqual(scanFailure.entry, "independent_scan")
        XCTAssertEqual(scanFailure.scenarioID, "claude-code-scan-native")
        XCTAssertEqual(scanFailure.stepID, "scan-session-waiting-unknown-no-guess")
        XCTAssertTrue(scanFailure.formattedMessage.contains("[entry: independent_scan]"))
        XCTAssertTrue(scanFailure.formattedMessage.contains("[scenario: claude-code-scan-native]"))
        XCTAssertTrue(scanFailure.formattedMessage.contains("[step: scan-session-waiting-unknown-no-guess]"))
    }
}
