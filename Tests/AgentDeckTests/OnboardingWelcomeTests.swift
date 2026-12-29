import AgentDeckDomain
import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import SwiftUI
import XCTest

@MainActor
final class OnboardingWelcomeTests: XCTestCase {
    private func makeStore(keyboard: Bool = false) -> DeckStore {
        DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(keyboard)
        )
    }

    func testTemporaryMacPreviewLightsTheMenuBarWithoutChangingSessionIndicatorsOrPreferences() async throws {
        let store = makeStore()
        let flow = OnboardingCoordinator(
            store: store, harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
            reduceTransparency: { false }
        )
        let initial = MenuBarStatusSignature(snapshot: store.surfaceSnapshot)
        let preferences = store.preferences
        flow.previewLighting(.mac, duration: .milliseconds(150))
        let preview = MenuBarStatusSignature(snapshot: store.surfaceSnapshot)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: preview), StatusBarIconSurface.badgeTitle(for: initial))
        XCTAssertEqual(StatusBarIconSurface.tone(for: preview), StatusBarIconSurface.tone(for: initial))
        let light = try XCTUnwrap(preview.lightBar)
        XCTAssertEqual(light.rule, AmbientLightingConfig.standard.rule(for: .working))
        await TestSupport.waitUntil { store.surfaceSnapshot.menuBarLightPreview == nil }
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot), initial)
        XCTAssertEqual(store.preferences, preferences)
    }
}

extension OnboardingWelcomeTests {
    private typealias Host = OffscreenViewHost<OnboardingWelcomeView>

    private func press(_ text: String, in host: Host) throws {
        let button = try XCTUnwrap(host.findAccessibilityElement(exactLabel: text, role: .button), text)
        let frame = host.window.convertFromScreen(button.accessibilityFrame())
        XCTAssertTrue(host.window.contentLayoutRect.contains(frame), "\(text): \(frame)")
        XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), 24, text)
        XCTAssertTrue(button.accessibilityPerformPress(), text)
        host.pumpLayout()
    }

    func testFirstScanSupportsRetryThenContinuationWithoutAnyDetectedTools() async throws {
        let flow = OnboardingCoordinator(
            store: makeStore(), harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: []))
        )
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: NSSize(width: 900, height: 620))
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
        await TestSupport.waitUntil { flow.monitorPhase == .ready }
        host.pumpLayout()
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "未检测到需要接入的本机工具"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "T3 Code"))
        try press("下一步", in: host)
        XCTAssertEqual(flow.welcomeStep, .lighting)
        try press("跳过", in: host)
        XCTAssertNil(flow.welcomeStep)
    }
}

extension OnboardingWelcomeTests {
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

    func testSelectionPreviewCancellationAndConfirmedDSHRestartThroughHeartbeat() async throws {
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop"))
        let config = HarnessFileInspection(
            role: "config",
            path: "/Users/test/Library/Application Support/DeepSeek Harness Desktop/profiles/default/config.json",
            exists: true, status: .notInstalled, hasManagedConfig: false
        )
        let service = StubSetupService(initialHarnesses: [
            HarnessInspection(harness: .claude, hasConfigDir: true, defaultSelected: true),
            HarnessInspection(harness: dsh, usesCLI: false, hasConfigDir: true, defaultSelected: true, files: [config])
        ])
        let store = makeStore()
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController(service: service))
        await flow.prepare { .bundledDefault }
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: NSSize(width: 900, height: 620))
        defer { host.teardown() }
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "不修改提示词").isEmpty)
        let checkbox = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "Claude Code", role: .checkBox))
        XCTAssertTrue(checkbox.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(flow.selectedHarnesses, [dsh])
        try press("预览改动", in: host)
        await TestSupport.waitUntil { host.window.attachedSheet != nil }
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
        await TestSupport.waitUntil { host.window.attachedSheet == nil }
        XCTAssertTrue(service.applySetupCalls.isEmpty)
        try press("预览改动", in: host)
        await TestSupport.waitUntil { host.window.attachedSheet != nil }
        host.pumpLayout()
        XCTAssertTrue(try sheetElement("确认写入", in: host).accessibilityPerformPress())
        await TestSupport.waitUntil { host.window.attachedSheet == nil && !flow.harnesses.isBusy }
        host.pumpLayout()
        XCTAssertEqual(service.applySetupCalls, [[dsh]])
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "需重启").isEmpty)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:06:00.000Z", sessions: [
            TestSupport.aggregate(id: "dsh-desktop:live", harness: dsh, state: .working, cwd: "/tmp", title: "DSH")
        ]))
        host.pumpLayout()
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "已连通").isEmpty)
        try press("下一步", in: host)
        XCTAssertEqual(flow.welcomeStep, .lighting)
    }
}

