import Foundation
import XCTest

@MainActor
final class LightingPresetRestoreUITests: L4UITestCase {
    private let dashboardSettingsButtonID = "dashboard.toolbar.settingsButton"
    private let settingsWindowID = "settings.window"
    private let settingsSidebarMade90ID = "settings.sidebar.made90"

    private let presetStandardID = "lighting.made90.preset.standard"
    private let presetFocusID = "lighting.made90.preset.focus"
    private let presetMinimalID = "lighting.made90.preset.minimal"
    private let previewStatusID = "lighting.made90.previewStatus"
    private let previewBarID = "lighting.made90.previewBar"
    private let previewDemoButtonID = "lighting.made90.previewDemoButton"
    private let resetButtonID = "lighting.made90.resetButton"
    private let brightnessReadoutID = "lighting.made90.brightnessReadout"

    private struct SavedPreferencesSnapshot: Decodable {
        struct Rule: Decodable {
            let enabled: Bool
            let color: String
            let style: String
            let flashCount: Int
        }

        struct Lighting: Decodable {
            let brightness: Double
            let transitionSeconds: Double
            let transitionCurve: String
            let rules: [String: Rule]
        }

        let ambientEnabled: Bool
        let nativeAmbient: Bool
        let lighting: Lighting
    }

    private struct RecordedAmbientPayload: Decodable, Equatable {
        let preset: String
        let ambientEnabled: Bool
        let nativeAmbientEnabled: Bool
        let brightness: Double
        let transitionSeconds: Double
        let transitionCurve: String
        let idleStyle: String
        let workingStyle: String
        let errorFlashCount: Int
        let macroState: String?
        let macroColorHex: String?
        let outputMode: String
        let previewRequest: String?
    }

    private func makeInitialFocusPreferencesJSON() -> Data {
        let json = """
        {
          "ambientEnabled": true,
          "lighting": {
            "brightness": 0.8,
            "rules": {
              "idle": {
                "color": "F5F8FF",
                "enabled": true,
                "flashCount": 2,
                "flashGapSeconds": 0.25,
                "flashOnSeconds": 0.4,
                "maxBrightness": 0.7,
                "minBrightness": 0.15,
                "periodSeconds": 4.4,
                "style": "releaseNative"
              }
            },
            "transitionCurve": "smootherstep",
            "transitionSeconds": 1.15,
            "urgentTransitionSeconds": 0.18
          },
          "nativeAmbient": true,
          "onboarding": {
            "firstCloseHintShown": false,
            "pendingRestarts": [],
            "quickStartDismissed": true,
            "welcome": "skipped"
          }
        }
        """
        return Data(json.utf8)
    }

