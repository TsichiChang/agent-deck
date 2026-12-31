@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import QuartzCore
import XCTest

@MainActor
extension SettingsConsolidationAndFocusTests {
    func testMacLightTrialContinuesThroughRegisteredMenuSurfaceWithIconAndSettingsHidden() throws {
        var preferences = DeckPreferences.initial(project: nil)
        preferences.menuBarIconEnabled = false
        preferences.menuBarLightEnabled = true
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        // Exercise the same registered surface as AppRuntime, without the fixture's direct subscription.
        fixture.subscription.cancel()
        let settings = fixture.settings
        let clock = TestReminderClock()
        settings.store.reminderClock = clock
        let menu = MenuBarController(
            store: settings.store, permissions: settings.permissions, updater: settings.updater,
            actions: .init(openDashboard: {}, openQuickSwitcher: {}, inspectSession: { _ in }, prepareCommand: { _, _ in },
                           openSettings: { _, _ in }, openUpdates: { _ in }, quit: {}),
            lightBar: fixture.controller
        )
        defer { menu.shutdown() }
        XCTAssertFalse(menu.isStatusItemVisible)
        do {
            let host = settings.host(screenInventory: menu.screenInventory)
            defer { host.teardown() }
            try host.press("在选中屏幕试灯")
            XCTAssertEqual(try fixture.stripColor(), "2484FF")
            try host.press("所有屏幕")
        }
        clock.now.addTimeInterval(1)
        fixture.screens.environment.displays = [MacLightDisplayFixture.builtIn, MacLightDisplayFixture.external]
        fixture.inventory.refresh()
        fixture.receiveQuestion(at: clock.now)
        XCTAssertEqual(try fixture.stripColor(at: MacLightDisplayFixture.externalBar), "2484FF")
        clock.now.addTimeInterval(2)
        XCTAssertEqual(try fixture.stripColor(), "FFB800")
        XCTAssertEqual(try fixture.stripColor(at: MacLightDisplayFixture.externalBar), "FFB800")
        XCTAssertFalse(menu.isStatusItemVisible)
    }

