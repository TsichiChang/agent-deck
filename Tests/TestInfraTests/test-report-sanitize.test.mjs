import assert from 'node:assert/strict'
import { test } from 'node:test'
import { sanitizeReport, sanitizeText } from '../../scripts/testing/sanitize.mjs'

test('sanitizeText strips personal home paths while keeping repo-relative paths readable', () => {
  const input = [
    'Error at /Users/example-dev/Repos/agent-deck/Tests/AgentDeckTests/FooTests.swift:42',
    'Reading /Users/alice/.codex/sessions/2026/session.jsonl',
    'Fallback /home/developer/Library/Application Support/AgentDeck/prefs.json',
  ].join('\n')

  const output = sanitizeText(input, {
    cwd: '/Users/example-dev/Repos/agent-deck',
    homeDir: '/Users/example-dev',
  })

  assert.doesNotMatch(output, /example-dev/)
  assert.doesNotMatch(output, /\/Users\/alice/)
  assert.doesNotMatch(output, /\/home\/developer/)
  assert.match(output, /<REPO>\/Tests\/AgentDeckTests\/FooTests\.swift:42/)
  assert.match(output, /<HOME>\/\.codex\/sessions\/2026\/session\.jsonl/)
  assert.match(output, /<HOME>\/Library\/Application Support\/AgentDeck\/prefs\.json/)
})

test('sanitizeText redacts API keys, Bearer/Basic tokens, cookies, JWTs, and secret assignments without corrupting code symbols', () => {
  const jwt = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U'
  const input = [
    'Authorization: Bearer secret-bearer-value-999',
    'Authorization: Basic dXNlcjpwYXNz',
    'Cookie: session_id=abc123xyz; theme=dark',
    'X-API-Key: super-secret-header-key',
    'OPENAI_API_KEY=sk-proj-abc1234567890XYZ987654',
    'ANTHROPIC_API_KEY=sk-ant-api03-secretvalue123456',
    'GITHUB_TOKEN=ghp_1234567890abcdef1234567890abcdef1234',
    'AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE',
    `jwt=${jwt}`,
    'password="my-secret-password"',
    'Safe symbol: DeckTokens.swift tokenCount=5',
  ].join('\n')

  const output = sanitizeText(input)

  assert.doesNotMatch(output, /secret-bearer-value-999/)
  assert.doesNotMatch(output, /dXNlcjpwYXNz/)
  assert.doesNotMatch(output, /abc123xyz/)
  assert.doesNotMatch(output, /super-secret-header-key/)
  assert.doesNotMatch(output, /sk-proj-abc1234567890XYZ987654/)
  assert.doesNotMatch(output, /sk-ant-api03-secretvalue123456/)
  assert.doesNotMatch(output, /ghp_1234567890abcdef1234567890abcdef1234/)
  assert.doesNotMatch(output, /AKIAIOSFODNN7EXAMPLE/)
  assert.doesNotMatch(output, /eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9/)
  assert.doesNotMatch(output, /my-secret-password/)
  assert.match(output, /DeckTokens\.swift tokenCount=5/)
})

test('sanitizeText redacts raw session transcripts and user prompt payloads', () => {
  const input = [
    '{"type":"session","prompt":"Please refactor my private tax spreadsheet","transcript":"User: secret chat\\nAssistant: private answer"}',
    '{"messages":[{"role":"user","content":"Top secret prompt text"}]}',
    'SESSION_TRANSCRIPT_BEGIN\nUser: do not leak this\nAssistant: secret reply\nSESSION_TRANSCRIPT_END',
    'raw_prompt="private command text"',
  ].join('\n')

  const output = sanitizeText(input)

  assert.doesNotMatch(output, /private tax spreadsheet/)
  assert.doesNotMatch(output, /secret chat/)
  assert.doesNotMatch(output, /Top secret prompt text/)
  assert.doesNotMatch(output, /do not leak this/)
  assert.doesNotMatch(output, /private command text/)
  assert.match(output, /<REDACTED_SESSION_PAYLOAD>/)
})

test('sanitizeReport recursively redacts nested report fields and marks report redacted', () => {
  const report = {
    commit: 'abc1234',
    cases: [
      {
        id: 'node:sample:a.test.mjs::check',
        actual: 'Failed reading /Users/bob/secret.txt with Bearer tok_999999999999',
        sanitizedLog: '{"prompt":"sensitive prompt content"}',
        attempts: [
          {
            attempt: 1,
            sanitizedLog: 'Cookie: sid=topsecret123\nFile: /Users/bob/work/app/src/a.mjs',
          },
        ],
      },
    ],
  }

  const sanitized = sanitizeReport(report, {
    cwd: '/Users/bob/work/app',
    homeDir: '/Users/bob',
  })

  const serialized = JSON.stringify(sanitized)
  assert.equal(sanitized.redacted, true)
  assert.doesNotMatch(serialized, /\/Users\/bob/)
  assert.doesNotMatch(serialized, /tok_999999999999/)
  assert.doesNotMatch(serialized, /sensitive prompt content/)
  assert.doesNotMatch(serialized, /topsecret123/)
  assert.match(serialized, /<HOME>\/secret\.txt/)
  assert.match(serialized, /<REPO>/)
})
