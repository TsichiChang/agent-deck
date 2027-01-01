@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import AgentDeckTestSupport
import XCTest

@MainActor
final class HostJumpResultIntegrationTests: XCTestCase {
    private let id = "codex:branch"

    private func snapshot(_ state: DeckState, generation: Int = 1) -> MonitorSnapshot {
        let row = DashboardHostTestHelpers.aggregate(
            id: id, harness: TestHarnessFixtures.codex, state: state,
            reason: state == .error ? "tool_failed" : "turn_completed",
            cwd: "/tmp/repo", title: "部署", turnGeneration: generation
        )
        return MonitorSnapshot(capturedAt: row.updatedAt, sessions: [row])
    }

    private func makeStore(host: DeckHost, router: any HostRouting) -> DeckStore {
        DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(), defaultProject: nil,
            hostResolver: StaticMapHostResolver(hosts: [id: host]), hostRouter: router
        )
    }

    func testSuccessfulURLDeliveryAloneKeepsBothKindsOfResultRetryable() async throws {
        let hosts: [DeckHost] = [.t3(.init(threadId: "fork", environmentId: "env")),
                                 .codexDesktop(nativeSessionId: "branch", workspacePath: nil)]
        for host in hosts {
            for state in [DeckState.finished, .error] {
                let backend = RecordingHostExecutionBackend()
                let store = makeStore(host: host, router: HostRouter(backend: backend))
                store.ingestSnapshot(snapshot(state))
                let target = try XCTUnwrap(store.attentionQueue.first)
                let outcome = await store.jumpSilently(to: target)
                XCTAssertTrue(outcome.didJump)
                XCTAssertFalse(outcome.openedSession(target))
                let expectedID = host.kind == .t3 ? "t3:fork" : id
                XCTAssertEqual(backend.openedURLs.map(\.url.absoluteString), [host.deepLink])
                XCTAssertEqual(store.attentionQueue.map(\.id), [expectedID])
                XCTAssertEqual(store.feedbackBannerSlice.retrySessionID, expectedID)
                XCTAssertEqual(store.surfaceSnapshot.macroState, state == .finished ? .finished : .error)
            }
        }
    }

    func testT3WorkspaceFallbackKeepsCompletionInQueueAndLights() async throws {
        let backend = RecordingHostExecutionBackend()
        let store = makeStore(host: .t3(.init(workspaceRoot: "/tmp/repo")), router: HostRouter(backend: backend))
        store.ingestSnapshot(snapshot(.finished))
        let target = try XCTUnwrap(store.attentionQueue.first)

        let outcome = await store.jumpSilently(to: target)

        XCTAssertTrue(outcome.didJump)
        XCTAssertEqual(backend.cliCalls.map(\.arguments), [["app", "/tmp/repo"]])
        XCTAssertEqual(store.attentionQueue.map(\.id), [id])
        XCTAssertEqual(store.finishedCount, 1)
        XCTAssertEqual(store.surfaceSnapshot.projectedItems.first?.session.hasUnseenFinished, true)
        XCTAssertEqual(store.surfaceSnapshot.macroState, .finished)
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.menuBarLighting), .finished)
    }

    func testT3OpensTheForkAndOnlyReadsItsError() async throws {
        let backend = RecordingHostExecutionBackend()
        let source = DeckHost.t3(.init(threadId: "parent", title: "部署", environmentId: "env"))
        let fork = DeckHost.t3(.init(
            threadId: "fork", sourceThreadId: "fork", forkedFromThreadId: "parent",
            title: "部署", environmentId: "env"
        ))
        backend.confirmedSession = fork
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(), defaultProject: nil,
            hostResolver: StaticMapHostResolver(hosts: [id: fork, "codex:other": source]),
            hostRouter: HostRouter(backend: backend)
        )
        var board = snapshot(.error)
        board.sessions.append(DashboardHostTestHelpers.aggregate(
            id: "codex:other", harness: TestHarnessFixtures.codex, state: .error, reason: "tool_failed",
            cwd: "/tmp/repo", title: "部署"
        ))
        store.ingestSnapshot(board)
        store.selectSession("t3:fork", acknowledge: false)
        XCTAssertEqual(store.errorCount, 2)
        let target = try XCTUnwrap(store.selection)

        await store.jumpSilently(to: target)

        XCTAssertEqual(backend.openedURLs.map(\.url.absoluteString), ["t3code://threads/env/fork"])
        XCTAssertTrue(backend.cliCalls.isEmpty)
        XCTAssertEqual(store.selection?.displayState, .error)
        XCTAssertEqual(store.selection?.hasUnseenError, false)
        XCTAssertEqual(store.errorCount, 1)
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:parent"])
        XCTAssertEqual(store.surfaceSnapshot.macroState, .error)
    }

    func testCodexDeepLinkUsesTheNativeForkAndAcceptsItsCompletion() async throws {
        let backend = RecordingHostExecutionBackend()
        backend.confirmedSession = .codexDesktop(nativeSessionId: "branch", workspacePath: nil)
        let store = makeStore(
            host: .codexDesktop(nativeSessionId: "branch", workspacePath: "/tmp/repo"),
            router: HostRouter(backend: backend)
        )
        var board = snapshot(.finished)
        board.sessions[0].instances[0].forkedFrom = "parent"
        store.ingestSnapshot(board)
        let target = try XCTUnwrap(store.attentionQueue.first)

        await store.jumpSilently(to: target)

        XCTAssertEqual(backend.openedURLs.map(\.url.absoluteString), ["codex://threads/branch"])
        XCTAssertTrue(backend.cliCalls.isEmpty)
        XCTAssertEqual(store.sessions.first?.hasUnseenFinished, false)
        XCTAssertTrue(store.attentionQueue.isEmpty)
        XCTAssertEqual(store.finishedCount, 0)
        XCTAssertEqual(store.surfaceSnapshot.macroState, .idle)
        XCTAssertEqual(store.surfaceSnapshot.ambientActivity.highestPriority(in: store.preferences.menuBarLighting), .idle)
    }

    func testRouterDistinguishesApplicationActivationFromOpeningAWorkspace() async {
        let backend = RecordingHostExecutionBackend()
        backend.acceptsURL = { _ in false }
        let router = HostRouter(backend: backend)
        let t3 = DeckHost.t3(.init(threadId: "fork", environmentId: "env"))
        let codex = DeckHost.codexDesktop(nativeSessionId: "branch", workspacePath: "/tmp/repo")
        for host in [t3, .vscode(workspacePath: nil)] {
            let session = DeckSession(sessionId: id, state: .error, host: host)
            let outcome = await router.jump(to: session, t3Enabled: true)
            guard case .jumped(_, _, .application) = outcome else {
                XCTFail("Expected activation only, got \(outcome)")
                continue
            }
        }
        for host in [codex, .vscode(workspacePath: "/tmp/repo"), .cmux(workspaceId: "ws", paneId: nil, socketPath: nil)] {
            let session = DeckSession(sessionId: id, state: .error, host: host)
            let outcome = await router.jump(to: session, t3Enabled: true)
            guard case .jumped(_, _, .workspace) = outcome else {
                XCTFail("Expected workspace only, got \(outcome)")
                continue
            }
        }
    }

    func testCodexDraftFallbackDoesNotReadTheExistingError() async throws {
        let backend = RecordingHostExecutionBackend()
        backend.acceptsURL = { $0.path == "/new" }
        backend.stubCLIOutput(executableSuffix: "/codex", matchingArg: "app", result: .init(exitCode: 1))
        let store = makeStore(
            host: .codexDesktop(nativeSessionId: "branch", workspacePath: "/tmp/repo"),
            router: HostRouter(backend: backend)
        )
        store.ingestSnapshot(snapshot(.error))
        let target = try XCTUnwrap(store.attentionQueue.first)

        let outcome = await store.jumpSilently(to: target)

        XCTAssertEqual(backend.openedURLs.map(\.url.path), ["/branch", "/new"])
        XCTAssertEqual(backend.cliCalls.map(\.arguments), [["app", "/tmp/repo"]])
        guard case .jumped(_, _, .newSession) = outcome else { return XCTFail("Expected a new session, got \(outcome)") }
        XCTAssertEqual(store.errorCount, 1)
        XCTAssertEqual(store.attentionQueue.map(\.id), [id])
        XCTAssertEqual(store.surfaceSnapshot.macroState, .error)
    }

    /// Consolidates kitty activation-failure check into `testFailedFocusOnlyReportsActivationIfTheApplicationOpened`
    /// per docs/test-suite-review.md (#83 dup reduction #4). Preserves normal pane focus for all 3 terminals
    /// (cmux, kitty, wezterm) and the cmux workspace-only fallback when focus-pane fails.
    func testOnlySuccessfulPaneFocusOpensATerminalSession() async {
        let backend = RecordingHostExecutionBackend()
        let router = HostRouter(backend: backend)
        let cmux = DeckHost.cmux(workspaceId: "ws", paneId: "pane:1", socketPath: "/tmp/cmux")
        let kitty = DeckHost.kitty(windowId: "12", listenOn: nil)
        let hosts: [DeckHost] = [cmux, kitty, .wezterm(paneId: "17", unixSocket: nil)]
        for host in hosts {
            let session = DeckSession(sessionId: id, state: .error, host: host)
            let result = await router.jump(to: session, t3Enabled: true)
            XCTAssertTrue(result.openedSession(session), "\(host)")
        }

        backend.stubCLIOutput(executableSuffix: "/cmux", matchingArg: "focus-pane", result: .init(exitCode: 1))
        let pane = await router.jump(to: DeckSession(sessionId: id, state: .error, host: cmux), t3Enabled: true)
        guard case .jumped(_, _, .workspace) = pane else {
            return XCTFail("Expected cmux workspace-only fallback when focus-pane fails, got \(pane)")
        }
    }

    private struct RemappedHost: SessionHostResolving {
        let initial: DeckHost
        let replacement: DeckHost
        let firstCapture: String

        func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
            let host = snapshot.capturedAt == firstCapture ? initial : replacement
            return ResolvedSnapshotHosts(hostsBySessionID: ["codex:branch": host])
        }
    }

    func testAnAcknowledgedErrorCannotMoveToAnotherHostOrForkDuringLossAndRecovery() {
        let initial = DeckHost.t3(.init(threadId: "fork", forkedFromThreadId: "parent", environmentId: "env"))
        let failed = snapshot(.error)
        for replacement in [
            DeckHost.t3(.init(threadId: "fork", forkedFromThreadId: "other", environmentId: "env")),
            .t3(.init(threadId: "fork", forkedFromThreadId: "parent", environmentId: "other")),
            .t3(.init(threadId: "original", environmentId: "env")),
            .codexDesktop(nativeSessionId: "branch", workspacePath: nil)
        ] {
            let store = DeckStore(
                persistence: InMemoryPreferenceStore(), defaultProject: nil,
                hostResolver: RemappedHost(initial: initial, replacement: replacement, firstCapture: failed.capturedAt)
            )
            store.ingestSnapshot(failed)
            store.acknowledgeSession("t3:fork")
            let lost = DashboardHostTestHelpers.aggregate(
                id: id, harness: TestHarnessFixtures.codex, state: .stale, reason: "process_lost",
                cwd: "/tmp/repo", title: "部署", updatedAt: "2026-12-21T07:03:00Z"
            )
            store.ingestSnapshot(.init(capturedAt: lost.updatedAt, sessions: [lost]))
            XCTAssertEqual(store.selection?.displayState, .stale, "\(replacement)")
            store.ingestSnapshot(.init(capturedAt: "2026-12-21T07:04:00Z", sessions: failed.sessions))
            let expectedID: String = {
                if case .t3(let identity) = replacement, let tid = identity.threadId {
                    return "t3:\(tid)"
                }
                return id
            }()
            XCTAssertEqual(store.attentionQueue.map(\.id), [expectedID], "\(replacement)")
        }
    }

    func testManualAcceptanceChecksHostAndForkEvenWhenTheNativeResultIsUnchanged() throws {
        let initial = DeckHost.t3(.init(threadId: "fork", forkedFromThreadId: "parent", environmentId: "env"))
        let first = snapshot(.finished)
        for (replacement, pending) in [
            (DeckHost.t3(.init(threadId: "fork", forkedFromThreadId: "parent", title: "新名称", environmentId: "env")), 0),
            (.t3(.init(threadId: "fork", forkedFromThreadId: "parent", environmentId: "other")), 1),
            (.t3(.init(threadId: "fork", forkedFromThreadId: "other", environmentId: "env")), 1),
            (.codexDesktop(nativeSessionId: "branch", workspacePath: nil), 1)
        ] {
            let store = DeckStore(
                t3Host: .noop(availability: .available()), persistence: InMemoryPreferenceStore(), defaultProject: nil,
                hostResolver: RemappedHost(initial: initial, replacement: replacement, firstCapture: first.capturedAt)
            )
            store.ingestSnapshot(first)
            let displayed = try XCTUnwrap(store.attentionQueue.first)
            var next = first
            next.capturedAt = "2026-12-21T07:00:01.000Z"
            store.ingestSnapshot(next)
            store.acknowledgeSession(displayed)
            XCTAssertEqual(store.finishedCount, pending, "\(replacement)")
            XCTAssertEqual(store.attentionQueue.count, pending)
        }
    }

    func testLateT3SuccessRequiresTheSameEnvironmentThreadAndForkButAllowsARename() async throws {
        let initial = DeckHost.t3(.init(
            threadId: "fork", sourceThreadId: "fork", forkedFromThreadId: "parent", title: "部署", environmentId: "env"
        ))
        for (replacement, pending) in [
            (DeckHost.t3(.init(threadId: "fork", sourceThreadId: "fork", forkedFromThreadId: "parent", title: "新名称", environmentId: "env")), 0),
            (.t3(.init(threadId: "fork", sourceThreadId: "fork", forkedFromThreadId: "parent", title: "部署", environmentId: "other")), 1),
            (.t3(.init(threadId: "other", sourceThreadId: "other", forkedFromThreadId: "parent", title: "部署", environmentId: "env")), 1),
            (.t3(.init(threadId: "fork", sourceThreadId: "fork", forkedFromThreadId: "other", title: "部署", environmentId: "env")), 1),
            (.codexDesktop(nativeSessionId: "branch", workspacePath: nil), 1)
        ] {
            let router = RecordingSilentHostRouter()
            let first = snapshot(.error)
            let store = DeckStore(
                t3Host: .noop(availability: .available()),
                persistence: InMemoryPreferenceStore(), defaultProject: nil,
                hostResolver: RemappedHost(initial: initial, replacement: replacement, firstCapture: first.capturedAt),
                hostRouter: router
            )
            store.ingestSnapshot(first)
            let target = try XCTUnwrap(store.attentionQueue.first)
            var reply: CheckedContinuation<HostJumpOutcome, Never>?
            router.jumpResult = { _ in await withCheckedContinuation { reply = $0 } }
            let jump = Task { await store.jumpSilently(to: target) }
            await DashboardHostTestHelpers.waitUntil { reply != nil }
            let response = try XCTUnwrap(reply)
            var next = first
            next.capturedAt = "2026-12-21T07:00:01.000Z"
            store.ingestSnapshot(next)
            response.resume(returning: .jumped(host: .t3, detail: "fork", destination: .session(initial)))
            _ = await jump.value

            XCTAssertEqual(store.sessions.first?.host, replacement)
            XCTAssertEqual(store.errorCount, pending, "\(replacement)")
            XCTAssertEqual(store.attentionQueue.count, pending)
            XCTAssertEqual(store.surfaceSnapshot.macroState, pending == 1 ? .error : .idle)
        }
    }

    func testLateSuccessCannotConsumeAReplacementInstanceForkTurnOrResult() async throws {
        let host = DeckHost.codexDesktop(nativeSessionId: "branch", workspacePath: "/tmp/repo")
        let first = snapshot(.finished)
        var differentInstance = first
        differentInstance.sessions[0].rootInstanceId = "codex:replacement"
        differentInstance.sessions[0].instances[0].instanceId = "codex:replacement"
        var differentBranch = first
        differentBranch.sessions[0].instances[0].forkedFrom = "other"
        var newerCompletion = first
        newerCompletion.sessions[0].instances[0].stateSince = "2026-12-21T07:00:02.000Z"

        for next in [differentInstance, differentBranch, snapshot(.finished, generation: 2), newerCompletion, snapshot(.error)] {
            let router = RecordingSilentHostRouter()
            let store = makeStore(host: host, router: router)
            store.ingestSnapshot(first)
            let target = try XCTUnwrap(store.attentionQueue.first)
            router.jumpResult = { [unowned store] _ in
                store.ingestSnapshot(next)
                return .jumped(host: .codexDesktop, detail: "branch", destination: .session(host))
            }
            await store.jumpSilently(to: target)

            XCTAssertEqual(store.attentionQueue.map(\.id), [id])
            XCTAssertEqual(store.finishedCount + store.errorCount, 1)
            XCTAssertEqual(store.surfaceSnapshot.macroState, next.sessions[0].aggregatedState == .error ? .error : .finished)
        }
    }

    func testCodexCannotOpenTheSourceThreadOrDraftAsTheRequestedFork() async throws {
        for (native, resolved) in [("branch", "parent"), ("new", "new"), ("branch/../parent", "branch/../parent")] {
            let backend = RecordingHostExecutionBackend()
            let host = DeckHost.codexDesktop(nativeSessionId: resolved, workspacePath: nil)
            let session = DeckSession(sessionId: "codex:" + native, state: .finished, host: host)

            let outcome = await HostRouter(backend: backend).jump(to: session, t3Enabled: true)

            XCTAssertFalse(outcome.didJump, resolved)
            XCTAssertTrue(backend.openedURLs.isEmpty)
            XCTAssertTrue(backend.cliCalls.isEmpty)
        }
    }

    func testT3ForkIdentifierCannotBeTruncatedToItsParentByURLParsing() async throws {
        let backend = RecordingHostExecutionBackend()
        let router = HostRouter(backend: backend)
        let host = DeckHost.t3(.init(threadId: "task#fork", forkedFromThreadId: "task", environmentId: "env"))
        backend.confirmedSession = host
        let session = DeckSession(sessionId: id, state: .finished, host: host)

        let outcome = await router.jump(to: session, t3Enabled: true)

        XCTAssertTrue(outcome.openedSession(session))
        XCTAssertEqual(backend.openedURLs.map(\.url.absoluteString), ["t3code://threads/env/task%23fork"])
    }

    func testUnconfirmedAndFailedJumpsKeepBothHostRemindersRetryableUntilExactSuccess() async throws {
        let t3 = DeckHost.t3(.init(threadId: "fork", environmentId: "env"))
        let codex = DeckHost.codexDesktop(nativeSessionId: "branch", workspacePath: nil)
        for host in [t3, codex] {
            for state in [DeckState.finished, .error] {
                let router = RecordingSilentHostRouter()
                let store = makeStore(host: host, router: router)
                store.ingestSnapshot(snapshot(state))
                let target = try XCTUnwrap(store.attentionQueue.first)
                let other = host == t3 ? DeckHost.t3(.init(threadId: "parent", environmentId: "env"))
                    : .codexDesktop(nativeSessionId: "parent", workspacePath: nil)
                let outcomes: [HostJumpOutcome] = [
                    .failed(host: host.kind, message: "跳转失败"),
                    .jumped(host: host.kind, detail: "app", destination: .application()),
                    .jumped(host: host.kind, detail: "workspace", destination: .workspace),
                    .jumped(host: host.kind, detail: "draft", destination: .newSession),
                    .jumped(host: host.kind, detail: "unknown"),
                    .jumped(host: host.kind, detail: "parent", destination: .session(other))
                ]
                let expectedID = host == t3 ? "t3:fork" : id
                for outcome in outcomes {
                    router.jumpResult = { _ in outcome }
                    await store.jumpSilently(to: target)
                    XCTAssertEqual(store.feedbackBannerSlice.retrySessionID, expectedID, "\(outcome)")
                    XCTAssertEqual(store.attentionQueue.map(\.id), [expectedID])
                    XCTAssertEqual(store.finishedCount + store.errorCount, 1)
                    XCTAssertEqual(store.surfaceSnapshot.macroState, state == .error ? .error : .finished)
                }

                router.jumpResult = nil
                store.retryFailedJump()
                await DashboardHostTestHelpers.waitUntil { store.attentionQueue.isEmpty }
                XCTAssertTrue(store.attentionQueue.isEmpty)
                XCTAssertEqual(store.sessions.first?.displayState, state)
                XCTAssertEqual(store.finishedCount + store.errorCount, 0)
                XCTAssertEqual(store.surfaceSnapshot.macroState, .idle)
                XCTAssertNil(store.feedbackBannerSlice.retrySessionID)
            }
        }
    }

    func testClaimedSuccessCannotIdentifyAMissingPaneWorkspaceOrDifferentNativeSession() async throws {
        let hosts: [DeckHost] = [
            .t3(.init(threadId: nil, environmentId: "env")),
            .codexDesktop(nativeSessionId: "parent", workspacePath: "/tmp/repo"),
            .vscode(workspacePath: "/tmp/repo"),
            .cmux(workspaceId: "ws", paneId: nil, socketPath: nil)
        ]
        for host in hosts {
            let store = makeStore(host: host, router: RecordingSilentHostRouter())
            store.ingestSnapshot(snapshot(.error))
            let target = try XCTUnwrap(store.attentionQueue.first)
            await store.jumpSilently(to: target)
            XCTAssertEqual(store.attentionQueue.map(\.id), [id], "\(host)")
        }
    }

    func testOpeningAnErrorAcrossMonitoringChangesReadsOnlyThatResult() async throws {
        let host = DeckHost.codexDesktop(nativeSessionId: "branch", workspacePath: nil)
        let failed = snapshot(.error)
        var lost = snapshot(.stale)
        lost.sessions[0].instances[0].reason = "heartbeat_timeout"
        lost.sessions[0].rootReason = "heartbeat_timeout"
        lost.sessions[0].instances[0].stateSince = "2026-12-21T07:03:00Z"
        var otherFork = failed
        otherFork.sessions[0].instances[0].forkedFrom = "another-parent"
        var nextTurn = snapshot(.error, generation: 2)
        nextTurn.sessions[0].instances[0].stateSince = "2026-12-21T07:04:00Z"
        for (before, after, unread) in [(failed, lost, false), (lost, failed, false),
                                        (lost, otherFork, true), (lost, nextTurn, true)] {
            let router = RecordingSilentHostRouter()
            let store = makeStore(host: host, router: router)
            store.ingestSnapshot(failed)
            store.ingestSnapshot(before)
            let target = try XCTUnwrap(store.attentionQueue.first)
            router.jumpResult = { [unowned store] _ in
                store.ingestSnapshot(after)
                return .jumped(host: .codexDesktop, detail: "branch", destination: .session(host))
            }
            await store.jumpSilently(to: target)
            XCTAssertEqual(store.selection?.displayState, .error)
            XCTAssertEqual(store.errorCount, unread ? 1 : 0)
            XCTAssertEqual(store.surfaceSnapshot.macroState, unread ? .error : .idle)
            store.ingestSnapshot(after)
            XCTAssertEqual(store.attentionQueue.map(\.id), unread ? [id] : [])
        }
    }

    func testOpeningAForkDoesNotReadANewChildErrorFoldedIntoTheSameReminder() async throws {
        let fork = DeckHost.t3(.init(threadId: "fork", forkedFromThreadId: "origin", environmentId: "env"))
        let child = DeckHost.t3(.init(
            threadId: "fork", sourceThreadId: "worker", isSubagentSource: true,
            forkedFromThreadId: "origin", environmentId: "env"
        ))
        let router = RecordingSilentHostRouter()
        let store = DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(), defaultProject: nil,
            hostResolver: StaticMapHostResolver(hosts: [id: fork, "codex:worker": child]),
            hostRouter: router
        )
        var board = snapshot(.error)
        store.ingestSnapshot(board)
        let original = try XCTUnwrap(store.attentionQueue.first)
        board.capturedAt = "2026-12-21T07:00:01.000Z"
        board.sessions.append(DashboardHostTestHelpers.aggregate(
            id: "codex:worker", harness: TestHarnessFixtures.codex, state: .error, reason: "tool_failed",
            cwd: "/tmp/repo", title: "子任务", updatedAt: "2026-12-21T07:00:00.000Z"
        ))
        router.jumpResult = { [unowned store] _ in
            store.ingestSnapshot(board)
            return .jumped(host: .t3, detail: "fork", destination: .session(fork))
        }
        await store.jumpSilently(to: original)

        XCTAssertEqual(store.sessions.map(\.id), ["t3:fork"])
        XCTAssertEqual(store.attentionQueue.map(\.id), ["t3:fork"])
        XCTAssertEqual(store.errorCount, 1)
        XCTAssertEqual(store.surfaceSnapshot.macroState, .error)
        router.jumpResult = nil
        await store.jumpSilently(to: try XCTUnwrap(store.sessions.first))
        XCTAssertEqual(store.errorCount, 0)
    }

    func testBackgroundPaneSelectionKeepsErrorsRetryableUntilActivationSucceeds() async throws {
        let hosts: [DeckHost] = [
            .tmux(paneId: "%32", socketPath: nil, outerAppBundleId: nil),
            .cmux(workspaceId: "ws", paneId: "pane:1", socketPath: nil),
            .wezterm(paneId: "17", unixSocket: nil), .kitty(windowId: "12", listenOn: nil)
        ]
        for host in hosts {
            let backend = RecordingHostExecutionBackend()
            backend.stubCLIOutput(executableSuffix: "/tmux", matchingArg: "display-message", result: .init(stdout: "work\t@3\n"))
            backend.stubCLIOutput(executableSuffix: "/tmux", matchingArg: "list-clients", result: .init(stdout: "/dev/ttys004\twork\t91\n"))
            backend.terminalBundles[91] = "com.apple.Terminal"
            backend.activationSucceeds = false
            let store = makeStore(host: host, router: HostRouter(backend: backend))
            store.ingestSnapshot(snapshot(.error))
            let target = try XCTUnwrap(store.attentionQueue.first)
            let outcome = await store.jumpSilently(to: target)
            XCTAssertFalse(outcome.openedSession(target), "\(host)")
            XCTAssertEqual(store.errorCount, 1)
            XCTAssertEqual(store.feedbackBannerSlice.retrySessionID, id)
            backend.activationSucceeds = true
            backend.frontmostOverride = false
            await store.jumpSilently(to: target)
            XCTAssertEqual(store.errorCount, 1, "Activating a background pane is not a confirmed jump")
            backend.frontmostOverride = true
            await store.jumpSilently(to: target)
            XCTAssertEqual(store.errorCount, 0)
        }
    }

    func testDetachedTmuxCannotReadAnErrorWithoutAClientDisplayingThePane() async throws {
        let backend = RecordingHostExecutionBackend()
        backend.stubCLIOutput(executableSuffix: "/tmux", matchingArg: "display-message", result: .init(stdout: "work\t@3\n"))
        let host = DeckHost.tmux(paneId: "%32", socketPath: nil, outerAppBundleId: "com.apple.Terminal")
        let store = makeStore(host: host, router: HostRouter(backend: backend))
        store.ingestSnapshot(snapshot(.error))
        let target = try XCTUnwrap(store.attentionQueue.first)

        await store.jumpSilently(to: target)
        XCTAssertEqual(store.errorCount, 1)

        backend.stubCLIOutput(executableSuffix: "/tmux", matchingArg: "list-clients", result: .init(stdout: "/dev/ttys004\twork\t91\n"))
        await store.jumpSilently(to: target)
        XCTAssertEqual(store.errorCount, 1)
        backend.terminalBundles[91] = "com.apple.Terminal"
        await store.jumpSilently(to: target)
        XCTAssertEqual(store.errorCount, 0)
    }

    func testFailedFocusOnlyReportsActivationIfTheApplicationOpened() async {
        let backend = RecordingHostExecutionBackend()
        let router = HostRouter(backend: backend)
        let cases: [(DeckHost, String, String)] = [
            (.kitty(windowId: "12", listenOn: nil), "/kitten", "focus-window"),
            (.wezterm(paneId: "17", unixSocket: nil), "/wezterm", "activate-pane"),
            (.vscode(workspacePath: "/tmp/repo"), "/code", "-r")
        ]
        for (host, executable, command) in cases {
            backend.stubCLIOutput(executableSuffix: executable, matchingArg: command, result: .init(exitCode: 1))
            let session = DeckSession(sessionId: id, state: .error, host: host)
            backend.activationSucceeds = false
            let failure = await router.jump(to: session, t3Enabled: true)
            XCTAssertFalse(failure.didJump, "\(host)")
            backend.activationSucceeds = true
            let fallback = await router.jump(to: session, t3Enabled: true)
            guard case .jumped(_, _, .application) = fallback else {
                XCTFail("Only application activation succeeded for \(host)")
                continue
            }
            XCTAssertNotNil(fallback.userMessage)
        }
    }
}
