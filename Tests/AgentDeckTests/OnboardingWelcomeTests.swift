import os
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
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: DeckWindowLayout.minimumContentSize)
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
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "完全退出并重新打开 DSH Desktop").isEmpty)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:06:00.000Z", sessions: [
            TestSupport.aggregate(id: "dsh-desktop:live", harness: dsh, state: .working, cwd: "/tmp", title: "DSH", updatedAt: Date().addingTimeInterval(2).ISO8601Format())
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
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow), size: DeckWindowLayout.minimumContentSize)
        defer { host.teardown() }
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "MADE90").isEmpty)
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "设置 → 灯光 → Mac 顶部灯带").isEmpty)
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
    func testHiddenMacLightNeedsVisibleAlternativeOrExplicitSkipAndRespondsToSystemChanges() async throws {
        for useDot in [true, false] {
            let store = makeStore()
            store.edit(.menuBarIconEnabled(false))
            store.edit(.menuBarStyle(.iconOnly))
            var hidden = true
            let flow = OnboardingCoordinator(
                store: store, harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
                bundleURL: URL(fileURLWithPath: "/Applications/AgentDeck.app"), reduceTransparency: { hidden }
            )
            await flow.prepare { .bundledDefault }
            flow.skipWelcome()
            flow.setLighting(.mac, enabled: true)
            XCTAssertEqual(flow.quickStart, .pending)
            XCTAssertEqual(flow.remaining, [.lighting])
            func changeTransparency(_ value: Bool) async {
                hidden = value
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                          object: nil)
                await TestSupport.waitUntil { flow.reduceTransparencyEnabled == value }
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
            store: store, harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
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
        for size in DeckWindowLayout.onboardingTestSizes {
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
                if size == DeckWindowLayout.minimumContentSize {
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
        let detected = HarnessCatalog.bundledDefault.definitions.map {
            HarnessInspection(harness: $0.id, hasConfigDir: true, defaultSelected: $0.id != .claude)
        }
        service.setHarnesses(detected)
        try press("重新检测", in: host)
        await TestSupport.waitUntil { !flow.projection.detectedHarnesses.isEmpty }
        host.pumpLayout()
        let expectedSelectedCount = detected.filter(\.defaultSelected).count
        XCTAssertGreaterThanOrEqual(expectedSelectedCount, 6)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "已选 \(expectedSelectedCount) 项"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "暂不接入"))
    }
}

extension OnboardingWelcomeTests {
    func testMacTrialChangesLiveWorkingStripThenRestoresIt() async throws {
        let store = makeStore()
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController(), reduceTransparency: { false })
        flow.setLighting(.mac, enabled: true)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:06:00.000Z", sessions: [
            TestSupport.aggregate(id: "claude:live", harness: .claude, state: .working, cwd: "/tmp", title: "Live")
        ]))
        let live = MenuBarStatusSignature(snapshot: store.surfaceSnapshot)
        let color = try XCTUnwrap(live.lightBar?.rule.color)
        flow.previewLighting(.mac, duration: .milliseconds(120))
        let preview = MenuBarStatusSignature(snapshot: store.surfaceSnapshot)
        XCTAssertNotEqual(try XCTUnwrap(preview.lightBar?.rule.color), color)
        XCTAssertEqual(StatusBarIconSurface.tone(for: preview), .running)
        await TestSupport.waitUntil { store.surfaceSnapshot.menuBarLightPreview == nil }
        XCTAssertEqual(MenuBarStatusSignature(snapshot: store.surfaceSnapshot), live)
    }
}

extension OnboardingWelcomeTests {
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
}

extension OnboardingWelcomeTests {
    func testMultipleKeyboardInterfacesBlockTrialAndChecklistUntilOnlyOneRemains() async throws {
        let count = OSAllocatedUnfairLock(initialState: 2)
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(), defaultProject: nil,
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
        await TestSupport.waitUntil { !flow.remaining.contains(.lighting) }
        host.pumpLayout()
        XCTAssertFalse(host.findControl(exactLabel: "同步到 MADE90 键盘")?.accessibilityHelp()?.contains("保留一个连接") == true)
        try press("键盘试灯", in: host)
        XCTAssertNotNil(preview)
        XCTAssertFalse(flow.remaining.contains(.lighting))
    }
}

