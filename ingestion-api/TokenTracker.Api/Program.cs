using System.ComponentModel.DataAnnotations;
using Microsoft.AspNetCore.Authentication.Cookies;
using Microsoft.AspNetCore.Authorization;
using TokenTracker.Api.Auth;
using TokenTracker.Api.Csv;
using TokenTracker.Api.Data;
using TokenTracker.Api.Endpoints;
using TokenTracker.Api.Models;
using TokenTracker.Api.Models.Otlp;
using TokenTracker.Api.Otel;

// "hash-password" prints a value for Dashboard__PasswordHash and exits.
if (args is ["hash-password"])
{
    Console.Error.Write("Password: ");
    var password = Console.ReadLine();
    if (string.IsNullOrWhiteSpace(password))
    {
        Console.Error.WriteLine("The password must not be blank.");
        return 1;
    }
    Console.WriteLine(DashboardCredentialValidator.HashPassword(password));
    return 0;
}

var builder = WebApplication.CreateBuilder(args);

// --- Required configuration ---------------------------------------------------
// Supplied through environment variables or user-secrets, never committed. A
// missing or blank value stops startup. See docs/CONFIGURATION.md.
var connectionString = builder.Configuration.GetRequiredValue("ConnectionStrings:TokenTracker");
// SELECT-only login (migration 013), kept separate from the write connection.
var readerConnectionString = builder.Configuration.GetRequiredValue("ConnectionStrings:TokenTrackerReader");
var otelApiKey = builder.Configuration.GetRequiredValue("TokenTracker:OtelApiKey");
var dashboardUsername = builder.Configuration.GetRequiredValue("Dashboard:Username");
var dashboardPasswordHash = builder.Configuration.GetRequiredValue("Dashboard:PasswordHash");

// --- Optional browser client --------------------------------------------------
// A second key, separate from the one on every developer machine, so either can
// be rotated alone. Leaving these blank disables browser ingestion and CORS.
var browserApiKey = builder.Configuration["TokenTracker:ApiKey"];
var allowedOrigin = builder.Configuration["TokenTracker:AllowedExtensionOrigin"];

var apiKeys = new ApiKeyAuthenticator(browserApiKey, otelApiKey);

builder.Services.AddSingleton(new TokenUsageRepository(connectionString));
builder.Services.AddSingleton(new OtelMetricRepository(connectionString));
builder.Services.AddSingleton(new AccountUtilizationRepository(connectionString));
builder.Services.AddSingleton(new UsageRepository(readerConnectionString));
builder.Services.AddSingleton(new DashboardCredentialValidator(dashboardUsername, dashboardPasswordHash));

builder.Services.AddRazorPages();

builder.Services.AddAuthentication(CookieAuthenticationDefaults.AuthenticationScheme)
    .AddCookie(options =>
    {
        options.LoginPath = "/Account/Login";
        options.LogoutPath = "/Account/Logout";
        options.ExpireTimeSpan = TimeSpan.FromHours(8);
        options.SlidingExpiration = true;
        options.Cookie.HttpOnly = true;
        options.Cookie.SameSite = SameSiteMode.Lax;
        options.Cookie.SecurePolicy = builder.Environment.IsDevelopment()
            ? CookieSecurePolicy.SameAsRequest
            : CookieSecurePolicy.Always;
        // Dashboard API/export calls are same-origin fetches, not page navigations -
        // return 401/403 instead of redirecting to the login page for those.
        options.Events.OnRedirectToLogin = context =>
        {
            if (context.Request.Path.StartsWithSegments("/dashboard/api")
                || context.Request.Path.StartsWithSegments("/dashboard/export"))
            {
                context.Response.StatusCode = StatusCodes.Status401Unauthorized;
                return Task.CompletedTask;
            }
            context.Response.Redirect(context.RedirectUri);
            return Task.CompletedTask;
        };
    });

// Everything requires the dashboard login cookie by default (fail-closed). The
// three ingestion endpoints below are the deliberate exceptions - they
// authenticate via their own X-Api-Key header, not a browser session, and are
// called by the hook and every developer's OTel exporter, never by
// someone with a dashboard cookie. Each is explicitly re-opened with
// .AllowAnonymous() where it's mapped.
builder.Services.AddAuthorization(options =>
{
    options.FallbackPolicy = new AuthorizationPolicyBuilder()
        .RequireAuthenticatedUser()
        .Build();
});

