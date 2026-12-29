@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import Foundation
import XCTest

final class OpenClawLocalTuiSeamsTests: XCTestCase {
    // MARK: - Seam 3A: Bundled Catalog, Real Setup Preview/Confirm/Uninstall, Secret Preservation & Batch Non-Blocking

    @MainActor
    func testOpenClawOnboardingPreviewConfirmUninstallPreservesJson5AndDoesNotBlockBatchOnCorruptConfig() async throws {
        let catalog = HarnessCatalog.bundledDefault
        let openclawDef = try XCTUnwrap(catalog[.openclaw], "Vendor harnesses.json must register openclaw")
        XCTAssertEqual(openclawDef.displayName, "OpenClaw")
        XCTAssertEqual(openclawDef.shortLabel, "OpenClaw")
        XCTAssertTrue(openclawDef.requiresHostRestartAfterSetup)
        XCTAssertNotNil(openclawDef.setupHint?.nonEmptyTrimmed)

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-t27-seam3-\(UUID().uuidString)", isDirectory: true)
        let fakeHome = sandbox.appendingPathComponent("home", isDirectory: true)
        let fakeBin = sandbox.appendingPathComponent("bin", isDirectory: true)
        let syncedDir = sandbox.appendingPathComponent("synced-monitor", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome.appendingPathComponent(".openclaw"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let openclawCLI = fakeBin.appendingPathComponent("openclaw")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: openclawCLI)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: openclawCLI.path)

        let openclawConfigURL = fakeHome.appendingPathComponent(".openclaw/openclaw.json")
        let originalJSON5 = """
        {
          // Personal OpenClaw JSON5 config
          gateway: {
            mode: 'local',
            auth: {
              token: 'TOP_SECRET_OPENCLAW_TOKEN',
            },
          },
          plugins: {
            load: {
              paths: [
                '/Users/me/custom-plugin', // preserve inline comment
              ],
            },
          },
        }
        """ + "\n"
        try Data(originalJSON5.utf8).write(to: openclawConfigURL)

        let realNode = try XCTUnwrap(NodeRuntimeResolver.resolve())
        let setupService = AgentMonitorSetupService(
            configuration: .init(
                runtimeSync: AgentMonitorRuntimeSync(destinationDirectory: syncedDir),
                homeDir: fakeHome.path,
                isolateEnvironment: true,
                pathEnvOverride: fakeBin.path,
                nodeOverride: realNode,
                probeLoginShellPath: false
            )
        )
        let controller = HarnessOnboardingController(service: setupService)
        await controller.refresh()

        let inspectedOC = try XCTUnwrap(controller.report?.harnesses.first { $0.harness == .openclaw })
        XCTAssertEqual(inspectedOC.status, .notInstalled)
        XCTAssertEqual(inspectedOC.executablePath, openclawCLI.path)
        XCTAssertTrue(inspectedOC.defaultSelected)

        // 1. Preview setup: zero disk writes, content redacted, restart reminder flagged
        await controller.previewSetup(for: [.openclaw])
        let setupConfirmation = try XCTUnwrap(controller.activePreviewConfirmation)
        XCTAssertTrue(setupConfirmation.canConfirm)
        XCTAssertEqual(setupConfirmation.restartRequiredHarnesses, [.openclaw])
        XCTAssertTrue(setupConfirmation.plan.needsBackup)
        XCTAssertEqual(setupConfirmation.plan.files.count, 2)
        let configPlanned = try XCTUnwrap(setupConfirmation.plan.files.first { $0.role == "config" })
        let observerPlanned = try XCTUnwrap(setupConfirmation.plan.files.first { $0.role == "gateway-observer" })
        XCTAssertEqual(configPlanned.action, .update)
        XCTAssertEqual(observerPlanned.action, .create)
        XCTAssertNil(configPlanned.content, "openclaw.json content must stay redacted")
        XCTAssertNil(observerPlanned.content, "gateway-observer.json content must stay redacted")
        XCTAssertEqual(try String(contentsOf: openclawConfigURL, encoding: .utf8), originalJSON5)

        // 2. Confirm setup: writes managed plugin directory, preserves comments & secrets, creates backup, sets 0600
        let installed = await controller.confirmActivePreview()
        XCTAssertTrue(installed)
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(controller.pendingRestartHarnesses, [.openclaw])
        XCTAssertEqual(controller.lastBackups.count, 1)
        XCTAssertEqual(try String(contentsOfFile: controller.lastBackups[0].backupPath, encoding: .utf8), originalJSON5)

        let installedText = try String(contentsOf: openclawConfigURL, encoding: .utf8)
        XCTAssertTrue(installedText.contains("// Personal OpenClaw JSON5 config"))
        XCTAssertTrue(installedText.contains("TOP_SECRET_OPENCLAW_TOKEN"))
        XCTAssertTrue(installedText.contains(syncedDir.appendingPathComponent("src/adapters/openclaw-plugin").path))
        let attrs = try FileManager.default.attributesOfItem(atPath: openclawConfigURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // 3. Uninstall restores exact original JSON5 byte-for-byte
        await controller.previewUninstall(for: [.openclaw])
        let uninstallConfirmation = try XCTUnwrap(controller.activePreviewConfirmation)
        XCTAssertTrue(uninstallConfirmation.canConfirm)
        let uninstalled = await controller.confirmActivePreview()
        XCTAssertTrue(uninstalled)
        XCTAssertEqual(try String(contentsOf: openclawConfigURL, encoding: .utf8), originalJSON5)
        XCTAssertEqual(controller.report?.harnesses.first { $0.harness == .openclaw }?.status, .notInstalled)

        // 4. Corrupted JSON5 in ~/.openclaw/openclaw.json does NOT block batch setup of other harnesses
        let corruptJSON5 = "{ gateway: { auth: { token: 'TOP_SECRET_CORRUPT' } } /* broken"
        try Data(corruptJSON5.utf8).write(to: openclawConfigURL)

        await controller.previewSetup(for: [.openclaw, .claude])
        let batchConfirmation = try XCTUnwrap(controller.activePreviewConfirmation)
        XCTAssertTrue(batchConfirmation.plan.hasErrors)
        XCTAssertTrue(batchConfirmation.plan.hasChanges)
        XCTAssertTrue(batchConfirmation.canConfirm, "Corrupted openclaw.json must not block batch setup for claude")

        _ = await controller.confirmActivePreview()
        XCTAssertNil(controller.activePreviewConfirmation, "Confirmed batch preview must be dismissed after applying")
        let skipMessage = try XCTUnwrap(controller.errorMessage, "Skipped invalid_config file must report safe user guidance")
        XCTAssertTrue(skipMessage.contains("OpenClaw"))
        XCTAssertFalse(skipMessage.contains("TOP_SECRET_CORRUPT"), "Skipped file error message must never leak secret config content")
        XCTAssertEqual(try String(contentsOf: openclawConfigURL, encoding: .utf8), corruptJSON5)
        XCTAssertEqual(controller.report?.harnesses.first { $0.harness == .openclaw }?.status, .invalidConfig)
        XCTAssertEqual(controller.report?.harnesses.first { $0.harness == .claude }?.status, .installed)

        // 5. Preview sheet distinguishes blocking single-harness invalid_config from non-blocking mixed batch
        let skippedInvalid = HarnessPlannedFile(
            harness: .openclaw, role: "config", path: openclawConfigURL.path, exists: true,
            action: .skip, status: "invalid_config"
        )
        let createClaude = HarnessPlannedFile(
            harness: .claude, role: "settings", path: fakeHome.appendingPathComponent(".claude/settings.json").path,
            exists: false, action: .create, status: "planned"
        )
        for files in [[skippedInvalid], [createClaude, skippedInvalid]] {
            let mixed = files.count > 1
            let plan = HarnessOperationPlan(
                operation: "setup", homeDir: fakeHome.path, repoDir: syncedDir.path, backupDir: fakeHome.appendingPathComponent(".agent-monitor/backups/b1").path,
                files: files, hasChanges: mixed, needsBackup: false, hasConflicts: false, hasErrors: true
            )
            let confirmation = HarnessPreviewConfirmation(plan: plan, targetHarnesses: files.map(\.harness))
            XCTAssertEqual(confirmation.canConfirm, mixed)
            let host = OffscreenViewHost(rootView: HarnessSetupPreviewSheet(
                confirmation: confirmation, catalog: catalog, isBusy: false, errorMessage: nil,
                onCancel: {}, onConfirm: {}
            ), size: NSSize(width: 540, height: 680))
            defer { host.teardown() }
            XCTAssertFalse(
                host.findAccessibilityElements(labelContains: mixed ? "将跳过配置损坏的文件" : "需先修复后再写入").isEmpty
            )
        }
    }

    // MARK: - Seam 3B: DeckStore Filtering, Attention Queue, Subagents, Compacting & Deterministic Host Routing

    @MainActor
    func testOpenClawLocalTuiSessionsFilterAttentionQueueAndRouteAcrossSevenJumpableHostsAndThreeReadOnlyTerminals() async throws {
        let inspector = OpenClawStaticProcessInspector(processes: [
            // 7 jumpable hosts
            2001: .init(pid: 2001, ppid: 2000, routingEnv: ["TMUX": "/tmp/tmux-501/oc,2000,0", "TMUX_PANE": "%12"]),
            2000: .init(pid: 2000, ppid: 1, routingEnv: [:]),
            2009: .init(pid: 2009, ppid: 1, routingEnv: ["TERM_PROGRAM": "ghostty"], bundleIdentifier: "com.mitchellh.ghostty"),
            2002: .init(pid: 2002, ppid: 1, routingEnv: [
                "CMUX_WORKSPACE_ID": "ws-openclaw",
                "CMUX_PANE_ID": "pane-openclaw",
                "CMUX_SOCKET_PATH": "/tmp/cmux-openclaw.sock"
            ]),
            2003: .init(pid: 2003, ppid: 1, routingEnv: [
                "WEZTERM_PANE": "31",
                "WEZTERM_UNIX_SOCKET": "/tmp/wezterm-openclaw.sock"
            ]),
            2004: .init(pid: 2004, ppid: 1, routingEnv: [
                "KITTY_WINDOW_ID": "55",
                "KITTY_LISTEN_ON": "unix:/tmp/kitty-openclaw.sock"
            ]),
            2005: .init(pid: 2005, ppid: 1, routingEnv: ["TERM_PROGRAM": "vscode"]),
            2006: .init(pid: 2006, ppid: 1, routingEnv: [
                "CURSOR_TRACE_ID": "trace-oc",
                "TERM_PROGRAM": "vscode"
            ]),
            2007: .init(pid: 2007, ppid: 1, routingEnv: ["ZED_TERM": "true"]),
            // 3 read-only terminals
            2008: .init(pid: 2008, ppid: 1, routingEnv: ["TERM_PROGRAM": "Apple_Terminal"], bundleIdentifier: "com.apple.Terminal"),
            2010: .init(pid: 2010, ppid: 1, routingEnv: ["TERM_PROGRAM": "iTerm.app"], bundleIdentifier: "com.googlecode.iterm2"),
            2011: .init(pid: 2011, ppid: 1, routingEnv: ["TERM_PROGRAM": "ghostty"], bundleIdentifier: "com.mitchellh.ghostty")
        ])

        let backend = OpenClawRecordingHostBackend()
        let resolver = HostResolver(
            t3Host: .unavailable(),
            codexOriginatorReader: .disabled,
            processInspector: inspector,
            workspaceHostProbe: OpenClawFailIfCalledWorkspaceProbe()
        )
        let router = HostRouter(backend: backend, t3Host: .unavailable())
        let store = DeckStore(
            t3Host: .unavailable(),
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: resolver,
            hostRouter: router
        )
        store.updateHarnessCatalog(.bundledDefault)

        // Subagent aggregation + compacting + error + finished + other harness session
        let rootSubagentSession = MonitorSessionAggregate(
            sessionId: "openclaw:agent:main:tmux",
            harness: .openclaw,
            rootInstanceId: "openclaw:agent:main:tmux",
            aggregatedState: .error,
            rootState: .working,
            rootReason: "compacting",
            countsByState: MonitorStateCounts(working: 1, error: 1),
            attentionInstances: ["openclaw:agent:main:subagent:worker"],
            updatedAt: "2026-12-29T12:02:00Z",
            instances: [
                Self.makeInstance(
                    id: "openclaw:agent:main:tmux",
                    sessionId: "openclaw:agent:main:tmux",
                    state: .working,
                    reason: "compacting",
                    cwd: "/tmp/oc-tmux",
                    title: "OpenClaw Local tmux",
                    pid: 2001
                ),
                Self.makeInstance(
                    id: "openclaw:agent:main:subagent:worker",
                    sessionId: "openclaw:agent:main:tmux",
                    state: .error,
                    reason: "runtime_error",
                    cwd: "/tmp/oc-tmux",
                    title: "Subagent Worker",
                    pid: 2001,
                    parentInstanceId: "openclaw:agent:main:tmux"
                )
            ]
        )

        let jumpableAndReadOnlySessions: [MonitorSessionAggregate] = [
            rootSubagentSession,
            Self.makeSingleSession(id: "openclaw:cmux", state: .finished, reason: "turn_completed", cwd: "/tmp/oc-cmux", title: "OC cmux", pid: 2002, updatedAt: "2026-12-29T12:01:00Z"),
            Self.makeSingleSession(id: "openclaw:wezterm", state: .working, reason: "running", cwd: "/tmp/oc-wez", title: "OC WezTerm", pid: 2003),
            Self.makeSingleSession(id: "openclaw:kitty", state: .working, reason: "compacting", cwd: "/tmp/oc-kitty", title: "OC kitty", pid: 2004),
            Self.makeSingleSession(id: "openclaw:vscode", state: .idle, reason: "initialized", cwd: "/tmp/oc-vscode", title: "OC VS Code", pid: 2005),
            Self.makeSingleSession(id: "openclaw:cursor", state: .idle, reason: "user_interrupted", cwd: "/tmp/oc-cursor", title: "OC Cursor", pid: 2006),
            Self.makeSingleSession(id: "openclaw:zed", state: .working, reason: "running", cwd: "/tmp/oc-zed", title: "OC Zed", pid: 2007),
            Self.makeSingleSession(id: "openclaw:terminal", state: .idle, reason: "initialized", cwd: "/tmp/oc-term", title: "OC Terminal.app", pid: 2008),
            Self.makeSingleSession(id: "openclaw:iterm2", state: .idle, reason: "initialized", cwd: "/tmp/oc-iterm", title: "OC iTerm2", pid: 2010),
            Self.makeSingleSession(id: "openclaw:ghostty", state: .idle, reason: "initialized", cwd: "/tmp/oc-ghostty", title: "OC Ghostty", pid: 2011),
            // Unrelated Claude session to verify harness filtering
            Self.makeSingleSession(id: "claude:other", harness: .claude, state: .finished, reason: "turn_completed", cwd: "/tmp/claude-ws", title: "Claude Other", pid: 2005, updatedAt: "2026-12-29T12:00:30Z")
        ]

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T12:03:00Z",
            sessions: jumpableAndReadOnlySessions
        ))

