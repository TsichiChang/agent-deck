@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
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

final class OpenClawHermesHostBaselineIntegrationTests: XCTestCase {
    // MARK: - Slice 1: Runtime Catalog Metadata, DeckStore Projection & Restart Reminder

    @MainActor
    func testOpenClawAndHermesLoadFromRuntimeCatalogProjectIntoDeckStoreFiltersAttentionQueueAndRestartReminder() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-t25-slice1-\(UUID().uuidString)", isDirectory: true)
        let runtimeSrcDir = sandbox.appendingPathComponent("runtime/src", isDirectory: true)
        try FileManager.default.createDirectory(at: runtimeSrcDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let catalogJSON = """
        [
          { "id": "claude", "displayName": "Claude Code", "shortLabel": "Claude", "setup": true, "scan": true },
          { "id": "openclaw", "displayName": "OpenClaw", "shortLabel": "OpenClaw", "setup": true },
          { "id": "hermes", "displayName": "Hermes", "shortLabel": "Hermes", "setup": true }
        ]
        """
        try Data(catalogJSON.utf8).write(to: runtimeSrcDir.appendingPathComponent("harnesses.json"))

        let catalog = HarnessCatalog.load(fromRuntimeDirectory: sandbox.appendingPathComponent("runtime", isDirectory: true))
        let openclawDef = try XCTUnwrap(catalog[.openclaw])
        let hermesDef = try XCTUnwrap(catalog[.hermes])

        XCTAssertEqual(catalog.displayName(for: .openclaw), "OpenClaw")
        XCTAssertEqual(catalog.shortLabel(for: .openclaw), "OpenClaw")
        XCTAssertEqual(catalog.displayName(for: .hermes), "Hermes")
        XCTAssertEqual(catalog.shortLabel(for: .hermes), "Hermes")
        XCTAssertTrue(openclawDef.processHost)
        XCTAssertTrue(hermesDef.processHost)
        XCTAssertEqual(openclawDef.nativeIDRule, .fullRemainder)
        XCTAssertEqual(hermesDef.nativeIDRule, .fullRemainder)
        XCTAssertEqual(openclawDef.driverAliases, [])
        XCTAssertEqual(hermesDef.driverAliases, [])
        XCTAssertNil(openclawDef.desktopHost)
        XCTAssertNil(hermesDef.desktopHost)
        XCTAssertTrue(
            DeckHarness.openclaw.requiresHostRestartAfterSetup(in: catalog),
            "openclaw must participate in post-setup restart reminders even before setupHint is present"
        )
        XCTAssertTrue(
            DeckHarness.hermes.requiresHostRestartAfterSetup(in: catalog),
            "hermes must participate in post-setup restart reminders even before setupHint is present"
        )

        let store = DeckStore(
            t3Host: .unavailable(),
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: .unavailable())
        )
        store.updateHarnessCatalog(catalog)

