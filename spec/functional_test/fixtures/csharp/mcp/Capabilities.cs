using ModelContextProtocol.Server;

[McpServerToolType]
internal class WeatherTools
{
    [McpServerTool]
    internal static Task<int> GetHTTPStatusAsync(string station, CancellationToken cancellationToken) =>
        Task.FromResult(200);
}

internal class WeatherPrompts
{
    [McpServerPrompt(Name = "daily")]
    internal static string Forecast(int days, [FromServices] WeatherStore store) => "Forecast";
}

[McpServerResourceType]
internal class WeatherResources
{
    [McpServerResource(UriTemplate = "weather://{station}/daily", Name = "station")]
    internal static string Forecast(string station) => "Forecast";
}

internal class UnregisteredTools
{
    [McpServerTool]
    internal static string Hidden() => "Hidden";
}
