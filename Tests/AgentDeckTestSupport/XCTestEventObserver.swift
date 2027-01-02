#if canImport(XCTest)
import AgentDeckTestObserverHook
import Darwin
import Foundation
import XCTest

@objc(AgentDeckXCTestEventObserver)
package final class XCTestEventObserver: NSObject, XCTestObservation, @unchecked Sendable {
    private static let lock = NSLock()
    private static nonisolated(unsafe) var installedInstance: XCTestEventObserver?

    private let stateLock = NSLock()
    private let fd: Int32
    private var issuesByCaseKey: [String: [[String: Any]]] = [:]
    private var currentCaseIdentity: CaseIdentity?

    private init?(eventsPath: String) {
        let parentURL = URL(fileURLWithPath: eventsPath).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
        let opened = Darwin.open(
            eventsPath,
            O_WRONLY | O_CREAT | O_APPEND,
            S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH
        )
        guard opened >= 0 else {
            return nil
        }
        self.fd = opened
        super.init()
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    @objc package static func installIfConfigured() {
        agentdeck_test_observer_hook_anchor()
        guard let rawPath = ProcessInfo.processInfo.environment["AGENTDECK_XCTEST_EVENTS_PATH"] else {
            return
        }
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else {
            return
        }

        lock.lock()
        defer { lock.unlock() }
        if installedInstance != nil {
            return
        }
        guard let observer = XCTestEventObserver(eventsPath: path) else {
            return
        }
        installedInstance = observer
        XCTestObservationCenter.shared.addTestObserver(observer)
    }

    // MARK: - XCTestObservation

    package func testBundleWillStart(_ testBundle: Bundle) {
        emit([
            "type": "bundle_start",
            "timestamp": isoTimestamp(),
            "pid": Int(getpid()),
            "bundle": testBundle.bundleURL.lastPathComponent,
        ])
    }

    package func testBundleDidFinish(_ testBundle: Bundle) {
        emit([
            "type": "bundle_finish",
            "timestamp": isoTimestamp(),
            "pid": Int(getpid()),
            "bundle": testBundle.bundleURL.lastPathComponent,
        ])
    }

    package func testCaseWillStart(_ testCase: XCTestCase) {
        let ident = parseIdentifier(for: testCase)
        stateLock.lock()
        issuesByCaseKey[ident.swiftIdentifier] = []
        currentCaseIdentity = ident
        stateLock.unlock()

        emit([
            "type": "case_start",
            "timestamp": isoTimestamp(),
            "pid": Int(getpid()),
            "suite": ident.suite,
            "target": ident.target,
            "container": ident.container,
            "name": ident.methodName,
            "swiftIdentifier": ident.swiftIdentifier,
        ])
    }

    package func testCase(_ testCase: XCTestCase, didRecord issue: XCTIssue) {
        let ident = parseIdentifier(for: testCase)
        let location = issue.sourceCodeContext.location
        var issuePayload: [String: Any] = [
            "type": "case_issue",
            "timestamp": isoTimestamp(),
            "pid": Int(getpid()),
            "suite": ident.suite,
            "target": ident.target,
            "container": ident.container,
            "name": ident.methodName,
            "swiftIdentifier": ident.swiftIdentifier,
            "issueType": issueTypeName(issue.type),
            "isFailure": issueIsFailure(issue),
            "compactDescription": issue.compactDescription,
        ]
        if let detailed = issue.detailedDescription {
            issuePayload["detailedDescription"] = detailed
        }
        if let filePath = location?.fileURL.path {
            issuePayload["file"] = filePath
        }
        if let line = location?.lineNumber {
            issuePayload["line"] = line
        }

        stateLock.lock()
        var list = issuesByCaseKey[ident.swiftIdentifier] ?? []
        list.append(issuePayload)
        issuesByCaseKey[ident.swiftIdentifier] = list
        stateLock.unlock()

        emit(issuePayload)
    }

    package func testCaseDidFinish(_ testCase: XCTestCase) {
        let ident = parseIdentifier(for: testCase)
        stateLock.lock()
        let recordedIssues = issuesByCaseKey.removeValue(forKey: ident.swiftIdentifier) ?? []
        if currentCaseIdentity?.swiftIdentifier == ident.swiftIdentifier {
            currentCaseIdentity = nil
        }
        stateLock.unlock()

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

        var payload: [String: Any] = [
            "type": "case_finish",
            "timestamp": isoTimestamp(),
            "pid": Int(getpid()),
            "suite": ident.suite,
            "target": ident.target,
            "container": ident.container,
            "name": ident.methodName,
            "swiftIdentifier": ident.swiftIdentifier,
            "outcome": outcome,
            "durationMs": durationMs,
            "hasBeenSkipped": hasBeenSkipped,
            "skipCount": skipCount,
            "failureCount": failureCount,
            "unexpectedExceptionCount": unexpectedExceptionCount,
            "issues": recordedIssues,
        ]
        if let skipReason = extractSkipReason(from: testCase, run: run), !skipReason.isEmpty {
            payload["skipReason"] = skipReason
        }

        emit(payload)
    }

    package static func recordVisualArtifact(
        snapshotName: String,
        status: String,
        baselinePath: String?,
        actualPath: String?,
        diffPath: String?,
        changedPixels: Int,
        totalPixels: Int,
        environmentMismatch: String? = nil,
        reproduceCommand: String? = nil
    ) {
        lock.lock()
        let observer = installedInstance
        lock.unlock()
        observer?.emitVisualArtifact(
            snapshotName: snapshotName,
            status: status,
            baselinePath: baselinePath,
            actualPath: actualPath,
            diffPath: diffPath,
            changedPixels: changedPixels,
            totalPixels: totalPixels,
            environmentMismatch: environmentMismatch,
            reproduceCommand: reproduceCommand
        )
    }

    private func emitVisualArtifact(
        snapshotName: String,
        status: String,
        baselinePath: String?,
        actualPath: String?,
        diffPath: String?,
        changedPixels: Int,
        totalPixels: Int,
        environmentMismatch: String?,
        reproduceCommand: String?
    ) {
        stateLock.lock()
        let ident = currentCaseIdentity
        stateLock.unlock()
        guard let ident else { return }

        var payload: [String: Any] = [
            "type": "case_visual_diff",
            "timestamp": isoTimestamp(),
            "pid": Int(getpid()),
            "suite": ident.suite,
            "target": ident.target,
            "container": ident.container,
            "name": ident.methodName,
            "swiftIdentifier": ident.swiftIdentifier,
            "snapshotName": snapshotName,
            "status": status,
            "changedPixels": changedPixels,
            "totalPixels": totalPixels,
        ]
        if let baselinePath { payload["baselinePath"] = baselinePath }
        if let actualPath { payload["actualPath"] = actualPath }
        if let diffPath { payload["diffPath"] = diffPath }
        if let environmentMismatch { payload["environmentMismatch"] = environmentMismatch }
        if let reproduceCommand { payload["reproduceCommand"] = reproduceCommand }
        emit(payload)
    }

    // MARK: - Helpers

    private struct CaseIdentity {
        let suite: String
        let target: String
        let container: String
        let methodName: String
        let swiftIdentifier: String
    }

    private func parseIdentifier(for testCase: XCTestCase) -> CaseIdentity {
        let fullClassName = NSStringFromClass(type(of: testCase))
        let target: String
        let container: String
        if let dotIndex = fullClassName.firstIndex(of: ".") {
            target = String(fullClassName[..<dotIndex])
            container = String(fullClassName[fullClassName.index(after: dotIndex)...])
        } else {
            target = Bundle(for: type(of: testCase)).bundleURL.deletingPathExtension().lastPathComponent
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
            suite: "swift:\(target)",
            target: target,
            container: container,
            methodName: methodName,
            swiftIdentifier: "\(target).\(container)/\(methodName)"
        )
    }

    private func extractSkipReason(from testCase: XCTestCase, run: XCTestRun?) -> String? {
        // XCTest on macOS prints skip reasons to stdout; no public property exists on XCTestRun
        // for the skip message, so the runner enriches skipReason from XCTest output when nil.
        _ = (testCase, run)
        return nil
    }

    private func issueIsFailure(_ issue: XCTIssue) -> Bool {
        let bridged = issue as AnyObject
        let selector = NSSelectorFromString("isFailure")
        if let object = bridged as? NSObject, object.responds(to: selector) {
            return (object.value(forKey: "isFailure") as? Bool) ?? true
        }
        return true
    }

    private func issueTypeName(_ type: XCTIssue.IssueType) -> String {
        switch type {
        case .assertionFailure:
            return "assertionFailure"
        case .thrownError:
            return "thrownError"
        case .uncaughtException:
            return "uncaughtException"
        case .performanceRegression:
            return "performanceRegression"
        case .system:
            return "system"
        case .unmatchedExpectedFailure:
            return "unmatchedExpectedFailure"
        @unknown default:
            return "unknown"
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
        data.append(0x0A) // newline
        stateLock.lock()
        defer { stateLock.unlock() }
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written <= 0 {
                    break
                }
                remaining -= written
                offset += written
            }
        }
    }
}
#endif
