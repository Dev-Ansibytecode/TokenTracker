'use strict';

/**
 * Claude Code "Stop" hook — per-turn token usage tracker (machine-wide).
 *
 * Register this file's absolute path in the *user-level*
 * ~/.claude/settings.json (see install-hook.ps1) so it runs for every Claude
 * Code project on this PC, not just one repo.
 *
 * Claude Code invokes this script at the end of every agent turn and passes a
 * JSON payload on stdin ({ session_id, transcript_path, cwd, hook_event_name }).
 * The script reads the transcript, extracts the last assistant message's token
 * usage plus the type of the command that triggered it, and posts one row to
 * ingestion-api's POST /api/token-usage, which writes it to
 * TokenUsageTracker.dbo.ClaudeTokenUsage server-side.
 *
 * Hard rule: this hook must never break a developer's Claude Code session.
 * Every failure path is swallowed, reported on stderr only, and the process
 * always exits 0.
 *
 * No row is lost to a transient failure (see "Retry queue" below)
 * -------------------------------------------------------------------------------------
 * This used to be fire-and-forget: a failed POST (network error, timeout,
 * non-2xx) or a transcript that wasn't readable yet simply threw, and the
 * turn's row was gone forever. It now degrades in stages instead: a missing/
 * unreadable transcript gets one short retry (readTranscriptLines) before
 * falling back to a "degraded" row (zeroed tokens, still carrying identity
 * and five-hour utilization) rather than posting nothing at all; and a row
 * whose POST fails outright is written to PENDING_QUEUE_DIR (enqueueRow) and
 * retried by a later invocation (flushPendingQueue), oldest first, until it
 * succeeds or MAX_PENDING_AGE_MS is exceeded. Every one of those extra
 * attempts is bounded by remainingBudgetMs() against OVERALL_DEADLINE_MS, so
 * a slow or unreachable server can never be the reason THIS turn's own hook
 * invocation blows Claude Code's 20000ms kill timeout - the queue only ever
 * borrows whatever time is left over after the current turn's own row has
 * already been attempted.
 *
 * Why post to the API instead of writing to SQL directly (see git history for
 * the earlier direct-SQL version)
 * -------------------------------------------------------------------------------------
 * The original version of this hook connected straight to SQL Server, which
 * meant every developer machine needed its own copy of a SQL Server write
 * credential — a wide, hard-to-rotate exposure surface, and a `mssql`/
 * `msnodesqlv8` native-addon dependency requiring `npm install` on every
 * machine. Posting to ingestion-api's existing POST /api/token-usage instead
 * removes both
 * problems: no SQL credential ever touches a developer's disk, and the only
 * runtime dependency is Node's built-in `http`/`https` module — no
 * node_modules required at all.
 *
 * Insert contract (see db/migrations/008_add_project_and_session_utilization.sql
 * and 012_add_source_column.sql)
 * -------------------------------------------------------------------------------------
 * The app supplies exactly fifteen columns: Username, IpAddress, MachineName,
 * SessionId, CommandType, Model, InputTokens, OutputTokens,
 * CacheCreationInputTokens, CacheReadInputTokens,
 * EmailAddress, ActiveProjectName, FiveHourUtilizationPercent,
 * FiveHourResetsAt, Source. IpAddress and Source are not sent in the POST
 * body — ingestion-api derives IpAddress from the request itself and Source
 * from which API key authenticated it (see ingestion-api/Program.cs) — and
 * the server fills Id (IDENTITY), TotalTokens (computed) and CreatedAt
 * (DEFAULT).
 *
 * Source is always 'cli' for rows this collector's data produces, once
 * ingestion-api receives them — it exists so these rows can be told apart
 * from rows a browser client posts (Source = 'browser'). CommandType
 * already has its own, different meaning (the slash-command name, or
 * 'custom') and must never be repurposed to mean the source/channel.
 *
 * ActiveProjectName is derived from the hook payload's own `cwd` field (the
 * same object this script already reads session_id/transcript_path from).
 * It asks git for the
 * repository root of `cwd` (`git rev-parse --show-toplevel`) and uses that
 * folder's name — so it names the project correctly even when Claude's cwd is
 * a subdirectory of a repo, for any repo anywhere on disk. Falls back to the
 * last path segment of cwd itself when cwd isn't inside a git repo (or git
 * isn't available). Null when cwd is missing (see deriveProjectName below).
 * One exception: if the
 * resolved root itself holds a `projects/registry.json` (a
 * multi-project monorepo convention, see readActiveProjectFromRegistry below), that
 * file's `active` field wins over the root folder's name — a session run from
 * the monorepo root is attributed to whichever project is actually active,
 * not to the monorepo itself.
 *
 * FiveHourUtilizationPercent and FiveHourResetsAt come from the same
 * ~/.claude.json file readAccountEmail reads, specifically
 * cachedUsageUtilization.utilization.five_hour — its `utilization` (0-100)
 * and `resets_at` (ISO 8601 with offset) fields, and nothing else in that
 * object or file (see readFiveHourUtilization below). Both are null when the
 * file, key or value is missing/malformed/out-of-range — a developer who has
 * never opened the Account & Usage panel simply has no cached utilization
 * yet, which is not an error. This file lives at a fixed machine-wide path
 * (~/.claude.json), so it already generalizes across every project with no
 * change needed.
 *
 * CacheCreationInputTokens/CacheReadInputTokens exist because Claude Code
 * caches most of the conversation context (system prompt, tools, prior
 * turns), so the API's plain input_tokens stays tiny (often single digits)
 * even on turns that cost hundreds of thousands of tokens via the cache.
 * Both fields default to 0 when absent or non-numeric on the usage object
 * (e.g. a call that used no caching at all) — never null, matching the
 * columns' NOT NULL DEFAULT 0 and the existing InputTokens/OutputTokens
 * pattern.
 *
 * EmailAddress comes from ~/.claude.json (not the
 * ~/.claude/ directory, and not ~/.claude/.credentials.json) — specifically
 * oauthAccount.emailAddress. That file carries no OAuth secrets, but the same
 * discipline applies anyway: only emailAddress is read out of oauthAccount;
 * accountUuid, organizationUuid, seatTier, displayName and the rest of that
 * object are never read, logged, stored or passed on (see readAccountEmail
 * below). The column is NULL when the file is missing, unreadable, malformed,
 * or the field is absent or not a string.
 *
 * No prompt text is stored at all — only the command classification survives.
 * CreatedAt holds India Standard Time wall clock directly (server DEFAULT), a
 * deliberate, table-scoped choice (see migration 003).
 *
 * Server address and API key — reused from the OTel exporter's own config
 * ------------------------------------------------------------------------
 * This hook needs no config file and no credential of its own. It reads
 * OTEL_EXPORTER_OTLP_ENDPOINT and OTEL_EXPORTER_OTLP_HEADERS — the same
 * machine-wide environment variables install-otel.ps1 already sets for
 * Claude Code's own telemetry exporter — and posts to the same server, just
 * a different path (/api/token-usage instead of /v1/metrics). Running
 * install-otel.ps1 is therefore a prerequisite for this hook; install-hook.ps1
 * checks for that and fails loudly (on stderr only, never blocking the
 * session) rather than silently doing nothing if it's missing.
 *
 * The API key is never logged: resolveApiConfig() returns it in a plain
 * object that is only ever used to set one request header, never passed
 * whole to a log line.
 */

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

