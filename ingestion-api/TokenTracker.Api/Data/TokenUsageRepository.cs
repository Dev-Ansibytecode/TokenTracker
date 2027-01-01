using Dapper;
using Microsoft.Data.SqlClient;
using TokenTracker.Api.Models;

namespace TokenTracker.Api.Data;

/// <summary>
/// Inserts one usage event into dbo.ClaudeTokenUsage. Mirrors the CLI hook's
/// INSERT_SQL column list/order exactly (track-token-usage.js) so both
/// clients - the CLI hook and an optional browser client - go through the same,
/// single insert contract.
/// </summary>
public sealed class TokenUsageRepository
{
    private const string InsertSql = """
        INSERT INTO dbo.ClaudeTokenUsage
            (Username, IpAddress, MachineName, SessionId, CommandType, Model,
             InputTokens, OutputTokens, CacheCreationInputTokens, CacheReadInputTokens,
             EmailAddress, ActiveProjectName,
             FiveHourUtilizationPercent, FiveHourResetsAt, Source)
        VALUES (@Username, @IpAddress, @MachineName, @SessionId, @CommandType, @Model,
                @InputTokens, @OutputTokens, @CacheCreationInputTokens, @CacheReadInputTokens,
                @EmailAddress, @ActiveProjectName,
                @FiveHourUtilizationPercent, @FiveHourResetsAt, @Source);
        """;

    /// <summary>CommandType used when a browser client can't classify the turn. The
    /// CLI hook always supplies a real CommandType (a command name, or 'custom'), so this
    /// only ever applies to Source.Browser rows.</summary>
    private const string DefaultBrowserCommandType = "browser-chat";

    private readonly string _connectionString;

    public TokenUsageRepository(string connectionString)
    {
        _connectionString = connectionString;
    }

    public async Task InsertAsync(TokenUsageRequest request, string? ipAddress, TokenUsageSource source, CancellationToken cancellationToken)
    {
        await using var connection = new SqlConnection(_connectionString);

        var sourceValue = source == TokenUsageSource.Cli ? "cli" : "browser";

        var parameters = new
        {
            request.Username,
            IpAddress = ipAddress,
            request.MachineName,
            request.SessionId,
            CommandType = source == TokenUsageSource.Browser && string.IsNullOrWhiteSpace(request.CommandType)
                ? DefaultBrowserCommandType
                : request.CommandType,
            request.Model,
            request.InputTokens,
            request.OutputTokens,
            request.CacheCreationInputTokens,
            request.CacheReadInputTokens,
            request.EmailAddress,
            request.ActiveProjectName,
            request.FiveHourUtilizationPercent,
            request.FiveHourResetsAt,
            Source = sourceValue
        };

        var command = new CommandDefinition(InsertSql, parameters, cancellationToken: cancellationToken);
        await connection.ExecuteAsync(command);
    }
}

/// <summary>Which collector authenticated the request - determines the Source column
/// (see migration 012) and whether the browser's blank-CommandType default applies.</summary>
public enum TokenUsageSource
{
    Browser,
    Cli
}
