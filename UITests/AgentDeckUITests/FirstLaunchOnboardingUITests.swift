import Foundation
import XCTest

@MainActor
final class FirstLaunchOnboardingUITests: L4UITestCase {
    private let skipButtonID = "onboarding.welcome.skipButton"
    private let welcomeTitleID = "onboarding.welcome.title"
    private let appearanceButtonID = "dashboard.toolbar.appearanceButton"
    private let quickSwitcherButtonID = "dashboard.toolbar.quickSwitcherButton"
    private let settingsButtonID = "dashboard.toolbar.settingsButton"
    private let quickStartDismissButtonID = "dashboard.quickStart.dismissButton"

    func testFirstLaunchSkipWelcomeAndPerformDashboardOperation() throws {
        let scenario = "first-launch-skip-onboarding-to-dashboard"
        let run = try launchBlankIsolatedApp()
        let app = run.app

        // 1. Wait explicitly for main window and Welcome onboarding UI
        let mainWindow = waitForElement(
            app.windows.firstMatch,
            scenario: scenario,
            step: "wait-main-window",
            expected: "AgentDeckTestApp main window opens on fresh blank profile"
        )
        let welcomeTitle = waitForElement(
            mainWindow.staticTexts[welcomeTitleID],
            scenario: scenario,
            step: "locate-welcome-title",
            expected: "Welcome onboarding title '欢迎使用 AgentDeck' is visible"
        )
        XCTAssertEqual(
            welcomeTitle.value as? String ?? welcomeTitle.label,
            "欢迎使用 AgentDeck",
            "[scenario: \(scenario)] [step: verify-welcome-title] Welcome title text mismatch"
        )

        let skipButton = waitForElement(
            mainWindow.buttons[skipButtonID],
            scenario: scenario,
            step: "locate-skip-button",
            expected: "Welcome onboarding Skip button is visible"
        )
        captureTestWindowScreenshot(app: app, step: "welcome-screen")

        // 2. Real click on Skip onboarding
        skipButton.click()

        // 3. Wait explicitly for Welcome onboarding to close and interactive Dashboard console to appear
        waitForDisappearance(
            skipButton,
            scenario: scenario,
            step: "wait-welcome-dismiss",
            expected: "Welcome onboarding view disappears after clicking Skip"
        )

        let appearanceButton = waitForElement(
            mainWindow.buttons[appearanceButtonID],
            scenario: scenario,
            step: "wait-dashboard-appearance-button",
            expected: "Interactive Dashboard toolbar appearance button becomes visible"
        )
        _ = waitForElement(
            mainWindow.buttons[quickSwitcherButtonID],
            scenario: scenario,
            step: "wait-dashboard-quickswitcher-button",
            expected: "Interactive Dashboard search button becomes visible"
        )
        _ = waitForElement(
            mainWindow.buttons[settingsButtonID],
            scenario: scenario,
            step: "wait-dashboard-settings-button",
            expected: "Interactive Dashboard settings button becomes visible"
        )

        // 4. Perform an observable real UI operation inside the interactive Dashboard console:
        //    Verify initial appearance is '跟随系统', click appearance toggle, assert observable label change to '深色'.
        XCTAssertTrue(
            appearanceButton.label.contains("跟随系统"),
            "[scenario: \(scenario)] [step: verify-initial-appearance] Expected appearance label to contain '跟随系统', actual '\(appearanceButton.label)'"
        )
        appearanceButton.click()

        waitForPredicate(
            "label CONTAINS '深色'",
            object: appearanceButton,
            scenario: scenario,
            step: "verify-appearance-switched-dark",
            expected: "Appearance button accessibility label updates to contain '深色' after real click"
        )
        captureTestWindowScreenshot(app: app, step: "dashboard-after-appearance-click")

        // 5. Also dismiss Quick Start card if visible and verify isolated preferences persisted onboarding.welcome == skipped
        let dismissQuickStart = mainWindow.buttons[quickStartDismissButtonID]
        if dismissQuickStart.waitForExistence(timeout: 2.0) {
            dismissQuickStart.click()
            waitForDisappearance(
                dismissQuickStart,
                scenario: scenario,
                step: "verify-quickstart-dismissed",
                expected: "Quick Start card dismisses when clicking close button"
            )
        }

        // Verify isolated temp profile preferences recorded skipped welcome state
        let prefsData = try Data(contentsOf: run.preferencesURL)
        let prefsText = try XCTUnwrap(String(data: prefsData, encoding: .utf8))
        XCTAssertTrue(
            prefsText.contains("\"welcome\" : \"skipped\"") || prefsText.contains("\"welcome\":\"skipped\""),
            "[scenario: \(scenario)] [step: verify-isolated-preferences] Expected isolated preferences.json to persist onboarding.welcome=skipped"
        )
    }

    func testSecondFreshBlankProfileReproducesFirstLaunchAndCleansUp() throws {
        let scenario = "second-blank-profile-reproducibility-and-cleanup"
        let run = try launchBlankIsolatedApp()
        let app = run.app

        let mainWindow = waitForElement(
            app.windows.firstMatch,
            scenario: scenario,
            step: "wait-second-run-window",
            expected: "Second fresh blank profile opens main window"
        )
        let skipButton = waitForElement(
            mainWindow.buttons[skipButtonID],
            scenario: scenario,
            step: "verify-welcome-reappears-on-second-blank-profile",
            expected: "Welcome Skip button appears again on a brand-new blank profile (zero leaked state)"
        )

        skipButton.click()

        let appearanceButton = waitForElement(
            mainWindow.buttons[appearanceButtonID],
            scenario: scenario,
            step: "wait-second-run-dashboard",
            expected: "Interactive Dashboard toolbar appears after skipping welcome on second run"
        )
        XCTAssertTrue(
            appearanceButton.label.contains("跟随系统"),
            "[scenario: \(scenario)] [step: verify-second-run-fresh-appearance] Expected fresh appearance '跟随系统' (no defaults leaked from run 1), actual '\(appearanceButton.label)'"
        )
        captureTestWindowScreenshot(app: app, step: "second-blank-run-dashboard")

        // Verify clean teardown of process & temp directory
        let rootDir = run.rootDirectory
        teardownRun(run)

        XCTAssertEqual(
            app.state,
            .notRunning,
            "[scenario: \(scenario)] [step: verify-process-terminated] AgentDeckTestApp process must terminate cleanly"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: rootDir.path),
            "[scenario: \(scenario)] [step: verify-temp-dir-cleaned] Temporary profile root must be removed on teardown"
        )
    }
}
