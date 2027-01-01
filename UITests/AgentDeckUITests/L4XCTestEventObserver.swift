import Darwin
import Foundation
import XCTest

@objc(L4XCTestEventObserverLoader)
final class L4XCTestEventObserverLoader: NSObject {
    override init() {
        super.init()
        L4XCTestEventObserver.installIfConfigured()
    }
}

final class L4XCTestEventObserver: NSObject, XCTestObservation, @unchecked Sendable {
    private static let lock = NSLock()
    private static nonisolated(unsafe) var sharedInstance: L4XCTestEventObserver?

    private let writeLock = NSLock()
    private let fd: Int32
    private var issuesByCaseKey: [String: [[String: Any]]] = [:]

    private init?(eventsPath: String) {
        let parentURL = URL(fileURLWithPath: eventsPath).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
        let opened = Darwin.open(
            eventsPath,
            O_WRONLY | O_CREAT | O_APPEND,
            S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH
        )
        guard opened >= 0 else { return nil }
        self.fd = opened
        super.init()
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    static func installIfConfigured() {
        let env = ProcessInfo.processInfo.environment
        let rawPath = env["AGENTDECK_L4_EVENTS_PATH"] ?? env["TEST_RUNNER_AGENTDECK_L4_EVENTS_PATH"]
        guard let path = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            return
        }
        lock.lock()
        defer { lock.unlock() }
        if sharedInstance != nil { return }
        guard let observer = L4XCTestEventObserver(eventsPath: path) else { return }
        sharedInstance = observer
        XCTestObservationCenter.shared.addTestObserver(observer)
    }

    static func recordScreenshot(for testCase: XCTestCase, step: String, path: String) {
        lock.lock()
        let observer = sharedInstance
        lock.unlock()
        guard let observer else { return }
        let ident = observer.parseIdentifier(for: testCase)
        observer.emit([
            "type": "case_screenshot",
            "timestamp": observer.isoTimestamp(),
            "pid": Int(getpid()),
            "suite": ident.suite,
            "target": ident.target,
            "container": ident.container,
            "name": ident.methodName,
            "xcuitestIdentifier": ident.xcuitestIdentifier,
            "step": step,
            "path": path,
            "scope": "test_window_only",
        ])
    }

    // MARK: - XCTestObservation

    func testBundleWillStart(_ testBundle: Bundle) {
        emit([
            "type": "bundle_start",
            "timestamp": isoTimestamp(),
            "pid": Int(getpid()),
            "bundle": testBundle.bundleURL.lastPathComponent,
        ])
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        emit([
            "type": "bundle_finish",
            "timestamp": isoTimestamp(),
            "pid": Int(getpid()),
            "bundle": testBundle.bundleURL.lastPathComponent,
        ])
    }

    func testCaseWillStart(_ testCase: XCTestCase) {
        let ident = parseIdentifier(for: testCase)
        writeLock.lock()
        issuesByCaseKey[ident.xcuitestIdentifier] = []
        writeLock.unlock()

        emit([
            "type": "case_start",
            "timestamp": isoTimestamp(),
            "pid": Int(getpid()),
            "suite": ident.suite,
            "target": ident.target,
            "container": ident.container,
            "name": ident.methodName,
            "xcuitestIdentifier": ident.xcuitestIdentifier,
        ])
    }

