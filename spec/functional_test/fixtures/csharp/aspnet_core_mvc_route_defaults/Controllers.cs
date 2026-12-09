using Microsoft.AspNetCore.Mvc;

public class HomeController : Controller
{
    public IActionResult Index() => Content("H:home_index");
}

public class ConvController : Controller
{
    public IActionResult Index() => Content("H:conv_index");
    public IActionResult Details(int id) => Content($"H:conv_details id={id}");
}

public class ItemsController : Controller
{
    public IActionResult Index([FromRoute] int? id, [FromQuery] string filter) => Content(filter);
}

public class ReportsController : Controller
{
    public IActionResult List() => Content("reports");
}
