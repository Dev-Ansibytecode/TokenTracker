using System.Text.Json;
using TokenTracker.Api.Models.Otlp;
using TokenTracker.Api.Otel;

namespace TokenTracker.Api.Tests;

/// <summary>
/// The mapper is where a wrong assumption turns into wrong numbers rather than
/// an exception, so these tests drive it from raw OTLP/JSON text — the same
/// bytes Claude Code's exporter puts on the wire — instead of hand-built object
/// graphs. That way the [JsonPropertyName] wiring and the string-vs-number
/// integer encoding are exercised too, not just the mapping logic.
/// </summary>
public class OtlpMetricsMapperTests
{
    // Mirrors ASP.NET Core's own binding options, so what these tests parse is
    // what the endpoint parses.
    private static readonly JsonSerializerOptions WebOptions = new(JsonSerializerDefaults.Web);

    private static OtlpMetricsMapper.MapResult MapJson(string json) =>
        OtlpMetricsMapper.Map(JsonSerializer.Deserialize<OtlpMetricsExportRequest>(json, WebOptions));

    /// <summary>
    /// Builds a payload in the shape Claude Code emits: identity on the
    /// resource, per-series detail on the datapoint.
    /// </summary>
    private static string TokenPayload(
        string type = "input",
        string asInt = "1500",
        int temporality = 2,
        string startTime = "1700000000000000000",
        string sessionId = "sess-abc")
        => $$"""
        {
          "resourceMetrics": [{
            "resource": { "attributes": [
              { "key": "user.email",        "value": { "stringValue": "dev@example.com" } },
              { "key": "organization.id",   "value": { "stringValue": "org-uuid-1" } },
              { "key": "user.account_uuid", "value": { "stringValue": "acct-uuid-1" } },
              { "key": "host.name",         "value": { "stringValue": "DEV-BOX-01" } },
              { "key": "terminal.type",     "value": { "stringValue": "vscode" } },
              { "key": "project.name",      "value": { "stringValue": "ExpenseTracker" } }
            ]},
            "scopeMetrics": [{
              "metrics": [{
                "name": "claude_code.token.usage",
                "unit": "tokens",
                "sum": {
                  "aggregationTemporality": {{temporality}},
                  "isMonotonic": true,
                  "dataPoints": [{
                    "attributes": [
                      { "key": "type",         "value": { "stringValue": "{{type}}" } },
                      { "key": "model",        "value": { "stringValue": "claude-opus-5" } },
                      { "key": "query_source", "value": { "stringValue": "main" } },
                      { "key": "session.id",   "value": { "stringValue": "{{sessionId}}" } }
                    ],
                    "startTimeUnixNano": "{{startTime}}",
                    "timeUnixNano": "1700000060000000000",
                    "asInt": "{{asInt}}"
                  }]
                }
              }]
            }]
          }]
        }
        """;

    [Fact]
    public void Maps_a_cumulative_token_counter_with_all_attributes()
    {
        var result = MapJson(TokenPayload());

        var series = Assert.Single(result.Series);
        Assert.Equal("sess-abc", series.SessionId);
        Assert.Equal(OtlpMetricsMapper.TokenMetricName, series.MetricName);
        Assert.Equal("input", series.TokenType);
        Assert.Equal("claude-opus-5", series.Model);
        Assert.Equal("main", series.QuerySource);
        Assert.Equal(1500m, series.Value);
        Assert.False(series.IsDelta);
        Assert.Equal(1700000000000000000m, series.SeriesStartUnixNano);
        Assert.Equal("dev@example.com", series.EmailAddress);
        Assert.Equal("org-uuid-1", series.OrganizationUuid);
        Assert.Equal("acct-uuid-1", series.UserAccountUuid);
        Assert.Equal("DEV-BOX-01", series.MachineName);
        Assert.Equal("vscode", series.TerminalType);
        Assert.Equal("ExpenseTracker", series.ActiveProjectName);
        Assert.Equal(0, result.TotalSkipped);
    }

    [Theory]
    [InlineData("input")]
    [InlineData("output")]
    [InlineData("cacheRead")]
    [InlineData("cacheCreation")]
    public void Accepts_every_token_type_the_check_constraint_allows(string type)
    {
        var result = MapJson(TokenPayload(type: type));

        Assert.Equal(type, Assert.Single(result.Series).TokenType);
    }

    [Fact]
    public void Flags_delta_temporality_so_the_upsert_adds_instead_of_replacing()
    {
        var result = MapJson(TokenPayload(temporality: 1));

        Assert.True(Assert.Single(result.Series).IsDelta);
    }