extension OnboardingWelcomeTests {
    private func toggle(_ label: String, in host: Host) throws {
        let control = try XCTUnwrap(host.findControl(exactLabel: label, role: .checkBox, subrole: .switch))
        XCTAssertTrue(control.canBecomeKeyView)
        XCTAssertFalse(control.focusRingMaskBounds.isEmpty)
        XCTAssertTrue(host.makeFirstResponder(control))
        XCTAssertTrue(control.accessibilityPerformPress())
        host.pumpLayout()
    }

    func testNoKeyboardCanTryActualLightBeforeOptingIn() async throws {
        let store = makeStore()
        let flow = OnboardingCoordinator(
            store: store, harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
            reduceTransparency: { false }
        )
        flow.showStep(.lighting)
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: NSSize(width: 900, height: 620))
        defer { host.teardown() }
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "MADE90").isEmpty)
        let previous = store.preferences
        let frame = NSRect(x: -16000, y: -16000, width: 900, height: 24)
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) else {
            throw XCTSkip("No safe offscreen space for a menu bar panel")
        }
        let controller = MenuBarLightController(frameProvider: { _ in [frame] })
        let subscription = store.$surfaceSnapshot.sink { snapshot in
            let state = MenuBarStatusSignature(snapshot: snapshot)
            controller.update(state.lightBar, displayTarget: state.lightBarDisplayTarget)
        }
        defer {
            subscription.cancel()
            controller.update(nil)
        }
        try press("试灯", in: host)
        let panel = try XCTUnwrap(NSApp.windows.first { $0 is MenuBarLightPanel && $0.frame == frame && $0.isVisible })
        let layer = try XCTUnwrap(panel.contentView?.layer)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 24,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        layer.render(in: context.cgContext)
        let middle = try XCTUnwrap(bitmap.colorAt(x: 450, y: 12))
        XCTAssertGreaterThan(middle.alphaComponent, 0.01)
        try save(XCTUnwrap(bitmap.representation(using: .png, properties: [:])), as: "mac-light-panel")
        XCTAssertEqual(store.preferences, previous)
        await TestSupport.waitUntil(timeout: .seconds(5)) { !panel.isVisible }
        XCTAssertFalse(panel.isVisible)
        try toggle("Mac 顶部灯带", in: host)
        XCTAssertTrue(flow.macLightEnabled)
        XCTAssertFalse(flow.made90Enabled)
        try press("下一步", in: host)
        XCTAssertEqual(flow.welcomeStep, .installation)
    }
}

extension OnboardingWelcomeTests {
    func testReducedTransparencyExplainsFallbackAndKeyboardCanStillBeTested() throws {
        let store = makeStore(keyboard: true)
        var preview: AmbientPreviewRequest?
        store.ambientPreviewRequested = { preview = $0 }
        let flow = OnboardingCoordinator(
            store: store, harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
            reduceTransparency: { true }
        )
        flow.showStep(.lighting)
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: NSSize(width: 900, height: 620))
        defer { host.teardown() }
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "菜单栏状态光点").isEmpty)
        XCTAssertTrue(host.findControl(exactLabel: "同步到 MADE90 键盘")?.accessibilityHelp()?.contains("恢复原厂灯效") == true)
        try toggle("同步到 MADE90 键盘", in: host)
        try press("键盘试灯", in: host)
        XCTAssertNotNil(preview)
        XCTAssertNil(store.surfaceSnapshot.menuBarLightPreview)
        XCTAssertFalse(flow.macLightEnabled)
        try press("上一步", in: host)
        XCTAssertEqual(flow.welcomeStep, .harnesses)
    }
}

extension OnboardingWelcomeTests {
    private final class Login: OnboardingLoginManaging {
        @Published var isEnabled = false
        var requiresApproval: Bool { isEnabled }
        var statusNote: String? { nil }
        var settingsOpened = false
        func refresh() {}
        func setEnabled(_ enabled: Bool) { isEnabled = enabled }
        func openLoginItemsSettings() { settingsOpened = true }
    }

