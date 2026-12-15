require "../../spec_helper"
require "json"
require "../../../src/cli/inspect"
require "../../../src/cli/commands/trace"
require "../../../src/cli/commands/reach"
require "../../../src/cli/commands/query"

private def endpoint(method : String, url : String, path : String? = nil, line : Int32? = nil, kind : String = "", tech : String = "go_gin")
  details = path ? Details.new(PathInfo.new(path, line)) : Details.new
  details.technology = tech
  ep = Endpoint.new(url, method, details)
  ep.kind = kind
  ep
end

private def with_context(ep : Endpoint, guards = [] of String, sinks = [] of String, signals = [] of String, path : String? = nil) : Endpoint
  context = AIContext.new
  guards.each { |g| context.push_guard(AIContextEntry.new("guard", g, "heuristic", path: path, line: 3)) }
  sinks.each { |s| context.push_sink(AIContextEntry.new(s, "db.Exec", "callee", path: path, line: 80)) }
  signals.each { |s| context.push_signal(AIContextEntry.new(s, "x", "heuristic", path: path)) }
  context.push_signal(AIContextEntry.new("route_definition", "#{ep.method} #{ep.url}", "route", path: path))
  ep.ai_context = context
  ep
end

describe Noir::CLI::Inspect do
  describe ".parse_common" do
    it "takes its own flags and leaves the rest for scan" do
      common = Noir::CLI::Inspect.parse_common(["--from", "r.json", "-f", "text", "--full", "--limit=3", "--count", "./app", "-b", "x", "--only-techs", "go_gin"])
      common.from.should eq("r.json")
      common.format.should eq("text")
      common.full.should be_true
      common.limit.should eq(3)
      common.count.should be_true
      common.rest.should eq(["./app", "-b", "x", "--only-techs", "go_gin"])
      common.errors.should be_empty
    end

    it "rejects an unknown format and a bad limit" do
      common = Noir::CLI::Inspect.parse_common(["-f", "xml", "--limit", "0"])
      common.errors.size.should eq(2)
    end

    it "accepts plain as an alias for text" do
      common = Noir::CLI::Inspect.parse_common(["-f", "plain"])
      common.format.should eq("text")
      common.errors.should be_empty

      common_eq = Noir::CLI::Inspect.parse_common(["--format=plain"])
      common_eq.format.should eq("text")
      common_eq.errors.should be_empty
    end

    it "allows global flags when a report supplies the endpoints" do
      Noir::CLI::Inspect.report_scan_args(["--no-color", "--no-spinner"]).should be_empty
      Noir::CLI::Inspect.report_scan_args(["--bogus"]).should eq(["--bogus"])
    end
  end

  describe ".split_positionals" do
    it "keeps a scan flag's value with the flag" do
      positionals, flags = Noir::CLI::Inspect.split_positionals(["GET", "/x", "-b", "./app", "--debug", "./other", "--exclude-path=foo", "--", "-weird"])
      positionals.should eq(["GET", "/x", "./other", "-weird"])
      flags.should eq(["-b", "./app", "--debug", "--exclude-path=foo"])
    end

    it "separates the optional AI context list from file targets" do
      positionals, flags = Noir::CLI::Inspect.split_positionals(["--ai-context", "src/app.rb", "./app"])
      positionals.should eq(["src/app.rb", "./app"])
      flags.should eq(["--ai-context="])

      positionals, flags = Noir::CLI::Inspect.split_positionals(["--ai-context", "guards,", "sinks", "src/app.rb", "./app"])
      positionals.should eq(["src/app.rb", "./app"])
      flags.should eq(["--ai-context=guards,sinks"])

      positionals, flags = Noir::CLI::Inspect.split_positionals(["--", "--ai-context"])
      positionals.should eq(["--ai-context"])
      flags.should be_empty
    end
  end

  describe ".trace" do
    endpoints = [
      endpoint("GET", "/users", tech: "js_express"),
      endpoint("GET", "/users/{id}"),
      endpoint("DELETE", "/users/:id"),
      endpoint("GET", "/files/*filepath"),
      endpoint("GET", "/posts/<int:pk>/comments"),
      endpoint("GET", "/docs/[...slug]"),
      endpoint("GET", "/static/**"),
      endpoint("GET", "/media/<path:path>"),
      endpoint("GET", "/catalogue/<slug>/"),
      endpoint("OPTIONS", "/*"),
      endpoint("GET", "/u/*rest"),
      endpoint("GET", "/u/:id"),
      endpoint("GET", "http://example.com/health"),
      endpoint("GET", "^/re/(\\d+)/$", kind: "regex"),
      endpoint("ANY", "/any"),
    ]

    it "prefers an exact match and reports how it matched" do
      matches = Noir::CLI::Inspect.trace(endpoints, "GET", "/users/")
      matches.map(&.endpoint.url).should eq(["/users"])
      matches.first.matched_by.should eq("exact")
    end

    it "strips url fragments from the request path" do
      matches = Noir::CLI::Inspect.trace(endpoints, "GET", "/users#section")
      matches.map(&.endpoint.url).should eq(["/users"])
      matches.first.matched_by.should eq("exact")

      matches_slash = Noir::CLI::Inspect.trace(endpoints, "GET", "/users/#step1")
      matches_slash.map(&.endpoint.url).should eq(["/users"])
      matches_slash.first.matched_by.should eq("exact")
    end

    it "maps a concrete segment onto every placeholder syntax" do
      {
        "/users/42"                 => "/users/{id}",
        "/files/a/b/c.txt"          => "/files/*filepath",
        "/posts/7/comments"         => "/posts/<int:pk>/comments",
        "/docs/a/b"                 => "/docs/[...slug]",
        "/static/css/app.css"       => "/static/**",
        "/media/img/a.png"          => "/media/<path:path>",
        "/re/12/"                   => "^/re/(\\d+)/$",
        "/health"                   => "http://example.com/health",
        "/catalogue/blue-shirt_42/" => "/catalogue/<slug>/",
      }.each do |request, route|
        matches = Noir::CLI::Inspect.trace(endpoints, "GET", request)
        matches.map(&.endpoint.url).should eq([route]), "#{request} should match #{route}"
      end
    end

    # Without a group around it, `\A` and `\z` held only the outer branches.
    it "anchors every branch of a regex alternation" do
      routes = [endpoint("ANY", "(^/users/(.+)/avatar$)|(^/users/(.+)/banner$)", kind: "regex"), endpoint("ANY", "/a|/b", kind: "regex")]
      trace = ->(path : String) { Noir::CLI::Inspect.trace(routes, "GET", path).map(&.endpoint.url) }
      trace.call("/users/a/avatar").should eq([routes[0].url])
      trace.call("/users/a/banner").should eq([routes[0].url])
      trace.call("/users/a/other").should be_empty
      trace.call("/a").should eq(["/a|/b"])
      trace.call("/a/x").should be_empty
      trace.call("/x/b").should be_empty
    end

    it "strips the scheme and authority from an absolute request URL" do
      Noir::CLI::Inspect.trace(endpoints, "GET", "http://localhost:8080/users/42?expand=1").map(&.endpoint.url).should eq(["/users/{id}"])
    end

    it "treats an absolute URL with only a query or fragment as a request to the root" do
      routes = [endpoint("GET", "/"), endpoint("GET", "/items")]
      ["https://example.test?next=/items", "HTTP://example.test:8080#/items"].each do |url|
        Noir::CLI::Inspect.trace(routes, "GET", url).map(&.endpoint.url).should eq(["/"]), url
      end
    end

    it "filters by method, treating ANY as every method, and ignores method when nil" do
      Noir::CLI::Inspect.trace(endpoints, "DELETE", "/users/42").map(&.endpoint.url).should eq(["/users/:id"])
      Noir::CLI::Inspect.trace(endpoints, "POST", "/any").size.should eq(1)
      Noir::CLI::Inspect.trace(endpoints, nil, "/users/42").map(&.endpoint.url).should eq(["/users/{id}", "/users/:id", "/*"])
    end

    it "traces PHP front-controller spellings (/index.php/..., /ocs/v1.php/...) to PHP routes" do
      php = [endpoint("GET", "/apps/deck/api/v1.0/attachments/{id}", tech: "php_nextcloud"), endpoint("GET", "/ocs/v2.php/apps/deck/files/{id}", tech: "php_nextcloud")]
      Noir::CLI::Inspect.trace(php, "GET", "/index.php/apps/deck/api/v1.0/attachments/1").size.should eq(1)
      Noir::CLI::Inspect.trace(php, "GET", "/ocs/v1.php/apps/deck/files/1").size.should eq(1)
      go = [endpoint("GET", "/apps/x")]
      Noir::CLI::Inspect.trace(go, "GET", "/index.php/apps/x").should be_empty
    end

    it "keeps encoded query and fragment separators inside the aliased PHP path" do
      php = [endpoint("GET", "/files/report", tech: "php_nextcloud"), endpoint("GET", "/files/{name}", tech: "php_nextcloud")]
      ["/index.php/files/report%3Fdraft?download=1", "/index.php/files/report%23draft"].each do |path|
        Noir::CLI::Inspect.trace(php, "GET", path).map(&.endpoint.url).should eq(["/files/{name}"]), path
      end
    end

    it "traces a Rails request with a .format suffix to the route when only a catch-all matched" do
      rails = [endpoint("GET", "/admin/ai-llms", tech: "ruby_rails"), endpoint("GET", "/*url", tech: "ruby_rails"), endpoint("GET", "/files/:id.json", tech: "ruby_rails")]
      Noir::CLI::Inspect.trace(rails, "GET", "/admin/ai-llms.json").map(&.endpoint.url).should eq(["/admin/ai-llms", "/*url"])
      other = [endpoint("GET", "/admin/ai-llms", tech: "python_flask"), endpoint("GET", "/*url", tech: "python_flask")]
      Noir::CLI::Inspect.trace(other, "GET", "/admin/ai-llms.json").map(&.endpoint.url).should eq(["/*url"])
    end

    it "puts a route declared for the method before an ANY one at the same path" do
      routes = [endpoint("ANY", "/login"), endpoint("POST", "/login")]
      Noir::CLI::Inspect.trace(routes, "POST", "/login").map(&.endpoint.method).should eq(["POST", "ANY"])
      Noir::CLI::Inspect.trace(routes, nil, "/login").map(&.endpoint.method).should eq(["ANY", "POST"])
    end

    it "holds typed placeholders to their type" do
      typed = [endpoint("GET", "/d/<uuid:id>/docs"), endpoint("GET", "/n/{id:int}"), endpoint("GET", "/g/{id:guid}")]
      Noir::CLI::Inspect.trace(endpoints, "GET", "/posts/abc/comments").should be_empty
      Noir::CLI::Inspect.trace(typed, "GET", "/d/5a6b7c8d-9e0f-4a1b-8c2d-3e4f5a6b7c8d/docs").size.should eq(1)
      Noir::CLI::Inspect.trace(typed, "GET", "/d/kb-legal-docs/docs").should be_empty
      Noir::CLI::Inspect.trace(typed, "GET", "/n/42").size.should eq(1)
      Noir::CLI::Inspect.trace(typed, "GET", "/n/forty").should be_empty
      Noir::CLI::Inspect.trace(typed, "GET", "/g/5a6b7c8d9e0f4a1b8c2d3e4f5a6b7c8d").size.should eq(1)
    end

    it "reads ASP.NET optional placeholders" do
      routes = [endpoint("GET", "/boards/topic/{id}/{slug?}"), endpoint("GET", "/n/{id:int?}")]
      trace = ->(path : String) { Noir::CLI::Inspect.trace(routes, "GET", path).map(&.endpoint.url) }
      trace.call("/boards/topic/5").should eq(["/boards/topic/{id}/{slug?}"])
      trace.call("/boards/topic/5/first-post").should eq(["/boards/topic/{id}/{slug?}"])
      trace.call("/n").should eq(["/n/{id:int?}"])
      trace.call("/n/7").should eq(["/n/{id:int?}"])
    end

    it "holds an ASP.NET catch-all to its regex constraint" do
      spa = "/{**path:regex(^(?!(api|feed)/).*)}"
      routes = [endpoint("GET", spa), endpoint("GET", "/api/v3/series"), endpoint("GET", "/content/{**path}")]
      trace = ->(path : String) { Noir::CLI::Inspect.trace(routes, "GET", path).map(&.endpoint.url) }
      trace.call("/api/v3/series").should eq(["/api/v3/series"])
      trace.call("/api/v3/other").should be_empty
      trace.call("/feed/x").should be_empty
      trace.call("/series/42/overview").should eq([spa])
      trace.call("/").should eq([spa])
      # A catch-all without a constraint still takes everything.
      trace.call("/content/api/x").should eq(["/content/{**path}", spa])
    end

    it "anchors each alternative of a catch-all constraint, brace-balances it, and holds the empty rest to it" do
      alt = [endpoint("GET", "/{**path:regex(^x.*|^y.*)}")]
      trace = ->(routes : Array(Endpoint), path : String) { Noir::CLI::Inspect.trace(routes, "GET", path).size }
      trace.call(alt, "/xa").should eq(1)
      trace.call(alt, "/ya").should eq(1)
      trace.call(alt, "/za").should eq(0)

      empty_or = [endpoint("GET", "/{**path:regex(^$|^x.*)}")]
      trace.call(empty_or, "/xyz").should eq(1)
      trace.call(empty_or, "/").should eq(1)
      trace.call(empty_or, "/q").should eq(0)

      braces = [endpoint("GET", "/f/{**path:regex(^\\d{3}$)}")]
      trace.call(braces, "/f/123").should eq(1)
      trace.call(braces, "/f/12").should eq(0)

      nonempty = [endpoint("GET", "/{**path:regex(.+)}")]
      trace.call(nonempty, "/").should eq(0)
      trace.call(nonempty, "/a").should eq(1)

      # No PCRE form for class subtraction: unconstrained rather than wrong.
      subtraction = [endpoint("GET", "/s/{**path:regex([a-z-[aeiou]]+)}")]
      trace.call(subtraction, "/s/anything").should eq(1)
    end

    it "reads path-to-regexp optional segments and regex constraints" do
      routes = [
        endpoint("GET", "/posts/:id?"),
        endpoint("GET", "/files/:name(\\d+)"),
        endpoint("GET", "/hono/:id{[0-9]+}"),
        endpoint("GET", "/v5/posts{/:id}"),
        endpoint("GET", "/tree/:path+"),
      ]
      trace = ->(path : String) { Noir::CLI::Inspect.trace(routes, "GET", path).map(&.endpoint.url) }
      trace.call("/posts").should eq(["/posts/:id?"])
      trace.call("/posts/5").should eq(["/posts/:id?"])
      trace.call("/posts/5/x").should be_empty
      trace.call("/files/42").should eq(["/files/:name(\\d+)"])
      trace.call("/files/abc").should be_empty
      trace.call("/hono/7").should eq(["/hono/:id{[0-9]+}"])
      trace.call("/hono/seven").should be_empty
      trace.call("/v5/posts").should eq(["/v5/posts{/:id}"])
      trace.call("/v5/posts/9").should eq(["/v5/posts{/:id}"])
      trace.call("/tree/a/b").should eq(["/tree/:path+"])
    end

    it "holds a chi / gorilla regex constraint to its regex" do
      routes = [
        endpoint("GET", "/{owner}/{repo}/{type:issues}/{index}"),
        endpoint("POST", "/{owner}/{repo}/action/{action:star|unstar}"),
        endpoint("GET", "/{owner}/{repo}/objects/{head:[0-9a-f]{2}}/{hash:^[0-9a-f]{38,62}$}"),
        endpoint("GET", "/{owner}/{repo}/pack-{file:[0-9a-f]{40}}.pack"),
        endpoint("GET", "/bad/{x:[unclosed}"),
        endpoint("GET", "/{owner}/{repo}/contents/*"),
      ]
      trace = ->(method : String, path : String) { Noir::CLI::Inspect.trace(routes, method, path).map(&.endpoint.url) }
      trace.call("GET", "/o/r/issues/12").should eq(["/{owner}/{repo}/{type:issues}/{index}"])
      trace.call("GET", "/o/r/info/refs").should be_empty
      trace.call("GET", "/o/r/myissues/12").should be_empty
      trace.call("POST", "/o/r/action/unstar").size.should eq(1)
      trace.call("POST", "/o/r/action/watch").should be_empty
      trace.call("GET", "/o/r/objects/ab/#{"c" * 38}").size.should eq(1)
      trace.call("GET", "/o/r/objects/abc/#{"c" * 38}").should be_empty
      trace.call("GET", "/o/r/pack-#{"a" * 40}.pack").size.should eq(1)
      trace.call("GET", "/bad/anything").should eq(["/bad/{x:[unclosed}"])
      trace.call("GET", "/o/r/contents/docs/README.md").should eq(["/{owner}/{repo}/contents/*"])
    end

    it "does not let a placeholder swallow more than one segment" do
      Noir::CLI::Inspect.trace(endpoints, "GET", "/users/42/extra").should be_empty
    end

    it "treats a bare * as a catch-all and ranks it below a specific route" do
      Noir::CLI::Inspect.trace(endpoints, "OPTIONS", "/a/b/c").map(&.matched_by).should eq(["wildcard"])
      matches = Noir::CLI::Inspect.trace(endpoints, "GET", "/u/5")
      matches.map(&.endpoint.url).should eq(["/u/:id", "/u/*rest"])
      matches.map(&.matched_by).should eq(["pattern", "wildcard"])
    end

    it "treats FastRoute {name:.*} / {name:.+} as catch-all routes and ranks constrained segments first" do
      routes = [
        endpoint("OPTIONS", "/{routes:.*}"),
        endpoint("OPTIONS", "/{routes:.+}"),
        endpoint("GET", "/users/{name}"),
        endpoint("GET", "/users/{id:[0-9]+}"),
      ]
      Noir::CLI::Inspect.trace(routes, "OPTIONS", "/").map(&.endpoint.url).should eq(["/{routes:.*}"])
      star_matches = Noir::CLI::Inspect.trace(routes, "OPTIONS", "/a/b")
      star_matches.map(&.matched_by).should eq(["wildcard", "wildcard"])
      Noir::CLI::Inspect.trace(routes, "GET", "/users/42").map(&.endpoint.url).should eq(["/users/{id:[0-9]+}", "/users/{name}"])
      Noir::CLI::Inspect.trace(routes, "GET", "/users/bob").map(&.endpoint.url).should eq(["/users/{name}"])
    end

    it "strips .format suffixes for Grape routes as well as Rails" do
      grape = Endpoint.new("/api/v1/users", "GET")
      details = grape.details
      details.technology = "ruby_grape"
      grape.details = details
      fallback = Endpoint.new("/api/*path", "ANY")
      Noir::CLI::Inspect.trace([grape, fallback], "GET", "/api/v1/users.json").map(&.endpoint.url).should eq(["/api/v1/users", "/api/*path"])
    end

    it "offers the nearest routes as candidates on a miss, forgiving case and typos" do
      rows = Noir::CLI::Inspect.candidates(endpoints, "/users/42/extra")
      rows.first(2).map(&.url).sort!.should eq(["/users/:id", "/users/{id}"])
      Noir::CLI::Inspect.candidates(endpoints, "/nothing/here").should be_empty
      Noir::CLI::Inspect.candidates(endpoints, "/Users/42").first.url.should start_with("/users/")
      Noir::CLI::Inspect.candidates(endpoints, "/userz").first.url.should eq("/users")
      Noir::CLI::Inspect.candidates(endpoints, "/posts/1/comment").first.url.should eq("/posts/<int:pk>/comments")
    end

    it "names nearby routes when only a catch-all answered, and not otherwise" do
      typo = Noir::CLI::Inspect.trace(endpoints, "OPTIONS", "/userz/42")
      typo.map(&.matched_by).should eq(["wildcard"])
      rows = Noir::CLI::Inspect.wildcard_only_candidates(endpoints, typo, "/userz/42")
      rows.first.url.should start_with("/users")
      rows.map(&.url).should_not contain("/*")
      hit = Noir::CLI::Inspect.trace(endpoints, nil, "/users/42")
      Noir::CLI::Inspect.wildcard_only_candidates(endpoints, hit, "/users/42").should be_empty
    end
  end

  describe ".reach" do
    handler = with_context(endpoint("PATCH", "/items/:id", "src/api/items.go", 18), guards: ["RequireAuth"], sinks: ["sql"], path: "src/api/items.go")
    handler.push_callee(Callee.new("repo.Update", "src/repo/items.go", 40))
    other = endpoint("GET", "/health", "src/api/health.go", 5)
    endpoints = [handler, other]

    it "matches normalized suffixes on component boundaries" do
      unicode = endpoint("GET", "/unicode", "./서비스/api//./items.go", 5)
      Noir::CLI::Inspect.reach([unicode], "서비스/api/items.go", nil, false).map(&.url).should eq(["/unicode"])
      Noir::CLI::Inspect.reach([unicode], "api/items.go", nil, false).map(&.url).should eq(["/unicode"])
      Noir::CLI::Inspect.reach([unicode], "tems.go", nil, false).should be_empty
    end

    it "matches absolute and ./ paths without including files that share their suffix" do
      path = "src/api/items.go"
      absolute = File.expand_path(path)
      exact = endpoint("GET", "/absolute", absolute, 6)
      sibling = endpoint("GET", "/sibling", File.expand_path("../other/#{path}"), 7)
      nested = endpoint("GET", "/nested", "packages/other/#{path}", 8)
      copies = [handler, exact, sibling, nested]

      [absolute, "./#{path}", "./src/../#{path}"].each do |wanted|
        Noir::CLI::Inspect.reach(copies, wanted, nil, false).map(&.url).should eq(["/items/:id", "/absolute"])
      end
      Noir::CLI::Inspect.reach(copies, path, nil, false).map(&.url).should eq(["/items/:id", "/absolute", "/sibling", "/nested"])
      Noir::CLI::Inspect.reach(copies, "../other/#{path}", nil, false).map(&.url).should eq(["/sibling"])
    end

    it "recognizes drive-rooted Windows paths regardless of the host" do
      windows = endpoint("GET", "/windows", "C:/work/team/src/Users.go", 5)
      backslash = endpoint("GET", "/backslash", %q(C:\work\team\src\Handlers.go), 6)
      other_drive = endpoint("GET", "/other-drive", "D:/work/team/src/Users.go", 7)
      lookalike = endpoint("GET", "/lookalike", "backup/C:/work/team/src/Users.go", 8)
      recorded = [windows, backslash, other_drive, lookalike]

      rows = Noir::CLI::Inspect.reach(recorded, %q(c:\work\team\src\users.go), nil, false)
      rows.map(&.url).should eq(["/windows"])
      rows.first.path.should eq("C:/work/team/src/Users.go")
      Noir::CLI::Inspect.reach(recorded, "C:/work/team/src/Users.go", nil, false).map(&.url).should eq(["/windows"])
      Noir::CLI::Inspect.reach(recorded, "src/handlers.go", nil, false).map(&.url).should eq(["/backslash"])
      Noir::CLI::Inspect.reach([windows, other_drive, backslash], %q(src\users.go), nil, false).map(&.url).sort!.should eq(["/other-drive", "/windows"])
    end

    it "recognizes Windows network paths and keeps their share when matching exactly" do
      network_path = %q(\\fileserver\share\src\Users.go)
      windows = endpoint("GET", "/share", network_path, 5)
      other_share = endpoint("GET", "/other-share", %q(\\fileserver\other\src\Users.go), 6)
      recorded = [windows, other_share]

      rows = Noir::CLI::Inspect.reach(recorded, %q(\\FileServer\Share/src/./users.go), nil, false)
      rows.map(&.url).should eq(["/share"])
      rows.first.path.should eq(network_path)
      Noir::CLI::Inspect.reach(recorded, "src/users.go", nil, false).map(&.url).should eq(["/share", "/other-share"])
    end

    {% unless flag?(:win32) %}
      it "keeps case and literal backslashes in POSIX paths" do
        mixed_case = endpoint("GET", "/case", "/work/team/src/Users.go", 5)
        literal = endpoint("GET", "/literal", %q(/work/team/src\Handlers.go), 6)
        recorded = [mixed_case, literal]
        Noir::CLI::Inspect.reach(recorded, "src/users.go", nil, false).should be_empty
        Noir::CLI::Inspect.reach(recorded, "src/Handlers.go", nil, false).should be_empty
        Noir::CLI::Inspect.reach(recorded, %q(src\Handlers.go), nil, false).map(&.url).should eq(["/literal"])
      end
    {% end %}

    it "filters handler, callee and context evidence by the same file identity" do
      ep = with_context(endpoint("GET", "/several", "routes.go", 1), guards: ["requireUser"], sinks: ["sql"], path: "other/src/api/items.go")
      ep.handler = Handler.new("serve", File.expand_path("other/src/api/items.go"), 30)
      ep.push_callee(Callee.new("read", "src/api/items.go", 45))
      ep.push_callee(Callee.new("write", "other/src/api/items.go", 60))

      rows = Noir::CLI::Inspect.reach([ep], "./src/api/items.go", nil, false)
      rows.first.via.map { |v| {v.kind, v.name} }.should eq([{"callee", "read"}])
    end

    it "names the handler's file as evidence and projects it onto the row" do
      ep = endpoint("GET", "/u", "config/routes.rb", 4)
      ep.handler = Handler.new("users#show", "app/controllers/users_controller.rb", 12)
      rows = Noir::CLI::Inspect.reach([ep], "users_controller.rb", nil, false)
      rows.first.via.map { |v| {v.kind, v.name, v.line} }.should eq([{"handler", "users#show", 12}])
      rows.first.path.should eq("config/routes.rb")
      JSON.parse(rows.first.to_json)["handler"]["line"].should eq(12)
      rows.first.to_text.should contain("handler=users#show@app/controllers/users_controller.rb:12")

      f = Noir::CLI::QueryCommand.parse_filters(["--handler", "users#"]).filters
      Noir::CLI::Inspect.query([ep, endpoint("GET", "/v")], f, false).map(&.url).should eq(["/u"])
      f = Noir::CLI::QueryCommand.parse_filters(["--handler", "controllers/*"]).filters
      Noir::CLI::Inspect.query([ep], f, false).size.should eq(1)
    end

    it "lists the evidence from the file, routes and callees alike" do
      rows = Noir::CLI::Inspect.reach(endpoints, "items.go", nil, false)
      rows.map(&.url).should eq(["/items/:id"])
      rows.first.via.map(&.kind).should eq(["route", "callee", "guard", "sink"]) # repo/items.go is items.go too

      rows = Noir::CLI::Inspect.reach(endpoints, "repo/items.go", nil, false)
      rows.first.via.map { |v| {v.kind, v.name} }.should eq([{"callee", "repo.Update"}])
    end

    it "orders evidence and rows by distance to the line without filtering" do
      rows = Noir::CLI::Inspect.reach(endpoints, "api/items.go", 78, false)
      rows.first.via.first.kind.should eq("sink")
      rows.first.nearest_line.should eq(80)
      rows.first.via.size.should eq(3)

      near_health = endpoint("GET", "/health2", "src/api/items.go", 400)
      rows = Noir::CLI::Inspect.reach(endpoints + [near_health], "api/items.go", 390, false)
      rows.map(&.url).should eq(["/health2", "/items/:id"])
    end

    it "names the declaration in the matched file, not the first merged copy" do
      ep = endpoint("GET", "/ping", "other/hello.go", 31)
      ep.details.add_path(PathInfo.new("basic/main.go", 17))
      rows = Noir::CLI::Inspect.reach([ep], "basic/main.go", nil, false)
      rows.first.path.should eq("basic/main.go")
      rows.first.line.should eq(17)
    end

    it "keeps the matched file on full rows with multiple declarations" do
      ep = endpoint("GET", "/ping", "other/hello.go", 31)
      ep.details.add_path(PathInfo.new("basic/main.go", 17))
      row = Noir::CLI::Inspect.reach([ep], "basic/main.go", 17, true).first

      JSON.parse(row.to_json)["via"][0]["path"].should eq("basic/main.go")
      row.to_text.should contain("via=route@basic/main.go:17")
    end

    it "ranks older report locations without a positive line after known lines" do
      legacy = endpoint("GET", "/legacy")
      legacy.details.add_path(PathInfo.from_json(%({"path":"main.go","line":0})))
      legacy.push_callee(Callee.new("unknown", "main.go", Int32::MIN))
      located = endpoint("GET", "/located", "main.go", 50)

      rows = Noir::CLI::Inspect.reach([legacy, located], "main.go", 1, false)
      rows.map(&.url).should eq(["/located", "/legacy"])
      rows.map(&.nearest_line).should eq([50, nil])
      rows.last.line.should be_nil
      rows.last.via.map(&.line).should eq([nil, nil])
    end

    it "uses recorded guard and clause locations without counting permissive tags as guards" do
      guarded = endpoint("GET", "/guarded", "routes.go", 1)
      clause = Access::Clause.new([Access::Atom.new(:role, "staff")], "staff policy", "auth/policy.go", 18)
      guarded.add_tag(Tag.new("authz", "Protected by staff check", "go_auth", "auth/guard.go", 9, [clause]))
      open = endpoint("GET", "/open", "routes.go", 2)
      open.add_tag(Tag.new("anonymous", "Public route", "go_auth", "auth/policy.go", 12))

      guard = Noir::CLI::Inspect.reach([guarded, open], "auth/guard.go", nil, false).first
      guard.via.map(&.to_text).should eq(["guard:staff check@auth/guard.go:9"])
      policy = Noir::CLI::Inspect.reach([guarded, open], "auth/policy.go", 18, false)
      policy.map(&.url).should eq(["/guarded"])
      policy.first.via.map(&.to_text).should eq(["guard:staff check@auth/policy.go:18"])
      policy.first.nearest_line.should eq(18)
    end

    it "includes context-only callees and coalesces guard and callee copies" do
      ep = endpoint("GET", "/items", "routes.go", 1)
      ep.push_callee(Callee.new("check", "auth/guard.go", 9))
      ep.add_tag(Tag.new("auth", "Protected by check", "go_auth", "auth/guard.go", 9))
      context = AIContext.new
      context.push_guard(AIContextEntry.new("auth_guard", "check", path: "auth/guard.go", line: 9))
      context.push_callee(AIContextEntry.new("callee", "check", path: "auth/guard.go", line: 9))
      context.push_callee(AIContextEntry.new("callee", "lookup", path: "store.go", line: 20))
      ep.ai_context = context

      guards = Noir::CLI::Inspect.reach([ep], "auth/guard.go", nil, false).first
      guards.via.map(&.to_text).should eq(["callee:check@auth/guard.go:9", "guard:check@auth/guard.go:9"])
      callees = Noir::CLI::Inspect.reach([ep], "store.go", nil, false).first
      callees.via.map(&.to_text).should eq(["callee:lookup@store.go:20"])
    end
  end

  describe ".query" do
    guarded = with_context(endpoint("GET", "/admin/users", "src/admin.go", 1), guards: ["RequireAuth"], sinks: ["sql"], signals: ["idor_review"])
    guarded.add_tag(Tag.new("auth", "", "hunt"))
    open = with_context(endpoint("POST", "/api/v1/items", "src/items.go", 1), sinks: ["command"])
    open.push_param(Param.new("name", "", "json"))
    bare = endpoint("GET", "/health", "src/health.go", 1)
    endpoints = [guarded, open, bare]

    it "leaves an outbound client declaration out of --no-guard and ranks it last in trace" do
      client = endpoint("GET", "/dict/{type}", "src/RemoteDict.java", 1)
      client.internal = true
      served = endpoint("GET", "/dict/{type}", "src/DictController.java", 1)
      f = Noir::CLI::QueryCommand.parse_filters(["--no-guard"]).filters
      Noir::CLI::Inspect.query([client, served], f, false).map(&.path).should eq(["src/DictController.java"])
      Noir::CLI::Inspect.trace([client, served], "GET", "/dict/x").map(&.endpoint.internal).should eq([false, true])
    end

    it "ANDs filters and ORs comma lists" do
      f = Noir::CLI::QueryCommand.parse_filters(["--method", "GET,POST", "--sink", "any"]).filters
      Noir::CLI::Inspect.query(endpoints, f, false).map(&.url).should eq(["/admin/users", "/api/v1/items"])

      f = Noir::CLI::QueryCommand.parse_filters(["--method=POST", "--sink", "sql"]).filters
      Noir::CLI::Inspect.query(endpoints, f, false).should be_empty
    end

    it "keeps a comma inside --url, --path and --handler instead of splitting it" do
      f = Noir::CLI::QueryCommand.parse_filters(["--url", "/a;x=1,2/b", "--path=src/a,b.go", "--handler", "h,i"]).filters
      {f.url, f.path, f.handler}.should eq({"/a;x=1,2/b", "src/a,b.go", "h,i"})
    end

    it "tells guarded from unguarded, leaving rate limits and CSRF checks out of access evidence" do
      limited = endpoint("POST", "/2fa", "src/2fa.go", 1)
      ctx = AIContext.new
      ctx.push_guard(AIContextEntry.new("rate_limit_guard", "rateLimit"))
      limited.ai_context = ctx
      csrf = endpoint("POST", "/form", "src/form.go", 1)
      ctx = AIContext.new
      ctx.push_guard(AIContextEntry.new("csrf_guard", "csrf_token"))
      csrf.ai_context = ctx
      all = endpoints + [limited, csrf]
      f = Noir::CLI::QueryCommand.parse_filters(["--no-guard"]).filters
      Noir::CLI::Inspect.query(all, f, false).map(&.url).should eq(["/api/v1/items", "/health", "/2fa", "/form"])
      f = Noir::CLI::QueryCommand.parse_filters(["--guard"]).filters
      Noir::CLI::Inspect.query(all, f, false).map(&.url).should eq(["/admin/users"])
      Noir::CLI::QueryCommand.parse_filters(["--guard", "--no-guard"]).errors.should eq(["--guard and --no-guard are exclusive"])
    end

    it "uses restrictive access tags when the context has no auth guard" do
      tagged = endpoint("GET", "/tagged")
      tagged.add_tag(Tag.new("authz", "Protected by policy", "app_auth"))
      context = AIContext.new
      context.push_guard(AIContextEntry.new("rate_limit_guard", "rateLimit"))
      tagged.ai_context = context
      denied = endpoint("GET", "/denied")
      denied.add_tag(Tag.new("denied", "Denied by policy", "app_auth", requires: [Access::Clause.new([Access::Atom.new(:deny)], "policy")]))
      client = endpoint("GET", "/client")
      client.internal = true
      client.add_tag(Tag.new("auth", "Protected by client auth", "app_auth"))
      f = Noir::CLI::Inspect::Filters.new(guard: true)
      rows = Noir::CLI::Inspect.query([tagged, denied, client, bare], f, false)
      rows.map(&.url).should eq(["/tagged", "/denied"])
      rows.first.guards.should eq(["policy"])
      Noir::CLI::Inspect.query([tagged, denied, client, bare], f.copy_with(guard: false), false).map(&.url).should eq(["/health"])
      Noir::CLI::Inspect.filter_warnings([denied, bare], f).should be_empty
      Noir::CLI::Inspect.filter_warnings([bare], f).first.should contain("ai_context or guard tags")
    end

    it "drops context copies of tags that admit anonymous callers and keeps independent guards" do
      optional = endpoint("GET", "/optional")
      choice = Access::Clause.new([Access::Atom.new(:anonymous), Access::Atom.new(:role, "ADMIN")], "optional")
      optional.add_tag(Tag.new("auth", "Protected by optional", "app_auth", requires: [choice]))
      context = AIContext.new
      context.push_guard(AIContextEntry.new("auth_guard", "optional", source: "app_auth"))
      optional.ai_context = context
      layered = endpoint("GET", "/layered")
      layered.add_tag(optional.tags.first)
      layered.add_tag(Tag.new("authz", "Protected by policy", "separate_auth"))
      layered.ai_context = context
      verified = endpoint("GET", "/verified")
      verified.add_tag(optional.tags.first)
      verified_context = AIContext.new
      verified_context.push_guard(AIContextEntry.new("auth_guard", "optional", source: "app_auth"))
      verified_context.push_guard(AIContextEntry.new("authz_guard", "verify", source: "callee"))
      verified.ai_context = verified_context
      f = Noir::CLI::Inspect::Filters.new(guard: true)
      rows = Noir::CLI::Inspect.query([optional, layered, verified], f, false)
      rows.map { |row| {row.url, row.guards} }.should eq([{"/layered", ["policy"]}, {"/verified", ["verify"]}])
      Noir::CLI::Inspect.query([optional, layered, verified], f.copy_with(guard: false), false).map(&.url).should eq(["/optional"])
    end

    it "ignores restating signals for --signal any and matches a relative path glob as a suffix" do
      f = Noir::CLI::QueryCommand.parse_filters(["--signal", "any"]).filters
      Noir::CLI::Inspect.query(endpoints, f, false).map(&.url).should eq(["/admin/users"])
      f = Noir::CLI::QueryCommand.parse_filters(["--path", "src/*"]).filters
      Noir::CLI::Inspect.query([endpoint("GET", "/x", "corpus/app/src/a.go", 1)], f, false).size.should eq(1)
    end

    it "warns about filter kinds no endpoint carries and about a report without ai_context" do
      f = Noir::CLI::QueryCommand.parse_filters(["--sink", "file", "--signal", "any"]).filters
      Noir::CLI::Inspect.filter_warnings(endpoints, f).should eq(["no endpoint carries sink kind file; in this report: command, sql"])
      Noir::CLI::Inspect.filter_warnings([bare], f).first.should start_with("no endpoint carries ai_context")
      Noir::CLI::Inspect.filter_warnings(endpoints, Noir::CLI::QueryCommand.parse_filters(["--sink", "sql"]).filters).should be_empty
    end

    it "matches url/path as a glob or a substring, tags, params and signals" do
      {
        ["--url", "/api/**"]                    => ["/api/v1/items"],
        ["--url", "admin"]                      => ["/admin/users"],
        ["--path", "src/health.go"]             => ["/health"],
        ["--tag", "auth"]                       => ["/admin/users"],
        ["--param", "name"]                     => ["/api/v1/items"],
        ["--param-type", "json"]                => ["/api/v1/items"],
        ["--signal", "idor_review"]             => ["/admin/users"],
        ["--tech", "go_gin", "--method", "GET"] => ["/admin/users", "/health"],
      }.each do |argv, expected|
        f = Noir::CLI::QueryCommand.parse_filters(argv).filters
        Noir::CLI::Inspect.query(endpoints, f, false).map(&.url).should eq(expected), argv.join(" ")
      end
    end

    it "passes everything it does not own through to scan" do
      parsed = Noir::CLI::QueryCommand.parse_filters(["--no-guard", "./app", "-b", "x", "--debug"])
      parsed.rest.should eq(["./app", "-b", "x", "--debug"])
      Noir::CLI::QueryCommand.parse_filters(["--sink"]).errors.should eq(["--sink requires a value"])
    end
  end

  describe "query --exclude" do
    guarded = with_context(endpoint("GET", "/admin/users", "src/admin.go", 1), guards: ["RequireAuth"], sinks: ["sql"], signals: ["idor_review"])
    open = with_context(endpoint("POST", "/api/v1/items", "src/items.go", 1), sinks: ["command"])
    bare = endpoint("GET", "/health", "src/health.go", 1)
    tool = endpoint("CLI", "cli://tool", "tests/tool.py", 1, tech: "python_cli")
    tool.protocol = "cli"
    endpoints = [guarded, open, bare, tool]

    query = ->(argv : Array(String)) do
      parsed = Noir::CLI::QueryCommand.parse_filters(argv)
      parsed.errors.should be_empty
      Noir::CLI::Inspect.query(endpoints, parsed.filters, false, parsed.excludes).map(&.url)
    end

    it "drops what the named filter would match, with that filter's value rules" do
      {
        ["--exclude", "protocol=cli"]                             => ["/admin/users", "/api/v1/items", "/health"],
        ["--exclude=protocol=cli"]                                => ["/admin/users", "/api/v1/items", "/health"],
        ["--exclude", "tech=python_cli,go_gin"]                   => [] of String,
        ["--exclude", "url=/api/**"]                              => ["/admin/users", "/health", "cli://tool"],
        ["--exclude", "url=admin"]                                => ["/api/v1/items", "/health", "cli://tool"],
        ["--exclude", "path=tests/**"]                            => ["/admin/users", "/api/v1/items", "/health"],
        ["--exclude", "sink=any"]                                 => ["/health", "cli://tool"],
        ["--exclude", "method=post"]                              => ["/admin/users", "/health", "cli://tool"],
        ["--exclude", "protocol=cli", "--exclude", "url=/health"] => ["/admin/users", "/api/v1/items"],
      }.each do |argv, expected|
        query.call(argv).should eq(expected), argv.join(" ")
      end
    end

    it "ANDs with the kept filters" do
      query.call(["--method", "GET", "--exclude", "sink=sql"]).should eq(["/health"])
      query.call(["--no-guard", "--exclude", "protocol=cli"]).should eq(["/api/v1/items", "/health"])
    end

    it "changes nothing without --exclude" do
      parsed = Noir::CLI::QueryCommand.parse_filters(["--method", "GET"])
      parsed.excludes.should be_empty
      Noir::CLI::Inspect.query(endpoints, parsed.filters, false).map(&.url).should eq(["/admin/users", "/health"])
    end

    it "leaves the scan's --exclude-* flags for scan" do
      parsed = Noir::CLI::QueryCommand.parse_filters(["--exclude-path", "tests", "--exclude-techs=python_cli", "--exclude-codes", "404"])
      parsed.excludes.should be_empty
      parsed.rest.should eq(["--exclude-path", "tests", "--exclude-techs=python_cli", "--exclude-codes", "404"])
    end

    it "rejects a value that names no filter, guard, or an empty value" do
      keys = "method, url, path, project, handler, tech, tag, param, param-type, protocol, sink, source, signal, validator, resolution, requires, reachable-by"
      {
        ["--exclude"]                  => "--exclude expects <filter>=<value> with a filter of #{keys}",
        ["--exclude", "cli"]           => "--exclude expects <filter>=<value> with a filter of #{keys}",
        ["--exclude", "protocols=cli"] => "--exclude expects <filter>=<value> with a filter of #{keys}",
        ["--exclude", "guard=true"]    => "--exclude guard: use --guard or --no-guard",
        ["--exclude", "protocol="]     => "--exclude protocol= requires a value",
        ["--exclude", "tech=,"]        => "--exclude tech= requires a value",
      }.each do |argv, error|
        Noir::CLI::QueryCommand.parse_filters(argv).errors.should eq([error]), argv.join(" ")
      end
    end

    it "warns when an excluded value is nowhere in the report, once per message" do
      parsed = Noir::CLI::QueryCommand.parse_filters(["--exclude", "protocol=cil", "--exclude", "sink=sql"])
      Noir::CLI::Inspect.query_warnings(endpoints, parsed.filters, parsed.excludes)
        .should eq(["--exclude: no endpoint carries protocol cil; in this report: cli, http"])

      parsed = Noir::CLI::QueryCommand.parse_filters(["--sink", "sql", "--exclude", "sink=command", "--exclude", "signal=ssrf"])
      warnings = Noir::CLI::Inspect.query_warnings([bare], parsed.filters, parsed.excludes)
      warnings.size.should eq(1)
      warnings.first.should start_with("no endpoint carries ai_context")
    end

    it "points --exclude-path / --exclude-techs on a report at --exclude" do
      Noir::CLI::Inspect.report_exclude_hint(["--exclude-path", "tests"])
        .should eq("To hide endpoints of a report, use `noir query --exclude path=<glob>`")
      Noir::CLI::Inspect.report_exclude_hint(["--exclude-techs=python_cli", "--exclude-path", "x"])
        .should eq("To hide endpoints of a report, use `noir query --exclude tech=<name>` or `--exclude path=<glob>`")
      Noir::CLI::Inspect.report_exclude_hint(["./app", "--exclude-codes", "404"]).should be_nil
    end
  end

  describe Noir::CLI::Inspect::Row do
    it "projects the endpoint and omits empty buckets" do
      ep = with_context(endpoint("GET", "/admin/users", "src/admin.go", 7), guards: ["RequireAuth"], signals: ["idor_review"])
      ep.push_callee(Callee.new("db.Query"))
      json = JSON.parse(Noir::CLI::Inspect::Row.compact(ep).to_json)
      json["path"].should eq("src/admin.go")
      json["line"].should eq(7)
      json["tech"].should eq("go_gin")
      json["guards"].should eq(["RequireAuth"])
      json["signals"].should eq(["idor_review"]) # route_definition restates the route
      json["callees"].should eq(["db.Query"])
      json["sinks"]?.should be_nil
      json["params"]?.should be_nil
    end

    it "carries the unchanged endpoint when full" do
      ep = endpoint("GET", "/x", "a.go", 1)
      json = JSON.parse(Noir::CLI::Inspect::Row.full(ep).to_json)
      json["endpoint"]["details"]["code_paths"][0]["path"].should eq("a.go")
      json["path"]?.should be_nil
    end
  end

  describe ".load_report" do
    it "reads a json document and a jsonl stream alike, skipping non-endpoint lines" do
      ep = endpoint("GET", "/x", "a.go", 1)
      json_path = File.tempname("noir-inspect", ".json")
      jsonl_path = File.tempname("noir-inspect", ".jsonl")
      File.write(json_path, {"endpoints" => [ep], "passive_results" => [] of String, "errors" => [] of String}.to_json)
      File.write(jsonl_path, "#{ep.to_json}\n{\"id\":\"secret\",\"info\":{}}\n{\"tech\":\"x\",\"message\":\"m\"}\n")
      begin
        Noir::CLI::Inspect.load_report(json_path).first.endpoints.map(&.url).should eq(["/x"])
        Noir::CLI::Inspect.load_report(jsonl_path).first.endpoints.map(&.url).should eq(["/x"])
      ensure
        File.delete?(json_path)
        File.delete?(jsonl_path)
      end
    end

    # The shape `noir scan --diff-* -f json` prints: query reads the
    # `--change` categories of it, the new side by default.
    it "reads the --change categories of a diff report, added and changed by default" do
      path = File.tempname("noir-inspect-diff", ".json")
      File.write(path, {"added" => [endpoint("GET", "/new")], "removed" => [endpoint("GET", "/gone")],
                        "changed" => [endpoint("POST", "/edited")], "changes" => [] of String, "errors" => [] of String}.to_json)
      begin
        load = ->(changes : Array(String)) { Noir::CLI::Inspect.load_report(path, changes).flat_map(&.endpoints).map(&.url) }
        load.call([] of String).should eq(["/new", "/edited"])
        load.call(["removed"]).should eq(["/gone"])
        load.call(["changed", "added"]).should eq(["/new", "/edited"])
        load.call(["added", "changed", "removed"]).should eq(["/new", "/edited", "/gone"])
      ensure
        File.delete?(path)
      end
    end
  end

  describe ".emit" do
    it "returns 1 for no rows, honours --limit and --count" do
      rows = [Noir::CLI::Inspect::Row.new("GET", "/a"), Noir::CLI::Inspect::Row.new("GET", "/b")]
      io = IO::Memory.new
      Noir::CLI::Inspect.emit([] of Noir::CLI::Inspect::Row, Noir::CLI::Inspect.parse_common([] of String), io).should eq(1)
      io.to_s.should eq("")

      io = IO::Memory.new
      Noir::CLI::Inspect.emit(rows, Noir::CLI::Inspect.parse_common(["--limit", "1"]), io).should eq(0)
      io.to_s.lines.size.should eq(1)

      io = IO::Memory.new
      Noir::CLI::Inspect.emit(rows, Noir::CLI::Inspect.parse_common(["--count", "-f", "text"]), io)
      io.to_s.should eq("2\n")
    end
  end
