using System.Text;
using System.Threading.RateLimiting;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.EntityFrameworkCore;
using Microsoft.IdentityModel.Tokens;
using Microsoft.OpenApi.Models;
using Batuara.Application.Auth.Models;
using Batuara.Application.Auth.Services;
using Batuara.Application.Bingo.Models;
using Batuara.Application.Bingo.Services;
using Batuara.API.Filters;
using Batuara.Application.Calendar.Services;
using Batuara.Application.ContactMessages.Services;
using Batuara.Application.Events.Services;
using Batuara.Application.Guides.Services;
using Batuara.Application.HouseMembers.Services;
using Batuara.Application.MemberAuth.Services;
using Batuara.Application.Notifications.Services;
using Batuara.Application.Orixas.Services;
using Batuara.Application.SiteSettings.Services;
using Batuara.Application.SpiritualContents.Services;
using Batuara.Application.UmbandaLines.Services;
using Batuara.API.Middleware;
using Batuara.API.Services;
using Batuara.Domain.Repositories;
using Batuara.Domain.Services;
using Batuara.Infrastructure.Auth.Services;
using Batuara.Infrastructure.Bingo.Services;
using Batuara.Infrastructure.Calendar.Services;
using Batuara.Infrastructure.ContactMessages.Services;
using Batuara.Infrastructure.Data;
using Batuara.Infrastructure.Data.Repositories;
using Batuara.Infrastructure.Data.SeedData;
using Batuara.Infrastructure.Events.Services;
using Batuara.Infrastructure.Guides.Services;
using Batuara.Infrastructure.HouseMembers.Services;
using Batuara.Infrastructure.MemberAuth.Services;
using Batuara.Infrastructure.Notifications;
using Batuara.Infrastructure.Orixas.Services;
using Batuara.Infrastructure.SiteSettings.Services;
using Batuara.Infrastructure.SpiritualContents.Services;
using Batuara.Infrastructure.UmbandaLines.Services;
using Serilog;
using Serilog.Events;
using Serilog.Formatting.Json;
using Batuara.Application.Dashboard.Services;
using Batuara.Infrastructure.Dashboard.Services;

using FluentValidation;
using FluentValidation.AspNetCore;
using System.Text.Json.Serialization;
using Microsoft.AspNetCore.Diagnostics.HealthChecks;
using System.Text.Json;
using Microsoft.AspNetCore.HttpOverrides;

var builder = WebApplication.CreateBuilder(args);

// Configure Serilog with structured logging
Log.Logger = new LoggerConfiguration()
    .ReadFrom.Configuration(builder.Configuration)
    .MinimumLevel.Override("Microsoft", LogEventLevel.Warning)
    .MinimumLevel.Override("Microsoft.Hosting.Lifetime", LogEventLevel.Information)
    .MinimumLevel.Override("Microsoft.EntityFrameworkCore.Database.Command", LogEventLevel.Warning)
    .Enrich.FromLogContext()
    .Enrich.WithProperty("Application", "Batuara.API")
    .Enrich.WithProperty("Environment", builder.Environment.EnvironmentName)
    .Enrich.WithProperty("MachineName", Environment.MachineName)
    .Enrich.WithProperty("ProcessId", Environment.ProcessId)
    .WriteTo.Console(new JsonFormatter(renderMessage: true))
    .CreateLogger();

builder.Host.UseSerilog();

builder.Services.Configure<ForwardedHeadersOptions>(options =>
{
    options.ForwardedHeaders = ForwardedHeaders.XForwardedFor | ForwardedHeaders.XForwardedProto;
    options.KnownIPNetworks.Clear();
    options.KnownProxies.Clear();
});

// Add HttpContextAccessor for request enrichment
builder.Services.AddHttpContextAccessor();

// Add services to the container
builder.Services.AddControllers()
    .AddJsonOptions(options =>
    {
        options.JsonSerializerOptions.Converters.Add(new JsonStringEnumConverter());
        options.JsonSerializerOptions.DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull;
    });

// Configure FluentValidation
builder.Services.AddFluentValidationAutoValidation();
builder.Services.AddFluentValidationClientsideAdapters();
builder.Services.AddValidatorsFromAssemblyContaining<Program>();
builder.Services.AddValidatorsFromAssemblyContaining<UserDto>();

