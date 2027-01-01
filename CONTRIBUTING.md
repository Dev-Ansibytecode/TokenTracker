# Contributing

Thank you for helping to improve TokenTracker.

## Before you start

- For a bug or a small fix, open an issue or a pull request directly.
- For a larger change, open an issue first so we can agree on the approach.
- Report security problems privately. See [SECURITY.md](SECURITY.md).

## Set up

Follow the [quick start](README.md#quick-start). You need the .NET 10 SDK, Node.js 22, SQL Server LocalDB and `sqlcmd`.

## Run the tests

```powershell
dotnet test ingestion-api/TokenTracker.Api.Tests
cd cli-hook
npm ci
npm test
```

The tests do not cover SQL. If you change a query or migration, check it against a local database.

## Guidelines

- Keep each pull request to one change, and add tests for new behavior.
- Never edit a released migration. Add a new numbered file that is safe to run twice.
- The hook must never interrupt a Claude Code session, and must not gain runtime dependencies.
- Update the documentation and `CHANGELOG.md` when behavior changes.
- Do not commit secrets, personal data or internal host names. Use `example.com` in examples.

By contributing, you agree that your work is released under the [MIT License](LICENSE) and that you will follow the [Code of Conduct](CODE_OF_CONDUCT.md).
