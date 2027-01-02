import Foundation
import XCTest

@MainActor
final class SettingsModifyRestartUITests: L4UITestCase {
    private let mainWindowID = "agentdeck.mainWindow"
    private let skipButtonID = "onboarding.welcome.skipButton"
    private let settingsButtonID = "dashboard.toolbar.settingsButton"

    private let settingsWindowID = "settings.window"
    private let settingsSearchFieldID = "settings.searchField"
    private let fullScreenSearchResultID = "settings.searchResult.menubar-light-full-screen"
    private let hideInFullScreenToggleID = "settings.macMenuBar.hideInFullScreenToggle"

    private let searchQuery = "fullscreen"
    private let preferenceJSONKey = "menuBarLightHideInFullScreen"

    // MARK: - P0 Workflow: Search -> Modify Persistable Setting -> Terminate -> Relaunch Same Profile -> Verify UI + Disk

    func testSettingsSearchModifyAndPersistAcrossRestart() throws {
        let scenario = "settings-search-modify-persist-restart"
        let firstRun = try launchBlankIsolatedApp()

        // Confirm isolated profile lives strictly inside temp directory (never personal Application Support).
        assertIsolatedProfilePath(firstRun.preferencesURL, scenario: scenario, step: "verify-isolated-profile-path")

        // 1. Complete first-launch transition to Dashboard via real Skip button.
        let mainWindow = waitForElement(
            firstRun.app.windows[mainWindowID],
            scenario: scenario,
            step: "wait-main-window-first-launch",
            expected: "AgentDeckTestApp main window opens on fresh isolated profile"
        )
        let skipButton = waitForElement(
            mainWindow.buttons[skipButtonID],
            scenario: scenario,
            step: "locate-welcome-skip-button",
            expected: "Welcome onboarding Skip button is visible on fresh profile"
        )
        skipButton.click()
        waitForDisappearance(
            skipButton,
            scenario: scenario,
            step: "wait-welcome-dismiss",
            expected: "Welcome onboarding closes after clicking Skip"
        )

        // 2. Open Settings from the real Dashboard toolbar entry point.
        let settingsWindow = openSettingsFromDashboard(
            app: firstRun.app,
            mainWindow: mainWindow,
            scenario: scenario,
            stepPrefix: "launch1"
        )

        // 3. Search via real keyboard input, select matching result, and locate target switch control.
        let toggleBefore = navigateViaSearchToHideInFullScreenToggle(
            settingsWindow: settingsWindow,
            scenario: scenario,
            stepPrefix: "launch1"
        )

        // 4. Record original displayed & persisted value (default OFF / false).
        let originalUIValue = switchBoolValue(toggleBefore)
        XCTAssertEqual(
            originalUIValue,
            false,
            "[scenario: \(scenario)] [step: launch1-record-original-ui-value] Expected original UI switch value to be false, actual \(String(describing: originalUIValue))"
        )
        let originalDiskValue = try readPersistedBoolPreference(key: preferenceJSONKey, at: firstRun.preferencesURL)
        XCTAssertEqual(
            originalDiskValue ?? false,
            false,
            "[scenario: \(scenario)] [step: launch1-record-original-disk-value] Expected original persisted \(preferenceJSONKey) to be false, actual \(String(describing: originalDiskValue))"
        )
        captureTestWindowScreenshot(app: firstRun.app, step: "settings-before-modify", window: settingsWindow)

        // 5. Operate the real switch control and assert the new value is immediately visible in UI.
        toggleBefore.click()
        waitForPredicate(
            "value == 1",
            object: toggleBefore,
            scenario: scenario,
            step: "launch1-verify-immediate-ui-update",
            expected: "Hide-in-fullscreen switch immediately displays ON (1) after real click"
        )
        XCTAssertEqual(
            switchBoolValue(toggleBefore),
            true,
            "[scenario: \(scenario)] [step: launch1-assert-modified-ui-value] Expected modified UI switch value to be true"
        )
        captureTestWindowScreenshot(app: firstRun.app, step: "settings-after-modify", window: settingsWindow)

        // 6. Completely terminate AgentDeckTestApp and relaunch using the exact same temporary profile directory.
        let restartedRun = relaunchIsolatedApp(
            firstRun,
            scenario: scenario,
            step: "restart-same-profile"
        )

        // 7. Wait for relaunched Dashboard (onboarding already skipped) and re-open Settings.
        let relaunchedMainWindow = waitForElement(
            restartedRun.app.windows[mainWindowID],
            scenario: scenario,
            step: "launch2-wait-main-window",
            expected: "Relaunched AgentDeckTestApp main window opens directly into Dashboard on same profile"
        )
        let relaunchedSettingsWindow = openSettingsFromDashboard(
            app: restartedRun.app,
            mainWindow: relaunchedMainWindow,
            scenario: scenario,
            stepPrefix: "launch2"
        )

        // 8. Re-search and confirm the UI displays the persisted ON value after restart.
        let toggleAfterRestart = navigateViaSearchToHideInFullScreenToggle(
            settingsWindow: relaunchedSettingsWindow,
            scenario: scenario,
            stepPrefix: "launch2"
        )
        waitForPredicate(
            "value == 1",
            object: toggleAfterRestart,
            scenario: scenario,
            step: "launch2-verify-persisted-ui-value",
            expected: "Relaunched Settings UI displays persisted ON (1) value for hide-in-fullscreen toggle"
        )
        XCTAssertEqual(
            switchBoolValue(toggleAfterRestart),
            true,
            "[scenario: \(scenario)] [step: launch2-assert-restarted-ui-value] Expected restarted UI switch value to be true"
        )
        captureTestWindowScreenshot(
            app: restartedRun.app,
            step: "settings-after-restart",
            window: relaunchedSettingsWindow
        )

        // 9. Independently verify persisted preferences.json on disk (an in-memory-only change MUST fail here).
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: restartedRun.preferencesURL.path),
            "[scenario: \(scenario)] [step: launch2-verify-preferences-file-exists] Expected preferences.json to exist on disk at isolated profile path"
        )
        let persistedDiskValue = try readPersistedBoolPreference(key: preferenceJSONKey, at: restartedRun.preferencesURL)
        XCTAssertEqual(
            persistedDiskValue,
            true,
            "[scenario: \(scenario)] [step: launch2-verify-independent-disk-persistence] Expected preferences.json \(preferenceJSONKey) == true on disk, actual \(String(describing: persistedDiskValue))"
        )
    }

    // MARK: - Profile Isolation: Fresh Temporary Profile Must Not Inherit Previous Modification

    func testFreshProfileDoesNotInheritPreviousSettingsModification() throws {
        let scenario = "settings-fresh-profile-isolation"

        // 1. Modify setting in Profile A and confirm persistence on Profile A's disk file.
        let runA = try launchBlankIsolatedApp()
        assertIsolatedProfilePath(runA.preferencesURL, scenario: scenario, step: "profileA-verify-isolated-path")

        let mainWindowA = waitForElement(
            runA.app.windows[mainWindowID],
            scenario: scenario,
            step: "profileA-wait-main-window",
            expected: "Profile A main window opens"
        )
        let skipA = waitForElement(
            mainWindowA.buttons[skipButtonID],
            scenario: scenario,
            step: "profileA-locate-skip",
            expected: "Profile A welcome Skip button is visible"
        )
        skipA.click()
        waitForDisappearance(
            skipA,
            scenario: scenario,
            step: "profileA-dismiss-welcome",
            expected: "Profile A welcome closes"
        )

        let settingsA = openSettingsFromDashboard(
            app: runA.app,
            mainWindow: mainWindowA,
            scenario: scenario,
            stepPrefix: "profileA"
        )
        let toggleA = navigateViaSearchToHideInFullScreenToggle(
            settingsWindow: settingsA,
            scenario: scenario,
            stepPrefix: "profileA"
        )
        toggleA.click()
        waitForPredicate(
            "value == 1",
            object: toggleA,
            scenario: scenario,
            step: "profileA-wait-toggle-on",
            expected: "Profile A hide-in-fullscreen switch turns ON"
        )
        XCTAssertEqual(
            try readPersistedBoolPreference(key: preferenceJSONKey, at: runA.preferencesURL),
            true,
            "[scenario: \(scenario)] [step: profileA-verify-disk-persisted] Expected Profile A preferences.json to persist true"
        )

        let profileADir = runA.profileDirectory
        let rootDirA = runA.rootDirectory
        teardownRun(runA)
        XCTAssertEqual(
            runA.app.state,
            .notRunning,
            "[scenario: \(scenario)] [step: profileA-verify-terminated] Profile A app must terminate cleanly"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: rootDirA.path),
            "[scenario: \(scenario)] [step: profileA-verify-cleaned] Profile A temporary directory must be cleaned up"
        )

        // 2. Launch a brand-new fresh temporary profile (Profile B) and verify zero inherited modification.
        let runB = try launchBlankIsolatedApp()
        assertIsolatedProfilePath(runB.preferencesURL, scenario: scenario, step: "profileB-verify-isolated-path")
        XCTAssertNotEqual(
            runB.profileDirectory.standardizedFileURL,
            profileADir.standardizedFileURL,
            "[scenario: \(scenario)] [step: profileB-distinct-dir] Fresh profile must use a distinct temporary directory"
        )

        let mainWindowB = waitForElement(
            runB.app.windows[mainWindowID],
            scenario: scenario,
            step: "profileB-wait-main-window",
            expected: "Fresh Profile B main window opens"
        )
        let skipB = waitForElement(
            mainWindowB.buttons[skipButtonID],
            scenario: scenario,
            step: "profileB-verify-fresh-welcome",
            expected: "Welcome onboarding reappears on fresh Profile B"
        )
        skipB.click()
        waitForDisappearance(
            skipB,
            scenario: scenario,
            step: "profileB-dismiss-welcome",
            expected: "Profile B welcome closes"
        )

        let settingsB = openSettingsFromDashboard(
            app: runB.app,
            mainWindow: mainWindowB,
            scenario: scenario,
            stepPrefix: "profileB"
        )
        let toggleB = navigateViaSearchToHideInFullScreenToggle(
            settingsWindow: settingsB,
            scenario: scenario,
            stepPrefix: "profileB"
        )
        XCTAssertEqual(
            switchBoolValue(toggleB),
            false,
            "[scenario: \(scenario)] [step: profileB-verify-default-off] Fresh profile must NOT inherit Profile A's modification; expected false, actual \(String(describing: switchBoolValue(toggleB)))"
        )
        let diskValueB = try readPersistedBoolPreference(key: preferenceJSONKey, at: runB.preferencesURL)
        XCTAssertEqual(
            diskValueB ?? false,
            false,
            "[scenario: \(scenario)] [step: profileB-verify-disk-default] Fresh profile preferences.json must remain default false"
        )
        captureTestWindowScreenshot(app: runB.app, step: "fresh-profile-default", window: settingsB)
    }

    // MARK: - Real UI Workflow Helpers

    private func openSettingsFromDashboard(
        app: XCUIApplication,
        mainWindow: XCUIElement,
        scenario: String,
        stepPrefix: String
    ) -> XCUIElement {
        let settingsButton = waitForElement(
            mainWindow.buttons[settingsButtonID],
            scenario: scenario,
            step: "\(stepPrefix)-locate-dashboard-settings-button",
            expected: "Dashboard toolbar settings button is visible"
        )
        settingsButton.click()

        return waitForElement(
            app.windows[settingsWindowID],
            scenario: scenario,
            step: "\(stepPrefix)-wait-settings-window",
            expected: "Dedicated Settings window opens after clicking Dashboard settings button"
        )
    }

    private func navigateViaSearchToHideInFullScreenToggle(
        settingsWindow: XCUIElement,
        scenario: String,
        stepPrefix: String
    ) -> XCUIElement {
        let searchField = waitForElement(
            settingsWindow.textFields[settingsSearchFieldID],
            scenario: scenario,
            step: "\(stepPrefix)-locate-settings-search-field",
            expected: "Settings sidebar search field is visible"
        )
        searchField.click()
        searchField.typeText(searchQuery)

        let searchResult = waitForElement(
            settingsWindow.buttons[fullScreenSearchResultID],
            scenario: scenario,
            step: "\(stepPrefix)-locate-search-result",
            expected: "Settings search displays matching result '\(fullScreenSearchResultID)' for query '\(searchQuery)'"
        )
        searchResult.click()

        let targetToggle = settingsWindow.descendants(matching: .any)[hideInFullScreenToggleID]
        waitForElement(
            targetToggle,
            scenario: scenario,
            step: "\(stepPrefix)-locate-target-switch",
            expected: "Selecting search result navigates to Mac Top Light pane and exposes switch '\(hideInFullScreenToggleID)'"
        )

        // Ensure the switch is hittable inside the Settings window and its frame has settled
        // across consecutive polls after SettingsView's async scrollTo animation before clicking.
        var previousFrame: CGRect?
        waitForCondition(
            scenario: scenario,
            step: "\(stepPrefix)-wait-target-switch-settled",
            expected: "Switch '\(hideInFullScreenToggleID)' is hittable and stationary inside Settings window",
            pollInterval: 0.1,
            describeActual: {
                "exists=\(targetToggle.exists), isHittable=\(targetToggle.isHittable), toggleFrame=\(targetToggle.frame), windowFrame=\(settingsWindow.frame)"
            }
        ) {
            guard targetToggle.exists, targetToggle.isHittable else {
                previousFrame = nil
                return false
            }
            let currentFrame = targetToggle.frame
            guard !currentFrame.isEmpty, settingsWindow.frame.contains(currentFrame) else {
                previousFrame = nil
                return false
            }
            defer { previousFrame = currentFrame }
            guard let lastFrame = previousFrame else {
                return false
            }
            return abs(lastFrame.minX - currentFrame.minX) < 0.5
                && abs(lastFrame.minY - currentFrame.minY) < 0.5
                && abs(lastFrame.width - currentFrame.width) < 0.5
                && abs(lastFrame.height - currentFrame.height) < 0.5
        }

        return targetToggle
    }

    private func switchBoolValue(_ element: XCUIElement) -> Bool? {
        if let boolVal = element.value as? Bool { return boolVal }
        if let numVal = element.value as? NSNumber { return numVal.intValue != 0 }
        if let intVal = element.value as? Int { return intVal != 0 }
        if let strVal = element.value as? String {
            let trimmed = strVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed == "1" || trimmed == "true" { return true }
            if trimmed == "0" || trimmed == "false" { return false }
        }
        return nil
    }

    private func readPersistedBoolPreference(key: String, at url: URL) throws -> Bool? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any],
            "preferences.json at \(url.lastPathComponent) must be a valid JSON object"
        )
        return json[key] as? Bool
    }

    private func assertIsolatedProfilePath(
        _ preferencesURL: URL,
        scenario: String,
        step: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).standardizedFileURL.path
        let actualPath = preferencesURL.standardizedFileURL.path
        XCTAssertTrue(
            actualPath.hasPrefix(tempRoot),
            "[scenario: \(scenario)] [step: \(step)] Isolated preferences must live inside temp directory, not personal user profile",
            file: file,
            line: line
        )
        XCTAssertFalse(
            actualPath.contains("/Library/Application Support/AgentDeck/"),
            "[scenario: \(scenario)] [step: \(step)] Test must never target daily Application Support preferences",
            file: file,
            line: line
        )
    }
}