// Configure CORS using allowed origins from configuration.
// AllowCredentials is required for httpOnly auth cookies shared across /admin and /.
var allowedOrigins = builder.Configuration.GetSection("CorsSettings:AllowedOrigins").Get<string[]>() ?? [];

// Fail closed: outside Development the API must never fall back to an open CORS policy.
if (allowedOrigins.Length == 0 && !builder.Environment.IsDevelopment())
{
    throw new InvalidOperationException(
        $"CorsSettings:AllowedOrigins is empty in environment '{builder.Environment.EnvironmentName}'. " +
        "Configure explicit origins in appsettings.json or via environment variables CorsSettings__AllowedOrigins__0, __1, ...");
}

builder.Services.AddCors(options =>
{
    options.AddPolicy("AllowProxy", policy =>
    {
        if (allowedOrigins.Length > 0)
        {
            policy.WithOrigins(allowedOrigins)
                .AllowAnyMethod()
                .AllowAnyHeader()
                .AllowCredentials();
            return;
        }

        // Only reachable in Development (guarded above).
        // Credentials cannot be used with AllowAnyOrigin — fall back to common local origins
        policy.WithOrigins(
                "http://localhost:3000",
                "http://localhost:3001",
                "http://localhost:8081",
                "http://127.0.0.1:3000",
                "http://127.0.0.1:3001",
                "http://127.0.0.1:8081")
            .AllowAnyMethod()
            .AllowAnyHeader()
            .AllowCredentials();
    });
});

// Configure JWT Authentication
var jwtSettings = builder.Configuration.GetSection("JwtSettings");
var jwtSecret = jwtSettings["Secret"] ?? throw new InvalidOperationException("JWT Secret not configured");

// Validate JWT Secret strength
if (jwtSecret.Contains("CHANGE_ME") || jwtSecret.Contains("your-256-bit-secret") || jwtSecret == string.Empty)
{
    if (builder.Environment.IsProduction())
    {
        throw new InvalidOperationException(
            "JWT Secret is a placeholder. Set a strong secret via environment variable JwtSettings__Secret or JWT_SECRET. " +
            "Generate one with: openssl rand -base64 64");
    }
    Log.Warning("JWT Secret is a placeholder. This is acceptable in Development but MUST be changed in Production. " +
        "Generate a strong secret with: openssl rand -base64 64");
}

if (jwtSecret.Length < 32)
{
    throw new InvalidOperationException(
        $"JWT Secret must be at least 32 characters long (current: {jwtSecret.Length}). " +
        "Generate a strong secret with: openssl rand -base64 64");
}

var key = Encoding.ASCII.GetBytes(jwtSecret);
var authCookieSettings = builder.Configuration.GetSection(AuthCookieSettings.SectionName).Get<AuthCookieSettings>()
    ?? new AuthCookieSettings();
var accessTokenCookieName = authCookieSettings.AccessTokenCookieName;

