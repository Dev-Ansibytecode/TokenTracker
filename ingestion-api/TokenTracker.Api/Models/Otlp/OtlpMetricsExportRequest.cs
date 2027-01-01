using System.Text.Json;
using System.Text.Json.Serialization;

namespace TokenTracker.Api.Models.Otlp;

/// <summary>
/// Minimal OTLP/HTTP JSON metrics payload — only the subset of
/// ExportMetricsServiceRequest that Claude Code's exporter actually sends and
/// that this collector reads. Unknown fields (histograms, gauges, exemplars,
/// scope metadata) are simply not modelled; System.Text.Json ignores them.
///
/// Encoding notes that matter here
/// --------------------------------
/// OTLP/JSON follows the proto3 JSON mapping, so field names arrive in
/// lowerCamelCase and 64-bit integers arrive as JSON *strings* rather than
/// numbers. Some emitters send those integers as bare numbers anyway, so every
/// numeric field below is typed as <see cref="JsonElement"/> and read
/// defensively by <c>OtlpValueReader</c> instead of being bound to long/double
/// directly — binding would throw on the other representation and lose the
/// whole batch.
/// </summary>
public sealed class OtlpMetricsExportRequest
{
    [JsonPropertyName("resourceMetrics")]
    public List<OtlpResourceMetrics>? ResourceMetrics { get; set; }
}

public sealed class OtlpResourceMetrics
{
    [JsonPropertyName("resource")]
    public OtlpResource? Resource { get; set; }

    [JsonPropertyName("scopeMetrics")]
    public List<OtlpScopeMetrics>? ScopeMetrics { get; set; }
}

public sealed class OtlpResource
{
    [JsonPropertyName("attributes")]
    public List<OtlpKeyValue>? Attributes { get; set; }
}

public sealed class OtlpScopeMetrics
{
    [JsonPropertyName("metrics")]
    public List<OtlpMetric>? Metrics { get; set; }
}

public sealed class OtlpMetric
{
    [JsonPropertyName("name")]
    public string? Name { get; set; }

    [JsonPropertyName("unit")]
    public string? Unit { get; set; }

    /// <summary>
    /// Only monotonic sums (counters) are read. A metric that arrives as a
    /// gauge or histogram leaves this null and is skipped — see
    /// <c>OtlpMetricsMapper</c>.
    /// </summary>
    [JsonPropertyName("sum")]
    public OtlpSum? Sum { get; set; }
}

public sealed class OtlpSum
{
    [JsonPropertyName("dataPoints")]
    public List<OtlpNumberDataPoint>? DataPoints { get; set; }

    /// <summary>
    /// 0 = unspecified, 1 = DELTA, 2 = CUMULATIVE. Decides whether an upsert
    /// replaces the stored total or adds to it, so it is carried all the way
    /// through to the MERGE rather than assumed.
    /// </summary>
    [JsonPropertyName("aggregationTemporality")]
    public int AggregationTemporality { get; set; }

    [JsonPropertyName("isMonotonic")]
    public bool IsMonotonic { get; set; }
}

public sealed class OtlpNumberDataPoint
{
    [JsonPropertyName("attributes")]
    public List<OtlpKeyValue>? Attributes { get; set; }

    [JsonPropertyName("startTimeUnixNano")]
    public JsonElement? StartTimeUnixNano { get; set; }

    [JsonPropertyName("timeUnixNano")]
    public JsonElement? TimeUnixNano { get; set; }

    [JsonPropertyName("asDouble")]
    public JsonElement? AsDouble { get; set; }

    [JsonPropertyName("asInt")]
    public JsonElement? AsInt { get; set; }
}

public sealed class OtlpKeyValue
{
    [JsonPropertyName("key")]
    public string? Key { get; set; }

    [JsonPropertyName("value")]
    public OtlpAnyValue? Value { get; set; }
}

/// <summary>
/// OTLP AnyValue. Only the scalar cases are modelled — Claude Code's
/// attributes are all scalars, and an array/kvlist attribute would not be a
/// usable series key anyway.
/// </summary>
public sealed class OtlpAnyValue
{
    [JsonPropertyName("stringValue")]
    public string? StringValue { get; set; }

    [JsonPropertyName("intValue")]
    public JsonElement? IntValue { get; set; }

    [JsonPropertyName("doubleValue")]
    public JsonElement? DoubleValue { get; set; }

    [JsonPropertyName("boolValue")]
    public bool? BoolValue { get; set; }
}
