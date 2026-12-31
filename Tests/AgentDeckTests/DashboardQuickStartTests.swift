import AgentDeckDomain
import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import SwiftUI
import XCTest

@MainActor
final class DashboardQuickStartTests: XCTestCase {
    private func makeStore() -> DeckStore {
        DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: StaticHostResolver(hostBySessionID: [
                "claude:t3": .t3(T3ThreadIdentity(threadId: "t3", workspaceRoot: "/tmp/alpha"))
            ]),
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore(),
            made90PresenceProbe: .constant(false)
        )
    }

    private func permissions() -> DeckPermissionsMonitor {
        DeckPermissionsMonitor(
            initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
            signingStatus: .adHoc
        )
    }

    func testWelcomeAndSettingsShareLoginApprovalChangesWithoutOpeningSettings() throws {
        let store = makeStore()
        let flow = OnboardingCoordinator(
            store: store, harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: []))
        )
        var approved = false
        let manager = LaunchAtLoginManager(statusProvider: { approved ? .enabled : .requiresApproval })
        let settings = SettingsWindowController(
            store: store, permissions: permissions(),
            hotkeyCenter: HotkeyCenter(store: store, backend: NoopHotkeyPlatformBackend()),
            harnessOnboarding: flow.harnesses, updater: AppUpdater.live(onTerminateForInstall: {}),
            screenInventory: ScreenInventoryMonitor(),
            loginManager: manager
        )
        settings.bindLoginManager(to: flow)
        XCTAssertTrue(flow.loginManager === manager)
        XCTAssertTrue(manager.isEnabled)
        XCTAssertTrue(manager.requiresApproval)
        flow.showStep(.installation)
        let host = try makeHost(store: store, flow: flow)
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
}

extension DashboardQuickStartTests {
    private func makeHost(
        store: DeckStore, flow: OnboardingCoordinator,
        size: NSSize = DeckWindowLayout.minimumContentSize, appearance: NSAppearance.Name = .aqua
    ) throws -> OffscreenViewHost<some View> {
        let suite = "DashboardQuickStartTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return OffscreenViewHost(
            rootView: DeckView(store: store, onboarding: flow, permissions: permissions())
                .defaultAppStorage(defaults),
            size: size, appearance: appearance
        )
    }

    func testSkipDuringSyncShowsProgressThenRetryInsteadOfEmptySessions() async throws {
        let store = makeStore()
        let flow = OnboardingCoordinator(
            store: store, harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: []))
        )
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:05:00.000Z", sessions: []))
        let host = try makeHost(store: store, flow: flow)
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
        await TestSupport.waitUntil { flow.monitorPhase == .ready }
        host.pumpLayout()
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "暂无活跃会话"))
        flow.reopenWelcome()
        host.pumpLayout(duration: 0.3)
        XCTAssertNotNil(host.findAccessibilityElements(role: .button, labelContains: "跳过").first)
        XCTAssertNil(host.findAccessibilityElement(exactLabel: "暂无活跃会话"))
    }
}

