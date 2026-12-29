import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import Combine
import Foundation
import SwiftUI
import XCTest

final class ColdStartOnboardingTests: XCTestCase {
    // MARK: - Slice 1: Domain Restart-After-Setup Metadata

    func testHarnessRestartAfterSetupMetadataMatchesCatalogAndOverrides() throws {
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh"))
        let dshDesktop = try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop"))
        let customRestart = try XCTUnwrap(DeckHarness(rawValue: "custom-gui"))
        let customImmediate = try XCTUnwrap(DeckHarness(rawValue: "custom-cli"))

        XCTAssertTrue(dsh.requiresHostRestartAfterSetup())
        XCTAssertTrue(dshDesktop.requiresHostRestartAfterSetup())
        XCTAssertFalse(DeckHarness.claude.requiresHostRestartAfterSetup())
        XCTAssertFalse(DeckHarness.codex.requiresHostRestartAfterSetup())
        XCTAssertFalse(DeckHarness.agy.requiresHostRestartAfterSetup())
        XCTAssertFalse(DeckHarness.pi.requiresHostRestartAfterSetup())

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

    // MARK: - Slice 2: Shared Cold-Start & T3 Mixed Projection + Preview Gate + Restart Heartbeat

    @MainActor
    func testColdStartEmptyStateProjectionClassifiesDetectionStatesAndUnconfiguredCounts() async throws {
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh"))
        let dshDesktop = try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop"))

        let stub = StubSetupService(initialHarnesses: [
            makeInspection(harness: .claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .notInstalled),
            makeInspection(harness: .codex, executablePath: nil, hasConfigDir: true, defaultSelected: false, status: .notInstalled),
            makeInspection(harness: .agy, executablePath: nil, hasConfigDir: false, defaultSelected: false, status: .notInstalled),
            makeInspection(harness: dsh, executablePath: nil, hasConfigDir: false, defaultSelected: false, status: .notInstalled),
            makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: true, defaultSelected: true, status: .notInstalled)
        ])
        let store = makeStore()
        let onboarding = HarnessOnboardingController(service: stub)
        store.attachHarnessOnboarding(onboarding)

        await onboarding.refresh()

        let projection = store.onboardingSlice.projection
        XCTAssertEqual(projection, onboarding.projection)
        XCTAssertTrue(projection.hasInspectionReport)
        XCTAssertFalse(projection.hasActiveSessions)
        XCTAssertFalse(projection.hasActiveT3Sessions)
        XCTAssertEqual(projection.detectedCount, 3)
        XCTAssertEqual(projection.installedDetectedCount, 0)
        XCTAssertEqual(projection.detectedOnboardingRatioText, "0/3")
        XCTAssertEqual(projection.unconfiguredHarnesses.map(\.harness), [.claude, .codex, dshDesktop])
        XCTAssertTrue(projection.hasUnconfiguredLocalHarnesses)
        XCTAssertFalse(projection.hasPendingHostRestarts)
        XCTAssertTrue(projection.prefersHarnessOnboardingEmptyCTA)

        // Detection state distinction: CLI present vs config-dir-only without CLI vs not installed vs desktop config
        XCTAssertEqual(projection.status(for: .claude)?.detectionState, .cliAvailable)
        XCTAssertEqual(projection.status(for: .codex)?.detectionState, .configDirOnlyWithoutCLI)
        XCTAssertEqual(projection.status(for: .agy)?.detectionState, .notDetected)
        XCTAssertEqual(projection.status(for: dshDesktop)?.detectionState, .desktopConfigDetected)

        // Desktop app without local config dir is distinguished from CLI notDetected
        stub.setHarnesses([
            makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: false, defaultSelected: false, status: .notInstalled)
        ])
        await onboarding.refresh()
        XCTAssertEqual(store.onboardingSlice.projection.status(for: dshDesktop)?.detectionState, .desktopNotDetected)
        XCTAssertEqual(store.onboardingSlice.projection.detectedCount, 0)
    }

    @MainActor
    func testActiveT3SessionsStillExposeUnconfiguredLocalHarnessesAndLiveSourceCounts() async throws {
        let dshDesktop = try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop"))
        let stub = StubSetupService(initialHarnesses: [
            makeInspection(harness: .claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .notInstalled),
            makeInspection(harness: .codex, executablePath: nil, hasConfigDir: true, defaultSelected: false, status: .notInstalled),
            makeInspection(harness: .agy, executablePath: nil, hasConfigDir: false, defaultSelected: false, status: .notInstalled),
            makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: true, defaultSelected: true, status: .notInstalled)
        ])

        let t3Resolver = StaticHostResolver(hostBySessionID: [
            "claude:t3-1": .t3(T3ThreadIdentity(threadId: "thread-1", workspaceRoot: "/tmp/alpha")),
            "codex:t3-2": .t3(T3ThreadIdentity(threadId: "thread-2", workspaceRoot: "/tmp/alpha"))
        ])
        let store = makeStore(hostResolver: t3Resolver)
        let onboarding = HarnessOnboardingController(service: stub)
        store.attachHarnessOnboarding(onboarding)

        await onboarding.refresh()
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T07:00:00.000Z",
            sessions: [
                TestSupport.aggregate(id: "claude:t3-1", harness: .claude, state: .working, cwd: "/tmp/alpha", title: "T3 Claude"),
                TestSupport.aggregate(id: "codex:t3-2", harness: .codex, state: .waitingInput, cwd: "/tmp/alpha", title: "T3 Codex")
            ]
        ))

        let projection = store.onboardingSlice.projection
        XCTAssertTrue(projection.hasActiveSessions)
        XCTAssertTrue(projection.hasActiveT3Sessions)
        XCTAssertEqual(projection.totalActiveSessionCount, 2)
        XCTAssertEqual(projection.activeCountsByHarness, [.claude: 1, .codex: 1])
        XCTAssertEqual(projection.activeSources.map(\.harness), [.claude, .codex])
        XCTAssertEqual(projection.activeSources.map(\.sessionCount), [1, 1])

        // Even with live T3 sessions, local unconfigured harnesses (0/3) remain accurately surfaced
        XCTAssertEqual(projection.detectedCount, 3)
        XCTAssertEqual(projection.installedDetectedCount, 0)
        XCTAssertEqual(projection.detectedOnboardingRatioText, "0/3")
        XCTAssertEqual(projection.unconfiguredHarnesses.map(\.harness), [.claude, .codex, dshDesktop])
        XCTAssertTrue(projection.needsOnboardingAttention)

        // Rapid state ticks on the exact same sessions must not cause redundant onboardingSlice invalidations
        var sliceEmissions = 0
        let cancellable = store.onboardingSlice.objectWillChange.sink { _ in sliceEmissions += 1 }
        defer { cancellable.cancel() }

        for tick in 1...4 {
            store.ingestSnapshot(MonitorSnapshot(
                capturedAt: "2026-12-29T07:0\(tick):00.000Z",
                sessions: [
                    TestSupport.aggregate(
                        id: "claude:t3-1",
                        harness: .claude,
                        state: tick % 2 == 0 ? .waitingInput : .working,
                        cwd: "/tmp/alpha",
                        title: "T3 Claude",
                        updatedAt: "2026-12-29T07:0\(tick):00.000Z"
                    ),
                    TestSupport.aggregate(
                        id: "codex:t3-2",
                        harness: .codex,
                        state: .working,
                        cwd: "/tmp/alpha",
                        title: "T3 Codex",
                        updatedAt: "2026-12-29T07:0\(tick):00.000Z"
                    )
                ]
            ))
        }
        XCTAssertEqual(sliceEmissions, 0, "State-only monitor ticks must not emit redundant onboardingSlice changes")
    }

    @MainActor
    func testPreviewConfirmationGateCancelsWithoutWritingAndConfirmsForBatchAndSingleRow() async throws {
        let dshDesktop = try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop"))
        let stub = StubSetupService(initialHarnesses: [
            makeInspection(harness: .claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .notInstalled),
            makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: true, defaultSelected: true, status: .notInstalled)
        ])
        let onboarding = HarnessOnboardingController(service: stub)
        await onboarding.refresh()

        // 1. Batch confirmation: preview populates planned files, read-only boundary & backup dir without writing
        await onboarding.previewSetup()
        let batchConfirmation = try XCTUnwrap(onboarding.activePreviewConfirmation)
        XCTAssertEqual(stub.planSetupCalls.count, 1)
        XCTAssertEqual(stub.applySetupCalls.count, 0, "Requesting batch confirmation must never write before confirm")
        XCTAssertFalse(batchConfirmation.isUninstall)
        XCTAssertEqual(batchConfirmation.backupDirectory, "/Users/test/.agent-monitor/backups/2026-12-29")
        XCTAssertTrue(batchConfirmation.readOnlyBoundaryNote.contains("只读"))
        XCTAssertEqual(batchConfirmation.changingFiles.map(\.harness), [.claude, dshDesktop])
        XCTAssertEqual(batchConfirmation.restartRequiredHarnesses, [dshDesktop])
        XCTAssertTrue(batchConfirmation.canConfirm)

        // Cancel writes nothing
        onboarding.dismissPreview()
        XCTAssertNil(onboarding.activePreviewConfirmation)
        XCTAssertNil(onboarding.activePreviewPlan)
        XCTAssertEqual(stub.applySetupCalls.count, 0)
        XCTAssertEqual(onboarding.installedCount, 0)

        // 2. Single-row confirmation: preview -> cancel writes nothing -> re-preview -> confirm writes only target
        await onboarding.previewSetup(for: [.claude])
        let singleConfirmation = try XCTUnwrap(onboarding.activePreviewConfirmation)
        XCTAssertEqual(singleConfirmation.targetHarnesses, [.claude])
        XCTAssertEqual(onboarding.activePreviewHarnesses, singleConfirmation.targetHarnesses)
        XCTAssertEqual(onboarding.activePreviewPlan, singleConfirmation.plan)
        XCTAssertEqual(singleConfirmation.changingFiles.map(\.harness), [.claude])
        XCTAssertTrue(singleConfirmation.restartRequiredHarnesses.isEmpty)
        XCTAssertEqual(stub.applySetupCalls.count, 0)

        onboarding.dismissPreview()
        XCTAssertTrue(onboarding.activePreviewHarnesses.isEmpty)
        XCTAssertNil(onboarding.activePreviewPlan)
        XCTAssertEqual(stub.applySetupCalls.count, 0)

        await onboarding.previewSetup(for: [.claude])
        let didApplySingle = await onboarding.confirmActivePreview()
        XCTAssertTrue(didApplySingle)
        XCTAssertEqual(stub.applySetupCalls, [[.claude]])
        XCTAssertNil(onboarding.activePreviewConfirmation)
        XCTAssertEqual(onboarding.installedCount, 1)
        XCTAssertTrue(onboarding.pendingRestartHarnesses.isEmpty, "Claude setup must not add a Host restart requirement")

        // 3. Batch confirm writes remaining targets
        await onboarding.previewSetup()
        let didApplyBatch = await onboarding.confirmActivePreview()
        XCTAssertTrue(didApplyBatch)
        XCTAssertEqual(stub.applySetupCalls.count, 2)
        XCTAssertEqual(onboarding.installedCount, 2)
        XCTAssertEqual(onboarding.pendingRestartHarnesses, [dshDesktop])
    }

    @MainActor
    func testPendingHostRestartPersistsAcrossRefreshAndAutoClearsOnFirstLiveHeartbeat() async throws {
        let dsh = try XCTUnwrap(DeckHarness(rawValue: "dsh"))
        let dshDesktop = try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop"))
        let stub = StubSetupService(initialHarnesses: [
            makeInspection(harness: .claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .notInstalled),
            makeInspection(harness: dsh, executablePath: "/usr/local/bin/dsh", hasConfigDir: true, defaultSelected: true, status: .notInstalled),
            makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: true, defaultSelected: true, status: .notInstalled)
        ])

        let store = makeStore()
        let onboarding = HarnessOnboardingController(service: stub)
        store.attachHarnessOnboarding(onboarding)
        await onboarding.refresh()

        // Confirm setup for all three -> only DSH Web & DSH Desktop enter persistent pendingRestartHarnesses
        await onboarding.previewSetup()
        let applied = await onboarding.confirmActivePreview()
        XCTAssertTrue(applied)
        XCTAssertEqual(onboarding.pendingRestartHarnesses, [dsh, dshDesktop])
        XCTAssertEqual(store.onboardingSlice.projection.pendingRestartHarnesses.map(\.harness), [dsh, dshDesktop])
        XCTAssertTrue(store.onboardingSlice.projection.status(for: dshDesktop)?.isPendingHostRestart == true)
        XCTAssertFalse(store.onboardingSlice.projection.status(for: .claude)?.isPendingHostRestart == true)

        // Subsequent inspection refresh preserves restart-pending reminders until heartbeat arrives
        await onboarding.refresh()
        XCTAssertEqual(store.onboardingSlice.projection.pendingRestartHarnesses.map(\.harness), [dsh, dshDesktop])

        // A stale session must NOT falsely clear pending host restart
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T07:05:00.000Z",
            sessions: [
                TestSupport.aggregate(id: "dsh-desktop:old", harness: dshDesktop, state: .stale, cwd: "/tmp/alpha", title: "Old Stale", updatedAt: Date().addingTimeInterval(2).ISO8601Format())
            ]
        ))
        XCTAssertEqual(store.onboardingSlice.projection.pendingRestartHarnesses.map(\.harness), [dsh, dshDesktop])

        // First live active heartbeat from DSH Desktop auto-clears its pending restart and marks connected
        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T07:06:00.000Z",
            sessions: [
                TestSupport.aggregate(id: "dsh-desktop:live-1", harness: dshDesktop, state: .working, cwd: "/tmp/alpha", title: "Live DSH Desktop", updatedAt: Date().addingTimeInterval(2).ISO8601Format())
            ]
        ))
        let afterHeartbeat = store.onboardingSlice.projection
        XCTAssertEqual(afterHeartbeat.pendingRestartHarnesses.map(\.harness), [dsh])
        let desktopStatus = try XCTUnwrap(afterHeartbeat.status(for: dshDesktop))
        XCTAssertFalse(desktopStatus.isPendingHostRestart)
        XCTAssertTrue(desktopStatus.hasLiveHeartbeat)
        XCTAssertEqual(desktopStatus.activeSessionCount, 1)

        // Uninstalling DSH Web clears its pending restart reminder too
        await onboarding.previewUninstall(for: [dsh])
        let uninstalled = await onboarding.confirmActivePreview()
        XCTAssertTrue(uninstalled)
        XCTAssertTrue(store.onboardingSlice.projection.pendingRestartHarnesses.isEmpty)
    }

    // MARK: - Slice 3: Cold-Start CTA Unification, #10 Banner Seam, Row Copy & Offscreen View Contracts

    func testColdStartEmptyStateAndDashboardBannerModeAvoidDuplicateBannersWithSpec10() throws {
        let dshDesktop = try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop"))

        // 1. Cold-start empty state with unconfigured local harnesses -> unified "接入 Agent…" CTA & integrated banner
        let coldStartReport = makeReport(harnesses: [
            makeInspection(harness: .claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .notInstalled),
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

        // 2. Active T3 sessions + unconfigured local harnesses -> lightweight prompt when #10 is absent, suppressed when #10 is mounted
        let t3Session = DeckSession(
            sessionId: "claude:t3-live",
            harness: .claude,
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

        // 3. All detected harnesses installed & pending restart -> restart prompt; once heartbeat arrives -> .none
        let installedReport = makeReport(harnesses: [
            makeInspection(harness: .claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .installed),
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
        let dshDesktop = try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop"))
        let catalog = HarnessCatalog.bundledDefault

        let configDirOnly = makeInspection(harness: .codex, executablePath: nil, hasConfigDir: true, defaultSelected: false, status: .notInstalled)
        let notInstalled = makeInspection(harness: .agy, executablePath: nil, hasConfigDir: false, defaultSelected: false, status: .notInstalled)
        let outdatedCLI = makeInspection(harness: .claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .outdated)
        let desktopMissing = makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: false, defaultSelected: false, status: .notInstalled)
        let desktopInstalled = makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: true, defaultSelected: true, status: .installed)

        let projectionBeforeHeartbeat = HarnessOnboardingProjection.build(
            report: makeReport(harnesses: [outdatedCLI, configDirOnly, notInstalled, desktopInstalled]),
            pendingRestartHarnesses: [dshDesktop],
            sessions: [
                DeckSession(
                    sessionId: "claude:1",
                    harness: .claude,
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
            liveStatus: projectionBeforeHeartbeat.status(for: .codex),
            catalog: catalog
        )
        let agyRow = HarnessRowPresentation.make(
            inspection: notInstalled,
            liveStatus: projectionBeforeHeartbeat.status(for: .agy),
            catalog: catalog
        )
        let claudeRow = HarnessRowPresentation.make(
            inspection: outdatedCLI,
            liveStatus: projectionBeforeHeartbeat.status(for: .claude),
            catalog: catalog
        )
        let desktopPendingRow = HarnessRowPresentation.make(
            inspection: desktopInstalled,
            liveStatus: projectionBeforeHeartbeat.status(for: dshDesktop),
            catalog: catalog
        )
        let desktopMissingNote = HarnessRowPresentation.detectionNote(for: desktopMissing.detectionState, inspectionStatus: desktopMissing.status)

        // Single-primary-button hierarchy: NO row-level action may use solid blue prominent style
        XCTAssertFalse(codexRow.usesProminentButtonStyle)
        XCTAssertFalse(agyRow.usesProminentButtonStyle)
        XCTAssertFalse(claudeRow.usesProminentButtonStyle)
        XCTAssertEqual(codexRow.primaryActionTitle, "接入")
        XCTAssertEqual(claudeRow.primaryActionTitle, "更新")
        XCTAssertNil(desktopPendingRow.primaryActionTitle)

        // Clear distinction between config-dir-only without CLI vs completely not installed vs desktop missing
        XCTAssertTrue(try XCTUnwrap(codexRow.detectionMessage).contains("本地配置目录"))
        XCTAssertTrue(try XCTUnwrap(agyRow.detectionMessage).contains("未检测到本机安装"))
        XCTAssertNotEqual(codexRow.detectionMessage, agyRow.detectionMessage)
        XCTAssertTrue(try XCTUnwrap(desktopMissingNote).contains("桌面端"))
        XCTAssertNil(claudeRow.detectionMessage)

        // Persistent restart reminder shown before heartbeat, cleared and replaced with connected count after heartbeat
        XCTAssertTrue(desktopPendingRow.showsPersistentRestartReminder)
        XCTAssertEqual(desktopPendingRow.restartReminderTitle, "需重启对应 Host 后生效")
        XCTAssertNil(desktopPendingRow.liveHeartbeatBadgeTitle)
        XCTAssertEqual(claudeRow.liveHeartbeatBadgeTitle, "已连通 · 1 个活跃会话")

        let summaryBefore = LiveMonitorSourcesSummary.make(from: projectionBeforeHeartbeat)
        XCTAssertTrue(summaryBefore.isConnected)
        XCTAssertEqual(summaryBefore.sources.map(\.harness), [.claude])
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

    @MainActor
    func testOffscreenColdStartDashboardHarnessesPaneAndPreviewSheetRenderCleanly() async throws {
        let dshDesktop = try XCTUnwrap(DeckHarness(rawValue: "dsh-desktop"))
        let stub = StubSetupService(initialHarnesses: [
            makeInspection(harness: .claude, executablePath: "/usr/local/bin/claude", hasConfigDir: true, defaultSelected: true, status: .notInstalled),
            makeInspection(harness: .codex, executablePath: nil, hasConfigDir: true, defaultSelected: false, status: .notInstalled),
            makeInspection(harness: dshDesktop, executablePath: nil, usesCLI: false, hasConfigDir: true, defaultSelected: true, status: .notInstalled)
        ])
        let store = makeStore()
        let onboarding = HarnessOnboardingController(service: stub)
        store.attachHarnessOnboarding(onboarding)
        await onboarding.refresh()

        let ui = DeckViewState()
        let navigation = SettingsNavigationState()

        // 1. DashboardView in empty state & with active T3 session (both with/without #10 suppression)
        let dashHost = ColdStartOffscreenHost(rootView: DashboardView(
            store: store,
            ui: ui,
            editCommands: {},
            openHarnessesSettings: {}
        ))
        defer { dashHost.teardown() }
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:00:00.000Z", sessions: []))
        dashHost.pumpLayout()

        store.ingestSnapshot(MonitorSnapshot(
            capturedAt: "2026-12-29T07:01:00.000Z",
            sessions: [
                TestSupport.aggregate(id: "claude:live-1", harness: .claude, state: .working, cwd: "/tmp/alpha", title: "Live Session")
            ]
        ))
        dashHost.pumpLayout()

        let suppressedDashHost = ColdStartOffscreenHost(rootView: DashboardView(
            store: store,
            ui: ui,
            editCommands: {},
            openHarnessesSettings: {},
            isExternalOnboardingCardPresented: true
        ))
        defer { suppressedDashHost.teardown() }
        suppressedDashHost.pumpLayout()

        // 2. SettingsHarnessesPane with live sessions & persistent restart reminder
        await onboarding.previewSetup(for: [dshDesktop])
        let confirmation = try XCTUnwrap(onboarding.activePreviewConfirmation)
        let previewSheetHost = ColdStartOffscreenHost(rootView: HarnessSetupPreviewSheet(
            confirmation: confirmation,
            catalog: onboarding.harnessCatalog,
            isBusy: false,
            errorMessage: nil,
            onCancel: {},
            onConfirm: {}
        ))
        defer { previewSheetHost.teardown() }
        previewSheetHost.pumpLayout()

        let didApply = await onboarding.confirmActivePreview()
        XCTAssertTrue(didApply)

        let harnessesPaneHost = ColdStartOffscreenHost(rootView: SettingsHarnessesPane(
            store: store,
            navigation: navigation,
            harnessOnboarding: onboarding
        ))
        defer { harnessesPaneHost.teardown() }
        harnessesPaneHost.pumpLayout()

        // 3. MenuBarPopoverView empty state shares the same onboarding projection
        store.ingestSnapshot(MonitorSnapshot(capturedAt: "2026-12-29T07:02:00.000Z", sessions: []))
        let popoverInteraction = PopoverInteractionModel()
        store.registerSurface(popoverInteraction)
        let popoverHost = ColdStartOffscreenHost(
            rootView: MenuBarPopoverView(
                store: store,
                visibility: DeckWindowVisibility(isVisible: true),
                permissions: DeckPermissionsMonitor(
                    initialSnapshot: DeckPermissionSnapshot(accessibility: .granted, notifications: .granted),
                    signingStatus: .adHoc
                ),
                interaction: popoverInteraction,
                updater: AppUpdater.live(onTerminateForInstall: {}),
                onOpenDashboard: {},
                onInspectSession: { _ in },
                onPrepareCommand: { _, _ in },
                onOpenSettings: { _, _ in },
                onOpenLighting: { _ in },
                onDismissIfUnpinned: {},
                onQuit: {}
            ),
            size: NSSize(width: 376, height: 420)
        )
        defer { popoverHost.teardown() }
        popoverHost.pumpLayout()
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

    @MainActor
    private func makeStore(hostResolver: any SessionHostResolving = PassthroughHostResolver()) -> DeckStore {
        DeckStore(
            monitor: NoopAgentMonitorStream(),
            t3Host: .noop(),
            persistence: InMemoryPreferenceStore(initial: DeckPreferences(projects: [])),
            defaultProject: nil,
            hostResolver: hostResolver,
            hostRouter: NoopHostRouter(),
            readStateStore: InMemorySessionReadStateStore()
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

final class StaticHostResolver: SessionHostResolving, @unchecked Sendable {
    let hostBySessionID: [String: DeckHost]

    init(hostBySessionID: [String: DeckHost]) {
        self.hostBySessionID = hostBySessionID
    }

    func resolveHosts(for snapshot: MonitorSnapshot, t3Enabled: Bool) -> ResolvedSnapshotHosts {
        var resolved: [String: DeckHost] = [:]
        for session in snapshot.sessions {
            if let host = hostBySessionID[session.sessionId] {
                resolved[session.sessionId] = host
            }
        }
        return ResolvedSnapshotHosts(hostsBySessionID: resolved)
    }
}

final class StubSetupService: AgentMonitorSetupServing, @unchecked Sendable {
    private let lock = NSLock()
    private var harnesses: [HarnessInspection]
    private var _planSetupCalls: [[DeckHarness]] = []
    private var _applySetupCalls: [[DeckHarness]] = []
    private var _planUninstallCalls: [[DeckHarness]] = []
    private var _applyUninstallCalls: [[DeckHarness]] = []
    let backupDir = "/Users/test/.agent-monitor/backups/2026-12-29"

    var planSetupCalls: [[DeckHarness]] { lock.withLock { _planSetupCalls } }
    var applySetupCalls: [[DeckHarness]] { lock.withLock { _applySetupCalls } }
    var planUninstallCalls: [[DeckHarness]] { lock.withLock { _planUninstallCalls } }
    var applyUninstallCalls: [[DeckHarness]] { lock.withLock { _applyUninstallCalls } }

    init(initialHarnesses: [HarnessInspection]) {
        self.harnesses = initialHarnesses
    }

    func setHarnesses(_ updated: [HarnessInspection]) {
        lock.withLock { harnesses = updated }
    }

    func inspect(harnesses requested: [DeckHarness]) async throws -> HarnessEnvironmentReport {
        lock.withLock {
            let filtered = requested.isEmpty ? harnesses : harnesses.filter { requested.contains($0.harness) }
            return makeReport(harnesses: filtered)
        }
    }

    func planSetup(harnesses requested: [DeckHarness], sync: Bool) async throws -> HarnessOperationPlan {
        lock.withLock {
            _planSetupCalls.append(requested)
            return buildSetupPlanLocked(harnesses: requested)
        }
    }

    private func buildSetupPlanLocked(harnesses requested: [DeckHarness]) -> HarnessOperationPlan {
        let targets = requested.isEmpty ? harnesses : harnesses.filter { requested.contains($0.harness) }
        let files: [HarnessPlannedFile] = targets.map { item in
            let path = item.files.first?.path ?? "/Users/test/.\(item.harness.rawValue)/config.json"
            let action: HarnessFileAction = item.status == .installed ? .noop : (item.hasConfigDir ? .update : .create)
            return HarnessPlannedFile(
                harness: item.harness,
                role: "config",
                path: path,
                exists: item.hasConfigDir,
                action: action,
                status: action == .noop ? "installed" : "planned",
                summary: action == .noop ? "已是最新" : "写入只读 Hook",
                content: action == .noop ? nil : "{\"agentMonitor\": true}",
                reason: nil,
                manualGuidance: nil
            )
        }
        let hasChanges = files.contains { $0.action == .create || $0.action == .update }
        let needsBackup = files.contains { $0.action == .update && $0.exists }
        return HarnessOperationPlan(
            operation: "setup",
            homeDir: "/Users/test",
            repoDir: "/Users/test/.agent-monitor/runtime",
            backupDir: backupDir,
            files: files,
            hasChanges: hasChanges,
            needsBackup: needsBackup,
            hasConflicts: false,
            hasErrors: false
        )
    }

    func apply(_ confirmation: HarnessPreviewConfirmation) async throws -> HarnessApplyOutcome {
        if confirmation.isUninstall {
            return try await applyUninstall(harnesses: confirmation.targetHarnesses)
        }
        return try await applySetup(harnesses: confirmation.targetHarnesses, sync: false)
    }

    func applySetup(harnesses requested: [DeckHarness], sync: Bool) async throws -> HarnessApplyOutcome {
        lock.withLock {
            let plan = buildSetupPlanLocked(harnesses: requested)
            _applySetupCalls.append(requested)
            var created: [HarnessPlannedFile] = []
            var updated: [HarnessPlannedFile] = []
            var backups: [HarnessBackupRecord] = []
            for file in plan.files {
                if file.action == .create { created.append(file) }
                if file.action == .update {
                    updated.append(file)
                    backups.append(HarnessBackupRecord(sourcePath: file.path, backupPath: "\(backupDir)/\(file.harness.rawValue).bak"))
                }
            }
            let targetSet = Set(plan.files.map(\.harness))
            harnesses = harnesses.map { item in
                guard targetSet.contains(item.harness) else { return item }
                return HarnessInspection(
                    harness: item.harness,
                    executablePath: item.executablePath,
                    usesCLI: item.usesCLI,
                    configDirs: item.configDirs,
                    hasConfigDir: true,
                    defaultSelected: item.defaultSelected,
                    status: .installed,
                    hasManagedConfig: true,
                    files: item.files.map {
                        HarnessFileInspection(
                            role: $0.role,
                            path: $0.path,
                            exists: true,
                            status: .installed,
                            hasManagedConfig: true,
                            reason: nil,
                            manualGuidance: nil
                        )
                    },
                    conflicts: [],
                    invalidFiles: [],
                    manualGuidance: []
                )
            }
            let returned = requested.isEmpty ? harnesses : harnesses.filter { requested.contains($0.harness) }
            return HarnessApplyOutcome(
                plan: plan,
                applied: HarnessApplyOutcome.AppliedSummary(
                    operation: "setup",
                    dryRun: false,
                    backupDir: backups.isEmpty ? nil : backupDir,
                    backups: backups,
                    created: created,
                    updated: updated,
                    deleted: [],
                    skipped: []
                ),
                inspection: makeReport(harnesses: returned)
            )
        }
    }

    func planUninstall(harnesses requested: [DeckHarness]) async throws -> HarnessOperationPlan {
        lock.withLock {
            _planUninstallCalls.append(requested)
            return buildUninstallPlanLocked(harnesses: requested)
        }
    }

    private func buildUninstallPlanLocked(harnesses requested: [DeckHarness]) -> HarnessOperationPlan {
        let targets = requested.isEmpty ? harnesses : harnesses.filter { requested.contains($0.harness) }
        let files: [HarnessPlannedFile] = targets.map { item in
            let path = item.files.first?.path ?? "/Users/test/.\(item.harness.rawValue)/config.json"
            let action: HarnessFileAction = item.hasManagedConfig ? .delete : .noop
            return HarnessPlannedFile(
                harness: item.harness,
                role: "config",
                path: path,
                exists: item.hasManagedConfig,
                action: action,
                status: action == .delete ? "planned" : "not_installed",
                summary: action == .delete ? "移除托管配置" : "无托管配置",
                content: nil,
                reason: nil,
                manualGuidance: nil
            )
        }
        return HarnessOperationPlan(
            operation: "uninstall",
            homeDir: "/Users/test",
            repoDir: "/Users/test/.agent-monitor/runtime",
            backupDir: backupDir,
            files: files,
            hasChanges: files.contains { $0.action == .delete },
            needsBackup: files.contains { $0.action == .delete },
            hasConflicts: false,
            hasErrors: false
        )
    }

    func applyUninstall(harnesses requested: [DeckHarness]) async throws -> HarnessApplyOutcome {
        lock.withLock {
            let plan = buildUninstallPlanLocked(harnesses: requested)
            _applyUninstallCalls.append(requested)
            let deleted = plan.files.filter { $0.action == .delete }
            let targetSet = Set(plan.files.map(\.harness))
            harnesses = harnesses.map { item in
                guard targetSet.contains(item.harness) else { return item }
                return HarnessInspection(
                    harness: item.harness,
                    executablePath: item.executablePath,
                    usesCLI: item.usesCLI,
                    configDirs: item.configDirs,
                    hasConfigDir: item.hasConfigDir,
                    defaultSelected: item.defaultSelected,
                    status: .notInstalled,
                    hasManagedConfig: false,
                    files: item.files.map {
                        HarnessFileInspection(
                            role: $0.role,
                            path: $0.path,
                            exists: false,
                            status: .notInstalled,
                            hasManagedConfig: false,
                            reason: nil,
                            manualGuidance: nil
                        )
                    },
                    conflicts: [],
                    invalidFiles: [],
                    manualGuidance: []
                )
            }
            let returned = requested.isEmpty ? harnesses : harnesses.filter { requested.contains($0.harness) }
            return HarnessApplyOutcome(
                plan: plan,
                applied: HarnessApplyOutcome.AppliedSummary(
                    operation: "uninstall",
                    dryRun: false,
                    backupDir: deleted.isEmpty ? nil : backupDir,
                    backups: [],
                    created: [],
                    updated: [],
                    deleted: deleted,
                    skipped: []
                ),
                inspection: makeReport(harnesses: returned)
            )
        }
    }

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
}

@MainActor
private final class ColdStartOffscreenHost<Content: View> {
    private let window: NSWindow

    init(rootView: Content, size: NSSize = NSSize(width: 1040, height: 740)) {
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hosting)
        win.setContentSize(size)
        win.isReleasedWhenClosed = false
        win.contentView?.layoutSubtreeIfNeeded()
        self.window = win
    }

    func pumpLayout() {
        window.contentView?.needsLayout = true
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.015))
    }

    func teardown() {
        window.orderOut(nil)
        window.contentViewController = nil
    }
}
