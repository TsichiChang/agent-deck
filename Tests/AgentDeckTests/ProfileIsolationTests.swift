import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import Foundation
import XCTest

final class ProfileIsolationTests: XCTestCase {
    // MARK: - Seam 1: CLI Launch Argument Parsing

    func testCLIParsesDefaultLaunchAndProfileOptions() {
        XCTAssertEqual(
            AgentDeckCLI.parseAction(arguments: ["AgentDeck"]),
            .launchApp(.init(projectPath: nil, profileDirectory: nil))
        )

        XCTAssertEqual(
            AgentDeckCLI.parseAction(arguments: ["AgentDeck", "--project", "/tmp/demo"]),
            .launchApp(.init(projectPath: "/tmp/demo", profileDirectory: nil))
        )

        let expectedProfile = URL(fileURLWithPath: "/tmp/agentdeck-profile-a", isDirectory: true).standardizedFileURL
        XCTAssertEqual(
            AgentDeckCLI.parseAction(arguments: ["AgentDeck", "--profile", "/tmp/agentdeck-profile-a"]),
            .launchApp(.init(projectPath: nil, profileDirectory: expectedProfile))
        )

        XCTAssertEqual(
            AgentDeckCLI.parseAction(arguments: [
                "AgentDeck",
                "-psn_0_987654",
                "--project", "/tmp/workspace",
                "--profile", "/tmp/agentdeck-profile-a/nested/.."
            ]),
            .launchApp(.init(projectPath: "/tmp/workspace", profileDirectory: expectedProfile))
        )

        let optionsWithoutCLIProject = AgentDeckCLI.LaunchOptions(projectPath: nil, profileDirectory: expectedProfile)
        XCTAssertTrue(optionsWithoutCLIProject.isIsolatedProfile)
        XCTAssertEqual(
            optionsWithoutCLIProject.resolvedProjectPath(environment: ["AGENTDECK_PROJECT": "/tmp/env-proj"]),
            "/tmp/env-proj"
        )
        let optionsWithCLIProject = AgentDeckCLI.LaunchOptions(projectPath: "/tmp/cli-proj", profileDirectory: nil)
        XCTAssertFalse(optionsWithCLIProject.isIsolatedProfile)
        XCTAssertEqual(
            optionsWithCLIProject.resolvedProjectPath(environment: ["AGENTDECK_PROJECT": "/tmp/env-proj"]),
            "/tmp/cli-proj"
        )
    }

    func testCLIRejectsInvalidProfileArgumentsAndTestInjectionFlags() {
        let invalidInvocations: [[String]] = [
            ["AgentDeck", "--profile"],
            ["AgentDeck", "--profile", ""],
            ["AgentDeck", "--profile", "   "],
            ["AgentDeck", "--profile", "--project", "/tmp/demo"],
            ["AgentDeck", "--profile", "/tmp/a", "--profile", "/tmp/b"],
            ["AgentDeck", "--project", "/tmp/a", "--project", "/tmp/b"],
            ["AgentDeck", "--made90-doctor", "--profile", "/tmp/a"],
            ["AgentDeck", "--list-hid", "--profile", "/tmp/a"],
            ["AgentDeck", "--made90-ambient-check", "--profile", "/tmp/a"],
            // Zero test-scenario injection or mock-host entry points in release CLI:
            ["AgentDeck", "--scenario", "waiting.json"],
            ["AgentDeck", "--mock-host"],
            ["AgentDeck", "--mock-monitor"],
            ["AgentDeck", "--fixture", "/tmp/fixture.json"],
            ["AgentDeck", "--inject-session", "codex:1"],
            ["AgentDeck", "--fake-t3"],
            ["AgentDeck", "--test-mode"]
        ]

        for argv in invalidInvocations {
            if case .invalidUsage = AgentDeckCLI.parseAction(arguments: argv) {
                // Expected rejection without launching NSApplication.
            } else {
                XCTFail("Expected .invalidUsage for arguments: \(argv)")
            }
        }
    }

    // MARK: - Seam 2: Profile Preparation, Socket Resolution & Persistent Recovery

    @MainActor
    func testProfileIsolatesPreferencesReadStateDefaultsAndSocketAndRecoversAcrossRestart() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ad-slice2-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Deeply nested profile directory (> 110 bytes) forces Darwin 104-byte socket fallback under /tmp.
        let deepProfile = root
            .appendingPathComponent("very-long-profile-segment-one-abcdefghijklmnopqrstuvwxyz", isDirectory: true)
            .appendingPathComponent("very-long-profile-segment-two-0123456789abcdef", isDirectory: true)

        let standardAppearanceBefore = UserDefaults.standard.object(forKey: "agentdeck.appearance")
        defer {
            if let standardAppearanceBefore {
                UserDefaults.standard.set(standardAppearanceBefore, forKey: "agentdeck.appearance")
            } else {
                UserDefaults.standard.removeObject(forKey: "agentdeck.appearance")
            }
        }
        UserDefaults.standard.set("light", forKey: "agentdeck.appearance")