extension DashboardQuickStartTests {
    private func capture(
        _ name: String, host: OffscreenViewHost<some View>, appearance: NSAppearance.Name
    ) throws {
        guard let path = ProcessInfo.processInfo.environment["AGENTDECK_DASHBOARD_SNAPSHOTS"] else { return }
        let size = host.window.contentLayoutRect.size
        let theme = appearance == .aqua ? "light" : "dark"
        let file = "\(name)-\(theme)-\(Int(size.width))x\(Int(size.height)).png"
        let data = host.renderSnapshotData()
        XCTAssertFalse(data.isEmpty)
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(file))
    }

    private func t3SessionFrame(in host: OffscreenViewHost<some View>) throws -> NSRect {
        let session = try XCTUnwrap(host.accessibleControls().first {
            $0.accessibilityIdentifier() == "session-deck-card-t3:t3"
        })
        return host.window.convertFromScreen(session.accessibilityFrame())
    }

    private func ingestT3(_ store: DeckStore) {
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:05:00.000Z", sessions: [
            TestSupport.aggregate(id: "claude:t3", harness: .claude, state: .working, cwd: "/tmp/alpha", title: "Review API changes")
        ]))
    }

    func testPairingRemainsActionableAfterSkipUntilInspectionClearsIt() async throws {
        let store = makeStore()
        let service = StubSetupService(initialHarnesses: [
            HarnessInspection(harness: .openclaw, status: .installed, hasManagedConfig: true,
                              manualGuidance: ["请运行 openclaw devices approve example 以完成授权"])
        ])
        let flow = OnboardingCoordinator(
            store: store, harnesses: HarnessOnboardingController(service: service),
            bundleURL: URL(fileURLWithPath: "/Applications/AgentDeck.app")
        )
        await flow.prepare { .bundledDefault }
        let host = try makeHost(store: store, flow: flow)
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
        service.setHarnesses([HarnessInspection(harness: .openclaw, status: .installed, hasManagedConfig: true,
                                                manualGuidance: ["检测到 plugins.allow 白名单"])])
        await flow.refreshExternalSetup()
        XCTAssertEqual(flow.quickStart, .completed)
        XCTAssertTrue(flow.remaining.isEmpty)
    }

    func testChecklistFitsAboveLiveT3AndDismissalDoesNotRestoreTheOldBanner() async throws {
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop"))
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for size in DeckWindowLayout.onboardingTestSizes {
                let store = makeStore()
                var state = store.preferences.onboarding
                state.pendingRestarts = [PendingHostRestart(harness: dsh, writtenAt: Date())]
                store.edit(.onboarding(state))
                let service = StubSetupService(initialHarnesses: [
                    HarnessInspection(harness: .claude, hasConfigDir: true),
                    HarnessInspection(harness: .codex, hasConfigDir: true),
                    HarnessInspection(harness: dsh, usesCLI: false, hasConfigDir: true, status: .installed)
                ])
                let flow = OnboardingCoordinator(
                    store: store, harnesses: HarnessOnboardingController(service: service),
                    bundleURL: URL(fileURLWithPath: "/Volumes/Deck/AgentDeck.app")
                )
                await flow.prepare { .bundledDefault }
                flow.skipWelcome()
                store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:00:00.000Z", sessions: []))
                let host = try makeHost(store: store, flow: flow, size: size, appearance: appearance)
                defer { host.teardown() }
                XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "快速开始"))
                XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "0/5"))
                try capture("skip", host: host, appearance: appearance)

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
                try capture("checklist-t3", host: host, appearance: appearance)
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
}

extension DashboardQuickStartTests {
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
}

extension DashboardQuickStartTests {
    func testLightingShortcutReturnsToACompletedChecklistThenFreesTheSessionArea() async throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for size in DeckWindowLayout.onboardingTestSizes {
                let store = makeStore()
                let flow = OnboardingCoordinator(
                    store: store, harnesses: HarnessOnboardingController(service: StubSetupService(initialHarnesses: [])),
                    bundleURL: URL(fileURLWithPath: "/Applications/AgentDeck.app"),
                    completionDuration: .seconds(1)
                )
                await flow.prepare { .bundledDefault }
                flow.skipWelcome()
                ingestT3(store)
                let host = try makeHost(store: store, flow: flow, size: size, appearance: appearance)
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
                try capture("completed", host: host, appearance: appearance)
                await TestSupport.waitUntil { flow.quickStart == .hidden }
                host.pumpLayout(duration: 0.35)
                XCTAssertNil(host.findAccessibilityElement(exactLabel: "快速开始已完成"))
                let after = try t3SessionFrame(in: host)
                XCTAssertTrue(host.window.contentLayoutRect.contains(after))
                XCTAssertGreaterThan(after.minY, before.minY)
                try capture("hidden", host: host, appearance: appearance)
            }
        }
    }
}

extension DashboardQuickStartTests {
    func testEmptyDashboardOffersOneSetupPathAfterDismissalUntilConfigured() async throws {
        let store = makeStore()
        let service = StubSetupService(initialHarnesses: [HarnessInspection(harness: .claude, hasConfigDir: true)])
        let flow = OnboardingCoordinator(store: store, harnesses: HarnessOnboardingController(service: service))
        await flow.prepare { .bundledDefault }
        flow.skipWelcome()
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:00:00.000Z", sessions: []))
        var openedPane: SettingsPane?
        let host = OffscreenViewHost(
            rootView: DeckView(store: store, onboarding: flow, permissions: permissions(),
                               onOpenSettings: { openedPane = $0 }),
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
}
