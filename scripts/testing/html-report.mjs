import { renderScenarioCoverageHtmlSection } from './scenario-coverage-checker.mjs'
import { renderSwiftCoverageHtmlSection } from './swift-coverage.mjs'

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
  collected: '#15803d',
  uncollected: '#b91c1c',
  measured: '#15803d',
  not_applicable: '#6b7280',
  unavailable: '#9a3412',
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

function renderVisualDiffsHtml(visualDiffs) {
  if (!Array.isArray(visualDiffs) || visualDiffs.length === 0) return ''
  const cards = visualDiffs.map(v => {
    const ratio = v.totalPixels > 0
      ? `${((v.changedPixels / v.totalPixels) * 100).toFixed(3)}%`
      : '—'
    const envHtml = v.environmentMismatch
      ? `<div class="kv"><strong>Environment Mismatch:</strong> ${escapeHtml(v.environmentMismatch)}</div>`
      : ''
    const reproHtml = v.reproduceCommand
      ? `<div class="kv"><strong>Visual Reproduce:</strong> <code class="repro">${escapeHtml(v.reproduceCommand)}</code></div>`
      : ''
    const panels = [
      { label: 'Baseline', path: v.baselinePath },
      { label: 'Actual', path: v.actualPath },
      { label: 'Diff', path: v.diffPath },
    ].map(p => {
      if (!p.path) {
        return `<figure class="visual-panel"><figcaption>${escapeHtml(p.label)}</figcaption><div class="muted">Not available</div></figure>`
      }
      const relativeHref = p.path.startsWith('.build/test-results/')
        ? p.path.slice('.build/test-results/'.length)
        : p.path
      return `<figure class="visual-panel">
        <figcaption>${escapeHtml(p.label)} · <code>${escapeHtml(p.path)}</code></figcaption>
        <a href="${escapeHtml(relativeHref)}" target="_blank" rel="noopener"><img src="${escapeHtml(relativeHref)}" alt="${escapeHtml(`${v.snapshotName} ${p.label}`)}" loading="lazy"></a>
      </figure>`
    }).join('\n')
    return `<div class="visual-diff-card" data-visual-diff="${escapeHtml(v.snapshotName)}" data-visual-status="${escapeHtml(v.status)}">
      <div class="kv"><strong>Visual Snapshot:</strong> <code>${escapeHtml(v.snapshotName)}</code> ${renderStatusBadge(v.status === 'mismatch' ? 'failed' : v.status)} · Changed pixels: <strong>${escapeHtml(v.changedPixels)}</strong> / ${escapeHtml(v.totalPixels)} (${escapeHtml(ratio)})</div>
      ${envHtml}
      ${reproHtml}
      <div class="visual-grid">${panels}</div>
    </div>`
  }).join('\n')
  return `<div class="visual-diffs-section">${cards}</div>`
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
  const turnHtml = c.turnId
    ? `<div class="kv"><strong>Turn:</strong> <code>${escapeHtml(c.turnId)}</code></div>`
    : ''
  const checkLocationHtml = c.checkLocation
    ? `<div class="kv"><strong>Check Location:</strong> <code>${escapeHtml(c.checkLocation)}</code></div>`
    : ''
  const visualDiffsHtml = renderVisualDiffsHtml(c.visualDiffs)
  return `<article class="case-card" data-case-id="${escapeHtml(c.id)}" data-case-status="${escapeHtml(c.status)}">
  <header class="case-card-header">
    <div>${renderStatusBadge(c.status)} <code>${escapeHtml(c.id)}</code></div>
    <div class="meta">suite: <strong>${escapeHtml(c.suite)}</strong> · layer: <strong>${escapeHtml(c.layer)}</strong></div>
  </header>
  <div class="kv"><strong>Scenario:</strong> ${escapeHtml(c.scenario)}</div>
  <div class="kv"><strong>Step:</strong> ${escapeHtml(c.step)}</div>
  ${turnHtml}
  ${checkLocationHtml}
  <div class="kv"><strong>Expected:</strong> ${escapeHtml(c.expected ?? '—')}</div>
  <div class="kv"><strong>Actual:</strong> ${escapeHtml(c.actual ?? '—')}</div>
  ${skipHtml}
  ${interruptionHtml}
  ${xcresultHtml}
  ${screenshotsHtml}
  ${visualDiffsHtml}
  <div class="kv"><strong>Reproduce:</strong> <code class="repro">${escapeHtml(c.reproduceCommand)}</code></div>
  <div class="kv"><strong>Attempts (${escapeHtml((c.attempts ?? []).length)}):</strong>${renderAttemptsHtml(c.attempts)}</div>
  ${c.sanitizedLog ? `<details open><summary>Sanitized Log</summary><pre class="log">${escapeHtml(c.sanitizedLog)}</pre></details>` : ''}
</article>`
}

