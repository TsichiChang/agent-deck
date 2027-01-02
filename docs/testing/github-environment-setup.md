# GitHub Environment Setup: `release-acceptance-skip-approval`

This document specifies the dedicated GitHub Environment used by `.github/workflows/release.yml` when a human releaser decides to skip local Mac real-agent acceptance (`人工跳过` / `manual_skip`) for a specific GitHub release candidate ZIP whose acceptance is `not_run` or `environment_blocked` (local Mac unavailable, login expired, or model quota exhausted).

> **Human Checkpoint Only**: Automated engineering agents must **not** mutate live GitHub repository Environments or branch protection settings. A repository admin executes the declarative commands below after reviewing the workflow drills.

## Required Environment Settings

Source of truth: `node scripts/testing/human-skip-approval.mjs env-config`

| Setting | Value | Rationale |
| --- | --- | --- |
| **Environment name** | `release-acceptance-skip-approval` | Dedicated approval boundary referenced exclusively by job `approve-acceptance-skip` in `.github/workflows/release.yml`. |
| **Required reviewers** | Repository owner / designated human release maintainers (`type: User` only) | Strictly separates human approval identity from automation identities (`github-actions[bot]`, GitHub Apps, CI runners, and engineering agents are rejected both by GitHub Environment reviewers and by `scripts/testing/human-skip-approval.mjs`). |
| **`prevent_self_review`** | `false` | Allows the human releaser who dispatched the release workflow to explicitly approve their own release in the Environment UI (`selfApproved: true` is recorded in the audit artifact). |
| **`wait_timer`** | `0` | No automatic timer fallback; approval requires an explicit human action. |
| **Deployment branch policy** | Custom branch policy restricted to `main` | Prevents arbitrary branches from invoking the production skip-approval Environment (non-publishing branch drills use `dry_run: true` and offline verification tests). |

## Security & Governance Invariants

1. **Matched all-pass acceptance bypasses approval**: When local real-agent acceptance passes all 15 required entries for the exact candidate manifest (`acceptance_status == 'accepted'`), job `approve-acceptance-skip` is skipped automatically and zero manual approval is needed.
2. **Waiting by default**: When local acceptance is missing, timed out, `not_run`, or `environment_blocked`, `wait-and-evaluate-acceptance` outputs `can_publish=false` and `manual_skip_eligible=true`. GitHub pauses at `approve-acceptance-skip` until a human reviewer explicitly clicks **Approve and deploy** (or rejects).
3. **No automation or workflow-input substitutes**:
   - `github-actions[bot]`, any `*[bot]`, non-`User` GitHub Apps, CI actors, and engineering agent identities are always rejected.
   - `workflow_dispatch` inputs, manually starting the workflow without an Environment deployment approval record, automatic retries, and wait timeouts can never substitute for human approval.
4. **Strict candidate binding & non-inflated test counts**:
   - `scripts/testing/human-skip-approval.mjs verify` queries `GET /repos/{owner}/{repo}/actions/runs/{run_id}/approvals`, binds the approval record to `releaseTaskId`, `workflowRunId`, `commit`, `version`, `build`, and `zipSha256`, and signs it (`approvalSha256`).
   - Recorded as `manual_skip` (`人工跳过`) with `approver` preserved; `passedCount` is **never** inflated (`manualSkipCount` is tracked separately).
   - Approvals from a different task, workflow run, commit, version, build, or repackaged ZIP are always rejected.
5. **Confirmed functional failures always block**:
   - Any confirmed `functional_failure` (e.g., wrong session state or message delivered to wrong session) persisted for that `zipSha256` permanently blocks `approve-acceptance-skip` and `publish-release` — deleting the report, rerunning the workflow, or submitting a human approval can never override it.
6. **Non-skippable gates & local release boundary**:
   - Full L1–L3 (`pr-tests.yml`), core P0 L4 (`l4-ui-automation.yml`), and formal package verification (`verify-release-package.mjs`) are never skippable.
   - Local formal releases (`scripts/release.sh` / `scripts/testing/local-release-gate.mjs`) always reject GitHub human-skip approvals.

## Declarative Setup Commands (Human Admin Checkpoint)

1. Look up the numeric GitHub user ID(s) of the authorized human release maintainer(s):

```sh
gh api users/TsichiChang --jq '{login, id, type}'
```

2. Create or update the `release-acceptance-skip-approval` Environment with `prevent_self_review: false`, required human reviewer(s), and custom deployment branch policy:

```sh
REVIEWER_ID="$(gh api users/TsichiChang --jq '.id')"

gh api \
  --method PUT \
  -H "Accept: application/vnd.github+json" \
  "repos/TsichiChang/agent-deck/environments/release-acceptance-skip-approval" \
  --input - <<EOF
{
  "wait_timer": 0,
  "prevent_self_review": false,
  "reviewers": [
    {
      "type": "User",
      "id": ${REVIEWER_ID}
    }
  ],
  "deployment_branch_policy": {
    "protected_branches": false,
    "custom_branch_policies": true
  }
}
EOF
```

3. Restrict deployments for `release-acceptance-skip-approval` to the `main` branch:

```sh
gh api \
  --method POST \
  -H "Accept: application/vnd.github+json" \
  "repos/TsichiChang/agent-deck/environments/release-acceptance-skip-approval/deployment-branch-policies" \
  -f name="main" \
  -f type="branch"
```

4. Verify the live Environment configuration matches `scripts/testing/human-skip-approval.mjs env-config`:

```sh
gh api "repos/TsichiChang/agent-deck/environments/release-acceptance-skip-approval" \
  --jq '{name, protection_rules, deployment_branch_policy}'
gh api "repos/TsichiChang/agent-deck/environments/release-acceptance-skip-approval/deployment-branch-policies"
```
