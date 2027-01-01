using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using Dapper;
using Microsoft.Data.SqlClient;
using TokenTracker.Api.Models;

namespace TokenTracker.Api.Data;

/// <summary>
/// Read-only dashboard queries, run through the SELECT-only TokenTrackerReader
/// login (migration 013). Every WHERE clause uses parameters, never
/// concatenated user input.
/// </summary>
public sealed class UsageRepository
{
    /// <summary>
    /// Hook and OTel usage in one shape. All dashboard queries read from this.
    ///
    /// Hook rows are one per turn. OTel rows are one per (session, model), because
    /// the exporter sends running totals: summing over series is correct, since each
    /// series is one token type, query source or counter reset.
    ///
    /// A machine may run both collectors. Both report the same Claude Code session
    /// id, so a session with any real hook usage is taken from the hook alone and
    /// never counted twice.
    ///
    /// ClaudeTokenUsage.CreatedAt is India Standard Time wall clock (migration 003)
    /// while the OTel table is UTC, so OTel times are converted to match. OTel ids
    /// are negated to keep them distinct from hook ids.
    /// </summary>
    private const string CombinedUsage = """
        (
            SELECT Id, Username, IpAddress, MachineName, SessionId, CommandType, Model,
                   InputTokens, OutputTokens, CacheCreationInputTokens, CacheReadInputTokens,
                   TotalTokens, CreatedAt, EmailAddress, ActiveProjectName,
                   FiveHourUtilizationPercent, FiveHourResetsAt, Source, WeightedConsumption
            FROM dbo.vw_ClaudeTokenUsageWeighted

            UNION ALL

            SELECT o.Id, COALESCE(o.EmailAddress, N'unknown'), o.IpAddress, o.MachineName,
                   o.SessionId, N'otel', o.Model,
                   o.InputTokens, o.OutputTokens, o.CacheCreationInputTokens, o.CacheReadInputTokens,
                   o.InputTokens + o.OutputTokens + o.CacheCreationInputTokens + o.CacheReadInputTokens,
                   CAST(o.LastSeenAt AT TIME ZONE 'UTC' AT TIME ZONE 'India Standard Time' AS DATETIME2(7)),
                   o.EmailAddress, o.ActiveProjectName,
                   CAST(NULL AS TINYINT), CAST(NULL AS DATETIME2(7)), N'otel',
                   (o.InputTokens              * COALESCE(rc.InputMultiplier, 1.0))
                 + (o.OutputTokens             * COALESCE(rc.OutputMultiplier, 1.0))
                 + (o.CacheCreationInputTokens * COALESCE(rc.CacheCreationMultiplier, 1.0))
                 + (o.CacheReadInputTokens     * COALESCE(rc.CacheReadMultiplier, 1.0))
            FROM
            (
                SELECT -MIN(Id) AS Id, SessionId, NULLIF(Model, N'') AS Model, EmailAddress,
                       MAX(IpAddress) AS IpAddress, MachineName, ActiveProjectName,
                       MAX(LastSeenAt) AS LastSeenAt,
                       CAST(SUM(CASE WHEN TokenType = N'input'         THEN CumulativeValue ELSE 0 END) AS BIGINT) AS InputTokens,
                       CAST(SUM(CASE WHEN TokenType = N'output'        THEN CumulativeValue ELSE 0 END) AS BIGINT) AS OutputTokens,
                       CAST(SUM(CASE WHEN TokenType = N'cacheCreation' THEN CumulativeValue ELSE 0 END) AS BIGINT) AS CacheCreationInputTokens,
                       CAST(SUM(CASE WHEN TokenType = N'cacheRead'     THEN CumulativeValue ELSE 0 END) AS BIGINT) AS CacheReadInputTokens
                FROM dbo.ClaudeCodeOtelUsage
                WHERE MetricName = N'claude_code.token.usage'
                GROUP BY SessionId, Model, EmailAddress, MachineName, ActiveProjectName
            ) o
            LEFT JOIN dbo.RateConfig rc ON rc.Model = o.Model
            WHERE NOT EXISTS
            (
                SELECT 1 FROM dbo.ClaudeTokenUsage h
                WHERE h.SessionId = o.SessionId AND h.TotalTokens > 0
            )
        ) AS usage
        """;

    private readonly string _connectionString;

    public UsageRepository(string connectionString)
    {
        _connectionString = connectionString;
    }

    private static bool IsAll(string? value) => string.IsNullOrWhiteSpace(value) || value == "All";