// --- Constants ---------------------------------------------------------------

/** Matches the CommandType column width. */
const MAX_COMMAND_TYPE_CHARS = 100;
/** Matches the EmailAddress column width (RFC 5321 maximum). */
const MAX_EMAIL_ADDRESS_CHARS = 320;
/** Matches the ActiveProjectName column width. */
const MAX_ACTIVE_PROJECT_NAME_CHARS = 200;
/** CommandType used when the turn was a freeform prompt, not a slash command. */
const CUSTOM_COMMAND_TYPE = 'custom';
/** Source value for every row this collector writes (see migration 012). */
const SOURCE_CLI = 'cli';
/** Must stay below the hook timeout configured in ~/.claude/settings.json
 *  (install-hook.ps1 registers 20000ms) with headroom for GIT_ROOT_TIMEOUT_MS
 *  and everything else this script does first. The previous 4000ms, against a
 *  5000ms hook timeout, left less margin than a single slow DNS lookup or a
 *  corporate proxy/antivirus inspecting the outbound connection needs - a
 *  hook Claude Code kills for running too long leaves no error, no log line,
 *  nothing to diagnose, so this needed real headroom rather than a tight
 *  fit even in the best case. */
const REQUEST_TIMEOUT_MS = 15000;
/** `git rev-parse` must return well within the hook's overall timeout. */
const GIT_ROOT_TIMEOUT_MS = 1500;
const STDIN_ENCODING = 'utf8';
/** ingestion-api route this hook posts to - see Program.cs. */
const TOKEN_USAGE_API_PATH = '/api/token-usage';
/** ingestion-api route for the lightweight utilization-only heartbeat (see
 *  Program.cs and migration 016) - separate from TOKEN_USAGE_API_PATH so a
 *  heartbeat never becomes a ClaudeTokenUsage row. */
const USAGE_HEARTBEAT_API_PATH = '/api/usage-heartbeat';
/** hook_event_name value identifying a start-of-turn invocation - see
 *  postAccountUtilizationHeartbeat and install-hook.ps1, which registers
 *  this script for both Stop and UserPromptSubmit. */
const HOOK_EVENT_USER_PROMPT_SUBMIT = 'UserPromptSubmit';
/** Heartbeat requests get a short, fixed budget, independent of
 *  REQUEST_TIMEOUT_MS: a UserPromptSubmit invocation carries no transcript
 *  work at all, so it should return control to Claude Code quickly even if
 *  ingestion-api is slow or unreachable - a missed heartbeat just means the
 *  next prompt's heartbeat catches up, unlike a Stop hook's real usage row,
 *  which is worth waiting longer for and retrying via the pending queue. */
const HEARTBEAT_TIMEOUT_MS = 4000;
/** Wall-clock time this process started, used to bound the WHOLE script
 *  (git rev-parse + transcript read + current row's POST + any pending-queue
 *  flush - see flushPendingQueue) against the same real 20000ms hook
 *  timeout REQUEST_TIMEOUT_MS's own comment describes. Captured immediately
 *  after requires so it tracks true process lifetime. */
const SCRIPT_START_MS = Date.now();
/** The script must finish well inside Claude Code's 20000ms kill timeout -
 *  see REQUEST_TIMEOUT_MS. This leaves 2000ms of margin against it after
 *  accounting for the current row's own REQUEST_TIMEOUT_MS budget. */
const OVERALL_DEADLINE_MS = 18000;
/** Timeout for retrying one *backlog* row out of the pending queue - see
 *  flushPendingQueue. Deliberately shorter than REQUEST_TIMEOUT_MS: the
 *  current turn's own row already gets the full 15000ms budget, and backlog
 *  items are opportunistic catch-up that must never be the reason
 *  OVERALL_DEADLINE_MS is blown for the current turn. */
const QUEUE_ITEM_TIMEOUT_MS = 4000;
/** A queue flush attempt only starts if at least this much of
 *  OVERALL_DEADLINE_MS remains - otherwise a request that fails immediately
 *  could still blow the overall deadline before it can even report that. */
const MIN_BUDGET_FOR_FLUSH_MS = QUEUE_ITEM_TIMEOUT_MS + 500;
/** Pending rows older than this are dropped (not retried) on the next flush
 *  - bounds disk growth if ingestion-api is down for an extended period. */
const MAX_PENDING_AGE_MS = 7 * 24 * 60 * 60 * 1000;
/** Delay before one retry of a missing/unreadable transcript. Claude Code
 *  can fire the Stop hook a moment before its own transcript write is fully
 *  flushed to disk; one short retry absorbs that race. */
const TRANSCRIPT_RETRY_DELAY_MS = 300;

/**
 * Claude Code does not deliver a slash command as raw '/...' text. It sends a
 * plain string carrying <command-message>, <command-name> and (usually)
 * <command-args> tags, in varying order and indentation. <command-name> is the
 * authoritative command; the args are read but never stored.
 */
const COMMAND_NAME_PATTERN = /<command-name>\s*([^\n<]+?)\s*<\/command-name>/;

// --- Pure helpers (unit tested) ----------------------------------------------

/**
 * Extracts the X-Api-Key value out of an OTEL_EXPORTER_OTLP_HEADERS-style
 * string (see install-otel.ps1, which sets it to exactly "X-Api-Key=<key>").
 * Written as a small standalone parser rather than a generic header-string
 * library so behaviour stays exactly matched to what that one script emits.
 * @param {string|undefined} headers
 * @returns {string|undefined}
 */