function formatCoveragePct(pct) {
  if (pct === null || pct === undefined) return '—'
  return `${pct}%`
}

function formatLineNumberList(lines, maxItems = 24) {
  if (!Array.isArray(lines) || lines.length === 0) return '—'
  if (lines.length <= maxItems) return lines.join(', ')
  return `${lines.slice(0, maxItems).join(', ')} (+${lines.length - maxItems} more)`
}

function renderNodeCoverageSection(nodeCov) {
  if (!nodeCov) return ''
  const biz = nodeCov.summary?.business ?? {}
  const newLines = nodeCov.newBusinessLines ?? {}
  const byRole = nodeCov.summary?.byRole ?? {}
  const nonBiz = nodeCov.summary?.nonBusiness ?? {}
  const dedup = nodeCov.summary?.deduplication ?? {}

  const roleRows = Object.entries(byRole).map(([roleKey, role]) => `<tr data-coverage-role="${escapeHtml(roleKey)}">
  <td><strong>${escapeHtml(role.label ?? roleKey)}</strong></td>
  <td>${renderStatusBadge(role.status ?? 'uncollected')}</td>
  <td>${escapeHtml(role.collectedCount ?? 0)} / ${escapeHtml(role.moduleCount ?? 0)}</td>
  <td>${escapeHtml(role.coveredLines ?? 0)}</td>
  <td>${escapeHtml(role.executableLines ?? 0)}</td>
  <td>${escapeHtml(role.uncoveredLines ?? 0)}</td>
  <td>${escapeHtml(formatCoveragePct(role.lineCoveragePct))}</td>
  <td>${escapeHtml(role.targetPct ?? 90)}%</td>
  <td>${escapeHtml(formatCoveragePct(role.gapToTargetPct))}</td>
</tr>`).join('\n')

  const moduleRows = (nodeCov.modules ?? []).map(m => `<tr data-coverage-module="${escapeHtml(m.path)}" data-coverage-status="${escapeHtml(m.status)}">
  <td><code>${escapeHtml(m.path)}</code></td>
  <td>${escapeHtml(m.roleLabel ?? m.role ?? '—')}</td>
  <td>${renderStatusBadge(m.status)}</td>
  <td>${escapeHtml(m.coveredLines)}</td>
  <td>${escapeHtml(m.executableLines)}</td>
  <td>${escapeHtml(m.uncoveredLines)}</td>
  <td>${escapeHtml(formatCoveragePct(m.lineCoveragePct))}</td>
  <td>${escapeHtml(formatCoveragePct(m.gapToTargetPct))}</td>
  <td><code>${escapeHtml(formatLineNumberList(m.uncoveredLineNumbers))}</code>${m.uncollectedReason ? `<div class="muted">${escapeHtml(m.uncollectedReason)}</div>` : ''}</td>
</tr>`).join('\n')

  const newLinesSummary = newLines.status === 'not_applicable'
    ? `<p class="muted"><strong>New / Modified Business Lines (base: <code>${escapeHtml(newLines.baseRef ?? 'none')}</code>):</strong> ${renderStatusBadge('not_applicable')} — ${escapeHtml(newLines.reason ?? 'Zero new executable business lines')} (target ${escapeHtml(newLines.targetPct ?? 85)}%)</p>`
    : newLines.status === 'unavailable'
      ? `<p class="muted"><strong>New / Modified Business Lines (base: <code>${escapeHtml(newLines.baseRef ?? 'none')}</code>):</strong> ${renderStatusBadge('unavailable')} — ${escapeHtml(newLines.reason ?? 'Diff unavailable')}</p>`
      : `<p><strong>New / Modified Business Lines (base: <code>${escapeHtml(newLines.baseRef ?? 'HEAD')}</code>):</strong> ${renderStatusBadge(newLines.status)} ${escapeHtml(newLines.coveredLines ?? 0)} / ${escapeHtml(newLines.executableLines ?? 0)} (${escapeHtml(formatCoveragePct(newLines.lineCoveragePct))}, target ${escapeHtml(newLines.targetPct ?? 85)}%, gap ${escapeHtml(formatCoveragePct(newLines.gapToTargetPct))})</p>`

  return `
  <section id="node-coverage" data-coverage-language="node" data-coverage-status="${escapeHtml(nodeCov.status)}">
    <h2>Node Business Coverage ${renderStatusBadge(nodeCov.status)}</h2>
    <p class="muted">
      Core Business Target: <strong>${escapeHtml(nodeCov.targets?.coreBusinessPct ?? 90)}%</strong> ·
      New Business Target: <strong>${escapeHtml(nodeCov.targets?.newBusinessPct ?? 85)}%</strong> ·
      Deduplicated Copies: <strong>${escapeHtml(dedup.deduplicatedCopyEntries ?? 0)}</strong> ·
      Reproduce: <code class="repro">${escapeHtml(nodeCov.reproduceCommand ?? '')}</code>
    </p>
    <div class="summary-grid" aria-label="Node Coverage Summary">
      <div class="stat"><div class="stat-label">Business Coverage</div><div class="stat-value">${escapeHtml(formatCoveragePct(biz.lineCoveragePct))}</div></div>
      <div class="stat"><div class="stat-label">Covered Lines</div><div class="stat-value">${escapeHtml(biz.coveredLines ?? 0)}</div></div>
      <div class="stat"><div class="stat-label">Executable Lines</div><div class="stat-value">${escapeHtml(biz.executableLines ?? 0)}</div></div>
      <div class="stat"><div class="stat-label">Uncovered Lines</div><div class="stat-value">${escapeHtml(biz.uncoveredLines ?? 0)}</div></div>
      <div class="stat"><div class="stat-label">Gap to ${escapeHtml(biz.targetPct ?? 90)}%</div><div class="stat-value">${escapeHtml(formatCoveragePct(biz.gapToTargetPct))}</div></div>
      <div class="stat"><div class="stat-label">Uncollected Modules</div><div class="stat-value">${escapeHtml(biz.uncollectedCount ?? 0)}</div></div>
    </div>
    ${newLinesSummary}
    <h3>By Role</h3>
    <table>
      <thead>
        <tr>
          <th>Role</th>
          <th>Status</th>
          <th>Collected Modules</th>
          <th>Covered</th>
          <th>Executable</th>
          <th>Uncovered</th>
          <th>Coverage</th>
          <th>Target</th>
          <th>Gap</th>
        </tr>
      </thead>
      <tbody>
        ${roleRows}
      </tbody>
    </table>
    <h3>AgentDeck-Owned Business Modules</h3>
    <table>
      <thead>
        <tr>
          <th>Module</th>
          <th>Role</th>
          <th>Status</th>
          <th>Covered</th>
          <th>Executable</th>
          <th>Uncovered</th>
          <th>Coverage</th>
          <th>Gap to 90%</th>
          <th>Uncovered Lines</th>
        </tr>
      </thead>
      <tbody>
        ${moduleRows}
      </tbody>
    </table>
    <h3>Non-Business Node Categories (Excluded from Business Denominator)</h3>
    <table>
      <thead>
        <tr>
          <th>Category</th>
          <th>Collected / Total Modules</th>
          <th>Covered</th>
          <th>Executable</th>
          <th>Uncovered</th>
          <th>Coverage</th>
        </tr>
      </thead>
      <tbody>
        <tr>
          <td>Upstream Vendored (<code>Vendor/agent-monitor/src, bin</code>)</td>
          <td>${escapeHtml(nonBiz.upstream?.collectedCount ?? 0)} / ${escapeHtml(nonBiz.upstream?.moduleCount ?? 0)}</td>
          <td>${escapeHtml(nonBiz.upstream?.coveredLines ?? 0)}</td>
          <td>${escapeHtml(nonBiz.upstream?.executableLines ?? 0)}</td>
          <td>${escapeHtml(nonBiz.upstream?.uncoveredLines ?? 0)}</td>
          <td>${escapeHtml(formatCoveragePct(nonBiz.upstream?.lineCoveragePct))}</td>
        </tr>
        <tr>
          <td>Generated (<code>validators.cjs</code>)</td>
          <td>${escapeHtml(nonBiz.generated?.collectedCount ?? 0)} / ${escapeHtml(nonBiz.generated?.moduleCount ?? 0)}</td>
          <td>${escapeHtml(nonBiz.generated?.coveredLines ?? 0)}</td>
          <td>${escapeHtml(nonBiz.generated?.executableLines ?? 0)}</td>
          <td>${escapeHtml(nonBiz.generated?.uncoveredLines ?? 0)}</td>
          <td>${escapeHtml(formatCoveragePct(nonBiz.generated?.lineCoveragePct))}</td>
        </tr>
        <tr>
          <td>Dependencies (<code>node_modules</code>)</td>
          <td colspan="5">Ignored (${escapeHtml(nonBiz.dependencies?.ignoredScriptCount ?? 0)} script entries)</td>
        </tr>
      </tbody>
    </table>
  </section>`
}

