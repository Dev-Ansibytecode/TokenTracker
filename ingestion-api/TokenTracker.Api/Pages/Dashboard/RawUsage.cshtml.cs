using TokenTracker.Api.Data;
using TokenTracker.Api.Pages.Shared;

namespace TokenTracker.Api.Pages.Dashboard;

public sealed class RawUsageModel : DashboardPageModelBase
{
    private readonly UsageRepository _repository;

    public RawUsageModel(UsageRepository repository)
    {
        _repository = repository;
    }

    public async Task OnGetAsync()
    {
        await InitializeFilterAsync(_repository);
    }
}
