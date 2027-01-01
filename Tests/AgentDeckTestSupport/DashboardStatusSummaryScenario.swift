import AgentDeckDomain
import AgentDeckRuntime
import Foundation

/// Immutable pilot scenario (`dashboard-status-summary`, ticket #81):
/// Four concurrent sessions in distinct states:
/// 1. Unread error (`claude:err-1` hosted in T3 -> canonical `t3:t3-err`)
/// 2. Waiting for reply (`codex:wait-1` hosted in Codex Desktop with 2 pending approvals)
/// 3. Pending-acceptance finished (`agy:fin-1` hosted in VS Code)
/// 4. Working (`pi:901:work-1` hosted in tmux)
///
/// Every helper method builds fresh independent value types / stores / mock hosts so
/// L1, L2, and L3 never share mutable state.
package struct DashboardStatusSummaryScenario: Sendable {
    package static let `default` = DashboardStatusSummaryScenario()

    package let scenarioID = "dashboard-status-summary"
    package let baseTimestamp = "2026-12-21T07:00:00.000Z"
    package let projectPath = "/Users/dev/agent-deck"

    package let errorRawSessionID = "claude:err-1"
    package let errorCanonicalSessionID = "t3:t3-err"
    package let waitingSessionID = "codex:wait-1"
    package let finishedSessionID = "agy:fin-1"
    package let workingSessionID = "pi:901:work-1"

    package let waitingBlockers: [MonitorPendingBlocker] = [
        MonitorPendingBlocker(blockerId: "b-1", kind: "permission_approval", summary: "确认执行测试"),
        MonitorPendingBlocker(blockerId: "b-2", kind: "permission_approval", summary: "确认写入文件")
    ]

    package var project: DeckProject {
        DeckProject(path: projectPath)
    }

    package var hostsBySessionID: [String: DeckHost] {
        [
            errorRawSessionID: .t3(T3ThreadIdentity(threadId: "t3-err", workspaceRoot: projectPath)),
            waitingSessionID: .codexDesktop(nativeSessionId: "wait-1", workspacePath: projectPath),
            finishedSessionID: .vscode(workspacePath: projectPath),
            workingSessionID: .tmux(paneId: "%1", socketPath: nil, outerAppBundleId: nil)
        ]
    }

    package init() {}

    // MARK: - L1 Pure Value Builders (no DeckStore, no Views)

    package func makeWaitingCodexSession() -> DeckSession {
        DeckSession(
            sessionId: waitingSessionID,
            harness: TestHarnessFixtures.codex,
            state: .waitingInput,
            reason: "permission_approval",
            title: "等待批准命令",
            cwd: projectPath,
            pendingBlockers: waitingBlockers,
            host: .codexDesktop(nativeSessionId: "wait-1", workspacePath: projectPath)
        )
    }

    package func makeErrorClaudeSession() -> DeckSession {
        DeckSession(
            sessionId: errorCanonicalSessionID,
            harness: TestHarnessFixtures.claude,
            state: .error,
            reason: "tool_failed",
            title: "构建脚本异常",
            cwd: projectPath,
            host: .t3(T3ThreadIdentity(threadId: "t3-err", workspaceRoot: projectPath))
        )
    }

    // MARK: - L2 / L3 Snapshot & Isolated Store Builders (fresh mutable state per call)

    package func makeSnapshot() -> MonitorSnapshot {
        MonitorSnapshot(
            capturedAt: baseTimestamp,
            sessions: [
                MonitorFixtureFactory.aggregate(
                    id: errorRawSessionID,
                    harness: TestHarnessFixtures.claude,
                    state: .error,
                    reason: "tool_failed",
                    cwd: projectPath,
                    title: "构建脚本异常",
                    updatedAt: baseTimestamp
                ),
                MonitorFixtureFactory.aggregate(
                    id: waitingSessionID,
                    harness: TestHarnessFixtures.codex,
                    state: .waitingInput,
                    reason: "permission_approval",
                    cwd: projectPath,
                    title: "等待批准命令",
                    updatedAt: baseTimestamp,
                    pendingBlockers: waitingBlockers
                ),
                MonitorFixtureFactory.aggregate(
                    id: finishedSessionID,
                    harness: TestHarnessFixtures.agy,
                    state: .finished,
                    reason: "turn_completed",
                    cwd: projectPath,
                    title: "已完成代码审查",
                    updatedAt: baseTimestamp
                ),
                MonitorFixtureFactory.aggregate(
                    id: workingSessionID,
                    harness: TestHarnessFixtures.pi,
                    state: .working,
                    reason: "running",
                    cwd: projectPath,
                    title: "正在跑集成测试",
                    updatedAt: baseTimestamp
                )
            ]
        )
    }

    @MainActor
    package func makeIsolatedStore() -> (store: DeckStore, router: RecordingHostRouter) {
        let router = RecordingHostRouter()
        let store = LayeredStoreFactory.makeIsolatedStore(
            hosts: hostsBySessionID,
            router: router,
            projects: [project]
        )
        return (store, router)
    }

    @MainActor
    package func makeIngestedStore() -> (store: DeckStore, router: RecordingHostRouter) {
        let pair = makeIsolatedStore()
        pair.store.ingestSnapshot(makeSnapshot())
        return pair
    }
}
