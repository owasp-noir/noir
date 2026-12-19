require "../../spec_helper"
require "../../../src/ai_context/service_graph"
require "../../../src/cli/inspect"
require "../../../src/output_builder/mermaid"
require "../../../src/models/noir"
require "file_utils"

private def service_endpoint(project : String, url : String, method = "GET", snippet : String? = nil) : Endpoint
  endpoint = Endpoint.new(url, method)
  details = endpoint.details
  details.project = project
  endpoint.details = details
  if snippet
    context = AIContext.new
    context.push_sink(AIContextEntry.new("outbound_http", "fetch", path: "app.js", line: 10, snippet: snippet))
    endpoint.ai_context = context
  end
  endpoint
end

describe NoirAIContext::ServiceGraph do
  it "links cross-project requests on both sides with path and call-site evidence" do
    caller = service_endpoint("web", "/checkout", snippet: "fetch('/orders/42')")
    callee = service_endpoint("orders", "/orders/{id}")
    endpoints = [caller, callee]
    NoirAIContext::ServiceGraph.apply(endpoints)
    call = caller.calls.first
    call.method.should eq("GET")
    call.url.should eq("/orders/42")
    call.matches.map(&.matched_by).should eq(["path_pattern"])
    call.matches.first.endpoint.project.should eq("orders")
    callee.called_by.first.endpoint.project.should eq("web")
    callee.called_by.first.path.should eq("app.js")
    callee.called_by.first.line.should eq(10)
    caller.ai_context.not_nil!.sinks.size.should eq(1)
    NoirAIContext::ServiceGraph.apply(endpoints)
    callee.called_by.size.should eq(1)
    caller.calls.size.should eq(1)
  end

  it "preserves ambiguous path-only matches and excludes the caller project, client stubs and non-HTTP surfaces" do
    caller = service_endpoint("web", "/start", snippet: "fetch('/orders/42')")
    local = service_endpoint("web", "/orders/:id")
    stub = service_endpoint("client", "/orders/:id")
    stub.internal = true
    mobile = service_endpoint("mobile", "/orders/:id")
    mobile.protocol = "mobile-scheme"
    endpoints = [caller, local, stub, mobile, service_endpoint("one", "/orders/:id"), service_endpoint("two", "/orders/{id}")]
    NoirAIContext::ServiceGraph.apply(endpoints)
    caller.calls.first.matches.map(&.endpoint.project).sort!.should eq(["one", "two"])
  end

  it "uses methods and explicit authorities, retaining unmatched and unresolved calls" do
    caller = service_endpoint("web", "/start", snippet: "axios.post('https://orders.local/orders')")
    good = service_endpoint("orders", "https://orders.local/orders", "POST")
    endpoints = [caller, good, service_endpoint("wrong-host", "https://other.local/orders", "POST"), service_endpoint("wrong-method", "/orders", "GET")]
    NoirAIContext::ServiceGraph.apply(endpoints)
    caller.calls.first.matches.map(&.endpoint.project).should eq(["orders"])
    caller.calls.first.matches.first.matched_by.should eq("url_exact")
    unknown = service_endpoint("web", "/unknown", snippet: "fetch(target)")
    missing = service_endpoint("web", "/missing", snippet: "fetch('/not-served')")
    no_project = service_endpoint("", "/no-project", snippet: "fetch('/orders')")
    NoirAIContext::ServiceGraph.apply([unknown, missing, no_project, good])
    unknown.calls.first.url.should be_nil
    unknown.calls.first.matches.should be_empty
    missing.calls.first.url.should eq("/not-served")
    missing.calls.first.matches.should be_empty
    no_project.calls.first.matches.should be_empty
  end

  it "treats absolute HTTP URL schemes as case insensitive when linking services" do
    caller = service_endpoint("web", "/start", snippet: "axios.post('HTTPS://ORDERS.local:443/orders')")
    callee = service_endpoint("orders", "https://orders.local/orders", "POST")
    other_host = service_endpoint("wrong-host", "https://other.local/orders", "POST")

    NoirAIContext::ServiceGraph.apply([caller, callee, other_host])

    caller.calls.first.url.should eq("HTTPS://ORDERS.local:443/orders")
    caller.calls.first.matches.map(&.endpoint.project).should eq(["orders"])
    caller.calls.first.matches.first.matched_by.should eq("url_exact")
  end

  it "matches concatenated and interpolated path segments without guessing partial segments or catch-all routes" do
    ["fetch('/orders/' + id)", "fetch(`/orders/${id}`)", "requests.get(f'/orders/{id}')"].each do |snippet|
      caller = service_endpoint("web", "/start", snippet: snippet)
      NoirAIContext::ServiceGraph.apply([caller, service_endpoint("orders", "/orders/<int:pk>"), service_endpoint("fallback", "/*")])
      caller.calls.first.matches.map(&.endpoint.project).should eq(["orders"])
      caller.calls.first.matches.first.matched_by.should eq("path_template")
    end
    ["fetch('/orders/' + buildId())", "fetch('/orders/pre-' + id)", "fetch(prefix + '/orders')", "fetch('/orders'.format(id))"].each do |snippet|
      sink = AIContextEntry.new("outbound_http", "fetch", snippet: snippet)
      NoirAIContext::OutboundRequest.targets(sink).compact_map(&.url).should be_empty
    end
  end

  it "respects explicit HEAD registration when resolving outbound path templates" do
    caller = service_endpoint("web", "/start", snippet: "axios.head(`/orders/${id}`)")
    get = service_endpoint("orders", "/orders/<int:pk>")
    details = get.details
    details.technology = "python_fastapi"
    get.details = details
    head = service_endpoint("orders", "/orders/<int:pk>", "HEAD")

    NoirAIContext::ServiceGraph.apply([caller, get, head])

    caller.calls.first.matches.map(&.endpoint.method).should eq(["HEAD"])
    get.called_by.should be_empty
  end

  it "does not default a dynamic fetch method to GET or take another line's URL" do
    sink = AIContextEntry.new("outbound_http", "fetch", snippet: "fetch('/orders', options)")
    NoirAIContext::OutboundRequest.targets(sink).first.method.should be_nil
    sink = AIContextEntry.new("outbound_http", "fetch", source: "callee", line: 10,
      snippet: "9: fetch('/wrong') | 10: fetch(target) | 11: fetch('/also-wrong')")
    NoirAIContext::OutboundRequest.targets(sink).compact_map(&.url).should be_empty
  end

  it "attributes same-line callees and treats Fetch options conservatively" do
    source = "10: fetch('/a'); axios.post('/b') | 11: fetch('/wrong')"
    sink = AIContextEntry.new("outbound_http", "axios", source: "callee", line: 10, snippet: source)
    targets = NoirAIContext::OutboundRequest.targets(sink)
    targets.map(&.url).should eq(["/b"])
    targets.first.method.should eq("POST")
    ["{headers: {method: 'POST'}}", "{method:'GET', ...options}", "{method:'GET', method:'POST'}"].each do |options|
      sink = AIContextEntry.new("outbound_http", "fetch", snippet: "fetch('/orders', #{options})")
      NoirAIContext::OutboundRequest.targets(sink).first.method.should be_nil
    end
    sink = AIContextEntry.new("outbound_http", "fetch", snippet: "fetch('/orders', {method: 'POST'})")
    NoirAIContext::OutboundRequest.targets(sink).first.method.should eq("POST")
  end

  it "keeps noninterpolated braces literal and accepts anchored catch-all routes" do
    caller = service_endpoint("web", "/start", snippet: "fetch('/orders/{id}')")
    NoirAIContext::ServiceGraph.apply([caller, service_endpoint("orders", "/orders/<int:pk>")])
    caller.calls.first.matches.should be_empty
    caller = service_endpoint("web", "/start", snippet: "fetch('https://ORDERS.local:443/orders/status')")
    endpoints = [caller, service_endpoint("orders", "https://orders.local/orders/*"), service_endpoint("fallback", "/*")]
    NoirAIContext::ServiceGraph.apply(endpoints)
    caller.calls.first.matches.map(&.endpoint.project).should eq(["orders"])
    caller.calls.first.matches.first.matched_by.should eq("url_wildcard")
  end

  it "requires a literal anchor for a gateway prefix to become a service link" do
    caller = service_endpoint("web", "/start", snippet: "fetch('/orders/latest')")
    routes = {"fallback" => "/", "orders" => "/orders"}.map do |project, path|
      endpoint = service_endpoint(project, path)
      details = endpoint.details
      details.technology = "traefik"
      endpoint.details = details
      endpoint.add_tag(Tag.new("traefik-path-type", "prefix", "traefik_analyzer"))
      endpoint
    end

    NoirAIContext::ServiceGraph.apply([caller] + routes)

    caller.calls.first.matches.map(&.endpoint.project).should eq(["orders"])
    caller.calls.first.matches.first.matched_by.should eq("path_prefix")
  end

  it "does not link an nginx regex based on a matching suffix alone" do
    caller = service_endpoint("web", "/start", snippet: "fetch('/other/status')")
    callee = service_endpoint("status", "/status")
    details = callee.details
    details.technology = "nginx"
    callee.details = details
    callee.add_tag(Tag.new("nginx-path-type", "regex", "nginx_analyzer"))
    callee.add_tag(Tag.new("nginx-path-regex", "/status", "nginx_analyzer"))

    Noir::RouteMatcher.trace([callee], "GET", "/other/status").map(&.matched_by).should eq(["pattern"])
    NoirAIContext::ServiceGraph.apply([caller, callee])
    caller.calls.first.matches.should be_empty
  end

  it "preserves route variants with different request conditions through tracing and reports" do
    caller = service_endpoint("web", "/start", snippet: "fetch('/orders')")
    one = service_endpoint("orders", "/orders", snippet: "fetch('/one')")
    two = service_endpoint("orders", "/orders", snippet: "fetch('/two')")
    one.route_conditions = [Param.new("mode", "one", "query")]
    two.route_conditions = [Param.new("mode", "two", "query")]
    endpoints = [caller, one, two, service_endpoint("one", "/one"), service_endpoint("two", "/two")]
    NoirAIContext::ServiceGraph.apply(endpoints)
    caller.calls.first.matches.size.should eq(2)
    endpoints = Array(Endpoint).from_json(endpoints.to_json)
    # References include the condition identity even though route_conditions
    # itself is internal. Recovering a report must retain both variants.
    rows = Noir::CLI::Inspect.service_trace_rows(Noir::CLI::Inspect.trace(endpoints, "GET", "/start"), endpoints, true)
    rows.map(&.url).sort!.should eq(["/one", "/orders", "/orders", "/start", "/two"])
    roots = Noir::CLI::Inspect.trace([one, two], "GET", "/orders")
    Noir::CLI::Inspect.service_trace_rows(roots, [one, two], true).size.should eq(2)
  end

  it "does not link call-shaped strings or comments beside a real sink" do
    ["const note = \"fetch('/admin')\"; fetch(target);", "fetch(target); // fetch('/admin')",
     "fetch(target); # fetch('/admin')", "/* fetch('/admin') */ fetch(target);"].each do |code|
      sink = AIContextEntry.new("outbound_http", "fetch", source: "callee", line: 10, snippet: "10: #{code}")
      NoirAIContext::OutboundRequest.targets(sink).compact_map(&.url).should be_empty
    end
  end

  it "does not interpret network-path URLs as local routes or dynamic queries as path templates" do
    caller = service_endpoint("web", "/start", snippet: "fetch('//external.example/orders')")
    NoirAIContext::ServiceGraph.apply([caller, service_endpoint("orders", "/external.example/orders")])
    caller.calls.first.matches.should be_empty
    caller = service_endpoint("web", "/start", snippet: "fetch('/orders/{id}?q=' + query)")
    NoirAIContext::ServiceGraph.apply([caller, service_endpoint("orders", "/orders/<int:id>")])
    caller.calls.first.matches.should be_empty
  end

  it "keeps JavaScript private fields from masking a real same-line call" do
    sink = AIContextEntry.new("outbound_http", "fetch", source: "callee", path: "app.js", line: 10,
      snippet: "10: const token = this.#token; fetch('/orders')")
    NoirAIContext::OutboundRequest.targets(sink).compact_map(&.url).should eq(["/orders"])
  end

  it "reads static URLs containing the opposite quote delimiter" do
    caller = service_endpoint("web", "/start", snippet: %q(fetch("/authors/O'Reilly")))
    NoirAIContext::ServiceGraph.apply([caller, service_endpoint("authors", "/authors/{name}")])
    caller.calls.first.url.should eq("/authors/O'Reilly")
    caller.calls.first.matches.size.should eq(1)
  end

  it "does not treat regex syntax as an anchor for an all-path fallback" do
    caller = service_endpoint("web", "/start", snippet: "fetch('/orders/42')")
    routes = ["^/.*$", "^/.+$", "^/orders/.*$"].map_with_index do |url, index|
      endpoint = service_endpoint("regex#{index}", url)
      endpoint.kind = "regex"
      endpoint
    end
    NoirAIContext::ServiceGraph.apply([caller] + routes)
    caller.calls.first.matches.map(&.endpoint.project).should eq(["regex2"])
    fallback = service_endpoint("fallback", "^/orders/.*$|^/.*$")
    fallback.kind = "regex"
    unrelated = service_endpoint("web", "/start", snippet: "fetch('/admin')")
    NoirAIContext::ServiceGraph.apply([unrelated, fallback])
    unrelated.calls.first.matches.should be_empty
  end

  it "keeps Python floor division from masking a real same-line call" do
    sink = AIContextEntry.new("outbound_http", "requests.get", source: "callee", path: "views.py", line: 10,
      snippet: "10: quotient = a // b; requests.get('/orders')")
    NoirAIContext::OutboundRequest.targets(sink).compact_map(&.url).should eq(["/orders"])
  end

  it "preserves lexical context before the callee line and reads qualified browser fetch calls" do
    sink = AIContextEntry.new("outbound_http", "fetch", source: "callee", path: "app.js", line: 10,
      snippet: "9: /* comment | 10: fetch('/fake') */ fetch('/real')")
    NoirAIContext::OutboundRequest.targets(sink).compact_map(&.url).should eq(["/real"])
    ["globalThis", "window", "self"].each do |receiver|
      sink = AIContextEntry.new("outbound_http", "fetch", source: "callee", path: "app.js", line: 10,
        snippet: "10: #{receiver}.fetch('/orders')")
      NoirAIContext::OutboundRequest.targets(sink).compact_map(&.url).should eq(["/orders"])
    end
  end

  it "reads static WebClient URI targets already enriched by the context builder" do
    sink = AIContextEntry.new("outbound_http", "client.get /orders", source: "callee", path: "Controller.java", line: 10,
      snippet: "10: client.get() | 11: .uri(\"/orders\").retrieve()")
    targets = NoirAIContext::OutboundRequest.targets(sink)
    targets.compact_map(&.url).should eq(["/orders"])
    targets.first.method.should eq("GET")
  end

  it "roundtrips finite edges through JSON and YAML and follows cycles once" do
    one = service_endpoint("one", "/one", snippet: "fetch('/two')")
    two = service_endpoint("two", "/two", snippet: "fetch('/one')")
    endpoints = [one, two]
    NoirAIContext::ServiceGraph.apply(endpoints)
    endpoints = Array(Endpoint).from_json(endpoints.to_json)
    endpoints = Array(Endpoint).from_yaml(endpoints.to_yaml)
    rows = Noir::CLI::Inspect.service_trace_rows(Noir::CLI::Inspect.trace(endpoints, "GET", "/one"), endpoints, true)
    rows.map(&.url).should eq(["/one", "/two"])
    rows.last.via.first.kind.should eq("service_call")
    rows.last.matched_by.should eq("path_exact")
    Endpoint.new("/plain", "GET").to_json.should_not contain("called_by")
    Endpoint.new("/plain", "GET").to_json.should_not contain("\"calls\"")
  end

  it "renders a service graph including unresolved calls with safe labels" do
    caller = service_endpoint("web\"] --> injected", "/start", snippet: "fetch('/orders/42'); fetch(target)")
    callee = service_endpoint("orders", "/orders/{id}")
    unknown = service_endpoint("web", "/unknown", snippet: "fetch(target)")
    endpoints = [caller, callee, unknown]
    NoirAIContext::ServiceGraph.apply(endpoints)
    builder = OutputBuilderMermaid.new(create_test_options)
    builder.io = IO::Memory.new
    builder.print(endpoints)
    output = builder.io.to_s
    output.should contain("flowchart LR")
    caller.calls.any? { |call| call.url.nil? }.should be_true
    output.should contain("path_pattern")
    output.should contain("unresolved: fetch")
    output.should_not contain("web\"] --> injected")
  end

  it "links a real monorepo scan after project assignment and context building" do
    root = File.tempname("noir-service-graph")
    begin
      {"web"    => "app.get('/start', (req, res) => { fetch('/orders/42'); res.send('ok'); });",
       "orders" => "app.get('/orders/:id', (req, res) => { res.json({id: req.params.id}); });"}.each do |project, route|
        dir = File.join(root, project)
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, "package.json"), %({"dependencies":{"express":"5.0.0"}}))
        File.write(File.join(dir, "app.js"), "const express = require('express');\nconst app = express();\n#{route}\n")
      end
      options = create_test_options
      options["base"] = YAML::Any.new([YAML::Any.new(root)])
      options["ai_context"] = YAML::Any.new(true)
      runner = NoirRunner.new(options)
      runner.detect
      runner.analyze
      caller = runner.endpoints.find! { |endpoint| endpoint.url == "/start" }
      caller.details.project.should eq("web")
      caller.calls.flat_map(&.matches).map(&.endpoint.project).should contain("orders")
      callee = runner.endpoints.find! { |endpoint| endpoint.url == "/orders/:id" }
      callee.called_by.map(&.endpoint.project).should contain("web")
      options["url"] = YAML::Any.new("https://public.example/gateway")
      prefixed = NoirRunner.new(options)
      prefixed.detect
      prefixed.analyze
      caller = prefixed.endpoints.find!(&.url.ends_with?("/start"))
      callee = prefixed.endpoints.find!(&.url.ends_with?("/orders/:id"))
      caller.calls.flat_map(&.matches).map(&.endpoint.url).should contain(callee.url)
      callee.called_by.map(&.endpoint.url).should contain(caller.url)
      saved = Array(Endpoint).from_json(prefixed.endpoints.to_json)
      rows = Noir::CLI::Inspect.service_trace_rows(Noir::CLI::Inspect.trace(saved, "GET", caller.url), saved, true)
      rows.map(&.url).should contain(callee.url)
      builder = OutputBuilderMermaid.new(create_test_options)
      builder.io = IO::Memory.new
      builder.print(saved)
      builder.io.to_s.should contain("path_pattern")
    ensure
      CodeLocator.instance.reset_files
      FileUtils.rm_rf(root) if Dir.exists?(root)
    end
  end
