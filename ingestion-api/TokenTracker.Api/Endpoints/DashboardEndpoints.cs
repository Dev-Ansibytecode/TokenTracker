using TokenTracker.Api.Csv;
using TokenTracker.Api.Data;
using TokenTracker.Api.Models;

namespace TokenTracker.Api.Endpoints;

/// <summary>
/// Read-only JSON + CSV endpoints backing the web dashboard's Razor Pages. All of
/// these fall under the app-wide fallback authorization policy (dashboard cookie
/// required) - none opt out with AllowAnonymous.
/// </summary>
public static class DashboardEndpoints
{
    private static readonly string[] DistinctValueColumns =
        { "Username", "ActiveProjectName", "Model", "CommandType", "MachineName" };

    public static void MapDashboardEndpoints(this WebApplication app)
    {
        app.MapGet("/dashboard/api/filter-options", async (UsageRepository repository) =>
        {
            var options = new Dictionary<string, IReadOnlyList<string>>();
            foreach (var column in DistinctValueColumns)
            {
                options[column] = await repository.GetDistinctValuesAsync(column);
            }
            return Results.Ok(options);
        });

        // All datasets are loaded
        // together for the current filter, regardless of which tab is active, so
        // grid/KPI/chart numbers are always drawn from the same snapshot.
        app.MapGet("/dashboard/api/usage-data", async (
            [AsParameters] UsageFilter filter,
            UsageRepository repository) =>
        {
            var rawUsage = await repository.GetRawUsageAsync(filter);
            var weightedUsage = await repository.GetWeightedUsageAsync(filter);
            var sessions = await repository.GetSessionsAsync(filter);
            var summary = await repository.GetSummaryAsync(filter);
            var accountUtilization = await repository.GetAccountUtilizationAsync();

            return Results.Ok(new
            {
                rawUsage,
                weightedUsage,
                sessions,
                summary,
                accountUtilization
            });
        });

        app.MapGet("/dashboard/export/raw-usage", async ([AsParameters] UsageFilter filter, UsageRepository repository) =>
        {
            var rows = await repository.GetRawUsageAsync(filter);
            return CsvFile(rows, "raw-usage");
        });

        app.MapGet("/dashboard/export/weighted-consumption", async ([AsParameters] UsageFilter filter, UsageRepository repository) =>
        {
            var rows = await repository.GetWeightedUsageAsync(filter);
            return CsvFile(rows, "weighted-consumption");
        });

        app.MapGet("/dashboard/export/sessions", async ([AsParameters] UsageFilter filter, UsageRepository repository) =>
        {
            var rows = await repository.GetSessionsAsync(filter);
            return CsvFile(rows, "sessions");
        });
    }

    private static IResult CsvFile<T>(IReadOnlyList<T> rows, string baseName)
    {
        var bytes = CsvWriter.WriteToBytes(rows);
        var fileName = $"{baseName}-{DateTime.Now:yyyyMMdd-HHmmss}.csv";
        return Results.File(bytes, "text/csv", fileName);
    }
}
