@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import Combine
import Foundation
import QuartzCore
import SQLite3
import SwiftUI
import XCTest

// MARK: - Shared Snapshot, Temp Directory & SQLite Helpers (#82)

package enum SessionMonitorTestSupport {
    @MainActor
    package static func waitUntil(
        timeout: Duration = .seconds(2),
        pollInterval: Duration = .milliseconds(10),
        condition: @MainActor () -> Bool
    ) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: pollInterval)
        }
    }

    package static func makeTemporaryDirectory(
        prefix: String = "agentdeck-test",
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    package static func aggregate(
        id: String,
        harness: DeckHarness,
        state: DeckState,
        lifecycle: MonitorLifecycle = .alive,
        reason: String? = nil,
        cwd: String,
        workspaceRoot: String? = nil,
        title: String,
        updatedAt: String = "2026-12-21T07:00:00.000Z",
        turnGeneration: Int = 1,
        blockerSummary: String? = nil,
        errorMessage: String? = nil
    ) -> MonitorSessionAggregate {
        let resolvedReason = reason ?? (state == .finished ? "turn_completed" : "running")
        let blockers: [MonitorPendingBlocker] = blockerSummary.map {
            [MonitorPendingBlocker(blockerId: "blk-\(id)", kind: "permission_approval", summary: $0, toolName: "Bash")]
        } ?? []
        let inst = MonitorInstanceState(
            instanceId: id,
            sessionId: id,
            harness: harness,
            primaryState: state,
            reason: resolvedReason,
            lifecycle: lifecycle,
            stateSince: updatedAt,
            lastSeenAt: updatedAt,
            turnGeneration: turnGeneration,
            pendingBlockers: blockers,
            metadata: MonitorInstanceMetadata(
                cwd: cwd,
                workspaceRoot: workspaceRoot,
                title: title,
                model: "test-model"
            ),
            errorMessage: errorMessage
        )
        return MonitorSessionAggregate(
            sessionId: id,
            harness: harness,
            rootInstanceId: id,
            aggregatedState: state,
            rootState: state,
            rootReason: resolvedReason,
            updatedAt: updatedAt,
            instances: [inst]
        )
    }

    package static func createT3StateV2Fixture(at path: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
            XCTFail("Failed to create T3 SQLite fixture")
            return
        }
        defer { sqlite3_close(db) }

        let sql = """
        CREATE TABLE projection_projects (
            project_id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            workspace_root TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            deleted_at TEXT,
            archived_at TEXT,
            tracked_folders_json TEXT NOT NULL DEFAULT '[]'
        );
        CREATE TABLE orchestration_v2_projection_threads (
            thread_id TEXT PRIMARY KEY,
            project_id TEXT NOT NULL,
            title TEXT NOT NULL,
            default_provider TEXT NOT NULL,
            provider_instance_id TEXT,
            active_provider_thread_id TEXT,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            archived_at TEXT,
            deleted_at TEXT,
            payload_json TEXT NOT NULL
        );
        CREATE TABLE orchestration_v2_projection_provider_threads (
            provider_thread_id TEXT PRIMARY KEY,
            thread_id TEXT,
            owner_node_id TEXT,
            provider TEXT NOT NULL,
            provider_session_id TEXT,
            status TEXT NOT NULL,
            first_run_ordinal INTEGER,
            last_run_ordinal INTEGER,
            updated_at TEXT NOT NULL,
            payload_json TEXT NOT NULL,
            driver TEXT,
            provider_instance_id TEXT
        );

        INSERT INTO projection_projects VALUES
            ('proj-alpha', 'Alpha', '/tmp/alpha', '2026-12-21T06:00:00Z', NULL, NULL, '[]');

        INSERT INTO orchestration_v2_projection_threads VALUES
            ('t3-top-claude', 'proj-alpha', 'Claude Top Thread', 'claude', NULL, 'pt-1', '2026-12-21T05:00:00Z', '2026-12-21T06:50:00Z', NULL, NULL, '{"worktreePath":null}'),
            ('t3-root-agy', 'proj-alpha', 'AGY Root Thread', 'agy', NULL, 'pt-2', '2026-12-21T05:00:00Z', '2026-12-21T06:55:00Z', NULL, NULL, '{"worktreePath":"/tmp/alpha-wt"}'),
            ('thread:subagent:child-1', 'proj-alpha', 'AGY Subagent', 'agy', NULL, 'pt-3', '2026-12-21T06:00:00Z', '2026-12-21T06:56:00Z', NULL, NULL, '{"lineage":{"relationshipToParent":"subagent","parentThreadId":"t3-root-agy","rootThreadId":"t3-root-agy"}}'),
            ('t3-codex-persisted', 'proj-alpha', 'Codex Persisted', 'codex', NULL, 'pt-4', '2026-12-21T05:00:00Z', '2026-12-21T06:40:00Z', NULL, NULL, '{}'),
            ('t3-codex-archived', 'proj-alpha', 'Codex Archived', 'codex', NULL, 'pt-5', '2026-12-21T05:00:00Z', '2026-12-21T06:30:00Z', '2026-12-21T06:35:00Z', NULL, '{}');

        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('pt-old', 't3-codex-archived', NULL, 'claude', NULL, 'completed', 1, 1, '2026-12-21T05:10:00Z', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"native-claude-top","strength":"strong"}}', 'claudeAgent', NULL),
            ('pt-1', 't3-top-claude', NULL, 'claude', NULL, 'idle', 2, 2, '2026-12-21T06:50:00Z', '{"nativeThreadRef":{"driver":"claudeAgent","nativeId":"native-claude-top","strength":"strong"}}', 'claudeAgent', NULL),
            ('pt-3', 'thread:subagent:child-1', NULL, 'antigravity', NULL, 'completed', 1, 1, '2026-12-21T06:56:00Z', '{"nativeThreadRef":{"driver":"antigravity","nativeId":"native-agy-child","strength":"strong"}}', 'antigravity', NULL),
            ('pt-4', 't3-codex-persisted', NULL, 'codex', NULL, 'idle', 1, 1, '2026-12-21T06:40:00Z', '{"nativeThreadRef":{"driver":"codex","nativeId":"native-codex-ended-active","strength":"strong"}}', 'codex', NULL),
            ('pt-5', 't3-codex-archived', NULL, 'codex', NULL, 'completed', 1, 1, '2026-12-21T06:30:00Z', '{"nativeThreadRef":{"driver":"codex","nativeId":"native-codex-ended-archived","strength":"strong"}}', 'codex', NULL);
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown sqlite error"
            sqlite3_free(errMsg)
            XCTFail("Failed to populate T3 SQLite fixture: \(msg)")
        }
    }
}

// MARK: - Virtual Clock

@MainActor
package final class SessionMonitorReminderClock: ReminderClock {
    private var alarms: [UUID: (Date, @MainActor @Sendable () -> Void)] = [:]
    package var now = Date(timeIntervalSince1970: 1_797_836_400) { // 2026-12-21 07:00 UTC
        didSet {
            for (id, alarm) in alarms where alarm.0 <= now {
                alarms.removeValue(forKey: id)
                alarm.1()
            }
        }
    }

    package private(set) var elapsed = Duration.zero
    private var timers: [UUID: (Duration, @MainActor @Sendable () -> Void)] = [:]

    package init() {}

    /// Advancing time moves both monotonic and wall clocks together.
    /// Setting `now` directly simulates wall-clock adjustments.
    package func advance(by seconds: TimeInterval) {
        elapsed += .seconds(seconds)
        now.addTimeInterval(seconds)
        for (id, timer) in timers where timer.0 <= elapsed {
            timers.removeValue(forKey: id)
            timer.1()
        }
    }

    package func schedule(
        after duration: Duration,
        _ action: @escaping @MainActor @Sendable () -> Void
    ) -> AnyCancellable {
        let id = UUID()
        timers[id] = (elapsed + duration, action)
        return AnyCancellable { [weak self] in self?.timers[id] = nil }
    }

    package func schedule(
        at date: Date,
        _ action: @escaping @MainActor @Sendable () -> Void
    ) -> AnyCancellable {
        let id = UUID()
        alarms[id] = (date, action)
        return AnyCancellable { [weak self] in self?.alarms[id] = nil }
    }

    package func mediaTimeSource() -> () -> CFTimeInterval {
        let start = CACurrentMediaTime() + 60
        return { start + self.elapsed / .seconds(1) }
    }
}

// MARK: - Host Resolver, Router & Execution Backend Doubles

package struct SessionMonitorMapHostResolver: SessionHostResolving, Sendable {
    package let hosts: [String: DeckHost]

    package init(hosts: [String: DeckHost]) {
        self.hosts = hosts
    }

    package func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
        ResolvedSnapshotHosts(hostsBySessionID: hosts)
    }
}

@MainActor
package final class SessionMonitorSilentHostRouter: HostRouting {
    package struct OpenedWorkspace: Equatable {
        package let path: String
        package let host: DeckHostKind

        package init(path: String, host: DeckHostKind) {
            self.path = path
            self.host = host
        }
    }

    package private(set) var jumpedSessionIDs: [String] = []
    package private(set) var jumpedT3ThreadIDs: [String] = []
    package private(set) var openedWorkspaces: [OpenedWorkspace] = []
    package var jumpResult: ((DeckSession) async -> HostJumpOutcome)?

    package init() {}

    package func jump(to session: DeckSession, t3Enabled: Bool) async -> HostJumpOutcome {
        guard session.host.supportsJump else {
            return .statusOnly(hostName: session.host.displayName, message: DeckHost.statusOnlyHint)
        }
        jumpedSessionIDs.append(session.id)
        if let jumpResult { return await jumpResult(session) }
        return .jumped(host: session.host.kind, detail: session.id, destination: .session(session.host))
    }

    package func jumpToT3Thread(
        threadId: String,
        environmentId: String?,
        fallbackWorkspacePath: String?,
        t3Enabled: Bool
    ) async -> HostJumpOutcome {
        guard t3Enabled else { return .failed(host: .t3, message: "T3 disabled") }
        jumpedT3ThreadIDs.append(threadId)
        return .jumped(host: .t3, detail: threadId)
    }

    package func openNewSessionInHost(
        workspacePath: String,
        preferredHost: DeckHostKind,
        t3Enabled: Bool
    ) async -> HostJumpOutcome {
        if preferredHost == .t3 && !t3Enabled {
            return .failed(host: .t3, message: "T3 集成未启用。")
        }
        openedWorkspaces.append(.init(path: workspacePath, host: preferredHost))
        return .jumped(host: preferredHost, detail: workspacePath)
    }
}

package final class SessionMonitorHostExecutionBackend: HostExecutionBackend, @unchecked Sendable {
    package struct CLICall: Equatable, Sendable {
        package let executable: String
        package let arguments: [String]
        package let environmentOverrides: [String: String]
    }

    package struct URLOpenCall: Equatable, Sendable {
        package let url: URL
        package let bundleIdentifier: String?
    }

    package struct ResolveRequest: Equatable, Sendable {
        package let name: String
        package let candidates: [String]
    }

    private struct CLIStub {
        let executableSuffix: String
        let matchingArg: String
        let result: HostCommandResult
    }

    private let lock = NSLock()
    private var stubs: [CLIStub] = []
    package private(set) var resolvedRequests: [ResolveRequest] = []
    package private(set) var cliCalls: [CLICall] = []
    package private(set) var openedURLs: [URLOpenCall] = []
    package private(set) var activatedBundles: [String] = []
    package private(set) var activatedPIDs: [Int] = []
    @MainActor package var acceptsURL: @Sendable (URL) -> Bool = { _ in true }
    @MainActor package var activationSucceeds = true
    @MainActor package var frontmostOverride: Bool?
    @MainActor package var terminalBundles: [Int: String] = [:]
    @MainActor package var confirmedSession: DeckHost?
    @MainActor package var onSessionDelivery: (@MainActor @Sendable (URL) -> Void)?

    package init() {}

    @MainActor
    package func resolveApplicationBundleIdentifier(forPID pid: Int) -> String? {
        terminalBundles[pid]
    }

    @MainActor
    package func isApplicationFrontmost(bundleIdentifier: String) -> Bool {
        frontmostOverride ?? activationSucceeds
    }

    @MainActor
    package func openSessionURL(_ url: URL, applicationBundleIdentifier: String?) async -> HostJumpOutcome.Destination? {
        guard await openURL(url, applicationBundleIdentifier: applicationBundleIdentifier) else { return nil }
        onSessionDelivery?(url)
        return confirmedSession.map(HostJumpOutcome.Destination.session) ?? .unconfirmed
    }

    package func stubCLIOutput(executableSuffix: String, matchingArg: String, result: HostCommandResult) {
        lock.withLock {
            stubs.append(CLIStub(executableSuffix: executableSuffix, matchingArg: matchingArg, result: result))
        }
    }

    package func clearRecorded() {
        lock.withLock {
            resolvedRequests.removeAll()
            cliCalls.removeAll()
            openedURLs.removeAll()
            activatedBundles.removeAll()
            activatedPIDs.removeAll()
        }
    }

    package func resolveExecutable(named name: String, candidates: [String]) -> String? {
        lock.withLock {
            resolvedRequests.append(ResolveRequest(name: name, candidates: candidates))
        }
        return "/mock/bin/\(name)"
    }

    package func runCLI(
        executable: String,
        arguments: [String],
        environmentOverrides: [String: String],
        timeout: TimeInterval
    ) async throws -> HostCommandResult {
        lock.withLock {
            cliCalls.append(CLICall(executable: executable, arguments: arguments, environmentOverrides: environmentOverrides))
            if let matched = stubs.first(where: { executable.hasSuffix($0.executableSuffix) && arguments.contains($0.matchingArg) }) {
                return matched.result
            }
            return HostCommandResult(exitCode: 0, stdout: "", stderr: "")
        }
    }

    @MainActor
    package func openURL(_ url: URL, applicationBundleIdentifier: String?) async -> Bool {
        lock.withLock {
            openedURLs.append(URLOpenCall(url: url, bundleIdentifier: applicationBundleIdentifier))
        }
        return acceptsURL(url)
    }

    @MainActor
    package func activateApplication(bundleIdentifier: String) async -> Bool {
        lock.withLock {
            activatedBundles.append(bundleIdentifier)
        }
        return activationSucceeds
    }

    @MainActor
    package func activateApplication(pid: Int) async -> Bool {
        lock.withLock {
            activatedPIDs.append(pid)
        }
        return activationSucceeds
    }
}

// MARK: - Scoped Offscreen Popover & Mac Light Helpers (L3 Session/Monitor Component Tests)

package enum SessionMonitorPopoverSupport {
    @MainActor
    package static func makePopoverHost(
        store: DeckStore,
        interaction: PopoverInteractionModel,
        height: CGFloat = 520
    ) -> OffscreenViewHost<some View> {
        let size = NSSize(width: 376, height: height)
        return OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store,
                visibility: DeckWindowVisibility(isVisible: true),
                permissions: DeckPermissionsMonitor(
                    initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                    signingStatus: .adHoc
                ),
                interaction: interaction,
                updater: AppUpdater.live(onTerminateForInstall: {}),
                onOpenDashboard: {},
                onInspectSession: { _ in },
                onPrepareCommand: { _, _ in },
                onOpenSettings: { _, _ in },
                onDismissIfUnpinned: {},
                onQuit: {}
            )
            .frame(width: size.width, height: size.height),
            size: size,
            appearance: .aqua
        )
    }

    @MainActor
    package static func popoverButton(
        for session: DeckSession,
        in host: OffscreenViewHost<some View>
    ) throws -> OffscreenAccessibilityElement {
        try XCTUnwrap(
            host.findAccessibilityElements(role: .button, labelContains: session.title)
                .first { $0.accessibilityLabel()?.contains(session.harness.shortLabel) == true },
            session.title
        )
    }
}

@MainActor
package struct SessionMonitorMacLightFixture {
    package static let area = NSRect(x: -16_000, y: -16_000, width: 5000, height: 5000)
    package static let windowManagerPID: pid_t = 77
    package static let builtIn = ConnectedDisplayInfo(
        identity: .init(uuid: "A"),
        displayID: 1,
        name: "内置屏幕",
        frame: NSRect(x: -15_000, y: -15_000, width: 900, height: 700),
        isPrimary: true,
        isBuiltIn: true,
        positionLabel: nil
    )
    package static let builtInBar = NSRect(x: -15_000, y: -14_324, width: 900, height: 24)

    @MainActor
    package final class Screens {
        package var environment = ScreenEnvironment(displays: [SessionMonitorMacLightFixture.builtIn])
        package var windows: [NSDictionary]? = []
        package var windowReadsAllowed = true
        package var frontmostPID: pid_t? = 42
        package var fullScreen = true

        package func makeInventory() -> ScreenInventoryMonitor {
            ScreenInventoryMonitor(
                readEnvironment: { self.environment },
                readPresentation: { (self.frontmostPID, self.fullScreen) },
                isWindowManager: { $0 == SessionMonitorMacLightFixture.windowManagerPID },
                readWindows: {
                    XCTAssertTrue(self.windowReadsAllowed, "暂停全屏判断时不应读取窗口列表")
                    return self.windows
                }
            )
        }
    }

    private final class EmptySetupService: AgentMonitorSetupServing, @unchecked Sendable {
        private func emptyReport() -> HarnessEnvironmentReport {
            HarnessEnvironmentReport(
                repo: .init(status: "ready", repoDir: "/tmp/runtime", hasNodeModules: true, hasValidators: true),
                nodePath: "/usr/local/bin/node",
                bunPath: nil,
                runtime: "node",
                sync: false,
                harnesses: []
            )
        }

        private func emptyPlan(operation: String) -> HarnessOperationPlan {
            HarnessOperationPlan(
                operation: operation,
                homeDir: "/tmp",
                repoDir: "/tmp/runtime",
                backupDir: "/tmp/backups",
                files: [],
                hasChanges: false,
                needsBackup: false,
                hasConflicts: false,
                hasErrors: false
            )
        }

        func inspect(harnesses: [DeckHarness]) async throws -> HarnessEnvironmentReport {
            emptyReport()
        }

        func planSetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan {
            emptyPlan(operation: "setup")
        }

        func applySetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
            HarnessApplyOutcome(
                plan: emptyPlan(operation: "setup"),
                applied: .init(operation: "setup", dryRun: false, backupDir: nil, backups: [], created: [], updated: [], deleted: [], skipped: []),
                inspection: emptyReport()
            )
        }

        func planUninstall(harnesses: [DeckHarness]) async throws -> HarnessOperationPlan {
            emptyPlan(operation: "uninstall")
        }

        func applyUninstall(harnesses: [DeckHarness]) async throws -> HarnessApplyOutcome {
            HarnessApplyOutcome(
                plan: emptyPlan(operation: "uninstall"),
                applied: .init(operation: "uninstall", dryRun: false, backupDir: nil, backups: [], created: [], updated: [], deleted: [], skipped: []),
                inspection: emptyReport()
            )
        }

        func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
            confirmation.isUninstall
                ? try await applyUninstall(harnesses: confirmation.targetHarnesses)
                : try await applySetup(harnesses: confirmation.targetHarnesses, sync: false)
        }
    }

    package let store: DeckStore
    package let navigation: SettingsNavigationState
    package let permissions: DeckPermissionsMonitor
    package let hotkeys: HotkeyCenter
    package let login: LaunchAtLoginManager
    package let onboarding: HarnessOnboardingController
    package let updater: AppUpdater
    package let screens: Screens
    package let inventory: ScreenInventoryMonitor
    package let controller: MenuBarLightController
    package let subscription: AnyCancellable

    package init(store: DeckStore, mediaTime: @escaping () -> CFTimeInterval) throws {
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(Self.area) }) else {
            throw XCTSkip("需要一块不会覆盖真实屏幕的测试区域")
        }
        self.store = store
        let navigation = SettingsNavigationState()
        self.navigation = navigation
        self.permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            signingStatus: .adHoc,
            probes: DeckPermissionProbes(
                checkAccessibility: { true },
                hasBundleIdentifier: { true },
                checkNotifications: { $0(.granted) }
            )
        )
        self.hotkeys = HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend())
        self.login = LaunchAtLoginManager(statusProvider: { .notRegistered })
        self.onboarding = HarnessOnboardingController(service: EmptySetupService())
        self.updater = AppUpdater.live(onTerminateForInstall: {})
        let screens = Screens()
        self.screens = screens
        self.inventory = screens.makeInventory()
        self.controller = MenuBarLightController(screenInventory: inventory)
        inventory.trackSelection(in: store)
        var previous: MenuBarStatusSignature?
        self.subscription = store.$surfaceSnapshot.sink { [controller] snapshot in
            let status = MenuBarStatusSignature(snapshot: snapshot)
            controller.update(status, replay: status.shouldReplayWaitingFlash(after: previous), at: mediaTime())
            previous = status
        }
        navigation.navigate(to: .macMenuBar)
    }

    package func host() -> OffscreenViewHost<SettingsWindowView> {
        OffscreenViewHost(
            rootView: SettingsWindowView(
                store: store,
                permissions: permissions,
                hotkeyCenter: hotkeys,
                navigation: navigation,
                loginManager: login,
                harnessOnboarding: onboarding,
                updater: updater,
                visibility: DeckWindowVisibility(isVisible: true),
                screenInventory: inventory
            ),
            size: NSSize(width: 960, height: 720)
        )
    }

    package func press(
        _ label: String,
        in host: OffscreenViewHost<SettingsWindowView>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let control = try XCTUnwrap(host.findAccessibilityElement(exactLabel: label), label, file: file, line: line)
        XCTAssertTrue(control.accessibilityPerformPress(), label, file: file, line: line)
        host.pumpLayout()
    }

    private static func strip(at frame: NSRect) throws -> MenuBarLightBandView {
        let panel = NSApp.windows.first { $0 is MenuBarLightPanel && $0.isVisible && $0.frame == frame }
        return try XCTUnwrap(panel?.contentView as? MenuBarLightBandView)
    }

    package func opacity(at time: CFTimeInterval, frame: NSRect = Self.builtInBar) throws -> Float {
        let strip = try Self.strip(at: frame)
        let root = try XCTUnwrap(strip.layer)
        let prevSpeed = root.speed
        let prevOffset = root.timeOffset
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.speed = 0
        root.timeOffset = time
        CATransaction.commit()
        CATransaction.flush()
        defer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.speed = prevSpeed
            root.timeOffset = prevOffset
            CATransaction.commit()
        }
        return try XCTUnwrap(strip.band.presentation()).opacity
    }

    package func stripColor(at frame: NSRect = Self.builtInBar) throws -> String {
        let strip = try Self.strip(at: frame).band
        let tint = try XCTUnwrap((strip.colors as? [CGColor])?.first)
        let rgb = try XCTUnwrap(NSColor(cgColor: tint)?.usingColorSpace(.sRGB))
        return [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            .map { String(format: "%02X", Int(($0 * 255).rounded())) }
            .joined()
    }

    package func shutdown() {
        subscription.cancel()
        controller.stop()
    }
}
