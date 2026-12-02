require "../../spec_helper"
require "../../../src/utils/route_matcher"

private def regex_route(pattern : String, technology : String? = nil) : Endpoint
  endpoint = Endpoint.new(pattern, "GET")
  endpoint.kind = "regex"
  if technology
    details = Details.new
    details.technology = technology
    endpoint.details = details
  end
  endpoint
end

describe "Noir::RouteMatcher.trace" do
  # A scanned route can be any regular expression, and the traced path any
  # string. `(a|aa)+c` backtracks exponentially on `aaaa…c!`; past PCRE2's
  # match limit `matches?` raises `Regex::Error` instead of returning false.
  it "treats a route regex that exhausts the match limit as not matching" do
    matches = Noir::RouteMatcher.trace([regex_route("/(a|aa)+c")], "GET", "/" + "a" * 40 + "c!")

    matches.should be_empty
  end

  it "keeps matching a route regex that stays under the match limit" do
    route = regex_route("/re[0-9]+")

    matches = Noir::RouteMatcher.trace([route], "GET", "/re12")

    matches.map(&.endpoint.url).should eq([route.url])
    matches.first.matched_by.should eq("pattern")
  end

  it "keeps the reported regex's escapes and trailing-slash requirements" do
    report = regex_route("^/report/[0-9]+\\.json$")
    slashed = regex_route("^/rev/[0-9]+/$")
    optional = regex_route("^/optional/[0-9]+/?$")
    numeric = regex_route("/label/[0-9]+")
    endpoints = [report, slashed, optional, numeric]
    {
      "/report/12.json" => [report],
      "/rev/3/"         => [slashed],
      "/optional/1"     => [optional],
      "/optional/1/"    => [optional],
      "/label/123"      => [numeric],
    }.each do |path, expected|
      Noir::RouteMatcher.trace(endpoints, "GET", path).map(&.endpoint).should eq(expected), path
    end
    ["/report/12xjson", "/report/12.json/", "/rev/3"].each do |path|
      Noir::RouteMatcher.trace(endpoints, "GET", path).should be_empty, path
    end
    # A request identical to the regex text still has to satisfy the regex.
    Noir::RouteMatcher.trace(endpoints, "GET", numeric.url).should be_empty
  end

  it "keeps matching an exact route next to a regex that cannot be judged" do
    exact = Endpoint.new("/" + "a" * 40 + "c!", "GET")

    matches = Noir::RouteMatcher.trace([regex_route("/(a|aa)+c"), exact], "GET", exact.url)

    matches.map(&.endpoint.url).should eq([exact.url])
  end

  it "keeps a required trailing slash when retrying a PHP alias against a regex" do
    route = regex_route("^/files/[0-9]+/$", technology: "php_nextcloud")
    Noir::RouteMatcher.trace([route], "GET", "/index.php/files/12/").map(&.endpoint).should eq([route])
    Noir::RouteMatcher.trace([route], "GET", "/index.php/files/12").should be_empty
  end

  it "matches tagged string prefixes literally, including Traefik PathPrefix" do
    {"traefik" => "traefik-path-type", "nginx" => "nginx-path-type"}.each do |technology, tag|
      details = Details.new
      details.technology = technology
      routes = [Endpoint.new("/edge", "GET", details), Endpoint.new("/assets/", "GET", details)]
      routes.each { |endpoint| endpoint.add_tag(Tag.new(tag, "prefix", "#{technology}_analyzer")) }

      {
        "/edge"         => {"/edge", "exact"},
        "/edge/a"       => {"/edge", "prefix"},
        "/edge-v2"      => {"/edge", "prefix"},
        "/assets/"      => {"/assets/", "exact"},
        "/assets/logo"  => {"/assets/", "prefix"},
        "/assets/?v=12" => {"/assets/", "exact"},
      }.each do |path, expected|
        Noir::RouteMatcher.trace(routes, "GET", path).map { |match| {match.endpoint.url, match.matched_by} }.should eq([expected]), path
      end
      Noir::RouteMatcher.trace(routes, "GET", "/assets").should be_empty
      Noir::RouteMatcher.trace(routes, "GET", "/assets-v2/logo").should be_empty
      Noir::RouteMatcher.trace(routes, "POST", "/edge/a").should be_empty
      if technology == "traefik"
        Noir::RouteMatcher.trace(routes, "HEAD", "/edge/a").should be_empty
      end
    end
  end

  it "matches exact nginx locations as literal paths and keeps their slash distinctions" do
    details = Details.new
    details.technology = "nginx"
    routes = [Endpoint.new("/health/", "ANY", details), Endpoint.new("/assets/[id]", "ANY", details)]
    routes.each { |endpoint| endpoint.add_tag(Tag.new("nginx-path-type", "exact", "nginx_analyzer")) }

    ["/health/", "/assets/[id]", "/assets%2F%5Bid%5D", "/health%2F", "/health/.", "/tmp/%2E%2E/health/"].each do |path|
      Noir::RouteMatcher.trace(routes, "GET", path).map(&.matched_by).should eq(["exact"]), path
    end
    ["/health", "/health/child", "/assets/thing", "/../health/", "/health%00/", "/health%zz/"].each do |path|
      Noir::RouteMatcher.trace(routes, "GET", path).should be_empty, path
    end

    code = routes.last
    details.technology = "js_express"
    details.technologies = ["js_express", "nginx"]
    code.details = details
    Noir::RouteMatcher.trace([code], "GET", "/assets/thing").map(&.matched_by).should eq(["pattern"])
  end

  it "matches HAProxy path ACLs against the escaped request path from a saved scan" do
    details = Details.new
    details.technology = "haproxy"
    endpoints = [
      {"/raw/part", "/raw//part", "exact", false},
      {"/enc%20path", "/enc%20path", "exact", false},
      {"/literal/[id]", "/literal/[id]", "exact", false},
      {"/Assets/", "/Assets/", "prefix", true},
      {"/legacy", "/legacy", "exact", true},
    ].map do |url, path, mode, ignore_case|
      endpoint = Endpoint.new(url, "ANY", details)
      endpoint.add_tag(Tag.new("haproxy-path-type", mode, "haproxy_analyzer"))
      endpoint.add_tag(Tag.new("haproxy-ignore-case", mode, "haproxy_analyzer")) if ignore_case
      unless path == "/legacy"
        endpoint.add_tag(Tag.new("haproxy-raw-path", "#{mode}#{"-i" if ignore_case} #{path}", "haproxy_analyzer"))
      end
      Endpoint.from_json(endpoint.to_json)
    end

    {
      "/raw//part?test=1" => {"/raw/part", "exact"},
      "raw//part"         => {"/raw/part", "exact"},
      "/enc%20path"       => {"/enc%20path", "exact"},
      "/literal/[id]"     => {"/literal/[id]", "exact"},
      "/assets/icon"      => {"/Assets/", "prefix_ci"},
      "/ASSETS/"          => {"/Assets/", "exact_ci"},
      "/LEGACY"           => {"/legacy", "exact_ci"},
    }.each do |path, expected|
      Noir::RouteMatcher.trace(endpoints, "GET", path).map { |match| {match.endpoint.url, match.matched_by} }.should eq([expected]), path
    end
    ["/raw/part", "/enc%2520path", "/literal/7", "/assets", "/raw//part/"].each do |path|
      Noir::RouteMatcher.trace(endpoints, "GET", path).should be_empty, path
    end
  end

  it "matches Caddy path declarations with path cleaning, case folding and glob boundaries" do
    details = Details.new
    details.technology = "caddy"
    endpoints = %w[/Health/ /API* /share/*/info *.info */needle/*].map do |path|
      endpoint = Endpoint.new(path.starts_with?('/') ? path : "/#{path}", "GET", details)
      endpoint.add_tag(Tag.new("caddy-source", "handle", "caddy_analyzer"))
      endpoint.add_tag(Tag.new("caddy-path", path, "caddy_analyzer"))
      endpoint
    end
    endpoints = Array(Endpoint).from_json(endpoints.to_json)

    {
      "/health/"                 => {"/Health/", "exact_ci"},
      "/tmp/../Health%2F"        => {"/Health/", "exact"},
      "/ApiV2/notes"             => {"/API*", "prefix_ci"},
      "/share//v2/info"          => {"/share/*/info", "wildcard"},
      "/share/v2/INFO"           => {"/share/*/info", "wildcard_ci"},
      "/any/directory/FILE.INFO" => {"/*.info", "wildcard_ci"},
      "/a/b/needle/c/d"          => {"/*/needle/*", "wildcard"},
    }.each do |path, expected|
      Noir::RouteMatcher.trace(endpoints, "GET", path).map { |match| {match.endpoint.url, match.matched_by} }.should eq([expected]), path
    end
    ["/Health", "/Health/child", "/share/a/b/info", "/share/info"].each do |path|
      Noir::RouteMatcher.trace(endpoints, "GET", path).should be_empty, path
    end
    Noir::RouteMatcher.trace(endpoints, "HEAD", "/Health/").should be_empty
  end

  it "evaluates nginx path regexes with their original anchors, escapes, and case flags" do
    declare = ->(route : String, pattern : String, fold_case : Bool) do
      details = Details.new
      details.technology = "nginx"
      endpoint = Endpoint.new(route, "ANY", details)
      endpoint.add_tag(Tag.new("nginx-path-type", fold_case ? "regex-i" : "regex", "nginx_analyzer"))
      endpoint.add_tag(Tag.new(fold_case ? "nginx-path-regex-i" : "nginx-path-regex", pattern, "nginx_analyzer"))
      endpoint
    end
    files = declare.call("/files/[a-z0-9]+.json", %q(^/files/[a-z0-9]+\.json$), true)
    reports = declare.call("/reports/", "^/reports/", false)
    php = declare.call("/.php", %q(\.php$), false)
    shared = declare.call("/shared", "^/shared$", true)
    shared.tags << Tag.new("nginx-path-type", "exact", "nginx_analyzer")
    routes = Array(Endpoint).from_json([files, reports, php, shared].to_json)

    {
      "/files/a1.json"          => {files.url, "pattern"},
      "/files/a/%2E%2E/a1.json" => {files.url, "pattern"},
      "/FILES/A1.JSON"          => {files.url, "pattern_ci"},
      "/reports/2026"           => {reports.url, "pattern"},
      "/docs/index.php"         => {php.url, "pattern"},
      "/shared"                 => {shared.url, "exact"},
      "/SHARED"                 => {shared.url, "pattern_ci"},
    }.each do |path, match|
      Noir::RouteMatcher.trace(routes, "GET", path).map { |m| {m.endpoint.url, m.matched_by} }.should eq([match]), path
    end
    ["/files/a1xjson", "/files/a1.json/", "/reports", "/docs/index.php/extra", "/shared/", "cli://tool/index.php", "cli://tool/%69ndex.php"].each do |path|
      Noir::RouteMatcher.trace(routes, "GET", path).should be_empty, path
    end
  end

  it "uses the case flag on old nginx reports that lack the original regex" do
    route = regex_route("/files/[0-9]+", technology: "nginx")
    route.add_tag(Tag.new("nginx-path-type", "regex-i", "nginx_analyzer"))
    Noir::RouteMatcher.trace([route], "GET", "/FILES/12").map(&.matched_by).should eq(["pattern_ci"])
    Noir::RouteMatcher.trace([route], "GET", "/FILES/12/").should be_empty
  end

  it "honors Django converter values and the registered trailing slash" do
    details = Details.new
    details.technology = "python_django"
    routes = ["/slug/<slug:value>/", "/item/<uuid:value>/", "/number/<int:value>", "/tree/<path:value>"].map do |url|
      Endpoint.new(url, "GET", details)
    end

    ["/slug/valid_name-1/", "/item/12345678-1234-1234-1234-123456789abc/", "/number/12", "/tree/a/b"].each do |path|
      Noir::RouteMatcher.trace(routes, "GET", path).size.should eq(1), path
    end
    ["/slug/valid_name-1", "/slug/has%20space/", "/slug/caf%C3%A9/", "/item/12345678-1234-1234-1234-123456789ABC/",
     "/item/12345678123412341234123456789abc/", "/number/%D9%A1%D9%A2", "/number/12/", "/tree/"].each do |path|
      Noir::RouteMatcher.trace(routes, "GET", path).should be_empty, path
    end
  end

  it "matches Flask numbers, UUIDs, and simple choices with Werkzeug's converters" do
    details = Details.new
    details.technology = "python_flask"
    routes = ["/numbers/<int:value>", "/signed/<int(signed=True):value>", "/decimal/<float:value>", "/offset/<float(signed=True):value>",
              "/item/<uuid:value>", "/page/<any(about, help):value>", %q(/ref/<any("a,b", "v1.2"):value>)].map do |url|
      Endpoint.new(url, "GET", details)
    end

    ["/numbers/12", "/numbers/%D9%A1%D9%A2", "/signed/-12", "/decimal/1.25", "/offset/-1.25", "/item/12345678-1234-1234-1234-123456789ABC",
     "/page/about", "/page/help", "/ref/a,b", "/ref/v1.2"].each do |path|
      Noir::RouteMatcher.trace(routes, "GET", path).size.should eq(1), path
    end
    ["/numbers/-12", "/signed/text", "/signed/1.2", "/decimal/-1.25", "/decimal/1", "/decimal/a.b", "/item/12345678123412341234123456789abc",
     "/page/other", "/ref/b", "/ref/v1x2"].each do |path|
      Noir::RouteMatcher.trace(routes, "GET", path).should be_empty, path
    end
  end

  it "treats the case-folded pass over a route regex the same way" do
    route = regex_route("/(a|aa)+c", technology: "js_express")

    matches = Noir::RouteMatcher.trace([route], "GET", "/" + "a" * 40 + "c!")

    matches.should be_empty
  end
end
