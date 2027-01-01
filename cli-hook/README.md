# CLI hook and heartbeat poller

These scripts run on developer machines. To install them, follow the [installation guide](../docs/INSTALLATION.md#3-set-up-developer-machines).

| File | Purpose |
|---|---|
| `install-all.ps1` | Sets up OpenTelemetry, and the hook with `-IncludeCliHook` |
| `install-otel.ps1` | Sets up OpenTelemetry export only |
| `install-hook.ps1` | Registers the hook only |
| `install-heartbeat-poller.ps1` | Registers the poller as a scheduled task |
| `track-token-usage.js` | The hook |
| `scheduled-heartbeat-poller.js` | The poller |

The hook and poller need Node.js but no npm packages.

## The hook

Claude Code runs the hook on two events:

- **`Stop`**, when a turn ends: posts that turn's tokens to `/api/token-usage`.
- **`UserPromptSubmit`**, when a prompt is sent: posts the account's current limits to `/api/usage-heartbeat`.

It never blocks a session: it always exits successfully. If the server is unreachable, it saves the record and retries on later turns for up to seven days.

It reads the session transcript and `~/.claude.json`. Anthropic does not document either format, so a Claude Code release can break it. OpenTelemetry export is not affected.

## The poller

The poller runs every minute as a Windows scheduled task. It reads the five-hour and seven-day percentages from `~/.claude.json` and posts them.

It sends whatever Claude Code last saved there and cannot refresh it. If the dashboard shows an old percentage, open **Account & Usage** in Claude Code.

## Troubleshooting

Check the logs first:

```powershell
Get-Content "$env:USERPROFILE\.claude-token-tracker\hook.log" -Tail 20
Get-Content "$env:USERPROFILE\.claude-token-tracker\poller.log" -Tail 20
```

| Problem | Check |
|---|---|
| No `hook.log` | Rerun `install-hook.ps1`, then restart Claude Code. Check that `node --version` works |
| A log line shows `(missing)` | `collector.json` is missing or incomplete. Rerun `install-hook.ps1` |
| Posts fail with 401 | The key does not match `TokenTracker__OtelApiKey` on the server |
| Posts fail or time out | Open `<server>/health` from that machine |
| No limits shown | Open **Account & Usage** in Claude Code once |
| Poller does not run | `Get-ScheduledTask -TaskName 'TokenTrackerAppHeartbeatPoller'` |

## Tests

```powershell
npm ci
npm test
```
