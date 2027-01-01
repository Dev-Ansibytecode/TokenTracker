using System.Security.Cryptography;
using System.Text;
using TokenTracker.Api.Data;

namespace TokenTracker.Api.Auth;

/// <summary>
/// Maps an X-Api-Key header to the collector it belongs to. A blank key never
/// matches anything, so an unset secret disables its collector instead of
/// letting an empty header through.
/// </summary>
public sealed class ApiKeyAuthenticator
{
    private readonly string? _browserKey;
    private readonly string _otelKey;

    public ApiKeyAuthenticator(string? browserKey, string otelKey)
    {
        if (string.IsNullOrWhiteSpace(otelKey))
        {
            throw new ArgumentException("The OTel API key must not be blank.", nameof(otelKey));
        }

        _browserKey = string.IsNullOrWhiteSpace(browserKey) ? null : browserKey;
        _otelKey = otelKey;
    }

    /// <summary>True for the key installed on developer machines.</summary>
    public bool IsOtelKey(HttpRequest request) => Matches(request, _otelKey);

    /// <summary>The collector the request's key belongs to, or null when it matches none.</summary>
    public TokenUsageSource? ResolveSource(HttpRequest request)
    {
        if (Matches(request, _browserKey))
        {
            return TokenUsageSource.Browser;
        }

        return Matches(request, _otelKey) ? TokenUsageSource.Cli : null;
    }

    // Fixed-time comparison: a plain string comparison returns at the first
    // differing byte, which leaks the secret through response times.
    private static bool Matches(HttpRequest request, string? expected)
    {
        if (string.IsNullOrWhiteSpace(expected)
            || !request.Headers.TryGetValue("X-Api-Key", out var provided))
        {
            return false;
        }

        return CryptographicOperations.FixedTimeEquals(
            Encoding.UTF8.GetBytes(provided.ToString()),
            Encoding.UTF8.GetBytes(expected));
    }
}
