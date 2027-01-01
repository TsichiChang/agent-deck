@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import Foundation
import SQLite3
import XCTest

final class HostRoutingAndResolverIntegrationTests: XCTestCase {
    // MARK: - Preferences Persistence, Profiles, Legacy Migration & T3 CLI Subprocess (from BaselineTests)

    @MainActor
    func testPreferencesPersistenceProfilesLegacyMigrationAndT3CLISubprocess() async throws {
        let project = DeckProject(path: "/tmp/project")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ad-int-base-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let prefsStore = PreferenceStore(url: dir.appendingPathComponent("preferences.json"))
        let initial = prefsStore.load(defaultProject: project.path)
        XCTAssertNil(initial.warning)
        var prefs = try prefsStore.apply(.hotkeys(true), to: initial.value)
        prefs = try prefsStore.apply(.toggleFavorite("claude:a"), to: prefs)
        let result = prefsStore.load(defaultProject: nil).value
        XCTAssertEqual(result.projects.first?.path, project.path)
        XCTAssertEqual(result.favorites, ["claude:a"])
        XCTAssertTrue(result.globalHotkeys)
        XCTAssertEqual(result.commands.count, 7)

        let commandID = prefs.commands[0].id
        prefs = try prefsStore.apply(.commandTitle(commandID, "My command"), to: prefs)
        prefs = try prefsStore.apply(.color(.working, "#abcdef"), to: prefs)
        prefs = try prefsStore.apply(.ambientEnabled(false), to: prefs)
        prefs = try prefsStore.apply(.saveProfile("  Work  "), to: prefs)
        prefs = try prefsStore.apply(.resetCommands, to: prefs)
        XCTAssertThrowsError(try prefsStore.apply(.commandTitle(commandID, "Obsolete"), to: prefs)) { error in
            XCTAssertTrue(error is PreferenceStore.Rejection)
        }
        prefs = try prefsStore.apply(.applyProfile(prefs.profiles[0].id), to: prefs)
        XCTAssertEqual(prefs.commands[0].title, "My command")
        XCTAssertEqual(prefs.colors["working"], "ABCDEF")
        XCTAssertFalse(prefs.ambientEnabled)
        XCTAssertEqual(prefs.profiles[0].name, "Work")
        XCTAssertTrue(prefs.globalHotkeys)
        XCTAssertTrue(prefs.profiles[0].matches(prefs))

        prefs = try prefsStore.apply(.applyLightingPreset(.focus), to: prefs)
        XCTAssertTrue(prefs.ambientEnabled)
        XCTAssertEqual(prefs.lighting, .focus)
        XCTAssertFalse(prefs.profiles[0].matches(prefs))

        prefs = try prefsStore.apply(.menuBarStyle(.statusDot), to: prefs)
        prefs = try prefsStore.apply(.openWindowOnLaunch(false), to: prefs)
        prefs = try prefsStore.apply(.ambientEnabled(true), to: prefs)
        prefs = try prefsStore.apply(.updateProfile(prefs.profiles[0].id), to: prefs)
        let reloadedUX = prefsStore.load(defaultProject: nil).value
        XCTAssertEqual(reloadedUX.menuBarStyle, .statusDot)
        XCTAssertFalse(reloadedUX.openWindowOnLaunch)
        XCTAssertTrue(reloadedUX.profiles[0].ambientEnabled)

        prefs = try prefsStore.apply(.ambientEnabled(false), to: prefs)
        for invalid: PreferenceEdit in [.color(.working, "bad"), .saveProfile("  ")] {
            XCTAssertThrowsError(try prefsStore.apply(invalid, to: prefs)) { error in
                XCTAssertTrue(error is PreferenceStore.Rejection)
            }
        }
        XCTAssertFalse(prefsStore.load(defaultProject: nil).value.ambientEnabled)

        let broken = PreferenceStore(url: dir.appendingPathComponent("broken.json"))
        let malformed = Data("not json".utf8)
        try malformed.write(to: broken.url)
        let fallback = broken.load(defaultProject: nil)
        XCTAssertNotNil(fallback.warning)
        XCTAssertThrowsError(try broken.apply(.hotkeys(true), to: fallback.value)) { error in
            XCTAssertTrue(error is PreferenceStore.Rejection)
        }
        XCTAssertEqual(try Data(contentsOf: broken.url), malformed)

        let legacy = PreferenceStore(url: dir.appendingPathComponent("legacy.json"))
        try Data("{\"followSlot\":99,\"refreshSeconds\":0,\"commands\":[],\"colors\":{\"running\":\"#abcDEF\",\"error\":\"bad\"}}".utf8).write(to: legacy.url)
        let migrated = legacy.load(defaultProject: nil)
        XCTAssertNil(migrated.warning)
        XCTAssertEqual(migrated.value.commands.count, 7)
        XCTAssertTrue(migrated.value.ambientEnabled)
        XCTAssertEqual(migrated.value.colors, ["working": "ABCDEF"])
        XCTAssertEqual(migrated.value.menuBarStyle, .smartCount)
        XCTAssertTrue(migrated.value.openWindowOnLaunch)

        // Real CLI subprocess adapter: exact argv, literal stdin, cancellation & SIGKILL escalation
        let fakeCLI = dir.appendingPathComponent("fake t3")
        let script = """
        #!/bin/sh
        set -eu
        [ "$1" = thread ] && [ "$3" = --json ] && [ "$5" = - ]
        case "$2" in
          send) [ "$4" = thread-id ] ;;
          start) [ "$4" = '/tmp/project with spaces' ] ;;
          *) exit 2 ;;
        esac
        input=$(/bin/cat)
        [ "$input" = 'hello ; $(not a shell expression)' ]
        printf '{}'
        """
        try Data(script.utf8).write(to: fakeCLI)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCLI.path)
        let adapter = T3HostAdapter(executable: fakeCLI.path)
        let command = "hello ; $(not a shell expression)"
        try await adapter.perform(ActionIntent(target: .existing(sessionID: "thread-id", title: "Test", project: project), prompt: command))
        try await adapter.perform(ActionIntent(target: .new(project: DeckProject(path: "/tmp/project with spaces")), prompt: command))