        let openclawSession = Self.makeAggregate(
            id: "openclaw:agent:main:main",
            harness: .openclaw,
            state: .waitingInput,
            reason: "permission_approval",
            cwd: "/tmp/openclaw-ws",
            title: "OpenClaw TUI",
            process: .init(pid: 5101, startedAt: "2026-12-29T10:00:00Z", shared: false)
        )
        let hermesSession = Self.makeAggregate(
            id: "hermes:sess-42",
            harness: .hermes,
            state: .finished,
            reason: "turn_completed",
            cwd: "/tmp/hermes-ws",
            title: "Hermes TUI",
            process: .init(pid: 5102, startedAt: "2026-12-29T10:00:00Z", shared: false)
        )
        XCTAssertEqual(openclawSession.nativeSessionID, "agent:main:main")
        XCTAssertEqual(hermesSession.nativeSessionID, "sess-42")

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T10:01:00Z",
            sessions: [hermesSession, openclawSession]
        ))

        XCTAssertEqual(Set(store.dashboardSurface.activeHarnesses), [.openclaw, .hermes])
        XCTAssertEqual(
            store.attentionQueue.map(\.id),
            ["openclaw:agent:main:main", "hermes:sess-42"],
            "Attention Queue must prioritize waitingInput openclaw ahead of unseen finished hermes"
        )

        let projectedByID = Dictionary(
            uniqueKeysWithValues: store.surfaceSnapshot.projectedItems.map { ($0.session.id, $0) }
        )
        XCTAssertEqual(projectedByID["openclaw:agent:main:main"]?.harnessLabel, "OpenClaw")
        XCTAssertEqual(projectedByID["hermes:sess-42"]?.harnessLabel, "Hermes")

        store.harnessFilter = .openclaw
        XCTAssertEqual(store.visible.map(\.id), ["openclaw:agent:main:main"])
        store.harnessFilter = .hermes
        XCTAssertEqual(store.visible.map(\.id), ["hermes:sess-42"])
        store.harnessFilter = nil

        // Post-setup preview and onboarding restart reminder lifecycle clears upon fresh heartbeat.
        let stubService = StubSetupServiceForBaseline(catalog: catalog)
        let onboarding = HarnessOnboardingController(service: stubService)
        store.attachHarnessOnboarding(onboarding)

        await onboarding.refresh()
        await onboarding.previewSetup(for: [.openclaw, .hermes])
        let confirmation = try XCTUnwrap(onboarding.activePreviewConfirmation)
        XCTAssertEqual(confirmation.restartRequiredHarnesses, [.openclaw, .hermes])

        let confirmed = await onboarding.confirmActivePreview()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(onboarding.pendingRestartHarnesses, [.openclaw, .hermes])
        XCTAssertTrue(store.onboardingSlice.projection.hasPendingHostRestarts)

        let afterWrite = Date().addingTimeInterval(5).formatted(.iso8601)
        onboarding.observeHeartbeats(in: MonitorSnapshot(
            capturedAt: afterWrite,
            sessions: [
                Self.makeAggregate(
                    id: "openclaw:agent:main:main",
                    harness: .openclaw,
                    state: .idle,
                    reason: "initialized",
                    cwd: "/tmp/openclaw-ws",
                    title: "OpenClaw TUI",
                    updatedAt: afterWrite,
                    process: .init(pid: 5101, startedAt: afterWrite, shared: false)
                )
            ]
        ))
        XCTAssertEqual(onboarding.pendingRestartHarnesses, [.hermes])
        XCTAssertTrue(
            SettingsSearchIndex.search("OpenClaw", catalog: catalog).contains { $0.id == "harness-onboarding" }
        )
        XCTAssertTrue(
            SettingsSearchIndex.search("Hermes", catalog: catalog).contains { $0.id == "harness-onboarding" }
        )
    }

    // MARK: - Slice 2: Exclusive-Process Terminal/Editor Recognition & HostRouter Jump Matrix

    @MainActor
    func testOpenClawAndHermesExclusiveProcessesResolveAllSupportedHostsAndJumpDeterministically() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-t25-slice2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        // Even with a driverless T3 thread matching native ID "collision", exclusive-process
        // openclaw / hermes TUI sessions must resolve to their terminal/editor Host without opening T3 SQLite.
        try Self.createDriverlessCollisionT3DB(in: sandbox)
        let t3Host = T3HostAdapter(
            userdataDirectoryPath: sandbox.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )

        let inspector = CountingProcessInspector(processes: [
            // 1. tmux (child -> shell -> outer WezTerm)
            1011: .init(pid: 1011, ppid: 1010, routingEnv: [:]),
            1010: .init(pid: 1010, ppid: 1009, routingEnv: ["TMUX": "/tmp/tmux-501/default,800,0", "TMUX_PANE": "%11"]),
            1009: .init(pid: 1009, ppid: 1, routingEnv: [:], bundleIdentifier: "com.github.wez.wezterm"),
            // 2. cmux
            1021: .init(pid: 1021, ppid: 1, routingEnv: [
                "CMUX_WORKSPACE_ID": "ws-oc",
                "CMUX_PANE_ID": "pane-oc",
                "CMUX_SOCKET_PATH": "/tmp/cmux-oc.sock"
            ]),
            // 3. WezTerm
            1031: .init(pid: 1031, ppid: 1, routingEnv: [
                "WEZTERM_PANE": "23",
                "WEZTERM_UNIX_SOCKET": "/tmp/wez-hm.sock"
            ]),
            // 4. kitty
            1041: .init(pid: 1041, ppid: 1, routingEnv: [
                "KITTY_WINDOW_ID": "44",
                "KITTY_LISTEN_ON": "unix:/tmp/kitty-oc.sock"
            ]),
            // 5. VS Code
            1051: .init(pid: 1051, ppid: 1, routingEnv: ["TERM_PROGRAM": "vscode"]),
            // 6. Cursor (sets both CURSOR_TRACE_ID and TERM_PROGRAM=vscode)
            1061: .init(pid: 1061, ppid: 1, routingEnv: [
                "CURSOR_TRACE_ID": "cursor-trace-hm",
                "TERM_PROGRAM": "vscode"
            ]),
            // 7. Zed
            1071: .init(pid: 1071, ppid: 1, routingEnv: ["ZED_TERM": "true"]),
            // 8. Terminal.app (read-only)
            1081: .init(pid: 1081, ppid: 1, routingEnv: ["TERM_PROGRAM": "Apple_Terminal"], bundleIdentifier: "com.apple.Terminal"),
            // 9. iTerm2 (read-only)
            1082: .init(pid: 1082, ppid: 1, routingEnv: ["TERM_PROGRAM": "iTerm.app"], bundleIdentifier: "com.googlecode.iterm2"),
            // 10. Ghostty (read-only)
            1083: .init(pid: 1083, ppid: 1, routingEnv: ["TERM_PROGRAM": "ghostty"], bundleIdentifier: "com.mitchellh.ghostty")
        ])

        let workspaceProbe = CountingWorkspaceProbe(fallbackHost: .cursor(workspacePath: "/tmp/should-never-probe"))
        let backend = BaselineRecordingHostBackend()
        let resolver = HostResolver(
            t3Host: t3Host,
            codexOriginatorReader: .disabled,
            processInspector: inspector,
            workspaceHostProbe: workspaceProbe
        )
        let router = HostRouter(backend: backend, t3Host: t3Host)
        let store = DeckStore(
            t3Host: t3Host,
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: resolver,
            hostRouter: router
        )

        // Cover both `shared: false` and omitted `shared: nil` (v1 schema default) across openclaw & hermes.
        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-29T10:10:00Z",
            sessions: [
                Self.makeAggregate(
                    id: "openclaw:collision",
                    harness: .openclaw,
                    state: .waitingInput,
                    cwd: "/tmp/ws-tmux",
                    title: "OC tmux",
                    process: .init(pid: 1011, startedAt: "2026-12-29T10:00:00Z", shared: false)
                ),
                Self.makeAggregate(
                    id: "hermes:cmux-1",
                    harness: .hermes,
                    state: .working,
                    cwd: "/tmp/ws-cmux",
                    title: "Hermes cmux",
                    process: .init(pid: 1021, startedAt: "2026-12-29T10:00:00Z", shared: nil)
                ),
                Self.makeAggregate(
                    id: "openclaw:wez-1",
                    harness: .openclaw,
                    state: .working,
                    cwd: "/tmp/ws-wez",
                    title: "OC WezTerm",
                    process: .init(pid: 1031, startedAt: "2026-12-29T10:00:00Z", shared: nil)
                ),
                Self.makeAggregate(
                    id: "hermes:kitty-1",
                    harness: .hermes,
                    state: .working,
                    cwd: "/tmp/ws-kitty",
                    title: "Hermes kitty",
                    process: .init(pid: 1041, startedAt: "2026-12-29T10:00:00Z", shared: false)
                ),
                Self.makeAggregate(
                    id: "openclaw:vscode-1",
                    harness: .openclaw,
                    state: .working,
                    cwd: "/tmp/ws-vscode",
                    title: "OC VS Code",
                    process: .init(pid: 1051, startedAt: "2026-12-29T10:00:00Z", shared: false)
                ),
                Self.makeAggregate(
                    id: "hermes:cursor-1",
                    harness: .hermes,
                    state: .working,
                    cwd: "/tmp/ws-cursor",
                    title: "Hermes Cursor",
                    process: .init(pid: 1061, startedAt: "2026-12-29T10:00:00Z", shared: nil)
                ),
                Self.makeAggregate(
                    id: "openclaw:zed-1",
                    harness: .openclaw,
                    state: .working,
                    cwd: "/tmp/ws-zed",
                    title: "OC Zed",
                    process: .init(pid: 1071, startedAt: "2026-12-29T10:00:00Z", shared: false)
                ),
                Self.makeAggregate(
                    id: "openclaw:term-1",
                    harness: .openclaw,
                    state: .idle,
                    cwd: "/tmp/ws-term",
                    title: "OC Terminal",
                    process: .init(pid: 1081, startedAt: "2026-12-29T10:00:00Z", shared: false)
                ),
                Self.makeAggregate(
                    id: "hermes:iterm-1",
                    harness: .hermes,
                    state: .idle,
                    cwd: "/tmp/ws-iterm",
                    title: "Hermes iTerm2",
                    process: .init(pid: 1082, startedAt: "2026-12-29T10:00:00Z", shared: nil)
                ),
                Self.makeAggregate(
                    id: "openclaw:ghostty-1",
                    harness: .openclaw,
                    state: .idle,
                    cwd: "/tmp/ws-ghostty",
                    title: "OC Ghostty",
                    process: .init(pid: 1083, startedAt: "2026-12-29T10:00:00Z", shared: false)
                )
            ]
        )

        store.ingestSnapshot(snapshot)
        let byID = Dictionary(uniqueKeysWithValues: store.sessions.map { ($0.id, $0) })

        XCTAssertEqual(t3Host.databaseOpenCount, 0, "Exclusive-process openclaw/hermes sessions must not open T3 statev2.sqlite")
        XCTAssertEqual(workspaceProbe.callCount, 0, "Exclusive-process sessions must not query WorkspaceHostProbe")

        // Verify all 7 jumpable Hosts resolved accurately and route through HostRouter
        let jumpableExpectations: [(String, DeckHost, DeckHostKind, String)] = [
            ("openclaw:collision", .tmux(paneId: "%11", socketPath: "/tmp/tmux-501/default", outerAppBundleId: "com.github.wez.wezterm"), .tmux, "tmux"),
            ("hermes:cmux-1", .cmux(workspaceId: "ws-oc", paneId: "pane-oc", socketPath: "/tmp/cmux-oc.sock"), .cmux, "cmux"),
            ("openclaw:wez-1", .wezterm(paneId: "23", unixSocket: "/tmp/wez-hm.sock"), .wezterm, "wezterm"),
            ("hermes:kitty-1", .kitty(windowId: "44", listenOn: "unix:/tmp/kitty-oc.sock"), .kitty, "kitten"),
            ("openclaw:vscode-1", .vscode(workspacePath: "/tmp/ws-vscode"), .vscode, "code"),
            ("hermes:cursor-1", .cursor(workspacePath: "/tmp/ws-cursor"), .cursor, "cursor"),
            ("openclaw:zed-1", .zed(workspacePath: "/tmp/ws-zed"), .zed, "zed")
        ]

        for (sessionID, expectedHost, expectedKind, expectedExecutableSuffix) in jumpableExpectations {
            let session = try XCTUnwrap(byID[sessionID], "Missing session \(sessionID)")
            XCTAssertEqual(session.host, expectedHost, "Host mismatch for \(sessionID)")
            XCTAssertTrue(session.host.supportsJump, "\(sessionID) must support jump")
            XCTAssertFalse(session.host.supportsHostActions, "\(sessionID) must remain read-only for Host Actions")
            XCTAssertNil(session.host.t3ThreadId, "\(sessionID) must not hijack T3 thread")

            backend.reset()
            let outcome = await router.jump(to: session, t3Enabled: true)
            guard case .jumped(let jumpedKind, _, _) = outcome else {
                XCTFail("Expected .jumped for \(sessionID), got \(outcome)")
                continue
            }
            XCTAssertEqual(jumpedKind, expectedKind)
            XCTAssertTrue(
                backend.cliCalls.contains { $0.executable.hasSuffix("/\(expectedExecutableSuffix)") },
                "Expected CLI call ending with /\(expectedExecutableSuffix) for \(sessionID), got \(backend.cliCalls)"
            )
        }

        // Verify all 3 status-only terminals remain read-only with zero CLI / URL / activation calls
        let readOnlyExpectations: [(String, DeckHostKind)] = [
            ("openclaw:term-1", .terminalApp),
            ("hermes:iterm-1", .iterm2),
            ("openclaw:ghostty-1", .ghostty)
        ]

        for (sessionID, expectedKind) in readOnlyExpectations {
            let session = try XCTUnwrap(byID[sessionID], "Missing session \(sessionID)")
            XCTAssertEqual(session.host.kind, expectedKind, "Expected \(expectedKind) for \(sessionID)")
            XCTAssertFalse(session.host.supportsJump, "\(sessionID) must remain status-only")
            XCTAssertFalse(session.host.supportsHostActions)

            backend.reset()
            let outcome = await router.jump(to: session, t3Enabled: true)
            if case .statusOnly = outcome {
                // expected
            } else {
                XCTFail("Expected .statusOnly for \(sessionID), got \(outcome)")
            }
            XCTAssertTrue(backend.cliCalls.isEmpty)
            XCTAssertTrue(backend.openedURLs.isEmpty)
            XCTAssertTrue(backend.activatedBundles.isEmpty)
        }
    }

    // MARK: - Slice 3: Shared-Process & Processless Isolation Invariant

    @MainActor
    func testOpenClawAndHermesSharedOrProcesslessSessionsSkipAncestryWorkspaceProbeAndT3SQLite() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-t25-slice3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        try Self.createDriverlessCollisionT3DB(in: sandbox)
        let t3Host = T3HostAdapter(
            userdataDirectoryPath: sandbox.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let inspector = CountingProcessInspector(processes: [
            2001: .init(pid: 2001, ppid: 1, routingEnv: [
                "CURSOR_TRACE_ID": "gateway-launcher-cursor",
                "TMUX": "/tmp/tmux-501/default,1,0",
                "TMUX_PANE": "%1"
            ]),
            2002: .init(pid: 2002, ppid: 1, routingEnv: [
                "WEZTERM_PANE": "77",
                "WEZTERM_UNIX_SOCKET": "/tmp/wez-gateway.sock"
            ])
        ])
        let workspaceProbe = CountingWorkspaceProbe(fallbackHost: .tmux(paneId: "%99", socketPath: nil, outerAppBundleId: nil))
        let backend = BaselineRecordingHostBackend()
        let resolver = HostResolver(
            t3Host: t3Host,
            codexOriginatorReader: .disabled,
            processInspector: inspector,
            workspaceHostProbe: workspaceProbe
        )
        let router = HostRouter(backend: backend, t3Host: t3Host)
        let store = DeckStore(
            t3Host: t3Host,
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: resolver,
            hostRouter: router
        )

        let rootNilChildExclusive = MonitorSessionAggregate(
            sessionId: "openclaw:root-nil-child-pid",
            harness: .openclaw,
            rootInstanceId: "openclaw:root-nil-child-pid",
            aggregatedState: .working,
            rootState: .working,
            rootReason: "running",
            updatedAt: "2026-12-29T10:20:00Z",
            instances: [
                MonitorInstanceState(
                    instanceId: "openclaw:root-nil-child-pid",
                    sessionId: "openclaw:root-nil-child-pid",
                    harness: .openclaw,
                    primaryState: .working,
                    reason: "running",
                    lifecycle: .alive,
                    stateSince: "2026-12-29T10:20:00Z",
                    lastSeenAt: "2026-12-29T10:20:00Z",
                    process: nil,
                    metadata: MonitorInstanceMetadata(cwd: "/tmp/ws-ambiguous", title: "Ambiguous Root")
                ),
                MonitorInstanceState(
                    instanceId: "openclaw:subagent-1",
                    sessionId: "openclaw:root-nil-child-pid",
                    harness: .openclaw,
                    primaryState: .working,
                    reason: "running",
                    lifecycle: .alive,
                    stateSince: "2026-12-29T10:20:00Z",
                    lastSeenAt: "2026-12-29T10:20:00Z",
                    process: .init(pid: 2001, startedAt: "2026-12-29T10:00:00Z", shared: false),
                    metadata: MonitorInstanceMetadata(cwd: "/tmp/ws-ambiguous", title: "Child")
                )
            ]
        )

        let rootSharedChildExclusive = MonitorSessionAggregate(
            sessionId: "openclaw:root-shared-child-pid",
            harness: .openclaw,
            rootInstanceId: "openclaw:root-shared-child-pid",
            aggregatedState: .working,
            rootState: .working,
            rootReason: "running",
            updatedAt: "2026-12-29T10:20:00Z",
            instances: [
                MonitorInstanceState(
                    instanceId: "openclaw:root-shared-child-pid",
                    sessionId: "openclaw:root-shared-child-pid",
                    harness: .openclaw,
                    primaryState: .working,
                    reason: "running",
                    lifecycle: .alive,
                    stateSince: "2026-12-29T10:20:00Z",
                    lastSeenAt: "2026-12-29T10:20:00Z",
                    process: .init(pid: 2001, startedAt: "2026-12-29T10:00:00Z", shared: true),
                    metadata: MonitorInstanceMetadata(cwd: "/tmp/ws-ambiguous", title: "Shared Root")
                ),
                MonitorInstanceState(
                    instanceId: "openclaw:subagent-2",
                    sessionId: "openclaw:root-shared-child-pid",
                    harness: .openclaw,
                    primaryState: .working,
                    reason: "running",
                    lifecycle: .alive,
                    stateSince: "2026-12-29T10:20:00Z",
                    lastSeenAt: "2026-12-29T10:20:00Z",
                    process: .init(pid: 2002, startedAt: "2026-12-29T10:00:00Z", shared: false),
                    metadata: MonitorInstanceMetadata(cwd: "/tmp/ws-ambiguous", title: "Child 2")
                )
            ]
        )

        let degradedOnlySnapshot = MonitorSnapshot(
            capturedAt: "2026-12-29T10:20:00Z",
            sessions: [
                Self.makeAggregate(
                    id: "openclaw:collision",
                    harness: .openclaw,
                    state: .waitingInput,
                    reason: "permission_approval",
                    cwd: "/tmp/ws-ambiguous",
                    title: "OpenClaw Shared Gateway",
                    process: .init(pid: 2001, startedAt: "2026-12-29T10:00:00Z", shared: true)
                ),
                Self.makeAggregate(
                    id: "openclaw:missing-pid",
                    harness: .openclaw,
                    state: .working,
                    cwd: "/tmp/ws-ambiguous",
                    title: "OpenClaw Ambiguous TUI",
                    process: nil
                ),
                Self.makeAggregate(
                    id: "hermes:collision",
                    harness: .hermes,
                    state: .waitingInput,
                    reason: "user_question",
                    cwd: "/tmp/ws-ambiguous",
                    title: "Hermes Shared Daemon",
                    process: .init(pid: 2002, startedAt: "2026-12-29T10:00:00Z", shared: true)
                ),
                Self.makeAggregate(
                    id: "hermes:missing-pid",
                    harness: .hermes,
                    state: .working,
                    cwd: "/tmp/ws-ambiguous",
                    title: "Hermes Processless",
                    process: nil
                ),
                rootNilChildExclusive,
                rootSharedChildExclusive,
                Self.makeAggregate(
                    id: "openclaw:ended-old-pid",
                    harness: .openclaw,
                    state: .finished,
                    lifecycle: .ended,
                    reason: "exited",
                    cwd: "/tmp/ws-ambiguous",
                    title: "Ended OpenClaw",
                    process: .init(pid: 2001, startedAt: "2026-12-29T09:00:00Z", shared: false)
                )
            ]
        )

        for enabled in [true, false] {
            let resolved = resolver.resolveHosts(for: degradedOnlySnapshot, t3Enabled: enabled)
            XCTAssertTrue(resolved.persistentHostSessionIDs.isEmpty)
            for aggregate in degradedOnlySnapshot.sessions {
                let host = try XCTUnwrap(resolved.hostsBySessionID[aggregate.sessionId])
                XCTAssertEqual(host, .statusOnly(kind: .observer), "Degraded session \(aggregate.sessionId) must downgrade to observer")
                XCTAssertFalse(host.supportsJump)
                XCTAssertFalse(host.supportsHostActions)
                XCTAssertNil(host.t3ThreadId)
            }
        }
        XCTAssertEqual(t3Host.databaseOpenCount, 0, "Shared/processless openclaw/hermes sessions must never open T3 SQLite")
        XCTAssertEqual(inspector.callCount, 0, "Shared/processless/ended openclaw/hermes sessions must never walk process ancestry")
        XCTAssertEqual(workspaceProbe.callCount, 0, "Shared/processless openclaw/hermes sessions must never invoke WorkspaceHostProbe")

        // Verify through DeckStore + HostRouter that every alive degraded session is read-only and never jumps
        store.ingestSnapshot(degradedOnlySnapshot)
        XCTAssertEqual(store.sessions.count, 6, "Ended non-persistent openclaw session must be dropped")
        for session in store.sessions {
            XCTAssertEqual(session.host, .statusOnly(kind: .observer), "Unexpected host for \(session.id)")
            XCTAssertFalse(session.host.supportsJump)
            XCTAssertFalse(session.host.supportsHostActions)
            XCTAssertFalse(store.canSendHostAction(to: session))
            XCTAssertFalse(session.hasPersistentHostEntry)

            backend.reset()
            let outcome = await router.jump(to: session, t3Enabled: true)
            if case .statusOnly = outcome {
                // expected
            } else {
                XCTFail("Expected .statusOnly for degraded session \(session.id), got \(outcome)")
            }
            XCTAssertTrue(backend.cliCalls.isEmpty)
            XCTAssertTrue(backend.openedURLs.isEmpty)
            XCTAssertTrue(backend.activatedBundles.isEmpty)
        }

        // Mixed snapshot: when a sibling codex session DOES open T3 SQLite with a driverless "collision" row,
        // codex matches T3 while shared/processless openclaw & hermes STILL stay isolated as observer.
        let mixedSnapshot = MonitorSnapshot(
            capturedAt: "2026-12-29T10:25:00Z",
            sessions: [
                Self.makeAggregate(
                    id: "codex:collision",
                    harness: .codex,
                    state: .waitingInput,
                    cwd: "/tmp/ws-ambiguous",
                    title: "Codex T3",
                    process: nil
                ),
                Self.makeAggregate(
                    id: "openclaw:collision",
                    harness: .openclaw,
                    state: .waitingInput,
                    cwd: "/tmp/ws-ambiguous",
                    title: "OpenClaw Shared",
                    process: .init(pid: 2001, startedAt: "2026-12-29T10:00:00Z", shared: true)
                ),
                Self.makeAggregate(
                    id: "hermes:collision",
                    harness: .hermes,
                    state: .working,
                    cwd: "/tmp/ws-ambiguous",
                    title: "Hermes Processless",
                    process: nil
                )
            ]
        )

        store.ingestSnapshot(mixedSnapshot)
        let mixedByID = Dictionary(uniqueKeysWithValues: store.sessions.map { ($0.id, $0) })
        let codexSession = try XCTUnwrap(mixedByID["t3:native-thread"])
        XCTAssertEqual(codexSession.rootInstanceId, "codex:collision")
        let openclawDegraded = try XCTUnwrap(mixedByID["openclaw:collision"])
        let hermesDegraded = try XCTUnwrap(mixedByID["hermes:collision"])

        XCTAssertEqual(codexSession.host.kind, .t3)
        XCTAssertEqual(codexSession.host.t3ThreadId, "native-thread")
        XCTAssertTrue(codexSession.hasPersistentHostEntry)

        XCTAssertEqual(openclawDegraded.host, .statusOnly(kind: .observer))
        XCTAssertNil(openclawDegraded.host.t3ThreadId)
        XCTAssertFalse(openclawDegraded.hasPersistentHostEntry)
        XCTAssertEqual(hermesDegraded.host, .statusOnly(kind: .observer))
        XCTAssertNil(hermesDegraded.host.t3ThreadId)
        XCTAssertFalse(hermesDegraded.hasPersistentHostEntry)
        XCTAssertEqual(inspector.callCount, 0)
        XCTAssertEqual(workspaceProbe.callCount, 0)

        // Even under PassthroughHostResolver (empty host map), SessionStateEngine falls back to .observer
        // for degraded exclusive-process sessions rather than .unknownTerminal.
        let passthroughStore = DeckStore(
            t3Host: .unavailable(),
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: PassthroughHostResolver()
        )
        passthroughStore.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T10:30:00Z",
            sessions: [
                Self.makeAggregate(
                    id: "openclaw:passthrough-shared",
                    harness: .openclaw,
                    state: .working,
                    cwd: "/tmp/ws-ambiguous",
                    title: "Shared",
                    process: .init(pid: 2001, startedAt: "2026-12-29T10:00:00Z", shared: true)
                ),
                Self.makeAggregate(
                    id: "hermes:passthrough-nil",
                    harness: .hermes,
                    state: .working,
                    cwd: "/tmp/ws-ambiguous",
                    title: "Nil PID",
                    process: nil
                )
            ]
        ))
        XCTAssertEqual(
            Set(passthroughStore.sessions.map(\.host)),
            [.statusOnly(kind: .observer)]
        )
    }

    // MARK: - Slice 4: Existing Six Harnesses Zero-Regression Matrix

    @MainActor
    func testExistingSixHarnessesPreserveSharedHookProcessWorkspaceFallbackT3AndObserverSemantics() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-t25-slice4-\(UUID().uuidString)", isDirectory: true)
        let userdataDir = sandbox.appendingPathComponent("userdata", isDirectory: true)
        try FileManager.default.createDirectory(at: userdataDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        try Data("env-t25\n".utf8).write(to: userdataDir.appendingPathComponent("environment-id"))
        try SessionMonitorTestSupport.createT3StateV2Fixture(at: userdataDir.appendingPathComponent("statev2.sqlite").path)

        let codexDBPath = sandbox.appendingPathComponent("state_5.sqlite").path
        try Self.createCodexState5Fixture(at: codexDBPath)

        let t3Host = T3HostAdapter(
            userdataDirectoryPath: userdataDir.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )
        let inspector = CountingProcessInspector(processes: [
            // claude async hook (`shared: true`) in WezTerm
            3001: .init(pid: 3001, ppid: 1, routingEnv: [
                "WEZTERM_PANE": "31",
                "WEZTERM_UNIX_SOCKET": "/tmp/wez-claude.sock"
            ]),
            // codex scanner (`shared: true`) in tmux
            3002: .init(pid: 3002, ppid: 1, routingEnv: [
                "TMUX": "/tmp/tmux-501/default,1,0",
                "TMUX_PANE": "%12"
            ]),
            // pi interactive session in kitty
            3003: .init(pid: 3003, ppid: 1, routingEnv: [
                "KITTY_WINDOW_ID": "88",
                "KITTY_LISTEN_ON": "unix:/tmp/kitty-pi.sock"
            ]),
            // dsh / dsh-desktop launcher PID (must never be inspected)
            3004: .init(pid: 3004, ppid: 1, routingEnv: ["CURSOR_TRACE_ID": "dsh-launcher"])
        ])
        let workspaceProbe = CountingWorkspaceProbe(fallbackHost: .cursor(workspacePath: "/tmp/agy-standalone"))
        let backend = BaselineRecordingHostBackend()
        let resolver = HostResolver(
            t3Host: t3Host,
            codexOriginatorReader: CodexSQLiteOriginatorReader(databasePath: codexDBPath),
            processInspector: inspector,
            workspaceHostProbe: workspaceProbe
        )
        let router = HostRouter(backend: backend, t3Host: t3Host)
        let store = DeckStore(
            t3Host: t3Host,
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: resolver,
            hostRouter: router
        )

        let snapshot = MonitorSnapshot(
            capturedAt: "2026-12-29T10:40:00Z",
            sessions: [
                // 1. claude async hook with shared: true -> WezTerm jump
                Self.makeAggregate(
                    id: "claude:hook-shared",
                    harness: .claude,
                    state: .working,
                    cwd: "/tmp/claude-hook",
                    title: "Claude Shared Hook",
                    process: .init(pid: 3001, startedAt: "2026-12-29T10:00:00Z", shared: true)
                ),
                // 2. claude T3 thread (process == nil) -> T3 jump
                Self.makeAggregate(
                    id: "claude:native-claude-top",
                    harness: .claude,
                    state: .waitingInput,
                    cwd: "/tmp/alpha",
                    title: "Claude T3",
                    process: nil
                ),
                // 3. codex CLI scanner with shared: true -> tmux jump
                Self.makeAggregate(
                    id: "codex:cx-tui-1",
                    harness: .codex,
                    state: .working,
                    cwd: "/tmp/cx-tui",
                    title: "Codex CLI",
                    process: .init(pid: 3002, startedAt: "2026-12-29T10:00:00Z", shared: true)
                ),
                // 4. codex Desktop (process == nil) -> Codex Desktop originator jump
                Self.makeAggregate(
                    id: "codex:cx-desktop-1",
                    harness: .codex,
                    state: .working,
                    cwd: "/tmp/cx-desk",
                    title: "Codex Desktop",
                    process: nil
                ),
                // 5. codex ended T3 thread -> persistent T3 entry
                Self.makeAggregate(
                    id: "codex:native-codex-ended-active",
                    harness: .codex,
                    state: .finished,
                    lifecycle: .ended,
                    cwd: "/tmp/alpha",
                    title: "Codex T3 Ended",
                    process: nil
                ),
                // 6. agy processless non-T3 -> WorkspaceHostProbe fallback to Cursor
                Self.makeAggregate(
                    id: "agy:standalone-1",
                    harness: .agy,
                    state: .working,
                    cwd: "/tmp/agy-standalone",
                    title: "AGY Standalone",
                    process: nil
                ),
                // 7. agy T3 subagent -> root T3 thread
                Self.makeAggregate(
                    id: "agy:native-agy-child",
                    harness: .agy,
                    state: .working,
                    cwd: "/tmp/alpha-wt",
                    title: "AGY T3 Subagent",
                    process: nil
                ),
                // 8. pi -> omitPID native ID + kitty jump
                Self.makeAggregate(
                    id: "pi:3003:sess-pi",
                    harness: .pi,
                    state: .working,
                    cwd: "/tmp/pi-ws",
                    title: "Pi Session",
                    process: .init(pid: 3003, startedAt: "2026-12-29T10:00:00Z", shared: false)
                ),
                // 9 & 10. dsh & dsh-desktop -> observer-only regardless of PID
                Self.makeAggregate(
                    id: "dsh:native-claude-top",
                    harness: .dsh,
                    state: .working,
                    cwd: "/tmp/dsh-web",
                    title: "DSH Web",
                    process: .init(pid: 3004, startedAt: "2026-12-29T10:00:00Z", shared: false)
                ),
                Self.makeAggregate(
                    id: "dsh-desktop:native-claude-top",
                    harness: .dshDesktop,
                    state: .working,
                    cwd: "/tmp/dsh-desktop",
                    title: "DSH Desktop",
                    process: .init(pid: 3004, startedAt: "2026-12-29T10:00:00Z", shared: false)
                )
            ]
        )

        store.ingestSnapshot(snapshot)
        let byID = Dictionary(uniqueKeysWithValues: store.sessions.map { ($0.id, $0) })

        XCTAssertEqual(byID["claude:hook-shared"]?.host, .wezterm(paneId: "31", unixSocket: "/tmp/wez-claude.sock"))
        XCTAssertEqual(byID["t3:t3-top-claude"]?.host.t3ThreadId, "t3-top-claude")
        XCTAssertEqual(byID["t3:t3-top-claude"]?.nativeSessionId, "native-claude-top")
        XCTAssertEqual(byID["codex:cx-tui-1"]?.host, .tmux(paneId: "%12", socketPath: "/tmp/tmux-501/default", outerAppBundleId: nil))
        XCTAssertEqual(byID["codex:cx-desktop-1"]?.host, .codexDesktop(nativeSessionId: "cx-desktop-1", workspacePath: "/tmp/cx-desk"))
        XCTAssertEqual(byID["t3:t3-codex-persisted"]?.host.t3ThreadId, "t3-codex-persisted")
        XCTAssertEqual(byID["t3:t3-codex-persisted"]?.hasPersistentHostEntry, true)
        XCTAssertEqual(byID["agy:standalone-1"]?.host, .cursor(workspacePath: "/tmp/agy-standalone"))
        // Per ADR-0007, an active T3 subagent with no direct parent surfaces once under its owning T3 thread ID.
        XCTAssertNil(byID["agy:native-agy-child"], "T3 subagent must not surface under its native child ID")
        let agyOwner = try XCTUnwrap(byID["t3:t3-root-agy"])
        XCTAssertEqual(agyOwner.host.t3ThreadId, "t3-root-agy")
        XCTAssertEqual(agyOwner.host.lineageMetadata?.isSubagent, false)
        XCTAssertNil(agyOwner.branchLabel)
        XCTAssertEqual(byID["pi:3003:sess-pi"]?.host, .kitty(windowId: "88", listenOn: "unix:/tmp/kitty-pi.sock"))
        XCTAssertEqual(byID["dsh:native-claude-top"]?.host, .statusOnly(kind: .observer))
        XCTAssertEqual(byID["dsh-desktop:native-claude-top"]?.host, .statusOnly(kind: .observer))
        XCTAssertEqual(workspaceProbe.callCount, 1, "Only processless non-T3 agy should query WorkspaceHostProbe")

        // Verify jump routing succeeds for shared-hook claude, shared-scan codex, processless agy, and pi
        for (id, expectedKind) in [
            ("claude:hook-shared", DeckHostKind.wezterm),
            ("t3:t3-top-claude", DeckHostKind.t3),
            ("codex:cx-tui-1", DeckHostKind.tmux),
            ("codex:cx-desktop-1", DeckHostKind.codexDesktop),
            ("agy:standalone-1", DeckHostKind.cursor),
            ("pi:3003:sess-pi", DeckHostKind.kitty)
        ] {
            let session = try XCTUnwrap(byID[id])
            let outcome = await router.jump(to: session, t3Enabled: true)
            guard case .jumped(let jumpedKind, _, _) = outcome else {
                XCTFail("Expected .jumped for \(id), got \(outcome)")
                continue
            }
            XCTAssertEqual(jumpedKind, expectedKind)
        }

        // Verify dsh & dsh-desktop stay statusOnly
        for id in ["dsh:native-claude-top", "dsh-desktop:native-claude-top"] {
            let session = try XCTUnwrap(byID[id])
            let outcome = await router.jump(to: session, t3Enabled: true)
            if case .statusOnly = outcome {
                // expected
            } else {
                XCTFail("Expected .statusOnly for \(id), got \(outcome)")
            }
        }
    }

    // MARK: - Helpers

    private static func makeAggregate(
        id: String,
        harness: DeckHarness,
        state: DeckState,
        lifecycle: MonitorLifecycle = .alive,
        reason: String = "running",
        cwd: String,
        title: String,
        updatedAt: String = "2026-12-29T10:00:00.000Z",
        process: MonitorProcessFingerprint? = nil
    ) -> MonitorSessionAggregate {
        let inst = MonitorInstanceState(
            instanceId: id,
            sessionId: id,
            harness: harness,
            primaryState: state,
            reason: reason,
            lifecycle: lifecycle,
            stateSince: updatedAt,
            lastSeenAt: updatedAt,
            turnGeneration: 1,
            process: process,
            metadata: MonitorInstanceMetadata(cwd: cwd, title: title)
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

    private static func createDriverlessCollisionT3DB(in userdataDir: URL) throws {
        try "local\n".write(to: userdataDir.appendingPathComponent("environment-id"), atomically: true, encoding: .utf8)
        let dbPath = userdataDir.appendingPathComponent("statev2.sqlite").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
            XCTFail("Failed to create temp T3 DB")
            return
        }
        defer { sqlite3_close(db) }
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
            provider_session_id TEXT,
            driver TEXT,
            payload_json TEXT,
            updated_at TEXT,
            last_run_ordinal INTEGER
        );
        INSERT INTO orchestration_v2_projection_threads VALUES
            ('native-thread', NULL, 'Driverless Collision Thread', '{}', NULL, NULL);
        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('native-thread', 'collision', NULL, '{}', '2026-12-29T09:00:00Z', 1);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private static func createCodexState5Fixture(at path: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let db else {
            XCTFail("Failed to create Codex state_5.sqlite fixture")
            return
        }
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE threads (
            id TEXT PRIMARY KEY,
            source TEXT,
            thread_source TEXT,
            originator TEXT,
            archived INTEGER DEFAULT 0,
            cwd TEXT
        );
        INSERT INTO threads VALUES
            ('cx-desktop-1', 'app-server', 'desktop', 'Codex Desktop', 0, '/tmp/cx-desk'),
            ('cx-tui-1', 'cli', 'tui', 'codex-tui', 0, '/tmp/cx-tui');
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }
}

