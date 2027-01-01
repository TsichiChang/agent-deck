import AgentDeckDomain
import AgentDeckRuntime
import AgentDeckUI
import Foundation
import AgentDeckTestSupport
import XCTest

private extension DeckHarness {
    static let claude = TestHarnessFixtures.claude
    static let codex = TestHarnessFixtures.codex
    static let agy = TestHarnessFixtures.agy
    static let pi = TestHarnessFixtures.pi
    static let dsh = TestHarnessFixtures.dsh
    static let dshDesktop = TestHarnessFixtures.dshDesktop
    static let openclaw = TestHarnessFixtures.openclaw
    static let hermes = TestHarnessFixtures.hermes
}

final class MonitorTransitionUnitTests: XCTestCase {
    // MARK: - Seam 1: MonitorSnapshot NDJSON Decoding, Native Session Identity & Lifecycle Filtering


    // MARK: - Seam 2: Canonical 6-State DeckStore Stream, Ordered Attention Queue & Seen-State Clearing



    // MARK: - Seam 3: Cross-Harness Notification Deduplication (SessionStateEngine)


    func testSessionTransitionsEstablishesSilentBaselineDeduplicatesStaleOscillationAndSuppressesExitedSpam() {
        let project = DeckProject(path: "/tmp/repo")
        var engine = SessionStateEngine()

        func ingest(
            _ aggregates: [MonitorSessionAggregate],
            hosts: ResolvedSnapshotHosts = .init()
        ) -> [DeckSession] {
            engine.ingest(
                snapshot: MonitorSnapshot(capturedAt: "2026-12-21T06:00:00.000Z", sessions: aggregates),
                hosts: hosts,
                projects: [project]
            ).transitionedSessions
        }

        let working = Self.singleInstanceAggregate(
            id: "claude:s1", harness: .claude, state: .working, reason: "running",
            lifecycle: .alive, cwd: project.path, title: "S1",
            stateSince: "2026-12-21T05:55:00.000Z", updatedAt: "2026-12-21T05:55:00.000Z", turnGeneration: 1
        )
        let waiting = Self.singleInstanceAggregate(
            id: "claude:s1", harness: .claude, state: .waitingInput, reason: "permission_approval",
            lifecycle: .alive, cwd: project.path, title: "S1",
            stateSince: "2026-12-21T05:56:00.000Z", updatedAt: "2026-12-21T05:56:00.000Z", turnGeneration: 1
        )
        let stale = Self.singleInstanceAggregate(
            id: "claude:s1", harness: .claude, state: .stale, reason: "heartbeat_timeout",
            lifecycle: .alive, cwd: project.path, title: "S1",
            stateSince: "2026-12-21T05:56:30.000Z", updatedAt: "2026-12-21T05:56:30.000Z", turnGeneration: 1
        )
        let turnDone = Self.singleInstanceAggregate(
            id: "claude:s1", harness: .claude, state: .finished, reason: "turn_completed",
            lifecycle: .alive, cwd: project.path, title: "S1",
            stateSince: "2026-12-21T05:57:00.000Z", updatedAt: "2026-12-21T05:57:00.000Z", turnGeneration: 1
        )
        var completionReadDone = Self.singleInstanceAggregate(
            id: "claude:s1", harness: .claude, state: .finished, reason: "turn_completed",
            lifecycle: .alive, cwd: project.path, title: "S1",
            stateSince: "2026-12-21T05:58:00.000Z", updatedAt: "2026-12-21T05:58:00.000Z", turnGeneration: 2
        )
        completionReadDone.instances[0].metadata.completionRead = true
        let exited = Self.singleInstanceAggregate(
            id: "claude:s1", harness: .claude, state: .finished, reason: "exited",
            lifecycle: .ended, cwd: project.path, title: "S1",
            stateSince: "2026-12-21T05:59:00.000Z", updatedAt: "2026-12-21T05:59:00.000Z", turnGeneration: 3
        )
        let s2Working = Self.singleInstanceAggregate(
            id: "claude:s2", harness: .claude, state: .working, reason: "running",
            lifecycle: .alive, cwd: project.path, title: "S2",
            stateSince: "2026-12-21T05:55:00.000Z", updatedAt: "2026-12-21T05:55:00.000Z", turnGeneration: 1
        )
        let crashed = Self.singleInstanceAggregate(
            id: "claude:s2", harness: .claude, state: .error, reason: "runtime_error",
            lifecycle: .alive, cwd: project.path, title: "S2",
            stateSince: "2026-12-21T05:59:30.000Z", updatedAt: "2026-12-21T05:59:30.000Z", turnGeneration: 1
        )

        // 1. Cold-start baseline never fires notifications
        XCTAssertTrue(ingest([working, s2Working]).isEmpty)

        // 2. Verified transition working -> waiting_input fires once
        XCTAssertEqual(ingest([waiting, s2Working]).map(\.id), ["claude:s1"])
        XCTAssertTrue(ingest([waiting, s2Working]).isEmpty)

        // 3. Flicker waiting_input -> stale -> waiting_input must NOT repeat notification
        XCTAssertTrue(ingest([stale, s2Working]).isEmpty)
        XCTAssertTrue(ingest([waiting, s2Working]).isEmpty)

        // 4. Live turn completion (working -> finished / turn_completed) fires once
        XCTAssertTrue(ingest([working, s2Working]).isEmpty)
        XCTAssertEqual(ingest([turnDone, s2Working]).map(\.state), [.finished])
        XCTAssertTrue(ingest([turnDone, s2Working]).isEmpty)

        // 5. Already-read completion (completionRead == true) NEVER fires a false notification
        XCTAssertTrue(ingest([working, s2Working]).isEmpty)
        XCTAssertTrue(ingest([completionReadDone, s2Working]).isEmpty)

        // 6. Normal terminal exit (working -> finished / exited) NEVER fires a false completion notification,
        //    even when retained by a persistent Host entry!
        XCTAssertTrue(ingest([working, s2Working]).isEmpty)
        XCTAssertTrue(ingest([exited, s2Working], hosts: ResolvedSnapshotHosts(persistentHostSessionIDs: ["claude:s1"])).isEmpty)

        // 7. Error transition (working -> error) fires once
        XCTAssertEqual(ingest([crashed]).map(\.id), ["claude:s2"])
        XCTAssertTrue(ingest([crashed]).isEmpty)
    }

