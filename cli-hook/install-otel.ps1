<#
.SYNOPSIS
  Turns on Claude Code's built-in OpenTelemetry export on this PC and points it
  at TokenTracker.Api's /v1/metrics collector.

.DESCRIPTION
  Sets the OTEL_* / CLAUDE_CODE_ENABLE_TELEMETRY variables as USER-level
  environment variables, which Claude Code reads on startup. Re-running is safe:
  every variable is simply overwritten with the current values.

  Why this exists
  ---------------
  Claude Code's OTel exporter runs client-side and is its documented way to
  report usage. It works on plans that cannot use Anthropic's organization
  reporting APIs. The Stop hook, by contrast, reads undocumented on-disk files
  and can break on any Claude Code release.

  Why user environment variables and not .claude\settings.json
  -------------------------------------------------------------
  OTEL_EXPORTER_OTLP_HEADERS has to carry the collector's API key literally -
  Claude Code's settings `env` block does no interpolation. Putting it in
  settings.json means the secret sits in a JSON file that gets opened, pasted
  into chats and copied between machines during troubleshooting. A user-scoped
  environment variable is still plaintext on disk, but it is not in a file
  people share. It is also removable in one line (see the bottom of this file).

.PARAMETER CollectorUrl
  Base URL of the deployed TokenTracker.Api, WITHOUT the /v1/metrics suffix -
  the OTLP exporter appends that itself. Example: https://tokentracker.example.com

.PARAMETER ApiKey
  The value configured as TokenTracker__OtelApiKey on the collector. Never
  echoed by this script and never written to any file in the repo.

.PARAMETER ExportIntervalMs
  How often Claude Code ships a counter snapshot. Defaults to Claude Code's own
  default of 60000. Lower means fresher data and more requests; the collector's
  upsert is idempotent for cumulative totals, which this script requests.

.PARAMETER AllowInsecureHttp
  Required to proceed with an http:// collector URL. Without TLS the API key
  travels in a plaintext request header on every export, so this is refused by
  default and should only ever be used against localhost during development.

.EXAMPLE
  .\install-otel.ps1 -CollectorUrl https://tokentracker.example.com -ApiKey '<key>'

.EXAMPLE
  .\install-otel.ps1 -CollectorUrl http://localhost:5000 -ApiKey 'dev-key' -AllowInsecureHttp
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string] $CollectorUrl,

    [Parameter(Mandatory = $true)]
    [string] $ApiKey,

    [int] $ExportIntervalMs = 60000,

    [switch] $AllowInsecureHttp
)

$ErrorActionPreference = 'Stop'

# --- 1. Validate the collector URL -------------------------------------------

$trimmedUrl = $CollectorUrl.TrimEnd('/')

if ($trimmedUrl -match '/v1/metrics$') {
    throw "Pass the base URL only - the OTLP exporter appends /v1/metrics itself. Got: $CollectorUrl"
}

try {
    $parsedUrl = [System.Uri] $trimmedUrl
} catch {
    throw "CollectorUrl is not a valid absolute URL: $CollectorUrl"
}

if (-not $parsedUrl.IsAbsoluteUri) {
    throw "CollectorUrl must be absolute, e.g. https://tokentracker.example.com. Got: $CollectorUrl"
}

if ($parsedUrl.Scheme -ne 'https') {
    if (-not $AllowInsecureHttp) {
        throw @"
Refusing to configure a non-HTTPS collector.

The API key is sent as a plaintext request header on every export, so an
http:// endpoint exposes it to anything on the network path. Deploy the
collector behind TLS, or re-run with -AllowInsecureHttp if this is a local
development endpoint you accept that risk for.

Got: $trimmedUrl
"@
    }

    Write-Host "WARNING: configuring a plaintext HTTP collector - the API key will travel unencrypted." -ForegroundColor Yellow
}

if ([string]::IsNullOrWhiteSpace($ApiKey)) {
    throw 'ApiKey must not be empty.'
}