extension OnboardingWelcomeTests {
    func testTabAndBackTabTraverseAllThreeWelcomeSteps() async throws {
        let service = StubSetupService(initialHarnesses: [HarnessInspection(harness: .claude, defaultSelected: true)])
        let flow = OnboardingCoordinator(
            store: makeStore(keyboard: true), harnesses: HarnessOnboardingController(service: service),
            bundleURL: URL(fileURLWithPath: "/Users/test/Downloads/AgentDeck.app"), reduceTransparency: { false }
        )
        await flow.prepare { .bundledDefault }
        flow.bindLoginManager(Login())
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
            // SwiftUI button responders have no label. Match their position to
            // each accessible control without assuming a specific view class.
            func hasFocus(_ label: String) throws -> Bool {
                host.pumpLayout(duration: 0.01)
                guard let focused = host.firstResponder as? NSView else { return false }
                let rect = focused.convert(focused.bounds, to: nil)
                let element = try XCTUnwrap(host.findAccessibilityElement(exactLabel: label), label)
                let frame = host.window.convertFromScreen(element.accessibilityFrame())
                return frame.contains(NSPoint(x: rect.midX, y: rect.midY))
            }
            // AppKit may already have focused the first button.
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
}

extension OnboardingWelcomeTests {
    func testLightingStepDetectsKeyboardOnEntryAndUnplugWhileVisible() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let store = DeckStore(
            persistence: InMemoryPreferenceStore(), defaultProject: nil,
            made90PresenceProbe: Made90PresenceProbe(candidateCount: { count.withLock { $0 } })
        )
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController())
        let host = Host(rootView: OnboardingWelcomeView(coordinator: flow))
        defer { host.teardown() }
        count.withLock { $0 = 1 }
        flow.showStep(.lighting)
        host.pumpLayout()
        await TestSupport.waitUntil { flow.made90Detected }
        host.pumpLayout()
        XCTAssertNotNil(host.findControl(exactLabel: "同步到 MADE90 键盘"))
        count.withLock { $0 = 0 }
        await TestSupport.waitUntil { !flow.made90Detected }
        host.pumpLayout()
        XCTAssertNil(host.findControl(exactLabel: "同步到 MADE90 键盘"))
    }

    func testConflictPreviewExplainsSkippedFileForSingleAndMixedPlans() throws {
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh"))
        let conflict = HarnessPlannedFile(
            harness: dsh, role: "web", path: "/tmp/cordis.patch.yml", exists: true,
            action: .skip, status: "conflict"
        )
        let create = HarnessPlannedFile(
            harness: .claude, role: "config", path: "/tmp/settings.json", exists: false,
            action: .create, status: "planned"
        )
        for files in [[conflict], [create, conflict]] {
            let mixed = files.count > 1
            let plan = HarnessOperationPlan(
                operation: "setup", homeDir: "/tmp", repoDir: "/tmp", backupDir: "/tmp/backups",
                files: files, hasChanges: mixed, needsBackup: false, hasConflicts: true, hasErrors: false
            )
            let confirmation = HarnessPreviewConfirmation(plan: plan, targetHarnesses: files.map(\.harness))
            let host = OffscreenViewHost(rootView: HarnessSetupPreviewSheet(
                confirmation: confirmation, catalog: .bundledDefault, isBusy: false, errorMessage: nil,
                onCancel: {}, onConfirm: {}
            ), size: NSSize(width: 540, height: 680))
            defer { host.teardown() }
            XCTAssertTrue(host.findAccessibilityElements(labelContains: "所有目标配置已是最新").isEmpty)
            XCTAssertFalse(host.findAccessibilityElements(labelContains: "配置冲突").isEmpty)
            XCTAssertFalse(host.findAccessibilityElements(labelContains: "请检查").isEmpty)
            XCTAssertFalse(host.findAccessibilityElements(labelContains: mixed ? "1 个文件" : "不会写入").isEmpty)
            XCTAssertEqual(confirmation.canConfirm, mixed)
        }
    }
}
