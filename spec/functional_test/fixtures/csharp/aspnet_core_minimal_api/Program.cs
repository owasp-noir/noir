using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Routing;
using System.Collections.Generic;
using System.Text.Json.Serialization;
using System.Threading.Tasks;

var builder = WebApplication.CreateBuilder(args);
var app = builder.Build();

// A documented usage example must not register a route:
//
/// <example>
/// <code>
/// app.MapGet("/doc-only/{id}", ([FromRoute] string id) => id);
/// </code>
/// </example>
// app.MapPost("/commented-out", () => Results.Ok());

app.MapGet("""/users""", () => Results.Ok());
app.MapGet("/users/{id:int}", (int id) => Results.Ok(id));
app.MapPost("/users", (CreateUserRequest req) => Results.Created($"/users/{req.Name}", req));
app.MapPut("/users/{id}", (int id, UpdateUserRequest req) => Results.Ok(req));
app.MapDelete("/users/{id}", ([FromRoute] int id, [FromQuery] bool soft) => Results.NoContent());
app.MapPatch("/users/{id}", async (HttpContext context) =>
{
    var trace = context.Request.Headers["X-Trace-Id"];
    var sessionId = context.Request.Cookies["sid"];
    await context.Response.WriteAsync($"{trace}:{sessionId}");
});

app.Map("/fallback", () => Results.Ok());
app.MapMethods("/bulk", new[] { HttpMethods.Put, "PATCH" }, () => Results.Ok());

// QUERY (RFC 10008) ships natively on .NET 10: HttpMethods.Query and the
// bare "QUERY" literal both register through MapMethods, standalone or
// alongside another verb in the same array.
app.MapMethods("/search", new[] { HttpMethods.Query }, ([FromBody] SearchFilter filter) => Results.Ok(filter));
app.MapMethods("/search-legacy", new[] { "QUERY" }, () => Results.Ok());
app.MapMethods("/lookup", new[] { "GET", "QUERY" }, () => Results.Ok());

var api = app.MapGroup("/api");
var v1 = api.MapGroup("/v1");
var nested = app.MapGroup("/nested").MapGroup("/v2");

v1.MapGet("/products/{sku}", ([FromRoute(Name = "sku")] string productSku, [FromHeader(Name = "X-Mode")] string mode) => Results.Ok());
nested.MapPost("/orders", ([FromBody] CreateOrderRequest order) => Results.Ok(order));
app.MapGroup("/inline").MapPost("/submit", (CreateUserRequest req) => Results.Ok(req));

// An untyped lambda parameter only binds against the RequestDelegate
// overload, i.e. it is the HttpContext — never a query value.
app.MapGet("/raw", async context => await context.Response.WriteAsync("ok"));

// Two registrations on one line, a group chain continued on a leading-dot
// line, and a `(` inside a route string.
app.MapGet("/one", (string y) => y); app.MapPost("/two", (string z) => z);
app.MapGroup("/chain")
   .MapGet("/tail", () => "c");
app.MapGet("/smile-(", (string a) => a);
app.MapGet("/literal-defaults", ([FromQuery] char prefix = '(', [FromQuery] string separator = "=>", [FromQuery] char delimiter = ',', [FromQuery] int limit = 10) => Results.Ok(new { prefix, separator, delimiter, limit }));
app.MapMethods("/after-smile", new[] { "PUT" }, (string q) => q);

app.MapPost("/webhook", async (HttpRequest req) =>
{
    var body = await req.ReadFromJsonAsync<Hook>();
    return Results.Ok(body?.OrderId);
});
app.MapPost("/webhook-bound", (Hook body) => Results.Ok(body.OrderId));
app.MapPost("/webhook-named", ReadWebhook);
app.MapPost("/webhook-context", async context =>
{
    var body = await context.Request.ReadFromJsonAsync<Hook[]>();
    await context.Response.WriteAsJsonAsync(body);
});
app.MapPost("/webhook-nonrequest", async ([FromServices] HookReader reader, HttpRequest req) =>
{
    // Compare with req.ReadFromJsonAsync<Hook>().
    var example = "req.ReadFromJsonAsync<Hook>()";
    return Results.Ok(await reader.ReadFromJsonAsync<Hook>());
});

static async Task<IResult> ReadWebhook(Microsoft.AspNetCore.Http.HttpContext context) =>
    Results.Ok(await context.Request.ReadFromJsonAsync<List<NamedHook>>());

app.MapGet(
    handler: (string q) => Results.Ok(q),
    pattern: "/named");

var example = """
    var api = app.MapGroup("/example");
    var v1 = api.MapGroup("/fake");
    """;

app.Run();

record CreateUserRequest(string Name);
record UpdateUserRequest(string Name);
record CreateOrderRequest(string Id);
record SearchFilter(string Keyword);
record Hook(string Secret, string OrderId);
record NamedHook([property: JsonPropertyName("event_type")] string EventType,
    [property: JsonIgnore] string? LocalNote = null);

interface HookReader
{
    ValueTask<T?> ReadFromJsonAsync<T>();
}
