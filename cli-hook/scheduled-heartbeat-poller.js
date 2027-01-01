'use strict';

/**
 * Scheduled heartbeat poller — runs every minute by default to post account utilization
 * data to ingestion-api, keeping the dashboard fresh even when Claude Code isn't active.
 *
 * Registered as a Windows Task Scheduler job by install-heartbeat-poller.ps1
 * Reads the same ~/.claude.json that the Stop hook reads for utilization data.
 * Posts to the same /api/usage-heartbeat endpoint, using the same collector config.
 *
 * This poller deliberately does NOT spawn `claude -p "/usage"`: that child
 * process opened a visible console window on every run. It only reads whatever
 * Claude Code last cached in ~/.claude.json and posts it.
 */

const fs = require('fs');
const os = require('os');
const path = require('path');

// --- Constants ---------------------------------------------------------------

const COLLECTOR_CONFIG_PATH = path.join(os.homedir(), '.claude-token-tracker', 'collector.json');
const LOG_PATH = path.join(os.homedir(), '.claude-token-tracker', 'poller.log');
const HEARTBEAT_API_PATH = '/api/usage-heartbeat';
const HEARTBEAT_TIMEOUT_MS = 5000;

// --- Helpers (duplicated from track-token-usage.js) -------------------------

function stripBom(text) {
  return text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
}

function accountConfigPath() {
  return path.join(os.homedir(), '.claude.json');
}

function readAccountConfigFile(filePath) {
  try {
    const parsed = JSON.parse(fs.readFileSync(filePath, 'utf8'));
    return parsed && typeof parsed === 'object' ? parsed : null;
  } catch {
    return null;
  }
}

function subscriptionField(value, maxChars) {
  if (typeof value !== 'string') {
    return null;
  }
  const trimmed = value.trim();
  return trimmed ? (trimmed.length <= maxChars ? trimmed : trimmed.slice(0, maxChars)) : null;
}

function readAccountEmail(filePath = accountConfigPath()) {
  const parsed = readAccountConfigFile(filePath);
  const oauthAccount = (parsed && parsed.oauthAccount) || {};
  return subscriptionField(oauthAccount.emailAddress, 320);
}

function utilizationPercentField(value) {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 && value <= 100
    ? value
    : null;
}

function resetsAtField(value) {
  if (typeof value !== 'string' || !value.trim()) {
    return null;
  }
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? null : date;
}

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

function readFiveHourUtilization(filePath = accountConfigPath()) {
  return readUtilizationWindow(filePath, 'five_hour');
}

function readSevenDayUtilization(filePath = accountConfigPath()) {
  return readUtilizationWindow(filePath, 'seven_day');
}

function extractApiKeyFromOtelHeaders(headers) {
  const match = /(?:^|,)\s*X-Api-Key=([^,]+)/i.exec(headers || '');
  return match ? match[1].trim() : undefined;
}

function readCollectorConfigFile(filePath = COLLECTOR_CONFIG_PATH) {
  try {
    const parsed = JSON.parse(stripBom(fs.readFileSync(filePath, 'utf8')));
    const baseUrl = typeof parsed.collectorUrl === 'string' ? parsed.collectorUrl.trim() : '';
    const apiKey = typeof parsed.apiKey === 'string' ? parsed.apiKey.trim() : '';
    return baseUrl && apiKey ? { baseUrl, apiKey } : null;
  } catch (error) {
    logDiagnostic(`readCollectorConfigFile failed: ${error.code || error.message}`);
    return null;
  }
}

function resolveApiConfig(filePath = COLLECTOR_CONFIG_PATH) {
  const fromFile = readCollectorConfigFile(filePath);
  if (fromFile) {
    return fromFile;
  }
  return {
    baseUrl: process.env.OTEL_EXPORTER_OTLP_ENDPOINT,
    apiKey: extractApiKeyFromOtelHeaders(process.env.OTEL_EXPORTER_OTLP_HEADERS)
  };
}

function buildAccountUtilizationUrl(baseUrl) {
  return `${String(baseUrl || '').replace(/\/+$/, '')}${HEARTBEAT_API_PATH}`;
}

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

function logDiagnostic(message) {
  try {
    fs.mkdirSync(path.dirname(LOG_PATH), { recursive: true });
    fs.appendFileSync(LOG_PATH, `${new Date().toISOString()} ${message}\n`);
  } catch {
    // Best effort
  }
}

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
        response.resume();
        response.on('end', () => {
          if (response.statusCode && response.statusCode >= 200 && response.statusCode < 300) {
            resolve();
          } else {
            reject(new Error(`HTTP ${response.statusCode}`));
          }
        });
      }
    );
    request.on('timeout', () => request.destroy(new Error('request timed out')));
    request.on('error', reject);
    request.write(payload);
    request.end();
  });
}

function postHeartbeat(body, config) {
  return postJson(buildAccountUtilizationUrl(config.baseUrl), body, config.apiKey, HEARTBEAT_TIMEOUT_MS);
}

// --- Main --------------------------------------------------------------------

async function main() {
  logDiagnostic('poller invoked');

  const config = resolveApiConfig();
  if (!config.baseUrl || !config.apiKey) {
    logDiagnostic(`config missing: baseUrl=${config.baseUrl || '(missing)'} apiKey=${config.apiKey ? 'present' : '(missing)'}`);
    process.exit(1);
  }

  const email = readAccountEmail();
  const fiveHourUtilization = readFiveHourUtilization();
  const sevenDayUtilization = readSevenDayUtilization();

  if (!email || fiveHourUtilization.percent === null) {
    logDiagnostic('skipped: no email or no cached utilization');
    process.exit(0);
  }

  const body = buildHeartbeatBody(email, fiveHourUtilization, sevenDayUtilization);
  try {
    await postHeartbeat(body, config);
    logDiagnostic(`posted: five_hour=${body.FiveHourUtilizationPercent}% seven_day=${body.SevenDayUtilizationPercent ?? '(none)'}%`);
    process.exit(0);
  } catch (error) {
    logDiagnostic(`post failed: ${error.message}`);
    process.exit(1);
  }
}

main();
