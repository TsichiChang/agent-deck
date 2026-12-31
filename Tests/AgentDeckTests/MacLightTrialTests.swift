@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import QuartzCore
import XCTest

@MainActor
extension SettingsConsolidationAndFocusTests {
    func testMacLightTrialKeepsItsColorWhileApprovalAndNewErrorsUpdateBadgeQueueAndNotifications() throws {
        var preferences = DeckPreferences.initial(project: nil)
        preferences.menuBarLightEnabled = true
        preferences.menuBarStyle = .smartCount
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
        try host.pressLightControl("在选中屏幕试灯")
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
        try host.pressLightControl("所有屏幕")
        let before = store.preferences
        XCTAssertFalse(before.menuBarLightEnabled)
        try host.pressLightControl("在选中屏幕试灯")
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
private extension MacLightDisplayFixture {
    func stripColor(at frame: NSRect = Self.builtInBar) throws -> String {
        let panel = NSApp.windows.first { $0 is MenuBarLightPanel && $0.isVisible && $0.frame == frame }
        let strip = try XCTUnwrap(panel?.contentView?.layer?.sublayers?.first as? CAGradientLayer)
        let tint = try XCTUnwrap((strip.colors as? [CGColor])?.first)
        let rgb = try XCTUnwrap(NSColor(cgColor: tint)?.usingColorSpace(.sRGB))
        return [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            .map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
    }
}

@MainActor
private extension OffscreenViewHost where Content == SettingsWindowView {
    func pressLightControl(_ label: String) throws {
        let control = try XCTUnwrap(findAccessibilityElement(exactLabel: label), label)
        XCTAssertTrue(control.accessibilityPerformPress(), label)
        pumpLayout()
    }
}
