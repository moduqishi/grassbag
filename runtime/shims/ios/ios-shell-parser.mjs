/**
 * Lightweight POSIX-subset Shell Lexer & Parser for iOS NodeMobile-only mode (`ios-shell-parser.mjs`).
 *
 * Zero external dependencies. Supports:
 * - Single quotes `'...'`, double quotes `"..."`, backslash escapes, `#` comments
 * - Environment variable expansion (`$VAR`, `${VAR}`, `${VAR:-default}`, `${VAR-default}`, `${VAR:+alt}`, `$?`)
 * - Leading assignments (`K=V cmd ...`, standalone `K=V`)
 * - Pipelines (`cmd1 | cmd2 | ...`)
 * - Redirections (`>`, `>>`, `1>`, `1>>`, `2>`, `2>>`, `&>`, `&>>`, `2>&1`, `1>&2`, `<`)
 * - Command lists & logical chains (`&&`, `||`, `;`, newline)
 * - Automatic `sh -c` / `bash -c` argv unwrapping
 */
import path from 'node:path';

export class ShellSyntaxError extends Error {
  constructor(message) {
    super(message);
    this.name = 'ShellSyntaxError';
  }
}

const SHELL_BASENAMES = new Set(['sh', 'bash', 'dash', 'zsh', 'ash']);

/**
 * Unwrap `sh -c '...'`, `/bin/bash -lc '...'`, etc.
 * Returns `{ isShell: true, script, shellName, positionalArgs }` or `{ isShell: false }`.
 */
export function extractShellCommand(argv) {
  if (!Array.isArray(argv) || argv.length === 0) {
    return { isShell: false };
  }
  const cmd0 = String(argv[0] ?? '');
  const base = path.posix.basename(cmd0.replace(/\\/g, '/'));
  if (!SHELL_BASENAMES.has(base)) {
    return { isShell: false };
  }

  let i = 1;
  while (i < argv.length) {
    const arg = String(argv[i]);
    if (arg === '--') {
      i += 1;
      break;
    }
    if (arg === '-c') {
      if (i + 1 >= argv.length) {
        throw new ShellSyntaxError(`${base}: -c: option requires an argument`);
      }
      return {
        isShell: true,
        shellName: base,
        script: String(argv[i + 1]),
        positionalArgs: argv.slice(i + 2).map(String),
      };
    }
    // Combined short flags like `-lc`, `-ec`, `-euo`
    if (arg.startsWith('-') && arg.length > 1 && !arg.startsWith('--')) {
      const flags = arg.slice(1);
      if (flags.includes('o') && i + 1 < argv.length && !flags.includes('c')) {
        // e.g. `-o pipefail` or `-euo pipefail`
        i += 2;
        continue;
      }
      if (flags.includes('c')) {
        if (i + 1 >= argv.length) {
          throw new ShellSyntaxError(`${base}: -c: option requires an argument`);
        }
        return {
          isShell: true,
          shellName: base,
          script: String(argv[i + 1]),
          positionalArgs: argv.slice(i + 2).map(String),
        };
      }
      i += 1;
      continue;
    }
    break;
  }

  return { isShell: false };
}

