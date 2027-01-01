@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import Foundation
import SQLite3
import AgentDeckTestSupport
import XCTest

private extension DeckHarness {
    static let claude = TestHarnessFixtures.claude
    static let codex = TestHarnessFixtures.codex
    static let agy = TestHarnessFixtures.agy
    static let pi = TestHarnessFixtures.pi
    static let dsh = TestHarnessFixtures.dsh
    static let dshDesktop = TestHarnessFixtures.dshDesktop
    static let openclaw = TestHarnessFixtures.openclaw
    static let hermes = TestHarnessFixtures.hermes
}

final class OpenClawGatewayPairingComponentTests: XCTestCase {
    // MARK: - Seam 3A: Opt-In Identity Lifecycle, Pairing Required Guidance in Settings & Onboarding, Zero Token Leakage

    @MainActor
    func testOpenClawGatewayOptInPairingGuidanceSurfacesInSettingsAndOnboardingWithoutTokenLeakage() async throws {
        let secretToken = "TOP_SECRET_OPENCLAW_GATEWAY_TOKEN_888"
        let requestID = "req-deck-approve-88"

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-t28-seam3a-\(UUID().uuidString)", isDirectory: true)
        let fakeHome = sandbox.appendingPathComponent("home", isDirectory: true)
        let fakeBin = sandbox.appendingPathComponent("bin", isDirectory: true)
        let syncedDir = sandbox.appendingPathComponent("synced-monitor", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome.appendingPathComponent(".openclaw"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let openclawCLI = fakeBin.appendingPathComponent("openclaw")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: openclawCLI)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: openclawCLI.path)

        let openclawConfigURL = fakeHome.appendingPathComponent(".openclaw/openclaw.json")
        let observerURL = fakeHome.appendingPathComponent(".agent-monitor/openclaw/gateway-observer.json")
        let statusURL = fakeHome.appendingPathComponent(".agent-monitor/openclaw/gateway-status.json")
        let originalJSON5 = """
        {
          gateway: {
            mode: 'local',
            port: 18789,
            auth: {
              mode: 'token',
              token: '\(secretToken)',
            },
          },
        }
        """ + "\n"
        try Data(originalJSON5.utf8).write(to: openclawConfigURL)

        let realNode = try XCTUnwrap(NodeRuntimeResolver.resolve())
        let setupService = AgentMonitorSetupService(
            configuration: .init(
                runtimeSync: AgentMonitorRuntimeSync(destinationDirectory: syncedDir),
                homeDir: fakeHome.path,
                isolateEnvironment: true,
                pathEnvOverride: fakeBin.path,
                nodeOverride: realNode,
                probeLoginShellPath: false
            )
        )

        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: .unavailable()),
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore()
        )
        let controller = HarnessOnboardingController(service: setupService)
        let coordinator = OnboardingCoordinator(store: store, harnesses: controller)
        await coordinator.prepare { .bundledDefault }

        // 1. Before setup: gateway-observer.json does not exist
        XCTAssertFalse(FileManager.default.fileExists(atPath: observerURL.path))

        // 2. Preview & confirm OpenClaw setup -> creates gateway-observer.json (0600) with Ed25519 identity and zero token
        await controller.previewSetup(for: [.openclaw])
        let confirmation = try XCTUnwrap(controller.activePreviewConfirmation)
        XCTAssertTrue(confirmation.canConfirm)
        XCTAssertEqual(confirmation.plan.files.count, 2)
        XCTAssertTrue(confirmation.plan.files.allSatisfy { $0.content == nil })
        let applied = await controller.confirmActivePreview()
        XCTAssertTrue(applied)
        XCTAssertNil(controller.errorMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: observerURL.path))

        let observerRaw = try String(contentsOf: observerURL, encoding: .utf8)
        XCTAssertFalse(observerRaw.contains(secretToken), "gateway-observer.json must never persist gateway.auth.token")
        let observerAttrs = try FileManager.default.attributesOfItem(atPath: observerURL.path)
        XCTAssertEqual((observerAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // 3. Simulate Gateway WS recording non-secret pairing_required status -> refresh surfaces guidance everywhere
        let statusJSON = """
        {
          "schemaVersion": 1,
          "status": "pairing_required",
          "requestId": "\(requestID)",
          "updatedAt": "2026-12-29T12:15:00.000Z"
        }
        """
        try Data(statusJSON.utf8).write(to: statusURL)
        await controller.refresh()

        let inspectedOC = try XCTUnwrap(controller.report?.harnesses.first { $0.harness == .openclaw })
        XCTAssertEqual(inspectedOC.status, .installed)
        XCTAssertTrue(inspectedOC.needsPairing)
        XCTAssertTrue(
            inspectedOC.manualGuidance.contains { $0.contains("openclaw devices approve \(requestID)") },
            "OpenClaw inspect must surface pairing approval command: \(inspectedOC.manualGuidance)"
        )
        XCTAssertFalse(inspectedOC.manualGuidance.joined(separator: "\n").contains(secretToken))

        // Verify shared HarnessOnboardingProjection carries manualGuidance cleanly
        let projection = store.onboardingSlice.projection
        XCTAssertTrue(projection.hasManualGuidance)
        XCTAssertTrue(projection.needsOnboardingAttention)
        let ocLiveStatus = try XCTUnwrap(projection.status(for: .openclaw))
        XCTAssertTrue(ocLiveStatus.hasManualGuidance)
        XCTAssertTrue(ocLiveStatus.manualGuidance.contains { $0.contains("openclaw devices approve \(requestID)") })
        XCTAssertFalse(ocLiveStatus.manualGuidance.joined(separator: "\n").contains(secretToken))

        // Verify pure presentation models surface openclaw devices approve in empty state, dashboard prompt & row
        let installedOnlyReport = HarnessEnvironmentReport(
            repo: try XCTUnwrap(controller.report?.repo),
            nodePath: realNode.executablePath,
            harnesses: [inspectedOC]
        )
        let pairingOnlyProjection = HarnessOnboardingProjection.build(
            report: installedOnlyReport,
            pendingRestartHarnesses: [],
            sessions: [],
            isMonitorConnected: true,
            harnessCatalog: .bundledDefault
        )
        let emptyPresentation = ColdStartEmptyStatePresentation.make(from: pairingOnlyProjection)
        XCTAssertTrue(
            emptyPresentation.subtitle.contains("openclaw devices approve \(requestID)"),
            "Empty state presentation must surface pairing command: \(emptyPresentation.subtitle)"
        )
        XCTAssertFalse(emptyPresentation.subtitle.contains(secretToken))

        let promptPresentation = try XCTUnwrap(DashboardOnboardingPromptPresentation.make(from: pairingOnlyProjection))
        XCTAssertEqual(promptPresentation.actionTarget, .harnesses)
        XCTAssertTrue(
            promptPresentation.subtitle.contains("openclaw devices approve \(requestID)"),
            "Dashboard prompt must surface pairing command: \(promptPresentation.subtitle)"
        )
        XCTAssertFalse(promptPresentation.subtitle.contains(secretToken))

        let rowPresentation = HarnessRowPresentation.make(
            inspection: inspectedOC,
            liveStatus: ocLiveStatus,
            catalog: .bundledDefault
        )
        XCTAssertTrue(rowPresentation.manualGuidance.contains { $0.contains("openclaw devices approve \(requestID)") })

        // Verify SettingsHarnessesPane offscreen view renders openclaw devices approve guidance with zero secret leakage
        let nav = SettingsNavigationState()
        let settingsHost = OffscreenViewHost(
            rootView: SettingsHarnessesPane(
                store: store,
                navigation: nav,
                harnessOnboarding: controller
            ),
            size: NSSize(width: 720, height: 820)
        )
        defer { settingsHost.teardown() }
        settingsHost.pumpLayout()
        XCTAssertFalse(
            settingsHost.findAccessibilityElements(labelContains: "openclaw devices approve \(requestID)").isEmpty,
            "SettingsHarnessesPane must render pairing approval guidance"
        )
        XCTAssertTrue(
            settingsHost.findAccessibilityElements(labelContains: secretToken).isEmpty,
            "SettingsHarnessesPane must never leak gateway token"
        )

        // Verify OnboardingWelcomeView keeps step .harnesses visible and renders openclaw devices approve guidance
        coordinator.showStep(.harnesses)
        let welcomeHost = OffscreenViewHost(
            rootView: OnboardingWelcomeView(coordinator: coordinator),
            size: DeckWindowLayout.minimumContentSize
        )
        defer { welcomeHost.teardown() }
        welcomeHost.pumpLayout()
        XCTAssertEqual(coordinator.welcomeStep, .harnesses)
        XCTAssertFalse(
            welcomeHost.findAccessibilityElements(labelContains: "openclaw devices approve \(requestID)").isEmpty,
            "OnboardingWelcomeView must render pairing approval guidance"
        )
        XCTAssertTrue(
            welcomeHost.findAccessibilityElements(labelContains: secretToken).isEmpty,
            "OnboardingWelcomeView must never leak gateway token"
        )

        // 4. Uninstall symmetrically removes gateway-observer.json, gateway-status.json, empty openclaw dir, and clears guidance
        await controller.previewUninstall(for: [.openclaw])
        let removed = await controller.confirmActivePreview()
        XCTAssertTrue(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: observerURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: statusURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fakeHome.appendingPathComponent(".agent-monitor/openclaw").path))
        XCTAssertEqual(try String(contentsOf: openclawConfigURL, encoding: .utf8), originalJSON5)
        let postUninstallOC = try XCTUnwrap(controller.report?.harnesses.first { $0.harness == .openclaw })
        XCTAssertEqual(postUninstallOC.status, .notInstalled)
        XCTAssertTrue(postUninstallOC.manualGuidance.isEmpty)
    }

    // MARK: - Seam 3B: Deterministic Multi-Host Jump, Authoritative Approval Attention Queue & Ambiguous Multi-TUI Degradation


    // MARK: - Seam 3C: Live OpenClaw Pairing Refresh, Welcome Step 1 Non-Skip & Live Heartbeat Auto-Clear (F1)




    // MARK: - Helpers

    private static func createCollidingT3StateDB(in dir: URL) throws {
        let dbPath = dir.appendingPathComponent("statev2.sqlite").path
        try SessionMonitorTestSupport.createT3StateV2Fixture(at: dbPath)
        try Data("env-test-openclaw-guard\n".utf8).write(to: dir.appendingPathComponent("environment-id"))

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            throw NSError(domain: "SQLite", code: 1)
        }
        defer { sqlite3_close(db) }

        // Insert real orchestration_v2_projection_* rows whose nativeId collides with both
        // ambiguous OpenClaw session IDs (driver="" matches any flexible harness fallback, plus driver="openclaw").
        let sql = """
        INSERT INTO orchestration_v2_projection_threads VALUES
            ('t3-colliding-1', 'proj-alpha', 'T3 Bait 1', 'claude', NULL, 'pt-collide-1', '2026-12-29T11:00:00Z', '2026-12-29T12:00:00Z', NULL, NULL, '{"worktreePath":"/tmp/oc-ambiguous"}'),
            ('t3-colliding-2', 'proj-alpha', 'T3 Bait 2', 'openclaw', NULL, 'pt-collide-2', '2026-12-29T11:00:00Z', '2026-12-29T12:00:00Z', NULL, NULL, '{"worktreePath":"/tmp/oc-ambiguous"}');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('pt-collide-1', 't3-colliding-1', NULL, 'claude', 'agent:main:ambiguous-nil', 'idle', 1, 1, '2026-12-29T12:00:00Z', '{"nativeThreadRef":{"driver":"","nativeId":"agent:main:ambiguous-nil","strength":"strong"}}', '', NULL),
            ('pt-collide-2', 't3-colliding-2', NULL, 'openclaw', 'agent:main:ambiguous-shared', 'idle', 1, 1, '2026-12-29T12:00:00Z', '{"nativeThreadRef":{"driver":"openclaw","nativeId":"agent:main:ambiguous-shared","strength":"strong"}}', 'openclaw', NULL);
        """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "SQLite", code: 2)
        }
    }

    private static func makeInstance(
        id: String,
        sessionId: String,
        state: DeckState,
        reason: String,
        cwd: String,
        title: String,
        process: MonitorProcessFingerprint?,
        parentInstanceId: String? = nil,
        blockers: [MonitorPendingBlocker] = [],
        updatedAt: String = "2026-12-29T12:00:00Z"
    ) -> MonitorInstanceState {
        MonitorInstanceState(
            instanceId: id,
            sessionId: sessionId,
            harness: .openclaw,
            primaryState: state,
            reason: reason,
            lifecycle: .alive,
            stateSince: updatedAt,
            lastSeenAt: updatedAt,
            turnGeneration: 1,
            pendingBlockers: blockers,
            backgroundTaskCount: 0,
            backgroundTasks: [],
            confidence: "authoritative",
            blindSpots: [],
            participation: "participant",
            parentInstanceId: parentInstanceId,
            groupId: nil,
            memberName: nil,
            role: parentInstanceId == nil ? nil : "subagent",
            forkedFrom: nil,
            parentLost: false,
            process: process,
            metadata: MonitorInstanceMetadata(
                completionRead: nil,
                cwd: cwd,
                workspaceRoot: cwd,
                title: title,
                model: "anthropic/claude-sonnet-4-5",
                harnessVersion: nil
            ),
            toolName: nil,
            activitySummary: nil,
            errorCode: nil,
            errorMessage: nil,
            diagnostics: nil
        )
    }

    private static func makeSingle(
        id: String,
        state: DeckState,
        reason: String,
        cwd: String,
        title: String,
        pid: Int,
        updatedAt: String = "2026-12-29T12:00:00Z"
    ) -> MonitorSessionAggregate {
        makeSingle(
            id: id,
            state: state,
            reason: reason,
            cwd: cwd,
            title: title,
            process: MonitorProcessFingerprint(pid: pid, startedAt: "2026-12-29T11:55:00Z", shared: false),
            updatedAt: updatedAt
        )
    }

    private static func makeSingle(
        id: String,
        state: DeckState,
        reason: String,
        cwd: String,
        title: String,
        process: MonitorProcessFingerprint?,
        updatedAt: String = "2026-12-29T12:00:00Z"
    ) -> MonitorSessionAggregate {
        let inst = makeInstance(
            id: id,
            sessionId: id,
            state: state,
            reason: reason,
            cwd: cwd,
            title: title,
            process: process,
            updatedAt: updatedAt
        )
        return MonitorSessionAggregate(
            sessionId: id,
            harness: .openclaw,
            rootInstanceId: id,
            aggregatedState: state,
            rootState: state,
            rootReason: reason,
            attentionInstances: (state == .waitingInput || state == .error) ? [id] : [],
            updatedAt: updatedAt,
            instances: [inst]
        )
    }
}