        // Verify OpenClaw label, active harnesses, filter, and Attention Queue ordering (error > finished)
        XCTAssertTrue(store.dashboardSurface.activeHarnesses.contains(.openclaw))
        XCTAssertEqual(
            store.attentionQueue.map(\.id),
            ["openclaw:agent:main:tmux", "openclaw:cmux", "claude:other"],
            "Attention Queue must rank errored OpenClaw subagent session ahead of finished OpenClaw and Claude sessions"
        )

        store.harnessFilter = .openclaw
        XCTAssertEqual(store.visible.count, 10)
        XCTAssertTrue(store.visible.allSatisfy { $0.harness == .openclaw })
        store.harnessFilter = nil

        let byID = Dictionary(uniqueKeysWithValues: store.sessions.map { ($0.id, $0) })

        // Verify all 7 jumpable hosts resolve & dispatch deterministic public CLI jumps
        let expectedJumpables: [(String, DeckHostKind, String)] = [
            ("openclaw:agent:main:tmux", .tmux, "/usr/local/bin/tmux"),
            ("openclaw:cmux", .cmux, "/usr/local/bin/cmux"),
            ("openclaw:wezterm", .wezterm, "/usr/local/bin/wezterm"),
            ("openclaw:kitty", .kitty, "/usr/local/bin/kitten"),
            ("openclaw:vscode", .vscode, "/usr/local/bin/code"),
            ("openclaw:cursor", .cursor, "/usr/local/bin/cursor"),
            ("openclaw:zed", .zed, "/usr/local/bin/zed")
        ]
        for (sessionID, expectedKind, expectedExecutable) in expectedJumpables {
            let session = try XCTUnwrap(byID[sessionID], "Missing session \(sessionID)")
            XCTAssertEqual(session.host.kind, expectedKind, "Wrong host kind for \(sessionID)")
            XCTAssertTrue(session.host.supportsJump, "\(sessionID) on \(expectedKind) must support jump")
            backend.reset()
            let outcome = await router.jump(to: session, t3Enabled: true)
            guard case .jumped(let jumpedKind, _, _) = outcome else {
                XCTFail("Expected .jumped for \(sessionID) on \(expectedKind), got \(outcome)")
                continue
            }
            XCTAssertEqual(jumpedKind, expectedKind)
            XCTAssertTrue(
                backend.cliCalls.contains { $0.executable == expectedExecutable },
                "Expected CLI call to \(expectedExecutable) for \(sessionID), got \(backend.cliCalls)"
            )
        }

