using TokenTracker.Api.Models;
using TokenTracker.Api.Models.Otlp;

namespace TokenTracker.Api.Otel;

/// <summary>
/// Flattens an OTLP/HTTP JSON metrics payload into the
/// <see cref="OtelMetricSeries"/> rows dbo.ClaudeCodeOtelUsage stores.
///
/// Everything this mapper cannot use is skipped and counted rather than
/// throwing. An OTLP exporter retries a 5xx, so failing a whole batch over one
/// odd datapoint would turn a single unrecognised attribute into an endlessly
/// retried batch that never lands — and would lose the good datapoints
/// alongside it. Skip counts come back on <see cref="MapResult"/> so the
/// endpoint can log them: a silently dropped datapoint reads as "no usage",
/// which is exactly the failure this whole collector exists to avoid.
/// </summary>
public static class OtlpMetricsMapper
{
    public const string TokenMetricName = "claude_code.token.usage";
    public const string CostMetricName = "claude_code.cost.usage";

    private const int AggregationTemporalityDelta = 1;

    /// <summary>Mirrors CK_ClaudeCodeOtelUsage_TokenType. An unknown token type is skipped, not stored — storing it would violate the CHECK and 500 the batch.</summary>
    private static readonly HashSet<string> KnownTokenTypes =
        new(StringComparer.Ordinal) { "input", "output", "cacheRead", "cacheCreation" };

    // Column widths from migration 015. Truncating here mirrors the CLI hook's
    // own `truncate` helper: an over-long attribute should cost precision, not
    // the whole row.
    private const int MaxSessionIdChars = 100;
    private const int MaxTokenTypeChars = 20;
    private const int MaxModelChars = 100;
    private const int MaxQuerySourceChars = 50;
    private const int MaxEmailAddressChars = 320;
    private const int MaxOrganizationUuidChars = 100;
    private const int MaxUserAccountUuidChars = 100;
    private const int MaxMachineNameChars = 255;
    private const int MaxTerminalTypeChars = 100;
    private const int MaxActiveProjectNameChars = 200;

    /// <param name="Series">Datapoints that can be stored.</param>
    /// <param name="SkippedNoSession">Dropped for want of a <c>session.id</c> — cannot be keyed.</param>
    /// <param name="SkippedUnknownTokenType">Dropped because <c>type</c> was not one of the four known token types.</param>
    /// <param name="SkippedUnreadableValue">Dropped because neither asInt nor asDouble parsed, or the value was negative.</param>
    /// <param name="SkippedNonCounter">Metrics of interest that arrived as something other than a sum.</param>
    public readonly record struct MapResult(
        List<OtelMetricSeries> Series,
        int SkippedNoSession,
        int SkippedUnknownTokenType,
        int SkippedUnreadableValue,
        int SkippedNonCounter)
    {
        public int TotalSkipped =>
            SkippedNoSession + SkippedUnknownTokenType + SkippedUnreadableValue + SkippedNonCounter;
    }

    public static MapResult Map(OtlpMetricsExportRequest? request)
    {
        var series = new List<OtelMetricSeries>();
        var skippedNoSession = 0;
        var skippedUnknownTokenType = 0;
        var skippedUnreadableValue = 0;
        var skippedNonCounter = 0;

        foreach (var resourceMetrics in request?.ResourceMetrics ?? [])
        {
            var resourceAttributes = ToAttributeMap(resourceMetrics.Resource?.Attributes);

            foreach (var scopeMetrics in resourceMetrics.ScopeMetrics ?? [])
            {
                foreach (var metric in scopeMetrics.Metrics ?? [])
                {
                    var metricName = metric.Name;
                    if (metricName is not (TokenMetricName or CostMetricName))
                    {
                        // Not an error: Claude Code also exports session,
                        // lines_of_code, commit, pull_request, active_time and
                        // tool-decision counters. This collector deliberately
                        // stores only tokens and cost, so the rest are ignored
                        // silently rather than counted as skips.
                        continue;
                    }

                    if (metric.Sum is null)
                    {
                        skippedNonCounter++;
                        continue;
                    }

                    var isDelta = metric.Sum.AggregationTemporality == AggregationTemporalityDelta;

                    foreach (var point in metric.Sum.DataPoints ?? [])
                    {
                        var attributes = Merge(resourceAttributes, point.Attributes);

                        var sessionId = Truncate(Lookup(attributes, "session.id"), MaxSessionIdChars);
                        if (string.IsNullOrWhiteSpace(sessionId))
                        {
                            skippedNoSession++;
                            continue;
                        }

                        // Cost carries no `type`; tokens must carry a known one.
                        var tokenType = string.Empty;
                        if (metricName == TokenMetricName)
                        {
                            var rawType = Lookup(attributes, "type");
                            if (rawType is null || !KnownTokenTypes.Contains(rawType))
                            {
                                skippedUnknownTokenType++;
                                continue;
                            }

                            tokenType = Truncate(rawType, MaxTokenTypeChars)!;
                        }

                        if (!TryReadValue(point, out var value) || value < 0m)
                        {
                            skippedUnreadableValue++;
                            continue;
                        }

                        OtlpValueReader.TryReadDecimal(point.StartTimeUnixNano, out var seriesStart);
                        if (seriesStart < 0m)
                        {
                            seriesStart = 0m;
                        }

                        series.Add(new OtelMetricSeries(
                            SessionId: sessionId,
                            MetricName: metricName,
                            TokenType: tokenType,
                            Model: Truncate(Lookup(attributes, "model"), MaxModelChars) ?? string.Empty,
                            QuerySource: Truncate(Lookup(attributes, "query_source"), MaxQuerySourceChars) ?? string.Empty,
                            SeriesStartUnixNano: seriesStart,
                            Value: value,
                            IsDelta: isDelta)
                        {
                            EmailAddress = Truncate(Lookup(attributes, "user.email"), MaxEmailAddressChars),
                            OrganizationUuid = Truncate(Lookup(attributes, "organization.id"), MaxOrganizationUuidChars),
                            UserAccountUuid = Truncate(
                                Lookup(attributes, "user.account_uuid") ?? Lookup(attributes, "user.account_id"),
                                MaxUserAccountUuidChars),
                            // host.name is the OTel semantic convention; the
                            // install script sets it via OTEL_RESOURCE_ATTRIBUTES.
                            MachineName = Truncate(
                                Lookup(attributes, "host.name") ?? Lookup(attributes, "machine.name"),
                                MaxMachineNameChars),
                            TerminalType = Truncate(
                                Lookup(attributes, "terminal.type") ?? Lookup(attributes, "terminal_type"),
                                MaxTerminalTypeChars),
                            // Custom attribute — there is no Claude Code or OTel
                            // convention for "which project this session was in",
                            // so install-otel.ps1 sets project.name explicitly.
                            ActiveProjectName = Truncate(
                                Lookup(attributes, "project.name") ?? Lookup(attributes, "active_project_name"),
                                MaxActiveProjectNameChars)
                        });
                    }
                }
            }
        }

        return new MapResult(
            Collapse(series),
            skippedNoSession,
            skippedUnknownTokenType,
            skippedUnreadableValue,
            skippedNonCounter);
    }

