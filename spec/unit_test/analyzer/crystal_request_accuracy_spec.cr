require "./crystal_engine_spec"

describe "Crystal accuracy regressions" do
  it "maps shared request reads into endpoint parameter types" do
    harness = CrystalEngineSpecHarness.new(create_test_options)
    params = harness.test_request_params(%q(request.headers["X-Key"] + request.cookies["sid"]), {"request.headers" => "header", "request.cookies" => "cookie"})
    params.map { |p| {p.name, p.param_type} }.should eq [{"X-Key", "header"}, {"sid", "cookie"}]
  end
end

require "../../../src/analyzer/analyzers/crystal/kemal"

describe "Crystal accuracy regressions" do
  it "returns every Kemal read for its actual context receiver" do
    analyzer = Analyzer::Crystal::Kemal.new(create_test_options)
    params = analyzer.line_to_params(%q(ctx.params.query["page"] + ctx.params.body.fetch("name", "") + env.params.query["wrong"]), "ctx")
    params.map { |p| {p.name, p.param_type} }.should eq [{"page", "query"}, {"name", "form"}]
  end
end

require "../../../src/analyzer/analyzers/crystal/amber"

describe "Crystal accuracy regressions" do
  it "keeps real Amber keys after documented accessors" do
    analyzer = Analyzer::Crystal::Amber.new(create_test_options)
    params = analyzer.line_to_params(%q(note = %q{params.query["fake"]}; params.query["q"] + params.json["name"]))
    params.map { |p| {p.name, p.param_type} }.should eq [{"q", "query"}, {"name", "json"}]
  end
end

require "../../../src/analyzer/analyzers/crystal/grip"

describe "Crystal accuracy regressions" do
  it "returns all Grip parameter kinds without quoted ghosts" do
    analyzer = Analyzer::Crystal::Grip.new(create_test_options)
    params = analyzer.line_to_params(%q(note = %q{context.fetch_headers["fake"]}; context.fetch_query_params [ "q" ] + context.fetch_headers["X-Key"]))
    params.map { |p| {p.name, p.param_type} }.should eq [{"q", "query"}, {"X-Key", "header"}]
  end
end

require "../../../src/analyzer/analyzers/crystal/lucky"

describe "Crystal accuracy regressions" do
  it "keeps Lucky path and query reads distinct on one line" do
    analyzer = Analyzer::Crystal::Lucky.new(create_test_options)
    params = analyzer.line_to_params(%q(params.get(:user_id) + params.from_query["user_id"] + cookies.get("sid")), "/users/:user_id")
    params.map { |p| {p.name, p.param_type} }.should eq [{"user_id", "path"}, {"user_id", "query"}, {"sid", "cookie"}]
  end
end

require "../../../src/analyzer/analyzers/crystal/http"

describe "Crystal accuracy regressions" do
  it "rejects nested computed HTTP keys and reads all literal inputs" do
    analyzer = Analyzer::Crystal::Http.new(create_test_options)
    params = analyzer.line_to_params(%q(context.request.query_params[keys["fake"]] + context.request.headers["X-Key"] + context.request.cookies["sid"]))
    params.map { |p| {p.name, p.param_type} }.should eq [{"X-Key", "header"}, {"sid", "cookie"}]
  end
end

describe "Crystal accuracy regressions" do
  it "keeps controller request keys attached to their own action" do
    harness = CrystalEngineSpecHarness.new(create_test_options)
    source = Noir::CrystalSourceIndex.new(<<-SOURCE)
      class Users
        def show
          params.query["q"]
        end
        def create
          params.body["name"]
        end
      end
      SOURCE
    inputs = harness.test_controller_params(source, {"params.query" => "query", "params.body" => "form"})
    harness.test_resolve_controller_params(inputs, "Users", "show").map(&.name).should eq ["q"]
    harness.test_resolve_controller_params(inputs, "Users", "create").map(&.name).should eq ["name"]
  end
end

require "file_utils"

def with_crystal_accuracy_file(content : String, & : String ->)
  directory = File.join(Dir.current, "tmp", "crystal_accuracy_#{Random.rand(UInt64)}")
  Dir.mkdir_p(directory)
  path = File.join(directory, "app.cr")
  File.write(path, content)
  yield path
ensure
  FileUtils.rm_rf(directory) if directory
end

