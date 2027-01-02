@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import Carbon.HIToolbox
import Foundation
import Made90Lighting
import SQLite3
import SwiftUI
import XCTest

// MARK: - Headless App Policy Helper

@MainActor
package func ensureHeadlessTestAppPolicy() {
    let app = NSApplication.shared
    if app.activationPolicy() == .regular {
        app.setActivationPolicy(.prohibited)
    }
}

// MARK: - Shared Helpers & Fixture Factories

package enum DashboardHostTestHelpers {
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

    package static func extractLatestKeyMatrixColors(from reports: [Data]) -> [Made90Color]? {
        var lampMap: [Int: Made90Color] = [:]
        var collecting = false
        for packet in reports.reversed() {
            guard packet.count == 64,
                  packet[0] == Made90Protocol.magicPrefix,
                  packet[1] == Made90Protocol.cmdRGBChunk else {
                if collecting { break }
                continue
            }
            let isFinal = (packet[8] == 0x01)
            if !collecting {
                guard isFinal else { continue }
                collecting = true
            }
            let count = Int(packet[9]) | (Int(packet[10]) << 8)
            let hwStart = Int(packet[11]) | (Int(packet[12]) << 8)
            for idx in 0..<count {
                let offset = 13 + idx * 3
                lampMap[hwStart + idx] = Made90Color(
                    r: packet[offset],
                    g: packet[offset + 1],
                    b: packet[offset + 2]
                )
            }
            if hwStart == 0 || hwStart == Made90Geometry.ambientStartLampID {
                break
            }
        }
        guard (0..<Made90Geometry.keyLampCount).allSatisfy({ lampMap[$0] != nil }) else {
            return nil
        }
        return (0..<Made90Geometry.keyLampCount).compactMap { lampMap[$0] }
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
            ('t3-codex-archived', 'proj-alpha', 'Codex Archived', 'codex', NULL, 'pt-5', '2026-12-21T06:30:00Z', '2026-12-21T06:30:00Z', '2026-12-21T06:35:00Z', NULL, '{}');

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

// MARK: - Boundary Test Doubles (shared across L1/L2/L3 targets)

@MainActor
package final class FakeHotkeyPlatformBackend: HotkeyPlatformBackend {
    package var onHotKeyPressed: ((HotkeyRegistrationToken) -> Void)?
    package var symbolicHotKeys: [SystemSymbolicHotKey]

    package private(set) var registeredByToken: [HotkeyRegistrationToken: HotkeyKeyCombo] = [:]
    package private(set) var unregisterCallCount = 0
    package private(set) var isSymbolicHotKeysSuspended = false
    package private(set) var suspendSymbolicCount = 0
    package private(set) var resumeSymbolicCount = 0
    package private(set) var installMonitorCount = 0
    package private(set) var removeMonitorCount = 0
    package private(set) var activeMonitorCount = 0

    private var stubbedStatuses: [HotkeyKeyCombo: OSStatus] = [:]
    private var keyDownHandler: (@MainActor (HotkeyRecordedKeyEvent) -> Bool)?

    package init(symbolicHotKeys: [SystemSymbolicHotKey] = []) {
        self.symbolicHotKeys = symbolicHotKeys
    }

    package var registeredCombos: [HotkeyKeyCombo] {
        registeredByToken.keys.sorted().compactMap { registeredByToken[$0] }
    }

    package var hasKeyDownMonitor: Bool {
        keyDownHandler != nil
    }

    package func stubStatus(_ status: OSStatus, for combo: HotkeyKeyCombo) {
        stubbedStatuses[combo] = status
    }

    package func clearStubbedStatuses() {
        stubbedStatuses.removeAll()
    }

    package func registerHotKey(token: HotkeyRegistrationToken, keyCode: UInt16, carbonModifiers: UInt32) -> OSStatus {
        let combo = HotkeyKeyCombo(keyCode: keyCode, carbonModifiers: carbonModifiers)
        if let stubbed = stubbedStatuses[combo], stubbed != noErr {
            return stubbed
        }
        registeredByToken[token] = combo
        return noErr
    }

    package func unregisterHotKey(token: HotkeyRegistrationToken) {
        if registeredByToken.removeValue(forKey: token) != nil {
            unregisterCallCount += 1
        }
    }

    package func unregisterAll() {
        unregisterCallCount += registeredByToken.count
        registeredByToken.removeAll()
    }

    package func enabledSymbolicHotKeys() -> [SystemSymbolicHotKey] {
        symbolicHotKeys.filter(\.enabled)
    }

    package func suspendSystemSymbolicHotKeys() {
        guard !isSymbolicHotKeysSuspended else { return }
        isSymbolicHotKeysSuspended = true
        suspendSymbolicCount += 1
    }

    package func resumeSystemSymbolicHotKeys() {
        guard isSymbolicHotKeysSuspended else { return }
        isSymbolicHotKeysSuspended = false
        resumeSymbolicCount += 1
    }

    package func installKeyDownMonitor(_ handler: @escaping @MainActor (HotkeyRecordedKeyEvent) -> Bool) {
        if keyDownHandler != nil {
            removeMonitorCount += 1
            activeMonitorCount -= 1
        }
        keyDownHandler = handler
        installMonitorCount += 1
        activeMonitorCount += 1
    }

    package func removeKeyDownMonitor() {
        guard keyDownHandler != nil else { return }
        keyDownHandler = nil
        removeMonitorCount += 1
        activeMonitorCount -= 1
    }

    @discardableResult
    package func simulatePress(_ shortcut: HotkeyShortcut) -> Bool {
        guard let token = registeredByToken.first(where: { $0.value == shortcut.combo })?.key else {
            return false
        }
        onHotKeyPressed?(token)
        return true
    }

    @discardableResult
    package func sendKeyDown(_ event: HotkeyRecordedKeyEvent) -> Bool {
        keyDownHandler?(event) ?? false
    }

    @discardableResult
    package func simulateKeyDown(_ event: HotkeyRecordedKeyEvent) -> Bool {
        sendKeyDown(event)
    }

    package func simulateHotKeyPress(token: HotkeyRegistrationToken) {
        onHotKeyPressed?(token)
    }
}

package struct StaticMapHostResolver: SessionHostResolving, Sendable {
    package let hosts: [String: DeckHost]

    package init(hosts: [String: DeckHost]) {
        self.hosts = hosts
    }

    package func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
        ResolvedSnapshotHosts(hostsBySessionID: hosts)
    }
}

@MainActor
package final class RecordingSilentHostRouter: HostRouting {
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

package final class RecordingHostExecutionBackend: HostExecutionBackend, @unchecked Sendable {
    package struct CLICall: Equatable, Sendable {
        package let executable: String
        package let arguments: [String]
        package let environmentOverrides: [String: String]

        package init(executable: String, arguments: [String], environmentOverrides: [String: String]) {
            self.executable = executable
            self.arguments = arguments
            self.environmentOverrides = environmentOverrides
        }
    }

    package struct URLOpenCall: Equatable, Sendable {
        package let url: URL
        package let bundleIdentifier: String?

        package init(url: URL, bundleIdentifier: String?) {
            self.url = url
            self.bundleIdentifier = bundleIdentifier
        }
    }

    package struct ResolveRequest: Equatable, Sendable {
        package let name: String
        package let candidates: [String]

        package init(name: String, candidates: [String]) {
            self.name = name
            self.candidates = candidates
        }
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

    @MainActor package func resolveApplicationBundleIdentifier(forPID pid: Int) -> String? { terminalBundles[pid] }
    @MainActor package func isApplicationFrontmost(bundleIdentifier: String) -> Bool { frontmostOverride ?? activationSucceeds }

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

package final class InteractiveDismissBackend: DismissMonitorBackend, @unchecked Sendable {
    private final class Token: NSObject {
        let id: Int
        init(id: Int) { self.id = id }
    }

    private let lock = NSLock()
    private var nextID = 0
    private var globalHandlers: [Int: (NSEvent) -> Void] = [:]
    private var localHandlers: [Int: @MainActor (NSEvent) -> NSEvent?] = [:]
    private var workspaceHandlers: [Int: @Sendable (pid_t?) -> Void] = [:]

    package init() {}

    package var totalActiveCount: Int {
        lock.withLock { globalHandlers.count + localHandlers.count + workspaceHandlers.count }
    }
    package var activeGlobalCount: Int { lock.withLock { globalHandlers.count } }
    package var activeLocalCount: Int { lock.withLock { localHandlers.count } }
    package var activeWorkspaceCount: Int { lock.withLock { workspaceHandlers.count } }

    package func addGlobalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping (NSEvent) -> Void
    ) -> Any? {
        lock.withLock {
            nextID += 1
            let id = nextID
            globalHandlers[id] = handler
            return Token(id: id)
        }
    }

    @MainActor
    package func addLocalMonitor(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping @MainActor (NSEvent) -> NSEvent?
    ) -> Any? {
        lock.withLock {
            nextID += 1
            let id = nextID
            localHandlers[id] = handler
            return Token(id: id)
        }
    }

    package func removeEventMonitor(_ monitor: Any) {
        guard let token = monitor as? Token else { return }
        lock.withLock {
            globalHandlers.removeValue(forKey: token.id)
            localHandlers.removeValue(forKey: token.id)
        }
    }

    package func addWorkspaceActivationObserver(
        handler: @escaping @Sendable (_ activatedProcessIdentifier: pid_t?) -> Void
    ) -> NSObjectProtocol {
        lock.withLock {
            nextID += 1
            let id = nextID
            workspaceHandlers[id] = handler
            return Token(id: id)
        }
    }

    package func removeWorkspaceObserver(_ observer: NSObjectProtocol) {
        guard let token = observer as? Token else { return }
        lock.withLock {
            _ = workspaceHandlers.removeValue(forKey: token.id)
        }
    }

    @MainActor
    package func fireGlobalMouseDown() {
        let handlers = lock.withLock { Array(globalHandlers.values) }
        guard let event = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ) else { return }
        for handler in handlers { handler(event) }
    }

    @MainActor
    @discardableResult
    package func fireLocalKeyDown(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [],
        characters: String = "",
        windowNumber: Int
    ) -> NSEvent? {
        let handlers = lock.withLock { Array(localHandlers.values) }
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ) else { return nil }
        var current: NSEvent? = event
        for handler in handlers {
            guard let next = current else { break }
            current = handler(next)
        }
        return current
    }

    package func fireWorkspaceActivation(pid: pid_t?) {
        let handlers = lock.withLock { Array(workspaceHandlers.values) }
        for handler in handlers { handler(pid) }
    }
}

// MARK: - Additional #83 Shared Doubles (Interactive Host, Action Performer, Monitor, T3, MADE90)

package final class RecordingInteractiveHostRouter: HostRouting, @unchecked Sendable {
    private let lock = NSLock()
    private var failNextJump = false
    private var jumpedSessionIDs: [String] = []
    private var jumpedT3Threads: [String] = []
    private var openedWorkspaces: [(path: String, host: DeckHostKind)] = []

    package init() {}

    package func simulateNextJumpFailure() {
        lock.withLock { failNextJump = true }
    }

    package func jump(to session: DeckSession, t3Enabled: Bool) async -> HostJumpOutcome {
        lock.withLock {
            jumpedSessionIDs.append(session.id)
            if failNextJump {
                failNextJump = false
                return .failed(host: session.host.kind, message: "未能打开窗口")
            }
            return .jumped(host: session.host.kind, detail: session.id, destination: .session(session.host))
        }
    }

    package func jumpToT3Thread(
        threadId: String,
        environmentId: String?,
        fallbackWorkspacePath: String?,
        t3Enabled: Bool
    ) async -> HostJumpOutcome {
        lock.withLock { jumpedT3Threads.append(threadId) }
        return .jumped(host: .t3, detail: threadId)
    }

    package func openNewSessionInHost(
        workspacePath: String,
        preferredHost: DeckHostKind,
        t3Enabled: Bool
    ) async -> HostJumpOutcome {
        lock.withLock { openedWorkspaces.append((workspacePath, preferredHost)) }
        return .jumped(host: preferredHost, detail: workspacePath)
    }

    package func snapshotJumpedSessionIDs() -> [String] { lock.withLock { jumpedSessionIDs } }
    package func snapshotJumpedT3Threads() -> [String] { lock.withLock { jumpedT3Threads } }
    package func snapshotOpenedWorkspaces() -> [(path: String, host: DeckHostKind)] { lock.withLock { openedWorkspaces } }
}

package final class RecordingHostActionPerformer: HostActionPerforming, @unchecked Sendable {
    package let hostKind: DeckHostKind
    private let lock = NSLock()
    private var _isAvailable: Bool
    private var performedIntents: [ActionIntent] = []

    package init(hostKind: DeckHostKind = .t3, isAvailable: Bool = true) {
        self.hostKind = hostKind
        self._isAvailable = isAvailable
    }

    package var isActionAvailable: Bool {
        lock.withLock { _isAvailable }
    }

    package func setAvailable(_ value: Bool) {
        lock.withLock { _isAvailable = value }
    }

    package func snapshotPerformedIntents() -> [ActionIntent] {
        lock.withLock { performedIntents }
    }

    package func performAction(_ intent: ActionIntent) async throws -> HostActionReceipt {
        lock.withLock { performedIntents.append(intent) }
        let targetID: String?
        switch intent.target {
        case .existing(let sessionID, _, _): targetID = sessionID
        case .new: targetID = "t3-created-\(intent.id.uuidString.prefix(6))"
        }
        return HostActionReceipt(hostKind: hostKind, targetSessionId: targetID, delivery: "dispatched")
    }
}

package final class RecordingMonitorStream: AgentMonitorStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<AgentMonitorStreamEvent>.Continuation?
    package private(set) var stopCount = 0
    package private(set) var syncStopCount = 0

    package init() {}

    package func events() -> AsyncStream<AgentMonitorStreamEvent> {
        AsyncStream { continuation in
            self.lock.withLock { self.continuation = continuation }
        }
    }

    package func yield(_ event: AgentMonitorStreamEvent) {
        let cont = lock.withLock { continuation }
        cont?.yield(event)
    }

    package func stop() {
        let cont = lock.withLock { () -> AsyncStream<AgentMonitorStreamEvent>.Continuation? in
            stopCount += 1
            defer { continuation = nil }
            return continuation
        }
        cont?.finish()
    }

    package func stopSynchronously(timeoutMilliseconds: Int) {
        let cont = lock.withLock { () -> AsyncStream<AgentMonitorStreamEvent>.Continuation? in
            syncStopCount += 1
            defer { continuation = nil }
            return continuation
        }
        cont?.finish()
    }
}

