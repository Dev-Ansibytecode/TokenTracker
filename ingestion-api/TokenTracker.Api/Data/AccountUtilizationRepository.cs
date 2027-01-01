using Dapper;
using Microsoft.Data.SqlClient;
using TokenTracker.Api.Models;

namespace TokenTracker.Api.Data;

/// <summary>
/// Upserts one row per Claude account into dbo.ClaudeAccountUtilization -
/// see migration 016 for why this is an upsert-by-EmailAddress table and
/// not an append-only log alongside dbo.ClaudeTokenUsage.
/// </summary>
public sealed class AccountUtilizationRepository
{
    // MERGE, not a plain UPDATE-then-INSERT-if-nothing-changed: a single
    // atomic statement, and CapturedAt is re-stamped on both branches (this
    // table's whole purpose is "as of when did we last hear from this
    // account", not "when did the row first appear").
    //
    // SevenDayUtilizationPercent/SevenDayResetsAt use COALESCE against the
    // existing row on the UPDATE branch, unlike the five-hour columns: the
    // five-hour reading is required at the API layer (never null here), but
    // the weekly one is optional and read independently - a heartbeat that
    // has a fresh five-hour value but a transiently missing weekly one
    // (still) must not blank out a weekly reading this account already had.
    private const string UpsertSql = """
        MERGE dbo.ClaudeAccountUtilization AS target
        USING (SELECT @EmailAddress AS EmailAddress) AS source
            ON target.EmailAddress = source.EmailAddress
        WHEN MATCHED THEN
            UPDATE SET
                Username = @Username,
                MachineName = @MachineName,
                FiveHourUtilizationPercent = @FiveHourUtilizationPercent,
                FiveHourResetsAt = @FiveHourResetsAt,
                SevenDayUtilizationPercent = COALESCE(@SevenDayUtilizationPercent, target.SevenDayUtilizationPercent),
                SevenDayResetsAt = COALESCE(@SevenDayResetsAt, target.SevenDayResetsAt),
                Source = @Source,
                CapturedAt = CONVERT(datetime2(7), SYSUTCDATETIME() AT TIME ZONE 'UTC' AT TIME ZONE 'India Standard Time')
        WHEN NOT MATCHED THEN
            INSERT (EmailAddress, Username, MachineName, FiveHourUtilizationPercent, FiveHourResetsAt,
                    SevenDayUtilizationPercent, SevenDayResetsAt, Source)
            VALUES (@EmailAddress, @Username, @MachineName, @FiveHourUtilizationPercent, @FiveHourResetsAt,
                    @SevenDayUtilizationPercent, @SevenDayResetsAt, @Source);
        """;

    private readonly string _connectionString;

    public AccountUtilizationRepository(string connectionString)
    {
        _connectionString = connectionString;
    }

    public async Task UpsertAsync(AccountUtilizationHeartbeatRequest request, CancellationToken cancellationToken)
    {
        await using var connection = new SqlConnection(_connectionString);

        var parameters = new
        {
            request.EmailAddress,
            request.Username,
            request.MachineName,
            request.FiveHourUtilizationPercent,
            request.FiveHourResetsAt,
            request.SevenDayUtilizationPercent,
            request.SevenDayResetsAt,
            Source = "cli"
        };

        var command = new CommandDefinition(UpsertSql, parameters, cancellationToken: cancellationToken);
        await connection.ExecuteAsync(command);
    }
}