end

describe Noir::CLI::TraceCommand do
  it "reads the target as one quoted argument, two arguments, or a bare path" do
    target, rest = Noir::CLI::TraceCommand.parse_target(["post /x", "./app"])
    target.not_nil!.method.should eq("POST")
    target.not_nil!.path.should eq("/x")
    rest.should eq(["./app"])

    target, rest = Noir::CLI::TraceCommand.parse_target(["GET", "/x", "./app"])
    target.not_nil!.method.should eq("GET")
    rest.should eq(["./app"])

    target, rest = Noir::CLI::TraceCommand.parse_target(["/x"])
    target.not_nil!.method.should be_nil
    rest.should be_empty

    Noir::CLI::TraceCommand.parse_target(["./app"])[0].should be_nil
    Noir::CLI::TraceCommand.parse_target(["GET"])[0].should be_nil
  end

  it "is a usage error, not a crash, for a method with no path or an unknown method" do
    Noir::CLI::TraceCommand.parse_target(["GET "])[0].should be_nil
    Noir::CLI::TraceCommand.parse_target(["FOO /x"])[0].should be_nil
    target = Noir::CLI::TraceCommand.parse_target(["  get   /x "])[0].not_nil!
    {target.method, target.path}.should eq({"GET", "/x"})
  end

  it "falls back to a case-insensitive match only for routers that fold case, ranked last" do
    asp = endpoint("GET", "/api/Series/{id}", tech: "cs_aspnet_core_mvc")
    asp_exact = endpoint("GET", "/api/series/{id}", tech: "cs_aspnet_core_mvc")
    asp_lit = endpoint("GET", "/Api/Health", tech: "cs_aspnet_core_mvc")
    rails = endpoint("GET", "/api/Series/{id}", tech: "ruby_rails")
    eps = [asp, rails, asp_exact, asp_lit]
    got = Noir::CLI::Inspect.trace(eps, "GET", "/api/series/42").map { |m| {m.endpoint.url, m.endpoint.details.technology, m.matched_by} }
    got.should eq([{"/api/series/{id}", "cs_aspnet_core_mvc", "pattern"}, {"/api/Series/{id}", "cs_aspnet_core_mvc", "pattern_ci"}])
    Noir::CLI::Inspect.trace(eps, "GET", "/api/health").map(&.matched_by).should eq(["exact_ci"])
    Noir::CLI::Inspect.trace([rails], "GET", "/api/series/42").should be_empty
  end

  it "reads the request the way a router does" do
    eps = [endpoint("GET", "/été/{id}"), endpoint("GET", "/a/b/{id}")]
    trace = ->(req : String) { Noir::CLI::Inspect.trace(eps, "GET", req).map(&.endpoint.url) }
    trace.call("/%C3%A9t%C3%A9/7").should eq(["/été/{id}"])
    trace.call("a//b/7?x=1#f").should eq(["/a/b/{id}"])
    Noir::CLI::Inspect.request_target("/a%2Fb/%7Euser").should eq("/a%2Fb/~user")
    Noir::CLI::Inspect.request_target("cli://tool/run").should eq("cli://tool/run")
    Noir::CLI::Inspect.request_target("/bad%zz").should eq("/bad%zz")
  end
