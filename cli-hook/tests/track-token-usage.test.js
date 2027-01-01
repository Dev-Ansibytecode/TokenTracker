'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');

const {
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
  readAccountEmail,
  readCollectorConfigFile,
  readTranscriptLines,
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
} = require('../track-token-usage');

/** Email injected into buildRow() so no test touches the real ~/.claude.json. */
const NO_EMAIL = null;
/** Five-hour utilization injected into buildRow() so no test touches the real ~/.claude.json. */
const NO_FIVE_HOUR_UTILIZATION = { percent: null, resetsAt: null };
/** Stub that always fails, standing in for "cwd is not inside a git repo". */
const NOT_A_GIT_REPO = () => {
  throw new Error('not a git repository');
};

describe('parseCommand() — tagged slash commands', () => {
  test('reads the command type from a <command-name> tag with empty args', () => {
    const raw =
      '<command-message>new-project</command-message>\n' +
      '<command-name>/new-project</command-name>\n' +
      '<command-args></command-args>';
    expect(parseCommand(raw)).toEqual({ commandType: '/new-project' });
  });

  test('treats a missing <command-args> tag as no args', () => {
    const raw =
      '<command-message>new-project</command-message>\n<command-name>/new-project</command-name>';
    expect(parseCommand(raw)).toEqual({ commandType: '/new-project' });
  });

  test('ignores a short numeric argument', () => {
    const raw =
      '<command-message>execute-task</command-message>\n' +
      '<command-name>/execute-task</command-name>\n' +
      '<command-args>1326</command-args>';
    expect(parseCommand(raw)).toEqual({ commandType: '/execute-task' });
  });

  test('tolerates indented tags in any order', () => {
    const raw =
      '<command-name>/model</command-name>\n' +
      '            <command-message>model</command-message>\n' +
      '            <command-args>opus[1m]</command-args>';
    expect(parseCommand(raw)).toEqual({ commandType: '/model' });
  });

  test('caps an absurdly long tagged command at the column width', () => {
    const raw = `<command-name>/${'x'.repeat(500)}</command-name><command-args></command-args>`;
    expect(parseCommand(raw).commandType).toHaveLength(MAX_COMMAND_TYPE_CHARS);
  });
});

describe('parseCommand() — raw slash fallback', () => {
  test('treats a leading slash token as the command type', () => {
    expect(parseCommand('/new-project')).toEqual({ commandType: '/new-project' });
  });

  test('takes only the command token, not the rest of the prompt', () => {
    expect(parseCommand('/foo bar')).toEqual({ commandType: '/foo' });
  });

  test('trims surrounding whitespace before classifying', () => {
    expect(parseCommand('   /review  PR 42  ')).toEqual({ commandType: '/review' });
  });
});

describe('parseCommand() — custom prompts', () => {
  test('classifies a freeform prompt as custom', () => {
    expect(parseCommand('please refactor the repository layer')).toEqual({
      commandType: CUSTOM_COMMAND_TYPE
    });
  });

  test('does not treat a mid-text slash as a command', () => {
    expect(parseCommand('check automation/scripts for the hook')).toEqual({
      commandType: CUSTOM_COMMAND_TYPE
    });
  });

  test.each([['', undefined], ['   ', undefined], [null, undefined], [undefined, undefined]])(
    'falls back to custom for %p',
    (input) => {
      expect(parseCommand(input)).toEqual({ commandType: CUSTOM_COMMAND_TYPE });
    }
  );
});