package final class ThreadTrackingHostResolver: SessionHostResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var resolverBlock: @Sendable (MonitorSnapshot, Bool) -> ResolvedSnapshotHosts
    private var offMainThreadCalls = 0
    private var mainThreadCalls = 0

    package init(_ block: @escaping @Sendable (MonitorSnapshot, Bool) -> ResolvedSnapshotHosts) {
        self.resolverBlock = block
    }

    package var offMainCalls: Int { lock.withLock { offMainThreadCalls } }
    package var onMainCalls: Int { lock.withLock { mainThreadCalls } }

    package func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
        let isMain = Thread.isMainThread
        lock.withLock {
            if isMain { mainThreadCalls += 1 } else { offMainThreadCalls += 1 }
        }
        return resolverBlock(snapshot, t3Enabled)
    }
}

package final class MutableT3SystemBackend: T3SystemBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var appBundleURL: URL?

    package init(appBundleURL: URL?) {
        self.appBundleURL = appBundleURL
    }

    package func setAppBundleURL(_ url: URL?) {
        lock.withLock { appBundleURL = url }
    }

    package func resolveInstalledAppURL(bundleIdentifiers: [String]) -> URL? {
        lock.withLock { appBundleURL }
    }

    package func isExecutableFile(atPath path: String) -> Bool { false }

    package func runCLI(
        executable: String,
        arguments: [String],
        stdinData: Data?,
        timeout: TimeInterval,
        gracePeriod: TimeInterval
    ) async throws -> SubprocessOutput {
        SubprocessOutput(exitCode: 0, stdout: Data(), stderr: Data(), timedOut: false)
    }

    @MainActor package func activateT3App(fallbackAppURL: URL?) async -> Bool { true }
    @MainActor package func isAccessibilityTrusted(prompt: Bool) -> Bool { true }
    @MainActor package func postCommandKeyShortcut(keyCode: CGKeyCode) async -> Bool { true }
}

