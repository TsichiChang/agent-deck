import AgentDeckDomain
import AgentDeckRuntime
import AgentDeckTestSupport
import AgentDeckUI
import Foundation
import XCTest

final class SessionProjectionUnitTests: XCTestCase {
    func testProjectResolutionUsesNearestNormalizedAncestorAndDoesNotMatchSiblings() {
        let root = DeckProject(path: "/")
        let parent = DeckProject(path: "/tmp/demo/really-long-component/..")
        let nested = DeckProject(path: "/tmp/demo/api")
        let alias = DeckProject(path: "/tmp/demo/api/.")
        let projects = [root, parent, nested, alias]
        XCTAssertEqual(DeckSession.resolveProject(workspacePath: "/tmp/demo/api/src", projects: projects), nested)
        XCTAssertEqual(DeckSession.resolveProject(workspacePath: "/tmp/demo/api", projects: projects), nested)
        XCTAssertEqual(DeckSession.resolveProject(workspacePath: "/tmp/demo/api2", projects: projects), parent)
        XCTAssertEqual(DeckSession.resolveProject(workspacePath: "/tmp/demo-other", projects: projects).path, "/tmp/demo-other")
        XCTAssertEqual(DeckSession.resolveProject(workspacePath: "/", projects: projects), root)
    }

    func testGroupedErrorUsesLatestInstantAcrossTimeZonesEvenWhenOnlyAChildChanges() {
        var group = SessionMonitorTestSupport.aggregate(
            id: "claude:root", harness: TestHarnessFixtures.claude, state: .error, cwd: "/tmp/app", title: "Parent",
            updatedAt: "2026-12-21T10:00:00+08:00"
        )
        var child = group.instances[0]
        child.instanceId = "claude:child"
        child.stateSince = "2026-12-21T03:00:00Z"
        group.instances.append(child)
        let first = DeckSession(aggregate: group, projects: [])
        XCTAssertEqual(first.stateSince, child.stateSince)
        group.instances[1].stateSince = "2026-12-21T04:00:00Z"
        let second = DeckSession(aggregate: group, projects: [], acknowledged: first.watermark)
        XCTAssertTrue(second.hasUnseenError)
    }

    func testFlashTracksNewOccurrencesAndIgnoresOrderingAndHeartbeatChanges() {
        var engine = Made90AmbientEngine()
        let working = DeckSession(sessionId: "claude:work", state: .working)
        var error = DeckSession(sessionId: "codex:err", harness: TestHarnessFixtures.codex, state: .error)
        engine.observe(sessions: [error, working], now: 0)
        let end = AmbientLightingConfig.standard.rule(for: .error).flashBurstDuration
        XCTAssertEqual(engine.activeState(at: 0), .error)
        XCTAssertEqual(engine.activeState(at: end), .working)

        error.updatedAt = "2026-12-23T01:00:00Z"
        engine.observe(sessions: [working, error], now: end)
        XCTAssertEqual(engine.activeState(at: end), .working)
        error.turnGeneration += 1
        engine.observe(sessions: [working, error], now: end + 1)
        XCTAssertEqual(engine.activeState(at: end + 1), .error)
        error.hasUnseenError = false
        engine.observe(sessions: [working, error], now: end + 2)
        XCTAssertEqual(engine.activeState(at: end + 2), .working)
    }

    func testSessionStateEngineSinglePassProjectionReconciliationTransitionsFilteringAndCounts() throws {
        let readStore = InMemorySessionReadStateStore()
        let alpha = DeckProject(path: "/tmp/ws/alpha")
        let beta = DeckProject(path: "/tmp/ws/beta")
        let dshHarness = TestHarnessFixtures.dsh
        let catalogRoot = try SessionMonitorTestSupport.makeTemporaryDirectory(prefix: "session-proj-catalog")
        defer { try? FileManager.default.removeItem(at: catalogRoot) }
        let catalogSrc = catalogRoot.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: catalogSrc, withIntermediateDirectories: true)
        try Data("""
        [
          { "id": "claude", "displayName": "Claude Code", "shortLabel": "Claude" },
          { "id": "codex", "displayName": "Codex", "shortLabel": "Codex" },
          { "id": "dsh", "displayName": "DSH Custom", "shortLabel": "DSH-X" }
        ]
        """.utf8).write(to: catalogSrc.appendingPathComponent("harnesses.json"))
        let customCatalog = HarnessCatalog.load(fromRuntimeDirectory: catalogRoot)

        var engine = SessionStateEngine(readStateStore: readStore, harnessCatalog: customCatalog)

