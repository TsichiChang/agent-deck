import AgentDeckTestSupport
@testable import AgentDeckUI
import AppKit
import QuartzCore

/// Compatibility shims keeping unmigrated legacy `AgentDeckTests` suites compiling
/// while `#85` lighting & multi-screen tests live in L1/L2/L3 targets.
/// Removed in `#86` once `#82`-`#84` complete migration.
typealias MacLightDisplayFixture = AgentDeckTestSupport.MacLightDisplayFixture
typealias MacMenuBarSettingsFixture = AgentDeckTestSupport.MacMenuBarSettingsFixture

@MainActor
extension TestReminderClock {
    func mediaTimeSource() -> () -> CFTimeInterval {
        let start = CACurrentMediaTime() + 60
        return { start + self.elapsed / .seconds(1) }
    }
}

@MainActor
extension SettingsConsolidationAndFocusTests {
    func openLightingMenu(in host: OffscreenViewHost<MenuBarPopoverView>) throws -> NSMenu {
        try host.openLightingMenu()
    }
}