# --- 2. The variables --------------------------------------------------------
#
# OTEL_EXPORTER_OTLP_PROTOCOL is http/json on purpose. Claude Code's default is
# http/protobuf, which TokenTracker.Api cannot parse - it reads OTLP/JSON with
# System.Text.Json rather than pulling in protobuf codegen. Changing this to
# protobuf silently stops ingestion.
#
# Only metrics are exported. OTEL_LOGS_EXPORTER stays off: the events stream
# carries prompt and tool metadata this collector has no use for, and shipping
# it would mean sending far more about developers' sessions than token counting
# needs. Turn it on deliberately, if ever, not by default.
$variables = [ordered]@{
    'CLAUDE_CODE_ENABLE_TELEMETRY' = '1'
    'OTEL_METRICS_EXPORTER'        = 'otlp'
    'OTEL_LOGS_EXPORTER'           = 'none'
    'OTEL_TRACES_EXPORTER'         = 'none'
    'OTEL_EXPORTER_OTLP_PROTOCOL'  = 'http/json'
    # Cumulative totals make a retried export harmless: the collector replaces the
    # stored value. Claude Code defaults to delta, which the collector adds.
    'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE' = 'cumulative'
    'OTEL_EXPORTER_OTLP_ENDPOINT'  = $trimmedUrl
    'OTEL_EXPORTER_OTLP_HEADERS'   = "X-Api-Key=$ApiKey"
    'OTEL_METRIC_EXPORT_INTERVAL'  = "$ExportIntervalMs"
    # host.name is the OTel semantic convention the collector maps to
    # MachineName. Without it, rows cannot be told apart per machine.
    'OTEL_RESOURCE_ATTRIBUTES'     = "host.name=$env:COMPUTERNAME"
}

foreach ($name in $variables.Keys) {
    [Environment]::SetEnvironmentVariable($name, $variables[$name], 'User')

    # Never print the headers value - it contains the API key.
    $display = if ($name -eq 'OTEL_EXPORTER_OTLP_HEADERS') { 'X-Api-Key=<redacted>' } else { $variables[$name] }
    Write-Host ("  {0,-30} = {1}" -f $name, $display) -ForegroundColor DarkGray
}

Write-Host ""
Write-Host "Claude Code OTel export configured for $env:COMPUTERNAME." -ForegroundColor Green
Write-Host "Open a NEW terminal before starting Claude Code - existing shells keep the old environment." -ForegroundColor Cyan
Write-Host ""

# --- 3. Per-project attribution (manual, and deliberately not guessed here) ---

Write-Host @"
Optional - per-project attribution
-----------------------------------
OTEL_RESOURCE_ATTRIBUTES is fixed per machine, so it cannot know which project
a session is in. ActiveProjectName therefore lands NULL for OTel rows unless
each repo declares itself. To attribute a repo, add this to that repo's
.claude/settings.json (project-level, committed with the repo):

  {
    "env": {
      "OTEL_RESOURCE_ATTRIBUTES": "host.name=$env:COMPUTERNAME,project.name=<RepoName>"
    }
  }

Note this replaces the machine-wide value rather than adding to it, so repeat
host.name there as shown. The Stop hook's own ActiveProjectName column is
unaffected and keeps working per project.
"@ -ForegroundColor DarkGray

Write-Host @"
To undo
--------
Remove-Item Env:\CLAUDE_CODE_ENABLE_TELEMETRY -ErrorAction SilentlyContinue
'CLAUDE_CODE_ENABLE_TELEMETRY','OTEL_METRICS_EXPORTER','OTEL_LOGS_EXPORTER',
'OTEL_TRACES_EXPORTER','OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE','OTEL_EXPORTER_OTLP_PROTOCOL','OTEL_EXPORTER_OTLP_ENDPOINT',
'OTEL_EXPORTER_OTLP_HEADERS','OTEL_METRIC_EXPORT_INTERVAL','OTEL_RESOURCE_ATTRIBUTES' |
  ForEach-Object { [Environment]::SetEnvironmentVariable(`$_, `$null, 'User') }
"@ -ForegroundColor DarkGray
