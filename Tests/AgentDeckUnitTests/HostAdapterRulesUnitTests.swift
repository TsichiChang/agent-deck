@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import Carbon.HIToolbox
import Foundation
import SQLite3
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

final class HostAdapterRulesUnitTests: XCTestCase {

    // MARK: - 1. MacAppActivation Shared Bundle Matching & Resolution

    func testMacAppActivationMatchesApplicationsUsingHostDescriptorAndSubBundles() {
        // Exact bundle match
        XCTAssertTrue(MacAppActivation.matchesApplication(
            bundleIdentifier: "com.openai.codex",
            localizedName: "Codex",
            targetBundleIdentifier: "com.openai.codex"
        ))

        // T3 delimited prefix + app-name matching
        XCTAssertTrue(MacAppActivation.matchesApplication(
            bundleIdentifier: "com.t3tools.t3code.beta",
            localizedName: "Other",
            targetBundleIdentifier: "com.t3tools.t3code"
        ))
        XCTAssertTrue(MacAppActivation.matchesApplication(
            bundleIdentifier: "com.t3tools.t3code-nightly",
            localizedName: nil,
            targetBundleIdentifier: "com.t3tools.t3code"
        ))
        XCTAssertTrue(MacAppActivation.matchesApplication(
            bundleIdentifier: "com.custom.wrapper",
            localizedName: "T3 Code (Beta)",
            targetBundleIdentifier: "com.t3tools.t3code"
        ))

        // VS Code Insiders via descriptor prefix mode
        XCTAssertTrue(MacAppActivation.matchesApplication(
            bundleIdentifier: "com.microsoft.VSCodeInsiders",
            localizedName: "Code - Insiders",
            targetBundleIdentifier: "com.microsoft.VSCode"
        ))

        // Dotted sub-bundle matches; unrelated prefix does not
        XCTAssertTrue(MacAppActivation.matchesApplication(
            bundleIdentifier: "com.example.tool.helper",
            localizedName: nil,
            targetBundleIdentifier: "com.example.tool"
        ))
        XCTAssertFalse(MacAppActivation.matchesApplication(
            bundleIdentifier: "com.example.toolbelt",
            localizedName: nil,
            targetBundleIdentifier: "com.example.tool"
        ))
    }


    // MARK: - 2. HostDescriptor-Driven Classification Parity & DSH Isolation

