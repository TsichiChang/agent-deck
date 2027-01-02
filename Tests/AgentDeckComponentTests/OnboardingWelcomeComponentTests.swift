import os
import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import AppKit
import SwiftUI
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

@MainActor
final class OnboardingWelcomeComponentTests: XCTestCase {
    private typealias Host = OffscreenViewHost<OnboardingWelcomeView>

    private final class MockOnboardingLoginManager: OnboardingLoginManaging {
        @Published var isEnabled = false
        var requiresApproval: Bool { isEnabled }
        var statusNote: String? { nil }
        var settingsOpened = false
        func refresh() {}
        func setEnabled(_ enabled: Bool) { isEnabled = enabled }
        func openLoginItemsSettings() { settingsOpened = true }
    }

    private func makeStore(
        keyboard: Bool = false,
        hostResolver: any SessionHostResolving = PassthroughHostResolver()
    ) -> DeckStore {
        DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: hostResolver,
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(keyboard)
        )
    }

    private func makeQuickStartStore() -> DeckStore {
        makeStore(
            hostResolver: LayeredStaticHostResolver(hostBySessionID: [
                "claude:t3": .t3(T3ThreadIdentity(threadId: "t3", workspaceRoot: "/tmp/alpha"))
            ])
        )
    }

    private func permissions() -> DeckPermissionsMonitor {
        DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            signingStatus: .adHoc
        )
    }

    private func makeDeckHost(
        store: DeckStore,
        flow: OnboardingCoordinator,
        size: NSSize = DeckWindowLayout.minimumContentSize,
        appearance: NSAppearance.Name = .aqua
    ) throws -> OffscreenViewHost<some View> {
        let (defaults, suite) = OnboardingSettingsTestFactories.makeIsolatedUserDefaults(prefix: "org.agentdeck.tests.quickstart")
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        return OffscreenViewHost(
            rootView: DeckView(store: store, onboarding: flow, permissions: permissions())
                .defaultAppStorage(defaults),
            size: size,
            appearance: appearance
        )
    }

    private func press(_ text: String, in host: Host) throws {
        let button = try XCTUnwrap(host.findAccessibilityElement(exactLabel: text, role: .button), text)
        let frame = host.window.convertFromScreen(button.accessibilityFrame())
        XCTAssertTrue(host.window.contentLayoutRect.contains(frame), "\(text): \(frame)")
        XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), 24, text)
        XCTAssertTrue(button.accessibilityPerformPress(), text)
        host.pumpLayout()
    }

    private func toggle(_ label: String, in host: Host) throws {
        let control = try XCTUnwrap(host.findControl(exactLabel: label, role: .checkBox, subrole: .switch))
        XCTAssertTrue(control.canBecomeKeyView)
        XCTAssertFalse(control.focusRingMaskBounds.isEmpty)
        XCTAssertTrue(host.makeFirstResponder(control))
        XCTAssertTrue(control.accessibilityPerformPress())
        host.pumpLayout()
    }

    private func sheetElement(_ text: String, in host: Host) throws -> OffscreenAccessibilityElement {
        let view = try XCTUnwrap(host.window.attachedSheet?.contentView)
        func find(_ node: OffscreenAccessibilityElement) -> OffscreenAccessibilityElement? {
            if node.searchableTextCandidates().contains(text) { return node }
            for child in node.accessibilityChildren() {
                if let match = find(OffscreenAccessibilityElement(object: child)) { return match }
            }
            return nil
        }
        return try XCTUnwrap(find(OffscreenAccessibilityElement(object: view)), text)
    }

    private func save(_ data: @autoclosure () throws -> Data, as name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["AGENTDECK_WELCOME_SCREENSHOTS"] else { return }
        let png = try data()
        XCTAssertFalse(png.isEmpty)
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    private func captureDashboard(
        _ name: String,
        host: OffscreenViewHost<some View>,
        appearance: NSAppearance.Name
    ) throws {
        guard let path = ProcessInfo.processInfo.environment["AGENTDECK_DASHBOARD_SNAPSHOTS"] else { return }
        let size = host.window.contentLayoutRect.size
        let theme = appearance == .aqua ? "light" : "dark"
        let file = "\(name)-\(theme)-\(Int(size.width))x\(Int(size.height)).png"
        let data = host.renderSnapshotData()
        XCTAssertFalse(data.isEmpty)
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(file))
    }

    private func checkWelcomeLayout(_ host: Host, expected: [String], name: String) throws {
        host.pumpLayout()
        let elements = host.findAccessibilityElements()
        let labels = Set(elements.flatMap { $0.searchableTextCandidates() })
        for label in expected { XCTAssertTrue(labels.contains(label), "\(name) \(label)") }
        XCTAssertLessThanOrEqual(elements.filter { $0.accessibilityRole() == .checkBox }.count, 4)
        let bounds = host.window.contentLayoutRect
        for item in elements where item.accessibilityLabel() != nil {
            let rect = host.window.convertFromScreen(item.accessibilityFrame())
            if rect.isEmpty { continue }
            XCTAssertTrue(bounds.contains(rect), "\(name) \(item.accessibilityLabel() ?? "") \(rect)")
            if item.accessibilityRole() == .button {
                XCTAssertGreaterThanOrEqual(min(rect.width, rect.height), 24, "\(name) \(rect)")
            }
        }
        try save(host.renderSnapshotData(), as: name)
    }

    private func t3SessionFrame(in host: OffscreenViewHost<some View>) throws -> NSRect {
        let session = try XCTUnwrap(host.accessibleControls().first {
            $0.accessibilityIdentifier() == "session-deck-card-t3:t3"
        })
        return host.window.convertFromScreen(session.accessibilityFrame())
    }

    private func ingestT3(_ store: DeckStore) {
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:05:00.000Z", sessions: [
            MonitorFixtureFactory.aggregate(id: "claude:t3", harness: .claude, state: .working, cwd: "/tmp/alpha", title: "Review API changes")
        ]))
    }

    private func makeInspection(
        harness: DeckHarness,
        executablePath: String?,
        usesCLI: Bool? = true,
        hasConfigDir: Bool,
        defaultSelected: Bool,
        status: HarnessHealthStatus
    ) -> HarnessInspection {
        let path = "/Users/test/.\(harness.rawValue)/config.json"
        return HarnessInspection(
            harness: harness,
            executablePath: executablePath,
            usesCLI: usesCLI,
            configDirs: [HarnessConfigDirState(path: "/Users/test/.\(harness.rawValue)", exists: hasConfigDir)],
            hasConfigDir: hasConfigDir,
            defaultSelected: defaultSelected,
            status: status,
            hasManagedConfig: status == .installed,
            files: [
                HarnessFileInspection(
                    role: "config",
                    path: path,
                    exists: status == .installed || hasConfigDir,
                    status: status,
                    hasManagedConfig: status == .installed,
                    reason: nil,
                    manualGuidance: nil
                )
            ],
            conflicts: [],
            invalidFiles: [],
            manualGuidance: []
        )
    }

    // MARK: - Onboarding Welcome Wizard Steps (14 tests)

    func testFirstScanSupportsRetryThenContinuationWithoutAnyDetectedTools() async throws {
        let flow = OnboardingCoordinator(
            store: makeStore(),
            harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: []))
        )
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: DeckWindowLayout.minimumContentSize)
        defer { host.teardown() }
        XCTAssertFalse(host.firstResponder is NSTextView)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "正在同步内置监控组件…"))
        var failedOnce = false
        await flow.prepare {
            if !failedOnce {
                failedOnce = true
                throw AgentMonitorRuntimeError(message: "无法同步")
            }
            return .bundledDefault
        }
        host.pumpLayout()
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "无法同步"))
        try press("重试", in: host)
        await LayeredTestWait.waitUntil { flow.monitorPhase == .ready }
        host.pumpLayout()
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "未检测到需要接入的本机工具"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "T3 Code"))
        try press("下一步", in: host)
        XCTAssertEqual(flow.welcomeStep, .lighting)
        try press("跳过", in: host)
        XCTAssertNil(flow.welcomeStep)
    }

    func testSelectionPreviewCancellationAndConfirmedDSHRestartThroughHeartbeat() async throws {
        let dsh = DeckHarness.dshDesktop
        let config = HarnessFileInspection(
            role: "config",
            path: "/Users/test/Library/Application Support/DeepSeek Harness Desktop/profiles/default/config.json",
            exists: true,
            status: .notInstalled,
            hasManagedConfig: false
        )
        let service = StubSetupService(initialHarnesses: [
            HarnessInspection(harness: .claude, hasConfigDir: true, defaultSelected: true),
            HarnessInspection(harness: dsh, usesCLI: false, hasConfigDir: true, defaultSelected: true, files: [config])
        ])
        let store = makeStore()
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController(service: service))
        await flow.prepare { .bundledDefault }
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: DeckWindowLayout.minimumContentSize)
        defer { host.teardown() }
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "不修改提示词").isEmpty)
        let checkbox = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "Claude Code", role: .checkBox))
        XCTAssertTrue(checkbox.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(flow.selectedHarnesses, [dsh])
        try press("预览改动", in: host)
        await LayeredTestWait.waitUntil { host.window.attachedSheet != nil }
        host.pumpLayout()
        _ = try sheetElement(service.backupDir, in: host)
        let path = try sheetElement(config.path, in: host)
        XCTAssertGreaterThan(path.accessibilityFrame().height, 20, "Long paths should wrap instead of truncating")
        let expand = try sheetElement("查看内容", in: host)
        XCTAssertGreaterThanOrEqual(expand.accessibilityFrame().height, 24)
        XCTAssertTrue(expand.accessibilityPerformPress())
        host.pumpLayout()
        _ = try sheetElement(#"{"agentMonitor": true}"#, in: host)
        XCTAssertTrue(try sheetElement("取消", in: host).accessibilityPerformPress())
        await LayeredTestWait.waitUntil { host.window.attachedSheet == nil }
        XCTAssertTrue(service.applySetupCalls.isEmpty)
        try press("预览改动", in: host)
        await LayeredTestWait.waitUntil { host.window.attachedSheet != nil }
        host.pumpLayout()
        XCTAssertTrue(try sheetElement("确认写入", in: host).accessibilityPerformPress())
        await LayeredTestWait.waitUntil { host.window.attachedSheet == nil && !flow.harnesses.isBusy }
        host.pumpLayout()
        XCTAssertEqual(service.applySetupCalls, [[dsh]])
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "需重启").isEmpty)
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "完全退出并重新打开 DSH Desktop").isEmpty)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:06:00.000Z", sessions: [
            MonitorFixtureFactory.aggregate(
                id: "dsh-desktop:live",
                harness: dsh,
                state: .working,
                cwd: "/tmp",
                title: "DSH",
                updatedAt: Date().addingTimeInterval(2).ISO8601Format()
            )
        ]))
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "已连通").isEmpty)
        try press("下一步", in: host)
        XCTAssertEqual(flow.welcomeStep, .lighting)
    }

    func testNoKeyboardCanTryActualLightBeforeOptingIn() async throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let store = fixture.settings.store
        XCTAssertTrue(store.edit(.menuBarIconEnabled(false)))
        let flow = OnboardingCoordinator(
            store: store,
            harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
            reduceTransparency: { false }
        )
        flow.showStep(.lighting)
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: DeckWindowLayout.minimumContentSize)
        defer { host.teardown() }
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "MADE90").isEmpty)
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "设置 → 灯光 → Mac 顶部灯带").isEmpty)
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "屏幕顶边").isEmpty)
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "窗口内预览").isEmpty)
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "选中屏幕").isEmpty)
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "菜单栏会亮起").isEmpty)
        let previous = store.preferences
        let frame = MacLightDisplayFixture.builtInBar
        try press("试灯", in: host)
        let panel = try XCTUnwrap(NSApp.windows.first { $0 is MenuBarLightPanel && $0.frame == frame && $0.isVisible })
        let layer = try XCTUnwrap(panel.contentView?.layer)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 24,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        layer.render(in: context.cgContext)
        let middle = try XCTUnwrap(bitmap.colorAt(x: 450, y: 12))
        XCTAssertGreaterThan(middle.alphaComponent, 0.01)
        try save(XCTUnwrap(bitmap.representation(using: .png, properties: [:])), as: "mac-light-panel")
        XCTAssertEqual(store.preferences, previous)
        await LayeredTestWait.waitUntil(timeout: .seconds(5)) { !panel.isVisible }
        XCTAssertFalse(panel.isVisible)
        try toggle("Mac 顶部灯带", in: host)
        XCTAssertTrue(flow.macLightEnabled)
        XCTAssertFalse(flow.made90Enabled)
        try press("下一步", in: host)
        XCTAssertEqual(flow.welcomeStep, .installation)
    }

    func testHiddenMacLightNeedsVisibleAlternativeOrExplicitSkipAndRespondsToSystemChanges() async throws {
        for useDot in [true, false] {
            let store = makeStore()
            store.edit(.menuBarIconEnabled(false))
            store.edit(.menuBarStyle(.iconOnly))
            var hidden = true
            let flow = OnboardingCoordinator(
                store: store,
                harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
                bundleURL: URL(fileURLWithPath: "/Applications/AgentDeck.app"),
                reduceTransparency: { hidden }
            )
            await flow.prepare { .bundledDefault }
            flow.skipWelcome()
            flow.setLighting(.mac, enabled: true)
            XCTAssertEqual(flow.quickStart, .pending)
            XCTAssertEqual(flow.remaining, [.lighting])
            func changeTransparency(_ value: Bool) async {
                hidden = value
                NSWorkspace.shared.notificationCenter.post(
                    name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                    object: nil
                )
                await LayeredTestWait.waitUntil { flow.reduceTransparencyEnabled == value }
            }
            await changeTransparency(false)
            XCTAssertEqual(flow.quickStart, .completed)
            await changeTransparency(true)
            XCTAssertEqual(flow.quickStart, .pending)
            flow.showStep(.lighting)
            let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: DeckWindowLayout.minimumContentSize)
            defer { host.teardown() }
            try press(useDot ? "使用菜单栏光点" : "暂不设置提醒", in: host)
            flow.finishWelcome()
            XCTAssertTrue(store.preferences.menuBarLightEnabled, "Preserve the saved strip preference")
            XCTAssertEqual(store.preferences.menuBarIconEnabled, useDot)
            XCTAssertEqual(store.preferences.menuBarStyle, useDot ? .statusDot : .iconOnly)
            XCTAssertEqual(flow.quickStart, .completed)
            XCTAssertTrue(flow.remaining.isEmpty)
            if useDot {
                store.edit(.menuBarIconEnabled(false))
                XCTAssertEqual(flow.remaining, [.lighting])
            }
        }
    }

    func testReducedTransparencyExplainsFallbackAndKeyboardCanStillBeTested() throws {
        let store = makeStore(keyboard: true)
        var preview: AmbientPreviewRequest?
        store.ambientPreviewRequested = { preview = $0 }
        let flow = OnboardingCoordinator(
            store: store,
            harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
            reduceTransparency: { true }
        )
        flow.showStep(.lighting)
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: DeckWindowLayout.minimumContentSize)
        defer { host.teardown() }
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "菜单栏状态光点").isEmpty)
        let keyboardHelp = try XCTUnwrap(host.findControl(exactLabel: "同步到 MADE90 键盘")?.accessibilityHelp())
        XCTAssertTrue(keyboardHelp.contains("恢复原厂灯效"))
        XCTAssertTrue(keyboardHelp.contains("设置 → 灯光 → MADE90 键盘"))
        try toggle("同步到 MADE90 键盘", in: host)
        try press("键盘试灯", in: host)
        XCTAssertNotNil(preview)
        XCTAssertNil(store.surfaceSnapshot.menuBarLightPreview)
        XCTAssertFalse(flow.macLightEnabled)
        try press("上一步", in: host)
        XCTAssertEqual(flow.welcomeStep, .harnesses)
    }

    func testRelocationAndLoginApprovalAllowEnteringDashboardWithoutChangingInstallation() throws {
        let flow = OnboardingCoordinator(
            store: makeStore(),
            harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
            bundleURL: URL(fileURLWithPath: "/Users/test/Downloads/AgentDeck.app")
        )
        let login = MockOnboardingLoginManager()
        flow.bindLoginManager(login)
        flow.showStep(.installation)
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: DeckWindowLayout.minimumContentSize)
        defer { host.teardown() }
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "在访达中显示", role: .button))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "打开应用程序", role: .button))
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "菜单栏").isEmpty)
        try toggle("登录时自动启动", in: host)
        XCTAssertTrue(login.isEnabled)
        try press("打开登录项", in: host)
        XCTAssertTrue(login.settingsOpened)
        try press("上一步", in: host)
        XCTAssertEqual(flow.welcomeStep, .lighting)
        try press("下一步", in: host)
        try press("进入控制台", in: host)
        XCTAssertNil(flow.welcomeStep)
        XCTAssertTrue(flow.remaining.contains(.moveToApplications))
    }

    func testEscapeLeavesEachStepFromTheWindowKeyboardPath() throws {
        let flow = OnboardingCoordinator(
            store: makeStore(),
            harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
            reduceTransparency: { false }
        )
        for step in OnboardingCoordinator.Step.allCases {
            flow.showStep(step)
            let host = Host(rootView: OnboardingWelcomeView(coordinator: flow))
            defer { host.teardown() }
            if step == .lighting {
                let light = try XCTUnwrap(host.findControl(exactLabel: "Mac 顶部灯带", subrole: .switch))
                XCTAssertTrue(host.makeFirstResponder(light))
            }
            let escape = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: host.window.windowNumber, context: nil,
                characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
                isARepeat: false, keyCode: 53
            ))
            host.window.performKeyEquivalent(with: escape)
            host.pumpLayout()
            XCTAssertNil(flow.welcomeStep, "\(step)")
        }
    }

    func testWelcomeFitsAllWindowSizesInBothAppearances() async throws {
        let tools = HarnessCatalog.bundledDefault.definitions.map {
            HarnessInspection(harness: $0.id, hasConfigDir: true, defaultSelected: true)
        }
        for size in OnboardingTestLayout.sizes {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let store = makeStore()
                let flow = OnboardingCoordinator(
                    store: store,
                    harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: tools)),
                    bundleURL: URL(fileURLWithPath: "/Users/test/Downloads/AgentDeck.app"),
                    reduceTransparency: { false }
                )
                let login = MockOnboardingLoginManager()
                login.isEnabled = true
                flow.bindLoginManager(login)
                let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: size, appearance: appearance)
                defer { host.teardown() }
                let name = "\(Int(size.width))x\(Int(size.height))-\(appearance == .aqua ? "light" : "dark")"
                try checkWelcomeLayout(host, expected: ["正在同步内置监控组件…"], name: "\(name)-sync")
                await flow.prepare { .bundledDefault }
                let names = tools.map { $0.harness.displayName }
                try checkWelcomeLayout(host, expected: names + ["预览改动", "T3 Code"], name: "\(name)-tools")
                if size == DeckWindowLayout.minimumContentSize {
                    try press("预览改动", in: host)
                    await LayeredTestWait.waitUntil { host.window.attachedSheet != nil }
                    host.pumpLayout(duration: 0.3)
                    let sheet = try XCTUnwrap(host.window.attachedSheet?.contentView)
                    XCTAssertLessThanOrEqual(sheet.bounds.height, size.height)
                    let image = try XCTUnwrap(sheet.bitmapImageRepForCachingDisplay(in: sheet.bounds))
                    sheet.cacheDisplay(in: sheet.bounds, to: image)
                    try save(XCTUnwrap(image.representation(using: .png, properties: [:])), as: "\(name)-confirmation")
                    XCTAssertTrue(try sheetElement("取消", in: host).accessibilityPerformPress())
                    await LayeredTestWait.waitUntil { host.window.attachedSheet == nil }
                }
                try press("稍后接入", in: host)
                try press("试灯", in: host)
                XCTAssertNotNil(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).lightBar)
                try checkWelcomeLayout(host, expected: ["Mac 顶部灯带"], name: "\(name)-mac-preview")
                try press("下一步", in: host)
                try checkWelcomeLayout(host, expected: ["打开登录项"], name: "\(name)-installation")
            }
        }
    }

    func testRescanMakesTheEntireBatchSelectionExplicit() async throws {
        let service = StubSetupService(initialHarnesses: [])
        let flow = OnboardingCoordinator(store: makeStore(), harnesses: HarnessOnboardingController(service: service))
        await flow.prepare { .bundledDefault }
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow))
        defer { host.teardown() }
        let detected = HarnessCatalog.bundledDefault.definitions.map {
            HarnessInspection(harness: $0.id, hasConfigDir: true, defaultSelected: $0.id != .claude)
        }
        service.setHarnesses(detected)
        try press("重新检测", in: host)
        await LayeredTestWait.waitUntil { !flow.projection.detectedHarnesses.isEmpty }
        host.pumpLayout()
        let expectedSelectedCount = detected.filter(\.defaultSelected).count
        XCTAssertGreaterThanOrEqual(expectedSelectedCount, 6)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "已选 \(expectedSelectedCount) 项"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "暂不接入"))
    }

    func testReopenInstructionsFollowMenuBarStyleAndDockMode() {
        let store = makeStore()
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController())
        flow.showStep(.installation)
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow))
        defer { host.teardown() }
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "数字").isEmpty)
        store.edit(.menuBarStyle(.statusDot))
        host.pumpLayout()
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "数字").isEmpty)
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "光点").isEmpty)
        store.edit(.menuBarStyle(.iconOnly))
        host.pumpLayout()
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "光点").isEmpty)
        store.edit(.menuBarIconEnabled(false))
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "程序坞").isEmpty)
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "⌘").isEmpty)
    }

    func testMultipleKeyboardInterfacesBlockTrialAndChecklistUntilOnlyOneRemains() async throws {
        let count = OSAllocatedUnfairLock(initialState: 2)
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: Made90PresenceProbe(candidateCount: { count.withLock { $0 } })
        )
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController(), reduceTransparency: { false })
        flow.showStep(.lighting)
        flow.setLighting(.made90, enabled: true)
        var preview: AmbientPreviewRequest?
        store.ambientPreviewRequested = { preview = $0 }
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: DeckWindowLayout.minimumContentSize)
        defer { host.teardown() }
        XCTAssertTrue(host.findControl(exactLabel: "同步到 MADE90 键盘")?.accessibilityHelp()?.contains("保留一个连接") == true)
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "键盘试灯"))
        flow.previewLighting(.made90)
        XCTAssertNil(preview)
        XCTAssertTrue(flow.remaining.contains(.lighting))
        count.withLock { $0 = 1 }
        try press("重新检测", in: host)
        await LayeredTestWait.waitUntil { !flow.remaining.contains(.lighting) }
        host.pumpLayout()
        XCTAssertFalse(host.findControl(exactLabel: "同步到 MADE90 键盘")?.accessibilityHelp()?.contains("保留一个连接") == true)
        try press("键盘试灯", in: host)
        XCTAssertNotNil(preview)
        XCTAssertFalse(flow.remaining.contains(.lighting))
    }

    func testTabAndBackTabTraverseAllThreeWelcomeSteps() async throws {
        let service = StubSetupService(initialHarnesses: [HarnessInspection(harness: .claude, defaultSelected: true)])
        let flow = OnboardingCoordinator(
            store: makeStore(keyboard: true),
            harnesses: HarnessOnboardingController(service: service),
            bundleURL: URL(fileURLWithPath: "/Users/test/Downloads/AgentDeck.app"),
            reduceTransparency: { false }
        )
        await flow.prepare { .bundledDefault }
        flow.bindLoginManager(MockOnboardingLoginManager())
        let steps: [(OnboardingCoordinator.Step, [String])] = [
            (.harnesses, ["重新检测", "Claude Code", "跳过", "稍后接入", "预览改动"]),
            (.lighting, ["Mac 顶部灯带", "试灯", "同步到 MADE90 键盘", "跳过", "上一步", "下一步"]),
            (.installation, ["在访达中显示", "打开应用程序", "登录时自动启动", "跳过", "上一步", "进入控制台"])
        ]
        for (step, order) in steps {
            flow.showStep(step)
            let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: DeckWindowLayout.minimumContentSize)
            defer { host.teardown() }
            host.window.recalculateKeyViewLoop()
            func hasFocus(_ label: String) throws -> Bool {
                host.pumpLayout(duration: 0.01)
                guard let focused = host.firstResponder as? NSView else { return false }
                let rect = focused.convert(focused.bounds, to: nil)
                let element = try XCTUnwrap(host.findAccessibilityElement(exactLabel: label), label)
                let frame = host.window.convertFromScreen(element.accessibilityFrame())
                return frame.contains(NSPoint(x: rect.midX, y: rect.midY))
            }
            if try !hasFocus(order[0]) { host.window.selectNextKeyView(nil) }
            for label in order {
                XCTAssertTrue(try hasFocus(label), label)
                host.window.selectNextKeyView(nil)
            }
            XCTAssertTrue(try hasFocus(order[0]), order[0])
            for label in order.reversed() {
                host.window.selectPreviousKeyView(nil)
                XCTAssertTrue(try hasFocus(label), label)
            }
        }
    }

    func testLightingStepDetectsKeyboardOnEntryAndUnplugWhileVisible() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: Made90PresenceProbe(candidateCount: { count.withLock { $0 } })
        )
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController())
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow))
        defer { host.teardown() }
        count.withLock { $0 = 1 }
        flow.showStep(.lighting)
        host.pumpLayout()
        await LayeredTestWait.waitUntil { flow.made90Detected }
        host.pumpLayout()
        XCTAssertNotNil(host.findControl(exactLabel: "同步到 MADE90 键盘"))
        count.withLock { $0 = 0 }
        await LayeredTestWait.waitUntil { !flow.made90Detected }
        host.pumpLayout()
        XCTAssertNil(host.findControl(exactLabel: "同步到 MADE90 键盘"))
    }

    func testConflictPreviewExplainsSkippedFileForSingleAndMixedPlans() throws {
        let dsh = DeckHarness.dsh
        let conflict = HarnessPlannedFile(
            harness: dsh,
            role: "web",
            path: "/tmp/cordis.patch.yml",
            exists: true,
            action: .skip,
            status: "conflict"
        )
        let create = HarnessPlannedFile(
            harness: .claude,
            role: "config",
            path: "/tmp/settings.json",
            exists: false,
            action: .create,
            status: "planned"
        )
        for files in [[conflict], [create, conflict]] {
            let mixed = files.count > 1
            let plan = HarnessOperationPlan(
                operation: "setup",
                homeDir: "/tmp",
                repoDir: "/tmp",
                backupDir: "/tmp/backups",
                files: files,
                hasChanges: mixed,
                needsBackup: false,
                hasConflicts: true,
                hasErrors: false
            )
            let confirmation = HarnessPreviewConfirmation(plan: plan, targetHarnesses: files.map(\.harness))
            let host = OffscreenViewHost(
                rootView: HarnessSetupPreviewSheet(
                    confirmation: confirmation,
                    catalog: .bundledDefault,
                    isBusy: false,
                    errorMessage: nil,
                    onCancel: {},
                    onConfirm: {}
                ),
                size: NSSize(width: 540, height: 680)
            )
            defer { host.teardown() }
            XCTAssertTrue(host.findAccessibilityElements(labelContains: "所有目标配置已是最新").isEmpty)
            XCTAssertFalse(host.findAccessibilityElements(labelContains: "配置冲突").isEmpty)
            XCTAssertFalse(host.findAccessibilityElements(labelContains: "请检查").isEmpty)
            XCTAssertFalse(host.findAccessibilityElements(labelContains: mixed ? "1 个文件" : "不会写入").isEmpty)
            XCTAssertEqual(confirmation.canConfirm, mixed)
        }
    }

    // MARK: - Dashboard Quick Start & First Close Hint (7 tests)

    func testWelcomeAndSettingsShareLoginApprovalChangesWithoutOpeningSettings() throws {
        let store = makeQuickStartStore()
        let flow = OnboardingCoordinator(
            store: store,
            harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: []))
        )
        var approved = false
        let manager = LaunchAtLoginManager(statusProvider: { approved ? .enabled : .requiresApproval })
        let settings = SettingsWindowController(
            store: store,
            permissions: permissions(),
            hotkeyCenter: HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend()),
            harnessOnboarding: flow.harnesses,
            updater: OnboardingSettingsTestFactories.makeInertUpdater(),
            screenInventory: ScreenInventoryMonitor(),
            loginManager: manager,
            presentWindow: OnboardingSettingsTestFactories.offscreenSettingsWindowPresenter
        )
        settings.bindLoginManager(to: flow)
        XCTAssertTrue(flow.loginManager === manager)
        XCTAssertTrue(manager.isEnabled)
        XCTAssertTrue(manager.requiresApproval)
        flow.showStep(.installation)
        let host = try makeDeckHost(store: store, flow: flow)
        defer { host.teardown() }
        XCTAssertTrue(manager.statusNote?.contains("登录项") == true)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "打开登录项"))
        approved = true
        manager.refresh()
        XCTAssertTrue(manager.isEnabled)
        XCTAssertFalse(manager.requiresApproval)
        host.pumpLayout()
        XCTAssertNil(manager.statusNote)
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "登录项").isEmpty)
    }

    func testSkipDuringSyncShowsProgressThenRetryInsteadOfEmptySessions() async throws {
        let store = makeQuickStartStore()
        let flow = OnboardingCoordinator(
            store: store,
            harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: []))
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:05:00.000Z", sessions: []))
        let host = try makeDeckHost(store: store, flow: flow)
        defer { host.teardown() }
        let skip = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "跳过").first)
        XCTAssertTrue(skip.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "正在同步内置监控组件…"))
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "暂无活跃会话"))
        var shouldFail = true
        await flow.prepare {
            if shouldFail { throw AgentMonitorRuntimeError(message: "无法准备监控目录") }
            return .bundledDefault
        }
        host.pumpLayout()
        XCTAssertNotNil(host.findAccessibilityElements(labelContains: "无法准备监控目录").first)
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "暂无活跃会话"))
        shouldFail = false
        let retry = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "重试", role: .button))
        XCTAssertTrue(retry.accessibilityPerformPress())
        await LayeredTestWait.waitUntil { flow.monitorPhase == .ready }
        host.pumpLayout()
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "暂无活跃会话"))
        flow.reopenWelcome()
        host.pumpLayout(duration: 0.3)
        XCTAssertNotNil(host.findAccessibilityElements(role: .button, labelContains: "跳过").first)
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "暂无活跃会话"))
    }

    func testPairingRemainsActionableAfterSkipUntilInspectionClearsIt() async throws {
        let store = makeQuickStartStore()
        let service = StubSetupService(initialHarnesses: [
            HarnessInspection(
                harness: .openclaw,
                status: .installed,
                hasManagedConfig: true,
                manualGuidance: ["请运行 openclaw devices approve example 以完成授权"]
            )
        ])
        let flow = OnboardingCoordinator(
            store: store,
            harnesses: HarnessOnboardingController(service: service),
            bundleURL: URL(fileURLWithPath: "/Applications/AgentDeck.app"),
            reduceTransparency: { false }
        )
        await flow.prepare { .bundledDefault }
        let host = try makeDeckHost(store: store, flow: flow)
        defer { host.teardown() }
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "待配对"))
        flow.skipWelcome()
        flow.setLighting(.mac, enabled: true)
        host.pumpLayout()
        XCTAssertEqual(flow.completedCount, 2)
        XCTAssertEqual(flow.quickStart, .pending)
        let pair = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "完成 OpenClaw 配对", role: .button))
        XCTAssertTrue(pair.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "devices approve").isEmpty)
        flow.skipWelcome()
        service.setHarnesses([
            HarnessInspection(
                harness: .openclaw,
                status: .installed,
                hasManagedConfig: true,
                manualGuidance: ["检测到 plugins.allow 白名单"]
            )
        ])
        await flow.refreshExternalSetup()
        XCTAssertEqual(flow.quickStart, .completed)
        XCTAssertTrue(flow.remaining.isEmpty)
    }

    func testChecklistFitsAboveLiveT3AndDismissalDoesNotRestoreTheOldBanner() async throws {
        let dsh = DeckHarness.dshDesktop
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for size in OnboardingTestLayout.sizes {
                let store = makeQuickStartStore()
                var state = store.preferences.onboarding
                state.pendingRestarts = [PendingHostRestart(harness: dsh, writtenAt: Date())]
                store.edit(.onboarding(state))
                let service = StubSetupService(initialHarnesses: [
                    HarnessInspection(harness: .claude, hasConfigDir: true),
                    HarnessInspection(harness: .codex, hasConfigDir: true),
                    HarnessInspection(harness: dsh, usesCLI: false, hasConfigDir: true, status: .installed)
                ])
                let flow = OnboardingCoordinator(
                    store: store,
                    harnesses: HarnessOnboardingController(service: service),
                    bundleURL: URL(fileURLWithPath: "/Volumes/Deck/AgentDeck.app"),
                    reduceTransparency: { false }
                )
                await flow.prepare { .bundledDefault }
                flow.skipWelcome()
                store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:00:00.000Z", sessions: []))
                let host = try makeDeckHost(store: store, flow: flow, size: size, appearance: appearance)
                defer { host.teardown() }
                XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "快速开始"))
                XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "0/5"))
                try captureDashboard("skip", host: host, appearance: appearance)

                ingestT3(store)
                host.pumpLayout()
                let sessionFrame = try t3SessionFrame(in: host)
                let bounds = NSRect(origin: .zero, size: size)
                XCTAssertTrue(bounds.contains(sessionFrame))
                let labels = ["接入 2 个本机工具", "待重启", "开启 Mac 顶部灯带", "移入应用程序", "不再提示快速开始"]
                var frames = [NSRect]()
                for label in labels {
                    let button = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: label).first, label)
                    let frame = host.window.convertFromScreen(button.accessibilityFrame())
                    XCTAssertTrue(bounds.contains(frame), label)
                    XCTAssertGreaterThanOrEqual(frame.width, 24, label)
                    XCTAssertGreaterThanOrEqual(frame.height, 24, label)
                    XCTAssertGreaterThan(frame.minY, sessionFrame.maxY, label)
                    XCTAssertFalse(frames.contains(where: { $0.intersects(frame) }), label)
                    if let first = frames.first {
                        XCTAssertEqual(frame.midY, first.midY, accuracy: 2, "The four standard actions fit on one line")
                    }
                    frames.append(frame)
                }
                XCTAssertNil(host.findAccessibilityElement(exactLabel: "暂不提示本地工具接入状态"))
                try captureDashboard("checklist-t3", host: host, appearance: appearance)
                if appearance == .aqua && size == DeckWindowLayout.minimumContentSize {
                    let destinations: [(String, OnboardingCoordinator.Step)] = [
                        ("接入 2 个本机工具", .harnesses), ("待重启", .harnesses), ("移入应用程序", .installation)
                    ]
                    for (label, step) in destinations {
                        let action = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: label).first)
                        XCTAssertTrue(action.accessibilityPerformPress())
                        host.pumpLayout()
                        XCTAssertEqual(flow.welcomeStep, step)
                        flow.skipWelcome()
                        host.pumpLayout()
                    }
                    flow.setLighting(.mac, enabled: true)
                    host.pumpLayout()
                    XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "1/5"))
                    XCTAssertNil(host.findAccessibilityElement(exactLabel: "开启 Mac 顶部灯带"))
                }
                let close = try XCTUnwrap(host.findControl(exactLabel: "不再提示快速开始"))
                XCTAssertTrue(host.makeFirstResponder(close))
                XCTAssertTrue(close.accessibilityPerformPress())
                host.pumpLayout(duration: 0.3)
                XCTAssertTrue(flow.quickStartDismissed)
                XCTAssertNil(host.findAccessibilityElement(exactLabel: "快速开始"))
                XCTAssertNil(host.findAccessibilityElement(exactLabel: "暂不提示本地工具接入状态"))
            }
        }
    }

    func testFirstCloseHintExplainsHowToRestoreTheWindowWithoutInput() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let host = OffscreenViewHost(rootView: FirstCloseHint(), size: NSSize(width: 330, height: 76), appearance: appearance)
            defer { host.teardown() }
            for message in ["AgentDeck 仍在顶部菜单栏运行", "控制台"] {
                let element = try XCTUnwrap(host.findAccessibilityElements(labelContains: message).first)
                XCTAssertTrue(host.window.contentLayoutRect.contains(host.window.convertFromScreen(element.accessibilityFrame())))
            }
            XCTAssertTrue(host.findAccessibilityElements(role: .button).isEmpty)
            XCTAssertFalse(host.firstResponder is NSTextView)
        }
    }

    func testLightingShortcutReturnsToACompletedChecklistThenFreesTheSessionArea() async throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for size in OnboardingTestLayout.sizes {
                let store = makeQuickStartStore()
                let flow = OnboardingCoordinator(
                    store: store,
                    harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
                    bundleURL: URL(fileURLWithPath: "/Applications/AgentDeck.app"),
                    completionDuration: .seconds(1),
                    reduceTransparency: { false }
                )
                await flow.prepare { .bundledDefault }
                flow.skipWelcome()
                ingestT3(store)
                let host = try makeDeckHost(store: store, flow: flow, size: size, appearance: appearance)
                defer { host.teardown() }
                let lighting = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "开启 Mac 顶部灯带", role: .button))
                XCTAssertTrue(lighting.accessibilityPerformPress())
                host.pumpLayout()
                XCTAssertEqual(flow.welcomeStep, .lighting)
                XCTAssertNil(host.findAccessibilityElement(exactLabel: "快速开始"))
                flow.setLighting(.mac, enabled: true)
                flow.finishWelcome()
                host.pumpLayout(duration: 0.25)
                let completed = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "快速开始已完成"))
                let frame = host.window.convertFromScreen(completed.accessibilityFrame())
                XCTAssertTrue(host.window.contentLayoutRect.contains(frame))
                let before = try t3SessionFrame(in: host)
                XCTAssertGreaterThan(frame.minY, before.maxY)
                try captureDashboard("completed", host: host, appearance: appearance)
                await LayeredTestWait.waitUntil { flow.quickStart == .hidden }
                host.pumpLayout(duration: 0.35)
                XCTAssertNil(host.findAccessibilityElement(exactLabel: "快速开始已完成"))
                let after = try t3SessionFrame(in: host)
                XCTAssertTrue(host.window.contentLayoutRect.contains(after))
                XCTAssertGreaterThan(after.minY, before.minY)
                try captureDashboard("hidden", host: host, appearance: appearance)
            }
        }
    }

    func testEmptyDashboardOffersOneSetupPathAfterDismissalUntilConfigured() async throws {
        let store = makeQuickStartStore()
        let service = StubSetupService(initialHarnesses: [HarnessInspection(harness: .claude, hasConfigDir: true)])
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController(service: service))
        await flow.prepare { .bundledDefault }
        flow.skipWelcome()
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:00:00.000Z", sessions: []))
        var openedPane: SettingsPane?
        let host = OffscreenViewHost(
            rootView: DeckView(
                store: store,
                onboarding: flow,
                permissions: permissions(),
                onOpenSettings: { openedPane = $0 }
            ),
            size: DeckWindowLayout.minimumContentSize
        )
        defer { host.teardown() }
        XCTAssertEqual(host.findAccessibilityElements(role: .button, labelContains: "接入").count, 1)
        flow.dismissQuickStart()
        host.pumpLayout(duration: 0.3)
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "快速开始"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "刷新", role: .button))
        let action = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "接入 Claude…", role: .button))
        XCTAssertTrue(action.accessibilityPerformPress())
        XCTAssertEqual(openedPane, .harnesses)
        service.setHarnesses([HarnessInspection(harness: .claude, status: .installed)])
        await flow.refreshExternalSetup()
        host.pumpLayout()
        XCTAssertTrue(host.findAccessibilityElements(role: .button, labelContains: "接入").isEmpty)
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "启动已接入").isEmpty)
    }

    // MARK: - Cold-Start Offscreen Render & L4 Accessibility Seam (3 tests)

    func testOffscreenColdStartDashboardHarnessesPaneAndPreviewSheetRenderCleanly() async throws {
        let dshDesktop = DeckHarness.dshDesktop
        let stub = StubSetupService(initialHarnesses: [
            makeInspection(harness: .claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .notInstalled),
            makeInspection(harness: .codex, executablePath: nil, hasConfigDir: true, defaultSelected: false, status: .notInstalled),
            makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: true, defaultSelected: true, status: .notInstalled)
        ])
        let store = makeStore()
        let onboarding = HarnessOnboardingController(service: stub)
        store.attachHarnessOnboarding(onboarding)
        await onboarding.refresh()

        let ui = DeckViewState()
        let navigation = SettingsNavigationState()

        let dashHost = OffscreenViewHost(
            rootView: DashboardView(
                store: store,
                ui: ui,
                editCommands: {},
                openHarnessesSettings: {}
            ),
            size: NSSize(width: 1040, height: 740)
        )
        defer { dashHost.teardown() }
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:00:00.000Z", sessions: []))
        dashHost.pumpLayout()

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T07:01:00.000Z",
            sessions: [
                MonitorFixtureFactory.aggregate(id: "claude:live-1", harness: .claude, state: .working, cwd: "/tmp/alpha", title: "Live Session")
            ]
        ))
        dashHost.pumpLayout()

        let suppressedDashHost = OffscreenViewHost(
            rootView: DashboardView(
                store: store,
                ui: ui,
                editCommands: {},
                openHarnessesSettings: {},
                isExternalOnboardingCardPresented: true
            ),
            size: NSSize(width: 1040, height: 740)
        )
        defer { suppressedDashHost.teardown() }
        suppressedDashHost.pumpLayout()

        await onboarding.previewSetup(for: [dshDesktop])
        let confirmation = try XCTUnwrap(onboarding.activePreviewConfirmation)
        let previewSheetHost = OffscreenViewHost(
            rootView: HarnessSetupPreviewSheet(
                confirmation: confirmation,
                catalog: onboarding.harnessCatalog,
                isBusy: false,
                errorMessage: nil,
                onCancel: {},
                onConfirm: {}
            ),
            size: NSSize(width: 1040, height: 740)
        )
        defer { previewSheetHost.teardown() }
        previewSheetHost.pumpLayout()

        let didApply = await onboarding.confirmActivePreview()
        XCTAssertTrue(didApply)

        let harnessesPaneHost = OffscreenViewHost(
            rootView: SettingsHarnessesPane(
                store: store,
                navigation: navigation,
                harnessOnboarding: onboarding
            ),
            size: NSSize(width: 1040, height: 740)
        )
        defer { harnessesPaneHost.teardown() }
        harnessesPaneHost.pumpLayout()

        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:02:00.000Z", sessions: []))
        let popoverInteraction = PopoverInteractionModel()
        store.registerSurface(popoverInteraction)
        let popoverHost = OffscreenViewHost(
            rootView: MenuBarPopoverView(
                store: store,
                visibility: DeckWindowVisibility(isVisible: true),
                permissions: permissions(),
                interaction: popoverInteraction,
                updater: OnboardingSettingsTestFactories.makeInertUpdater(),
                onOpenDashboard: {},
                onInspectSession: { _ in },
                onPrepareCommand: { _, _ in },
                onOpenSettings: { _, _ in },
                onDismissIfUnpinned: {},
                onQuit: {}
            ),
            size: NSSize(width: 376, height: 420)
        )
        defer { popoverHost.teardown() }
        popoverHost.pumpLayout()
    }

    func testOnboardingAndDashboardExposeStableAccessibilityIdentifiersForL4Automation() throws {
        let store = makeStore()
        let onboarding = OnboardingCoordinator(
            store: store,
            harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
            reduceTransparency: { false }
        )
        let host = OffscreenViewHost(
            rootView: DeckView(store: store, onboarding: onboarding),
            size: DeckWindowLayout.defaultContentSize
        )
        defer { host.teardown() }

        let skipByLabel = host.findAccessibilityElement(exactLabel: "跳过", role: .button)
        XCTAssertNotNil(skipByLabel, "Welcome view must expose Skip button")
        let skipByID = host.findAccessibilityElement(identifier: DeckAccessibilityID.onboardingSkipButton)
        XCTAssertNotNil(
            skipByID,
            "Welcome view must expose stable skip button identifier (label button id=\(String(describing: skipByLabel?.accessibilityIdentifier())), all ids=\(host.allAccessibilityElements().compactMap { $0.accessibilityIdentifier() }))"
        )

        onboarding.skipWelcome()
        host.pumpLayout()

        XCTAssertNotNil(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardAppearanceButton),
            "Dashboard toolbar must expose stable appearance toggle identifier"
        )
        XCTAssertNotNil(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardQuickSwitcherButton),
            "Dashboard toolbar must expose stable quick switcher button identifier"
        )
        XCTAssertNotNil(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardSettingsButton),
            "Dashboard toolbar must expose stable settings button identifier"
        )
    }

    func testBlankProfileSkipWelcomeTransitionsToDashboardAndUpdatesAppearanceWithoutPersonalLeak() throws {
        let (defaults, suiteName) = OnboardingSettingsTestFactories.makeIsolatedUserDefaults(prefix: "com.agentdeck.tests.firstlaunch")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-firstlaunch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let prefsURL = tempDir.appendingPathComponent("preferences.json")
        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
            defaultProject: nil,
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
        let onboarding = OnboardingCoordinator(
            store: store,
            harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
            reduceTransparency: { false }
        )
        let host = OffscreenViewHost(
            rootView: DeckView(store: store, onboarding: onboarding).defaultAppStorage(defaults),
            size: DeckWindowLayout.defaultContentSize
        )
        defer { host.teardown() }

        let skipButton = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.onboardingSkipButton, role: .button)
        )
        XCTAssertTrue(skipButton.accessibilityPerformPress())
        host.pumpLayout()

        XCTAssertNil(onboarding.welcomeStep)
        XCTAssertNil(host.findAccessibilityElement(identifier: DeckAccessibilityID.onboardingSkipButton))

        let appearanceBefore = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardAppearanceButton, role: .button)
        )
        XCTAssertTrue(appearanceBefore.accessibilityLabel()?.contains("跟随系统") == true)
        XCTAssertTrue(appearanceBefore.accessibilityPerformPress())
        host.pumpLayout()

        let appearanceAfter = try XCTUnwrap(
            host.findAccessibilityElement(identifier: DeckAccessibilityID.dashboardAppearanceButton, role: .button)
        )
        XCTAssertTrue(appearanceAfter.accessibilityLabel()?.contains("深色") == true)

        let savedText = try String(contentsOf: prefsURL, encoding: .utf8)
        XCTAssertTrue(savedText.contains("\"welcome\" : \"skipped\"") || savedText.contains("\"welcome\":\"skipped\""))
    }
}