describe('buildRow() — insert contract', () => {
  const userLine = (text) => JSON.stringify({ type: 'user', message: { content: text } });
  const assistantLine = JSON.stringify({
    type: 'assistant',
    message: { model: 'claude-opus-5', usage: { input_tokens: 10, output_tokens: 5 } }
  });

  test('carries session, machine and token fields through', () => {
    const raw = '<command-name>/execute-task</command-name>\n<command-args>1326</command-args>';
    const row = buildRow(
      { session_id: 'abc-123' },
      [userLine(raw), assistantLine],
      NO_EMAIL,
      NO_FIVE_HOUR_UTILIZATION
    );
    expect(row).toMatchObject({
      Username: os.userInfo().username,
      SessionId: 'abc-123',
      MachineName: os.hostname(),
      CommandType: '/execute-task',
      Model: 'claude-opus-5',
      InputTokens: 10,
      OutputTokens: 5
    });
  });

  test('always sets Source to cli', () => {
    const row = buildRow(
      { session_id: 's1' },
      [userLine('/review'), assistantLine],
      NO_EMAIL,
      NO_FIVE_HOUR_UTILIZATION
    );
    expect(row.Source).toBe(SOURCE_CLI);
  });

  test('supplies exactly the fifteen columns the schema expects', () => {
    const row = buildRow(
      { session_id: 's1' },
      [userLine('/review'), assistantLine],
      NO_EMAIL,
      NO_FIVE_HOUR_UTILIZATION
    );
    expect(Object.keys(row).sort()).toEqual(
      [
        'ActiveProjectName',
        'CacheCreationInputTokens',
        'CacheReadInputTokens',
        'CommandType',
        'EmailAddress',
        'FiveHourResetsAt',
        'FiveHourUtilizationPercent',
        'InputTokens',
        'IpAddress',
        'MachineName',
        'Model',
        'OutputTokens',
        'SessionId',
        'Source',
        'Username'
      ].sort()
    );
  });

  test('carries the email address through when it is known', () => {
    const row = buildRow(
      { session_id: 's1' },
      [userLine('/review'), assistantLine],
      'dev@example.com',
      NO_FIVE_HOUR_UTILIZATION
    );
    expect(row.EmailAddress).toBe('dev@example.com');
  });

  test('leaves the email address null when it is not determinable', () => {
    const row = buildRow(
      { session_id: 's1' },
      [userLine('/review'), assistantLine],
      NO_EMAIL,
      NO_FIVE_HOUR_UTILIZATION
    );
    expect(row.EmailAddress).toBeNull();
  });

  test('retains no prompt text for a freeform turn', () => {
    const prompt = 'please rotate the deployment credentials before Friday';
    const row = buildRow(
      { session_id: 's1' },
      [userLine(prompt), assistantLine],
      NO_EMAIL,
      NO_FIVE_HOUR_UTILIZATION
    );
    expect(row.CommandType).toBe(CUSTOM_COMMAND_TYPE);
    expect(JSON.stringify(row)).not.toContain('credentials');
  });

  test('retains no slash-command arguments', () => {
    const raw = '<command-name>/sdlc-run</command-name>\n<command-args>secret-project-name</command-args>';
    const row = buildRow(
      { session_id: 's1' },
      [userLine(raw), assistantLine],
      NO_EMAIL,
      NO_FIVE_HOUR_UTILIZATION
    );
    expect(row.CommandType).toBe('/sdlc-run');
    expect(JSON.stringify(row)).not.toContain('secret-project-name');
  });

  test('leaves null session and model when the turn carries neither', () => {
    const row = buildRow({}, [userLine('hello')], NO_EMAIL, NO_FIVE_HOUR_UTILIZATION);
    expect(row.SessionId).toBeNull();
    expect(row.Model).toBeNull();
    expect(row.InputTokens).toBe(0);
    expect(row.OutputTokens).toBe(0);
    expect(row.CacheCreationInputTokens).toBe(0);
    expect(row.CacheReadInputTokens).toBe(0);
  });

  test('derives the active project name from payload.cwd via the git root', () => {
    const row = buildRow(
      { session_id: 's1', cwd: 'd:\\Projects\\SomeRepo\\src' },
      [userLine('/review'), assistantLine],
      NO_EMAIL,
      NO_FIVE_HOUR_UTILIZATION
    );
    // No real git repo at this path in the test environment, so it falls
    // back to the last path segment — exercised in detail in the
    // deriveProjectName() suite below with an injected git stub.
    expect(row.ActiveProjectName).toBe('src');
  });

  test('leaves the active project name null when cwd is absent', () => {
    const row = buildRow(
      { session_id: 's1' },
      [userLine('/review'), assistantLine],
      NO_EMAIL,
      NO_FIVE_HOUR_UTILIZATION
    );
    expect(row.ActiveProjectName).toBeNull();
  });

  test('carries the five-hour utilization percent and reset time through when known', () => {
    const resetsAt = new Date('2026-08-20T10:00:00.231985+00:00');
    const row = buildRow(
      { session_id: 's1' },
      [userLine('/review'), assistantLine],
      NO_EMAIL,
      { percent: 30, resetsAt }
    );
    expect(row.FiveHourUtilizationPercent).toBe(30);
    expect(row.FiveHourResetsAt).toBe(resetsAt);
  });

  test('leaves the five-hour utilization fields null when not determinable', () => {
    const row = buildRow(
      { session_id: 's1' },
      [userLine('/review'), assistantLine],
      NO_EMAIL,
      NO_FIVE_HOUR_UTILIZATION
    );
    expect(row.FiveHourUtilizationPercent).toBeNull();
    expect(row.FiveHourResetsAt).toBeNull();
  });
});

