<#
.SYNOPSIS
Registers the scheduled heartbeat poller with Windows Task Scheduler.

.DESCRIPTION
Creates a Windows Task Scheduler job that runs scheduled-heartbeat-poller.js every 1 minute.
This keeps the dashboard utilization data fresh even when Claude Code isn't active.

Requires:
- Windows 10/11 (Task Scheduler)
- Node.js in PATH
- Admin privileges to register the task

.EXAMPLE
PS> .\install-heartbeat-poller.ps1
#>

param(
  [string] $PollerScript = (Join-Path $PSScriptRoot 'scheduled-heartbeat-poller.js'),
  [int] $IntervalMinutes = 1,
  [string] $TaskName = 'TokenTrackerAppHeartbeatPoller'
)

# Check if Node.js is available
Write-Host "Checking for Node.js..."
$nodeExe = (Get-Command node -ErrorAction SilentlyContinue).Source
if (-not $nodeExe) {
  Write-Host "ERROR: Node.js not found in PATH" -ForegroundColor Red
  exit 1
}
Write-Host "Found: $nodeExe" -ForegroundColor Green

# Check if poller script exists
if (-not (Test-Path $PollerScript)) {
  Write-Host "ERROR: Poller script not found: $PollerScript" -ForegroundColor Red
  exit 1
}
Write-Host "Found poller script: $PollerScript" -ForegroundColor Green

# Check admin privileges
$isAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")
if (-not $isAdmin) {
  Write-Host "ERROR: This script requires administrator privileges" -ForegroundColor Red
  Write-Host "Please run PowerShell as Administrator and try again"
  exit 1
}

# Stop existing task if present
Write-Host "Checking for existing task '$TaskName'..."
$existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existingTask) {
  Write-Host "Removing existing task..."
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
  Start-Sleep -Seconds 1
}

# Create trigger (every N minutes)
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes) -RepetitionDuration (New-TimeSpan -Days 365)

# Run via the hidden-window VBScript wrapper (run-poller-hidden.vbs), not
# node.exe directly - otherwise Task Scheduler flashes a console window on
# every firing, all day, forever, whether or not anyone's
# actively using Claude Code. wscript.exe never allocates a console for
# anything it launches, which node.exe run directly always would. Safe here
# specifically because the poller takes no piped input (see the .vbs's own
# header) - this trick would NOT be safe for the Claude Code hook itself,
# which needs stdin passthrough.
$vbsWrapper = Join-Path $PSScriptRoot 'run-poller-hidden.vbs'
if (-not (Test-Path $vbsWrapper)) {
  Write-Host "ERROR: run-poller-hidden.vbs not found: $vbsWrapper" -ForegroundColor Red
  exit 1
}

$action = New-ScheduledTaskAction `
  -Execute (Join-Path $env:SystemRoot 'System32\wscript.exe') `
  -Argument "//B ""$vbsWrapper"" ""$PollerScript"""

# Create task settings
$settings = New-ScheduledTaskSettingsSet `
  -AllowStartIfOnBatteries `
  -DontStopIfGoingOnBatteries `
  -StartWhenAvailable `
  -RunOnlyIfNetworkAvailable `
  -RunOnlyIfIdle:$false

# Register task (runs as current user, no password stored)
Write-Host "Registering scheduled task..."
Register-ScheduledTask `
  -TaskName $TaskName `
  -Trigger $trigger `
  -Action $action `
  -Settings $settings `
  -RunLevel Highest `
  -Description "TokenTracker: Poll utilization every $IntervalMinutes minutes" `
  -Force | Out-Null

Write-Host "SUCCESS: Task '$TaskName' registered" -ForegroundColor Green
Write-Host ""
Write-Host "Task details:"
Write-Host "  Name:     $TaskName"
Write-Host "  Script:   $PollerScript"
Write-Host "  Interval: $IntervalMinutes minutes"
Write-Host "  User:     $(whoami)"
Write-Host ""
Write-Host "To verify:"
Write-Host "  Get-ScheduledTask -TaskName '$TaskName'"
Write-Host ""
Write-Host "To remove:"
Write-Host "  Unregister-ScheduledTask -TaskName '$TaskName'"
Write-Host ""
Write-Host "Logs:"
Write-Host "  $env:USERPROFILE\.claude-token-tracker\poller.log"
