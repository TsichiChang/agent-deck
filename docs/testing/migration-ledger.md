# Layered Test Migration Ledger

This document summarizes the P2 migration batches tracked machine-readably in [migration-ledger.json](migration-ledger.json). Future batches (`#82`–`#86`) append their batch entries to `migration-ledger.json` and update this summary.

## Batch `pilot-81-dashboard-status-summary` (#81)

- **Scenario ID**: `dashboard-status-summary`
- **Shared immutable fixture**: `Tests/AgentDeckTestSupport/DashboardStatusSummaryScenario.swift` (fresh per-layer state, store, and mock host; zero shared mutable state)
- **Legacy case removed**:
  - `swift:AgentDeckTests.DashboardConsistencyAndLayoutTests/testStatusTerminologyUsesAnomalyAppWideAndDistinguishesTopBarFromAttentionQueue` (`Tests/AgentDeckTests/DashboardConsistencyAndLayoutTests.swift:114-251`)
- **Unmigrated sibling cases**: The remaining 12 tests in `DashboardConsistencyAndLayoutTests.swift` remain intact in `AgentDeckTests` for batch `#83`.

### Old -> New Mapping

| Layer | Target | New Test ID | Key Behavior Verified |
| --- | --- | --- | --- |
| L1 | `AgentDeckUnitTests` | `swift:AgentDeckUnitTests.DashboardStatusSummaryUnitTests/testSingleWaitingSessionDisplaysBlockerCountAndAnomalyTerminology` | Single Codex session with 2 approvals renders `等待回复 2`; error/popover/notification/settings/inspector copy uses `异常` and `待处理` consistently |
| L1 | `AgentDeckUnitTests` | `swift:AgentDeckUnitTests.DashboardStatusSummaryUnitTests/testTopBarTelemetryLabelsAndTooltipsMatchEachStatus` | `DeckTopBarTelemetryModel` emits exact labels `["异常", "等待回复", "工作中"]`, counts `[1, 1, 1]`, and exact tooltips for all 3 states |
| L2 | `AgentDeckIntegrationTests` | `swift:AgentDeckIntegrationTests.DashboardStatusSummaryIntegrationTests/testSnapshotAggregationKeepsBothApprovalsOnSingleCodexSessionAndDistinguishesTopBarFromAttentionQueue` | `DeckStore` keeps both approvals (`b-1`, `b-2`) on `codex:wait-1`; top bar counts `(1, 1, 1)`; Attention Queue & popover pending group each contain 3 sessions; fails if 2 approvals are counted as 2 sessions |
| L3 | `AgentDeckComponentTests` | `swift:AgentDeckComponentTests.DashboardStatusSummaryComponentTests/testTopBarStatusButtonsNavigateToMatchingSessionsAndPreviewErrorWithoutClearingUnreadCount` | Offscreen `DeckView` renders exact top-bar buttons without foreground activation; clicking waiting -> working -> error selects matching sessions; previewing error keeps unread `errorCount == 1` |

### Removed Redundant Assertions (per `docs/test-suite-review.md`)

| Legacy Line(s) | Removed Assertion | Covered Exactly By |
| --- | --- | --- |
| `180` | `XCTAssertFalse(pills.contains { $0.label.contains("失败") \|\| $0.label == "待处理" })` | Exact equality `pills.map(\.label) == ["异常", "等待回复", "工作中"]` in L1 & L2 |
| `191-195` | `XCTAssertNotEqual(store.dashboardSurface.pendingCount, popover.snapshot.attentionQueue.count)` | Exact equalities `pendingCount == 1` and `attentionQueue.count == 3` in L2 |
| `201` | `XCTAssertFalse(waitingSignal.compactLabel.contains("待处理"))` | Exact equality `waitingSignal.compactLabel == "等待回复 2"` in L1 |

### Verification Checklist

- Independent layer runs (`./test.sh --layer L1`, `--layer L2`, `--layer L3`) and scenario run (`./test.sh --scenario dashboard-status-summary`): all pass with `0` unexpected skips.
- Negative mutation checks: miscounting 2 approvals as 2 waiting sessions fails L2; clearing unread error on top-bar click fails L3.
- Default `./test.sh` executes L1 + L2 + L3 + legacy `AgentDeckTests` + Node suites.
