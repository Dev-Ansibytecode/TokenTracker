using TokenTracker.Api.Data;
using TokenTracker.Api.Pages.Shared;

namespace TokenTracker.Api.Pages.Dashboard;

public sealed class WeightedModel : DashboardPageModelBase
{
    private readonly UsageRepository _repository;

    public WeightedModel(UsageRepository repository)
    {
        _repository = repository;
    }

    public async Task OnGetAsync()
    {
        await InitializeFilterAsync(_repository);
    }
}
