@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import Carbon.HIToolbox
import Foundation
import Made90Lighting
import XCTest

final class AttentionQueueHotkeysAndActionsIntegrationTests: XCTestCase {
    // MARK: - Ticket 6 Seams (8 integration tests)

    @MainActor
    func testFreeRecordedHotkeysDefaultEmptySupportBareF13ToF20ValidateThreeLayerConflictsAndMigrateLegacyPreferences() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t6-seam1-\(UUID().uuidString)", isDirectory: true)
        let alphaDir = sandbox.appendingPathComponent("alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: alphaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let prefsURL = sandbox.appendingPathComponent("preferences.json")
        let legacyJSON = """
        {
          "projects": [{"id": "11111111-2222-3333-4444-555555555555", "path": "\(alphaDir.path)"}],
          "globalHotkeys": true,
          "liveSlotOrder": true,
          "slotProjects": {"1": "11111111-2222-3333-4444-555555555555"}
        }
        """
        try Data(legacyJSON.utf8).write(to: prefsURL)

        let prefStore = PreferenceStore(url: prefsURL)
        let loaded = prefStore.load(defaultProject: nil)
        XCTAssertNil(loaded.warning)
        XCTAssertTrue(loaded.value.hotkeyBindings.isEmpty)
        XCTAssertTrue(loaded.value.anchors.isEmpty)

        let expectedF13ToF20Codes: [(Int, UInt16)] = [
            (13, 0x69), (14, 0x6B), (15, 0x71), (16, 0x6A),
            (17, 0x40), (18, 0x4F), (19, 0x50), (20, 0x5A)
        ]
        for (fnNumber, expectedCode) in expectedF13ToF20Codes {
            let decision = HotkeyShortcut.evaluateRecording(keyCode: expectedCode, modifiers: [])
            guard case .accepted(let shortcut) = decision else {
                return XCTFail("Bare F\(fnNumber) must be accepted with modifiers == 0")
            }
            XCTAssertEqual(shortcut.keyCode, expectedCode)
            XCTAssertEqual(shortcut.modifiers.carbonModifiers, 0)
            XCTAssertEqual(shortcut.displayString, "F\(fnNumber)")
        }

        if case .accepted(let f24) = HotkeyShortcut.evaluateRecording(keyCode: 0x6C, modifiers: [], specialFunctionNumber: 24) {
            XCTAssertEqual(f24.displayString, "F24")
        } else {
            XCTFail("Driver-mapped F24 on valid virtual keycode must be accepted")
        }

        if case .rejected(let msg) = HotkeyShortcut.evaluateRecording(keyCode: 0x7F, modifiers: []) {
            XCTAssertTrue(msg.contains("F13–F20"))
        } else {
            XCTFail("Out-of-range keyCode 0x7F must be rejected")
        }

        if case .rejected = HotkeyShortcut.evaluateRecording(keyCode: UInt16(kVK_ANSI_A), modifiers: []) {} else {
            XCTFail("Bare 'A' must be rejected")
        }
        if case .rejected = HotkeyShortcut.evaluateRecording(keyCode: UInt16(kVK_ANSI_1), modifiers: []) {} else {
            XCTFail("Bare top-row '1' must be rejected")
        }
        if case .rejected = HotkeyShortcut.evaluateRecording(keyCode: UInt16(kVK_Space), modifiers: []) {} else {
            XCTFail("Bare Space must be rejected")
        }

        XCTAssertEqual(HotkeyShortcut.evaluateRecording(keyCode: UInt16(kVK_Escape), modifiers: []), .cancelRecording)
        XCTAssertEqual(HotkeyShortcut.evaluateRecording(keyCode: UInt16(kVK_Delete), modifiers: []), .clearBinding)

        let optSpace = HotkeyShortcut(keyCode: UInt16(kVK_Space), modifiers: [.option])
        XCTAssertEqual(HotkeyShortcut.evaluateRecording(keyCode: UInt16(kVK_Space), modifiers: [.option]), .accepted(optSpace))
        XCTAssertEqual(optSpace.displayString, "⌥Space")

        let backend = FakeHotkeyPlatformBackend(symbolicHotKeys: [
            SystemSymbolicHotKey(keyCode: UInt16(kVK_Space), carbonModifiers: UInt32(cmdKey), enabled: true)
        ])
        let store = DeckStore(persistence: prefStore, defaultProject: nil)
        let hotkeyCenter = HotkeyCenter(store: store, backend: backend)

        hotkeyCenter.sync()
        XCTAssertTrue(backend.registeredByToken.isEmpty)

        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        XCTAssertEqual(hotkeyCenter.bind(f13, to: .attentionQueue), .bound(f13))
        XCTAssertEqual(store.preferences.hotkeyBindings.attentionQueue, f13)
        XCTAssertEqual(backend.registeredCombos, [f13.combo])

        let dupOutcome = hotkeyCenter.bind(f13, to: .quickSwitcher)
        if case .rejected(let conflict) = dupOutcome,
           case .inAppDuplicate(let target, let title) = conflict {
            XCTAssertEqual(target, .attentionQueue)
            XCTAssertTrue(title.contains("下一条待处理"))
        } else {
            XCTFail("Expected Layer 1 in-app duplicate conflict, got \(dupOutcome)")
        }
        XCTAssertNil(store.preferences.hotkeyBindings.quickSwitcher)

        let cmdQ = HotkeyShortcut(keyCode: UInt16(kVK_ANSI_Q), modifiers: [.command])
        if case .rejected(.reservedAppMenuShortcut) = hotkeyCenter.bind(cmdQ, to: .quickSwitcher) {} else {
            XCTFail("Cmd+Q must be rejected as reserved app menu shortcut")
        }

        let cmdSpace = HotkeyShortcut(keyCode: UInt16(kVK_Space), modifiers: [.command])
        if case .rejected(.systemSymbolicHotKey(let msg)) = hotkeyCenter.bind(cmdSpace, to: .quickSwitcher) {
            XCTAssertTrue(msg.contains("系统快捷键"))
        } else {
            XCTFail("Cmd+Space must be rejected via Layer 2 CopySymbolicHotKeys check")
        }

        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        backend.stubStatus(OSStatus(eventHotKeyExistsErr), for: f14.combo)
        let exclusiveFailOutcome = hotkeyCenter.bind(f14, to: .quickSwitcher)
        if case .rejected(.carbonRegistrationFailed(let code, let msg)) = exclusiveFailOutcome {
            XCTAssertEqual(code, Int32(eventHotKeyExistsErr))
            XCTAssertTrue(msg.contains("-9878"))
        } else {
            XCTFail("Expected Layer 3 Carbon -9878 conflict, got \(exclusiveFailOutcome)")
        }
        XCTAssertEqual(hotkeyCenter.issuesByTarget[.quickSwitcher], .carbonRegistrationFailed(
            status: Int32(eventHotKeyExistsErr),
            message: "其他应用正在使用 F14，请换一个快捷键（-9878）。"
        ))

        XCTAssertEqual(hotkeyCenter.bind(optSpace, to: .quickSwitcher), .bound(optSpace))
        XCTAssertNil(hotkeyCenter.issuesByTarget[.quickSwitcher])
        XCTAssertEqual(Set(backend.registeredCombos), [f13.combo, optSpace.combo])

        XCTAssertEqual(hotkeyCenter.bind(nil, to: .attentionQueue), .unbound)
        XCTAssertNil(store.preferences.hotkeyBindings.attentionQueue)
        XCTAssertEqual(backend.registeredCombos, [optSpace.combo])
        XCTAssertGreaterThanOrEqual(backend.unregisterCallCount, 1)
        XCTAssertTrue(store.hotkeyMessage?.contains("已解除") == true)

        let savedDict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: prefsURL)) as? [String: Any])
        XCTAssertNil(savedDict["slotProjects"])
        XCTAssertNil(savedDict["liveSlotOrder"])
        let reloaded = PreferenceStore(url: prefsURL).load(defaultProject: nil).value
        XCTAssertEqual(reloaded.hotkeyBindings.quickSwitcher, optSpace)
        XCTAssertNil(reloaded.hotkeyBindings.attentionQueue)
    }

    @MainActor
    func testLostCompletionHotkeyKeepsReminderUntilRetryOpensTheOriginalSession() async throws {
        let id = "codex:result"
        let host = DeckHost.t3(.init(threadId: "fork", forkedFromThreadId: "origin", environmentId: "local"))
        let router = RecordingSilentHostRouter()
        let store = DeckStore(
            t3Host: .noop(availability: .available()), persistence: InMemoryPreferenceStore(), defaultProject: nil,
            hostResolver: StaticMapHostResolver(hosts: [id: host]), hostRouter: router
        )
        let backend = FakeHotkeyPlatformBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        let shortcut = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        XCTAssertEqual(center.bind(shortcut, to: .attentionQueue), .bound(shortcut))
        let done = Self.makeAggregate(id: id, harness: TestHarnessFixtures.codex, state: .finished, reason: "turn_completed", cwd: "/tmp/repo")
        let lost = Self.makeAggregate(id: id, harness: TestHarnessFixtures.codex, state: .stale, reason: "process_lost",
                                      cwd: "/tmp/repo", updatedAt: "2026-12-21T10:01:00Z")
        store.ingestSnapshot(.init(capturedAt: done.updatedAt, sessions: [done]))
        store.ingestSnapshot(.init(capturedAt: lost.updatedAt, sessions: [lost]))
        store.selectSession("t3:fork", acknowledge: false)
        XCTAssertFalse(store.canUseQuickCommandsOnSelection)
        XCTAssertEqual(store.attentionQueue.map(\.stateSince), [done.updatedAt])
        XCTAssertTrue(router.jumpedSessionIDs.isEmpty)

        router.jumpResult = { _ in .failed(host: .t3, message: "无法打开会话") }
        XCTAssertTrue(backend.simulatePress(shortcut))
        await DashboardHostTestHelpers.waitUntil { store.feedbackBannerSlice.retrySessionID == "t3:fork" }
        XCTAssertEqual(store.feedbackBannerSlice.retrySessionID, "t3:fork")
        for destination in [HostJumpOutcome.Destination.application(), .workspace] {
            router.jumpResult = { _ in .jumped(host: .t3, detail: "fallback", destination: destination) }
            await store.jumpSilently(to: try XCTUnwrap(store.selection))
            XCTAssertEqual(store.finishedCount, 1)
            XCTAssertEqual(store.surfaceSnapshot.macroState, .finished)
            XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:fork"])
        }

        router.jumpResult = nil
        store.retryFailedJump()
        await DashboardHostTestHelpers.waitUntil { store.attentionQueue.isEmpty }
        XCTAssertEqual(store.selection?.displayState, .finished)
        XCTAssertEqual(store.selection?.stateSince, done.updatedAt)
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(store.surfaceSnapshot.macroState, .idle)
        XCTAssertFalse(store.canUseQuickCommandsOnSelection)
        store.input(.command(0))
        XCTAssertNil(store.intent)
    }

    @MainActor
    func testAttentionQueueHotkeySilentlyJumpsAndCyclesAcrossMultiplePendingSessionsWithoutOpeningDashboard() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t6-seam2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let router = RecordingSilentHostRouter()
        let resolver = StaticMapHostResolver(hosts: [
            "pi:101:wait-newer": .kitty(windowId: "11", listenOn: "unix:/tmp/k1"),
            "claude:wait-older": .tmux(paneId: "%2", socketPath: "/tmp/tmux-1", outerAppBundleId: "com.github.wez.wezterm"),
            "codex:err-1": .codexDesktop(nativeSessionId: "err-1", workspacePath: "/tmp/cx"),
            "agy:fin-1": .wezterm(paneId: "17", unixSocket: nil),
            "claude:wait-status-only": .statusOnly(kind: .terminalApp)
        ])
        let prefStore = PreferenceStore(url: sandbox.appendingPathComponent("preferences.json"))
        let store = DeckStore(persistence: prefStore, defaultProject: nil, hostResolver: resolver, hostRouter: router)
        let backend = FakeHotkeyPlatformBackend()
        let hotkeyCenter = HotkeyCenter(store: store, backend: backend)
        var dashboardToggleCount = 0
        hotkeyCenter.onToggleDashboard = { dashboardToggleCount += 1 }

        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        XCTAssertEqual(hotkeyCenter.bind(f13, to: .attentionQueue), .bound(f13))

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T11:00:10.000Z",
            sessions: [
                Self.makeAggregate(id: "claude:wait-status-only", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: "/tmp/term", updatedAt: "2026-12-21T11:00:09.000Z"),
                Self.makeAggregate(id: "pi:101:wait-newer", harness: TestHarnessFixtures.pi, state: .waitingInput, cwd: "/tmp/pi", updatedAt: "2026-12-21T11:00:08.000Z"),
                Self.makeAggregate(id: "claude:wait-older", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: "/tmp/tm", updatedAt: "2026-12-21T11:00:07.000Z"),
                Self.makeAggregate(id: "codex:err-1", harness: TestHarnessFixtures.codex, state: .error, reason: "runtime_error", cwd: "/tmp/cx", updatedAt: "2026-12-21T11:00:06.000Z"),
                Self.makeAggregate(id: "agy:fin-1", harness: TestHarnessFixtures.agy, state: .finished, reason: "turn_completed", cwd: "/tmp/agy", updatedAt: "2026-12-21T11:00:05.000Z"),
                Self.makeAggregate(id: "claude:work-1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/wk", updatedAt: "2026-12-21T11:00:04.000Z")
            ]
        ))

        for expectedID in ["pi:101:wait-newer", "claude:wait-older", "codex:err-1", "agy:fin-1", "pi:101:wait-newer"] {
            let countBefore = router.jumpedSessionIDs.count
            XCTAssertTrue(backend.simulatePress(f13))
            await DashboardHostTestHelpers.waitUntil { router.jumpedSessionIDs.count == countBefore + 1 }
            XCTAssertEqual(router.jumpedSessionIDs.last, expectedID)
        }

        XCTAssertEqual(dashboardToggleCount, 0)
        XCTAssertEqual(store.errorCount, 0)
        XCTAssertEqual(store.finishedCount, 0)
    }

    @MainActor
    func testVariableAnchorsMatchWorkspacesAndPinnedSessionsJumpByUrgencyAndOpenEmptyWorkspaceWithoutConfirmation() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t6-seam3-\(UUID().uuidString)", isDirectory: true)
        let repoAlpha = sandbox.appendingPathComponent("Alpha", isDirectory: true)
        let repoEmptyT3 = sandbox.appendingPathComponent("EmptyT3", isDirectory: true)
        let repoEmptyCodex = sandbox.appendingPathComponent("EmptyCodex", isDirectory: true)
        try FileManager.default.createDirectory(at: repoAlpha, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoEmptyT3, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoEmptyCodex, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let router = RecordingSilentHostRouter()
        let resolver = StaticMapHostResolver(hosts: [
            "claude:alpha-idle": .vscode(workspacePath: repoAlpha.path),
            "codex:alpha-wait": .codexDesktop(nativeSessionId: "alpha-wait", workspacePath: repoAlpha.path),
            "agy:alpha-work": .cursor(workspacePath: repoAlpha.path),
            "pi:777:pinned": .wezterm(paneId: "9", unixSocket: "/tmp/wez.sock")
        ])
        let prefStore = PreferenceStore(url: sandbox.appendingPathComponent("preferences.json"))
        let store = DeckStore(
            t3Host: .noop(availability: .available()), persistence: prefStore, defaultProject: nil,
            hostResolver: resolver, hostRouter: router
        )
        let backend = FakeHotkeyPlatformBackend()
        let hotkeyCenter = HotkeyCenter(store: store, backend: backend)
        var dashboardToggleCount = 0
        hotkeyCenter.onToggleDashboard = { dashboardToggleCount += 1 }

        let f15 = try XCTUnwrap(HotkeyShortcut.functionKey(15))
        let f16 = try XCTUnwrap(HotkeyShortcut.functionKey(16))
        let f17 = try XCTUnwrap(HotkeyShortcut.functionKey(17))
        let f18 = try XCTUnwrap(HotkeyShortcut.functionKey(18))

        let anchorAlpha = DeckAnchor(label: "Alpha", target: .workspace(path: repoAlpha.path, preferredHost: .t3), shortcut: f15)
        let anchorEmptyT3 = DeckAnchor(label: "EmptyT3", target: .workspace(path: repoEmptyT3.path, preferredHost: .t3), shortcut: f16)
        let anchorEmptyCodex = DeckAnchor(label: "EmptyCodex", target: .workspace(path: repoEmptyCodex.path, preferredHost: .codexDesktop), shortcut: f17)
        let anchorPinned = DeckAnchor(label: "Pinned Pi", target: .session(sessionId: "pi:777:pinned", titleHint: "Pi Hotfix"), shortcut: f18)

        for anchor in [anchorAlpha, anchorEmptyT3, anchorEmptyCodex, anchorPinned] {
            XCTAssertTrue(store.edit(.upsertAnchor(anchor)))
        }
        XCTAssertTrue(store.edit(.hotkeys(true)))
        hotkeyCenter.sync()
        XCTAssertEqual(store.preferences.anchors.count, 4)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T11:10:00.000Z",
            sessions: [
                Self.makeAggregate(id: "claude:alpha-idle", harness: TestHarnessFixtures.claude, state: .idle, cwd: repoAlpha.path, updatedAt: "2026-12-21T11:09:59.000Z"),
                Self.makeAggregate(id: "agy:alpha-work", harness: TestHarnessFixtures.agy, state: .working, cwd: repoAlpha.appendingPathComponent("packages/core").path, updatedAt: "2026-12-21T11:09:58.000Z"),
                Self.makeAggregate(id: "codex:alpha-wait", harness: TestHarnessFixtures.codex, state: .waitingInput, cwd: repoAlpha.path, updatedAt: "2026-12-21T11:09:50.000Z"),
                Self.makeAggregate(id: "pi:777:pinned", harness: TestHarnessFixtures.pi, state: .working, cwd: "/tmp/elsewhere", updatedAt: "2026-12-21T11:09:55.000Z")
            ]
        ))

        let alphaWaitSession = try XCTUnwrap(store.sessions.first { $0.id == "codex:alpha-wait" })
        XCTAssertEqual(store.anchors(matching: alphaWaitSession).map(\.label), ["Alpha"])
        let pinnedSession = try XCTUnwrap(store.sessions.first { $0.id == "pi:777:pinned" })
        XCTAssertEqual(store.anchors(matching: pinnedSession).map(\.label), ["Pinned Pi"])

        XCTAssertTrue(backend.simulatePress(f15))
        await DashboardHostTestHelpers.waitUntil { router.jumpedSessionIDs.count == 1 }
        XCTAssertEqual(router.jumpedSessionIDs.last, "codex:alpha-wait")

        XCTAssertTrue(backend.simulatePress(f16))
        await DashboardHostTestHelpers.waitUntil { router.openedWorkspaces.count == 1 }
        XCTAssertNil(store.intent)
        XCTAssertEqual(router.openedWorkspaces[0].path, T3Paths.normalizePath(repoEmptyT3.path))
        XCTAssertEqual(router.openedWorkspaces[0].host, .t3)

        XCTAssertTrue(backend.simulatePress(f17))
        await DashboardHostTestHelpers.waitUntil { router.openedWorkspaces.count == 2 }
        XCTAssertNil(store.intent)
        XCTAssertEqual(router.openedWorkspaces[1].path, T3Paths.normalizePath(repoEmptyCodex.path))
        XCTAssertEqual(router.openedWorkspaces[1].host, .codexDesktop)

        XCTAssertTrue(backend.simulatePress(f18))
        await DashboardHostTestHelpers.waitUntil { router.jumpedSessionIDs.count == 2 }
        XCTAssertEqual(router.jumpedSessionIDs.last, "pi:777:pinned")
        XCTAssertEqual(dashboardToggleCount, 0)
    }

    @MainActor
    func testT3SidebarCmd1To9KeyCodesForwardingHostActionCommandGateAndDynamicAccessibilityPermission() async throws {
        let expectedCodes: [Int: CGKeyCode] = [
            1: 0x12, 2: 0x13, 3: 0x14, 4: 0x15, 5: 0x17,
            6: 0x16, 7: 0x1A, 8: 0x1C, 9: 0x19
        ]
        for digit in 1...9 {
            XCTAssertEqual(T3HostAdapter.keyCode(forSidebarDigit: digit), expectedCodes[digit])
        }
        XCTAssertNil(T3HostAdapter.keyCode(forSidebarDigit: 0))
        XCTAssertNil(T3HostAdapter.keyCode(forSidebarDigit: 10))

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t6-seam4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let t3System = RecordingT3SystemBackend()
        let t3Host = T3HostAdapter.noop(availability: .available(), system: t3System)
        let router = RecordingSilentHostRouter()
        let resolver = StaticMapHostResolver(hosts: [
            "claude:t3-live": .t3(.init(threadId: "t3-thr-77", workspaceRoot: "/tmp/t3-ws", environmentId: "env-1"))
        ])
        let prefStore = PreferenceStore(url: sandbox.appendingPathComponent("preferences.json"))
        let store = DeckStore(t3Host: t3Host, persistence: prefStore, defaultProject: nil, hostResolver: resolver, hostRouter: router)
        let backend = FakeHotkeyPlatformBackend()
        let hotkeyCenter = HotkeyCenter(store: store, backend: backend)
        var presentedConfirmations: [ActionIntent] = []
        hotkeyCenter.onPresentCommandConfirmation = { presentedConfirmations.append($0) }

        let deniedSnap = DeckPermissionSnapshot(accessibility: .denied, notifications: .denied)
        let reqInitial = DeckPermissionRequirement.evaluate(snapshot: deniedSnap, preferences: store.preferences, t3DetectedAvailable: store.t3Availability.isAvailable)
        XCTAssertEqual(reqInitial.first { $0.kind == .accessibility }?.neededByCurrentConfig, false)

        let f19 = try XCTUnwrap(HotkeyShortcut.functionKey(19))
        let f20 = try XCTUnwrap(HotkeyShortcut.functionKey(20))
        let firstCommand = try XCTUnwrap(store.preferences.commands.first)
        XCTAssertEqual(hotkeyCenter.bind(f19, to: .t3Sidebar(digit: 8)), .bound(f19))
        XCTAssertEqual(hotkeyCenter.bind(f20, to: .t3HostCommand(firstCommand.id)), .bound(f20))

        let reqWithT3Sidebar = DeckPermissionRequirement.evaluate(snapshot: deniedSnap, preferences: store.preferences, t3DetectedAvailable: store.t3Availability.isAvailable)
        XCTAssertEqual(reqWithT3Sidebar.first { $0.kind == .accessibility }?.neededByCurrentConfig, true)

        XCTAssertTrue(backend.simulatePress(f19))
        await DashboardHostTestHelpers.waitUntil { t3System.postedKeyCodes == [CGKeyCode(kVK_ANSI_8)] }
        XCTAssertEqual(t3System.postedKeyCodes, [CGKeyCode(kVK_ANSI_8)])
        XCTAssertEqual(t3System.activateCount, 1)

        t3System.accessibilityTrusted = false
        let warning1 = await t3Host.activateAndSelectShortcut(3)
        XCTAssertTrue(warning1?.contains("辅助功能") == true)
        XCTAssertEqual(t3System.accessibilityPromptCount, 1)
        let warning2 = await t3Host.activateAndSelectShortcut(4)
        XCTAssertTrue(warning2?.contains("辅助功能") == true)
        XCTAssertEqual(t3System.accessibilityPromptCount, 1)
        XCTAssertEqual(t3System.postedKeyCodes, [CGKeyCode(kVK_ANSI_8)])
        t3System.accessibilityTrusted = true

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T11:20:00.000Z",
            sessions: [Self.makeAggregate(id: "claude:t3-live", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: "/tmp/t3-ws")]
        ))
        XCTAssertTrue(backend.simulatePress(f20))
        XCTAssertEqual(presentedConfirmations.count, 1)
        XCTAssertEqual(store.intent?.prompt, firstCommand.prompt)
        store.cancelIntent()

        XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
        hotkeyCenter.sync()
        XCTAssertFalse(backend.registeredCombos.contains(f19.combo))
        XCTAssertFalse(backend.registeredCombos.contains(f20.combo))
        let reqT3Disabled = DeckPermissionRequirement.evaluate(snapshot: deniedSnap, preferences: store.preferences, t3DetectedAvailable: store.t3Availability.isAvailable)
        XCTAssertEqual(reqT3Disabled.first { $0.kind == .accessibility }?.neededByCurrentConfig, false)

        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        hotkeyCenter.sync()
        XCTAssertTrue(backend.registeredCombos.contains(f19.combo))
        XCTAssertTrue(backend.registeredCombos.contains(f20.combo))
    }

    @MainActor
    func testQuickSwitcherSummonsViaHotkeySearchesAcrossSessionFieldsFiltersUnboundNavigatesAndSilentlyJumps() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t6-seam5-\(UUID().uuidString)", isDirectory: true)
        let anchoredRepo = sandbox.appendingPathComponent("AnchoredCore", isDirectory: true)
        let freeRepoA = sandbox.appendingPathComponent("PaymentsAPI", isDirectory: true)
        let freeRepoB = sandbox.appendingPathComponent("MobileShell", isDirectory: true)
        try FileManager.default.createDirectory(at: anchoredRepo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: freeRepoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: freeRepoB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let router = RecordingSilentHostRouter()
        let resolver = StaticMapHostResolver(hosts: [
            "claude:anchored-work": .vscode(workspacePath: anchoredRepo.path),
            "codex:unbound-pay": .codexDesktop(nativeSessionId: "unbound-pay", workspacePath: freeRepoA.path),
            "pi:901:unbound-mob": .wezterm(paneId: "5", unixSocket: "/tmp/wez.sock"),
            "agy:status-only": .statusOnly(kind: .iterm2)
        ])
        let prefStore = PreferenceStore(url: sandbox.appendingPathComponent("preferences.json"))
        let store = DeckStore(persistence: prefStore, defaultProject: nil, hostResolver: resolver, hostRouter: router)
        XCTAssertTrue(store.edit(.upsertAnchor(DeckAnchor(label: "Core", target: .workspace(path: anchoredRepo.path, preferredHost: .vscode)))))

        let switcher = QuickSwitcherModel(store: store)
        let backend = FakeHotkeyPlatformBackend()
        let hotkeyCenter = HotkeyCenter(store: store, backend: backend)
        var summonCount = 0
        hotkeyCenter.onSummonQuickSwitcher = { summonCount += 1 }

        let optK = HotkeyShortcut(keyCode: UInt16(kVK_ANSI_K), modifiers: [.option])
        XCTAssertEqual(hotkeyCenter.bind(optK, to: .quickSwitcher), .bound(optK))
        XCTAssertTrue(backend.simulatePress(optK))
        XCTAssertEqual(summonCount, 1)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T12:00:10.000Z",
            sessions: [
                Self.makeAggregate(id: "claude:anchored-work", harness: TestHarnessFixtures.claude, state: .working, cwd: anchoredRepo.path, title: "Core migration", updatedAt: "2026-12-21T12:00:09.000Z"),
                Self.makeAggregate(id: "codex:unbound-pay", harness: TestHarnessFixtures.codex, state: .working, cwd: freeRepoA.path, title: "Stripe webhook retry", updatedAt: "2026-12-21T12:00:05.000Z"),
                Self.makeAggregate(id: "pi:901:unbound-mob", harness: TestHarnessFixtures.pi, state: .waitingInput, cwd: freeRepoB.path, title: "Device pairing flow", updatedAt: "2026-12-21T12:00:04.000Z", blockerSummary: "Approve USB entitlement"),
                Self.makeAggregate(id: "agy:status-only", harness: TestHarnessFixtures.agy, state: .working, cwd: "/tmp/iterm-ws", title: "iTerm observer", updatedAt: "2026-12-21T12:00:03.000Z")
            ]
        ))

        XCTAssertEqual(switcher.results.count, 4)
        XCTAssertEqual(switcher.results.first?.id, "pi:901:unbound-mob")
        XCTAssertEqual(switcher.selectedItem?.id, "pi:901:unbound-mob")

        switcher.toggleScope()
        XCTAssertEqual(switcher.scope, .unboundOnly)
        XCTAssertFalse(switcher.results.contains { $0.id == "claude:anchored-work" })
        XCTAssertEqual(Set(switcher.results.map(\.id)), ["pi:901:unbound-mob", "codex:unbound-pay", "agy:status-only"])

        switcher.query = "stripe codex"
        XCTAssertEqual(switcher.results.map(\.id), ["codex:unbound-pay"])
        XCTAssertEqual(switcher.selectedItem?.id, "codex:unbound-pay")

        switcher.query = "entitlement wezterm"
        XCTAssertEqual(switcher.results.map(\.id), ["pi:901:unbound-mob"])

        switcher.query = ""
        XCTAssertEqual(switcher.results.map(\.id), ["pi:901:unbound-mob", "codex:unbound-pay", "agy:status-only"])
        switcher.moveSelection(by: 1)
        XCTAssertEqual(switcher.selectedItem?.id, "codex:unbound-pay")

        let submitRoutable = await switcher.submitSelection()
        if case .jumpedAndShouldDismiss(let jumpedSession, let outcome) = submitRoutable {
            XCTAssertEqual(jumpedSession.id, "codex:unbound-pay")
            XCTAssertTrue(outcome.didJump)
        } else {
            XCTFail("Expected .jumpedAndShouldDismiss, got \(submitRoutable)")
        }
        XCTAssertEqual(router.jumpedSessionIDs, ["codex:unbound-pay"])

        switcher.moveSelection(by: 1)
        XCTAssertEqual(switcher.selectedItem?.id, "agy:status-only")
        let submitStatusOnly = await switcher.submitSelection()
        if case .statusOnlyHint(let hint) = submitStatusOnly {
            XCTAssertTrue(hint.contains("请在原应用中打开会话"))
        } else {
            XCTFail("Expected .statusOnlyHint for iTerm2 session, got \(submitStatusOnly)")
        }
        XCTAssertEqual(router.jumpedSessionIDs, ["codex:unbound-pay"])

        XCTAssertEqual(switcher.handleEscape(), .shouldDismiss)
        XCTAssertTrue(SettingsSearchIndex.search("anchor").contains { $0.id == "anchors" && $0.pane == .workspaces })
        XCTAssertTrue(SettingsSearchIndex.search("f13").contains { $0.id == "global-hotkeys" && $0.pane == .workspaces })
        XCTAssertTrue(SettingsSearchIndex.search("速切").contains { $0.id == "quick-switcher" && $0.pane == .workspaces })
        XCTAssertTrue(SettingsSearchIndex.search("侧边栏").contains { $0.id == "t3-sidebar-hotkeys" && $0.pane == .workspaces })
        let allIDs = Set(SettingsSearchIndex.all.map(\.id))
        XCTAssertFalse(allIDs.contains("slot-bindings"))
        XCTAssertFalse(allIDs.contains("live-slot-order"))
    }

    @MainActor
    func testMade90KeyMatrixAutoSyncsAttentionQueueAndAnchorPhysicalKeysIncludingHiveF13Overrides() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t6-seam6-\(UUID().uuidString)", isDirectory: true)
        let repoA = sandbox.appendingPathComponent("RepoA", isDirectory: true)
        let repoB = sandbox.appendingPathComponent("RepoB", isDirectory: true)
        let repoIdle = sandbox.appendingPathComponent("RepoEmpty", isDirectory: true)
        try FileManager.default.createDirectory(at: repoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoIdle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let wiredInterface = Made90HIDInterfaceInfo(
            locationID: 0x1460_0000, vendorID: 0x3854, productID: 0x0101,
            manufacturer: "MelGeek", product: "MADE90 PW-USB", transport: "USB",
            usagePage: 0xFF60, usage: 0x61, maxInputReportSize: 64, maxOutputReportSize: 64, maxFeatureReportSize: 0
        )
        let descriptor = Made90DeviceDescriptor(
            id: "fake-made90-t6", interface: wiredInterface, identity: Made90DeviceIdentity(interface: wiredInterface)
        )
        let transport = FakeMade90HIDTransport(devices: [descriptor])
        let adapter = Made90LightingAdapter(transport: transport)
        let prefStore = PreferenceStore(url: sandbox.appendingPathComponent("preferences.json"))
        let store = DeckStore(persistence: prefStore, defaultProject: nil)

        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        let f15 = try XCTUnwrap(HotkeyShortcut.functionKey(15))
        let numpad2Shortcut = HotkeyShortcut(keyCode: UInt16(kVK_ANSI_Keypad2), modifiers: [])
        XCTAssertEqual(numpad2Shortcut.inferredMade90Key, .numpad2)
        XCTAssertNil(f13.inferredMade90Key)

        XCTAssertTrue(store.edit(.setHotkey(.attentionQueue, f13)))
        XCTAssertTrue(store.edit(.setAttentionIndicatorMode(.explicit(.numpad0))))
        XCTAssertTrue(store.edit(.upsertAnchor(DeckAnchor(label: "RepoA", target: .workspace(path: repoA.path, preferredHost: .t3), shortcut: f14, indicatorKey: .numpad1))))
        XCTAssertTrue(store.edit(.upsertAnchor(DeckAnchor(label: "RepoB", target: .workspace(path: repoB.path, preferredHost: .codexDesktop), shortcut: numpad2Shortcut, indicatorKey: nil))))
        XCTAssertTrue(store.edit(.upsertAnchor(DeckAnchor(label: "RepoEmpty", target: .workspace(path: repoIdle.path, preferredHost: .t3), shortcut: f15, indicatorKey: .numpad3))))
        XCTAssertTrue(store.edit(.keyMatrixBackgroundColor("0A0E14")))
        XCTAssertTrue(store.edit(.keyMatrixEnabled(true)))
        adapter.bind(to: store)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T12:15:00.000Z",
            sessions: [
                Self.makeAggregate(id: "claude:repoA-work", harness: TestHarnessFixtures.claude, state: .working, cwd: repoA.path, updatedAt: "2026-12-21T12:14:01.000Z"),
                Self.makeAggregate(id: "codex:repoA-err", harness: TestHarnessFixtures.codex, state: .error, reason: "runtime_error", cwd: repoA.path, updatedAt: "2026-12-21T12:14:05.000Z"),
                Self.makeAggregate(id: "agy:repoB-work", harness: TestHarnessFixtures.agy, state: .working, cwd: repoB.path, updatedAt: "2026-12-21T12:14:06.000Z"),
                Self.makeAggregate(id: "pi:500:wait", harness: TestHarnessFixtures.pi, state: .waitingInput, cwd: "/tmp/other", updatedAt: "2026-12-21T12:14:09.000Z")
            ]
        ))

        let snap = store.surfaceSnapshot
        let waitingDomainColor = DeckColorHex.deckColor(snap.colorHex(for: .waitingInput))
        let errorDomainColor = DeckColorHex.deckColor(snap.colorHex(for: .error))
        let workingDomainColor = DeckColorHex.deckColor(snap.colorHex(for: .working))
        let quietBg = Made90Color(r: 0x0A, g: 0x0E, b: 0x14)

        XCTAssertEqual(snap.keyColors[.numpad0], waitingDomainColor)
        XCTAssertEqual(snap.keyColors[.numpad1], errorDomainColor)
        XCTAssertEqual(snap.keyColors[.numpad2], workingDomainColor)
        XCTAssertNil(snap.keyColors[.numpad3])

        await adapter.syncAndSendNow()
        let conn = try XCTUnwrap(transport.currentConnection())
        XCTAssertEqual(adapter.snapshot().activeZone, .full)
        let matrixColors = try XCTUnwrap(DashboardHostTestHelpers.extractLatestKeyMatrixColors(from: conn.snapshotWrites()))
        XCTAssertEqual(matrixColors[Made90Key.numpad0.ledIndex], waitingDomainColor.made90Color)
        XCTAssertEqual(matrixColors[Made90Key.numpad1.ledIndex], errorDomainColor.made90Color)
        XCTAssertEqual(matrixColors[Made90Key.numpad2.ledIndex], workingDomainColor.made90Color)
        XCTAssertEqual(matrixColors[Made90Key.numpad3.ledIndex], quietBg)

        store.acknowledgeSession("codex:repoA-err")
        await adapter.syncAndSendNow()
        let updatedMatrix = try XCTUnwrap(DashboardHostTestHelpers.extractLatestKeyMatrixColors(from: conn.snapshotWrites()))
        XCTAssertEqual(updatedMatrix[Made90Key.numpad1.ledIndex], workingDomainColor.made90Color)

        adapter.stopSynchronously()
    }

    @MainActor
    func testHotkeyCenterRecordingLifecycleSuspendsRestoresSwitchesTargetsAndEvaluatesSyntheticKeyEvents() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t6-seam7-recording-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let prefStore = PreferenceStore(url: sandbox.appendingPathComponent("preferences.json"))
        let store = DeckStore(persistence: prefStore, defaultProject: nil)
        let backend = FakeHotkeyPlatformBackend(symbolicHotKeys: [
            SystemSymbolicHotKey(keyCode: UInt16(kVK_Space), carbonModifiers: UInt32(cmdKey), enabled: true)
        ])
        let center = HotkeyCenter(store: store, backend: backend)

        var centerCommits: [(DeckHotkeyTarget, HotkeyShortcut?, HotkeyBindOutcome)] = []
        center.onRecordingCommitted = { target, shortcut, outcome in
            centerCommits.append((target, shortcut, outcome))
        }

        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        let optSpace = HotkeyShortcut(keyCode: UInt16(kVK_Space), modifiers: [.option])
        XCTAssertEqual(center.bind(f13, to: .attentionQueue), .bound(f13))
        XCTAssertEqual(backend.registeredCombos, [f13.combo])

        center.beginRecording(for: .quickSwitcher)
        XCTAssertTrue(center.isRecordingSuspended)
        XCTAssertEqual(center.activeRecordingTarget, .quickSwitcher)
        XCTAssertTrue(backend.registeredCombos.isEmpty)
        XCTAssertTrue(backend.isSymbolicHotKeysSuspended)
        XCTAssertEqual(backend.suspendSymbolicCount, 1)
        XCTAssertEqual(backend.resumeSymbolicCount, 0)
        XCTAssertTrue(backend.hasKeyDownMonitor)
        XCTAssertEqual(backend.activeMonitorCount, 1)
        XCTAssertEqual(backend.installMonitorCount, 1)
        XCTAssertEqual(backend.removeMonitorCount, 0)

        center.endRecording(for: .toggleDashboard)
        XCTAssertEqual(center.activeRecordingTarget, .quickSwitcher)
        XCTAssertTrue(backend.hasKeyDownMonitor)

        center.endRecording()
        XCTAssertFalse(center.isRecordingSuspended)
        XCTAssertNil(center.activeRecordingTarget)
        XCTAssertFalse(backend.isSymbolicHotKeysSuspended)
        XCTAssertEqual(backend.suspendSymbolicCount, 1)
        XCTAssertEqual(backend.resumeSymbolicCount, 1)
        XCTAssertFalse(backend.hasKeyDownMonitor)
        XCTAssertEqual(backend.activeMonitorCount, 0)
        XCTAssertEqual(backend.removeMonitorCount, 1)
        XCTAssertEqual(backend.registeredCombos, [f13.combo])

        center.beginRecording(for: .quickSwitcher)
        XCTAssertEqual(backend.installMonitorCount, 2)
        XCTAssertEqual(backend.removeMonitorCount, 1)
        XCTAssertEqual(backend.activeMonitorCount, 1)
        XCTAssertEqual(backend.suspendSymbolicCount, 2)
        XCTAssertEqual(backend.resumeSymbolicCount, 1)

        let bareA = HotkeyRecordedKeyEvent(keyCode: UInt16(kVK_ANSI_A), modifierFlags: [], charactersIgnoringModifiers: "a")
        XCTAssertTrue(backend.sendKeyDown(bareA))
        XCTAssertNotNil(center.recordingRejection(for: .quickSwitcher))

        center.beginRecording(for: .toggleDashboard)
        XCTAssertEqual(center.activeRecordingTarget, .toggleDashboard)
        XCTAssertNil(center.recordingRejection)
        XCTAssertNil(center.recordingRejection(for: .quickSwitcher))
        XCTAssertEqual(backend.installMonitorCount, 3)
        XCTAssertEqual(backend.removeMonitorCount, 2)
        XCTAssertEqual(backend.activeMonitorCount, 1)
        XCTAssertEqual(backend.suspendSymbolicCount, 2)
        XCTAssertEqual(backend.resumeSymbolicCount, 1)

        center.endRecording(for: .toggleDashboard)
        XCTAssertEqual(backend.removeMonitorCount, 3)
        XCTAssertEqual(backend.activeMonitorCount, 0)
        XCTAssertEqual(backend.suspendSymbolicCount, 2)
        XCTAssertEqual(backend.resumeSymbolicCount, 2)
        XCTAssertFalse(backend.isSymbolicHotKeysSuspended)
        XCTAssertEqual(backend.registeredCombos, [f13.combo])

        var sessionCommits: [(HotkeyShortcut?, HotkeyBindOutcome)] = []
        center.beginRecording(for: .quickSwitcher) { shortcut, outcome in
            sessionCommits.append((shortcut, outcome))
        }

        XCTAssertTrue(backend.sendKeyDown(HotkeyRecordedKeyEvent(keyCode: UInt16(kVK_Command), modifierFlags: [.command])))
        XCTAssertEqual(center.activeRecordingTarget, .quickSwitcher)
        XCTAssertTrue(backend.hasKeyDownMonitor)
        XCTAssertNil(center.recordingRejection)
        XCTAssertTrue(sessionCommits.isEmpty)

        let f21Scalar = String(UnicodeScalar(NSF21FunctionKey)!)
        XCTAssertTrue(backend.sendKeyDown(HotkeyRecordedKeyEvent(keyCode: 0x80, modifierFlags: [], charactersIgnoringModifiers: f21Scalar)))
        XCTAssertEqual(center.activeRecordingTarget, .quickSwitcher)
        XCTAssertTrue(center.recordingRejection(for: .quickSwitcher)?.contains("F21") == true)
        XCTAssertTrue(center.recordingRejection(for: .quickSwitcher)?.contains("F13–F20") == true)
        XCTAssertNil(center.recordingRejection(for: .toggleDashboard))
        XCTAssertTrue(sessionCommits.isEmpty)

        XCTAssertTrue(backend.sendKeyDown(HotkeyRecordedKeyEvent(keyCode: UInt16(kVK_Escape), modifierFlags: [])))
        XCTAssertNil(center.activeRecordingTarget)
        XCTAssertFalse(center.isRecordingSuspended)
        XCTAssertNil(center.recordingRejection)
        XCTAssertFalse(backend.hasKeyDownMonitor)
        XCTAssertFalse(backend.isSymbolicHotKeysSuspended)
        XCTAssertEqual(backend.registeredCombos, [f13.combo])
        XCTAssertTrue(sessionCommits.isEmpty)

        center.beginRecording(for: .quickSwitcher) { shortcut, outcome in
            sessionCommits.append((shortcut, outcome))
        }
        XCTAssertTrue(backend.sendKeyDown(HotkeyRecordedKeyEvent(keyCode: 0x81, modifierFlags: [], specialFunctionNumber: 24)))
        XCTAssertTrue(center.recordingRejection(for: .quickSwitcher)?.contains("F24") == true)

        XCTAssertTrue(backend.sendKeyDown(HotkeyRecordedKeyEvent(keyCode: UInt16(kVK_Space), modifierFlags: [.option], charactersIgnoringModifiers: " ")))
        XCTAssertNil(center.activeRecordingTarget)
        XCTAssertNil(center.recordingRejection)
        XCTAssertFalse(center.isRecordingSuspended)
        XCTAssertFalse(backend.hasKeyDownMonitor)
        XCTAssertFalse(backend.isSymbolicHotKeysSuspended)
        XCTAssertEqual(store.preferences.hotkeyBindings.quickSwitcher, optSpace)
        XCTAssertEqual(Set(backend.registeredCombos), [f13.combo, optSpace.combo])
        XCTAssertEqual(sessionCommits.count, 1)
        XCTAssertEqual(sessionCommits.last?.0, optSpace)
        XCTAssertEqual(sessionCommits.last?.1, .bound(optSpace))
        XCTAssertEqual(centerCommits.last?.0, .quickSwitcher)
        XCTAssertEqual(centerCommits.last?.1, optSpace)
        XCTAssertEqual(center.noticeMessage(for: .bound(optSpace), target: .quickSwitcher), "已绑定 ⌥Space → 搜索会话")

        center.beginRecording(for: .quickSwitcher) { shortcut, outcome in
            sessionCommits.append((shortcut, outcome))
        }
        XCTAssertTrue(backend.sendKeyDown(HotkeyRecordedKeyEvent(keyCode: UInt16(kVK_Delete), modifierFlags: [])))
        XCTAssertNil(center.activeRecordingTarget)
        XCTAssertFalse(center.isRecordingSuspended)
        XCTAssertFalse(backend.hasKeyDownMonitor)
        XCTAssertFalse(backend.isSymbolicHotKeysSuspended)
        XCTAssertNil(store.preferences.hotkeyBindings.quickSwitcher)
        XCTAssertEqual(backend.registeredCombos, [f13.combo])
        XCTAssertEqual(sessionCommits.count, 2)
        XCTAssertNil(sessionCommits.last?.0)
        XCTAssertEqual(sessionCommits.last?.1, .unbound)
        XCTAssertEqual(center.noticeMessage(for: .unbound, target: .quickSwitcher), "已解除「搜索会话」快捷键")

        center.beginRecording(for: .quickSwitcher)
        XCTAssertTrue(backend.sendKeyDown(HotkeyRecordedKeyEvent(keyCode: 0x80, modifierFlags: [], specialFunctionNumber: 22)))
        XCTAssertNotNil(center.recordingRejection(for: .quickSwitcher))
        center.beginRecording(for: .toggleDashboard)
        XCTAssertEqual(backend.activeMonitorCount, 1)

        center.endRecording()
        XCTAssertNil(center.activeRecordingTarget)
        XCTAssertFalse(center.isRecordingSuspended)
        XCTAssertNil(center.recordingRejection)
        XCTAssertEqual(backend.activeMonitorCount, 0)
        XCTAssertFalse(backend.hasKeyDownMonitor)
        XCTAssertEqual(backend.installMonitorCount, backend.removeMonitorCount)
        XCTAssertFalse(backend.isSymbolicHotKeysSuspended)
        XCTAssertEqual(backend.suspendSymbolicCount, backend.resumeSymbolicCount)
        XCTAssertEqual(backend.registeredCombos, [f13.combo])

        XCTAssertFalse(backend.sendKeyDown(HotkeyRecordedKeyEvent(keyCode: UInt16(kVK_Space), modifierFlags: [.option])))
        let resumeBefore = backend.resumeSymbolicCount
        let removeBefore = backend.removeMonitorCount
        center.endRecording()
        XCTAssertEqual(backend.resumeSymbolicCount, resumeBefore)
        XCTAssertEqual(backend.removeMonitorCount, removeBefore)
    }

    // MARK: - Wave 3 Domain Core Integration (HostActionCoordinator & DeckNotificationService)

    @MainActor
    func testHostActionCoordinatorDraftConfirmDispatchRoutingAndCallbacks() async throws {
        let project = DeckProject(path: "/tmp/ws-action")
        let t3Session = DeckSession(
            sessionId: "claude:t3-1", state: .working, title: "claude:t3-1",
            cwd: project.path, workspaceRoot: project.path, project: project,
            updatedAt: "2026-12-25T10:00:00.000Z",
            host: .t3(.init(threadId: "thr-1", workspaceRoot: project.path, environmentId: "env-42"))
        )
        let performer = StubActionPerformer(hostKind: .t3, isActionAvailable: true, returnedTargetSessionId: "thr-updated-9")
        let router = RecordingT3JumpRouter()
        let coordinator = HostActionCoordinator(actionPerformers: [performer], hostRouter: router)

        var willChangeCount = 0
        var didChangeCount = 0
        coordinator.onWillChange = { willChangeCount += 1 }
        coordinator.onDidChange = { didChangeCount += 1 }

        let prefs = DeckPreferences(projects: [project])
        let enabledHosts = coordinator.enabledActionHosts(preferences: prefs, isT3Enabled: true)
        XCTAssertEqual(enabledHosts, [.t3])
        XCTAssertTrue(coordinator.canSendHostAction(to: t3Session, preferences: prefs, isT3Enabled: true))
        XCTAssertEqual(
            coordinator.resolveShortcutTarget(selection: nil, attentionQueue: [], sessions: [t3Session], preferences: prefs, isT3Enabled: true)?.id,
            t3Session.id
        )

        XCTAssertThrowsError(try coordinator.prepareSend(selection: t3Session, prompt: "   ", enabledActionHosts: enabledHosts))
        XCTAssertEqual(willChangeCount, 0)
        XCTAssertEqual(didChangeCount, 0)

        XCTAssertFalse(coordinator.cancel())
        XCTAssertEqual(willChangeCount, 0)

        try coordinator.prepareSend(selection: t3Session, prompt: "Run unit tests", enabledActionHosts: enabledHosts)
        let pending = try XCTUnwrap(coordinator.intent)
        XCTAssertEqual(willChangeCount, 1)
        XCTAssertEqual(didChangeCount, 1)

        var messages: [String] = []
        let context = HostActionCoordinator.ExecutionContext(
            sessions: [t3Session], allProjects: [project], preferences: prefs,
            t3Availability: .unavailable, isT3Enabled: true
        )
        let task = coordinator.confirm(pending, contextProvider: { context }, onMessage: { messages.append($0) })
        XCTAssertTrue(coordinator.isSending)
        XCTAssertNil(coordinator.intent)
        XCTAssertNil(coordinator.confirm(pending, contextProvider: { context }, onMessage: { messages.append($0) }))

        await task?.value
        XCTAssertFalse(coordinator.isSending)
        XCTAssertEqual(performer.receivedPrompts, ["Run unit tests"])
        XCTAssertEqual(coordinator.recentActions.count, 1)
        XCTAssertEqual(coordinator.recentActions.first?.succeeded, true)
        XCTAssertEqual(messages, ["操作已发送。"])
        XCTAssertEqual(router.t3Jumps.count, 1)
        XCTAssertEqual(router.t3Jumps.first?.threadId, "thr-updated-9")
        XCTAssertEqual(router.t3Jumps.first?.environmentId, "env-42")
    }

    @MainActor
    func testDeckNotificationServiceForcesPermissionRefreshAndDropsStaleAuthCallbacks() async {
        let pendingAuth = LockedClosureQueue<(Bool, String?)>()
        let delivered = LockedDeliveryLog()
        var forcedRefreshCalls = 0
        var errorMessages: [String] = []

        let bridge = NotificationCenterBridge(
            requestAuthorization: { completion in
                pendingAuth.enqueue { allowed, err in completion(allowed, err) }
            },
            queryAuthorization: { completion in completion(false) },
            deliver: { title, body in delivered.append((title, body)) }
        )

        let service = DeckNotificationService(
            bridge: bridge,
            currentPermissionGranted: { false },
            refreshPermissionsForced: { forcedRefreshCalls += 1 },
            onErrorMessage: { errorMessages.append($0) }
        )

        service.updateEnabled(true, requestPermission: true)
        service.updateEnabled(false, requestPermission: true)
        service.updateEnabled(true, requestPermission: true)

        XCTAssertEqual(pendingAuth.count, 2)
        pendingAuth.invokeFirst((false, "stale error"))
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(forcedRefreshCalls, 0)
        XCTAssertTrue(errorMessages.isEmpty)

        pendingAuth.invokeFirst((true, nil))
        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(2)) {
            forcedRefreshCalls == 1 && service.isAllowed
        }
        XCTAssertEqual(forcedRefreshCalls, 1)
        XCTAssertTrue(errorMessages.isEmpty)

        let session = DeckSession(sessionId: "claude:n1", state: .waitingInput, title: "claude:n1", cwd: "/tmp/repo-alpha")
        service.notify(session)
        XCTAssertEqual(delivered.items.count, 1)
        XCTAssertEqual(delivered.items.first?.0, "AgentDeck · 等待输入")
    }

    // MARK: - Failed Jump Retry Reminder (from DashboardConsistencyAndLayoutTests)

    @MainActor
    func testFailedJumpKeepsReminderUntilRetrySucceedsForThatEvent() async throws {
        let baseTimestamp = "2026-12-21T07:00:00.000Z"
        for state in [DeckState.error, .finished] {
            let router = RecordingHostRouter()
            let host = DeckHost.t3(.init(threadId: "a", environmentId: "local"))
            let store = LayeredStoreFactory.makeIsolatedStore(hosts: ["claude:1": host], router: router)
            func update(_ generation: Int) {
                store.ingestSnapshot(MonitorSnapshot(capturedAt: baseTimestamp, sessions: [
                    DashboardHostTestHelpers.aggregate(
                        id: "claude:1", harness: TestHarnessFixtures.claude, state: state,
                        reason: state == .error ? "tool_failed" : "turn_completed",
                        cwd: "/tmp/a", title: "部署", updatedAt: baseTimestamp, turnGeneration: generation
                    )
                ]))
            }
            update(1)
            let switcher = QuickSwitcherModel(store: store)
            router.jumpResult = { .failed(host: .t3, message: "未能打开窗口") }
            _ = await switcher.submitSelection()
            update(1)
            XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:a"])
            XCTAssertTrue(switcher.statusHint?.contains("重试") == true)
            XCTAssertEqual(switcher.selectedSessionID, "t3:a")

            router.jumpResult = {
                update(2)
                return .jumped(host: .t3, detail: "opened", destination: .session(host))
            }
            _ = await switcher.submitSelection()
            XCTAssertEqual(store.attentionQueue.first?.turnGeneration, 2)
            router.jumpResult = nil
            _ = await switcher.submitSelection()
            XCTAssertTrue(store.attentionQueue.isEmpty)
            XCTAssertNil(switcher.statusHint)
            XCTAssertNil(store.message)
        }
    }

    // MARK: - Quick Switcher & Hotkey UX Integration (from QuickSwitcherAndHotkeyUXTests, 6 tests)

    @MainActor
    func testQuickSwitcherMixedReadOnlyAndJumpableDefaultsFocusToMostUrgentJumpableAndJumpsOnSubmit() async throws {
        let router = RecordingHostRouter()
        let resolver = StaticHostResolver(map: [
            "claude:iterm-wait": .statusOnly(kind: .iterm2),
            "codex:term-err": .statusOnly(kind: .terminalApp),
            "pi:wez-err": .wezterm(paneId: "7", unixSocket: "/tmp/wez.sock"),
            "claude:t3-work": .t3(T3ThreadIdentity(threadId: "t3-1", projectId: "p-1", workspaceRoot: "/tmp/repo-b")),
            "agy:vscode-idle": .vscode(workspacePath: "/tmp/repo-c")
        ])
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil, hostResolver: resolver, hostRouter: router,
            readStateStore: InMemorySessionReadStateStore()
        )

        let switcher = QuickSwitcherModel(store: store)
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:00:10.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:iterm-wait", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: "/tmp/repo-ro1", title: "iTerm Approval", updatedAt: "2026-12-29T08:00:09.000Z", blockerSummary: "Approve shell command"),
                DashboardHostTestHelpers.aggregate(id: "codex:term-err", harness: TestHarnessFixtures.codex, state: .error, reason: "runtime_error", cwd: "/tmp/repo-ro2", title: "Terminal Crash", updatedAt: "2026-12-29T08:00:08.000Z"),
                DashboardHostTestHelpers.aggregate(id: "pi:wez-err", harness: TestHarnessFixtures.pi, state: .error, reason: "runtime_error", cwd: "/tmp/repo-wez", title: "WezTerm Build Error", updatedAt: "2026-12-29T08:00:07.000Z"),
                DashboardHostTestHelpers.aggregate(id: "claude:t3-work", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/repo-b", title: "T3 Working", updatedAt: "2026-12-29T08:00:06.000Z"),
                DashboardHostTestHelpers.aggregate(id: "agy:vscode-idle", harness: TestHarnessFixtures.agy, state: .idle, cwd: "/tmp/repo-c", title: "VS Code Idle", updatedAt: "2026-12-29T08:00:05.000Z")
            ]
        ))

        XCTAssertEqual(switcher.results.first?.id, "claude:iterm-wait")
        XCTAssertEqual(switcher.selectedSessionID, "pi:wez-err")
        XCTAssertEqual(switcher.selectedItem?.id, "pi:wez-err")
        XCTAssertEqual(QuickSwitcherModel.defaultSelectionID(in: switcher.results, preferJumpable: true), "pi:wez-err")

        switcher.select(sessionID: "claude:iterm-wait")
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-wait")
        switcher.render(snapshot: store.surfaceSnapshot)
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-wait")

        switcher.resetForPresentation()
        XCTAssertEqual(switcher.selectedSessionID, "pi:wez-err")
        XCTAssertEqual(switcher.selectedItem?.id, "pi:wez-err")

        let outcome = await switcher.submitSelection()
        if case .jumpedAndShouldDismiss(let session, let jumpOutcome) = outcome {
            XCTAssertEqual(session.id, "pi:wez-err")
            XCTAssertTrue(jumpOutcome.didJump)
        } else {
            XCTFail("Expected immediate .jumpedAndShouldDismiss, got \(outcome)")
        }
        XCTAssertEqual(router.jumpedSessionIDs, ["pi:wez-err"])

        switcher.select(sessionID: "claude:iterm-wait")
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-wait")
        switcher.resetForPresentation()
        XCTAssertEqual(switcher.selectedSessionID, "t3:t3-1")
        XCTAssertEqual(switcher.selectedItem?.id, "t3:t3-1")
    }

    @MainActor
    func testQuickSwitcherFallsBackToReadOnlyOnlyWhenAllVisibleSessionsAreReadOnlyAndResetsOnQueryClear() async throws {
        let router = RecordingHostRouter()
        let resolver = StaticHostResolver(map: [
            "claude:iterm-only": .statusOnly(kind: .iterm2),
            "codex:term-only": .statusOnly(kind: .terminalApp),
            "claude:t3-anchored": .t3(T3ThreadIdentity(threadId: "t3-anchored", projectId: "p-a", workspaceRoot: "/tmp/anchored-repo"))
        ])
        var prefs = DeckPreferences(projects: [])
        prefs.anchors = [DeckAnchor(label: "Anchored", target: .workspace(path: "/tmp/anchored-repo", preferredHost: .t3))]
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: nil, hostResolver: resolver, hostRouter: router,
            readStateStore: InMemorySessionReadStateStore()
        )
        let switcher = QuickSwitcherModel(store: store)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:05:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:iterm-only", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: "/tmp/ro-1", title: "iTerm Wait", updatedAt: "2026-12-29T08:04:59.000Z"),
                DashboardHostTestHelpers.aggregate(id: "codex:term-only", harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/ro-2", title: "Terminal Work", updatedAt: "2026-12-29T08:04:50.000Z")
            ]
        ))

        switcher.resetForPresentation()
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-only")
        let readOnlyOutcome = await switcher.submitSelection()
        guard case .statusOnlyHint(let hint) = readOnlyOutcome else {
            return XCTFail("Expected .statusOnlyHint, got \(readOnlyOutcome)")
        }
        XCTAssertTrue(hint.contains(DeckHost.statusOnlyHint))

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T08:06:00.000Z",
            sessions: [
                DashboardHostTestHelpers.aggregate(id: "claude:iterm-only", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: "/tmp/ro-1", title: "iTerm Wait", updatedAt: "2026-12-29T08:05:59.000Z"),
                DashboardHostTestHelpers.aggregate(id: "codex:term-only", harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/ro-2", title: "Terminal Work", updatedAt: "2026-12-29T08:05:50.000Z"),
                DashboardHostTestHelpers.aggregate(id: "claude:t3-anchored", harness: TestHarnessFixtures.claude, state: .idle, cwd: "/tmp/anchored-repo", title: "T3 Anchored", updatedAt: "2026-12-29T08:05:40.000Z")
            ]
        ))

        switcher.resetForPresentation()
        XCTAssertEqual(switcher.selectedItem?.id, "t3:t3-anchored")

        switcher.query = "iTerm"
        XCTAssertEqual(switcher.results.map(\.id), ["claude:iterm-only"])
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-only")

        switcher.query = ""
        XCTAssertEqual(switcher.selectedItem?.id, "t3:t3-anchored")

        switcher.scope = .unboundOnly
        XCTAssertEqual(switcher.results.map(\.id), ["claude:iterm-only", "codex:term-only"])
        XCTAssertEqual(switcher.selectedItem?.id, "claude:iterm-only")
    }

    @MainActor
    func testRecordingReplacingAndClearingCommandPreservesBothSwitchesAndPausedNavigation() throws {
        let navigationKey = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        for t3Enabled in [false, true] {
            for globalEnabled in [false, true] {
                var preferences = DeckPreferences(projects: [])
                preferences.t3IntegrationEnabled = t3Enabled
                preferences.globalHotkeys = globalEnabled
                preferences.hotkeyBindings.quickSwitcher = navigationKey
                let store = DeckStore(
                    t3Host: .noop(availability: .available()),
                    persistence: InMemoryPreferenceStore(initial: preferences),
                    defaultProject: nil,
                    readStateStore: InMemorySessionReadStateStore(),
                    made90PresenceProbe: .constant(false)
                )
                let backend = FakeHotkeyPlatformBackend()
                let center = HotkeyCenter(store: store, backend: backend)
                store.preferencesChanged = { [weak center] in center?.sync() }
                center.sync()
                let target = DeckHotkeyTarget.t3HostCommand(store.preferences.commands[0].id)
                let navigation = globalEnabled ? [navigationKey.combo] : []
                for number in [14, 15] {
                    let key = try XCTUnwrap(HotkeyShortcut.functionKey(number))
                    center.beginRecording(for: target)
                    XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: key.keyCode, specialFunctionNumber: number)))
                    XCTAssertEqual(store.preferences.shortcut(for: target), key)
                    XCTAssertEqual(store.preferences.globalHotkeys, globalEnabled)
                    XCTAssertEqual(store.isT3Enabled, t3Enabled)
                    let expected = navigation + (globalEnabled && t3Enabled ? [key.combo] : [])
                    XCTAssertEqual(Set(backend.registeredCombos), Set(expected))
                    XCTAssertNil(store.intent)
                }
                center.beginRecording(for: target)
                XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: UInt16(kVK_Delete))))
                XCTAssertNil(store.preferences.shortcut(for: target))
                XCTAssertEqual(store.preferences.globalHotkeys, globalEnabled)
                XCTAssertEqual(backend.registeredCombos, navigation)
                XCTAssertNil(store.intent)
            }
        }
    }

    @MainActor
    func testCommandConflictsIdentifyKeyAndRemedyWithoutReplacingSavedKey() throws {
        var preferences = DeckPreferences(projects: [])
        preferences.t3IntegrationEnabled = false
        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        let f15 = try XCTUnwrap(HotkeyShortcut.functionKey(15))
        preferences.hotkeyBindings.t3Commands[preferences.commands[0].id] = f13
        preferences.hotkeyBindings.t3Commands[preferences.commands[1].id] = f14
        let store = DeckStore(
            t3Host: .noop(availability: .unavailable),
            persistence: InMemoryPreferenceStore(initial: preferences),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let backend = FakeHotkeyPlatformBackend(symbolicHotKeys: [.init(keyCode: f15.keyCode, carbonModifiers: 0)])
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in center?.sync() }
        let target = DeckHotkeyTarget.t3HostCommand(store.preferences.commands[1].id)
        let cmdQ = HotkeyShortcut(keyCode: UInt16(kVK_ANSI_Q), modifiers: .command)
        let cmdTab = HotkeyShortcut(keyCode: UInt16(kVK_Tab), modifiers: .command)
        for (key, reason) in [(f13, "C1"), (f15, "系统快捷键"), (cmdQ, "菜单"), (cmdTab, "系统快捷键")] {
            center.beginRecording(for: target)
            XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: key.keyCode, modifierFlags: key.modifiers)))
            let message = try XCTUnwrap(center.issuesByTarget[target]?.message)
            XCTAssertTrue(message.contains(key.displayString), message)
            XCTAssertTrue(message.contains(reason), message)
            XCTAssertTrue(message.contains("更换"), message)
            XCTAssertEqual(store.preferences.shortcut(for: target), f14)
            XCTAssertFalse(store.preferences.globalHotkeys)
            XCTAssertTrue(backend.registeredCombos.isEmpty)
            XCTAssertNil(store.intent)
        }

        XCTAssertTrue(store.edit(.t3IntegrationEnabled(true)))
        XCTAssertTrue(store.edit(.hotkeys(true)))
        let f16 = try XCTUnwrap(HotkeyShortcut.functionKey(16))
        backend.stubStatus(OSStatus(-1), for: f16.combo)
        center.beginRecording(for: target)
        XCTAssertTrue(backend.simulateKeyDown(.init(keyCode: f16.keyCode)))
        let failure = try XCTUnwrap(center.issuesByTarget[target]?.message)
        XCTAssertTrue(failure.contains("F16") && failure.contains("更换"), failure)
        XCTAssertEqual(store.preferences.shortcut(for: target), f14)
        XCTAssertEqual(Set(backend.registeredCombos), [f13.combo, f14.combo])
        XCTAssertNil(store.intent)
    }

    @MainActor
    func testRecordingFirstShortcutOnAnchorOrGlobalTargetAutoEnablesGlobalHotkeysWithExplicitFeedback() throws {
        let anchor = DeckAnchor(label: "Core", target: .workspace(path: "/tmp/core-repo", preferredHost: .t3))
        var initialPrefs = DeckPreferences(projects: [])
        initialPrefs.globalHotkeys = false
        initialPrefs.anchors = [anchor]
        initialPrefs.t3IntegrationEnabled = true

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: initialPrefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let backend = FakeHotkeyPlatformBackend()
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in center?.sync() }

        XCTAssertFalse(store.preferences.globalHotkeys)
        let f13 = try XCTUnwrap(HotkeyShortcut.functionKey(13))
        let optSpace = HotkeyShortcut(keyCode: UInt16(kVK_Space), modifiers: [.option])
        let f15 = try XCTUnwrap(HotkeyShortcut.functionKey(15))

        var anchorNotice: String?
        let syncsBeforeAnchor = center.syncExecutionCount
        center.beginRecording(for: .anchor(anchor.id)) { _, outcome in
            anchorNotice = center.latestNoticeMessage(for: outcome, target: .anchor(anchor.id))
        }
        XCTAssertTrue(backend.simulateKeyDown(HotkeyRecordedKeyEvent(keyCode: f13.keyCode, specialFunctionNumber: 13)))

        XCTAssertTrue(store.preferences.globalHotkeys)
        XCTAssertTrue(center.lastBindAutoEnabledGlobalHotkeys)
        XCTAssertEqual(center.syncExecutionCount - syncsBeforeAnchor, 1)
        XCTAssertEqual(backend.registeredCombos, [f13.combo])
        XCTAssertEqual(store.preferences.shortcut(for: .anchor(anchor.id)), f13)

        let unwrappedNotice = try XCTUnwrap(anchorNotice)
        XCTAssertTrue(unwrappedNotice.contains("已绑定"))
        XCTAssertTrue(unwrappedNotice.contains("F13"))
        XCTAssertTrue(unwrappedNotice.contains("Core"))
        XCTAssertTrue(unwrappedNotice.contains("自动启用全局快捷键"))
        XCTAssertTrue(center.lastFeedback?.contains("自动启用全局快捷键") == true)
        XCTAssertTrue(store.hotkeyMessage?.contains("自动启用全局快捷键") == true)

        var secondNotice: String?
        center.beginRecording(for: .quickSwitcher) { _, outcome in
            secondNotice = center.latestNoticeMessage(for: outcome, target: .quickSwitcher)
        }
        XCTAssertTrue(backend.simulateKeyDown(HotkeyRecordedKeyEvent(keyCode: UInt16(kVK_Space), modifierFlags: [.option], charactersIgnoringModifiers: " ")))
        XCTAssertFalse(center.lastBindAutoEnabledGlobalHotkeys)
        XCTAssertEqual(secondNotice, "已绑定 ⌥Space → 搜索会话")

        XCTAssertTrue(store.edit(.hotkeys(false)))
        XCTAssertFalse(store.preferences.globalHotkeys)
        XCTAssertTrue(backend.registeredCombos.isEmpty)

        var t3Notice: String?
        center.beginRecording(for: .t3Sidebar(digit: 1)) { _, outcome in
            t3Notice = center.latestNoticeMessage(for: outcome, target: .t3Sidebar(digit: 1))
        }
        XCTAssertTrue(backend.simulateKeyDown(HotkeyRecordedKeyEvent(keyCode: f15.keyCode, specialFunctionNumber: 15)))
        XCTAssertTrue(store.preferences.globalHotkeys)
        XCTAssertTrue(center.lastBindAutoEnabledGlobalHotkeys)
        XCTAssertTrue(t3Notice?.contains("自动启用全局快捷键") == true)
        XCTAssertEqual(Set(backend.registeredCombos), [f13.combo, optSpace.combo, f15.combo])
    }

    @MainActor
    func testFailedFirstBindingRevertsGlobalHotkeysToOffAcrossLayer1Layer2AndLayer3CarbonFailure() throws {
        var initialPrefs = DeckPreferences(projects: [])
        initialPrefs.globalHotkeys = false

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: initialPrefs),
            defaultProject: nil,
            readStateStore: InMemorySessionReadStateStore()
        )
        let backend = FakeHotkeyPlatformBackend(symbolicHotKeys: [
            SystemSymbolicHotKey(keyCode: UInt16(kVK_Space), carbonModifiers: UInt32(cmdKey), enabled: true)
        ])
        let center = HotkeyCenter(store: store, backend: backend)
        store.preferencesChanged = { [weak center] in center?.sync() }

        let cmdQ = HotkeyShortcut(keyCode: UInt16(kVK_ANSI_Q), modifiers: [.command])
        guard case .rejected(.reservedAppMenuShortcut) = center.bind(cmdQ, to: .attentionQueue) else {
            return XCTFail("Expected Layer 1 rejection for ⌘Q")
        }
        XCTAssertFalse(store.preferences.globalHotkeys)
        XCTAssertFalse(center.lastBindAutoEnabledGlobalHotkeys)

        let cmdSpace = HotkeyShortcut(keyCode: UInt16(kVK_Space), modifiers: [.command])
        guard case .rejected(.systemSymbolicHotKey) = center.bind(cmdSpace, to: .attentionQueue) else {
            return XCTFail("Expected Layer 2 rejection for ⌘Space")
        }
        XCTAssertFalse(store.preferences.globalHotkeys)
        XCTAssertFalse(center.lastBindAutoEnabledGlobalHotkeys)

        let f14 = try XCTUnwrap(HotkeyShortcut.functionKey(14))
        backend.stubStatus(OSStatus(eventHotKeyExistsErr), for: f14.combo)
        let failOutcome = center.bind(f14, to: .attentionQueue)
        guard case .rejected(.carbonRegistrationFailed(let status, _)) = failOutcome else {
            return XCTFail("Expected Layer 3 Carbon failure, got \(failOutcome)")
        }
        XCTAssertEqual(status, Int32(eventHotKeyExistsErr))
        XCTAssertFalse(store.preferences.globalHotkeys)
        XCTAssertFalse(center.lastBindAutoEnabledGlobalHotkeys)
        XCTAssertNil(store.preferences.hotkeyBindings.attentionQueue)
        XCTAssertTrue(backend.registeredCombos.isEmpty)
        XCTAssertNotNil(center.issuesByTarget[.attentionQueue])
    }

    // MARK: - Helpers

    private static func makeAggregate(
        id: String, harness: DeckHarness, state: DeckState,
        reason: String = "running", lifecycle: MonitorLifecycle = .alive,
        cwd: String, title: String? = nil,
        updatedAt: String = "2026-12-21T10:00:00.000Z", blockerSummary: String? = nil
    ) -> MonitorSessionAggregate {
        DashboardHostTestHelpers.aggregate(
            id: id, harness: harness, state: state, lifecycle: lifecycle,
            reason: reason, cwd: cwd, title: title ?? id,
            updatedAt: updatedAt, blockerSummary: blockerSummary
        )
    }
}

