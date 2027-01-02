# Release Decision Drill & Required Checks Enforcement Runbook

This runbook covers the final pre-enforcement verification and human-confirmed activation of mandatory merge and release checks for AgentDeck (Spec `#70`, Phase 6 `#76`, Ticket `#122`).

> **Safety Invariants**:
> - Every drill in this runbook is **non-publishing**: zero public GitHub Releases created, zero test tags pushed, zero live paid AI model calls, and zero personal user data touched.
> - Automated workflows and engineering agents must **never** mutate live GitHub branch protection rules or Environments. Only a human maintainer may run `--apply --confirmed-by <human-login>` interactively after reviewing the drill evidence and `--dry-run` plan.

---

## 1. Run the Non-Publishing Release Decision & Failure Drill

Execute the complete drill suite to generate sanitized JSON and HTML evidence reports:

```sh
node scripts/testing/run-release-drill.mjs \
  --out .build/test-results/release-drill-report.json \
  --html-out .build/test-results/release-drill-report.html \
  --skip-build
```

Optional flags to attach fresh run results (so `passedInRun` is computed separately from static 100% coverage):

```sh
node scripts/testing/run-release-drill.mjs \
  --run-summary .build/test-results/pr-gate/run-summary.json \
  --l4-report .build/test-results/l4-release-gate.json \
  --swift-coverage .build/test-results/pr-gate/swift-coverage.json \
  --node-coverage .build/test-results/pr-gate/node-coverage.json \
  --out .build/test-results/release-drill-report.json \
  --html-out .build/test-results/release-drill-report.html \
  --skip-build
```

### What the Drill Verifies

1. **All 4 Release Decision Paths** (across both local `scripts/release.sh` / `local-release-gate.mjs` and GitHub `.github/workflows/release.yml` / `github-release-acceptance.mjs` / `human-skip-approval.mjs`):
   - **Pass**: matched release task, tested commit, version, build, original ZIP SHA-256, code signature/package checks, full L1–L3, core P0 L4, and 15/15 real acceptance -> `accepted` / `eligible` (`canPublish: true`, `published: false`, upload ZIP SHA-256 == verified ZIP SHA-256, tag target == tested commit).
   - **Wait**: missing/`not_run`, `environment_blocked`, and polling timeout -> `waiting_for_acceptance`, `canPublish: false`, never auto-continues on timeout.
   - **Manual Skip (GitHub-only)**: `waiting_for_acceptance` with explicit human approval in Environment `release-acceptance-skip-approval` bound to the exact candidate ZIP -> `manual_skip` (`人工跳过`, `canPublish: true`, `passedCount` preserved without inflation). Local formal release strictly rejects it (`github_manual_skip_forbidden_locally`).
   - **Reject** (all individually verified):
     - Wrong or swapped ZIP SHA-256 (acceptance report mismatch, GitHub pre-publish swap, local upload swap)
     - Report from another commit or release task, or post-test `HEAD` drift
     - Stale human approval from another ZIP SHA-256, commit, or release task
     - Automated / bot / GitHub App / engineering agent / workflow-input / auto-retry approval attempts
     - Wait timeout auto-continue attempt without human approval
     - Confirmed `functional_failure` — permanently persisted per ZIP SHA-256; remains blocked even after deleting/hiding the report, rerunning the workflow, and submitting a human approval
     - Local formal release (and `--drill`) invoked with `--skip-tests` (`--skip-tests` is only permitted for local `--dry-run` trial builds)
     - Failure of non-skippable prerequisites (L1–L3, core P0 L4, or formal package check)
2. **All 5 Spec #70 Coverage Categories** (100% covered; `covered` vs. `passedInRun` reported separately):
   - Supported harness normal states (`scripts/testing/check-scenario-coverage.mjs`)
   - Declared key boundaries & unobservable signals (`scripts/testing/check-scenario-coverage.mjs`)
   - Independent monitoring entry points (`scripts/testing/check-scenario-coverage.mjs`)
   - Three P0 interactive desktop workflows (`scripts/testing/l4-discovery.mjs` / `pr-gate.mjs`)
   - Fixed-defect & migrated legacy regressions (`scripts/testing/verify-migration-ledger.mjs`)
