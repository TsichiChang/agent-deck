import Foundation
import XCTest

/// Codable mirror of `MonitorSnapshot` using exact wire `snake_case` keys so L4 UI tests can inject
/// preset pending-acceptance scenarios into `AgentDeckTestApp` without importing app internals.
struct L4MonitorSnapshotPayload: Encodable {
    struct StateCounts: Encodable {
        var idle: Int = 0
        var working: Int = 0
        var waitingInput: Int = 0
        var finished: Int = 0
        var error: Int = 0
        var stale: Int = 0

        enum CodingKeys: String, CodingKey {
            case idle, working
            case waitingInput = "waiting_input"
            case finished, error, stale
        }
    }

    struct PendingBlocker: Encodable {
        var blockerId: String?
        var kind: String
        var summary: String?
        var toolName: String? = nil
        var requestedAt: String? = nil

        enum CodingKeys: String, CodingKey {
            case blockerId = "blocker_id"
            case kind, summary
            case toolName = "tool_name"
            case requestedAt = "requested_at"
        }
    }

    struct BackgroundTask: Encodable {
        var id: String
        var label: String? = nil
        var startedAt: String? = nil

        enum CodingKeys: String, CodingKey {
            case id, label
            case startedAt = "started_at"
        }
    }

    struct InstanceMetadata: Encodable {
        var completionRead: Bool? = nil
        var cwd: String?
        var workspaceRoot: String?
        var title: String?
        var model: String? = nil
        var harnessVersion: String? = nil

        enum CodingKeys: String, CodingKey {
            case completionRead = "completion_read"
            case cwd
            case workspaceRoot = "workspace_root"
            case title, model
            case harnessVersion = "harness_version"
        }
    }

    struct InstanceState: Encodable {
        var instanceId: String
        var sessionId: String
        var harness: String
        var primaryState: String
        var reason: String
        var lifecycle: String = "alive"
        var stateSince: String
        var lastSeenAt: String
        var turnGeneration: Int
        var pendingBlockers: [PendingBlocker] = []
        var backgroundTaskCount: Int = 0
        var backgroundTasks: [BackgroundTask] = []
        var confidence: String = "authoritative"
        var blindSpots: [String] = []
        var participation: String = "participant"
        var parentLost: Bool = false
        var metadata: InstanceMetadata

        enum CodingKeys: String, CodingKey {
            case instanceId = "instance_id"
            case sessionId = "session_id"
            case harness
            case primaryState = "primary_state"
            case reason, lifecycle
            case stateSince = "state_since"
            case lastSeenAt = "last_seen_at"
            case turnGeneration = "turn_generation"
            case pendingBlockers = "pending_blockers"
            case backgroundTaskCount = "background_task_count"
            case backgroundTasks = "background_tasks"
            case confidence
            case blindSpots = "blind_spots"
            case participation
            case parentLost = "parent_lost"
            case metadata
        }
    }

    struct SessionAggregate: Encodable {
        var sessionId: String
        var harness: String
        var rootInstanceId: String?
        var groupId: String? = nil
        var aggregatedState: String
        var rootState: String?
        var rootReason: String?
        var hasDegradedNodes: Bool = false
        var countsByState: StateCounts
        var attentionInstances: [String]
        var archived: Bool = false
        var updatedAt: String
        var instances: [InstanceState]

        enum CodingKeys: String, CodingKey {
            case sessionId = "session_id"
            case harness
            case rootInstanceId = "root_instance_id"
            case groupId = "group_id"
            case aggregatedState = "aggregated_state"
            case rootState = "root_state"
            case rootReason = "root_reason"
            case hasDegradedNodes = "has_degraded_nodes"
            case countsByState = "counts_by_state"
            case attentionInstances = "attention_instances"
            case archived
            case updatedAt = "updated_at"
            case instances
        }
    }

    var schemaVersion: String = "1.0"
    var capturedAt: String
    var sessions: [SessionAggregate]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case capturedAt = "captured_at"
        case sessions
    }
}

/// Lightweight launch config payload written by L4 UI tests and consumed by `AgentDeckTestApp`.
/// Mirrors `TestAppLaunchConfig` in `AgentDeckTestApp` so UI tests stay decoupled from app internals.
struct L4LaunchConfigPayload: Encodable {
    struct MockHostSpec: Encodable {
        var kind: String
        var workspacePath: String? = nil
        var nativeSessionId: String? = nil
        var threadId: String? = nil
        var environmentId: String? = nil
        var paneId: String? = nil
        var supportsJump: Bool? = nil
    }