const string CorsPolicyName = "BrowserClient";
var corsEnabled = !string.IsNullOrWhiteSpace(allowedOrigin);
if (corsEnabled)
{
    builder.Services.AddCors(options =>
    {
        options.AddPolicy(CorsPolicyName, policy =>
            policy.WithOrigins(allowedOrigin!)
                  .WithMethods("POST")
                  .WithHeaders("Content-Type", "X-Api-Key"));
    });
}

// An OTLP exporter told to compress (OTEL_EXPORTER_OTLP_COMPRESSION=gzip) sends
// a gzipped body. Without this, model binding sees compressed bytes and the
// export fails with a parse error that looks nothing like "you enabled gzip".
builder.Services.AddRequestDecompression();

var app = builder.Build();

app.UseRequestDecompression();
// Must precede auth so the login page's own CSS/JS load pre-authentication.
//
// In Development, force every static asset response to be non-cacheable. The
// asp-append-version tag helper hashes each file once and holds that hash in
// server memory for the process's whole lifetime - so editing a .css/.js file
// while the app keeps running does NOT change the ?v= it embeds, and the
// browser (correctly, by HTTP rules) keeps serving its old cached copy of that
// unchanged-looking URL. That produced several rounds of "why isn't my change
// showing up" during local iteration. Only a process restart normally clears
// it; forcing no-cache here means every reload re-fetches from disk instead,
// which is what a fast-iterating dev workflow needs. Production keeps normal
// caching (that memoization is a non-issue there - a real deploy always
// restarts the process, which is exactly when the hash should change anyway).
app.UseStaticFiles(app.Environment.IsDevelopment()
    ? new StaticFileOptions
    {
        OnPrepareResponse = ctx =>
        {
            ctx.Context.Response.Headers.CacheControl = "no-cache, no-store, must-revalidate";
            ctx.Context.Response.Headers.Pragma = "no-cache";
            ctx.Context.Response.Headers.Expires = "0";
        }
    }
    : new StaticFileOptions());
app.UseAuthentication();
app.UseAuthorization();
if (corsEnabled)
{
    app.UseCors(CorsPolicyName);
}

app.MapRazorPages();

// No page is mapped at "/" itself (the dashboard lives at "/Dashboard"). Without
// this, a visit to bare "/" - or the LocalRedirect("/") a successful login
// produces when ReturnUrl was "/" - hits a dead route and 404s instead of
// landing on the dashboard. /Dashboard itself still enforces the login
// requirement via the fallback auth policy, so this redirect is safe to allow
// anonymously.
app.MapGet("/", () => Results.Redirect("/Dashboard")).AllowAnonymous();

app.MapGet("/health", () => Results.Ok(new { status = "ok" })).AllowAnonymous();

app.MapPost("/api/token-usage", async (
    HttpContext context,
    TokenUsageRequest request,
    TokenUsageRepository repository,
    ILogger<Program> logger,
    CancellationToken cancellationToken) =>
{
    // The key decides the Source column: the browser key maps to "browser", the
    // key installed on developer machines maps to "cli".
    if (apiKeys.ResolveSource(context.Request) is not { } source)
    {
        return Results.Unauthorized();
    }

    var validationResults = new List<ValidationResult>();
    if (!Validator.TryValidateObject(request, new ValidationContext(request), validationResults, validateAllProperties: true))
    {
        return Results.ValidationProblem(validationResults
            .GroupBy(r => r.MemberNames.FirstOrDefault() ?? string.Empty)
            .ToDictionary(g => g.Key, g => g.Select(r => r.ErrorMessage ?? "Invalid value.").ToArray()));
    }

    var ipAddress = context.Connection.RemoteIpAddress?.ToString();

    try
    {
        await repository.InsertAsync(request, ipAddress, source, cancellationToken);
        return Results.StatusCode(StatusCodes.Status201Created);
    }
    catch (Exception ex)
    {
        // Never leak connection details or a stack trace to the caller — log
        // server-side only, same "tracking must never break a caller" spirit
        // as the CLI hook's own error handling.
        logger.LogError(ex, "Failed to insert {Source} token usage row.", source);
        return Results.StatusCode(StatusCodes.Status500InternalServerError);
    }
}).AllowAnonymous();

