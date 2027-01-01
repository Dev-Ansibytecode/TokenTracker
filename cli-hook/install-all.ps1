<#
.SYNOPSIS
  One-time developer setup: turns on Claude Code token tracking against the
  centrally deployed TokenTracker.Api. Runs install-otel.ps1 (required) and,
  optionally, install-hook.ps1 (adds per-turn command detail + the five-hour
  usage-limit %).

.DESCRIPTION
  Nothing this script sets up needs to be "started" again - the OTel export
  is built into the Claude Code CLI itself and fires automatically on every
  session once the environment variables below are set, and the Stop hook
  (if enabled) is invoked automatically by Claude Code after every turn.
  Re-running this script is safe.

  -IncludeCliHook needs no SQL credential of any kind: track-token-usage.js
  posts to ingestion-api's POST /api/token-usage instead of writing to SQL directly, using the same
  server URL and API key passed here. The only extra requirement is that the
  cli-hook folder itself - not just this one file - needs to be present on
  this machine (see track-token-usage.js).

.PARAMETER CollectorUrl
  Base URL of the deployed TokenTracker.Api, e.g. https://tokentracker.example.com

.PARAMETER OtelApiKey
  The value configured as TokenTracker__OtelApiKey on the server.

.PARAMETER IncludeCliHook
  Also run install-hook.ps1, for per-turn command detail and the five-hour
  usage-limit % (data OTel alone cannot provide - see ingestion-api/README.md).

.PARAMETER AllowInsecureHttp
  Required when CollectorUrl is http:// rather than https://. Use it for local
  testing only. Without it, install-otel.ps1
  refuses to configure a plaintext collector, since the API key would
  otherwise travel unencrypted on every export.

.EXAMPLE
  .\install-all.ps1 -CollectorUrl https://tokentracker.example.com -OtelApiKey '<key>'

.EXAMPLE
  .\install-all.ps1 -CollectorUrl https://tokentracker.example.com -OtelApiKey '<key>' -IncludeCliHook
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string] $CollectorUrl,

    [Parameter(Mandatory = $true)]
    [string] $OtelApiKey,

    [switch] $IncludeCliHook,

    [switch] $AllowInsecureHttp
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

Write-Host "=== Step 1/2: OTel export (required - this is what reports token/cost usage) ===" -ForegroundColor Cyan
& (Join-Path $scriptDir 'install-otel.ps1') -CollectorUrl $CollectorUrl -ApiKey $OtelApiKey -AllowInsecureHttp:$AllowInsecureHttp

if ($IncludeCliHook) {
    Write-Host ""
    Write-Host "=== Step 2/2: Stop hook (adds per-turn command detail + 5hr limit %) ===" -ForegroundColor Cyan
    & (Join-Path $scriptDir 'install-hook.ps1') -CollectorUrl $CollectorUrl -ApiKey $OtelApiKey
} else {
    Write-Host ""
    Write-Host "Skipped the Stop hook. Re-run with -IncludeCliHook to add per-turn command detail + the 5hr limit %." -ForegroundColor DarkGray
}

Write-Host ""
Write-Host "Done. Open a NEW terminal before using Claude Code - tracking now runs automatically on every session, nothing further to start." -ForegroundColor Green
