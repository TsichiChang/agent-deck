@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AgentDeckTestSupport
import Foundation
import XCTest

final class OnboardingRulesUnitTests: XCTestCase {
    func testHarnessRestartAfterSetupMetadataMatchesCatalogAndOverrides() throws {
        let dsh = TestHarnessFixtures.dsh
        let dshDesktop = TestHarnessFixtures.dshDesktop
        let customRestart = try XCTUnwrap(DeckHarness(rawValue: "custom-gui"))
        let customImmediate = try XCTUnwrap(DeckHarness(rawValue: "custom-cli"))

        XCTAssertTrue(dsh.requiresHostRestartAfterSetup())
        XCTAssertTrue(dshDesktop.requiresHostRestartAfterSetup())
        XCTAssertFalse(TestHarnessFixtures.claude.requiresHostRestartAfterSetup())
        XCTAssertFalse(TestHarnessFixtures.codex.requiresHostRestartAfterSetup())
        XCTAssertFalse(TestHarnessFixtures.agy.requiresHostRestartAfterSetup())
        XCTAssertFalse(TestHarnessFixtures.pi.requiresHostRestartAfterSetup())

        let customCatalog = HarnessCatalog(definitions: [
            HarnessDefinition(
                id: customRestart,
                displayName: "Custom GUI",
                shortLabel: "GUI",
                setupHint: "重启 Custom GUI 后生效。",
                launch: nil
            ),
            HarnessDefinition(
                id: customImmediate,
                displayName: "Custom CLI",
                shortLabel: "CLI",
                setupHint: nil,
                launch: nil
            )
        ])

        XCTAssertTrue(customRestart.requiresHostRestartAfterSetup(in: customCatalog))
        XCTAssertFalse(customImmediate.requiresHostRestartAfterSetup(in: customCatalog))
        XCTAssertEqual(customCatalog[customRestart]?.requiresHostRestartAfterSetup, true)
        XCTAssertEqual(customCatalog[customImmediate]?.requiresHostRestartAfterSetup, false)
    }

    func testColdStartEmptyStateAndDashboardBannerModeAvoidDuplicateBannersWithSpec10() throws {
        let dshDesktop = TestHarnessFixtures.dshDesktop

        let coldStartReport = makeReport(harnesses: [
            makeInspection(harness: TestHarnessFixtures.claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .notInstalled),
            makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: true, defaultSelected: true, status: .notInstalled)
        ])
        let coldStartProjection = HarnessOnboardingProjection.build(
            report: coldStartReport,
            pendingRestartHarnesses: [],
            sessions: [],
            isMonitorConnected: true
        )
        let emptyCTA = ColdStartEmptyStatePresentation.make(from: coldStartProjection)
        XCTAssertEqual(emptyCTA.primaryButtonTitle, "接入 Agent…")
        XCTAssertEqual(emptyCTA.primaryButtonTarget, .harnesses)
        XCTAssertTrue(emptyCTA.subtitle.contains("0/2"))

        XCTAssertEqual(
            DashboardOnboardingBannerMode.resolve(
                projection: coldStartProjection,
                hasActiveSessions: false,
                showsEmptyState: true,
                isExternalQuickStartCardPresented: false,
                isPromptDismissed: false
            ),
            .integratedInEmptyState,
            "Empty state must integrate onboarding CTA instead of stacking a second banner"
        )

        let t3Session = DeckSession(
            sessionId: "claude:t3-live",
            harness: TestHarnessFixtures.claude,
            state: .working,
            title: "T3 Active Session",
            project: DeckProject(path: "/tmp/alpha"),
            updatedAt: "2026-12-29T07:00:00.000Z",
            host: .t3(T3ThreadIdentity(threadId: "t3-1", workspaceRoot: "/tmp/alpha"))
        )
        let mixedT3Projection = HarnessOnboardingProjection.build(
            report: coldStartReport,
            pendingRestartHarnesses: [],
            sessions: [t3Session],
            isMonitorConnected: true
        )
        XCTAssertEqual(
            DashboardOnboardingBannerMode.resolve(
                projection: mixedT3Projection,
                hasActiveSessions: true,
                showsEmptyState: false,
                isExternalQuickStartCardPresented: false,
                isPromptDismissed: false
            ),
            .lightweightPrompt
        )
        XCTAssertEqual(
            DashboardOnboardingBannerMode.resolve(
                projection: mixedT3Projection,
                hasActiveSessions: true,
                showsEmptyState: false,
                isExternalQuickStartCardPresented: true,
                isPromptDismissed: false
            ),
            .none,
            "Must never stack duplicate banner when #10 inline Quick Start card is mounted"
        )
        XCTAssertEqual(
            DashboardOnboardingBannerMode.resolve(
                projection: mixedT3Projection,
                hasActiveSessions: true,
                showsEmptyState: false,
                isExternalQuickStartCardPresented: false,
                isPromptDismissed: true
            ),
            .none
        )

