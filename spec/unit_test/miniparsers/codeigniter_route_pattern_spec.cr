require "spec"
require "../../../src/miniparsers/codeigniter_route_pattern"

private def decoded(pattern : String, named_groups = false) : Array(String)?
  Noir::CodeIgniterRoutePattern.decode(pattern, named_groups).try do |routes|
    routes.each { |route| route.url.scan(/\{(\w+)\}/).map(&.[1]).should eq(route.params) }
    routes.map(&.url)
  end
end

describe Noir::CodeIgniterRoutePattern do
  {
    # Paths without regex syntax keep their text
    "/"                       => ["/"],
    "/users/"                 => ["/users/"],
    "/.well-known/v1.2/a..b"  => ["/.well-known/v1.2/a..b"],
    "/users/(:num)/"          => ["/users/{num}/"],
    "/{locale}/x/(:code)"     => ["/{locale}/x/{code}"],
    "/a/(:num)/(:any)/(:num)" => ["/a/{num}/{any}/{num2}"],
    # Groups
    "/products/([a-z]+)/(\\d+)"  => ["/products/{p1}/{p2}"],
    "/(.*)"                      => ["/{p1}"],
    "/g1/([^/]+)/x"              => ["/g1/{p1}/x"],
    "/g1b/([^()/]+)/(\\d+)"      => ["/g1b/{p1}/{p2}"],
    "/([[:alpha:])]+)/([])]+)"   => ["/{p1}/{p2}"],
    "/g2/(\\d{4})/(\\d{2,})"     => ["/g2/{p1}/{p2}"],
    "/g3/(([a-z]+)-(\\d+))"      => ["/g3/{p1}"],
    "/g3b/(\\d+)-([a-z]+)"       => ["/g3b/{p1}-{p2}"],
    "/g4/(en|ko)/(?:v1|v2)/x"    => ["/g4/{p1}/{p2}/x"],
    "/g6/(a/.+)"                 => ["/g6/{p1}"],
    "/g8/(:num)/([a-z]+)/(:num)" => ["/g8/{num}/{p1}/{num2}"],
    "/g8b/(:num|new)"            => ["/g8b/{p1}"],
    "/{locale}/g12/(\\d+)"       => ["/{locale}/g12/{p1}"],
    "/g12b/(?!admin$)([a-z]+)"   => ["/g12b/{p1}"],
    "/(\\p{Lu}\\pL)/(:p1)"       => ["/{p1}/{p12}"],
    "/x/(admin)/(?:v1)/y"        => ["/x/admin/v1/y"],
    "/x/(ab)+/y"                 => ["/x/{p1}/y"],
    "/x()/y"                     => ["/x/y"],
    # Regex outside a group
    "/g7/[0-9]+/x"         => ["/g7/{p1}/x"],
    "/[a-z][a-z0-9]*?/\\w" => ["/{p1}/{p2}"],
    "/file\\.json"         => ["/file.json"],
    "/(\\d+)[.]xml"        => ["/{p1}.xml"],
    "/v1.0/(\\d+).json"    => ["/v1.0/{p1}.json"],
    "/x/./.+"              => ["/x/{p1}/{p2}"],
    "/^users/(\\d+)$"      => ["/users/{p1}"],
    # Optional parts
    "/g5/list(/\\d+)?"           => ["/g5/list", "/g5/list/{p1}"],
    "/g5b/list(?:/(\\d+))?"      => ["/g5b/list", "/g5b/list/{p1}"],
    "/list(/\\d+|)"              => ["/list", "/list/{p1}"],
    "/list(/\\d+){0,2}"          => ["/list", "/list/{p1}"],
    "/list(/\\d+)+"              => ["/list/{p1}"],
    "/list/(\\d+)?"              => ["/list/{p1}"],
    "/list/(:num)?"              => ["/list/{num}"],
    "/(?:(en|ko)/)?about"        => ["/about", "/{p1}/about"],
    "/page(.html)?"              => ["/page", "/page.html"],
    "/page(\\.html)?"            => ["/page", "/page.html"],
    "/list(/a|b)"                => ["/list{p1}"],
    "/posts?/(\\d+)"             => ["/post/{p1}", "/posts/{p1}"],
    "/about/?"                   => ["/about"],
    "/about(/)?"                 => ["/about"],
    "/a(/\\d+)?(/\\d+)?(/\\d+)?" => ["/a", "/a/{p1}", "/a/{p1}/{p2}", "/a/{p1}/{p2}/{p3}"],
    # Not decodable
    "/a(/\\d+)?(/\\d+)?(/\\d+)?(/\\d+)?" => nil,
    "/a|(:num)"                          => nil,
    "/([a-z])\\1"                        => nil,
    "/(([a-z])\\2)"                      => nil,
    "/(?<=a)(\\d+)"                      => nil,
    "/(?i)about"                         => nil,
    "/(?(1)a|b)"                         => nil,
    "/(?>a+)"                            => nil,
    "/x/(\\d+"                           => nil,
    "/x/[a-z"                            => nil,
    "/x/\\d+)"                           => nil,
    "/x$/(\\d+)"                         => nil,
    "/(\\d+)\\$"                         => nil,
    "/x/\\{id\\}"                        => nil,
    "/*"                                 => nil,
    "/(\\d+){0}"                         => nil,
    "/^$"                                => nil,
    "/x/\\\\d"                           => nil,
    "/x\\"                               => nil,
    "/(?P<year>\\d{4})/([a-z]+)"         => nil,
  }.each do |pattern, urls|
    it "decodes #{pattern}" do
      decoded(pattern).should eq(urls)
    end
  end

  it "does not take a quantifier for a param" do
    decoded("/x/{4}").should be_nil
    decoded("/a{4}/x").should eq(["/{p1}/x"])
  end

  it "keeps the names of groups where the router accepts them" do
    decoded("/(?P<year>\\d{4})/(?<slug>[a-z]+)/(\\d+)", true).should eq(["/{year}/{slug}/{p1}"])
    decoded("/(?<=a)(\\d+)", true).should be_nil
  end

  it "bounds nesting and length" do
    decoded("/" + "(" * 4_000 + "a" + ")" * 4_000).should eq(["/{p1}"])
    decoded("/" + "(" * 8_000).should be_nil
    decoded("/" + "(:num)/" * 1_000 + "x").try(&.first.ends_with?("/{num1000}/x")).should be_true
    decoded("/" + "(:num)/" * 2_000).should be_nil
  end
end
