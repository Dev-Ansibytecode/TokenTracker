using TokenTracker.Api.Data;
using TokenTracker.Api.Pages.Shared;

namespace TokenTracker.Api.Pages.Dashboard;

public sealed class SessionsModel : DashboardPageModelBase
{
    private readonly UsageRepository _repository;

    public SessionsModel(UsageRepository repository)
    {
        _repository = repository;
    }

    public async Task OnGetAsync()
    {
        await InitializeFilterAsync(_repository);
    }
}
