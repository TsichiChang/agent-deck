@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
import Foundation
import XCTest

@MainActor
final class CancelAndRetentionScenarioTests: XCTestCase {
    private static let baseDate = DeckSession.parseISO8601("2026-12-21T07:00:00.000Z")!
    private static let twentyFourHoursMs = 24 * 60 * 60 * 1000
    private static let codex = DeckHarness(rawValue: "codex")!
    private static let claude = DeckHarness(rawValue: "claude")!

    private func makeTempDir(prefix: String = "agentdeck-cancel-retention") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private func aggregate(
        id: String,
        harness: DeckHarness = CancelAndRetentionScenarioTests.codex,
        state: DeckState,
        lifecycle: MonitorLifecycle = .alive,
        reason: String,
        updatedAt: Date,
        turnGeneration: Int = 1,
        errorMessage: String? = nil
    ) -> MonitorSessionAggregate {
        let stamp = iso(updatedAt)
        var counts = MonitorStateCounts.zero
        switch state {
        case .idle: counts.idle = 1
        case .working: counts.working = 1
        case .waitingInput: counts.waitingInput = 1
        case .finished: counts.finished = 1
        case .error: counts.error = 1
        case .stale: counts.stale = 1
        }
        let instance = MonitorInstanceState(
            instanceId: id,
            sessionId: id,
            harness: harness,
            primaryState: state,
            reason: reason,
            lifecycle: lifecycle,
            stateSince: stamp,
            lastSeenAt: stamp,
            turnGeneration: turnGeneration,
            pendingBlockers: [],
            metadata: MonitorInstanceMetadata(
                cwd: "/Users/dev/agent-deck",
                workspaceRoot: "/Users/dev/agent-deck",
                title: "Session \(id)"
            ),
            errorMessage: errorMessage
        )
        return MonitorSessionAggregate(
            sessionId: id,
            harness: harness,
            rootInstanceId: id,
            aggregatedState: state,
            rootState: state,
            rootReason: reason,
            hasDegradedNodes: state == .error || state == .stale,
            countsByState: counts,
            attentionInstances: (state == .waitingInput || state == .error || state == .stale) ? [id] : [],
            archived: false,
            updatedAt: stamp,
            instances: [instance]
        )
    }