    func testMacLightTrialWithUnreadErrorUsesLatestEnabledRulesAndMasterSwitchAtExpiry() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let store = fixture.settings.store
        let clock = TestReminderClock()
        store.reminderClock = clock
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        store.ingestSnapshot(MonitorSnapshot(capturedAt: clock.now.ISO8601Format(), sessions: [
            TestSupport.aggregate(id: "claude:error", harness: .claude, state: .error, cwd: "/tmp", title: "Error"),
            TestSupport.aggregate(id: "claude:ask", harness: .claude, state: .waitingInput, cwd: "/tmp", title: "Ask")
        ]))
        XCTAssertEqual(try fixture.stripColor(), "FF1E28")
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "只在设置窗口内预览").isEmpty)
        try host.press("预览「工作中」灯效")
        XCTAssertEqual(try fixture.stripColor(), "FF1E28")
        try host.press("在选中屏幕试灯")
        XCTAssertEqual(try fixture.stripColor(), "2484FF")
        clock.now.addTimeInterval(1)
        try host.press("启用「异常」灯效")
        try host.press("启用「工作中」灯效")
        XCTAssertEqual(try fixture.stripColor(), "2484FF")
        clock.now.addTimeInterval(2)
        XCTAssertEqual(try fixture.stripColor(), "FFB800")
        try host.press("在选中屏幕试灯")
        let trial = try fixture.stripColor()
        XCTAssertNotEqual(trial, "FFB800")
        try host.press("启用 Mac 顶部灯带")
        XCTAssertEqual(try fixture.stripColor(), trial)
        clock.now.addTimeInterval(3)
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [])
        XCTAssertEqual(store.attentionQueue.count, 2)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：未开启"))
    }

    func testMacLightTrialOnChosenDisplayContinuesOnPrimaryUntilTheOriginalDeadline() throws {
        let a = MacLightDisplayFixture.builtIn
        let b = MacLightDisplayFixture.external
        let barA = MacLightDisplayFixture.builtInBar
        let barB = MacLightDisplayFixture.externalBar
        var preferences = DeckPreferences.initial(project: nil)
        preferences.menuBarLightEnabled = true
        preferences.menuBarLightDisplayTarget = .init(mode: .specific, displayIDs: ["B"], displayNames: ["B": b.name])
        preferences.menuBarLighting.rules["working"]?.style = .breath
        preferences.menuBarLighting.rules["working"]?.periodSeconds = 4
        let clock = TestReminderClock()
        let now = clock.mediaTimeSource()
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences), mediaTime: now)
        defer { fixture.shutdown() }
        let store = fixture.settings.store
        store.reminderClock = clock
        fixture.screens.environment.displays = [a, b]
        let host = fixture.host()
        defer { host.teardown() }
        fixture.settings.navigation.searchQuery = "屏幕试灯"
        host.pumpLayout()
        let entry = try XCTUnwrap(host.findAccessibilityElements(role: .button, labelContains: "顶部灯带显示屏幕").first)
        XCTAssertTrue(entry.accessibilityPerformPress())
        host.pumpLayout()
        try host.press("在选中屏幕试灯")
        XCTAssertEqual(fixture.visibleFrames, [barB])
        clock.now.addTimeInterval(1)
        fixture.screens.environment.displays = [a]
        fixture.inventory.refresh()
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [barA])
        XCTAssertEqual(try fixture.opacity(at: now()), 0.68, accuracy: 0.001)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，主屏幕临时接替"))
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "外接屏幕，屏幕状态：未连接"))
        clock.now.addTimeInterval(1)
        fixture.receiveQuestion(at: clock.now)
        XCTAssertEqual(try fixture.opacity(at: now()), 0.36, accuracy: 0.001)
        clock.now.addTimeInterval(0.99)
        XCTAssertEqual(try fixture.stripColor(), "2484FF")
        clock.now.addTimeInterval(0.01)
        XCTAssertEqual(try fixture.stripColor(), "FFB800")
        XCTAssertEqual(store.preferences.menuBarLightDisplayTarget.displayIDs, ["B"])

        // Start another trial on the fallback. Reconnecting B must not restart it.
        try host.press("在选中屏幕试灯")
        XCTAssertEqual(try fixture.stripColor(), "2484FF")
        clock.now.addTimeInterval(2)
        fixture.screens.environment.displays = [a, b]
        fixture.inventory.refresh()
        XCTAssertEqual(fixture.visibleFrames, [barB])
        XCTAssertEqual(try fixture.opacity(at: now(), frame: barB), 0.36, accuracy: 0.001)
        clock.now.addTimeInterval(1)
        XCTAssertEqual(try fixture.stripColor(at: barB), "FFB800")
    }

    func testMacLightTrialRespectsMotionAndTransparencyWithoutPausingItsDeadline() throws {
        var preferences = DeckPreferences.initial(project: nil)
        preferences.menuBarLighting.rules["working"]?.style = .breath
        preferences.menuBarLighting.rules["working"]?.periodSeconds = 4
        let clock = TestReminderClock()
        let now = clock.mediaTimeSource()
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences), mediaTime: now)
        defer { fixture.shutdown() }
        fixture.settings.store.reminderClock = clock
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("在选中屏幕试灯")
        clock.now.addTimeInterval(1)
        XCTAssertEqual(try fixture.opacity(at: now()), 0.68, accuracy: 0.001)
        fixture.screens.environment.reduceMotion = true
        fixture.inventory.refresh()
        XCTAssertEqual(try fixture.opacity(at: now()), 1, accuracy: 0.001)
        clock.now.addTimeInterval(0.5)
        XCTAssertEqual(try fixture.opacity(at: now()), 1, accuracy: 0.001)
        fixture.screens.environment.reduceTransparency = true
        fixture.inventory.refresh()
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：系统已隐藏"))
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "暂时无法试灯").isEmpty)
        clock.now.addTimeInterval(0.5)
        fixture.screens.environment.reduceMotion = false
        fixture.screens.environment.reduceTransparency = false
        fixture.inventory.refresh()
        XCTAssertEqual(try fixture.opacity(at: now()), 0.36, accuracy: 0.001)
        clock.now.addTimeInterval(1)
        XCTAssertEqual(fixture.visibleFrames, [])
    }

    func testMacLightTrialEndsInStandbyWhenTheQuestionWasResolvedAndWindowPreviewStaysLocal() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        let store = fixture.settings.store
        let clock = TestReminderClock()
        store.reminderClock = clock
        let host = fixture.host()
        defer { host.teardown() }
        try host.press("启用 Mac 顶部灯带")
        try host.press("预览「异常」灯效")
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "当前预览：异常").isEmpty)
        XCTAssertEqual(fixture.visibleFrames, [])
        try host.press("在选中屏幕试灯")
        let color = try fixture.stripColor()
        clock.now.addTimeInterval(1)
        fixture.receiveQuestion(at: clock.now)
        XCTAssertEqual(store.pendingCount, 1)
        try host.press("预览「待验收」灯效")
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "当前预览：待验收").isEmpty)
        XCTAssertEqual(try fixture.stripColor(), color)
        clock.now.addTimeInterval(1)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: clock.now.ISO8601Format(), sessions: []))
        host.pumpLayout()
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(try fixture.stripColor(), color)
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：展示中"))
        XCTAssertFalse(host.findAccessibilityElements(labelContains: "屏幕试灯中").isEmpty)
        clock.now.addTimeInterval(1)
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：待机"))
        XCTAssertTrue(host.findAccessibilityElements(labelContains: "屏幕试灯中").isEmpty)
    }

    func testMacLightTrialKeepsWaitingFlashProgressWhenAnErrorArrivesAndClears() throws {
        var preferences = DeckPreferences.initial(project: nil)
        preferences.menuBarLightEnabled = true
        preferences.menuBarLighting.rules["waiting_input"]?.style = .flash
        preferences.menuBarLighting.rules["waiting_input"]?.flashCount = 1
        let clock = TestReminderClock()
        let now = clock.mediaTimeSource()
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences), mediaTime: now)
        defer { fixture.shutdown() }
        let store = fixture.settings.store
        store.reminderClock = clock
        let host = fixture.host()
        defer { host.teardown() }
        let question = TestSupport.aggregate(id: "claude:ask", harness: .claude, state: .waitingInput,
                                             cwd: "/tmp", title: "Ask", updatedAt: clock.now.ISO8601Format())
        store.ingestSnapshot(.init(capturedAt: clock.now.ISO8601Format(), sessions: [question]))
        clock.now.addTimeInterval(2)
        try host.press("在选中屏幕试灯")
        clock.now.addTimeInterval(1)
        let error = TestSupport.aggregate(id: "claude:error", harness: .claude, state: .error,
                                          cwd: "/tmp", title: "Error", updatedAt: clock.now.ISO8601Format())
        store.ingestSnapshot(.init(capturedAt: clock.now.ISO8601Format(), sessions: [question, error]))
        XCTAssertEqual(store.errorCount, 1)
        clock.now.addTimeInterval(1.75)
        store.acknowledgeSession(error.sessionId)
        XCTAssertEqual(store.errorCount, 0)
        XCTAssertEqual(try fixture.stripColor(), "2484FF")
        clock.now.addTimeInterval(0.75)
        XCTAssertEqual(try fixture.stripColor(), "FFB800")
        XCTAssertEqual(try fixture.opacity(at: now()), 1, accuracy: 0.001)
        fixture.receiveQuestion(at: clock.now)
        clock.now.addTimeInterval(0.75)
        XCTAssertEqual(try fixture.opacity(at: now()), 0.36, accuracy: 0.001)
    }

    func testMacLightTrialFromWelcomeDoesNotReplayAnExistingWaitingFlash() throws {
        var preferences = DeckPreferences.initial(project: nil)
        preferences.menuBarLightEnabled = true
        preferences.menuBarLighting.rules["waiting_input"]?.style = .flash
        preferences.menuBarLighting.rules["waiting_input"]?.flashCount = 1
        let clock = TestReminderClock()
        let now = clock.mediaTimeSource()
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences), mediaTime: now)
        defer { fixture.shutdown() }
        let store = fixture.settings.store
        store.reminderClock = clock
        let flow = OnboardingCoordinator(store: store, harnesses: fixture.settings.onboarding, reduceTransparency: { false })
        flow.showStep(.lighting)
        let host = OffscreenViewHost(rootView: OnboardingWelcomeView(coordinator: flow))
        defer { host.teardown() }
        fixture.receiveQuestion(at: clock.now)
        clock.now.addTimeInterval(0.75)
        XCTAssertEqual(try fixture.opacity(at: now()), 0.36, accuracy: 0.001)
        clock.now.addTimeInterval(1)
        let button = try XCTUnwrap(host.findAccessibilityElement(exactLabel: "试灯", role: .button))
        XCTAssertTrue(button.accessibilityPerformPress())
        host.pumpLayout()
        XCTAssertEqual(try fixture.stripColor(), "2484FF")
        clock.now.addTimeInterval(3)
        XCTAssertEqual(try fixture.stripColor(), "FFB800")
        clock.now.addTimeInterval(0.75)
        XCTAssertEqual(try fixture.opacity(at: now()), 1, accuracy: 0.001, "试灯前已结束的闪烁不能重播")
    }

    func testMacLightTrialKeepsItsColorWhileApprovalAndNewErrorsUpdateBadgeQueueAndNotifications() throws {
        var preferences = DeckPreferences.initial(project: nil)
        preferences.menuBarLightEnabled = true
        preferences.menuBarStyle = .smartCount
        // Older keyboard-derived configurations can rank idle first. The screen always skips it.
        preferences.menuBarLighting.priorityOrder = [.idle, .error, .waitingInput, .finished, .working]
        // Matching custom colors force the trial to pick a contrasting color at the start.
        preferences.menuBarLighting.rules["working"]?.color = "00FF00"
        preferences.menuBarLighting.rules["waiting_input"]?.color = "00FF00"
        preferences.menuBarLighting.rules["error"]?.color = "FF0000"
        let fixture = try MacLightDisplayFixture(persistence: InMemoryPreferenceStore(initial: preferences))
        defer { fixture.shutdown() }
        let store = fixture.settings.store
        let clock = TestReminderClock()
        store.reminderClock = clock
        let approval = TestSupport.aggregate(id: "claude:approval", harness: .claude, state: .waitingInput,
                                             cwd: "/tmp", title: "Approval", blockerSummary: "Approve?")
        let running = ["claude:first", "claude:second"].map {
            TestSupport.aggregate(id: $0, harness: .claude, state: .working, cwd: "/tmp", title: $0)
        }
        store.ingestSnapshot(MonitorSnapshot(capturedAt: clock.now.ISO8601Format(), sessions: [approval] + running))
        let host = fixture.host()
        defer { host.teardown() }
        var notifications: [String] = []
        store.didTransition = { notifications.append($0.id) }
        store.ambientPreviewRequested = { _ in XCTFail("屏幕试灯不应触发键盘试灯") }
        XCTAssertEqual(try fixture.stripColor(), "00FF00")
        try host.press("在选中屏幕试灯")
        let trial = try fixture.stripColor()
        XCTAssertNotEqual(trial, "00FF00")
        clock.now.addTimeInterval(1)
        let errors = running.map {
            TestSupport.aggregate(id: $0.sessionId, harness: .claude, state: .error, cwd: "/tmp", title: $0.sessionId,
                                  updatedAt: clock.now.ISO8601Format(), errorMessage: "Failed")
        }
        store.ingestSnapshot(MonitorSnapshot(capturedAt: clock.now.ISO8601Format(), sessions: [approval] + errors))
        let status = MenuBarStatusSignature(snapshot: store.surfaceSnapshot)
        XCTAssertEqual(status.indicator.tone, .error)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: status), " 2")
        XCTAssertEqual(store.attentionQueue.map(\.displayState), [.waitingInput, .error, .error])
        XCTAssertEqual(notifications.sorted(), ["claude:first", "claude:second"])
        XCTAssertEqual(try fixture.stripColor(), trial)
        clock.now.addTimeInterval(1.99)
        XCTAssertEqual(try fixture.stripColor(), trial)
        clock.now.addTimeInterval(0.01)
        XCTAssertEqual(try fixture.stripColor(), "FF0000")
        XCTAssertEqual(notifications.sorted(), ["claude:first", "claude:second"])
    }

    func testMacLightTrialUsesSelectedScreensEvenWhenDisabledAndLeavesPreferencesAlone() throws {
        let fixture = try MacLightDisplayFixture()
        defer { fixture.shutdown() }
        fixture.screens.environment.displays = [MacLightDisplayFixture.builtIn, MacLightDisplayFixture.external]
        let host = fixture.host()
        defer { host.teardown() }
        let store = fixture.settings.store
        let clock = TestReminderClock()
        store.reminderClock = clock
        try host.press("所有屏幕")
        let before = store.preferences
        XCTAssertFalse(before.menuBarLightEnabled)
        try host.press("在选中屏幕试灯")
        clock.now.addTimeInterval(2.99)
        XCTAssertEqual(fixture.visibleFrames, [MacLightDisplayFixture.builtInBar, MacLightDisplayFixture.externalBar])
        clock.now.addTimeInterval(0.01)
        host.pumpLayout()
        XCTAssertEqual(fixture.visibleFrames, [])
        XCTAssertNotNil(host.findAccessibilityElement(exactLabel: "内置屏幕，屏幕状态：未开启"))
        XCTAssertEqual(store.preferences, before)
    }
}