@MainActor
package final class RecordingT3SystemBackend: T3SystemBackend, @unchecked Sendable {
    package var accessibilityTrusted = true
    package private(set) var activateCount = 0
    package private(set) var accessibilityPromptCount = 0
    package private(set) var postedKeyCodes: [CGKeyCode] = []

    package init() {}

    nonisolated package func resolveInstalledAppURL(bundleIdentifiers: [String]) -> URL? { nil }
    nonisolated package func isExecutableFile(atPath path: String) -> Bool { true }

    nonisolated package func runCLI(
        executable: String,
        arguments: [String],
        stdinData: Data?,
        timeout: TimeInterval,
        gracePeriod: TimeInterval
    ) async throws -> SubprocessOutput {
        SubprocessOutput(exitCode: 0, stdout: Data("{}".utf8))
    }

    package func activateT3App(fallbackAppURL: URL?) async -> Bool {
        activateCount += 1
        return true
    }

    package func isAccessibilityTrusted(prompt: Bool) -> Bool {
        if !accessibilityTrusted && prompt {
            accessibilityPromptCount += 1
        }
        return accessibilityTrusted
    }

    package func postCommandKeyShortcut(keyCode: CGKeyCode) async -> Bool {
        postedKeyCodes.append(keyCode)
        return true
    }
}