function extractApiKeyFromOtelHeaders(headers) {
  const match = /(?:^|,)\s*X-Api-Key=([^,]+)/i.exec(headers || '');
  return match ? match[1].trim() : undefined;
}

/**
 * Builds the full /api/token-usage URL from the OTel collector's base URL
 * (OTEL_EXPORTER_OTLP_ENDPOINT), the same way the OTel exporter itself
 * appends /v1/metrics to that same base - string concatenation after
 * trimming any trailing slash, not URL-relative resolution (a leading '/'
 * in a relative URL would replace this hook's whole application sub-path
 * instead of extending it, e.g. .../TokenTracker would become just /api/...).
 * @param {string} baseUrl
 * @returns {string}
 */
function buildTokenUsageUrl(baseUrl) {
  return `${String(baseUrl || '').replace(/\/+$/, '')}${TOKEN_USAGE_API_PATH}`;
}

/**
 * Same construction as buildTokenUsageUrl, targeting the heartbeat endpoint
 * instead.
 * @param {string} baseUrl
 * @returns {string}
 */
function buildAccountUtilizationUrl(baseUrl) {
  return `${String(baseUrl || '').replace(/\/+$/, '')}${USAGE_HEARTBEAT_API_PATH}`;
}

/**
 * Builds the body for a POST /api/usage-heartbeat call - identity plus
 * whatever five-hour and seven-day utilization is currently cached, nothing
 * else (no tokens, no model, no command). Returns null when there is
 * nothing worth sending: no resolved email (can't attribute the reading to
 * an account) or no cached five-hour percent (nothing new to report on the
 * one required window) - see postAccountUtilizationHeartbeat, which skips
 * the POST entirely in that case rather than sending an empty heartbeat.
 * seven-day is optional and independent: a missing/unreadable weekly
 * reading still lets the five-hour heartbeat go out.
 * @param {string|null} email
 * @param {{ percent: number|null, resetsAt: Date|null }} fiveHourUtilization
 * @param {{ percent: number|null, resetsAt: Date|null }} [sevenDayUtilization]
 * @returns {object|null}
 */
function buildHeartbeatBody(email, fiveHourUtilization, sevenDayUtilization = { percent: null, resetsAt: null }) {
  if (!email || fiveHourUtilization.percent === null) {
    return null;
  }
  return {
    Username: os.userInfo().username,
    MachineName: os.hostname(),
    EmailAddress: email,
    FiveHourUtilizationPercent: fiveHourUtilization.percent,
    FiveHourResetsAt: fiveHourUtilization.resetsAt,
    SevenDayUtilizationPercent: sevenDayUtilization.percent,
    SevenDayResetsAt: sevenDayUtilization.resetsAt
  };
}

/**
 * @param {string} text
 * @param {number} maxChars
 * @returns {string}
 */
function truncate(text, maxChars) {
  if (!text) {
    return '';
  }
  return text.length <= maxChars ? text : text.slice(0, maxChars);
}

/**
 * Runs `git rev-parse --show-toplevel` in `cwd` and returns its trimmed
 * stdout. Throws on any failure (not a git repo, git not installed, timeout);
 * callers are expected to swallow that. Split out from resolveGitRoot purely
 * so tests can inject a stub instead of shelling out to a real git binary.
 * @param {string} cwd
 * @returns {string}
 */
function runGitRevParse(cwd) {
  return execFileSync('git', ['rev-parse', '--show-toplevel'], {
    cwd,
    timeout: GIT_ROOT_TIMEOUT_MS,
    stdio: ['ignore', 'pipe', 'ignore'],
    encoding: 'utf8',
    windowsHide: true
  });
}

/**
 * Resolves the git repository root containing `cwd`, or null when `cwd`
 * isn't inside a git repo, git isn't installed, or the call times out.
 * @param {string} cwd
 * @param {(cwd: string) => string} [runGit] Injectable for tests.
 * @returns {string|null}
 */
function resolveGitRoot(cwd, runGit = runGitRevParse) {
  try {
    const root = runGit(cwd);
    const trimmed = root ? root.trim() : '';
    return trimmed || null;
  } catch {
    return null;
  }
}

/**
 * Reads `<gitRoot>/projects/registry.json`'s `active` field, if present.
 *
 * Some monorepos hold several projects under
 * `projects/<Name>/` and track which one is currently active in this file
 * rather than via a separate git repo per
 * project — so a session whose cwd never leaves the monorepo root still
 * belongs to whichever project is active, not to the monorepo itself. Any
 * other repo simply has no such file, so this is a no-op for it.
 *
 * @param {string} gitRoot
 * @returns {string|null}
 */
function readActiveProjectFromRegistry(gitRoot) {
  try {
    const raw = fs.readFileSync(path.join(gitRoot, 'projects', 'registry.json'), 'utf8');
    const active = JSON.parse(raw).active;
    return typeof active === 'string' && active.trim() ? active.trim() : null;
  } catch {
    return null;
  }
}

/**
 * Derives the active project name from the hook payload's `cwd` field.
 *
 * Asks git for the repository root of `cwd` and uses that folder's name —
 * this correctly names the project even when Claude's cwd is a subdirectory
 * of a repo, for any repo anywhere on disk. Falls back to the last path segment of `cwd`
 * itself when `cwd` isn't inside a git repo or git isn't available. Null when
 * `cwd` is missing or empty — nothing to derive from.
 *
 * Exception: if the resolved root holds a `projects/registry.json` (see
 * readActiveProjectFromRegistry above), that file's `active` project name
 * wins over the root folder's own name — the monorepo root is never itself
 * the "active project" when it delegates to a registry.
 *
 * @param {string|undefined} cwd
 * @param {(cwd: string) => string} [runGit] Injectable for tests — see resolveGitRoot.
 * @returns {string|null}
 */
function deriveProjectName(cwd, runGit = runGitRevParse) {
  if (!cwd) {
    return null;
  }
  const base = resolveGitRoot(cwd, runGit) || cwd;
  const activeProject = readActiveProjectFromRegistry(base);
  if (activeProject) {
    return truncate(activeProject, MAX_ACTIVE_PROJECT_NAME_CHARS);
  }
  const segments = base.split(/[\\/]+/).filter(Boolean);
  const last = segments[segments.length - 1];
  return last ? truncate(last, MAX_ACTIVE_PROJECT_NAME_CHARS) : null;
}