    private func decodeSavedPreferences(at url: URL) -> SavedPreferencesSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SavedPreferencesSnapshot.self, from: data)
    }

    private func recordedAmbientRenders(at url: URL) -> [RecordedAmbientPayload] {
        let decoder = JSONDecoder()
        return readRecordedRequests(at: url)
            .filter { $0.kind == "ambient_render" && $0.hostKind == "made90_mock" }
            .compactMap { entry -> RecordedAmbientPayload? in
                guard let detail = entry.detail, let data = detail.data(using: .utf8) else { return nil }
                return try? decoder.decode(RecordedAmbientPayload.self, from: data)
            }
    }

    private func staticTextString(_ element: XCUIElement) -> String {
        (element.value as? String) ?? element.label
    }

    private func openMade90LightingStudio(
        app: XCUIApplication,
        scenario: String,
        stepPrefix: String
    ) -> XCUIElement {
        let mainWindow = waitForElement(
            app.windows["agentdeck.mainWindow"].exists ? app.windows["agentdeck.mainWindow"] : app.windows.firstMatch,
            scenario: scenario,
            step: "\(stepPrefix)-wait-main-window",
            expected: "AgentDeckTestApp main dashboard window is visible"
        )
        let settingsButton = waitForElement(
            mainWindow.buttons[dashboardSettingsButtonID],
            scenario: scenario,
            step: "\(stepPrefix)-locate-settings-button",
            expected: "Dashboard toolbar Settings button is visible"
        )
        settingsButton.click()

        let settingsWindow = waitForElement(
            app.windows[settingsWindowID],
            scenario: scenario,
            step: "\(stepPrefix)-wait-settings-window",
            expected: "Dedicated Settings window opens after clicking Settings button"
        )
        let made90SidebarButton = waitForElement(
            settingsWindow.buttons[settingsSidebarMade90ID],
            scenario: scenario,
            step: "\(stepPrefix)-locate-made90-sidebar",
            expected: "MADE90 Lighting Studio sidebar row is visible in Settings window"
        )
        made90SidebarButton.click()

        _ = waitForElement(
            settingsWindow.buttons[presetStandardID],
            scenario: scenario,
            step: "\(stepPrefix)-wait-made90-studio",
            expected: "MADE90 Lighting Studio preset cards become visible"
        )
        return settingsWindow
    }

    private func assertPresetSelection(
        in settingsWindow: XCUIElement,
        selectedID: String,
        scenario: String,
        step: String,
        reproduce: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let allIDs = [presetStandardID, presetFocusID, presetMinimalID]
        for id in allIDs {
            let button = settingsWindow.buttons[id]
            let expectedValue = (id == selectedID) ? "已选中" : "未选中"
            let actualValue = (button.value as? String) ?? "<nil>"
            XCTAssertEqual(
                actualValue,
                expectedValue,
                "[scenario: \(scenario)] [step: \(step)] Expected preset \(id) value '\(expectedValue)' | Actual: '\(actualValue)' | Reproduce: \(reproduce)",
                file: file,
                line: line
            )
        }
    }

    func testSwitchLightingPresetPreviewAndRestoreDefaultsPersists() throws {
        let scenario = "lighting-preset-switch-preview-and-restore-defaults"
        let reproduce = "./test.sh --layer L4 --filter '^xcuitest:AgentDeckUITests/LightingPresetRestoreUITests/testSwitchLightingPresetPreviewAndRestoreDefaultsPersists$'"

        // Launch isolated AgentDeckTestApp with known initial Focus preset and NO physical MADE90 connected.
        let run = try launchBlankIsolatedApp(
            t3Available: false,
            made90Detected: false,
            initialPreferencesJSON: makeInitialFocusPreferencesJSON()
        )
        let app = run.app

        // 1. Open Settings -> MADE90 Lighting Studio via real UI controls.
        let settingsWindow = openMade90LightingStudio(app: app, scenario: scenario, stepPrefix: "initial")

        let focusButton = waitForElement(
            settingsWindow.buttons[presetFocusID],
            scenario: scenario,
            step: "locate-focus-preset",
            expected: "Focus lighting preset card is visible"
        )
        let minimalButton = waitForElement(
            settingsWindow.buttons[presetMinimalID],
            scenario: scenario,
            step: "locate-minimal-preset",
            expected: "Minimal lighting preset card is visible"
        )
        let standardButton = waitForElement(
            settingsWindow.buttons[presetStandardID],
            scenario: scenario,
            step: "locate-standard-preset",
            expected: "Standard lighting preset card is visible"
        )
        let previewStatus = waitForElement(
            settingsWindow.staticTexts[previewStatusID],
            scenario: scenario,
            step: "locate-preview-status",
            expected: "Lighting studio preview status pill is visible"
        )
        let previewBar = waitForElement(
            settingsWindow.staticTexts[previewBarID],
            scenario: scenario,
            step: "locate-preview-bar",
            expected: "Lighting studio live preview bar is visible"
        )
        let brightnessReadout = waitForElement(
            settingsWindow.staticTexts[brightnessReadoutID],
            scenario: scenario,
            step: "locate-brightness-readout",
            expected: "Lighting brightness readout is visible"
        )

        // Verify initial known Focus preset in UI, preview, and mock device request log.
        waitForPredicate(
            "value == '已选中'",
            object: focusButton,
            scenario: scenario,
            step: "verify-initial-focus-selected",
            expected: "Initial Focus lighting preset card reports value '已选中'"
        )
        assertPresetSelection(
            in: settingsWindow,
            selectedID: presetFocusID,
            scenario: scenario,
            step: "verify-initial-focus-selection-exclusivity",
            reproduce: reproduce
        )
        XCTAssertEqual(
            staticTextString(previewStatus),
            "本地预览 · 原厂灯效",
            "[scenario: \(scenario)] [step: verify-initial-preview-status] Expected '本地预览 · 原厂灯效' | Actual: '\(staticTextString(previewStatus))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            staticTextString(previewBar),
            "空闲 · 原厂灯效 · 80%",
            "[scenario: \(scenario)] [step: verify-initial-preview-bar] Expected '空闲 · 原厂灯效 · 80%' | Actual: '\(staticTextString(previewBar))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            staticTextString(brightnessReadout),
            "80%",
            "[scenario: \(scenario)] [step: verify-initial-brightness] Expected '80%' | Actual: '\(staticTextString(brightnessReadout))' | Reproduce: \(reproduce)"
        )

        waitForCondition(
            scenario: scenario,
            step: "verify-initial-mock-device-focus",
            expected: "Mock MADE90 device records initial Focus preset render request",
            reproduceCommand: reproduce,
            describeActual: { "renders=\(self.recordedAmbientRenders(at: run.recordedRequestsURL))" }
        ) {
            guard let last = self.recordedAmbientRenders(at: run.recordedRequestsURL).last else { return false }
            return last.preset == "focus"
                && last.outputMode == "release_native"
                && abs(last.brightness - 0.8) < 0.001
                && last.idleStyle == "releaseNative"
        }
        captureTestWindowScreenshot(app: app, step: "initial-focus-preset", window: settingsWindow)

        // 2. Switch from Focus -> Minimal preset via real preset card click.
        minimalButton.click()

        waitForPredicate(
            "value == '已选中'",
            object: minimalButton,
            scenario: scenario,
            step: "wait-minimal-preset-selected",
            expected: "Minimal lighting preset card becomes selected after real click"
        )
        assertPresetSelection(
            in: settingsWindow,
            selectedID: presetMinimalID,
            scenario: scenario,
            step: "verify-minimal-selection-exclusivity",
            reproduce: reproduce
        )
        waitForPredicate(
            "value == '空闲 · 常亮 · #F5F8FF · 100%'",
            object: previewBar,
            scenario: scenario,
            step: "verify-minimal-preview-bar",
            expected: "Live preview bar reflects Minimal preset steady idle rule at 100% brightness"
        )
        XCTAssertEqual(
            staticTextString(previewStatus),
            "本地预览 · 空闲",
            "[scenario: \(scenario)] [step: verify-minimal-preview-status] Expected '本地预览 · 空闲' | Actual: '\(staticTextString(previewStatus))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            staticTextString(brightnessReadout),
            "100%",
            "[scenario: \(scenario)] [step: verify-minimal-brightness] Expected '100%' | Actual: '\(staticTextString(brightnessReadout))' | Reproduce: \(reproduce)"
        )

        // Trigger live preview playback via real control (works with no physical MADE90).
        let previewDemoButton = waitForElement(
            settingsWindow.buttons[previewDemoButtonID],
            scenario: scenario,
            step: "locate-preview-demo-button",
            expected: "Live transition preview button is visible"
        )
        previewDemoButton.click()

        waitForCondition(
            scenario: scenario,
            step: "verify-live-preview-demo-active",
            expected: "Preview status and preview bar enter active local preview playback",
            reproduceCommand: reproduce,
            describeActual: { "status='\(self.staticTextString(previewStatus))', bar='\(self.staticTextString(previewBar))'" }
        ) {
            self.staticTextString(previewStatus).hasPrefix("预览 · ")
                && self.staticTextString(previewBar).hasPrefix("预览 · ")
        }
        captureTestWindowScreenshot(app: app, step: "preset-minimal-preview-active", window: settingsWindow)

        // Verify saved preferences.json reflects Minimal preset.
        waitForCondition(
            scenario: scenario,
            step: "verify-minimal-saved-preferences",
            expected: "Isolated preferences.json persists Minimal lighting preset",
            reproduceCommand: reproduce,
            describeActual: { "prefs=\(String(describing: self.decodeSavedPreferences(at: run.preferencesURL)))" }
        ) {
            guard let prefs = self.decodeSavedPreferences(at: run.preferencesURL) else { return false }
            return abs(prefs.lighting.brightness - 1.0) < 0.001
                && abs(prefs.lighting.transitionSeconds - 0.45) < 0.001
                && prefs.lighting.transitionCurve == "smoothstep"
                && prefs.lighting.rules["idle"]?.style == "steady"
                && prefs.lighting.rules["working"]?.style == "steady"
                && prefs.lighting.rules["error"]?.flashCount == 3
        }

        // Verify mock device recorded Minimal preset render request.
        waitForCondition(
            scenario: scenario,
            step: "verify-minimal-mock-device-request",
            expected: "Mock MADE90 device records Minimal lighting preset render request",
            reproduceCommand: reproduce,
            describeActual: { "renders=\(self.recordedAmbientRenders(at: run.recordedRequestsURL))" }
        ) {
            guard let last = self.recordedAmbientRenders(at: run.recordedRequestsURL).last else { return false }
            return last.preset == "minimal"
                && last.outputMode == "frame"
                && abs(last.brightness - 1.0) < 0.001
                && abs(last.transitionSeconds - 0.45) < 0.001
                && last.transitionCurve == "smoothstep"
                && last.idleStyle == "steady"
                && last.workingStyle == "steady"
                && last.errorFlashCount == 3
                && last.macroColorHex == "F5F8FF"
        }

        // 3. Click Restore Defaults via real reset button.
        let resetButton = waitForElement(
            settingsWindow.buttons[resetButtonID],
            scenario: scenario,
            step: "locate-reset-button",
            expected: "Restore Defaults ('重置灯光') button is visible"
        )
        resetButton.click()

        waitForPredicate(
            "value == '已选中'",
            object: standardButton,
            scenario: scenario,
            step: "wait-default-preset-selected",
            expected: "Default ('默认') lighting preset card becomes selected after clicking Restore Defaults"
        )
        assertPresetSelection(
            in: settingsWindow,
            selectedID: presetStandardID,
            scenario: scenario,
            step: "verify-default-selection-exclusivity",
            reproduce: reproduce
        )
        waitForPredicate(
            "value == '空闲 · 呼吸 · #F5F8FF · 100%'",
            object: previewBar,
            scenario: scenario,
            step: "verify-default-preview-bar",
            expected: "Live preview bar returns to Default preset breathing idle rule at 100% brightness"
        )
        XCTAssertEqual(
            staticTextString(previewStatus),
            "本地预览 · 空闲",
            "[scenario: \(scenario)] [step: verify-default-preview-status] Expected '本地预览 · 空闲' | Actual: '\(staticTextString(previewStatus))' | Reproduce: \(reproduce)"
        )
        XCTAssertEqual(
            staticTextString(brightnessReadout),
            "100%",
            "[scenario: \(scenario)] [step: verify-default-brightness] Expected '100%' | Actual: '\(staticTextString(brightnessReadout))' | Reproduce: \(reproduce)"
        )
        captureTestWindowScreenshot(app: app, step: "preset-restored-default", window: settingsWindow)

        // Verify saved preferences.json reflects default (.standard) configuration.
        waitForCondition(
            scenario: scenario,
            step: "verify-default-saved-preferences",
            expected: "Isolated preferences.json persists Default lighting configuration",
            reproduceCommand: reproduce,
            describeActual: { "prefs=\(String(describing: self.decodeSavedPreferences(at: run.preferencesURL)))" }
        ) {
            guard let prefs = self.decodeSavedPreferences(at: run.preferencesURL) else { return false }
            return abs(prefs.lighting.brightness - 1.0) < 0.001
                && abs(prefs.lighting.transitionSeconds - 0.85) < 0.001
                && prefs.lighting.transitionCurve == "smootherstep"
                && prefs.lighting.rules["idle"]?.style == "breath"
                && prefs.lighting.rules["working"]?.style == "pingPong"
                && prefs.lighting.rules["error"]?.flashCount == 5
        }

        // Verify mock device recorded default (.standard) lighting render request.
        waitForCondition(
            scenario: scenario,
            step: "verify-default-mock-device-request",
            expected: "Mock MADE90 device records Default lighting preset render request",
            reproduceCommand: reproduce,
            describeActual: { "renders=\(self.recordedAmbientRenders(at: run.recordedRequestsURL))" }
        ) {
            guard let last = self.recordedAmbientRenders(at: run.recordedRequestsURL).last else { return false }
            return last.preset == "standard"
                && last.outputMode == "frame"
                && abs(last.brightness - 1.0) < 0.001
                && abs(last.transitionSeconds - 0.85) < 0.001
                && last.transitionCurve == "smootherstep"
                && last.idleStyle == "breath"
                && last.workingStyle == "pingPong"
                && last.errorFlashCount == 5
                && last.macroColorHex == "F5F8FF"
        }

        // 4. Close and reopen Settings window via real controls and confirm Default persists.
        let closeButton = waitForElement(
            settingsWindow.buttons[XCUIIdentifierCloseWindow],
            scenario: scenario,
            step: "locate-settings-close-button",
            expected: "Settings window close button is visible"
        )
        closeButton.click()
        waitForDisappearance(
            settingsWindow,
            scenario: scenario,
            step: "wait-settings-window-closed",
            expected: "Settings window closes after clicking close button"
        )

        let reopenedSettings = openMade90LightingStudio(app: app, scenario: scenario, stepPrefix: "reopen")
        assertPresetSelection(
            in: reopenedSettings,
            selectedID: presetStandardID,
            scenario: scenario,
            step: "verify-default-persists-after-reopen",
            reproduce: reproduce
        )
        XCTAssertEqual(
            staticTextString(reopenedSettings.staticTexts[previewBarID]),
            "空闲 · 呼吸 · #F5F8FF · 100%",
            "[scenario: \(scenario)] [step: verify-default-preview-after-reopen] Expected '空闲 · 呼吸 · #F5F8FF · 100%' | Actual: '\(staticTextString(reopenedSettings.staticTexts[previewBarID]))' | Reproduce: \(reproduce)"
        )

        // 5. Relaunch AgentDeckTestApp against the SAME isolated temp profile and confirm Default persists.
        let relaunchedRun = relaunchIsolatedApp(run, scenario: scenario, step: "relaunch-after-restore")
        let relaunchedApp = relaunchedRun.app

        let relaunchedSettings = openMade90LightingStudio(app: relaunchedApp, scenario: scenario, stepPrefix: "relaunch")
        assertPresetSelection(
            in: relaunchedSettings,
            selectedID: presetStandardID,
            scenario: scenario,
            step: "verify-default-persists-after-relaunch",
            reproduce: reproduce
        )
        XCTAssertEqual(
            staticTextString(relaunchedSettings.staticTexts[previewBarID]),
            "空闲 · 呼吸 · #F5F8FF · 100%",
            "[scenario: \(scenario)] [step: verify-default-preview-after-relaunch] Expected '空闲 · 呼吸 · #F5F8FF · 100%' | Actual: '\(staticTextString(relaunchedSettings.staticTexts[previewBarID]))' | Reproduce: \(reproduce)"
        )
        captureTestWindowScreenshot(app: relaunchedApp, step: "relaunch-default-persisted", window: relaunchedSettings)

        let finalRender = recordedAmbientRenders(at: relaunchedRun.recordedRequestsURL).last
        XCTAssertEqual(
            finalRender?.preset,
            "standard",
            "[scenario: \(scenario)] [step: verify-relaunch-mock-device-default] Expected final mock device render preset 'standard' | Actual: '\(finalRender?.preset ?? "<nil>")' | Reproduce: \(reproduce)"
        )
    }
}
