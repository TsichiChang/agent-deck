function escapeHtml(value) {
  if (value === null || value === undefined) return ''
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

const STATUS_BADGE_COLORS = {
  passed: '#15803d',
  failed: '#b91c1c',
  skipped: '#a16207',
  not_started: '#6b7280',
  interrupted: '#9a3412',
  environment_error: '#7e22ce',
  flaky: '#b45309',
  suite_missing: '#991b1b',
  discovery_failure: '#991b1b',
  empty_suite: '#6b7280',
  filtered_out: '#6b7280',
  incomplete: '#9a3412',
}

function renderStatusBadge(status) {
  const color = STATUS_BADGE_COLORS[status] ?? '#374151'
  return `<span class="badge" style="background:${color}">${escapeHtml(status)}</span>`
}

function renderAttemptsHtml(attempts) {
  if (!Array.isArray(attempts) || attempts.length === 0) {
    return '<p class="muted">No execution attempts recorded.</p>'
  }
  const items = attempts.map(a => {
    const meta = [
      `status=${a.status}`,
      a.failureKind ? `kind=${a.failureKind}` : null,
      a.durationMs !== null && a.durationMs !== undefined ? `${a.durationMs}ms` : null,
      a.step ? `step=${a.step}` : null,
      a.xcresultPath ? `xcresult=${a.xcresultPath}` : null,
    ].filter(Boolean).join(' · ')
    const logBlock = a.sanitizedLog
      ? `<pre class="log">${escapeHtml(a.sanitizedLog)}</pre>`
      : ''
    return `<li><strong>Attempt #${escapeHtml(a.attempt)}</strong> — ${escapeHtml(meta)}${logBlock}</li>`
  })
  return `<ol class="attempts">${items.join('\n')}</ol>`
}

function renderCaseDetailCard(c) {
  const interruptionHtml = c.interruptionEvidence
    ? `<div class="kv"><strong>Interruption Evidence:</strong> startedAt=${escapeHtml(c.interruptionEvidence.startedAt ?? 'unknown')}, missingFinishEvent=${escapeHtml(c.interruptionEvidence.missingFinishEvent)}, exitCode=${escapeHtml(c.interruptionEvidence.processExitCode ?? 'null')}, signal=${escapeHtml(c.interruptionEvidence.processSignal ?? 'none')}</div>`
    : ''
  const skipHtml = c.skipReason
    ? `<div class="kv"><strong>Skip Reason:</strong> ${escapeHtml(c.skipReason)}</div>`
    : ''
  const xcresultHtml = c.xcresultPath
    ? `<div class="kv"><strong>Xcode Result Bundle:</strong> <code>${escapeHtml(c.xcresultPath)}</code></div>`
    : ''
  const screenshotList = Array.isArray(c.screenshots) && c.screenshots.length > 0
    ? c.screenshots
    : (c.screenshotPath ? [c.screenshotPath] : [])
  const screenshotsHtml = screenshotList.length > 0
    ? `<div class="kv"><strong>Test Window Screenshots:</strong> ${screenshotList.map(p => `<code>${escapeHtml(p)}</code>`).join(' · ')}</div>`
    : ''
  return `<article class="case-card" data-case-id="${escapeHtml(c.id)}" data-case-status="${escapeHtml(c.status)}">
  <header class="case-card-header">
    <div>${renderStatusBadge(c.status)} <code>${escapeHtml(c.id)}</code></div>
    <div class="meta">suite: <strong>${escapeHtml(c.suite)}</strong> · layer: <strong>${escapeHtml(c.layer)}</strong></div>
  </header>
  <div class="kv"><strong>Scenario:</strong> ${escapeHtml(c.scenario)}</div>
  <div class="kv"><strong>Step:</strong> ${escapeHtml(c.step)}</div>
  <div class="kv"><strong>Expected:</strong> ${escapeHtml(c.expected ?? '—')}</div>
  <div class="kv"><strong>Actual:</strong> ${escapeHtml(c.actual ?? '—')}</div>
  ${skipHtml}
  ${interruptionHtml}
  ${xcresultHtml}
  ${screenshotsHtml}
  <div class="kv"><strong>Reproduce:</strong> <code class="repro">${escapeHtml(c.reproduceCommand)}</code></div>
  <div class="kv"><strong>Attempts (${escapeHtml((c.attempts ?? []).length)}):</strong>${renderAttemptsHtml(c.attempts)}</div>
  ${c.sanitizedLog ? `<details open><summary>Sanitized Log</summary><pre class="log">${escapeHtml(c.sanitizedLog)}</pre></details>` : ''}
</article>`
}

export function renderHtmlReport(report) {
  const summary = report.summary ?? {
    total: 0,
    passed: 0,
    failed: 0,
    skipped: 0,
    not_started: 0,
    interrupted: 0,
    environment_error: 0,
    flaky: 0,
    suitesTotal: 0,
    suitesPassed: 0,
    suitesFailed: 0,
    suitesMissing: 0,
  }

  const suiteRows = (report.suites ?? []).map(s => `<tr data-suite-id="${escapeHtml(s.id)}" data-suite-status="${escapeHtml(s.status)}">
  <td><code>${escapeHtml(s.id)}</code></td>
  <td>${escapeHtml(s.layer)}</td>
  <td>${renderStatusBadge(s.status)}</td>
  <td>${escapeHtml(s.expectedCases)}</td>
  <td>${escapeHtml(s.counts?.passed ?? 0)}</td>
  <td>${escapeHtml(s.counts?.failed ?? 0)}</td>
  <td>${escapeHtml(s.counts?.skipped ?? 0)}</td>
  <td>${escapeHtml(s.counts?.not_started ?? 0)}</td>
  <td>${escapeHtml(s.counts?.interrupted ?? 0)}</td>
  <td>${escapeHtml(s.counts?.environment_error ?? 0)}</td>
  <td>${escapeHtml(s.counts?.flaky ?? 0)}</td>
  <td>${escapeHtml(s.exitCode ?? '—')}${s.signal ? ` (${escapeHtml(s.signal)})` : ''}</td>
  <td>${escapeHtml(s.reason ?? '')}</td>
</tr>`).join('\n')

  const nonPassedCases = (report.cases ?? []).filter(c => c.status !== 'passed')
  const detailsSection = nonPassedCases.length > 0
    ? nonPassedCases.map(renderCaseDetailCard).join('\n')
    : '<p class="muted">All executed cases passed with zero failures, skips, interruptions, or flakes.</p>'

  const allCaseRows = (report.cases ?? []).map(c => `<tr data-case-id="${escapeHtml(c.id)}" data-case-status="${escapeHtml(c.status)}">
  <td>${renderStatusBadge(c.status)}</td>
  <td>${escapeHtml(c.suite)}</td>
  <td>${escapeHtml(c.layer)}</td>
  <td><code>${escapeHtml(c.scenario)}</code></td>
  <td>${escapeHtml((c.attempts ?? []).length)}</td>
  <td>${escapeHtml(c.durationMs ?? 0)}ms</td>
  <td>${escapeHtml(c.skipReason ?? c.actual ?? '')}</td>
</tr>`).join('\n')

  const xcresultPaths = Array.isArray(report.artifacts?.xcresultPaths) ? report.artifacts.xcresultPaths : []
  const xcresultSummaryHtml = xcresultPaths.length > 0
    ? `<p class="muted">Xcode Result Bundles: ${xcresultPaths.map(p => `<code>${escapeHtml(p)}</code>`).join(' · ')}</p>`
    : ''

  return `<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>AgentDeck Test Report — ${escapeHtml(report.overallStatus)}</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; margin: 24px; color: #111827; background: #f9fafb; }
  h1, h2 { margin-top: 24px; }
  .summary-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(130px, 1fr)); gap: 12px; margin: 16px 0; }
  .stat { background: #fff; border: 1px solid #e5e7eb; border-radius: 8px; padding: 12px; }
  .stat-label { font-size: 12px; color: #6b7280; text-transform: uppercase; }
  .stat-value { font-size: 24px; font-weight: 700; margin-top: 4px; }
  .badge { display: inline-block; color: #fff; font-size: 12px; font-weight: 600; padding: 2px 8px; border-radius: 999px; }
  table { width: 100%; border-collapse: collapse; background: #fff; border: 1px solid #e5e7eb; margin: 12px 0; font-size: 13px; }
  th, td { text-align: left; padding: 8px 10px; border-bottom: 1px solid #e5e7eb; vertical-align: top; }
  th { background: #f3f4f6; font-weight: 600; }
  .case-card { background: #fff; border: 1px solid #e5e7eb; border-radius: 8px; padding: 14px; margin: 12px 0; }
  .case-card-header { display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 8px; margin-bottom: 8px; }
  .kv { margin: 4px 0; font-size: 13px; }
  .log { background: #111827; color: #f3f4f6; padding: 10px; border-radius: 6px; overflow-x: auto; font-size: 12px; white-space: pre-wrap; word-break: break-word; }
  .repro { background: #f3f4f6; padding: 2px 6px; border-radius: 4px; }
  .muted { color: #6b7280; }
  .attempts { margin: 6px 0 0 20px; padding: 0; }
</style>
</head>
<body
  data-overall-status="${escapeHtml(report.overallStatus)}"
  data-exit-code="${escapeHtml(report.exitCode)}"
  data-total="${escapeHtml(summary.total)}"
  data-passed="${escapeHtml(summary.passed)}"
  data-failed="${escapeHtml(summary.failed)}"
  data-skipped="${escapeHtml(summary.skipped)}"
  data-not-started="${escapeHtml(summary.not_started)}"
  data-interrupted="${escapeHtml(summary.interrupted)}"
  data-environment-error="${escapeHtml(summary.environment_error)}"
  data-flaky="${escapeHtml(summary.flaky)}"
  data-suites-missing="${escapeHtml(summary.suitesMissing)}"
>
  <h1>AgentDeck Test Report ${renderStatusBadge(report.overallStatus)}</h1>
  <p class="muted">
    Commit: <code>${escapeHtml(report.commit)}</code> ·
    Selection: <code>suites=[${escapeHtml((report.selection?.suites ?? []).join(', '))}] filter=${escapeHtml(report.selection?.filter ?? 'none')}</code> ·
    Redacted: <strong>${escapeHtml(String(Boolean(report.redacted)))}</strong> ·
    Generated: ${escapeHtml(report.generatedAt ?? '')}
  </p>
  ${xcresultSummaryHtml}

  <section class="summary-grid" aria-label="Summary">
    <div class="stat"><div class="stat-label">Total</div><div class="stat-value">${escapeHtml(summary.total)}</div></div>
    <div class="stat"><div class="stat-label">Passed</div><div class="stat-value">${escapeHtml(summary.passed)}</div></div>
    <div class="stat"><div class="stat-label">Failed</div><div class="stat-value">${escapeHtml(summary.failed)}</div></div>
    <div class="stat"><div class="stat-label">Skipped</div><div class="stat-value">${escapeHtml(summary.skipped)}</div></div>
    <div class="stat"><div class="stat-label">Not Started</div><div class="stat-value">${escapeHtml(summary.not_started)}</div></div>
    <div class="stat"><div class="stat-label">Interrupted</div><div class="stat-value">${escapeHtml(summary.interrupted)}</div></div>
    <div class="stat"><div class="stat-label">Env Error</div><div class="stat-value">${escapeHtml(summary.environment_error)}</div></div>
    <div class="stat"><div class="stat-label">Flaky</div><div class="stat-value">${escapeHtml(summary.flaky)}</div></div>
  </section>

  <h2>Suites (${escapeHtml(summary.suitesTotal)})</h2>
  <table>
    <thead>
      <tr>
        <th>Suite</th>
        <th>Layer</th>
        <th>Status</th>
        <th>Expected</th>
        <th>Pass</th>
        <th>Fail</th>
        <th>Skip</th>
        <th>Not Started</th>
        <th>Interrupted</th>
        <th>Env Error</th>
        <th>Flaky</th>
        <th>Exit</th>
        <th>Reason</th>
      </tr>
    </thead>
    <tbody>
      ${suiteRows}
    </tbody>
  </table>

  <h2>Non-Passing &amp; Diagnostic Case Details (${escapeHtml(nonPassedCases.length)})</h2>
  <section id="case-details">
    ${detailsSection}
  </section>

  <h2>All Cases (${escapeHtml((report.cases ?? []).length)})</h2>
  <table>
    <thead>
      <tr>
        <th>Status</th>
        <th>Suite</th>
        <th>Layer</th>
        <th>Scenario</th>
        <th>Attempts</th>
        <th>Duration</th>
        <th>Detail</th>
      </tr>
    </thead>
    <tbody>
      ${allCaseRows}
    </tbody>
  </table>
</body>
</html>
`
}
