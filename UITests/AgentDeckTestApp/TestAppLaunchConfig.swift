import AgentDeckDomain
import AgentDeckRuntime
import Darwin
import Foundation

/// One-shot launch configuration passed to `AgentDeckTestApp` via `AGENTDECK_TEST_CONFIG_PATH`.
/// Supports isolated temporary preferences, preset sessions, mock host routing/actions, and mock device recording
/// without leaking any test-only entrypoints into the formal `AgentDeck` release binary.
struct TestAppLaunchConfig: Codable, Sendable {
    struct MockHostJumpRule: Codable, Sendable {
        var sessionID: String?
        var hostKind: String?
        /// Supported values: "jumped_session", "jumped_workspace", "failed", "status_only"
        var outcome: String
        var message: String?
        var detail: String?

        init(
            sessionID: String? = nil,
            hostKind: String? = nil,
            outcome: String = "jumped_session",
            message: String? = nil,
            detail: String? = nil
        ) {
            self.sessionID = sessionID
            self.hostKind = hostKind
            self.outcome = outcome
            self.message = message
            self.detail = detail
        }
    }

    struct MockHostActionRule: Codable, Sendable {
        /// Supported values: "sendPrompt", "newSession", "any"
        var kind: String
        var sessionID: String?
        var shouldFail: Bool
        var errorMessage: String?

        init(
            kind: String = "any",
            sessionID: String? = nil,
            shouldFail: Bool = false,
            errorMessage: String? = nil
        ) {
            self.kind = kind
            self.sessionID = sessionID
            self.shouldFail = shouldFail
            self.errorMessage = errorMessage
        }
    }

    struct RecordedRequest: Codable, Sendable {
        var kind: String
        var timestamp: String
        var sessionID: String?
        var hostKind: String?
        var workspacePath: String?
        var prompt: String?
        var outcome: String?
        var detail: String?
    }

    var runID: String
    var profileDirectory: String
    var recordedRequestsPath: String
    var defaultProjectPath: String?
    var presetSnapshot: MonitorSnapshot?
    var t3Available: Bool
    var made90Detected: Bool
    var detectedHarnesses: [HarnessInspection]
    var jumpRules: [MockHostJumpRule]
    var actionRules: [MockHostActionRule]
    var initialPreferences: DeckPreferences?

    init(
        runID: String,
        profileDirectory: String,
        recordedRequestsPath: String,
        defaultProjectPath: String? = nil,
        presetSnapshot: MonitorSnapshot? = nil,
        t3Available: Bool = false,
        made90Detected: Bool = false,
        detectedHarnesses: [HarnessInspection] = [],
        jumpRules: [MockHostJumpRule] = [],
        actionRules: [MockHostActionRule] = [],
        initialPreferences: DeckPreferences? = nil
    ) {
        self.runID = runID
        self.profileDirectory = profileDirectory
        self.recordedRequestsPath = recordedRequestsPath
        self.defaultProjectPath = defaultProjectPath
        self.presetSnapshot = presetSnapshot
        self.t3Available = t3Available
        self.made90Detected = made90Detected
        self.detectedHarnesses = detectedHarnesses
        self.jumpRules = jumpRules
        self.actionRules = actionRules
        self.initialPreferences = initialPreferences
    }

    static func loadFromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> TestAppLaunchConfig {
        guard let rawPath = environment["AGENTDECK_TEST_CONFIG_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty else {
            throw NSError(
                domain: "AgentDeckTestApp",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing required AGENTDECK_TEST_CONFIG_PATH environment variable; refusing to launch without isolated test config."]
            )
        }
        let url = URL(fileURLWithPath: rawPath)
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        return try decoder.decode(TestAppLaunchConfig.self, from: data)
    }
}

/// Thread-safe append-only NDJSON request recorder for mock host & mock device assertions in L4 UI tests.
final class TestRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let path: String

    init(path: String) {
        self.path = path
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    }

    func record(
        kind: String,
        sessionID: String? = nil,
        hostKind: String? = nil,
        workspacePath: String? = nil,
        prompt: String? = nil,
        outcome: String? = nil,
        detail: String? = nil
    ) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let entry = TestAppLaunchConfig.RecordedRequest(
            kind: kind,
            timestamp: formatter.string(from: Date()),
            sessionID: sessionID,
            hostKind: hostKind,
            workspacePath: workspacePath,
            prompt: prompt,
            outcome: outcome,
            detail: detail
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var data = try? encoder.encode(entry) else { return }
        data.append(0x0A)

        lock.lock()
        defer { lock.unlock() }
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written <= 0 { break }
                remaining -= written
                offset += written
            }
        }
    }
}