    /// <summary>
    /// Builds the shared WHERE clause over CombinedUsage's columns.
    /// </summary>
    private static string BuildWhere(UsageFilter filter, DynamicParameters parameters)
    {
        var conditions = new List<string>();

        if (filter.DateFrom is not null)
        {
            conditions.Add("CreatedAt >= @DateFrom");
            parameters.Add("DateFrom", filter.DateFrom.Value);
        }
        if (filter.DateTo is not null)
        {
            // Inclusive of the whole "to" day.
            conditions.Add("CreatedAt < @DateTo");
            parameters.Add("DateTo", filter.DateTo.Value.Date.AddDays(1));
        }
        if (!IsAll(filter.Username))
        {
            conditions.Add("Username = @Username");
            parameters.Add("Username", filter.Username);
        }
        if (!IsAll(filter.ActiveProjectName))
        {
            conditions.Add("ActiveProjectName = @ActiveProjectName");
            parameters.Add("ActiveProjectName", filter.ActiveProjectName);
        }
        if (!IsAll(filter.Source))
        {
            conditions.Add("Source = @Source");
            parameters.Add("Source", filter.Source);
        }
        if (!IsAll(filter.Model))
        {
            conditions.Add("Model = @Model");
            parameters.Add("Model", filter.Model);
        }
        if (!IsAll(filter.CommandType))
        {
            conditions.Add("CommandType = @CommandType");
            parameters.Add("CommandType", filter.CommandType);
        }
        if (!IsAll(filter.MachineName))
        {
            conditions.Add("MachineName = @MachineName");
            parameters.Add("MachineName", filter.MachineName);
        }

        return conditions.Count == 0 ? "1 = 1" : string.Join(" AND ", conditions);
    }

    public async Task<IReadOnlyList<UsageRow>> GetRawUsageAsync(UsageFilter filter)
    {
        var parameters = new DynamicParameters();
        var where = BuildWhere(filter, parameters);
        var sql = $"""
            SELECT Id, Username, IpAddress, MachineName, SessionId, CommandType, Model,
                   InputTokens, OutputTokens, CacheCreationInputTokens, CacheReadInputTokens,
                   TotalTokens, CreatedAt, EmailAddress, ActiveProjectName,
                   FiveHourUtilizationPercent, FiveHourResetsAt, Source
            FROM {CombinedUsage}
            WHERE {where}
            ORDER BY CreatedAt DESC;
            """;

        await using var connection = new SqlConnection(_connectionString);
        var rows = await connection.QueryAsync<UsageRow>(sql, parameters);
        return rows.AsList();
    }

    public async Task<IReadOnlyList<WeightedUsageRow>> GetWeightedUsageAsync(UsageFilter filter)
    {
        var parameters = new DynamicParameters();
        var where = BuildWhere(filter, parameters);
        var sql = $"""
            SELECT Id, Username, IpAddress, MachineName, SessionId, CommandType, Model,
                   InputTokens, OutputTokens, CacheCreationInputTokens, CacheReadInputTokens,
                   TotalTokens, CreatedAt, EmailAddress, ActiveProjectName,
                   FiveHourUtilizationPercent, FiveHourResetsAt, Source, WeightedConsumption
            FROM {CombinedUsage}
            WHERE {where}
            ORDER BY WeightedConsumption DESC;
            """;

        await using var connection = new SqlConnection(_connectionString);
        var rows = await connection.QueryAsync<WeightedUsageRow>(sql, parameters);
        return rows.AsList();
    }

    /// <summary>
    /// Groups usage into 5-hour windows per Claude account, in memory. This does not
    /// use dbo.vw_ClaudeTokenUsageSessions: that view needs OrganizationUuid, which
    /// no collector writes, so it matches nothing. Grouping is by EmailAddress, which
    /// is what identifies a Claude account.
    /// </summary>
    public async Task<IReadOnlyList<SessionRow>> GetSessionsAsync(UsageFilter filter)
    {
        var sql = $"""
            SELECT Id, Username, IpAddress, MachineName, SessionId, CommandType, Model,
                   InputTokens, OutputTokens, CacheCreationInputTokens, CacheReadInputTokens,
                   TotalTokens, CreatedAt, EmailAddress, ActiveProjectName,
                   FiveHourUtilizationPercent, FiveHourResetsAt, Source, WeightedConsumption
            FROM {CombinedUsage}
            WHERE EmailAddress IS NOT NULL
            ORDER BY EmailAddress, CreatedAt, Id;
            """;

        await using var connection = new SqlConnection(_connectionString);
        var rows = await connection.QueryAsync<WeightedUsageRow>(sql);

        var sessioned = new List<SessionRow>();
        string? currentEmail = null;
        DateTime anchor = default;
        var seq = 0;

        foreach (var row in rows)
        {
            if (row.EmailAddress != currentEmail)
            {
                currentEmail = row.EmailAddress;
                anchor = row.CreatedAt;
                seq = 1;
            }
            else if (row.CreatedAt > anchor.AddHours(5))
            {
                anchor = row.CreatedAt;
                seq++;
            }

            if (!MatchesSessionFilter(row, filter))
            {
                continue;
            }

            sessioned.Add(new SessionRow
            {
                EmailAddress = row.EmailAddress,
                SessionSeq = seq,
                SessionStart = anchor,
                SessionEnd = anchor.AddHours(5),
                Id = row.Id,
                Username = row.Username,
                MachineName = row.MachineName,
                CommandType = row.CommandType,
                Model = row.Model,
                InputTokens = row.InputTokens,
                OutputTokens = row.OutputTokens,
                CacheCreationInputTokens = row.CacheCreationInputTokens,
                CacheReadInputTokens = row.CacheReadInputTokens,
                TotalTokens = row.TotalTokens,
                CreatedAt = row.CreatedAt,
                ActiveProjectName = row.ActiveProjectName,
                WeightedConsumption = row.WeightedConsumption,
                FiveHourUtilizationPercent = row.FiveHourUtilizationPercent,
                FiveHourResetsAt = row.FiveHourResetsAt,
            });
        }

        return sessioned
            .OrderByDescending(r => r.SessionStart)
            .ThenByDescending(r => r.SessionSeq)
            .ToList();
    }