private final class CountingProcessInspector: ProcessInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private let processes: [Int: ProcessEnvironmentSnapshot]
    private var _callCount = 0

    init(processes: [Int: ProcessEnvironmentSnapshot]) {
        self.processes = processes
    }

    var callCount: Int {
        lock.withLock { _callCount }
    }

    func inspectProcess(pid: Int) -> ProcessEnvironmentSnapshot? {
        lock.withLock {
            _callCount += 1
            return processes[pid]
        }
    }
}

private final class CountingWorkspaceProbe: WorkspaceHostProbing, @unchecked Sendable {
    private let lock = NSLock()
    private let fallbackHost: DeckHost?
    private var _callCount = 0

    init(fallbackHost: DeckHost?) {
        self.fallbackHost = fallbackHost
    }

    var callCount: Int {
        lock.withLock { _callCount }
    }

    func resolveHost(forWorkspacePath workspacePath: String) -> DeckHost? {
        lock.withLock {
            _callCount += 1
            return fallbackHost
        }
    }
}

private final class BaselineRecordingHostBackend: HostExecutionBackend, @unchecked Sendable {
    struct CLICall: Equatable, Sendable {
        let executable: String
        let arguments: [String]
        let environmentOverrides: [String: String]
    }

    private let lock = NSLock()
    private var _cliCalls: [CLICall] = []
    private var _openedURLs: [URL] = []
    private var _activatedBundles: [String] = []