        // Cold-start baseline: 3 active sessions + 1 ended pure-terminal (dropped) + 1 archived (dropped).
        let claudeWork = SessionMonitorTestSupport.aggregate(
            id: "claude:s1", harness: TestHarnessFixtures.claude, state: .working, reason: "running",
            cwd: "/tmp/ws/alpha/pkg", title: "Claude Work", updatedAt: "2026-12-21T07:00:00.000Z"
        )
        let codexWork = SessionMonitorTestSupport.aggregate(
            id: "codex:s2", harness: TestHarnessFixtures.codex, state: .working, reason: "running",
            cwd: "/tmp/ws/alpha", title: "Codex T3", updatedAt: "2026-12-21T07:00:00.000Z"
        )
        let dshWork = SessionMonitorTestSupport.aggregate(
            id: "dsh:fork-1", harness: dshHarness, state: .working, reason: "running",
            cwd: "/tmp/ws/beta", title: "DSH Fork", updatedAt: "2026-12-21T07:00:00.000Z"
        )
        let endedPureTerminal = SessionMonitorTestSupport.aggregate(
            id: "claude:closed", harness: TestHarnessFixtures.claude, state: .finished, lifecycle: .ended, reason: "exited",
            cwd: "/tmp/ws/beta", title: "Closed", updatedAt: "2026-12-21T07:00:00.000Z"
        )
        var archived = SessionMonitorTestSupport.aggregate(
            id: "codex:archived", harness: TestHarnessFixtures.codex, state: .working,
            cwd: "/tmp/ws/beta", title: "Archived", updatedAt: "2026-12-21T07:00:00.000Z"
        )
        archived.archived = true

        let baseHosts = ResolvedSnapshotHosts(
            hostsBySessionID: [
                "claude:s1": .tmux(paneId: "%1", socketPath: nil, outerAppBundleId: nil),
                "codex:s2": .t3(.init(threadId: "t3-codex", title: "Codex T3 Thread", environmentId: "env-1"))
            ],
            persistentHostSessionIDs: ["codex:s2"]
        )

        let baseline = engine.ingest(
            snapshot: MonitorSnapshot(
                capturedAt: "2026-12-21T07:00:00.000Z",
                sessions: [claudeWork, codexWork, dshWork, endedPureTerminal, archived]
            ),
            hosts: baseHosts,
            projects: [alpha, beta]
        )
        XCTAssertTrue(baseline.boardChanged)
        XCTAssertTrue(baseline.transitionedSessions.isEmpty, "Cold-start baseline must not emit transitions")
        XCTAssertEqual(Set(engine.sessions.map(\.id)), ["claude:s1", "t3:t3-codex", "dsh:fork-1"])
        XCTAssertEqual(engine.workspaceCounts, [alpha.id: 2, beta.id: 1])
        XCTAssertEqual(engine.hostCounts, [.tmux: 1, .t3: 1, .observer: 1])
        XCTAssertEqual(engine.harnessCounts, [TestHarnessFixtures.claude: 1, TestHarnessFixtures.codex: 1, dshHarness: 1])
        XCTAssertEqual(engine.activeHostKinds, [.t3, .tmux, .observer])
        XCTAssertEqual(engine.activeHarnesses, [TestHarnessFixtures.claude, TestHarnessFixtures.codex, dshHarness])

        // Single-pass transition + read reconciliation:
        let claudeErr = SessionMonitorTestSupport.aggregate(
            id: "claude:s1", harness: TestHarnessFixtures.claude, state: .error, reason: "runtime_error",
            cwd: "/tmp/ws/alpha/pkg", title: "Claude Work", updatedAt: "2026-12-21T07:01:00.000Z",
            errorMessage: "boom"
        )
        let codexDoneVisited = SessionMonitorTestSupport.aggregate(
            id: "codex:s2", harness: TestHarnessFixtures.codex, state: .finished, lifecycle: .ended, reason: "turn_completed",
            cwd: "/tmp/ws/alpha", title: "Codex T3", updatedAt: "2026-12-21T07:01:00.000Z"
        )
        var dshDoneRead = SessionMonitorTestSupport.aggregate(
            id: "dsh:fork-1", harness: dshHarness, state: .finished, reason: "turn_completed",
            cwd: "/tmp/ws/beta", title: "DSH Fork", updatedAt: "2026-12-21T07:01:00.000Z"
        )
        dshDoneRead.instances[0].role = "fork"
        dshDoneRead.instances[0].metadata.completionRead = true

        let visitedAt = try XCTUnwrap(DeckSession.parseISO8601("2026-12-21T07:01:05.000Z"))
        var visitedHosts = baseHosts
        visitedHosts.lastVisitedAtBySessionID["codex:s2"] = visitedAt