/**
 * Classifies a prompt as a slash command or a freeform 'custom' turn.
 *
 * A tagged <command-name> wins: that is how Claude Code actually delivers a
 * slash command. Raw '/...' text is kept as a safety net for prompts that reach
 * the hook untagged. Anything else is a freeform 'custom' prompt. Command
 * arguments and prompt text are deliberately not returned — nothing downstream
 * stores them.
 *
 * @param {string} rawText
 * @returns {{ commandType: string }}
 */
function parseCommand(rawText) {
  const text = (rawText || '').trim();

  const taggedName = text.match(COMMAND_NAME_PATTERN);
  if (taggedName) {
    return { commandType: truncate(taggedName[1], MAX_COMMAND_TYPE_CHARS) };
  }

  if (!text.startsWith('/')) {
    return { commandType: CUSTOM_COMMAND_TYPE };
  }

  const [command] = text.match(/^\S+/);
  return { commandType: truncate(command, MAX_COMMAND_TYPE_CHARS) };
}

/**
 * Flattens a Claude message `content` field to plain text. Returns '' for
 * messages that carry no text — tool_result turns, for example.
 * @param {string|Array<object>|undefined} content
 * @returns {string}
 */
function extractMessageText(content) {
  if (typeof content === 'string') {
    return content.trim();
  }
  if (!Array.isArray(content)) {
    return '';
  }
  return content
    .filter((block) => block && block.type === 'text' && typeof block.text === 'string')
    .map((block) => block.text)
    .join('\n')
    .trim();
}

/**
 * Picks the prompt out of a turn's user-input window.
 *
 * One turn can produce several user entries. A slash command always produces
 * two: the tagged <command-name> string, then the command's injected prompt
 * text as a content array. The tagged entry is the authoritative one wherever
 * it sits in the window; otherwise the last entry wins, which keeps a plain
 * chat turn (single entry, or real text followed by appended context) intact.
 *
 * @param {string[]} texts User texts of the window, in chronological order.
 * @returns {string}
 */
function selectPromptText(texts) {
  const tagged = texts.find((text) => COMMAND_NAME_PATTERN.test(text));
  if (tagged) {
    return tagged;
  }
  return texts.length ? texts[texts.length - 1] : '';
}

/**
 * Walks a JSONL transcript backwards for the last assistant message carrying a
 * usage object, and for the current turn's user-input window: the contiguous
 * run of user entries that carry text, ending at the previous assistant reply.
 * Entries with no message at all (attachments, system events, blank or
 * unparseable lines) are transparent — they neither contribute nor close the
 * window.
 *
 * @param {string[]} lines
 * @returns {{ model: string|null, inputTokens: number, outputTokens: number,
 *   cacheCreationInputTokens: number, cacheReadInputTokens: number, promptText: string }}
 */
function extractTurn(lines) {
  let usage = null;
  let model = null;
  const userTexts = [];
  let windowClosed = false;

  for (let index = lines.length - 1; index >= 0; index -= 1) {
    if (!lines[index] || !lines[index].trim()) {
      continue;
    }
    let entry;
    try {
      entry = JSON.parse(lines[index]);
    } catch {
      continue;
    }
    const message = entry && entry.message;
    if (!message) {
      continue;
    }
    if (!usage && entry.type === 'assistant' && message.usage) {
      usage = message.usage;
      model = message.model || null;
    }
    if (!windowClosed) {
      if (entry.type === 'user') {
        const text = extractMessageText(message.content);
        if (text) {
          userTexts.unshift(text);
        }
      } else if (userTexts.length) {
        // Walked back past the whole user block into the previous reply.
        windowClosed = true;
      }
    }
    if (usage && windowClosed) {
      break;
    }
  }

  return {
    model,
    inputTokens: (usage && usage.input_tokens) || 0,
    outputTokens: (usage && usage.output_tokens) || 0,
    cacheCreationInputTokens: (usage && usage.cache_creation_input_tokens) || 0,
    cacheReadInputTokens: (usage && usage.cache_read_input_tokens) || 0,
    promptText: selectPromptText(userTexts)
  };
}

/**
 * Normalizes one credentials field into a storable value.
 * Anything that is not a non-empty string becomes null, so a blank or
 * unexpected value is recorded as "not determinable" rather than as a bogus
 * plan/org that would skew a GROUP BY.
 * @param {unknown} value
 * @param {number} maxChars Column width.
 * @returns {string|null}
 */
function subscriptionField(value, maxChars) {
  if (typeof value !== 'string') {
    return null;
  }
  const trimmed = value.trim();
  return trimmed ? truncate(trimmed, maxChars) : null;
}

/**
 * @returns {string} Default path of the local Claude account config file.
 */
function accountConfigPath() {
  return path.join(os.homedir(), '.claude.json');
}

/**
 * Reads the developer's Claude account email from the local account config
 * file, ~/.claude.json.
 *
 * Only oauthAccount.emailAddress is picked out by name and returned; the
 * parsed file and the oauthAccount object are never returned, spread, logged
 * or otherwise propagated, so accountUuid, organizationUuid, seatTier,
 * displayName etc. can never leak through this function even if a caller
 * changes later.
 *
 * @param {string} [filePath] Override, for tests. Defaults to ~/.claude.json.
 * @returns {string|null}
 */
function readAccountEmail(filePath = accountConfigPath()) {
  const parsed = readAccountConfigFile(filePath);
  const oauthAccount = (parsed && parsed.oauthAccount) || {};
  return subscriptionField(oauthAccount.emailAddress, MAX_EMAIL_ADDRESS_CHARS);
}

/**
 * Parses the local account config file once, swallowing any failure (missing
 * file, unreadable, malformed JSON, non-object root) into null so callers
 * never need their own try/catch. Shared by readAccountEmail and
 * readFiveHourUtilization since both read the same file.
 * @param {string} filePath
 * @returns {object|null}
 */
function readAccountConfigFile(filePath) {
  try {
    const parsed = JSON.parse(fs.readFileSync(filePath, 'utf8'));
    return parsed && typeof parsed === 'object' ? parsed : null;
  } catch {
    return null;
  }
}

/**
 * Normalizes a five-hour utilization percent into a storable value. Stored
 * as-is (no rounding) when it is a finite number in the 0-100 range that
 * TINYINT can hold; anything else (missing, non-numeric, negative, over 100)
 * becomes null rather than throwing or being clamped into a misleading
 * number.
 * @param {unknown} value
 * @returns {number|null}
 */
