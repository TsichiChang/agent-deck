@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import Foundation
import XCTest

final class HermesEndToEndTests: XCTestCase {
    @MainActor
    func testHermesPreviewInstallLivePythonHeartbeatClearsRestartReminderAndSymmetricUninstall() async throws {
        let fm = FileManager.default
        let shortRoot = URL(fileURLWithPath: "/tmp/ad-hm-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let fakeHome = shortRoot.appendingPathComponent("home", isDirectory: true)
        let syncedDir = shortRoot.appendingPathComponent("synced", isDirectory: true)
        let fakeBin = shortRoot.appendingPathComponent("bin", isDirectory: true)
        let socketDir = shortRoot.appendingPathComponent("sock", isDirectory: true)
        let socketPath = socketDir.appendingPathComponent("ingest.sock").path
        try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try fm.createDirectory(at: socketDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: shortRoot) }

        // Pre-populate ~/.hermes/config.yaml and ~/.hermes/profiles/work/config.yaml — both must remain untouched
        let hermesHome = fakeHome.appendingPathComponent(".hermes", isDirectory: true)
        let configYamlURL = hermesHome.appendingPathComponent("config.yaml")
        let profileConfigURL = hermesHome.appendingPathComponent("profiles/work/config.yaml")
        try fm.createDirectory(at: profileConfigURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let originalConfigYaml = "model: claude-sonnet-4\n"
        let originalProfileYaml = "profile: work\n"
        try Data(originalConfigYaml.utf8).write(to: configYamlURL)
        try Data(originalProfileYaml.utf8).write(to: profileConfigURL)

        let fakeHermesCLI = fakeBin.appendingPathComponent("hermes")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeHermesCLI)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHermesCLI.path)

        let realNode = try XCTUnwrap(NodeRuntimeResolver.resolve())
        let runtime = AgentMonitorRuntime(
            configuration: .init(
                runtimeSync: AgentMonitorRuntimeSync(destinationDirectory: syncedDir),
                homeDir: fakeHome.path,
                nodeOverride: realNode,
                probeLoginShellPath: false
            )
        )
        let prepared = try await runtime.prepareAsync()
        XCTAssertTrue(fm.fileExists(atPath: syncedDir.appendingPathComponent("src/adapters/hermes.py").path))

        let catalog = prepared.harnessCatalog
        let hermesDef = try XCTUnwrap(catalog[.hermes])
        XCTAssertEqual(hermesDef.displayName, "Hermes")
        XCTAssertEqual(hermesDef.shortLabel, "Hermes")
        XCTAssertNotNil(hermesDef.setupHint?.nonEmptyTrimmed)
        XCTAssertTrue(hermesDef.requiresHostRestartAfterSetup)
        XCTAssertTrue(SettingsSearchIndex.search("Hermes", catalog: catalog).contains { $0.id == "harness-onboarding" })

        let setupService = runtime.makeSetupService(
            options: .init(isolateEnvironment: true, pathEnvOverride: fakeBin.path)
        )
        let monitorService = runtime.makeMonitorService(
            options: .init(
                socketPath: socketPath,
                watchedHarnesses: [],
                scanIntervalMilliseconds: 5000,
                enableT3AcpScan: false
            )
        )