private final class StubActionPerformer: HostActionPerforming, @unchecked Sendable {
    let hostKind: DeckHostKind
    let isActionAvailable: Bool
    let returnedTargetSessionId: String?
    private let lock = NSLock()
    private var prompts: [String] = []
    var receivedPrompts: [String] { lock.withLock { prompts } }

    init(hostKind: DeckHostKind, isActionAvailable: Bool, returnedTargetSessionId: String?) {
        self.hostKind = hostKind
        self.isActionAvailable = isActionAvailable
        self.returnedTargetSessionId = returnedTargetSessionId
    }

    func performAction(_ intent: ActionIntent) async throws -> HostActionReceipt {
        lock.withLock { prompts.append(intent.prompt) }
        return HostActionReceipt(hostKind: hostKind, targetSessionId: returnedTargetSessionId, delivery: "dispatched")
    }
}

private final class RecordingT3JumpRouter: HostRouting, @unchecked Sendable {
    struct T3Jump: Equatable, Sendable {
        let threadId: String
        let environmentId: String?
        let fallbackWorkspacePath: String?
    }
    private let lock = NSLock()
    private var recordedT3Jumps: [T3Jump] = []
    var t3Jumps: [T3Jump] { lock.withLock { recordedT3Jumps } }

    @MainActor func jump(to session: DeckSession, t3Enabled: Bool) async -> HostJumpOutcome {
        .jumped(host: session.host.kind, detail: session.id)
    }

