import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import Combine
import Foundation
import Made90Lighting
import QuartzCore
import SwiftUI
import XCTest

// MARK: - Async Wait Helper

package enum LayeredTestWait {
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
}

// MARK: - Inert Updater & Offscreen Settings Window Presenter

private final class InertUpdateTransport: AppUpdateTransport, @unchecked Sendable {
    func fetch(url: URL, accept: String?, ifNoneMatch: String?) async throws -> AppUpdateHTTPResponse {
        AppUpdateHTTPResponse(statusCode: 304, data: Data())
    }

    func download(
        url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> Int {
        404
    }
}

private final class InertUpdateInstaller: AppUpdateInstaller, @unchecked Sendable {
    func stagingDirectory() throws -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-inert-stage-\(UUID().uuidString)", isDirectory: true)
    }

    func extractAndValidate(
        archiveURL: URL,
        stagingRootURL: URL,
        expectedVersion: AppVersion,
        expectedBundleID: String
    ) async throws -> StagedAppUpdate {
        throw AppUpdateError.invalidBundle("Inert test installer does not extract bundles")
    }

    func scheduleReplacementAndRelaunch(
        stagedAppURL: URL,
        targetAppURL: URL,
        stagingRootURL: URL,
        currentPID: Int32
    ) throws {}
}

package enum OnboardingSettingsTestFactories {
    package static func makeIsolatedUserDefaults(prefix: String = "org.agentdeck.tests") -> (defaults: UserDefaults, suiteName: String) {
        let suite = "\(prefix).\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @MainActor
    package static func makeInertUpdater(defaults: UserDefaults? = nil) -> AppUpdater {
        let resolvedDefaults = defaults ?? makeIsolatedUserDefaults(prefix: "org.agentdeck.tests.inert-updater").defaults
        return AppUpdater(
            currentVersion: AppVersion(major: 0, minor: 1, patch: 0),
            transport: InertUpdateTransport(),
            installer: InertUpdateInstaller(),
            defaults: resolvedDefaults,
            onTerminateForInstall: {},
            openExternalURL: { _ in }
        )
    }

    /// Presents a `SettingsWindowController` window invisibly in the background without activating
    /// the application, flashing on the user's desktop, or stealing keyboard/mouse focus.
    @MainActor
    package static func offscreenSettingsWindowPresenter(_ window: NSWindow) {
        let app = NSApplication.shared
        if app.activationPolicy() == .regular {
            app.setActivationPolicy(.prohibited)
        }
        window.animationBehavior = .none
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
    }
}

// MARK: - Sparse Static Host Resolver (omits unmapped sessions)

package final class LayeredStaticHostResolver: SessionHostResolving, @unchecked Sendable {
    package let hostBySessionID: [String: DeckHost]

    package init(hostBySessionID: [String: DeckHost]) {
        self.hostBySessionID = hostBySessionID
    }

    package func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
        var resolved: [String: DeckHost] = [:]
        for session in snapshot.sessions {
            if let host = hostBySessionID[session.sessionId] {
                resolved[session.sessionId] = host
            }
        }
        return ResolvedSnapshotHosts(hostsBySessionID: resolved)
    }
}

// MARK: - Stub Setup Service