    func testHostDescriptorDrivenClassificationPreservesCursorPriorityVSCodeMarkersZeroPaneAndZedFlag() throws {
        let inspector = Wave3StaticProcessInspector(table: [
            // Cursor with BOTH CURSOR_TRACE_ID and VS Code markers -> Cursor wins
            101: .init(
                pid: 101,
                ppid: 1,
                routingEnv: [
                    "CURSOR_TRACE_ID": "trace-xyz",
                    "TERM_PROGRAM": "vscode",
                    "VSCODE_PID": "999",
                    "VSCODE_IPC_HOOK_CLI": "/tmp/cursor-ipc.sock"
                ]
            ),
            // Cursor via bundle ancestry ONLY (no CURSOR_TRACE_ID) + VS Code env -> Cursor wins
            102: .init(
                pid: 102,
                ppid: 1002,
                routingEnv: ["TERM_PROGRAM": "vscode", "VSCODE_PID": "998"]
            ),
            1002: .init(
                pid: 1002,
                ppid: 1,
                bundleIdentifier: "com.todesktop.230313mzl4w4u92",
                localizedAppName: "Cursor"
            ),
            // VS Code with scrubbed TERM_PROGRAM, matched via HostDescriptor VSCODE_IPC_HOOK_CLI marker
            103: .init(
                pid: 103,
                ppid: 1,
                routingEnv: ["VSCODE_IPC_HOOK_CLI": "/tmp/vscode-ipc.sock"]
            ),
            // VS Code Insiders matched via bundle prefix
            104: .init(
                pid: 104,
                ppid: 1,
                bundleIdentifier: "com.microsoft.VSCodeInsiders"
            ),
            // Ghostty inheriting leaked VSCODE_PID must stay status-only Ghostty, not VS Code
            105: .init(
                pid: 105,
                ppid: 1,
                routingEnv: ["TERM_PROGRAM": "ghostty", "VSCODE_PID": "777"],
                bundleIdentifier: "com.mitchellh.ghostty"
            ),
            // Zed: ZED_TERM=true matches, ZED_TERM=false must NOT classify as Zed
            106: .init(pid: 106, ppid: 1, routingEnv: ["ZED_TERM": "true"]),
            107: .init(pid: 107, ppid: 1, routingEnv: ["ZED_TERM": "false"]),
            // WezTerm with 0-indexed pane ID ("0" must remain valid!)
            108: .init(
                pid: 108,
                ppid: 1,
                routingEnv: ["WEZTERM_PANE": "0", "WEZTERM_UNIX_SOCKET": "/tmp/wez.sock"]
            ),
            // cmux falling back to CMUX_SURFACE_ID when CMUX_PANE_ID is omitted
            109: .init(
                pid: 109,
                ppid: 1,
                routingEnv: [
                    "CMUX_WORKSPACE_ID": "ws-alpha",
                    "CMUX_SURFACE_ID": "surf-9",
                    "CMUX_SOCKET_PATH": "/tmp/cmux-9.sock"
                ]
            ),
            // tmux with pane %0 and outer Ghostty bundle
            110: .init(
                pid: 110,
                ppid: 1110,
                routingEnv: ["TMUX_PANE": "%0", "TMUX": "/tmp/tmux-501/default,12,0"]
            ),
            1110: .init(pid: 1110, ppid: 1, bundleIdentifier: "com.mitchellh.ghostty")
        ])

        let resolver = HostResolver(t3Host: .unavailable(), processInspector: inspector)
        let claude = try XCTUnwrap(DeckHarness(rawValue: "claude"))

        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-25T10:00:00Z",
            sessions: [
                makeAggregate(id: "claude:cur-env", harness: claude, cwd: "/tmp/cur-1", pid: 101),
                makeAggregate(id: "claude:cur-bundle", harness: claude, cwd: "/tmp/cur-2", pid: 102),
                makeAggregate(id: "claude:vsc-ipc", harness: claude, cwd: "/tmp/vsc-1", pid: 103),
                makeAggregate(id: "claude:vsc-insiders", harness: claude, cwd: "/tmp/vsc-2", pid: 104),
                makeAggregate(id: "claude:ghostty-leaked-vsc", harness: claude, cwd: "/tmp/ghostty", pid: 105),
                makeAggregate(id: "claude:zed-true", harness: claude, cwd: "/tmp/zed-1", pid: 106),
                makeAggregate(id: "claude:zed-false", harness: claude, cwd: "/tmp/zed-2", pid: 107),
                makeAggregate(id: "claude:wez-zero", harness: claude, cwd: "/tmp/wez", pid: 108),
                makeAggregate(id: "claude:cmux-surf", harness: claude, cwd: "/tmp/cmux", pid: 109),
                makeAggregate(id: "claude:tmux-zero", harness: claude, cwd: "/tmp/tmux", pid: 110)
            ]
        )