        let store = DeckStore(
            monitor: monitorService,
            t3Host: .unavailable(),
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: .unavailable()),
            harnessCatalog: catalog
        )

        let onboarding = HarnessOnboardingController(service: setupService)
        store.attachHarnessOnboarding(onboarding)

        // 1. Inspect -> preview -> confirm setup for Hermes
        await onboarding.refresh()
        let beforeItem = try XCTUnwrap(onboarding.report?.harnesses.first { $0.harness == .hermes })
        XCTAssertEqual(beforeItem.status, .notInstalled)
        XCTAssertEqual(beforeItem.executablePath, fakeHermesCLI.path)
        XCTAssertTrue(beforeItem.defaultSelected)

        await onboarding.previewSetup(for: [.hermes])
        let confirmation = try XCTUnwrap(onboarding.activePreviewConfirmation)
        XCTAssertEqual(confirmation.restartRequiredHarnesses, [.hermes])
        XCTAssertEqual(confirmation.plan.files.map(\.action), [.create, .create])

        let pluginDir = hermesHome.appendingPathComponent("plugins/agent-monitor", isDirectory: true)
        XCTAssertFalse(fm.fileExists(atPath: pluginDir.path), "Preview must not write to disk")

        let confirmed = await onboarding.confirmActivePreview()
        XCTAssertTrue(confirmed)
        XCTAssertNil(onboarding.errorMessage)
        XCTAssertEqual(onboarding.pendingRestartHarnesses, [.hermes])
        XCTAssertTrue(store.onboardingSlice.projection.hasPendingHostRestarts)
        XCTAssertEqual(try String(contentsOf: configYamlURL, encoding: .utf8), originalConfigYaml)
        XCTAssertEqual(try String(contentsOf: profileConfigURL, encoding: .utf8), originalProfileYaml)
        XCTAssertFalse(fm.fileExists(atPath: hermesHome.appendingPathComponent("profiles/work/plugins").path))

        // 2. Start real daemon and run real python3 -I loading the installed Hermes plugin over real UDS
        store.startMonitoring()
        defer { store.stopMonitoring() }

        await TestSupport.waitUntil(timeout: .seconds(5)) { store.isMonitorConnected }
        XCTAssertTrue(store.isMonitorConnected, "Monitor daemon should connect on isolated UDS")

        let pluginInitPath = pluginDir.appendingPathComponent("__init__.py").path
        let pyScript = """
        import importlib.util, sys, time

        class FakeCtx:
            def __init__(self):
                self.hooks = {}
                self.unloads = []
            def process_role(self):
                return "cli"
            def register_hook(self, name, cb, **kw):
                self.hooks.setdefault(name, []).append(cb)
            def on_unload(self, cb):
                self.unloads.append(cb)
            def fire(self, name, **kw):
                for cb in self.hooks.get(name, []):
                    assert cb(**kw) is None

        spec = importlib.util.spec_from_file_location("hermes_plugins.agent_monitor", \(Self.pyStringLiteral(pluginInitPath)))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        ctx = FakeCtx()
        mod.register(ctx)

        ctx.fire("on_session_start", session_id="e2e-1", model="claude-sonnet-4", platform="cli", title="Hermes E2E")
        ctx.fire("pre_llm_call", session_id="e2e-1", turn_id="t1", user_message="SECRET_PROMPT", platform="cli")
        ctx.fire("pre_tool_call", session_id="e2e-1", tool_name="clarify", tool_call_id="ask-1", args={"questions": [{"question": "SECRET_Q"}]})
        ctx.fire("subagent_start", parent_session_id="e2e-1", parent_turn_id="t1", child_session_id="e2e-child", child_role="researcher", child_goal="SECRET_GOAL")
        time.sleep(0.35)
        ctx.fire("post_tool_call", session_id="e2e-1", tool_name="clarify", tool_call_id="ask-1", status="ok")
        ctx.fire("subagent_stop", parent_session_id="e2e-1", parent_turn_id="t1", child_session_id="e2e-child", child_status="completed")
        ctx.fire("on_session_end", session_id="e2e-1", completed=True, failed=False, interrupted=False, turn_exit_reason="completed", platform="cli")
        time.sleep(0.6)
        for cb in ctx.unloads:
            cb()
        """

        let pyProcess = Process()
        pyProcess.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        pyProcess.arguments = ["-I", "-c", pyScript]
        pyProcess.environment = [
            "PATH": "/usr/bin:/bin",
            "HOME": fakeHome.path,
            "AGENT_MONITOR_SOCKET": socketPath,
            "AGENT_MONITOR_DISABLED": "",
            "HERMES_INTERACTIVE": "1"
        ]
        let pyStderr = Pipe()
        pyProcess.standardError = pyStderr
        try pyProcess.run()

        // Live Hermes heartbeat clears pendingRestartHarnesses and projects aggregated session with delegate_task child into DeckStore
        await TestSupport.waitUntil(timeout: .seconds(6)) {
            onboarding.pendingRestartHarnesses.isEmpty
                && store.sessions.contains {
                    $0.id == "hermes:e2e-1"
                        && $0.harness == .hermes
                        && $0.instances.count >= 2
                        && $0.state == .finished
                }
        }
        pyProcess.waitUntilExit()
        let stderrText = String(data: pyStderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(pyProcess.terminationStatus, 0, "python3 plugin driver failed: \(stderrText)")
        XCTAssertTrue(onboarding.pendingRestartHarnesses.isEmpty, "Live Hermes heartbeat must clear pending restart reminder")

        let session = try XCTUnwrap(store.sessions.first { $0.id == "hermes:e2e-1" })
        XCTAssertEqual(session.harness, .hermes)
        XCTAssertEqual(session.title, "Hermes E2E")
        XCTAssertGreaterThanOrEqual(session.instances.count, 2, "delegate_task child must aggregate into parent Hermes session")
        XCTAssertEqual(session.process?.shared, false)
        XCTAssertTrue(session.instances.contains { $0.blindSpots.contains("approval_state") })

        // 3. Symmetric uninstall removes managed files and empty plugin directory
        await onboarding.previewUninstall(for: [.hermes])
        XCTAssertEqual(onboarding.activePreviewPlan?.operation, "uninstall")
        let uninstalled = await onboarding.confirmActivePreview()
        XCTAssertTrue(uninstalled)
        XCTAssertNil(onboarding.errorMessage)
        XCTAssertEqual(onboarding.report?.harnesses.first { $0.harness == .hermes }?.status, .notInstalled)
        XCTAssertFalse(fm.fileExists(atPath: pluginDir.path), "Empty plugin dir must be removed on uninstall")
        XCTAssertEqual(try String(contentsOf: configYamlURL, encoding: .utf8), originalConfigYaml)
        XCTAssertEqual(try String(contentsOf: profileConfigURL, encoding: .utf8), originalProfileYaml)
    }

    @MainActor
    func testHermesFilterAttentionQueueAndAllSevenJumpablePlusThreeReadOnlyHosts() async throws {
        let inspector = HermesStaticProcessInspector(processes: [
            // 7 jumpable hosts
            2101: .init(pid: 2101, ppid: 2100, routingEnv: [:]),
            2100: .init(pid: 2100, ppid: 2099, routingEnv: ["TMUX": "/tmp/tmux-501/default,123,0", "TMUX_PANE": "%7"]),
            2099: .init(pid: 2099, ppid: 1, routingEnv: [:], bundleIdentifier: "com.github.wez.wezterm"),
            2102: .init(pid: 2102, ppid: 1, routingEnv: [
                "CMUX_WORKSPACE_ID": "ws-hm",
                "CMUX_PANE_ID": "pane-hm",
                "CMUX_SOCKET_PATH": "/tmp/cmux-hm.sock"
            ]),
            2103: .init(pid: 2103, ppid: 1, routingEnv: [
                "WEZTERM_PANE": "9",
                "WEZTERM_UNIX_SOCKET": "/tmp/wez-hm.sock"
            ]),
            2104: .init(pid: 2104, ppid: 1, routingEnv: [
                "KITTY_WINDOW_ID": "31",
                "KITTY_LISTEN_ON": "unix:/tmp/kitty-hm.sock"
            ]),
            2105: .init(pid: 2105, ppid: 1, routingEnv: ["TERM_PROGRAM": "vscode"]),
            2106: .init(pid: 2106, ppid: 1, routingEnv: [
                "CURSOR_TRACE_ID": "trace-hm",
                "TERM_PROGRAM": "vscode"
            ]),
            2107: .init(pid: 2107, ppid: 1, routingEnv: ["ZED_TERM": "true"]),
            // 3 read-only terminals
            2108: .init(pid: 2108, ppid: 1, routingEnv: ["TERM_PROGRAM": "Apple_Terminal"], bundleIdentifier: "com.apple.Terminal"),
            2109: .init(pid: 2109, ppid: 1, routingEnv: ["TERM_PROGRAM": "iTerm.app"], bundleIdentifier: "com.googlecode.iterm2"),
            2110: .init(pid: 2110, ppid: 1, routingEnv: ["TERM_PROGRAM": "ghostty"], bundleIdentifier: "com.mitchellh.ghostty"),
            // Shared daemon process (must degrade to observer, never jump)
            2111: .init(pid: 2111, ppid: 1, routingEnv: ["WEZTERM_PANE": "99", "WEZTERM_UNIX_SOCKET": "/tmp/wez-daemon.sock"])
        ])
        let workspaceProbe = HermesNeverWorkspaceProbe()
        let backend = HermesRecordingHostBackend()
        let resolver = HostResolver(
            t3Host: .unavailable(),
            codexOriginatorReader: .disabled,
            processInspector: inspector,
            workspaceHostProbe: workspaceProbe
        )
        let router = HostRouter(backend: backend, t3Host: .unavailable())
        let store = DeckStore(
            t3Host: .unavailable(),
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: resolver,
            hostRouter: router
        )

        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-30T10:05:00Z",
            sessions: [
                // Non-Hermes control session to verify Hermes dashboard filtering
                Self.makeHermesAggregate(id: "claude:other", harness: .claude, state: .working, reason: "running", cwd: "/tmp/claude", title: "Claude Work", pid: 2101),
                // Hermes sessions covering Attention Queue priority + all 10 host kinds + shared degradation
                Self.makeHermesAggregate(id: "hermes:tmux", state: .waitingInput, reason: "user_question", cwd: "/tmp/hm-tmux", title: "Hermes Clarify", pid: 2101),
                Self.makeHermesAggregate(id: "hermes:cmux", state: .error, reason: "api_error", cwd: "/tmp/hm-cmux", title: "Hermes Error", pid: 2102),
                Self.makeHermesAggregate(id: "hermes:wezterm", state: .finished, reason: "turn_completed", cwd: "/tmp/hm-wez", title: "Hermes Done", pid: 2103),
                Self.makeHermesAggregate(id: "hermes:kitty", state: .working, reason: "running", cwd: "/tmp/hm-kitty", title: "Hermes Kitty", pid: 2104),
                Self.makeHermesAggregate(id: "hermes:vscode", state: .working, reason: "running", cwd: "/tmp/hm-vscode", title: "Hermes VSCode", pid: 2105),
                Self.makeHermesAggregate(id: "hermes:cursor", state: .working, reason: "running", cwd: "/tmp/hm-cursor", title: "Hermes Cursor", pid: 2106),
                Self.makeHermesAggregate(id: "hermes:zed", state: .working, reason: "running", cwd: "/tmp/hm-zed", title: "Hermes Zed", pid: 2107),
                Self.makeHermesAggregate(id: "hermes:terminal", state: .idle, reason: "initialized", cwd: "/tmp/hm-term", title: "Hermes Terminal", pid: 2108),
                Self.makeHermesAggregate(id: "hermes:iterm2", state: .idle, reason: "initialized", cwd: "/tmp/hm-iterm", title: "Hermes iTerm2", pid: 2109),
                Self.makeHermesAggregate(id: "hermes:ghostty", state: .idle, reason: "initialized", cwd: "/tmp/hm-ghostty", title: "Hermes Ghostty", pid: 2110),
                Self.makeHermesAggregate(id: "hermes:shared-gateway", state: .idle, reason: "initialized", cwd: "/tmp/hm-shared", title: "Hermes Shared", pid: 2111, shared: true)
            ]
        )

        store.ingestSnapshot(snapshot)

        // 1. Hermes dashboard filter isolates only Hermes sessions
        store.harnessFilter = .hermes
        XCTAssertFalse(store.visible.contains { $0.harness != .hermes })
        XCTAssertEqual(store.visible.count, 11)
        store.harnessFilter = nil

        // 2. Attention Queue orders waiting_input (clarify) -> error -> unseen finished
        XCTAssertEqual(
            store.attentionQueue.map(\.id),
            ["hermes:tmux", "hermes:cmux", "hermes:wezterm"]
        )

        let byID = Dictionary(uniqueKeysWithValues: store.sessions.map { ($0.id, $0) })

        // 3. All 7 jumpable hosts resolve and route deterministically via HostRouter
        let jumpable: [(String, DeckHostKind, String)] = [
            ("hermes:tmux", .tmux, "tmux"),
            ("hermes:cmux", .cmux, "cmux"),
            ("hermes:wezterm", .wezterm, "wezterm"),
            ("hermes:kitty", .kitty, "kitten"),
            ("hermes:vscode", .vscode, "code"),
            ("hermes:cursor", .cursor, "cursor"),
            ("hermes:zed", .zed, "zed")
        ]
        for (id, kind, executableSuffix) in jumpable {
            let session = try XCTUnwrap(byID[id])
            XCTAssertEqual(session.host.kind, kind, "Host kind mismatch for \(id)")
            XCTAssertTrue(session.host.supportsJump, "\(id) must support jump")
            XCTAssertFalse(session.host.supportsHostActions, "\(id) must stay read-only for Host Actions")
            backend.reset()
            let outcome = await router.jump(to: session, t3Enabled: false)
            guard case .jumped(let jumpedKind, _, _) = outcome else {
                XCTFail("Expected .jumped for \(id), got \(outcome)")
                continue
            }
            XCTAssertEqual(jumpedKind, kind)
            XCTAssertTrue(
                backend.cliCalls.contains { $0.executable.hasSuffix("/\(executableSuffix)") },
                "Expected CLI call /\(executableSuffix) for \(id), got \(backend.cliCalls)"
            )
        }

        // 4. All 3 read-only terminals stay read-only (zero jump commands executed)
        let readOnly: [(String, DeckHostKind)] = [
            ("hermes:terminal", .terminalApp),
            ("hermes:iterm2", .iterm2),
            ("hermes:ghostty", .ghostty)
        ]
        for (id, kind) in readOnly {
            let session = try XCTUnwrap(byID[id])
            XCTAssertEqual(session.host.kind, kind, "Read-only terminal kind mismatch for \(id)")
            XCTAssertFalse(session.host.supportsJump, "\(id) must remain read-only")
            backend.reset()
            let outcome = await router.jump(to: session, t3Enabled: false)
            if case .statusOnly = outcome {
                XCTAssertTrue(backend.cliCalls.isEmpty)
            } else {
                XCTFail("Expected .statusOnly for \(id), got \(outcome)")
            }
        }

        // 5. Shared process Hermes degrades to observer (never jumps, never queries WorkspaceHostProbe)
        let sharedSession = try XCTUnwrap(byID["hermes:shared-gateway"])
        XCTAssertEqual(sharedSession.host.kind, .observer)
        XCTAssertFalse(sharedSession.host.supportsJump)
        XCTAssertEqual(workspaceProbe.callCount, 0)
    }

    private static func pyStringLiteral(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func makeHermesAggregate(
        id: String,
        harness: DeckHarness = .hermes,
        state: DeckState,
        reason: String,
        cwd: String,
        title: String,
        pid: Int,
        shared: Bool = false
    ) -> MonitorSessionAggregate {
        let instance = MonitorInstanceState(
            instanceId: id,
            sessionId: id,
            harness: harness,
            primaryState: state,
            reason: reason,
            lifecycle: .alive,
            stateSince: "2026-12-30T10:00:00Z",
            lastSeenAt: "2026-12-30T10:05:00Z",
            turnGeneration: 1,
            pendingBlockers: state == .waitingInput
                ? [MonitorPendingBlocker(blockerId: "clarify:1", kind: "user_question", summary: nil, toolName: "clarify", requestedAt: "2026-12-30T10:04:00Z")]
                : [],
            blindSpots: ["approval_state"],
            process: MonitorProcessFingerprint(pid: pid, startedAt: "2026-12-30T10:00:00Z", shared: shared),
            metadata: MonitorInstanceMetadata(
                cwd: cwd,
                title: title,
                model: "claude-sonnet-4"
            ),
            toolName: state == .waitingInput ? "clarify" : nil
        )
        return MonitorSessionAggregate(
            sessionId: id,
            harness: harness,
            rootInstanceId: id,
            aggregatedState: state,
            rootState: state,
            rootReason: reason,
            hasDegradedNodes: state == .error,
            attentionInstances: (state == .waitingInput || state == .error) ? [id] : [],
            updatedAt: "2026-12-30T10:05:00Z",
            instances: [instance]
        )
    }
}

