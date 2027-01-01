import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'

const repoRoot = fileURLToPath(new URL('../..', import.meta.url))
const driverPath = fileURLToPath(new URL('./hermes-plugin-driver.py', import.meta.url))
const bundledAdapterPath = fileURLToPath(
  new URL('../../Vendor/agent-monitor/src/adapters/hermes.py', import.meta.url),
)

export function translateHermesNativeScenario(scenario) {
  const payload = JSON.stringify({
    adapterPath: bundledAdapterPath,
    scenario,
  })

  const run = spawnSync('python3', ['-I', driverPath], {
    cwd: repoRoot,
    input: payload,
    encoding: 'utf8',
    maxBuffer: 32 * 1024 * 1024,
    timeout: 15000,
  })

  if (run.error) {
    throw new Error(`Failed to execute python3 Hermes adapter driver: ${run.error.message}`)
  }
  if (run.status !== 0) {
    throw new Error(
      `Hermes adapter driver exited with status ${run.status}: ${(run.stderr || run.stdout || '').trim()}`,
    )
  }

  return JSON.parse(run.stdout)
}