describe('resolveGitRoot()', () => {
  test('returns the trimmed stdout of a successful git call', () => {
    const runGit = () => 'd:\\Projects\\SomeRepo\n';
    expect(resolveGitRoot('d:\\Projects\\SomeRepo\\src', runGit)).toBe('d:\\Projects\\SomeRepo');
  });

  test('returns null when git throws (not a repo, git missing, timeout)', () => {
    expect(resolveGitRoot('d:\\not\\a\\repo', NOT_A_GIT_REPO)).toBeNull();
  });

  test('returns null when git returns blank output', () => {
    expect(resolveGitRoot('d:\\somewhere', () => '   ')).toBeNull();
  });
});

describe('deriveProjectName()', () => {
  test('uses the git repository root folder name when cwd is inside a repo', () => {
    const runGit = () => 'd:\\Projects\\SomeRepo\n';
    expect(deriveProjectName('d:\\Projects\\SomeRepo\\src\\deep\\file.js', runGit)).toBe('SomeRepo');
  });

  test('works the same whether cwd is the repo root or a subdirectory', () => {
    const runGit = () => 'd:\\Projects\\SomeRepo';
    expect(deriveProjectName('d:\\Projects\\SomeRepo', runGit)).toBe('SomeRepo');
  });

  test('falls back to the last path segment when cwd is not inside a git repo', () => {
    expect(deriveProjectName('d:\\StandaloneFolder', NOT_A_GIT_REPO)).toBe('StandaloneFolder');
  });

  test('falls back to the last path segment for a forward-slash path', () => {
    expect(deriveProjectName('/home/dev/StandaloneFolder', NOT_A_GIT_REPO)).toBe('StandaloneFolder');
  });

  test('ignores a trailing separator when falling back to the last segment', () => {
    expect(deriveProjectName('d:\\StandaloneFolder\\', NOT_A_GIT_REPO)).toBe('StandaloneFolder');
  });

  test('returns null for an empty cwd', () => {
    expect(deriveProjectName('', NOT_A_GIT_REPO)).toBeNull();
  });

  test('returns null for a missing cwd', () => {
    expect(deriveProjectName(undefined, NOT_A_GIT_REPO)).toBeNull();
  });

  test('caps an oversized project name at the column width', () => {
    const long = 'x'.repeat(500);
    const runGit = () => `d:\\Projects\\${long}`;
    expect(deriveProjectName('d:\\Projects\\anything', runGit)).toHaveLength(MAX_ACTIVE_PROJECT_NAME_CHARS);
  });

  test('does not throw against the real git binary', () => {
    expect(() => deriveProjectName(process.cwd())).not.toThrow();
  });
});

describe('readActiveProjectFromRegistry()', () => {
  let fixtureDir;

  const writeRegistry = (contents) => {
    const projectsDir = path.join(fixtureDir, 'projects');
    fs.mkdirSync(projectsDir, { recursive: true });
    fs.writeFileSync(path.join(projectsDir, 'registry.json'), contents);
  };

  beforeAll(() => {
    fixtureDir = fs.mkdtempSync(path.join(os.tmpdir(), 'token-usage-registry-'));
  });

  afterAll(() => {
    fs.rmSync(fixtureDir, { recursive: true, force: true });
  });

  test('returns the active field from a valid registry', () => {
    writeRegistry(JSON.stringify({ active: 'ExpenseTracker', projects: [] }));
    expect(readActiveProjectFromRegistry(fixtureDir)).toBe('ExpenseTracker');
  });

  test('returns null when there is no registry.json at all', () => {
    expect(readActiveProjectFromRegistry(path.join(fixtureDir, 'no-registry-here'))).toBeNull();
  });

  test('returns null when active is missing', () => {
    writeRegistry(JSON.stringify({ projects: [] }));
    expect(readActiveProjectFromRegistry(fixtureDir)).toBeNull();
  });

  test('returns null when the file is malformed JSON', () => {
    writeRegistry('{ not valid json');
    expect(readActiveProjectFromRegistry(fixtureDir)).toBeNull();
  });
});

describe('deriveProjectName() with a registry present', () => {
  let fixtureDir;

  beforeAll(() => {
    fixtureDir = fs.mkdtempSync(path.join(os.tmpdir(), 'token-usage-monorepo-'));
    fs.mkdirSync(path.join(fixtureDir, 'projects'), { recursive: true });
    fs.writeFileSync(
      path.join(fixtureDir, 'projects', 'registry.json'),
      JSON.stringify({ active: 'ExpenseTracker', projects: [] })
    );
  });

  afterAll(() => {
    fs.rmSync(fixtureDir, { recursive: true, force: true });
  });

  test('prefers the registry active project over the git root folder name', () => {
    const runGit = () => fixtureDir;
    expect(deriveProjectName(path.join(fixtureDir, 'projects', 'DocumentGeneration'), runGit)).toBe('ExpenseTracker');
  });
});