3. **Separate Swift & Node Business Line Coverage**:
   - Reported separately against `90%` core business and `85%` new business targets, explicitly listing any uncollected modules/files (e.g., `AgentDeck` startup entry points when SwiftPM unit tests do not execute `AgentDeckMain.swift` / `AppRuntime.swift`).
4. **Sanitized Evidence Guarantee**:
   - Both JSON and HTML outputs are scrubbed via `scripts/testing/sanitize.mjs` and verified clean via `assertSanitizedPayloadClean` (zero `/Users/...`, `/home/...`, tokens, API keys, or raw prompts/transcripts).

---

## 2. Inspect, Verify, and Human-Apply Required Checks & Environment

The declarative source of truth lives in `docs/testing/branch-protection-config.json`.

### Step A — Dry-Run Preview (Zero Mutations)

Validate the config against `.github/workflows/pr-tests.yml`, `.github/workflows/release.yml`, and `human-skip-approval.mjs`, and inspect the exact planned GitHub API payloads:

```sh
node scripts/testing/configure-branch-protection.mjs --dry-run
```

### Step B — Read-Only Live Audit (Zero Mutations)

Compare the live GitHub repository settings on `TsichiChang/agent-deck` against `docs/testing/branch-protection-config.json`:

```sh
node scripts/testing/configure-branch-protection.mjs --verify-only
```

### Step C — Human-Confirmed Enforcement (Interactive Admin Checkpoint Only)

After reviewing the drill evidence and `--dry-run` plan, a human maintainer runs:

```sh
node scripts/testing/configure-branch-protection.mjs --apply --confirmed-by TsichiChang
```

Guardrails built into `configure-branch-protection.mjs`:
- Refuses `--apply` if `--confirmed-by` is omitted.
- Refuses bots, GitHub Apps, CI actors, and engineering agent identities (`github-actions[bot]`, `codex-agent`, `claude`, `ci-runner`, etc.).
- Refuses `--apply` whenever `CI=true` or `GITHUB_ACTIONS=true`.

After applying, re-run `--verify-only` to confirm zero drift:

```sh
node scripts/testing/configure-branch-protection.mjs --verify-only
```

---

## 3. Post-Enforcement Verification Samples

Verify the live rules using both success and failure samples without publishing a release or pushing any test tags:

1. **PR Merge Gate — Success Sample**:
   - Open or update a PR targeting `main` with clean L1–L3 + Node suites.
   - Confirm `Full L1-L3 & Node Gate` passes and GitHub marks the PR mergeable.
2. **PR Merge Gate — Failure Sample**:
   - Push a temporary failing test assertion on a draft PR branch.
   - Confirm `Full L1-L3 & Node Gate` fails and GitHub blocks merging even for administrators (`enforce_admins: true`).
3. **GitHub Release Pipeline — Non-Publishing Drill (`dry_run=true`)**:
   - Dispatch `.github/workflows/release.yml` with `dry_run: true`.
   - Confirm full L1–L3, core P0 L4, formal package verification, candidate manifest SHA-256 verification, and zero release/tag creation.
4. **Local Release Drill (`--drill`)**:
   - Run `./scripts/release.sh 0.9.0-drill.1 --drill` (or `node scripts/testing/run-release-drill.mjs --skip-build`) and confirm local formal release blocks `--skip-tests` and GitHub `manual_skip` approvals.

---

## 4. Troubleshooting Entry Points

| Area | Document / Script |
| --- | --- |
| Release drill suite | `scripts/testing/run-release-drill.mjs`, `scripts/testing/release-drill.mjs` |
| Branch protection & Environment tool | `scripts/testing/configure-branch-protection.mjs`, `docs/testing/branch-protection-config.json` |
| Human-skip Environment specification | `docs/testing/github-environment-setup.md`, `scripts/testing/human-skip-approval.mjs` |
| GitHub acceptance handoff & defect ledger | `scripts/testing/github-release-acceptance.mjs`, `scripts/testing/claim-release-acceptance.mjs` |
| Local release gate | `scripts/release.sh`, `scripts/testing/local-release-gate.mjs` |
| Scenario coverage completeness | `scripts/testing/check-scenario-coverage.mjs` |
| Migration ledger & fixed-defect regressions | `scripts/testing/verify-migration-ledger.mjs`, `docs/testing/migration-ledger.md` |
| Layered testing architecture (ADR-0010) | `docs/adr/0010-test-user-workflows-in-an-isolated-app.md` |
