# TokenTracker

[![CI](https://github.com/Dev-Ansibytecode/TokenTracker/actions/workflows/ci.yml/badge.svg)](https://github.com/Dev-Ansibytecode/TokenTracker/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A self-hosted Claude Code usage dashboard for teams that run .NET and SQL Server.

See who is using Claude Code, on which projects and models, and how close each account is to its five-hour limit. All data stays in your own database.

![TokenTracker dashboard with demo data](docs/images/dashboard.png)

![Usage grouped into five-hour sessions](docs/images/sessions.png)

*The screenshots use invented demo data.*

## Features

- **Team dashboard:** token usage by person, project, model and day
- **Weighted consumption:** one comparable figure per model, using rates you can edit
- **Five-hour sessions:** usage grouped into five-hour windows per Claude account
- **Live limits:** current five-hour usage for each active account
- **Spike detection:** flags a day at least twice a person's own average
- **CSV export:** every grid, with the current filters applied
- **No prompt text:** only counts and metadata are stored. See [Privacy](docs/PRIVACY.md).

## How it works

```mermaid
flowchart LR
    subgraph dev [Developer machine]
        CC[Claude Code]
        HK[CLI hook]
        PO[Heartbeat poller]
        CC -->|each turn| HK
    end
    subgraph srv [Your server]
        API[TokenTracker.Api]
        DB[(SQL Server)]
        UI[Dashboard]
    end
    CC -->|OpenTelemetry metrics| API
    HK -->|usage and limits| API
    PO -->|limits, every minute| API
    API --> DB
    DB --> UI
```

There are two ways to collect usage. You can run either or both.

| | OpenTelemetry export | CLI hook |
|---|---|---|
| Setup | One script, no repository checkout | Repository checkout and Node.js |
| Source | Claude Code's documented exporter | Undocumented local files; can break on a Claude Code release |
| Detail | Totals per session and model | One record per turn, with the slash command used |
| Project names | Only if set in each repository | Automatic |
| Five-hour limits | No | Yes |

If a session is reported by both, the dashboard uses the hook's records and ignores the OpenTelemetry total, so nothing is counted twice.

## Quick start

This runs everything on one Windows machine for evaluation. You need the [.NET 10 SDK](https://dotnet.microsoft.com/download), SQL Server LocalDB and `sqlcmd`.

```powershell
git clone https://github.com/Dev-Ansibytecode/TokenTracker.git
cd TokenTracker

# 1. Create the database. Choose a password when prompted.
.\db\apply-migrations.ps1 -Server '(localdb)\MSSQLLocalDB'

# 2. Choose a dashboard password and copy the hash it prints.
dotnet run --project ingestion-api/TokenTracker.Api -- hash-password

# 3. Configure and start the server.
$db = 'Server=(localdb)\MSSQLLocalDB;Database=TokenUsageTracker;Trusted_Connection=True;TrustServerCertificate=True;'
$env:ConnectionStrings__TokenTracker = $db
$env:ConnectionStrings__TokenTrackerReader = $db
$env:TokenTracker__OtelApiKey = 'local-test-key'
$env:Dashboard__Username = 'admin'
$env:Dashboard__PasswordHash = '<hash from step 2>'
dotnet run --project ingestion-api/TokenTracker.Api
```

In a second terminal, point Claude Code at it:

```powershell
.\cli-hook\install-otel.ps1 -CollectorUrl http://localhost:5088 -ApiKey 'local-test-key' -AllowInsecureHttp
```

Open a **new** terminal, use Claude Code for a minute or two, then sign in at <http://localhost:5088>.

For a team deployment, follow the [installation guide](docs/INSTALLATION.md).

## Documentation

| Guide | Contents |
|---|---|
| [Installation](docs/INSTALLATION.md) | Server, database, developer machines, upgrade and uninstall |
| [Configuration](docs/CONFIGURATION.md) | Every setting, model rates and project names |
| [Privacy](docs/PRIVACY.md) | What is collected, and how to delete it |
| [API reference](ingestion-api/README.md) | Endpoints and how metrics are stored |
| [CLI hook and poller](cli-hook/README.md) | How the hook works, and troubleshooting |

## Limitations

- The installer scripts are for Windows. On macOS or Linux, set the [OpenTelemetry variables](docs/CONFIGURATION.md#claude-code-variables) yourself.
- The dashboard shows times in India Standard Time (UTC+05:30).
- The dashboard has one shared login, not one per person.
- An OpenTelemetry record counts on the day its session was last active.
- Weighted consumption is for comparison. It is not a bill.

## Contributing

Bug reports and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md). Report security problems privately, as described in [SECURITY.md](SECURITY.md).

## About

TokenTracker is built and maintained by [AnsiByteCode](https://github.com/Dev-Ansibytecode) and released under the [MIT License](LICENSE).

This is an independent project. It is not affiliated with or endorsed by Anthropic. Claude and Claude Code are trademarks of Anthropic.