describe "Crystal accuracy regressions" do
  it "connects Amber controller inputs to the matching route action" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      require "amber"
      class Users
        def show
          params.query["include"] + request.headers["X-Key"]
        end
        def create
          params.json["name"]
        end
      end
      routes :web do
        get "/users", Users, :show
        post "/users", Users, :create
      end
      SOURCE
      endpoints = Analyzer::Crystal::Amber.new(create_test_options).analyze_file(path)
      endpoints[0].params.map(&.name).should eq ["include", "X-Key"]
      endpoints[1].params.map(&.name).should eq ["name"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "connects Grip controller inputs to their selected actions" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      class Users
        def get(context)
          context.fetch_query_params["page"]
        end
        def create(context)
          context.fetch_json_params["name"]
        end
      end
      get "/users", Users
      post "/users", Users, as: :create
      SOURCE
      endpoints = Analyzer::Crystal::Grip.new(create_test_options).analyze_file(path)
      endpoints[0].params.map(&.name).should eq ["page"]
      endpoints[1].params.map(&.name).should eq ["name"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "does not leak Kemal reads beyond the route block" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      get "/users" do |env|
        env.params.query["page"]
      end
      env.params.query["outside"]
      def helper(env)
        env.params.query["helper"]
      end
      SOURCE
      endpoints = Analyzer::Crystal::Kemal.new(create_test_options).analyze_file(path)
      endpoints.first.params.map(&.name).should eq ["page"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "keeps Lucky helper reads out of the preceding action" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      class Users::Index
        get "/users" do
          params.from_query["page"]
        end
        def helper
          params.from_query["outside"]
        end
      end
      SOURCE
      endpoints = Analyzer::Crystal::Lucky.new(create_test_options).analyze_file(path)
      endpoints.first.params.map(&.name).should eq ["page"]
    end
  end
end

require "../../../src/analyzer/analyzers/crystal/marten"

def with_crystal_accuracy_project(files : Hash(String, String), & : String ->)
  locator = CodeLocator.instance
  locator.clear_all
  directory = File.join(Dir.current, "tmp", "crystal_project_#{Random.rand(UInt64)}")
  files.each do |name, content|
    file = File.join(directory, name)
    Dir.mkdir_p(File.dirname(file))
    File.write(file, content)
    locator.register_path(file)
  end
  yield directory
ensure
  locator.try(&.clear_all)
  FileUtils.rm_rf(directory) if directory
end

def crystal_accuracy_options(base : String)
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(base)])
  options
end

describe "Crystal accuracy regressions" do
  it "collects Marten handler inputs during the ordered route pass" do
    with_crystal_accuracy_project({
      "shard.yml" => "dependencies:\n  marten:\n    github: martenframework/marten\n",
      "routes.cr" => %(Marten.routes.draw do\n path "/users", Users\nend),
      "users.cr"  => %(class Users < Marten::Handler\n def get\n request.query_params["page"] + request.headers["X-Key"]\n end\nend),
    }) do |base|
      endpoints = Analyzer::Crystal::Marten.new(crystal_accuracy_options(base)).analyze
      endpoints.first.params.map(&.name).should eq ["page", "X-Key"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "emits Marten handler verbs with their own request inputs" do
    with_crystal_accuracy_project({
      "routes.cr" => %(Marten.routes.draw do\n path "/users", Users\nend),
      "users.cr"  => %(class Users < Marten::Handler\n def get\n request.query_params["page"]\n end\n def post\n request.data["name"]\n end\nend),
    }) do |base|
      endpoints = Analyzer::Crystal::Marten.new(crystal_accuracy_options(base)).analyze
      endpoints.map(&.method).should eq ["GET", "POST"]
      endpoints.map { |e| e.params.map(&.name) }.should eq [["page"], ["name"]]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "resolves uniquely named namespaced Marten handlers" do
    with_crystal_accuracy_project({
      "routes.cr" => %(Marten.routes.draw do\n path "/users", Users\nend),
      "users.cr"  => %(module API\n class Users < Marten::Handler\n def post\n request.data["name"]\n end\n end\nend),
    }) do |base|
      endpoints = Analyzer::Crystal::Marten.new(crystal_accuracy_options(base)).analyze
      endpoints.map(&.method).should eq ["POST"]
      endpoints.first.params.map(&.name).should eq ["name"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "isolates same-named Marten maps and handlers in sibling shard projects" do
    manifest = "dependencies:\n  marten:\n    github: martenframework/marten\n"
    with_crystal_accuracy_project({
      "one/shard.yml" => manifest,
      "two/shard.yml" => manifest,
      "one/routes.cr" => %(AUTH = Marten::Routing::Map.draw do\n path "/login", Users\nend\nMarten.routes.draw do\n path "/one", AUTH\nend),
      "two/routes.cr" => %(AUTH = Marten::Routing::Map.draw do\n path "/signup", Users\nend\nMarten.routes.draw do\n path "/two", AUTH\nend),
      "one/users.cr"  => %(class Users < Marten::Handler\n def post\n request.data["one"]\n end\nend),
      "two/users.cr"  => %(class Users < Marten::Handler\n def get\n request.query_params["two"]\n end\nend),
    }) do |base|
      endpoints = Analyzer::Crystal::Marten.new(crystal_accuracy_options(base)).analyze
      endpoints.map { |e| {e.method, e.url, e.params.map(&.name)} }.sort_by!(&.[1]).should eq [
        {"POST", "/one/login", ["one"]}, {"GET", "/two/signup", ["two"]},
      ]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "does not select an arbitrary ambiguous Marten submap" do
    with_crystal_accuracy_project({
      "routes.cr" => %(module A\n ROUTES = Marten::Routing::Map.draw do\n path "/a", AHandler\n end\nend\nmodule B\n ROUTES = Marten::Routing::Map.draw do\n path "/b", BHandler\n end\nend\nMarten.routes.draw do\n path "/unknown", ROUTES\nend),
    }) do |base|
      endpoints = Analyzer::Crystal::Marten.new(crystal_accuracy_options(base)).analyze
      endpoints.map(&.url).sort!.should eq ["/a", "/b"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "keeps absolute Marten submap references rooted" do
    with_crystal_accuracy_project({
      "routes.cr" => %(module A\n ROUTES = Marten::Routing::Map.draw do\n path "/a", AHandler\n end\nend\nMarten.routes.draw do\n path "/root", ::ROUTES\nend),
    }) do |base|
      endpoints = Analyzer::Crystal::Marten.new(crystal_accuracy_options(base)).analyze
      endpoints.map(&.url).sort!.should eq ["/a", "/root"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "recognizes inline shard dependencies without accepting unrelated YAML sections" do
    with_crystal_accuracy_project({
      "app/shard.yml"   => "dependencies: {kemal: {github: kemalcr/kemal}}\n",
      "app/app.cr"      => %(get "/actual" do; end),
      "decoy/shard.yml" => "targets:\n  kemal:\n    main: app.cr\n",
      "decoy/app.cr"    => %(get "/ghost" do; end),
    }) do |base|
      endpoints = Analyzer::Crystal::Kemal.new(crystal_accuracy_options(base)).analyze
      endpoints.map(&.url).should eq ["/actual"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "does not inherit a parent framework across a nested shard boundary" do
    with_crystal_accuracy_project({
      "shard.yml"        => "dependencies:\n  kemal:\n    github: kemalcr/kemal\n",
      "app.cr"           => %(get "/parent" do; end),
      "nested/shard.yml" => "dependencies:\n  grip:\n    github: grip-framework/grip\n",
      "nested/app.cr"    => %(get "/nested-ghost" do; end),
    }) do |base|
      endpoints = Analyzer::Crystal::Kemal.new(crystal_accuracy_options(base)).analyze
      endpoints.map(&.url).should eq ["/parent"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "skips nested shard spec support files without filtering production code" do
    with_crystal_accuracy_project({
      "service/shard.yml"           => "dependencies:\n  kemal:\n    github: kemalcr/kemal\n",
      "service/src/app.cr"          => %(get "/real" do; end),
      "service/spec/support/app.cr" => %(get "/spec-ghost" do; end),
    }) do |base|
      endpoints = Analyzer::Crystal::Kemal.new(crystal_accuracy_options(base)).analyze
      endpoints.map(&.url).should eq ["/real"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "reuses Marten traversal state without losing sibling mounts" do
    with_crystal_accuracy_project({
      "routes.cr" => %(AUTH = Marten::Routing::Map.draw do\n path "/login", Users\nend\nMarten.routes.draw do\n path "/one", AUTH\n path "/two", AUTH\nend),
    }) do |base|
      endpoints = Analyzer::Crystal::Marten.new(crystal_accuracy_options(base)).analyze
      endpoints.map(&.url).should eq ["/one/login", "/two/login"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "rejects unscoped relative Grip paths while allowing scoped children" do
    analyzer = Analyzer::Crystal::Grip.new(create_test_options)
    analyzer.line_to_endpoint(%q(get "health", Users), [] of String).method.should be_empty
    analyzer.line_to_websocket(%q(ws "chat", Chat), [] of String).method.should be_empty
    analyzer.line_to_endpoint(%q(get "child", Users), ["/api"]).url.should eq "/api/child"
  end
end

describe "Crystal accuracy regressions" do
  it "preserves apostrophes in Kemal router paths and ignores unknown receivers" do
    analyzer = Analyzer::Crystal::Kemal.new(create_test_options)
    endpoint, receiver = analyzer.router_line_to_endpoint(%q(client.get "/fake"; api.get "/owner's" do), Set{"api"})
    endpoint.url.should eq "/owner's"
    receiver.should eq "api"
  end
end

describe "Crystal accuracy regressions" do
  it "reads parenthesized Grip routes without splitting apostrophes" do
    analyzer = Analyzer::Crystal::Grip.new(create_test_options)
    analyzer.line_to_endpoint(%q(get("/owner's", Users)), [] of String).url.should eq "/owner's"
    analyzer.line_to_websocket(%q(ws("/chat's", Chat)), [] of String).url.should eq "/chat's"
  end
end

describe "Crystal accuracy regressions" do
  it "rejects HTTP request receiver suffixes as route evidence" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      HTTP::Server.new do |context|
        if othercontext.request.path == "/fake"
          "x"
        end
        if context.request.path == "/real"
          "ok"
        end
      end
      SOURCE
      endpoints = Analyzer::Crystal::Http.new(create_test_options).analyze_file(path)
      endpoints.map(&.url).should eq ["/real"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "preserves explicitly dispatched HTTP server methods" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      HTTP::Server.new do |context|
        if context.request.method == "TRACE" && context.request.path == "/trace"
          "trace"
        elsif context.request.method == "CONNECT" && context.request.path == "/connect"
          "connect"
        elsif context.request.method == "QUERY" && context.request.path == "/search"
          "query"
        end
      end
      SOURCE
      endpoints = Analyzer::Crystal::Http.new(create_test_options).analyze_file(path)
      endpoints.map(&.method).should eq ["TRACE", "CONNECT", "QUERY"]
    end
  end
end

class LuckyRouteAccuracyHarness < Analyzer::Crystal::Lucky
  def infer_route(content : String, name : String)
    infer_lucky_action_route(content, name)
  end

  def singularize(word : String)
    lucky_singularize(word)
  end
end

describe "Crystal accuracy regressions" do
  it "retains repeated namespace names in inferred Lucky routes" do
    harness = LuckyRouteAccuracyHarness.new(create_test_options)
    harness.infer_route("route do", "Users::Users::Show").should eq({"GET", "/users/users/:user_id"})
    harness.infer_route("nested_route do", "Teams::Teams::Users::Show").should eq({"GET", "/teams/teams/:team_id/users/:user_id"})
  end
end

describe "Crystal accuracy regressions" do
  it "singularizes regular Lucky resources ending in se" do
    harness = LuckyRouteAccuracyHarness.new(create_test_options)
    harness.singularize("houses").should eq "house"
    harness.singularize("responses").should eq "response"
    harness.singularize("cases").should eq "case"
    harness.singularize("statuses").should eq "status"
    harness.singularize("classes").should eq "class"
  end
end

describe "Crystal accuracy regressions" do
  it "uses stable Lucky path keys for irregular and unchanged plurals" do
    harness = LuckyRouteAccuracyHarness.new(create_test_options)
    harness.infer_route("route do", "People::Show").should eq({"GET", "/people/:person_id"})
    harness.infer_route("route do", "Children::Edit").should eq({"GET", "/children/:child_id/edit"})
    harness.infer_route("route do", "Series::Show").should eq({"GET", "/series/:series_id"})
  end
end

describe "Crystal accuracy regressions" do
  it "keeps apostrophes in literal route constants" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      PATH = "/owner's"
      get PATH do
        "ok"
      end
      SOURCE
      endpoints = Analyzer::Crystal::Kemal.new(create_test_options).analyze_file(path)
      endpoints.map(&.url).should eq ["/owner's"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "expands parenthesized constants with escaped literal punctuation" do
    with_crystal_accuracy_file("PATH = \"/owner\\\"s\"\nget(PATH) do\n  \"ok\"\nend") do |path|
      endpoints = Analyzer::Crystal::Kemal.new(create_test_options).analyze_file(path)
      endpoints.map(&.url).should eq [%q(/owner"s)]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "does not reuse a route constant after an unresolved reassignment" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      PATH = "/old"
      PATH = prefix + suffix
      get PATH do
        "ok"
      end
      SOURCE
      Analyzer::Crystal::Kemal.new(create_test_options).analyze_file(path).should be_empty
    end
  end
end

describe "Crystal accuracy regressions" do
  it "reads quoted symbol keys without stripping their punctuation" do
    analyzer = Analyzer::Crystal::Lucky.new(create_test_options)
    params = analyzer.line_to_params(%q(params.get(:"user-id") + params.get(:"scope:name")))
    params.map(&.name).should eq ["user-id", "scope:name"]
  end
end

describe "Crystal accuracy regressions" do
  it "indexes controller methods after a large ordinary body" do
    body = "value = 1\n" * 1000
    source = Noir::CrystalSourceIndex.new("class Users\n def show\n#{body} end\n def create\n save()\n end\nend")
    Noir::CrystalDefinitionIndex.new(source).entries.map(&.name).should eq ["show", "create"]
  end
end

describe "Crystal accuracy regressions" do
  it "handles a single request read inside string interpolation" do
    analyzer = Analyzer::Crystal::Kemal.new(create_test_options)
    params = analyzer.line_to_params(%q(message = "#{env.params.query["q"]}"))
    params.map(&.name).should eq ["q"]
  end
end

describe "Crystal accuracy regressions" do
  it "keeps Amber route slots distinct from explicit query keys of the same name" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      require "amber"
      class Posts
        def show
          params["id"] + params.query["id"] + params["filter"]
        end
      end
      routes :web do
        get "/posts/:id", Posts, :show
      end
      SOURCE
      endpoint = Analyzer::Crystal::Amber.new(create_test_options).analyze_file(path).first
      endpoint.params.map { |p| {p.name, p.param_type} }.should eq [{"id", "path"}, {"id", "query"}, {"filter", "query"}]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "preserves matching quote delimiters for Amber and extra Crystal verbs" do
    options = create_test_options
    Analyzer::Crystal::Amber.new(options).line_to_endpoint(%q(get "/owner's", Posts, :show)).url.should eq "/owner's"
    Analyzer::Crystal::Kemal.new(options).line_to_endpoint(%q(query "/owner's" do)).url.should eq "/owner's"
    Analyzer::Crystal::Lucky.new(options).line_to_endpoint(%q(trace "/owner's" do)).url.should eq "/owner's"
  end
end

describe "Crystal accuracy regressions" do
  it "bounds Amber and Grip inline request attribution to their own routes" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      require "amber"
      get "/amber" do
        params.query["inside"]
      end
      params.query["outside"]
      SOURCE
      endpoint = Analyzer::Crystal::Amber.new(create_test_options).analyze_file(path).first
      endpoint.params.map(&.name).should eq ["inside"]
    end
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      get "/grip" do
        context.fetch_query_params["inside"]
      end
      context.fetch_query_params["outside"]
      SOURCE
      endpoint = Analyzer::Crystal::Grip.new(create_test_options).analyze_file(path).first
      endpoint.params.map(&.name).should eq ["inside"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "ends HTTP branch inputs without losing reads after nested guards" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      HTTP::Server.new do |context|
        if context.request.path == "/users"
          if enabled
            log()
          end
          context.request.query_params["inside"]
        else
          context.request.query_params["fallback"]
        end
        context.request.query_params["outside"]
      end
      SOURCE
      endpoint = Analyzer::Crystal::Http.new(create_test_options).analyze_file(path).first
      endpoint.params.map(&.name).should eq ["inside", "outside"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "shares unconditional HTTP handler inputs across all of its routes" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      HTTP::Server.new do |context|
        context.request.headers["X-Shared"]
        if context.request.path == "/one"
          context.request.query_params["only_one"]
        elsif context.request.path == "/two"
          context.request.query_params["only_two"]
        end
        context.request.cookies["session"]
      end
      SOURCE
      endpoints = Analyzer::Crystal::Http.new(create_test_options).analyze_file(path)
      endpoints[0].params.map(&.name).should eq ["only_one", "X-Shared", "session"]
      endpoints[1].params.map(&.name).should eq ["only_two", "X-Shared", "session"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "keeps every Marten mutating and metadata method separate" do
    with_crystal_accuracy_project({
      "routes.cr" => %(Marten.routes.draw do\n path "/items", Items\nend),
      "items.cr"  => <<-SOURCE,
        class Items < Marten::Handler
          def put
            request.data["put_name"]
          end
          def patch
            request.data["patch_name"]
          end
          def delete
            request.headers["X-Delete"]
          end
          def head
            request.headers["X-Head"]
          end
          def options
            request.headers["X-Options"]
          end
          def self.get
            request.query_params["class_ghost"]
          end
        end
        SOURCE
    }) do |base|
      endpoints = Analyzer::Crystal::Marten.new(crystal_accuracy_options(base)).analyze
      endpoints.map(&.method).should eq %w[PUT PATCH DELETE HEAD OPTIONS]
      endpoints.map(&.params.first.name).should eq ["put_name", "patch_name", "X-Delete", "X-Head", "X-Options"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "maps only selected Amber resource actions to their own inputs" do
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      require "amber"
      class Posts
        def show
          params["id"] + params.query["include"]
        end
        def update
          params["id"] + params.json["title"]
        end
      end
      routes :web, "/api" do
        resources "/posts", Posts, only: [:show, :update]
      end
      SOURCE
      endpoints = Analyzer::Crystal::Amber.new(create_test_options).analyze_file(path)
      endpoints.map(&.method).should eq %w[GET PUT PATCH]
      endpoints.map(&.url).uniq!.should eq ["/api/posts/:id"]
      endpoints[0].params.map(&.name).should eq ["id", "include"]
      endpoints[1].params.map(&.name).should eq ["id", "title"]
      endpoints[2].params.map(&.name).should eq ["id", "title"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "scans the Kemal precision fixture with no phantom routes or inputs" do
    base = File.join(Dir.current, "spec/functional_test/fixtures/crystal/kemal_precision")
    analyzer = Analyzer::Crystal::Kemal.new(crystal_accuracy_options(base))
    endpoints = analyzer.analyze_file(File.join(base, "src/app.cr"))
    endpoints.map(&.url).should eq ["/owner's", "/dense", "/router's"]
    endpoints.flat_map(&.params).map(&.name).should eq ["q", "page", "name", "X-Key", "sid"]
  end
end

describe "Crystal accuracy regressions" do
  it "matches the declared inputs of the existing Amber and Grip integration fixtures" do
    base = File.join(Dir.current, "spec/functional_test/fixtures/crystal")
    amber = Analyzer::Crystal::Amber.new(create_test_options).analyze_file(File.join(base, "amber/src/testapp.cr"))
    amber.find! { |e| e.url == "/users" }.params.map(&.name).should eq ["username", "email"]
    amber.find! { |e| e.url == "/upload" }.params.map(&.name).should eq ["file", "content-type"]
    grip = Analyzer::Crystal::Grip.new(create_test_options).analyze_file(File.join(base, "grip/src/testapp.cr"))
    grip.size.should eq 7
    grip.find! { |e| e.url == "/api/v1/:id" }.params.map(&.name).should eq ["id", "name", "Authorization", "session_id"]
  end
end

describe "Crystal accuracy regressions" do
  it "attributes unconditional inputs across the HTTP integration fixture" do
    path = File.join(Dir.current, "spec/functional_test/fixtures/crystal/http/src/testapp.cr")
    endpoints = Analyzer::Crystal::Http.new(create_test_options).analyze_file(path)
    endpoints.size.should eq 8
    endpoints.each do |endpoint|
      endpoint.params.map(&.name).should contain("after_case")
      endpoint.params.map(&.name).should contain("page")
      endpoint.params.map(&.name).should_not contain("fallback")
      endpoint.params.map(&.name).should_not contain("prefix")
    end
  end
end

describe "Crystal accuracy regressions" do
  it "isolates parameter tags between routes sharing a controller or branch" do
    with_crystal_accuracy_project({
      "routes.cr" => %(Marten.routes.draw do\n path "/one", Users\n path "/two", Users\nend),
      "users.cr"  => %(class Users < Marten::Handler\n def get\n request.query_params["q"]\n end\nend),
    }) do |base|
      endpoints = Analyzer::Crystal::Marten.new(crystal_accuracy_options(base)).analyze
      endpoints.first.params.first.tags << Tag.new("first-route", "", "spec")
      endpoints.last.params.first.tags.should be_empty
    end
    with_crystal_accuracy_file(<<-SOURCE) do |path|
      HTTP::Server.new do |context|
        case context.request.path
        when "/one", "/two"
          context.request.query_params["q"]
        end
      end
      SOURCE
      endpoints = Analyzer::Crystal::Http.new(create_test_options).analyze_file(path)
      endpoints.first.params.first.tags << Tag.new("first-route", "", "spec")
      endpoints.last.params.first.tags.should be_empty
    end
  end
end

describe "Crystal accuracy regressions" do
  it "keeps dense literal route candidate scans below quadratic growth" do
    small = (1..300).map { |i| %(doc#{i} = %q{get "/ghost#{i}"}) }.join("; ") + %q(; get "/real")
    large = (1..900).map { |i| %(doc#{i} = %q{get "/ghost#{i}"}) }.join("; ") + %q(; get "/real")
    names = ["get"]
    Noir::CrystalSourceIndex.literal_call(small, names)
    Noir::CrystalSourceIndex.literal_call(large, names)
    small_time = (1..3).min_of { measure_without_gc { 50.times { Noir::CrystalSourceIndex.literal_call(small, names) } } }
    large_time = (1..3).min_of { measure_without_gc { 50.times { Noir::CrystalSourceIndex.literal_call(large, names) } } }
    large_time.should be < small_time * 6.5
  end
end

describe "Crystal accuracy regressions" do
  it "preserves Unicode project ownership and request keys" do
    with_crystal_accuracy_project({
      "앱/shard.yml"           => "dependencies: {kemal: {github: kemalcr/kemal}}\n",
      "앱/src/app.cr"          => %(get "/검색" do |env|\n env.params.query["검색어"]\nend),
      "앱/spec/support/app.cr" => %(get "/테스트" do; end),
    }) do |base|
      endpoints = Analyzer::Crystal::Kemal.new(crystal_accuracy_options(base)).analyze
      endpoints.map(&.url).should eq ["/검색"]
      endpoints.first.params.map(&.name).should eq ["검색어"]
    end
  end
end

describe "Crystal accuracy regressions" do
  it "resolves repeated Marten map and handler references consistently" do
    routes = (1..500).map { |i| %(path "/r#{i}", API::ROUTES) }.join('\n')
    with_crystal_accuracy_project({
      "routes.cr" => "module API\nROUTES = Marten::Routing::Map.draw do\n path \"/users\", Users\nend\nend\nMarten.routes.draw do\n#{routes}\nend",
      "users.cr"  => %(module API\nclass Users < Marten::Handler\n def post\n request.data["name"]\n end\nend\nend),
    }) do |base|
      endpoints = Analyzer::Crystal::Marten.new(crystal_accuracy_options(base)).analyze
      endpoints.size.should eq 500
      endpoints.all? { |endpoint| endpoint.method == "POST" && endpoint.params.map(&.name) == ["name"] }.should be_true
      endpoints.last.url.should eq "/r500/users"
    end
  end
end

describe "Crystal accuracy regressions" do
  it "keeps route inputs when nested blocks close with consecutive end tokens" do
    with_crystal_accuracy_project({
      "app.cr" => %(get "/one" do |env|\n if true\n  env.params.query["real"]\n end end\nenv.params.query["ghost"]\nget "/two" do; end),
    }) do |base|
      endpoints = Analyzer::Crystal::Kemal.new(crystal_accuracy_options(base)).analyze
      endpoints.find! { |endpoint| endpoint.url == "/one" }.params.map(&.name).should eq ["real"]
      endpoints.find! { |endpoint| endpoint.url == "/two" }.params.should be_empty
    end
  end
end

describe "Crystal accuracy regressions" do
  it "retains controller inputs after indexed heredoc documentation" do
    source = Noir::CrystalSourceIndex.new("class Users\n def show\n  docs = <<-TEXT\n  params[\"ghost\"]\n  TEXT\n  params[\"real\"]\n end\nend")
    harness = CrystalEngineSpecHarness.new(create_test_options)
    inputs = harness.test_controller_params(source, {"params" => "query"})
    inputs["Users#show"].map(&.name).should eq ["real"]
  end
end
