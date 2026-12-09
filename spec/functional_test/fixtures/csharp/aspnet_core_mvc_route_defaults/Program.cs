using Microsoft.AspNetCore.Builder;
using Microsoft.Extensions.DependencyInjection;

var builder = WebApplication.CreateBuilder(args);
builder.Services.AddControllersWithViews();
var app = builder.Build();

app.MapControllerRoute(name: "default", pattern: "{controller=Home}/{action=Index}/{id?}");
app.MapControllerRoute("configured", "configured/{action}/{id:int?}", new { controller = "Home", action = "Index" });
app.MapControllerRoute("required", "required/{action=Index}/{id:int}", new { controller = "Home" });
app.MapControllerRoute("literal", "literal/{action=Index}/tail", new { controller = "Home" });
app.Run();