describe('readAccountEmail()', () => {
  const EMAIL = 'dev@example.com';

  let fixtureDir;

  const writeFixture = (name, contents) => {
    const file = path.join(fixtureDir, name);
    fs.writeFileSync(file, typeof contents === 'string' ? contents : JSON.stringify(contents), 'utf8');
    return file;
  };

  beforeAll(() => {
    fixtureDir = fs.mkdtempSync(path.join(os.tmpdir(), 'token-usage-account-'));
  });

  afterAll(() => {
    fs.rmSync(fixtureDir, { recursive: true, force: true });
  });

  test('reads the email address from a valid file', () => {
    const file = writeFixture('valid.json', { oauthAccount: { emailAddress: EMAIL } });
    expect(readAccountEmail(file)).toBe(EMAIL);
  });

  test('returns null when the file does not exist', () => {
    expect(readAccountEmail(path.join(fixtureDir, 'nope.json'))).toBeNull();
  });

  test('returns null when emailAddress is missing', () => {
    expect(readAccountEmail(writeFixture('no-email.json', { oauthAccount: {} }))).toBeNull();
  });

  test('caps an oversized value at the column width', () => {
    const file = writeFixture('long.json', { oauthAccount: { emailAddress: 'a'.repeat(500) } });
    expect(readAccountEmail(file)).toHaveLength(MAX_EMAIL_ADDRESS_CHARS);
  });

  test('reads the real local account config file without throwing', () => {
    expect(() => readAccountEmail()).not.toThrow();
  });
});

describe('readFiveHourUtilization()', () => {
  let fixtureDir;

  const writeFixture = (name, contents) => {
    const file = path.join(fixtureDir, name);
    fs.writeFileSync(file, typeof contents === 'string' ? contents : JSON.stringify(contents), 'utf8');
    return file;
  };

  const accountConfigFixture = (overrides = {}) => ({
    cachedUsageUtilization: {
      utilization: {
        five_hour: {
          utilization: 30,
          resets_at: '2026-08-20T10:00:00.231985+00:00',
          ...overrides.fiveHour
        }
      }
    }
  });

  beforeAll(() => {
    fixtureDir = fs.mkdtempSync(path.join(os.tmpdir(), 'token-usage-utilization-'));
  });

  afterAll(() => {
    fs.rmSync(fixtureDir, { recursive: true, force: true });
  });

  test('reads the percent and reset time from a valid file', () => {
    const file = writeFixture('valid.json', accountConfigFixture());
    const result = readFiveHourUtilization(file);
    expect(result.percent).toBe(30);
    expect(result.resetsAt).toBeInstanceOf(Date);
  });

  test('returns nulls when the file does not exist', () => {
    expect(readFiveHourUtilization(path.join(fixtureDir, 'nope.json'))).toEqual({
      percent: null,
      resetsAt: null
    });
  });

  test('returns null percent when utilization is out of range', () => {
    const file = writeFixture('over-100.json', accountConfigFixture({ fiveHour: { utilization: 101 } }));
    expect(readFiveHourUtilization(file).percent).toBeNull();
  });

  test('returns null resetsAt when resets_at is unparseable', () => {
    const file = writeFixture('bad-date.json', accountConfigFixture({ fiveHour: { resets_at: 'not-a-date' } }));
    expect(readFiveHourUtilization(file).resetsAt).toBeNull();
  });

  test('reads the real local account config file without throwing', () => {
    expect(() => readFiveHourUtilization()).not.toThrow();
  });
});

describe('readSevenDayUtilization()', () => {
  let fixtureDir;

  const writeFixture = (name, contents) => {
    const file = path.join(fixtureDir, name);
    fs.writeFileSync(file, typeof contents === 'string' ? contents : JSON.stringify(contents), 'utf8');
    return file;
  };

  beforeAll(() => {
    fixtureDir = fs.mkdtempSync(path.join(os.tmpdir(), 'token-usage-seven-day-'));
  });

  afterAll(() => {
    fs.rmSync(fixtureDir, { recursive: true, force: true });
  });

  test('reads the percent and reset time from the seven_day sibling of five_hour', () => {
    const file = writeFixture('valid.json', {
      cachedUsageUtilization: {
        utilization: {
          five_hour: { utilization: 30, resets_at: '2026-08-20T10:00:00.231985+00:00' },
          seven_day: { utilization: 93, resets_at: '2026-08-24T10:00:00.231985+00:00' }
        }
      }
    });
    const result = readSevenDayUtilization(file);
    expect(result.percent).toBe(93);
    expect(result.resetsAt).toBeInstanceOf(Date);
  });

  test('returns nulls when the seven_day key is absent (e.g. a different key name than expected)', () => {
    const file = writeFixture('missing-key.json', {
      cachedUsageUtilization: {
        utilization: {
          five_hour: { utilization: 30, resets_at: '2026-08-20T10:00:00.231985+00:00' }
        }
      }
    });
    expect(readSevenDayUtilization(file)).toEqual({ percent: null, resetsAt: null });
  });

  test('returns nulls when the file does not exist', () => {
    expect(readSevenDayUtilization(path.join(fixtureDir, 'nope.json'))).toEqual({
      percent: null,
      resetsAt: null
    });
  });

  test('reads the real local account config file without throwing', () => {
    expect(() => readSevenDayUtilization()).not.toThrow();
  });
});

