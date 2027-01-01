@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import Darwin
import Foundation
import SQLite3
import AgentDeckTestSupport
import XCTest

final class MonitorStreamAndProtocolUnitTests: XCTestCase {

    // MARK: - 1. Coalescing Monitor Stream Backpressure

    func testCoalescingMonitorEventStreamDropsSupersededSnapshotsWhilePreservingLifecycleEvents() async {
        let channel = CoalescingMonitorEventStream(maxBufferedSnapshots: 1)
        let stream = channel.makeStream()

        // Producer bursts while consumer has not started reading yet.
        channel.yield(.connected)
        for idx in 1...25 {
            channel.yield(.snapshot(MonitorSnapshot(capturedAt: "snap-\(idx)", sessions: [])))
        }
        channel.yield(.disconnected(reason: "eof"))
        channel.finish()

        var received: [AgentMonitorStreamEvent] = []
        for await event in stream {
            received.append(event)
        }

        XCTAssertEqual(received, [
            .connected,
            .snapshot(MonitorSnapshot(capturedAt: "snap-25", sessions: [])),
            .disconnected(reason: "eof")
        ])
        XCTAssertEqual(channel.coalescedSnapshotCount, 24)
    }

    func testCoalescingMonitorEventStreamRespectsWindowSizeAndPreservesMultiReconnectLifecycle() async {
        let channel = CoalescingMonitorEventStream(maxBufferedSnapshots: 2)
        let stream = channel.makeStream()

        channel.yield(.connected)
        channel.yield(.snapshot(MonitorSnapshot(capturedAt: "s1", sessions: [])))
        channel.yield(.snapshot(MonitorSnapshot(capturedAt: "s2", sessions: [])))
        channel.yield(.snapshot(MonitorSnapshot(capturedAt: "s3", sessions: [])))
        channel.yield(.disconnected(reason: "drop"))
        channel.yield(.connected)
        channel.yield(.snapshot(MonitorSnapshot(capturedAt: "s4", sessions: [])))
        channel.finish()

        var received: [AgentMonitorStreamEvent] = []
        for await event in stream {
            received.append(event)
        }

        XCTAssertEqual(received, [
            .connected,
            .snapshot(MonitorSnapshot(capturedAt: "s3", sessions: [])),
            .disconnected(reason: "drop"),
            .connected,
            .snapshot(MonitorSnapshot(capturedAt: "s4", sessions: []))
        ])
        XCTAssertEqual(channel.coalescedSnapshotCount, 2)
    }

    // MARK: - 2. MonitorDaemon Structured Stderr Parsing, Oversized Line Cap & Decode Diagnostics