package final class StubSetupService: AgentMonitorSetupServing, @unchecked Sendable {
    private let lock = NSLock()
    private var harnesses: [HarnessInspection]
    private var _planSetupCalls: [[DeckHarness]] = []
    private var _applySetupCalls: [[DeckHarness]] = []
    private var _planUninstallCalls: [[DeckHarness]] = []
    private var _applyUninstallCalls: [[DeckHarness]] = []
    package let backupDir = "/Users/test/.agent-monitor/backups/2026-12-29"

    package var planSetupCalls: [[DeckHarness]] { lock.withLock { _planSetupCalls } }
    package var applySetupCalls: [[DeckHarness]] { lock.withLock { _applySetupCalls } }
    package var planUninstallCalls: [[DeckHarness]] { lock.withLock { _planUninstallCalls } }
    package var applyUninstallCalls: [[DeckHarness]] { lock.withLock { _applyUninstallCalls } }

    package init(initialHarnesses: [HarnessInspection]) {
        self.harnesses = initialHarnesses
    }

    package func setHarnesses(_ updated: [HarnessInspection]) {
        lock.withLock { harnesses = updated }
    }

    package func inspect(harnesses requested: [DeckHarness]) async throws -> HarnessEnvironmentReport {
        lock.withLock {
            let filtered = requested.isEmpty ? harnesses : harnesses.filter { requested.contains($0.harness) }
            return makeReport(harnesses: filtered)
        }
    }

    package func planSetup(harnesses requested: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan {
        lock.withLock {
            _planSetupCalls.append(requested)
            return buildSetupPlanLocked(harnesses: requested)
        }
    }

    private func buildSetupPlanLocked(harnesses requested: [DeckHarness]) -> HarnessOperationPlan {
        let targets = requested.isEmpty ? harnesses : harnesses.filter { requested.contains($0.harness) }
        let files: [HarnessPlannedFile] = targets.map { item in
            let path = item.files.first?.path ?? "/Users/test/.\(item.harness.rawValue)/config.json"
            let action: HarnessFileAction = item.status == .installed ? .noop : (item.hasConfigDir ? .update : .create)
            return HarnessPlannedFile(
                harness: item.harness,
                role: "config",
                path: path,
                exists: item.hasConfigDir,
                action: action,
                status: action == .noop ? "installed" : "planned",
                summary: action == .noop ? "已是最新" : "写入只读 Hook",
                content: action == .noop ? nil : "{\"agentMonitor\": true}",
                reason: nil,
                manualGuidance: nil
            )
        }
        let hasChanges = files.contains { $0.action == .create || $0.action == .update }
        let needsBackup = files.contains { $0.action == .update && $0.exists }
        return HarnessOperationPlan(
            operation: "setup",
            homeDir: "/Users/test",
            repoDir: "/Users/test/.agent-monitor/runtime",
            backupDir: backupDir,
            files: files,
            hasChanges: hasChanges,
            needsBackup: needsBackup,
            hasConflicts: false,
            hasErrors: false
        )
    }

    package func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
        if confirmation.isUninstall {
            return try await applyUninstall(harnesses: confirmation.targetHarnesses)
        }
        return try await applySetup(harnesses: confirmation.targetHarnesses, sync: false)
    }

    package func applySetup(harnesses requested: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
        lock.withLock {
            let plan = buildSetupPlanLocked(harnesses: requested)
            _applySetupCalls.append(requested)
            var created: [HarnessPlannedFile] = []
            var updated: [HarnessPlannedFile] = []
            var backups: [HarnessBackupRecord] = []
            for file in plan.files {
                if file.action == .create { created.append(file) }
                if file.action == .update {
                    updated.append(file)
                    backups.append(HarnessBackupRecord(sourcePath: file.path, backupPath: "\(backupDir)/\(file.harness.rawValue).bak"))
                }
            }
            let targetSet = Set(plan.files.map(\.harness))
            harnesses = harnesses.map { item in
                guard targetSet.contains(item.harness) else { return item }
                return HarnessInspection(
                    harness: item.harness,
                    executablePath: item.executablePath,
                    usesCLI: item.usesCLI,
                    configDirs: item.configDirs,
                    hasConfigDir: true,
                    defaultSelected: item.defaultSelected,
                    status: .installed,
                    hasManagedConfig: true,
                    files: item.files.map {
                        HarnessFileInspection(
                            role: $0.role,
                            path: $0.path,
                            exists: true,
                            status: .installed,
                            hasManagedConfig: true,
                            reason: nil,
                            manualGuidance: nil
                        )
                    },
                    conflicts: [],
                    invalidFiles: [],
                    manualGuidance: []
                )
            }
            let returned = requested.isEmpty ? harnesses : harnesses.filter { requested.contains($0.harness) }
            return HarnessApplyOutcome(
                plan: plan,
                applied: HarnessApplyOutcome.AppliedSummary(
                    operation: "setup",
                    dryRun: false,
                    backupDir: backups.isEmpty ? nil : backupDir,
                    backups: backups,
                    created: created,
                    updated: updated,
                    deleted: [],
                    skipped: []
                ),
                inspection: makeReport(harnesses: returned)
            )
        }
    }

    package func planUninstall(harnesses requested: [DeckHarness]) async throws -> HarnessOperationPlan {
        lock.withLock {
            _planUninstallCalls.append(requested)
            return buildUninstallPlanLocked(harnesses: requested)
        }
    }

    private func buildUninstallPlanLocked(harnesses requested: [DeckHarness]) -> HarnessOperationPlan {
        let targets = requested.isEmpty ? harnesses : harnesses.filter { requested.contains($0.harness) }
        let files: [HarnessPlannedFile] = targets.map { item in
            let path = item.files.first?.path ?? "/Users/test/.\(item.harness.rawValue)/config.json"
            let action: HarnessFileAction = item.hasManagedConfig ? .delete : .noop
            return HarnessPlannedFile(
                harness: item.harness,
                role: "config",
                path: path,
                exists: item.hasManagedConfig,
                action: action,
                status: action == .delete ? "planned" : "not_installed",
                summary: action == .delete ? "移除托管配置" : "无托管配置",
                content: nil,
                reason: nil,
                manualGuidance: nil
            )
        }
        return HarnessOperationPlan(
            operation: "uninstall",
            homeDir: "/Users/test",
            repoDir: "/Users/test/.agent-monitor/runtime",
            backupDir: backupDir,
            files: files,
            hasChanges: files.contains { $0.action == .delete },
            needsBackup: files.contains { $0.action == .delete },
            hasConflicts: false,
            hasErrors: false
        )
    }

    package func applyUninstall(harnesses requested: [DeckHarness]) async throws -> HarnessApplyOutcome {
        lock.withLock {
            let plan = buildUninstallPlanLocked(harnesses: requested)
            _applyUninstallCalls.append(requested)
            let deleted = plan.files.filter { $0.action == .delete }
            let targetSet = Set(plan.files.map(\.harness))
            harnesses = harnesses.map { item in
                guard targetSet.contains(item.harness) else { return item }
                return HarnessInspection(
                    harness: item.harness,
                    executablePath: item.executablePath,
                    usesCLI: item.usesCLI,
                    configDirs: item.configDirs,
                    hasConfigDir: item.hasConfigDir,
                    defaultSelected: item.defaultSelected,
                    status: .notInstalled,
                    hasManagedConfig: false,
                    files: item.files.map {
                        HarnessFileInspection(
                            role: $0.role,
                            path: $0.path,
                            exists: false,
                            status: .notInstalled,
                            hasManagedConfig: false,
                            reason: nil,
                            manualGuidance: nil
                        )
                    },
                    conflicts: [],
                    invalidFiles: [],
                    manualGuidance: []
                )
            }
            let returned = requested.isEmpty ? harnesses : harnesses.filter { requested.contains($0.harness) }
            return HarnessApplyOutcome(
                plan: plan,
                applied: HarnessApplyOutcome.AppliedSummary(
                    operation: "uninstall",
                    dryRun: false,
                    backupDir: deleted.isEmpty ? nil : backupDir,
                    backups: [],
                    created: [],
                    updated: [],
                    deleted: deleted,
                    skipped: []
                ),
                inspection: makeReport(harnesses: returned)
            )
        }
    }

    private func makeReport(harnesses: [HarnessInspection]) -> HarnessEnvironmentReport {
        HarnessEnvironmentReport(
            repo: HarnessEnvironmentReport.RepoStatus(
                status: "ready",
                repoDir: "/Users/test/.agent-monitor/runtime",
                hasNodeModules: true,
                hasValidators: true
            ),
            nodePath: "/usr/local/bin/node",
            bunPath: nil,
            runtime: "node",
            sync: false,
            harnesses: harnesses
        )
    }
}