describe('truncate()', () => {
  test('leaves text shorter than the limit untouched', () => {
    expect(truncate('/short-command', MAX_COMMAND_TYPE_CHARS)).toBe('/short-command');
  });

  test('cuts text longer than the limit', () => {
    const long = 'a'.repeat(MAX_COMMAND_TYPE_CHARS + 500);
    expect(truncate(long, MAX_COMMAND_TYPE_CHARS)).toHaveLength(MAX_COMMAND_TYPE_CHARS);
  });

  test('returns an empty string for empty input', () => {
    expect(truncate('', 10)).toBe('');
    expect(truncate(undefined, 10)).toBe('');
  });
});

describe('extractApiKeyFromOtelHeaders()', () => {
  test('extracts the key from install-otel.ps1\'s exact header format', () => {
    expect(extractApiKeyFromOtelHeaders('X-Api-Key=abc123')).toBe('abc123');
  });

  test('is case-insensitive on the header name', () => {
    expect(extractApiKeyFromOtelHeaders('x-api-key=abc123')).toBe('abc123');
  });

  test('picks the key out when other headers are present', () => {
    expect(extractApiKeyFromOtelHeaders('Foo=bar,X-Api-Key=abc123,Baz=qux')).toBe('abc123');
  });

  test('returns undefined when the header is missing or blank', () => {
    expect(extractApiKeyFromOtelHeaders('')).toBeUndefined();
    expect(extractApiKeyFromOtelHeaders(undefined)).toBeUndefined();
    expect(extractApiKeyFromOtelHeaders('Foo=bar')).toBeUndefined();
  });
});

describe('readCollectorConfigFile() / resolveApiConfig()', () => {
  let fixtureDir;

  const writeConfig = (name, contents) => {
    const file = path.join(fixtureDir, name);
    fs.writeFileSync(file, typeof contents === 'string' ? contents : JSON.stringify(contents), 'utf8');
    return file;
  };

  beforeAll(() => {
    fixtureDir = fs.mkdtempSync(path.join(os.tmpdir(), 'token-usage-collector-'));
  });

  afterAll(() => {
    fs.rmSync(fixtureDir, { recursive: true, force: true });
  });

  test('reads both fields from a valid config file', () => {
    const file = writeConfig('valid.json', { collectorUrl: 'http://server/TokenTracker', apiKey: 'k1' });
    expect(readCollectorConfigFile(file)).toEqual({
      baseUrl: 'http://server/TokenTracker',
      apiKey: 'k1'
    });
  });

  test('reads correctly even when the file carries a UTF-8 BOM', () => {
    // Reproduces exactly what Windows PowerShell 5.1's
    // `Set-Content -Encoding utf8` writes (pwsh 7+ does not) - this was a
    // real bug that broke every developer whose install ran under 5.1.
    const file = path.join(fixtureDir, 'bom.json');
    const withBom = String.fromCharCode(0xfeff) + JSON.stringify({ collectorUrl: 'http://server/TokenTracker', apiKey: 'k1' });
    fs.writeFileSync(file, withBom, 'utf8');
    expect(readCollectorConfigFile(file)).toEqual({
      baseUrl: 'http://server/TokenTracker',
      apiKey: 'k1'
    });
  });

  test('returns null when the file is missing, malformed, or half-filled', () => {
    expect(readCollectorConfigFile(path.join(fixtureDir, 'nope.json'))).toBeNull();
    expect(readCollectorConfigFile(writeConfig('broken.json', '{ not json'))).toBeNull();
    expect(readCollectorConfigFile(writeConfig('partial.json', { collectorUrl: 'http://server' }))).toBeNull();
    expect(readCollectorConfigFile(writeConfig('blank.json', { collectorUrl: '  ', apiKey: '  ' }))).toBeNull();
  });

  test('the config file wins over environment variables', () => {
    const file = writeConfig('wins.json', { collectorUrl: 'http://from-file', apiKey: 'file-key' });
    const previous = {
      endpoint: process.env.OTEL_EXPORTER_OTLP_ENDPOINT,
      headers: process.env.OTEL_EXPORTER_OTLP_HEADERS
    };
    process.env.OTEL_EXPORTER_OTLP_ENDPOINT = 'http://from-env';
    process.env.OTEL_EXPORTER_OTLP_HEADERS = 'X-Api-Key=env-key';
    try {
      expect(resolveApiConfig(file)).toEqual({ baseUrl: 'http://from-file', apiKey: 'file-key' });
    } finally {
      process.env.OTEL_EXPORTER_OTLP_ENDPOINT = previous.endpoint;
      process.env.OTEL_EXPORTER_OTLP_HEADERS = previous.headers;
      if (previous.endpoint === undefined) delete process.env.OTEL_EXPORTER_OTLP_ENDPOINT;
      if (previous.headers === undefined) delete process.env.OTEL_EXPORTER_OTLP_HEADERS;
    }
  });

  test('falls back to environment variables when no config file exists', () => {
    const previous = {
      endpoint: process.env.OTEL_EXPORTER_OTLP_ENDPOINT,
      headers: process.env.OTEL_EXPORTER_OTLP_HEADERS
    };
    process.env.OTEL_EXPORTER_OTLP_ENDPOINT = 'http://from-env';
    process.env.OTEL_EXPORTER_OTLP_HEADERS = 'X-Api-Key=env-key';
    try {
      expect(resolveApiConfig(path.join(fixtureDir, 'absent.json'))).toEqual({
        baseUrl: 'http://from-env',
        apiKey: 'env-key'
      });
    } finally {
      process.env.OTEL_EXPORTER_OTLP_ENDPOINT = previous.endpoint;
      process.env.OTEL_EXPORTER_OTLP_HEADERS = previous.headers;
      if (previous.endpoint === undefined) delete process.env.OTEL_EXPORTER_OTLP_ENDPOINT;
      if (previous.headers === undefined) delete process.env.OTEL_EXPORTER_OTLP_HEADERS;
    }
  });
});

