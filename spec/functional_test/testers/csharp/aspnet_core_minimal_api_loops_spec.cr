require "../../func_spec.cr"
require "file_utils"

# Minimal API routes registered in a `foreach` or `List.ForEach` over a
# string collection (#4198): one route per element, a group declared in the
# loop takes each element too, and a value that cannot be read stays a
# `{name}` placeholder marked unresolved.
expected_endpoints = [
  Endpoint.new("/loop/users", "GET"),
  Endpoint.new("/loop/orders", "GET"),
  Endpoint.new("/loop/items", "GET"),
  Endpoint.new("/loop/users/{id}", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/loop/orders/{id}", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/loop/items/{id}", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/loop2/x1", "DELETE"),
  Endpoint.new("/loop2/x2", "DELETE"),
  Endpoint.new("/nest/t1/k1", "GET"),
  Endpoint.new("/nest/t1/k2", "GET"),
  Endpoint.new("/nest/t2/k1", "GET"),
  Endpoint.new("/nest/t2/k2", "GET"),
  Endpoint.new("/fg/red/ping", "GET"),
  Endpoint.new("/fg/blue/ping", "GET"),
  Endpoint.new("/cc/red", "POST"),
  Endpoint.new("/cc/blue", "POST"),
  Endpoint.new("/lfe/la", "PUT"),
  Endpoint.new("/lfe/lb", "PUT"),
  Endpoint.new("/idx/{idx}", "GET", [Param.new("idx", "", "path")]),
  Endpoint.new("/mp/{seg}", "GET", [Param.new("seg", "", "path")]),
  Endpoint.new("/changed/{ch}", "GET", [Param.new("ch", "", "path")]),
  Endpoint.new("/dyn/{dn}", "GET", [Param.new("dn", "", "path")]),
  Endpoint.new("/ga/a1/gb/b1/leaf", "GET"),
  Endpoint.new("/ga/a2/gb/b1/leaf", "GET"),
  Endpoint.new("/other/c1/o", "GET"),
  Endpoint.new("/al/{n}", "GET", [Param.new("n", "", "path")]),
  Endpoint.new("/t/{t}", "GET", [Param.new("t", "", "path")]),
  Endpoint.new("/f/{n}", "GET", [Param.new("n", "", "path")]),
  Endpoint.new("/g/g1", "GET"),
  Endpoint.new("/g/g2", "GET"),
  Endpoint.new("/ctl/x", "GET"),
]

tester = FunctionalTester.new("fixtures/csharp/aspnet_core_minimal_api_loops/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)
tester.perform_tests

describe "aspnet_core_minimal_api_loops route resolution", tags: "functional" do
  it "expands a foreach route in a CRLF source file" do
    project = File.tempname("noir-csharp-crlf")
    begin
      Dir.mkdir(project)
      File.write(File.join(project, "App.csproj"), %(<Project Sdk="Microsoft.NET.Sdk.Web" />))
      source = "var app = WebApplication.CreateBuilder(args).Build();\n" + "\n" * 32 + <<-CS
        foreach (var name in new[] { "east", "west" })
        {
            app.MapGet($"/regions/{name}", () => name);
        }
        app.Run();
        CS
      File.write(File.join(project, "Program.cs"), source.gsub('\n', "\r\n"))

      options = ConfigInitializer.new.default_options
      options["base"] = YAML::Any.new([YAML::Any.new(project)])
      options["nolog"] = YAML::Any.new(true)
      CodeLocator.instance.clear_all
      app = NoirRunner.new(options)
      app.detect
      app.analyze

      app.endpoints.map(&.url).sort!.should eq(%w[/regions/east /regions/west])
      app.endpoints.each(&.resolution.should(be_nil))
    ensure
      FileUtils.rm_rf(project) if Dir.exists?(project)
    end
  end

  it "marks only the placeholder routes unresolved" do
    placeholders = ["/idx/{idx}", "/mp/{seg}", "/changed/{ch}", "/dyn/{dn}", "/al/{n}", "/t/{t}", "/f/{n}"]
    tester.endpoints.each do |endpoint|
      expected = placeholders.includes?(endpoint.url) ? {"prefix" => "unresolved"} : nil
      endpoint.resolution.should eq(expected)
    end
  end

  it "reports no route a loop value of another scope or a leading literal implies" do
    urls = tester.endpoints.map(&.url)
    ["/loop2/users", "/loop/x1", "/ping", "/cc/", "/dyn/", "/idx/0", "/other/c1/gb/b1/leaf",
     "/other/{a}/gb/b1/leaf", "/ga/{a}/gb/b1/leaf", "/al/b", "/t/t2", "/f/b"].each do |url|
      urls.should_not contain(url)
    end
  end
end
