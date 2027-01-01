using System.Security.Cryptography;
using System.Text;
using Microsoft.AspNetCore.Identity;

namespace TokenTracker.Api.Auth;

/// <summary>
/// Validates the single shared dashboard login. Username/password are supplied via
/// config (Dashboard:Username / Dashboard:PasswordHash), following the same
/// env-var-only secret convention as the ingestion endpoints' API keys - never
/// committed, never logged.
/// </summary>
public sealed class DashboardCredentialValidator
{
    private readonly string _expectedUsername;
    private readonly string _expectedPasswordHash;
    private readonly PasswordHasher<object> _hasher = new();

    public DashboardCredentialValidator(string expectedUsername, string expectedPasswordHash)
    {
        _expectedUsername = expectedUsername;
        _expectedPasswordHash = expectedPasswordHash;
    }

    /// <summary>Produces a value for Dashboard:PasswordHash.</summary>
    public static string HashPassword(string password) =>
        new PasswordHasher<object>().HashPassword(new object(), password);

    public bool Validate(string username, string password)
    {
        if (!FixedTimeEquals(username, _expectedUsername))
        {
            return false;
        }

        var result = _hasher.VerifyHashedPassword(this, _expectedPasswordHash, password);
        return result == PasswordVerificationResult.Success
            || result == PasswordVerificationResult.SuccessRehashNeeded;
    }

    // Same fixed-time comparison pattern already used for the ingestion endpoints'
    // API keys (ApiKeyAuthenticator) - avoids leaking the username one
    // character at a time via response-time measurement.
    private static bool FixedTimeEquals(string provided, string expected)
    {
        return CryptographicOperations.FixedTimeEquals(
            Encoding.UTF8.GetBytes(provided),
            Encoding.UTF8.GetBytes(expected));
    }
}