// Refreshes one account's current utilization reading. Kept off
// /api/token-usage so a heartbeat never becomes a zero-token usage row that
// would inflate record counts. Accepts only the developer-machine key.
app.MapPost("/api/usage-heartbeat", async (
    HttpContext context,
    AccountUtilizationHeartbeatRequest request,
    AccountUtilizationRepository repository,
    ILogger<Program> logger,
    CancellationToken cancellationToken) =>
{
    if (!apiKeys.IsOtelKey(context.Request))
    {
        return Results.Unauthorized();
    }

    var validationResults = new List<ValidationResult>();
    if (!Validator.TryValidateObject(request, new ValidationContext(request), validationResults, validateAllProperties: true))
    {
        return Results.ValidationProblem(validationResults
            .GroupBy(r => r.MemberNames.FirstOrDefault() ?? string.Empty)
            .ToDictionary(g => g.Key, g => g.Select(r => r.ErrorMessage ?? "Invalid value.").ToArray()));
    }

    try
    {
        await repository.UpsertAsync(request, cancellationToken);
        return Results.StatusCode(StatusCodes.Status204NoContent);
    }
    catch (Exception ex)
    {
        logger.LogError(ex, "Failed to upsert account utilization heartbeat.");
        return Results.StatusCode(StatusCodes.Status500InternalServerError);
    }
}).AllowAnonymous();

// --- OTLP metrics ingestion ---------------------------------------------------
// Claude Code's own OpenTelemetry exporter posts here. The path is fixed by the
// OTLP/HTTP spec: an exporter appends "/v1/metrics" to whatever
// OTEL_EXPORTER_OTLP_ENDPOINT is set to, so this route cannot be renamed.
//
// This is Claude Code's documented export path, unlike the hook, which reads
// ~/.claude.json and the transcript JSONL.
//
// Only JSON is accepted, so machines must set
// OTEL_EXPORTER_OTLP_PROTOCOL=http/json. The default is http/protobuf, which
// would arrive here as unparseable bytes.
app.MapPost("/v1/metrics", async (
    HttpContext context,
    OtlpMetricsExportRequest request,
    OtelMetricRepository repository,
    ILogger<Program> logger,
    CancellationToken cancellationToken) =>
{
    if (!apiKeys.IsOtelKey(context.Request))
    {
        return Results.Unauthorized();
    }

    var mapped = OtlpMetricsMapper.Map(request);

    if (mapped.TotalSkipped > 0)
    {
        // Logged loudly and never silently: a dropped datapoint shows up in
        // reports as absent usage, which is indistinguishable from a developer
        // having done no work.
        logger.LogWarning(
            "OTLP batch dropped {Total} datapoint(s): {NoSession} without session.id, " +
            "{UnknownType} with an unknown token type, {Unreadable} with an unreadable value, " +
            "{NonCounter} that were not counters.",
            mapped.TotalSkipped,
            mapped.SkippedNoSession,
            mapped.SkippedUnknownTokenType,
            mapped.SkippedUnreadableValue,
            mapped.SkippedNonCounter);
    }

    var ipAddress = context.Connection.RemoteIpAddress?.ToString();

    try
    {
        var applied = await repository.UpsertAsync(mapped.Series, ipAddress, cancellationToken);
        logger.LogInformation("OTLP batch applied {Applied} metric series.", applied);

        // OTLP/HTTP success is 200 with an ExportMetricsServiceResponse body.
        // rejectedDataPoints is how the spec reports a partial success, so the
        // exporter's own diagnostics can see the drops too, not just our logs.
        return mapped.TotalSkipped > 0
            ? Results.Ok(new
            {
                partialSuccess = new
                {
                    rejectedDataPoints = mapped.TotalSkipped,
                    errorMessage = "Some datapoints could not be stored; see collector logs."
                }
            })
            : Results.Ok(new { });
    }
    catch (Exception ex)
    {
        // 500 makes the exporter retry, which is safe here: a cumulative upsert
        // is idempotent, so a replayed batch changes nothing.
        logger.LogError(ex, "Failed to upsert OTLP metric series.");
        return Results.StatusCode(StatusCodes.Status500InternalServerError);
    }
}).AllowAnonymous();

app.MapDashboardEndpoints();

app.Run();
return 0;
