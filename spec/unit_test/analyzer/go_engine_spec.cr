require "../../spec_helper"
require "../../../src/analyzer/engines/go_engine"

class GoEngineSpecHarness < Analyzer::Go::GoEngine
  def test_add_param_to_endpoint(param : Param, endpoint : Endpoint)
    add_param_to_endpoint(param, endpoint)
  end

  def test_group_decl_file?(content : String, group_method : String, seed : Hash(String, String))
    group_call = Regex.new("\\.\\s*#{Regex.escape(group_method)}\\s*\\(")
    group_seed_call = Regex.new("\\.\\s*#{Regex.escape(group_method)}\\s*\\(\\s*([\\w.]+(?:\\s*\\(\\s*\\))?)")
    group_decl_file?(content, group_method, seed, group_call, group_seed_call)
  end

  def test_framework_route_source_candidate?(content : String, dir : String, dirs : Set(String))
    framework_route_source_candidate?(content, dir, dirs, [] of String)
  end

  def test_package_net_http_type_aliases(file_contents : Hash(String, String))
    package_net_http_type_aliases(file_contents)
  end

  def test_package_net_http_mux_vars(file_contents : Hash(String, String))
    package_net_http_mux_vars(file_contents)
  end
end

describe Analyzer::Go::GoEngine do
  harness = GoEngineSpecHarness.new(create_test_options)

  describe ".go_test_file?" do
    it "returns true for test files ending with _test.go" do
      Analyzer::Go::GoEngine.go_test_file?("main_test.go").should be_true
      Analyzer::Go::GoEngine.go_test_file?("path/to/server_test.go").should be_true
    end

    it "returns true for path components starting with _" do
      Analyzer::Go::GoEngine.go_test_file?("path/_examples/main.go").should be_true
      Analyzer::Go::GoEngine.go_test_file?("_testdata/fixture.go").should be_true
    end

    # Callers hand it `Analyzer#base_relative_path`, which is rooted with a
    # leading `/` so the check never sees the absolute path.
    it "accepts the `/`-rooted scan-base-relative form" do
      Analyzer::Go::GoEngine.go_test_file?("/path/_examples/main.go").should be_true
      Analyzer::Go::GoEngine.go_test_file?("/_testdata/fixture.go").should be_true
      Analyzer::Go::GoEngine.go_test_file?("/path/to/server.go").should be_false
    end

    it "returns false for standard production files" do
      Analyzer::Go::GoEngine.go_test_file?("main.go").should be_false
      Analyzer::Go::GoEngine.go_test_file?("path/to/server.go").should be_false
    end

    # Helpers under these trees are test-only even when the file is not
    # `*_test.go` (toxiproxy `test/e2e/endpoint.go`).
    it "returns true for conventional test directories" do
      Analyzer::Go::GoEngine.go_test_file?("/test/e2e/endpoint.go").should be_true
      Analyzer::Go::GoEngine.go_test_file?("test/e2e/endpoint.go").should be_true
      Analyzer::Go::GoEngine.go_test_file?("/tests/fakes/a.go").should be_true
      Analyzer::Go::GoEngine.go_test_file?("/e2e/bench.go").should be_true
      Analyzer::Go::GoEngine.go_test_file?("/pkg/internal/test/helper.go").should be_true
    end

    it "matches those directory names as whole segments only" do
      Analyzer::Go::GoEngine.go_test_file?("/testing/harness/server.go").should be_false
      Analyzer::Go::GoEngine.go_test_file?("/testutil/server.go").should be_false
      Analyzer::Go::GoEngine.go_test_file?("/internal/integration/slack/webhook.go").should be_false
      Analyzer::Go::GoEngine.go_test_file?("/mytest/x.go").should be_false
      Analyzer::Go::GoEngine.go_test_file?("/e2e_keys/x.go").should be_false
      Analyzer::Go::GoEngine.go_test_file?("/integrations/x.go").should be_false
      Analyzer::Go::GoEngine.go_test_file?("/latest/x.go").should be_false
      Analyzer::Go::GoEngine.go_test_file?("/api/e2e.go").should be_false
      Analyzer::Go::GoEngine.go_test_file?("/pkg/tests.go").should be_false
      Analyzer::Go::GoEngine.go_test_file?("server.go").should be_false
    end
  end

  describe "#add_param_to_endpoint" do
    it "adds parameter to endpoint when all properties are valid" do
      endpoint = Endpoint.new("/api/users", "GET")
      param = Param.new("id", "", "query")

      harness.test_add_param_to_endpoint(param, endpoint)

      endpoint.params.size.should eq(1)
      endpoint.params[0].name.should eq("id")
    end

    it "ignores empty parameters" do
      endpoint = Endpoint.new("/api/users", "GET")
      param = Param.new("", "", "query")

      harness.test_add_param_to_endpoint(param, endpoint)

      endpoint.params.size.should eq(0)
    end
  end

  describe "#group_decl_file?" do
    it "admits a group split after the selector dot" do
      harness.test_group_decl_file?("router.\n Group(\"/api\")", "Group", Hash(String, String).new).should be_true
    end

    it "admits a group using an imported path seed" do
      harness.test_group_decl_file?("router.Group(paths.APIBase)", "Group", {"paths.APIBase" => "/api"}).should be_true
    end

    it "matches whitespace before the group call parentheses" do
      harness.test_group_decl_file?("router.Group (paths.APIBase)", "Group", {"paths.APIBase" => "/api"}).should be_true
    end

    it "keeps group files without a readable path out of the pre-pass" do
      harness.test_group_decl_file?("router.Group(configured)", "Group", {"paths.APIBase" => "/api"}).should be_false
    end

    it "continues to admit literal group paths without a string seed" do
      harness.test_group_decl_file?("router.Group(\"/api\")", "Group", Hash(String, String).new).should be_true
    end
  end

  describe "#go_route_source_candidate?" do
    it "admits verb calls split after the selector dot" do
      harness.go_route_source_candidate?("router.\n GET(\"/api\", h)", [] of String).should be_true
      harness.go_route_source_candidate?("router. GET (\"/api\", h)", [] of String).should be_true
    end

    it "keeps handlers with non-verb accessors out of the route pass" do
      harness.go_route_source_candidate?("func handler(c *gin.Context) { c.Param(\"x\") }", [] of String).should be_false
    end
  end

  describe "#framework_package_dirs" do
    it "requires a real framework import and accepts aliased versioned imports" do
      files = {
        "/app/main.go"     => "package main\nimport echo \"github.com/labstack/echo/v4\"\n",
        "/docs/example.go" => "package example\n// github.com/labstack/echo/v4\nvar example = \"github.com/labstack/echo/v4\"\n",
      }
      dirs = harness.framework_package_dirs(files, "github.com/labstack/echo")

      dirs.should eq(Set{"/app"})
      harness.test_framework_route_source_candidate?("router.GET(\"/phantom\", handler)", "/docs", dirs).should be_false
    end
  end

  describe "#package_net_http_type_aliases" do
    it "resolves ServeMux alias chains across files in the same package" do
      files = {
        "/app/routes.go" => <<-GO,
          package api
          func register(mux *Router) {
              mux.HandleFunc("GET /cross-file", live)
          }
          GO
        "/app/router_alias.go" => <<-GO,
          package api
          type Router = Mux
          GO
        "/app/mux_alias.go" => <<-GO,
          package api
          import stdhttp "net/http"
          type (
              Mux = stdhttp.ServeMux
          )
          GO
        "/other/unrelated.go" => "package other\ntype Other struct{}\n",
      }
      aliases = harness.test_package_net_http_type_aliases(files)

      aliases.should eq({"/app" => Set{"Mux", "Router"}})

      routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(
        files["/app/routes.go"],
        external_serve_mux_type_aliases: aliases["/app"])
      routes.map { |route| {route.verb, route.path} }.sort!.should eq([
        {"HEAD", "/cross-file"},
        {"GET", "/cross-file"},
      ].sort)
    end

    it "drops ambiguous build-tagged aliases and chains that depend on them" do
      files = {
        "/app/routes.go" => <<-GO,
          package api
          func register(mux *Router) {
              mux.HandleFunc("GET /ambiguous", live)
          }
          GO
        "/app/mux_linux.go" => <<-GO,
          //go:build linux
          package api
          import stdhttp "net/http"
          type Mux = stdhttp.ServeMux
          GO
        "/app/mux_windows.go" => <<-GO,
          //go:build windows
          package api
          type fakeMux struct{}
          type Mux = fakeMux
          GO
        "/app/router_alias.go" => <<-GO,
          package api
          type Router = Mux
          GO
        "/app/independent_alias.go" => <<-GO,
          package api
          import "net/http"
          type Independent = http.ServeMux
          GO
      }

      aliases = harness.test_package_net_http_type_aliases(files)

      aliases.should eq({"/app" => Set{"Independent"}})
      Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(
        files["/app/routes.go"],
        external_serve_mux_type_aliases: aliases["/app"]).should be_empty
    end
  end

  describe "#package_net_http_mux_vars" do
    it "finds package ServeMux values declared in another file" do
      files = {
        "/app/routes.go" => <<-GO,
          package api
          func register() {
              mux.HandleFunc("GET /cross-file", live)
              allocated.HandleFunc("POST /cross-file-new", live)
          }
          GO
        "/app/mux.go" => <<-GO,
          package api
          import stdhttp "net/http"
          var mux = stdhttp.NewServeMux()
          var allocated = new(stdhttp.ServeMux)
          GO
        "/app/typed_mux.go" => <<-GO,
          package api
          import "net/http"
          type Router = http.ServeMux
          var typed *Router
          GO
      }

      mux_vars = harness.test_package_net_http_mux_vars(files)

      mux_vars.should eq({"/app" => Set{"allocated", "mux", "typed"}})
      routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(
        files["/app/routes.go"],
        external_serve_mux_vars: mux_vars["/app"])
      routes.map { |route| {route.verb, route.path} }.sort!.should eq([
        {"HEAD", "/cross-file"},
        {"GET", "/cross-file"},
        {"POST", "/cross-file-new"},
      ].sort)
    end

    it "drops package mux variables with ambiguous build-tagged declarations" do
      files = {
        "/app/routes.go"      => "package api\nfunc register() { mux.HandleFunc(\"GET /ambiguous\", live) }\n",
        "/app/mux_linux.go"   => "//go:build linux\npackage api\nimport \"net/http\"\nvar mux = http.NewServeMux()\n",
        "/app/mux_windows.go" => "//go:build windows\npackage api\ntype fakeMux struct{}\nvar mux fakeMux\n",
      }

      harness.test_package_net_http_mux_vars(files).should be_empty
    end

    it "resolves package mux variable aliases across files" do
      files = {
        "/app/routes.go"      => "package api\nfunc register() { finalMux.HandleFunc(\"GET /alias-chain\", live) }\n",
        "/app/base_mux.go"    => "package api\nimport \"net/http\"\nvar baseMux = http.NewServeMux()\n",
        "/app/mux_alias.go"   => "package api\nvar aliasMux = baseMux\n",
        "/app/final_alias.go" => "package api\nvar finalMux = aliasMux\n",
      }

      mux_vars = harness.test_package_net_http_mux_vars(files)

      mux_vars.should eq({"/app" => Set{"aliasMux", "baseMux", "finalMux"}})
      routes = Noir::TreeSitterGoRouteExtractor.extract_net_http_routes(
        files["/app/routes.go"],
        external_serve_mux_vars: mux_vars["/app"])
      routes.map { |route| {route.verb, route.path} }.sort!.should eq([
        {"GET", "/alias-chain"},
        {"HEAD", "/alias-chain"},
      ].sort)
    end

    it "drops aliases that depend on an ambiguous package mux variable" do
      files = {
        "/app/routes.go"       => "package api\nfunc register() { aliasMux.HandleFunc(\"GET /ambiguous-alias\", live) }\n",
        "/app/base_linux.go"   => "//go:build linux\npackage api\nimport \"net/http\"\nvar baseMux = http.NewServeMux()\n",
        "/app/base_windows.go" => "//go:build windows\npackage api\ntype fakeMux struct{}\nvar baseMux fakeMux\n",
        "/app/mux_alias.go"    => "package api\nvar aliasMux = baseMux\n",
      }

      harness.test_package_net_http_mux_vars(files).should be_empty
    end

    it "rejects a package mux variable that collides with a build-tagged type" do
      files = {
        "/app/routes.go"      => "package api\nfunc register() { mux.HandleFunc(\"GET /typed-collision\", live) }\n",
        "/app/mux_linux.go"   => "//go:build linux\npackage api\nimport \"net/http\"\nvar mux = http.NewServeMux()\n",
        "/app/mux_windows.go" => "//go:build windows\npackage api\ntype mux struct{}\n",
      }

      harness.test_package_net_http_mux_vars(files).should be_empty
    end
  end

  describe ".strip_comments" do
    it "blanks line comments while keeping the line count stable" do
      source = <<-GO
        a := 1
        // rootCmd.Flags().StringVar(&dead, "ghost", "", "")
        b := 2
        GO

      stripped = Analyzer::Go::GoEngine.strip_comments(source)

      stripped.lines.size.should eq(source.lines.size)
      stripped.should_not contain("ghost")
      stripped.lines[0].should eq("a := 1")
      stripped.lines[2].should eq("b := 2")
    end

    it "blanks block comments while keeping the line count stable" do
      source = <<-GO
        a := 1
        /*
        StringVar(&dead, "ghost", "", "")
        */
        b := 2
        GO

      stripped = Analyzer::Go::GoEngine.strip_comments(source)

      stripped.lines.size.should eq(source.lines.size)
      stripped.should_not contain("ghost")
      stripped.lines[4].should eq("b := 2")
    end

    it "keeps a trailing comment's code but drops the comment" do
      stripped = Analyzer::Go::GoEngine.strip_comments(%(x := "keep" // "ghost"))

      stripped.should contain("keep")
      stripped.should_not contain("ghost")
    end

    # Go raw strings take no escapes and may span newlines, so a `//` or
    # `/*` inside one is ordinary text — a C-family stripper that only
    # knows `"` and `'` would truncate the literal here.
    it "leaves // and /* inside a raw string literal alone" do
      stripped = Analyzer::Go::GoEngine.strip_comments("x := `keep // this /* and this */`")

      stripped.should eq("x := `keep // this /* and this */`")
    end

    it "leaves // inside an interpreted string alone" do
      stripped = Analyzer::Go::GoEngine.strip_comments(%(url := "https://x.example/a//b"))

      stripped.should eq(%(url := "https://x.example/a//b"))
    end

    it "does not end a string literal on an escaped quote" do
      stripped = Analyzer::Go::GoEngine.strip_comments(%(x := "a \\" b // still string"))

      stripped.should eq(%(x := "a \\" b // still string"))
    end

    it "returns the source untouched when it holds no comment markers" do
      source = %(x := "plain")

      Analyzer::Go::GoEngine.strip_comments(source).should eq(source)
    end
  end
end

describe "Analyzer::Go::GoEngine.drop_unslotted_path_params" do
  routed = ->(url : String, names : Array(String), line : Int32) do
    endpoint = Endpoint.new(url, "GET", names.map { |name| Param.new(name, "", "path") })
    endpoint.handler = Handler.new("h", "/app/h.go", line)
    endpoint
  end
  path_names = ->(endpoint : Endpoint) { endpoint.params.select(&.param_type.==("path")).map(&.name) }

  it "drops a slot the route lacks when the handler's sibling route adds it" do
    endpoints = Analyzer::Go::GoEngine.drop_unslotted_path_params([
      routed.call("/short", ["word"], 1),
      routed.call("/short/:word", ["word"], 1),
      routed.call("/v1/users/{user}/stats", ["user", "range"], 2),
      routed.call("/v1/users/{user}/stats/{range}", ["user", "range"], 2),
    ])
    endpoints.map { |endpoint| path_names.call(endpoint) }.should eq([[] of String, ["word"], ["user"], ["user", "range"]])
  end

  it "drops a slot that a longer sibling route of the handler adds further down" do
    endpoints = Analyzer::Go::GoEngine.drop_unslotted_path_params([
      routed.call("/questions/:id", ["id", "answerid"], 6),
      routed.call("/questions/:id/:title", ["id", "answerid"], 6),
      routed.call("/questions/:id/:title/:answerid", ["id", "answerid"], 6),
    ])
    endpoints.map { |endpoint| path_names.call(endpoint) }.should eq([["id"], ["id"], ["id", "answerid"]])
  end

  it "keeps a param whose slot may sit in a prefix noir could not resolve" do
    endpoints = Analyzer::Go::GoEngine.drop_unslotted_path_params([
      # `Group(fmt.Sprintf("/teams/:%s", "team"))`, `Group(s.base)`: one route each
      routed.call("/list", ["team"], 3),
      routed.call("/k", ["tenant"], 4),
      # the same handler on a resolved and an unresolved prefix
      routed.call("/p/:pid/info", ["pid"], 5),
      routed.call("/info", ["pid"], 5),
      # no handler location: nothing to compare
      Endpoint.new("/detail", "GET", [Param.new("project", "", "path")]),
    ])
    endpoints.map { |endpoint| path_names.call(endpoint) }.should eq([["team"], ["tenant"], ["pid"], ["pid"], ["project"]])
  end
end
