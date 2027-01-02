@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import Combine
import Foundation
import Made90Lighting
import QuartzCore
import SwiftUI
import XCTest

// MARK: - Async Waiter & Temporary Preferences

package enum LightingTestWaiter {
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

package enum LightingTemporaryFiles {
    package static func makePreferencesURL(
        prefix: String = "mac-strip",
        addTeardown: (@escaping @Sendable () -> Void) -> Void
    ) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardown { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("preferences.json")
    }
}

// MARK: - Deterministic Clocks

package final class LightingTestClock: @unchecked Sendable {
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

@MainActor
package final class LightingReminderClock: ReminderClock {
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

    // Advancing time moves both clocks. Setting now directly simulates wall-clock adjustments.
    package func advance(by seconds: TimeInterval) {
        elapsed += .seconds(seconds)
        now.addTimeInterval(seconds)
        for (id, timer) in timers where timer.0 <= elapsed {
            timers.removeValue(forKey: id)
            timer.1()
        }
    }

    package func schedule(after duration: Duration, _ action: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable {
        let id = UUID()
        timers[id] = (elapsed + duration, action)
        return AnyCancellable { [weak self] in self?.timers[id] = nil }
    }

    package func schedule(at date: Date, _ action: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable {
        let id = UUID()
        alarms[id] = (date, action)
        return AnyCancellable { [weak self] in self?.alarms[id] = nil }
    }

    // Sample animations ahead of real time, advancing the store timer and Core Animation together.
    package func mediaTimeSource() -> () -> CFTimeInterval {
        let start = CACurrentMediaTime() + 60
        return { start + self.elapsed / .seconds(1) }
    }
}

// MARK: - Mock MADE90 HID Transport & Packet Decoders

package final class MockMade90HIDConnection: Made90HIDConnection, @unchecked Sendable {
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

    package func writeCount() -> Int {
        lock.withLock { writtenReports.count }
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

package final class MockMade90HIDTransport: Made90HIDTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var devices: [Made90DeviceDescriptor]
    private var lastConnection: MockMade90HIDConnection?
    private var openCountValue: Int = 0

    package init(devices: [Made90DeviceDescriptor]) {
        self.devices = devices
    }

    package static func wired(
        deviceCount: Int = 1,
        locationID: Int = 0x1420_0000,
        idPrefix: String = "fake-made90"
    ) -> MockMade90HIDTransport {
        let wiredInterface = Made90HIDInterfaceInfo(
            locationID: locationID,
            vendorID: 0x3854,
            productID: 0x0101,
            manufacturer: "MelGeek",
            product: "MADE90 PW-USB",
            transport: "USB",
            usagePage: 0xFF60,
            usage: 0x61,
            maxInputReportSize: 64,
            maxOutputReportSize: 64,
            maxFeatureReportSize: 0
        )
        let descriptors = (0..<deviceCount).map { index in
            Made90DeviceDescriptor(
                id: "\(idPrefix)-\(index)",
                interface: wiredInterface,
                identity: Made90DeviceIdentity(interface: wiredInterface)
            )
        }
        return MockMade90HIDTransport(devices: descriptors)
    }

    package func start() {}
    package func stop() {}

    package func discoverDevices() -> [Made90DeviceDescriptor] {
        lock.withLock { devices }
    }

    package func currentConnection() -> MockMade90HIDConnection? {
        lock.withLock { lastConnection }
    }

    package func openCount() -> Int {
        lock.withLock { openCountValue }
    }

    package func open(
        _ descriptor: Made90DeviceDescriptor,
        onInputReport: @escaping @Sendable (Data) -> Void
    ) throws -> any Made90HIDConnection {
        lock.withLock {
            openCountValue += 1
            let conn = MockMade90HIDConnection(target: descriptor.identity.target, onInputReport: onInputReport)
            lastConnection = conn
            return conn
        }
    }
}

package enum Made90ReportParser {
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

// MARK: - Minimal Setup Service for Lighting Settings Fixtures

package struct EmptyHarnessSetupService: AgentMonitorSetupServing, Sendable {
    package init() {}

    private func emptyReport() -> HarnessEnvironmentReport {
        HarnessEnvironmentReport(
            repo: HarnessEnvironmentReport.RepoStatus(
                status: "ready",
                repoDir: "/tmp/agent-monitor-test/runtime",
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
            homeDir: "/tmp/agent-monitor-test",
            repoDir: "/tmp/agent-monitor-test/runtime",
            backupDir: "/tmp/agent-monitor-test/backups",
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
        let plan = emptyPlan(operation: "setup")
        return HarnessApplyOutcome(
            plan: plan,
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
        let plan = emptyPlan(operation: "uninstall")
        return HarnessApplyOutcome(
            plan: plan,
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
        if confirmation.isUninstall {
            return try await applyUninstall(harnesses: confirmation.targetHarnesses)
        }
        return try await applySetup(harnesses: confirmation.targetHarnesses, sync: false)
    }
}

// MARK: - Offscreen Mac Top Light Panel Sampling

@MainActor
package enum MacLightPanelSamples {
    package static let area = NSRect(x: -16000, y: -16000, width: 5000, height: 5000)

    package static var visibleFrames: [NSRect] {
        NSApp.windows.filter { $0 is MenuBarLightPanel && $0.isVisible && area.intersects($0.frame) }
            .map(\.frame).sorted { $0.minX < $1.minX }
    }

    private static func strip(at frame: NSRect) throws -> MenuBarLightBandView {
        let panel = NSApp.windows.first { $0 is MenuBarLightPanel && $0.isVisible && $0.frame == frame }
        return try XCTUnwrap(panel?.contentView as? MenuBarLightBandView)
    }

    package static func model(at frame: NSRect) throws -> CAGradientLayer {
        try strip(at: frame).band
    }

    /// Freeze all requested windows in one transaction so each sample sees the
    /// same instant. Reading the model alone misses pulses and tint transitions.
    package static func withPresentation<Result>(
        frames: [NSRect], at time: CFTimeInterval, sample: ([CAGradientLayer]) throws -> Result
    ) throws -> Result {
        let strips = try frames.map { try strip(at: $0) }
        let clocks = try strips.map { strip in
            let root = try XCTUnwrap(strip.layer)
            return (root: root, speed: root.speed, offset: root.timeOffset)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for clock in clocks {
            clock.root.speed = 0
            clock.root.timeOffset = time
        }
        CATransaction.commit()
        CATransaction.flush()
        defer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for clock in clocks {
                clock.root.speed = clock.speed
                clock.root.timeOffset = clock.offset
            }
            CATransaction.commit()
        }
        return try sample(strips.map { try XCTUnwrap($0.band.presentation()) })
    }
}

// MARK: - Mac Menu Bar Settings & Multi-Screen Display Fixtures

@MainActor
package struct MacMenuBarSettingsFixture {
    package static let standard = NSSize(width: 960, height: 720)
    package static let legacy = NSSize(width: 820, height: 640)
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
        self.init(store: store, backend: backend)
    }

    package init(store: DeckStore, backend: any HotkeyPlatformBackend = NoopHotkeyPlatformBackend()) {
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
        self.onboarding = HarnessOnboardingController(service: EmptyHarnessSetupService())
        self.updater = AppUpdater.live(onTerminateForInstall: {})
    }

    package func host(
        size: NSSize = Self.minimum,
        appearance: NSAppearance.Name? = nil,
        screenInventory: ScreenInventoryMonitor? = nil
    ) -> OffscreenViewHost<SettingsWindowView> {
        let resolvedInventory = screenInventory ?? MacLightDisplayFixture.Screens().makeInventory()
        return OffscreenViewHost(
            rootView: SettingsWindowView(
                store: store, permissions: permissions, hotkeyCenter: hotkeys,
                navigation: navigation, loginManager: login, harnessOnboarding: onboarding,
                updater: updater, visibility: DeckWindowVisibility(isVisible: true),
                screenInventory: resolvedInventory
            ),
            size: size, appearance: appearance
        )
    }
}

@MainActor
package struct MacLightDisplayFixture {
    package static let windowManagerPID: pid_t = 77
    package static let builtIn = ConnectedDisplayInfo(
        identity: .init(uuid: "A"), displayID: 1, name: "内置屏幕",
        frame: NSRect(x: -15000, y: -15000, width: 900, height: 700),
        isPrimary: true, isBuiltIn: true, positionLabel: nil
    )
    package static let external = ConnectedDisplayInfo(
        identity: .init(uuid: "B"), displayID: 2, name: "外接屏幕",
        frame: NSRect(x: -14100, y: -15000, width: 1200, height: 800),
        isPrimary: false, isBuiltIn: false, positionLabel: nil
    )
    package static let projector = ConnectedDisplayInfo(
        identity: .init(uuid: "C"), displayID: 3, name: "投影仪",
        frame: NSRect(x: -12900, y: -15000, width: 800, height: 600),
        isPrimary: false, isBuiltIn: false, positionLabel: nil
    )
    package static let externalBar = NSRect(x: -14100, y: -14224, width: 1200, height: 24)
    package static let builtInBar = NSRect(x: -15000, y: -14324, width: 900, height: 24)
    package static let projectorBar = NSRect(x: -12900, y: -14424, width: 800, height: 24)

    // Quartz uses the primary display's top left as its origin. B extends 100 pt above A.
    package static let windowA = window(CGRect(x: 0, y: 0, width: 900, height: 700), number: 1)
    package static let windowB = window(CGRect(x: 900, y: -100, width: 1200, height: 800), number: 2)
    package static let backdropLayer = Int(CGWindowLevelForKey(.desktopWindow)) + 1
    package static let backdropA = window(
        CGRect(x: 0, y: 0, width: 900, height: 700),
        layer: backdropLayer, owner: windowManagerPID, number: 80
    )
    package static let backdropB = window(
        CGRect(x: 900, y: -100, width: 1200, height: 800),
        layer: backdropLayer, owner: windowManagerPID, number: 81
    )

    package static func window(
        _ bounds: CGRect,
        layer: Int = 0,
        alpha: Double = 1,
        onScreen: Bool = true,
        owner: pid_t = 42,
        number: CGWindowID = 3
    ) -> NSDictionary {
        [
            kCGWindowOwnerPID as String: owner,
            kCGWindowNumber as String: number,
            kCGWindowBounds as String: bounds.dictionaryRepresentation,
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowIsOnscreen as String: onScreen
        ]
    }

    @MainActor
    package final class Screens {
        package var environment = ScreenEnvironment(displays: [MacLightDisplayFixture.builtIn])
        package var windows: [NSDictionary]? = []
        package var windowReadsAllowed = true
        package var frontmostPID: pid_t? = 42
        package var fullScreen = true

        package init() {}

        package func makeInventory() -> ScreenInventoryMonitor {
            ScreenInventoryMonitor(
                readEnvironment: { self.environment },
                readPresentation: { (self.frontmostPID, self.fullScreen) },
                isWindowManager: { $0 == MacLightDisplayFixture.windowManagerPID },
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
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(MacLightPanelSamples.area) }) else {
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

    package func startWork() {
        settings.store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T10:00:00Z", sessions: [
            MonitorFixtureFactory.aggregate(
                id: "claude:work",
                harness: TestHarnessFixtures.claude,
                state: .working,
                cwd: "/tmp",
                title: "Working"
            )
        ]))
    }

    package func connect(_ displays: [ConnectedDisplayInfo]) {
        screens.environment.displays = displays
        inventory.refresh()
    }

    package func connect(_ devices: [ScreenDisplayIdentity.OnlineDisplay], primary: UInt32 = 1) {
        screens.environment.displays = ScreenDisplayIdentity.connectedDisplays(online: devices, primary: primary)
        inventory.refresh()
    }

    package func checkWindows(_ rows: [NSDictionary]?, _ expected: [NSRect], line: UInt = #line) {
        screens.windows = rows
        inventory.refresh()
        XCTAssertEqual(visibleFrames, expected, line: line)
    }

    package func receiveQuestion(at date: Date) {
        let timestamp = date.ISO8601Format()
        let question = MonitorFixtureFactory.aggregate(
            id: "claude:question",
            harness: TestHarnessFixtures.claude,
            state: .waitingInput,
            cwd: "/tmp",
            title: "Question",
            updatedAt: timestamp
        )
        settings.store.ingestSnapshot(MonitorSnapshot(capturedAt: timestamp, sessions: [question]))
    }

    package func opacity(at time: CFTimeInterval, frame: NSRect = Self.builtInBar) throws -> Float {
        try MacLightPanelSamples.withPresentation(frames: [frame], at: time) { try XCTUnwrap($0.first).opacity }
    }

    package func stripColor(at frame: NSRect = Self.builtInBar) throws -> String {
        let strip = try MacLightPanelSamples.model(at: frame)
        let tint = try XCTUnwrap((strip.colors as? [CGColor])?.first)
        let rgb = try XCTUnwrap(NSColor(cgColor: tint)?.usingColorSpace(.sRGB))
        return [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            .map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
    }

    package var visibleFrames: [NSRect] { MacLightPanelSamples.visibleFrames }

    package static func settingPrimary(_ display: ConnectedDisplayInfo, _ primary: Bool) -> ConnectedDisplayInfo {
        ConnectedDisplayInfo(
            identity: display.identity,
            displayID: display.displayID,
            name: display.name,
            frame: display.frame,
            isPrimary: primary,
            isBuiltIn: display.isBuiltIn,
            positionLabel: display.positionLabel
        )
    }

    package func shutdown() {
        subscription.cancel()
        controller.stop()
    }
}

// MARK: - Offscreen Host Convenience Helpers for Lighting & Multi-Screen UI

@MainActor
package extension OffscreenViewHost where Content == SettingsWindowView {
    func press(_ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let control = try XCTUnwrap(findAccessibilityElement(exactLabel: label), label, file: file, line: line)
        XCTAssertTrue(control.accessibilityPerformPress(), label, file: file, line: line)
        pumpLayout()
    }

    func settingsDetailScrollView(
        containing label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> NSScrollView {
        let control = try XCTUnwrap(findControl(exactLabel: label), "缺少控件「\(label)」", file: file, line: line)
        return try XCTUnwrap(control.enclosingScrollView, "找不到「\(label)」所在的滚动区域", file: file, line: line)
    }

    func isChecked(_ name: String, line: UInt = #line) throws -> Bool? {
        let label = "在「\(name)」展示顶部灯带"
        let toggle = try XCTUnwrap(findControl(exactLabel: label, subrole: .switch), label, line: line)
        return (toggle.accessibilityValue() as? NSNumber)?.boolValue
    }
}

@MainActor
private final class LightingMenuObserver: NSObject {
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

@MainActor
package extension OffscreenViewHost where Content == MenuBarPopoverView {
    // SwiftUI creates the NSMenu on demand. Dismiss it after AppKit enters the tracking loop
    // so the test can perform the real menu action without waiting for a mouse click.
    func openLightingMenu() throws -> NSMenu {
        let button = try XCTUnwrap(findAccessibilityElements(role: .menuButton, labelContains: "灯效，").first)
        let observer = LightingMenuObserver()
        NotificationCenter.default.addObserver(
            observer,
            selector: #selector(LightingMenuObserver.capture(_:)),
            name: NSMenu.didBeginTrackingNotification,
            object: nil
        )
        defer { NotificationCenter.default.removeObserver(observer) }
        // Bound the tracking loop if AppKit does not deliver the notification.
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