    /// <summary>Mirrors BuildWhere's filter set, applied in memory (see GetSessionsAsync).</summary>
    private static bool MatchesSessionFilter(WeightedUsageRow row, UsageFilter filter)
    {
        if (filter.DateFrom is not null && row.CreatedAt < filter.DateFrom.Value) return false;
        if (filter.DateTo is not null && row.CreatedAt >= filter.DateTo.Value.Date.AddDays(1)) return false;
        if (!IsAll(filter.Username) && row.Username != filter.Username) return false;
        if (!IsAll(filter.ActiveProjectName) && row.ActiveProjectName != filter.ActiveProjectName) return false;
        if (!IsAll(filter.Source) && row.Source != filter.Source) return false;
        if (!IsAll(filter.Model) && row.Model != filter.Model) return false;
        if (!IsAll(filter.CommandType) && row.CommandType != filter.CommandType) return false;
        if (!IsAll(filter.MachineName) && row.MachineName != filter.MachineName) return false;
        return true;
    }

    public async Task<IReadOnlyList<SummaryRow>> GetSummaryAsync(UsageFilter filter)
    {
        var parameters = new DynamicParameters();
        var where = BuildWhere(filter, parameters);
        var sql = $"""
            SELECT Username, EmailAddress, ActiveProjectName, Source,
                   COUNT(*) AS RequestCount,
                   SUM(InputTokens) AS TotalInputTokens,
                   SUM(OutputTokens) AS TotalOutputTokens,
                   SUM(CacheCreationInputTokens) AS TotalCacheCreationInputTokens,
                   SUM(CacheReadInputTokens) AS TotalCacheReadInputTokens,
                   SUM(TotalTokens) AS TotalTokens,
                   SUM(WeightedConsumption) AS TotalWeightedConsumption
            FROM {CombinedUsage}
            WHERE {where}
            GROUP BY Username, EmailAddress, ActiveProjectName, Source
            ORDER BY TotalWeightedConsumption DESC;
            """;

        await using var connection = new SqlConnection(_connectionString);
        var rows = await connection.QueryAsync<SummaryRow>(sql, parameters);
        return rows.AsList();
    }

    /// <summary>
    /// The current freshest-known utilization reading for every Claude
    /// account we've ever heard a heartbeat from (see migration 016) -
    /// always the full table, never filtered by the dashboard's date range,
    /// since "what's this account's rate-limit standing right now" isn't a
    /// historical question. One row per account; no grouping/dedup needed
    /// server-side, unlike the FiveHourUtilizationPercent embedded on
    /// ClaudeTokenUsage rows.
    /// </summary>
    public async Task<IReadOnlyList<AccountUtilizationRow>> GetAccountUtilizationAsync()
    {
        const string sql = """
            SELECT EmailAddress, Username, MachineName, FiveHourUtilizationPercent,
                   FiveHourResetsAt, SevenDayUtilizationPercent, SevenDayResetsAt, CapturedAt
            FROM dbo.ClaudeAccountUtilization;
            """;

        await using var connection = new SqlConnection(_connectionString);
        var rows = await connection.QueryAsync<AccountUtilizationRow>(sql);
        return rows.AsList();
    }

    public async Task<IReadOnlyList<string>> GetDistinctValuesAsync(string column)
    {
        // Column names come only from this file's own fixed call sites below
        // (never from user input), so this is not a SQL-injection surface.
        var allowedColumns = new HashSet<string> { "Username", "ActiveProjectName", "Source", "Model", "CommandType", "MachineName" };
        if (!allowedColumns.Contains(column))
        {
            throw new ArgumentException($"Unsupported column: {column}", nameof(column));
        }

        var sql = $"""
            SELECT DISTINCT {column}
            FROM {CombinedUsage}
            WHERE {column} IS NOT NULL
            ORDER BY {column};
            """;

        await using var connection = new SqlConnection(_connectionString);
        var values = await connection.QueryAsync<string>(sql);
        return values.AsList();
    }
}