    var cliCalls: [CLICall] { lock.withLock { _cliCalls } }
    var openedURLs: [URL] { lock.withLock { _openedURLs } }
    var activatedBundles: [String] { lock.withLock { _activatedBundles } }

    func reset() {
        lock.withLock {
            _cliCalls.removeAll()
            _openedURLs.removeAll()
            _activatedBundles.removeAll()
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
            _cliCalls.append(CLICall(executable: executable, arguments: arguments, environmentOverrides: environmentOverrides))
        }
        if executable.hasSuffix("/tmux"), arguments.contains("display-message") {
            return HostCommandResult(exitCode: 0, stdout: "main\t@1\n", stderr: "")
        }
        if executable.hasSuffix("/tmux"), arguments.contains("list-clients") {
            return HostCommandResult(exitCode: 0, stdout: "/dev/ttys001\tmain\t1009\n", stderr: "")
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
        lock.withLock { _activatedBundles.append(bundleIdentifier) }
        return true
    }

    @MainActor
    func activateApplication(pid: Int) async -> Bool {
        true
    }
}

private final class StubSetupServiceForBaseline: AgentMonitorSetupServing, @unchecked Sendable {
    let harnessCatalog: HarnessCatalog

    init(catalog: HarnessCatalog) {
        self.harnessCatalog = catalog
    }