builder.Services.AddAuthentication(options =>
{
    options.DefaultAuthenticateScheme = JwtBearerDefaults.AuthenticationScheme;
    options.DefaultChallengeScheme = JwtBearerDefaults.AuthenticationScheme;
})
.AddJwtBearer(options =>
{
    options.RequireHttpsMetadata = builder.Environment.IsProduction();
    options.SaveToken = true;
    options.TokenValidationParameters = new TokenValidationParameters
    {
        ValidateIssuerSigningKey = true,
        IssuerSigningKey = new SymmetricSecurityKey(key),
        ValidateIssuer = true,
        ValidateAudience = true,
        ValidIssuer = jwtSettings["Issuer"],
        ValidAudience = jwtSettings["Audience"],
        ClockSkew = TimeSpan.Zero
    };
    options.Events = new JwtBearerEvents
    {
        OnMessageReceived = context =>
        {
            // Prefer Authorization Bearer (API tools); fall back to httpOnly access cookie
            var authorization = context.Request.Headers.Authorization.FirstOrDefault();
            if (string.IsNullOrWhiteSpace(authorization)
                || !authorization.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
            {
                if (context.Request.Cookies.TryGetValue(accessTokenCookieName, out var cookieToken)
                    && !string.IsNullOrWhiteSpace(cookieToken))
                {
                    context.Token = cookieToken;
                }
            }

            return Task.CompletedTask;
        },
        OnAuthenticationFailed = context =>
        {
            if (context.Exception.GetType() == typeof(SecurityTokenExpiredException))
            {
                context.Response.Headers["Token-Expired"] = "true";
            }
            return Task.CompletedTask;
        }
    };
});

// Configure Swagger
builder.Services.AddEndpointsApiExplorer();
builder.Services.AddSwaggerGen(c =>
{
    c.SwaggerDoc("v1", new OpenApiInfo { Title = "Batuara API", Version = "v1" });
    
    // Configure Swagger to use JWT Authentication
    c.AddSecurityDefinition("Bearer", new OpenApiSecurityScheme
    {
        Description = "JWT Authorization header using the Bearer scheme. Example: \"Authorization: Bearer {token}\"",
        Name = "Authorization",
        In = ParameterLocation.Header,
        Type = SecuritySchemeType.ApiKey,
        Scheme = "Bearer"
    });

    c.AddSecurityRequirement(new OpenApiSecurityRequirement
    {
        {
            new OpenApiSecurityScheme
            {
                Reference = new OpenApiReference
                {
                    Type = ReferenceType.SecurityScheme,
                    Id = "Bearer"
                }
            },
            Array.Empty<string>()
        }
    });
});

// Configure Database
builder.Services.AddDbContext<BatuaraDbContext>(options =>
    options.UseNpgsql(
        builder.Configuration.GetConnectionString("DefaultConnection"),
        npgsqlOptions => npgsqlOptions.MigrationsHistoryTable("__EFMigrationsHistory", "batuara")));

// Data Protection: chaves persistidas em volume quando DataProtection:KeysPath estiver definido (PM-043)
builder.Services.AddBatuaraDataProtection(builder.Configuration);

// Configure Options
builder.Services.Configure<JwtSettings>(jwtSettings);
builder.Services.Configure<AuthCookieSettings>(builder.Configuration.GetSection(AuthCookieSettings.SectionName));
builder.Services.Configure<PasswordRequirements>(
    builder.Configuration.GetSection("SecuritySettings:PasswordRequirements"));
builder.Services.Configure<EvolutionApiWhatsAppOptions>(builder.Configuration.GetSection("WhatsApp"));
builder.Services.Configure<WhatsAppCloudApiOptions>(builder.Configuration.GetSection("WhatsApp"));
builder.Services.Configure<ContributionReminderOptions>(builder.Configuration.GetSection("ContributionReminders"));
builder.Services.Configure<AdminNotificationOptions>(builder.Configuration.GetSection("AdminNotification"));

// Register Repositories
builder.Services.AddScoped<IUserRepository, UserRepository>();

// Register Services
builder.Services.AddScoped<IPasswordService, PasswordService>();
builder.Services.AddScoped<IJwtService, JwtService>();
builder.Services.AddScoped<IAuthService, AuthService>();
builder.Services.AddSingleton<IAuthCookieService, AuthCookieService>();
builder.Services.AddScoped<ISiteSettingsService, SiteSettingsService>();
builder.Services.AddScoped<IGuideService, GuideService>();
builder.Services.AddScoped<IHouseMemberService, HouseMemberService>();
builder.Services.Configure<MemberBroadcastOptions>(builder.Configuration.GetSection("MemberBroadcast"));
builder.Services.AddScoped<IMemberBroadcastService, MemberBroadcastService>();
builder.Services.AddScoped<IContactMessageService, ContactMessageService>();
builder.Services.AddScoped<IPendingDigestService, PendingContactDigestService>();
builder.Services.AddScoped<IEventService, EventService>();
builder.Services.AddScoped<IEventDomainService, EventDomainService>();
builder.Services.AddScoped<IOrixaService, OrixaService>();
builder.Services.AddScoped<ICalendarAttendanceService, CalendarAttendanceService>();
builder.Services.AddScoped<ICalendarDomainService, CalendarDomainService>();
builder.Services.AddScoped<IUmbandaLineService, UmbandaLineService>();
builder.Services.AddScoped<ISpiritualContentService, SpiritualContentService>();
builder.Services.AddScoped<IDashboardService, DashboardService>();
builder.Services.AddScoped<IActivityLogService, ActivityLogService>();
builder.Services.AddScoped<IMemberAuthService, MemberAuthService>();
builder.Services.Configure<BingoOptions>(builder.Configuration.GetSection(BingoOptions.SectionName));
builder.Services.AddSingleton<IBingoCodeDispatcher, BingoCodeDispatcher>();
builder.Services.AddScoped<IBingoPublicService, BingoPublicService>();
builder.Services.AddScoped<IBingoWaiterService, BingoWaiterService>();
builder.Services.AddScoped<IBingoAdminService, BingoAdminService>();
builder.Services.AddScoped<IBingoPrivacyService, BingoPrivacyService>();
builder.Services.Configure<ComandaFotoOptions>(builder.Configuration.GetSection(ComandaFotoOptions.SectionName));
builder.Services.AddHttpClient<IComandaFotoService, ComandaFotoService>(client => client.Timeout = TimeSpan.FromSeconds(90));
builder.Services.AddScoped<IBingoReminderService, BingoReminderService>();
builder.Services.AddScoped<BingoWaiterAccessFilter>();
builder.Services.AddScoped<ContributionReminderProcessor>();
var whatsappProvider = builder.Configuration.GetValue<string>("WhatsApp:Provider") ?? "EvolutionApi";
if (string.Equals(whatsappProvider, "MetaCloud", StringComparison.OrdinalIgnoreCase))
{
    builder.Services.AddHttpClient<IWhatsAppService, WhatsAppCloudApiService>((serviceProvider, client) =>
    {
        var options = serviceProvider.GetRequiredService<Microsoft.Extensions.Options.IOptions<WhatsAppCloudApiOptions>>().Value;
        var baseUrl = string.IsNullOrWhiteSpace(options.GraphApiBaseUrl) ? "https://graph.facebook.com" : options.GraphApiBaseUrl.TrimEnd('/');
        var version = string.IsNullOrWhiteSpace(options.ApiVersion) ? "v21.0" : options.ApiVersion;
        client.BaseAddress = new Uri($"{baseUrl}/{version}/");
    });
}
else
{
    builder.Services.AddHttpClient<IWhatsAppService, EvolutionApiWhatsAppService>((serviceProvider, client) =>
    {
        var options = serviceProvider.GetRequiredService<Microsoft.Extensions.Options.IOptions<EvolutionApiWhatsAppOptions>>().Value;
        if (!string.IsNullOrWhiteSpace(options.BaseUrl))
        {
            client.BaseAddress = new Uri(options.BaseUrl.TrimEnd('/') + "/");
        }
    });
}
builder.Services.AddHostedService<ContributionReminderHostedService>();
builder.Services.AddHostedService<PendingContactMessagesHostedService>();
builder.Services.AddHostedService<BingoPrivacyHostedService>();

// Configure Rate Limiting
builder.Services.AddRateLimiter(options =>
{
    options.RejectionStatusCode = StatusCodes.Status429TooManyRequests;
    var isDevelopment = builder.Environment.IsDevelopment();

    // Login endpoint: 5 requests per minute
    options.AddPolicy("login", context =>
    {
        var key = context.Connection.RemoteIpAddress?.ToString() ?? "unknown";
        return RateLimitPartition.GetFixedWindowLimiter(
            key,
            _ => new FixedWindowRateLimiterOptions
            {
                PermitLimit = isDevelopment ? 60 : 5,
                Window = TimeSpan.FromMinutes(1),
                QueueProcessingOrder = QueueProcessingOrder.OldestFirst,
                QueueLimit = 0
            });
    });

    options.AddPolicy("member-login", context =>
    {
        var key = context.Connection.RemoteIpAddress?.ToString() ?? "unknown";
        return RateLimitPartition.GetFixedWindowLimiter(
            key,
            _ => new FixedWindowRateLimiterOptions
            {
                PermitLimit = isDevelopment ? 60 : 5,
                Window = TimeSpan.FromMinutes(1),
                QueueProcessingOrder = QueueProcessingOrder.OldestFirst,
                QueueLimit = 0
            });
    });

    // Token refresh: 10 requests per minute
    options.AddPolicy("refresh", context =>
    {
        var key = context.Connection.RemoteIpAddress?.ToString() ?? "unknown";
        return RateLimitPartition.GetFixedWindowLimiter(
            key,
            _ => new FixedWindowRateLimiterOptions
            {
                PermitLimit = isDevelopment ? 120 : 10,
                Window = TimeSpan.FromMinutes(1),
                QueueProcessingOrder = QueueProcessingOrder.OldestFirst,
                QueueLimit = 0
            });
    });

    // General API: 100 requests per minute per IP
    options.AddPolicy("general", context =>
    {
        var key = context.Connection.RemoteIpAddress?.ToString() ?? "unknown";
        return RateLimitPartition.GetFixedWindowLimiter(
            key,
            _ => new FixedWindowRateLimiterOptions
            {
                PermitLimit = isDevelopment ? 2000 : 100,
                Window = TimeSpan.FromMinutes(1),
                QueueProcessingOrder = QueueProcessingOrder.OldestFirst,
                QueueLimit = 2
            });
    });

    options.AddPolicy("public", context =>
    {
        var key = context.Connection.RemoteIpAddress?.ToString() ?? "unknown";
        return RateLimitPartition.GetFixedWindowLimiter(
            key,
            _ => new FixedWindowRateLimiterOptions
            {
                PermitLimit = isDevelopment ? 5000 : 100,
                Window = TimeSpan.FromHours(1),
                QueueProcessingOrder = QueueProcessingOrder.OldestFirst,
                QueueLimit = 0
            });
    });

    // Bingo: o evento pode ter muitos clientes atras do mesmo IP (Wi-Fi/CGNAT), com polling a cada poucos segundos
    void AddBingoPolicy(string name, int productionLimit, int developmentLimit)
    {
        options.AddPolicy(name, context =>
        {
            var key = context.Connection.RemoteIpAddress?.ToString() ?? "unknown";
            return RateLimitPartition.GetFixedWindowLimiter(
                key,
                _ => new FixedWindowRateLimiterOptions
                {
                    PermitLimit = isDevelopment ? developmentLimit : productionLimit,
                    Window = TimeSpan.FromMinutes(1),
                    QueueProcessingOrder = QueueProcessingOrder.OldestFirst,
                    QueueLimit = 0
                });
        });
    }

    AddBingoPolicy("bingo-read", 3000, 6000);
    AddBingoPolicy("bingo-write", 150, 1000);
    AddBingoPolicy("bingo-garcom", 600, 2000);
    AddBingoPolicy("bingo-admin", 300, 2000);

    options.AddPolicy("authenticated", context =>
    {
        var userKey = context.User.FindFirst(System.Security.Claims.ClaimTypes.NameIdentifier)?.Value
            ?? context.User.FindFirst("sub")?.Value
            ?? context.Connection.RemoteIpAddress?.ToString()
            ?? "unknown";

        return RateLimitPartition.GetFixedWindowLimiter(
            userKey,
            _ => new FixedWindowRateLimiterOptions
            {
                PermitLimit = 1000,
                Window = TimeSpan.FromHours(1),
                QueueProcessingOrder = QueueProcessingOrder.OldestFirst,
                QueueLimit = 0
            });
    });
});

// Configure Health Checks
var connectionString = builder.Configuration.GetConnectionString("DefaultConnection");
builder.Services.AddHealthChecks()
    .AddNpgSql(
        connectionString ?? throw new InvalidOperationException("DefaultConnection not configured"),
        name: "postgresql",
        timeout: TimeSpan.FromSeconds(5),
        tags: Program.HealthCheckTags);

var app = builder.Build();

app.UseForwardedHeaders();

// Configure the HTTP request pipeline
if (app.Environment.IsDevelopment())
{
    app.UseDeveloperExceptionPage();
}
else
{
    app.UseExceptionHandler("/error");
    app.UseHsts();
}

// Enable Swagger in all environments
app.UseSwagger();
app.UseSwaggerUI(c =>
{
    c.SwaggerEndpoint("v1/swagger.json", "Batuara API V1");
    c.RoutePrefix = "swagger";
});

// Security headers
app.UseMiddleware<SecurityHeadersMiddleware>();

// Cache-Control por tipo de rota (evita dados stale no PublicWebsite após edições no Admin)
app.UseMiddleware<CacheControlMiddleware>();

app.UseHttpsRedirection();
app.UseSerilogRequestLogging(options =>
{
    options.MessageTemplate = "HTTP {HttpMethod} {Endpoint} responded {StatusCode} in {Elapsed:0.0000} ms";
    options.EnrichDiagnosticContext = (diagnosticContext, httpContext) =>
    {
        diagnosticContext.Set("RequestHost", httpContext.Request.Host.Value);
        diagnosticContext.Set("UserAgent", httpContext.Request.Headers.UserAgent.ToString());
        diagnosticContext.Set("ClientIP", httpContext.Connection.RemoteIpAddress?.ToString() ?? "unknown");
        diagnosticContext.Set("Scheme", httpContext.Request.Scheme);
        
        if (httpContext.User.Identity?.IsAuthenticated == true)
        {
            var userId = httpContext.User.FindFirst(System.Security.Claims.ClaimTypes.NameIdentifier)?.Value
                         ?? httpContext.User.FindFirst("sub")?.Value;
            if (!string.IsNullOrWhiteSpace(userId))
            {
                diagnosticContext.Set("AuthenticatedUserId", userId);
            }
        }
    };
});

app.UseCors("AllowProxy");

app.UseRateLimiter();

app.UseAuthentication();
app.UseAuthorization();

app.MapControllers();

// Health check endpoints
app.MapHealthChecks("/health", new HealthCheckOptions
{
    ResponseWriter = async (context, report) =>
    {
        context.Response.ContentType = "application/json";
        var result = JsonSerializer.Serialize(new
        {
            status = report.Status.ToString(),
            timestamp = DateTime.UtcNow,
            checks = report.Entries.Select(e => new
            {
                name = e.Key,
                status = e.Value.Status.ToString(),
                duration = e.Value.Duration.TotalMilliseconds
            })
        });
        await context.Response.WriteAsync(result);
    }
});

// Redirect root to Swagger
app.MapGet("/", async context =>
{
    context.Response.Redirect("/swagger");
    await Task.CompletedTask;
});

// Ensure database is created and migrations are applied
using (var scope = app.Services.CreateScope())
{
    var services = scope.ServiceProvider;
    try
    {
        var context = services.GetRequiredService<BatuaraDbContext>();

        // Modo usado pelo deploy (MIGRATE_CMD do wrapper): aplica as migrations pendentes e sai, sem subir o servidor.
        // Falha => codigo de saida diferente de zero, o que faz o wrapper reverter o release.
        if (args.Contains("--migrate-only"))
        {
            var migrateLogger = services.GetRequiredService<ILogger<Program>>();
            try
            {
                var pending = (await context.Database.GetPendingMigrationsAsync()).ToList();
                migrateLogger.LogInformation("Migrations pendentes: {Count} {Names}", pending.Count, string.Join(", ", pending));
                await context.Database.MigrateAsync();
                migrateLogger.LogInformation("Migrations aplicadas com sucesso.");
            }
            catch (Exception ex)
            {
                migrateLogger.LogCritical(ex, "Falha ao aplicar migrations.");
                await Serilog.Log.CloseAndFlushAsync();
                Environment.Exit(1);
            }

            await Serilog.Log.CloseAndFlushAsync();
            Environment.Exit(0);
        }

        static bool GetBoolEnv(string name, bool defaultValue)
        {
            var raw = Environment.GetEnvironmentVariable(name);
            if (string.IsNullOrWhiteSpace(raw)) return defaultValue;
            return raw.Trim().Equals("1", StringComparison.OrdinalIgnoreCase)
                || raw.Trim().Equals("true", StringComparison.OrdinalIgnoreCase)
                || raw.Trim().Equals("yes", StringComparison.OrdinalIgnoreCase)
                || raw.Trim().Equals("y", StringComparison.OrdinalIgnoreCase);
        }

        var applyMigrations = GetBoolEnv("DB_APPLY_MIGRATIONS_ON_STARTUP", app.Environment.IsDevelopment());
        var seedOnStartup = GetBoolEnv("DB_SEED_ON_STARTUP", app.Environment.IsDevelopment());

        if (applyMigrations)
        {
            await context.Database.MigrateAsync();
        }

        if (seedOnStartup)
        {
            await SeedData.Initialize(services);
            await context.SeedBatuaraDataAsync(services.GetRequiredService<ILogger<BatuaraDbContext>>());
        }
    }
    catch (Exception ex)
    {
        var logger = services.GetRequiredService<ILogger<Program>>();
        logger.LogError(ex, "An error occurred while migrating or initializing the database.");
    }
}

app.Run();

partial class Program
{
    public static readonly string[] HealthCheckTags = ["db", "ready"];
}