    private func makeStore(
        clock: ScenarioReminderClock,
        readStateStore: any SessionReadStateStoring,
        hostResolver: any SessionHostResolving,
        router: ControllableHostRouter = ControllableHostRouter()
    ) -> DeckStore {
        let prefs = DeckPreferences(projects: [DeckProject(path: "/Users/dev/agent-deck")])
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: prefs),
            defaultProject: "/Users/dev/agent-deck",
            hostResolver: hostResolver,
            hostRouter: router,
            readStateStore: readStateStore
        )
        store.reminderClock = clock
        return store
    }

    private func makeHosts(
        _ map: [String: DeckHost],
        persistentIDs: Set<String> = []
    ) -> ScenarioHostResolver {
        ScenarioHostResolver(hostsBySessionID: map, persistentHostSessionIDs: persistentIDs)
    }

    // MARK: - 1. Shared JSON Scenario Replay (Node MonitorCore + Swift DeckStore)

    func testScenario_cancelObservationLossRetention() async throws {
        let first = try await ScenarioReplayEngine.replay(scenarioID: "cancel-observation-loss-retention")
        XCTAssertEqual(first.scenarioID, "cancel-observation-loss-retention")
        XCTAssertEqual(first.failures, [], first.failureSummary)
        XCTAssertTrue(first.verifiedCheckLocations.contains("protocol_reduction"))
        XCTAssertTrue(first.verifiedCheckLocations.contains("host_action"))
        XCTAssertEqual(first.notificationCountTotal, 4)

        // Determinism check across repeated runs
        let second = try await ScenarioReplayEngine.replay(scenarioID: "cancel-observation-loss-retention")
        XCTAssertEqual(second.failures, [], second.failureSummary)
        XCTAssertEqual(first.stepTraces, second.stepTraces)
        XCTAssertEqual(first.notificationCountTotal, second.notificationCountTotal)
    }

    // MARK: - 2. Explicit Cancel Produces No Completion Reminder & Is Never Retained

    func testExplicitCancelProducesNoCompletionAlertAndIsNeverRetained() throws {
        let tempDir = try makeTempDir()
        let readStore = FileSessionReadStateStore(preferencesURL: tempDir.appendingPathComponent("prefs.json"))
        let clock = ScenarioReminderClock(initialNow: Self.baseDate)
        let hosts = makeHosts(
            [
                "codex:cancel-interrupt": .codexDesktop(nativeSessionId: "cancel-interrupt", workspacePath: "/Users/dev/agent-deck"),
                "claude:cancel-ended": .vscode(workspacePath: "/Users/dev/agent-deck"),
            ],
            persistentIDs: ["codex:cancel-interrupt", "claude:cancel-ended"]
        )
        let store = makeStore(clock: clock, readStateStore: readStore, hostResolver: hosts)

        var notifications: [String] = []
        store.didTransition = { notifications.append($0.id) }

        // Start working
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                aggregate(id: "codex:cancel-interrupt", harness: Self.codex, state: .working, reason: "running", updatedAt: clock.now),
                aggregate(id: "claude:cancel-ended", harness: Self.claude, state: .working, reason: "running", updatedAt: clock.now),
            ]
        ))

        // Explicit cancel: user_interrupted (idle/alive) + cancelled (finished/ended)
        clock.advance(byMilliseconds: 5_000)
        let cancelledAt = clock.now
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                aggregate(id: "codex:cancel-interrupt", harness: Self.codex, state: .idle, lifecycle: .alive, reason: "user_interrupted", updatedAt: cancelledAt),
                aggregate(id: "claude:cancel-ended", harness: Self.claude, state: .finished, lifecycle: .ended, reason: "cancelled", updatedAt: cancelledAt),
            ]
        ))

        XCTAssertTrue(notifications.isEmpty, "Explicit cancellation must never trigger a completion notification")
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        for id in ["codex:cancel-interrupt", "claude:cancel-ended"] {
            let session = try XCTUnwrap(store.sessions.first(where: { $0.id == id }))
            XCTAssertTrue(session.isCancelled, "\(id) should be flagged as cancelled")
            XCTAssertEqual(session.displayStateTitle, "已取消")
            XCTAssertFalse(session.hasUnseenFinished)
            XCTAssertNotEqual(session.displayState, .finished)
        }

        // Subsequent observation loss while still listed must keep 已取消 (not 待验收, not 状态未知)
        clock.advance(byMilliseconds: 10_000)
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                aggregate(id: "codex:cancel-interrupt", harness: Self.codex, state: .stale, lifecycle: .alive, reason: "process_lost", updatedAt: clock.now),
                aggregate(id: "claude:cancel-ended", harness: Self.claude, state: .finished, lifecycle: .ended, reason: "exited", updatedAt: clock.now),
            ]
        ))
        for id in ["codex:cancel-interrupt", "claude:cancel-ended"] {
            let session = try XCTUnwrap(store.sessions.first(where: { $0.id == id }))
            XCTAssertEqual(session.displayStateTitle, "已取消")
            XCTAssertFalse(session.hasUnseenFinished)
        }
        XCTAssertTrue(notifications.isEmpty)
        XCTAssertTrue(store.attentionQueue.isEmpty)

        // Leave live list -> canceled sessions are NEVER retained
        clock.advance(byMilliseconds: 60_000)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: []))
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        store.flushPersistence()

        // Restart store -> canceled sessions are NEVER falsely restored
        let restarted = makeStore(clock: clock, readStateStore: readStore, hostResolver: hosts)
        restarted.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: []))
        XCTAssertTrue(restarted.sessions.isEmpty)
        XCTAssertTrue(restarted.attentionQueue.isEmpty)
    }

    // MARK: - 3. Observation Loss Displays Unknown Without Result Evidence & Preserves Confirmed Results

    func testObservationLossWithoutResultDisplaysUnknownAndPreservesConfirmedResults() throws {
        let tempDir = try makeTempDir()
        let readStore = FileSessionReadStateStore(preferencesURL: tempDir.appendingPathComponent("prefs.json"))
        let clock = ScenarioReminderClock(initialNow: Self.baseDate)
        let hosts = makeHosts(
            [
                "codex:lost-disconnect": .codexDesktop(nativeSessionId: "lost-disconnect", workspacePath: "/Users/dev/agent-deck"),
                "codex:lost-exited": .codexDesktop(nativeSessionId: "lost-exited", workspacePath: "/Users/dev/agent-deck"),
                "codex:turn2-lost": .codexDesktop(nativeSessionId: "turn2-lost", workspacePath: "/Users/dev/agent-deck"),
                "codex:confirmed-done": .codexDesktop(nativeSessionId: "confirmed-done", workspacePath: "/Users/dev/agent-deck"),
                "claude:confirmed-err": .vscode(workspacePath: "/Users/dev/agent-deck"),
            ],
            persistentIDs: ["codex:lost-disconnect", "codex:lost-exited", "codex:turn2-lost", "codex:confirmed-done", "claude:confirmed-err"]
        )
        let store = makeStore(clock: clock, readStateStore: readStore, hostResolver: hosts)

        var notifications: [String] = []
        store.didTransition = { notifications.append($0.id) }

        // Turn 1 working for all 5 sessions
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                aggregate(id: "codex:lost-disconnect", state: .working, reason: "running", updatedAt: clock.now, turnGeneration: 1),
                aggregate(id: "codex:lost-exited", state: .working, reason: "running", updatedAt: clock.now, turnGeneration: 1),
                aggregate(id: "codex:turn2-lost", state: .working, reason: "running", updatedAt: clock.now, turnGeneration: 1),
                aggregate(id: "codex:confirmed-done", state: .working, reason: "running", updatedAt: clock.now, turnGeneration: 1),
                aggregate(id: "claude:confirmed-err", harness: Self.claude, state: .working, reason: "running", updatedAt: clock.now, turnGeneration: 1),
            ]
        ))

        // T+10s: confirmed-done completes, confirmed-err fails, turn2-lost completes Turn 1
        clock.advance(byMilliseconds: 10_000)
        let resultTime = clock.now
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                aggregate(id: "codex:lost-disconnect", state: .working, reason: "running", updatedAt: clock.now, turnGeneration: 1),
                aggregate(id: "codex:lost-exited", state: .working, reason: "running", updatedAt: clock.now, turnGeneration: 1),
                aggregate(id: "codex:turn2-lost", state: .finished, reason: "turn_completed", updatedAt: resultTime, turnGeneration: 1),
                aggregate(id: "codex:confirmed-done", state: .finished, reason: "turn_completed", updatedAt: resultTime, turnGeneration: 1),
                aggregate(id: "claude:confirmed-err", harness: Self.claude, state: .error, reason: "runtime_error", updatedAt: resultTime, turnGeneration: 1, errorMessage: "Build crashed"),
            ]
        ))
        XCTAssertEqual(notifications.count, 3)

        // T+20s: turn2-lost starts Turn 2 (retiring Turn 1's completion!)
        clock.advance(byMilliseconds: 10_000)
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                aggregate(id: "codex:lost-disconnect", state: .working, reason: "running", updatedAt: clock.now, turnGeneration: 1),
                aggregate(id: "codex:lost-exited", state: .working, reason: "running", updatedAt: clock.now, turnGeneration: 1),
                aggregate(id: "codex:turn2-lost", state: .working, reason: "running", updatedAt: clock.now, turnGeneration: 2),
                aggregate(id: "codex:confirmed-done", state: .finished, reason: "turn_completed", updatedAt: resultTime, turnGeneration: 1),
                aggregate(id: "claude:confirmed-err", harness: Self.claude, state: .error, reason: "runtime_error", updatedAt: resultTime, turnGeneration: 1, errorMessage: "Build crashed"),
            ]
        ))

        // T+30s: ALL 5 lose observation (adapter_disconnected, exited, process_lost)
        clock.advance(byMilliseconds: 10_000)
        let lossTime = clock.now
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                aggregate(id: "codex:lost-disconnect", state: .stale, reason: "adapter_disconnected", updatedAt: lossTime, turnGeneration: 1),
                aggregate(id: "codex:lost-exited", state: .finished, lifecycle: .ended, reason: "exited", updatedAt: lossTime, turnGeneration: 1),
                aggregate(id: "codex:turn2-lost", state: .stale, reason: "process_lost", updatedAt: lossTime, turnGeneration: 2),
                aggregate(id: "codex:confirmed-done", state: .stale, reason: "process_lost", updatedAt: lossTime, turnGeneration: 1),
                aggregate(id: "claude:confirmed-err", harness: Self.claude, state: .stale, reason: "adapter_disconnected", updatedAt: lossTime, turnGeneration: 1),
            ]
        ))

        // Sessions without current-turn result evidence MUST display 状态未知 (never finished or canceled!)
        for unknownID in ["codex:lost-disconnect", "codex:lost-exited", "codex:turn2-lost"] {
            let session = try XCTUnwrap(store.sessions.first(where: { $0.id == unknownID }))
            XCTAssertEqual(session.displayState, .stale, "\(unknownID) must display .stale (状态未知)")
            XCTAssertEqual(session.displayStateTitle, "状态未知", "\(unknownID) title must be 状态未知")
            XCTAssertFalse(session.isCancelled, "\(unknownID) must never be inferred as canceled")
            XCTAssertFalse(session.hasUnseenFinished, "\(unknownID) must never be inferred as finished")
            XCTAssertNil(session.confirmedResult, "\(unknownID) must have no confirmedResult")
        }

        // Confirmed results MUST NOT be overwritten by observation loss and keep original timestamps
        let confirmedDone = try XCTUnwrap(store.sessions.first(where: { $0.id == "codex:confirmed-done" }))
        XCTAssertEqual(confirmedDone.displayState, .finished)
        XCTAssertTrue(confirmedDone.hasUnseenFinished)
        XCTAssertEqual(confirmedDone.confirmedResult?.stateSince, iso(resultTime))

        let confirmedErr = try XCTUnwrap(store.sessions.first(where: { $0.id == "claude:confirmed-err" }))
        XCTAssertEqual(confirmedErr.displayState, .error)
        XCTAssertTrue(confirmedErr.hasUnseenError)
        XCTAssertEqual(confirmedErr.confirmedResult?.stateSince, iso(resultTime))

        // ZERO duplicate notifications from observation loss
        XCTAssertEqual(notifications.count, 3)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["claude:confirmed-err", "codex:confirmed-done"])
    }

    // MARK: - 4. Selective Retention & Accepting/Reading Removes Reminder Without False Restoration

    func testOnlyPendingAcceptanceAndUnreadErrorRetainedAfterLeavingLiveListAndAcceptRemovesReminder() throws {
        let tempDir = try makeTempDir()
        let readStore = FileSessionReadStateStore(preferencesURL: tempDir.appendingPathComponent("prefs.json"))
        let clock = ScenarioReminderClock(initialNow: Self.baseDate)
        let hosts = makeHosts(
            [
                "codex:pending": .codexDesktop(nativeSessionId: "pending", workspacePath: "/Users/dev/agent-deck"),
                "codex:accepted": .codexDesktop(nativeSessionId: "accepted", workspacePath: "/Users/dev/agent-deck"),
                "claude:unread-err": .vscode(workspacePath: "/Users/dev/agent-deck"),
                "claude:read-err": .vscode(workspacePath: "/Users/dev/agent-deck"),
                "codex:cancelled": .codexDesktop(nativeSessionId: "cancelled", workspacePath: "/Users/dev/agent-deck"),
                "codex:unknown": .codexDesktop(nativeSessionId: "unknown", workspacePath: "/Users/dev/agent-deck"),
            ],
            persistentIDs: ["codex:pending", "codex:accepted", "codex:cancelled", "codex:unknown"]
        )
        let store = makeStore(clock: clock, readStateStore: readStore, hostResolver: hosts)

        // All 6 start working
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                aggregate(id: "codex:pending", state: .working, reason: "running", updatedAt: clock.now),
                aggregate(id: "codex:accepted", state: .working, reason: "running", updatedAt: clock.now),
                aggregate(id: "claude:unread-err", harness: Self.claude, state: .working, reason: "running", updatedAt: clock.now),
                aggregate(id: "claude:read-err", harness: Self.claude, state: .working, reason: "running", updatedAt: clock.now),
                aggregate(id: "codex:cancelled", state: .working, reason: "running", updatedAt: clock.now),
                aggregate(id: "codex:unknown", state: .working, reason: "running", updatedAt: clock.now),
            ]
        ))

        // Transition each to its distinct ADR-0008 state
        clock.advance(byMilliseconds: 10_000)
        let resultAt = clock.now
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                aggregate(id: "codex:pending", state: .finished, reason: "turn_completed", updatedAt: resultAt),
                aggregate(id: "codex:accepted", state: .finished, reason: "turn_completed", updatedAt: resultAt),
                aggregate(id: "claude:unread-err", harness: Self.claude, state: .error, reason: "runtime_error", updatedAt: resultAt),
                aggregate(id: "claude:read-err", harness: Self.claude, state: .error, reason: "runtime_error", updatedAt: resultAt),
                aggregate(id: "codex:cancelled", state: .idle, reason: "user_interrupted", updatedAt: resultAt),
                aggregate(id: "codex:unknown", state: .stale, reason: "process_lost", updatedAt: resultAt),
            ]
        ))

        // Acknowledge accepted & read-err while still live
        store.acknowledgeSession("codex:accepted")
        store.acknowledgeSession("claude:read-err")

        // All 6 leave the live list
        clock.advance(byMilliseconds: 60_000)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: []))

        // ONLY pending acceptance and unread error are retained independently
        XCTAssertEqual(Set(store.sessions.map(\.id)), Set(["codex:pending", "claude:unread-err"]))
        XCTAssertEqual(store.attentionQueue.map(\.id), ["claude:unread-err", "codex:pending"])
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.errorCount, 1)

        for retained in store.sessions {
            XCTAssertTrue(retained.isRetainedReminder)
            XCTAssertFalse(retained.isMonitoringAvailable)
            XCTAssertFalse(store.canSendHostAction(to: retained))
        }

        // Accepting retained 待验收 removes its reminder & card immediately
        store.acknowledgeSession("codex:pending")
        XCTAssertEqual(store.sessions.map(\.id), ["claude:unread-err"])
        XCTAssertEqual(store.attentionQueue.map(\.id), ["claude:unread-err"])
        XCTAssertEqual(store.finishedCount, 0)

        // Marking retained 未读异常 as read removes its reminder & card immediately
        store.acknowledgeSession("claude:unread-err")
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(store.errorCount, 0)

        // Subsequent empty snapshots and store restart MUST NEVER restore any of the 6 states
        clock.advance(byMilliseconds: 10_000)
        store.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: []))
        XCTAssertTrue(store.sessions.isEmpty)
        store.flushPersistence()

        let restarted = makeStore(clock: clock, readStateStore: readStore, hostResolver: hosts)
        restarted.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: []))
        XCTAssertTrue(restarted.sessions.isEmpty)
        XCTAssertTrue(restarted.attentionQueue.isEmpty)
    }

    // MARK: - 5. 24h TTL Exact Millisecond Boundary & Zero-Snapshot Timer Cleanup

    func testTwentyFourHourTTLMeasuredFromOriginalResultWithExactMillisecondBoundaryAndNoNewSnapshots() throws {
        let tempDir = try makeTempDir()
        let readStore = FileSessionReadStateStore(preferencesURL: tempDir.appendingPathComponent("prefs.json"))
        let clock = ScenarioReminderClock(initialNow: Self.baseDate)
        let hosts = makeHosts(
            [
                "codex:online": .codexDesktop(nativeSessionId: "online", workspacePath: "/Users/dev/agent-deck"),
                "codex:done-t10s": .codexDesktop(nativeSessionId: "done-t10s", workspacePath: "/Users/dev/agent-deck"),
                "claude:err-t15s": .vscode(workspacePath: "/Users/dev/agent-deck"),
            ],
            persistentIDs: ["codex:online", "codex:done-t10s"]
        )
        let store = makeStore(clock: clock, readStateStore: readStore, hostResolver: hosts)

        // T+0s: initialize online session + two working sessions
        let onlineRow = aggregate(id: "codex:online", state: .working, reason: "running", updatedAt: clock.now)
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                onlineRow,
                aggregate(id: "codex:done-t10s", state: .working, reason: "running", updatedAt: clock.now),
                aggregate(id: "claude:err-t15s", harness: Self.claude, state: .working, reason: "running", updatedAt: clock.now),
            ]
        ))

        // T+10s: done-t10s completes (original result timestamp = base + 10s)
        clock.advance(byMilliseconds: 10_000)
        let doneTime = clock.now
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                onlineRow,
                aggregate(id: "codex:done-t10s", state: .finished, reason: "turn_completed", updatedAt: doneTime),
                aggregate(id: "claude:err-t15s", harness: Self.claude, state: .working, reason: "running", updatedAt: clock.now),
            ]
        ))

        // T+15s: err-t15s errors (original error timestamp = base + 15s)
        clock.advance(byMilliseconds: 5_000)
        let errTime = clock.now
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                onlineRow,
                aggregate(id: "codex:done-t10s", state: .finished, reason: "turn_completed", updatedAt: doneTime),
                aggregate(id: "claude:err-t15s", harness: Self.claude, state: .error, reason: "runtime_error", updatedAt: errTime),
            ]
        ))

        // T+5m: observation loss (MUST NOT reset 24h TTL!)
        clock.advance(byMilliseconds: 285_000)
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                onlineRow,
                aggregate(id: "codex:done-t10s", state: .stale, reason: "process_lost", updatedAt: clock.now),
                aggregate(id: "claude:err-t15s", harness: Self.claude, state: .stale, reason: "process_lost", updatedAt: clock.now),
            ]
        ))

        // T+20m: archived / left live list while online session stays live (MUST NOT reset 24h TTL!)
        clock.advance(byMilliseconds: 900_000)
        let liveOnlySnapshot = MonitorSnapshot(capturedAt: iso(clock.now), sessions: [onlineRow])
        store.ingestSnapshot(liveOnlySnapshot)
        // Duplicate snapshot also MUST NOT reset 24h TTL
        clock.advance(byMilliseconds: 5_000)
        store.ingestSnapshot(liveOnlySnapshot)

        XCTAssertEqual(Set(store.sessions.map(\.id)), Set(["codex:online", "codex:done-t10s", "claude:err-t15s"]))
        XCTAssertEqual(store.attentionQueue.map(\.id), ["claude:err-t15s", "codex:done-t10s"])

        // Advance to T+10s + 24h - 1ms with ZERO new monitor snapshots arriving!
        // Current clock offset from baseDate = 10_000 + 5_000 + 285_000 + 900_000 + 5_000 = 1_205_000 ms
        let targetDoneMinus1Ms = 10_000 + Self.twentyFourHoursMs - 1
        clock.advance(byMilliseconds: targetDoneMinus1Ms - 1_205_000)

        XCTAssertEqual(Set(store.sessions.map(\.id)), Set(["codex:online", "codex:done-t10s", "claude:err-t15s"]),
                       "At 24h - 1ms from original completion, pending reminder must still be valid")
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.errorCount, 1)

        // Advance +1ms to exact T+10s + 24h + 0ms with ZERO new snapshots!
        clock.advance(byMilliseconds: 1)

        XCTAssertEqual(Set(store.sessions.map(\.id)), Set(["codex:online", "claude:err-t15s"]),
                       "At exact 24h + 0ms with zero new snapshots, done-t10s must expire on schedule")
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertEqual(store.errorCount, 1)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["claude:err-t15s"])

        // Advance +4_999ms to T+15s + 24h - 1ms with ZERO new snapshots!
        clock.advance(byMilliseconds: 4_999)
        XCTAssertEqual(Set(store.sessions.map(\.id)), Set(["codex:online", "claude:err-t15s"]),
                       "At 24h - 1ms from original error, unread error reminder must still be valid")
        XCTAssertEqual(store.errorCount, 1)

        // Advance +1ms to exact T+15s + 24h + 0ms with ZERO new snapshots!
        clock.advance(byMilliseconds: 1)
        XCTAssertEqual(store.sessions.map(\.id), ["codex:online"],
                       "At exact 24h + 0ms with zero new snapshots, err-t15s must expire while online session stays visible")
        XCTAssertEqual(store.errorCount, 0)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(store.runningCount, 1)

        // Per ADR-0008: expiry must NOT auto-acknowledge the expired results
        store.flushPersistence()
        XCTAssertTrue(readStore.load().isEmpty, "Expiring reminders must not mark them as user-acknowledged")
    }

    // MARK: - 6. Pre-Expiry & Post-Expiry Store Restart Without Duplicate Notification

    func testRestartBeforeAndAfterExpiryPreservesOriginalDeadlineWithoutDuplicateNotification() throws {
        let tempDir = try makeTempDir()
        let readStore = FileSessionReadStateStore(preferencesURL: tempDir.appendingPathComponent("prefs.json"))
        let clock = ScenarioReminderClock(initialNow: Self.baseDate)
        let hosts = makeHosts(
            [
                "codex:online": .codexDesktop(nativeSessionId: "online", workspacePath: "/Users/dev/agent-deck"),
                "codex:restart-done": .codexDesktop(nativeSessionId: "restart-done", workspacePath: "/Users/dev/agent-deck"),
                "claude:restart-err": .vscode(workspacePath: "/Users/dev/agent-deck"),
                "codex:restart-accepted": .codexDesktop(nativeSessionId: "restart-accepted", workspacePath: "/Users/dev/agent-deck"),
                "codex:restart-cancel": .codexDesktop(nativeSessionId: "restart-cancel", workspacePath: "/Users/dev/agent-deck"),
            ],
            persistentIDs: ["codex:online", "codex:restart-done", "codex:restart-accepted", "codex:restart-cancel"]
        )

        // --- Phase A: Record results and leave live list ---
        let store1 = makeStore(clock: clock, readStateStore: readStore, hostResolver: hosts)
        var initialNotifications: [String] = []
        store1.didTransition = { initialNotifications.append($0.id) }

        let onlineRow = aggregate(id: "codex:online", state: .idle, reason: "initialized", updatedAt: clock.now)
        store1.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                onlineRow,
                aggregate(id: "codex:restart-done", state: .working, reason: "running", updatedAt: clock.now),
                aggregate(id: "claude:restart-err", harness: Self.claude, state: .working, reason: "running", updatedAt: clock.now),
                aggregate(id: "codex:restart-accepted", state: .working, reason: "running", updatedAt: clock.now),
                aggregate(id: "codex:restart-cancel", state: .working, reason: "running", updatedAt: clock.now),
            ]
        ))

        // T+10s: terminal results recorded (original result timestamp = base + 10s)
        clock.advance(byMilliseconds: 10_000)
        let resultAt = clock.now
        store1.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                onlineRow,
                aggregate(id: "codex:restart-done", state: .finished, reason: "turn_completed", updatedAt: resultAt),
                aggregate(id: "claude:restart-err", harness: Self.claude, state: .error, reason: "runtime_error", updatedAt: resultAt),
                aggregate(id: "codex:restart-accepted", state: .finished, reason: "turn_completed", updatedAt: resultAt),
                aggregate(id: "codex:restart-cancel", state: .idle, reason: "user_interrupted", updatedAt: resultAt),
            ]
        ))
        XCTAssertEqual(initialNotifications.count, 3)

        store1.acknowledgeSession("codex:restart-accepted")

        // T+1m: all non-online leave live list
        clock.advance(byMilliseconds: 50_000)
        store1.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: [onlineRow]))
        store1.flushPersistence()

        // --- Phase B: Pre-expiry restart at T+12h ---
        let twelveHoursMs = 12 * 60 * 60 * 1000
        clock.advance(byMilliseconds: twelveHoursMs - 60_000)

        let restartedPreExpiry = makeStore(clock: clock, readStateStore: readStore, hostResolver: hosts)
        var preRestartNotifications: [String] = []
        restartedPreExpiry.didTransition = { preRestartNotifications.append($0.id) }

        // Even with an empty live snapshot, ONLY pending-done and unread-err are restored
        restartedPreExpiry.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: []))
        XCTAssertEqual(Set(restartedPreExpiry.sessions.map(\.id)), Set(["codex:restart-done", "claude:restart-err"]))
        XCTAssertEqual(restartedPreExpiry.attentionQueue.map(\.id), ["claude:restart-err", "codex:restart-done"])
        XCTAssertTrue(preRestartNotifications.isEmpty, "Pre-expiry restart must NOT emit duplicate notifications")

        // Monitoring recovery re-observing the same completion merges cleanly without duplicate notification or queue entry
        restartedPreExpiry.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [
                onlineRow,
                aggregate(id: "codex:restart-done", state: .finished, reason: "turn_completed", updatedAt: resultAt),
            ]
        ))
        XCTAssertTrue(preRestartNotifications.isEmpty, "Monitoring recovery of same turn must NOT re-notify")
        XCTAssertEqual(restartedPreExpiry.attentionQueue.filter { $0.id == "codex:restart-done" }.count, 1)

        // Leave live list again; original deadline (base + 10s + 24h) MUST be preserved!
        restartedPreExpiry.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: [onlineRow]))

        // Advance to base + 10s + 24h - 1ms (ZERO new snapshots!)
        let currentOffsetMs = twelveHoursMs
        let targetMinus1Ms = 10_000 + Self.twentyFourHoursMs - 1
        clock.advance(byMilliseconds: targetMinus1Ms - currentOffsetMs)

        XCTAssertEqual(Set(restartedPreExpiry.sessions.map(\.id)), Set(["codex:online", "codex:restart-done", "claude:restart-err"]),
                       "Pre-expiry restart must preserve original 24h deadline (still valid at 24h - 1ms)")

        // Advance +1ms to exact base + 10s + 24h + 0ms (ZERO new snapshots!)
        clock.advance(byMilliseconds: 1)
        XCTAssertEqual(restartedPreExpiry.sessions.map(\.id), ["codex:online"],
                       "Pre-expiry restart must expire on original 24h deadline with zero new snapshots")
        XCTAssertTrue(restartedPreExpiry.attentionQueue.isEmpty)
        XCTAssertTrue(preRestartNotifications.isEmpty)

        // --- Phase C: Post-expiry restart at T+10s+24h+0ms ---
        let restartedPostExpiry = makeStore(clock: clock, readStateStore: readStore, hostResolver: hosts)
        var postRestartNotifications: [String] = []
        restartedPostExpiry.didTransition = { postRestartNotifications.append($0.id) }

        restartedPostExpiry.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: [onlineRow]))
        XCTAssertEqual(restartedPostExpiry.sessions.map(\.id), ["codex:online"],
                       "Post-expiry restart must NOT restore expired reminders, while keeping online sessions visible")
        XCTAssertTrue(restartedPostExpiry.attentionQueue.isEmpty)
        XCTAssertTrue(postRestartNotifications.isEmpty)
    }

    // MARK: - 7. Duplicate Events, Corrupted Temp Stores/SQLite DBs, and Malformed Protocol Inputs

    func testDuplicateEventsCorruptedTempStoresAndMalformedProtocolInputsNeverCreateFalseCompletions() async throws {
        let tempDir = try makeTempDir()
        let clock = ScenarioReminderClock(initialNow: Self.baseDate)

        // --- A. Completely corrupted FileSessionReadStateStore JSON ---
        let corruptPrefsURL = tempDir.appendingPathComponent("corrupt-prefs.json")
        let corruptStore = FileSessionReadStateStore(preferencesURL: corruptPrefsURL)
        try Data("{corrupted-json-truncated".utf8).write(to: corruptStore.url)
        XCTAssertTrue(corruptStore.loadRecords().isEmpty, "Corrupted read-state JSON must degrade cleanly to empty")

        let recoveredFromCorrupt = makeStore(
            clock: clock,
            readStateStore: corruptStore,
            hostResolver: makeHosts([:])
        )
        recoveredFromCorrupt.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: []))
        XCTAssertTrue(recoveredFromCorrupt.sessions.isEmpty, "Corrupted store must never fabricate false completions")
        XCTAssertTrue(recoveredFromCorrupt.attentionQueue.isEmpty)

        // Subsequent valid write overwrites corrupted file cleanly
        let validHost = makeHosts(
            ["codex:valid-after-corrupt": .codexDesktop(nativeSessionId: "valid-after-corrupt", workspacePath: "/Users/dev/agent-deck")],
            persistentIDs: ["codex:valid-after-corrupt"]
        )
        let storeAfterCorrupt = makeStore(clock: clock, readStateStore: corruptStore, hostResolver: validHost)
        storeAfterCorrupt.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [aggregate(id: "codex:valid-after-corrupt", state: .finished, reason: "turn_completed", updatedAt: clock.now)]
        ))
        storeAfterCorrupt.flushPersistence()
        XCTAssertFalse(corruptStore.loadRecords().isEmpty, "Valid writes must recover persisted read-state file")

        // --- B. Partially corrupted FileSessionReadStateStore JSON (valid record + corrupt entries) ---
        let partialPrefsURL = tempDir.appendingPathComponent("partial-prefs.json")
        let partialStore = FileSessionReadStateStore(preferencesURL: partialPrefsURL)
        let validRecords = corruptStore.loadRecords()
        let validData = try JSONEncoder().encode(validRecords)
        var rawJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: validData) as? [String: Any])
        rawJSON["codex:corrupt-bad-date"] = [
            "result": [
                "watermark": [
                    "state": "finished",
                    "stateSince": "not-a-real-timestamp",
                    "turnGeneration": 1,
                    "rootInstanceId": "codex:corrupt-bad-date",
                    "owner": ["harness": "codex", "isFork": false],
                ]
            ]
        ]
        rawJSON["codex:corrupt-neg-turn"] = [
            "result": [
                "watermark": [
                    "state": "finished",
                    "stateSince": iso(clock.now),
                    "turnGeneration": -5,
                    "rootInstanceId": "codex:corrupt-neg-turn",
                    "owner": ["harness": "codex", "isFork": false],
                ]
            ]
        ]
        rawJSON["codex:corrupt-missing-owner"] = [
            "result": [
                "watermark": [
                    "state": "finished",
                    "stateSince": iso(clock.now),
                    "turnGeneration": 1,
                    "rootInstanceId": "codex:corrupt-missing-owner",
                ]
            ]
        ]
        let partialData = try JSONSerialization.data(withJSONObject: rawJSON)
        try partialData.write(to: partialStore.url)

        let partialLoaded = makeStore(clock: clock, readStateStore: partialStore, hostResolver: validHost)
        partialLoaded.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: []))
        XCTAssertEqual(partialLoaded.sessions.map(\.id), ["codex:valid-after-corrupt"],
                       "Valid reminder survives while corrupted entries are dropped without false completions")

        // --- C. Corrupted temporary SQLite databases (T3 statev2.sqlite + Codex Desktop SQLite files) ---
        let t3Dir = tempDir.appendingPathComponent("t3-userdata", isDirectory: true)
        let codexHome = tempDir.appendingPathComponent("codex-home", isDirectory: true)
        let codexSqliteDir = codexHome.appendingPathComponent("sqlite", isDirectory: true)
        try FileManager.default.createDirectory(at: t3Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codexSqliteDir, withIntermediateDirectories: true)

        let corruptT3DB = t3Dir.appendingPathComponent("statev2.sqlite")
        try Data("NOT A SQLITE DATABASE - CORRUPTED T3 STATE\0\u{FF}".utf8).write(to: corruptT3DB)
        try Data("local-env".utf8).write(to: t3Dir.appendingPathComponent("environment-id"))

        let corruptCodexState = codexHome.appendingPathComponent("state_5.sqlite")
        let corruptCodexDesktop = codexSqliteDir.appendingPathComponent("codex.db")
        let corruptCodexGlobal = codexHome.appendingPathComponent(".codex-global-state.sqlite")
        try Data("CORRUPT CODEX STATE5".utf8).write(to: corruptCodexState)
        try Data("CORRUPT CODEX DESKTOP DB".utf8).write(to: corruptCodexDesktop)
        try Data("SQLite format 3\0TRUNCATED".utf8).write(to: corruptCodexGlobal)

        // Direct read-only SQLite store checks
        let t3SQLite = T3SQLiteStore(databasePath: corruptT3DB.path)
        let corruptCatalog = t3SQLite.identityCatalog()
        XCTAssertEqual(corruptCatalog, T3IdentityCatalog(environmentId: "local-env", matches: []),
                       "Corrupted T3 SQLite must safely yield zero thread matches and zero thread changes")
        XCTAssertNil(corruptCatalog.match(harness: Self.codex, nativeSessionIDs: ["valid-after-corrupt"]))
        let corruptProjects = await t3SQLite.listProjects()
        XCTAssertTrue(corruptProjects.isEmpty)

        let codexReader = CodexSQLiteOriginatorReader(codexHome: codexHome)
        XCTAssertNil(codexReader.originator(forNativeSessionId: "valid-after-corrupt"))

        // End-to-end DeckStore + HostResolver backed by corrupted temp SQLite DBs:
        // Must NOT crash, must NOT drop existing valid retained reminder, and must NOT fabricate completions!
        let t3Host = T3HostAdapter(
            userdataDirectoryPath: t3Dir.path,
            stateDatabasePath: corruptT3DB.path
        )
        let baseNow = Self.baseDate
        let realHostResolver = HostResolver(
            t3Host: t3Host,
            codexOriginatorReader: codexReader,
            nowProvider: { baseNow }
        )
        let storeWithCorruptDBs = makeStore(
            clock: clock,
            readStateStore: corruptStore,
            hostResolver: realHostResolver
        )
        var dbCorruptNotifications: [String] = []
        storeWithCorruptDBs.didTransition = { dbCorruptNotifications.append($0.id) }
        storeWithCorruptDBs.ingestSnapshot(MonitorSnapshot(capturedAt: iso(clock.now), sessions: []))

        XCTAssertEqual(storeWithCorruptDBs.sessions.map(\.id), ["codex:valid-after-corrupt"],
                       "Corrupted host SQLite databases must NOT falsely retire valid retained reminders")
        XCTAssertTrue(dbCorruptNotifications.isEmpty)

        // --- D. Duplicate snapshots never re-notify ---
        let dupSnap = MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [aggregate(id: "codex:valid-after-corrupt", state: .finished, reason: "turn_completed", updatedAt: clock.now)]
        )
        storeWithCorruptDBs.ingestSnapshot(dupSnap)
        storeWithCorruptDBs.ingestSnapshot(dupSnap)
        XCTAssertTrue(dbCorruptNotifications.isEmpty, "Duplicate snapshots must never trigger duplicate notifications")
        XCTAssertEqual(storeWithCorruptDBs.attentionQueue.count, 1)

        // --- E. Malformed protocol snapshot JSON decoding fails with pinpointed error & non-confirmed finish never creates false completion ---
        let malformedPayloads: [(name: String, json: String)] = [
            ("truncated_json", "{\"schema_version\":\"1.0\",\"sessions\":[{\"session_id\":\"codex:bad\""),
            ("missing_sessions_array", "{\"schema_version\":\"1.0\",\"captured_at\":\"2026-12-21T07:00:00Z\"}"),
            ("wrong_type_sessions", "{\"schema_version\":\"1.0\",\"captured_at\":\"2026-12-21T07:00:00Z\",\"sessions\":\"finished\"}"),
        ]
        for payload in malformedPayloads {
            XCTAssertThrowsError(
                try JSONDecoder().decode(MonitorSnapshot.self, from: Data(payload.json.utf8)),
                "Malformed protocol payload \(payload.name) must throw a pinpointed DecodingError"
            ) { error in
                guard let decodingError = error as? DecodingError else {
                    return XCTFail("Expected DecodingError for \(payload.name), got \(error)")
                }
                switch payload.name {
                case "truncated_json":
                    if case .dataCorrupted = decodingError {} else {
                        XCTFail("Expected .dataCorrupted for truncated_json, got \(decodingError)")
                    }
                case "missing_sessions_array":
                    if case .keyNotFound(let key, _) = decodingError {
                        XCTAssertEqual(key.stringValue, "sessions")
                    } else {
                        XCTFail("Expected .keyNotFound(sessions), got \(decodingError)")
                    }
                case "wrong_type_sessions":
                    if case .typeMismatch(_, let context) = decodingError {
                        XCTAssertTrue(context.codingPath.contains { $0.stringValue == "sessions" })
                    } else {
                        XCTFail("Expected .typeMismatch at sessions, got \(decodingError)")
                    }
                default:
                    break
                }
            }
        }

        // Valid snapshot carrying unknown/non-confirmed finished reason MUST project as 状态未知, NEVER 待验收!
        let unconfirmedStore = makeStore(
            clock: clock,
            readStateStore: InMemorySessionReadStateStore(),
            hostResolver: makeHosts(["codex:unconfirmed-reason": .codexDesktop(nativeSessionId: "unconfirmed-reason", workspacePath: "/Users/dev/agent-deck")])
        )
        var unconfirmedAlerts: [String] = []
        unconfirmedStore.didTransition = { unconfirmedAlerts.append($0.id) }
        unconfirmedStore.ingestSnapshot(MonitorSnapshot(
            capturedAt: iso(clock.now),
            sessions: [aggregate(id: "codex:unconfirmed-reason", state: .finished, reason: "unknown", updatedAt: clock.now)]
        ))
        let projected = try XCTUnwrap(unconfirmedStore.sessions.first)
        XCTAssertEqual(projected.displayState, .stale, "finished/unknown without turn_completed must project as 状态未知")
        XCTAssertEqual(projected.displayStateTitle, "状态未知")
        XCTAssertFalse(projected.hasUnseenFinished)
        XCTAssertTrue(unconfirmedStore.attentionQueue.isEmpty)
        XCTAssertTrue(unconfirmedAlerts.isEmpty)
    }
}