    func inspect(harnesses: [DeckHarness]) async throws -> HarnessEnvironmentReport {
        makeReport(status: .notInstalled, hasManagedConfig: false)
    }

    func planSetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan {
        let files = harnesses.map { harness in
            HarnessPlannedFile(
                harness: harness,
                role: "plugin",
                path: "/tmp/\(harness.rawValue)/plugin",
                exists: false,
                action: .create,
                status: "not_installed",
                summary: "Create managed plugin"
            )
        }
        return HarnessOperationPlan(
            operation: "setup",
            homeDir: "/tmp/home",
            repoDir: "/tmp/runtime",
            backupDir: "/tmp/backups/2026-12-29",
            previewToken: "preview-token-1",
            files: files,
            hasChanges: !files.isEmpty,
            needsBackup: false,
            hasConflicts: false,
            hasErrors: false
        )
    }

    func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
        HarnessApplyOutcome(
            plan: confirmation.plan,
            applied: HarnessApplyOutcome.AppliedSummary(
                operation: confirmation.plan.operation,
                dryRun: false,
                backupDir: confirmation.plan.backupDir,
                backups: [],
                created: confirmation.plan.files,
                updated: [],
                deleted: [],
                skipped: []
            ),
            inspection: makeReport(status: .installed, hasManagedConfig: true)
        )
    }