        // Verify all 3 read-only terminals stay status-only and issue zero jump commands
        let expectedReadOnly: [(String, DeckHostKind)] = [
            ("openclaw:terminal", .terminalApp),
            ("openclaw:iterm2", .iterm2),
            ("openclaw:ghostty", .ghostty)
        ]
        for (sessionID, expectedKind) in expectedReadOnly {
            let session = try XCTUnwrap(byID[sessionID], "Missing session \(sessionID)")
            XCTAssertEqual(session.host.kind, expectedKind, "Wrong read-only host kind for \(sessionID)")
            XCTAssertFalse(session.host.supportsJump, "\(sessionID) on \(expectedKind) must remain read-only")
            backend.reset()
            let outcome = await router.jump(to: session, t3Enabled: true)
            if case .statusOnly = outcome {
                // expected
            } else {
                XCTFail("Read-only \(expectedKind) must return .statusOnly, got \(outcome)")
            }
            XCTAssertTrue(backend.cliCalls.isEmpty)
            XCTAssertTrue(backend.openedURLs.isEmpty)
        }
    }

    // MARK: - Helpers

    private static func makeInstance(
        id: String,
        sessionId: String,
        harness: DeckHarness = .openclaw,
        state: DeckState,
        reason: String,
        cwd: String,
        title: String,
        pid: Int,
        parentInstanceId: String? = nil,
        updatedAt: String = "2026-12-29T12:00:00Z"
    ) -> MonitorInstanceState {
        MonitorInstanceState(
            instanceId: id,
            sessionId: sessionId,
            harness: harness,
            primaryState: state,
            reason: reason,
            lifecycle: .alive,
            stateSince: updatedAt,
            lastSeenAt: updatedAt,
            turnGeneration: 1,
            pendingBlockers: [],
            backgroundTaskCount: 0,
            backgroundTasks: [],
            confidence: "authoritative",
            blindSpots: harness == .openclaw ? ["approval_state"] : [],
            participation: "participant",
            parentInstanceId: parentInstanceId,
            groupId: nil,
            memberName: nil,
            role: parentInstanceId == nil ? nil : "subagent",
            forkedFrom: nil,
            parentLost: false,
            process: MonitorProcessFingerprint(pid: pid, startedAt: "2026-12-29T11:55:00Z", shared: false),
            metadata: MonitorInstanceMetadata(
                completionRead: nil,
                cwd: cwd,
                workspaceRoot: cwd,
                title: title,
                model: "anthropic/claude-sonnet-4-5",
                harnessVersion: nil
            ),
            toolName: nil,
            activitySummary: nil,
            errorCode: nil,
            errorMessage: nil,
            diagnostics: nil
        )
    }

    private static func makeSingleSession(
        id: String,
        harness: DeckHarness = .openclaw,
        state: DeckState,
        reason: String,
        cwd: String,
        title: String,
        pid: Int,
        updatedAt: String = "2026-12-29T12:00:00Z"
    ) -> MonitorSessionAggregate {
        let inst = makeInstance(
            id: id,
            sessionId: id,
            harness: harness,
            state: state,
            reason: reason,
            cwd: cwd,
            title: title,
            pid: pid,
            updatedAt: updatedAt
        )
        return MonitorSessionAggregate(
            sessionId: id,
            harness: harness,
            rootInstanceId: id,
            aggregatedState: state,
            rootState: state,
            rootReason: reason,
            attentionInstances: (state == .waitingInput || state == .error) ? [id] : [],
            updatedAt: updatedAt,
            instances: [inst]
        )
    }
}