    @MainActor func jumpToT3Thread(threadId: String, environmentId: String?, fallbackWorkspacePath: String?, t3Enabled: Bool) async -> HostJumpOutcome {
        lock.withLock { recordedT3Jumps.append(T3Jump(threadId: threadId, environmentId: environmentId, fallbackWorkspacePath: fallbackWorkspacePath)) }
        return .jumped(host: .t3, detail: threadId)
    }

    @MainActor func openNewSessionInHost(workspacePath: String, preferredHost: DeckHostKind, t3Enabled: Bool) async -> HostJumpOutcome {
        .jumped(host: preferredHost, detail: workspacePath)
    }
}

private final class LockedClosureQueue<Arg>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [@Sendable (Arg) -> Void] = []
    var count: Int { lock.withLock { items.count } }
    func enqueue(_ handler: @escaping @Sendable (Arg) -> Void) { lock.withLock { items.append(handler) } }
    func invokeFirst(_ arg: Arg) {
        let next: (@Sendable (Arg) -> Void)? = lock.withLock {
            guard !items.isEmpty else { return nil }
            return items.removeFirst()
        }
        next?(arg)
    }
}

private final class LockedDeliveryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(String, String)] = []
    var items: [(String, String)] { lock.withLock { entries } }
    func append(_ entry: (String, String)) { lock.withLock { entries.append(entry) } }
}