// MARK: - Fake Hotkey Platform Backend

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
}

// MARK: - Interactive Dismiss Monitor Backend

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

// MARK: - Clock & MADE90 Hardware Boundary Doubles

package final class SeamTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ContinuousClock.Instant = .now

    package init() {}

    package func now() -> ContinuousClock.Instant {
        lock.withLock { current }
    }

    package func advance(by duration: Duration) {
        lock.withLock { current = current.advanced(by: duration) }
    }
}

package final class SeamFakeMade90Connection: Made90HIDConnection, @unchecked Sendable {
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

    package func closedState() -> Bool {
        lock.withLock { closed }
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

package final class SeamFakeMade90Transport: Made90HIDTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var devices: [Made90DeviceDescriptor]
    private var lastConnection: SeamFakeMade90Connection?

    package init(devices: [Made90DeviceDescriptor]) {
        self.devices = devices
    }

    package func start() {}
    package func stop() {}

    package func discoverDevices() -> [Made90DeviceDescriptor] {
        lock.withLock { devices }
    }

    package func currentConnection() -> SeamFakeMade90Connection? {
        lock.withLock { lastConnection }
    }

    package func open(
        _ descriptor: Made90DeviceDescriptor,
        onInputReport: @escaping @Sendable (Data) -> Void
    ) throws -> any Made90HIDConnection {
        lock.withLock {
            let conn = SeamFakeMade90Connection(target: descriptor.identity.target, onInputReport: onInputReport)
            lastConnection = conn
            return conn
        }
    }
}

package enum Made90ReportExtractor {
    package static func extractLatestAmbientColors(from reports: [Data]) throws -> [Made90Color] {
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
            if hwStart == Made90Geometry.ambientStartLampID || hwStart == 0 {
                break
            }
        }
        return try (0..<Made90Geometry.ambientLampCount).map { offset in
            try XCTUnwrap(lampMap[Made90Geometry.ambientStartLampID + offset])
        }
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
}

// MARK: - Settings & Offscreen Display Fixtures

package extension OffscreenViewHost where Content == SettingsWindowView {
    func detailScrollView(
        containing label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> NSScrollView {
        let control = try XCTUnwrap(findControl(exactLabel: label), "缺少控件「\(label)」", file: file, line: line)
        return try XCTUnwrap(control.enclosingScrollView, "找不到「\(label)」所在的滚动区域", file: file, line: line)
    }

    func commandScrollView(
        for command: DeckCommand,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> NSScrollView {
        let field = allViews().compactMap { $0 as? NSTextField }.first { $0.stringValue == command.title }
        return try XCTUnwrap(field?.enclosingScrollView, "找不到命令「\(command.title)」所在的滚动区域", file: file, line: line)
    }
}

@MainActor
private final class PopoverLightingMenuObserver: NSObject {
    var menu: NSMenu?

    @objc func capture(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        self.menu = menu
        menu.perform(
            #selector(NSMenu.cancelTrackingWithoutAnimation),
            with: nil,
            afterDelay: 0,
            inModes: [.eventTracking]
        )
    }
}

package extension OffscreenViewHost where Content == MenuBarPopoverView {
    /// Captures and immediately cancels the SwiftUI-generated lighting `NSMenu` so tests can
    /// invoke menu items deterministically without blocking on AppKit's modal tracking loop.
    func openLightingMenu() throws -> NSMenu {
        let button = try XCTUnwrap(findAccessibilityElements(role: .menuButton, labelContains: "灯效，").first)
        let observer = PopoverLightingMenuObserver()
        NotificationCenter.default.addObserver(
            observer,
            selector: #selector(PopoverLightingMenuObserver.capture(_:)),
            name: NSMenu.didBeginTrackingNotification,
            object: nil
        )
        defer { NotificationCenter.default.removeObserver(observer) }
        let timeout = Timer(timeInterval: 0.5, repeats: false) { _ in
            MainActor.assumeIsolated {
                if let escape = NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    characters: "\u{1b}",
                    charactersIgnoringModifiers: "\u{1b}",
                    isARepeat: false,
                    keyCode: 53
                ) {
                    NSApp.postEvent(escape, atStart: true)
                }
            }
        }
        RunLoop.main.add(timeout, forMode: .eventTracking)
        defer { timeout.invalidate() }
        XCTAssertTrue(button.accessibilityPerformPress())
        pumpLayout(duration: 0.15)
        return try XCTUnwrap(observer.menu)
    }
}

@MainActor
package enum LayeredMacLightPanelSamples {
    package static let area = NSRect(x: -16000, y: -16000, width: 5000, height: 5000)

    package static var visibleFrames: [NSRect] {
        NSApp.windows
            .filter { $0 is MenuBarLightPanel && $0.isVisible && area.intersects($0.frame) }
            .map(\.frame)
            .sorted { $0.minX < $1.minX }
    }
}

@MainActor
package struct MacMenuBarSettingsFixture {
    package static let standard = NSSize(width: 960, height: 720)
    package static let legacy = NSSize(width: 820, height: 640)
    package static let minimum = NSSize(width: 740, height: 560)

    package let store: DeckStore
    package let navigation = SettingsNavigationState()
    package let permissions = DeckPermissionsMonitor(
        initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
        signingStatus: .adHoc,
        probes: DeckPermissionProbes(
            checkAccessibility: { true },
            hasBundleIdentifier: { true },
            checkNotifications: { $0(.granted) }
        )
    )
    package let hotkeys: HotkeyCenter
    package let login = LaunchAtLoginManager(statusProvider: { .notRegistered })
    package let onboarding = HarnessOnboardingController(service: StubSetupService(initialHarnesses: []))
    package let updater: AppUpdater

    package init(
        persistence: any PreferenceStoring = InMemoryPreferenceStore(),
        backend: any HotkeyPlatformBackend = NoopHotkeyPlatformBackend()
    ) {
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable),
            persistence: persistence,
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        self.init(store: store, backend: backend)
    }

    package init(store: DeckStore, backend: any HotkeyPlatformBackend = NoopHotkeyPlatformBackend()) {
        self.store = store
        self.hotkeys = HotkeyCenter(store: store, backend: backend)
        self.updater = OnboardingSettingsTestFactories.makeInertUpdater()
    }

    package func host(
        size: NSSize = Self.minimum,
        appearance: NSAppearance.Name? = nil,
        screenInventory: ScreenInventoryMonitor = ScreenInventoryMonitor()
    ) -> OffscreenViewHost<SettingsWindowView> {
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
                screenInventory: screenInventory
            ),
            size: size,
            appearance: appearance
        )
    }
}

