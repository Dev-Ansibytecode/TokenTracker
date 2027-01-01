namespace TokenTracker.Api.Auth;

public static class RequiredConfiguration
{
    /// <summary>
    /// Reads a setting that must be present. appsettings.json ships these keys as
    /// empty strings, so a null check alone would let the app start unconfigured.
    /// </summary>
    public static string GetRequiredValue(this IConfiguration configuration, string key)
    {
        var value = configuration[key];
        return string.IsNullOrWhiteSpace(value)
            ? throw new InvalidOperationException(
                $"{key} is not configured. Set the {key.Replace(":", "__")} environment variable. See docs/CONFIGURATION.md.")
            : value;
    }
}
