@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import Combine
import CryptoKit
import Foundation
import XCTest

private final class StubUpdateTransport: AppUpdateTransport, @unchecked Sendable {
    private let lock = NSLock()
    var fetchHandler: @Sendable (URL, String?, String?) async throws -> AppUpdateHTTPResponse
    var downloadHandler: @Sendable (URL, URL, @Sendable (Double?) -> Void) async throws -> Int
    private(set) var fetchedURLs: [URL] = []

    init(
        fetchHandler: @escaping @Sendable (URL, String?, String?) async throws -> AppUpdateHTTPResponse = { _, _, _ in
            AppUpdateHTTPResponse(statusCode: 404, data: Data())
        },
        downloadHandler: @escaping @Sendable (URL, URL, @Sendable (Double?) -> Void) async throws -> Int = { _, _, _ in 404 }
    ) {
        self.fetchHandler = fetchHandler
        self.downloadHandler = downloadHandler
    }

    func fetch(url: URL, accept: String?, ifNoneMatch: String?) async throws -> AppUpdateHTTPResponse {
        lock.withLock {
            fetchedURLs.append(url)
        }
        return try await fetchHandler(url, accept, ifNoneMatch)
    }

    func download(
        url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> Int {
        try await downloadHandler(url, destinationURL, onProgress)
    }
}

private final class StubUpdateInstaller: AppUpdateInstaller, @unchecked Sendable {
    let baseDir: URL
    private let lock = NSLock()
    private(set) var extractedArchives: [URL] = []
    private(set) var scheduledSwaps: [(staged: URL, target: URL, pid: Int32)] = []
    var extractError: Error?

    init(baseDir: URL) {
        self.baseDir = baseDir
    }

    func stagingDirectory() throws -> URL {
        let dir = baseDir.appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func extractAndValidate(
        archiveURL: URL,
        stagingRootURL: URL,
        expectedVersion: AppVersion,
        expectedBundleID: String
    ) async throws -> StagedAppUpdate {
        let err: Error? = lock.withLock {
            extractedArchives.append(archiveURL)
            return extractError
        }
        if let err { throw err }
        let appURL = stagingRootURL.appendingPathComponent("extracted/AgentDeck.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        return StagedAppUpdate(
            stagingRootURL: stagingRootURL,
            appBundleURL: appURL,
            version: expectedVersion,
            buildNumber: "60"
        )
    }

    func scheduleReplacementAndRelaunch(
        stagedAppURL: URL,
        targetAppURL: URL,
        stagingRootURL: URL,
        currentPID: Int32
    ) throws {
        lock.withLock {
            scheduledSwaps.append((staged: stagedAppURL, target: targetAppURL, pid: currentPID))
        }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ initial: T) { self.value = initial }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
    func swap(_ next: T) -> T {
        lock.withLock {
            let old = value
            value = next
            return old
        }
    }
}

private final class BlockingDownloadURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var onStartHandler: (@Sendable () -> Void)?
    private nonisolated(unsafe) static var onStopHandler: (@Sendable () -> Void)?

    static func configure(
        onStart: @escaping @Sendable () -> Void,
        onStop: @escaping @Sendable () -> Void
    ) {
        lock.withLock {
            onStartHandler = onStart
            onStopHandler = onStop
        }
    }

    static func reset() {
        lock.withLock {
            onStartHandler = nil
            onStopHandler = nil
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.lock.withLock { Self.onStartHandler }
        handler?()
    }

    override func stopLoading() {
        let handler = Self.lock.withLock {
            let current = Self.onStopHandler
            Self.onStopHandler = nil
            return current
        }
        handler?()
    }
}

private final class CancellableStubTransport: AppUpdateTransport, @unchecked Sendable {
    let fetchHandler: @Sendable (URL, String?, String?) async throws -> AppUpdateHTTPResponse
    let onDownloadStart: @Sendable () -> Void

    init(
        fetchHandler: @escaping @Sendable (URL, String?, String?) async throws -> AppUpdateHTTPResponse,
        onDownloadStart: @escaping @Sendable () -> Void
    ) {
        self.fetchHandler = fetchHandler
        self.onDownloadStart = onDownloadStart
    }