private final class GatewayStaticProcessInspector: ProcessInspecting, @unchecked Sendable {
    private let processes: [Int: ProcessEnvironmentSnapshot]
    private let lock = NSLock()
    private var _inspectedPIDs: Set<Int> = []

    var inspectedPIDs: Set<Int> { lock.withLock { _inspectedPIDs } }

    init(processes: [Int: ProcessEnvironmentSnapshot]) {
        self.processes = processes
    }

    func inspectProcess(pid: Int) -> ProcessEnvironmentSnapshot? {
        _ = lock.withLock { _inspectedPIDs.insert(pid) }
        return processes[pid]
    }
}

private final class GatewayFailIfCalledWorkspaceProbe: WorkspaceHostProbing, @unchecked Sendable {
    func resolveHost(forWorkspacePath workspacePath: String) -> DeckHost? {
        XCTFail("OpenClaw exclusiveProcessOnly must never invoke workspaceHostProbe: \(workspacePath)")
        return nil
    }
}

private final class GatewayRecordingHostBackend: HostExecutionBackend, @unchecked Sendable {
    struct CLICall: Equatable, Sendable {
        let executable: String
        let arguments: [String]
    }

    private let lock = NSLock()
    private var _cliCalls: [CLICall] = []
    private var _openedURLs: [URL] = []