end

describe "query --change and --fail-on-match" do
  it "takes --change as an OR list of added, changed, removed and rejects anything else" do
    parsed = Noir::CLI::QueryCommand.parse_filters(["--change", "added,removed", "--fail-on-match", "./app"])
    parsed.changes.should eq(["added", "removed"])
    parsed.fail_on_match.should be_true
    parsed.rest.should eq(["./app"])
    parsed.errors.should be_empty
    Noir::CLI::QueryCommand.parse_filters(["--change=changed"]).changes.should eq(["changed"])
    Noir::CLI::QueryCommand.parse_filters([] of String).fail_on_match.should be_false
    Noir::CLI::QueryCommand.parse_filters(["--change", "added,bogus"]).errors.should eq(["unknown --change bogus. Valid: added, changed, removed"])
    Noir::CLI::QueryCommand.parse_filters(["--change"]).errors.should eq(["--change requires a value"])
  end

  it "exits 3 on a match and 0 on none under --fail-on-match, grep's codes otherwise" do
    gate = ->(status : Int32, fail_on_match : Bool) { Noir::CLI::QueryCommand.exit_code(status, fail_on_match, status == 0 ? 2 : 0) }
    gate.call(Noir::CLI::Inspect::EXIT_MATCH, true).should eq(Noir::DiffGate::EXIT_CODE)
    gate.call(Noir::CLI::Inspect::EXIT_NO_MATCH, true).should eq(0)
    gate.call(Noir::CLI::Inspect::EXIT_MATCH, false).should eq(0)
    gate.call(Noir::CLI::Inspect::EXIT_NO_MATCH, false).should eq(1)
  end