@MainActor
private extension TestReminderClock {
    // Sample animations ahead of real time, advancing the store timer and Core Animation together.
    func mediaTimeSource() -> () -> CFTimeInterval {
        let origin = now
        let start = CACurrentMediaTime() + 60
        return { start + self.now.timeIntervalSince(origin) }
    }
}

@MainActor
private extension MacLightDisplayFixture {
    func receiveQuestion(at date: Date) {
        let timestamp = date.ISO8601Format()
        let question = TestSupport.aggregate(id: "claude:question", harness: .claude, state: .waitingInput,
                                             cwd: "/tmp", title: "Question", updatedAt: timestamp)
        settings.store.ingestSnapshot(MonitorSnapshot(capturedAt: timestamp, sessions: [question]))
    }

    func opacity(at time: CFTimeInterval, frame: NSRect = Self.builtInBar) throws -> Float {
        let panel = NSApp.windows.first { $0 is MenuBarLightPanel && $0.isVisible && $0.frame == frame }
        let root = try XCTUnwrap(panel?.contentView?.layer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.speed = 0
        root.timeOffset = time
        CATransaction.commit()
        CATransaction.flush()
        defer {
            root.speed = 1
            root.timeOffset = 0
        }
        return try XCTUnwrap(root.presentation()?.sublayers?.first?.opacity)
    }

    func stripColor(at frame: NSRect = Self.builtInBar) throws -> String {
        let panel = NSApp.windows.first { $0 is MenuBarLightPanel && $0.isVisible && $0.frame == frame }
        let strip = try XCTUnwrap(panel?.contentView?.layer?.sublayers?.first as? CAGradientLayer)
        let tint = try XCTUnwrap((strip.colors as? [CGColor])?.first)
        let rgb = try XCTUnwrap(NSColor(cgColor: tint)?.usingColorSpace(.sRGB))
        return [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            .map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
    }
}