private final class OpenClawStaticProcessInspector: ProcessInspecting, @unchecked Sendable {
    private let processes: [Int: ProcessEnvironmentSnapshot]

    init(processes: [Int: ProcessEnvironmentSnapshot]) {
        self.processes = processes
    }

    func inspectProcess(pid: Int) -> ProcessEnvironmentSnapshot? {
        processes[pid]
    }
}

private final class OpenClawFailIfCalledWorkspaceProbe: WorkspaceHostProbing, @unchecked Sendable {
    func resolveHost(forWorkspacePath workspacePath: String) -> DeckHost? {
        XCTFail("Exclusive-process OpenClaw sessions must never fall back to workspace probing: \(workspacePath)")
        return nil
    }
}

private final class OpenClawRecordingHostBackend: HostExecutionBackend, @unchecked Sendable {
    struct CLICall: Equatable, Sendable {
        let executable: String
        let arguments: [String]
    }

    private let lock = NSLock()
    private var _cliCalls: [CLICall] = []
    private var _openedURLs: [URL] = []

    var cliCalls: [CLICall] { lock.withLock { _cliCalls } }
    var openedURLs: [URL] { lock.withLock { _openedURLs } }

    func reset() {
        lock.withLock {
            _cliCalls.removeAll()
            _openedURLs.removeAll()
        }
    }

    func resolveExecutable(named name: String, candidates: [String]) -> String? {
        "/usr/local/bin/\(name)"
    }

    func runCLI(
        executable: String,
        arguments: [String],
        environmentOverrides: [String: String],
        timeout: TimeInterval
    ) async throws -> HostCommandResult {
        lock.withLock {
            _cliCalls.append(CLICall(executable: executable, arguments: arguments))
        }
        if executable.hasSuffix("/tmux"), arguments.contains("display-message") {
            return HostCommandResult(exitCode: 0, stdout: "main\t@1\n", stderr: "")
        }
        if executable.hasSuffix("/tmux"), arguments.contains("list-clients") {
            return HostCommandResult(exitCode: 0, stdout: "/dev/ttys001\tmain\t2009\n", stderr: "")
        }
        return HostCommandResult(exitCode: 0, stdout: "", stderr: "")
    }

    @MainActor
    func openURL(_ url: URL, applicationBundleIdentifier: String?) async -> Bool {
        lock.withLock { _openedURLs.append(url) }
        return true
    }

    @MainActor
    func activateApplication(bundleIdentifier: String) async -> Bool {
        true
    }

    @MainActor
    func activateApplication(pid: Int) async -> Bool {
        true
    }
}