package final class FakeMade90HIDConnection: Made90HIDConnection, @unchecked Sendable {
    private let lock = NSLock()
    private let target: Made90TransportTarget
    private let onInputReport: @Sendable (Data) -> Void
    private var writtenReports: [Data] = []
    private var closed = false

    package init(target: Made90TransportTarget, onInputReport: @escaping @Sendable (Data) -> Void) {
        self.target = target
        self.onInputReport = onInputReport
    }

    package func snapshotWrites() -> [Data] {
        lock.withLock { writtenReports }
    }

    package func writeOutputReport(_ report: Data) throws {
        var ackCommand: UInt8?
        lock.withLock {
            writtenReports.append(report)
            guard report.count == 64, report[0] == Made90Protocol.magicPrefix else { return }
            let cmd = report[1]
            if cmd == Made90Protocol.cmdTakeover || cmd == Made90Protocol.cmdSetZones {
                ackCommand = cmd & 0x7F
            } else if cmd == Made90Protocol.cmdRGBChunk && report[8] == 0x01 {
                ackCommand = cmd & 0x7F
            }
        }
        if let ackCommand,
           let ack = try? Made90Protocol.controlPacket(
               command: ackCommand,
               payload: [0x00, 0x00, 0x00, 0x00],
               target: target
           ) {
            onInputReport(ack)
        }
    }

    package func close() {
        lock.withLock { closed = true }
    }
}