function renderAffectedSelectionSection(selection) {
  if (!selection || selection.mode !== 'affected') return ''
  const isPartial = Boolean(selection.isPartial)
  const isFallback = Boolean(selection.fallback)
  const bannerTitle = isFallback
    ? 'Affected Mode — Conservative Fallback (Complete L1–L3 + Node, NOT a Full-Suite Pass Proof)'
    : 'Affected Mode — Partial Scope Run (NOT a Full-Suite Pass Proof)'
  const changedRows = (selection.changedFiles ?? []).map(f => {
    const pathText = f.oldPath ? `${f.oldPath} -> ${f.path}` : f.path
    return `<tr>
  <td><code>${escapeHtml(pathText)}</code></td>
  <td>${escapeHtml((f.statuses ?? []).join(', '))}</td>
  <td>${escapeHtml((f.sources ?? []).join(', '))}</td>
</tr>`
  }).join('\n')

  const matchedRuleItems = (selection.matchedRules ?? []).map(
    r => `<li><code>${escapeHtml(r.id)}</code>: ${escapeHtml(r.description)} (<code>${escapeHtml((r.files ?? []).join(', '))}</code>)</li>`,
  ).join('\n')

  const reasonItems = (selection.rationale?.reasons ?? []).map(
    reason => `<li>${escapeHtml(reason)}</li>`,
  ).join('\n')

  const l4Rows = (selection.recommendedL4 ?? []).map(wf => `<tr>
  <td><strong>${escapeHtml(wf.priority ?? 'P1')}</strong></td>
  <td><code>${escapeHtml(wf.id)}</code></td>
  <td>${escapeHtml(wf.title ?? '')}</td>
  <td><code class="repro">${escapeHtml(wf.command ?? '')}</code></td>
  <td>Not auto-launched</td>
</tr>`).join('\n')

  return `
  <section id="affected-selection" class="affected-banner" data-selection-mode="affected" data-is-partial="${escapeHtml(String(isPartial))}" data-full-pass-proof="false">
    <h2>${escapeHtml(bannerTitle)}</h2>
    <p>
      <strong>Scope:</strong> <code>${escapeHtml(selection.scope ?? (isPartial ? 'partial' : 'fallback_full_daily'))}</code> ·
      <strong>isPartial:</strong> <code>${escapeHtml(String(isPartial))}</code> ·
      <strong>fullPassProof:</strong> <code>false</code> ·
      <strong>Base:</strong> <code>${escapeHtml(selection.baseRef ?? 'unavailable')}</code>${selection.mergeBase ? ` (<code>${escapeHtml(String(selection.mergeBase).slice(0, 12))}</code>)` : ''}
    </p>
    ${selection.fallbackReason ? `<p><strong>Fallback Reason:</strong> ${escapeHtml(selection.fallbackReason)}</p>` : ''}
    ${selection.rationale?.summary ? `<p><strong>Rationale:</strong> ${escapeHtml(selection.rationale.summary)}</p>` : ''}
    ${reasonItems ? `<ul>${reasonItems}</ul>` : ''}
    ${matchedRuleItems ? `<h3>Matched Rules</h3><ul>${matchedRuleItems}</ul>` : ''}
    <h3>Changed Files (${escapeHtml((selection.changedFiles ?? []).length)})</h3>
    ${changedRows
      ? `<table><thead><tr><th>Path</th><th>Status</th><th>Source</th></tr></thead><tbody>${changedRows}</tbody></table>`
      : '<p class="muted">No changed files detected.</p>'}
    <h3>Recommended Explicit L4 Desktop Workflows (Not Auto-Launched)</h3>
    ${l4Rows
      ? `<table><thead><tr><th>Priority</th><th>Workflow</th><th>Description</th><th>Explicit Command</th><th>Execution</th></tr></thead><tbody>${l4Rows}</tbody></table>`
      : '<p class="muted">No L4 workflows recommended for this change set (L4 is never auto-launched in affected mode).</p>'}
  </section>`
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

  const swiftCoverageSection = report.coverage?.swift
    ? renderSwiftCoverageHtmlSection(report.coverage.swift)
    : ''
  const scenarioCoverageSection = report.scenarioCoverage
    ? renderScenarioCoverageHtmlSection(report.scenarioCoverage)
    : ''
  const affectedSection = renderAffectedSelectionSection(report.selection)
  const selectionMode = report.selection?.mode ?? 'full'
  const isPartial = Boolean(report.selection?.isPartial)
  const fullPassProof = report.selection?.mode === 'affected'
    ? false
    : (report.selection?.fullPassProof !== false && !isPartial)
  const xcresultPaths = Array.isArray(report.artifacts?.xcresultPaths) ? report.artifacts.xcresultPaths : []
  const xcresultSummaryHtml = xcresultPaths.length > 0
    ? `<p class="muted">Xcode Result Bundles: ${xcresultPaths.map(p => `<code>${escapeHtml(p)}</code>`).join(' · ')}</p>`
    : ''
  const scenarioMeta = report.scenarioMetadata
  const scenarioMetaHtml = scenarioMeta
    ? `<p class="muted" data-scenario-id="${escapeHtml(scenarioMeta.scenarioId)}">
    Scenario: <code>${escapeHtml(scenarioMeta.scenarioId)}</code> ·
    Harness: <code>${escapeHtml(scenarioMeta.harness)}</code> ·
    Entry: <code>${escapeHtml(scenarioMeta.entryMethod)}</code> ·
    Native Adapter Coverage: <strong>${escapeHtml(scenarioMeta.countsTowardNativeCoverage ? 'yes' : 'no')}</strong> ·
    Check Locations: ${(scenarioMeta.checkLocations ?? []).map(loc => `<code>${escapeHtml(loc)}</code>`).join(', ')} ·
    Monitor Protocol: <code>v${escapeHtml(scenarioMeta.monitorProtocolVersion)}</code>
  </p>`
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
  .affected-banner { background: #fffbeb; border: 2px solid #d97706; border-radius: 8px; padding: 16px; margin: 16px 0; }
  .affected-banner h2 { margin-top: 0; color: #92400e; }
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
  .visual-diff-card { background: #f8fafc; border: 1px solid #cbd5e1; border-radius: 8px; padding: 10px; margin: 10px 0; }
  .visual-grid { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 10px; margin-top: 8px; }
  .visual-panel { margin: 0; background: #fff; border: 1px solid #e5e7eb; border-radius: 6px; padding: 8px; }
  .visual-panel figcaption { font-size: 11px; color: #374151; margin-bottom: 6px; word-break: break-all; }
  .visual-panel img { width: 100%; height: auto; border: 1px solid #e5e7eb; border-radius: 4px; display: block; }
</style>
</head>
<body
  data-overall-status="${escapeHtml(report.overallStatus)}"
  data-exit-code="${escapeHtml(report.exitCode)}"
  data-selection-mode="${escapeHtml(selectionMode)}"
  data-is-partial="${escapeHtml(String(isPartial))}"
  data-full-pass-proof="${escapeHtml(String(fullPassProof))}"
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
    Selection: <code>mode=${escapeHtml(selectionMode)} suites=[${escapeHtml((report.selection?.suites ?? []).join(', '))}] filter=${escapeHtml(report.selection?.filter ?? 'none')}</code> ·
    Redacted: <strong>${escapeHtml(String(Boolean(report.redacted)))}</strong> ·
    Generated: ${escapeHtml(report.generatedAt ?? '')}
  </p>
  ${xcresultSummaryHtml}
  ${scenarioMetaHtml}
  ${affectedSection}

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
  ${swiftCoverageSection}
  ${renderNodeCoverageSection(report.coverage?.node)}
  ${scenarioCoverageSection}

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