function utilizationPercentField(value) {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 && value <= 100
    ? value
    : null;
}

/**
 * Parses a `resets_at` ISO 8601 string into a Date. Null for anything that
 * isn't a non-empty string or doesn't parse to a valid date.
 * @param {unknown} value
 * @returns {Date|null}
 */
function resetsAtField(value) {
  if (typeof value !== 'string' || !value.trim()) {
    return null;
  }
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? null : date;
}

/**
 * Shared by readFiveHourUtilization/readSevenDayUtilization - reads one
 * named window node out of cachedUsageUtilization.utilization in the local
 * account config file. Only that node's two fields, utilization and
 * resets_at, are picked out by name and returned; limit_dollars/
 * used_dollars/remaining_dollars and everything else in the file are never
 * read, logged, stored or passed on. Never throws: any failure (missing
 * file, malformed JSON, missing keys, non-numeric/out-of-range percent,
 * unparseable date) yields { percent: null, resetsAt: null } - a machine
 * that has never opened the Account & Usage panel, or whose file simply
 * doesn't have this particular window key, has no cached utilization yet.
 * @param {string} filePath
 * @param {string} windowKey e.g. 'five_hour' or 'seven_day'.
 * @returns {{ percent: number|null, resetsAt: Date|null }}
 */
function readUtilizationWindow(filePath, windowKey) {
  const parsed = readAccountConfigFile(filePath);
  const window =
    (parsed &&
      parsed.cachedUsageUtilization &&
      parsed.cachedUsageUtilization.utilization &&
      parsed.cachedUsageUtilization.utilization[windowKey]) ||
    {};
  return {
    percent: utilizationPercentField(window.utilization),
    resetsAt: resetsAtField(window.resets_at)
  };
}

/**
 * Reads the developer's current 5-hour usage-limit window from
 * ~/.claude.json's cachedUsageUtilization.utilization.five_hour.
 * @param {string} [filePath] Override, for tests. Defaults to ~/.claude.json.
 * @returns {{ percent: number|null, resetsAt: Date|null }}
 */
function readFiveHourUtilization(filePath = accountConfigPath()) {
  return readUtilizationWindow(filePath, 'five_hour');
}

/**
 * Same file and shape as readFiveHourUtilization, reading the sibling
 * seven_day node instead - Anthropic's weekly rate-limit window (the real
 * Account & Usage panel's "Weekly (7 day)" bar). The key name 'seven_day'
 * is inferred from five_hour's own naming convention and has not been
 * directly confirmed against a live ~/.claude.json - if a machine's file
 * uses a different key, readUtilizationWindow's normal missing-key handling
 * just returns nulls (same safe-missing behavior every other field here
 * has), so a wrong guess here can never break the five-hour heartbeat this
 * rides alongside.
 * @param {string} [filePath] Override, for tests. Defaults to ~/.claude.json.
 * @returns {{ percent: number|null, resetsAt: Date|null }}
 */
function readSevenDayUtilization(filePath = accountConfigPath()) {
  return readUtilizationWindow(filePath, 'seven_day');
}

/**
 * @returns {string|null} First non-internal IPv4 address of this machine.
 */
function firstNonInternalIpv4() {
  for (const addresses of Object.values(os.networkInterfaces())) {
    for (const address of addresses || []) {
      if (address.family === 'IPv4' && !address.internal) {
        return address.address;
      }
    }
  }
  return null;
}

/**
 * Builds the row to insert from the hook payload and its transcript.
 * Carries the fifteen app-supplied columns only; Id, CreatedAt and
 * TotalTokens are server-generated.
 * @param {object} payload Parsed stdin JSON from Claude Code.
 * @param {string[]} transcriptLines
 * @param {string|null} [email]
 *   Injectable for tests; read from the local account config file by default.
 * @param {{ percent: number|null, resetsAt: Date|null }} [fiveHourUtilization]
 *   Injectable for tests; read from the local account config file by default.
 * @returns {object}
 */
function buildRow(
  payload,
  transcriptLines,
  email = readAccountEmail(),
  fiveHourUtilization = readFiveHourUtilization()
) {
  const turn = extractTurn(transcriptLines);
  const { commandType } = parseCommand(turn.promptText);

  return {
    Username: os.userInfo().username,
    IpAddress: firstNonInternalIpv4(),
    MachineName: os.hostname(),
    SessionId: payload.session_id || null,
    CommandType: commandType,
    Model: turn.model,
    InputTokens: turn.inputTokens,
    OutputTokens: turn.outputTokens,
    CacheCreationInputTokens: turn.cacheCreationInputTokens,
    CacheReadInputTokens: turn.cacheReadInputTokens,
    EmailAddress: email,
    ActiveProjectName: deriveProjectName(payload.cwd),
    FiveHourUtilizationPercent: fiveHourUtilization.percent,
    FiveHourResetsAt: fiveHourUtilization.resetsAt,
    Source: SOURCE_CLI
  };
}

// --- Persistence -------------------------------------------------------------

/** Machine-wide collector config - the authoritative source (see below). */
const COLLECTOR_CONFIG_PATH = path.join(os.homedir(), '.claude-token-tracker', 'collector.json');
/** Directory holding rows whose POST failed and are waiting to be retried by
 *  a later invocation - see enqueueRow/flushPendingQueue. Sibling of
 *  collector.json/hook.log in the same machine-wide folder. */
const PENDING_QUEUE_DIR = path.join(os.homedir(), '.claude-token-tracker', 'pending');

/**
 * Strips a leading UTF-8 BOM (U+FEFF), if present. JSON.parse treats it as
 * an invalid character rather than ignoring it, unlike most JSON tooling -
 * and Windows PowerShell 5.1's `Set-Content -Encoding utf8` writes one by
 * default (pwsh 7+ does not), so any file a developer's install-hook.ps1 run
 * wrote before that was fixed can carry one. Stripping it here means an
 * already-broken collector.json self-heals the moment this file updates -
 * nobody needs to regenerate it.
 * @param {string} text
 * @returns {string}
 */
function stripBom(text) {
  return text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
}

/**
 * Reads COLLECTOR_CONFIG_PATH, or null when it's missing/unreadable/malformed.
 * Only the two fields this hook needs are picked out by name; the parsed
 * object is never returned whole, matching readAccountEmail's discipline.
 * @param {string} [filePath] Override, for tests.
 * @returns {{ baseUrl: string, apiKey: string }|null}
 */
