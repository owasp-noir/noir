var builder = Host.CreateApplicationBuilder(args);
builder.Services.AddMcpServer().WithToolsFromAssembly()
    .WithPrompts<WeatherPrompts>().WithResourcesFromAssembly();