function isIdentStart(ch) {
  return (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || ch === '_';
}

function isIdentChar(ch) {
  return isIdentStart(ch) || (ch >= '0' && ch <= '9');
}

function isWhitespace(ch) {
  return ch === ' ' || ch === '\t' || ch === '\r';
}

/**
 * Parse a `$...` variable expression starting at index `idx` (pointing at `$`).
 * Returns `{ part, nextIndex }`.
 */
function parseVarRef(input, idx) {
  const len = input.length;
  if (idx + 1 >= len) {
    return { part: { kind: 'literal', value: '$' }, nextIndex: idx + 1 };
  }
  const next = input[idx + 1];
  if (next === '?') {
    return { part: { kind: 'special', name: '?' }, nextIndex: idx + 2 };
  }
  if (next === '$') {
    return { part: { kind: 'special', name: '$' }, nextIndex: idx + 2 };
  }
  if (next >= '0' && next <= '9') {
    return { part: { kind: 'special', name: next }, nextIndex: idx + 2 };
  }
  if (next === '{') {
    let j = idx + 2;
    let depth = 1;
    let raw = '';
    while (j < len && depth > 0) {
      const ch = input[j];
      if (ch === '\\' && j + 1 < len) {
        raw += input[j + 1];
        j += 2;
        continue;
      }
      if (ch === '{') depth += 1;
      else if (ch === '}') {
        depth -= 1;
        if (depth === 0) break;
      }
      raw += ch;
      j += 1;
    }
    if (depth !== 0) {
      throw new ShellSyntaxError('unterminated ${...} parameter expansion');
    }
    return { part: { kind: 'braced_var', expr: raw }, nextIndex: j + 1 };
  }
  if (isIdentStart(next)) {
    let j = idx + 2;
    while (j < len && isIdentChar(input[j])) j += 1;
    return { part: { kind: 'var', name: input.slice(idx + 1, j) }, nextIndex: j };
  }
  return { part: { kind: 'literal', value: '$' }, nextIndex: idx + 1 };
}

/**
 * Tokenize a POSIX shell command line into operator tokens and structured word tokens.
 * Each word token has `{ type: 'word', parts: Array<{ kind, ... }>, quoted: boolean }`.
 */
export function tokenizeShell(input) {
  const src = String(input ?? '');
  const tokens = [];
  const len = src.length;
  let i = 0;

  while (i < len) {
    const ch = src[i];

    // Skip horizontal whitespace
    if (isWhitespace(ch)) {
      i += 1;
      continue;
    }

    // Backslash line continuation outside quotes
    if (ch === '\\' && src[i + 1] === '\n') {
      i += 2;
      continue;
    }

    // Comment at start of word
    if (ch === '#') {
      while (i < len && src[i] !== '\n') i += 1;
      continue;
    }

    // Newline acts as command separator
    if (ch === '\n') {
      tokens.push({ type: 'op', value: ';' });
      i += 1;
      continue;
    }

    // Two-character & special redirection operators
    if (ch === '&') {
      if (src[i + 1] === '&') {
        tokens.push({ type: 'op', value: '&&' });
        i += 2;
        continue;
      }
      if (src[i + 1] === '>' && src[i + 2] === '>') {
        tokens.push({ type: 'redir', op: '&>>' });
        i += 3;
        continue;
      }
      if (src[i + 1] === '>') {
        tokens.push({ type: 'redir', op: '&>' });
        i += 2;
        continue;
      }
    }

    if (ch === '|') {
      if (src[i + 1] === '|') {
        tokens.push({ type: 'op', value: '||' });
        i += 2;
        continue;
      }
      tokens.push({ type: 'op', value: '|' });
      i += 1;
      continue;
    }

    if (ch === ';') {
      tokens.push({ type: 'op', value: ';' });
      i += 1;
      continue;
    }

    // FD-prefixed redirections: `2>&1`, `1>&2`, `2>>`, `2>`, `1>>`, `1>`
    if ((ch === '1' || ch === '2') && src[i + 1] === '>') {
      if (src[i + 2] === '&' && (src[i + 3] === '1' || src[i + 3] === '2')) {
        tokens.push({ type: 'redir', op: `${ch}>&${src[i + 3]}`, noTarget: true });
        i += 4;
        continue;
      }
      if (src[i + 2] === '>') {
        tokens.push({ type: 'redir', op: `${ch}>>` });
        i += 3;
        continue;
      }
      tokens.push({ type: 'redir', op: `${ch}>` });
      i += 2;
      continue;
    }

    if (ch === '>') {
      if (src[i + 1] === '>') {
        tokens.push({ type: 'redir', op: '>>' });
        i += 2;
        continue;
      }
      tokens.push({ type: 'redir', op: '>' });
      i += 1;
      continue;
    }

    if (ch === '<') {
      tokens.push({ type: 'redir', op: '<' });
      i += 1;
      continue;
    }

    // Parse a word token (may combine unquoted, single-quoted, double-quoted segments)
    const parts = [];
    let quoted = false;

    while (i < len) {
      const c = src[i];
      if (isWhitespace(c) || c === '\n' || c === '|' || c === ';' || c === '>' || c === '<') {
        break;
      }
      if (c === '&' && (src[i + 1] === '&' || src[i + 1] === '>')) {
        break;
      }

      if (c === "'") {
        quoted = true;
        i += 1;
        const start = i;
        while (i < len && src[i] !== "'") i += 1;
        if (i >= len) {
          throw new ShellSyntaxError("unterminated single quote (')");
        }
        parts.push({ kind: 'single', value: src.slice(start, i) });
        i += 1;
        continue;
      }

      if (c === '"') {
        quoted = true;
        i += 1;
        let buf = '';
        const flush = () => {
          if (buf.length > 0) {
            parts.push({ kind: 'double', value: buf });
            buf = '';
          }
        };
        while (i < len && src[i] !== '"') {
          const dc = src[i];
          if (dc === '\\' && i + 1 < len) {
            const next = src[i + 1];
            if (next === '"' || next === '\\' || next === '$' || next === '`') {
              buf += next;
              i += 2;
              continue;
            }
            if (next === '\n') {
              i += 2;
              continue;
            }
          }
          if (dc === '$') {
            flush();
            const parsed = parseVarRef(src, i);
            parts.push({ ...parsed.part, inDoubleQuote: true });
            i = parsed.nextIndex;
            continue;
          }
          buf += dc;
          i += 1;
        }
        if (i >= len) {
          throw new ShellSyntaxError('unterminated double quote (")');
        }
        flush();
        i += 1;
        continue;
      }

      if (c === '\\') {
        if (i + 1 < len) {
          if (src[i + 1] === '\n') {
            i += 2;
            continue;
          }
          quoted = true;
          parts.push({ kind: 'escaped', value: src[i + 1] });
          i += 2;
          continue;
        }
        parts.push({ kind: 'literal', value: '\\' });
        i += 1;
        continue;
      }

      if (c === '$') {
        const parsed = parseVarRef(src, i);
        parts.push(parsed.part);
        i = parsed.nextIndex;
        continue;
      }

      // Unquoted literal run
      let start = i;
      while (i < len) {
        const u = src[i];
        if (
          isWhitespace(u) ||
          u === '\n' ||
          u === '|' ||
          u === ';' ||
          u === '>' ||
          u === '<' ||
          u === "'" ||
          u === '"' ||
          u === '\\' ||
          u === '$' ||
          (u === '&' && (src[i + 1] === '&' || src[i + 1] === '>'))
        ) {
          break;
        }
        i += 1;
      }
      parts.push({ kind: 'literal', value: src.slice(start, i) });
    }

    tokens.push({ type: 'word', parts, quoted });
  }

  return tokens;
}

/**
 * Evaluate a braced parameter expression like `FOO`, `FOO:-default`, `FOO-default`, `FOO:+alt`.
 */
function evalBracedVar(expr, env, lastExitCode, positionalArgs = []) {
  if (expr === '?') return String(lastExitCode ?? 0);
  if (expr === '$') return String(process.pid || 1);
  if (/^[0-9]+$/.test(expr)) {
    const idx = Number.parseInt(expr, 10);
    if (idx === 0) return 'sh';
    return positionalArgs[idx - 1] ?? '';
  }
  const m = /^([A-Za-z_][A-Za-z0-9_]*)(?:(:?[-+])([\s\S]*))?$/.exec(expr);
  if (!m) return '';
  const [, name, op, arg] = m;
  const val = env && Object.prototype.hasOwnProperty.call(env, name) ? env[name] : undefined;
  if (!op) return val ?? '';
  if (op === ':-') return val !== undefined && val !== '' ? val : arg;
  if (op === '-') return val !== undefined ? val : arg;
  if (op === ':+') return val !== undefined && val !== '' ? arg : '';
  if (op === '+') return val !== undefined ? arg : '';
  return val ?? '';
}

/**
 * Expand a structured word token into a concrete string using current `env` and `lastExitCode`.
 * Returns `{ text: string, hasUnquotedGlob: boolean, quoted: boolean }`.
 */
export function expandWord(word, env = {}, lastExitCode = 0, positionalArgs = []) {
  if (typeof word === 'string') {
    return { text: word, hasUnquotedGlob: false, quoted: true };
  }
  let text = '';
  let hasUnquotedGlob = false;
  for (const part of word.parts || []) {
    switch (part.kind) {
      case 'literal':
        if (part.value.includes('*') || part.value.includes('?')) {
          hasUnquotedGlob = true;
        }
        text += part.value;
        break;
      case 'single':
      case 'double':
      case 'escaped':
        text += part.value;
        break;
      case 'special':
        if (part.name === '?') text += String(lastExitCode ?? 0);
        else if (part.name === '$') text += String(process.pid || 1);
        else if (/^[0-9]+$/.test(part.name)) {
          const idx = Number.parseInt(part.name, 10);
          text += idx === 0 ? 'sh' : positionalArgs[idx - 1] ?? '';
        }
        break;
      case 'var': {
        const v = env && Object.prototype.hasOwnProperty.call(env, part.name) ? env[part.name] : '';
        text += v ?? '';
        break;
      }
      case 'braced_var':
        text += evalBracedVar(part.expr, env, lastExitCode, positionalArgs);
        break;
      default:
        break;
    }
  }
  return { text, hasUnquotedGlob, quoted: Boolean(word.quoted) };
}

/**
 * Check if a word token represents a leading assignment `NAME=VALUE`.
 * Returns `{ name, valueWord }` or `null`.
 */
function splitAssignmentWord(word) {
  if (!word || word.type !== 'word' || !Array.isArray(word.parts) || word.parts.length === 0) {
    return null;
  }
  const first = word.parts[0];
  if (first.kind !== 'literal') return null;
  const eqIdx = first.value.indexOf('=');
  if (eqIdx <= 0) return null;
  const name = first.value.slice(0, eqIdx);
  if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(name)) return null;
  const restFirst = first.value.slice(eqIdx + 1);
  const valueParts = [];
  if (restFirst.length > 0) {
    valueParts.push({ kind: 'literal', value: restFirst });
  }
  for (let k = 1; k < word.parts.length; k += 1) {
    valueParts.push(word.parts[k]);
  }
  return {
    name,
    valueWord: { type: 'word', parts: valueParts, quoted: word.quoted },
  };
}

