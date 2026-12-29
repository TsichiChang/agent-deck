#!/usr/bin/env node

import { createHash } from 'node:crypto'
import { mkdir } from 'node:fs/promises'
import { dirname } from 'node:path'
import { applyPlan, inspectAll, planSetup, planUninstall } from './src/setup/engine.js'
import { buildSetupRpcOptions, serializeSetupApplied, serializeSetupInspection, serializeSetupPlan } from './src/setup/rpc.js'
import { executeSetupRpc, SCAN_HARNESSES, serve } from './src/host.js'

const SUPPORTED_SCAN_HARNESSES = new Set(SCAN_HARNESSES)

function envFlagEnabled(value, defaultValue = true) {
  if (value === undefined || value === '') return defaultValue
  const normalized = String(value).trim().toLowerCase()
  if (normalized === '0' || normalized === 'false' || normalized === 'off' || normalized === 'no') return false
  if (normalized === '1' || normalized === 'true' || normalized === 'on' || normalized === 'yes') return true
  return defaultValue
}

function parseDaemonArgs(args, env = process.env) {
  let path
  let scanIntervalMs
  let harnesses = [...SUPPORTED_SCAN_HARNESSES]
  let t3AcpScan = envFlagEnabled(env.AGENTDECK_T3_ACP_SCAN, true)

  for (let i = 0; i < args.length; i++) {
    const arg = args[i]
    if (arg === '--socket' && i + 1 < args.length) {
      path = args[++i]
    } else if (arg === '--scan-interval-ms' && i + 1 < args.length) {
      const parsed = Number.parseInt(args[++i], 10)
      if (Number.isFinite(parsed) && parsed >= 100) scanIntervalMs = parsed
    } else if (arg === '--harnesses' && i + 1 < args.length) {
      const raw = args[++i].trim()
      if (!raw || raw === 'none') {
        harnesses = []
      } else {
        harnesses = raw
          .split(',')
          .map(s => s.trim())
          .filter(s => SUPPORTED_SCAN_HARNESSES.has(s))
      }
    } else if (arg === '--no-t3-acp') {
      t3AcpScan = false
    } else if (arg === '--t3-acp') {
      t3AcpScan = true
    }
  }

  return { path, scanIntervalMs, harnesses, t3AcpScan }
}

async function runDaemon(args) {
  try {
    const { t3AcpScan, ...options } = parseDaemonArgs(args)
    if (process.platform === 'darwin' && options.harnesses.length > 0) {
      const [{ buildDarwinHostScanners }, t3AgyModule] = await Promise.all([
        import('./agentdeck-fast-scanners.mjs'),
        t3AcpScan && options.harnesses.includes('agy') ? import('./agentdeck-t3-agy.mjs') : Promise.resolve(null),
      ])
      const fast = buildDarwinHostScanners({
        harnesses: options.harnesses,
        t3AcpScan,
        scanIntervalMs: options.scanIntervalMs,
        createT3AgyScanner: t3AgyModule?.createT3AgyScanner,
      })
      options.harnesses = fast.harnesses
      options.scanners = fast.scanners
    } else if (t3AcpScan && options.harnesses.includes('agy')) {
      const { createT3AgyScanner } = await import('./agentdeck-t3-agy.mjs')
      options.scanners = [createT3AgyScanner()]
    }
    await serve({ ...options, parentInput: process.stdin })
  } catch (error) {
    const code = error?.code ?? 'LISTEN_FAILED'
    process.stderr.write(
      `${JSON.stringify({ agentdeck_error: code, message: error?.message ?? String(error) })}\n`,
    )
    process.exitCode = code === 'EADDRINUSE' ? 75 : 1
    return
  }
  // A slow external CLI scan must not outlive the parent pipe.
  process.exit(0)
}

async function readStdinText() {
  let raw = ''
  process.stdin.setEncoding('utf8')
  for await (const chunk of process.stdin) {
    raw += chunk
  }
  return raw
}

// Bind confirmation to the exact operations, including proposed content that must
// stay in this process. Never deserialize a client-supplied plan for applyPlan.
async function reviewedSetup(request) {
  const options = buildSetupRpcOptions(request)
  // Replay the preview clock, so the engine derives the directory under the
  // configured home. The client path is only ever used for comparison.
  const preview = request.action.startsWith('preview-')
  const instant = preview ? Date.now() : Number(String(request.previewToken).split('.')[0])
  const date = new Date(instant)
  if (!Number.isFinite(date.getTime())) throw new Error('预览已失效，请重新预览。')
  options.now = () => date
  const plan = request.action.endsWith('-setup') ? await planSetup(options) : await planUninstall(options)
  const digest = createHash('sha256').update(JSON.stringify({
    ...plan, files: plan.files.map(file => ({ ...file })),
  })).digest('hex')
  const previewToken = instant + '.' + digest
  if (preview) return { ...serializeSetupPlan(plan), previewToken }
  if (previewToken !== request.previewToken || plan.backupDir !== request.backupDir || plan.hasErrors || !plan.hasChanges) {
    throw Object.assign(new Error('配置已变化，请重新预览后再确认。'), { code: 'STALE_PREVIEW' })
  }
  if (plan.needsBackup) {
    await mkdir(dirname(plan.backupDir), { recursive: true, mode: 0o700 })
    try {
      await mkdir(plan.backupDir, { mode: 0o700 })
    } catch {
      throw Object.assign(new Error('无法创建独立备份目录，请检查目录权限并重新预览。'), { code: 'STALE_PREVIEW' })
    }
  }
  const applied = await applyPlan(plan)
  return {
    plan: serializeSetupPlan(plan),
    applied: serializeSetupApplied(applied),
    inspection: serializeSetupInspection(await inspectAll(options)),
  }
}

async function runSetupRpc() {
  const raw = await readStdinText()
  const request = raw.trim() ? JSON.parse(raw) : {}
  if (['preview-setup', 'confirm-setup', 'preview-uninstall', 'confirm-uninstall'].includes(request.action)) {
    const response = await reviewedSetup(request)
    // Even non-DSH settings can contain credentials or parser excerpts.
    const json = JSON.stringify(response, (key, value) => ['content', 'reason'].includes(key) ? undefined : value)
    process.stdout.write(json + '\n')
    return
  }
  const response = await executeSetupRpc(request)
  process.stdout.write(`${JSON.stringify(response)}\n`)
}

const [mode, ...rest] = process.argv.slice(2)
try {
  if (mode === 'daemon') {
    await runDaemon(rest)
  } else if (mode === 'setup-rpc') {
    await runSetupRpc()
  } else {
    throw new Error('Usage: agentdeck-monitor-host.mjs <daemon|setup-rpc> [options]')
  }
} catch (error) {
  process.stderr.write(`${error?.message ?? String(error)}\n`)
  process.exitCode = error?.code === 'STALE_PREVIEW' ? 75 : 1
}