    func applySetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
        let plan = try await planSetup(harnesses: harnesses, sync: sync)
        return try await apply(HarnessPreviewConfirmation(plan: plan, targetHarnesses: harnesses, harnessCatalog: harnessCatalog))
    }

    func planUninstall(harnesses: [DeckHarness]) async throws -> HarnessOperationPlan {
        HarnessOperationPlan(
            operation: "uninstall",
            homeDir: "/tmp/home",
            repoDir: "/tmp/runtime",
            backupDir: "/tmp/backups/2026-12-29",
            files: [],
            hasChanges: false,
            needsBackup: false,
            hasConflicts: false,
            hasErrors: false
        )
    }

    func applyUninstall(harnesses: [DeckHarness]) async throws -> HarnessApplyOutcome {
        let plan = try await planUninstall(harnesses: harnesses)
        return try await apply(HarnessPreviewConfirmation(plan: plan, targetHarnesses: harnesses, harnessCatalog: harnessCatalog))
    }

    private func makeReport(status: HarnessHealthStatus, hasManagedConfig: Bool) -> HarnessEnvironmentReport {
        HarnessEnvironmentReport(
            repo: .init(status: "ready", repoDir: "/tmp/runtime", hasNodeModules: true, hasValidators: true),
            nodePath: "/usr/local/bin/node",
            harnesses: [.openclaw, .hermes].map { harness in
                HarnessInspection(
                    harness: harness,
                    executablePath: "/usr/local/bin/\(harness.rawValue)",
                    usesCLI: true,
                    hasConfigDir: true,
                    defaultSelected: true,
                    status: status,
                    hasManagedConfig: hasManagedConfig
                )
            }
        )
    }
}