    /// <summary>
    /// Collapses duplicate series keys within one batch to a single row each.
    ///
    /// This is not cosmetic: the persistence step is a MERGE, and SQL Server
    /// fails the whole statement ("attempted to UPDATE or DELETE the same row
    /// more than once") if its source carries the same key twice. A payload
    /// split across several resourceMetrics blocks can legitimately repeat a
    /// key, so it is collapsed here rather than left to blow up in SQL.
    ///
    /// Cumulative keeps the highest value (each observation is already a
    /// running total, so the newest/largest is the total). Delta sums them
    /// (each observation is an increment). Temporality is taken from the group
    /// — one exporter uses one temporality, so a group never mixes the two in
    /// practice.
    /// </summary>
    private static List<OtelMetricSeries> Collapse(List<OtelMetricSeries> series)
    {
        if (series.Count < 2)
        {
            return series;
        }

        var collapsed = new List<OtelMetricSeries>(series.Count);

        foreach (var group in series.GroupBy(s => (
                     s.SessionId, s.MetricName, s.TokenType, s.Model, s.QuerySource, s.SeriesStartUnixNano)))
        {
            // Last wins for attribution — the latest sighting carries the
            // freshest identity attributes.
            var latest = group.Last();
            var isDelta = latest.IsDelta;
            var value = isDelta ? group.Sum(s => s.Value) : group.Max(s => s.Value);

            collapsed.Add(latest with { Value = value });
        }

        return collapsed;
    }

    private static bool TryReadValue(OtlpNumberDataPoint point, out decimal value)
    {
        // asInt first: token counts arrive as integers, and reading them as
        // integers avoids a needless double round-trip. Cost arrives as asDouble.
        return OtlpValueReader.TryReadDecimal(point.AsInt, out value) ||
               OtlpValueReader.TryReadDecimal(point.AsDouble, out value);
    }

    private static Dictionary<string, string> ToAttributeMap(List<OtlpKeyValue>? attributes)
    {
        var map = new Dictionary<string, string>(StringComparer.Ordinal);
        Fill(map, attributes);
        return map;
    }

    /// <summary>
    /// Datapoint attributes win over resource attributes: the resource carries
    /// process-wide identity, the datapoint carries the per-series detail.
    /// </summary>
    private static Dictionary<string, string> Merge(
        Dictionary<string, string> resourceAttributes,
        List<OtlpKeyValue>? pointAttributes)
    {
        if (pointAttributes is null || pointAttributes.Count == 0)
        {
            return resourceAttributes;
        }

        var merged = new Dictionary<string, string>(resourceAttributes, StringComparer.Ordinal);
        Fill(merged, pointAttributes);
        return merged;
    }

    private static void Fill(Dictionary<string, string> target, List<OtlpKeyValue>? attributes)
    {
        foreach (var attribute in attributes ?? [])
        {
            if (string.IsNullOrWhiteSpace(attribute.Key))
            {
                continue;
            }

            var value = OtlpValueReader.ReadString(attribute.Value);
            if (!string.IsNullOrWhiteSpace(value))
            {
                target[attribute.Key] = value;
            }
        }
    }

    private static string? Lookup(Dictionary<string, string> attributes, string key) =>
        attributes.TryGetValue(key, out var value) ? value : null;

    private static string? Truncate(string? value, int maxChars)
    {
        if (string.IsNullOrWhiteSpace(value))
        {
            return null;
        }

        var trimmed = value.Trim();
        return trimmed.Length <= maxChars ? trimmed : trimmed[..maxChars];
    }
}
