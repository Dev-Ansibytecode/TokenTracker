# Privacy

TokenTracker records how much identifiable people use Claude Code. If you deploy it, you are responsible for telling them and for meeting the laws that apply to you.

Data goes only to the server you configure. The project's authors receive nothing.

## What is stored

| Data | OpenTelemetry | CLI hook | Poller |
|---|---|---|---|
| Claude account email | Yes | Yes | Yes |
| Windows username | No | Yes | Yes |
| Machine name | Yes | Yes | Yes |
| IP address | Yes | Yes | No |
| Project name | If configured | Yes | No |
| Session ID, model, token counts | Yes | Yes | No |
| Slash command name | No | Yes | No |
| Estimated cost | Yes | No | No |
| Organization and account IDs, terminal type | Yes | No | No |
| Five-hour usage percentage | No | Yes | Yes |
| Seven-day usage percentage | No | Yes | Yes |

## What is not stored

Prompts, responses, code and command arguments are never sent to the server. The hook does read the local session transcript, to find token counts and the command name. The installers turn off OpenTelemetry logs and traces.

## Files on developer machines

The hook and poller use `%USERPROFILE%\.claude-token-tracker`:

- `collector.json` holds the server URL and API key, in plain text.
- `hook.log` and `poller.log` hold diagnostics.
- `pending` holds usage records that could not be sent. They are dropped after seven days.

The OpenTelemetry key is stored in a user environment variable, also in plain text.

## Who can see it

Anyone with the shared dashboard login can see everyone's usage.

## Deleting data

Nothing is deleted automatically. To remove one person:

```sql
DELETE FROM dbo.ClaudeTokenUsage         WHERE EmailAddress = N'person@example.com';
DELETE FROM dbo.ClaudeCodeOtelUsage      WHERE EmailAddress = N'person@example.com';
DELETE FROM dbo.ClaudeAccountUtilization WHERE EmailAddress = N'person@example.com';
```

To remove records older than a year:

```sql
DELETE FROM dbo.ClaudeTokenUsage    WHERE CreatedAt  < DATEADD(YEAR, -1, SYSUTCDATETIME());
DELETE FROM dbo.ClaudeCodeOtelUsage WHERE LastSeenAt < DATEADD(YEAR, -1, SYSUTCDATETIME());
```
