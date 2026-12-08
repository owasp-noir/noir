using Microsoft.AspNetCore.Mvc;

namespace Catalog.Controllers;

[ApiController]
[Route("api/catalog/[controller]")]
public class BooksController : ControllerBase
{
    [HttpGet]
    public string[] List() => [];

    [HttpGet("{id:int}")]
    public IActionResult Read(int id) => Ok(new { id });

    [HttpPatch("{id:int}")]
    public IActionResult Update(int id) => Ok(new { id });

    [HttpPost("{id:int}/reservations")]
    public IActionResult Reserve(int id) => Ok(new { id });
}