end

describe Noir::CLI::ReachCommand do
  it "splits a trailing :line only when it is a number" do
    Noir::CLI::ReachCommand.parse_target("src/a.go:42").should eq({"src/a.go", 42})
    Noir::CLI::ReachCommand.parse_target("src/a.go").should eq({"src/a.go", nil})
    Noir::CLI::ReachCommand.parse_target("C:/x/a.go").should eq({"C:/x/a.go", nil})
    Noir::CLI::ReachCommand.parse_target("src/a.go:2147483647").should eq({"src/a.go", Int32::MAX})
  end

  it "rejects zero and out-of-range line numbers with a usage error" do
    %w[0 2147483648 999999999999999999999].each do |line|
      expect_raises(ArgumentError, "line must be between 1 and #{Int32::MAX}") do
        Noir::CLI::ReachCommand.parse_target("src/a.go:#{line}")
      end
    end
  end
end

describe "query verb reliability (#3139)" do
  it "prints the one text line for --full rows, with matched_by" do
    ep = with_context(endpoint("GET", "/u/:id", "a.go", 3), guards: ["RequireAuth"])
    row = Noir::CLI::Inspect::Row.full(ep)
    row.matched_by = "pattern"
    row.to_text.should eq("GET /u/:id  a.go:3  go_gin  matched_by=pattern  guards=RequireAuth")
  end

  it "shows only auth guards on the compact row, as --guard counts them" do
    ep = endpoint("POST", "/2fa", "a.go", 1)
    ctx = AIContext.new
    ctx.push_guard(AIContextEntry.new("rate_limit_guard", "rateLimit"))
    ep.ai_context = ctx
    Noir::CLI::Inspect::Row.compact(ep).guards.should be_empty
  end

  it "names the first declaration outside a copy directory and counts the copies" do
    ep = endpoint("GET", "/api/Users", "app/data/static/codefixes/x_1.ts", 10)
    ep.details.code_paths << PathInfo.new("app/data/static/codefixes/x_2.ts", 10)
    ep.details.code_paths << PathInfo.new("app/server.ts", 391)
    row = Noir::CLI::Inspect::Row.compact(ep)
    {row.path, row.line, row.declarations}.should eq({"app/server.ts", 391, 3})
    # Django lists the declaring app config first and its include chain after.
    chain = endpoint("GET", "/basket/saved/", "src/oscar/apps/basket/apps.py")
    chain.details.code_paths << PathInfo.new("src/oscar/config.py")
    chain.details.code_paths << PathInfo.new("sandbox/urls.py")
    Noir::CLI::Inspect::Row.compact(chain).path.should eq("src/oscar/apps/basket/apps.py")
    Noir::CLI::Inspect::Row.compact(endpoint("GET", "/one", "a.go", 1)).declarations.should be_nil
  end

  it "globs across / and treats {id} as literal; a relative path glob matches from any /" do
    g = ->(p : String, v : String) { Noir::CLI::Inspect.glob_or_substring?(p, v) }
    g.call("*users*", "/accounts/users/").should be_true
    g.call("/owners/{ownerId}/*", "/owners/{ownerId}/pets/new").should be_true
    g.call("/owners/{ownerId}/*", "/owners/find").should be_false
    g.call("/api/v?", "/api/v1").should be_true
    g.call("users", "/api/users").should be_true # substring
    g.call("[", "/x[").should be_true            # unbalanced class: literal
    pg = ->(p : String, v : String) { Noir::CLI::Inspect.path_glob?(p, v) }
    pg.call("routes/*", "corpus/app/routes/login.ts").should be_true
    pg.call("routes/*.go", "corpus/app/routes/login.ts").should be_false
    pg.call("/corpus/*", "corpus/app/x.go").should be_false
  end

  it "traces HEAD to the GET route" do
    get = endpoint("GET", "/owners", "server.go", 1, tech: "go_http")
    Noir::CLI::Inspect.trace([get], "HEAD", "/owners").map(&.matched_by).should eq(["exact"])
    Noir::CLI::Inspect.trace([get], "POST", "/owners").should be_empty
  end

  it "requires an explicit HEAD registration in Gin and FastAPI" do
    ["go_gin", "python_fastapi"].each do |technology|
      get_only = endpoint("GET", "/get-only", tech: technology)
      get = endpoint("GET", "/explicit-head", tech: technology)
      head = endpoint("HEAD", "/explicit-head", tech: technology)
      routes = [get_only, get, head]
      Noir::CLI::Inspect.trace(routes, "GET", "/get-only").map(&.endpoint).should eq([get_only])
      Noir::CLI::Inspect.trace(routes, "HEAD", "/get-only").should be_empty
      Noir::CLI::Inspect.trace(routes, "HEAD", "/explicit-head").map(&.endpoint).should eq([head])
    end
  end

  it "ranks explicit HEAD before GET fallback and ANY for equally specific routes" do
    {"/item" => "/item", "/items/{id}" => "/items/1", "/Status" => "/status"}.each do |route, path|
      routes = ["GET", "ANY", "HEAD"].map { |method| endpoint(method, route, tech: "js_express") }
      Noir::CLI::Inspect.trace(routes, "HEAD", path).map(&.endpoint.method).should eq(["HEAD", "GET", "ANY"]), path
    end
  end

  it "does not count an HTTP ANY route as a match for a messaging verb" do
    routes = [endpoint("ANY", "/feed"), endpoint("SUBSCRIBE", "/feed")]
    Noir::CLI::Inspect.trace(routes, "SUBSCRIBE", "/feed").map(&.endpoint.method).should eq(["SUBSCRIBE"])
    Noir::CLI::Inspect.trace(routes, "CONNECT", "/feed").map(&.endpoint.method).should eq(["ANY"])
    Noir::CLI::Inspect.trace(routes, "ANY", "/feed").map(&.endpoint.method).should eq(["ANY"])
  end

  it "requires one parameter to satisfy --param and --param-type together" do
    ep = endpoint("PATCH", "/users/{user_id}", "u.py", 1)
    ep.push_param(Param.new("user_id", "", "path"))
    ep.push_param(Param.new("email", "", "json"))
    both = Noir::CLI::QueryCommand.parse_filters(["--param", "email", "--param-type", "path"]).filters
    Noir::CLI::Inspect.query([ep], both, false).should be_empty
    same = Noir::CLI::QueryCommand.parse_filters(["--param", "email", "--param-type", "json"]).filters
    Noir::CLI::Inspect.query([ep], same, false).size.should eq(1)
  end

  it "matches header parameter names case-insensitively" do
    ep = endpoint("GET", "/items")
    ep.push_param(Param.new("Authorization", "", "header"))
    ep.push_param(Param.new("userId", "", "query"))

    lower_header = Noir::CLI::QueryCommand.parse_filters(["--param", "authorization"]).filters
    Noir::CLI::Inspect.query([ep], lower_header, false).map(&.url).should eq(["/items"])
    Noir::CLI::Inspect.filter_warnings([ep], lower_header).should be_empty

    wrong_case_query = Noir::CLI::QueryCommand.parse_filters(["--param", "userid"]).filters
    Noir::CLI::Inspect.query([ep], wrong_case_query, false).should be_empty
  end

  it "warns for every filter value nobody carries, and explains restating signals" do
    ep = with_context(endpoint("GET", "/x", "a.go", 1), sinks: ["sql"])
    ep.add_tag(Tag.new("auth", "", "hunt"))
    f = Noir::CLI::QueryCommand.parse_filters(["--tag", "nope", "--method", "PUT", "--signal", "route_definition"]).filters
    Noir::CLI::Inspect.filter_warnings([ep], f).should eq([
      "no endpoint carries method PUT; in this report: GET",
      "no endpoint carries tag nope; in this report: auth",
      "signal route_definition restates the row's method, url or tech and does not filter",
    ])
  end

  it "rejects an empty filter value and accepts --validator" do
    Noir::CLI::QueryCommand.parse_filters(["--sink", ""]).errors.should eq(["--sink requires a value"])
    Noir::CLI::QueryCommand.parse_filters(["--validator", "any"]).filters.validators.should eq(["any"])
  end

  it "names unknown scan flags before scanning" do
    Noir::CLI::Inspect.unknown_flags(["-b", "x", "--exclude-path", "y", "--bogus", "--no-gaurd=1"]).should eq(["--bogus", "--no-gaurd=1"])
    # A scan flag's value is not a flag, even when it starts with a dash.
    Noir::CLI::Inspect.unknown_flags(["--exclude-path", "-vendor", "--exclude-path=-x", "-y"]).should eq(["-y"])
    # `--ai-context` takes its choice only after `=`.
    Noir::CLI::Inspect.unknown_flags(["--ai-context", "--bogus"]).should eq(["--bogus"])
  end

  it "names an unknown flag as the verb's own and points at the verb's help" do
    flags = Noir::CLI::QueryCommand::FLAGS
    Noir::CLI::Inspect.unknown_flag_message("query", ["--no-gaurd"], flags, scanning: true).should eq(
      "--no-gaurd is not a query filter or a scan flag (did you mean --no-guard?). " \
      "Run `noir query --help` for the query filters, or `noir scan --help` for the scan flags it accepts.")
    Noir::CLI::Inspect.unknown_flag_message("query", ["--methods", "--no-gaurd=1"], flags, scanning: false).should eq(
      "--methods, --no-gaurd are not query filters (did you mean --method for --methods, --no-guard for --no-gaurd?). " \
      "Run `noir query --help`.")
    Noir::CLI::Inspect.unknown_flag_message("query", ["--methods", "--no-gaurd"], flags, scanning: true).should start_with(
      "--methods, --no-gaurd are not query filters or scan flags (did you mean")
    # With --from no scan flag applies, so none is offered as a guess.
    Noir::CLI::Inspect.unknown_flag_message("trace", ["--excludepath"], [] of String, scanning: false).should eq(
      "--excludepath is not a trace flag. Run `noir trace --help`.")
    Noir::CLI::Inspect.unknown_flag_message("reach", ["--excludepath"], [] of String, scanning: true).should contain(
      "(did you mean --exclude-path?)")
  end

  it "keeps the file on via entries outside the row's file and drops duplicates" do
    ep = endpoint("GET", "/", "apps/a/main.go", 5)
    ep.details.code_paths << PathInfo.new("apps/b/main.go", 9)
    ep.details.code_paths << PathInfo.new("apps/b/main.go", 9)
    ep.push_callee(Callee.new("render", "apps/b/main.go", 12))
    rows = Noir::CLI::Inspect.reach([ep], "main.go", nil, false)
    rows.size.should eq(1)
    rows[0].via.map(&.to_text).should eq(["route@5", "route@apps/b/main.go:9", "callee:render@apps/b/main.go:12"])
    JSON.parse(rows[0].via[0].to_json)["path"]?.should be_nil
  end