end

describe NoirAIContext::ServiceGraph::CallerIndex do
  it "indexes distinct sites by provider project, method, path and variant" do
    provider = service_endpoint("orders", "/orders")
    provider.service_variant = "one"
    other = service_endpoint("orders", "/orders")
    other.service_variant = "two"
    caller = ServiceEndpoint.new("web", "GET", "/checkout", "desktop")
    first = ServiceEdge.new(caller, "path_exact", "app.js", 10)
    second = ServiceEdge.new(caller, "path_exact", "app.js", 15)
    provider.called_by.concat([first, first, second])
    other.called_by << ServiceEdge.new(caller, "url_exact")
    baseline = [provider, provider, other, service_endpoint("archive", "/orders")]
    index = NoirAIContext::ServiceGraph::CallerIndex.new(baseline, evaluated: true)

    index[ServiceEndpoint.new("orders", "GET", "/orders", "one")].should eq([first, second])
    index[ServiceEndpoint.new("orders", "GET", "/orders", "two")].should eq(other.called_by)
    index[ServiceEndpoint.new("orders", "GET", "/orders")].should be_nil
    index[ServiceEndpoint.new("orders", "POST", "/orders", "one")].should be_nil
    index[ServiceEndpoint.new("archive", "GET", "/orders")].should eq([] of ServiceEdge)
    provider.called_by.size.should eq(3)
  end

  it "distinguishes missing evidence from an evaluated route without callers" do
    provider = service_endpoint("orders", "/orders")
    key = NoirAIContext::ServiceGraph.reference(provider)
    NoirAIContext::ServiceGraph::CallerIndex.new([provider], evaluated: false)[key].should be_nil
    NoirAIContext::ServiceGraph::CallerIndex.new([provider], evaluated: true)[key].should eq([] of ServiceEdge)
    provider.internal = true
    NoirAIContext::ServiceGraph::CallerIndex.new([provider], evaluated: true)[key].should be_nil
  end
end