        let slowCLI = dir.appendingPathComponent("slow t3")
        try Data("#!/bin/sh\nexec /bin/sleep 10\n".utf8).write(to: slowCLI)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: slowCLI.path)
        let started = Date()
        let readTask = Task { try await T3HostAdapter(executable: slowCLI.path).invokeCommand(["app", project.path]) }
        try await Task.sleep(for: .milliseconds(100))
        readTask.cancel()
        do {
            _ = try await readTask.value
            XCTFail("Canceled process returned success")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        }

        let stubbornCLI = dir.appendingPathComponent("stubborn-t3")
        try Data("#!/bin/sh\ntrap '' TERM\n/bin/sleep 10\n".utf8).write(to: stubbornCLI)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stubbornCLI.path)
        let stubbornStart = Date()
        let stubbornTask = Task { try await T3HostAdapter(executable: stubbornCLI.path).invokeCommand(["app", project.path]) }
        try await Task.sleep(for: .milliseconds(100))
        stubbornTask.cancel()
        do {
            _ = try await stubbornTask.value
            XCTFail("Stubborn canceled process returned success")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(stubbornStart), 1.5)
        }
    }

    // MARK: - Custom Commands Decode & Reset Persistence (from DashboardRhythmAndCommandsTests)

    func testCustomCommandsDecodeUntouchedAndResetCommandsRestoresFourCharChineseDefaults() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentdeck-t21-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let legacyIDs = (0..<7).map { _ in UUID() }
        let legacyCommands: [[String: String]] = [
            ["id": legacyIDs[0].uuidString, "title": "Code Review", "prompt": "My custom review checklist."],
            ["id": legacyIDs[1].uuidString, "title": "发布自检", "prompt": "Check release notes and tags."],
            ["id": legacyIDs[2].uuidString, "title": "Explain Diff", "prompt": "Explain staged git diff."],
            ["id": legacyIDs[3].uuidString, "title": "总结进度", "prompt": "Custom summary prompt."],
            ["id": legacyIDs[4].uuidString, "title": "检查差异", "prompt": "Custom diff prompt."],
            ["id": legacyIDs[5].uuidString, "title": "诊断问题", "prompt": "Custom debug prompt."],
            ["id": legacyIDs[6].uuidString, "title": "整理计划", "prompt": "Custom plan prompt."]
        ]
        let payload: [String: Any] = ["commands": legacyCommands]
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])
        let prefURL = dir.appendingPathComponent("preferences.json")
        try jsonData.write(to: prefURL)

        let prefStore = PreferenceStore(url: prefURL, writeMode: .synchronous)
        let loaded = prefStore.load(defaultProject: nil)
        XCTAssertNil(loaded.warning)
        XCTAssertEqual(loaded.value.commands.count, 7)
        XCTAssertEqual(loaded.value.commands[0].id, legacyIDs[0])
        XCTAssertEqual(loaded.value.commands[0].title, "Code Review")
        XCTAssertEqual(loaded.value.commands[0].prompt, "My custom review checklist.")
        XCTAssertEqual(loaded.value.commands[1].title, "发布自检")
        XCTAssertEqual(loaded.value.commands[2].title, "Explain Diff")

        let partialID = UUID()
        let partialPayload: [String: Any] = [
            "commands": [
                ["id": partialID.uuidString, "title": "我的命令", "prompt": "Run custom check."]
            ]
        ]
        let partialURL = dir.appendingPathComponent("partial-preferences.json")
        try JSONSerialization.data(withJSONObject: partialPayload).write(to: partialURL)
        let partialLoaded = PreferenceStore(url: partialURL, writeMode: .synchronous).load(defaultProject: nil)
        XCTAssertEqual(partialLoaded.value.commands.count, 7)
        XCTAssertEqual(partialLoaded.value.commands[0].id, partialID)
        XCTAssertEqual(partialLoaded.value.commands[0].title, "我的命令")
        XCTAssertEqual(partialLoaded.value.commands[1].title, "运行测试")

        var prefs = loaded.value
        let editableID = prefs.commands[0].id
        prefs = try prefStore.apply(.commandTitle(editableID, "代码体检"), to: prefs)
        prefs = try prefStore.apply(.commandPrompt(editableID, "Audit changed Swift files for concurrency issues."), to: prefs)
        XCTAssertEqual(prefs.commands[0].title, "代码体检")
        XCTAssertEqual(prefs.commands[0].prompt, "Audit changed Swift files for concurrency issues.")

        prefs = try prefStore.apply(.resetCommands, to: prefs)
        XCTAssertEqual(
            prefs.commands.map(\.title),
            ["代码审查", "运行测试", "解释代码", "总结进度", "检查差异", "诊断问题", "整理计划"]
        )
        XCTAssertTrue(prefs.commands[0].prompt.contains("Review the current changes"))
    }

    // MARK: - Ticket 5 Seams (T3 SQLite, HostResolver, HostRouter, HostAction, HostDescriptor, Codex SQLite)

    @MainActor
    func testT3ReadOnlySQLiteJoinCorrelatesHarnessesResolvesSubagentLineageDropsArchivedAndNeverOverridesCanonicalSixStates() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t5-seam1-\(UUID().uuidString)", isDirectory: true)
        let userdataDir = sandbox.appendingPathComponent("userdata", isDirectory: true)
        try FileManager.default.createDirectory(at: userdataDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let envID = "6796e045-7936-4835-bc38-63264b17913d"
        try Data("\(envID)\n".utf8).write(to: userdataDir.appendingPathComponent("environment-id"))

        let dbPath = userdataDir.appendingPathComponent("statev2.sqlite").path
        try DashboardHostTestHelpers.createT3StateV2Fixture(at: dbPath)

        XCTAssertTrue(DeckHost.t3(.init(threadId: "thr-1", environmentId: envID)).supportsJump)
        XCTAssertTrue(DeckHost.codexDesktop(nativeSessionId: "cx-1", workspacePath: "/tmp/proj").supportsJump)
        XCTAssertTrue(DeckHost.tmux(paneId: "%2", socketPath: "/tmp/tmux-501/default", outerAppBundleId: nil).supportsJump)
        XCTAssertTrue(DeckHost.cmux(workspaceId: "workspace:1", paneId: "pane:2", socketPath: nil).supportsJump)
        XCTAssertTrue(DeckHost.wezterm(paneId: "7", unixSocket: "/tmp/wez.sock").supportsJump)
        XCTAssertTrue(DeckHost.kitty(windowId: "12", listenOn: "unix:/tmp/kitty").supportsJump)
        XCTAssertTrue(DeckHost.vscode(workspacePath: "/tmp/proj").supportsJump)
        XCTAssertTrue(DeckHost.cursor(workspacePath: "/tmp/proj").supportsJump)
        XCTAssertTrue(DeckHost.zed(workspacePath: "/tmp/proj").supportsJump)

        for statusHost in [
            DeckHost.statusOnly(kind: .terminalApp),
            DeckHost.statusOnly(kind: .iterm2),
            DeckHost.statusOnly(kind: .ghostty),
            DeckHost.statusOnly(kind: .unknownTerminal, terminalName: "Alacritty")
        ] {
            XCTAssertFalse(statusHost.supportsJump)
            XCTAssertFalse(statusHost.supportsHostActions)
        }

        let t3Host = T3HostAdapter(
            userdataDirectoryPath: userdataDir.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let resolver = HostResolver(t3Host: t3Host)
        let prefsStore = PreferenceStore(url: sandbox.appendingPathComponent("preferences.json"))
        let store = DeckStore(
            t3Host: t3Host,
            persistence: prefsStore,
            defaultProject: nil,
            hostResolver: resolver
        )

        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-21T07:00:00.000Z",
            sessions: [
                Self.makeAggregate(
                    sessionId: "claude:native-claude-top",
                    harness: TestHarnessFixtures.claude,
                    state: .waitingInput,
                    reason: "permission_approval",
                    lifecycle: .alive,
                    cwd: "/tmp/alpha"
                ),
                Self.makeAggregate(
                    sessionId: "group:agy:swarm-1",
                    harness: TestHarnessFixtures.agy,
                    state: .working,
                    reason: "running",
                    lifecycle: .alive,
                    cwd: "/tmp/alpha-wt",
                    instanceId: "agy:native-agy-child"
                ),
                Self.makeAggregate(
                    sessionId: "codex:native-codex-ended-active",
                    harness: TestHarnessFixtures.codex,
                    state: .error,
                    reason: "runtime_error",
                    lifecycle: .ended,
                    cwd: "/tmp/alpha"
                ),
                Self.makeAggregate(
                    sessionId: "codex:native-codex-ended-archived",
                    harness: TestHarnessFixtures.codex,
                    state: .finished,
                    reason: "exited",
                    lifecycle: .ended,
                    cwd: "/tmp/alpha"
                )
            ]
        )

        store.ingestSnapshot(snapshot)

        XCTAssertEqual(
            Set(store.sessions.map(\.id)),
            ["t3:t3-top-claude", "t3:t3-root-agy", "t3:t3-codex-persisted"]
        )

        let claudeSession = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-top-claude" })
        XCTAssertEqual(claudeSession.nativeSessionId, "native-claude-top")
        XCTAssertEqual(claudeSession.state, .waitingInput)
        XCTAssertEqual(claudeSession.host.kind, .t3)
        XCTAssertEqual(claudeSession.host.t3ThreadId, "t3-top-claude")
        XCTAssertEqual(
            claudeSession.externalLink,
            "t3code://threads/6796e045-7936-4835-bc38-63264b17913d/t3-top-claude"
        )

        let agyOwnerSession = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-root-agy" })
        XCTAssertEqual(agyOwnerSession.state, .working)
        XCTAssertEqual(agyOwnerSession.host.t3ThreadId, "t3-root-agy")
        XCTAssertFalse(agyOwnerSession.hasPersistentHostEntry)
        XCTAssertNil(agyOwnerSession.branchLabel)
        XCTAssertEqual(
            agyOwnerSession.host.deepLink,
            "t3code://threads/6796e045-7936-4835-bc38-63264b17913d/t3-root-agy"
        )

        let endedPersisted = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-codex-persisted" })
        XCTAssertEqual(endedPersisted.nativeSessionId, "native-codex-ended-active")
        XCTAssertEqual(endedPersisted.state, .error)
        XCTAssertTrue(endedPersisted.hasPersistentHostEntry)
        XCTAssertEqual(endedPersisted.host.t3ThreadId, "t3-codex-persisted")
    }

    func testHostResolverDistinguishesCodexHostsResolvesTerminalAndEditorMatrixScrubsSecretsAndCachesByPidStartedAt() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t5-seam2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let procArgsPayload = Self.buildProcArgs2Binary(
            execPath: "/opt/homebrew/bin/claude",
            args: ["claude", "--resume"],
            env: [
                "TMUX=/private/tmp/tmux-501/default,1200,0",
                "TMUX_PANE=%4",
                "CURSOR_TRACE_ID=cur-trace-99",
                "TERM_PROGRAM=vscode",
                "OPENAI_API_KEY=sk-live-secret-12345",
                "ANTHROPIC_API_KEY=sk-ant-secret-67890",
                "GITHUB_TOKEN=ghp_supersecret"
            ]
        )
        let parsed = SysctlProcessInspector.parseProcArgs2(procArgsPayload)
        XCTAssertEqual(parsed.executablePath, "/opt/homebrew/bin/claude")
        XCTAssertEqual(
            parsed.routingEnv,
            [
                "TMUX": "/private/tmp/tmux-501/default,1200,0",
                "TMUX_PANE": "%4",
                "CURSOR_TRACE_ID": "cur-trace-99",
                "TERM_PROGRAM": "vscode"
            ]
        )
        XCTAssertNil(parsed.routingEnv["OPENAI_API_KEY"])
        XCTAssertNil(parsed.routingEnv["ANTHROPIC_API_KEY"])
        XCTAssertNil(parsed.routingEnv["GITHUB_TOKEN"])

        let codexDBPath = sandbox.appendingPathComponent("state_5.sqlite").path
        try Self.createCodexState5Fixture(at: codexDBPath)
        let codexReader = CodexSQLiteOriginatorReader(databasePath: codexDBPath)

        let inspector = FakeProcessInspector(processes: [
            1001: .init(pid: 1001, ppid: 1000, routingEnv: [:]),
            1000: .init(pid: 1000, ppid: 999, routingEnv: ["TMUX": "/tmp/tmux-501/default,800,0", "TMUX_PANE": "%9"]),
            999: .init(pid: 999, ppid: 1, routingEnv: ["TERM_PROGRAM": "iTerm.app"], bundleIdentifier: "com.googlecode.iterm2"),
            2001: .init(pid: 2001, ppid: 2000, routingEnv: [
                "CMUX_WORKSPACE_ID": "workspace:3",
                "CMUX_PANE_ID": "pane:7",
                "CMUX_SOCKET_PATH": "/tmp/cmux.sock"
            ]),
            2000: .init(pid: 2000, ppid: 1, routingEnv: [:], bundleIdentifier: "com.cmuxterm.app"),
            3001: .init(pid: 3001, ppid: 3000, routingEnv: [:]),
            3000: .init(pid: 3000, ppid: 2999, routingEnv: [
                "WEZTERM_PANE": "14",
                "WEZTERM_UNIX_SOCKET": "/tmp/wezterm-gui-sock-501"
            ]),
            2999: .init(pid: 2999, ppid: 1, routingEnv: [:], bundleIdentifier: "com.github.wez.wezterm"),
            4001: .init(pid: 4001, ppid: 1, routingEnv: [
                "KITTY_WINDOW_ID": "22",
                "KITTY_LISTEN_ON": "unix:/tmp/mykitty-999"
            ], bundleIdentifier: "net.kovidgoyal.kitty"),
            5001: .init(pid: 5001, ppid: 1, routingEnv: [
                "CURSOR_TRACE_ID": "trace-abc",
                "TERM_PROGRAM": "vscode"
            ]),
            6001: .init(pid: 6001, ppid: 1, routingEnv: ["TERM_PROGRAM": "vscode"]),
            7001: .init(pid: 7001, ppid: 1, routingEnv: ["ZED_TERM": "true"]),
            8001: .init(pid: 8001, ppid: 1, routingEnv: ["TERM_PROGRAM": "ghostty"], bundleIdentifier: "com.mitchellh.ghostty"),
            8002: .init(pid: 8002, ppid: 1, routingEnv: ["TERM_PROGRAM": "iTerm.app"], bundleIdentifier: "com.googlecode.iterm2"),
            8003: .init(pid: 8003, ppid: 1, routingEnv: ["TERM_PROGRAM": "Apple_Terminal"], bundleIdentifier: "com.apple.Terminal")
        ])

        let resolver = HostResolver(
            t3Host: .noop(),
            codexOriginatorReader: codexReader,
            processInspector: inspector
        )

        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-21T07:10:00.000Z",
            sessions: [
                Self.makeAggregate(sessionId: "codex:cx-desktop-1", harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/cx-desk"),
                Self.makeAggregate(sessionId: "codex:cx-t3-1", harness: TestHarnessFixtures.codex, state: .waitingInput, cwd: "/tmp/cx-t3"),
                Self.makeAggregate(sessionId: "codex:cx-tui-1", harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/cx-tui", process: .init(pid: 1001, startedAt: "2026-12-21T07:00:00Z")),
                Self.makeAggregate(sessionId: "claude:cmux-1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/cmux-repo", process: .init(pid: 2001, startedAt: "2026-12-21T07:00:00Z")),
                Self.makeAggregate(sessionId: "agy:wez-1", harness: TestHarnessFixtures.agy, state: .working, cwd: "/tmp/wez-repo", process: .init(pid: 3001, startedAt: "2026-12-21T07:00:00Z")),
                Self.makeAggregate(sessionId: "pi:4001:kitty-1", harness: TestHarnessFixtures.pi, state: .waitingInput, cwd: "/tmp/kitty-repo", process: .init(pid: 4001, startedAt: "2026-12-21T07:00:00Z")),
                Self.makeAggregate(sessionId: "claude:cursor-1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/cursor-repo", process: .init(pid: 5001, startedAt: "2026-12-21T07:00:00Z")),
                Self.makeAggregate(sessionId: "claude:vscode-1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/vscode-repo", process: .init(pid: 6001, startedAt: "2026-12-21T07:00:00Z")),
                Self.makeAggregate(sessionId: "claude:zed-1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/zed-repo", process: .init(pid: 7001, startedAt: "2026-12-21T07:00:00Z")),
                Self.makeAggregate(sessionId: "claude:ghostty-1", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/ghostty-repo", process: .init(pid: 8001, startedAt: "2026-12-21T07:00:00Z")),
                Self.makeAggregate(sessionId: "claude:iterm-1", harness: TestHarnessFixtures.claude, state: .idle, cwd: "/tmp/iterm-repo", process: .init(pid: 8002, startedAt: "2026-12-21T07:00:00Z")),
                Self.makeAggregate(sessionId: "claude:termapp-1", harness: TestHarnessFixtures.claude, state: .finished, cwd: "/tmp/term-repo", process: .init(pid: 8003, startedAt: "2026-12-21T07:00:00Z"))
            ]
        )

        let resolved = resolver.resolveHosts(for: snapshot, t3Enabled: true)
        let hosts = resolved.hostsBySessionID

        XCTAssertEqual(hosts["codex:cx-desktop-1"], .codexDesktop(nativeSessionId: "cx-desktop-1", workspacePath: "/tmp/cx-desk"))
        XCTAssertEqual(hosts["codex:cx-desktop-1"]?.deepLink, "codex://threads/cx-desktop-1")
        XCTAssertEqual(hosts["codex:cx-t3-1"]?.kind, .t3)
        XCTAssertEqual(hosts["codex:cx-tui-1"], .tmux(paneId: "%9", socketPath: "/tmp/tmux-501/default", outerAppBundleId: "com.googlecode.iterm2"))
        XCTAssertEqual(hosts["claude:cmux-1"], .cmux(workspaceId: "workspace:3", paneId: "pane:7", socketPath: "/tmp/cmux.sock"))
        XCTAssertEqual(hosts["agy:wez-1"], .wezterm(paneId: "14", unixSocket: "/tmp/wezterm-gui-sock-501"))
        XCTAssertEqual(hosts["pi:4001:kitty-1"], .kitty(windowId: "22", listenOn: "unix:/tmp/mykitty-999"))
        XCTAssertEqual(hosts["claude:cursor-1"], .cursor(workspacePath: "/tmp/cursor-repo"))
        XCTAssertEqual(hosts["claude:vscode-1"], .vscode(workspacePath: "/tmp/vscode-repo"))
        XCTAssertEqual(hosts["claude:zed-1"], .zed(workspacePath: "/tmp/zed-repo"))
        XCTAssertEqual(hosts["claude:ghostty-1"]?.kind, .ghostty)
        XCTAssertEqual(hosts["claude:ghostty-1"]?.supportsJump, false)
        XCTAssertEqual(hosts["claude:iterm-1"]?.kind, .iterm2)
        XCTAssertEqual(hosts["claude:iterm-1"]?.supportsJump, false)
        XCTAssertEqual(hosts["claude:termapp-1"]?.kind, .terminalApp)
        XCTAssertEqual(hosts["claude:termapp-1"]?.supportsJump, false)

        let callsAfterFirst = inspector.callCount
        XCTAssertGreaterThan(callsAfterFirst, 0)
        _ = resolver.resolveHosts(for: snapshot, t3Enabled: true)
        XCTAssertEqual(inspector.callCount, callsAfterFirst)

        inspector.update(pid: 6001, snapshot: .init(pid: 6001, ppid: 1, routingEnv: ["ZED_TERM": "true"]))
        let reusedPidSnapshot = MonitorSnapshot(
            capturedAt: "2026-12-21T07:11:00.000Z",
            sessions: [
                Self.makeAggregate(sessionId: "claude:reused-pid", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/reused-repo", process: .init(pid: 6001, startedAt: "2026-12-21T07:11:00Z"))
            ]
        )
        let afterPidReuse = resolver.resolveHosts(for: reusedPidSnapshot, t3Enabled: true)
        XCTAssertGreaterThan(inspector.callCount, callsAfterFirst)
        XCTAssertEqual(afterPidReuse.hostsBySessionID["claude:reused-pid"], .zed(workspacePath: "/tmp/reused-repo"))
    }

    @MainActor
    func testHostRouterDispatchesPublicCLIsAndOfficialDeepLinksWithZeroAppleScriptAndOpensNewWorkspaceSessions() async throws {
        let backend = RecordingHostExecutionBackend()
        backend.stubCLIOutput(executableSuffix: "/tmux", matchingArg: "display-message", result: .init(exitCode: 0, stdout: "work\t@3\n"))
        backend.stubCLIOutput(executableSuffix: "/tmux", matchingArg: "list-clients", result: .init(exitCode: 0, stdout: "/dev/ttys004\tscratch\t9100\n"))
        let router = HostRouter(backend: backend)

        func session(id: String, harness: DeckHarness = TestHarnessFixtures.claude, cwd: String = "/tmp/repo", host: DeckHost) -> DeckSession {
            DeckSession(sessionId: "\(harness.rawValue):\(id)", nativeSessionId: id, harness: harness, state: .waitingInput, cwd: cwd, host: host)
        }

        let t3DeepOutcome = await router.jump(
            to: session(id: "s-t3", host: .t3(.init(threadId: "thr-42", workspaceRoot: "/tmp/t3-proj", environmentId: "env-uuid-1"))),
            t3Enabled: true
        )
        XCTAssertTrue(t3DeepOutcome.didJump)
        XCTAssertEqual(backend.openedURLs.last?.url.absoluteString, "t3code://threads/env-uuid-1/thr-42")
        XCTAssertEqual(backend.openedURLs.last?.bundleIdentifier, "com.t3tools.t3code")

        let t3FallbackOutcome = await router.jump(
            to: session(id: "s-t3-fallback", cwd: "/tmp/t3-fallback", host: .t3(.init(threadId: nil, workspaceRoot: "/tmp/t3-fallback", environmentId: nil))),
            t3Enabled: true
        )
        XCTAssertTrue(t3FallbackOutcome.didJump)
        XCTAssertEqual(backend.cliCalls.last?.arguments, ["app", "/tmp/t3-fallback"])

        let codexOutcome = await router.jump(
            to: session(id: "cx-native-88", harness: TestHarnessFixtures.codex, cwd: "/tmp/codex-proj", host: .codexDesktop(nativeSessionId: "cx-native-88", workspacePath: "/tmp/codex-proj")),
            t3Enabled: true
        )
        XCTAssertTrue(codexOutcome.didJump)
        XCTAssertEqual(backend.openedURLs.last?.url.absoluteString, "codex://threads/cx-native-88")
        XCTAssertEqual(backend.openedURLs.last?.bundleIdentifier, "com.openai.codex")

        backend.clearRecorded()
        let tmuxOutcome = await router.jump(
            to: session(id: "s-tmux", host: .tmux(paneId: "%9", socketPath: "/tmp/tmux-501/default", outerAppBundleId: "com.github.wez.wezterm")),
            t3Enabled: true
        )
        XCTAssertTrue(tmuxOutcome.didJump)
        XCTAssertTrue(backend.cliCalls.contains {
            $0.arguments == ["-S", "/tmp/tmux-501/default", "select-window", "-t", "@3", ";", "select-pane", "-t", "%9", ";", "switch-client", "-c", "/dev/ttys004", "-t", "work"]
        })
        XCTAssertEqual(backend.activatedBundles.last, "com.github.wez.wezterm")

        backend.clearRecorded()
        let cmuxOutcome = await router.jump(
            to: session(id: "s-cmux", host: .cmux(workspaceId: "workspace:2", paneId: "pane:5", socketPath: "/tmp/cmux.sock")),
            t3Enabled: true
        )
        XCTAssertTrue(cmuxOutcome.didJump)
        XCTAssertEqual(backend.cliCalls.map(\.arguments), [["select-workspace", "--workspace", "workspace:2"], ["focus-pane", "--pane", "pane:5", "--workspace", "workspace:2"]])
        XCTAssertEqual(backend.cliCalls.first?.environmentOverrides["CMUX_SOCKET_PATH"], "/tmp/cmux.sock")
        XCTAssertEqual(backend.activatedBundles.last, "com.cmuxterm.app")

        backend.clearRecorded()
        let wezOutcome = await router.jump(to: session(id: "s-wez", host: .wezterm(paneId: "14", unixSocket: "/tmp/wezterm-gui-sock-501")), t3Enabled: true)
        XCTAssertTrue(wezOutcome.didJump)
        XCTAssertEqual(backend.cliCalls.first?.arguments, ["cli", "activate-pane", "--pane-id", "14"])
        XCTAssertEqual(backend.cliCalls.first?.environmentOverrides["WEZTERM_UNIX_SOCKET"], "/tmp/wezterm-gui-sock-501")
        XCTAssertEqual(backend.activatedBundles.last, "com.github.wez.wezterm")

        backend.clearRecorded()
        let kittyOutcome = await router.jump(to: session(id: "s-kitty", host: .kitty(windowId: "22", listenOn: "unix:/tmp/mykitty-999")), t3Enabled: true)
        XCTAssertTrue(kittyOutcome.didJump)
        XCTAssertEqual(backend.cliCalls.first?.arguments, ["@", "--to", "unix:/tmp/mykitty-999", "focus-window", "--match", "id:22"])
        XCTAssertEqual(backend.activatedBundles.last, "net.kovidgoyal.kitty")

        backend.clearRecorded()
        let codeOutcome = await router.jump(to: session(id: "s-code", cwd: "/tmp/ws-code", host: .vscode(workspacePath: "/tmp/ws-code")), t3Enabled: true)
        let cursorOutcome = await router.jump(to: session(id: "s-cur", cwd: "/tmp/ws-cur", host: .cursor(workspacePath: "/tmp/ws-cur")), t3Enabled: true)
        let zedOutcome = await router.jump(to: session(id: "s-zed", cwd: "/tmp/ws-zed", host: .zed(workspacePath: "/tmp/ws-zed")), t3Enabled: true)
        XCTAssertTrue(codeOutcome.didJump && cursorOutcome.didJump && zedOutcome.didJump)
        XCTAssertEqual(
            backend.cliCalls.map { "\($0.executable)|\($0.arguments.joined(separator: " "))" },
            ["/mock/bin/code|-r /tmp/ws-code", "/mock/bin/cursor|-r /tmp/ws-cur", "/mock/bin/zed|/tmp/ws-zed"]
        )

        backend.clearRecorded()
        let statusOnlyOutcome = await router.jump(to: session(id: "s-iterm", host: .statusOnly(kind: .iterm2, terminalName: "iTerm2")), t3Enabled: true)
        XCTAssertFalse(statusOnlyOutcome.didJump)
        XCTAssertEqual(statusOnlyOutcome, .statusOnly(hostName: "iTerm2", message: "仅可查看状态，请在原应用中打开会话。"))
        XCTAssertTrue(backend.cliCalls.isEmpty)
        XCTAssertTrue(backend.openedURLs.isEmpty)
        XCTAssertTrue(backend.activatedBundles.isEmpty)

        backend.clearRecorded()
        let openInT3 = await router.openNewSessionInHost(workspacePath: "/tmp/anchor-alpha", preferredHost: .t3, t3Enabled: true)
        let openInCodex = await router.openNewSessionInHost(workspacePath: "/tmp/anchor-beta", preferredHost: .codexDesktop, t3Enabled: false)
        XCTAssertTrue(openInT3.didJump)
        XCTAssertTrue(openInCodex.didJump)
        XCTAssertEqual(
            backend.cliCalls.map { "\($0.executable)|\($0.arguments.joined(separator: " "))" },
            ["/mock/bin/t3|app /tmp/anchor-alpha", "/mock/bin/codex|app /tmp/anchor-beta"]
        )
    }

    @MainActor
    func testT3AvailabilityAutoDetectionManualSettingsToggleCoDisplayAndHostFiltering() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t5-seam4-\(UUID().uuidString)", isDirectory: true)
        let fakeHome = sandbox.appendingPathComponent("home", isDirectory: true)
        let fakeApps = sandbox.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeApps, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let emptyAdapter = T3HostAdapter(
            homeDirectory: fakeHome.path,
            environment: ["PATH": "/nonexistent"],
            applicationDirectories: [fakeApps.path],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let emptySnap = emptyAdapter.detectAvailability()
        XCTAssertFalse(emptySnap.isAvailable)
        XCTAssertNil(emptySnap.cliExecutablePath)
        XCTAssertNil(emptySnap.appBundlePath)
        XCTAssertNil(emptySnap.userdataDirectoryPath)

        let betaAppDir = fakeApps.appendingPathComponent("T3 Code (Beta).app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: betaAppDir, withIntermediateDirectories: true)
        let cliURL = fakeHome.appendingPathComponent(".local/bin/t3")
        try FileManager.default.createDirectory(at: cliURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: cliURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cliURL.path)

        let userdataDir = fakeHome.appendingPathComponent(".t3/userdata", isDirectory: true)
        try FileManager.default.createDirectory(at: userdataDir, withIntermediateDirectories: true)
        try Data("env-auto-77\n".utf8).write(to: userdataDir.appendingPathComponent("environment-id"))
        let t3DBPath = userdataDir.appendingPathComponent("statev2.sqlite").path
        try DashboardHostTestHelpers.createT3StateV2Fixture(at: t3DBPath)

        let presentAdapter = T3HostAdapter(
            homeDirectory: fakeHome.path,
            environment: ["PATH": "/nonexistent"],
            applicationDirectories: [fakeApps.path],
            cliSearchPaths: [cliURL.path],
            system: NoopT3SystemBackend()
        )
        let detected = presentAdapter.detectAvailability()
        XCTAssertTrue(detected.isAvailable)
        XCTAssertEqual(detected.cliExecutablePath, T3Paths.normalizePath(cliURL.path))
        XCTAssertEqual(detected.appBundlePath, T3Paths.normalizePath(fakeApps.appendingPathComponent("T3 Code (Beta).app").path))
        XCTAssertEqual(detected.environmentId, "env-auto-77")

        let inspector = FakeProcessInspector(processes: [
            3100: .init(pid: 3100, ppid: 1, routingEnv: ["TMUX_PANE": "%1", "TMUX": "/tmp/tmux-501/default,10,0"]),
            3200: .init(pid: 3200, ppid: 1, routingEnv: ["CURSOR_TRACE_ID": "cur-1", "TERM_PROGRAM": "vscode"])
        ])
        let resolver = HostResolver(t3Host: presentAdapter, processInspector: inspector)
        let prefsURL = sandbox.appendingPathComponent("preferences.json")
        let store = DeckStore(t3Host: presentAdapter, persistence: PreferenceStore(url: prefsURL), defaultProject: nil, hostResolver: resolver)
        XCTAssertTrue(store.isT3Enabled)

        let mixedSnapshot = MonitorSnapshot(
            capturedAt: "2026-12-21T08:00:00.000Z",
            sessions: [
                Self.makeAggregate(sessionId: "claude:native-claude-top", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: "/tmp/alpha"),
                Self.makeAggregate(sessionId: "codex:native-codex-ended-active", harness: TestHarnessFixtures.codex, state: .error, lifecycle: .ended, cwd: "/tmp/alpha"),
                Self.makeAggregate(sessionId: "claude:tmux-live", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/beta", process: .init(pid: 3100, startedAt: "2026-12-21T07:50:00Z")),
                Self.makeAggregate(sessionId: "agy:cursor-live", harness: TestHarnessFixtures.agy, state: .working, cwd: "/tmp/gamma", process: .init(pid: 3200, startedAt: "2026-12-21T07:55:00Z"))
            ]
        )
        store.ingestSnapshot(mixedSnapshot)

        XCTAssertEqual(store.sessions.count, 4)
        XCTAssertEqual(store.activeHostKinds, [.t3, .tmux, .cursor])

        store.hostFilter = .tmux
        XCTAssertEqual(store.visible.map(\.id), ["claude:tmux-live"])
        store.hostFilter = .t3
        XCTAssertEqual(Set(store.visible.map(\.id)), ["t3:t3-top-claude", "t3:t3-codex-persisted"])
        store.hostFilter = nil
        XCTAssertEqual(store.visible.count, 4)

        let popover = PopoverInteractionModel()
        popover.selectedHostKind = .cursor
        XCTAssertEqual(popover.visibleSessions(in: store).map(\.id), ["agy:cursor-live"])
        XCTAssertTrue(popover.handleEscape())
        XCTAssertNil(popover.selectedHostKind)

        XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
        XCTAssertFalse(store.isT3Enabled)
        XCTAssertFalse(store.sessions.contains { $0.id == "codex:native-codex-ended-active" })
        XCTAssertEqual(PreferenceStore(url: prefsURL).load(defaultProject: nil).value.t3IntegrationEnabled, false)
        XCTAssertTrue(SettingsSearchIndex.search("t3 宿主").contains { $0.id == "t3-host-integration" })
    }

    @MainActor
    func testHostActionConvergenceAutoJumpsOnConfirmedT3StartAndSendAndGatesHostActionsForNonT3OrDisabledT3() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t5-seam5-\(UUID().uuidString)", isDirectory: true)
        let userdataDir = sandbox.appendingPathComponent("userdata", isDirectory: true)
        let alphaWorkspace = sandbox.appendingPathComponent("alpha-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: userdataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: alphaWorkspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let envID = "env-act-01"
        try Data("\(envID)\n".utf8).write(to: userdataDir.appendingPathComponent("environment-id"))
        try DashboardHostTestHelpers.createT3StateV2Fixture(at: userdataDir.appendingPathComponent("statev2.sqlite").path)

        let fakeT3CLI = sandbox.appendingPathComponent("fake-t3")
        let logFile = sandbox.appendingPathComponent("t3-invocations.log")
        let cliScript = """
        #!/bin/sh
        set -eu
        prompt=$(/bin/cat)
        printf '%s|%s\\n' "$*" "$prompt" >> '\(logFile.path)'
        if [ "$1" = "thread" ] && [ "$2" = "send" ]; then
          printf '{"threadId":"%s","delivery":"sent"}\\n' "$4"
          exit 0
        fi
        if [ "$1" = "thread" ] && [ "$2" = "start" ]; then
          printf '{"threadId":"t3-created-thread-99","projectId":"proj-alpha","runId":"run-1"}\\n'
          exit 0
        fi
        exit 2
        """
        try Data(cliScript.utf8).write(to: fakeT3CLI)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeT3CLI.path)

        let backend = RecordingHostExecutionBackend()
        let router = HostRouter(backend: backend)
        let inspector = FakeProcessInspector(processes: [
            4100: .init(pid: 4100, ppid: 1, routingEnv: ["TMUX_PANE": "%2", "TMUX": "/tmp/tmux-501/default,1,0"])
        ])
        let t3Host = T3HostAdapter(
            userdataDirectoryPath: userdataDir.path,
            executable: fakeT3CLI.path,
            applicationDirectories: [],
            cliSearchPaths: [fakeT3CLI.path]
        )
        let resolver = HostResolver(t3Host: t3Host, processInspector: inspector)
        let store = DeckStore(
            t3Host: t3Host,
            persistence: PreferenceStore(url: sandbox.appendingPathComponent("preferences.json")),
            defaultProject: alphaWorkspace.path,
            hostResolver: resolver,
            hostRouter: router
        )

        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-21T09:00:00.000Z",
            sessions: [
                Self.makeAggregate(sessionId: "claude:native-claude-top", harness: TestHarnessFixtures.claude, state: .waitingInput, cwd: alphaWorkspace.path),
                Self.makeAggregate(sessionId: "claude:tmux-only", harness: TestHarnessFixtures.claude, state: .working, cwd: alphaWorkspace.path, process: .init(pid: 4100, startedAt: "2026-12-21T08:50:00Z"))
            ]
        )
        store.ingestSnapshot(snapshot)

        let t3Session = try XCTUnwrap(store.sessions.first { $0.id == "t3:t3-top-claude" })
        let tmuxSession = try XCTUnwrap(store.sessions.first { $0.id == "claude:tmux-only" })
        let alphaProject = try XCTUnwrap(store.preferences.projects.first)

        XCTAssertTrue(store.canCreateNewT3Session)
        XCTAssertTrue(store.canSendHostAction(to: t3Session))
        XCTAssertFalse(store.canSendHostAction(to: tmuxSession))

        backend.clearRecorded()
        let wsOpenOutcome = await store.openNewSessionInHost(workspacePath: alphaProject.path, preferredHost: .t3)
        XCTAssertTrue(wsOpenOutcome.didJump)
        XCTAssertNil(store.intent)
        XCTAssertEqual(backend.cliCalls.last?.arguments, ["app", T3Paths.normalizePath(alphaProject.path)])

        backend.clearRecorded()
        store.selectSession(t3Session.id)
        XCTAssertTrue(store.canUseQuickCommandsOnSelection)
        store.prepareSend("Review latest commit")
        let sendIntent = try XCTUnwrap(store.intent)
        if case .existing(let targetThreadID, _, _) = sendIntent.target {
            XCTAssertEqual(targetThreadID, "t3-top-claude")
        } else {
            XCTFail("Expected .existing target")
        }

        store.confirm(sendIntent)
        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(3)) {
            !store.isSending && backend.openedURLs.contains { $0.url.absoluteString == "t3code://threads/env-act-01/t3-top-claude" }
        }
        XCTAssertEqual(backend.openedURLs.last?.url.absoluteString, "t3code://threads/env-act-01/t3-top-claude")

        backend.clearRecorded()
        store.prepareNew(project: alphaProject, prompt: "Implement new spec")
        let startIntent = try XCTUnwrap(store.intent)
        store.confirm(startIntent)
        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(3)) {
            !store.isSending && backend.openedURLs.contains { $0.url.absoluteString == "t3code://threads/env-act-01/t3-created-thread-99" }
        }
        XCTAssertEqual(backend.openedURLs.last?.url.absoluteString, "t3code://threads/env-act-01/t3-created-thread-99")

        let invocationLog = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertTrue(invocationLog.contains("thread send --json t3-top-claude -|Review latest commit"))
        XCTAssertTrue(invocationLog.contains("thread start --json \(T3Paths.normalizePath(alphaProject.path)) -|Implement new spec"))

        store.selectSession(tmuxSession.id)
        XCTAssertFalse(store.canUseQuickCommandsOnSelection)
        store.prepareSend("Must not send to tmux")
        XCTAssertNil(store.intent)
        store.input(.command(0))
        XCTAssertNil(store.intent)

        backend.clearRecorded()
        XCTAssertTrue(store.edit(.t3IntegrationEnabled(false)))
        XCTAssertFalse(store.canCreateNewT3Session)
        XCTAssertFalse(store.canUseQuickCommandsOnSelection)
        store.prepareNew(project: alphaProject, prompt: "Blocked while T3 disabled")
        XCTAssertNil(store.intent)
        let disabledOpen = await store.openNewSessionInHost(workspacePath: alphaProject.path, preferredHost: .t3)
        XCTAssertFalse(disabledOpen.didJump)
        XCTAssertTrue(backend.cliCalls.isEmpty)
    }

    @MainActor
    func testSharedT3HostAdapterServesIdentityCatalogAndProjectsFromSingleWALCachedSnapshot() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-t5-wal-cache-\(UUID().uuidString)", isDirectory: true)
        let userdataDir = sandbox.appendingPathComponent("userdata", isDirectory: true)
        let projA = sandbox.appendingPathComponent("RepoA", isDirectory: true)
        let projB = sandbox.appendingPathComponent("RepoB", isDirectory: true)
        try FileManager.default.createDirectory(at: userdataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        try "env-wal-1\n".write(to: userdataDir.appendingPathComponent("environment-id"), atomically: true, encoding: .utf8)
        let dbPath = userdataDir.appendingPathComponent("statev2.sqlite").path
        try DashboardHostTestHelpers.createT3StateV2Fixture(at: dbPath)

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let escapedA = projA.path.replacingOccurrences(of: "'", with: "''")
        let escapedB = projB.path.replacingOccurrences(of: "'", with: "''")
        XCTAssertEqual(sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            UPDATE projection_projects SET workspace_root = '\(escapedA)' WHERE project_id = 'proj-alpha';
            """, nil, nil, nil), SQLITE_OK)

        let t3Host = T3HostAdapter(
            userdataDirectoryPath: userdataDir.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let resolver = HostResolver(t3Host: t3Host)
        let store = DeckStore(
            t3Host: t3Host,
            persistence: PreferenceStore(url: sandbox.appendingPathComponent("preferences.json")),
            defaultProject: nil,
            hostResolver: resolver
        )
        XCTAssertEqual(t3Host.databaseOpenCount, 0)

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T07:00:00.000Z",
            sessions: [Self.makeAggregate(sessionId: "claude:native-claude-top", harness: TestHarnessFixtures.claude, state: .working, cwd: projA.path)]
        ))
        XCTAssertEqual(t3Host.databaseOpenCount, 1)
        XCTAssertEqual(store.sessions.first?.host.t3ThreadId, "t3-top-claude")

        await store.refreshDiscoveredProjects()
        XCTAssertEqual(store.discoveredProjects.map(\.path), [T3Paths.normalizePath(projA.path)])
        XCTAssertEqual(t3Host.readProjects().map(\.path), [T3Paths.normalizePath(projA.path)])
        XCTAssertEqual(t3Host.identityCatalog().match(harness: TestHarnessFixtures.claude, nativeSessionIDs: ["native-claude-top"])?.identity.threadId, "t3-top-claude")
        XCTAssertEqual(t3Host.databaseOpenCount, 1)
        XCTAssertFalse(t3Host.needsRefresh)

        XCTAssertEqual(sqlite3_exec(db, """
            INSERT INTO projection_projects VALUES
              ('proj-beta', 'Beta', '\(escapedB)', '2026-12-21T07:05:00Z', NULL, NULL, '[]');
            UPDATE orchestration_v2_projection_threads
              SET title = 'Claude Updated Title' WHERE thread_id = 't3-top-claude';
            """, nil, nil, nil), SQLITE_OK)
        XCTAssertTrue(t3Host.needsRefresh)

        await store.refreshDiscoveredProjects()
        XCTAssertEqual(t3Host.databaseOpenCount, 2)
        XCTAssertEqual(store.discoveredProjects.map(\.path), [T3Paths.normalizePath(projB.path), T3Paths.normalizePath(projA.path)])
        XCTAssertTrue(resolver.hasVisitChanges)
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-21T07:05:00.000Z",
            sessions: [Self.makeAggregate(sessionId: "claude:native-claude-top", harness: TestHarnessFixtures.claude, state: .working, cwd: projA.path)]
        ))
        XCTAssertFalse(resolver.hasVisitChanges)
        XCTAssertEqual(store.sessions.first?.title, "Claude Updated Title")
        XCTAssertEqual(t3Host.databaseOpenCount, 2)

        let topSession = DeckSession(sessionId: "claude:top", state: .working, host: .t3(.init(threadId: "t1", sourceThreadId: "t1")))
        XCTAssertEqual(topSession.host.lineageMetadata?.isSubagent, false)
        XCTAssertNil(topSession.branchLabel)
        let subagentSession = DeckSession(sessionId: "claude:sub", state: .working, host: .t3(.init(threadId: "t1", sourceThreadId: "sub-1")))
        XCTAssertEqual(subagentSession.host.lineageMetadata?.isSubagent, true)
        XCTAssertNil(subagentSession.branchLabel)
        let forkSession = DeckSession(sessionId: "claude:fork", state: .working, host: .t3(.init(threadId: "t2", sourceThreadId: "t2", forkedFromThreadId: "t1", forkedFromTitle: "Main")))
        XCTAssertEqual(forkSession.host.lineageMetadata?.isSubagent, false)
        XCTAssertEqual(forkSession.branchLabel, "分支 · 来自 Main")
        let forkSubagent = DeckSession(sessionId: "claude:fork-sub", state: .working, host: .t3(.init(threadId: "t2", sourceThreadId: "sub-2", forkedFromThreadId: "t1", forkedFromTitle: "Main")))
        XCTAssertEqual(forkSubagent.host.lineageMetadata?.isSubagent, true)
        XCTAssertEqual(forkSubagent.branchLabel, "分支 · 来自 Main")
    }

    @MainActor
    func testHostDescriptorSingleSourceOfTruthAcrossModelsResolverAndRouter() async throws {
        XCTAssertEqual(Set(HostDescriptor.all.keys), Set(DeckHostKind.allCases))
        for kind in DeckHostKind.allCases {
            let desc = kind.descriptor
            XCTAssertEqual(desc.kind, kind)
            XCTAssertEqual(kind.displayName, desc.displayName)
            XCTAssertEqual(kind.shortLabel, desc.shortLabel)
            XCTAssertEqual(kind.bundleIdentifier, desc.primaryBundleIdentifier)
            XCTAssertEqual(kind.supportsJumpByDefault, desc.supportsJumpByDefault)
            XCTAssertEqual(kind.supportsEmptyWorkspaceLaunch, desc.supportsEmptyWorkspaceLaunch)
            XCTAssertEqual(kind.supportsHostActions, desc.supportsHostActions)
            if kind.supportsJumpByDefault {
                XCTAssertNotNil(desc.cli)
            }
        }

        XCTAssertEqual(T3Paths.bundleIdentifier, DeckHostKind.t3.bundleIdentifier)
        XCTAssertEqual(T3Paths.candidateBundleIdentifiers, DeckHostKind.t3.descriptor.allBundleIdentifiers)
        XCTAssertTrue(DeckHostKind.t3.descriptor.matchesBundleIdentifier("com.t3tools.t3code"))
        XCTAssertTrue(DeckHostKind.t3.descriptor.matchesBundleIdentifier("com.t3tools.t3code.beta"))
        XCTAssertTrue(DeckHostKind.t3.descriptor.matchesBundleIdentifier("com.t3tools.t3code-beta"))
        XCTAssertFalse(DeckHostKind.t3.descriptor.matchesBundleIdentifier("com.t3tools.t3code2"))
        XCTAssertTrue(DeckHostKind.t3.descriptor.matchesAppName("T3 Code (Beta).app"))
        XCTAssertEqual(HostDescriptor.descriptor(matchingBundleIdentifier: "com.t3tools.t3code.beta")?.kind, .t3)
        XCTAssertEqual(HostDescriptor.descriptor(matchingBundleIdentifier: "com.microsoft.VSCodeInsiders")?.kind, .vscode)
        XCTAssertEqual(HostDescriptor.descriptor(matchingBundleIdentifier: "dev.zed.Zed-Preview")?.kind, .zed)

        for expectedOuter in [
            "com.github.wez.wezterm", "net.kovidgoyal.kitty", "com.cmuxterm.app",
            "com.googlecode.iterm2", "com.mitchellh.ghostty", "com.apple.Terminal",
            "io.appmakes.otty", "org.alacritty", "dev.warp.Warp-Stable",
            "dev.warp.Warp-Preview", "com.todesktop.230313mzl4w4u92",
            "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders",
            "dev.zed.Zed", "dev.zed.Zed-Preview"
        ] {
            XCTAssertTrue(HostDescriptor.isKnownOuterTerminalBundle(expectedOuter))
        }
        XCTAssertFalse(HostDescriptor.isKnownOuterTerminalBundle("com.t3tools.t3code"))
        XCTAssertFalse(HostDescriptor.isKnownOuterTerminalBundle("com.openai.codex"))
        XCTAssertEqual(SysctlProcessInspector.whitelistedEnvKeys, HostDescriptor.whitelistedRoutingEnvKeys)
        XCTAssertTrue(HostDescriptor.whitelistedRoutingEnvKeys.contains("TMUX_PANE"))
        XCTAssertTrue(HostDescriptor.whitelistedRoutingEnvKeys.contains("WEZTERM_PANE"))
        XCTAssertTrue(HostDescriptor.whitelistedRoutingEnvKeys.contains("TERM_PROGRAM"))
        XCTAssertTrue(HostDescriptor.whitelistedRoutingEnvKeys.contains("__CFBundleIdentifier"))

        let inspector = FakeProcessInspector(processes: [
            9101: .init(pid: 9101, ppid: 9100, routingEnv: ["TMUX_PANE": "%11", "TMUX": "/tmp/tmux-501/default,1,0"]),
            9100: .init(pid: 9100, ppid: 1, bundleIdentifier: "dev.warp.Warp-Preview"),
            9102: .init(pid: 9102, ppid: 1, bundleIdentifier: "com.microsoft.VSCodeInsiders"),
            9103: .init(pid: 9103, ppid: 1, bundleIdentifier: "dev.zed.Zed-Preview"),
            9104: .init(pid: 9104, ppid: 1, routingEnv: ["TERM_PROGRAM": "alacritty"]),
            9105: .init(pid: 9105, ppid: 1, routingEnv: ["TERM_PROGRAM": "WarpTerminal"]),
            9106: .init(pid: 9106, ppid: 1, bundleIdentifier: "io.appmakes.otty")
        ])
        let resolver = HostResolver(t3Host: .noop(), codexOriginatorReader: .disabled, processInspector: inspector)
        let resolved = resolver.resolveHosts(
            for: MonitorSnapshot(
                capturedAt: "2026-12-24T07:00:00Z",
                sessions: [
                    Self.makeAggregate(sessionId: "claude:tmux-warp", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/w", process: .init(pid: 9101, startedAt: "2026-12-24T06:50:00Z")),
                    Self.makeAggregate(sessionId: "claude:code-insiders", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/ci", process: .init(pid: 9102, startedAt: "2026-12-24T06:50:00Z")),
                    Self.makeAggregate(sessionId: "claude:zed-preview", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/zp", process: .init(pid: 9103, startedAt: "2026-12-24T06:50:00Z")),
                    Self.makeAggregate(sessionId: "claude:alacritty", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/al", process: .init(pid: 9104, startedAt: "2026-12-24T06:50:00Z")),
                    Self.makeAggregate(sessionId: "claude:warp", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/wp", process: .init(pid: 9105, startedAt: "2026-12-24T06:50:00Z")),
                    Self.makeAggregate(sessionId: "claude:otty", harness: TestHarnessFixtures.claude, state: .working, cwd: "/tmp/ot", process: .init(pid: 9106, startedAt: "2026-12-24T06:50:00Z"))
                ]
            ),
            t3Enabled: false
        )
        XCTAssertEqual(resolved.hostsBySessionID["claude:tmux-warp"], .tmux(paneId: "%11", socketPath: "/tmp/tmux-501/default", outerAppBundleId: "dev.warp.Warp-Preview"))
        XCTAssertEqual(resolved.hostsBySessionID["claude:code-insiders"], .vscode(workspacePath: "/tmp/ci"))
        XCTAssertEqual(resolved.hostsBySessionID["claude:zed-preview"], .zed(workspacePath: "/tmp/zp"))
        XCTAssertEqual(resolved.hostsBySessionID["claude:alacritty"], .statusOnly(kind: .unknownTerminal, terminalName: "Alacritty", bundleId: "org.alacritty"))
        XCTAssertEqual(resolved.hostsBySessionID["claude:warp"], .statusOnly(kind: .unknownTerminal, terminalName: "Warp", bundleId: "dev.warp.Warp-Stable"))
        XCTAssertEqual(resolved.hostsBySessionID["claude:otty"], .statusOnly(kind: .unknownTerminal, terminalName: "Otty", bundleId: "io.appmakes.otty"))

        let backend = RecordingHostExecutionBackend()
        let router = HostRouter(backend: backend)
        _ = await router.jump(to: DeckSession(sessionId: "claude:wez-desc", state: .working, host: .wezterm(paneId: "5", unixSocket: nil)), t3Enabled: true)
        _ = await router.jump(to: DeckSession(sessionId: "claude:kit-desc", state: .working, host: .kitty(windowId: "8", listenOn: nil)), t3Enabled: true)
        XCTAssertEqual(backend.resolvedRequests.map(\.name), [DeckHostKind.wezterm.descriptor.cli?.binaryName, DeckHostKind.kitty.descriptor.cli?.binaryName])
        XCTAssertEqual(backend.resolvedRequests.first?.candidates, DeckHostKind.wezterm.descriptor.cli?.candidatePaths())
        XCTAssertEqual(backend.resolvedRequests.last?.candidates, DeckHostKind.kitty.descriptor.cli?.candidatePaths())
        XCTAssertEqual(backend.activatedBundles, [DeckHostKind.wezterm.bundleIdentifier, DeckHostKind.kitty.bundleIdentifier].compactMap { $0 })
    }

    func testCodexSQLiteOriginatorReaderLocalSubstitutableWALCacheAndDisabledMode() throws {
        XCTAssertNil(CodexSQLiteOriginatorReader.disabled.databaseURL)
        XCTAssertNil(CodexSQLiteOriginatorReader.disabled.databasePath)
        XCTAssertNil(CodexSQLiteOriginatorReader.disabled.originator(forNativeSessionId: "cx-desktop-1"))
        XCTAssertEqual(CodexSQLiteOriginatorReader.disabled.databaseOpenCount, 0)

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-c8-codex-\(UUID().uuidString)", isDirectory: true)
        let codexHome = sandbox.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let dbURL = codexHome.appendingPathComponent("state_5.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(
            sqlite3_exec(db, """
                PRAGMA journal_mode=WAL;
                CREATE TABLE threads (id TEXT PRIMARY KEY, source TEXT, thread_source TEXT, originator TEXT, archived INTEGER DEFAULT 0, cwd TEXT);
                INSERT INTO threads VALUES
                    ('cx-desktop-1', 'app-server', 'desktop', 'Codex Desktop', 0, '/tmp/cx-desk'),
                    ('cx-t3-1', 'app-server', 't3', 'T3 Code', 0, '/tmp/cx-t3'),
                    ('cx-tui-1', 'cli', 'tui', 'codex-tui', 0, '/tmp/cx-tui');
                """, nil, nil, nil),
            SQLITE_OK
        )

        let reader = CodexSQLiteOriginatorReader(codexHome: codexHome)
        XCTAssertEqual(reader.databasePath, DeckProject.normalizePath(dbURL.path))
        XCTAssertEqual(reader.originator(forNativeSessionId: "cx-desktop-1"), "Codex Desktop")
        XCTAssertEqual(reader.originator(forNativeSessionId: "cx-t3-1"), "T3 Code")
        XCTAssertEqual(reader.originator(forNativeSessionId: "cx-tui-1"), "codex-tui")
        XCTAssertNil(reader.originator(forNativeSessionId: "missing-id"))
        XCTAssertEqual(reader.databaseOpenCount, 1)

        XCTAssertEqual(
            sqlite3_exec(db, "INSERT INTO threads VALUES ('cx-work-2', 'app-server', 'desktop', 'codex_work_desktop', 0, '/tmp/cx-work');", nil, nil, nil),
            SQLITE_OK
        )
        XCTAssertEqual(reader.originator(forNativeSessionId: "cx-work-2"), "codex_work_desktop")
        XCTAssertEqual(reader.databaseOpenCount, 2)

        let envReader = CodexSQLiteOriginatorReader.standard(environment: ["CODEX_HOME": codexHome.path])
        let resolver = HostResolver(t3Host: .noop(), codexOriginatorReader: envReader)
        let resolved = resolver.resolveHosts(
            for: MonitorSnapshot(
                capturedAt: "2026-12-24T07:05:00Z",
                sessions: [Self.makeAggregate(sessionId: "codex:cx-work-2", harness: TestHarnessFixtures.codex, state: .working, cwd: "/tmp/cx-work")]
            ),
            t3Enabled: false
        )
        XCTAssertEqual(resolved.hostsBySessionID["codex:cx-work-2"], .codexDesktop(nativeSessionId: "cx-work-2", workspacePath: "/tmp/cx-work"))
    }

    // MARK: - Hermes End-to-End & Host Routing (from HermesEndToEndTests)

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
        let hermesDef = try XCTUnwrap(catalog[TestHarnessFixtures.hermes])
        XCTAssertEqual(hermesDef.displayName, "Hermes")
        XCTAssertEqual(hermesDef.shortLabel, "Hermes")
        XCTAssertNotNil(hermesDef.setupHint?.nonEmptyTrimmed)
        XCTAssertTrue(hermesDef.requiresHostRestartAfterSetup)
        XCTAssertTrue(SettingsSearchIndex.search("Hermes", catalog: catalog).contains { $0.id == "harness-onboarding" })

        let setupService = runtime.makeSetupService(options: .init(isolateEnvironment: true, pathEnvOverride: fakeBin.path))
        let monitorService = runtime.makeMonitorService(options: .init(socketPath: socketPath, watchedHarnesses: [], scanIntervalMilliseconds: 5000, enableT3AcpScan: false))

        let store = DeckStore(
            monitor: monitorService, t3Host: .unavailable(), persistence: InMemoryPreferenceStore(),
            defaultProject: nil, hostResolver: HostResolver(t3Host: .unavailable()), harnessCatalog: catalog
        )
        let onboarding = HarnessOnboardingController(service: setupService)
        store.attachHarnessOnboarding(onboarding)

        await onboarding.refresh()
        let beforeItem = try XCTUnwrap(onboarding.report?.harnesses.first { $0.harness == TestHarnessFixtures.hermes })
        XCTAssertEqual(beforeItem.status, .notInstalled)
        XCTAssertEqual(beforeItem.executablePath, fakeHermesCLI.path)
        XCTAssertTrue(beforeItem.defaultSelected)

        await onboarding.previewSetup(for: [TestHarnessFixtures.hermes])
        let confirmation = try XCTUnwrap(onboarding.activePreviewConfirmation)
        XCTAssertEqual(confirmation.restartRequiredHarnesses, [TestHarnessFixtures.hermes])
        XCTAssertEqual(confirmation.plan.files.map(\.action), [.create, .create])

        let pluginDir = hermesHome.appendingPathComponent("plugins/agent-monitor", isDirectory: true)
        XCTAssertFalse(fm.fileExists(atPath: pluginDir.path))

        let confirmed = await onboarding.confirmActivePreview()
        XCTAssertTrue(confirmed)
        XCTAssertNil(onboarding.errorMessage)
        XCTAssertEqual(onboarding.pendingRestartHarnesses, [TestHarnessFixtures.hermes])
        XCTAssertTrue(store.onboardingSlice.projection.hasPendingHostRestarts)
        XCTAssertEqual(try String(contentsOf: configYamlURL, encoding: .utf8), originalConfigYaml)
        XCTAssertEqual(try String(contentsOf: profileConfigURL, encoding: .utf8), originalProfileYaml)
        XCTAssertFalse(fm.fileExists(atPath: hermesHome.appendingPathComponent("profiles/work/plugins").path))

        store.startMonitoring()
        defer { store.stopMonitoring() }

        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(5)) { store.isMonitorConnected }
        XCTAssertTrue(store.isMonitorConnected)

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

        await DashboardHostTestHelpers.waitUntil(timeout: .seconds(6)) {
            onboarding.pendingRestartHarnesses.isEmpty
                && store.sessions.contains {
                    $0.id == "hermes:e2e-1"
                        && $0.harness == TestHarnessFixtures.hermes
                        && $0.instances.count >= 2
                        && $0.state == .finished
                }
        }
        pyProcess.waitUntilExit()
        let stderrText = String(data: pyStderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(pyProcess.terminationStatus, 0, "python3 plugin driver failed: \(stderrText)")
        XCTAssertTrue(onboarding.pendingRestartHarnesses.isEmpty)

        let session = try XCTUnwrap(store.sessions.first { $0.id == "hermes:e2e-1" })
        XCTAssertEqual(session.harness, TestHarnessFixtures.hermes)
        XCTAssertEqual(session.title, "Hermes E2E")
        XCTAssertGreaterThanOrEqual(session.instances.count, 2)
        XCTAssertEqual(session.process?.shared, false)
        XCTAssertTrue(session.instances.contains { $0.blindSpots.contains("approval_state") })

        await onboarding.previewUninstall(for: [TestHarnessFixtures.hermes])
        XCTAssertEqual(onboarding.activePreviewPlan?.operation, "uninstall")
        let uninstalled = await onboarding.confirmActivePreview()
        XCTAssertTrue(uninstalled)
        XCTAssertNil(onboarding.errorMessage)
        XCTAssertEqual(onboarding.report?.harnesses.first { $0.harness == TestHarnessFixtures.hermes }?.status, .notInstalled)
        XCTAssertFalse(fm.fileExists(atPath: pluginDir.path))
        XCTAssertEqual(try String(contentsOf: configYamlURL, encoding: .utf8), originalConfigYaml)
        XCTAssertEqual(try String(contentsOf: profileConfigURL, encoding: .utf8), originalProfileYaml)
    }

    @MainActor
    func testHermesFilterAttentionQueueAndAllSevenJumpablePlusThreeReadOnlyHosts() async throws {
        let inspector = FakeProcessInspector(processes: [
            2101: .init(pid: 2101, ppid: 2100, routingEnv: [:]),
            2100: .init(pid: 2100, ppid: 2099, routingEnv: ["TMUX": "/tmp/tmux-501/default,123,0", "TMUX_PANE": "%7"]),
            2099: .init(pid: 2099, ppid: 1, routingEnv: [:], bundleIdentifier: "com.github.wez.wezterm"),
            2102: .init(pid: 2102, ppid: 1, routingEnv: ["CMUX_WORKSPACE_ID": "ws-hm", "CMUX_PANE_ID": "pane-hm", "CMUX_SOCKET_PATH": "/tmp/cmux-hm.sock"]),
            2103: .init(pid: 2103, ppid: 1, routingEnv: ["WEZTERM_PANE": "9", "WEZTERM_UNIX_SOCKET": "/tmp/wez-hm.sock"]),
            2104: .init(pid: 2104, ppid: 1, routingEnv: ["KITTY_WINDOW_ID": "31", "KITTY_LISTEN_ON": "unix:/tmp/kitty-hm.sock"]),
            2105: .init(pid: 2105, ppid: 1, routingEnv: ["TERM_PROGRAM": "vscode"]),
            2106: .init(pid: 2106, ppid: 1, routingEnv: ["CURSOR_TRACE_ID": "trace-hm", "TERM_PROGRAM": "vscode"]),
            2107: .init(pid: 2107, ppid: 1, routingEnv: ["ZED_TERM": "true"]),
            2108: .init(pid: 2108, ppid: 1, routingEnv: ["TERM_PROGRAM": "Apple_Terminal"], bundleIdentifier: "com.apple.Terminal"),
            2109: .init(pid: 2109, ppid: 1, routingEnv: ["TERM_PROGRAM": "iTerm.app"], bundleIdentifier: "com.googlecode.iterm2"),
            2110: .init(pid: 2110, ppid: 1, routingEnv: ["TERM_PROGRAM": "ghostty"], bundleIdentifier: "com.mitchellh.ghostty"),
            2111: .init(pid: 2111, ppid: 1, routingEnv: ["WEZTERM_PANE": "99", "WEZTERM_UNIX_SOCKET": "/tmp/wez-daemon.sock"])
        ])
        let workspaceProbe = CountingWorkspaceProbe()
        let backend = RecordingHostExecutionBackend()
        backend.stubCLIOutput(executableSuffix: "/tmux", matchingArg: "display-message", result: .init(exitCode: 0, stdout: "main\t@1\n"))
        backend.stubCLIOutput(executableSuffix: "/tmux", matchingArg: "list-clients", result: .init(exitCode: 0, stdout: "/dev/ttys001\tmain\t2099\n"))
        let resolver = HostResolver(t3Host: .unavailable(), codexOriginatorReader: .disabled, processInspector: inspector, workspaceHostProbe: workspaceProbe)
        let router = HostRouter(backend: backend, t3Host: .unavailable())
        let store = DeckStore(t3Host: .unavailable(), persistence: InMemoryPreferenceStore(), defaultProject: nil, hostResolver: resolver, hostRouter: router)

        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-30T10:05:00Z",
            sessions: [
                Self.makeHermesAggregate(id: "claude:other", harness: TestHarnessFixtures.claude, state: .working, reason: "running", cwd: "/tmp/claude", title: "Claude Work", pid: 2101),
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

        store.harnessFilter = TestHarnessFixtures.hermes
        XCTAssertFalse(store.visible.contains { $0.harness != TestHarnessFixtures.hermes })
        XCTAssertEqual(store.visible.count, 11)
        store.harnessFilter = nil

        XCTAssertEqual(store.attentionQueue.map(\.id), ["hermes:tmux", "hermes:cmux", "hermes:wezterm"])

        let byID = Dictionary(uniqueKeysWithValues: store.sessions.map { ($0.id, $0) })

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
            XCTAssertEqual(session.host.kind, kind)
            XCTAssertTrue(session.host.supportsJump)
            XCTAssertFalse(session.host.supportsHostActions)
            backend.clearRecorded()
            let outcome = await router.jump(to: session, t3Enabled: false)
            guard case .jumped(let jumpedKind, _, _) = outcome else {
                XCTFail("Expected .jumped for \(id), got \(outcome)")
                continue
            }
            XCTAssertEqual(jumpedKind, kind)
            XCTAssertTrue(backend.cliCalls.contains { $0.executable.hasSuffix("/\(executableSuffix)") })
        }

        let readOnly: [(String, DeckHostKind)] = [
            ("hermes:terminal", .terminalApp),
            ("hermes:iterm2", .iterm2),
            ("hermes:ghostty", .ghostty)
        ]
        for (id, kind) in readOnly {
            let session = try XCTUnwrap(byID[id])
            XCTAssertEqual(session.host.kind, kind)
            XCTAssertFalse(session.host.supportsJump)
            backend.clearRecorded()
            let outcome = await router.jump(to: session, t3Enabled: false)
            if case .statusOnly = outcome {
                XCTAssertTrue(backend.cliCalls.isEmpty)
            } else {
                XCTFail("Expected .statusOnly for \(id), got \(outcome)")
            }
        }

        let sharedSession = try XCTUnwrap(byID["hermes:shared-gateway"])
        XCTAssertEqual(sharedSession.host.kind, .observer)
        XCTAssertFalse(sharedSession.host.supportsJump)
        XCTAssertEqual(workspaceProbe.callCount, 0)
    }

    // MARK: - OpenClaw Local TUI Setup & Host Routing (from OpenClawLocalTuiSeamsTests)

    @MainActor
    func testOpenClawOnboardingPreviewConfirmUninstallPreservesJson5AndDoesNotBlockBatchOnCorruptConfig() async throws {
        let catalog = HarnessCatalog.bundledDefault
        let openclawDef = try XCTUnwrap(catalog[TestHarnessFixtures.openclaw])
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

        let inspectedOC = try XCTUnwrap(controller.report?.harnesses.first { $0.harness == TestHarnessFixtures.openclaw })
        XCTAssertEqual(inspectedOC.status, .notInstalled)
        XCTAssertEqual(inspectedOC.executablePath, openclawCLI.path)
        XCTAssertTrue(inspectedOC.defaultSelected)

        await controller.previewSetup(for: [TestHarnessFixtures.openclaw])
        let setupConfirmation = try XCTUnwrap(controller.activePreviewConfirmation)
        XCTAssertTrue(setupConfirmation.canConfirm)
        XCTAssertEqual(setupConfirmation.restartRequiredHarnesses, [TestHarnessFixtures.openclaw])
        XCTAssertTrue(setupConfirmation.plan.needsBackup)
        XCTAssertEqual(setupConfirmation.plan.files.count, 2)
        let configPlanned = try XCTUnwrap(setupConfirmation.plan.files.first { $0.role == "config" })
        let observerPlanned = try XCTUnwrap(setupConfirmation.plan.files.first { $0.role == "gateway-observer" })
        XCTAssertEqual(configPlanned.action, .update)
        XCTAssertEqual(observerPlanned.action, .create)
        XCTAssertNil(configPlanned.content)
        XCTAssertNil(observerPlanned.content)
        XCTAssertEqual(try String(contentsOf: openclawConfigURL, encoding: .utf8), originalJSON5)

        let installed = await controller.confirmActivePreview()
        XCTAssertTrue(installed)
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(controller.pendingRestartHarnesses, [TestHarnessFixtures.openclaw])
        XCTAssertEqual(controller.lastBackups.count, 1)
        XCTAssertEqual(try String(contentsOfFile: controller.lastBackups[0].backupPath, encoding: .utf8), originalJSON5)

        let installedText = try String(contentsOf: openclawConfigURL, encoding: .utf8)
        XCTAssertTrue(installedText.contains("// Personal OpenClaw JSON5 config"))
        XCTAssertTrue(installedText.contains("TOP_SECRET_OPENCLAW_TOKEN"))
        XCTAssertTrue(installedText.contains(syncedDir.appendingPathComponent("src/adapters/openclaw-plugin").path))
        let attrs = try FileManager.default.attributesOfItem(atPath: openclawConfigURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        await controller.previewUninstall(for: [TestHarnessFixtures.openclaw])
        let uninstallConfirmation = try XCTUnwrap(controller.activePreviewConfirmation)
        XCTAssertTrue(uninstallConfirmation.canConfirm)
        let uninstalled = await controller.confirmActivePreview()
        XCTAssertTrue(uninstalled)
        XCTAssertEqual(try String(contentsOf: openclawConfigURL, encoding: .utf8), originalJSON5)
        XCTAssertEqual(controller.report?.harnesses.first { $0.harness == TestHarnessFixtures.openclaw }?.status, .notInstalled)

        let corruptJSON5 = "{ gateway: { auth: { token: 'TOP_SECRET_CORRUPT' } } /* broken"
        try Data(corruptJSON5.utf8).write(to: openclawConfigURL)

        await controller.previewSetup(for: [TestHarnessFixtures.openclaw, TestHarnessFixtures.claude])
        let batchConfirmation = try XCTUnwrap(controller.activePreviewConfirmation)
        XCTAssertTrue(batchConfirmation.plan.hasErrors)
        XCTAssertTrue(batchConfirmation.plan.hasChanges)
        XCTAssertTrue(batchConfirmation.canConfirm)

        _ = await controller.confirmActivePreview()
        XCTAssertNil(controller.activePreviewConfirmation)
        let skipMessage = try XCTUnwrap(controller.errorMessage)
        XCTAssertTrue(skipMessage.contains("OpenClaw"))
        XCTAssertFalse(skipMessage.contains("TOP_SECRET_CORRUPT"))
        XCTAssertEqual(try String(contentsOf: openclawConfigURL, encoding: .utf8), corruptJSON5)
        XCTAssertEqual(controller.report?.harnesses.first { $0.harness == TestHarnessFixtures.openclaw }?.status, .invalidConfig)
        XCTAssertEqual(controller.report?.harnesses.first { $0.harness == TestHarnessFixtures.claude }?.status, .installed)
    }

    @MainActor
    func testOpenClawLocalTuiSessionsFilterAttentionQueueAndRouteAcrossSevenJumpableHostsAndThreeReadOnlyTerminals() async throws {
        let inspector = FakeProcessInspector(processes: [
            2001: .init(pid: 2001, ppid: 2000, routingEnv: ["TMUX": "/tmp/tmux-501/oc,2000,0", "TMUX_PANE": "%12"]),
            2000: .init(pid: 2000, ppid: 1, routingEnv: [:]),
            2009: .init(pid: 2009, ppid: 1, routingEnv: ["TERM_PROGRAM": "ghostty"], bundleIdentifier: "com.mitchellh.ghostty"),
            2002: .init(pid: 2002, ppid: 1, routingEnv: ["CMUX_WORKSPACE_ID": "ws-openclaw", "CMUX_PANE_ID": "pane-openclaw", "CMUX_SOCKET_PATH": "/tmp/cmux-openclaw.sock"]),
            2003: .init(pid: 2003, ppid: 1, routingEnv: ["WEZTERM_PANE": "31", "WEZTERM_UNIX_SOCKET": "/tmp/wezterm-openclaw.sock"]),
            2004: .init(pid: 2004, ppid: 1, routingEnv: ["KITTY_WINDOW_ID": "55", "KITTY_LISTEN_ON": "unix:/tmp/kitty-openclaw.sock"]),
            2005: .init(pid: 2005, ppid: 1, routingEnv: ["TERM_PROGRAM": "vscode"]),
            2006: .init(pid: 2006, ppid: 1, routingEnv: ["CURSOR_TRACE_ID": "trace-oc", "TERM_PROGRAM": "vscode"]),
            2007: .init(pid: 2007, ppid: 1, routingEnv: ["ZED_TERM": "true"]),
            2008: .init(pid: 2008, ppid: 1, routingEnv: ["TERM_PROGRAM": "Apple_Terminal"], bundleIdentifier: "com.apple.Terminal"),
            2010: .init(pid: 2010, ppid: 1, routingEnv: ["TERM_PROGRAM": "iTerm.app"], bundleIdentifier: "com.googlecode.iterm2"),
            2011: .init(pid: 2011, ppid: 1, routingEnv: ["TERM_PROGRAM": "ghostty"], bundleIdentifier: "com.mitchellh.ghostty")
        ])

        let backend = RecordingHostExecutionBackend()
        backend.stubCLIOutput(executableSuffix: "/tmux", matchingArg: "display-message", result: .init(exitCode: 0, stdout: "main\t@1\n"))
        backend.stubCLIOutput(executableSuffix: "/tmux", matchingArg: "list-clients", result: .init(exitCode: 0, stdout: "/dev/ttys001\tmain\t2009\n"))
        let resolver = HostResolver(
            t3Host: .unavailable(),
            codexOriginatorReader: .disabled,
            processInspector: inspector,
            workspaceHostProbe: FailIfCalledWorkspaceProbe()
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

        let rootSubagentSession = MonitorSessionAggregate(
            sessionId: "openclaw:agent:main:tmux",
            harness: TestHarnessFixtures.openclaw,
            rootInstanceId: "openclaw:agent:main:tmux",
            aggregatedState: .error,
            rootState: .working,
            rootReason: "compacting",
            countsByState: MonitorStateCounts(working: 1, error: 1),
            attentionInstances: ["openclaw:agent:main:subagent:worker"],
            updatedAt: "2026-12-29T12:02:00Z",
            instances: [
                Self.makeOpenClawInstance(id: "openclaw:agent:main:tmux", sessionId: "openclaw:agent:main:tmux", state: .working, reason: "compacting", cwd: "/tmp/oc-tmux", title: "OpenClaw Local tmux", pid: 2001),
                Self.makeOpenClawInstance(id: "openclaw:agent:main:subagent:worker", sessionId: "openclaw:agent:main:tmux", state: .error, reason: "runtime_error", cwd: "/tmp/oc-tmux", title: "Subagent Worker", pid: 2001, parentInstanceId: "openclaw:agent:main:tmux")
            ]
        )

        let sessions: [MonitorSessionAggregate] = [
            rootSubagentSession,
            Self.makeOpenClawSingle(id: "openclaw:cmux", state: .finished, reason: "turn_completed", cwd: "/tmp/oc-cmux", title: "OC cmux", pid: 2002, updatedAt: "2026-12-29T12:01:00Z"),
            Self.makeOpenClawSingle(id: "openclaw:wezterm", state: .working, reason: "running", cwd: "/tmp/oc-wez", title: "OC WezTerm", pid: 2003),
            Self.makeOpenClawSingle(id: "openclaw:kitty", state: .working, reason: "compacting", cwd: "/tmp/oc-kitty", title: "OC kitty", pid: 2004),
            Self.makeOpenClawSingle(id: "openclaw:vscode", state: .idle, reason: "initialized", cwd: "/tmp/oc-vscode", title: "OC VS Code", pid: 2005),
            Self.makeOpenClawSingle(id: "openclaw:cursor", state: .idle, reason: "user_interrupted", cwd: "/tmp/oc-cursor", title: "OC Cursor", pid: 2006),
            Self.makeOpenClawSingle(id: "openclaw:zed", state: .working, reason: "running", cwd: "/tmp/oc-zed", title: "OC Zed", pid: 2007),
            Self.makeOpenClawSingle(id: "openclaw:terminal", state: .idle, reason: "initialized", cwd: "/tmp/oc-term", title: "OC Terminal.app", pid: 2008),
            Self.makeOpenClawSingle(id: "openclaw:iterm2", state: .idle, reason: "initialized", cwd: "/tmp/oc-iterm", title: "OC iTerm2", pid: 2010),
            Self.makeOpenClawSingle(id: "openclaw:ghostty", state: .idle, reason: "initialized", cwd: "/tmp/oc-ghostty", title: "OC Ghostty", pid: 2011),
            Self.makeOpenClawSingle(id: "claude:other", harness: TestHarnessFixtures.claude, state: .finished, reason: "turn_completed", cwd: "/tmp/claude-ws", title: "Claude Other", pid: 2005, updatedAt: "2026-12-29T12:00:30Z")
        ]

        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T12:03:00Z", sessions: sessions))

        XCTAssertTrue(store.dashboardSurface.activeHarnesses.contains(TestHarnessFixtures.openclaw))
        XCTAssertEqual(store.attentionQueue.map(\.id), ["openclaw:agent:main:tmux", "openclaw:cmux", "claude:other"])

        store.harnessFilter = TestHarnessFixtures.openclaw
        XCTAssertEqual(store.visible.count, 10)
        XCTAssertTrue(store.visible.allSatisfy { $0.harness == TestHarnessFixtures.openclaw })
        store.harnessFilter = nil

        let byID = Dictionary(uniqueKeysWithValues: store.sessions.map { ($0.id, $0) })

        let expectedJumpables: [(String, DeckHostKind, String)] = [
            ("openclaw:agent:main:tmux", .tmux, "/mock/bin/tmux"),
            ("openclaw:cmux", .cmux, "/mock/bin/cmux"),
            ("openclaw:wezterm", .wezterm, "/mock/bin/wezterm"),
            ("openclaw:kitty", .kitty, "/mock/bin/kitten"),
            ("openclaw:vscode", .vscode, "/mock/bin/code"),
            ("openclaw:cursor", .cursor, "/mock/bin/cursor"),
            ("openclaw:zed", .zed, "/mock/bin/zed")
        ]
        for (sessionID, expectedKind, expectedExecutable) in expectedJumpables {
            let session = try XCTUnwrap(byID[sessionID])
            XCTAssertEqual(session.host.kind, expectedKind)
            XCTAssertTrue(session.host.supportsJump)
            backend.clearRecorded()
            let outcome = await router.jump(to: session, t3Enabled: true)
            guard case .jumped(let jumpedKind, _, _) = outcome else {
                XCTFail("Expected .jumped for \(sessionID), got \(outcome)")
                continue
            }
            XCTAssertEqual(jumpedKind, expectedKind)
            XCTAssertTrue(backend.cliCalls.contains { $0.executable == expectedExecutable })
        }

        let expectedReadOnly: [(String, DeckHostKind)] = [
            ("openclaw:terminal", .terminalApp),
            ("openclaw:iterm2", .iterm2),
            ("openclaw:ghostty", .ghostty)
        ]
        for (sessionID, expectedKind) in expectedReadOnly {
            let session = try XCTUnwrap(byID[sessionID])
            XCTAssertEqual(session.host.kind, expectedKind)
            XCTAssertFalse(session.host.supportsJump)
            backend.clearRecorded()
            let outcome = await router.jump(to: session, t3Enabled: true)
            if case .statusOnly = outcome {} else {
                XCTFail("Read-only \(expectedKind) must return .statusOnly, got \(outcome)")
            }
            XCTAssertTrue(backend.cliCalls.isEmpty)
            XCTAssertTrue(backend.openedURLs.isEmpty)
        }
    }

    // MARK: - Helpers

    private static func makeAggregate(
        sessionId: String,
        harness: DeckHarness,
        state: DeckState,
        reason: String = "running",
        lifecycle: MonitorLifecycle = .alive,
        cwd: String = "/tmp/repo",
        instanceId: String? = nil,
        process: MonitorProcessFingerprint? = nil
    ) -> MonitorSessionAggregate {
        let resolvedInstanceId = instanceId ?? sessionId
        let inst = MonitorInstanceState(
            instanceId: resolvedInstanceId, sessionId: sessionId, harness: harness,
            primaryState: state, reason: reason, lifecycle: lifecycle, process: process,
            metadata: MonitorInstanceMetadata(cwd: cwd, title: "Task \(sessionId)")
        )
        return MonitorSessionAggregate(
            sessionId: sessionId, harness: harness, rootInstanceId: resolvedInstanceId,
            aggregatedState: state, rootState: state, rootReason: reason, instances: [inst]
        )
    }

    private static func makeHermesAggregate(
        id: String, harness: DeckHarness = TestHarnessFixtures.hermes, state: DeckState,
        reason: String, cwd: String, title: String, pid: Int, shared: Bool = false
    ) -> MonitorSessionAggregate {
        let instance = MonitorInstanceState(
            instanceId: id, sessionId: id, harness: harness, primaryState: state,
            reason: reason, lifecycle: .alive,
            stateSince: "2026-12-30T10:00:00Z", lastSeenAt: "2026-12-30T10:05:00Z",
            turnGeneration: 1,
            pendingBlockers: state == .waitingInput
                ? [MonitorPendingBlocker(blockerId: "clarify:1", kind: "user_question", summary: nil, toolName: "clarify", requestedAt: "2026-12-30T10:04:00Z")]
                : [],
            blindSpots: ["approval_state"],
            process: MonitorProcessFingerprint(pid: pid, startedAt: "2026-12-30T10:00:00Z", shared: shared),
            metadata: MonitorInstanceMetadata(cwd: cwd, title: title, model: "claude-sonnet-4"),
            toolName: state == .waitingInput ? "clarify" : nil
        )
        return MonitorSessionAggregate(
            sessionId: id, harness: harness, rootInstanceId: id, aggregatedState: state,
            rootState: state, rootReason: reason, hasDegradedNodes: state == .error,
            attentionInstances: (state == .waitingInput || state == .error) ? [id] : [],
            updatedAt: "2026-12-30T10:05:00Z", instances: [instance]
        )
    }

    private static func makeOpenClawInstance(
        id: String, sessionId: String, harness: DeckHarness = TestHarnessFixtures.openclaw,
        state: DeckState, reason: String, cwd: String, title: String, pid: Int,
        parentInstanceId: String? = nil, updatedAt: String = "2026-12-29T12:00:00Z"
    ) -> MonitorInstanceState {
        MonitorInstanceState(
            instanceId: id, sessionId: sessionId, harness: harness, primaryState: state,
            reason: reason, lifecycle: .alive, stateSince: updatedAt, lastSeenAt: updatedAt,
            turnGeneration: 1, pendingBlockers: [], backgroundTaskCount: 0, backgroundTasks: [],
            confidence: "authoritative", blindSpots: harness == TestHarnessFixtures.openclaw ? ["approval_state"] : [],
            participation: "participant", parentInstanceId: parentInstanceId,
            groupId: nil, memberName: nil, role: parentInstanceId == nil ? nil : "subagent",
            forkedFrom: nil, parentLost: false,
            process: MonitorProcessFingerprint(pid: pid, startedAt: "2026-12-29T11:55:00Z", shared: false),
            metadata: MonitorInstanceMetadata(completionRead: nil, cwd: cwd, workspaceRoot: cwd, title: title, model: "anthropic/claude-sonnet-4-5", harnessVersion: nil),
            toolName: nil, activitySummary: nil, errorCode: nil, errorMessage: nil, diagnostics: nil
        )
    }

    private static func makeOpenClawSingle(
        id: String, harness: DeckHarness = TestHarnessFixtures.openclaw,
        state: DeckState, reason: String, cwd: String, title: String, pid: Int,
        updatedAt: String = "2026-12-29T12:00:00Z"
    ) -> MonitorSessionAggregate {
        let inst = makeOpenClawInstance(id: id, sessionId: id, harness: harness, state: state, reason: reason, cwd: cwd, title: title, pid: pid, updatedAt: updatedAt)
        return MonitorSessionAggregate(
            sessionId: id, harness: harness, rootInstanceId: id, aggregatedState: state,
            rootState: state, rootReason: reason,
            attentionInstances: (state == .waitingInput || state == .error) ? [id] : [],
            updatedAt: updatedAt, instances: [inst]
        )
    }

    private static func pyStringLiteral(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func createCodexState5Fixture(at path: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
            XCTFail("Failed to create Codex state_5.sqlite fixture")
            return
        }
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE threads (id TEXT PRIMARY KEY, source TEXT, thread_source TEXT, originator TEXT, archived INTEGER DEFAULT 0, cwd TEXT);
        INSERT INTO threads VALUES
            ('cx-desktop-1', 'app-server', 'desktop', 'Codex Desktop', 0, '/tmp/cx-desk'),
            ('cx-t3-1', 'app-server', 't3', 'T3 Code', 0, '/tmp/cx-t3'),
            ('cx-tui-1', 'cli', 'tui', 'codex-tui', 0, '/tmp/cx-tui');
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown sqlite error"
            sqlite3_free(errMsg)
            XCTFail("Codex SQLite fixture exec failed: \(msg)")
        }
    }

    private static func buildProcArgs2Binary(execPath: String, args: [String], env: [String]) -> Data {
        var data = Data()
        var argc = Int32(args.count)
        withUnsafeBytes(of: &argc) { data.append(contentsOf: $0) }
        data.append(Data(execPath.utf8))
        data.append(0)
        while data.count % 4 != 0 { data.append(0) }
        for arg in args { data.append(Data(arg.utf8)); data.append(0) }
        for entry in env { data.append(Data(entry.utf8)); data.append(0) }
        return data
    }
}

private final class FakeProcessInspector: ProcessInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [Int: ProcessEnvironmentSnapshot]
    private(set) var callCount: Int = 0

    init(processes: [Int: ProcessEnvironmentSnapshot]) { self.processes = processes }

    func update(pid: Int, snapshot: ProcessEnvironmentSnapshot) {
        lock.withLock { processes[pid] = snapshot }
    }

    func inspectProcess(pid: Int) -> ProcessEnvironmentSnapshot? {
        lock.withLock { callCount += 1; return processes[pid] }
    }
}

private final class CountingWorkspaceProbe: WorkspaceHostProbing, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    var callCount: Int { lock.withLock { _callCount } }
    func resolveHost(forWorkspacePath workspacePath: String) -> DeckHost? {
        lock.withLock { _callCount += 1 }
        return .cursor(workspacePath: workspacePath)
    }
}

private final class FailIfCalledWorkspaceProbe: WorkspaceHostProbing, @unchecked Sendable {
    func resolveHost(forWorkspacePath workspacePath: String) -> DeckHost? {
        XCTFail("Exclusive-process OpenClaw sessions must never fall back to workspace probing: \(workspacePath)")
        return nil
    }
}
