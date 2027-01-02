@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import Foundation
import XCTest

final class SettingsSearchAndPreferencesUnitTests: XCTestCase {
    func testSettingsPaneUsesThreeGroupsSevenPanesAndCmd1To7Shortcuts() {
        XCTAssertEqual(SettingsPane.groups.map(\.title), ["常规与导航", "灯光", "系统"])
        XCTAssertEqual(
            SettingsPane.groups.map(\.panes),
            [
                [.general, .harnesses, .workspaces],
                [.macMenuBar, .made90],
                [.profiles, .permissions]
            ]
        )
        XCTAssertEqual(
            SettingsPane.allCases,
            [.general, .harnesses, .workspaces, .macMenuBar, .made90, .profiles, .permissions]
        )
        XCTAssertEqual(SettingsPane.allCases.map(\.shortcutNumber), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertFalse(SettingsPane.profiles.subtitle.contains("命令"))
    }

    func testSettingsSearchExcludesRemovedCommandEntriesAndUsesReadOnlyCopy() throws {
        let allIDs = Set(SettingsSearchIndex.all.map(\.id))
        XCTAssertFalse(allIDs.contains("quick-commands"))
        XCTAssertFalse(allIDs.contains("command-hotkeys"))

        for query in [
            "快捷命令",
            "命令录制",
            "录制命令快捷键",
            "快捷命令快捷键",
            "command hotkey",
            "C1",
            "C7",
            "预设消息",
            "发送指令"
        ] {
            XCTAssertTrue(
                SettingsSearchIndex.search(query, includeT3: true).isEmpty,
                "Expected removed command query '\(query)' to yield no search matches"
            )
            XCTAssertTrue(
                SettingsSearchIndex.search(query, includeT3: false).isEmpty,
                "Expected removed command query '\(query)' (T3 off) to yield no search matches"
            )
        }

        let t3Entry = try XCTUnwrap(SettingsSearchIndex.all.first(where: { $0.id == "t3-host-integration" }))
        XCTAssertEqual(t3Entry.pane, .harnesses)
        XCTAssertFalse(t3Entry.subtitle.contains("发送"))
        XCTAssertFalse(t3Entry.subtitle.contains("新建会话"))
        XCTAssertFalse(t3Entry.keywords.contains("action"))

        let profilesEntry = try XCTUnwrap(SettingsSearchIndex.all.first(where: { $0.id == "profiles-save" }))
        XCTAssertEqual(profilesEntry.pane, .profiles)
        XCTAssertFalse(profilesEntry.subtitle.contains("命令"))
    }

    /// Consolidated single source of truth for T3-disabled / T3-enabled settings search gating
    /// (deduplicated from legacy SettingsConsolidationAndFocusTests:198-200 and CodeReviewFixesTests:1265-1269).
    func testSettingsSearchGatesT3OnlyEntriesWhenT3DisabledAndFindsAutoDiscoverWhenEnabled() throws {
        // When T3 integration is disabled: hide T3 auto-discovery and T3 sidebar hotkeys,
        // while keeping the T3 integration entry itself discoverable.
        let disabledT3IDs = Set(SettingsSearchIndex.search("t3", includeT3: false).map(\.id))
        XCTAssertFalse(disabledT3IDs.contains("watch-all-t3"))
        XCTAssertFalse(disabledT3IDs.contains("t3-sidebar-hotkeys"))
        XCTAssertTrue(disabledT3IDs.contains("t3-host-integration"))

        let disabledAutoDiscoverIDs = Set(SettingsSearchIndex.search("自动发现", includeT3: false).map(\.id))
        XCTAssertFalse(disabledAutoDiscoverIDs.contains("watch-all-t3"))

        let disabledSidebarIDs = Set(SettingsSearchIndex.search("侧边栏", includeT3: false).map(\.id))
        XCTAssertFalse(disabledSidebarIDs.contains("t3-sidebar-hotkeys"))

        // When T3 integration is enabled: auto-discover and sidebar hotkeys are searchable on .workspaces.
        let enabledAutoDiscover = try XCTUnwrap(
            SettingsSearchIndex.search("自动发现", includeT3: true).first(where: { $0.id == "watch-all-t3" })
        )
        XCTAssertEqual(enabledAutoDiscover.pane, .workspaces)

        let enabledSidebar = try XCTUnwrap(
            SettingsSearchIndex.search("侧边栏", includeT3: true).first(where: { $0.id == "t3-sidebar-hotkeys" })
        )
        XCTAssertEqual(enabledSidebar.pane, .workspaces)
    }

    @MainActor
    func testSettingsSearchPreservesHistoricalKeywordsAndRoutesToSettingsPanes() throws {
        // 1. MADE90 historical queries route to the keyboard settings pane
        for query in ["MADE90", "0xFF60", "光幕", "201"] {
            let results = SettingsSearchIndex.search(query)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == "made90-ambient" }),
                "Expected query '\(query)' to match made90-ambient"
            )
            XCTAssertEqual(entry.pane, .made90)
        }
        for query in ["97 键", "按键灯", "按键背光", "made90"] {
            let results = SettingsSearchIndex.search(query)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == "made90-key-matrix" }),
                "Expected query '\(query)' to match made90-key-matrix"
            )
            XCTAssertEqual(entry.pane, .made90)
        }

        // 2. Mac Top Light queries keep the user in Settings.
        for query in ["Mac 顶部灯带", "Mac顶部灯带", "菜单栏灯带", "屏幕顶部", "menu bar light"] {
            let results = SettingsSearchIndex.search(query)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == "menubar-light" }),
                "Expected query '\(query)' to match menubar-light"
            )
            XCTAssertEqual(entry.pane, .macMenuBar)
        }
        for query in ["多屏", "指定屏幕", "外接", "display"] {
            let results = SettingsSearchIndex.search(query)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == "menubar-light-displays" }),
                "Expected query '\(query)' to match menubar-light-displays"
            )
            XCTAssertEqual(entry.pane, .macMenuBar)
        }

        // 3. Notifications moved cleanly into General (.general)
        for query in ["通知", "系统通知", "notification", "横幅"] {
            let results = SettingsSearchIndex.search(query)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == "notifications" }),
                "Expected query '\(query)' to match notifications"
            )
            XCTAssertEqual(entry.pane, .general)
        }

        // 4. Workspaces, Anchors, Global Hotkeys, Quick Switcher & T3 Hotkeys converged under .workspaces
        for (query, expectedID) in [
            ("工作区", "manual-projects"),
            ("自动发现", "watch-all-t3"),
            ("Anchor", "anchors"),
            ("快捷键", "global-hotkeys"),
            ("F13", "global-hotkeys"),
            ("Attention Queue", "global-hotkeys"),
            ("速切", "quick-switcher"),
            ("T3快捷键", "t3-sidebar-hotkeys"),
            ("侧边栏", "t3-sidebar-hotkeys")
        ] {
            let results = SettingsSearchIndex.search(query, includeT3: true)
            let entry = try XCTUnwrap(
                results.first(where: { $0.id == expectedID }),
                "Expected query '\(query)' to match \(expectedID)"
            )
            XCTAssertEqual(entry.pane, .workspaces)
        }

        // 5. Lighting searches select and highlight the matching Settings control without opening the main window.
        let nav = SettingsNavigationState()

        let made90Entry = try XCTUnwrap(SettingsSearchIndex.search("MADE90").first(where: { $0.id == "made90-ambient" }))
        nav.activate(made90Entry)
        XCTAssertEqual(nav.selectedPane, .made90)
        XCTAssertEqual(nav.highlightedEntryID, "made90-ambient")

        let macLightEntry = try XCTUnwrap(SettingsSearchIndex.search("Mac 顶部灯带").first(where: { $0.id == "menubar-light" }))
        nav.activate(macLightEntry)
        XCTAssertEqual(nav.selectedPane, .macMenuBar)
        XCTAssertEqual(nav.highlightedEntryID, "menubar-light")

        let hotkeyEntry = try XCTUnwrap(SettingsSearchIndex.search("快捷键").first(where: { $0.id == "global-hotkeys" }))
        nav.activate(hotkeyEntry)
        XCTAssertEqual(nav.selectedPane, .workspaces)
        XCTAssertEqual(nav.highlightedEntryID, "global-hotkeys")

        let notifEntry = try XCTUnwrap(SettingsSearchIndex.search("系统通知").first(where: { $0.id == "notifications" }))
        nav.activate(notifEntry)
        XCTAssertEqual(nav.selectedPane, .general)
        XCTAssertEqual(nav.highlightedEntryID, "notifications")
    }

    func testHistoricalPreferenceJSONDecodesWithFullBackwardCompatibility() throws {
        // 1. Legacy v0.1 JSON with retired `followSlot: -1` and omitted newer keys
        let v01Data = Data("""
        {
          "projects": [{"id": "00000000-0000-0000-0000-000000000001", "path": "/tmp/legacy-repo", "name": "legacy-repo"}],
          "followSlot": -1,
          "notifications": true
        }
        """.utf8)
        let v01 = try JSONDecoder().decode(DeckPreferences.self, from: v01Data)
        XCTAssertEqual(v01.projects.map(\.path), ["/tmp/legacy-repo"])
        XCTAssertFalse(v01.ambientEnabled)
        XCTAssertTrue(v01.notifications)
        XCTAssertTrue(v01.menuBarIconEnabled)
        XCTAssertFalse(v01.menuBarLightEnabled)
        XCTAssertEqual(v01.menuBarLighting, v01.lighting)

        // 2. Legacy v0.3 JSON with `menuBarStyle: "lightBar"` and custom MADE90 lighting but omitted `menuBarLighting`
        let v03Data = Data("""
        {
          "projects": [],
          "menuBarStyle": "lightBar",
          "nativeAmbient": true,
          "globalHotkeys": true,
          "lighting": {
            "brightness": 0.75,
            "keyMatrixEnabled": true,
            "keyMatrixBackgroundColor": "101828"
          }
        }
        """.utf8)
        let v03 = try JSONDecoder().decode(DeckPreferences.self, from: v03Data)
        XCTAssertTrue(v03.menuBarIconEnabled)
        XCTAssertEqual(v03.menuBarStyle, .smartCount)
        XCTAssertTrue(v03.menuBarLightEnabled)
        XCTAssertTrue(v03.nativeAmbient)
        XCTAssertTrue(v03.globalHotkeys)
        XCTAssertTrue(v03.lighting.keyMatrixEnabled)
        XCTAssertEqual(v03.lighting.brightness, 0.75, accuracy: 0.001)
        XCTAssertEqual(v03.menuBarLighting.brightness, 0.75, accuracy: 0.001)

        // 3. v0.4 JSON with separate lighting/menuBarLighting, anchors with explicit made90IndicatorKey,
        //    hotkeyBindings attentionQueueIndicatorKey, and unknown extra keys
        let v04Data = Data("""
        {
          "projects": [],
          "menuBarIconEnabled": false,
          "menuBarLightEnabled": true,
          "menuBarLightDisplayTarget": {
            "mode": "specific",
            "displayIDs": ["DISPLAY-1"],
            "displayNames": {"DISPLAY-1": "Studio Display"}
          },
          "notifications": true,
          "hotkeyBindings": {
            "attentionQueueIndicatorKey": 82
          },
          "anchors": [
            {
              "id": "00000000-0000-0000-0000-000000000002",
              "label": "AgentDeck",
              "target": {"kind": "workspace", "path": "/tmp/agent-deck", "preferredHost": "t3"},
              "made90IndicatorKey": 82
            }
          ],
          "retiredUnknownField": "ignored-safely"
        }
        """.utf8)
        let v04 = try JSONDecoder().decode(DeckPreferences.self, from: v04Data)
        XCTAssertFalse(v04.menuBarIconEnabled)
        XCTAssertTrue(v04.menuBarLightEnabled)
        XCTAssertEqual(v04.menuBarLightDisplayTarget.mode, .specific)
        XCTAssertEqual(v04.menuBarLightDisplayTarget.displayIDs, ["DISPLAY-1"])
        XCTAssertEqual(v04.hotkeyBindings.attentionQueueIndicatorMode, .explicit(.numpad1))
        XCTAssertEqual(v04.anchors.count, 1)
        XCTAssertEqual(v04.anchors[0].indicatorKeyMode, .explicit(.numpad1))
    }

    func testLegacyPreferencesWithRetiredCommandKeysDecodeSilentlyMatchProfileByColorsAndLightingAndStripOnEncode() throws {
        let legacyCommandID = "11111111-1111-1111-1111-111111111111"
        let legacyProfileID = "22222222-2222-2222-2222-222222222222"
        let legacyAnchorID = "33333333-3333-3333-3333-333333333333"
        let legacyJSON = """
        {
          "projects": [{"id": "00000000-0000-0000-0000-000000000001", "path": "/tmp/legacy-cmd-repo", "name": "legacy-cmd-repo"}],
          "favorites": ["sess-keep"],
          "ambientEnabled": true,
          "globalHotkeys": true,
          "t3IntegrationEnabled": true,
          "colors": {
            "working": "112233",
            "waiting_input": "445566"
          },
          "lighting": {
            "brightness": 0.65,
            "keyMatrixEnabled": true,
            "keyMatrixBackgroundColor": "101828"
          },
          "menuBarLighting": {
            "brightness": 0.85
          },
          "commands": [
            {"id": "\(legacyCommandID)", "title": "继续执行", "prompt": "Continue."}
          ],
          "hotkeyBindings": {
            "attentionQueue": {"keyCode": 105, "modifiers": 0},
            "t3Sidebar": {
              "1": {"keyCode": 113, "modifiers": 0}
            },
            "t3Commands": {
              "\(legacyCommandID)": {"keyCode": 107, "modifiers": 0},
              "not-even-a-uuid": {"keyCode": 111, "modifiers": 0}
            }
          },
          "anchors": [
            {
              "id": "\(legacyAnchorID)",
              "label": "MainRepo",
              "target": {"kind": "workspace", "path": "/tmp/legacy-cmd-repo", "preferredHost": "t3"}
            }
          ],
          "profiles": [
            {
              "id": "\(legacyProfileID)",
              "name": "Night Studio",
              "ambientEnabled": true,
              "colors": {
                "working": "112233",
                "waiting_input": "445566"
              },
              "lighting": {
                "brightness": 0.65,
                "keyMatrixEnabled": true,
                "keyMatrixBackgroundColor": "101828"
              },
              "menuBarLighting": {
                "brightness": 0.85
              },
              "commands": [
                {"id": "\(legacyCommandID)", "title": "旧命令", "prompt": "Legacy prompt"}
              ]
            }
          ]
        }
        """

        let decoded = try JSONDecoder().decode(DeckPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.projects.map(\.path), ["/tmp/legacy-cmd-repo"])
        XCTAssertEqual(decoded.favorites, ["sess-keep"])
        XCTAssertTrue(decoded.ambientEnabled)
        XCTAssertTrue(decoded.globalHotkeys)
        XCTAssertEqual(decoded.t3IntegrationEnabled, true)
        XCTAssertEqual(decoded.colors[DeckState.working.rawValue], "112233")
        XCTAssertEqual(decoded.lighting.brightness, 0.65, accuracy: 0.001)
        XCTAssertTrue(decoded.lighting.keyMatrixEnabled)
        XCTAssertEqual(decoded.menuBarLighting.brightness, 0.85, accuracy: 0.001)
        XCTAssertEqual(decoded.hotkeyBindings.attentionQueue?.keyCode, 105)
        XCTAssertEqual(decoded.hotkeyBindings.t3Sidebar[1]?.keyCode, 113)
        XCTAssertEqual(decoded.anchors.map(\.label), ["MainRepo"])
        XCTAssertEqual(decoded.profiles.count, 1)

        // DeckProfile matches solely on colors, ambientEnabled, lighting, and menuBarLighting.
        let profile = try XCTUnwrap(decoded.profiles.first)
        XCTAssertTrue(profile.matches(decoded))

        var changedColor = decoded
        changedColor.colors[DeckState.working.rawValue] = "000000"
        XCTAssertFalse(profile.matches(changedColor))

        var changedAmbient = decoded
        changedAmbient.ambientEnabled = false
        XCTAssertFalse(profile.matches(changedAmbient))

        var changedKeyboardLight = decoded
        changedKeyboardLight.lighting.brightness = 0.2
        XCTAssertFalse(profile.matches(changedKeyboardLight))

        var changedMacTopLight = decoded
        changedMacTopLight.menuBarLighting.brightness = 0.2
        XCTAssertFalse(profile.matches(changedMacTopLight))

        // Applying a legacy-decoded DeckProfile restores colors, ambientEnabled, keyboard lighting,
        // and menuBarLighting cleanly via the public PreferenceStoring seam.
        var diverged = decoded
        diverged.colors[DeckState.working.rawValue] = "000000"
        diverged.colors[DeckState.waitingInput.rawValue] = "FFFFFF"
        diverged.ambientEnabled = false
        diverged.lighting.brightness = 0.2
        diverged.lighting.keyMatrixEnabled = false
        diverged.lighting.keyMatrixBackgroundColor = "ABCDEF"
        diverged.menuBarLighting.brightness = 0.25
        XCTAssertFalse(profile.matches(diverged))

        let prefStore = InMemoryPreferenceStore(initial: diverged)
        let applied = try prefStore.apply(.applyProfile(profile.id), to: diverged)
        XCTAssertEqual(applied.colors[DeckState.working.rawValue], "112233")
        XCTAssertEqual(applied.colors[DeckState.waitingInput.rawValue], "445566")
        XCTAssertTrue(applied.ambientEnabled)
        XCTAssertEqual(applied.lighting.brightness, 0.65, accuracy: 0.001)
        XCTAssertTrue(applied.lighting.keyMatrixEnabled)
        XCTAssertEqual(applied.lighting.keyMatrixBackgroundColor, "101828")
        XCTAssertEqual(applied.menuBarLighting.brightness, 0.85, accuracy: 0.001)
        XCTAssertTrue(profile.matches(applied))

        // Re-encoding strips retired command keys everywhere.
        let reencoded = try JSONEncoder().encode(decoded)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        XCTAssertNil(root["commands"], "Retired top-level commands key must be omitted on encode")
        let hotkeys = try XCTUnwrap(root["hotkeyBindings"] as? [String: Any])
        XCTAssertNil(hotkeys["t3Commands"], "Retired hotkeyBindings.t3Commands key must be omitted on encode")
        let profiles = try XCTUnwrap(root["profiles"] as? [[String: Any]])
        XCTAssertNil(profiles.first?["commands"], "Retired profiles[].commands key must be omitted on encode")
    }

    func testMade90IndicatorPickerVisibilityTruthTable() {
        XCTAssertFalse(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: false,
                keyMatrixEnabled: false,
                indicatorMode: .automatic
            )
        )
        XCTAssertFalse(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: false,
                keyMatrixEnabled: false,
                indicatorMode: .disabled
            )
        )
        XCTAssertTrue(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: false,
                keyMatrixEnabled: false,
                indicatorMode: .explicit(.numpad1)
            )
        )
        XCTAssertTrue(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: true,
                keyMatrixEnabled: false,
                indicatorMode: .automatic
            )
        )
        XCTAssertTrue(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: false,
                keyMatrixEnabled: true,
                indicatorMode: .automatic
            )
        )
        XCTAssertTrue(
            Made90IndicatorPickerVisibility.shouldShow(
                made90Detected: true,
                keyMatrixEnabled: true,
                indicatorMode: .disabled
            )
        )
    }

    func testWrappingFlowLayoutWrapsChipsWithinDefaultAndMinimumWidthsWithoutClipping() {
        let chipSizes: [CGSize] = [
            CGSize(width: 112, height: 22),
            CGSize(width: 138, height: 22),
            CGSize(width: 126, height: 22),
            CGSize(width: 144, height: 22),
            CGSize(width: 118, height: 22),
            CGSize(width: 132, height: 22),
            CGSize(width: 560, height: 22)
        ]

        for containerWidth in [CGFloat(520), CGFloat(440)] {
            let arranged = WrappingFlowLayout.arrange(
                itemSizes: chipSizes,
                maxWidth: containerWidth,
                horizontalSpacing: 6,
                verticalSpacing: 6
            )
            XCTAssertEqual(arranged.frames.count, chipSizes.count)
            for (index, frame) in arranged.frames.enumerated() {
                XCTAssertGreaterThanOrEqual(frame.minX, 0, "Chip \(index) must not clip on leading edge at width \(containerWidth)")
                XCTAssertLessThanOrEqual(
                    frame.maxX,
                    containerWidth + 0.001,
                    "Chip \(index) must never clip past trailing edge at width \(containerWidth)"
                )
            }
            let distinctRows = Set(arranged.frames.map { Int($0.minY.rounded()) })
            XCTAssertGreaterThanOrEqual(distinctRows.count, 3)
            XCTAssertGreaterThan(arranged.totalSize.height, 22)
        }
    }

    func testPermissionsExposeOnlyAccessibilityAndNotifications() {
        XCTAssertEqual(DeckPermissionKind.allCases, [.accessibility, .notifications])
        XCTAssertTrue(
            DeckPermissionKind.allCases.allSatisfy { $0.systemSettingsURL?.scheme == "x-apple.systempreferences" }
        )

        let snap = DeckPermissionSnapshot(accessibility: .granted, notifications: .denied)
        XCTAssertEqual(snap.totalCount, 2)
        XCTAssertEqual(snap.grantedCount, 1)

        var prefs = DeckPreferences.initial(project: "/tmp/repo")
        prefs.nativeAmbient = true
        prefs.notifications = true

        let requirements = DeckPermissionRequirement.evaluate(
            snapshot: DeckPermissionSnapshot(accessibility: .denied, notifications: .denied),
            preferences: prefs
        )
        XCTAssertEqual(requirements.map(\.kind), [.accessibility, .notifications])
        XCTAssertEqual(requirements.first { $0.kind == .accessibility }?.neededByCurrentConfig, false)
        XCTAssertEqual(requirements.first { $0.kind == .notifications }?.needsAttention, true)
    }

    func testNavigationSearchAndMenuBarReflectAmbientSurfaceOnly() {
        XCTAssertEqual(SettingsSearchIndex.search("made90").map(\.id), ["made90-ambient", "made90-key-matrix"])
        let allEntryIDs = Set(SettingsSearchIndex.all.map(\.id))
        XCTAssertTrue(allEntryIDs.contains("made90-ambient"))
        XCTAssertFalse(allEntryIDs.contains("made90-hid"))
        XCTAssertFalse(allEntryIDs.contains("made90-commands"))
        XCTAssertFalse(allEntryIDs.contains("perm-input"))
        XCTAssertTrue(SettingsSearchIndex.search("codex micro").isEmpty)
        XCTAssertTrue(SettingsSearchIndex.search("输入监控").isEmpty)

        let activeSig = MenuBarStatusSignature(
            running: 1,
            pending: 2,
            errors: 0,
            hasSyncError: false,
            style: .smartCount,
            ambientActive: true
        )
        XCTAssertEqual(StatusBarIconSurface.tone(for: activeSig), .waiting)
        XCTAssertEqual(StatusBarIconSurface.badgeTitle(for: activeSig), " 2")
        XCTAssertTrue(StatusBarIconSurface.tooltip(for: activeSig).contains("MADE90 键盘灯已连接"))

        let inactiveSig = MenuBarStatusSignature(
            running: 0,
            pending: 0,
            errors: 0,
            hasSyncError: false,
            style: .iconOnly,
            ambientActive: false
        )
        XCTAssertFalse(StatusBarIconSurface.tooltip(for: inactiveSig).contains("MADE90"))
    }

    func testCLIParsesDefaultLaunchAndProfileOptions() {
        XCTAssertEqual(
            AgentDeckCLI.parseAction(arguments: ["AgentDeck"]),
            .launchApp(.init(projectPath: nil, profileDirectory: nil))
        )

        XCTAssertEqual(
            AgentDeckCLI.parseAction(arguments: ["AgentDeck", "--project", "/tmp/demo"]),
            .launchApp(.init(projectPath: "/tmp/demo", profileDirectory: nil))
        )

        let expectedProfile = URL(fileURLWithPath: "/tmp/agentdeck-profile-a", isDirectory: true).standardizedFileURL
        XCTAssertEqual(
            AgentDeckCLI.parseAction(arguments: ["AgentDeck", "--profile", "/tmp/agentdeck-profile-a"]),
            .launchApp(.init(projectPath: nil, profileDirectory: expectedProfile))
        )

        XCTAssertEqual(
            AgentDeckCLI.parseAction(arguments: [
                "AgentDeck",
                "-psn_0_987654",
                "--project", "/tmp/workspace",
                "--profile", "/tmp/agentdeck-profile-a/nested/.."
            ]),
            .launchApp(.init(projectPath: "/tmp/workspace", profileDirectory: expectedProfile))
        )

        let optionsWithoutCLIProject = AgentDeckCLI.LaunchOptions(projectPath: nil, profileDirectory: expectedProfile)
        XCTAssertTrue(optionsWithoutCLIProject.isIsolatedProfile)
        XCTAssertEqual(
            optionsWithoutCLIProject.resolvedProjectPath(environment: ["AGENTDECK_PROJECT": "/tmp/env-proj"]),
            "/tmp/env-proj"
        )
        let optionsWithCLIProject = AgentDeckCLI.LaunchOptions(projectPath: "/tmp/cli-proj", profileDirectory: nil)
        XCTAssertFalse(optionsWithCLIProject.isIsolatedProfile)
        XCTAssertEqual(
            optionsWithCLIProject.resolvedProjectPath(environment: ["AGENTDECK_PROJECT": "/tmp/env-proj"]),
            "/tmp/cli-proj"
        )
    }

    func testCLIRejectsInvalidProfileArgumentsAndTestInjectionFlags() {
        let invalidInvocations: [[String]] = [
            ["AgentDeck", "--profile"],
            ["AgentDeck", "--profile", ""],
            ["AgentDeck", "--profile", "   "],
            ["AgentDeck", "--profile", "--project", "/tmp/demo"],
            ["AgentDeck", "--profile", "/tmp/a", "--profile", "/tmp/b"],
            ["AgentDeck", "--project", "/tmp/a", "--project", "/tmp/b"],
            ["AgentDeck", "--made90-doctor", "--profile", "/tmp/a"],
            ["AgentDeck", "--list-hid", "--profile", "/tmp/a"],
            ["AgentDeck", "--made90-ambient-check", "--profile", "/tmp/a"],
            ["AgentDeck", "--scenario", "waiting.json"],
            ["AgentDeck", "--mock-host"],
            ["AgentDeck", "--mock-monitor"],
            ["AgentDeck", "--fixture", "/tmp/fixture.json"],
            ["AgentDeck", "--inject-session", "codex:1"],
            ["AgentDeck", "--fake-t3"],
            ["AgentDeck", "--test-mode"]
        ]

        for argv in invalidInvocations {
            if case .invalidUsage = AgentDeckCLI.parseAction(arguments: argv) {
                // Expected rejection without launching NSApplication.
            } else {
                XCTFail("Expected .invalidUsage for arguments: \(argv)")
            }
        }
    }
}