/**
 * Parse a POSIX shell command string into an AST:
 *   ListNode     := { type: 'list', entries: AndOrNode[] }
 *   AndOrNode    := { type: 'and_or', first: PipelineNode, rest: Array<{ op: '&&'|'||', pipeline: PipelineNode }> }
 *   PipelineNode := { type: 'pipeline', commands: SimpleCommandNode[] }
 *   SimpleCommandNode := { type: 'command', assignments: Array<{ name, valueWord }>, words: WordToken[], redirects: Array<{ op, targetWord? }> }
 */
export function parseShell(input) {
  const tokens = tokenizeShell(input);
  let pos = 0;

  const peek = () => tokens[pos];
  const consume = () => tokens[pos++];

  function parseSimpleCommand() {
    const assignments = [];
    const words = [];
    const redirects = [];

    while (pos < tokens.length) {
      const tok = peek();
      if (tok.type === 'op') break;
      if (tok.type === 'redir') {
        consume();
        if (tok.noTarget) {
          redirects.push({ op: tok.op });
        } else {
          const target = peek();
          if (!target || target.type !== 'word') {
            throw new ShellSyntaxError(`syntax error near redirection '${tok.op}'`);
          }
          consume();
          redirects.push({ op: tok.op, targetWord: target });
        }
        continue;
      }
      if (tok.type === 'word') {
        consume();
        if (words.length === 0) {
          const assign = splitAssignmentWord(tok);
          if (assign) {
            assignments.push(assign);
            continue;
          }
        }
        words.push(tok);
        continue;
      }
      break;
    }

    if (assignments.length === 0 && words.length === 0 && redirects.length === 0) {
      return null;
    }
    return { type: 'command', assignments, words, redirects };
  }

  function parsePipeline() {
    const first = parseSimpleCommand();
    if (!first) return null;
    const commands = [first];
    while (peek()?.type === 'op' && peek().value === '|') {
      consume();
      const next = parseSimpleCommand();
      if (!next) {
        throw new ShellSyntaxError("syntax error near unexpected token '|'");
      }
      commands.push(next);
    }
    return { type: 'pipeline', commands };
  }

  function parseAndOr() {
    const first = parsePipeline();
    if (!first) return null;
    const rest = [];
    while (peek()?.type === 'op' && (peek().value === '&&' || peek().value === '||')) {
      const op = consume().value;
      const pipeline = parsePipeline();
      if (!pipeline) {
        throw new ShellSyntaxError(`syntax error near unexpected token '${op}'`);
      }
      rest.push({ op, pipeline });
    }
    return { type: 'and_or', first, rest };
  }

  const entries = [];
  while (pos < tokens.length) {
    while (peek()?.type === 'op' && peek().value === ';') {
      consume();
    }
    if (pos >= tokens.length) break;
    const node = parseAndOr();
    if (!node) {
      const bad = peek();
      throw new ShellSyntaxError(`syntax error near unexpected token '${bad?.value ?? bad?.op ?? 'EOF'}'`);
    }
    entries.push(node);
    if (peek()?.type === 'op' && peek().value === ';') {
      consume();
    }
  }

  return { type: 'list', entries };
}