    // MARK: - Seam 4: Node Resolution, Runtime Sync & Supervised Daemon Lifeline + Reconnect



    private static func runRealClaudeHook(
        nodePath: String,
        runtimeDir: URL,
        socketPath: String,
        payload: String
    ) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodePath)
        proc.arguments = [
            runtimeDir.appendingPathComponent("bin/agent-monitor.js").path,
            "hook",
            "claude"
        ]
        var env = ProcessInfo.processInfo.environment
        env["AGENT_MONITOR_SOCKET"] = socketPath
        env["AGENT_MONITOR_DISABLED"] = nil
        proc.environment = env
        let inPipe = Pipe()
        inPipe.fileHandleForWriting.write(Data(payload.utf8))
        try? inPipe.fileHandleForWriting.close()
        proc.standardInput = inPipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
    }

    // MARK: - Seam 5: Isolated 4-Harness Health Check, Preview, Backup, Setup, Uninstall & Settings Search


    // MARK: - Helpers

    private static func singleInstanceAggregate(
        id: String,
        harness: DeckHarness,
        state: DeckState,
        reason: String,
        lifecycle: MonitorLifecycle,
        cwd: String,
        title: String,
        stateSince: String,
        updatedAt: String,
        turnGeneration: Int,
        blockers: [MonitorPendingBlocker] = [],
        errorMessage: String? = nil
    ) -> MonitorSessionAggregate {
        let inst = MonitorInstanceState(
            instanceId: id,
            sessionId: id,
            harness: harness,
            primaryState: state,
            reason: reason,
            lifecycle: lifecycle,
            stateSince: stateSince,
            lastSeenAt: updatedAt,
            turnGeneration: turnGeneration,
            pendingBlockers: blockers,
            metadata: MonitorInstanceMetadata(cwd: cwd, title: title),
            errorMessage: errorMessage
        )
        return MonitorSessionAggregate(
            sessionId: id,
            harness: harness,
            rootInstanceId: id,
            aggregatedState: state,
            rootState: state,
            rootReason: reason,
            updatedAt: updatedAt,
            instances: [inst]
        )
    }
}

private final class ControlledMonitorStream: AgentMonitorStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<AgentMonitorStreamEvent>.Continuation?

    func events() -> AsyncStream<AgentMonitorStreamEvent> {
        AsyncStream { cont in
            lock.withLock { continuation = cont }
        }
    }

    func emit(_ event: AgentMonitorStreamEvent) {
        let cont = lock.withLock { continuation }
        cont?.yield(event)
    }

    func stop() {
        let cont: AsyncStream<AgentMonitorStreamEvent>.Continuation? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        cont?.finish()
    }

    func stopSynchronously(timeoutMilliseconds: Int) {
        stop()
    }
}
