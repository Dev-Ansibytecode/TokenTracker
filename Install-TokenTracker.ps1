<#
.SYNOPSIS
  One-file, one-command setup for Claude token tracking. No repo checkout,
  no Node.js, no npm - just this file.

.DESCRIPTION
  Turns on Claude Code's built-in OpenTelemetry export and points it at the
  company's TokenTracker.Api server. That's the entire install: Claude Code
  reports usage automatically from then on, every session, forever. Nothing
  to run daily, nothing to keep running locally.

  Distribute this ONE file to developers (network share, Teams, email, or
  host it on the server itself) and have them run:

      powershell -ExecutionPolicy Bypass -File .\Install-TokenTracker.ps1

  Re-running is safe - it just overwrites the same settings.

.NOTES
  Fill in $CollectorUrl and $ApiKey below ONCE before distributing this file,
  so developers don't need to pass anything. They can still override with
  -CollectorUrl / -ApiKey if you'd rather hand those out separately.
#>
[CmdletBinding()]
param(
    [string] $CollectorUrl = 'https://REPLACE-WITH-YOUR-SERVER',
    [string] $ApiKey       = 'REPLACE-WITH-YOUR-OTEL-API-KEY',
    [switch] $AllowInsecureHttp
)

$ErrorActionPreference = 'Stop'

if ($CollectorUrl -eq 'https://REPLACE-WITH-YOUR-SERVER' -or $ApiKey -eq 'REPLACE-WITH-YOUR-OTEL-API-KEY') {
    throw "This file hasn't been configured yet - fill in `$CollectorUrl and `$ApiKey at the top of Install-TokenTracker.ps1 before distributing it (or pass -CollectorUrl / -ApiKey)."
}

$trimmedUrl = $CollectorUrl.TrimEnd('/')
if ($trimmedUrl -match '/v1/metrics$') {
    throw "CollectorUrl must be the base URL only, e.g. https://tokentracker.example.com - the exporter appends /v1/metrics itself."
}

try {
    $parsedUrl = [System.Uri] $trimmedUrl
} catch {
    throw "CollectorUrl is not a valid URL: $CollectorUrl"
}

if ($parsedUrl.Scheme -ne 'https' -and -not $AllowInsecureHttp) {
    throw "Refusing a non-HTTPS collector ($trimmedUrl) - the API key would travel in plaintext. Use an https:// URL, or pass -AllowInsecureHttp for local testing only."
}

$variables = [ordered]@{
    'CLAUDE_CODE_ENABLE_TELEMETRY' = '1'
    'OTEL_METRICS_EXPORTER'        = 'otlp'
    'OTEL_LOGS_EXPORTER'           = 'none'
    'OTEL_TRACES_EXPORTER'         = 'none'
    'OTEL_EXPORTER_OTLP_PROTOCOL'  = 'http/json'
    # Cumulative totals make a retried export harmless. Claude Code defaults to delta.
    'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE' = 'cumulative'
    'OTEL_EXPORTER_OTLP_ENDPOINT'  = $trimmedUrl
    'OTEL_EXPORTER_OTLP_HEADERS'   = "X-Api-Key=$ApiKey"
    'OTEL_METRIC_EXPORT_INTERVAL'  = '60000'
    'OTEL_RESOURCE_ATTRIBUTES'     = "host.name=$env:COMPUTERNAME"
}

foreach ($name in $variables.Keys) {
    [Environment]::SetEnvironmentVariable($name, $variables[$name], 'User')
}

Write-Host ""
Write-Host "Done. Claude token tracking is now on for $env:COMPUTERNAME." -ForegroundColor Green
Write-Host "Open a NEW terminal before using Claude Code - existing terminals keep the old settings." -ForegroundColor Cyan
Write-Host "Nothing else to install or run - this never needs to be run again unless the server URL or key changes." -ForegroundColor DarkGray
