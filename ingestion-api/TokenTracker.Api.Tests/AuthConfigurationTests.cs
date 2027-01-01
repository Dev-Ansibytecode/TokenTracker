using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Configuration;
using TokenTracker.Api.Auth;
using TokenTracker.Api.Data;

namespace TokenTracker.Api.Tests;

public class AuthConfigurationTests
{
    private static HttpRequest RequestWithKey(string? key)
    {
        var context = new DefaultHttpContext();
        if (key is not null)
        {
            context.Request.Headers["X-Api-Key"] = key;
        }
        return context.Request;
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData(" ")]
    [InlineData("wrong")]
    public void Missing_blank_or_wrong_key_is_rejected_when_browser_key_is_unset(string? key)
    {
        foreach (var unset in new[] { null, "", " " })
        {
            var keys = new ApiKeyAuthenticator(unset, "otel");
            Assert.Null(keys.ResolveSource(RequestWithKey(key)));
            Assert.False(keys.IsOtelKey(RequestWithKey(key)));
        }
    }

    [Fact]
    public void Each_key_maps_to_its_own_collector()
    {
        var keys = new ApiKeyAuthenticator("browser", "otel");
        Assert.Equal(TokenUsageSource.Browser, keys.ResolveSource(RequestWithKey("browser")));
        Assert.Equal(TokenUsageSource.Cli, keys.ResolveSource(RequestWithKey("otel")));
        Assert.True(keys.IsOtelKey(RequestWithKey("otel")));
        Assert.False(keys.IsOtelKey(RequestWithKey("browser")));
    }

    [Fact]
    public void Blank_otel_key_is_refused() =>
        Assert.Throws<ArgumentException>(() => new ApiKeyAuthenticator("browser", ""));

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("  ")]
    public void Blank_required_setting_throws_and_names_the_variable(string? value)
    {
        var configuration = new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?> { ["Dashboard:Username"] = value })
            .Build();

        var error = Assert.Throws<InvalidOperationException>(() => configuration.GetRequiredValue("Dashboard:Username"));
        Assert.Contains("Dashboard__Username", error.Message);
    }

    [Fact]
    public void Hashed_password_validates()
    {
        var validator = new DashboardCredentialValidator("admin", DashboardCredentialValidator.HashPassword("s3cret"));
        Assert.True(validator.Validate("admin", "s3cret"));
        Assert.False(validator.Validate("admin", "wrong"));
    }
}