        let reconciled = engine.ingest(
            snapshot: MonitorSnapshot(
                capturedAt: "2026-12-21T07:01:05.000Z",
                sessions: [claudeErr, codexDoneVisited, dshDoneRead]
            ),
            hosts: visitedHosts,
            projects: [alpha, beta]
        )
        XCTAssertTrue(reconciled.boardChanged)
        XCTAssertNil(reconciled.readStateSaveError)
        XCTAssertEqual(
            reconciled.transitionedSessions.map(\.id),
            ["claude:s1"],
            "Already-visited T3 and completionRead DSH finished sessions must not emit false transitions"
        )
        XCTAssertEqual(engine.attentionQueue.map(\.id), ["claude:s1"])
        XCTAssertEqual(engine.finishedCount, 0)
        XCTAssertEqual(engine.errorCount, 1)
        let reconciledDirty = try XCTUnwrap(reconciled.dirtyWatermarks)
        XCTAssertEqual(Set(reconciledDirty.keys), ["t3:t3-codex", "dsh:fork-1"])
        try readStore.save(reconciledDirty)
        XCTAssertEqual(Set(readStore.watermarks.keys), ["t3:t3-codex", "dsh:fork-1"])

        // Filter switches update visibleSessions & selection WITHOUT auto-acknowledging unread state.
        engine.setProjectFilter(beta.id)
        XCTAssertEqual(engine.visibleSessions.map(\.id), ["dsh:fork-1"])
        XCTAssertEqual(engine.selectedSessionID, "dsh:fork-1")
        XCTAssertEqual(engine.attentionQueue.map(\.id), ["claude:s1"])

        engine.setHostFilter(.t3)
        XCTAssertTrue(engine.visibleSessions.isEmpty)
        XCTAssertNil(engine.selectedSessionID)
        XCTAssertNil(engine.selection)
        XCTAssertEqual(engine.attentionQueue.map(\.id), ["claude:s1"])

        // Selecting an excluded session clears only excluding filters and acknowledges it atomically.
        let revealed = engine.select(sessionID: "claude:s1", acknowledge: true)
        XCTAssertTrue(revealed.boardChanged)
        XCTAssertEqual(engine.selectedSessionID, "claude:s1")
        XCTAssertNil(engine.projectFilter)
        XCTAssertNil(engine.hostFilter)
        XCTAssertTrue(engine.attentionQueue.isEmpty)
        let revealedDirty = try XCTUnwrap(revealed.dirtyWatermarks)
        XCTAssertEqual(Set(revealedDirty.keys), ["claude:s1", "t3:t3-codex", "dsh:fork-1"])
        try readStore.save(revealedDirty)
        XCTAssertEqual(Set(readStore.watermarks.keys), ["claude:s1", "t3:t3-codex", "dsh:fork-1"])

        // reapplyContext(t3Enabled: false) clears .t3 host filter and drops ended T3 persistent sessions.
        engine.setHostFilter(.t3)
        XCTAssertEqual(engine.visibleSessions.map(\.id), ["t3:t3-codex"])
        let withoutT3 = engine.reapplyContext(
            hosts: ResolvedSnapshotHosts(hostsBySessionID: [
                "claude:s1": .tmux(paneId: "%1", socketPath: nil, outerAppBundleId: nil)
            ]),
            t3Enabled: false
        )
        XCTAssertTrue(withoutT3.boardChanged)
        XCTAssertNil(engine.hostFilter)
        XCTAssertEqual(Set(engine.sessions.map(\.id)), ["claude:s1", "dsh:fork-1"])

        // Restarting with the same readStore preserves all persisted watermarks (even when completionRead flips false).
        dshDoneRead.instances[0].metadata.completionRead = false
        var restarted = SessionStateEngine(readStateStore: readStore, harnessCatalog: customCatalog)
        restarted.ingest(
            snapshot: MonitorSnapshot(
                capturedAt: "2026-12-21T07:02:00.000Z",
                sessions: [claudeErr, codexDoneVisited, dshDoneRead]
            ),
            hosts: baseHosts,
            projects: [alpha, beta]
        )
        XCTAssertTrue(restarted.attentionQueue.isEmpty)
        XCTAssertEqual(restarted.finishedCount, 0)
        XCTAssertEqual(restarted.errorCount, 0)
        let customSnap = DeckSurfaceSnapshot(
            sessions: restarted.sessions,
            attentionQueue: restarted.attentionQueue,
            harnessCatalog: restarted.harnessCatalog
        )
        XCTAssertEqual(
            customSnap.projectedItems.first(where: { $0.id == "dsh:fork-1" })?.harnessLabel,
            "DSH-X"
        )
    }
}
