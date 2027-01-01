<#
.SYNOPSIS
  Registers the Claude Code token-usage Stop hook (and a lightweight
  UserPromptSubmit utilization heartbeat) at the USER level, so both fire for
  every project on this PC (not just one repo).

.DESCRIPTION
  Merges Stop and UserPromptSubmit hook entries into
  %USERPROFILE%\.claude\settings.json, pointing at this script's own
  absolute path. Creates the file if it doesn't exist; merges into any
  existing hooks.Stop/hooks.UserPromptSubmit arrays without disturbing other
  hooks already registered there. Safe to re-run (won't add a duplicate
  entry).

  Also writes %USERPROFILE%\.claude-token-tracker\collector.json, telling the
  hook where to post and with which API key. That file - not an environment
  variable - is what the hook actually reads, because a file read behaves
  identically no matter how Claude Code was launched. Environment variables
  do not: they reach the hook when Claude Code runs from a terminal, but NOT
  when it runs inside the VS Code extension, whose host process does not pick
  up user-level environment changes even across a full application restart.

  No SQL credential is involved: the hook posts to ingestion-api's
  POST /api/token-usage rather than writing to SQL directly, and needs no npm
  install (zero runtime dependencies - see package.json).

  Values default to whatever install-otel.ps1 already configured, so on a
  machine that has run it, this script needs no arguments at all.

  This does NOT touch any project-level .claude\settings.json.

.PARAMETER CollectorUrl
  Base URL of the deployed TokenTracker.Api, e.g. https://tokentracker.example.com.
  Defaults to OTEL_EXPORTER_OTLP_ENDPOINT if install-otel.ps1 already set it.

.PARAMETER ApiKey
  The value configured as TokenTracker__OtelApiKey on the server. Defaults to
  the key inside OTEL_EXPORTER_OTLP_HEADERS if install-otel.ps1 already set it.
  Never echoed by this script.

.EXAMPLE
  .\install-hook.ps1

.EXAMPLE
  .\install-hook.ps1 -CollectorUrl https://tokentracker.example.com -ApiKey '<key>'