        // Run 1: prepare profile, persist preferences, read-state, and appearance defaults.
        let run1 = try IsolatedProfileSession.prepare(
            profileDirectory: deepProfile,
            projectPath: "/tmp/project-alpha",
            bundleURL: URL(fileURLWithPath: "/Applications/Candidate/AgentDeck.app", isDirectory: true),
            executableURL: URL(fileURLWithPath: "/Applications/Candidate/AgentDeck.app/Contents/MacOS/AgentDeck"),
            environment: [:]
        )
        defer { _ = run1.cleanup() }

        XCTAssertGreaterThan(deepProfile.path.utf8.count, 104, "Test precondition: profile path exceeds Darwin sun_path limit")
        XCTAssertLessThan(run1.socketPath.utf8.count, 104, "Resolved socket path must respect Darwin 104-byte limit")
        let socketParent = URL(fileURLWithPath: run1.socketPath).deletingLastPathComponent().path
        let socketParentAttrs = try fm.attributesOfItem(atPath: socketParent)
        let posixPermissions = (socketParentAttrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(posixPermissions.map { $0 & 0o777 }, 0o700, "Socket parent directory must have exact 0700 mode for transport/endpoint.js")
        XCTAssertTrue(fm.fileExists(atPath: run1.instanceFileURL.path))
        XCTAssertEqual(run1.identity.bundlePath, "/Applications/Candidate/AgentDeck.app")
        XCTAssertEqual(run1.identity.projectPath, "/tmp/project-alpha")
        XCTAssertEqual(run1.identity.socketPath, run1.socketPath)
        XCTAssertEqual(run1.preferencesURL.deletingLastPathComponent().standardizedFileURL, deepProfile.resolvingSymlinksInPath().standardizedFileURL)
        XCTAssertEqual(run1.readStateURL.lastPathComponent, "preferences.read-state.json")

        // Write preferences inside profile
        let prefStore1 = run1.makePreferenceStore(writeMode: .synchronous)
        var prefs1 = prefStore1.load(defaultProject: "/tmp/project-alpha").value
        prefs1 = try prefStore1.apply(.openWindowOnLaunch(false), to: prefs1)
        prefs1 = try prefStore1.apply(.menuBarIconEnabled(false), to: prefs1)

        // Write read-state inside profile
        let readStore1 = FileSessionReadStateStore(preferencesURL: run1.preferencesURL)
        let savedWatermark = SessionStateWatermark(
            state: .finished,
            stateSince: "2027-01-01T00:00:00Z",
            turnGeneration: 2
        )
        try readStore1.save(["codex:sess-recovery-1": savedWatermark])

        // Write appearance into profile UserDefaults without touching UserDefaults.standard
        run1.userDefaults.set("dark", forKey: "agentdeck.appearance")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "agentdeck.appearance"), "light")

        let suiteName1 = run1.identity.userDefaultsSuiteName
        let cleanupReport = run1.cleanup()
        XCTAssertEqual(cleanupReport.status, .cleaned)
        XCTAssertEqual(cleanupReport.removedUserDefaultsSuite, suiteName1)
        XCTAssertFalse(fm.fileExists(atPath: socketParent), "Fallback /tmp socket directory created by run1 must be cleaned up")
        XCTAssertFalse(fm.fileExists(atPath: run1.instanceFileURL.path), "instance.json must be removed on clean exit")
        XCTAssertTrue(fm.fileExists(atPath: run1.preferencesURL.path), "preferences.json must survive exit for reload")
        XCTAssertTrue(fm.fileExists(atPath: run1.readStateURL.path), "preferences.read-state.json must survive exit for reload")
        XCTAssertTrue(fm.fileExists(atPath: run1.defaultsFileURL.path), "defaults.plist must survive exit for reload")
        XCTAssertTrue(
            (UserDefaults.standard.persistentDomain(forName: suiteName1) ?? [:]).isEmpty,
            "Ephemeral suite domain must have no remaining keys after cleanup"
        )
        let suitePlistPath = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName1).plist").path
        XCTAssertFalse(fm.fileExists(atPath: suitePlistPath), "Ephemeral suite plist must not linger in ~/Library/Preferences")

        // Run 2: reopen the exact same profile directory and verify full data recovery
        let run2 = try IsolatedProfileSession.prepare(
            profileDirectory: deepProfile,
            projectPath: "/tmp/project-alpha",
            bundleURL: URL(fileURLWithPath: "/Applications/Candidate/AgentDeck.app", isDirectory: true),
            executableURL: URL(fileURLWithPath: "/Applications/Candidate/AgentDeck.app/Contents/MacOS/AgentDeck"),
            environment: [:]
        )
        defer { _ = run2.cleanup() }

        XCTAssertNotEqual(run2.identity.runID, run1.identity.runID)
        XCTAssertNotEqual(run2.socketPath, run1.socketPath, "Each run allocates a fresh per-run socket path")
        let loadedPrefs2 = run2.makePreferenceStore(writeMode: .synchronous).load(defaultProject: nil).value
        XCTAssertFalse(loadedPrefs2.openWindowOnLaunch)
        XCTAssertFalse(loadedPrefs2.menuBarIconEnabled)

        let loadedReadState2 = FileSessionReadStateStore(preferencesURL: run2.preferencesURL).load()
        XCTAssertEqual(loadedReadState2["codex:sess-recovery-1"], savedWatermark)
        XCTAssertEqual(run2.userDefaults.string(forKey: "agentdeck.appearance"), "dark")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "agentdeck.appearance"), "light")
    }

    func testProfileRejectsRegularFileProfilePathAndInvalidSocketOverridesWithoutDestroyingPreExistingFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ad-invalid-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Existing regular file passed as --profile
        let regularFile = root.appendingPathComponent("existing-file.txt")
        let originalData = Data("do-not-touch".utf8)
        try originalData.write(to: regularFile)

        XCTAssertThrowsError(try IsolatedProfileSession.prepare(profileDirectory: regularFile, environment: [:])) { error in
            guard case ProfileIsolationError.invalidProfileDirectory = error else {
                return XCTFail("Expected invalidProfileDirectory, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: regularFile), originalData, "Pre-existing regular file must remain intact")

        // 2. Socket override >= 104 bytes is rejected
        let validProfile = root.appendingPathComponent("valid-profile", isDirectory: true)
        let tooLongSocket = "/tmp/" + String(repeating: "a", count: 100) + "/ingest.sock"
        XCTAssertThrowsError(try IsolatedProfileSession.prepare(
            profileDirectory: validProfile,
            environment: ["AGENT_MONITOR_SOCKET": tooLongSocket]
        )) { error in
            guard case ProfileIsolationError.invalidSocketPath = error else {
                return XCTFail("Expected invalidSocketPath for >=104 byte socket, got \(error)")
            }
        }

        // 3. Socket override whose existing parent has 0755 permissions is rejected without mutating it
        let openParent = URL(fileURLWithPath: "/tmp/ad-open-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: openParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: openParent.path)
        defer { try? fm.removeItem(at: openParent) }

        XCTAssertThrowsError(try IsolatedProfileSession.prepare(
            profileDirectory: validProfile,
            environment: ["AGENT_MONITOR_SOCKET": openParent.appendingPathComponent("ingest.sock").path]
        )) { error in
            guard case ProfileIsolationError.invalidSocketPath = error else {
                return XCTFail("Expected invalidSocketPath for non-0700 parent, got \(error)")
            }
        }
        let attrsAfter = try fm.attributesOfItem(atPath: openParent.path)
        XCTAssertEqual(((attrsAfter[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777, 0o755)
    }

    // MARK: - Seam 3: Concurrent Isolated Profiles with Identical Session IDs & 5-Tuple Identity Verification

    @MainActor
    func testTwoConcurrentIsolatedProfilesWithIdenticalSessionIDsNeverCrossContaminateAndVerifyFiveTupleIdentity() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ad-slice3-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let sharedWorkspace = root.appendingPathComponent("shared-workspace", isDirectory: true)
        try fm.createDirectory(at: sharedWorkspace, withIntermediateDirectories: true)
        let profileDirA = root.appendingPathComponent("profile-a", isDirectory: true)
        let profileDirB = root.appendingPathComponent("profile-b", isDirectory: true)

        let bundleA = URL(fileURLWithPath: "/Applications/CandidateA/AgentDeck.app", isDirectory: true)
        let execA = bundleA.appendingPathComponent("Contents/MacOS/AgentDeck")
        let bundleB = URL(fileURLWithPath: "/Applications/CandidateB/AgentDeck.app", isDirectory: true)
        let execB = bundleB.appendingPathComponent("Contents/MacOS/AgentDeck")

        let pidA: Int32 = 41_001
        let pidB: Int32 = 41_002
        let fakeInspector = ProfileProcessInspector(
            isProcessAlive: { pid in pid == pidA || pid == pidB },
            executablePathForPID: { pid in
                if pid == pidA { return execA.path }
                if pid == pidB { return execB.path }
                return nil
            },
            processStartTimestamp: { pid in
                if pid == pidA { return 1_700_000_100 }
                if pid == pidB { return 1_700_000_200 }
                return nil
            },
            terminateProcess: { _ in }
        )

        let sessionA = try IsolatedProfileSession.prepare(
            profileDirectory: profileDirA,
            projectPath: sharedWorkspace.path,
            bundleURL: bundleA,
            executableURL: execA,
            environment: [:],
            currentPID: pidA,
            runID: "run-alpha-0001",
            processInspector: fakeInspector
        )
        defer { _ = sessionA.cleanup() }

        let sessionB = try IsolatedProfileSession.prepare(
            profileDirectory: profileDirB,
            projectPath: sharedWorkspace.path,
            bundleURL: bundleB,
            executableURL: execB,
            environment: [:],
            currentPID: pidB,
            runID: "run-beta-0002",
            processInspector: fakeInspector
        )
        defer { _ = sessionB.cleanup() }

        XCTAssertNotEqual(sessionA.socketPath, sessionB.socketPath)

        // Attempting to hijack profileDirA while pidA is actively running must be rejected.
        XCTAssertThrowsError(try IsolatedProfileSession.prepare(
            profileDirectory: profileDirA,
            projectPath: sharedWorkspace.path,
            bundleURL: bundleB,
            executableURL: execB,
            environment: [:],
            currentPID: pidB,
            runID: "run-hijack-0003",
            processInspector: fakeInspector
        )) { error in
            guard case ProfileIsolationError.profileAlreadyInUse(let active) = error else {
                return XCTFail("Expected profileAlreadyInUse, got \(error)")
            }
            XCTAssertEqual(active.runID, "run-alpha-0001")
            XCTAssertEqual(active.pid, pidA)
        }

        // Launch two real agent-monitor daemons on their isolated sockets.
        let runtimeA = sessionA.makeMonitorRuntime(probeLoginShellPath: false)
        let runtimeB = sessionB.makeMonitorRuntime(probeLoginShellPath: false)
        let monitorA = runtimeA.makeMonitorService(options: sessionA.makeMonitorOptions(
            watchedHarnesses: [],
            scanIntervalMilliseconds: 500,
            enableT3AcpScan: false
        ))
        let monitorB = runtimeB.makeMonitorService(options: sessionB.makeMonitorOptions(
            watchedHarnesses: [],
            scanIntervalMilliseconds: 500,
            enableT3AcpScan: false
        ))

        let storeA = DeckStore(
            monitor: monitorA,
            t3Host: .noop(),
            persistence: sessionA.makePreferenceStore(writeMode: .synchronous),
            defaultProject: sharedWorkspace.path,
            hostResolver: HostResolver(t3Host: .noop()),
            hostRouter: HostRouter(t3Host: .noop()),
            harnessCatalog: runtimeA.harnessCatalog,
            made90PresenceProbe: .constant(false)
        )
        let storeB = DeckStore(
            monitor: monitorB,
            t3Host: .noop(),
            persistence: sessionB.makePreferenceStore(writeMode: .synchronous),
            defaultProject: sharedWorkspace.path,
            hostResolver: HostResolver(t3Host: .noop()),
            hostRouter: HostRouter(t3Host: .noop()),
            harnessCatalog: runtimeB.harnessCatalog,
            made90PresenceProbe: .constant(false)
        )
        defer {
            storeA.stopMonitoring(synchronously: true)
            storeB.stopMonitoring(synchronously: true)
        }

        storeA.startMonitoring()
        storeB.startMonitoring()

        try await waitUntil(timeoutSeconds: 8) {
            fm.fileExists(atPath: sessionA.socketPath) && fm.fileExists(atPath: sessionB.socketPath)
        }

        // Deliberately send the EXACT SAME session ID and workspace cwd to both isolated instances.
        let sharedSessionID = "codex:shared-collision-001"
        try sendWireSnapshot(
            toSocketPath: sessionA.socketPath,
            instanceID: sharedSessionID,
            primaryState: "waiting_input",
            title: "Instance A Task",
            cwd: sharedWorkspace.path
        )
        try sendWireSnapshot(
            toSocketPath: sessionB.socketPath,
            instanceID: sharedSessionID,
            primaryState: "working",
            title: "Instance B Task",
            cwd: sharedWorkspace.path
        )
        try await waitUntil(timeoutSeconds: 5) {
            storeA.sessions.first(where: { $0.sessionId == sharedSessionID })?.displayState == .waitingInput
                && storeB.sessions.first(where: { $0.sessionId == sharedSessionID })?.displayState == .working
        }
        try sendWireSnapshot(
            toSocketPath: sessionB.socketPath,
            instanceID: sharedSessionID,
            primaryState: "finished",
            reason: "turn_completed",
            title: "Instance B Task",
            cwd: sharedWorkspace.path
        )

        try await waitUntil(timeoutSeconds: 5) {
            storeA.sessions.first(where: { $0.sessionId == sharedSessionID })?.displayState == .waitingInput
                && storeB.sessions.first(where: { $0.sessionId == sharedSessionID })?.displayState == .finished
        }

        let observedA = try XCTUnwrap(storeA.sessions.first(where: { $0.sessionId == sharedSessionID }))
        let observedB = try XCTUnwrap(storeB.sessions.first(where: { $0.sessionId == sharedSessionID }))
        XCTAssertEqual(observedA.title, "Instance A Task")
        XCTAssertEqual(observedA.displayState, .waitingInput)
        XCTAssertEqual(observedB.title, "Instance B Task")
        XCTAssertEqual(observedB.displayState, .finished)

        // Acknowledge finished session in Instance B -> must NOT leak into Instance A's read-state.
        storeB.acknowledgeSession(observedB)
        try await waitUntil(timeoutSeconds: 3) {
            FileSessionReadStateStore(preferencesURL: sessionB.preferencesURL).load()[observedB.id] != nil
        }
        let readStateA = FileSessionReadStateStore(preferencesURL: sessionA.preferencesURL).load()
        let readStateB = FileSessionReadStateStore(preferencesURL: sessionB.preferencesURL).load()
        XCTAssertNil(readStateA[observedA.id], "Instance A read-state must remain untouched by Instance B")
        XCTAssertNotNil(readStateB[observedB.id], "Instance B read-state must persist its own acknowledgement")

        // Verify 5-tuple identity check (bundle, process, project, session, runID).
        let validClaimA = ProfileInstanceClaim(
            bundlePath: bundleA.path,
            pid: pidA,
            projectPath: sharedWorkspace.path,
            sessionID: sharedSessionID,
            runID: "run-alpha-0001"
        )
        XCTAssertEqual(
            ProfileIdentityVerifier.verify(
                identity: sessionA.identity,
                claim: validClaimA,
                observedSessions: storeA.sessions,
                processInspector: fakeInspector
            ),
            .verified
        )

        // Same macOS account, same workspace cwd, and same sessionID must NOT allow taking over Instance B.
        let crossClaimResult = ProfileIdentityVerifier.verify(
            identity: sessionB.identity,
            claim: validClaimA,
            observedSessions: storeB.sessions,
            processInspector: fakeInspector
        )
        guard case .rejected(let mismatches) = crossClaimResult else {
            return XCTFail("Expected cross-instance claim to be rejected even with identical cwd & sessionID")
        }
        XCTAssertTrue(mismatches.contains(.bundleMismatch(expected: bundleA.path, actual: bundleB.path)))
        XCTAssertTrue(mismatches.contains(.processMismatch(expectedPID: pidA, actualPID: pidB, liveExecutablePath: execB.path)))
        XCTAssertTrue(mismatches.contains(.runIDMismatch(expected: "run-alpha-0001", actual: "run-beta-0002")))

        // Mismatched project or missing sessionID also rejected.
        let wrongProjectClaim = ProfileInstanceClaim(
            bundlePath: bundleA.path,
            pid: pidA,
            projectPath: "/tmp/some-other-project",
            sessionID: "codex:nonexistent",
            runID: "run-alpha-0001"
        )
        if case .rejected(let projectMismatches) = ProfileIdentityVerifier.verify(
            identity: sessionA.identity,
            claim: wrongProjectClaim,
            observedSessions: storeA.sessions,
            processInspector: fakeInspector
        ) {
            XCTAssertTrue(projectMismatches.contains(where: {
                if case .projectMismatch = $0 { return true }
                return false
            }))
            XCTAssertTrue(projectMismatches.contains(where: {
                if case .sessionMismatch = $0 { return true }
                return false
            }))
        } else {
            XCTFail("Expected wrong project & session claim to be rejected")
        }
    }

    // MARK: - Seam 4: Scoped Cleanup, Pre-Existing Preservation & Ambiguous Identity Refusal

    func testCleanupPreservesPreExistingFilesAndReapsOnlyRunOwnedProcessAndTempResources() throws {
        let fm = FileManager.default
        // Short root under /tmp so socket is allocated inside `<profileDir>/run/<token>/ingest.sock`.
        let shortRoot = URL(fileURLWithPath: "/tmp/ad-s4-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try fm.createDirectory(at: shortRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: shortRoot) }

        let preExistingFile = shortRoot.appendingPathComponent("user-notes.txt")
        try Data("preexisting-content".utf8).write(to: preExistingFile)

        let preExistingRunDir = shortRoot.appendingPathComponent("run", isDirectory: true)
        try fm.createDirectory(at: preExistingRunDir, withIntermediateDirectories: true)
        let preExistingRunFile = preExistingRunDir.appendingPathComponent("existing.log")
        try Data("do-not-delete".utf8).write(to: preExistingRunFile)

        // Launch a real short-lived child process to verify interruption/cleanup reaping.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        let childPID = child.processIdentifier
        defer {
            if child.isRunning { child.terminate() }
        }

        let session = try IsolatedProfileSession.prepare(
            profileDirectory: shortRoot,
            projectPath: "/tmp/proj-s4",
            environment: [:]
        )
        session.recordMonitorChildPID(childPID, executablePath: "/bin/sleep")

        // Create a dummy file at socketPath to simulate a live socket file left behind on abrupt interruption.
        try Data().write(to: URL(fileURLWithPath: session.socketPath))
        let runTempDir = URL(fileURLWithPath: session.socketPath).deletingLastPathComponent()
        XCTAssertTrue(fm.fileExists(atPath: runTempDir.path))
        XCTAssertTrue(Darwin.kill(childPID, 0) == 0, "Child process must be alive before cleanup")

        let report = session.cleanup()
        XCTAssertEqual(report.status, .cleaned)
        XCTAssertEqual(report.terminatedChildPID, childPID)
        child.waitUntilExit()
        XCTAssertFalse(child.isRunning, "Run-owned child process must be terminated on cleanup")

        // Run-created resources are gone:
        XCTAssertFalse(fm.fileExists(atPath: session.socketPath))
        XCTAssertFalse(fm.fileExists(atPath: runTempDir.path))
        XCTAssertFalse(fm.fileExists(atPath: session.instanceFileURL.path))

        // Pre-existing directory and files remain untouched:
        XCTAssertEqual(try Data(contentsOf: preExistingFile), Data("preexisting-content".utf8))
        XCTAssertEqual(try Data(contentsOf: preExistingRunFile), Data("do-not-delete".utf8))
        XCTAssertTrue(fm.fileExists(atPath: preExistingRunDir.path))

        // Idempotent second cleanup call:
        XCTAssertEqual(session.cleanup().status, .alreadyCleaned)
    }

    func testCleanupRefusesAmbiguousOrMismatchedIdentityAndDoesNotTerminateUnrelatedProcesses() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ad-s4-ambig-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        final class KilledTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var pids: [Int32] = []
            func record(_ pid: Int32) { lock.withLock { pids.append(pid) } }
            var killed: [Int32] { lock.withLock { pids } }
        }

        // Case 1: Corrupted instance.json blocks both prepare() and cleanup() without deleting files.
        let corruptedProfile = root.appendingPathComponent("corrupted", isDirectory: true)
        try fm.createDirectory(at: corruptedProfile, withIntermediateDirectories: true)
        let keepFile = corruptedProfile.appendingPathComponent("important.txt")
        try Data("precious".utf8).write(to: keepFile)
        try Data("{not-valid-json".utf8).write(to: corruptedProfile.appendingPathComponent("instance.json"))

        XCTAssertThrowsError(try IsolatedProfileSession.prepare(profileDirectory: corruptedProfile, environment: [:])) { error in
            guard case ProfileIsolationError.ambiguousInstanceIdentity = error else {
                return XCTFail("Expected ambiguousInstanceIdentity, got \(error)")
            }
            XCTAssertFalse((error.localizedDescription).isEmpty)
        }
        XCTAssertEqual(try Data(contentsOf: keepFile), Data("precious".utf8))

        // Case 2: instance.json replaced by another run's identity -> cleanup refuses and leaves files & processes alone.
        let killedTracker = KilledTracker()
        let inspector = ProfileProcessInspector(
            isProcessAlive: { _ in true },
            executablePathForPID: { _ in "/usr/bin/unrelated-app" },
            processStartTimestamp: { _ in 1_700_000_000 },
            terminateProcess: { pid in killedTracker.record(pid) }
        )
        let mismatchProfile = root.appendingPathComponent("mismatch", isDirectory: true)
        let session = try IsolatedProfileSession.prepare(
            profileDirectory: mismatchProfile,
            projectPath: "/tmp/proj",
            currentPID: 55_001,
            runID: "run-original",
            processInspector: inspector
        )
        session.recordMonitorChildPID(55_002, executablePath: "/Applications/AgentDeck.app/Contents/Resources/agent-monitor/runtime/bin/node")
        let socketDir = URL(fileURLWithPath: session.socketPath).deletingLastPathComponent()
        defer { try? fm.removeItem(at: socketDir) }

        // Overwrite instance.json with a different run's identity.
        let foreignIdentity = ProfileInstanceIdentity(
            runID: "run-foreign-999",
            pid: 99_999,
            processStartTimestamp: 1_700_000_500,
            bundlePath: "/Applications/Other/AgentDeck.app",
            executablePath: "/Applications/Other/AgentDeck.app/Contents/MacOS/AgentDeck",
            profileDirectory: session.profileDirectory.path,
            projectPath: "/tmp/other",
            socketPath: "/tmp/other/ingest.sock",
            monitorRuntimeDirectory: session.monitorRuntimeDirectory.path,
            monitorHomeDirectory: session.monitorHomeDirectory.path,
            userDefaultsSuiteName: "org.agentdeck.profile.foreign",
            createdResources: session.identity.createdResources,
            startedAt: Date()
        )
        try foreignIdentity.writeAtomically(to: session.instanceFileURL)

        let refusedReport = session.cleanup()
        guard case .refusedAmbiguousIdentity(let reason) = refusedReport.status else {
            return XCTFail("Expected refusedAmbiguousIdentity, got \(refusedReport.status)")
        }
        XCTAssertTrue(reason.contains("run-original") && reason.contains("run-foreign-999"))
        XCTAssertTrue(killedTracker.killed.isEmpty, "Must not terminate any process when identity is mismatched")
        XCTAssertTrue(fm.fileExists(atPath: session.instanceFileURL.path), "Must not delete foreign instance.json")
        XCTAssertTrue(fm.fileExists(atPath: socketDir.path), "Must not delete directories when identity is ambiguous")

        // Case 3: Even when instance.json matches, if child PID was recycled by an unrelated executable, do NOT kill it.
        try session.identity.writeAtomically(to: session.instanceFileURL)
        let recycledReport = session.cleanup()
        XCTAssertEqual(recycledReport.status, .cleaned)
        XCTAssertNil(recycledReport.terminatedChildPID, "Must not kill recycled PID belonging to /usr/bin/unrelated-app")
        XCTAssertTrue(killedTracker.killed.isEmpty)
    }

    // MARK: - Seam 5: Runtime Suppression Policy & UI Isolation Wiring

    @MainActor
    func testAppLaunchContextSuppressesHardwareHotkeysUpdaterLoginItemsAndUsesIsolatedDefaultsAndHome() async throws {
        // 1. Default mode preserves original behavior
        let defaultContext = try AppLaunchContext.prepare(options: .init())
        XCTAssertFalse(defaultContext.isIsolatedProfile)
        XCTAssertTrue(defaultContext.globalHotkeysEnabled)
        XCTAssertTrue(defaultContext.hardwareLightingEnabled)
        XCTAssertTrue(defaultContext.autoUpdateEnabled)
        XCTAssertTrue(defaultContext.loginItemMutationEnabled)
        XCTAssertTrue(defaultContext.tccResetEnabled)
        XCTAssertEqual(defaultContext.settingsWindowFrameAutosaveName, "AgentDeckSettingsWindow")
        XCTAssertTrue(defaultContext.userDefaults === UserDefaults.standard)
        XCTAssertEqual(defaultContext.homeDirectory, FileManager.default.homeDirectoryForCurrentUser.path)
        XCTAssertNil(defaultContext.profileSession)

        // 2. Isolated profile mode suppresses global contention & hardware while keeping real monitor
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ad-s5-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let profileDir = root.appendingPathComponent("isolated", isDirectory: true)
        let context = try AppLaunchContext.prepare(
            options: .init(projectPath: "/tmp/proj-s5", profileDirectory: profileDir),
            environment: [:]
        )
        defer { _ = context.cleanup() }

        XCTAssertTrue(context.isIsolatedProfile)
        XCTAssertFalse(context.globalHotkeysEnabled)
        XCTAssertFalse(context.hardwareLightingEnabled)
        XCTAssertFalse(context.autoUpdateEnabled)
        XCTAssertFalse(context.loginItemMutationEnabled)
        XCTAssertFalse(context.tccResetEnabled)
        XCTAssertEqual(context.settingsWindowFrameAutosaveName, "")
        XCTAssertFalse(context.userDefaults === UserDefaults.standard)
        XCTAssertTrue(context.makeHotkeyBackend() is NoopHotkeyPlatformBackend)
        XCTAssertEqual(context.made90PresenceProbe.candidateCount(), 0)
        XCTAssertEqual(context.homeDirectory, context.profileSession?.monitorHomeDirectory.path)
        XCTAssertNotEqual(context.homeDirectory, fm.homeDirectoryForCurrentUser.path)

        // Updater is disabled: automatic checks and manual checks never hit network or UserDefaults.standard
        let updater = context.makeUpdater()
        XCTAssertTrue(updater.isDisabled)
        updater.setAutomaticChecksEnabled(true)
        await updater.checkForUpdates(manual: false)
        XCTAssertEqual(updater.state, .idle)
        await updater.checkForUpdates(manual: true)
        if case .failed(let message, let releaseURL) = updater.state {
            XCTAssertTrue(message.contains("独立配置模式"))
            XCTAssertNil(releaseURL)
        } else {
            XCTFail("Expected disabled updater manual check to fail locally with guidance, got \(updater.state)")
        }

        // Permissions monitor refuses TCC reset in profile mode
        let permissions = context.makePermissionsMonitor()
        permissions.resetStaleTCCEntries()
        XCTAssertTrue(permissions.statusNote?.contains("独立配置模式") == true)

        // Monitor service launched from context tracks child PID in instance.json & isolates scanning HOME
        let monitorRuntime = context.makeMonitorRuntime(probeLoginShellPath: false)
        let monitorService = monitorRuntime.makeMonitorService(
            options: context.makeMonitorOptions(
                watchedHarnesses: [.codex],
                scanIntervalMilliseconds: 500,
                enableT3AcpScan: false
            )
        )
        let store = DeckStore(
            monitor: monitorService,
            t3Host: context.makeT3HostAdapter(environment: [:]),
            persistence: context.makePreferenceStore(writeMode: .synchronous),
            defaultProject: context.resolvedProjectPath,
            hostResolver: context.makeHostResolver(t3Host: .noop(), environment: [:]),
            hostRouter: HostRouter(t3Host: .noop()),
            harnessCatalog: monitorRuntime.harnessCatalog,
            made90PresenceProbe: context.made90PresenceProbe
        )
        defer { store.stopMonitoring(synchronously: true) }
        store.startMonitoring()

        try await waitUntil(timeoutSeconds: 8) {
            guard let session = context.profileSession,
                  let onDisk = try? ProfileInstanceIdentity.load(from: session.instanceFileURL) else {
                return false
            }
            return (onDisk.monitorChildPID ?? 0) > 0 && fm.fileExists(atPath: session.socketPath)
        }

        let liveOnDisk = try ProfileInstanceIdentity.load(from: try XCTUnwrap(context.profileSession?.instanceFileURL))
        let recordedChildPID = try XCTUnwrap(liveOnDisk.monitorChildPID)
        XCTAssertGreaterThan(recordedChildPID, 0)
        XCTAssertNotNil(liveOnDisk.monitorChildExecutablePath)
        XCTAssertTrue(store.sessions.isEmpty, "Isolated monitor home must not read personal ~/.codex sessions")

        // Cleanup terminates child if still running and purges temp resources
        store.stopMonitoring(synchronously: true)
        let report = try XCTUnwrap(context.cleanup())
        XCTAssertEqual(report.status, .cleaned)
    }

    @MainActor
    func testUIControllersHonorIsolatedUserDefaultsAndDisableLoginItemsAndFrameAutosave() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ad-s5-ui-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let context = try AppLaunchContext.prepare(
            options: .init(profileDirectory: root.appendingPathComponent("profile", isDirectory: true)),
            environment: [:]
        )
        defer { _ = context.cleanup() }

        let standardFrameKey = "NSWindow Frame AgentDeckSettingsWindow"
        let originalFrameValue = UserDefaults.standard.object(forKey: standardFrameKey)
        UserDefaults.standard.removeObject(forKey: standardFrameKey)
        defer {
            if let originalFrameValue {
                UserDefaults.standard.set(originalFrameValue, forKey: standardFrameKey)
            } else {
                UserDefaults.standard.removeObject(forKey: standardFrameKey)
            }
        }

        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: context.makePreferenceStore(writeMode: .synchronous),
            defaultProject: nil,
            made90PresenceProbe: context.made90PresenceProbe
        )
        let permissions = context.makePermissionsMonitor()
        let updater = context.makeUpdater()
        let hotkeyCenter = HotkeyCenter(store: store, backend: context.makeHotkeyBackend())
        let setupService = context.makeMonitorRuntime(probeLoginShellPath: false).makeSetupService(options: .init(isolateEnvironment: true))
        let harnessOnboarding = HarnessOnboardingController(service: setupService)
        let onboarding = OnboardingCoordinator(store: store, harnesses: harnessOnboarding)

        let settingsController = SettingsWindowController(
            store: store,
            permissions: permissions,
            hotkeyCenter: hotkeyCenter,
            harnessOnboarding: harnessOnboarding,
            updater: updater,
            screenInventory: ScreenInventoryMonitor(),
            userDefaults: context.userDefaults,
            frameAutosaveName: context.settingsWindowFrameAutosaveName,
            loginItemMutationEnabled: context.loginItemMutationEnabled
        )
        settingsController.bindLoginManager(to: onboarding)
        onboarding.loginManager?.setEnabled(true)
        XCTAssertFalse(onboarding.loginManager?.isEnabled ?? true, "Isolated profile must not enable SMAppService login item")
        XCTAssertTrue(onboarding.loginManager?.statusNote?.contains("独立配置模式") == true)
        XCTAssertNil(UserDefaults.standard.object(forKey: standardFrameKey))

        let quickSwitcher = QuickSwitcherPanelController(store: store, userDefaults: context.userDefaults)
        let confirmationPanel = CommandConfirmationPanelController(store: store, userDefaults: context.userDefaults)
        XCTAssertFalse(quickSwitcher.isVisible)
        XCTAssertFalse(confirmationPanel.isVisible)

        let standardAppearanceBefore = UserDefaults.standard.object(forKey: DeckAppearance.storageKey)
        UserDefaults.standard.set(DeckAppearance.light.rawValue, forKey: DeckAppearance.storageKey)
        defer {
            if let standardAppearanceBefore {
                UserDefaults.standard.set(standardAppearanceBefore, forKey: DeckAppearance.storageKey)
            } else {
                UserDefaults.standard.removeObject(forKey: DeckAppearance.storageKey)
            }
        }

        let menuBar = MenuBarController(
            store: store,
            permissions: permissions,
            updater: updater,
            actions: .init(
                openDashboard: {},
                openQuickSwitcher: {},
                inspectSession: { _ in },
                prepareCommand: { _, _ in },
                openSettings: { _, _ in },
                openUpdates: { _ in },
                quit: {}
            ),
            userDefaults: context.userDefaults
        )
        defer { menuBar.shutdown() }

        menuBar.applyAppearance(.dark)
        XCTAssertEqual(context.userDefaults.string(forKey: DeckAppearance.storageKey), DeckAppearance.dark.rawValue)
        XCTAssertEqual(UserDefaults.standard.string(forKey: DeckAppearance.storageKey), DeckAppearance.light.rawValue)
    }

    // MARK: - Test Helpers

    private func sendWireSnapshot(
        toSocketPath path: String,
        instanceID: String,
        primaryState: String,
        reason: String? = nil,
        title: String,
        cwd: String
    ) throws {
        let occurredAt = ISO8601DateFormatter().string(from: Date())
        var payload: [String: Any] = [
            "lifecycle": "alive",
            "primary_state": primaryState,
            "confidence": "authoritative",
            "metadata": [
                "cwd": cwd,
                "title": title
            ]
        ]
        if let reason {
            payload["reason"] = reason
        }
        let frame: [String: Any] = [
            "protocol_version": "1.0",
            "event_id": UUID().uuidString.lowercased(),
            "adapter_id": "test-profile-hook",
            "harness": "codex",
            "source_kind": "hook",
            "occurred_at": occurredAt,
            "type": "state.snapshot",
            "instance_id": instanceID,
            "payload": payload
        ]
        var data = try JSONSerialization.data(withJSONObject: frame)
        data.append(0x0A)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0, "socket() failed")
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        XCTAssertLessThan(pathBytes.count, MemoryLayout.size(ofValue: addr.sun_path))
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, byte) in pathBytes.enumerated() {
                raw[i] = byte
            }
            raw[pathBytes.count] = 0
        }

        let addrLen = socklen_t(MemoryLayout.size(ofValue: addr))
        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        XCTAssertEqual(connectRes, 0, "connect(\(path)) failed: \(String(cString: strerror(errno)))")

        let written = data.withUnsafeBytes { raw in
            Darwin.write(fd, raw.baseAddress, raw.count)
        }
        XCTAssertEqual(written, data.count)
    }

    @MainActor
    private func waitUntil(
        timeoutSeconds: Double,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Timed out after \(timeoutSeconds)s waiting for condition")
    }
}