package final class FakeMade90HIDTransport: Made90HIDTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var devices: [Made90DeviceDescriptor]
    private var lastConnection: FakeMade90HIDConnection?

    package init(devices: [Made90DeviceDescriptor]) {
        self.devices = devices
    }

    package func start() {}
    package func stop() {}

    package func discoverDevices() -> [Made90DeviceDescriptor] {
        lock.withLock { devices }
    }

    package func currentConnection() -> FakeMade90HIDConnection? {
        lock.withLock { lastConnection }
    }

    package func open(
        _ descriptor: Made90DeviceDescriptor,
        onInputReport: @escaping @Sendable (Data) -> Void
    ) throws -> any Made90HIDConnection {
        lock.withLock {
            let conn = FakeMade90HIDConnection(target: descriptor.identity.target, onInputReport: onInputReport)
            lastConnection = conn
            return conn
        }
    }
}

package final class NoopDashboardSetupService: AgentMonitorSetupServing, @unchecked Sendable {
    package init() {}

    private func emptyReport() -> HarnessEnvironmentReport {
        HarnessEnvironmentReport(
            repo: HarnessEnvironmentReport.RepoStatus(
                status: "ready",
                repoDir: "/tmp/agent-monitor-runtime",
                hasNodeModules: true,
                hasValidators: true
            ),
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
            repoDir: "/tmp/agent-monitor-runtime",
            backupDir: "/tmp/backups",
            files: [],
            hasChanges: false,
            needsBackup: false,
            hasConflicts: false,
            hasErrors: false
        )
    }

    package func inspect(harnesses: [DeckHarness]) async throws -> HarnessEnvironmentReport {
        emptyReport()
    }

    package func planSetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan {
        emptyPlan(operation: "setup")
    }

    package func applySetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
        HarnessApplyOutcome(
            plan: emptyPlan(operation: "setup"),
            applied: HarnessApplyOutcome.AppliedSummary(
                operation: "setup",
                dryRun: false,
                backupDir: nil,
                backups: [],
                created: [],
                updated: [],
                deleted: [],
                skipped: []
            ),
            inspection: emptyReport()
        )
    }

    package func planUninstall(harnesses: [DeckHarness]) async throws -> HarnessOperationPlan {
        emptyPlan(operation: "uninstall")
    }

    package func applyUninstall(harnesses: [DeckHarness]) async throws -> HarnessApplyOutcome {
        HarnessApplyOutcome(
            plan: emptyPlan(operation: "uninstall"),
            applied: HarnessApplyOutcome.AppliedSummary(
                operation: "uninstall",
                dryRun: false,
                backupDir: nil,
                backups: [],
                created: [],
                updated: [],
                deleted: [],
                skipped: []
            ),
            inspection: emptyReport()
        )
    }

    package func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
        try await applySetup(harnesses: confirmation.targetHarnesses, sync: false)
    }
}