end

describe "query --project" do
  mono = ->(url : String, project : String, path : String) do
    details = Details.new(PathInfo.new(path, 1))
    details.technology = "python_flask"
    details.project = project
    Endpoint.new(url, "POST", details)
  end
  orders = mono.call("/items", "services/orders", "mono/services/orders/app.py")
  orders_v2 = mono.call("/items", "services/orders-v2", "mono/services/orders-v2/app.py")
  users = mono.call("/items", "services/users", "mono/services/users/app.py")
  loose = endpoint("GET", "/health", "mono/health.py", 1)
  endpoints = [orders, orders_v2, users, loose]

  it "matches the project exactly, so a longer sibling name does not match" do
    f = Noir::CLI::QueryCommand.parse_filters(["--project", "services/orders"]).filters
    Noir::CLI::Inspect.query(endpoints, f, false).map(&.project).should eq(["services/orders"])
    f = Noir::CLI::QueryCommand.parse_filters(["--project", "services/orders/"]).filters
    Noir::CLI::Inspect.query(endpoints, f, false).size.should eq(1)
  end

  it "ORs a comma list, accepts a glob, and never matches an endpoint with no project" do
    f = Noir::CLI::QueryCommand.parse_filters(["--project", "services/orders,services/users"]).filters
    Noir::CLI::Inspect.query(endpoints, f, false).map(&.project).should eq(["services/orders", "services/users"])
    f = Noir::CLI::QueryCommand.parse_filters(["--project", "services/*"]).filters
    Noir::CLI::Inspect.query(endpoints, f, false).size.should eq(3)
    f = Noir::CLI::QueryCommand.parse_filters(["--project", "*"]).filters
    Noir::CLI::Inspect.query(endpoints, f, false).map(&.url).should_not contain("/health")
  end

  it "ANDs with the other filters" do
    f = Noir::CLI::QueryCommand.parse_filters(["--project", "services/users", "--url", "/items"]).filters
    Noir::CLI::Inspect.query(endpoints, f, false).map(&.project).should eq(["services/users"])
    f = Noir::CLI::QueryCommand.parse_filters(["--project", "services/users", "--url", "/health"]).filters
    Noir::CLI::Inspect.query(endpoints, f, false).should be_empty
  end

  it "warns about a project no endpoint carries, naming the ones the report has" do
    f = Noir::CLI::QueryCommand.parse_filters(["--project", "services/billing"]).filters
    Noir::CLI::Inspect.filter_warnings(endpoints, f).should eq(["no endpoint carries project services/billing; in this report: services/orders, services/orders-v2, services/users"])
  end

  it "shows the project on the compact row only when there is one" do
    Noir::CLI::Inspect::Row.compact(orders).project.should eq("services/orders")
    JSON.parse(Noir::CLI::Inspect::Row.compact(orders).to_json)["project"].should eq("services/orders")
    JSON.parse(Noir::CLI::Inspect::Row.compact(loose).to_json).as_h.has_key?("project").should be_false
  end
end

describe "query --seen-in / --not-seen-in (#3565)" do
  merged = ->(method : String, url : String, technologies : Array(String)) do
    ep = endpoint(method, url, tech: technologies.first)
    details = ep.details
    details.technologies = technologies
    ep.details = details
    ep
  end
  documented = merged.call("GET", "/orders/{id}", ["go_gin", "oas3"])
  routed = merged.call("GET", "/orders", ["go_gin", "nginx"])
  internal = endpoint("GET", "/debug")
  zombie = endpoint("DELETE", "/orders/{id}", tech: "oas3")
  captured = endpoint("GET", "/login", tech: "har")
  unknown = Endpoint.new("/legacy", "GET") # a report row with no technology
  endpoints = [documented, routed, internal, zombie, captured, unknown]

  query = ->(argv : Array(String)) do
    parsed = Noir::CLI::QueryCommand.parse_filters(argv)
    parsed.errors.should be_empty
    Noir::CLI::Inspect.query(endpoints, parsed.filters, false, parsed.excludes).map { |row| "#{row.method} #{row.url}" }
  end

  it "maps each technology to its view, unknown names to code" do
    {"go_gin" => "code", "strapi" => "code", "file_url" => "code", "oas3" => "spec",
     "nginx" => "gateway", "k8s_ingress" => "gateway", "har" => "traffic", "postman" => "traffic"}.each do |tech, view|
      NoirTechs.view(tech).should eq(view), tech
    end
    Noir::CLI::Inspect.views(documented).should eq(["code", "spec"])
    Noir::CLI::Inspect.views(unknown).should be_empty
  end

  it "ORs a comma list and ANDs a repeated --seen-in" do
    query.call(["--seen-in", "spec,gateway"]).should eq(["GET /orders/{id}", "GET /orders", "DELETE /orders/{id}"])
    query.call(["--seen-in", "code", "--seen-in", "gateway"]).should eq(["GET /orders"])
    query.call(["--seen-in=code", "--seen-in=spec,gateway", "--seen-in", "gateway"]).should eq(["GET /orders"])
  end

  it "keeps what no listed view reported, and claims nothing about a row with no technology" do
    query.call(["--not-seen-in", "spec"]).should eq(["GET /orders", "GET /debug", "GET /login"])
    query.call(["--seen-in", "code", "--not-seen-in", "spec"]).should eq(["GET /orders", "GET /debug"])
    query.call(["--seen-in", "spec", "--not-seen-in", "code"]).should eq(["DELETE /orders/{id}"])
    query.call(["--not-seen-in", "code,spec,gateway"]).should eq(["GET /login"])
    query.call(["--seen-in", "code", "--method", "GET", "--url", "/orders*"]).should eq(["GET /orders/{id}", "GET /orders"])
  end

  it "rejects an unknown or empty view, naming the valid ones, and is no --exclude key" do
    Noir::CLI::QueryCommand.parse_filters(["--seen-in", "code,api"]).errors
      .should eq(["unknown view api for --seen-in. Valid: code, spec, gateway, traffic"])
    Noir::CLI::QueryCommand.parse_filters(["--not-seen-in", "Spec"]).errors
      .should eq(["unknown view Spec for --not-seen-in. Valid: code, spec, gateway, traffic"])
    Noir::CLI::QueryCommand.parse_filters(["--seen-in", ","]).errors.should eq(["--seen-in requires a value"])
    Noir::CLI::QueryCommand.parse_filters(["--exclude", "seen-in=code"]).errors.first.should start_with("--exclude expects")
  end

  it "warns when no endpoint was reported by a named view" do
    f = Noir::CLI::QueryCommand.parse_filters(["--seen-in", "code", "--not-seen-in", "spec"]).filters
    Noir::CLI::Inspect.filter_warnings([internal, routed], f).should eq(["no endpoint carries view spec; in this report: code, gateway"])
    Noir::CLI::Inspect.filter_warnings(endpoints, f).should be_empty
  end

  it "notes the exact-match limit only when gateway is joined with another view" do
    note = Noir::CLI::Inspect::GATEWAY_JOIN_NOTE
    {
      ["--seen-in", "code", "--not-seen-in", "gateway"]      => true,
      ["--seen-in", "code", "--seen-in", "gateway"]          => true,
      ["--seen-in", "gateway", "--not-seen-in", "code"]      => true,
      ["--seen-in", "spec", "--seen-in", "code,gateway"]     => true,
      ["--seen-in", "gateway"]                               => false,
      ["--seen-in", "code,gateway"]                          => false,
      ["--not-seen-in", "gateway"]                           => false,
      ["--seen-in", "code", "--not-seen-in", "spec,traffic"] => false,
      ["--seen-in", "code", "--seen-in", "traffic"]          => false,
    }.each do |argv, fires|
      f = Noir::CLI::QueryCommand.parse_filters(argv).filters
      Noir::CLI::Inspect.filter_warnings(endpoints, f).includes?(note).should eq(fires), argv.join(" ")
    end
  end
