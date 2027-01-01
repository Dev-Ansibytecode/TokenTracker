using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.RazorPages;
using TokenTracker.Api.Data;
using TokenTracker.Api.Models;

namespace TokenTracker.Api.Pages.Shared;

/// <summary>
/// Shared filter-bar state for every dashboard page - binds the filter
/// fields, defaults the date range to yesterday through today
/// on a bare first visit, and loads the "All"-prefixed dropdown option lists once
/// per request.
/// </summary>
public abstract class DashboardPageModelBase : PageModel
{
    private static readonly string[] DistinctValueColumns =
        { "Username", "ActiveProjectName", "Model", "CommandType", "MachineName" };

    [BindProperty(SupportsGet = true)]
    public DateTime? DateFrom { get; set; }

    [BindProperty(SupportsGet = true)]
    public DateTime? DateTo { get; set; }

    [BindProperty(SupportsGet = true)]
    public string? Username { get; set; }

    [BindProperty(SupportsGet = true)]
    public string? ActiveProjectName { get; set; }

    [BindProperty(SupportsGet = true)]
    public string? Source { get; set; }

    [BindProperty(SupportsGet = true)]
    public string? Model { get; set; }

    [BindProperty(SupportsGet = true)]
    public string? CommandType { get; set; }

    [BindProperty(SupportsGet = true)]
    public string? MachineName { get; set; }

    public UsageFilter Filter { get; private set; } = new();

    public IReadOnlyDictionary<string, IReadOnlyList<string>> FilterOptions { get; private set; } =
        new Dictionary<string, IReadOnlyList<string>>();

    protected async Task InitializeFilterAsync(UsageRepository repository)
    {
        Filter = new UsageFilter
        {
            DateFrom = DateFrom ?? DateTime.Today.AddDays(-1),
            DateTo = DateTo ?? DateTime.Today,
            Username = Username,
            ActiveProjectName = ActiveProjectName,
            Source = Source,
            Model = Model,
            CommandType = CommandType,
            MachineName = MachineName
        };

        var options = new Dictionary<string, IReadOnlyList<string>>();
        foreach (var column in DistinctValueColumns)
        {
            options[column] = await repository.GetDistinctValuesAsync(column);
        }
        FilterOptions = options;
    }
}