    func testCase(_ testCase: XCTestCase, didRecord issue: XCTIssue) {
        let ident = parseIdentifier(for: testCase)
        let location = issue.sourceCodeContext.location
        let compact = issue.compactDescription
        let isUITimeout = compact.contains("UI_TIMEOUT:")
        var payload: [String: Any] = [
            "type": "case_issue",
            "timestamp": isoTimestamp(),
            "pid": Int(getpid()),
            "suite": ident.suite,
            "target": ident.target,
            "container": ident.container,
            "name": ident.methodName,
            "xcuitestIdentifier": ident.xcuitestIdentifier,
            "issueType": isUITimeout ? "uiTimeout" : issueTypeName(issue.type),
            "isFailure": issue.isFailure,
            "compactDescription": compact,
        ]
        if let detailed = issue.detailedDescription {
            payload["detailedDescription"] = detailed
        }
        if let filePath = location?.fileURL.path {
            payload["file"] = filePath
        }
        if let line = location?.lineNumber {
            payload["line"] = line
        }

        writeLock.lock()
        var list = issuesByCaseKey[ident.xcuitestIdentifier] ?? []
        list.append(payload)
        issuesByCaseKey[ident.xcuitestIdentifier] = list
        writeLock.unlock()

        emit(payload)
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        let ident = parseIdentifier(for: testCase)
        writeLock.lock()
        let recordedIssues = issuesByCaseKey.removeValue(forKey: ident.xcuitestIdentifier) ?? []
        writeLock.unlock()

        let run = testCase.testRun
        let hasBeenSkipped = run?.hasBeenSkipped ?? false
        let skipCount = Int(run?.skipCount ?? 0)
        let failureCount = Int(run?.failureCount ?? 0)
        let unexpectedExceptionCount = Int(run?.unexpectedExceptionCount ?? 0)
        let totalFailureCount = Int(run?.totalFailureCount ?? 0)
        let hasSucceeded = run?.hasSucceeded ?? true
        let durationMs = Int(((run?.totalDuration ?? 0) * 1000.0).rounded())

        let outcome: String
        if hasBeenSkipped || skipCount > 0 {
            outcome = "skipped"
        } else if totalFailureCount > 0 || !hasSucceeded {
            outcome = "failed"
        } else {
            outcome = "passed"
        }

        emit([
            "type": "case_finish",
            "timestamp": isoTimestamp(),
            "pid": Int(getpid()),
            "suite": ident.suite,
            "target": ident.target,
            "container": ident.container,
            "name": ident.methodName,
            "xcuitestIdentifier": ident.xcuitestIdentifier,
            "outcome": outcome,
            "durationMs": durationMs,
            "hasBeenSkipped": hasBeenSkipped,
            "skipCount": skipCount,
            "failureCount": failureCount,
            "unexpectedExceptionCount": unexpectedExceptionCount,
            "issues": recordedIssues,
        ])
    }

    private struct CaseIdentity {
        let suite: String
        let target: String
        let container: String
        let methodName: String
        let xcuitestIdentifier: String
    }

    private func parseIdentifier(for testCase: XCTestCase) -> CaseIdentity {
        let fullClassName = NSStringFromClass(type(of: testCase))
        let target: String
        let container: String
        if let dotIndex = fullClassName.firstIndex(of: ".") {
            target = String(fullClassName[..<dotIndex])
            container = String(fullClassName[fullClassName.index(after: dotIndex)...])
        } else {
            target = "AgentDeckUITests"
            container = fullClassName
        }

        let rawName = testCase.name
        let methodName: String
        if let spaceIdx = rawName.firstIndex(of: " ") {
            let afterSpace = rawName[rawName.index(after: spaceIdx)...]
            methodName = afterSpace.hasSuffix("]") ? String(afterSpace.dropLast()) : String(afterSpace)
        } else {
            methodName = rawName
        }

        return CaseIdentity(
            suite: "xcuitest:\(target)",
            target: target,
            container: container,
            methodName: methodName,
            xcuitestIdentifier: "\(target)/\(container)/\(methodName)"
        )
    }

    private func issueTypeName(_ type: XCTIssue.IssueType) -> String {
        switch type {
        case .assertionFailure: return "assertionFailure"
        case .thrownError: return "thrownError"
        case .uncaughtException: return "uncaughtException"
        case .performanceRegression: return "performanceRegression"
        case .system: return "system"
        case .unmatchedExpectedFailure: return "unmatchedExpectedFailure"
        @unknown default: return "unknown"
        }
    }

    private func isoTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    private func emit(_ payload: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(payload),
              var data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return
        }
        data.append(0x0A)
        writeLock.lock()
        defer { writeLock.unlock() }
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
