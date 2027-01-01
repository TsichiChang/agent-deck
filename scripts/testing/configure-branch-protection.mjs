#!/usr/bin/env node
import { spawnSync } from 'node:child_process'
import { realpathSync } from 'node:fs'
import { readFile } from 'node:fs/promises'
import { resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import {
  HUMAN_SKIP_ENVIRONMENT,
  REQUIRED_GITHUB_ENVIRONMENT_CONFIG,
  classifyApprovalActor,
} from './human-skip-approval.mjs'
import { sanitizeReport } from './sanitize.mjs'

export const DEFAULT_BRANCH_PROTECTION_CONFIG_PATH = 'docs/testing/branch-protection-config.json'

export const BRANCH_PROTECTION_EXIT_CODES = Object.freeze({
  OK: 0,
  DRIFT_OR_ERROR: 1,
  INVALID_USAGE: 2,
  REJECTED: 3,
})

function nonEmptyString(value) {
  if (typeof value !== 'string') return null
  const trimmed = value.trim()
  return trimmed.length > 0 ? trimmed : null
}

export async function loadBranchProtectionConfig(configPath) {
  const raw = await readFile(resolve(String(configPath)), 'utf8')
  return JSON.parse(raw)
}

export function validateHumanConfirmationActor(actorLogin, { env = process.env } = {}) {
  if (env?.CI === 'true' || env?.CI === '1' || env?.GITHUB_ACTIONS === 'true') {
    return {
      ok: false,
      code: 'ci_environment_forbidden',
      actor: nonEmptyString(actorLogin),
      reason: 'Applying live GitHub branch protection or Environment settings from CI / GitHub Actions is forbidden; run interactively as a human maintainer.',
    }
  }

  const normalized = nonEmptyString(actorLogin)
  if (!normalized) {
    return {
      ok: false,
      code: 'missing_human_confirmation',
      actor: null,
      reason: '--apply requires explicit human confirmation via --confirmed-by <github-human-login>.',
    }
  }

  const classification = classifyApprovalActor({
    login: normalized,
    id: null,
    type: 'User',
  })
  if (!classification.isHuman) {
    return {
      ok: false,
      code: classification.code,
      actor: normalized,
      reason: `Refusing --apply for non-human / automated / agent actor "${normalized}": ${classification.reason}`,
    }
  }

  return {
    ok: true,
    code: 'human_confirmed',
    actor: normalized,
    reason: `Confirmed human maintainer "${normalized}" authorized declarative GitHub settings update.`,
  }
}

export async function validateBranchProtectionConfig(config, { cwd = process.cwd() } = {}) {
  const errors = []

  if (!config || typeof config !== 'object') {
    return { ok: false, errors: ['Configuration must be a non-null JSON object.'] }
  }

  if (!nonEmptyString(config.repository) || !config.repository.includes('/')) {
    errors.push('repository must be in "<owner>/<repo>" format.')
  }
  if (!nonEmptyString(config.branch)) {
    errors.push('branch must be a non-empty string.')
  }

  const bp = config.branchProtection ?? {}
  const contexts = Array.isArray(bp.required_status_checks?.contexts)
    ? bp.required_status_checks.contexts
    : []
  if (contexts.length === 0) {
    errors.push('branchProtection.required_status_checks.contexts must include at least one required check.')
  }
  if (bp.required_status_checks?.strict !== true) {
    errors.push('branchProtection.required_status_checks.strict must be true (require up-to-date branches).')
  }
  if (bp.enforce_admins !== true) {
    errors.push('branchProtection.enforce_admins must be true (no admin bypass).')
  }
  if (bp.allow_force_pushes !== false) {
    errors.push('branchProtection.allow_force_pushes must be false.')
  }
  if (bp.allow_deletions !== false) {
    errors.push('branchProtection.allow_deletions must be false.')
  }

  // Cross-check PR workflow file actually defines the configured required status check context
  const prWorkflowPath = config.prWorkflow?.path ?? '.github/workflows/pr-tests.yml'
  const expectedContext = config.prWorkflow?.requiredCheckContext
  if (!expectedContext || !contexts.includes(expectedContext)) {
    errors.push(`branchProtection.required_status_checks.contexts must include prWorkflow.requiredCheckContext "${expectedContext ?? 'missing'}".`)
  }
  try {
    const prYaml = await readFile(resolve(cwd, prWorkflowPath), 'utf8')
    if (expectedContext && !prYaml.includes(`name: ${expectedContext}`)) {
      errors.push(`Required check context "${expectedContext}" not found as a job name in ${prWorkflowPath}.`)
    }
    if (config.prWorkflow?.jobId && !prYaml.includes(`${config.prWorkflow.jobId}:`)) {
      errors.push(`PR workflow jobId "${config.prWorkflow.jobId}" not found in ${prWorkflowPath}.`)
    }
  } catch (error) {
    errors.push(`Failed to read PR workflow ${prWorkflowPath}: ${error.message}`)
  }

  // Cross-check release workflow jobs & Environment name
  const releaseWorkflowPath = config.releaseWorkflow?.path ?? '.github/workflows/release.yml'
  try {
    const releaseYaml = await readFile(resolve(cwd, releaseWorkflowPath), 'utf8')
    for (const jobId of config.releaseWorkflow?.requiredJobs ?? []) {
      if (!releaseYaml.includes(`${jobId}:`)) {
        errors.push(`Release workflow job "${jobId}" not found in ${releaseWorkflowPath}.`)
      }
    }
    const envName = config.releaseEnvironment?.name
    if (envName && !releaseYaml.includes(`environment: ${envName}`)) {
      errors.push(`Release Environment "${envName}" is not referenced in ${releaseWorkflowPath}.`)
    }
  } catch (error) {
    errors.push(`Failed to read release workflow ${releaseWorkflowPath}: ${error.message}`)
  }

  // Cross-check release Environment config matches REQUIRED_GITHUB_ENVIRONMENT_CONFIG
  const relEnv = config.releaseEnvironment ?? {}
  if (relEnv.name !== HUMAN_SKIP_ENVIRONMENT) {
    errors.push(`releaseEnvironment.name must be "${HUMAN_SKIP_ENVIRONMENT}" (got "${relEnv.name ?? 'missing'}").`)
  }
  if (relEnv.wait_timer !== REQUIRED_GITHUB_ENVIRONMENT_CONFIG.wait_timer) {
    errors.push(`releaseEnvironment.wait_timer must be ${REQUIRED_GITHUB_ENVIRONMENT_CONFIG.wait_timer}.`)
  }
  if (relEnv.prevent_self_review !== REQUIRED_GITHUB_ENVIRONMENT_CONFIG.prevent_self_review) {
    errors.push(`releaseEnvironment.prevent_self_review must be ${REQUIRED_GITHUB_ENVIRONMENT_CONFIG.prevent_self_review}.`)
  }
  const reviewerLogins = Array.isArray(relEnv.reviewerLogins) ? relEnv.reviewerLogins : []
  if (reviewerLogins.length === 0) {
    errors.push('releaseEnvironment.reviewerLogins must include at least one human maintainer login.')
  }
  for (const login of reviewerLogins) {
    const check = classifyApprovalActor({ login, id: null, type: 'User' })
    if (!check.isHuman) {
      errors.push(`releaseEnvironment.reviewerLogins contains non-human actor "${login}": ${check.reason}`)
    }
  }
  const allowedBranches = relEnv.deployment_branch_policy?.allowed_branches ?? []
  if (
    relEnv.deployment_branch_policy?.custom_branch_policies !== true ||
    relEnv.deployment_branch_policy?.protected_branches !== false ||
    !allowedBranches.includes('main')
  ) {
    errors.push('releaseEnvironment.deployment_branch_policy must restrict deployments via custom_branch_policies to ["main"].')
  }

  return {
    ok: errors.length === 0,
    errors,
  }
}

export function buildGitHubApiPlan(config, { reviewerIds = null } = {}) {
  const repo = config.repository
  const branch = config.branch
  const envName = config.releaseEnvironment.name
  const resolvedReviewers = Array.isArray(reviewerIds)
    ? reviewerIds.map(r => ({ type: 'User', id: r.id, login: r.login }))
    : (config.releaseEnvironment.reviewerLogins ?? []).map(login => ({
        type: 'User',
        id: `<resolve:gh api users/${login} --jq .id>`,
        login,
      }))

  const plan = [
    {
      id: 'branch_protection_main',
      description: `Enforce required PR checks (${config.branchProtection.required_status_checks.contexts.join(', ')}) and no-bypass protection on ${branch}`,
      method: 'PUT',
      endpoint: `repos/${repo}/branches/${branch}/protection`,
      body: {
        required_status_checks: {
          strict: Boolean(config.branchProtection.required_status_checks.strict),
          contexts: [...config.branchProtection.required_status_checks.contexts],
        },
        enforce_admins: Boolean(config.branchProtection.enforce_admins),
        required_pull_request_reviews: config.branchProtection.required_pull_request_reviews ?? null,
        restrictions: config.branchProtection.restrictions ?? null,
        required_linear_history: Boolean(config.branchProtection.required_linear_history),
        allow_force_pushes: Boolean(config.branchProtection.allow_force_pushes),
        allow_deletions: Boolean(config.branchProtection.allow_deletions),
        block_creations: Boolean(config.branchProtection.block_creations),
        required_conversation_resolution: Boolean(config.branchProtection.required_conversation_resolution),
        lock_branch: Boolean(config.branchProtection.lock_branch),
        allow_fork_syncing: Boolean(config.branchProtection.allow_fork_syncing),
      },
    },
    {
      id: 'release_skip_approval_environment',
      description: `Configure dedicated human-skip approval Environment "${envName}" (human reviewers only, prevent_self_review=false, wait_timer=0)`,
      method: 'PUT',
      endpoint: `repos/${repo}/environments/${envName}`,
      body: {
        wait_timer: config.releaseEnvironment.wait_timer,
        prevent_self_review: config.releaseEnvironment.prevent_self_review,
        reviewers: resolvedReviewers.map(r => ({ type: 'User', id: r.id })),
        deployment_branch_policy: {
          protected_branches: Boolean(config.releaseEnvironment.deployment_branch_policy.protected_branches),
          custom_branch_policies: Boolean(config.releaseEnvironment.deployment_branch_policy.custom_branch_policies),
        },
      },
    },
  ]

  for (const allowedBranch of config.releaseEnvironment.deployment_branch_policy?.allowed_branches ?? ['main']) {
    plan.push({
      id: `release_environment_branch_policy_${allowedBranch}`,
      description: `Restrict Environment "${envName}" deployments to branch "${allowedBranch}"`,
      method: 'POST',
      endpoint: `repos/${repo}/environments/${envName}/deployment-branch-policies`,
      body: {
        name: allowedBranch,
        type: 'branch',
      },
    })
  }

  return plan
}

export function diffLiveAgainstDesired(config, live = {}) {
  const drifts = []

  const liveBp = live?.branchProtection ?? null
  if (!liveBp) {
    drifts.push({
      scope: 'branch_protection',
      field: 'protection',
      expected: 'configured',
      actual: 'missing_or_unprotected',
      message: `Branch "${config.branch}" has no branch protection rule configured.`,
    })
  } else {
    const expectedStrict = Boolean(config.branchProtection.required_status_checks.strict)
    const actualStrict = Boolean(liveBp.required_status_checks?.strict)
    if (actualStrict !== expectedStrict) {
      drifts.push({
        scope: 'branch_protection',
        field: 'required_status_checks.strict',
        expected: expectedStrict,
        actual: actualStrict,
        message: `Expected required_status_checks.strict=${expectedStrict}, got ${actualStrict}.`,
      })
    }

    const expectedContexts = [...(config.branchProtection.required_status_checks.contexts ?? [])].sort()
    const actualContexts = Array.isArray(liveBp.required_status_checks?.contexts)
      ? [...liveBp.required_status_checks.contexts].sort()
      : Array.isArray(liveBp.required_status_checks?.checks)
        ? liveBp.required_status_checks.checks.map(c => c.context).sort()
        : []
    for (const ctx of expectedContexts) {
      if (!actualContexts.includes(ctx)) {
        drifts.push({
          scope: 'branch_protection',
          field: 'required_status_checks.contexts',
          expected: ctx,
          actual: actualContexts,
          message: `Missing required status check context "${ctx}" on branch "${config.branch}".`,
        })
      }
    }

    const actualEnforceAdmins = Boolean(liveBp.enforce_admins?.enabled ?? liveBp.enforce_admins)
    if (actualEnforceAdmins !== Boolean(config.branchProtection.enforce_admins)) {
      drifts.push({
        scope: 'branch_protection',
        field: 'enforce_admins',
        expected: Boolean(config.branchProtection.enforce_admins),
        actual: actualEnforceAdmins,
        message: `Expected enforce_admins=${Boolean(config.branchProtection.enforce_admins)}, got ${actualEnforceAdmins}.`,
      })
    }

    const actualForcePush = Boolean(liveBp.allow_force_pushes?.enabled ?? liveBp.allow_force_pushes)
    if (actualForcePush !== Boolean(config.branchProtection.allow_force_pushes)) {
      drifts.push({
        scope: 'branch_protection',
        field: 'allow_force_pushes',
        expected: Boolean(config.branchProtection.allow_force_pushes),
        actual: actualForcePush,
        message: `Expected allow_force_pushes=${Boolean(config.branchProtection.allow_force_pushes)}, got ${actualForcePush}.`,
      })
    }

    const actualDeletions = Boolean(liveBp.allow_deletions?.enabled ?? liveBp.allow_deletions)
    if (actualDeletions !== Boolean(config.branchProtection.allow_deletions)) {
      drifts.push({
        scope: 'branch_protection',
        field: 'allow_deletions',
        expected: Boolean(config.branchProtection.allow_deletions),
        actual: actualDeletions,
        message: `Expected allow_deletions=${Boolean(config.branchProtection.allow_deletions)}, got ${actualDeletions}.`,
      })
    }
  }

  const liveEnv = live?.environment ?? null
  const envName = config.releaseEnvironment.name
  if (!liveEnv) {
    drifts.push({
      scope: 'release_environment',
      field: 'environment',
      expected: envName,
      actual: 'missing',
      message: `GitHub Environment "${envName}" does not exist.`,
    })
  } else {
    const rules = Array.isArray(liveEnv.protection_rules) ? liveEnv.protection_rules : []
    const reviewerRule = rules.find(r => r?.type === 'required_reviewers')
    const waitRule = rules.find(r => r?.type === 'wait_timer')
    const actualWaitTimer = waitRule?.wait_timer ?? 0
    if (actualWaitTimer !== config.releaseEnvironment.wait_timer) {
      drifts.push({
        scope: 'release_environment',
        field: 'wait_timer',
        expected: config.releaseEnvironment.wait_timer,
        actual: actualWaitTimer,
        message: `Expected wait_timer=${config.releaseEnvironment.wait_timer}, got ${actualWaitTimer}.`,
      })
    }
    if (!reviewerRule || !Array.isArray(reviewerRule.reviewers) || reviewerRule.reviewers.length === 0) {
      drifts.push({
        scope: 'release_environment',
        field: 'required_reviewers',
        expected: config.releaseEnvironment.reviewerLogins,
        actual: [],
        message: `Environment "${envName}" is missing required human reviewers.`,
      })
    } else {
      if (Boolean(reviewerRule.prevent_self_review) !== Boolean(config.releaseEnvironment.prevent_self_review)) {
        drifts.push({
          scope: 'release_environment',
          field: 'prevent_self_review',
          expected: Boolean(config.releaseEnvironment.prevent_self_review),
          actual: Boolean(reviewerRule.prevent_self_review),
          message: `Expected prevent_self_review=${Boolean(config.releaseEnvironment.prevent_self_review)}, got ${Boolean(reviewerRule.prevent_self_review)}.`,
        })
      }
      for (const entry of reviewerRule.reviewers) {
        const rev = entry?.reviewer ?? entry
        const actorCheck = classifyApprovalActor({
          login: rev?.login,
          id: rev?.id ?? null,
          type: rev?.type ?? entry?.type,
        })
        if (!actorCheck.isHuman) {
          drifts.push({
            scope: 'release_environment',
            field: 'required_reviewers',
            expected: 'human User reviewers only',
            actual: rev?.login ?? 'unknown',
            message: `Environment "${envName}" includes non-human reviewer "${rev?.login ?? 'unknown'}": ${actorCheck.reason}`,
          })
        }
      }
    }

    const depPolicy = liveEnv.deployment_branch_policy ?? {}
    if (Boolean(depPolicy.custom_branch_policies) !== true || Boolean(depPolicy.protected_branches) !== false) {
      drifts.push({
        scope: 'release_environment',
        field: 'deployment_branch_policy',
        expected: { protected_branches: false, custom_branch_policies: true },
        actual: depPolicy,
        message: `Environment "${envName}" must use custom_branch_policies=true and protected_branches=false.`,
      })
    }

    const branchPolicies = Array.isArray(live?.deploymentBranchPolicies?.branch_policies)
      ? live.deploymentBranchPolicies.branch_policies
      : []
    const actualAllowed = branchPolicies.map(p => p?.name).filter(Boolean)
    for (const reqBranch of config.releaseEnvironment.deployment_branch_policy?.allowed_branches ?? ['main']) {
      if (!actualAllowed.includes(reqBranch)) {
        drifts.push({
          scope: 'release_environment',
          field: 'deployment_branch_policies',
          expected: reqBranch,
          actual: actualAllowed,
          message: `Environment "${envName}" is missing deployment branch policy for "${reqBranch}".`,
        })
      }
    }
  }

  return {
    inSync: drifts.length === 0,
    driftCount: drifts.length,
    drifts,
  }
}

function ghApiJson(endpoint, { method = 'GET', body = null, ghBin = 'gh', allow404 = false } = {}) {
  const args = ['api', '--method', method, '-H', 'Accept: application/vnd.github+json', endpoint]
  const input = body !== null ? JSON.stringify(body) : undefined
  if (body !== null) {
    args.push('--input', '-')
  }
  const res = spawnSync(ghBin, args, { encoding: 'utf8', input })
  if (res.status !== 0) {
    const stderr = (res.stderr || res.stdout || '').trim()
    if (allow404 && /404|Not Found/i.test(stderr)) {
      return null
    }
    throw new Error(`gh api ${method} ${endpoint} failed (exit ${res.status}): ${stderr}`)
  }
  const stdout = (res.stdout || '').trim()
  return stdout ? JSON.parse(stdout) : null
}

function defaultFetchLiveState(config, { ghBin = 'gh' } = {}) {
  const repo = config.repository
  const branch = config.branch
  const envName = config.releaseEnvironment.name
  const branchProtection = ghApiJson(`repos/${repo}/branches/${branch}/protection`, { ghBin, allow404: true })
  const environment = ghApiJson(`repos/${repo}/environments/${envName}`, { ghBin, allow404: true })
  const deploymentBranchPolicies = environment
    ? ghApiJson(`repos/${repo}/environments/${envName}/deployment-branch-policies`, { ghBin, allow404: true })
    : null
  return { branchProtection, environment, deploymentBranchPolicies }
}

function defaultResolveReviewers(config, { ghBin = 'gh' } = {}) {
  const resolved = []
  for (const login of config.releaseEnvironment.reviewerLogins ?? []) {
    const user = ghApiJson(`users/${login}`, { ghBin })
    const check = classifyApprovalActor(user)
    if (!check.isHuman) {
      throw new Error(`Resolved GitHub account "${login}" is not a human User: ${check.reason}`)
    }
    resolved.push({ login: user.login, id: user.id, type: user.type })
  }
  return resolved
}

export async function executeBranchProtection({
  cwd = process.cwd(),
  configPath = DEFAULT_BRANCH_PROTECTION_CONFIG_PATH,
  mode = 'dry-run',
  confirmedBy = null,
  env = process.env,
  fetchLiveState = null,
  resolveReviewers = null,
  applyApiRequest = null,
  ghBin = 'gh',
} = {}) {
  const validModes = ['dry-run', 'verify-only', 'apply']
  if (!validModes.includes(mode)) {
    return {
      ok: false,
      exitCode: BRANCH_PROTECTION_EXIT_CODES.INVALID_USAGE,
      mode,
      mutated: false,
      errors: [`Invalid mode "${mode}". Expected one of: ${validModes.join(', ')}.`],
    }
  }

  const config = await loadBranchProtectionConfig(resolve(cwd, configPath))
  const validation = await validateBranchProtectionConfig(config, { cwd })
  if (!validation.ok) {
    return sanitizeReport({
      schemaVersion: 1,
      kind: 'branch-protection-enforcement',
      mode,
      ok: false,
      exitCode: BRANCH_PROTECTION_EXIT_CODES.DRIFT_OR_ERROR,
      mutated: false,
      configValid: false,
      errors: validation.errors,
      apiPlan: [],
    }, { cwd })
  }

  if (mode === 'dry-run') {
    const apiPlan = buildGitHubApiPlan(config)
    return sanitizeReport({
      schemaVersion: 1,
      kind: 'branch-protection-enforcement',
      mode: 'dry-run',
      ok: true,
      exitCode: BRANCH_PROTECTION_EXIT_CODES.OK,
      mutated: false,
      configValid: true,
      repository: config.repository,
      branch: config.branch,
      environment: config.releaseEnvironment.name,
      apiPlan,
      note: 'Dry-run only: zero live GitHub settings were mutated. Review the planned API requests and run with --apply --confirmed-by <human-login> interactively to enforce.',
    }, { cwd })
  }

  if (mode === 'verify-only') {
    const live = fetchLiveState
      ? await fetchLiveState(config)
      : defaultFetchLiveState(config, { ghBin })
    const diff = diffLiveAgainstDesired(config, live)
    return sanitizeReport({
      schemaVersion: 1,
      kind: 'branch-protection-enforcement',
      mode: 'verify-only',
      ok: diff.inSync,
      exitCode: diff.inSync ? BRANCH_PROTECTION_EXIT_CODES.OK : BRANCH_PROTECTION_EXIT_CODES.DRIFT_OR_ERROR,
      mutated: false,
      configValid: true,
      repository: config.repository,
      branch: config.branch,
      environment: config.releaseEnvironment.name,
      inSync: diff.inSync,
      driftCount: diff.driftCount,
      drifts: diff.drifts,
      apiPlan: buildGitHubApiPlan(config),
    }, { cwd })
  }

  // mode === 'apply': strictly enforce interactive human confirmation!
  const humanCheck = validateHumanConfirmationActor(confirmedBy, { env })
  if (!humanCheck.ok) {
    return sanitizeReport({
      schemaVersion: 1,
      kind: 'branch-protection-enforcement',
      mode: 'apply',
      ok: false,
      exitCode: BRANCH_PROTECTION_EXIT_CODES.REJECTED,
      mutated: false,
      configValid: true,
      confirmedBy: humanCheck.actor,
      rejectionCode: humanCheck.code,
      errors: [humanCheck.reason],
      apiPlan: buildGitHubApiPlan(config),
    }, { cwd })
  }

  const reviewers = resolveReviewers
    ? await resolveReviewers(config)
    : defaultResolveReviewers(config, { ghBin })
  const apiPlan = buildGitHubApiPlan(config, { reviewerIds: reviewers })
  const applied = []

  for (const req of apiPlan) {
    if (applyApiRequest) {
      await applyApiRequest(req)
    } else {
      ghApiJson(req.endpoint, { method: req.method, body: req.body, ghBin })
    }
    applied.push({ id: req.id, method: req.method, endpoint: req.endpoint })
  }

  return sanitizeReport({
    schemaVersion: 1,
    kind: 'branch-protection-enforcement',
    mode: 'apply',
    ok: true,
    exitCode: BRANCH_PROTECTION_EXIT_CODES.OK,
    mutated: true,
    configValid: true,
    confirmedBy: humanCheck.actor,
    repository: config.repository,
    branch: config.branch,
    environment: config.releaseEnvironment.name,
    applied,
    apiPlan,
  }, { cwd })
}

function requireCliValue(argv, idx, flag) {
  if (idx >= argv.length || argv[idx] === undefined || argv[idx].startsWith('--')) {
    throw new Error(`Missing value for ${flag}`)
  }
  return argv[idx]
}

export function parseConfigureBranchProtectionArgs(argv) {
  const opts = {
    cwd: process.cwd(),
    configPath: DEFAULT_BRANCH_PROTECTION_CONFIG_PATH,
    mode: 'dry-run',
    confirmedBy: null,
    json: false,
    help: false,
  }

  let explicitModeCount = 0
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    switch (arg) {
      case '-h':
      case '--help':
        opts.help = true
        break
      case '--cwd':
        opts.cwd = resolve(process.cwd(), requireCliValue(argv, ++i, '--cwd'))
        break
      case '--config':
        opts.configPath = requireCliValue(argv, ++i, '--config')
        break
      case '--dry-run':
        opts.mode = 'dry-run'
        explicitModeCount += 1
        break
      case '--verify-only':
        opts.mode = 'verify-only'
        explicitModeCount += 1
        break
      case '--apply':
        opts.mode = 'apply'
        explicitModeCount += 1
        break
      case '--confirmed-by':
        opts.confirmedBy = requireCliValue(argv, ++i, '--confirmed-by')
        break
      case '--json':
        opts.json = true
        break
      default:
        throw new Error(`Unknown option: ${arg}`)
    }
  }

  if (explicitModeCount > 1) {
    throw new Error('Specify only one of --dry-run, --verify-only, or --apply.')
  }

  return opts
}