private final class HermesStaticProcessInspector: ProcessInspecting, @unchecked Sendable {
    let processes: [Int: ProcessEnvironmentSnapshot]
    init(processes: [Int: ProcessEnvironmentSnapshot]) { self.processes = processes }
    func inspectProcess(pid: Int) -> ProcessEnvironmentSnapshot? { processes[pid] }
}

private final class HermesNeverWorkspaceProbe: WorkspaceHostProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    var callCount: Int { lock.withLock { _callCount } }
    func resolveHost(forWorkspacePath workspacePath: String) -> DeckHost? {
        lock.withLock { _callCount += 1 }
        return .cursor(workspacePath: workspacePath)
    }
}

private final class HermesRecordingHostBackend: HostExecutionBackend, @unchecked Sendable {
    struct CLICall: Equatable, Sendable {
        let executable: String
        let arguments: [String]
    }
    private let lock = NSLock()
    private var _cliCalls: [CLICall] = []
    var cliCalls: [CLICall] { lock.withLock { _cliCalls } }

    func reset() { lock.withLock { _cliCalls.removeAll() } }

    func resolveExecutable(named name: String, candidates: [String]) -> String? {
        "/opt/homebrew/bin/\(name)"
    }

    func runCLI(
        executable: String,
        arguments: [String],
        environmentOverrides: [String: String],
        timeout: TimeInterval
    ) async throws -> HostCommandResult {
        lock.withLock { _cliCalls.append(CLICall(executable: executable, arguments: arguments)) }
        if executable.hasSuffix("/tmux"), arguments.contains("display-message") {
            return HostCommandResult(exitCode: 0, stdout: "main\t@1\n", stderr: "")
        }
        if executable.hasSuffix("/tmux"), arguments.contains("list-clients") {
            return HostCommandResult(exitCode: 0, stdout: "/dev/ttys001\tmain\t2099\n", stderr: "")
        }
        return HostCommandResult(exitCode: 0, stdout: "", stderr: "")
    }

    @MainActor
    func openURL(_ url: URL, applicationBundleIdentifier: String?) async -> Bool { true }
    @MainActor
    func activateApplication(bundleIdentifier: String) async -> Bool { true }
    @MainActor
    func activateApplication(pid: Int) async -> Bool { true }
}
