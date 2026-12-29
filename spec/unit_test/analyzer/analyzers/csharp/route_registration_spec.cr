require "../../../../spec_helper"
require "../../../../../src/analyzer/analyzers/csharp/minimal_apis"
require "../../../../../src/analyzer/analyzers/csharp/signalr"

private def csharp_registrations(klass, files : Hash(String, String)) : Array(Endpoint)
  locator = CodeLocator.instance
  locator.clear_all
  base = "/virtual/csharp_app"
  locator.scan_base_paths = [base]
  files.each { |name, source| locator.register_file("#{base}/#{name}", source) }
  locator.build_extension_index
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(base)])
  klass.new(options).analyze
ensure
  CodeLocator.instance.clear_all
end

describe Analyzer::CSharp::MinimalApis do
  it "reads literal, nameof and constant keys only at real request accesses" do
    source = <<-CS
      var app = WebApplication.Create();
      const string Token = "X-Token";
      var doc = """const string Token = "X-Fake";""";
      app.MapGet("/keys", context => {
          var hint = """context.Request.Cookies["sample"] json.GetProperty("skip")""";
          var other = outgoingRequest.Query["other"];
          var note = $"Read {context.Request.Headers["X-Live"]}";
          var x = context.Request.Headers[Token];
          var y = context.Request.Query[nameof(Model.Filter)];
          var z = context.Request?.Cookies?[@"sid"];
          context.Request . Form . ContainsKey("""item""");
          context.Request.Headers.TryGetValue("X-Mode", out var mode);
          json.TryGetProperty("choice", out var choice);
      });
      app.MapGet("/reuse", context => context.Request.Headers[Token]);
      CS
    routes = csharp_registrations(Analyzer::CSharp::MinimalApis, {"Program.cs" => source})
    routes.map(&.url).should eq(["/keys", "/reuse"])
    routes.first.params.map { |p| {p.param_type, p.name} }.sort!.should eq([
      {"cookie", "sid"}, {"form", "item"}, {"header", "X-Live"}, {"header", "X-Mode"}, {"header", "X-Token"},
      {"json", "choice"}, {"query", "Filter"},
    ])
    routes.last.params.map(&.name).should eq(["X-Token"])
  end

  it "limits the loop product before it can overflow and keeps subsequent routes" do
    values = (1..32).join(", ") { |i| %("v#{i}") }
    source = String.build do |io|
      7.times { |i| io << "foreach (var item#{i} in new[] { #{values} }) {\n" }
      io << %(app.MapGet($"/loop/{item0}", () => 1);) << '\n'
      7.times { io << "}\n" }
      io << %(app.MapGet("/tail", () => 1);)
    end
    routes = csharp_registrations(Analyzer::CSharp::MinimalApis, {"Program.cs" => source})
    routes.map(&.url).should eq(["/loop/{item0}", "/tail"])
  end

  it "keeps separate registrations within enclosing braces and reads only direct method values" do
    source = <<-CS
      class Routes {
        void Map(WebApplication app) { app.MapPost("/day", (DateOnly day) => day); app.MapPut("/time", (TimeOnly time) => time); }
        void More(WebApplication app) {
          app.MapMethods("/sized", new string[1] { "GET" }, () => 1);
          app.MapMethods("/mixed", [HttpMethods . Patch, "M-SEARCH", Lookup("config")], () => 1);
        }
      }
      CS
    routes = csharp_registrations(Analyzer::CSharp::MinimalApis, {"Routes.cs" => source})
    routes.map { |e| {e.method, e.url} }.sort!.should eq([
      {"GET", "/sized"}, {"M-SEARCH", "/mixed"}, {"PATCH", "/mixed"}, {"POST", "/day"}, {"PUT", "/time"},
    ])
    routes.first(2).map { |e| e.params.map(&.param_type) }.should eq([["query"], ["query"]])
  end
end

describe Analyzer::CSharp::SignalR do
  it "preserves separate mounts and event aliases without emitting service arguments" do
    program = <<-CS
      app.MapHub<global::Chat>("/chat/");
      app.MapHub<Chat>("/chat");
      app.MapHub<Chat>(pattern: "/other");
      CS
    hub = <<-CS
      public class /* comment */ Chat : CustomBase {
          [HubMethodName("say")]
          public void Send(string message, [FromServices] Catalog catalog) {}
          [HubMethodNameAttribute(name: "ping")]
          public void Send([FromKeyedServices("store")] Catalog catalog) {}
      }
      CS
    routes = csharp_registrations(Analyzer::CSharp::SignalR, {"Program.cs" => program, "Chat.cs" => hub})
    routes.map(&.url).sort!.should eq(%w[ws://chat/ping ws://chat/say ws://other/ping ws://other/say])
    routes.each do |route|
      route.protocol.should eq("ws")
      route.params.map(&.name).should eq(route.url.ends_with?("/say") ? ["message"] : [] of String)
    end
  end
end
