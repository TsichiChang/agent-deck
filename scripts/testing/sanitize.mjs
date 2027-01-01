import { homedir } from 'node:os'

function escapeRegExp(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

const SESSION_ARRAY_KEYS = ['messages', 'conversation', 'transcriptEntries', 'rawSession']
const SESSION_STRING_KEYS = [
  'prompt',
  'userPrompt',
  'rawPrompt',
  'transcript',
  'sessionTranscript',
  'sessionContent',
  'assistantMessage',
  'userMessage',
]

function redactJsonSessionArrays(text) {
  let out = text
  for (const key of SESSION_ARRAY_KEYS) {
    const pattern = new RegExp(`"${key}"\\s*:\\s*`, 'g')
    let result = ''
    let lastIndex = 0
    let match
    while ((match = pattern.exec(out)) !== null) {
      const valStart = pattern.lastIndex
      const firstChar = out[valStart]
      if (firstChar !== '[' && firstChar !== '{') continue
      const openChar = firstChar
      const closeChar = firstChar === '[' ? ']' : '}'
      let depth = 0
      let inString = false
      let escaped = false
      let endIdx = -1
      for (let i = valStart; i < out.length; i += 1) {
        const ch = out[i]
        if (inString) {
          if (escaped) {
            escaped = false
          } else if (ch === '\\') {
            escaped = true
          } else if (ch === '"') {
            inString = false
          }
          continue
        }
        if (ch === '"') {
          inString = true
        } else if (ch === openChar) {
          depth += 1
        } else if (ch === closeChar) {
          depth -= 1
          if (depth === 0) {
            endIdx = i + 1
            break
          }
        }
      }
      if (endIdx !== -1) {
        result += out.slice(lastIndex, valStart) + '"<REDACTED_SESSION_PAYLOAD>"'
        lastIndex = endIdx
        pattern.lastIndex = endIdx
      }
    }
    if (lastIndex > 0) {
      result += out.slice(lastIndex)
      out = result
    }
  }
  return out
}

export function sanitizeText(input, options = {}) {
  if (input === null || input === undefined) return input
  let text = String(input)
  if (text.length === 0) return text

  const cwd = options.cwd ? options.cwd.replace(/\/+$/, '') : null
  const home = (options.homeDir ?? homedir()).replace(/\/+$/, '')

  // 1. Replace repo root first so repo-relative paths stay readable and never expose personal user directories
  if (cwd && cwd.length > 1) {
    text = text.replace(new RegExp(escapeRegExp(cwd), 'g'), '<REPO>')
  }

  // 2. Replace explicit home directory and any /Users/<name> or /home/<name> personal paths
  if (home && home.length > 1) {
    text = text.replace(new RegExp(escapeRegExp(home), 'g'), '<HOME>')
  }
  text = text.replace(/\/Users\/[^/\s"'`<>)}\]]+/g, '<HOME>')
  text = text.replace(/\/home\/[^/\s"'`<>)}\]]+/g, '<HOME>')

  // 3. Redact raw session transcripts and prompt payloads
  text = text.replace(
    /SESSION_TRANSCRIPT_BEGIN[\s\S]*?SESSION_TRANSCRIPT_END/g,
    '<REDACTED_SESSION_PAYLOAD>',
  )
  text = redactJsonSessionArrays(text)
  const sessionKeyAlt = SESSION_STRING_KEYS.join('|')
  text = text.replace(
    new RegExp(`"(${sessionKeyAlt})"\\s*:\\s*"(?:\\\\.|[^"\\\\])*"`, 'gi'),
    '"$1":"<REDACTED_SESSION_PAYLOAD>"',
  )
  text = text.replace(
    /\b(raw_prompt|session_transcript|user_prompt)\s*[:=]\s*(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\r\n]+)/gi,
    '$1=<REDACTED_SESSION_PAYLOAD>',
  )

  // 4. Redact HTTP Authorization / Cookie / API key headers
  text = text.replace(
    /\b(Authorization)\s*:\s*(Bearer|Basic|Token)\s+[^\s,;'"`]+/gi,
    '$1: $2 <REDACTED>',
  )
  text = text.replace(
    /\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{8,}/g,
    '$1 <REDACTED>',
  )
  text = text.replace(
    /\b(Cookie|Set-Cookie|X-API-Key|X-Auth-Token)\s*:\s*[^\r\n]+/gi,
    '$1: <REDACTED>',
  )

  // 5. Redact well-known API keys, cloud keys, tokens, and JWTs
  text = text.replace(/\bsk-(?:proj-|ant-api\d+-|live-|test-)?[A-Za-z0-9_-]{12,}\b/g, '<REDACTED>')
  text = text.replace(/\bgh[pousr]_[A-Za-z0-9]{20,}\b/g, '<REDACTED>')
  text = text.replace(/\bgithub_pat_[A-Za-z0-9_]{20,}\b/g, '<REDACTED>')
  text = text.replace(/\bxox[baprs]-[A-Za-z0-9-]{10,}\b/g, '<REDACTED>')
  text = text.replace(/\bAKIA[0-9A-Z]{16}\b/g, '<REDACTED>')
  text = text.replace(
    /\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b/g,
    '<REDACTED>',
  )

  // 6. Redact secret key=value / key: value pairs (preserving harmless code symbols like DeckTokens.swift or tokenCount=5)
  text = text.replace(
    /\b([A-Za-z0-9_.-]*(?:api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|client[_-]?secret|github[_-]?token|password|passwd|secret|jwt))\s*([:=])\s*(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|[^\s,;}"']+)/gi,
    '$1$2<REDACTED>',
  )

  return text
}

function sanitizeValue(value, options) {
  if (typeof value === 'string') {
    return sanitizeText(value, options)
  }
  if (Array.isArray(value)) {
    return value.map(item => sanitizeValue(item, options))
  }
  if (value && typeof value === 'object') {
    const out = {}
    for (const [k, v] of Object.entries(value)) {
      out[k] = sanitizeValue(v, options)
    }
    return out
  }
  return value
}

export function sanitizeReport(report, options = {}) {
  const sanitized = sanitizeValue(report, options)
  if (sanitized && typeof sanitized === 'object' && !Array.isArray(sanitized)) {
    sanitized.redacted = true
  }
  return sanitized
}