function printHelp() {
  process.stdout.write(`Usage: node scripts/testing/configure-branch-protection.mjs [options]

Declaratively plan, verify, or human-apply required GitHub branch protection on main
and the dedicated release-acceptance-skip-approval Environment.

Modes:
  --dry-run                  Validate config and print exact planned GitHub API payloads (default; zero mutations)
  --verify-only              Read-only audit of live GitHub settings against docs/testing/branch-protection-config.json
  --apply                    Apply planned settings (REQUIRES --confirmed-by <human-login>; refuses bots/agents/CI)

Options:
  --confirmed-by <login>     Explicit human maintainer GitHub login authorizing --apply
  --config <path>            Config path (default: ${DEFAULT_BRANCH_PROTECTION_CONFIG_PATH})
  --cwd <dir>                Repository root directory (default: process.cwd())
  --json                     Emit structured JSON output
  -h, --help                 Show help
`)
}

function formatTextOutput(result) {
  const lines = [
    `AgentDeck GitHub Required Checks & Environment Enforcement (${result.mode})`,
    `  Repository:  ${result.repository ?? 'unknown'} (branch: ${result.branch ?? 'unknown'})`,
    `  Environment: ${result.environment ?? 'unknown'}`,
    `  Status:      ${result.ok ? 'OK' : 'FAILED / BLOCKED'} (mutated=${result.mutated})`,
  ]
  if (result.confirmedBy) {
    lines.push(`  ConfirmedBy: ${result.confirmedBy}`)
  }
  if (Array.isArray(result.errors) && result.errors.length > 0) {
    lines.push('  Errors:')
    for (const err of result.errors) {
      lines.push(`    - ${err}`)
    }
  }
  if (Array.isArray(result.drifts) && result.drifts.length > 0) {
    lines.push(`  Live Drifts (${result.drifts.length}):`)
    for (const d of result.drifts) {
      lines.push(`    - [${d.scope}:${d.field}] ${d.message}`)
    }
  }
  if (Array.isArray(result.apiPlan) && result.apiPlan.length > 0) {
    lines.push(`  Planned GitHub API Requests (${result.apiPlan.length}):`)
    for (const req of result.apiPlan) {
      lines.push(`    - ${req.method} ${req.endpoint} (${req.description})`)
    }
  }
  if (result.note) {
    lines.push(`  Note: ${result.note}`)
  }
  return `${lines.join('\n')}\n`
}

export async function runConfigureBranchProtectionCli(argv = process.argv.slice(2)) {
  let opts
  try {
    opts = parseConfigureBranchProtectionArgs(argv)
  } catch (error) {
    process.stderr.write(`Error: ${error.message}\n\n`)
    printHelp()
    return BRANCH_PROTECTION_EXIT_CODES.INVALID_USAGE
  }

  if (opts.help) {
    printHelp()
    return BRANCH_PROTECTION_EXIT_CODES.OK
  }

  const result = await executeBranchProtection({
    cwd: opts.cwd,
    configPath: opts.configPath,
    mode: opts.mode,
    confirmedBy: opts.confirmedBy,
  })

  if (opts.json) {
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`)
  } else {
    process.stdout.write(formatTextOutput(result))
  }

  return result.exitCode
}

function resolveCanonicalPath(p) {
  try {
    return realpathSync(p)
  } catch {
    return resolve(p)
  }
}

const isMainModule =
  Boolean(process.argv[1]) &&
  resolveCanonicalPath(process.argv[1]) === resolveCanonicalPath(fileURLToPath(import.meta.url))

if (isMainModule) {
  process.exitCode = await runConfigureBranchProtectionCli(process.argv.slice(2))
}