    func testMonitorDaemonParsesStructuredJSONStderrMessages() {
        let eaddrInUse = Data(#"{"agentdeck_error":"EADDRINUSE","message":"listen EADDRINUSE"}"#.utf8)
        XCTAssertEqual(
            MonitorDaemon.parseDisconnectReason(exitStatus: 75, stderrData: eaddrInUse),
            "agent-monitor 观测端口已被外部进程占用（EADDRINUSE），等待重连。"
        )
        XCTAssertEqual(
            MonitorDaemon.parseDisconnectReason(exitStatus: 1, stderrData: eaddrInUse),
            "agent-monitor 观测端口已被外部进程占用（EADDRINUSE），等待重连。"
        )

        let listenFailed = Data(#"{"agentdeck_error":"LISTEN_FAILED","message":"Use a private directory (0700)"}"#.utf8)
        XCTAssertEqual(
            MonitorDaemon.parseDisconnectReason(exitStatus: 1, stderrData: listenFailed),
            "agent-monitor 观测流中断：Use a private directory (0700)"
        )

        let customCode = Data("warning line\n{\"agentdeck_error\":\"EACCES\",\"message\":\"permission denied\"}\n".utf8)
        XCTAssertEqual(
            MonitorDaemon.parseDisconnectReason(exitStatus: 1, stderrData: customCode),
            "agent-monitor 观测流中断（EACCES）：permission denied"
        )

        let plain = Data("fixture stopped\n".utf8)
        XCTAssertEqual(
            MonitorDaemon.parseDisconnectReason(exitStatus: 2, stderrData: plain),
            "agent-monitor 观测流中断：fixture stopped"
        )
    }


    // MARK: - 3. MonitorSubscription Initial Prepare Retry & Non-Blocking Stop



    // MARK: - 4. SubprocessRunner PATH Fix, Async Cancellation & Process-Group Isolation



    // MARK: - 5. AgentMonitorSetupService Cancellation & Tolerant Enum Decoding


    func testSetupStatusAndFileActionDecodeUnknownFutureValuesTolerantly() throws {
        let decoder = JSONDecoder()

        let knownStatus = try decoder.decode(HarnessHealthStatus.self, from: Data(#""installed""#.utf8))
        XCTAssertEqual(knownStatus, .installed)

        let futureStatus = try decoder.decode(HarnessHealthStatus.self, from: Data(#""needs_migration_v2""#.utf8))
        XCTAssertEqual(futureStatus, .outdated)

        let knownAction = try decoder.decode(HarnessFileAction.self, from: Data(#""create""#.utf8))
        XCTAssertEqual(knownAction, .create)

        let futureAction = try decoder.decode(HarnessFileAction.self, from: Data(#""symlink""#.utf8))
        XCTAssertEqual(futureAction, .skip)
    }

    // MARK: - 6. Upward Vendor Runtime Discovery & NodeRuntimeResolver Short-Circuit



    // MARK: - 7. SystemWorkspaceHostProbe Ancestor Memoization & Codex Single-Load Per Snapshot

    func testSystemWorkspaceHostProbeMemoizesSharedAncestorsWithinARefreshCycle() {
        final class CountingProcessInspector: ProcessInspecting, @unchecked Sendable {
            private let lock = NSLock()
            private let table: [Int: ProcessEnvironmentSnapshot]
            private var counts: [Int: Int] = [:]

            init(table: [Int: ProcessEnvironmentSnapshot]) {
                self.table = table
            }

            func inspectProcess(pid: Int) -> ProcessEnvironmentSnapshot? {
                lock.withLock { counts[pid, default: 0] += 1 }
                return table[pid]
            }

            func callCount(for pid: Int) -> Int {
                lock.withLock { counts[pid] ?? 0 }
            }
        }

        // 5 leaf worker processes sharing the exact same shell (pid 50) -> Cursor (pid 10) ancestry.
        var table: [Int: ProcessEnvironmentSnapshot] = [
            10: ProcessEnvironmentSnapshot(pid: 10, ppid: 1, bundleIdentifier: "com.todesktop.230313mzl4w4u92", localizedAppName: "Cursor"),
            50: ProcessEnvironmentSnapshot(pid: 50, ppid: 10, routingEnv: ["TERM_PROGRAM": "vscode"]),
        ]
        var cwds: [(pid: Int, cwd: String)] = []
        for leaf in 101...105 {
            table[leaf] = ProcessEnvironmentSnapshot(pid: leaf, ppid: 50)
            cwds.append((pid: leaf, cwd: "/tmp/shared-workspace"))
        }

        let snapshotCWDs = cwds
        let inspector = CountingProcessInspector(table: table)
        let probe = SystemWorkspaceHostProbe(
            processInspector: inspector,
            synchronousRefresh: true,
            listProcessCWDs: { snapshotCWDs },
            listMultiplexerEntries: { [] }
        )

        let resolved = probe.resolveHost(forWorkspacePath: "/tmp/shared-workspace")
        XCTAssertEqual(resolved, .cursor(workspacePath: "/tmp/shared-workspace"))
        XCTAssertEqual(inspector.callCount(for: 50), 1, "Shared shell ancestor must be inspected once per refresh cycle")
        XCTAssertEqual(inspector.callCount(for: 10), 1, "Shared app ancestor must be inspected once per refresh cycle")
        for leaf in 101...105 {
            XCTAssertEqual(inspector.callCount(for: leaf), 1)
        }
    }

}
