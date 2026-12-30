@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import Foundation
import SQLite3
import XCTest

final class OpenClawGatewayTuiSeamsTests: XCTestCase {
    // MARK: - Seam 3A: Opt-In Identity Lifecycle, Pairing Required Guidance in Settings & Onboarding, Zero Token Leakage

    @MainActor
    func testOpenClawGatewayOptInPairingGuidanceSurfacesInSettingsAndOnboardingWithoutTokenLeakage() async throws {
        let secretToken = "TOP_SECRET_OPENCLAW_GATEWAY_TOKEN_888"
        let requestID = "req-deck-approve-88"

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-t28-seam3a-\(UUID().uuidString)", isDirectory: true)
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
        let observerURL = fakeHome.appendingPathComponent(".agent-monitor/openclaw/gateway-observer.json")
        let statusURL = fakeHome.appendingPathComponent(".agent-monitor/openclaw/gateway-status.json")
        let originalJSON5 = """
        {
          gateway: {
            mode: 'local',
            port: 18789,
            auth: {
              mode: 'token',
              token: '\(secretToken)',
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

        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: .unavailable()),
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore()
        )
        let controller = HarnessOnboardingController(service: setupService)
        let coordinator = OnboardingCoordinator(store: store, harnesses: controller)
        await coordinator.prepare { .bundledDefault }

        // 1. Before setup: gateway-observer.json does not exist
        XCTAssertFalse(FileManager.default.fileExists(atPath: observerURL.path))

        // 2. Preview & confirm OpenClaw setup -> creates gateway-observer.json (0600) with Ed25519 identity and zero token
        await controller.previewSetup(for: [.openclaw])
        let confirmation = try XCTUnwrap(controller.activePreviewConfirmation)
        XCTAssertTrue(confirmation.canConfirm)
        XCTAssertEqual(confirmation.plan.files.count, 2)
        XCTAssertTrue(confirmation.plan.files.allSatisfy { $0.content == nil })
        let applied = await controller.confirmActivePreview()
        XCTAssertTrue(applied)
        XCTAssertNil(controller.errorMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath: observerURL.path))

        let observerRaw = try String(contentsOf: observerURL, encoding: .utf8)
        XCTAssertFalse(observerRaw.contains(secretToken), "gateway-observer.json must never persist gateway.auth.token")
        let observerAttrs = try FileManager.default.attributesOfItem(atPath: observerURL.path)
        XCTAssertEqual((observerAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // 3. Simulate Gateway WS recording non-secret pairing_required status -> refresh surfaces guidance everywhere
        let statusJSON = """
        {
          "schemaVersion": 1,
          "status": "pairing_required",
          "requestId": "\(requestID)",
          "updatedAt": "2026-12-29T12:15:00.000Z"
        }
        """
        try Data(statusJSON.utf8).write(to: statusURL)
        await controller.refresh()

        let inspectedOC = try XCTUnwrap(controller.report?.harnesses.first { $0.harness == .openclaw })
        XCTAssertEqual(inspectedOC.status, .installed)
        XCTAssertTrue(inspectedOC.needsPairing)
        XCTAssertTrue(
            inspectedOC.manualGuidance.contains { $0.contains("openclaw devices approve \(requestID)") },
            "OpenClaw inspect must surface pairing approval command: \(inspectedOC.manualGuidance)"
        )
        XCTAssertFalse(inspectedOC.manualGuidance.joined(separator: "\n").contains(secretToken))

        // Verify shared HarnessOnboardingProjection carries manualGuidance cleanly
        let projection = store.onboardingSlice.projection
        XCTAssertTrue(projection.hasManualGuidance)
        XCTAssertTrue(projection.needsOnboardingAttention)
        let ocLiveStatus = try XCTUnwrap(projection.status(for: .openclaw))
        XCTAssertTrue(ocLiveStatus.hasManualGuidance)
        XCTAssertTrue(ocLiveStatus.manualGuidance.contains { $0.contains("openclaw devices approve \(requestID)") })
        XCTAssertFalse(ocLiveStatus.manualGuidance.joined(separator: "\n").contains(secretToken))

        // Verify pure presentation models surface openclaw devices approve in empty state, dashboard prompt & row
        let installedOnlyReport = HarnessEnvironmentReport(
            repo: try XCTUnwrap(controller.report?.repo),
            nodePath: realNode.executablePath,
            harnesses: [inspectedOC]
        )
        let pairingOnlyProjection = HarnessOnboardingProjection.build(
            report: installedOnlyReport,
            pendingRestartHarnesses: [],
            sessions: [],
            isMonitorConnected: true,
            harnessCatalog: .bundledDefault
        )
        let emptyPresentation = ColdStartEmptyStatePresentation.make(from: pairingOnlyProjection)
        XCTAssertTrue(
            emptyPresentation.subtitle.contains("openclaw devices approve \(requestID)"),
            "Empty state presentation must surface pairing command: \(emptyPresentation.subtitle)"
        )
        XCTAssertFalse(emptyPresentation.subtitle.contains(secretToken))

        let promptPresentation = try XCTUnwrap(DashboardOnboardingPromptPresentation.make(from: pairingOnlyProjection))
        XCTAssertEqual(promptPresentation.actionTarget, .harnesses)
        XCTAssertTrue(
            promptPresentation.subtitle.contains("openclaw devices approve \(requestID)"),
            "Dashboard prompt must surface pairing command: \(promptPresentation.subtitle)"
        )
        XCTAssertFalse(promptPresentation.subtitle.contains(secretToken))

        let rowPresentation = HarnessRowPresentation.make(
            inspection: inspectedOC,
            liveStatus: ocLiveStatus,
            catalog: .bundledDefault
        )
        XCTAssertTrue(rowPresentation.manualGuidance.contains { $0.contains("openclaw devices approve \(requestID)") })

        // Verify SettingsHarnessesPane offscreen view renders openclaw devices approve guidance with zero secret leakage
        let nav = SettingsNavigationState()
        let settingsHost = OffscreenViewHost(
            rootView: SettingsHarnessesPane(
                store: store,
                navigation: nav,
                harnessOnboarding: controller
            ),
            size: NSSize(width: 720, height: 820)
        )
        defer { settingsHost.teardown() }
        settingsHost.pumpLayout()
        XCTAssertFalse(
            settingsHost.findAccessibilityElements(labelContains: "openclaw devices approve \(requestID)").isEmpty,
            "SettingsHarnessesPane must render pairing approval guidance"
        )
        XCTAssertTrue(
            settingsHost.findAccessibilityElements(labelContains: secretToken).isEmpty,
            "SettingsHarnessesPane must never leak gateway token"
        )

        // Verify OnboardingWelcomeView keeps step .harnesses visible and renders openclaw devices approve guidance
        coordinator.showStep(.harnesses)
        let welcomeHost = OffscreenViewHost(
            rootView: OnboardingWelcomeView(coordinator: coordinator),
            size: DeckWindowLayout.minimumContentSize
        )
        defer { welcomeHost.teardown() }
        welcomeHost.pumpLayout()
        XCTAssertEqual(coordinator.welcomeStep, .harnesses)
        XCTAssertFalse(
            welcomeHost.findAccessibilityElements(labelContains: "openclaw devices approve \(requestID)").isEmpty,
            "OnboardingWelcomeView must render pairing approval guidance"
        )
        XCTAssertTrue(
            welcomeHost.findAccessibilityElements(labelContains: secretToken).isEmpty,
            "OnboardingWelcomeView must never leak gateway token"
        )

        // 4. Uninstall symmetrically removes gateway-observer.json, gateway-status.json, empty openclaw dir, and clears guidance
        await controller.previewUninstall(for: [.openclaw])
        let removed = await controller.confirmActivePreview()
        XCTAssertTrue(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: observerURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: statusURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fakeHome.appendingPathComponent(".agent-monitor/openclaw").path))
        XCTAssertEqual(try String(contentsOf: openclawConfigURL, encoding: .utf8), originalJSON5)
        let postUninstallOC = try XCTUnwrap(controller.report?.harnesses.first { $0.harness == .openclaw })
        XCTAssertEqual(postUninstallOC.status, .notInstalled)
        XCTAssertTrue(postUninstallOC.manualGuidance.isEmpty)
    }

    // MARK: - Seam 3B: Deterministic Multi-Host Jump, Authoritative Approval Attention Queue & Ambiguous Multi-TUI Degradation

    @MainActor
    func testOpenClawGatewaySessionsJumpDeterministicallyAndDegradeAmbiguousMultiTuiToObserverWithoutT3OrMisjump() async throws {
        // Seed a real T3 SQLite database with intentionally colliding native session IDs to prove OpenClaw NEVER opens/matches T3!
        let t3Sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-t28-t3-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: t3Sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: t3Sandbox) }
        try Self.createCollidingT3StateDB(in: t3Sandbox)
        let t3Adapter = T3HostAdapter(
            userdataDirectoryPath: t3Sandbox.path,
            applicationDirectories: [],
            cliSearchPaths: [],
            system: NoopT3SystemBackend()
        )

        let inspector = GatewayStaticProcessInspector(processes: [
            // 7 jumpable hosts (single / --session / presence bound openclaw tui processes)
            5001: .init(pid: 5001, ppid: 5000, routingEnv: ["TMUX": "/tmp/tmux-501/gw,5000,0", "TMUX_PANE": "%21"]),
            5000: .init(pid: 5000, ppid: 1, routingEnv: [:]),
            5099: .init(pid: 5099, ppid: 1, routingEnv: ["TERM_PROGRAM": "ghostty"], bundleIdentifier: "com.mitchellh.ghostty"),
            5002: .init(pid: 5002, ppid: 1, routingEnv: [
                "CMUX_WORKSPACE_ID": "ws-gw",
                "CMUX_PANE_ID": "pane-gw",
                "CMUX_SOCKET_PATH": "/tmp/cmux-gw.sock"
            ]),
            5003: .init(pid: 5003, ppid: 1, routingEnv: [
                "WEZTERM_PANE": "41",
                "WEZTERM_UNIX_SOCKET": "/tmp/wezterm-gw.sock"
            ]),
            5004: .init(pid: 5004, ppid: 1, routingEnv: [
                "KITTY_WINDOW_ID": "71",
                "KITTY_LISTEN_ON": "unix:/tmp/kitty-gw.sock"
            ]),
            5005: .init(pid: 5005, ppid: 1, routingEnv: ["TERM_PROGRAM": "vscode"]),
            5006: .init(pid: 5006, ppid: 1, routingEnv: ["CURSOR_TRACE_ID": "trace-gw", "TERM_PROGRAM": "vscode"]),
            5007: .init(pid: 5007, ppid: 1, routingEnv: ["ZED_TERM": "true"]),
            // 3 read-only terminals
            5008: .init(pid: 5008, ppid: 1, routingEnv: ["TERM_PROGRAM": "Apple_Terminal"], bundleIdentifier: "com.apple.Terminal"),
            5009: .init(pid: 5009, ppid: 1, routingEnv: ["TERM_PROGRAM": "iTerm.app"], bundleIdentifier: "com.googlecode.iterm2"),
            5010: .init(pid: 5010, ppid: 1, routingEnv: ["TERM_PROGRAM": "ghostty"], bundleIdentifier: "com.mitchellh.ghostty"),
            // Ambiguous shared process running inside tmux (MUST NEVER be resolved!)
            5011: .init(pid: 5011, ppid: 5000, routingEnv: ["TMUX": "/tmp/tmux-501/gw,5000,0", "TMUX_PANE": "%99"])
        ])

        let backend = GatewayRecordingHostBackend()
        let resolver = HostResolver(
            t3Host: t3Adapter,
            codexOriginatorReader: .disabled,
            processInspector: inspector,
            workspaceHostProbe: GatewayFailIfCalledWorkspaceProbe()
        )
        let router = HostRouter(backend: backend, t3Host: t3Adapter)
        let store = DeckStore(
            t3Host: t3Adapter,
            persistence: InMemoryPreferenceStore(),
            defaultProject: nil,
            hostResolver: resolver,
            hostRouter: router
        )
        store.updateHarnessCatalog(.bundledDefault)

        // Root TUI session waiting on authoritative exec.approval + spawned subagent child
        let approvalBlocker = MonitorPendingBlocker(
            blockerId: "approval:exec-1",
            kind: "permission_approval",
            summary: nil,
            toolName: "exec",
            requestedAt: "2026-12-29T12:05:00Z"
        )
        let approvalWithSubagent = MonitorSessionAggregate(
            sessionId: "openclaw:agent:main:tmux-approval",
            harness: .openclaw,
            rootInstanceId: "openclaw:agent:main:tmux-approval",
            aggregatedState: .waitingInput,
            rootState: .waitingInput,
            rootReason: "permission_approval",
            countsByState: MonitorStateCounts(working: 1, waitingInput: 1),
            attentionInstances: ["openclaw:agent:main:tmux-approval"],
            updatedAt: "2026-12-29T12:05:00Z",
            instances: [
                Self.makeInstance(
                    id: "openclaw:agent:main:tmux-approval",
                    sessionId: "openclaw:agent:main:tmux-approval",
                    state: .waitingInput,
                    reason: "permission_approval",
                    cwd: "/tmp/oc-tmux",
                    title: "OpenClaw Gateway tmux",
                    process: MonitorProcessFingerprint(pid: 5001, startedAt: "2026-12-29T11:55:00Z", shared: false),
                    blockers: [approvalBlocker]
                ),
                Self.makeInstance(
                    id: "openclaw:agent:main:subagent:spawned-1",
                    sessionId: "openclaw:agent:main:tmux-approval",
                    state: .working,
                    reason: "running",
                    cwd: "/tmp/oc-tmux",
                    title: "Spawned Subagent",
                    process: nil,
                    parentInstanceId: "openclaw:agent:main:tmux-approval"
                )
            ]
        )

        let sessions: [MonitorSessionAggregate] = [
            approvalWithSubagent,
            Self.makeSingle(id: "openclaw:agent:main:cmux", state: .finished, reason: "turn_completed", cwd: "/tmp/oc-cmux", title: "OC cmux", pid: 5002),
            Self.makeSingle(id: "openclaw:agent:main:wezterm", state: .working, reason: "running", cwd: "/tmp/oc-wez", title: "OC WezTerm", pid: 5003),
            Self.makeSingle(id: "openclaw:agent:main:kitty", state: .working, reason: "compacting", cwd: "/tmp/oc-kitty", title: "OC kitty", pid: 5004),
            Self.makeSingle(id: "openclaw:agent:main:vscode", state: .idle, reason: "initialized", cwd: "/tmp/oc-vscode", title: "OC VS Code", pid: 5005),
            Self.makeSingle(id: "openclaw:agent:main:cursor", state: .idle, reason: "user_interrupted", cwd: "/tmp/oc-cursor", title: "OC Cursor", pid: 5006),
            Self.makeSingle(id: "openclaw:agent:main:zed", state: .working, reason: "running", cwd: "/tmp/oc-zed", title: "OC Zed", pid: 5007),
            Self.makeSingle(id: "openclaw:agent:main:terminal", state: .idle, reason: "initialized", cwd: "/tmp/oc-term", title: "OC Terminal", pid: 5008),
            Self.makeSingle(id: "openclaw:agent:main:iterm2", state: .idle, reason: "initialized", cwd: "/tmp/oc-iterm", title: "OC iTerm2", pid: 5009),
            Self.makeSingle(id: "openclaw:agent:main:ghostty", state: .idle, reason: "initialized", cwd: "/tmp/oc-ghostty", title: "OC Ghostty", pid: 5010),
            // Ambiguous multi-TUI cases (process omitted AND process shared=true)
            Self.makeSingle(
                id: "openclaw:agent:main:ambiguous-nil",
                state: .waitingInput,
                reason: "permission_approval",
                cwd: "/tmp/oc-ambiguous",
                title: "Ambiguous Omitted PID",
                process: nil,
                updatedAt: "2026-12-29T12:04:00Z"
            ),
            Self.makeSingle(
                id: "openclaw:agent:main:ambiguous-shared",
                state: .working,
                reason: "running",
                cwd: "/tmp/oc-ambiguous",
                title: "Ambiguous Shared PID",
                process: MonitorProcessFingerprint(pid: 5011, startedAt: "2026-12-29T11:55:00Z", shared: true)
            )
        ]

        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T12:06:00Z", sessions: sessions))

        // 1. Attention Queue prioritizes authoritative permission_approval (newest first) ahead of finished
        XCTAssertEqual(
            store.attentionQueue.map(\.id),
            [
                "openclaw:agent:main:tmux-approval",
                "openclaw:agent:main:ambiguous-nil",
                "openclaw:agent:main:cmux"
            ]
        )

        let byID = Dictionary(uniqueKeysWithValues: store.sessions.map { ($0.id, $0) })

        // 2. All 7 jumpable hosts jump accurately via public CLIs
        let jumpables: [(String, DeckHostKind, String)] = [
            ("openclaw:agent:main:tmux-approval", .tmux, "/usr/local/bin/tmux"),
            ("openclaw:agent:main:cmux", .cmux, "/usr/local/bin/cmux"),
            ("openclaw:agent:main:wezterm", .wezterm, "/usr/local/bin/wezterm"),
            ("openclaw:agent:main:kitty", .kitty, "/usr/local/bin/kitten"),
            ("openclaw:agent:main:vscode", .vscode, "/usr/local/bin/code"),
            ("openclaw:agent:main:cursor", .cursor, "/usr/local/bin/cursor"),
            ("openclaw:agent:main:zed", .zed, "/usr/local/bin/zed")
        ]
        for (id, expectedKind, expectedExec) in jumpables {
            let session = try XCTUnwrap(byID[id], "Missing \(id)")
            XCTAssertEqual(session.host.kind, expectedKind, "Wrong host for \(id)")
            XCTAssertTrue(session.host.supportsJump)
            backend.reset()
            let outcome = await router.jump(to: session, t3Enabled: true)
            guard case .jumped(let kind, _, _) = outcome else {
                XCTFail("Expected .jumped for \(id), got \(outcome)")
                continue
            }
            XCTAssertEqual(kind, expectedKind)
            XCTAssertTrue(backend.cliCalls.contains { $0.executable == expectedExec })
        }

        // 3. All 3 read-only terminals remain status-only with zero jump calls
        let readOnlyTerminals: [(String, DeckHostKind)] = [
            ("openclaw:agent:main:terminal", .terminalApp),
            ("openclaw:agent:main:iterm2", .iterm2),
            ("openclaw:agent:main:ghostty", .ghostty)
        ]
        for (id, expectedKind) in readOnlyTerminals {
            let session = try XCTUnwrap(byID[id], "Missing \(id)")
            XCTAssertEqual(session.host.kind, expectedKind)
            XCTAssertFalse(session.host.supportsJump)
            backend.reset()
            let outcome = await router.jump(to: session, t3Enabled: true)
            guard case .statusOnly = outcome else {
                XCTFail("Expected .statusOnly for \(id), got \(outcome)")
                continue
            }
            XCTAssertTrue(backend.cliCalls.isEmpty)
            XCTAssertTrue(backend.openedURLs.isEmpty)
        }

        // 4. Ambiguous multi-TUI sessions (process == nil AND shared == true) strictly degrade to .observer read-only (0 T3, 0 misjumps!)
        for ambiguousID in ["openclaw:agent:main:ambiguous-nil", "openclaw:agent:main:ambiguous-shared"] {
            let session = try XCTUnwrap(byID[ambiguousID], "Missing \(ambiguousID)")
            XCTAssertEqual(session.host.kind, .observer, "\(ambiguousID) must degrade to .observer read-only")
            XCTAssertFalse(session.host.supportsJump, "\(ambiguousID) must never jump")
            XCTAssertNil(session.host.t3ThreadId, "\(ambiguousID) must never match T3")
            XCTAssertFalse(session.hasPersistentHostEntry, "\(ambiguousID) must never claim T3 persistence")
            backend.reset()
            let outcome = await router.jump(to: session, t3Enabled: true)
            guard case .statusOnly = outcome else {
                XCTFail("Ambiguous session \(ambiguousID) must return .statusOnly, got \(outcome)")
                continue
            }
            XCTAssertTrue(backend.cliCalls.isEmpty)
            XCTAssertTrue(backend.openedURLs.isEmpty)
        }
        XCTAssertFalse(inspector.inspectedPIDs.contains(5011), "Ambiguous shared PID must never be inspected")
        XCTAssertEqual(t3Adapter.databaseOpenCount, 0, "OpenClaw sessions must never open T3 statev2.sqlite")

        // Sanity check (H6): prove the exact same T3 SQLite fixture matches a colliding .flexible harness (.codex, fullRemainder)!
        let collidingCodex = MonitorSessionAggregate(
            sessionId: "codex:agent:main:ambiguous-nil",
            harness: .codex,
            rootInstanceId: "codex:agent:main:ambiguous-nil",
            aggregatedState: .working,
            rootState: .working,
            rootReason: "running",
            countsByState: MonitorStateCounts(working: 1),
            attentionInstances: [],
            updatedAt: "2026-12-29T12:06:00Z",
            instances: [
                MonitorInstanceState(
                    instanceId: "codex:agent:main:ambiguous-nil",
                    sessionId: "codex:agent:main:ambiguous-nil",
                    harness: .codex,
                    primaryState: .working,
                    reason: "running",
                    lifecycle: .alive,
                    stateSince: "2026-12-29T12:06:00Z",
                    lastSeenAt: "2026-12-29T12:06:00Z",
                    turnGeneration: 1,
                    pendingBlockers: [],
                    backgroundTaskCount: 0,
                    backgroundTasks: [],
                    confidence: "authoritative",
                    blindSpots: [],
                    participation: "participant",
                    parentInstanceId: nil,
                    groupId: nil,
                    memberName: nil,
                    role: nil,
                    forkedFrom: nil,
                    parentLost: false,
                    process: nil,
                    metadata: MonitorInstanceMetadata(
                        completionRead: nil,
                        cwd: "/tmp/oc-ambiguous",
                        workspaceRoot: "/tmp/oc-ambiguous",
                        title: "Colliding Codex",
                        model: nil,
                        harnessVersion: nil
                    ),
                    toolName: nil,
                    activitySummary: nil,
                    errorCode: nil,
                    errorMessage: nil,
                    diagnostics: nil
                )
            ]
        )
        let sanityHosts = resolver.resolveHosts(
            for: MonitorSnapshot(capturedAt: "2026-12-29T12:06:01Z", sessions: [collidingCodex]),
            t3Enabled: true
        )
        XCTAssertEqual(t3Adapter.databaseOpenCount, 1, "Flexible .codex harness must open the real T3 statev2.sqlite fixture")
        XCTAssertEqual(
            sanityHosts.hostsBySessionID["codex:agent:main:ambiguous-nil"]?.t3ThreadId,
            "t3-colliding-1",
            "Colliding .flexible harness must match the real T3 projection row that OpenClaw ignored"
        )
    }

    // MARK: - Seam 3C: Live OpenClaw Pairing Refresh, Welcome Step 1 Non-Skip & Live Heartbeat Auto-Clear (F1)

    @MainActor
    func testOpenClawGatewayStatusFileWatcherRefreshesLiveAndBlocksPrematureWelcomeAutoAdvance() async throws {
        let requestID = "req-live-watch-77"
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-f1-live-watch-\(UUID().uuidString)", isDirectory: true)
        let fakeHome = sandbox.appendingPathComponent("home", isDirectory: true)
        let fakeBin = sandbox.appendingPathComponent("bin", isDirectory: true)
        let syncedDir = sandbox.appendingPathComponent("synced-monitor", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome.appendingPathComponent(".openclaw"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let openclawCLI = fakeBin.appendingPathComponent("openclaw")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: openclawCLI)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: openclawCLI.path)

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

        // Pre-install OpenClaw (simulating external install or just-completed setup BEFORE daemon writes gateway-status.json)
        _ = try await setupService.applySetup(harnesses: [.openclaw], sync: false)

        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: .unavailable()),
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore()
        )
        let controller = HarnessOnboardingController(service: setupService)
        let coordinator = OnboardingCoordinator(store: store, harnesses: controller)

        await coordinator.prepare { .bundledDefault }

        // OpenClaw is installed without a live heartbeat yet -> Welcome Step 1 MUST NOT prematurely auto-advance past .harnesses!
        XCTAssertEqual(coordinator.monitorPhase, .ready)
        XCTAssertEqual(coordinator.welcomeStep, .harnesses, "Must not auto-advance past .harnesses before OpenClaw pairing/heartbeat settles")
        XCTAssertFalse(store.onboardingSlice.projection.hasManualGuidance)

        // Daemon asynchronously writes gateway-status.json -> file watcher MUST live-refresh controller WITHOUT manual refresh()!
        let statusURL = fakeHome.appendingPathComponent(".agent-monitor/openclaw/gateway-status.json")
        let statusJSON = """
        {
          "schemaVersion": 1,
          "status": "pairing_required",
          "requestId": "\(requestID)",
          "updatedAt": "2026-12-29T12:20:00.000Z"
        }
        """
        try Data(statusJSON.utf8).write(to: statusURL, options: .atomic)

        await TestSupport.waitUntil(timeout: .seconds(5)) {
            let oc = controller.report?.harnesses.first { $0.harness == .openclaw }
            return oc?.manualGuidance.contains { $0.contains("openclaw devices approve \(requestID)") } == true
        }
        XCTAssertTrue(store.onboardingSlice.projection.hasManualGuidance)
        XCTAssertEqual(coordinator.welcomeStep, .harnesses)
        coordinator.skipWelcome()
        XCTAssertTrue(coordinator.remaining.contains(.pair(.openclaw)))

        // Daemon clears gateway-status.json after user runs `openclaw devices approve` -> watcher auto-clears guidance live!
        try FileManager.default.removeItem(at: statusURL)
        await TestSupport.waitUntil(timeout: .seconds(5)) {
            let oc = controller.report?.harnesses.first { $0.harness == .openclaw }
            return oc?.manualGuidance.isEmpty == true
        }
        XCTAssertFalse(store.onboardingSlice.projection.hasManualGuidance)
        XCTAssertFalse(coordinator.remaining.contains(.pair(.openclaw)))
    }

    @MainActor
    func testOpenClawLiveHeartbeatAutoClearsStaleManualGuidanceViaRefreshWithoutLooping() async throws {
        let guidance = "检测到本机 OpenClaw Gateway 需要一次性设备配对放行（pairing required），请运行 `openclaw devices approve req-hb-1` 完成授权。"
        let stub = LiveGuidanceStubSetupService(initialHarnesses: [
            HarnessInspection(
                harness: .openclaw,
                executablePath: "/usr/local/bin/openclaw",
                hasConfigDir: true,
                defaultSelected: true,
                status: .installed,
                hasManagedConfig: true,
                manualGuidance: [guidance]
            )
        ])

        let store = DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: HostResolver(t3Host: .unavailable()),
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore()
        )
        let controller = HarnessOnboardingController(service: stub, liveRefreshDebounce: .milliseconds(30))
        let coordinator = OnboardingCoordinator(store: store, harnesses: controller)
        await coordinator.prepare { .bundledDefault }

        XCTAssertEqual(coordinator.welcomeStep, .harnesses)
        XCTAssertTrue(store.onboardingSlice.projection.hasManualGuidance)
        XCTAssertEqual(stub.inspectCount, 1)

        // Simulate daemon clearing gateway-status.json and emitting a live non-stale OpenClaw heartbeat
        stub.setHarnesses([
            HarnessInspection(
                harness: .openclaw,
                executablePath: "/usr/local/bin/openclaw",
                hasConfigDir: true,
                defaultSelected: true,
                status: .installed,
                hasManagedConfig: true,
                manualGuidance: []
            )
        ])

        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T12:25:00Z", sessions: [
            Self.makeSingle(
                id: "openclaw:agent:main:paired-live",
                state: .working,
                reason: "running",
                cwd: "/tmp/oc-paired",
                title: "Paired Live TUI",
                pid: 6001,
                updatedAt: Date().addingTimeInterval(2).ISO8601Format()
            )
        ]))

        await TestSupport.waitUntil(timeout: .seconds(3)) {
            !store.onboardingSlice.projection.hasManualGuidance
        }
        XCTAssertEqual(controller.report?.harnesses.first { $0.harness == .openclaw }?.manualGuidance, [])
        XCTAssertEqual(stub.inspectCount, 2)

        // Persistent guidance (e.g. plugins.allow warning) must refresh at most once per identical guidance signature, never loop!
        let persistentNote = "检测到 openclaw.json 配置了 plugins.allow 白名单"
        stub.setHarnesses([
            HarnessInspection(
                harness: .openclaw,
                executablePath: "/usr/local/bin/openclaw",
                hasConfigDir: true,
                defaultSelected: true,
                status: .installed,
                hasManagedConfig: true,
                manualGuidance: [persistentNote]
            )
        ])
        await controller.refresh()
        let countAfterSetup = stub.inspectCount
        for tick in 1...3 {
            store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T12:25:0\(tick)Z", sessions: [
                Self.makeSingle(
                    id: "openclaw:agent:main:paired-live",
                    state: .working,
                    reason: "running",
                    cwd: "/tmp/oc-paired",
                    title: "Paired Live TUI \(tick)",
                    pid: 6001,
                    updatedAt: Date().addingTimeInterval(Double(tick + 3)).ISO8601Format()
                )
            ]))
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(stub.inspectCount, countAfterSetup + 1, "Persistent unchanged manualGuidance must not trigger repeated inspect loops")
    }

    func testAgentMonitorRuntimeSyncPreflightGuardsOpenClawAndHermesAdapterArtifacts() throws {
        let expected = [
            "src/adapters/hermes.py",
            "src/adapters/openclaw.js",
            "src/adapters/openclaw-shared.js",
            "src/adapters/openclaw-gateway.js",
            "src/adapters/openclaw-plugin/index.js",
            "src/adapters/openclaw-plugin/openclaw.plugin.json",
            "src/adapters/openclaw-plugin/package.json"
        ]
        for path in expected {
            XCTAssertTrue(
                AgentMonitorRuntimeSync.requiredRelativePaths.contains(path),
                "requiredRelativePaths must guard \(path)"
            )
        }

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("ad-f2-preflight-\(UUID().uuidString)", isDirectory: true)
        let source = sandbox.appendingPathComponent("source", isDirectory: true)
        let dest = sandbox.appendingPathComponent("dest", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        for path in AgentMonitorRuntimeSync.requiredRelativePaths + ["node_modules/yaml/package.json"] {
            let url = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("ok\n".utf8).write(to: url)
        }
        // Remove openclaw-gateway.js -> preflight must fail fast!
        try FileManager.default.removeItem(at: source.appendingPathComponent("src/adapters/openclaw-gateway.js"))
        let sync = AgentMonitorRuntimeSync(sourceDirectory: source, destinationDirectory: dest)
        XCTAssertThrowsError(try sync.syncIfNeeded(), "Missing required adapter artifact must fail preflight sync")
    }

    // MARK: - Helpers

    private static func createCollidingT3StateDB(in dir: URL) throws {
        let dbPath = dir.appendingPathComponent("statev2.sqlite").path
        try TestSupport.createT3StateV2Fixture(at: dbPath)
        try Data("env-test-openclaw-guard\n".utf8).write(to: dir.appendingPathComponent("environment-id"))

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            throw NSError(domain: "SQLite", code: 1)
        }
        defer { sqlite3_close(db) }

        // Insert real orchestration_v2_projection_* rows whose nativeId collides with both
        // ambiguous OpenClaw session IDs (driver="" matches any flexible harness fallback, plus driver="openclaw").
        let sql = """
        INSERT INTO orchestration_v2_projection_threads VALUES
            ('t3-colliding-1', 'proj-alpha', 'T3 Bait 1', 'claude', NULL, 'pt-collide-1', '2026-12-29T11:00:00Z', '2026-12-29T12:00:00Z', NULL, NULL, '{"worktreePath":"/tmp/oc-ambiguous"}'),
            ('t3-colliding-2', 'proj-alpha', 'T3 Bait 2', 'openclaw', NULL, 'pt-collide-2', '2026-12-29T11:00:00Z', '2026-12-29T12:00:00Z', NULL, NULL, '{"worktreePath":"/tmp/oc-ambiguous"}');
        INSERT INTO orchestration_v2_projection_provider_threads VALUES
            ('pt-collide-1', 't3-colliding-1', NULL, 'claude', 'agent:main:ambiguous-nil', 'idle', 1, 1, '2026-12-29T12:00:00Z', '{"nativeThreadRef":{"driver":"","nativeId":"agent:main:ambiguous-nil","strength":"strong"}}', '', NULL),
            ('pt-collide-2', 't3-colliding-2', NULL, 'openclaw', 'agent:main:ambiguous-shared', 'idle', 1, 1, '2026-12-29T12:00:00Z', '{"nativeThreadRef":{"driver":"openclaw","nativeId":"agent:main:ambiguous-shared","strength":"strong"}}', 'openclaw', NULL);
        """
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "SQLite", code: 2)
        }
    }

    private static func makeInstance(
        id: String,
        sessionId: String,
        state: DeckState,
        reason: String,
        cwd: String,
        title: String,
        process: MonitorProcessFingerprint?,
        parentInstanceId: String? = nil,
        blockers: [MonitorPendingBlocker] = [],
        updatedAt: String = "2026-12-29T12:00:00Z"
    ) -> MonitorInstanceState {
        MonitorInstanceState(
            instanceId: id,
            sessionId: sessionId,
            harness: .openclaw,
            primaryState: state,
            reason: reason,
            lifecycle: .alive,
            stateSince: updatedAt,
            lastSeenAt: updatedAt,
            turnGeneration: 1,
            pendingBlockers: blockers,
            backgroundTaskCount: 0,
            backgroundTasks: [],
            confidence: "authoritative",
            blindSpots: [],
            participation: "participant",
            parentInstanceId: parentInstanceId,
            groupId: nil,
            memberName: nil,
            role: parentInstanceId == nil ? nil : "subagent",
            forkedFrom: nil,
            parentLost: false,
            process: process,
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

    private static func makeSingle(
        id: String,
        state: DeckState,
        reason: String,
        cwd: String,
        title: String,
        pid: Int,
        updatedAt: String = "2026-12-29T12:00:00Z"
    ) -> MonitorSessionAggregate {
        makeSingle(
            id: id,
            state: state,
            reason: reason,
            cwd: cwd,
            title: title,
            process: MonitorProcessFingerprint(pid: pid, startedAt: "2026-12-29T11:55:00Z", shared: false),
            updatedAt: updatedAt
        )
    }

    private static func makeSingle(
        id: String,
        state: DeckState,
        reason: String,
        cwd: String,
        title: String,
        process: MonitorProcessFingerprint?,
        updatedAt: String = "2026-12-29T12:00:00Z"
    ) -> MonitorSessionAggregate {
        let inst = makeInstance(
            id: id,
            sessionId: id,
            state: state,
            reason: reason,
            cwd: cwd,
            title: title,
            process: process,
            updatedAt: updatedAt
        )
        return MonitorSessionAggregate(
            sessionId: id,
            harness: .openclaw,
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

private final class GatewayStaticProcessInspector: ProcessInspecting, @unchecked Sendable {
    private let processes: [Int: ProcessEnvironmentSnapshot]
    private let lock = NSLock()
    private var _inspectedPIDs: Set<Int> = []

    var inspectedPIDs: Set<Int> { lock.withLock { _inspectedPIDs } }

    init(processes: [Int: ProcessEnvironmentSnapshot]) {
        self.processes = processes
    }

    func inspectProcess(pid: Int) -> ProcessEnvironmentSnapshot? {
        _ = lock.withLock { _inspectedPIDs.insert(pid) }
        return processes[pid]
    }
}

private final class GatewayFailIfCalledWorkspaceProbe: WorkspaceHostProbing, @unchecked Sendable {
    func resolveHost(forWorkspacePath workspacePath: String) -> DeckHost? {
        XCTFail("OpenClaw exclusiveProcessOnly must never invoke workspaceHostProbe: \(workspacePath)")
        return nil
    }
}

private final class GatewayRecordingHostBackend: HostExecutionBackend, @unchecked Sendable {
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
            return HostCommandResult(exitCode: 0, stdout: "/dev/ttys001\tmain\t5099\n", stderr: "")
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

private final class LiveGuidanceStubSetupService: AgentMonitorSetupServing, @unchecked Sendable {
    private let lock = NSLock()
    private var _harnesses: [HarnessInspection]
    private var _inspectCount = 0

    init(initialHarnesses: [HarnessInspection]) {
        self._harnesses = initialHarnesses
    }

    var inspectCount: Int {
        lock.withLock { _inspectCount }
    }

    func setHarnesses(_ harnesses: [HarnessInspection]) {
        lock.withLock { _harnesses = harnesses }
    }

    func inspect(harnesses: [DeckHarness]) async throws -> HarnessEnvironmentReport {
        let current = lock.withLock {
            _inspectCount += 1
            return _harnesses
        }
        return HarnessEnvironmentReport(
            repo: .init(status: "ready", repoDir: "/tmp/repo", hasNodeModules: true, hasValidators: true),
            nodePath: "/usr/local/bin/node",
            harnesses: current
        )
    }

    func planSetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan {
        HarnessOperationPlan(
            operation: "setup", homeDir: "/tmp", repoDir: "/tmp/repo", backupDir: "/tmp/backup",
            files: [], hasChanges: false, needsBackup: false, hasConflicts: false, hasErrors: false
        )
    }

    func applySetup(harnesses: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
        HarnessApplyOutcome(
            plan: try await planSetup(harnesses: harnesses, sync: sync),
            applied: .init(operation: "setup", dryRun: false),
            inspection: try await inspect(harnesses: harnesses)
        )
    }

    func planUninstall(harnesses: [DeckHarness]) async throws -> HarnessOperationPlan {
        HarnessOperationPlan(
            operation: "uninstall", homeDir: "/tmp", repoDir: "/tmp/repo", backupDir: "/tmp/backup",
            files: [], hasChanges: false, needsBackup: false, hasConflicts: false, hasErrors: false
        )
    }

    func applyUninstall(harnesses: [DeckHarness]) async throws -> HarnessApplyOutcome {
        HarnessApplyOutcome(
            plan: try await planUninstall(harnesses: harnesses),
            applied: .init(operation: "uninstall", dryRun: false),
            inspection: try await inspect(harnesses: harnesses)
        )
    }

    func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
        try await applySetup(harnesses: confirmation.targetHarnesses, sync: false)
    }
}
