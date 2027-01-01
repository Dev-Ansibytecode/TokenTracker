# Configuration

## Server settings

Set these as environment variables. For local development you can use `dotnet user-secrets` instead, with `:` in place of `__`. Never put real values in `appsettings.json`.

### Required

The server refuses to start if any of these is missing or blank.

| Variable | Purpose |
|---|---|
| `ConnectionStrings__TokenTracker` | Read/write connection to the `TokenUsageTracker` database |
| `ConnectionStrings__TokenTrackerReader` | Read-only connection for the dashboard |
| `TokenTracker__OtelApiKey` | Key that developer machines send. Use a long random value |
| `Dashboard__Username` | Dashboard login name |
| `Dashboard__PasswordHash` | Output of the `hash-password` command, never the password itself |

Example connection string:

```
Server=sql.example.com;Database=TokenUsageTracker;User Id=TokenTrackerWriter;Password=<password>;Encrypt=True;
```

To generate a key:

```powershell
$bytes = [byte[]]::new(32)
[Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
[BitConverter]::ToString($bytes) -replace '-'
```

### Optional

These allow a separate browser-based client to post usage. This repository does not include one. Leave them blank to turn that off.

| Variable | Purpose |
|---|---|
| `TokenTracker__ApiKey` | Key for the browser client |
| `TokenTracker__AllowedExtensionOrigin` | The one origin allowed to call the API from a browser |

## Claude Code variables

The installer scripts set these for the current Windows user. On macOS or Linux, export them in your shell profile.

| Variable | Value |
|---|---|
| `CLAUDE_CODE_ENABLE_TELEMETRY` | `1` |
| `OTEL_METRICS_EXPORTER` | `otlp` |
| `OTEL_LOGS_EXPORTER` | `none` |
| `OTEL_TRACES_EXPORTER` | `none` |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `http/json`. The server does not accept protobuf |
| `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE` | `cumulative`. This makes a retried export harmless |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | The server's base URL, without `/v1/metrics` |
| `OTEL_EXPORTER_OTLP_HEADERS` | `X-Api-Key=<key>` |
| `OTEL_METRIC_EXPORT_INTERVAL` | `60000` |
| `OTEL_RESOURCE_ATTRIBUTES` | `host.name=<machine>` |

See Anthropic's [monitoring documentation](https://code.claude.com/docs/en/monitoring-usage) for the full list.

## Project names

The CLI hook uses the Git repository's folder name. OpenTelemetry records have no project unless the repository sets one in its `.claude/settings.json`:

```json
{
  "env": {
    "OTEL_RESOURCE_ATTRIBUTES": "project.name=storefront"
  }
}
```

This replaces the machine-wide value, so `host.name` is lost for that project unless you repeat it.

## Model rates

Weighted consumption multiplies each token type by a rate relative to input tokens. Rates are in `dbo.RateConfig`, matched on the exact model name. A model without a row counts every token as 1, so add new models as you adopt them:

```sql
INSERT INTO dbo.RateConfig (Model, OutputMultiplier) VALUES (N'<model-name>', 5.0);
```

Cache writes default to 1.25 and cache reads to 0.1. Check current ratios against Anthropic's pricing page.