@MainActor
package struct LayeredMacLightDisplayFixture {
    package static let windowManagerPID: pid_t = 77
    package static let builtIn = ConnectedDisplayInfo(
        identity: .init(uuid: "A"),
        displayID: 1,
        name: "内置屏幕",
        frame: NSRect(x: -15000, y: -15000, width: 900, height: 700),
        isPrimary: true,
        isBuiltIn: true,
        positionLabel: nil
    )
    package static let external = ConnectedDisplayInfo(
        identity: .init(uuid: "B"),
        displayID: 2,
        name: "外接屏幕",
        frame: NSRect(x: -14100, y: -15000, width: 1200, height: 800),
        isPrimary: false,
        isBuiltIn: false,
        positionLabel: nil
    )
    package static let externalBar = NSRect(x: -14100, y: -14224, width: 1200, height: 24)
    package static let builtInBar = NSRect(x: -15000, y: -14324, width: 900, height: 24)

    @MainActor
    package final class Screens {
        package var environment = ScreenEnvironment(displays: [LayeredMacLightDisplayFixture.builtIn])
        package var windows: [NSDictionary]? = []
        package var windowReadsAllowed = true
        package var frontmostPID: pid_t? = 42
        package var fullScreen = true

        package init() {}

        package func makeInventory() -> ScreenInventoryMonitor {
            ScreenInventoryMonitor(
                readEnvironment: { self.environment },
                readPresentation: { (self.frontmostPID, self.fullScreen) },
                isWindowManager: { $0 == LayeredMacLightDisplayFixture.windowManagerPID },
                readWindows: {
                    XCTAssertTrue(self.windowReadsAllowed, "暂停全屏判断时不应读取窗口列表")
                    return self.windows
                }
            )
        }
    }

    package let screens: Screens
    package let settings: MacMenuBarSettingsFixture
    package let inventory: ScreenInventoryMonitor
    package let controller: MenuBarLightController
    package let subscription: AnyCancellable

    package init(
        persistence: any PreferenceStoring = InMemoryPreferenceStore(),
        mediaTime: @escaping () -> CFTimeInterval = CACurrentMediaTime
    ) throws {
        try self.init(settings: MacMenuBarSettingsFixture(persistence: persistence), mediaTime: mediaTime)
    }

    package init(settings: MacMenuBarSettingsFixture, mediaTime: @escaping () -> CFTimeInterval) throws {
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(LayeredMacLightPanelSamples.area) }) else {
            throw XCTSkip("需要一块不会覆盖真实屏幕的测试区域")
        }
        let screens = Screens()
        self.screens = screens
        self.settings = settings
        inventory = screens.makeInventory()
        controller = MenuBarLightController(screenInventory: inventory)
        inventory.trackSelection(in: settings.store)
        var previous: MenuBarStatusSignature?
        subscription = settings.store.$surfaceSnapshot.sink { [controller] snapshot in
            let status = MenuBarStatusSignature(snapshot: snapshot)
            controller.update(status, replay: status.shouldReplayWaitingFlash(after: previous), at: mediaTime())
            previous = status
        }
        settings.navigation.navigate(to: .macMenuBar)
    }

    package func host() -> OffscreenViewHost<SettingsWindowView> {
        settings.host(size: MacMenuBarSettingsFixture.standard, screenInventory: inventory)
    }

    package var visibleFrames: [NSRect] { LayeredMacLightPanelSamples.visibleFrames }

    package func shutdown() {
        subscription.cancel()
        controller.stop()
    }
}