describe('stripBom()', () => {
  test('removes a leading BOM character', () => {
    expect(stripBom(String.fromCharCode(0xfeff) + '{"a":1}')).toBe('{"a":1}');
  });

  test('leaves text with no BOM unchanged', () => {
    expect(stripBom('{"a":1}')).toBe('{"a":1}');
  });

  test('does not touch a BOM-like character elsewhere in the text', () => {
    const text = 'a' + String.fromCharCode(0xfeff) + 'b';
    expect(stripBom(text)).toBe(text);
  });
});

describe('buildTokenUsageUrl()', () => {
  test('appends /api/token-usage to the base URL', () => {
    expect(buildTokenUsageUrl('http://tokentracker.example.com/TokenTracker')).toBe(
      'http://tokentracker.example.com/TokenTracker/api/token-usage'
    );
  });

  test('trims a trailing slash before appending, rather than URL-relative resolution', () => {
    // A naive `new URL('/api/token-usage', base)` would replace the whole
    // /TokenTracker sub-path instead of extending it - this must not do that.
    expect(buildTokenUsageUrl('http://tokentracker.example.com/TokenTracker/')).toBe(
      'http://tokentracker.example.com/TokenTracker/api/token-usage'
    );
  });

  test('works with a bare host and no sub-path', () => {
    expect(buildTokenUsageUrl('https://tokentracker.internal')).toBe(
      'https://tokentracker.internal/api/token-usage'
    );
  });
});

describe('buildAccountUtilizationUrl()', () => {
  test('appends /api/usage-heartbeat to the base URL, same trimming as buildTokenUsageUrl', () => {
    expect(buildAccountUtilizationUrl('http://tokentracker.example.com/TokenTracker/')).toBe(
      'http://tokentracker.example.com/TokenTracker/api/usage-heartbeat'
    );
  });
});

