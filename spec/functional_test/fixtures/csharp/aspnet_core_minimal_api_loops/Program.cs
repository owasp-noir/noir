var builder = WebApplication.CreateBuilder(args);
var app = builder.Build();

// A local array, braced body (#4198).
var resources = new[] { "users", "orders", "items" };
foreach (var name in resources)
{
    app.MapGet($"/loop/{name}", () => "list " + name);
    app.MapGet($"/loop/{name}/{{id}}", (string id) => "one " + id);
}

// The same variable name in a second loop binds to its own array only.
var others = new List<string> { "x1", "x2" };
foreach (var name in others)
    app.MapDelete($"/loop2/{name}", () => "x");

// Inline array, explicit type, nested loops.
foreach (string tn in new[] { "t1", "t2" })
    foreach (var kn in Kinds.All)
        app.MapGet($"/nest/{tn}/{kn}", () => "x");

// A group built inside the loop, a concatenation and a lambda ForEach.
foreach (var col in new[] { "red", "blue" })
{
    var cg = app.MapGroup($"/fg/{col}");
    cg.MapGet("/ping", () => "pong");
    app.MapPost("/cc/" + col, () => "x");
}
new List<string> { "la", "lb" }.ForEach(r => app.MapMethods($"/lfe/{r}", new[] { "PUT" }, () => "x"));

// Values that cannot be read stay `{name}` placeholders.
for (var i = 0; i < 2; i++)
{
    var idx = i;
    app.MapGet($"/idx/{idx}", () => "x");
}
void MapNamed(WebApplication a, string seg) => a.MapGet($"/mp/{seg}", () => "x");
MapNamed(app, "one");
var changed = new List<string> { "c1" };
changed.Add("c2");
foreach (var ch in changed)
    app.MapGet($"/changed/{ch}", () => "x");
foreach (var dn in (Environment.GetEnvironmentVariable("SEGS") ?? "d1").Split(','))
    app.MapGet("/dyn/" + dn, () => "x");

// A group whose parent group is itself declared in a loop, and the same
// group name reused in a sibling loop.
foreach (var a in new[] { "a1", "a2" })
{
    var ga = app.MapGroup($"/ga/{a}");
    foreach (var b in new[] { "b1" })
    {
        var gb = ga.MapGroup($"/gb/{b}");
        gb.MapGet("/leaf", () => "x");
    }
}
foreach (var a in new[] { "c1" })
{
    var ga = app.MapGroup($"/other/{a}");
    ga.MapGet("/o", () => "x");
}

// A collection changed through an alias or from another file, and a body
// that skips an element, stay placeholders; a handler's own `if` does not.
var list = new List<string> { "a", "b" };
var alias = list;
alias.Remove("b");
foreach (var n in list) app.MapGet($"/al/{n}", () => "x");
foreach (var t in Seg.All) app.MapGet($"/t/{t}", () => "x");
foreach (var n in new[] { "a", "b" }) { if (n == "b") continue; app.MapGet($"/f/{n}", () => "x"); }
foreach (var g in new[] { "g1", "g2" }) app.MapGet($"/g/{g}", () => { if (g == "x") return "y"; return "z"; });

const string CtlSeg = "ctl";
app.MapGet($"/{CtlSeg}/x", () => "x");

app.Run();

public static class Kinds
{
    public static readonly string[] All = { "k1", "k2" };
}

public static class Seg
{
    public static readonly List<string> All = new() { "t1", "t2" };
}