        let prompt = try XCTUnwrap(DashboardOnboardingPromptPresentation.make(from: mixedT3Projection))
        XCTAssertTrue(prompt.title.contains("0/2"))
        XCTAssertTrue(prompt.subtitle.contains("T3"))
        XCTAssertEqual(prompt.actionTitle, "接入 Agent…")
        XCTAssertEqual(prompt.actionTarget, .harnesses)

        let installedReport = makeReport(harnesses: [
            makeInspection(harness: TestHarnessFixtures.claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .installed),
            makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: true, defaultSelected: true, status: .installed)
        ])
        let pendingRestartProjection = HarnessOnboardingProjection.build(
            report: installedReport,
            pendingRestartHarnesses: [dshDesktop],
            sessions: [t3Session],
            isMonitorConnected: true
        )
        let restartPrompt = try XCTUnwrap(DashboardOnboardingPromptPresentation.make(from: pendingRestartProjection))
        XCTAssertTrue(restartPrompt.title.contains("DSH Desktop"))
        XCTAssertEqual(restartPrompt.actionTarget, .harnesses)

        let allClearProjection = HarnessOnboardingProjection.build(
            report: installedReport,
            pendingRestartHarnesses: [],
            sessions: [t3Session],
            isMonitorConnected: true
        )
        XCTAssertNil(DashboardOnboardingPromptPresentation.make(from: allClearProjection))
        XCTAssertEqual(
            DashboardOnboardingBannerMode.resolve(
                projection: allClearProjection,
                hasActiveSessions: true,
                showsEmptyState: false,
                isExternalQuickStartCardPresented: false,
                isPromptDismissed: false
            ),
            .none
        )
    }

    func testHarnessRowPresentationEnforcesSinglePrimaryHierarchyDetectionClarityAndRestartHeartbeat() throws {
        let dshDesktop = TestHarnessFixtures.dshDesktop
        let catalog = HarnessCatalog.bundledDefault

        let configDirOnly = makeInspection(harness: TestHarnessFixtures.codex, executablePath: nil, hasConfigDir: true, defaultSelected: false, status: .notInstalled)
        let notInstalled = makeInspection(harness: TestHarnessFixtures.agy, executablePath: nil, hasConfigDir: false, defaultSelected: false, status: .notInstalled)
        let outdatedCLI = makeInspection(harness: TestHarnessFixtures.claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .outdated)
        let desktopMissing = makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: false, defaultSelected: false, status: .notInstalled)
        let desktopInstalled = makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: true, defaultSelected: true, status: .installed)

        let projectionBeforeHeartbeat = HarnessOnboardingProjection.build(
            report: makeReport(harnesses: [outdatedCLI, configDirOnly, notInstalled, desktopInstalled]),
            pendingRestartHarnesses: [dshDesktop],
            sessions: [
                DeckSession(
                    sessionId: "claude:1",
                    harness: TestHarnessFixtures.claude,
                    state: .working,
                    title: "Claude Session",
                    project: DeckProject(path: "/tmp/alpha"),
                    updatedAt: "2026-12-29T07:00:00.000Z",
                    host: .statusOnly(kind: .unknownTerminal, terminalName: "Terminal")
                )
            ],
            isMonitorConnected: true,
            harnessCatalog: catalog
        )

        let codexRow = HarnessRowPresentation.make(
            inspection: configDirOnly,
            liveStatus: projectionBeforeHeartbeat.status(for: TestHarnessFixtures.codex),
            catalog: catalog
        )
        let agyRow = HarnessRowPresentation.make(
            inspection: notInstalled,
            liveStatus: projectionBeforeHeartbeat.status(for: TestHarnessFixtures.agy),
            catalog: catalog
        )
        let claudeRow = HarnessRowPresentation.make(
            inspection: outdatedCLI,
            liveStatus: projectionBeforeHeartbeat.status(for: TestHarnessFixtures.claude),
            catalog: catalog
        )
        let desktopPendingRow = HarnessRowPresentation.make(
            inspection: desktopInstalled,
            liveStatus: projectionBeforeHeartbeat.status(for: dshDesktop),
            catalog: catalog
        )
        let desktopMissingNote = HarnessRowPresentation.detectionNote(for: desktopMissing.detectionState, inspectionStatus: desktopMissing.status)

        XCTAssertFalse(codexRow.usesProminentButtonStyle)
        XCTAssertFalse(agyRow.usesProminentButtonStyle)
        XCTAssertFalse(claudeRow.usesProminentButtonStyle)
        XCTAssertEqual(codexRow.primaryActionTitle, "接入")
        XCTAssertEqual(claudeRow.primaryActionTitle, "更新")
        XCTAssertNil(desktopPendingRow.primaryActionTitle)

        XCTAssertTrue(try XCTUnwrap(codexRow.detectionMessage).contains("本地配置目录"))
        XCTAssertTrue(try XCTUnwrap(agyRow.detectionMessage).contains("未检测到本机安装"))
        XCTAssertNotEqual(codexRow.detectionMessage, agyRow.detectionMessage)
        XCTAssertTrue(try XCTUnwrap(desktopMissingNote).contains("桌面端"))
        XCTAssertNil(claudeRow.detectionMessage)

        XCTAssertTrue(desktopPendingRow.showsPersistentRestartReminder)
        XCTAssertEqual(desktopPendingRow.restartReminderTitle, "需重启对应 Host 后生效")
        XCTAssertNil(desktopPendingRow.liveHeartbeatBadgeTitle)
        XCTAssertEqual(claudeRow.liveHeartbeatBadgeTitle, "已连通 · 1 个活跃会话")

        let summaryBefore = LiveMonitorSourcesSummary.make(from: projectionBeforeHeartbeat)
        XCTAssertTrue(summaryBefore.isConnected)
        XCTAssertEqual(summaryBefore.sources.map(\.harness), [TestHarnessFixtures.claude])
        XCTAssertEqual(summaryBefore.sources.map(\.sessionCount), [1])
        XCTAssertTrue(summaryBefore.headline.contains("1 个活跃会话"))

        let projectionAfterHeartbeat = HarnessOnboardingProjection.build(
            report: makeReport(harnesses: [outdatedCLI, configDirOnly, notInstalled, desktopInstalled]),
            pendingRestartHarnesses: [],
            sessions: [
                DeckSession(
                    sessionId: "dsh-desktop:1",
                    harness: dshDesktop,
                    state: .working,
                    title: "DSH Live",
                    project: DeckProject(path: "/tmp/alpha"),
                    updatedAt: "2026-12-29T07:10:00.000Z",
                    host: .statusOnly(kind: .unknownTerminal, terminalName: "DSH Desktop")
                )
            ],
            isMonitorConnected: true,
            harnessCatalog: catalog
        )
        let desktopConnectedRow = HarnessRowPresentation.make(
            inspection: desktopInstalled,
            liveStatus: projectionAfterHeartbeat.status(for: dshDesktop),
            catalog: catalog
        )
        XCTAssertFalse(desktopConnectedRow.showsPersistentRestartReminder)
        XCTAssertEqual(desktopConnectedRow.liveHeartbeatBadgeTitle, "已连通 · 1 个活跃会话")
    }

    func testUnknownOperationCannotBeConfirmed() {
        let plan = HarnessOperationPlan(
            operation: "unexpected",
            homeDir: "/tmp",
            repoDir: "/tmp",
            backupDir: "/tmp/backup",
            files: [],
            hasChanges: true,
            needsBackup: false,
            hasConflicts: false,
            hasErrors: false
        )
        XCTAssertFalse(HarnessPreviewConfirmation(plan: plan, targetHarnesses: [TestHarnessFixtures.claude]).canConfirm)
    }

    // MARK: - Helpers

    private func makeReport(harnesses: [HarnessInspection]) -> HarnessEnvironmentReport {
        HarnessEnvironmentReport(
            repo: HarnessEnvironmentReport.RepoStatus(
                status: "ready",
                repoDir: "/Users/test/.agent-monitor/runtime",
                hasNodeModules: true,
                hasValidators: true
            ),
            nodePath: "/usr/local/bin/node",
            bunPath: nil,
            runtime: "node",
            sync: false,
            harnesses: harnesses
        )
    }

    private func makeInspection(
        harness: DeckHarness,
        executablePath: String?,
        usesCLI: Bool? = true,
        hasConfigDir: Bool,
        defaultSelected: Bool,
        status: HarnessHealthStatus
    ) -> HarnessInspection {
        let path = "/Users/test/.\(harness.rawValue)/config.json"
        return HarnessInspection(
            harness: harness,
            executablePath: executablePath,
            usesCLI: usesCLI,
            configDirs: [HarnessConfigDirState(path: "/Users/test/.\(harness.rawValue)", exists: hasConfigDir)],
            hasConfigDir: hasConfigDir,
            defaultSelected: defaultSelected,
            status: status,
            hasManagedConfig: status == .installed,
            files: [
                HarnessFileInspection(
                    role: "config",
                    path: path,
                    exists: status == .installed || hasConfigDir,
                    status: status,
                    hasManagedConfig: status == .installed,
                    reason: nil,
                    manualGuidance: nil
                )
            ],
            conflicts: [],
            invalidFiles: [],
            manualGuidance: []
        )
    }
}