end

describe "query --behind-gateway / --not-behind-gateway (#3565)" do
  rule = ->(method : String, url : String, tech : String, tags : Hash(String, String), line : Int32) do
    ep = endpoint(method, url, path: "deploy/gw.conf", line: line, tech: tech)
    tags.each { |name, value| ep.add_tag(Tag.new(name, value, "#{tech}_analyzer")) }
    ep
  end
  api = rule.call("ANY", "/api/", "nginx", {"nginx-path-type" => "prefix"}, 10)
  api_v1 = rule.call("ANY", "/api/v1", "k8s_ingress", {"ingress-path-type" => "prefix", "ingress-source" => "rule"}, 20)
  health = rule.call("ANY", "/health", "haproxy", {"haproxy-path-type" => "exact"}, 30)
  regex = rule.call("ANY", "^/admin/.*", "nginx", {"nginx-path-type" => "regex"}, 40)
  regex.kind = "regex"
  rewrite = rule.call("ANY", "/internal", "k8s_ingress", {"ingress-path-type" => "prefix", "ingress-source" => "rewrite"}, 50)
  post_only = rule.call("POST", "/upload", "kong", {"kong-path-type" => "prefix"}, 60)
  root = rule.call("ANY", "/", "nginx", {"nginx-path-type" => "prefix"}, 70)
  rules = [api, api_v1, health, regex, rewrite, post_only, root]
  code = {
    "GET /api/"              => endpoint("GET", "/api/"),
    "GET /api"               => endpoint("GET", "/api"),
    "GET /api/users"         => endpoint("GET", "/api/users"),
    "GET /api/v1/orders/:id" => endpoint("GET", "/api/v1/orders/:id"),
    "GET /apix"              => endpoint("GET", "/apix"),
    "GET /health"            => endpoint("GET", "/health"),
    "GET /health/deep"       => endpoint("GET", "/health/deep"),
    "GET /admin/users"       => endpoint("GET", "/admin/users"),
    "GET /internal/x"        => endpoint("GET", "/internal/x"),
    "POST /upload/file"      => endpoint("POST", "/upload/file"),
    "PUT /upload/file"       => endpoint("PUT", "/upload/file"),
  }
  endpoints = rules + code.values

  query = ->(argv : Array(String)) do
    parsed = Noir::CLI::QueryCommand.parse_filters(argv)
    parsed.errors.should be_empty
    Noir::CLI::Inspect.query(endpoints, parsed.filters, false, parsed.excludes)
  end
  names = ->(rows : Array(Noir::CLI::Inspect::Row)) { rows.map { |row| "#{row.method} #{row.url}" } }

  it "reads each analyzer's match type into exact, prefix, or nothing" do
    {api => "prefix", api_v1 => "prefix", health => "exact", regex => nil, rewrite => nil, root => "prefix"}.each do |ep, type|
      Noir::CLI::Inspect.gateway_rule_type(ep).should eq(type), ep.url
    end
    {
      {"/api/{proxy+}", "serverless_framework"} => "prefix", {"/orders/**", "spring_cloud_gateway"} => "prefix",
      {"/orders/*", "spring_cloud_gateway"} => nil, {"/api/*", "yarp"} => "prefix", {"/api*", "cloudflare_wrangler"} => "prefix",
      {"/users", "krakend"} => "exact", {"/x", "envoy"} => nil, {"/x/*", "netlify"} => nil, {"/x", "go_gin"} => nil,
    }.each do |(url, tech), type|
      Noir::CLI::Inspect.gateway_rule_type(endpoint("ANY", url, tech: tech)).should eq(type), "#{tech} #{url}"
    end
    redirect = endpoint("ANY", "/old/*", tech: "caddy")
    redirect.add_tag(Tag.new("caddy-source", "redir", "caddy_analyzer"))
    Noir::CLI::Inspect.gateway_rule_type(redirect).should be_nil
  end

  it "covers a prefix at a segment boundary, an exact path, and ignores regex and rewrite rows" do
    names.call(query.call(["--seen-in", "code", "--behind-gateway"])).should eq([
      "GET /api/", "GET /api/users", "GET /api/v1/orders/:id", "GET /health", "POST /upload/file",
    ])
    names.call(query.call(["--seen-in", "code", "--not-behind-gateway"])).should eq([
      "GET /api", "GET /apix", "GET /health/deep", "GET /admin/users", "GET /internal/x", "PUT /upload/file",
    ])
  end

  it "uses string prefixes for nginx, HAProxy and Istio, and full paths for exact rules" do
    gateway = [
      rule.call("ANY", "/users", "nginx", {"nginx-path-type" => "prefix-stop"}, 81),
      rule.call("ANY", "/assets", "haproxy", {"haproxy-path-type" => "prefix"}, 82),
      rule.call("ANY", "/cart", "istio_virtualservice", {"virtualservice-path-type" => "prefix"}, 83),
      rule.call("ANY", "/orders", "k8s_ingress", {"ingress-path-type" => "prefix"}, 84),
      rule.call("ANY", "/users", "nginx", {"nginx-path-type" => "exact"}, 85),
      rule.call("ANY", "/health/", "nginx", {"nginx-path-type" => "exact"}, 86),
    ]
    routes = %w[/users /users-v2 /assets.json /cart-v2 /orders/ /orders-v2 /health /health/].map { |url| endpoint("GET", url) }
    f = Noir::CLI::QueryCommand.parse_filters(%w[--seen-in code --behind-gateway]).filters
    rows = Noir::CLI::Inspect.query(gateway + routes, f, false)
    rows.map(&.url).should eq(%w[/users /users-v2 /assets.json /cart-v2 /orders/ /health/])
    rows.first.via.map(&.to_text).should eq(["gateway_exact:/users@deploy/gw.conf:85"])
  end

  it "skips outbound clients and non-HTTP entry points in both gateway filters" do
    client = endpoint("GET", "/api/client")
    client.internal = true
    cli = endpoint("CLI", "cli://app/health", tech: "python_cli")
    cli.protocol = "cli"
    f = Noir::CLI::QueryCommand.parse_filters(%w[--seen-in code --behind-gateway]).filters
    Noir::CLI::Inspect.query([api, client, cli], f, false).should be_empty
    Noir::CLI::Inspect.query([api, client, cli], f.copy_with(behind_gateway: false), false).should be_empty
  end

  it "never returns a gateway's own row under --not-behind-gateway" do
    names.call(query.call(["--not-behind-gateway"])).should eq(names.call(query.call(["--seen-in", "code", "--not-behind-gateway"])))
    query.call(["--behind-gateway", "--not-seen-in", "code"]).size.should eq(rules.size)
  end

  it "names the longest covering rule on the row, and nothing without the flag" do
    rows = query.call(["--seen-in", "code", "--behind-gateway", "--url", "/api/v1/orders/:id"])
    rows.first.via.map(&.to_text).should eq(["gateway_prefix:/api/v1@deploy/gw.conf:20"])
    JSON.parse(rows.first.to_json)["via"][0]["kind"].should eq("gateway_prefix")
    rows.first.to_text.should contain("via=gateway_prefix:/api/v1@deploy/gw.conf:20")
    query.call(["--url", "/api/v1/orders/:id", "--seen-in", "code"]).first.via.should be_empty
    full = Noir::CLI::Inspect.query(endpoints, Noir::CLI::QueryCommand.parse_filters(["--behind-gateway", "--url", "/health"]).filters, true)
    JSON.parse(full.last.to_json)["via"][0]["name"].should eq("/health")
  end

  it "does not count a catch-all `/` rule, and says how many routes only it covers" do
    f = Noir::CLI::QueryCommand.parse_filters(["--seen-in", "code", "--behind-gateway"]).filters
    Noir::CLI::Inspect.filter_warnings(endpoints, f).should eq([
      "6 routes are under only a catch-all `/` gateway rule and not counted as behind a gateway: deploy/gw.conf:70",
    ])
    Noir::CLI::Inspect.filter_warnings(rules[0..-2] + code.values, f).should be_empty
  end

  it "treats a folded Ingress rule as any-method and keeps an exact merge behind" do
    folded = merged_endpoint("GET", "/shop", ["js_express", "k8s_ingress"])
    folded.add_tag(Tag.new("ingress-path-type", "prefix", "k8s_ingress_analyzer"))
    under = endpoint("DELETE", "/shop/cart")
    rows = Noir::CLI::Inspect.query([folded, under], Noir::CLI::QueryCommand.parse_filters(["--behind-gateway"]).filters, false)
    names.call(rows).should eq(["GET /shop", "DELETE /shop/cart"])
  end

  it "does not count a catch-all merged into the code route at `/`" do
    home = merged_endpoint("GET", "/", ["go_http", "kong"])
    home.add_tag(Tag.new("kong-path-type", "prefix", "kong_analyzer"))
    f = Noir::CLI::QueryCommand.parse_filters(["--not-behind-gateway"]).filters
    names.call(Noir::CLI::Inspect.query([home], f, false)).should eq(["GET /"])
    Noir::CLI::Inspect.filter_warnings([home], f).first.should start_with("1 route is under only a catch-all")
  end

  it "keeps a Caddy redirect merged into code out of gateway coverage" do
    redirect = merged_endpoint("ANY", "/legacy", ["js_express", "caddy"])
    redirect.add_tag(Tag.new("caddy-source", "redir", "caddy_analyzer"))
    f = Noir::CLI::QueryCommand.parse_filters(["--not-behind-gateway"]).filters
    names.call(Noir::CLI::Inspect.query([redirect], f, false)).should eq(["ANY /legacy"])
  end

  it "applies the HAProxy case flag only to the match type that declared it" do
    asset = rule.call("ANY", "/assets/", "haproxy", {"haproxy-path-type" => "prefix", "haproxy-ignore-case" => "prefix"}, 81)
    mixed = rule.call("ANY", "/Mixed", "haproxy", {"haproxy-path-type" => "prefix", "haproxy-ignore-case" => "exact"}, 82)
    paths = %w[/ASSETS/logo /ASSETS /MIXED /Mixed/child /MIXED/child /health /HEALTH]
    routes = paths.map { |path| endpoint("GET", path) }
    f = Noir::CLI::QueryCommand.parse_filters(%w[--behind-gateway --seen-in code]).filters
    Noir::CLI::Inspect.query([asset, mixed, health] + routes, f, false).map(&.url).should eq(%w[/ASSETS/logo /MIXED /Mixed/child /health])
  end

  it "reads the rules from the whole scope, not only the rows queried (a diff)" do
    f = Noir::CLI::Inspect.with_gateway_rules(Noir::CLI::QueryCommand.parse_filters(["--behind-gateway"]).filters, endpoints)
    names.call(Noir::CLI::Inspect.query([code["GET /api/users"]], f, false)).should eq(["GET /api/users"])
    names.call(Noir::CLI::Inspect.query([code["GET /api/users"]], Noir::CLI::QueryCommand.parse_filters(["--behind-gateway"]).filters, false)).should be_empty
  end

  it "rejects both flags together and as an --exclude key, and warns on a scan with no gateway" do
    Noir::CLI::QueryCommand.parse_filters(["--behind-gateway", "--not-behind-gateway"]).errors
      .should eq(["--behind-gateway and --not-behind-gateway are exclusive"])
    Noir::CLI::QueryCommand.parse_filters(["--exclude", "behind-gateway=true"]).errors
      .should eq(["--exclude behind-gateway: use --behind-gateway or --not-behind-gateway"])
    Noir::CLI::QueryCommand.parse_filters(["--not-behind-gateway"]).filters.behind_gateway.should be_false
    f = Noir::CLI::QueryCommand.parse_filters(["--not-behind-gateway"]).filters
    Noir::CLI::Inspect.filter_warnings(code.values, f).should eq(["no endpoint carries view gateway; in this report: code"])
  end

  it "points the gateway join note at the new flags and lists them in help" do
    Noir::CLI::Inspect::GATEWAY_JOIN_NOTE.should contain("--behind-gateway")
    io = IO::Memory.new
    Noir::CLI::QueryCommand.print_help(io)
    io.to_s.should contain("--behind-gateway / --not-behind-gateway")
  end
end