    var cliCalls: [CLICall] { lock.withLock { _cliCalls } }
    var openedURLs: [URL] { lock.withLock { _openedURLs } }

    func reset() {
        lock.withLock {
            _cliCalls.removeAll()
            _openedURLs.removeAll()
        }
    }

    func resolveExecutable(named name: String, candidates: [String]) -> String? {
        "/usr/local/bin/\(name)"
    }

    func runCLI(
        executable: String,
        arguments: [String],
        environmentOverrides: [String: String],
        timeout: TimeInterval
    ) async throws -> HostCommandResult {
        lock.withLock {
            _cliCalls.append(CLICall(executable: executable, arguments: arguments))
        }
        if executable.hasSuffix("/tmux"), arguments.contains("display-message") {
            return HostCommandResult(exitCode: 0, stdout: "main\t@1\n", stderr: "")
        }
        if executable.hasSuffix("/tmux"), arguments.contains("list-clients") {
            return HostCommandResult(exitCode: 0, stdout: "/dev/ttys001\tmain\t5099\n", stderr: "")
        }
        return HostCommandResult(exitCode: 0, stdout: "", stderr: "")
    }

    @MainActor
    func openURL(_ url: URL, applicationBundleIdentifier: String?) async -> Bool {
        lock.withLock { _openedURLs.append(url) }
        return true
    }

