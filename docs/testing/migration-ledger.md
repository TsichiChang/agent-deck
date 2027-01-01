# Layered Test Migration Ledger

This document summarizes the completed P2 layered test migration (`#81`–`#86`), tracked machine-readably in [migration-ledger.json](migration-ledger.json) and verified automatically by [`scripts/testing/verify-migration-ledger.mjs`](../../scripts/testing/verify-migration-ledger.mjs) and [`Tests/TestInfraTests/test-migration-ledger.test.mjs`](../../Tests/TestInfraTests/test-migration-ledger.test.mjs).

## Completion Summary (`#86`)

- **Legacy `AgentDeckTests` target**: Removed from `Package.swift` and `Tests/AgentDeckTests/` deleted. Zero legacy suites or cases remain in the active test manifest.
- **Implementation baseline coverage**: **703 / 703 (100%)** legacy `swift:AgentDeckTests` cases traced (`691` from baseline `c6b1cf7` + `9` from `#106` `ProfileIsolationTests` + `3` from `#100` `DeckAppShellSeamTests` at `aa00e41`).
- **Dispositions**:
  - `kept`: **698** (relocated 1:1 into `AgentDeckUnitTests` / `AgentDeckIntegrationTests` / `AgentDeckComponentTests` with isolated test doubles)
  - `split`: **5** (decomposed into focused multi-layer test cases, producing 14 layered cases — including the shared consolidated T3 settings-search unit test)
  - `renamed`: **0**
  - `merged`: **0** (all four overlapping assertion groups from [`docs/test-suite-review.md`](../test-suite-review.md) were consolidated inside their owning cases and recorded in `removedRedundantAssertions`)
  - `removed`: **0** (no whole legacy test case was dropped)
  - `added`: **3** (new layered regression cases added in `#85` for lighting preset switching and restoring defaults)
- **Active layered targets produced by migration**: **714 unique cases** (`L1: 108`, `L2: 408`, `L3: 198`) + subsequent P3/P4 additions in the active targets.
- **Node suites**: All **33 / 33** baseline `node:agent-monitor` cases preserved intact (`kept`) with shared harness `Tests/AgentMonitorTests/fixtures/monitor-harness.mjs`, alongside `node:test-infra`.
- **Unexpected skips**: **0**.

## Consolidated Batches

| Batch ID | Ticket | Scope | Legacy Cases | Target Cases (L1 / L2 / L3) | Shared Fixture |
| --- | --- | --- | ---: | --- | --- |
| `pilot-81-dashboard-status-summary` | `#81` | Pilot dashboard status summary (4-session scenario) | 1 | 4 (`L1: 2`, `L2: 1`, `L3: 1`) | `Tests/AgentDeckTestSupport/DashboardStatusSummaryScenario.swift` |
| `batch-82-sessions-and-monitor` | `#82` | Sessions, subagents, read-state, reminders, monitor lifecycle & adapters | 272 | 272 (`L1: 25`, `L2: 242`, `L3: 5`) | `Tests/AgentDeckTestSupport/SessionMonitorTestSupport.swift` |
| `batch-83-dashboard-popover-host` | `#83` | Dashboard, popover, quick switcher, command gate, host routing & actions | 148 | 152 (`L1: 26`, `L2: 67`, `L3: 59`) | `Tests/AgentDeckTestSupport/DashboardHostTestSupport.swift` |
| `batch-84-onboarding-settings-updater` | `#84` | Onboarding, settings, accessibility, profile isolation, app shell, updater | 145 | 146 (`L1: 24`, `L2: 59`, `L3: 63`) | `Tests/AgentDeckTestSupport/OnboardingSettingsTestSupport.swift` |
| `batch-85-lighting-and-screens` | `#85` | Mac Top Light, multi-screen selection, MADE90 lighting & studio | 137 (+3 added) | 140 (`L1: 31`, `L2: 39`, `L3: 70`) | `Tests/AgentDeckTestSupport/LightingScreenTestSupport.swift` |
| **Total** | **`#81`–`#86`** | **Complete migration & legacy target removal** | **703 (+3 added)** | **714 unique (`L1: 108`, `L2: 408`, `L3: 198`)** | — |

## Consolidated Redundant Assertions (per `docs/test-suite-review.md`)

All four duplicate check groups identified in the pre-migration review were consolidated without weakening regression coverage:

1. **Dashboard status copy & counts (`#81`, 3 assertions)**: Removed redundant negative checks in `testStatusTerminologyUsesAnomalyAppWideAndDistinguishesTopBarFromAttentionQueue` (lines 180, 191–195, 201) strictly implied by exact equality assertions in L1 and L2.
2. **T3-disabled settings search gating (`#83` + `#84`, 3 assertion sites)**: Consolidated duplicate `SettingsSearchIndex.search("t3", includeT3: false)` checks from `InteractiveFunctionalTests`, `CodeReviewFixesTests`, and `SettingsConsolidationAndFocusTests` into `swift:AgentDeckUnitTests.SettingsSearchAndPreferencesUnitTests/testSettingsSearchGatesT3OnlyEntriesWhenT3DisabledAndFindsAutoDiscoverWhenEnabled`.
3. **Popover row height baseline self-comparison (`#83`, 1 assertion)**: Removed the time-only row comparing its height against itself in `PopoverSessionRowLayoutTests/testMissingMetadataOmitsSeparatorsWithoutCollapsingSecondLine`, while preserving separator checks on all 3 rows and height comparisons for the other two rows.
4. **Kitty pane focus failure branch (`#83`, 1 assertion)**: Consolidated the overlapping kitty focus-window failure branch from `HostJumpResultTests/testOnlySuccessfulPaneFocusOpensATerminalSession` into `HostJumpResultIntegrationTests/testFailedFocusOnlyReportsActivationIfTheApplicationOpened`, while keeping normal pane focus checks for cmux, kitty, and wezterm plus cmux workspace fallback.

## Automated Audit Verification

Run the standalone ledger audit at any time:

```sh
node scripts/testing/verify-migration-ledger.mjs --skip-build
```

The audit fails (non-zero exit) if:
- Any of the 703 baseline legacy test cases lacks an explicit disposition (`kept`/`renamed`/`split`/`merged`/`removed`) or rationale
- Any mapped target test ID is missing from the live discovered manifest or has a mismatched layer
- Any `swift:AgentDeckTests` target or `legacy` layer remains in the manifest
- Any migrated test case has an unexplained skip or is missing/failed when auditing against a run report
