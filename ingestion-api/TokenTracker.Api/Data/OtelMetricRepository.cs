using System.Text.Json;
using Dapper;
using Microsoft.Data.SqlClient;
using TokenTracker.Api.Models;

namespace TokenTracker.Api.Data;

/// <summary>
/// Upserts Claude Code OTel metric series into dbo.ClaudeCodeOtelUsage
/// (migration 015).
///
/// Why an upsert and not an insert
/// --------------------------------
/// Claude Code's exporter ships a snapshot of each monotonic counter every
/// OTEL_METRIC_EXPORT_INTERVAL (60s by default), so the same series arrives
/// over and over with a growing total. Inserting each snapshot would multiply
/// a session's tokens by the number of exports it lived through. Instead one
/// row per series holds the newest total, matched on the key that
/// UX_ClaudeCodeOtelUsage_Series enforces.
///
/// A CUMULATIVE snapshot (OTel temporality 2, the default) replaces the stored
/// value — the snapshot *is* the running total. A DELTA snapshot (temporality
/// 1) is added to it. That distinction rides on each row as IsDelta because
/// choosing wrong is a silent multi-fold error in either direction.
///
/// Idempotency: replaying an identical cumulative payload is a no-op, which
/// matters because an OTLP exporter retries on 5xx and 429.
/// </summary>
public sealed class OtelMetricRepository
{
    /// <summary>
    /// One round trip for the whole batch: the series arrive as a JSON
    /// parameter, OPENJSON shreds them, and a single MERGE applies them.
    ///
    /// WITH (HOLDLOCK) is required, not decorative. Without it two concurrent
    /// MERGEs for the same new series can both miss on the match and both take
    /// the INSERT path, which then violates the unique index. With several
    /// developer machines exporting on the same 60s cadence, that race is
    /// routine rather than theoretical.
    ///
    /// Attribution columns are refreshed through COALESCE(source, target) so a
    /// batch that happens to omit an attribute cannot erase a value already
    /// known for that series.
    /// </summary>
    private const string UpsertSql = """
        MERGE dbo.ClaudeCodeOtelUsage WITH (HOLDLOCK) AS target
        USING (
            SELECT
                j.SessionId,
                j.MetricName,
                j.TokenType,
                j.Model,
                j.QuerySource,
                j.SeriesStartUnixNano,
                j.Value,
                j.IsDelta,
                j.EmailAddress,
                j.OrganizationUuid,
                j.UserAccountUuid,
                j.MachineName,
                j.TerminalType,
                j.ActiveProjectName
            FROM OPENJSON(@Payload)
            WITH (
                SessionId           NVARCHAR(100)  '$.SessionId',
                MetricName          NVARCHAR(100)  '$.MetricName',
                TokenType           NVARCHAR(20)   '$.TokenType',
                Model               NVARCHAR(100)  '$.Model',
                QuerySource         NVARCHAR(50)   '$.QuerySource',
                SeriesStartUnixNano DECIMAL(20, 0) '$.SeriesStartUnixNano',
                Value               DECIMAL(38, 6) '$.Value',
                IsDelta             BIT            '$.IsDelta',
                EmailAddress        NVARCHAR(320)  '$.EmailAddress',
                OrganizationUuid    NVARCHAR(100)  '$.OrganizationUuid',
                UserAccountUuid     NVARCHAR(100)  '$.UserAccountUuid',
                MachineName         NVARCHAR(255)  '$.MachineName',
                TerminalType        NVARCHAR(100)  '$.TerminalType',
                ActiveProjectName   NVARCHAR(200)  '$.ActiveProjectName'
            ) AS j
        ) AS source
        ON  target.SessionId           = source.SessionId
        AND target.MetricName          = source.MetricName
        AND target.TokenType           = source.TokenType
        AND target.Model               = source.Model
        AND target.QuerySource         = source.QuerySource
        AND target.SeriesStartUnixNano = source.SeriesStartUnixNano
        WHEN MATCHED THEN UPDATE SET
            target.CumulativeValue   = CASE WHEN source.IsDelta = 1
                                            THEN target.CumulativeValue + source.Value
                                            ELSE source.Value END,
            target.EmailAddress      = COALESCE(source.EmailAddress,      target.EmailAddress),
            target.OrganizationUuid  = COALESCE(source.OrganizationUuid,  target.OrganizationUuid),
            target.UserAccountUuid   = COALESCE(source.UserAccountUuid,   target.UserAccountUuid),
            target.MachineName       = COALESCE(source.MachineName,       target.MachineName),
            target.TerminalType      = COALESCE(source.TerminalType,      target.TerminalType),
            target.ActiveProjectName = COALESCE(source.ActiveProjectName, target.ActiveProjectName),
            target.IpAddress         = COALESCE(@IpAddress,               target.IpAddress),
            target.LastSeenAt        = SYSUTCDATETIME()
        WHEN NOT MATCHED BY TARGET THEN INSERT
            (SessionId, MetricName, TokenType, Model, QuerySource, SeriesStartUnixNano,
             CumulativeValue, EmailAddress, OrganizationUuid, UserAccountUuid,
             MachineName, TerminalType, ActiveProjectName, IpAddress, Source,
             FirstSeenAt, LastSeenAt)
        VALUES
            (source.SessionId, source.MetricName, source.TokenType, source.Model,
             source.QuerySource, source.SeriesStartUnixNano,
             source.Value, source.EmailAddress, source.OrganizationUuid, source.UserAccountUuid,
             source.MachineName, source.TerminalType, source.ActiveProjectName, @IpAddress, N'otel',
             SYSUTCDATETIME(), SYSUTCDATETIME());
        """;

    /// <summary>
    /// Pinned deliberately. The OPENJSON paths above are PascalCase, which is
    /// what System.Text.Json emits by default — but ASP.NET Core's own JSON
    /// defaults are camelCase, so leaving this to "whatever the default is"
    /// invites a future config change to silently rename every property and
    /// turn each upsert into a row of NULLs.
    /// </summary>
    private static readonly JsonSerializerOptions PayloadOptions = new()
    {
        PropertyNamingPolicy = null
    };

    private readonly string _connectionString;

    public OtelMetricRepository(string connectionString)
    {
        _connectionString = connectionString;
    }

    /// <summary>
    /// Applies one batch of series. Returns the number of series applied.
    /// </summary>
    public async Task<int> UpsertAsync(
        IReadOnlyCollection<OtelMetricSeries> series,
        string? ipAddress,
        CancellationToken cancellationToken)
    {
        if (series.Count == 0)
        {
            return 0;
        }

        var payload = JsonSerializer.Serialize(series, PayloadOptions);

        await using var connection = new SqlConnection(_connectionString);
        var command = new CommandDefinition(
            UpsertSql,
            new { Payload = payload, IpAddress = ipAddress },
            cancellationToken: cancellationToken);

        await connection.ExecuteAsync(command);
        return series.Count;
    }
}
