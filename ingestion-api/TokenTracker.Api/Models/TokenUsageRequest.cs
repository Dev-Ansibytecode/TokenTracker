using System.ComponentModel.DataAnnotations;

namespace TokenTracker.Api.Models;

/// <summary>
/// Body posted by the CLI hook (track-token-usage.js, one Claude Code turn) or
/// an optional browser client - same shape for both, since
/// this mirrors the CLI hook's own insert contract (buildRow) directly.
/// Excludes IpAddress (taken from the request itself, never trusted from the
/// client) and Source (determined server-side from which API key authenticated
/// the request - see Program.cs).
/// </summary>
public sealed class TokenUsageRequest
{
    [Required, StringLength(256)]
    public string Username { get; set; } = string.Empty;

    [StringLength(255)]
    public string? MachineName { get; set; }

    [StringLength(320)]
    public string? EmailAddress { get; set; }

    [StringLength(100)]
    public string? SessionId { get; set; }

    /// <summary>Defaults to "browser-chat" when a browser client can't classify the turn.</summary>
    [StringLength(100)]
    public string? CommandType { get; set; }

    [StringLength(100)]
    public string? Model { get; set; }

    public int InputTokens { get; set; }
    public int OutputTokens { get; set; }
    public int CacheCreationInputTokens { get; set; }
    public int CacheReadInputTokens { get; set; }

    [StringLength(200)]
    public string? ActiveProjectName { get; set; }

    [Range(0, 100)]
    public byte? FiveHourUtilizationPercent { get; set; }

    public DateTime? FiveHourResetsAt { get; set; }
}