    [Fact]
    public void Reads_a_bare_number_asInt_as_well_as_the_spec_string_form()
    {
        // proto3 JSON says int64 is a string, but permissive emitters send a
        // number. Binding to long would throw on one of the two.
        var json = TokenPayload().Replace("\"asInt\": \"1500\"", "\"asInt\": 1500");

        Assert.Equal(1500m, Assert.Single(MapJson(json).Series).Value);
    }

    [Fact]
    public void Reads_a_fractional_cost_datapoint_from_asDouble()
    {
        var json = """
        {
          "resourceMetrics": [{
            "scopeMetrics": [{
              "metrics": [{
                "name": "claude_code.cost.usage",
                "unit": "USD",
                "sum": {
                  "aggregationTemporality": 2,
                  "isMonotonic": true,
                  "dataPoints": [{
                    "attributes": [
                      { "key": "model",      "value": { "stringValue": "claude-opus-5" } },
                      { "key": "session.id", "value": { "stringValue": "sess-cost" } }
                    ],
                    "startTimeUnixNano": "1700000000000000000",
                    "asDouble": 0.004215
                  }]
                }
              }]
            }]
          }]
        }
        """;

        var series = Assert.Single(MapJson(json).Series);
        Assert.Equal(OtlpMetricsMapper.CostMetricName, series.MetricName);
        // Cost carries no `type`; the '' sentinel keeps it MERGE-matchable.
        Assert.Equal(string.Empty, series.TokenType);
        Assert.Equal(0.004215m, series.Value);
    }

    [Fact]
    public void Lets_a_datapoint_attribute_override_a_resource_attribute()
    {
        var json = TokenPayload().Replace(
            "{ \"key\": \"session.id\",   \"value\": { \"stringValue\": \"sess-abc\" } }",
            "{ \"key\": \"session.id\",   \"value\": { \"stringValue\": \"sess-abc\" } }, " +
            "{ \"key\": \"host.name\",    \"value\": { \"stringValue\": \"OVERRIDDEN\" } }");

        Assert.Equal("OVERRIDDEN", Assert.Single(MapJson(json).Series).MachineName);
    }

    [Fact]
    public void Ignores_claude_code_metrics_this_collector_does_not_store()
    {
        // Session/commit/PR/active_time counters are real Claude Code metrics.
        // They are out of scope by design, so they must not inflate the skip
        // counters that the endpoint logs as warnings.
        var json = """
        {
          "resourceMetrics": [{
            "scopeMetrics": [{
              "metrics": [
                { "name": "claude_code.session.count",  "sum": { "aggregationTemporality": 2, "dataPoints": [{ "asInt": "3" }] } },
                { "name": "claude_code.commit.count",   "sum": { "aggregationTemporality": 2, "dataPoints": [{ "asInt": "2" }] } },
                { "name": "claude_code.active_time.total", "sum": { "aggregationTemporality": 2, "dataPoints": [{ "asDouble": 42.5 }] } }
              ]
            }]
          }]
        }
        """;

        var result = MapJson(json);

        Assert.Empty(result.Series);
        Assert.Equal(0, result.TotalSkipped);
    }

    [Fact]
    public void Skips_a_datapoint_with_no_session_id_because_it_cannot_be_keyed()
    {
        var json = TokenPayload().Replace(
            "{ \"key\": \"session.id\",   \"value\": { \"stringValue\": \"sess-abc\" } }",
            "{ \"key\": \"unrelated\",    \"value\": { \"stringValue\": \"x\" } }");

        var result = MapJson(json);

        Assert.Empty(result.Series);
        Assert.Equal(1, result.SkippedNoSession);
    }

    [Fact]
    public void Skips_an_unknown_token_type_rather_than_violating_the_check_constraint()
    {
        // If Anthropic adds a fifth token type, storing it would fail
        // CK_ClaudeCodeOtelUsage_TokenType and take the whole batch down.
        var result = MapJson(TokenPayload(type: "someNewTypeAnthropicAdded"));

        Assert.Empty(result.Series);
        Assert.Equal(1, result.SkippedUnknownTokenType);
    }

    [Fact]
    public void Skips_a_negative_value_which_the_check_constraint_would_reject()
    {
        var result = MapJson(TokenPayload(asInt: "-5"));

        Assert.Empty(result.Series);
        Assert.Equal(1, result.SkippedUnreadableValue);
    }

    [Fact]
    public void Skips_a_datapoint_whose_value_is_neither_asInt_nor_asDouble()
    {
        var json = TokenPayload().Replace("\"asInt\": \"1500\"", "\"unexpectedField\": true");

        var result = MapJson(json);

        Assert.Empty(result.Series);
        Assert.Equal(1, result.SkippedUnreadableValue);
    }