function readCollectorConfigFile(filePath = COLLECTOR_CONFIG_PATH) {
  try {
    const parsed = JSON.parse(stripBom(fs.readFileSync(filePath, 'utf8')));
    const baseUrl = typeof parsed.collectorUrl === 'string' ? parsed.collectorUrl.trim() : '';
    const apiKey = typeof parsed.apiKey === 'string' ? parsed.apiKey.trim() : '';
    return baseUrl && apiKey ? { baseUrl, apiKey } : null;
  } catch (error) {
    logDiagnostic(`readCollectorConfigFile(${filePath}) failed: ${error.code || error.message}`);
    return null;
  }
}

/**
 * Resolves where to post and with which key: a config path baked into the
 * Stop hook command first, the default (os.homedir()-derived) path second,
 * environment variables last.
 *
 * The baked-in path is authoritative. install-hook.ps1 computes it once,
 * at install time, from $env:USERPROFILE - the same value a plain
 * PowerShell session sees - and passes it as this script's first command-
 * line argument (see the registered hook command in ~/.claude/settings.json).
 * That removes any dependency on Node's own os.homedir() agreeing with it at
 * runtime, which on more than one developer machine it silently has not:
 * collector.json existed with correct content at the PowerShell-verified
 * path, yet os.homedir() inside the hook's own Node process resolved
 * somewhere else, so COLLECTOR_CONFIG_PATH pointed at a file that was never
 * there. The exact cause wasn't worth chasing further once it recurred
 * across independent machines - a path fixed at install time has no such
 * failure mode, so this makes the whole class of bug impossible rather than
 * diagnosing each instance of it.
 *
 * The OTEL_EXPORTER_OTLP_* environment variables install-otel.ps1 sets are
 * the last resort: they reach this hook when Claude Code runs from a
 * terminal, but NOT when it runs inside the VS Code extension, whose host
 * process does not pick up user-level environment changes even across a
 * full application restart.
 *
 * @param {string} [filePath] Override, for tests. Falls back to
 *   process.argv[2] (the baked-in path) then COLLECTOR_CONFIG_PATH.
 * @returns {{ baseUrl: string|undefined, apiKey: string|undefined }}
 */
function resolveApiConfig(filePath = process.argv[2] || COLLECTOR_CONFIG_PATH) {
  const fromFile = readCollectorConfigFile(filePath);
  if (fromFile) {
    return fromFile;
  }
  return {
    baseUrl: process.env.OTEL_EXPORTER_OTLP_ENDPOINT,
    apiKey: extractApiKeyFromOtelHeaders(process.env.OTEL_EXPORTER_OTLP_HEADERS)
  };
}

/**
 * POSTs `body` as JSON to `url` with the shared X-Api-Key header, resolving
 * on any 2xx response and rejecting otherwise (non-2xx status, timeout, or
 * transport error). Shared by postRow (POST /api/token-usage) and
 * postHeartbeat (POST /api/usage-heartbeat) - the two endpoints differ only
 * in path and payload shape, not in how the HTTP call itself behaves.
 * @param {string} url
 * @param {object} body
 * @param {string} apiKey
 * @param {number} timeoutMs
 * @returns {Promise<void>}
 */
function postJson(url, body, apiKey, timeoutMs) {
  return new Promise((resolve, reject) => {
    const parsedUrl = new URL(url);
    const client = require(parsedUrl.protocol === 'https:' ? 'https' : 'http');
    const payload = JSON.stringify(body);

    const request = client.request(
      parsedUrl,
      {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'Content-Length': Buffer.byteLength(payload),
          'X-Api-Key': apiKey
        },
        timeout: timeoutMs
      },
      (response) => {
        response.resume(); // drain the body - success/failure is the status code only
        response.on('end', () => {
          if (response.statusCode && response.statusCode >= 200 && response.statusCode < 300) {
            resolve();
          } else {
            reject(new Error(`ingestion-api responded with HTTP ${response.statusCode}`));
          }
        });
      }
    );
    request.on('timeout', () => request.destroy(new Error('ingestion-api request timed out')));
    request.on('error', reject);
    request.write(payload);
    request.end();
  });
}

/**
 * Posts one row to ingestion-api's POST /api/token-usage - the same endpoint
 * and shared secret the OTel exporter already uses (see resolveApiConfig),
 * so this hook never needs its own SQL credential or npm dependency.
 * IpAddress and Source are not sent: the server takes IpAddress from the
 * request itself and derives Source from which API key authenticated it (see
 * ingestion-api/Program.cs) - sending them here would be inert at best and
 * misleading at worst, since the server's own values always win regardless.
 * @param {object} row
 * @param {{ baseUrl: string, apiKey: string }} config
 * @param {number} [timeoutMs] Overridden to QUEUE_ITEM_TIMEOUT_MS when
 *   retrying a backlog row out of the pending queue - see flushPendingQueue.
 * @returns {Promise<void>}
 */
function postRow(row, config, timeoutMs = REQUEST_TIMEOUT_MS) {
  const { IpAddress: _ipAddress, Source: _source, ...body } = row;
  return postJson(buildTokenUsageUrl(config.baseUrl), body, config.apiKey, timeoutMs);
}

/**
 * Posts one heartbeat body (see buildHeartbeatBody) to ingestion-api's POST
 * /api/usage-heartbeat. Deliberately no retry-queue integration: a missed
 * heartbeat carries no information the next prompt's heartbeat won't
 * re-supply within a few minutes, unlike a Stop hook's row, which is the
 * only record of that turn's real token usage and is worth retrying.
 * @param {object} body
 * @param {{ baseUrl: string, apiKey: string }} config
 * @returns {Promise<void>}
 */
function postHeartbeat(body, config) {
  return postJson(buildAccountUtilizationUrl(config.baseUrl), body, config.apiKey, HEARTBEAT_TIMEOUT_MS);
}

// --- Retry queue --------------------------------------------------------------
//
// A row whose POST fails (network error, timeout, non-2xx) used to be lost
// forever - fire-and-forget, no queue, no retry. It is instead written to
// PENDING_QUEUE_DIR and retried by a later invocation's flushPendingQueue
// call, bounded by remainingBudgetMs so it can never blow the hook's overall
// timeout (see OVERALL_DEADLINE_MS).

/**
 * Milliseconds remaining before OVERALL_DEADLINE_MS, measured from
 * SCRIPT_START_MS. Never negative.
 * @returns {number}
 */
