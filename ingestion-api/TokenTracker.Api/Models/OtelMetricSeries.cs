namespace TokenTracker.Api.Models;

/// <summary>
/// One flattened OTLP datapoint, ready to upsert into
/// dbo.ClaudeCodeOtelUsage. The first six properties form the series key that
/// UX_ClaudeCodeOtelUsage_Series enforces and the MERGE matches on; the rest
/// are attribution that is refreshed on every sighting.
/// </summary>
/// <param name="SessionId">Claude Code's <c>session.id</c>. Required — a datapoint without one cannot be keyed and is dropped by the mapper.</param>
/// <param name="MetricName"><c>claude_code.token.usage</c> or <c>claude_code.cost.usage</c>.</param>
/// <param name="TokenType">input / output / cacheRead / cacheCreation, or <c>""</c> for cost (see the migration's '' sentinel note).</param>
/// <param name="Model">Model id, or <c>""</c> when the datapoint carries none.</param>
/// <param name="QuerySource">main / subagent / auxiliary, or <c>""</c>.</param>
/// <param name="SeriesStartUnixNano">OTel's per-series start time. Part of the key so a counter reset opens a new row instead of appearing to jump backwards.</param>
/// <param name="Value">Tokens, or USD for the cost metric.</param>
/// <param name="IsDelta">True when the sum arrived with DELTA temporality, so the upsert must add rather than replace.</param>
public sealed record OtelMetricSeries(
    string SessionId,
    string MetricName,
    string TokenType,
    string Model,
    string QuerySource,
    decimal SeriesStartUnixNano,
    decimal Value,
    bool IsDelta)
{
    public string? EmailAddress { get; init; }
    public string? OrganizationUuid { get; init; }
    public string? UserAccountUuid { get; init; }
    public string? MachineName { get; init; }
    public string? TerminalType { get; init; }
    public string? ActiveProjectName { get; init; }
}
