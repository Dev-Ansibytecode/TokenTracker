# Changelog

This project follows [Semantic Versioning](https://semver.org).

## [1.0.0] - 2027-01-01

First public release.

### Added

- Dashboard with usage by person, project and model, five-hour sessions, live limits and CSV export
- Usage collection through Claude Code's OpenTelemetry exporter and an optional CLI hook
- OpenTelemetry usage in the dashboard, without double counting sessions the hook also reports
- `db/apply-migrations.ps1` for new databases, and a `hash-password` command

### Security

- The server refuses to start when a required setting is blank
- A blank API key never authenticates a request

### Upgrading from an internal version

- Rerun `Install-TokenTracker.ps1` or `install-otel.ps1` on every developer machine. They now request cumulative totals, so a retried export is not counted twice.
