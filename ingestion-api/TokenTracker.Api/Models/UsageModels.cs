using System;

namespace TokenTracker.Api.Models;

/// <summary>Shared filter set applied to every dashboard query.</summary>
public sealed class UsageFilter
{
    public DateTime? DateFrom { get; set; }
    public DateTime? DateTo { get; set; }

    /// <summary>Null/"" or "All" means no filter on this column.</summary>
    public string? Username { get; set; }
    public string? ActiveProjectName { get; set; }
    public string? Source { get; set; }
    public string? Model { get; set; }
    public string? CommandType { get; set; }
    public string? MachineName { get; set; }
}

/// <summary>One usage record: a hook turn, or one OTel (session, model) total.</summary>
public class UsageRow
{
    public long Id { get; set; }
    public string Username { get; set; } = string.Empty;
    public string? IpAddress { get; set; }
    public string? MachineName { get; set; }
    public string? SessionId { get; set; }
    public string CommandType { get; set; } = string.Empty;
    public string? Model { get; set; }
    public long InputTokens { get; set; }
    public long OutputTokens { get; set; }
    public long CacheCreationInputTokens { get; set; }
    public long CacheReadInputTokens { get; set; }
    public long TotalTokens { get; set; }
    public DateTime CreatedAt { get; set; }
    public string? EmailAddress { get; set; }
    public string? ActiveProjectName { get; set; }
    public byte? FiveHourUtilizationPercent { get; set; }
    public DateTime? FiveHourResetsAt { get; set; }
    public string Source { get; set; } = string.Empty;

    /// <summary>Day-only bucket backing the grids' "Date" group-by option.</summary>
    public string DateOnly => CreatedAt.ToString("yyyy-MM-dd");
}

/// <summary>UsageRow + WeightedConsumption.</summary>
public sealed class WeightedUsageRow : UsageRow
{
    public decimal WeightedConsumption { get; set; }
}

/// <summary>A usage record placed in its account's 5-hour window.</summary>
public sealed class SessionRow
{
    public string? EmailAddress { get; set; }
    public int SessionSeq { get; set; }
    public DateTime SessionStart { get; set; }
    public DateTime SessionEnd { get; set; }
    public long Id { get; set; }
    public string Username { get; set; } = string.Empty;
    public string? MachineName { get; set; }
    public string CommandType { get; set; } = string.Empty;
    public string? Model { get; set; }
    public long InputTokens { get; set; }
    public long OutputTokens { get; set; }
    public long CacheCreationInputTokens { get; set; }
    public long CacheReadInputTokens { get; set; }
    public long TotalTokens { get; set; }
    public DateTime CreatedAt { get; set; }
    public string? ActiveProjectName { get; set; }
    public decimal WeightedConsumption { get; set; }

    // Anthropic's own reported rate-limit utilization for this row's 5-hour
    // window (see migration 008) - null when the developer's machine has never
    // cached a value (no Account & Usage panel visit yet). This is the number
    // that actually answers "how much of this session's quota got used", as
    // opposed to how much wall-clock time within the window carried activity.
    public byte? FiveHourUtilizationPercent { get; set; }

    // Anthropic's own reported reset time for this row's 5-hour window - the
    // ground truth "time left" shown on the real Account & Usage panel, as
    // opposed to SessionEnd above (this row's OWN computed anchor + 5h,
    // approximated from whenever tracking first saw activity for this
    // account - which can drift from Anthropic's real window, e.g. right
    // after a tracking gap or a fresh hook install). Consumers that want a
    // live "resets in Xh Ym" countdown should prefer this over SessionEnd
    // when it's present (see live-session-tracker.js's computeActiveSessions).
    public DateTime? FiveHourResetsAt { get; set; }

    /// <summary>Day-only bucket backing the "Date" group-by option.</summary>
    public string DateOnly => CreatedAt.ToString("yyyy-MM-dd");

    /// <summary>
    /// Human-readable session bucket - the default "session wise" grouping.
    /// Keyed by EmailAddress rather than Username: several Claude accounts can share one
    /// Windows login, so grouping by Username merges different people's sessions together.
    /// </summary>
    public string SessionLabel => $"{EmailAddress ?? Username} — {SessionStart:dd MMM h:mm tt}–{SessionEnd:h:mm tt}";
}

/// <summary>
/// One row of dbo.ClaudeAccountUtilization (migration 016) - the freshest
/// known 5-hour utilization reading for one Claude account, refreshed on
/// every UserPromptSubmit heartbeat rather than only when a turn completes.
/// Always current state, never history - see the table's own header for why
/// this is an upsert target instead of an append-only log.
/// </summary>
public sealed class AccountUtilizationRow
{
    public string EmailAddress { get; set; } = string.Empty;
    public string Username { get; set; } = string.Empty;
    public string? MachineName { get; set; }
    public byte FiveHourUtilizationPercent { get; set; }
    public DateTime? FiveHourResetsAt { get; set; }

    /// <summary>Weekly rate-limit reading (migration 017) - null until the CLI hook's
    /// local cache has one, independent of the five-hour reading above.</summary>
    public byte? SevenDayUtilizationPercent { get; set; }
    public DateTime? SevenDayResetsAt { get; set; }

    public DateTime CapturedAt { get; set; }
}

/// <summary>Per-person/per-project rollup for the filtered range.</summary>
public sealed class SummaryRow
{
    public string Username { get; set; } = string.Empty;
    public string? EmailAddress { get; set; }
    public string? ActiveProjectName { get; set; }
    public string Source { get; set; } = string.Empty;
    public int RequestCount { get; set; }
    public long TotalInputTokens { get; set; }
    public long TotalOutputTokens { get; set; }
    public long TotalCacheCreationInputTokens { get; set; }
    public long TotalCacheReadInputTokens { get; set; }
    public long TotalTokens { get; set; }
    public decimal TotalWeightedConsumption { get; set; }
}