describe "query --resolution (#3567)" do
  marked = endpoint("GET", "/status", path: "api.gen.go", line: 44, tech: "go_chi")
  marked.resolution = {"prefix" => Endpoint::RESOLUTION_UNRESOLVED}
  plain = endpoint("GET", "/health", path: "routes.go", line: 9, tech: "go_chi")
  heuristic = endpoint("GET", "/guess", path: "routes.go", line: 12, tech: "go_gin")
  heuristic.resolution = {"handler" => Endpoint::RESOLUTION_HEURISTIC}
  endpoints = [marked, plain, heuristic]
  query = ->(argv : Array(String), full : Bool) do
    parsed = Noir::CLI::QueryCommand.parse_filters(argv)
    parsed.errors.should be_empty
    Noir::CLI::Inspect.query(endpoints, parsed.filters, full, parsed.excludes)
  end

  it "keeps the endpoints with a claim marked one of the values, and drops them under --exclude" do
    query.call(["--resolution", "heuristic"], false).map(&.url).should eq(["/guess"])
    query.call(["--exclude", "resolution=heuristic"], false).map(&.url).should eq(["/status", "/health"])
    query.call(["--resolution", "unresolved"], false).map(&.url).should eq(["/status"])
    query.call(["--resolution", "heuristic,unresolved"], false).map(&.url).should eq(["/status", "/guess"])
    query.call(["--exclude", "resolution=unresolved"], false).map(&.url).should eq(["/health", "/guess"])
  end

  it "shows the map in the compact, full and text rows, and nothing without one" do
    rows = query.call([] of String, false)
    JSON.parse(rows[0].to_json)["resolution"].should eq(JSON.parse(%({"prefix":"unresolved"})))
    JSON.parse(rows[1].to_json).as_h.has_key?("resolution").should be_false
    rows[0].to_text.should contain("resolution=prefix:unresolved")
    rows[1].to_text.should_not contain("resolution")
    JSON.parse(rows[2].to_json)["resolution"]["handler"].should eq("heuristic")
    rows[2].to_text.should contain("resolution=handler:heuristic")
    full = query.call([] of String, true)
    JSON.parse(full[0].to_json)["endpoint"]["resolution"]["prefix"].should eq("unresolved")
    full[0].to_text.should contain("resolution=prefix:unresolved")
    JSON.parse(full[2].to_json)["endpoint"]["resolution"]["handler"].should eq("heuristic")
    full[2].to_text.should contain("resolution=handler:heuristic")
  end

  it "rejects a value outside the vocabulary and warns on one no endpoint carries" do
    Noir::CLI::QueryCommand.parse_filters(["--resolution", "resolved"]).errors
      .should eq(["unknown --resolution resolved. Valid: heuristic, unresolved"])
    Noir::CLI::QueryCommand.parse_filters(["--exclude", "resolution=guess"]).errors
      .should eq(["unknown --resolution guess. Valid: heuristic, unresolved"])
    f = Noir::CLI::QueryCommand.parse_filters(["--resolution", "heuristic"]).filters
    Noir::CLI::Inspect.filter_warnings([marked, plain], f).should eq(["no endpoint carries resolution heuristic; in this report: unresolved"])
    Noir::CLI::Inspect.filter_warnings(endpoints, f).should be_empty
    io = IO::Memory.new
    Noir::CLI::QueryCommand.print_help(io)
    io.to_s.should contain("--resolution <r,...>")
  end
end

private def merged_endpoint(method : String, url : String, technologies : Array(String)) : Endpoint
  ep = endpoint(method, url, tech: technologies.first)
  details = ep.details
  details.technologies = technologies
  ep.details = details
  ep
end

describe "trace and query route matching (#3277)" do
  trace = ->(routes : Array(Endpoint), method : String?, path : String) { Noir::CLI::Inspect.trace(routes, method, path).map { |m| {m.endpoint.url, m.matched_by} } }

  it "lists ANY rows for an HTTP --method, and only ANY rows for --method ANY" do
    routes = [endpoint("ANY", "/api/", tech: "nginx"), endpoint("GET", "/x"), endpoint("CLI", "cli://tool/x", tech: "go_cli")]
    post = Noir::CLI::QueryCommand.parse_filters(["--method", "POST"]).filters
    Noir::CLI::Inspect.query(routes, post, false).map(&.url).should eq(["/api/"])
    Noir::CLI::Inspect.filter_warnings(routes, post).should be_empty
    any = Noir::CLI::QueryCommand.parse_filters(["--method", "ANY"]).filters
    Noir::CLI::Inspect.query(routes, any, false).map(&.url).should eq(["/api/"])
    cli = Noir::CLI::QueryCommand.parse_filters(["--method", "CLI"]).filters
    Noir::CLI::Inspect.query(routes, cli, false).map(&.url).should eq(["cli://tool/x"])
  end

  it "serves a path under a proxy prefix rule, by string for nginx and by segment for Ingress" do
    nginx = endpoint("ANY", "/api/", tech: "nginx")
    nginx.add_tag(Tag.new("nginx-path-type", "prefix", "nginx_analyzer"))
    exact = endpoint("ANY", "/exact", tech: "nginx")
    exact.add_tag(Tag.new("nginx-path-type", "exact", "nginx_analyzer"))
    ingress = endpoint("GET", "/orders", tech: "k8s_ingress")
    ingress.add_tag(Tag.new("ingress-path-type", "prefix", "k8s_ingress_analyzer"))
    code = endpoint("GET", "/api/items/:id", tech: "js_express")
    routes = [nginx, exact, ingress, code]
    trace.call(routes, "GET", "/api/items/1").should eq([{"/api/items/:id", "pattern"}, {"/api/", "prefix"}])
    trace.call(routes, "GET", "/exact/x").should be_empty
    trace.call(routes, "GET", "/orders/7?x=1").should eq([{"/orders", "prefix"}])
    trace.call(routes, "GET", "/ordersx").should be_empty
    miss = Noir::CLI::Inspect.trace(routes, "GET", "/api/itemz/1")
    Noir::CLI::Inspect.wildcard_only_candidates(routes, miss, "/api/itemz/1").map(&.url).should contain("/api/items/:id")
  end

  # The Ingress `Prefix` rule folded into the code routes at `/api/users`
  # keeps its tag, but the handlers serve only their own routes.
  it "does not give a code route the prefix of a proxy rule merged into it" do
    folded = ->(method : String) do
      ep = endpoint(method, "/api/users", tech: "js_express")
      ep.add_tag(Tag.new("ingress-path-type", "prefix", "k8s_ingress_analyzer"))
      details = ep.details
      details.technologies = ["js_express", "k8s_ingress"]
      ep.details = details
      ep
    end
    ingress = endpoint("ANY", "/orders", tech: "k8s_ingress")
    ingress.add_tag(Tag.new("ingress-path-type", "prefix", "k8s_ingress_analyzer"))
    routes = [folded.call("GET"), folded.call("POST"), ingress]
    trace.call(routes, "GET", "/api/users/5").should be_empty
    trace.call(routes, "POST", "/api/users/5").should be_empty
    trace.call(routes, "POST", "/api/users").should eq([{"/api/users", "exact"}])
    trace.call(routes, "POST", "/orders/7").should eq([{"/orders", "prefix"}])
  end

  it "serves a Go ServeMux subtree, but not an exact {$} pattern or a gin route that ends in /" do
    mux = endpoint("GET", "/static/", tech: "go_http")
    mux.add_tag(Tag.new("go-http-path-type", "subtree", "go_http_analyzer"))
    exact = endpoint("GET", "/exact/", tech: "go_http") # `/exact/{$}`
    gin = endpoint("GET", "/assets/", tech: "go_gin")
    trace.call([mux, exact, gin], "GET", "/static/js/app.js").should eq([{"/static/", "prefix"}])
    trace.call([mux, exact, gin], "GET", "/exact/x").should be_empty
    trace.call([mux, exact, gin], "GET", "/assets/app.js").should be_empty
  end

  it "preserves trailing slashes on Gin and FastAPI literal, parameterized, and wildcard routes" do
    {"go_gin" => "/files/*rest", "python_fastapi" => "/files/{*rest}"}.each do |technology, wildcard|
      routes = [
        endpoint("GET", "/items", tech: technology),
        endpoint("GET", "/teams/{id}/", tech: technology),
        endpoint("GET", wildcard, tech: technology),
      ]
      trace.call(routes, "GET", "/items").should eq([{"/items", "exact"}])
      trace.call(routes, "GET", "/items/").should be_empty
      trace.call(routes, "GET", "/teams/7/").should eq([{"/teams/{id}/", "pattern"}])
      trace.call(routes, "GET", "/teams/7").should be_empty
      trace.call(routes, "GET", "/files").should be_empty
      trace.call(routes, "GET", "/files/").should eq([{wildcard, "wildcard"}])
      trace.call(routes, "GET", "/files/file/path").should eq([{wildcard, "wildcard"}])
    end
  end

  it "holds Next.js and axum {*name} to one segment or more, Spring's to zero or more" do
    next_route = endpoint("GET", "/api/auth/{*nextauth}", tech: "js_nextjs")
    axum = endpoint("GET", "/ax/{*key}", tech: "rust_axum")
    spring = endpoint("GET", "/sp/{*rest}", tech: "java_spring")
    routes = [next_route, axum, spring]
    trace.call(routes, "GET", "/api/auth").should be_empty
    trace.call(routes, "GET", "/api/auth/callback/github").should eq([{"/api/auth/{*nextauth}", "wildcard"}])
    trace.call(routes, "GET", "/ax").should be_empty
    trace.call(routes, "GET", "/ax/a").should eq([{"/ax/{*key}", "wildcard"}])
    trace.call(routes, "GET", "/sp").should eq([{"/sp/{*rest}", "wildcard"}])
  end

  it "lets Hono's trailing /* serve the path before it, and holds Express and Fastify to the slash" do
    hono = endpoint("GET", "/static/*", tech: "js_hono")
    express = endpoint("GET", "/files/*", tech: "js_express")
    fastify = endpoint("GET", "/assets/*", tech: "js_fastify")
    routes = [hono, express, fastify]
    trace.call(routes, "GET", "/static").should eq([{"/static/*", "wildcard"}])
    trace.call(routes, "GET", "/static/css/app.css").should eq([{"/static/*", "wildcard"}])
    trace.call(routes, "GET", "/staticx").should be_empty
    trace.call(routes, "GET", "/files").should be_empty
    trace.call(routes, "GET", "/files/a/b").should eq([{"/files/*", "wildcard"}])
    trace.call(routes, "GET", "/assets").should be_empty
  end

  it "reads every catch-all spelling as the rest of the path" do
    routes = [
      endpoint("GET", "/plugins/{name}/assets/{*resource}"),
      endpoint("GET", "/kt/{path...}"),
      endpoint("GET", "/koa/:path*", tech: "js_koa"),
      endpoint("GET", "/py/{*file_path}"),
    ]
    trace.call(routes, "GET", "/plugins/foo/assets/a/b/c.js").should eq([{"/plugins/{name}/assets/{*resource}", "wildcard"}])
    trace.call(routes, "GET", "/kt/a/b/c.txt").should eq([{"/kt/{path...}", "wildcard"}])
    trace.call(routes, "GET", "/py/a/b.txt").should eq([{"/py/{*file_path}", "wildcard"}])
    # `:name*` takes zero segments too.
    trace.call(routes, "GET", "/koa").should eq([{"/koa/:path*", "wildcard"}])
    trace.call(routes, "GET", "/koa/").should eq([{"/koa/:path*", "wildcard"}])
    trace.call(routes, "GET", "/koax").should be_empty
    trace.call([endpoint("GET", "/tree/:path+", tech: "js_koa")], "GET", "/tree").should be_empty
  end

  it "ranks a catch-all with a literal prefix above a bare one" do
    routes = [endpoint("ANY", "/*unmatched_route", tech: "ruby_rails"), endpoint("GET", "/media_proxy/:id/*any", tech: "ruby_rails")]
    trace.call(routes, "GET", "/media_proxy/1/original").map(&.[0]).should eq(["/media_proxy/:id/*any", "/*unmatched_route"])
  end

  it "reads a gRPC custom-method suffix as literal text" do
    routes = [
      endpoint("POST", "/v1/projects/{wildcard}/secrets/{parent}:addVersion"),
      endpoint("POST", "/v1/projects/{wildcard}/secrets/{parent}:destroy"),
      endpoint("GET", "/v1/projects/{wildcard}/versions/{name}"),
      endpoint("GET", "/v1/projects/{wildcard}/versions/{name}:access"),
      endpoint("GET", "/flights/:from-:to"),
    ]
    trace.call(routes, "POST", "/v1/projects/p/secrets/s:destroy").map(&.[0]).should eq(["/v1/projects/{wildcard}/secrets/{parent}:destroy"])
    trace.call(routes, "POST", "/v1/projects/p/secrets/s:anything").should be_empty
    trace.call(routes, "GET", "/v1/projects/p/versions/3:access").map(&.[0]).should eq(["/v1/projects/{wildcard}/versions/{name}:access", "/v1/projects/{wildcard}/versions/{name}"])
    trace.call(routes, "GET", "/flights/icn-sfo").map(&.[0]).should eq(["/flights/:from-:to"])
  end

  it "maps a multi-segment request onto a gRPC {name=**} binding" do
    routes = [
      endpoint("POST", "/v1/{*resource}:setIamPolicy", tech: "grpc"),
      endpoint("POST", "/v1/{*resource}:getIamPolicy", tech: "grpc"),
    ]
    trace.call(routes, "POST", "/v1/projects/p/secrets/s:setIamPolicy").map(&.[0]).should eq(["/v1/{*resource}:setIamPolicy"])
    trace.call(routes, "POST", "/v1/projects/p:getIamPolicy").map(&.[0]).should eq(["/v1/{*resource}:getIamPolicy"])
    # The custom verb is still literal text.
    trace.call(routes, "POST", "/v1/projects/p/secrets/s:anything").should be_empty
    # `**` takes one segment or more.
    trace.call(routes, "POST", "/v1:setIamPolicy").should be_empty
  end

  it "reads Rocket's <name..> as zero or more segments" do
    routes = [
      endpoint("GET", "/static/{*file}", tech: "rust_rocket"),
      endpoint("GET", "/{*p}", tech: "rust_rocket"),
    ]
    trace.call(routes, "GET", "/static/css/app.css").map(&.[0]).should eq(["/static/{*file}", "/{*p}"])
    trace.call(routes, "GET", "/web-vault/app/main.js").map(&.[0]).should eq(["/{*p}"])
    trace.call(routes, "GET", "/static").map(&.[0]).should eq(["/static/{*file}", "/{*p}"])
  end

  it "holds a Play $id<regex> segment to its regex" do
    routes = [
      endpoint("GET", "/api/swiss/$id<\\w{8}>", tech: "scala_play"),
      endpoint("GET", "/assets/_$v<\\w{6}>/*file", tech: "scala_play"),
      endpoint("GET", "/*path", tech: "scala_play"),
    ]
    trace.call(routes, "GET", "/api/swiss/abc").map(&.[0]).should eq(["/*path"])
    trace.call(routes, "GET", "/api/swiss/abcd1234").map(&.[0]).should eq(["/api/swiss/$id<\\w{8}>", "/*path"])
    trace.call(routes, "GET", "/assets/_abc123/js/app.js").map(&.[0]).should eq(["/assets/_$v<\\w{6}>/*file", "/*path"])
  end

  it "addresses a cli:// endpoint by its own URL and keeps it out of HTTP paths" do
    routes = [endpoint("CLI", "cli://shopctl/users", tech: "go_cli"), endpoint("CLI", "cli://other/users", tech: "go_cli")]
    trace.call(routes, nil, "cli://shopctl/users").should eq([{"cli://shopctl/users", "exact"}])
    trace.call(routes, "CLI", "cli://shopctl/users").should eq([{"cli://shopctl/users", "exact"}])
    trace.call(routes, nil, "/users").should be_empty
  end

  it "matches an Express RegExp route written as its pattern" do
    route = endpoint("GET", "/(?:(_\\w+))/(?:(\\d+))", kind: "regex", tech: "js_express")
    trace.call([route], "GET", "/_item/12").should eq([{"/(?:(_\\w+))/(?:(\\d+))", "pattern"}])
  end
