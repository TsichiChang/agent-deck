import AgentDeckDomain
import AgentDeckRuntime
import Foundation

/// Immutable harness constants shared by layered test targets (`L1`, `L2`, `L3`)
/// without colliding with legacy `AgentDeckTests` extensions.
package enum TestHarnessFixtures {
    package static let claude = DeckHarness(rawValue: "claude")!
    package static let codex = DeckHarness(rawValue: "codex")!
    package static let agy = DeckHarness(rawValue: "agy")!
    package static let pi = DeckHarness(rawValue: "pi")!
    package static let dsh = DeckHarness(rawValue: "dsh")!
    package static let dshDesktop = DeckHarness(rawValue: "dsh-desktop")!
    package static let openclaw = DeckHarness(rawValue: "openclaw")!
    package static let hermes = DeckHarness(rawValue: "hermes")!
}

/// Pure, stateless factory for constructing `MonitorSessionAggregate` test inputs.
package enum MonitorFixtureFactory {
    package static func aggregate(
        id: String,
        harness: DeckHarness,
        state: DeckState,
        lifecycle: MonitorLifecycle = .alive,
        reason: String? = nil,
        cwd: String,
        workspaceRoot: String? = nil,
        title: String,
        updatedAt: String = "2026-12-21T07:00:00.000Z",
        turnGeneration: Int = 1,
        pendingBlockers: [MonitorPendingBlocker] = [],
        errorMessage: String? = nil
    ) -> MonitorSessionAggregate {
        let resolvedReason = reason ?? (state == .finished ? "turn_completed" : "running")
        let inst = MonitorInstanceState(
            instanceId: id,
            sessionId: id,
            harness: harness,
            primaryState: state,
            reason: resolvedReason,
            lifecycle: lifecycle,
            stateSince: updatedAt,
            lastSeenAt: updatedAt,
            turnGeneration: turnGeneration,
            pendingBlockers: pendingBlockers,
            metadata: MonitorInstanceMetadata(
                cwd: cwd,
                workspaceRoot: workspaceRoot,
                title: title,
                model: "test-model"
            ),
            errorMessage: errorMessage
        )
        return MonitorSessionAggregate(
            sessionId: id,
            harness: harness,
            rootInstanceId: id,
            aggregatedState: state,
            rootState: state,
            rootReason: resolvedReason,
            updatedAt: updatedAt,
            instances: [inst]
        )
    }
}

/// Immutable mock host resolver returning predetermined `DeckHost` entries for a snapshot.
package struct StaticHostResolver: SessionHostResolving, Sendable {
    package let map: [String: DeckHost]

    package init(map: [String: DeckHost] = [:]) {
        self.map = map
    }

    package func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
        var resolved: [String: DeckHost] = [:]
        for session in snapshot.sessions {
            resolved[session.sessionId] = map[session.sessionId]
                ?? .statusOnly(kind: .terminalApp, terminalName: "Terminal", bundleId: "com.apple.Terminal")
        }
        return ResolvedSnapshotHosts(hostsBySessionID: resolved)
    }
}

/// Fresh-per-test mock host router that records calls in memory and never touches real host apps.
@MainActor
package final class RecordingHostRouter: HostRouting {
    package var jumpResult: (() -> HostJumpOutcome)?
    package private(set) var jumpedSessionIDs: [String] = []

    package init() {}

    package func jump(to session: DeckSession, t3Enabled: Bool) async -> HostJumpOutcome {
        jumpedSessionIDs.append(session.id)
        if let jumpResult { return jumpResult() }
        guard session.host.supportsJump else {
            return .statusOnly(hostName: session.host.displayName, message: DeckHost.statusOnlyHint)
        }
        return .jumped(host: session.host.kind, detail: session.id, destination: .session(session.host))
    }

    package func jumpToT3Thread(
        threadId: String,
        environmentId: String?,
        fallbackWorkspacePath: String?,
        t3Enabled: Bool
    ) async -> HostJumpOutcome {
        .jumped(host: .t3, detail: threadId)
    }

    package func openNewSessionInHost(
        workspacePath: String,
        preferredHost: DeckHostKind,
        t3Enabled: Bool
    ) async -> HostJumpOutcome {
        .jumped(host: preferredHost, detail: workspacePath)
    }
}

/// Factory that always constructs fresh, fully in-memory `DeckStore` instances.
/// Never reads or writes user preferences, read-state SQLite files, real hosts, or MADE90 hardware.
package enum LayeredStoreFactory {
    @MainActor
    package static func makeIsolatedStore(
        hosts: [String: DeckHost] = [:],
        router: (any HostRouting)? = nil,
        projects: [DeckProject] = []
    ) -> DeckStore {
        DeckStore(
            t3Host: .noop(availability: .available()),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: projects)),
            defaultProject: nil,
            hostResolver: StaticHostResolver(map: hosts),
            hostRouter: router ?? NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore()
        )
    }
}
