@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import Foundation
import SQLite3
import XCTest

@MainActor
final class SubagentMultiAgentScenarioTests: XCTestCase {
    // MARK: - Hardware-Free Mock Ambient/Lighting Display Surface

    @MainActor
    private final class RecordingAmbientDisplaySurface: DisplaySurface {
        let surfaceID: String = "mock-ambient-lighting"
        private(set) var snapshots: [DeckSurfaceSnapshot] = []
        private var engine = Made90AmbientEngine()
        private(set) var lastRenderedActiveState: AmbientStateKey?

        var latestSnapshot: DeckSurfaceSnapshot? { snapshots.last }
        var latestMacroState: AmbientStateKey? { latestSnapshot?.macroState }
        var latestMacroColorHex: String? { latestSnapshot?.macroColorHex }

        func render(snapshot: DeckSurfaceSnapshot) {
            snapshots.append(snapshot)
            let lighting = Made90SurfaceLighting(.surface(snapshot))
            let frame = lighting.render(at: Double(snapshots.count) * 0.25, using: &engine)
            lastRenderedActiveState = frame.activeState
        }
    }

    // MARK: - Test 1: Shared JSON Scenario Deterministic Replay (MonitorCore -> DeckStore)

    func testScenario_subagentBranchMultiAgent_replaysDeterministicallyThroughMonitorCoreAndStore() async throws {
        let first = try await ScenarioReplayEngine.replay(scenarioID: "subagent-branch-multi-agent")
        let second = try await ScenarioReplayEngine.replay(scenarioID: "subagent-branch-multi-agent")

        XCTAssertEqual(first.scenarioID, "subagent-branch-multi-agent")
        XCTAssertEqual(first.failures, [], first.failureSummary)
        XCTAssertEqual(second.failures, [], second.failureSummary)
        XCTAssertEqual(first.notificationCountTotal, 4)
        XCTAssertEqual(first.jumpCountTotal, 2)
        XCTAssertTrue(first.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(first.verifiedCheckLocations.contains("host_action"))
        XCTAssertEqual(first.stepTraces, second.stepTraces)
    }

    // MARK: - Test 2: Subagent Folding, Multi-Request Count & All Display Surfaces Consistency

    func testSubagentBlockingAndMultiRequests_aggregateIntoOwnerAcrossAllDisplaySurfaces() async throws {
        let sandbox = try makeSandbox()
        let projectPath = "/Users/dev/agent-deck"
        let project = DeckProject(path: projectPath)
        let baseDate = try XCTUnwrap(DeckSession.parseISO8601("2026-12-21T09:00:00.000Z"))
        let clock = ScenarioReminderClock(initialNow: baseDate)
        let router = ControllableHostRouter()

        let hosts: [String: DeckHost] = [
            "codex:primary-main": .codexDesktop(nativeSessionId: "primary-main", workspacePath: projectPath),
            "codex:branch-review": .codexDesktop(nativeSessionId: "branch-review", workspacePath: projectPath),
            "claude:triage-err": .kitty(windowId: "win-11", listenOn: nil),
            "agy:background-build": .tmux(paneId: "%42", socketPath: nil, outerAppBundleId: nil)
        ]
        let hostResolver = ScenarioHostResolver(
            hostsBySessionID: hosts,
            persistentHostSessionIDs: ["codex:primary-main", "codex:branch-review"]
        )

        var prefs = DeckPreferences(projects: [project])
        prefs.menuBarLightEnabled = true
        prefs.ambientEnabled = true
        prefs.nativeAmbient = true
        prefs.lighting = .standard
        prefs.menuBarLighting = .standard

        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: projectPath,
            hostResolver: hostResolver,
            hostRouter: router,
            readStateStore: FileSessionReadStateStore(preferencesURL: sandbox.appendingPathComponent("preferences.json"))
        )
        store.reminderClock = clock

        var notifications: [String] = []
        store.didTransition = { session in
            notifications.append("\(session.id):\(session.displayState.rawValue)")
        }

        // Register ALL Display Surfaces simultaneously (no foreground windows, zero hardware).
        let popover = PopoverInteractionModel()
        store.registerSurface(popover)
        let quickSwitcher = QuickSwitcherModel(store: store)
        let ambientSurface = RecordingAmbientDisplaySurface()
        store.registerSurface(ambientSurface)

        func assertAllSurfacesInSync(
            expectedSessionIDs: Set<String>,
            expectedAttentionQueue: [String],
            expectedCounts: (error: Int, waiting: Int, finished: Int, working: Int),
            expectedAmbient: AmbientStateKey,
            expectedMenuBarTone: MenuBarSemanticTone,
            expectedMenuBarCount: Int,
            expectedMenuBarLight: AmbientStateKey?,
            file: StaticString = #filePath,
            line: UInt = #line
        ) {
            // 1. Attention Queue & DeckStore counts
            XCTAssertEqual(Set(store.sessions.map(\.id)), expectedSessionIDs, file: file, line: line)
            XCTAssertEqual(store.attentionQueue.map(\.id), expectedAttentionQueue, file: file, line: line)
            XCTAssertEqual(store.errorCount, expectedCounts.error, file: file, line: line)
            XCTAssertEqual(store.pendingCount, expectedCounts.waiting, file: file, line: line)
            XCTAssertEqual(store.finishedCount, expectedCounts.finished, file: file, line: line)
            XCTAssertEqual(store.runningCount, expectedCounts.working, file: file, line: line)

            // 2. Dashboard Display Surface & top-bar telemetry pills
            XCTAssertEqual(Set(store.dashboardSurface.items.map(\.id)), expectedSessionIDs, file: file, line: line)
            XCTAssertEqual(store.dashboardSurface.attentionItems.map(\.id), expectedAttentionQueue, file: file, line: line)
            XCTAssertEqual(store.dashboardSurface.errorCount, expectedCounts.error, file: file, line: line)
            XCTAssertEqual(store.dashboardSurface.pendingCount, expectedCounts.waiting, file: file, line: line)
            XCTAssertEqual(store.dashboardSurface.finishedCount, expectedCounts.finished, file: file, line: line)
            XCTAssertEqual(store.dashboardSurface.runningCount, expectedCounts.working, file: file, line: line)
            for item in store.dashboardSurface.items {
                XCTAssertFalse((item.subtitle ?? "").contains("子代理"), "No independent subagent label allowed", file: file, line: line)
            }

            // 3. Menu Bar Popover Display Surface
            XCTAssertEqual(popover.snapshot.attentionQueue.map(\.id), expectedAttentionQueue, file: file, line: line)
            let popoverParts = popover.partitionItems(in: store)
            XCTAssertEqual(popoverParts.attention.map(\.id), expectedAttentionQueue, file: file, line: line)
            XCTAssertEqual(Set(popover.visibleItems.map(\.id)), expectedSessionIDs, file: file, line: line)
            XCTAssertEqual(
                popoverParts.secondary.count,
                expectedSessionIDs.count - expectedAttentionQueue.count,
                file: file,
                line: line
            )

            // 4. Quick Switcher Display Surface
            XCTAssertEqual(Set(quickSwitcher.results.map(\.id)), expectedSessionIDs, file: file, line: line)

            // 5. Menu Bar status badge + Mac top light strip priority
            let menuBarSig = MenuBarStatusSignature(snapshot: store.surfaceSnapshot)
            XCTAssertEqual(menuBarSig.indicator.tone, expectedMenuBarTone, file: file, line: line)
            XCTAssertEqual(menuBarSig.indicator.count, expectedMenuBarCount, file: file, line: line)
            XCTAssertEqual(menuBarSig.sessionLight?.state, expectedMenuBarLight, file: file, line: line)

            // 6. Mock Ambient / Lighting Display Surface (MADE90 pure software engine, zero hardware)
            XCTAssertEqual(ambientSurface.latestMacroState, expectedAmbient, file: file, line: line)
            XCTAssertEqual(ambientSurface.lastRenderedActiveState, expectedAmbient, file: file, line: line)
        }

        // Step A: Initialize 4 sessions across Codex, Claude, AGY; all working with subagents folded in.
        let primaryWorking = makeCompositeAggregate(
            sessionId: "codex:primary-main",
            harness: TestHarnessFixtures.codex,
            rootState: .working,
            rootReason: "running",
            cwd: projectPath,
            title: "Primary Codex Session",
            updatedAt: "2026-12-21T09:00:02Z",
            subagents: [
                makeInstance(
                    id: "codex:sub-main-1",
                    sessionId: "codex:primary-main",
                    harness: TestHarnessFixtures.codex,
                    state: .working,
                    reason: "running",
                    updatedAt: "2026-12-21T09:00:02Z",
                    parentInstanceId: "codex:primary-main",
                    role: "subagent"
                )
            ]
        )
        let branchSubBlocker = MonitorPendingBlocker(
            blockerId: "blk-branch-sub-1",
            kind: "permission_approval",
            summary: "Approve branch subagent patch",
            toolName: "run_command"
        )
        let branchBlockedBySubagent = makeCompositeAggregate(
            sessionId: "codex:branch-review",
            harness: TestHarnessFixtures.codex,
            rootState: .working,
            rootReason: "running",
            cwd: projectPath,
            title: "Branch Review Session",
            updatedAt: "2026-12-21T09:00:05Z",
            forkedFrom: "codex:primary-main",
            rootRole: "fork",
            subagents: [
                makeInstance(
                    id: "codex:sub-branch-1",
                    sessionId: "codex:branch-review",
                    harness: TestHarnessFixtures.codex,
                    state: .waitingInput,
                    reason: "permission_approval",
                    updatedAt: "2026-12-21T09:00:05Z",
                    parentInstanceId: "codex:branch-review",
                    role: "subagent",
                    blockers: [branchSubBlocker]
                )
            ]
        )
        let claudeWorking = MonitorFixtureFactory.aggregate(
            id: "claude:triage-err",
            harness: TestHarnessFixtures.claude,
            state: .working,
            reason: "running",
            cwd: projectPath,
            title: "Claude Triage Session",
            updatedAt: "2026-12-21T09:00:02Z"
        )
        let agyWorking = MonitorFixtureFactory.aggregate(
            id: "agy:background-build",
            harness: TestHarnessFixtures.agy,
            state: .working,
            reason: "running",
            cwd: projectPath,
            title: "Antigravity Build Session",
            updatedAt: "2026-12-21T09:00:02Z"
        )

        // Baseline: all 4 working before branch subagent blocks
        let branchWorking = makeCompositeAggregate(
            sessionId: "codex:branch-review",
            harness: TestHarnessFixtures.codex,
            rootState: .working,
            rootReason: "running",
            cwd: projectPath,
            title: "Branch Review Session",
            updatedAt: "2026-12-21T09:00:02Z",
            forkedFrom: "codex:primary-main",
            rootRole: "fork",
            subagents: [
                makeInstance(
                    id: "codex:sub-branch-1",
                    sessionId: "codex:branch-review",
                    harness: TestHarnessFixtures.codex,
                    state: .working,
                    reason: "running",
                    updatedAt: "2026-12-21T09:00:02Z",
                    parentInstanceId: "codex:branch-review",
                    role: "subagent"
                )
            ]
        )

        let allFourIDs: Set<String> = [
            "codex:primary-main",
            "codex:branch-review",
            "claude:triage-err",
            "agy:background-build"
        ]

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T09:00:02Z",
            sessions: [primaryWorking, branchWorking, claudeWorking, agyWorking]
        ))
        XCTAssertEqual(notifications.count, 0)
        assertAllSurfacesInSync(
            expectedSessionIDs: allFourIDs,
            expectedAttentionQueue: [],
            expectedCounts: (error: 0, waiting: 0, finished: 0, working: 4),
            expectedAmbient: .working,
            expectedMenuBarTone: .running,
            expectedMenuBarCount: 4,
            expectedMenuBarLight: .working
        )

        // Step B: Branch subagent blocks -> ONLY codex:branch-review elevates to waiting_input; primary stays working.
        clock.advance(byMilliseconds: 3000)
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T09:00:05Z",
            sessions: [primaryWorking, branchBlockedBySubagent, claudeWorking, agyWorking]
        ))
        XCTAssertEqual(notifications, ["codex:branch-review:waiting_input"])
        XCTAssertEqual(store.sessions.first { $0.id == "codex:primary-main" }?.displayState, .working)
        XCTAssertEqual(store.sessions.first { $0.id == "codex:branch-review" }?.pendingRequestCount, 1)
        assertAllSurfacesInSync(
            expectedSessionIDs: allFourIDs,
            expectedAttentionQueue: ["codex:branch-review"],
            expectedCounts: (error: 0, waiting: 1, finished: 0, working: 3),
            expectedAmbient: .waitingInput,
            expectedMenuBarTone: .waiting,
            expectedMenuBarCount: 1,
            expectedMenuBarLight: .waitingInput
        )

        // Step C: Branch subagent finishes & exits -> branch resumes working, ZERO independent card or completion notification.
        clock.advance(byMilliseconds: 3000)
        let branchAfterSubEnded = makeCompositeAggregate(
            sessionId: "codex:branch-review",
            harness: TestHarnessFixtures.codex,
            rootState: .working,
            rootReason: "running",
            cwd: projectPath,
            title: "Branch Review Session",
            updatedAt: "2026-12-21T09:00:08Z",
            forkedFrom: "codex:primary-main",
            rootRole: "fork",
            subagents: [
                makeInstance(
                    id: "codex:sub-branch-1",
                    sessionId: "codex:branch-review",
                    harness: TestHarnessFixtures.codex,
                    state: .finished,
                    reason: "exited",
                    lifecycle: .ended,
                    updatedAt: "2026-12-21T09:00:08Z",
                    parentInstanceId: "codex:branch-review",
                    role: "subagent"
                )
            ]
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T09:00:08Z",
            sessions: [primaryWorking, branchAfterSubEnded, claudeWorking, agyWorking]
        ))
        XCTAssertEqual(notifications.count, 1, "Subagent completion must NEVER fire an independent completion reminder")
        assertAllSurfacesInSync(
            expectedSessionIDs: allFourIDs,
            expectedAttentionQueue: [],
            expectedCounts: (error: 0, waiting: 0, finished: 0, working: 4),
            expectedAmbient: .working,
            expectedMenuBarTone: .running,
            expectedMenuBarCount: 4,
            expectedMenuBarLight: .working
        )

        // Step D: Mixed state concurrency:
        // - codex:primary-main has 2 pending requests (1 parent user_question + 1 subagent permission_approval)
        // - claude:triage-err has unread error
        // - codex:branch-review has pending-acceptance finished
        // - agy:background-build stays working
        clock.advance(byMilliseconds: 7000)
        let parentQuestion = MonitorPendingBlocker(
            blockerId: "blk-main-q1",
            kind: "user_question",
            summary: "Confirm target branch"
        )
        let subagentApproval = MonitorPendingBlocker(
            blockerId: "blk-sub-p1",
            kind: "permission_approval",
            summary: "Approve subagent test run",
            toolName: "swift_test"
        )
        let primaryTwoRequests = makeCompositeAggregate(
            sessionId: "codex:primary-main",
            harness: TestHarnessFixtures.codex,
            rootState: .waitingInput,
            rootReason: "user_question",
            cwd: projectPath,
            title: "Primary Codex Session",
            updatedAt: "2026-12-21T09:00:15Z",
            rootBlockers: [parentQuestion],
            subagents: [
                makeInstance(
                    id: "codex:sub-main-1",
                    sessionId: "codex:primary-main",
                    harness: TestHarnessFixtures.codex,
                    state: .waitingInput,
                    reason: "permission_approval",
                    updatedAt: "2026-12-21T09:00:15Z",
                    parentInstanceId: "codex:primary-main",
                    role: "subagent",
                    blockers: [subagentApproval]
                )
            ]
        )
        let branchFinished = MonitorFixtureFactory.aggregate(
            id: "codex:branch-review",
            harness: TestHarnessFixtures.codex,
            state: .finished,
            reason: "turn_completed",
            cwd: projectPath,
            title: "Branch Review Session",
            updatedAt: "2026-12-21T09:00:12Z"
        )
        let claudeError = MonitorFixtureFactory.aggregate(
            id: "claude:triage-err",
            harness: TestHarnessFixtures.claude,
            state: .error,
            reason: "runtime_error",
            cwd: projectPath,
            title: "Claude Triage Session",
            updatedAt: "2026-12-21T09:00:12Z",
            errorMessage: "Lint check failed"
        )

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T09:00:15Z",
            sessions: [primaryTwoRequests, branchFinished, claudeError, agyWorking]
        ))

        let primarySession = try XCTUnwrap(store.sessions.first { $0.id == "codex:primary-main" })
        XCTAssertEqual(primarySession.pendingRequestCount, 2, "Primary session must report exact multi-request count (2)")
        XCTAssertEqual(primarySession.pendingBlockers.map(\.blockerId), ["blk-main-q1", "blk-sub-p1"])
        XCTAssertEqual(store.attentionQueue.filter { $0.id == "codex:primary-main" }.count, 1, "Multi-request session must appear ONCE in Attention Queue")
        XCTAssertEqual(notifications.count, 4, "Exactly 3 new transitions: primary waiting_input, claude error, branch finished")

        let pills = DeckTopBarTelemetryModel.pills(for: store.dashboardSurface)
        XCTAssertEqual(pills.map(\.label), ["异常", "等待回复", "工作中"])
        XCTAssertEqual(pills.map(\.count), [1, 1, 1], "Top-bar 等待回复 counts sessions (1), not individual blockers (2)")

        // Attention Queue order: waiting_input > unread error > pending-acceptance finished.
        // Ambient / Lighting highest priority: error > waiting_input > finished > working > idle.
        assertAllSurfacesInSync(
            expectedSessionIDs: allFourIDs,
            expectedAttentionQueue: ["codex:primary-main", "claude:triage-err", "codex:branch-review"],
            expectedCounts: (error: 1, waiting: 1, finished: 1, working: 1),
            expectedAmbient: .error,
            expectedMenuBarTone: .error,
            expectedMenuBarCount: 1,
            expectedMenuBarLight: .error
        )

        // Step E: Primary subagent finishes & exits while parent still holds blk-main-q1 -> count drops to 1, zero new notification.
        clock.advance(byMilliseconds: 3000)
        let primaryOneRequest = makeCompositeAggregate(
            sessionId: "codex:primary-main",
            harness: TestHarnessFixtures.codex,
            rootState: .waitingInput,
            rootReason: "user_question",
            cwd: projectPath,
            title: "Primary Codex Session",
            updatedAt: "2026-12-21T09:00:18Z",
            rootBlockers: [parentQuestion],
            subagents: [
                makeInstance(
                    id: "codex:sub-main-1",
                    sessionId: "codex:primary-main",
                    harness: TestHarnessFixtures.codex,
                    state: .finished,
                    reason: "exited",
                    lifecycle: .ended,
                    updatedAt: "2026-12-21T09:00:18Z",
                    parentInstanceId: "codex:primary-main",
                    role: "subagent"
                )
            ]
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T09:00:18Z",
            sessions: [primaryOneRequest, branchFinished, claudeError, agyWorking]
        ))
        XCTAssertEqual(store.sessions.first { $0.id == "codex:primary-main" }?.pendingRequestCount, 1)
        XCTAssertEqual(notifications.count, 4, "Subagent finishing must never emit a completion notification")

        // Step F: Acknowledge Claude unread error -> ALL surfaces remove Claude from Attention Queue & ambient drops to waiting_input.
        clock.advance(byMilliseconds: 2000)
        let claudeSession = try XCTUnwrap(store.sessions.first { $0.id == "claude:triage-err" })
        let claudeJump = await store.jumpSilently(to: claudeSession)
        XCTAssertTrue(claudeJump.didJump)
        assertAllSurfacesInSync(
            expectedSessionIDs: allFourIDs,
            expectedAttentionQueue: ["codex:primary-main", "codex:branch-review"],
            expectedCounts: (error: 0, waiting: 1, finished: 1, working: 1),
            expectedAmbient: .waitingInput,
            expectedMenuBarTone: .waiting,
            expectedMenuBarCount: 1,
            expectedMenuBarLight: .waitingInput
        )

        // Step G: Resolve primary's remaining request -> primary returns to working; ambient drops to finished.
        clock.advance(byMilliseconds: 3000)
        let primaryResumed = MonitorFixtureFactory.aggregate(
            id: "codex:primary-main",
            harness: TestHarnessFixtures.codex,
            state: .working,
            reason: "running",
            cwd: projectPath,
            title: "Primary Codex Session",
            updatedAt: "2026-12-21T09:00:23Z"
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T09:00:23Z",
            sessions: [primaryResumed, branchFinished, claudeError, agyWorking]
        ))
        assertAllSurfacesInSync(
            expectedSessionIDs: allFourIDs,
            expectedAttentionQueue: ["codex:branch-review"],
            expectedCounts: (error: 0, waiting: 0, finished: 1, working: 2),
            expectedAmbient: .finished,
            expectedMenuBarTone: .finished,
            expectedMenuBarCount: 1,
            expectedMenuBarLight: .finished
        )

        // Step H: Accept branch pending result -> Attention Queue empties; ambient drops to working.
        clock.advance(byMilliseconds: 2000)
        let branchSession = try XCTUnwrap(store.sessions.first { $0.id == "codex:branch-review" })
        let branchJump = await store.jumpSilently(to: branchSession)
        XCTAssertTrue(branchJump.didJump)
        assertAllSurfacesInSync(
            expectedSessionIDs: allFourIDs,
            expectedAttentionQueue: [],
            expectedCounts: (error: 0, waiting: 0, finished: 0, working: 2),
            expectedAmbient: .working,
            expectedMenuBarTone: .running,
            expectedMenuBarCount: 2,
            expectedMenuBarLight: .working
        )

        // Step I: Remove Antigravity session & idle primary -> ALL surfaces drop removed item & ambient steps down to idle.
        clock.advance(byMilliseconds: 2000)
        let primaryIdle = MonitorFixtureFactory.aggregate(
            id: "codex:primary-main",
            harness: TestHarnessFixtures.codex,
            state: .idle,
            reason: "initialized",
            cwd: projectPath,
            title: "Primary Codex Session",
            updatedAt: "2026-12-21T09:00:27Z"
        )
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T09:00:27Z",
            sessions: [primaryIdle, branchFinished, claudeError]
        ))
        assertAllSurfacesInSync(
            expectedSessionIDs: ["codex:primary-main", "codex:branch-review", "claude:triage-err"],
            expectedAttentionQueue: [],
            expectedCounts: (error: 0, waiting: 0, finished: 0, working: 0),
            expectedAmbient: .idle,
            expectedMenuBarTone: .idle,
            expectedMenuBarCount: 0,
            expectedMenuBarLight: nil
        )
        XCTAssertEqual(notifications.count, 4, "Resolution and removal steps must never emit extra notifications")
    }

    // MARK: - Test 3: Explicit Branch Isolation & Identity Rotation (Anchors + Read State Never Misroute)

    func testExplicitBranchIsolationAndIdentityRotation_anchorsAndReadStateNeverMisroute() async throws {
        let sandbox = try makeSandbox()
        let dbPath = sandbox.appendingPathComponent("statev2.sqlite").path
        try createIsolatedT3Database(at: dbPath, envRoot: sandbox)

        let mainAnchor = DeckAnchor(
            label: "MainShortcut",
            target: .session(sessionId: "codex:cx-main-v1", titleHint: "Main Thread"),
            indicatorKey: .numpad1
        )
        let forkAnchor = DeckAnchor(
            label: "ForkShortcut",
            target: .session(sessionId: "codex:cx-fork-v1", titleHint: "Fork Thread"),
            indicatorKey: .numpad2
        )

        let prefsURL = sandbox.appendingPathComponent("preferences.json")
        var initialPrefs = DeckPreferences(projects: [DeckProject(path: "/tmp/t3-workspace")])
        initialPrefs.anchors = [mainAnchor, forkAnchor]
        try PreferenceStore(url: prefsURL, writeMode: .synchronous).saveSynchronously(initialPrefs)

        let baseDate = try XCTUnwrap(DeckSession.parseISO8601("2026-12-30T12:00:00Z"))

        func makeStore(router: ControllableHostRouter, now: Date) -> DeckStore {
            let t3Host = T3HostAdapter(
                userdataDirectoryPath: sandbox.path,
                applicationDirectories: [],
                cliSearchPaths: [],
                system: NoopT3SystemBackend()
            )
            let store = DeckStore(
                t3Host: t3Host,
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: "/tmp/t3-workspace",
                hostResolver: HostResolver(t3Host: t3Host, nowProvider: { now }),
                hostRouter: router,
                readStateStore: FileSessionReadStateStore(preferencesURL: prefsURL)
            )
            store.reminderClock = ScenarioReminderClock(initialNow: now)
            return store
        }

        let router1 = ControllableHostRouter()
        let store1 = makeStore(router: router1, now: baseDate)
        let quickSwitcher1 = QuickSwitcherModel(store: store1)

        // 1. Fork subagent blocks while main thread is working -> ONLY fork becomes waiting_input; never leaks to main.
        let forkSubBlocker = MonitorPendingBlocker(
            blockerId: "blk-fork-sub",
            kind: "permission_approval",
            summary: "Approve fork subagent edit"
        )
        store1.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:01:00Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "codex:cx-main-v1",
                    harness: TestHarnessFixtures.codex,
                    state: .working,
                    cwd: "/tmp/t3-workspace",
                    title: "Main",
                    updatedAt: "2026-12-30T12:01:00Z"
                ),
                MonitorFixtureFactory.aggregate(
                    id: "codex:cx-fork-v1",
                    harness: TestHarnessFixtures.codex,
                    state: .working,
                    cwd: "/tmp/t3-workspace",
                    title: "Fork",
                    updatedAt: "2026-12-30T12:01:00Z"
                ),
                MonitorFixtureFactory.aggregate(
                    id: "codex:cx-sub-fork",
                    harness: TestHarnessFixtures.codex,
                    state: .waitingInput,
                    reason: "permission_approval",
                    cwd: "/tmp/t3-sub-fork",
                    title: "Fork Subagent",
                    updatedAt: "2026-12-30T12:01:00Z",
                    pendingBlockers: [forkSubBlocker]
                )
            ]
        ))

        XCTAssertEqual(Set(store1.sessions.map(\.id)), ["t3:t3-main", "t3:t3-fork"])
        let mainBefore = try XCTUnwrap(store1.sessions.first { $0.id == "t3:t3-main" })
        let forkBefore = try XCTUnwrap(store1.sessions.first { $0.id == "t3:t3-fork" })
        XCTAssertEqual(mainBefore.displayState, .working, "Fork subagent must NEVER leak back to origin main session")
        XCTAssertEqual(forkBefore.displayState, .waitingInput)
        XCTAssertEqual(forkBefore.branchLabel, "分支 · 来自 Main Thread")
        XCTAssertEqual(store1.attentionQueue.map(\.id), ["t3:t3-fork"])

        // 2. Both main and fork finish their turns; acknowledge ONLY main.
        store1.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:03:00Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "codex:cx-main-v1",
                    harness: TestHarnessFixtures.codex,
                    state: .finished,
                    reason: "turn_completed",
                    cwd: "/tmp/t3-workspace",
                    title: "Main",
                    updatedAt: "2026-12-30T12:03:00Z"
                ),
                MonitorFixtureFactory.aggregate(
                    id: "codex:cx-fork-v1",
                    harness: TestHarnessFixtures.codex,
                    state: .finished,
                    reason: "turn_completed",
                    cwd: "/tmp/t3-workspace",
                    title: "Fork",
                    updatedAt: "2026-12-30T12:03:00Z"
                )
            ]
        ))
        XCTAssertEqual(Set(store1.attentionQueue.map(\.id)), ["t3:t3-main", "t3:t3-fork"])
        store1.acknowledgeSession("t3:t3-main")
        store1.flushPersistence()
        XCTAssertEqual(store1.attentionQueue.map(\.id), ["t3:t3-fork"], "Acknowledging main must NOT clear fork")

        // 3. Rotate underlying provider session IDs on BOTH main (v1 -> v2 + ended AGY delegated subagent) and fork (v1 -> v2).
        //    First verify both Anchors survive rotation and point strictly to their own owning Session.
        let rotatedSnapshot = MonitorSnapshot(
            capturedAt: "2026-12-30T12:05:00Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "codex:cx-main-v2",
                    harness: TestHarnessFixtures.codex,
                    state: .finished,
                    reason: "turn_completed",
                    cwd: "/tmp/t3-workspace",
                    title: "Main",
                    updatedAt: "2026-12-30T12:05:00Z",
                    turnGeneration: 2
                ),
                MonitorFixtureFactory.aggregate(
                    id: "agy:agy-sub-main",
                    harness: TestHarnessFixtures.agy,
                    state: .finished,
                    lifecycle: .ended,
                    reason: "exited",
                    cwd: "/tmp/t3-sub-main",
                    title: "Main AGY Subagent",
                    updatedAt: "2026-12-30T12:04:00Z"
                ),
                MonitorFixtureFactory.aggregate(
                    id: "codex:cx-fork-v2",
                    harness: TestHarnessFixtures.codex,
                    state: .finished,
                    reason: "turn_completed",
                    cwd: "/tmp/t3-workspace",
                    title: "Fork",
                    updatedAt: "2026-12-30T12:05:00Z",
                    turnGeneration: 2
                )
            ]
        )
        store1.ingestSnapshot(rotatedSnapshot)

        // Anchors pinned to legacy v1 IDs MUST keep pointing strictly to their own Session after v1 -> v2 rotation.
        XCTAssertEqual(Set(store1.sessions.map(\.id)), ["t3:t3-main", "t3:t3-fork"])
        XCTAssertEqual(store1.primarySession(for: mainAnchor)?.id, "t3:t3-main")
        XCTAssertEqual(store1.primarySession(for: forkAnchor)?.id, "t3:t3-fork")
        let qsMain = try XCTUnwrap(quickSwitcher1.results.first { $0.id == "t3:t3-main" })
        let qsFork = try XCTUnwrap(quickSwitcher1.results.first { $0.id == "t3:t3-fork" })
        XCTAssertEqual(qsMain.matchingAnchors.map(\.label), ["MainShortcut"])
        XCTAssertEqual(qsFork.matchingAnchors.map(\.label), ["ForkShortcut"])

        // Old v1 read state on main must NOT silently clear the new v2 completion, nor touch fork.
        XCTAssertTrue(try XCTUnwrap(store1.sessions.first { $0.id == "t3:t3-main" }).hasUnseenFinished)
        XCTAssertTrue(try XCTUnwrap(store1.sessions.first { $0.id == "t3:t3-fork" }).hasUnseenFinished)

        // Activate ONLY mainAnchor -> jumps strictly to t3:t3-main and clears ONLY t3:t3-main's v2 read state.
        let mainActivate = await store1.activateAnchor(mainAnchor)
        XCTAssertEqual(mainActivate?.didJump, true)
        XCTAssertEqual(router1.jumpedSessionIDs, ["t3:t3-main"])
        XCTAssertEqual(store1.attentionQueue.map(\.id), ["t3:t3-fork"], "Activating mainAnchor must clear ONLY main, never fork")
        store1.flushPersistence()

        // 4. Restart DeckStore and ingest rotated v2 identities in reversed order ->
        //    main's read state & both Anchors survive cleanly; fork remains unread and Anchor-isolated.
        let router2 = ControllableHostRouter()
        let store2 = makeStore(router: router2, now: baseDate.addingTimeInterval(420))
        store2.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-30T12:07:00Z",
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: "codex:cx-fork-v2",
                    harness: TestHarnessFixtures.codex,
                    state: .finished,
                    reason: "turn_completed",
                    cwd: "/tmp/t3-workspace",
                    title: "Fork",
                    updatedAt: "2026-12-30T12:05:00Z",
                    turnGeneration: 2
                ),
                MonitorFixtureFactory.aggregate(
                    id: "codex:cx-main-v2",
                    harness: TestHarnessFixtures.codex,
                    state: .finished,
                    reason: "turn_completed",
                    cwd: "/tmp/t3-workspace",
                    title: "Main",
                    updatedAt: "2026-12-30T12:05:00Z",
                    turnGeneration: 2
                )
            ]
        ))

        let restartedMain = try XCTUnwrap(store2.sessions.first { $0.id == "t3:t3-main" })
        let restartedFork = try XCTUnwrap(store2.sessions.first { $0.id == "t3:t3-fork" })
        XCTAssertFalse(restartedMain.hasUnseenFinished, "Main read state must survive identity rotation and restart")
        XCTAssertTrue(restartedFork.hasUnseenFinished, "Fork unread state must NEVER be cleared by main acknowledgement across rotation/restart")
        XCTAssertEqual(store2.attentionQueue.map(\.id), ["t3:t3-fork"])
        XCTAssertEqual(store2.primarySession(for: mainAnchor)?.id, "t3:t3-main")
        XCTAssertEqual(store2.primarySession(for: forkAnchor)?.id, "t3:t3-fork")

        let forkActivate = await store2.activateAnchor(forkAnchor)
        XCTAssertEqual(forkActivate?.didJump, true)
        XCTAssertEqual(router2.jumpedSessionIDs, ["t3:t3-fork"])
        XCTAssertEqual(store2.attentionQueue.map(\.id), [])
    }

    // MARK: - Test 4: Reordered Snapshots, Duplicate Snapshots & Storage Restart Idempotency

    func testReorderedSnapshotsDuplicateSnapshotsAndStorageRestart_zeroDuplicateRemindersOrCrossSessionClearing() async throws {
        let sandbox = try makeSandbox()
        let prefsURL = sandbox.appendingPathComponent("preferences.json")
        let projectPath = "/Users/dev/agent-deck"
        let project = DeckProject(path: projectPath)
        let baseDate = try XCTUnwrap(DeckSession.parseISO8601("2026-12-21T09:00:00.000Z"))

        var prefs = DeckPreferences(projects: [project])
        prefs.menuBarLightEnabled = true
        prefs.ambientEnabled = true
        prefs.nativeAmbient = true
        try PreferenceStore(url: prefsURL, writeMode: .synchronous).saveSynchronously(prefs)

        let hosts: [String: DeckHost] = [
            "codex:primary-main": .codexDesktop(nativeSessionId: "primary-main", workspacePath: projectPath),
            "codex:branch-review": .codexDesktop(nativeSessionId: "branch-review", workspacePath: projectPath),
            "claude:triage-err": .kitty(windowId: "win-11", listenOn: nil),
            "agy:background-build": .tmux(paneId: "%42", socketPath: nil, outerAppBundleId: nil)
        ]

        func makeIsolatedPersistedStore(now: Date) -> (DeckStore, ControllableHostRouter, PopoverInteractionModel, QuickSwitcherModel, RecordingAmbientDisplaySurface) {
            let router = ControllableHostRouter()
            let resolver = ScenarioHostResolver(
                hostsBySessionID: hosts,
                persistentHostSessionIDs: ["codex:primary-main", "codex:branch-review"]
            )
            let store = DeckStore(
                t3Host: .noop(availability: .available()),
                persistence: PreferenceStore(url: prefsURL, writeMode: .synchronous),
                defaultProject: projectPath,
                hostResolver: resolver,
                hostRouter: router,
                readStateStore: FileSessionReadStateStore(preferencesURL: prefsURL)
            )
            store.reminderClock = ScenarioReminderClock(initialNow: now)
            let popover = PopoverInteractionModel()
            store.registerSurface(popover)
            let qs = QuickSwitcherModel(store: store)
            let ambient = RecordingAmbientDisplaySurface()
            store.registerSurface(ambient)
            return (store, router, popover, qs, ambient)
        }

        let (store1, _, popover1, qs1, ambient1) = makeIsolatedPersistedStore(now: baseDate)
        var notifications1 = 0
        store1.didTransition = { _ in notifications1 += 1 }

        // Initial working snapshot
        let initSessions = [
            MonitorFixtureFactory.aggregate(id: "codex:primary-main", harness: TestHarnessFixtures.codex, state: .working, cwd: projectPath, title: "Primary", updatedAt: "2026-12-21T09:00:01Z"),
            MonitorFixtureFactory.aggregate(id: "codex:branch-review", harness: TestHarnessFixtures.codex, state: .working, cwd: projectPath, title: "Branch", updatedAt: "2026-12-21T09:00:01Z"),
            MonitorFixtureFactory.aggregate(id: "claude:triage-err", harness: TestHarnessFixtures.claude, state: .working, cwd: projectPath, title: "Claude", updatedAt: "2026-12-21T09:00:01Z"),
            MonitorFixtureFactory.aggregate(id: "agy:background-build", harness: TestHarnessFixtures.agy, state: .working, cwd: projectPath, title: "AGY", updatedAt: "2026-12-21T09:00:01Z")
        ]
        store1.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-21T09:00:01Z", sessions: initSessions))
        XCTAssertEqual(notifications1, 0)

        // Transition to mixed states
        let primaryWaiting = MonitorFixtureFactory.aggregate(
            id: "codex:primary-main",
            harness: TestHarnessFixtures.codex,
            state: .waitingInput,
            reason: "permission_approval",
            cwd: projectPath,
            title: "Primary",
            updatedAt: "2026-12-21T09:00:10Z",
            pendingBlockers: [MonitorPendingBlocker(blockerId: "blk-1", kind: "permission_approval", summary: "Approve run")]
        )
        let branchFinished = MonitorFixtureFactory.aggregate(
            id: "codex:branch-review",
            harness: TestHarnessFixtures.codex,
            state: .finished,
            reason: "turn_completed",
            cwd: projectPath,
            title: "Branch",
            updatedAt: "2026-12-21T09:00:10Z"
        )
        let claudeError = MonitorFixtureFactory.aggregate(
            id: "claude:triage-err",
            harness: TestHarnessFixtures.claude,
            state: .error,
            reason: "runtime_error",
            cwd: projectPath,
            title: "Claude",
            updatedAt: "2026-12-21T09:00:10Z",
            errorMessage: "Lint failed"
        )
        let agyWorking = MonitorFixtureFactory.aggregate(
            id: "agy:background-build",
            harness: TestHarnessFixtures.agy,
            state: .working,
            reason: "running",
            cwd: projectPath,
            title: "AGY",
            updatedAt: "2026-12-21T09:00:10Z"
        )

        let canonicalOrder = [primaryWaiting, branchFinished, claudeError, agyWorking]
        store1.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-21T09:00:10Z", sessions: canonicalOrder))
        XCTAssertEqual(notifications1, 3)
        XCTAssertEqual(store1.attentionQueue.map(\.id), ["codex:primary-main", "claude:triage-err", "codex:branch-review"])
        XCTAssertEqual(ambient1.latestMacroState, .error)

        // Reorder snapshot arrival (reversed & permuted) + duplicate identical snapshots -> ZERO duplicate reminders!
        let reversedOrder = [agyWorking, claudeError, branchFinished, primaryWaiting]
        let permutedOrder = [branchFinished, agyWorking, primaryWaiting, claudeError]
        store1.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-21T09:00:10Z", sessions: canonicalOrder))
        store1.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-21T09:00:11Z", sessions: reversedOrder))
        store1.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-21T09:00:12Z", sessions: permutedOrder))
        store1.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-21T09:00:12Z", sessions: permutedOrder))

        XCTAssertEqual(notifications1, 3, "Duplicate and reordered snapshots must produce ZERO duplicate reminders")
        XCTAssertEqual(store1.attentionQueue.map(\.id), ["codex:primary-main", "claude:triage-err", "codex:branch-review"])
        XCTAssertEqual(popover1.snapshot.attentionQueue.map(\.id), ["codex:primary-main", "claude:triage-err", "codex:branch-review"])
        XCTAssertEqual(qs1.results.count, 4)
        XCTAssertEqual(ambient1.latestMacroState, .error)

        // Acknowledge ONLY Claude error, flush persistence, then simulate full app restart.
        let claudeTarget = try XCTUnwrap(store1.sessions.first { $0.id == "claude:triage-err" })
        let ackOutcome = await store1.jumpSilently(to: claudeTarget)
        XCTAssertTrue(ackOutcome.didJump)
        store1.flushPersistence()

        // Restart: fresh DeckStore + fresh Display Surfaces reading the same persisted read-state store.
        let (store2, _, popover2, qs2, ambient2) = makeIsolatedPersistedStore(now: baseDate.addingTimeInterval(20))
        var notifications2 = 0
        store2.didTransition = { _ in notifications2 += 1 }

        // Deliver snapshots in reordered + duplicate sequence on restarted store.
        store2.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-21T09:00:20Z", sessions: reversedOrder))
        store2.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-21T09:00:20Z", sessions: reversedOrder))
        store2.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-21T09:00:21Z", sessions: canonicalOrder))

        XCTAssertEqual(notifications2, 0, "Restart + reordered + duplicate snapshots must emit ZERO duplicate reminders")
        XCTAssertEqual(store2.attentionQueue.map(\.id), ["codex:primary-main", "codex:branch-review"])
        XCTAssertEqual(store2.dashboardSurface.attentionItems.map(\.id), ["codex:primary-main", "codex:branch-review"])
        XCTAssertEqual(popover2.snapshot.attentionQueue.map(\.id), ["codex:primary-main", "codex:branch-review"])
        XCTAssertEqual(qs2.results.count, 4)
        XCTAssertEqual(store2.errorCount, 0, "Acknowledged Claude error must stay acknowledged across restart")
        XCTAssertEqual(store2.pendingCount, 1)
        XCTAssertEqual(store2.finishedCount, 1, "Unacknowledged branch finished must NOT be cleared by Claude acknowledgement")
        XCTAssertEqual(store2.runningCount, 1)
        XCTAssertEqual(ambient2.latestMacroState, .waitingInput, "Ambient priority must reflect remaining waiting_input after restart")
        XCTAssertEqual(ambient2.lastRenderedActiveState, .waitingInput)
    }

    // MARK: - Private Builders (Isolated Temp Fixtures Only)

    private func makeSandbox() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-ticket90-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeInstance(
        id: String,
        sessionId: String,
        harness: DeckHarness,
        state: DeckState,
        reason: String,
        lifecycle: MonitorLifecycle = .alive,
        updatedAt: String,
        parentInstanceId: String? = nil,
        role: String? = nil,
        forkedFrom: String? = nil,
        blockers: [MonitorPendingBlocker] = [],
        title: String? = nil,
        cwd: String = "/Users/dev/agent-deck"
    ) -> MonitorInstanceState {
        MonitorInstanceState(
            instanceId: id,
            sessionId: sessionId,
            harness: harness,
            primaryState: state,
            reason: reason,
            lifecycle: lifecycle,
            stateSince: updatedAt,
            lastSeenAt: updatedAt,
            turnGeneration: 1,
            pendingBlockers: blockers,
            parentInstanceId: parentInstanceId,
            role: role,
            forkedFrom: forkedFrom,
            metadata: MonitorInstanceMetadata(cwd: cwd, workspaceRoot: cwd, title: title)
        )
    }

    private func makeCompositeAggregate(
        sessionId: String,
        harness: DeckHarness,
        rootState: DeckState,
        rootReason: String,
        cwd: String,
        title: String,
        updatedAt: String,
        forkedFrom: String? = nil,
        rootRole: String? = nil,
        rootBlockers: [MonitorPendingBlocker] = [],
        subagents: [MonitorInstanceState]
    ) -> MonitorSessionAggregate {
        let root = makeInstance(
            id: sessionId,
            sessionId: sessionId,
            harness: harness,
            state: rootState,
            reason: rootReason,
            updatedAt: updatedAt,
            role: rootRole,
            forkedFrom: forkedFrom,
            blockers: rootBlockers,
            title: title,
            cwd: cwd
        )
        let all = [root] + subagents
        let alive = all.filter { $0.lifecycle == .alive }
        var counts = MonitorStateCounts.zero
        for inst in alive {
            switch inst.primaryState {
            case .idle: counts.idle += 1
            case .working: counts.working += 1
            case .waitingInput: counts.waitingInput += 1
            case .finished: counts.finished += 1
            case .error: counts.error += 1
            case .stale: counts.stale += 1
            }
        }
        let aggregatedState: DeckState = {
            if counts.waitingInput > 0 { return .waitingInput }
            if counts.working > 0 { return .working }
            if counts.error > 0 { return .error }
            if counts.stale > 0 { return .stale }
            return rootState
        }()
        let attentionInstances = alive
            .filter { $0.primaryState == .waitingInput || $0.primaryState == .error || $0.primaryState == .stale }
            .map(\.instanceId)

        return MonitorSessionAggregate(
            sessionId: sessionId,
            harness: harness,
            rootInstanceId: sessionId,
            aggregatedState: aggregatedState,
            rootState: rootState,
            rootReason: rootReason,
            hasDegradedNodes: counts.error > 0 || counts.stale > 0,
            countsByState: counts,
            attentionInstances: attentionInstances,
            archived: false,
            updatedAt: updatedAt,
            instances: all
        )
    }

    private func createIsolatedT3Database(at path: String, envRoot: URL) throws {
        try "env-ticket90".write(
            to: envRoot.appendingPathComponent("environment-id"),
            atomically: true,
            encoding: .utf8
        )
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE projection_projects (
            project_id TEXT PRIMARY KEY,
            title TEXT,
            workspace_root TEXT NOT NULL,
            archived_at TEXT,
            deleted_at TEXT,
            updated_at TEXT
        );
        CREATE TABLE orchestration_v2_projection_threads (
            thread_id TEXT PRIMARY KEY,
            project_id TEXT,
            title TEXT,
            active_provider_thread_id TEXT,
            archived_at TEXT,
            deleted_at TEXT,
            updated_at TEXT,
            payload_json TEXT
        );
        CREATE TABLE orchestration_v2_projection_provider_threads (
            provider_thread_id TEXT PRIMARY KEY,
            thread_id TEXT NOT NULL,
            provider_session_id TEXT,
            driver TEXT,
            last_run_ordinal INTEGER,
            updated_at TEXT,
            payload_json TEXT
        );
        INSERT INTO projection_projects VALUES
            ('proj-main', 'AgentDeck', '/tmp/t3-workspace', NULL, NULL, '2026-12-30T12:00:00Z');
        INSERT INTO orchestration_v2_projection_threads VALUES
            ('t3-main', 'proj-main', 'Main Thread', 'pt-main-v2', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":null,"relationshipToParent":null,"rootThreadId":"t3-main"}}'),
            ('t3-fork', 'proj-main', 'Fork Thread', 'pt-fork-v2', NULL, NULL, '2026-12-30T12:00:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"fork","rootThreadId":"t3-main"}}'),
            ('thread:sub:main', 'proj-main', 'Main AGY Subagent', 'pt-sub-main', NULL, NULL, '2026-12-30T12:01:00Z',
             '{"lineage":{"parentThreadId":"t3-main","relationshipToParent":"subagent","rootThreadId":"t3-main"},"worktreePath":"/tmp/t3-sub-main"}'),
            ('thread:sub:fork', 'proj-main', 'Fork Codex Subagent', 'pt-sub-fork', NULL, NULL, '2026-12-30T12:01:00Z',
             '{"lineage":{"parentThreadId":"t3-fork","relationshipToParent":"subagent","rootThreadId":"t3-main"},"worktreePath":"/tmp/t3-sub-fork"}');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('pt-main-v1', 't3-main', 'cx-main-v1', 'codex', 1, '2026-12-30T12:00:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-v1"}}'),
            ('pt-main-v2', 't3-main', 'cx-main-v2', 'codex', 2, '2026-12-30T12:05:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-main-v2"}}'),
            ('pt-fork-v1', 't3-fork', 'cx-fork-v1', 'codex', 1, '2026-12-30T12:00:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-fork-v1"}}'),
            ('pt-fork-v2', 't3-fork', 'cx-fork-v2', 'codex', 2, '2026-12-30T12:05:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-fork-v2"}}'),
            ('pt-sub-main', 'thread:sub:main', 'agy-sub-main', 'antigravity', 1, '2026-12-30T12:01:00Z',
             '{"nativeThreadRef":{"driver":"antigravity","nativeId":"agy-sub-main"}}'),
            ('pt-sub-fork', 'thread:sub:fork', 'cx-sub-fork', 'codex', 1, '2026-12-30T12:01:00Z',
             '{"nativeThreadRef":{"driver":"codex","nativeId":"cx-sub-fork"}}');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }
}
