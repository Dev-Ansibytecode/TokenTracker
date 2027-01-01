using System.ComponentModel.DataAnnotations;

namespace TokenTracker.Api.Models;

/// <summary>
/// Body posted by the CLI hook's UserPromptSubmit invocation (see
/// track-token-usage.js's postAccountUtilizationHeartbeat) - a lightweight,
/// no-token "here's the freshest cached 5-hour utilization I can see right
/// now" ping, sent as often as once per prompt. Deliberately NOT the same
/// shape as TokenUsageRequest: there is no Model/token-count/CommandType
/// here because nothing has been processed yet, and posting a request with
/// those fields zeroed out is exactly the "noise" pattern that got the
/// previous attempt at this reverted. EmailAddress and
/// FiveHourUtilizationPercent are both required - a heartbeat that can't be
/// attributed to an account, or carries no five-hour reading, has nothing
/// to upsert (see migration 016's header). SevenDayUtilizationPercent (the
/// weekly window, migration 017) is optional and independent: a missing or
/// unreadable weekly reading must never block the five-hour heartbeat.
/// </summary>
public sealed class AccountUtilizationHeartbeatRequest
{
    [Required, StringLength(256)]
    public string Username { get; set; } = string.Empty;

    [StringLength(255)]
    public string? MachineName { get; set; }

    [Required, StringLength(320)]
    public string EmailAddress { get; set; } = string.Empty;

    [Required, Range(0, 100)]
    public byte? FiveHourUtilizationPercent { get; set; }

    public DateTime? FiveHourResetsAt { get; set; }

    [Range(0, 100)]
    public byte? SevenDayUtilizationPercent { get; set; }

    public DateTime? SevenDayResetsAt { get; set; }
}