    func fetch(url: URL, accept: String?, ifNoneMatch: String?) async throws -> AppUpdateHTTPResponse {
        try await fetchHandler(url, accept, ifNoneMatch)
    }

    func download(
        url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> Int {
        onDownloadStart()
        let continuationBox = LockedBox<CheckedContinuation<Int, Error>?>(nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                continuationBox.set(continuation)
                if Task.isCancelled, let cont = continuationBox.swap(nil) {
                    cont.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            if let cont = continuationBox.swap(nil) {
                cont.resume(throwing: CancellationError())
            }
        }
    }
}

private final class BurstProgressStubTransport: AppUpdateTransport, @unchecked Sendable {
    let fetchHandler: @Sendable (URL, String?, String?) async throws -> AppUpdateHTTPResponse
    let payload: Data
    let chunkCount: Int

    init(
        fetchHandler: @escaping @Sendable (URL, String?, String?) async throws -> AppUpdateHTTPResponse,
        payload: Data,
        chunkCount: Int
    ) {
        self.fetchHandler = fetchHandler
        self.payload = payload
        self.chunkCount = chunkCount
    }

    func fetch(url: URL, accept: String?, ifNoneMatch: String?) async throws -> AppUpdateHTTPResponse {
        try await fetchHandler(url, accept, ifNoneMatch)
    }

    func download(
        url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> Int {
        for step in 1...chunkCount {
            onProgress(Double(step) / Double(chunkCount))
        }
        try payload.write(to: destinationURL)
        return 200
    }
}

private final class TrackingStubInstaller: AppUpdateInstaller, @unchecked Sendable {
    let baseDir: URL
    let onStagingCreated: @Sendable (URL) -> Void

    init(baseDir: URL, onStagingCreated: @escaping @Sendable (URL) -> Void) {
        self.baseDir = baseDir
        self.onStagingCreated = onStagingCreated
    }

    func stagingDirectory() throws -> URL {
        let dir = baseDir.appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        onStagingCreated(dir)
        return dir
    }

    func extractAndValidate(
        archiveURL: URL,
        stagingRootURL: URL,
        expectedVersion: AppVersion,
        expectedBundleID: String
    ) async throws -> StagedAppUpdate {
        let appURL = stagingRootURL.appendingPathComponent("extracted/AgentDeck.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        return StagedAppUpdate(
            stagingRootURL: stagingRootURL,
            appBundleURL: appURL,
            version: expectedVersion,
            buildNumber: "62"
        )
    }

    func scheduleReplacementAndRelaunch(
        stagedAppURL: URL,
        targetAppURL: URL,
        stagingRootURL: URL,
        currentPID: Int32
    ) throws {}
}

final class AppUpdaterIntegrationTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var defaultsSuites: [String] = []

    override func tearDown() {
        BlockingDownloadURLProtocol.reset()
        for suite in defaultsSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        defaultsSuites.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-updater-integration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "org.agentdeck.tests.updater.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor
    func testCheckAndInstallVerifiesSHA256AndSchedulesSwap() async throws {
        let tempDir = try makeTempDir()
        let fakeInstalledApp = tempDir.appendingPathComponent("AgentDeck.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeInstalledApp, withIntermediateDirectories: true)

        let archivePayload = Data("signed-agentdeck-v0.2.0-zip-bytes".utf8)
        let expectedHash = sha256Hex(archivePayload)

        let releaseJSON = """
        {
          "tag_name": "v0.2.0",
          "name": "AgentDeck v0.2.0",
          "body": "Release notes for 0.2.0",
          "html_url": "https://github.com/TsichiChang/agent-deck/releases/tag/v0.2.0",
          "published_at": "2026-12-24T08:00:00Z",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "AgentDeck-v0.2.0-macos-arm64.zip",
              "browser_download_url": "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/AgentDeck-v0.2.0-macos-arm64.zip",
              "size": \(archivePayload.count)
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/SHA256SUMS.txt",
              "size": 100
            }
          ]
        }
        """.data(using: .utf8)!
        let checksumsData = Data("\(expectedHash)  AgentDeck-v0.2.0-macos-arm64.zip\n".utf8)

        let transport = StubUpdateTransport(
            fetchHandler: { url, _, ifNoneMatch in
                if url.path.hasSuffix("/releases/latest") {
                    if ifNoneMatch == "\"etag-v020\"" {
                        return AppUpdateHTTPResponse(statusCode: 304, data: Data(), etag: "\"etag-v020\"")
                    }
                    return AppUpdateHTTPResponse(statusCode: 200, data: releaseJSON, etag: "\"etag-v020\"")
                }
                if url.lastPathComponent == "SHA256SUMS.txt" {
                    return AppUpdateHTTPResponse(statusCode: 200, data: checksumsData)
                }
                return AppUpdateHTTPResponse(statusCode: 404, data: Data())
            },
            downloadHandler: { _, dest, onProgress in
                onProgress(0.5)
                try archivePayload.write(to: dest)
                onProgress(1.0)
                return 200
            }
        )
        let installer = StubUpdateInstaller(baseDir: tempDir)
        var terminated = false

        let updater = AppUpdater(
            currentVersion: AppVersion(major: 0, minor: 1, patch: 0),
            bundleIdentifier: "org.agentdeck.t3control",
            bundleURL: fakeInstalledApp,
            architecture: .arm64,
            transport: transport,
            installer: installer,
            defaults: makeIsolatedDefaults(),
            currentPIDProvider: { 4242 },
            onTerminateForInstall: { terminated = true },
            openExternalURL: { _ in }
        )

        await updater.checkForUpdates(manual: true)
        guard case .available(let update) = updater.state else {
            return XCTFail("Expected .available, got \(updater.state)")
        }
        XCTAssertEqual(update.version, AppVersion(major: 0, minor: 2, patch: 0))
        XCTAssertEqual(update.expectedSHA256, expectedHash)
        XCTAssertTrue(update.canInstallAutomatically)
        XCTAssertTrue(updater.hasUnignoredUpdate)

        updater.skipAvailableVersion()
        XCTAssertFalse(updater.hasUnignoredUpdate)
        await updater.checkForUpdates(manual: true)
        XCTAssertTrue(updater.hasUnignoredUpdate)

        await updater.downloadAndInstallUpdate()
        guard case .installing(let installingUpdate) = updater.state else {
            return XCTFail("Expected .installing, got \(updater.state)")
        }
        XCTAssertEqual(installingUpdate.tagName, "v0.2.0")
        XCTAssertEqual(installer.extractedArchives.count, 1)
        XCTAssertEqual(installer.scheduledSwaps.count, 1)
        XCTAssertEqual(installer.scheduledSwaps.first?.target, fakeInstalledApp.standardizedFileURL)
        XCTAssertEqual(installer.scheduledSwaps.first?.pid, 4242)
        XCTAssertTrue(terminated)
    }

    @MainActor
    func testDownloadRejectsTamperedArchiveBeforeExtraction() async throws {
        let tempDir = try makeTempDir()
        let fakeInstalledApp = tempDir.appendingPathComponent("AgentDeck.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeInstalledApp, withIntermediateDirectories: true)

        let expectedHash = sha256Hex(Data("original-good-bytes".utf8))
        let tamperedBytes = Data("tampered-bad-bytes".utf8)

        let releaseJSON = """
        {
          "tag_name": "v0.2.0",
          "html_url": "https://github.com/TsichiChang/agent-deck/releases/tag/v0.2.0",
          "assets": [
            {
              "name": "AgentDeck-v0.2.0-macos-arm64.zip",
              "browser_download_url": "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/AgentDeck-v0.2.0-macos-arm64.zip",
              "size": 19
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/SHA256SUMS.txt",
              "size": 100
            }
          ]
        }
        """.data(using: .utf8)!
        let checksumsData = Data("\(expectedHash)  AgentDeck-v0.2.0-macos-arm64.zip\n".utf8)

        let transport = StubUpdateTransport(
            fetchHandler: { url, _, _ in
                if url.path.hasSuffix("/releases/latest") {
                    return AppUpdateHTTPResponse(statusCode: 200, data: releaseJSON)
                }
                return AppUpdateHTTPResponse(statusCode: 200, data: checksumsData)
            },
            downloadHandler: { _, dest, _ in
                try tamperedBytes.write(to: dest)
                return 200
            }
        )
        let installer = StubUpdateInstaller(baseDir: tempDir)
        var terminated = false

        let updater = AppUpdater(
            currentVersion: AppVersion(major: 0, minor: 1, patch: 0),
            bundleURL: fakeInstalledApp,
            architecture: .arm64,
            transport: transport,
            installer: installer,
            defaults: makeIsolatedDefaults(),
            onTerminateForInstall: { terminated = true },
            openExternalURL: { _ in }
        )

        await updater.checkForUpdates(manual: true)
        await updater.downloadAndInstallUpdate()

        guard case .failed(let message, _) = updater.state else {
            return XCTFail("Expected .failed on SHA-256 mismatch, got \(updater.state)")
        }
        XCTAssertTrue(message.contains("SHA-256"))
        XCTAssertTrue(installer.extractedArchives.isEmpty)
        XCTAssertTrue(installer.scheduledSwaps.isEmpty)
        XCTAssertFalse(terminated)
    }

    @MainActor
    func testSilentBackgroundCheckPreservesAvailableUpdateWhenOffline() async throws {
        let expectedHash = sha256Hex(Data("zip".utf8))
        let releaseJSON = """
        {
          "tag_name": "v0.2.0",
          "html_url": "https://github.com/TsichiChang/agent-deck/releases/tag/v0.2.0",
          "assets": [
            {
              "name": "AgentDeck-v0.2.0-macos-arm64.zip",
              "browser_download_url": "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/AgentDeck-v0.2.0-macos-arm64.zip",
              "digest": "sha256:\(expectedHash)"
            }
          ]
        }
        """.data(using: .utf8)!

        let offline = LockedBox(false)
        let transport = StubUpdateTransport(fetchHandler: { _, _, _ in
            if offline.get() {
                throw URLError(.notConnectedToInternet)
            }
            return AppUpdateHTTPResponse(statusCode: 200, data: releaseJSON)
        })
        let installer = StubUpdateInstaller(baseDir: try makeTempDir())
        let updater = AppUpdater(
            currentVersion: AppVersion(major: 0, minor: 1, patch: 0),
            architecture: .arm64,
            transport: transport,
            installer: installer,
            defaults: makeIsolatedDefaults()
        )

        await updater.checkForUpdates(manual: false)
        guard case .available(let update) = updater.state else {
            return XCTFail("Expected .available via API digest fallback, got \(updater.state)")
        }
        XCTAssertEqual(update.expectedSHA256, expectedHash)

        offline.set(true)
        await updater.checkForUpdates(manual: false)
        XCTAssertEqual(updater.state, .available(update))
    }

    func testSwapHelperScriptWaitsForPIDReplacesAppAndCleansStaging() throws {
        let dir = try makeTempDir()
        let stagingRoot = dir.appendingPathComponent("stage-1", isDirectory: true)
        let stagedApp = stagingRoot.appendingPathComponent("extracted/AgentDeck.app", isDirectory: true)
        let targetApp = dir.appendingPathComponent("AgentDeck.app", isDirectory: true)
        let backupApp = stagingRoot.appendingPathComponent("AgentDeck.previous.app", isDirectory: true)

        try FileManager.default.createDirectory(at: stagedApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetApp, withIntermediateDirectories: true)
        try Data("v0.2.0".utf8).write(to: stagedApp.appendingPathComponent("VERSION"))
        try Data("v0.1.0".utf8).write(to: targetApp.appendingPathComponent("VERSION"))

        let dummy = Process()
        dummy.executableURL = URL(fileURLWithPath: "/bin/sleep")
        dummy.arguments = ["0.2"]
        try dummy.run()
        let dummyPID = dummy.processIdentifier

        let output = try SubprocessRunner.runSync(
            executable: "/bin/sh",
            arguments: [
                "-c",
                MacOSAppUpdateInstaller.swapHelperScript,
                "_",
                String(dummyPID),
                stagedApp.path,
                targetApp.path,
                backupApp.path,
                stagingRoot.path,
                "/usr/bin/true"
            ],
            timeout: 10
        )
        dummy.waitUntilExit()

        XCTAssertEqual(output.exitCode, 0, "stderr: \(output.stderrString)")
        let installedVersion = try String(contentsOf: targetApp.appendingPathComponent("VERSION"), encoding: .utf8)
        XCTAssertEqual(installedVersion, "v0.2.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingRoot.path))
    }

    func testSwapHelperScriptRollsBackTargetIfReplacementFails() throws {
        let dir = try makeTempDir()
        let stagingRoot = dir.appendingPathComponent("stage-rollback", isDirectory: true)
        let missingStagedApp = stagingRoot.appendingPathComponent("extracted/Missing.app", isDirectory: true)
        let targetApp = dir.appendingPathComponent("AgentDeck.app", isDirectory: true)
        let backupApp = stagingRoot.appendingPathComponent("AgentDeck.previous.app", isDirectory: true)

        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetApp, withIntermediateDirectories: true)
        try Data("v0.1.0-intact".utf8).write(to: targetApp.appendingPathComponent("VERSION"))

        let output = try SubprocessRunner.runSync(
            executable: "/bin/sh",
            arguments: [
                "-c",
                MacOSAppUpdateInstaller.swapHelperScript,
                "_",
                "999999",
                missingStagedApp.path,
                targetApp.path,
                backupApp.path,
                stagingRoot.path,
                "/usr/bin/true"
            ],
            timeout: 10
        )

        XCTAssertEqual(output.exitCode, 3)
        let restoredVersion = try String(contentsOf: targetApp.appendingPathComponent("VERSION"), encoding: .utf8)
        XCTAssertEqual(restoredVersion, "v0.1.0-intact")
    }

    func testAutoCheckUpdatesPreferenceDefaultsTrueAndPersists() throws {
        let dir = try makeTempDir()
        let prefsURL = dir.appendingPathComponent("preferences.json")
        try Data("{\"projects\":[]}".utf8).write(to: prefsURL)

        let store = PreferenceStore(url: prefsURL)
        let loaded = store.load(defaultProject: nil)
        XCTAssertNil(loaded.warning)
        XCTAssertTrue(loaded.value.autoCheckUpdates)

        let updated = try store.apply(.autoCheckUpdates(false), to: loaded.value)
        XCTAssertFalse(updated.autoCheckUpdates)
        XCTAssertFalse(store.load(defaultProject: nil).value.autoCheckUpdates)
    }

    func testMacOSInstallerExtractsAndValidatesSignedBundleAndRejectsMismatch() async throws {
        let dir = try makeTempDir()
        let appURL = dir.appendingPathComponent("AgentDeck.app", isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)

        let execURL = macOSDir.appendingPathComponent("AgentDeck")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: execURL)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleIdentifier</key><string>org.agentdeck.t3control</string>
            <key>CFBundleExecutable</key><string>AgentDeck</string>
            <key>CFBundleShortVersionString</key><string>0.2.0</string>
            <key>CFBundleVersion</key><string>60</string>
            <key>CFBundlePackageType</key><string>APPL</string>
        </dict>
        </plist>
        """
        try Data(plist.utf8).write(to: appURL.appendingPathComponent("Contents/Info.plist"))

        let signOut = try SubprocessRunner.runSync(
            executable: "/usr/bin/codesign",
            arguments: ["--force", "--deep", "--sign", "-", appURL.path],
            timeout: 15
        )
        XCTAssertEqual(signOut.exitCode, 0, "codesign failed: \(signOut.stderrString)")

        let zipURL = dir.appendingPathComponent("AgentDeck-v0.2.0-macos-arm64.zip")
        let dittoOut = try SubprocessRunner.runSync(
            executable: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", appURL.path, zipURL.path],
            timeout: 15
        )
        XCTAssertEqual(dittoOut.exitCode, 0, "ditto zip failed: \(dittoOut.stderrString)")

        let installer = MacOSAppUpdateInstaller(baseUpdatesDirectory: dir.appendingPathComponent("updates", isDirectory: true))
        let stageOK = try installer.stagingDirectory()
        let staged = try await installer.extractAndValidate(
            archiveURL: zipURL,
            stagingRootURL: stageOK,
            expectedVersion: AppVersion(major: 0, minor: 2, patch: 0),
            expectedBundleID: "org.agentdeck.t3control"
        )
        XCTAssertEqual(staged.version, AppVersion(major: 0, minor: 2, patch: 0))
        XCTAssertEqual(staged.buildNumber, "60")

        let stageWrongVersion = try installer.stagingDirectory()
        do {
            _ = try await installer.extractAndValidate(
                archiveURL: zipURL,
                stagingRootURL: stageWrongVersion,
                expectedVersion: AppVersion(major: 0, minor: 3, patch: 0),
                expectedBundleID: "org.agentdeck.t3control"
            )
            XCTFail("Expected version mismatch error")
        } catch let error as AppUpdateError {
            if case .invalidBundle = error {
                // expected
            } else {
                XCTFail("Unexpected AppUpdateError: \(error)")
            }
        }

        let stageWrongID = try installer.stagingDirectory()
        do {
            _ = try await installer.extractAndValidate(
                archiveURL: zipURL,
                stagingRootURL: stageWrongID,
                expectedVersion: AppVersion(major: 0, minor: 2, patch: 0),
                expectedBundleID: "com.other.app"
            )
            XCTFail("Expected bundle ID mismatch error")
        } catch let error as AppUpdateError {
            if case .invalidBundle = error {
                // expected
            } else {
                XCTFail("Unexpected AppUpdateError: \(error)")
            }
        }
    }

    func testURLSessionAppUpdateTransportDownloadCancelsUnderlyingURLSessionTask() async throws {
        let dir = try makeTempDir()
        let dest = dir.appendingPathComponent("download.zip")

        let startedExpectation = expectation(description: "URLProtocol started loading")
        let stoppedExpectation = expectation(description: "URLProtocol received stopLoading on cancel")
        BlockingDownloadURLProtocol.configure(
            onStart: { startedExpectation.fulfill() },
            onStop: { stoppedExpectation.fulfill() }
        )

        let transport = URLSessionAppUpdateTransport(userAgent: "AgentDeckTests/1.0") {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [BlockingDownloadURLProtocol.self]
            return config
        }

        let downloadURL = URL(string: "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/AgentDeck.zip")!
        let task = Task {
            try await transport.download(url: downloadURL, to: dest, onProgress: { _ in })
        }

        await fulfillment(of: [startedExpectation], timeout: 2.0)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError when download task is cancelled")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        await fulfillment(of: [stoppedExpectation], timeout: 2.0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
    }

    @MainActor
    func testAppUpdaterDownloadCancellationRevertsToAvailableAndCleansStaging() async throws {
        let tempDir = try makeTempDir()
        let fakeApp = tempDir.appendingPathComponent("AgentDeck.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)

        let expectedHash = sha256Hex(Data("zip-bytes".utf8))
        let releaseJSON = """
        {
          "tag_name": "v0.2.0",
          "html_url": "https://github.com/TsichiChang/agent-deck/releases/tag/v0.2.0",
          "published_at": "2026-12-25T05:15:30.250Z",
          "assets": [
            {
              "name": "AgentDeck-v0.2.0-macos-arm64.zip",
              "browser_download_url": "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/AgentDeck-v0.2.0-macos-arm64.zip",
              "digest": "sha256:\(expectedHash)"
            }
          ]
        }
        """.data(using: .utf8)!

        let downloadEntered = expectation(description: "download entered")
        let stagingDirBox = LockedBox<URL?>(nil)

        let transport = CancellableStubTransport(
            fetchHandler: { _, _, _ in AppUpdateHTTPResponse(statusCode: 200, data: releaseJSON) },
            onDownloadStart: { downloadEntered.fulfill() }
        )
        let installer = TrackingStubInstaller(baseDir: tempDir) { dir in
            stagingDirBox.set(dir)
        }
        let updater = AppUpdater(
            currentVersion: AppVersion(major: 0, minor: 1, patch: 0),
            bundleURL: fakeApp,
            architecture: .arm64,
            transport: transport,
            installer: installer,
            defaults: makeIsolatedDefaults(),
            onTerminateForInstall: {},
            openExternalURL: { _ in }
        )

        await updater.checkForUpdates(manual: true)
        guard case .available(let update) = updater.state else {
            return XCTFail("Expected .available, got \(updater.state)")
        }
        XCTAssertNotNil(update.publishedAt)

        let downloadTask = Task { @MainActor in
            await updater.downloadAndInstallUpdate()
        }
        await fulfillment(of: [downloadEntered], timeout: 2.0)
        downloadTask.cancel()
        await downloadTask.value

        XCTAssertEqual(updater.state, .available(update))
        if let stagingRoot = stagingDirBox.get() {
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagingRoot.path))
        } else {
            XCTFail("Expected staging directory to have been created")
        }
    }

    @MainActor
    func testAppUpdaterThrottlesDownloadProgressAndSilentCheckDoesNotPublishOnFailure() async throws {
        let throttle = DownloadProgressThrottle(minInterval: .milliseconds(80), minDelta: 0.01)
        let t0 = ContinuousClock.now
        XCTAssertTrue(throttle.shouldEmit(0.0, now: t0))
        XCTAssertFalse(throttle.shouldEmit(0.005, now: t0 + .milliseconds(10)))
        XCTAssertFalse(throttle.shouldEmit(0.50, now: t0 + .milliseconds(40)))
        XCTAssertFalse(throttle.shouldEmit(0.005, now: t0 + .milliseconds(100)))
        XCTAssertTrue(throttle.shouldEmit(0.25, now: t0 + .milliseconds(80)))
        XCTAssertTrue(throttle.shouldEmit(1.0, now: t0 + .milliseconds(81)))
        XCTAssertFalse(throttle.shouldEmit(1.0, now: t0 + .milliseconds(200)))

        let tempDir = try makeTempDir()
        let fakeApp = tempDir.appendingPathComponent("AgentDeck.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)

        let payload = Data("payload-for-throttle-test".utf8)
        let expectedHash = sha256Hex(payload)
        let releaseJSON = """
        {
          "tag_name": "v0.2.0",
          "html_url": "https://github.com/TsichiChang/agent-deck/releases/tag/v0.2.0",
          "published_at": "2026-12-25T05:15:30+08:00",
          "assets": [
            {
              "name": "AgentDeck-v0.2.0-macos-arm64.zip",
              "browser_download_url": "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/AgentDeck-v0.2.0-macos-arm64.zip",
              "digest": "sha256:\(expectedHash)"
            }
          ]
        }
        """.data(using: .utf8)!

        let failFetch = LockedBox(false)
        let transport = BurstProgressStubTransport(
            fetchHandler: { _, _, _ in
                if failFetch.get() {
                    throw URLError(.notConnectedToInternet)
                }
                return AppUpdateHTTPResponse(statusCode: 200, data: releaseJSON)
            },
            payload: payload,
            chunkCount: 250
        )
        let installer = TrackingStubInstaller(baseDir: tempDir) { _ in }
        let updater = AppUpdater(
            currentVersion: AppVersion(major: 0, minor: 1, patch: 0),
            bundleURL: fakeApp,
            architecture: .arm64,
            transport: transport,
            installer: installer,
            defaults: makeIsolatedDefaults(),
            onTerminateForInstall: {},
            openExternalURL: { _ in }
        )

        XCTAssertEqual(updater.bundleIdentifier, AppUpdater.defaultBundleIdentifier)

        await updater.checkForUpdates(manual: false)
        guard case .available(let update) = updater.state else {
            return XCTFail("Expected .available, got \(updater.state)")
        }
        XCTAssertNotNil(update.publishedAt)

        var silentFailurePublishes = 0
        let silentCancellable = updater.objectWillChange.sink { _ in silentFailurePublishes += 1 }
        failFetch.set(true)
        await updater.checkForUpdates(manual: false)
        silentCancellable.cancel()
        XCTAssertEqual(silentFailurePublishes, 0)
        XCTAssertEqual(updater.state, .available(update))

        var downloadingStateCount = 0
        let stateCancellable = updater.$state.dropFirst().sink { state in
            if case .downloading = state {
                downloadingStateCount += 1
            }
        }
        await updater.downloadAndInstallUpdate()
        await Task.yield()
        stateCancellable.cancel()

        XCTAssertLessThanOrEqual(downloadingStateCount, 5)
        if case .installing = updater.state {
            // expected
        } else {
            XCTFail("Expected .installing, got \(updater.state)")
        }
    }
}