    [Fact]
    public void Counts_a_metric_of_interest_that_is_not_a_counter()
    {
        var json = """
        {
          "resourceMetrics": [{
            "scopeMetrics": [{
              "metrics": [{
                "name": "claude_code.token.usage",
                "gauge": { "dataPoints": [{ "asInt": "10" }] }
              }]
            }]
          }]
        }
        """;

        var result = MapJson(json);

        Assert.Empty(result.Series);
        Assert.Equal(1, result.SkippedNonCounter);
    }

    [Fact]
    public void Collapses_a_repeated_cumulative_series_to_its_highest_value()
    {
        // Two blocks, same series key. Left uncollapsed this is a MERGE
        // "same row twice" failure; summed, it would double-count. Cumulative
        // snapshots are running totals, so the highest is the total.
        var json = TokenPayload().Replace(
            "\"resourceMetrics\": [{",
            "\"resourceMetrics\": [" + ExtractResourceBlock(TokenPayload(asInt: "900")) + ",{");

        var result = MapJson(json);

        var series = Assert.Single(result.Series);
        Assert.Equal(1500m, series.Value);
        Assert.Equal(0, result.TotalSkipped);
    }

    [Fact]
    public void Collapses_a_repeated_delta_series_by_summing_it()
    {
        var json = TokenPayload(temporality: 1).Replace(
            "\"resourceMetrics\": [{",
            "\"resourceMetrics\": [" + ExtractResourceBlock(TokenPayload(asInt: "900", temporality: 1)) + ",{");

        var series = Assert.Single(MapJson(json).Series);

        // Each delta is an increment, so the batch total is 900 + 1500.
        Assert.Equal(2400m, series.Value);
        Assert.True(series.IsDelta);
    }

    [Fact]
    public void Keeps_a_counter_reset_as_a_separate_series()
    {
        // OTel signals a reset by changing startTimeUnixNano. Both rows must
        // survive, or the pre-reset usage silently disappears.
        var json = TokenPayload(startTime: "1700000000000000000").Replace(
            "\"resourceMetrics\": [{",
            "\"resourceMetrics\": [" + ExtractResourceBlock(
                TokenPayload(asInt: "900", startTime: "1800000000000000000")) + ",{");

        var result = MapJson(json);

        Assert.Equal(2, result.Series.Count);
        Assert.Equal(2400m, result.Series.Sum(s => s.Value));
    }

    [Fact]
    public void Truncates_an_over_long_attribute_instead_of_failing_the_row()
    {
        var longProject = new string('p', 500);
        var json = TokenPayload().Replace("ExpenseTracker", longProject);

        var series = Assert.Single(MapJson(json).Series);

        // ActiveProjectName is NVARCHAR(200) in migration 015.
        Assert.Equal(200, series.ActiveProjectName!.Length);
    }

    [Fact]
    public void Defaults_absent_optional_key_columns_to_the_empty_sentinel()
    {
        // Model and query_source are genuinely absent on some series. They must
        // land as '' rather than null, or the MERGE match misses and the
        // latest-wins upsert degrades into an unbounded append.
        var json = """
        {
          "resourceMetrics": [{
            "scopeMetrics": [{
              "metrics": [{
                "name": "claude_code.token.usage",
                "sum": {
                  "aggregationTemporality": 2,
                  "dataPoints": [{
                    "attributes": [
                      { "key": "type",       "value": { "stringValue": "output" } },
                      { "key": "session.id", "value": { "stringValue": "sess-min" } }
                    ],
                    "asInt": "7"
                  }]
                }
              }]
            }]
          }]
        }
        """;

        var series = Assert.Single(MapJson(json).Series);
        Assert.Equal(string.Empty, series.Model);
        Assert.Equal(string.Empty, series.QuerySource);
        Assert.Equal(0m, series.SeriesStartUnixNano);
        Assert.Null(series.EmailAddress);
    }

    [Fact]
    public void Handles_an_empty_or_null_payload_without_throwing()
    {
        Assert.Empty(OtlpMetricsMapper.Map(null).Series);
        Assert.Empty(MapJson("{}").Series);
        Assert.Empty(MapJson("""{ "resourceMetrics": [] }""").Series);
    }

    /// <summary>
    /// Pulls the single resourceMetrics element out of a payload built by
    /// <see cref="TokenPayload"/>, so two of them can be concatenated into one
    /// batch that repeats a series key.
    /// </summary>
    private static string ExtractResourceBlock(string payload)
    {
        const string opening = "\"resourceMetrics\": [";
        var start = payload.IndexOf(opening, StringComparison.Ordinal) + opening.Length;
        var end = payload.LastIndexOf(']');
        return payload[start..end].Trim();
    }
}