#>
param(
    [string] $CollectorUrl,
    [string] $ApiKey
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$trackerScript = Join-Path $scriptDir 'track-token-usage.js'
if (-not (Test-Path $trackerScript)) {
    throw "track-token-usage.js not found next to install-hook.ps1 at: $trackerScript"
}

# --- 1. Collector config file -------------------------------------------------
# This file, not an environment variable, is what the hook reads - see this
# script's help and track-token-usage.js's resolveApiConfig for why.

if (-not $CollectorUrl) {
    $CollectorUrl = [Environment]::GetEnvironmentVariable('OTEL_EXPORTER_OTLP_ENDPOINT', 'User')
}
if (-not $ApiKey) {
    $otelHeaders = [Environment]::GetEnvironmentVariable('OTEL_EXPORTER_OTLP_HEADERS', 'User')
    if ($otelHeaders -match '(?:^|,)\s*X-Api-Key=([^,]+)') {
        $ApiKey = $Matches[1].Trim()
    }
}

if (-not $CollectorUrl -or -not $ApiKey) {
    throw @"
Cannot determine where to send tracking data.

Pass them explicitly:
  .\install-hook.ps1 -CollectorUrl https://<server> -ApiKey '<key>'

or run install-otel.ps1 first, which sets the values this script falls back to.
"@
}

$configDir = Join-Path $env:USERPROFILE '.claude-token-tracker'
$configPath = Join-Path $configDir 'collector.json'
if (-not (Test-Path $configDir)) {
    New-Item -ItemType Directory -Path $configDir | Out-Null
}

# Set-Content -Encoding utf8 writes a UTF-8 BOM under Windows PowerShell 5.1
# (the built-in powershell.exe, not pwsh 7+) - and a BOM breaks
# track-token-usage.js's JSON.parse(fs.readFileSync(path, 'utf8')), which
# does not strip one. [System.IO.File]::WriteAllText with an explicit
# UTF8Encoding($false) writes BOM-free UTF-8 on both PowerShell versions.
$configJson = [PSCustomObject]@{
    collectorUrl = $CollectorUrl.TrimEnd('/')
    apiKey       = $ApiKey
} | ConvertTo-Json
[System.IO.File]::WriteAllText($configPath, $configJson, [System.Text.UTF8Encoding]::new($false))

# Never print the key itself.
Write-Host "Wrote $configPath (collectorUrl = $($CollectorUrl.TrimEnd('/')), apiKey = <redacted>)." -ForegroundColor Green

# --- 2. User-level Claude Code settings.json ---------------------------------

$claudeDir = Join-Path $env:USERPROFILE '.claude'
$settingsPath = Join-Path $claudeDir 'settings.json'
# The config path is baked into the command itself, computed here from
# $env:USERPROFILE - the same value that verifiably finds collector.json in
# a plain PowerShell session - so the hook's own Node process never needs to
# re-derive it via os.homedir(), which has disagreed with this on more than
# one developer machine for reasons not worth chasing further.
$hookCommand = "node `"$trackerScript`" `"$configPath`""
# Matches this script's own trackerScript path regardless of arguments, so a
# re-run replaces an old-format entry (registered before the config path was
# passed as an argument) instead of adding a second, duplicate Stop hook.
$hookCommandPattern = [regex]::Escape("node `"$trackerScript`"")

if (-not (Test-Path $claudeDir)) {
    New-Item -ItemType Directory -Path $claudeDir | Out-Null
}

if (Test-Path $settingsPath) {
    $raw = Get-Content $settingsPath -Raw
    # Windows PowerShell 5.1's ConvertFrom-Json (unlike PowerShell 7+, and
    # unlike Claude Code's own parser) rejects a trailing comma before a
    # closing brace/bracket - real JSON this file can still end up with (seen
    # on a live developer machine). Stripping it here means a settings.json
    # already in that state self-heals the moment this script runs, instead
    # of failing on every 5.1 machine it happens to have reached.
    $sanitized = $raw -replace ',(\s*[}\]])', '$1'
    $settings = if ($sanitized.Trim()) { $sanitized | ConvertFrom-Json } else { [PSCustomObject]@{} }
} else {
    $settings = [PSCustomObject]@{}
}

if (-not $settings.PSObject.Properties['hooks']) {
    $settings | Add-Member -MemberType NoteProperty -Name 'hooks' -Value ([PSCustomObject]@{})
}

# Registered for both Stop (end of turn - real token usage, posted to
# /api/token-usage) and UserPromptSubmit (start of turn - a lightweight
# five-hour-utilization heartbeat only, posted to the separate
# /api/usage-heartbeat endpoint - see migration 016 and
# postAccountUtilizationHeartbeat in track-token-usage.js). A prior attempt
# at UserPromptSubmit coverage posted a zero-token ClaudeTokenUsage row and
# was reverted for polluting Raw Usage/KPI counts; routing
# UserPromptSubmit to the heartbeat-only endpoint instead means it never
# touches that table, so this can't repeat that mistake. The script itself
# branches on hook_event_name (see main() in track-token-usage.js) to decide
# which endpoint(s) a given invocation posts to.
foreach ($eventName in @('Stop', 'UserPromptSubmit')) {
    if (-not $settings.hooks.PSObject.Properties[$eventName]) {
        $settings.hooks | Add-Member -MemberType NoteProperty -Name $eventName -Value @()
    }

    $existingEntries = @($settings.hooks.$eventName)
    $isThisHook = { param($cmd) $cmd -match $hookCommandPattern }
    $otherEntries = @($existingEntries | Where-Object {
        -not ($_.hooks | Where-Object { & $isThisHook $_.command })
    })
    $hadExistingEntry = $existingEntries.Count -ne $otherEntries.Count

    $newEntry = [PSCustomObject]@{
        matcher = ''
        hooks   = @(
            [PSCustomObject]@{
                type    = 'command'
                command = $hookCommand
                timeout = 20000
            }
        )
    }
    $settings.hooks.$eventName = @($otherEntries + $newEntry)

    if ($hadExistingEntry) {
        Write-Host "Updated the existing $eventName hook entry in $settingsPath (now passes the config path explicitly)." -ForegroundColor Green
    } else {
        Write-Host "Registered $eventName hook in $settingsPath - token usage will now be tracked for every project." -ForegroundColor Green
    }
}

# BOM-free for the same reason as collector.json above - Claude Code's own
# settings.json parser tolerates a BOM, but there is no reason to rely on that.
$settingsJson = $settings | ConvertTo-Json -Depth 20
[System.IO.File]::WriteAllText($settingsPath, $settingsJson, [System.Text.UTF8Encoding]::new($false))

Write-Host ""
Write-Host "Done. Nothing else to install - no npm install, no config file." -ForegroundColor Green