describe('buildHeartbeatBody() — utilization-only heartbeat', () => {
  test('returns null when there is no resolved email', () => {
    expect(buildHeartbeatBody(NO_EMAIL, { percent: 55, resetsAt: new Date() })).toBeNull();
  });

  test('returns null when there is no cached utilization yet', () => {
    expect(buildHeartbeatBody('dev@example.com', NO_FIVE_HOUR_UTILIZATION)).toBeNull();
  });

  test('carries identity and the current five-hour utilization when seven-day is omitted, nothing else', () => {
    const resetsAt = new Date('2026-08-20T10:00:00.231985+00:00');
    const body = buildHeartbeatBody('dev@example.com', { percent: 74, resetsAt });
    expect(body.EmailAddress).toBe('dev@example.com');
    expect(body.FiveHourUtilizationPercent).toBe(74);
    expect(body.FiveHourResetsAt).toBe(resetsAt);
    expect(body.SevenDayUtilizationPercent).toBeNull();
    expect(body.SevenDayResetsAt).toBeNull();
    expect(body.Username).toBe(os.userInfo().username);
    expect(body.MachineName).toBe(os.hostname());
    // No token/model/command fields - this must never look like a usage row
    // (see migration 016's header on why a heartbeat stays off
    // dbo.ClaudeTokenUsage).
    expect(Object.keys(body).sort()).toEqual(
      [
        'EmailAddress',
        'FiveHourResetsAt',
        'FiveHourUtilizationPercent',
        'MachineName',
        'SevenDayResetsAt',
        'SevenDayUtilizationPercent',
        'Username'
      ].sort()
    );
  });

  test('carries the seven-day reading through when present', () => {
    const fiveHourResetsAt = new Date('2026-08-20T10:00:00.231985+00:00');
    const sevenDayResetsAt = new Date('2026-08-24T10:00:00.231985+00:00');
    const body = buildHeartbeatBody(
      'dev@example.com',
      { percent: 74, resetsAt: fiveHourResetsAt },
      { percent: 93, resetsAt: sevenDayResetsAt }
    );
    expect(body.SevenDayUtilizationPercent).toBe(93);
    expect(body.SevenDayResetsAt).toBe(sevenDayResetsAt);
  });

  test('a missing seven-day reading does not block the five-hour heartbeat', () => {
    const body = buildHeartbeatBody('dev@example.com', { percent: 10, resetsAt: new Date() }, NO_FIVE_HOUR_UTILIZATION);
    expect(body).not.toBeNull();
    expect(body.SevenDayUtilizationPercent).toBeNull();
  });

  test('percent 0 is a real reading, not "missing"', () => {
    const body = buildHeartbeatBody('dev@example.com', { percent: 0, resetsAt: new Date() });
    expect(body).not.toBeNull();
    expect(body.FiveHourUtilizationPercent).toBe(0);
  });
});

describe('HOOK_EVENT_USER_PROMPT_SUBMIT', () => {
  test('matches the hook_event_name Claude Code sends for a start-of-turn invocation', () => {
    expect(HOOK_EVENT_USER_PROMPT_SUBMIT).toBe('UserPromptSubmit');
  });
});

describe('extractMessageText()', () => {
  test('returns a plain string payload', () => {
    expect(extractMessageText('hello there')).toBe('hello there');
  });

  test('joins text blocks of a content array', () => {
    expect(extractMessageText([{ type: 'text', text: 'one' }, { type: 'text', text: 'two' }])).toBe(
      'one\ntwo'
    );
  });

  test('ignores tool_result blocks', () => {
    expect(extractMessageText([{ type: 'tool_result', content: 'file contents' }])).toBe('');
  });
});

describe('extractTurn()', () => {
  const transcript = [
    JSON.stringify({ type: 'user', message: { content: [{ type: 'text', text: '/review PR 42' }] } }),
    JSON.stringify({
      type: 'assistant',
      message: { model: 'claude-opus-5', usage: { input_tokens: 120, output_tokens: 45 } }
    }),
    JSON.stringify({ type: 'user', message: { content: [{ type: 'tool_result', content: 'diff' }] } }),
    '',
    'not-json-at-all'
  ];

  test('reads usage and model from the last assistant message', () => {
    const turn = extractTurn(transcript);
    expect(turn.model).toBe('claude-opus-5');
    expect(turn.inputTokens).toBe(120);
    expect(turn.outputTokens).toBe(45);
  });

  test('skips tool_result turns to find the real prompt', () => {
    expect(extractTurn(transcript).promptText).toBe('/review PR 42');
  });

  test('defaults token counts to zero when no usage is present', () => {
    expect(extractTurn([])).toEqual({
      model: null,
      inputTokens: 0,
      outputTokens: 0,
      cacheCreationInputTokens: 0,
      cacheReadInputTokens: 0,
      promptText: ''
    });
  });

  test('reads cache token fields when the usage object carries them', () => {
    const lines = [
      JSON.stringify({ type: 'user', message: { content: 'hello' } }),
      JSON.stringify({
        type: 'assistant',
        message: {
          model: 'claude-opus-5',
          usage: {
            input_tokens: 2,
            cache_creation_input_tokens: 1427,
            cache_read_input_tokens: 293974,
            output_tokens: 1268
          }
        }
      })
    ];
    expect(extractTurn(lines)).toMatchObject({
      inputTokens: 2,
      cacheCreationInputTokens: 1427,
      cacheReadInputTokens: 293974,
      outputTokens: 1268
    });
  });

  test('defaults cache token fields to zero, not null/undefined, when absent from usage', () => {
    const lines = [
      JSON.stringify({ type: 'user', message: { content: 'hello' } }),
      JSON.stringify({
        type: 'assistant',
        message: { model: 'claude-opus-5', usage: { input_tokens: 10, output_tokens: 5 } }
      })
    ];
    const turn = extractTurn(lines);
    expect(turn.cacheCreationInputTokens).toBe(0);
    expect(turn.cacheReadInputTokens).toBe(0);
  });
});

