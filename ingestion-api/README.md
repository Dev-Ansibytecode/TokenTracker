# TokenTracker.Api

An ASP.NET Core application that receives usage and serves the dashboard. See [Installation](../docs/INSTALLATION.md) and [Configuration](../docs/CONFIGURATION.md) for setup.

`TokenTracker.Api/TokenTracker.Api.http` has ready-made requests for local testing.

## Ingestion endpoints

These use the `X-Api-Key` header, not the dashboard login.

| Endpoint | Sent by | Key | Stored in |
|---|---|---|---|
| `POST /v1/metrics` | Claude Code's OpenTelemetry exporter | `OtelApiKey` | `ClaudeCodeOtelUsage` |
| `POST /api/token-usage` | CLI hook, or an optional browser client | `OtelApiKey` or `ApiKey` | `ClaudeTokenUsage` |
| `POST /api/usage-heartbeat` | CLI hook and poller | `OtelApiKey` | `ClaudeAccountUtilization` |
| `GET /health` | Anyone | None | Nothing |

A missing or wrong key returns `401`. A database error returns `500` with no details; the cause is in the server log.

### `POST /api/token-usage`

Stores one turn. The body is defined in `Models/TokenUsageRequest.cs`. The server sets the IP address from the connection, and the source from the key. Returns `201`, or `400` with field errors.

### `POST /api/usage-heartbeat`

Updates one account's current limits. The body is defined in `Models/AccountUtilizationHeartbeatRequest.cs`. There is one row per email address and no history. Returns `204`, or `400` with field errors.

### `POST /v1/metrics`

Accepts OTLP metrics as JSON, optionally compressed with gzip. Protobuf is not supported. The path is fixed by the OTLP specification.

It stores `claude_code.token.usage` and `claude_code.cost.usage`, and ignores Claude Code's other metrics.

| Column | Attribute |
|---|---|
| `SessionId` | `session.id`. Data without it is dropped |
| `EmailAddress` | `user.email` |
| `OrganizationUuid` | `organization.id` |
| `UserAccountUuid` | `user.account_uuid`, else `user.account_id` |
| `MachineName` | `host.name`, else `machine.name` |
| `TerminalType` | `terminal.type`, else `terminal_type` |
| `ActiveProjectName` | `project.name`, else `active_project_name` |

If some data points are dropped, the response is `200` with a `partialSuccess` count, and the reasons are logged.

**Totals, not events.** Claude Code exports counters repeatedly. There is one row per counter, and how an export is applied depends on its temporality:

- A **cumulative** export replaces the stored value, so a retry changes nothing. The installers request this.
- A **delta** export, Claude Code's default, is added to the stored value. If a response is lost and the export is retried, it can be counted twice.

## Dashboard

Every dashboard route needs the login cookie. The data endpoints return `401` without it instead of redirecting.

| Route | Purpose |
|---|---|
| `/Dashboard` | Summary, charts and live limits |
| `/Dashboard/Sessions` | Usage by five-hour window |
| `/Dashboard/Weighted` | Weighted consumption by record |
| `/Dashboard/RawUsage` | All records. Not in the menu |
| `GET /dashboard/api/usage-data` | JSON behind every page, filtered by query string |
| `GET /dashboard/api/filter-options` | Values for the filter lists |
| `GET /dashboard/export/{raw-usage,weighted-consumption,sessions}` | CSV of all matching rows |

The dashboard combines hook and OpenTelemetry records. The query and its double-counting rule are in `Data/UsageRepository.cs`.

## Tests

```powershell
dotnet test TokenTracker.Api.Tests
```