end

describe "query guarded rows with heuristic claims (#3567)" do
  it "combines guard presence with inclusion and exclusion of any heuristic claim" do
    matched = endpoint("GET", "/matched")
    matched.resolution = {"guard" => Endpoint::RESOLUTION_HEURISTIC}
    solid = endpoint("GET", "/solid")
    guessed_handler = endpoint("GET", "/handler")
    guessed_handler.resolution = {"handler" => Endpoint::RESOLUTION_HEURISTIC}
    open = endpoint("GET", "/open")
    rows = [matched, solid, guessed_handler, open]
    rows.first(3).each do |row|
      context = AIContext.new
      context.push_guard(AIContextEntry.new("auth_guard", "guard", source: "go_auth"))
      row.ai_context = context
      rows[rows.index!(row)] = row
    end
    include_filter = Noir::CLI::QueryCommand.parse_filters(["--guard", "--resolution", "heuristic"])
    exclude_filter = Noir::CLI::QueryCommand.parse_filters(["--exclude", "resolution=heuristic", "--guard"])
    Noir::CLI::Inspect.query(rows, include_filter.filters, false).map(&.url).should eq(["/matched", "/handler"])
    kept = Noir::CLI::Inspect.query(rows, exclude_filter.filters, false, exclude_filter.excludes)
    kept.map(&.url).should eq(["/solid"])
    row = Noir::CLI::Inspect.query(rows, include_filter.filters, false).first
    JSON.parse(row.to_json)["resolution"]["guard"].should eq("heuristic")
    row.to_text.should contain("resolution=guard:heuristic")
    full = Noir::CLI::Inspect.query(rows, include_filter.filters, true).first
    JSON.parse(full.to_json)["endpoint"]["resolution"]["guard"].should eq("heuristic")
  end
end

describe "query --requires / --reachable-by" do
  clause = ->(atoms : Array(Access::Atom)) { Access::Clause.new(atoms, "@PreAuthorize", "src/A.java", 9) }
  admin_atom = Access::Atom.new(:role, "ADMIN")
  write_atom = Access::Atom.new(:permission, "posts:write")
  admin = endpoint("DELETE", "/admin", "src/A.java", 9)
  admin.add_tag(Tag.new("auth", "d", "spring_auth", requires: [clause.call([admin_atom])]))
  either = endpoint("PUT", "/posts", "src/A.java", 12)
  either.add_tag(Tag.new("auth", "d", "spring_auth", requires: [clause.call([admin_atom, write_atom])]))
  unread = endpoint("GET", "/me", "src/me.ts", 4)
  unread.add_tag(Tag.new("auth", "Protected by AuthGuard", "nestjs_auth", "src/me.ts", 3))
  open = endpoint("GET", "/health", "src/h.ts", 1)
  permit = endpoint("POST", "/login", "src/A.java", 20)
  permit.add_tag(Tag.new("anonymous", "permitAll()", "spring_auth", "src/A.java", 20))
  denied = endpoint("GET", "/off", "src/A.java", 30)
  denied.add_tag(Tag.new("denied", "Denied by @DenyAll", "spring_auth", requires: [clause.call([Access::Atom.new(:deny)])]))
  client = endpoint("GET", "/remote", "src/Client.java", 1)
  client.internal = true
  endpoints = [admin, either, unread, open, permit, denied, client]

  query = ->(argv : Array(String), full : Bool) do
    parsed = Noir::CLI::QueryCommand.parse_filters(argv)
    parsed.errors.should be_empty
    Noir::CLI::Inspect.query(endpoints, parsed.filters, full, parsed.excludes)
  end

  it "keeps the endpoints whose requirement names one of the atoms" do
    {
      ["--requires", "role:ADMIN"]                    => ["/admin", "/posts"],
      ["--requires", "permission:posts:write"]        => ["/posts"],
      ["--requires", "Role:ADMIN,deny"]               => ["/admin", "/posts", "/off"],
      ["--requires", "authenticated"]                 => ["/me"],
      ["--requires", "unresolved"]                    => ["/me"],
      ["--requires", "anonymous"]                     => ["/login"],
      ["--exclude", "requires=role:ADMIN"]            => ["/me", "/health", "/login", "/off", "/remote"],
      ["--requires=role:ADMIN", "--method", "DELETE"] => ["/admin"],
    }.each do |argv, expected|
      query.call(argv, false).map(&.url).should eq(expected), argv.join(" ")
    end
  end

  it "keeps what a principal is not denied, never an outbound client declaration" do
    {
      ["--reachable-by", "anonymous"]                                         => ["/health", "/login"],
      ["--reachable-by", "authenticated"]                                     => ["/me", "/health", "/login"],
      ["--reachable-by", "role:USER"]                                         => ["/me", "/health", "/login"],
      ["--reachable-by", "role:ADMIN"]                                        => ["/admin", "/posts", "/me", "/health", "/login"],
      ["--reachable-by", "permission:posts:write"]                            => ["/posts", "/me", "/health", "/login"],
      ["--reachable-by", "role:ADMIN", "--exclude", "reachable-by=anonymous"] => ["/admin", "/posts", "/me"],
    }.each do |argv, expected|
      query.call(argv, false).map(&.url).should eq(expected), argv.join(" ")
    end
  end

  it "excludes only what the principal certainly reaches, and keeps a multi-line unread guard on one row" do
    opaque = endpoint("GET", "/bean", "src/A.java", 40)
    opaque.add_tag(Tag.new("authz", "Protected by @acl.check", "spring_auth"))
    parsed = Noir::CLI::QueryCommand.parse_filters(["--reachable-by", "role:ADMIN", "--exclude", "reachable-by=anonymous"])
    Noir::CLI::Inspect.query([opaque, open], parsed.filters, false, parsed.excludes).map(&.url).should eq(["/bean"])

    multiline = endpoint("GET", "/multi", "src/A.java", 50)
    multiline.add_tag(Tag.new("auth", "d", "spring_auth", requires: [clause.call([Access::Atom.new(:unresolved, "@a.check() +\n    @b.check()")])]))
    anyone = Noir::CLI::QueryCommand.parse_filters(["--reachable-by", "anonymous"]).filters
    row = Noir::CLI::Inspect.query([multiline], anyone, false)[0]
    row.via.map(&.name).should eq(["@a.check() + @b.check()"])
    row.to_text.lines.size.should eq(1)
  end

  it "names the unread guard on an unknown row in every output mode, and leaves a definite row as it was" do
    rows = query.call(["--reachable-by", "role:USER"], false)
    unknown = Noir::CLI::Inspect::Via.new("access_unknown", "Protected by AuthGuard", 3, "src/me.ts")
    rows.map(&.via).should eq([[unknown], [] of Noir::CLI::Inspect::Via, [] of Noir::CLI::Inspect::Via])
    JSON.parse(rows[0].to_json)["via"].should eq(JSON.parse(%([{"kind":"access_unknown","name":"Protected by AuthGuard","line":3,"path":"src/me.ts"}])))
    rows[0].to_text.should end_with("  via=access_unknown:Protected by AuthGuard@src/me.ts:3")
    plain = query.call([] of String, false)
    rows[1].to_json.should eq(plain[3].to_json)
    rows[1].to_text.should eq(plain[3].to_text)

    full = query.call(["--reachable-by", "role:USER"], true)
    JSON.parse(full[0].to_json)["via"][0]["kind"].should eq("access_unknown")
    full[0].to_text.should end_with("via=access_unknown:Protected by AuthGuard@src/me.ts:3")
    JSON.parse(full[1].to_json).as_h.has_key?("via").should be_false
  end

  it "leaves an unread guard without a description unnamed" do
    bare = endpoint("GET", "/x", "src/x.ts", 1)
    bare.add_tag(Tag.new("authz", "", "hunt"))
    Noir::CLI::Inspect.unknown_access(bare, Access::Atom.new(:authenticated)).map(&.to_text).should eq(["access_unknown"])
  end

  it "rejects a malformed atom, a non-caller principal and more than one principal" do
    {
      ["--requires", "rol:ADMIN"]                           => "--requires rol:ADMIN: unknown kind rol. Valid: role, permission, scope, authenticated, anonymous, deny, unresolved",
      ["--requires", "role"]                                => "--requires role: role needs a value (role:<value>)",
      ["--exclude", "requires=scope:"]                      => "--requires scope:: scope needs a value (scope:<value>)",
      ["--reachable-by", "deny"]                            => "--reachable-by deny: not a caller. Valid: anonymous, authenticated, role:<value>, permission:<value>, scope:<value>",
      ["--reachable-by", "role:A,role:B"]                   => "--reachable-by takes one principal",
      ["--reachable-by", "role:A", "--reachable-by=role:B"] => "--reachable-by takes one principal",
      ["--requires"]                                        => "--requires requires a value",
    }.each do |argv, error|
      Noir::CLI::QueryCommand.parse_filters(argv).errors.should eq([error]), argv.join(" ")
    end
  end

  it "warns on an atom no endpoint names and on a report without guard tags" do
    f = Noir::CLI::QueryCommand.parse_filters(["--requires", "role:admin"]).filters
    Noir::CLI::Inspect.filter_warnings(endpoints, f)
      .should eq(["no endpoint carries access atom role:admin; in this report: anonymous, authenticated, deny, permission:posts:write, role:ADMIN, unresolved"])
    f = Noir::CLI::QueryCommand.parse_filters(["--reachable-by", "anonymous"]).filters
    Noir::CLI::Inspect.filter_warnings(endpoints, f).should be_empty
    Noir::CLI::Inspect.filter_warnings([open, client], f)
      .should eq(["no endpoint carries a guard tag, so every route reads as open; a report made without `-T` or `--ai-context` has none"])
  end
end

describe "structured route filters" do
  it "keeps query's method, comma, path, view and technology semantics" do
    merged = endpoint("GET", "/public/a,b", "app/routes/books.rb")
    merged.details.technologies.concat(%w[ruby_grape oas3])
    rows = [merged, endpoint("ANY", "/public/a,b", "routes/books.rb", tech: "grpc"),
            endpoint("GET", "/public/a,b", tech: ""), endpoint("PUT", "/public/a,b")]
    filters = Noir::CLI::Inspect::Filters.routes(methods: %w[get POST], url: "/public/a,b",
      path: "routes/*.rb", techs: %w[oas3 grpc], seen_in: [%w[spec traffic]])
    cli = Noir::CLI::QueryCommand.parse_filters(["--method", "get,POST", "--url", "/public/a,b", "--path", "routes/*.rb", "--tech", "oas3,grpc", "--seen-in", "spec,traffic"])
    cli.errors.should be_empty
    rows.select { |row| filters.matches?(row) }.should eq(rows.first(2))
    rows.map { |row| filters.matches?(row) }.should eq(rows.map { |row| cli.filters.matches?(row) })
    filters.copy_with(techs: %w[oas3]).matches?(rows[1]).should be_false
  end

  it "ANDs repeated views and does not infer a view from missing evidence" do
    filters = Noir::CLI::Inspect::Filters.routes(url: "/public/**", seen_in: [%w[code], %w[spec]])
    cli = Noir::CLI::QueryCommand.parse_filters(%w[--url /public/** --seen-in code --seen-in spec])
    merged = endpoint("GET", "/public/a/b")
    merged.details.technologies.concat(%w[go_gin oas2])
    missing = Endpoint.new("/public/a/b", "GET")
    [merged, missing].map { |row| filters.matches?(row) }.should eq([true, false])
    filters.should eq(cli.filters)
  end
end

describe "route provenance" do
  it "does not infer code from a blank technology name" do
    row = endpoint("GET", "/books", tech: "")
    Noir::CLI::Inspect.technologies(row).should be_empty
    Noir::CLI::Inspect::Filters.routes(seen_in: [%w[code]]).matches?(row).should be_false
    Noir::CLI::QueryCommand.parse_filters(%w[--not-seen-in spec]).filters.matches?(row).should be_false
  end
end
