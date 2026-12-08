using System.Reflection;
using System.Text.Json;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Routing;

if (args.Contains("--version"))
{
    Console.WriteLine(typeof(ControllerBase).Assembly
        .GetCustomAttribute<AssemblyInformationalVersionAttribute>()!.InformationalVersion.Split('+')[0]);
    return;
}

var builder = WebApplication.CreateBuilder(args);
builder.Logging.ClearProviders();
builder.Services.AddControllers();
await using var app = builder.Build();
app.MapControllers();

var rows = ((IEndpointRouteBuilder)app).DataSources
    .SelectMany(source => source.Endpoints)
    .OfType<RouteEndpoint>()
    .SelectMany(endpoint => endpoint.Metadata.GetMetadata<HttpMethodMetadata>()!.HttpMethods
        .Select(method => new { method, path = "/" + endpoint.RoutePattern.RawText!.TrimStart('/') }))
    .Distinct()
    .OrderBy(row => row.path, StringComparer.Ordinal)
    .ThenBy(row => row.method, StringComparer.Ordinal);

Console.WriteLine(JsonSerializer.Serialize(rows));