    @MainActor
    func activateApplication(bundleIdentifier: String) async -> Bool {
        true
    }

    @MainActor
    func activateApplication(pid: Int) async -> Bool {
        true
    }
}

private final class LiveGuidanceStubSetupService: AgentMonitorSetupServing, @unchecked Sendable {
    private let lock = NSLock()
    private var _harnesses: [HarnessInspection]
    private var _inspectCount = 0

    init(initialHarnesses: [HarnessInspection]) {
        self._harnesses = initialHarnesses
    }

    var inspectCount: Int {
        lock.withLock { _inspectCount }
    }

    func setHarnesses(_ harnesses: [HarnessInspection]) {
        lock.withLock { _harnesses = harnesses }
    }

    func inspect(harnesses: [DeckHarness]) async throws -> HarnessEnvironmentReport {
        let current = lock.withLock {
            _inspectCount += 1
            return _harnesses
        }
        return HarnessEnvironmentReport(
            repo: .init(status: "ready", repoDir: "/tmp/repo", hasNodeModules: true, hasValidators: true),
            nodePath: "/usr/local/bin/node",
            harnesses: current
        )
    }

    func planSetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan {
        HarnessOperationPlan(
            operation: "setup", homeDir: "/tmp", repoDir: "/tmp/repo", backupDir: "/tmp/backup",
            files: [], hasChanges: false, needsBackup: false, hasConflicts: false, hasErrors: false
        )
    }

    func applySetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
        HarnessApplyOutcome(
            plan: try await planSetup(harnesses: harnesses, sync: sync),
            applied: .init(operation: "setup", dryRun: false),
            inspection: try await inspect(harnesses: harnesses)
        )
    }

    func planUninstall(harnesses: [DeckHarness]) async throws -> HarnessOperationPlan {
        HarnessOperationPlan(
            operation: "uninstall", homeDir: "/tmp", repoDir: "/tmp/repo", backupDir: "/tmp/backup",
            files: [], hasChanges: false, needsBackup: false, hasConflicts: false, hasErrors: false
        )
    }

    func applyUninstall(harnesses: [DeckHarness]) async throws -> HarnessApplyOutcome {
        HarnessApplyOutcome(
            plan: try await planUninstall(harnesses: harnesses),
            applied: .init(operation: "uninstall", dryRun: false),
            inspection: try await inspect(harnesses: harnesses)
        )
    }

    func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
        try await applySetup(harnesses: confirmation.targetHarnesses, sync: false)
    }
}