// MARK: - Offscreen Popover & Settings Fixtures for L3 Component Tests

@MainActor
package final class DashboardPopoverRowLayoutProbe {
    package struct Line: Equatable {
        package let frame: CGRect
        package let truncated: Bool?

        package init(frame: CGRect, truncated: Bool?) {
            self.frame = frame
            self.truncated = truncated
        }
    }

    package var titleWidths: [String: CGFloat] = [:]
    fileprivate var lines: [Line] = []

    package init() {}

    package func row(for button: OffscreenAccessibilityElement, in host: OffscreenViewHost<some View>)
        -> (bounds: CGRect, lines: [Line]) {
        let rect = host.window.convertFromScreen(button.accessibilityFrame())
        let bounds = host.controller.view.convert(rect, from: nil)
        return (bounds, lines.filter { bounds.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) })
    }
}

package extension OffscreenViewHost {
    func dashboardPopoverButton(for session: DeckSession) throws -> OffscreenAccessibilityElement {
        try XCTUnwrap(findAccessibilityElements(role: .button, labelContains: session.title)
            .first { $0.accessibilityLabel()?.contains(session.harness.shortLabel) == true }, session.title)
    }
}

@MainActor
package func makeDashboardPopoverHost(
    store: DeckStore = DeckStore(
        t3Host: .noop(availability: .available()),
        persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
        defaultProject: nil, readStateStore: InMemorySessionReadStateStore()
    ),
    interaction: PopoverInteractionModel,
    height: CGFloat = 520,
    probe: DashboardPopoverRowLayoutProbe? = nil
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
            interaction: interaction, updater: AppUpdater.live(onTerminateForInstall: {}),
            onOpenDashboard: {}, onInspectSession: { _ in }, onPrepareCommand: { _, _ in },
            onOpenSettings: { _, _ in }, onDismissIfUnpinned: {}, onQuit: {}
        )
        .frame(width: size.width, height: size.height)
        .onPreferenceChange(PopoverRowTitleWidthKey.self) { widths in
            probe?.titleWidths = widths
        }
        .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            GeometryReader { proxy in
                let lines = layouts.flatMap { text in
                    let origin = proxy[text.origin]
                    let truncated: Bool? = if #available(macOS 15.0, *) { text.layout.isTruncated } else { nil }
                    return text.layout.map { line in
                        DashboardPopoverRowLayoutProbe.Line(
                            frame: line.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y),
                            truncated: truncated
                        )
                    }
                }
                Color.clear.onChange(of: lines, initial: true) { _, value in probe?.lines = value }
            }
        },
        size: size, appearance: .aqua
    )
}

@MainActor
package struct DashboardSettingsWindowFixture {
    package static let minimum = NSSize(width: 740, height: 560)

    package let store: DeckStore
    package let navigation: SettingsNavigationState
    package let permissions: DeckPermissionsMonitor
    package let hotkeys: HotkeyCenter
    package let login: LaunchAtLoginManager
    package let onboarding: HarnessOnboardingController
    package let updater: AppUpdater

    package init(
        persistence: any PreferenceStoring = InMemoryPreferenceStore(),
        backend: any HotkeyPlatformBackend = NoopHotkeyPlatformBackend()
    ) {
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable),
            persistence: persistence, defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        self.store = store
        self.navigation = SettingsNavigationState()
        self.permissions = DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            signingStatus: .adHoc,
            probes: DeckPermissionProbes(
                checkAccessibility: { true },
                hasBundleIdentifier: { true },
                checkNotifications: { $0(.granted) }
            )
        )
        self.hotkeys = HotkeyCenter(store: store, backend: backend)
        self.login = LaunchAtLoginManager(statusProvider: { .notRegistered })
        self.onboarding = HarnessOnboardingController(service: NoopDashboardSetupService())
        self.updater = AppUpdater.live(onTerminateForInstall: {})
    }

    package func host(
        size: NSSize = Self.minimum,
        appearance: NSAppearance.Name? = nil,
        screenInventory: ScreenInventoryMonitor = ScreenInventoryMonitor()
    ) -> OffscreenViewHost<SettingsWindowView> {
        OffscreenViewHost(
            rootView: SettingsWindowView(
                store: store, permissions: permissions, hotkeyCenter: hotkeys,
                navigation: navigation, loginManager: login, harnessOnboarding: onboarding,
                updater: updater, visibility: DeckWindowVisibility(isVisible: true),
                screenInventory: screenInventory
            ),
            size: size, appearance: appearance
        )
    }
}