describe('readTranscriptLines()', () => {
  let fixtureDir;

  beforeAll(() => {
    fixtureDir = fs.mkdtempSync(path.join(os.tmpdir(), 'token-usage-transcript-'));
  });

  afterAll(() => {
    fs.rmSync(fixtureDir, { recursive: true, force: true });
  });

  test('splits an existing transcript into lines', () => {
    const file = path.join(fixtureDir, 'transcript.jsonl');
    fs.writeFileSync(file, 'line-one\nline-two');
    expect(readTranscriptLines(file)).toEqual(['line-one', 'line-two']);
  });

  test('returns null (after one retry) when the path is missing', () => {
    expect(readTranscriptLines(path.join(fixtureDir, 'nope.jsonl'))).toBeNull();
  });

  test('returns null, with no retry, for an undefined path', () => {
    expect(readTranscriptLines(undefined)).toBeNull();
  });
});

describe('enqueueRow() / listPendingFiles()', () => {
  let fixtureDir;

  beforeEach(() => {
    fixtureDir = fs.mkdtempSync(path.join(os.tmpdir(), 'token-usage-pending-'));
  });

  afterEach(() => {
    fs.rmSync(fixtureDir, { recursive: true, force: true });
  });

  test('writes a row that listPendingFiles then finds', () => {
    enqueueRow({ Username: 'dev' }, fixtureDir);
    const files = listPendingFiles(fixtureDir);
    expect(files).toHaveLength(1);
    expect(JSON.parse(fs.readFileSync(files[0], 'utf8'))).toEqual({ Username: 'dev' });
  });

  test('returns files oldest-first', () => {
    fs.mkdirSync(fixtureDir, { recursive: true });
    fs.writeFileSync(path.join(fixtureDir, '200-b.json'), '{}');
    fs.writeFileSync(path.join(fixtureDir, '100-a.json'), '{}');
    const files = listPendingFiles(fixtureDir);
    expect(files.map((file) => path.basename(file))).toEqual(['100-a.json', '200-b.json']);
  });

  test('returns an empty array when the directory does not exist', () => {
    expect(listPendingFiles(path.join(fixtureDir, 'missing'))).toEqual([]);
  });
});

describe('flushPendingQueue()', () => {
  let fixtureDir;
  let server;
  let received;
  let config;

  beforeEach(() => {
    fixtureDir = fs.mkdtempSync(path.join(os.tmpdir(), 'token-usage-flush-'));
    received = [];
    server = require('http').createServer((req, res) => {
      let body = '';
      req.on('data', (chunk) => {
        body += chunk;
      });
      req.on('end', () => {
        received.push(JSON.parse(body));
        res.writeHead(204);
        res.end();
      });
    });
    return new Promise((resolve) => {
      server.listen(0, '127.0.0.1', () => {
        config = { baseUrl: `http://127.0.0.1:${server.address().port}`, apiKey: 'k' };
        resolve();
      });
    });
  });

  afterEach(() => {
    fs.rmSync(fixtureDir, { recursive: true, force: true });
    return new Promise((resolve) => server.close(() => resolve()));
  });

  test('sends a queued row and deletes it on success', async () => {
    enqueueRow({ Username: 'dev' }, fixtureDir);
    const files = listPendingFiles(fixtureDir);
    await flushPendingQueue(files, config);
    expect(received).toEqual([{ Username: 'dev' }]);
    expect(listPendingFiles(fixtureDir)).toEqual([]);
  });

  test('drops a file older than MAX_PENDING_AGE_MS without retrying it', async () => {
    const file = path.join(fixtureDir, 'stale.json');
    fs.writeFileSync(file, JSON.stringify({ Username: 'old' }));
    const eightDaysAgo = new Date(Date.now() - 8 * 24 * 60 * 60 * 1000);
    fs.utimesSync(file, eightDaysAgo, eightDaysAgo);
    await flushPendingQueue([file], config);
    expect(received).toEqual([]);
    expect(fs.existsSync(file)).toBe(false);
  });

  test('leaves the file in place when the server is unreachable', async () => {
    const deadServer = require('http').createServer();
    await new Promise((resolve) => deadServer.listen(0, '127.0.0.1', resolve));
    const deadPort = deadServer.address().port;
    await new Promise((resolve) => deadServer.close(() => resolve()));
    const unreachableConfig = { baseUrl: `http://127.0.0.1:${deadPort}`, apiKey: 'k' };

    enqueueRow({ Username: 'dev' }, fixtureDir);
    const files = listPendingFiles(fixtureDir);
    await flushPendingQueue(files, unreachableConfig);
    expect(listPendingFiles(fixtureDir)).toHaveLength(1);
  });
});