    func testRelocationAndLoginApprovalAllowEnteringDashboardWithoutChangingInstallation() throws {
        let flow = OnboardingCoordinator(
            store: makeStore(), harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
            bundleURL: URL(fileURLWithPath: "/Users/test/Downloads/AgentDeck.app")
        )
        let login = Login()
        flow.bindLoginManager(login)
        flow.showStep(.installation)
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: NSSize(width: 900, height: 620))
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
}

extension OnboardingWelcomeTests {
    func testEscapeLeavesEachStepFromTheWindowKeyboardPath() throws {
        let flow = OnboardingCoordinator(
            store: makeStore(), harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: []))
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
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: host.window.windowNumber, context: nil, characters: "\u{1B}",
                charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
            ))
            host.window.performKeyEquivalent(with: escape)
            host.pumpLayout()
            XCTAssertNil(flow.welcomeStep, "\(step)")
        }
    }
}

extension OnboardingWelcomeTests {
    private func save(_ data: @autoclosure () throws -> Data, as name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["AGENTDECK_WELCOME_SCREENSHOTS"] else { return }
        let png = try data()
        XCTAssertFalse(png.isEmpty)
        try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    private func checkLayout(_ host: Host, expected: [String], name: String) throws {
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

    func testWelcomeFitsAllWindowSizesInBothAppearances() async throws {
        let tools = HarnessCatalog.bundledDefault.definitions.map {
            HarnessInspection(harness: $0.id, hasConfigDir: true, defaultSelected: true)
        }
        let sizes = [NSSize(width: 900, height: 620), NSSize(width: 1040, height: 660), NSSize(width: 1040, height: 740)]
        for size in sizes {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let store = makeStore()
                let flow = OnboardingCoordinator(
                    store: store, harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: tools)),
                    bundleURL: URL(fileURLWithPath: "/Users/test/Downloads/AgentDeck.app"),
                    reduceTransparency: { false }
                )
                let login = Login()
                login.isEnabled = true
                flow.bindLoginManager(login)
                let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: size, appearance: appearance)
                defer { host.teardown() }
                let name = "\(Int(size.width))x\(Int(size.height))-\(appearance == .aqua ? "light" : "dark")"
                try checkLayout(host, expected: ["正在同步内置监控组件…"], name: "\(name)-sync")
                await flow.prepare { .bundledDefault }
                let names = tools.map { $0.harness.displayName }
                try checkLayout(host, expected: names + ["预览改动", "T3 Code"], name: "\(name)-tools")
                if size.width == 900 {
                    try press("预览改动", in: host)
                    await TestSupport.waitUntil { host.window.attachedSheet != nil }
                    host.pumpLayout(duration: 0.3)
                    let sheet = try XCTUnwrap(host.window.attachedSheet?.contentView)
                    XCTAssertLessThanOrEqual(sheet.bounds.height, size.height)
                    let image = try XCTUnwrap(sheet.bitmapImageRepForCachingDisplay(in: sheet.bounds))
                    sheet.cacheDisplay(in: sheet.bounds, to: image)
                    try save(XCTUnwrap(image.representation(using: .png, properties: [:])), as: "\(name)-confirmation")
                    XCTAssertTrue(try sheetElement("取消", in: host).accessibilityPerformPress())
                    await TestSupport.waitUntil { host.window.attachedSheet == nil }
                }
                try press("稍后接入", in: host)
                try press("试灯", in: host)
                XCTAssertNotNil(MenuBarStatusSignature(snapshot: store.surfaceSnapshot).lightBar)
                try checkLayout(host, expected: ["Mac 顶部灯带"], name: "\(name)-mac-preview")
                try press("下一步", in: host)
                try checkLayout(host, expected: ["打开登录项"], name: "\(name)-installation")
            }
        }
    }
}

extension OnboardingWelcomeTests {
    func testRescanMakesTheEntireBatchSelectionExplicit() async throws {
        let service = StubSetupService(initialHarnesses: [])
        let flow = OnboardingCoordinator(store: makeStore(), harnesses: HarnessOnboardingController(service: service))
        await flow.prepare { .bundledDefault }
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow))
        defer { host.teardown() }
        service.setHarnesses(HarnessCatalog.bundledDefault.definitions.map {
            HarnessInspection(harness: $0.id, hasConfigDir: true, defaultSelected: $0.id != .claude)
        })
        try press("重新检测", in: host)
        await TestSupport.waitUntil { !flow.projection.detectedHarnesses.isEmpty }
        host.pumpLayout()
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "已选 5 项"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "暂不接入"))
    }
}
