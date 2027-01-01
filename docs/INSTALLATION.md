# Installation

This guide sets up TokenTracker for a team. To try it on one machine first, use the [quick start](../README.md#quick-start).

## Requirements

| Where | What |
|---|---|
| Server | The ASP.NET Core 10 runtime, or the Hosting Bundle for IIS |
| Database | SQL Server. Tested on SQL Server 2025 LocalDB |
| Build machine | .NET 10 SDK, and `sqlcmd` in `PATH` |
| Developer machines | Windows and Claude Code. The CLI hook and poller also need Node.js |

**Use HTTPS in production.** Every request carries an API key. The dashboard's login cookie is also marked secure, so signing in over plain HTTP fails outside development.

## 1. Create the database

Run this with a login that can create databases and logins:

```powershell
$reader = Read-Host 'Reader password' -AsSecureString
$writer = Read-Host 'Writer password' -AsSecureString
.\db\apply-migrations.ps1 -Server 'sql.example.com' -ReaderPassword $reader -WriterPassword $writer
```

It creates the `TokenUsageTracker` database, applies every migration, and adds two logins:

- `TokenTrackerWriter` stores incoming usage.
- `TokenTrackerReader` can only read. The dashboard uses it.

For SQL authentication, pass `-Username` and put the password in the `SQLCMDPASSWORD` environment variable. Add `-TrustServerCertificate` only if the server uses a self-signed certificate.

The `admin_grant_and_apply_*.sql` files are not needed for a new installation.

## 2. Deploy the server

Create the dashboard password hash:

```powershell
dotnet run --project ingestion-api/TokenTracker.Api -- hash-password
```

Publish the application:

```powershell
dotnet publish ingestion-api/TokenTracker.Api -c Release -o publish
```

Host the `publish` folder in IIS, or run `dotnet TokenTracker.Api.dll` behind an HTTPS reverse proxy. Set the required values from [Configuration](CONFIGURATION.md#server-settings) as environment variables. The server refuses to start if one is missing.

Check that it is running:

```powershell
Invoke-RestMethod https://tokentracker.example.com/health
```

## 3. Set up developer machines

Tell your team what is collected before you do this. See [Privacy](PRIVACY.md).

### Option A: OpenTelemetry only

This needs no repository checkout. Set the server URL and key at the top of a private copy of `Install-TokenTracker.ps1`, share that copy internally, and have each developer run:

```powershell
powershell -ExecutionPolicy Bypass -File .\Install-TokenTracker.ps1
```

Never commit the filled-in copy. Files named `*.local.ps1` are ignored by Git.

### Option B: OpenTelemetry and the CLI hook

This adds per-turn records, automatic project names and five-hour limits. Keep the repository in a permanent folder, because Claude Code runs the hook from there.

```powershell
cd cli-hook
.\install-all.ps1 -CollectorUrl https://tokentracker.example.com -OtelApiKey '<key>' -IncludeCliHook
```

Open a **new** terminal afterwards. Existing terminals keep the old settings.

### Optional: heartbeat poller

The hook reports limits only while someone is working. The poller also reports them every minute in between. Run this in an administrator PowerShell, after option B:

```powershell
.\install-heartbeat-poller.ps1
```

## 4. Check that it works

1. Use Claude Code for a minute or two.
2. Sign in to the dashboard. It shows yesterday and today by default.
3. If nothing appears, check the server log. For the hook, see [Troubleshooting](../cli-hook/README.md#troubleshooting).

## Upgrade

1. Back up the database.
2. Apply any new files in `db/migrations`, in number order. Do not run `apply-migrations.ps1`; it is for new installations.
3. Publish and deploy the new version.
4. Rerun the installer on developer machines if the changelog says so.

## Uninstall

On each developer machine, remove the OpenTelemetry settings:

```powershell
'CLAUDE_CODE_ENABLE_TELEMETRY','OTEL_METRICS_EXPORTER','OTEL_LOGS_EXPORTER',
'OTEL_TRACES_EXPORTER','OTEL_EXPORTER_OTLP_PROTOCOL','OTEL_EXPORTER_OTLP_ENDPOINT',
'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE','OTEL_EXPORTER_OTLP_HEADERS',
'OTEL_METRIC_EXPORT_INTERVAL','OTEL_RESOURCE_ATTRIBUTES' |
  ForEach-Object { [Environment]::SetEnvironmentVariable($_, $null, 'User') }
```

If you use other OpenTelemetry tools, check first that they do not rely on these variables.

If you installed the hook, delete the entries that run `track-token-usage.js` from `Stop` and `UserPromptSubmit` in `%USERPROFILE%\.claude\settings.json`. If you installed the poller, run this as administrator:

```powershell
Unregister-ScheduledTask -TaskName 'TokenTrackerAppHeartbeatPoller'
```

Then delete `%USERPROFILE%\.claude-token-tracker`. It holds the API key, the logs and any unsent records.