        let hosts = resolver.resolveHosts(for: snapshot, t3Enabled: false).hostsBySessionID
        XCTAssertEqual(hosts["claude:cur-env"], .cursor(workspacePath: "/tmp/cur-1"))
        XCTAssertEqual(hosts["claude:cur-bundle"], .cursor(workspacePath: "/tmp/cur-2"))
        XCTAssertEqual(hosts["claude:vsc-ipc"], .vscode(workspacePath: "/tmp/vsc-1"))
        XCTAssertEqual(hosts["claude:vsc-insiders"], .vscode(workspacePath: "/tmp/vsc-2"))
        XCTAssertEqual(
            hosts["claude:ghostty-leaked-vsc"],
            .statusOnly(kind: .ghostty, terminalName: "Ghostty", bundleId: "com.mitchellh.ghostty")
        )
        XCTAssertEqual(hosts["claude:zed-true"], .zed(workspacePath: "/tmp/zed-1"))
        XCTAssertEqual(hosts["claude:zed-false"]?.kind, .unknownTerminal)
        XCTAssertEqual(hosts["claude:wez-zero"], .wezterm(paneId: "0", unixSocket: "/tmp/wez.sock"))
        XCTAssertEqual(
            hosts["claude:cmux-surf"],
            .cmux(workspaceId: "ws-alpha", paneId: "surf-9", socketPath: "/tmp/cmux-9.sock")
        )
        XCTAssertEqual(
            hosts["claude:tmux-zero"],
            .tmux(paneId: "%0", socketPath: "/tmp/tmux-501/default", outerAppBundleId: "com.mitchellh.ghostty")
        )
    }


    // MARK: - 3. T3SQLiteStore Single Shared WAL Cache & ADR-0002


    // MARK: - 4. T3AvailabilityProbe, T3ActionClient & T3ShortcutForwarder



    // MARK: - 5. HostResolver processCache TTL & LRU Eviction Hygiene

    func testHostResolverProcessCachePrunesExpiredInactiveEntriesAndEnforcesLRUCapacity() throws {
        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var current: Date
            init(_ start: Date) { self.current = start }
            var now: Date { lock.withLock { current } }
            func advance(by seconds: TimeInterval) {
                lock.withLock { current = current.addingTimeInterval(seconds) }
            }
        }

        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let clock = ClockBox(start)
        var table: [Int: ProcessEnvironmentSnapshot] = [:]
        for pid in 200...210 {
            table[pid] = ProcessEnvironmentSnapshot(pid: pid, ppid: 1, routingEnv: ["ZED_TERM": "true"])
        }
        let inspector = Wave3StaticProcessInspector(table: table)
        let claude = try XCTUnwrap(DeckHarness(rawValue: "claude"))

        let resolver = HostResolver(
            t3Host: .unavailable(),
            processInspector: inspector,
            nowProvider: { clock.now },
            maxCachedProcesses: 3,
            processCacheTTL: 30
        )

        // Step 1: Populate 3 active processes (pids 200, 201, 202) -> fills cache to capacity 3.
        let snap1 = MonitorSnapshot(
            capturedAt: "2026-12-25T10:00:00Z",
            sessions: [200, 201, 202].map { (pid: Int) in
                makeAggregate(id: "claude:p-\(pid)", harness: claude, cwd: "/tmp/w-\(pid)", pid: pid)
            }
        )
        _ = resolver.resolveHosts(for: snap1, t3Enabled: false)
        XCTAssertEqual(resolver.cachedProcessCount, 3)
        XCTAssertEqual(inspector.totalCallCount, 3)

        // Step 2: Advance 10s (within TTL) and touch pid 200 only -> pids 201, 202 stay warm transiently,
        //         and pid 200 hits cache with 0 inspector calls.
        clock.advance(by: 10)
        let snap2 = MonitorSnapshot(
            capturedAt: "2026-12-25T10:00:10Z",
            sessions: [makeAggregate(id: "claude:p-200", harness: claude, cwd: "/tmp/w-200", pid: 200)]
        )
        _ = resolver.resolveHosts(for: snap2, t3Enabled: false)
        XCTAssertEqual(resolver.cachedProcessCount, 3)
        XCTAssertEqual(inspector.totalCallCount, 3)

        // Step 3: Introduce 2 brand-new processes (203, 204) while 200 stays active -> LRU evicts inactive 201 & 202,
        //         keeping cache strictly bounded at maxCachedProcesses (3).
        let snap3 = MonitorSnapshot(
            capturedAt: "2026-12-25T10:00:15Z",
            sessions: [200, 203, 204].map { (pid: Int) in
                makeAggregate(id: "claude:p-\(pid)", harness: claude, cwd: "/tmp/w-\(pid)", pid: pid)
            }
        )
        _ = resolver.resolveHosts(for: snap3, t3Enabled: false)
        XCTAssertEqual(resolver.cachedProcessCount, 3, "LRU pruning must strictly enforce maxCachedProcesses")
        XCTAssertEqual(inspector.totalCallCount, 5, "Only new pids 203 & 204 should trigger process inspection")

        // Step 4: Advance 35s (> 30s TTL) keeping only pid 200 active -> inactive 203 & 204 expire and are evicted,
        //         while active pid 200 refreshes its timestamp without re-inspecting!
        clock.advance(by: 35)
        _ = resolver.resolveHosts(for: snap2, t3Enabled: false)
        XCTAssertEqual(resolver.cachedProcessCount, 1, "Inactive entries older than processCacheTTL must be evicted")
        XCTAssertEqual(inspector.totalCallCount, 5, "Continuously active pid 200 must stay cached across TTL")
    }

    // MARK: - 6. AgentMonitorRuntimeSync Lockfile & node_modules Hash Sensitivity


    // MARK: - 7. MemoizingProcessInspector & WorkspaceHostProbe Parsers

    func testMemoizingProcessInspectorCachesBothPresentAndMissingPIDs() {
        let base = Wave3StaticProcessInspector(table: [
            42: .init(pid: 42, ppid: 1, routingEnv: ["ZED_TERM": "true"])
        ])
        let memoized = MemoizingProcessInspector(base: base)

        XCTAssertEqual(memoized.inspectProcess(pid: 42)?.routingEnv["ZED_TERM"], "true")
        XCTAssertEqual(memoized.inspectProcess(pid: 42)?.routingEnv["ZED_TERM"], "true")
        XCTAssertNil(memoized.inspectProcess(pid: 999))
        XCTAssertNil(memoized.inspectProcess(pid: 999))

        XCTAssertEqual(base.callCount(for: 42), 1)
        XCTAssertEqual(base.callCount(for: 999), 1, "Negative (nil) PID lookup must also be memoized")
    }

    func testWorkspaceHostProbeParsesMultiplexerOutputsAndDiscoversCmuxViaCWD() {
        let wezJSON = Data(#"[{"pane_id":0,"cwd":"file:///tmp/wez-ws"}]"#.utf8)
        let wezEntries = SystemWorkspaceHostProbe.parseWezTermPanes(data: wezJSON)
        XCTAssertEqual(
            wezEntries,
            [.init(workspacePath: "/tmp/wez-ws", host: .wezterm(paneId: "0", unixSocket: nil))]
        )

        let kittyJSON = Data(#"[{"tabs":[{"windows":[{"id":7,"cwd":"/tmp/kitty-ws"}]}]}]"#.utf8)
        let kittyEntries = SystemWorkspaceHostProbe.parseKittyWindows(data: kittyJSON)
        XCTAssertEqual(
            kittyEntries,
            [.init(workspacePath: "/tmp/kitty-ws", host: .kitty(windowId: "7", listenOn: nil))]
        )

        // cmux discovered from Darwin process CWD inspection outranks lower-specificity editors.
        let inspector = Wave3StaticProcessInspector(table: [
            301: .init(
                pid: 301,
                ppid: 1,
                routingEnv: ["CMUX_WORKSPACE_ID": "ws-1", "CMUX_PANE_ID": "p-2", "CMUX_SOCKET_PATH": "/tmp/c.sock"]
            ),
            302: .init(pid: 302, ppid: 1, routingEnv: ["TERM_PROGRAM": "vscode"])
        ])
        let probe = SystemWorkspaceHostProbe(
            processInspector: inspector,
            synchronousRefresh: true,
            listProcessCWDs: { [(301, "/tmp/cmux-repo"), (302, "/tmp/cmux-repo")] },
            listMultiplexerEntries: { [] }
        )
        XCTAssertEqual(
            probe.resolveHost(forWorkspacePath: "/tmp/cmux-repo"),
            .cmux(workspaceId: "ws-1", paneId: "p-2", socketPath: "/tmp/c.sock")
        )
    }

    // MARK: - Helpers

    private func makeAggregate(
        id: String,
        harness: DeckHarness,
        cwd: String,
        pid: Int?
    ) -> MonitorSessionAggregate {
        MonitorSessionAggregate(
            sessionId: id,
            harness: harness,
            rootInstanceId: id,
            aggregatedState: .working,
            rootState: .working,
            rootReason: "running",
            instances: [
                MonitorInstanceState(
                    instanceId: id,
                    sessionId: id,
                    harness: harness,
                    primaryState: .working,
                    reason: "running",
                    lifecycle: .alive,
                    process: pid.map { .init(pid: $0, startedAt: "2026-12-25T10:00:00Z") },
                    metadata: .init(cwd: cwd)
                )
            ]
        )
    }

    private func createMinimalT3Database(
        at path: String,
        nativeId: String,
        threadId: String,
        workspacePath: String
    ) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        // Deliberately omits any `status` column to enforce ADR-0002.
        let sql = """
        CREATE TABLE projection_projects (
            project_id TEXT PRIMARY KEY,
            workspace_root TEXT,
            updated_at TEXT,
            archived_at TEXT,
            deleted_at TEXT
        );
        CREATE TABLE orchestration_v2_projection_threads (
            thread_id TEXT PRIMARY KEY,
            project_id TEXT,
            title TEXT,
            payload_json TEXT,
            archived_at TEXT,
            deleted_at TEXT
        );
        CREATE TABLE orchestration_v2_projection_provider_threads (
            thread_id TEXT,
            driver TEXT,
            provider_session_id TEXT,
            payload_json TEXT,
            updated_at TEXT,
            last_run_ordinal INTEGER
        );
        INSERT INTO projection_projects VALUES ('proj-a', '\(workspacePath)', '2026-12-25T10:00:00Z', NULL, NULL);
        INSERT INTO orchestration_v2_projection_threads VALUES ('\(threadId)', 'proj-a', 'Thread A', '{}', NULL, NULL);
        INSERT INTO orchestration_v2_projection_provider_threads VALUES ('\(threadId)', 'claude', '\(nativeId)', '{}', '2026-12-25T10:00:00Z', 1);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }
}

private final class Wave3StaticProcessInspector: ProcessInspecting, @unchecked Sendable {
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

    var totalCallCount: Int {
        lock.withLock { counts.values.reduce(0, +) }
    }
}

private final class Wave3CountingWorkspaceHostProbe: WorkspaceHostProbing, @unchecked Sendable {
    private let lock = NSLock()
    private let host: DeckHost?
    private var calls = 0

    init(host: DeckHost?) {
        self.host = host
    }

    var callCount: Int {
        lock.withLock { calls }
    }

    func resolveHost(forWorkspacePath workspacePath: String) -> DeckHost? {
        lock.withLock { calls += 1 }
        return host
    }
}

private final class Wave3RecordingT3SystemBackend: T3SystemBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _lastCLIArgs: [String] = []
    @MainActor var postedKeyCodes: [CGKeyCode] = []

    var lastCLIArgs: [String] {
        lock.withLock { _lastCLIArgs }
    }

    func isExecutableFile(atPath path: String) -> Bool { true }

    func runCLI(
        executable: String,
        arguments: [String],
        stdinData: Data?,
        timeout: TimeInterval,
        gracePeriod: TimeInterval
    ) async throws -> SubprocessOutput {
        lock.withLock { _lastCLIArgs = arguments }
        return SubprocessOutput(
            exitCode: 0,
            stdout: Data(#"{"threadId":"thr-new-1","delivery":"queued"}"#.utf8)
        )
    }

    @MainActor func activateT3App(fallbackAppURL: URL?) async -> Bool { true }
    @MainActor func isAccessibilityTrusted(prompt: Bool) -> Bool { true }
    @MainActor func postCommandKeyShortcut(keyCode: CGKeyCode) async -> Bool {
        postedKeyCodes.append(keyCode)
        return true
    }
}