    struct MockHostJumpRule: Encodable {
        var sessionID: String? = nil
        var hostKind: String? = nil
        var outcome: String
        var message: String? = nil
        var detail: String? = nil
        var emitSnapshotBeforeReturn: L4MonitorSnapshotPayload? = nil
        var delayMilliseconds: Int? = nil
    }

    var runID: String
    var profileDirectory: String
    var recordedRequestsPath: String
    var defaultProjectPath: String?
    var presetSnapshot: L4MonitorSnapshotPayload? = nil
    var presetHosts: [String: MockHostSpec]? = nil
    var t3Available: Bool
    var made90Detected: Bool
    var detectedHarnesses: [String] = []
    var jumpRules: [MockHostJumpRule] = []
}

struct L4RecordedRequest: Decodable, Equatable {
    var kind: String
    var timestamp: String
    var sessionID: String?
    var hostKind: String?
    var workspacePath: String?
    var outcome: String?
    var detail: String?
    var turnGeneration: Int?
    var stateSince: String?
}

struct L4IsolatedRun {
    let runID: String
    let rootDirectory: URL
    let profileDirectory: URL
    let configFileURL: URL
    let recordedRequestsURL: URL
    let preferencesURL: URL
    let app: XCUIApplication
}

@MainActor
class L4UITestCase: XCTestCase {
    private var activeRuns: [L4IsolatedRun] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        L4XCTestEventObserver.installIfConfigured()
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        // Capture diagnostic test-window-only screenshots if the test failed while windows are still present.
        if let run = testRun, run.totalFailureCount > 0 {
            for active in activeRuns where active.app.state == .runningForeground || active.app.state == .runningBackground {
                _ = captureTestWindowScreenshot(app: active.app, step: "failure-state")
                let settingsWin = active.app.windows["settings.window"]
                if settingsWin.exists {
                    _ = captureTestWindowScreenshot(app: active.app, step: "failure-state-settings", window: settingsWin)
                }
                let quickSwitcherPanel = floatingPanelElement(in: active.app, identifier: "quickSwitcher.panel")
                if quickSwitcherPanel.exists {
                    _ = captureTestWindowScreenshot(app: active.app, step: "failure-state-quickswitcher", window: quickSwitcherPanel)
                }
            }
        }
        for active in activeRuns.reversed() {
            teardownRun(active)
        }
        activeRuns.removeAll()
        try super.tearDownWithError()
    }

    /// Creates a completely fresh, isolated profile + one-shot config and launches `AgentDeckTestApp.app` out-of-process.
    /// Optionally seeds `preferences.json` before launch while staying strictly isolated inside the temp directory.
    /// Registers immediate teardown cleanup so temp resources and child processes are cleaned up even on failure exit.
    func launchBlankIsolatedApp(
        t3Available: Bool = false,
        made90Detected: Bool = false,
        presetSnapshot: L4MonitorSnapshotPayload? = nil,
        presetHosts: [String: L4LaunchConfigPayload.MockHostSpec]? = nil,
        jumpRules: [L4LaunchConfigPayload.MockHostJumpRule] = [],
        initialPreferencesJSON: Data? = nil
    ) throws -> L4IsolatedRun {
        let runID = "l4-\(UUID().uuidString.lowercased().prefix(12))"
        let baseTemp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("agentdeck-l4-\(runID)", isDirectory: true)
        let profileDir = baseTemp.appendingPathComponent("profile", isDirectory: true)
        let configURL = baseTemp.appendingPathComponent("launch-config.json")
        let requestsURL = baseTemp.appendingPathComponent("recorded-requests.ndjson")
        let preferencesURL = profileDir.appendingPathComponent("preferences.json")

        try FileManager.default.createDirectory(
            at: profileDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if let initialPreferencesJSON {
            try initialPreferencesJSON.write(to: preferencesURL, options: .atomic)
        }

        let payload = L4LaunchConfigPayload(
            runID: runID,
            profileDirectory: profileDir.path,
            recordedRequestsPath: requestsURL.path,
            defaultProjectPath: nil,
            presetSnapshot: presetSnapshot,
            presetHosts: presetHosts,
            t3Available: t3Available,
            made90Detected: made90Detected,
            jumpRules: jumpRules
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(payload).write(to: configURL, options: .atomic)

        let app = XCUIApplication()
        app.launchEnvironment["AGENTDECK_TEST_CONFIG_PATH"] = configURL.path
        app.launchEnvironment["AGENTDECK_L4_RUN_ID"] = runID

        let run = L4IsolatedRun(
            runID: runID,
            rootDirectory: baseTemp,
            profileDirectory: profileDir,
            configFileURL: configURL,
            recordedRequestsURL: requestsURL,
            preferencesURL: preferencesURL,
            app: app
        )
        activeRuns.append(run)

        // Launch out-of-process isolated AgentDeckTestApp.app.
        app.launch()
        return run
    }

    /// Cleanly terminates `AgentDeckTestApp` while preserving its isolated temporary profile directory
    /// so a subsequent relaunch can verify on-disk persistence across process restarts.
    func terminateApp(
        for run: L4IsolatedRun,
        scenario: String,
        step: String,
        timeout: TimeInterval = 10.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if run.app.state != .notRunning {
            run.app.terminate()
            let notRunningPredicate = NSPredicate(format: "state == %d", XCUIApplication.State.notRunning.rawValue)
            let exp = XCTNSPredicateExpectation(predicate: notRunningPredicate, object: run.app)
            let result = XCTWaiter.wait(for: [exp], timeout: timeout)
            if result != .completed || run.app.state != .notRunning {
                XCTFail(
                    "[scenario: \(scenario)] [step: \(step)] UI_TIMEOUT: AgentDeckTestApp did not terminate cleanly within \(timeout)s. Expected: state == notRunning | Actual: state == \(run.app.state.rawValue)",
                    file: file,
                    line: line
                )
            }
        }
    }

    /// Terminates the current `AgentDeckTestApp` process and relaunches a fresh process reusing
    /// the exact same isolated temporary profile directory and config file.
    @discardableResult
    func relaunchIsolatedApp(
        _ run: L4IsolatedRun,
        scenario: String,
        step: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> L4IsolatedRun {
        terminateApp(for: run, scenario: scenario, step: "\(step)-terminate", file: file, line: line)

        let relaunchedApp = XCUIApplication()
        relaunchedApp.launchEnvironment["AGENTDECK_TEST_CONFIG_PATH"] = run.configFileURL.path
        relaunchedApp.launchEnvironment["AGENTDECK_L4_RUN_ID"] = run.runID

        let updatedRun = L4IsolatedRun(
            runID: run.runID,
            rootDirectory: run.rootDirectory,
            profileDirectory: run.profileDirectory,
            configFileURL: run.configFileURL,
            recordedRequestsURL: run.recordedRequestsURL,
            preferencesURL: run.preferencesURL,
            app: relaunchedApp
        )
        activeRuns.removeAll { $0.runID == run.runID }
        activeRuns.append(updatedRun)

        relaunchedApp.launch()
        return updatedRun
    }

    func teardownRun(_ run: L4IsolatedRun) {
        if run.app.state != .notRunning {
            run.app.terminate()
            let notRunningPredicate = NSPredicate(format: "state == %d", XCUIApplication.State.notRunning.rawValue)
            let exp = XCTNSPredicateExpectation(predicate: notRunningPredicate, object: run.app)
            _ = XCTWaiter.wait(for: [exp], timeout: 5.0)
        }
        // Clean up any leftover ephemeral defaults plist for this run.
        let safeToken = run.runID.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let suiteName = "com.agentdeck.testapp.profile.\(safeToken)"
        let plistURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName).plist")
        try? FileManager.default.removeItem(at: plistURL)
        try? FileManager.default.removeItem(at: run.rootDirectory)
        activeRuns.removeAll { $0.runID == run.runID }
    }

    // MARK: - Explicit Condition Waiters (Zero Blind Sleeps)

    /// Resolves a floating `NSPanel` across both `.window` (`AXFloatingWindow`) and `.dialog`
    /// (`AXDialog`/`AXSystemDialog`) XCUI element types so macOS version differences never hide
    /// an open floating panel.
    func floatingPanelElement(in app: XCUIApplication, identifier: String) -> XCUIElement {
        let windowMatch = app.windows[identifier]
        if windowMatch.exists {
            return windowMatch
        }
        let dialogMatch = app.dialogs[identifier]
        if dialogMatch.exists {
            return dialogMatch
        }
        return windowMatch
    }

    func describeTopLevelSurfaces(in app: XCUIApplication) -> String {
        let windows = app.windows.allElementsBoundByIndex.map(\.identifier)
        let dialogs = app.dialogs.allElementsBoundByIndex.map(\.identifier)
        return "windows=\(windows), dialogs=\(dialogs)"
    }

    @discardableResult
    func waitForElement(
        _ element: XCUIElement,
        scenario: String,
        step: String,
        expected: String,
        timeout: TimeInterval = 12.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        guard element.waitForExistence(timeout: timeout) else {
            XCTFail(
                "[scenario: \(scenario)] [step: \(step)] UI_TIMEOUT: Timed out waiting \(timeout)s for element. Expected: \(expected) | Actual: element not found",
                file: file,
                line: line
            )
            return element
        }
        return element
    }

    func waitForDisappearance(
        _ element: XCUIElement,
        scenario: String,
        step: String,
        expected: String,
        timeout: TimeInterval = 10.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        if result != .completed {
            XCTFail(
                "[scenario: \(scenario)] [step: \(step)] UI_TIMEOUT: Timed out waiting \(timeout)s for disappearance. Expected: \(expected) | Actual: element still exists",
                file: file,
                line: line
            )
        }
    }

    func waitForPredicate(
        _ format: String,
        object: Any,
        scenario: String,
        step: String,
        expected: String,
        timeout: TimeInterval = 10.0,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let predicate = NSPredicate(format: format)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: object)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        if result != .completed {
            XCTFail(
                "[scenario: \(scenario)] [step: \(step)] UI_TIMEOUT: Timed out waiting \(timeout)s for condition (\(format)). Expected: \(expected) | Actual: condition remained false",
                file: file,
                line: line
            )
        }
    }

    @discardableResult
    func waitForCondition(
        scenario: String,
        step: String,
        expected: String,
        reproduceCommand: String? = nil,
        timeout: TimeInterval = 10.0,
        pollInterval: TimeInterval = 0.05,
        file: StaticString = #filePath,
        line: UInt = #line,
        describeActual: () -> String = { "condition remained false" },
        condition: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(pollInterval))
        }
        if condition() {
            return true
        }
        let reproSuffix = reproduceCommand.map { " | Reproduce: \($0)" } ?? ""
        XCTFail(
            "[scenario: \(scenario)] [step: \(step)] UI_TIMEOUT: Timed out waiting \(timeout)s. Expected: \(expected) | Actual: \(describeActual())\(reproSuffix)",
            file: file,
            line: line
        )
        return false
    }

    // MARK: - Test-Window-Only Screenshot Capture (NEVER Full Desktop!)

    /// Captures a screenshot strictly cropped to `AgentDeckTestApp`'s own window (`targetWindow.screenshot()`),
    /// NEVER calling `XCUIScreen.main.screenshot()`, so personal windows or desktop contents are never captured.
    @discardableResult
    func captureTestWindowScreenshot(
        app: XCUIApplication,
        step: String,
        window: XCUIElement? = nil
    ) -> String? {
        let targetWindow = window ?? app.windows.firstMatch
        guard targetWindow.exists else { return nil }
        let screenshot = targetWindow.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "test-window-\(step)"
        attachment.lifetime = .keepAlways
        add(attachment)

        let env = ProcessInfo.processInfo.environment
        let artifactsRoot = env["AGENTDECK_L4_ARTIFACTS_DIR"] ?? env["TEST_RUNNER_AGENTDECK_L4_ARTIFACTS_DIR"]
        guard let artifactsRoot, !artifactsRoot.isEmpty else {
            return nil
        }

        let screenshotsDir = URL(fileURLWithPath: artifactsRoot, isDirectory: true)
            .appendingPathComponent("screenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: screenshotsDir, withIntermediateDirectories: true)

        let methodName = name
            .replacingOccurrences(of: "-[", with: "")
            .replacingOccurrences(of: "]", with: "")
            .replacingOccurrences(of: " ", with: "-")
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
        let safeStep = step.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let filename = "\(methodName)-\(safeStep).png"
        let outURL = screenshotsDir.appendingPathComponent(filename)
        do {
            try screenshot.pngRepresentation.write(to: outURL, options: .atomic)
            L4XCTestEventObserver.recordScreenshot(for: self, step: step, path: outURL.path)
            return outURL.path
        } catch {
            return nil
        }
    }

    func readRecordedRequests(at url: URL) -> [L4RecordedRequest] {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return raw
            .split(whereSeparator: \.isNewline)
            .compactMap { line in
                guard let data = line.data(using: .utf8) else { return nil }
                return try? decoder.decode(L4RecordedRequest.self, from: data)
            }
    }
}
