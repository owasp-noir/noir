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

  it "treats the case-folded pass over a route regex the same way" do
    route = regex_route("/(a|aa)+c", technology: "js_express")

    matches = Noir::RouteMatcher.trace([route], "GET", "/" + "a" * 40 + "c!")

    matches.should be_empty
  end
end