function remainingBudgetMs() {
  return Math.max(0, OVERALL_DEADLINE_MS - (Date.now() - SCRIPT_START_MS));
}

/**
 * Writes `row` to `dir` for a later invocation to retry. Best effort: a
 * failure to enqueue is logged and swallowed, matching this hook's hard
 * rule that nothing here may throw out to main()'s caller.
 * @param {object} row
 * @param {string} [dir] Override, for tests. Defaults to PENDING_QUEUE_DIR.
 */
function enqueueRow(row, dir = PENDING_QUEUE_DIR) {
  try {
    fs.mkdirSync(dir, { recursive: true });
    const fileName = `${Date.now()}-${Math.random().toString(36).slice(2, 10)}.json`;
    fs.writeFileSync(path.join(dir, fileName), JSON.stringify(row));
    logDiagnostic(`queued failed row for retry: ${fileName}`);
  } catch (error) {
    logDiagnostic(`enqueueRow failed: ${error.message}`);
  }
}

/**
 * Lists `dir`'s files oldest-first (filenames are Date.now()-prefixed, so
 * lexicographic order is chronological order). Empty array when the
 * directory doesn't exist yet or can't be read.
 * @param {string} [dir] Override, for tests. Defaults to PENDING_QUEUE_DIR.
 * @returns {string[]} Absolute file paths.
 */
function listPendingFiles(dir = PENDING_QUEUE_DIR) {
  try {
    return fs
      .readdirSync(dir)
      .filter((name) => name.endsWith('.json'))
      .sort()
      .map((name) => path.join(dir, name));
  } catch {
    return [];
  }
}

/**
 * Deletes `file`, swallowing any failure - cleanup is best effort too.
 * @param {string} file
 */
function safeUnlink(file) {
  try {
    fs.unlinkSync(file);
  } catch {
    // Best effort.
  }
}

/**
 * Retries previously-failed rows out of the pending queue, oldest first,
 * stopping when either the list is exhausted or remainingBudgetMs() drops
 * below MIN_BUDGET_FOR_FLUSH_MS. Stops entirely at the first failed retry
 * rather than moving on to the next file: the most common failure mode is
 * ingestion-api being unreachable outright, in which case every remaining
 * item would fail too, each burning up to QUEUE_ITEM_TIMEOUT_MS for nothing.
 * A file older than MAX_PENDING_AGE_MS is dropped (not retried) regardless.
 * @param {string[]} files A listPendingFiles() snapshot taken BEFORE the
 *   current turn's own row was attempted (see main) - so a row that just
 *   failed isn't immediately retried against the same live failure.
 * @param {{ baseUrl: string, apiKey: string }} config
 * @returns {Promise<void>}
 */
async function flushPendingQueue(files, config) {
  for (const file of files) {
    if (remainingBudgetMs() < MIN_BUDGET_FOR_FLUSH_MS) {
      logDiagnostic(`flushPendingQueue: stopping, ${remainingBudgetMs()}ms left`);
      return;
    }

    let stat;
    try {
      stat = fs.statSync(file);
    } catch {
      continue; // Already gone - a previous run cleaned it up.
    }
    if (Date.now() - stat.mtimeMs > MAX_PENDING_AGE_MS) {
      logDiagnostic(`flushPendingQueue: dropping stale ${path.basename(file)}`);
      safeUnlink(file);
      continue;
    }

    let row;
    try {
      row = JSON.parse(fs.readFileSync(file, 'utf8'));
    } catch (error) {
      logDiagnostic(`flushPendingQueue: dropping unreadable ${path.basename(file)}: ${error.message}`);
      safeUnlink(file);
      continue;
    }

    try {
      await postRow(row, config, QUEUE_ITEM_TIMEOUT_MS);
      safeUnlink(file);
      logDiagnostic(`flushPendingQueue: sent ${path.basename(file)}`);
    } catch (error) {
      logDiagnostic(`flushPendingQueue: retry failed for ${path.basename(file)}: ${error.message}`);
      return; // Likely unreachable - remaining files wait for the next run.
    }
  }
}

/**
 * Busy-waits for `ms` milliseconds. Node has no synchronous, non-busy sleep
 * without a native module; only used for TRANSCRIPT_RETRY_DELAY_MS (300ms),
 * a cost worth paying to avoid a real dependency.
 * @param {number} ms
 */
function sleepSyncMs(ms) {
  const until = Date.now() + ms;
  while (Date.now() < until) {
    // Intentional short busy-wait - see readTranscriptLines.
  }
}

/**
 * Reads `transcriptPath`'s lines, retrying once after
 * TRANSCRIPT_RETRY_DELAY_MS on failure (Claude Code can fire the Stop hook a
 * moment before its own transcript write lands on disk). Returns null (not
 * an empty array) when the path is missing or still unreadable after the
 * retry - callers use that to distinguish "no transcript" from "empty
 * transcript" and post a degraded row (zeroed tokens, still carrying
 * identity/utilization fields) instead of losing the turn's row entirely.
 * @param {string|undefined} transcriptPath
 * @returns {string[]|null}
 */
function readTranscriptLines(transcriptPath) {
  if (!transcriptPath) {
    return null;
  }
  const attempts = 2;
  for (let attempt = 0; attempt < attempts; attempt += 1) {
    try {
      return fs.readFileSync(transcriptPath, 'utf8').split(/\r?\n/);
    } catch (error) {
      if (attempt === attempts - 1) {
        logDiagnostic(`readTranscriptLines: giving up on ${transcriptPath}: ${error.code || error.message}`);
        return null;
      }
      sleepSyncMs(TRANSCRIPT_RETRY_DELAY_MS);
    }
  }
  return null;
}

// --- Entry point -------------------------------------------------------------

/** Machine-wide log of every invocation attempt - diagnostic only, not part
 *  of the insert contract. Lets a developer/admin see whether the hook ran
 *  and what happened without needing visibility into Claude Code's own
 *  (normally hidden) hook stderr. */
const LOG_PATH = path.join(os.homedir(), '.claude-token-tracker', 'hook.log');

/**
 * Appends one line to LOG_PATH. Swallows its own errors (e.g. the directory
 * not existing yet) - logging must never be why a turn fails.
 * @param {string} message
 */
function logDiagnostic(message) {
  try {
    fs.mkdirSync(path.dirname(LOG_PATH), { recursive: true });
    fs.appendFileSync(LOG_PATH, `${new Date().toISOString()} ${message}\n`);
  } catch {
    // Diagnostics are best effort too.
  }
}

/**
 * Best-effort: builds and posts a utilization heartbeat, logging the
 * outcome. Never throws - a heartbeat is optional freshness, not something
 * a turn should ever fail over, and unlike postRow's failures it is not
 * queued for retry (see postHeartbeat).
 * @param {{ baseUrl: string, apiKey: string }} config
 * @param {string|null} [email]
 *   Injectable for tests; read from the local account config file by default.
 * @param {{ percent: number|null, resetsAt: Date|null }} [fiveHourUtilization]
 *   Injectable for tests; read from the local account config file by default.
 * @returns {Promise<void>}
 */
async function postAccountUtilizationHeartbeat(
  config,
  email = readAccountEmail(),
  fiveHourUtilization = readFiveHourUtilization(),
  sevenDayUtilization = readSevenDayUtilization()
) {
  const body = buildHeartbeatBody(email, fiveHourUtilization, sevenDayUtilization);
  if (!body) {
    logDiagnostic('heartbeat skipped: no resolved email or no cached utilization yet');
    return;
  }
  try {
    await postHeartbeat(body, config);
    logDiagnostic(
      `heartbeat posted: five_hour=${body.FiveHourUtilizationPercent}% seven_day=${body.SevenDayUtilizationPercent ?? '(none)'}%`
    );
  } catch (error) {
    logDiagnostic(`heartbeat post failed (not queued): ${error.message}`);
  }
}

/**
 * @returns {Promise<object>} Parsed stdin payload, or {} when stdin is empty.
 */
function readStdinJson() {
  return new Promise((resolve) => {
    let raw = '';
    process.stdin.setEncoding(STDIN_ENCODING);
    process.stdin.on('data', (chunk) => {
      raw += chunk;
    });
    process.stdin.on('end', () => {
      try {
        resolve(JSON.parse(raw));
      } catch {
        resolve({});
      }
    });
    process.stdin.on('error', () => resolve({}));
  });
}

async function main() {
  const configPathUsed = process.argv[2] || COLLECTOR_CONFIG_PATH;
  logDiagnostic(`invoked (argv[2]=${process.argv[2] || '(not passed)'}, homedir=${os.homedir()}, configPathUsed=${configPathUsed})`);

  const config = await resolveApiConfig();
  logDiagnostic(`config resolved: baseUrl=${config.baseUrl || '(missing)'} apiKey=${config.apiKey ? 'present' : '(missing)'}`);

  if (!config.baseUrl || !config.apiKey) {
    throw new Error(
      `No collector config found. Expected ${configPathUsed} with ` +
        '{"collectorUrl":"...","apiKey":"..."} (written by install-hook.ps1), or ' +
        'OTEL_EXPORTER_OTLP_ENDPOINT/OTEL_EXPORTER_OTLP_HEADERS set in this process.'
    );
  }

  const payload = await readStdinJson();
  logDiagnostic(
    `payload read: hook_event=${payload.hook_event_name || '(none)'} session_id=${payload.session_id || '(none)'} transcript_path=${payload.transcript_path || '(none)'}`
  );

  // Snapshot BEFORE this turn's own row is attempted, so a row that fails
  // below isn't immediately re-tried against the same live failure by the
  // flushPendingQueue call at the end of this function.
  const pendingBeforeThisRun = listPendingFiles();

  if (payload.hook_event_name === HOOK_EVENT_USER_PROMPT_SUBMIT) {
    // Start of turn - no transcript entry exists yet for this turn (nothing
    // has been processed), so there is no real row to post to
    // /api/token-usage. Only the utilization heartbeat makes sense here;
    // see migration 016's header for why this stays off ClaudeTokenUsage
    // entirely rather than repeating the zero-token-row approach that was reverted.
    await postAccountUtilizationHeartbeat(config);
    await flushPendingQueue(pendingBeforeThisRun, config);
    return;
  }

  const lines = readTranscriptLines(payload.transcript_path);
  if (lines === null) {
    logDiagnostic(`transcript unavailable after retry, posting degraded row (zeroed tokens): ${payload.transcript_path || '(none)'}`);
  }
  const row = buildRow(payload, lines || []);

  try {
    await postRow(row, config);
    logDiagnostic('posted successfully');
  } catch (error) {
    logDiagnostic(`post failed, queued for retry: ${error.message}`);
    enqueueRow(row);
  }

  // Deliberately NOT also posting a heartbeat here on Stop: UserPromptSubmit
  // already covers "fresh while actively using Claude Code" (fires at the
  // START of every turn), and the scheduled poller (see
  // scheduled-heartbeat-poller.js) covers "fresh while idle" independently
  // of any hook firing at all. Adding a third heartbeat post on Stop was
  // pure redundant traffic with no freshness benefit - the cache it reads
  // doesn't refresh any faster just because we ask more often - and it
  // triples how often a console briefly flashes per turn on Windows for no
  // reason. See fix/console-flash-on-every-hook-invocation (dropped here).

  await flushPendingQueue(pendingBeforeThisRun, config);
}

if (require.main === module) {
  main().catch((error) => {
    // Tracking is best effort. Report and exit clean so the turn is never blocked.
    logDiagnostic(`FAILED: ${error.message}`);
    process.stderr.write(`[track-token-usage] skipped: ${error.message}\n`);
  });
}

module.exports = {
  buildAccountUtilizationUrl,
  buildHeartbeatBody,
  buildRow,
  buildTokenUsageUrl,
  deriveProjectName,
  enqueueRow,
  extractApiKeyFromOtelHeaders,
  extractMessageText,
  extractTurn,
  flushPendingQueue,
  listPendingFiles,
  parseCommand,
  postAccountUtilizationHeartbeat,
  readAccountEmail,
  readCollectorConfigFile,
  readTranscriptLines,
  remainingBudgetMs,
  resolveApiConfig,
  stripBom,
  readActiveProjectFromRegistry,
  readFiveHourUtilization,
  readSevenDayUtilization,
  resolveGitRoot,
  truncate,
  CUSTOM_COMMAND_TYPE,
  HOOK_EVENT_USER_PROMPT_SUBMIT,
  SOURCE_CLI,
  MAX_ACTIVE_PROJECT_NAME_CHARS,
  MAX_COMMAND_TYPE_CHARS,
  MAX_EMAIL_ADDRESS_CHARS
};
