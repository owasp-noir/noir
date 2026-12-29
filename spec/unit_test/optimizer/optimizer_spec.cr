require "file_utils"
require "../../spec_helper"
require "../../../src/optimizer/optimizer"
require "../../../src/models/endpoint"
require "../../../src/models/logger"

private def tech_endpoint(url : String, method : String, technology : String, path : String, line : Int32 = 1) : Endpoint
  details = Details.new(PathInfo.new(path, line))
  details.technology = technology
  Endpoint.new(url, method, [] of Param, details)
end

# Go programs are counted off the detector's file index, as in a scan.
private def register_files(root : String)
  Dir.glob(File.join(root, "**", "*")) { |file| CodeLocator.instance.register_path(file) if File.file?(file) }
end

describe "EndpointOptimizer" do
  options = create_test_options
  logger = NoirLogger.new(false, false, false, false)

  # Examples below mutate `options` (url, set_pvalue*). Without a reset,
  # `--order random` lets a pvalue example leak `name=FUZZ` into
  # optimize_endpoints assertions that expect the original body value.
  before_each do
    create_test_options.each { |key, value| options[key] = value }
  end

  describe "optimize_endpoints" do
    # Two Ingress rules on different hosts route `/` to one row. The guard
    # one of them declares does not protect the other.
    describe "declared access guards" do
      guarded = ->(url : String, path : String, line : Int32) do
        endpoint = tech_endpoint(url, "GET", "k8s_ingress", path, line)
        endpoint.add_tag(Tag.new("auth", "Protected by ingress-nginx auth-url https://a", Tag.declared_access_tagger("k8s_ingress")))
        endpoint
      end
      auth_tags = ->(endpoint : Endpoint) { endpoint.tags.select { |tag| tag.name == "auth" } }

      it "drops the guard when a declaration of the same technology is open" do
        optimizer = EndpointOptimizer.new(logger, options)
        open = -> { tech_endpoint("/", "GET", "k8s_ingress", "b.yaml", 3) }
        {[guarded.call("/", "a.yaml", 3), open.call], [guarded.call("/", "c.yaml", 3), open.call],
         [guarded.call("/", "a.yaml", 3), open.call, guarded.call("/", "c.yaml", 3)]}.each do |inputs|
          result = optimizer.optimize_endpoints(inputs)
          result.size.should eq(1)
          auth_tags.call(result[0]).should be_empty
        end
      end

      it "keeps the guard when every declaration states one" do
        optimizer = EndpointOptimizer.new(logger, options)
        result = optimizer.optimize_endpoints([guarded.call("/", "a.yaml", 3), guarded.call("/", "c.yaml", 9)])
        result.size.should eq(1)
        auth_tags.call(result[0]).size.should eq(1)
      end

      it "keeps an Ingress guard on the code route it merges into" do
        optimizer = EndpointOptimizer.new(logger, options)
        code = tech_endpoint("/", "GET", "js_express", "app.js", 2)
        ingress = guarded.call("/", "a.yaml", 3)
        ingress.method = "ANY"
        result = optimizer.optimize_endpoints([code, ingress])
        result.size.should eq(1)
        result[0].method.should eq("GET")
        auth_tags.call(result[0]).size.should eq(1)
      end

      # An Ingress rule and an nginx location are both `ANY`; merged, the
      # Ingress guard and TLS would cover the open http nginx route.
      it "keeps an ANY Ingress row apart from another technology's ANY row" do
        optimizer = EndpointOptimizer.new(logger, options)
        build = ->(guard : Bool) do
          ingress = guard ? guarded.call("/only-ingress", "k8s/ingress.yaml", 17) : tech_endpoint("/only-ingress", "ANY", "k8s_ingress", "k8s/ingress.yaml", 17)
          ingress.method = "ANY"
          ingress.protocol = "https"
          nginx = tech_endpoint("/only-ingress", "ANY", "nginx", "nginx/nginx.conf", 4)
          optimizer.optimize_endpoints([ingress, nginx]).map { |e| {e.details.technology.to_s, e.protocol, auth_tags.call(e).size} }.sort!
        end
        build.call(true).should eq([{"k8s_ingress", "https", 1}, {"nginx", "http", 0}])
        build.call(false).should eq([{"k8s_ingress", "https", 0}, {"nginx", "http", 0}])
      end

      it "drops an Ingress guard on a code route an open Envoy route also reaches" do
        optimizer = EndpointOptimizer.new(logger, options)
        ingress = guarded.call("/api", "deploy/ingress.yaml", 3)
        ingress.method = "ANY"
        envoy = tech_endpoint("/api", "ANY", "envoy", "envoy.yaml", 5)
        code = tech_endpoint("/api", "GET", "go_gin", "main.go", 7)
        result = optimizer.optimize_endpoints([ingress, code])
        auth_tags.call(result[0]).size.should eq(1)
        result = optimizer.optimize_endpoints([ingress, envoy, code])
        result.size.should eq(1)
        auth_tags.call(result[0]).should be_empty
      end

      # An Ingress rule or Envoy route is `ANY`: it folds into every method
      # the code serves at its path, with its host, TLS and guard, and stays
      # `ANY` where no code serves the path.
      it "folds an ANY Ingress or Envoy route into each code method at its path" do
        optimizer = EndpointOptimizer.new(logger, options)
        ingress = guarded.call("/users/{id}", "deploy/ingress.yaml", 3)
        ingress.method = "ANY"
        ingress.protocol = "https"
        ingress.add_tag(Tag.new("ingress-host", "api.example.com", "k8s_ingress_analyzer"))
        envoy = tech_endpoint("/users/{id}", "ANY", "envoy", "envoy.yaml", 5)
        envoy.add_tag(Tag.new("auth", "Protected by Envoy jwt_authn", Tag.declared_access_tagger("envoy")))
        lonely = tech_endpoint("/metrics", "ANY", "k8s_ingress", "deploy/ingress.yaml", 9)
        nginx = tech_endpoint("/users/:id", "ANY", "nginx", "nginx.conf", 4)
        code = [tech_endpoint("/users/:id", "GET", "go_gin", "main.go", 7), tech_endpoint("/users/:id", "DELETE", "go_gin", "main.go", 8)]

        result = optimizer.optimize_endpoints([ingress, envoy, lonely, nginx] + code)
        rows = result.map { |e| {e.method, e.url, e.details.technology.to_s, e.protocol} }.sort!
        rows.should eq([
          {"ANY", "/metrics", "k8s_ingress", "http"},
          {"ANY", "/users/:id", "nginx", "http"},
          {"DELETE", "/users/:id", "go_gin", "https"},
          {"GET", "/users/:id", "go_gin", "https"},
        ])
        result.select(&.method.in?("GET", "DELETE")).each do |e|
          auth_tags.call(e).map(&.tagger).sort!.should eq([Tag.declared_access_tagger("envoy"), Tag.declared_access_tagger("k8s_ingress")])
          e.tags.select(&.name.==("ingress-host")).map(&.description).should eq(["api.example.com"])
          e.details.technologies.should contain("envoy")
          e.details.code_paths.map(&.path).sort!.should eq(["deploy/ingress.yaml", "envoy.yaml", "main.go"])
        end
      end

      # Rules at one path that route to different Services front different
      # workloads, and nothing says which of them is the scanned code: none
      # folds into the code route, and each Service keeps its own row, with
      # its own hosts and TLS. Rules for one Service still fold.
      it "keeps Ingress rules for different backend Services apart" do
        optimizer = EndpointOptimizer.new(logger, options)
        rule = ->(host : String, backend : String, tls : Bool) do
          endpoint = tech_endpoint("/", "ANY", "k8s_ingress", "deploy/ingress.yaml", 9)
          endpoint.add_tag(Tag.new("ingress-host", host, "k8s_ingress_analyzer"))
          endpoint.add_tag(Tag.new("ingress-backend", backend, "k8s_ingress_analyzer"))
          endpoint.add_tag(Tag.new("ingress-source", "rule", "k8s_ingress_analyzer"))
          endpoint.protocol = "https" if tls
          endpoint
        end
        code = -> { tech_endpoint("/", "GET", "js_express", "app.js", 3) }
        rows = ->(endpoints : Array(Endpoint)) do
          optimizer.optimize_endpoints(endpoints).map do |e|
            {e.method, e.protocol, e.tags.select(&.name.==("ingress-host")).map(&.description).sort!}
          end.sort!
        end

        two = -> { [rule.call("app.example.test", "app", false), rule.call("tool.example.test", "other-tool", true)] }
        rows.call(two.call + [code.call]).should eq([
          {"ANY", "http", ["app.example.test"]},
          {"ANY", "https", ["tool.example.test"]},
          {"GET", "http", [] of String},
        ])
        rows.call(two.call).should eq([
          {"ANY", "http", ["app.example.test"]},
          {"ANY", "https", ["tool.example.test"]},
        ])

        same = -> { [rule.call("app.example.test", "app", false), rule.call("www.example.test", "app", false)] }
        rows.call(same.call + [code.call]).should eq([{"GET", "http", ["app.example.test", "www.example.test"]}])
        rows.call(same.call).should eq([{"ANY", "http", ["app.example.test", "www.example.test"]}])
      end

      # A defaultBackend never serves a path a rule claims, and a rewrite row
      # is the upstream path: neither competes with the one rule at `/`, and
      # an Envoy route at the path is not held back by Ingress Services.
      it "folds the one Ingress rule at a path past its defaultBackend and rewrites" do
        optimizer = EndpointOptimizer.new(logger, options)
        ingress = ->(backend : String, source : String, host : String) do
          endpoint = tech_endpoint("/", "ANY", "k8s_ingress", "deploy/ingress.yaml", 9)
          endpoint.add_tag(Tag.new("ingress-host", host, "k8s_ingress_analyzer")) unless host.empty?
          endpoint.add_tag(Tag.new("ingress-backend", backend, "k8s_ingress_analyzer"))
          endpoint.add_tag(Tag.new("ingress-source", source, "k8s_ingress_analyzer"))
          endpoint.protocol = "https" unless host.empty?
          endpoint
        end
        result = optimizer.optimize_endpoints([
          ingress.call("default-service", "default-backend", ""),
          ingress.call("app", "rule", "app.example.test"),
          ingress.call("api", "rewrite", "api.example.test"),
          tech_endpoint("/", "GET", "js_express", "app.js", 3),
        ])
        result.size.should eq(1)
        result[0].method.should eq("GET")
        result[0].protocol.should eq("https")
        result[0].tags.select(&.name.==("ingress-host")).map(&.description).sort!.should eq(["api.example.test", "app.example.test"])

        result = optimizer.optimize_endpoints([
          ingress.call("app", "rule", "app.example.test"),
          ingress.call("other-tool", "rule", "tool.example.test"),
          tech_endpoint("/", "ANY", "envoy", "deploy/envoy.yaml", 5),
          tech_endpoint("/", "GET", "js_express", "app.js", 3),
        ])
        result.find! { |e| e.method == "GET" }.details.technologies.should contain("envoy")
      end

      # Each project's own Ingress names its own Service: the two Services at
      # one path are told apart by project, so each still folds.
      it "folds the Ingress of each project for its own Service" do
        optimizer = EndpointOptimizer.new(logger, options)
        temp_dir = File.join(Dir.tempdir, "noir-optimizer-ingress-backend-#{Process.pid}-#{Time.utc.to_unix_ms}")
        begin
          endpoints = %w[api web].flat_map do |name|
            dir = File.join(temp_dir, name)
            Dir.mkdir_p(File.join(dir, "deploy"))
            File.write(File.join(dir, "package.json"), "{}")
            rule = tech_endpoint("/", "ANY", "k8s_ingress", File.join(dir, "deploy/ingress.yaml"), 9)
            rule.add_tag(Tag.new("ingress-backend", name, "k8s_ingress_analyzer"))
            [rule, tech_endpoint("/", "GET", "js_express", File.join(dir, "app.js"), 3)]
          end
          options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
          result = optimizer.optimize_endpoints(endpoints)
          result.map { |e| {e.method, e.tags.select(&.name.==("ingress-backend")).map(&.description)} }.sort!
            .should eq([{"GET", ["api"]}, {"GET", ["web"]}])
        ensure
          options.delete("base")
          FileUtils.rm_rf(temp_dir) if Dir.exists?(temp_dir)
        end
      end

      # In a monorepo an Ingress fronts its own project: it does not land on
      # another project's route at the same path, nor on a manifest-less
      # script's. An unscoped rule can fold into the unscoped script at
      # the same path, while the scoped rule with no match stays ANY.
      it "folds an Ingress only into a route of the project that holds it" do
        optimizer = EndpointOptimizer.new(logger, options)
        temp_dir = File.join(Dir.tempdir, "noir-optimizer-ingress-scope-#{Process.pid}-#{Time.utc.to_unix_ms}")
        api = File.join(temp_dir, "api")
        web = File.join(temp_dir, "web")
        tools = File.join(temp_dir, "tools")

        begin
          {api, web}.each do |dir|
            Dir.mkdir_p(File.join(dir, "deploy"))
            File.write(File.join(dir, "pyproject.toml"), "[project]")
          end
          Dir.mkdir_p(tools)
          options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
          ingress = ->(path : String) { tech_endpoint("/", "ANY", "k8s_ingress", path, 9) }
          code = [
            tech_endpoint("/items", "GET", "python_fastapi", File.join(api, "app.py"), 4),
            tech_endpoint("/", "GET", "python_fastapi", File.join(web, "app.py"), 4),
            tech_endpoint("/", "GET", "python_fastapi", File.join(tools, "server.py"), 4),
          ]
          own = File.join(api, "deploy/ingress.yaml")
          web_own = File.join(web, "deploy/ingress.yaml")
          root = File.join(temp_dir, "deploy/ingress.yaml")

          result = optimizer.optimize_endpoints([ingress.call(own), ingress.call(web_own), ingress.call(root)] + code)
          rows = result.map { |e| {e.method, e.url, e.details.code_paths.map(&.path).sort!} }.sort!
          rows.should eq([
            {"ANY", "/", [own]},
            {"GET", "/", [root, File.join(tools, "server.py")].sort!},
            {"GET", "/", [File.join(web, "app.py"), web_own]},
            {"GET", "/items", [File.join(api, "app.py")]},
          ])
        ensure
          options.delete("base")
          FileUtils.rm_rf(temp_dir) if Dir.exists?(temp_dir)
        end
      end

      it "keeps an Ingress in a project without matching code as its own row" do
        optimizer = EndpointOptimizer.new(logger, options)
        temp_dir = File.join(Dir.tempdir, "noir-optimizer-ingress-infra-#{Process.pid}-#{Time.utc.to_unix_ms}")
        app = File.join(temp_dir, "app")
        infra = File.join(temp_dir, "infra")
        code_file = File.join(app, "index.js")
        rule_file = File.join(infra, "k8s/ingress.yaml")

        begin
          Dir.mkdir_p(File.join(infra, "k8s"))
          Dir.mkdir_p(app)
          scan = -> do
            result = optimizer.optimize_endpoints([
              tech_endpoint("/items", "ANY", "k8s_ingress", rule_file, 3),
              tech_endpoint("/items", "GET", "js_express", code_file, 2),
            ])
            result.map { |e| {e.method, e.details.code_paths.map(&.path).sort!} }
          end

          options["base"] = YAML::Any.new([YAML::Any.new(app), YAML::Any.new(infra)])
          scan.call.sort!.should eq([{"ANY", [rule_file]}, {"GET", [code_file]}])

          File.write(File.join(infra, "requirements.txt"), "")
          options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
          optimizer = EndpointOptimizer.new(logger, options)
          scan.call.sort!.should eq([{"ANY", [rule_file]}, {"GET", [code_file]}])
        ensure
          options.delete("base")
          FileUtils.rm_rf(temp_dir) if Dir.exists?(temp_dir)
        end
      end

      # A generator's global `security` also covers the login route the code
      # serves openly; the code's own guards decide.
      it "drops an OAS security guard once code serves the route" do
        optimizer = EndpointOptimizer.new(logger, options)
        {"openapi.yaml", "z.yaml"}.each do |spec_path|
          spec = tech_endpoint("/login", "POST", "oas3", spec_path, 3)
          spec.add_tag(Tag.new("auth", "Protected by OAS security bearerAuth", Tag.declared_access_tagger("oas3"),
            requires: Access.clauses([[Access::Atom.new(:authenticated)]], "Protected by OAS security bearerAuth")))
          spec.add_tag(Tag.new("anonymous", "OAS security admits anonymous callers", Tag.declared_access_tagger("oas3"),
            requires: Access.clauses([[Access::Atom.new(:anonymous)]], "OAS security admits anonymous callers")))
          result = optimizer.optimize_endpoints([spec, tech_endpoint("/login", "POST", "go_gin", "server.go", 2)])
          result.size.should eq(1)
          result[0].tags.should be_empty
        end
      end

      # The description names schemes, not scopes, so two documents can state
      # one guard text with different requirements. Each documents the calls
      # it routes: a caller either one admits reaches the route.
      it "joins the requirements two OAS documents state for one route" do
        optimizer = EndpointOptimizer.new(logger, options)
        description = "Protected by OAS security oauth"
        documents = {"a.yaml" => "read", "b.yaml" => "write"}.map do |path, scope|
          spec = tech_endpoint("/items", "GET", "oas3", path, 3)
          spec.add_tag(Tag.new("auth", description, Tag.declared_access_tagger("oas3"),
            requires: Access.clauses([[Access::Atom.new(:scope, scope)]], description)))
          spec
        end
        result = optimizer.optimize_endpoints(documents)
        result.size.should eq(1)
        result[0].tags.map(&.description).should eq([description])
        Access.of(result[0]).map(&.to_s).should eq(["(scope:read | scope:write)"])
      end

      it "still refuses anonymous callers when the joined requirement passes the cap" do
        optimizer = EndpointOptimizer.new(logger, options)
        description = "Protected by OAS security oauth"
        documents = {"a.yaml" => %w[a b c], "b.yaml" => %w[d e f]}.map do |path, scopes|
          spec = tech_endpoint("/items", "GET", "oas3", path, 3)
          spec.add_tag(Tag.new("auth", description, Tag.declared_access_tagger("oas3"),
            requires: Access.clauses(scopes.map { |scope| [Access::Atom.new(:scope, scope)] }, description)))
          spec
        end
        result = optimizer.optimize_endpoints(documents)
        result[0].tags.size.should eq(1)
        Access.of(result[0]).map(&.to_s).should eq(["authenticated", "unresolved"])
      end

      it "joins the requirements a Swagger 2 and an OpenAPI 3 document state for one route" do
        optimizer = EndpointOptimizer.new(logger, options)
        build = ->(technology : String, path : String, name : String, atom : Access::Atom) do
          spec = tech_endpoint("/items", "GET", technology, path, 3)
          spec.add_tag(Tag.new(name, "#{technology} guard", Tag.declared_access_tagger(technology), requires: Access.clauses([[atom]], "#{technology} guard")))
          spec
        end
        both = optimizer.optimize_endpoints([build.call("oas2", "swagger.yaml", "auth", Access::Atom.new(:scope, "read")),
                                             build.call("oas3", "openapi.yaml", "auth", Access::Atom.new(:scope, "write"))])
        both[0].tags.map(&.tagger).sort!.should eq([Tag.declared_access_tagger("oas2"), Tag.declared_access_tagger("oas3")])
        Access.cell(Access.of(both[0]), Access::Atom.new(:scope, "read")).should be_true
        Access.cell(Access.of(both[0]), Access::Atom.new(:anonymous)).should be_false

        either = optimizer.optimize_endpoints([build.call("oas3", "openapi.yaml", "auth", Access::Atom.new(:scope, "write")),
                                               build.call("oas2", "swagger.yaml", "anonymous", Access::Atom.new(:anonymous))])
        either[0].tags.map(&.name).sort!.should eq(["anonymous", "auth"])
        Access.cell(Access.of(either[0]), Access::Atom.new(:anonymous)).should be_true
      end
    end

    # `/` before `(^/a$)|(^/b$)` is a regex nothing matches.
    # An `.htaccess` RewriteRule `^api/(.*)$` or `^(api|v1)/(.*)$` is still a
    # rooted path.
    it "does not root a regex alternation but roots other regexes" do
      optimizer = EndpointOptimizer.new(logger, options)
      rows = {"(^/a$)|(^/b$)", "(^/a/(.+)/x$)", "(api|v1)/(.*)", "(admin)/users", "api/(.*)", "a|b"}.map_with_index do |url, i|
        endpoint = tech_endpoint(url, "ANY", "apache_httpd", ".htaccess", i + 1)
        endpoint.kind = "regex"
        endpoint
      end
      plain = tech_endpoint("items", "GET", "nginx", "nginx.conf", 9)
      optimizer.optimize_endpoints(rows.to_a + [plain]).map(&.url).should eq(["(^/a$)|(^/b$)", "(^/a/(.+)/x$)", "/(api|v1)/(.*)", "/(admin)/users", "/api/(.*)", "a|b", "/items"])
    end

    it "folds an AI endpoint into the static route under a different param spelling" do
      optimizer = EndpointOptimizer.new(logger, options)
      static = tech_endpoint("/users/:id", "GET", "js_express", "server.js", 4)
      ai = Endpoint.new("/users/{id}", "GET", [Param.new("id", "", "path"), Param.new("q", "", "query")], Details.new(PathInfo.new("server.js")))
      ai_details = ai.details
      ai_details.technology = "ai"
      ai.details = ai_details
      login_ai = Endpoint.new("/login", "POST", [] of Param, ai_details)
      login = tech_endpoint("/login", "POST", "js_express", "server.js", 5)
      other_ai = Endpoint.new("/only/ai", "GET", [] of Param, ai_details)
      files = tech_endpoint("/files/*filepath", "GET", "go_gin", "main.go", 9)
      files_ai = Endpoint.new("https://api.example.com/files/{filepath}", "GET", [] of Param, Details.new(PathInfo.new("handlers.go", 3)))
      files_ai_details = files_ai.details
      files_ai_details.technology = "ai"
      files_ai.details = files_ai_details

      result = optimizer.optimize_endpoints([ai, static, login_ai, login, other_ai, files, files_ai])
      result.size.should eq(4)
      result.find!(&.url.==("/files/*filepath")).details.code_paths.map(&.path).should eq(["main.go", "handlers.go"])
      user = result.find!(&.url.==("/users/:id"))
      user.details.technology.should eq("js_express")
      user.details.technologies.should eq(["ai", "js_express"])
      user.details.code_paths.map(&.line).should eq([4])
      user.params.map(&.name).should eq(["q"])
      result.find!(&.url.==("/login")).details.technology.should eq("js_express")
      result.find!(&.url.==("/login")).details.code_paths.size.should eq(1)
      result.find!(&.url.==("/only/ai")).details.technology.should eq("ai")
    end

    it "removes duplicated endpoints" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/api/users", "GET"),
        Endpoint.new("/api/users", "GET"), # duplicate
        Endpoint.new("/api/users", "POST"),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result.size.should eq(2)
      result[0].method.should eq("GET")
      result[1].method.should eq("POST")
    end

    it "merges one route spelled with different placeholder syntaxes" do
      optimizer = EndpointOptimizer.new(logger, options)
      express = tech_endpoint("/items/:itemId/:sub", "GET", "js_express", "/app/app.js", 3)
      express.params << Param.new("itemId", "", "path")
      spec = tech_endpoint("/items/{item_id}/{s}", "GET", "oas3", "/app/openapi.json")
      spec.params << Param.new("item_id", "", "path")
      spec.params << Param.new("q", "", "query")
      endpoints = [
        express,
        spec,
        tech_endpoint("/items/<int:pk>/<sub>", "GET", "python_flask", "/app/app.py"),
        tech_endpoint("/items/new/:sub", "GET", "js_express", "/app/app.js", 4),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result.map(&.url).sort!.should eq(["/items/:itemId/:sub", "/items/new/:sub"])
      merged = result.find!(&.url.==("/items/:itemId/:sub"))
      # The loser's path params name slots the winner's URL does not have.
      merged.params.map(&.name).should eq(["itemId", "q"])
    end

    it "matches a literal empty slot with a normalized interpolation across technologies" do
      optimizer = EndpointOptimizer.new(logger, options)
      code = tech_endpoint("/items/${record.id}", "GET", "js_express", "/app/app.js")
      spec = tech_endpoint("/items/{}", "GET", "oas3", "/app/openapi.json")

      result = optimizer.optimize_endpoints([code, spec])
      result.map(&.url).should eq(["/items/{id}"])
      result.first.details.technologies.should eq(["js_express", "oas3"])
    end

    it "keeps one analyzer's differently-named placeholders apart" do
      optimizer = EndpointOptimizer.new(logger, options)
      result = optimizer.optimize_endpoints([
        tech_endpoint("/users/{id}", "GET", "php_laravel", "/app/routes/web.php"),
        tech_endpoint("/users/{user}", "GET", "php_laravel", "/app/routes/api.php"),
      ])
      result.map(&.url).sort!.should eq(["/users/{id}", "/users/{user}"])
    end

    it "merges a spec's required slot with the code's optional one" do
      optimizer = EndpointOptimizer.new(logger, options)
      result = optimizer.optimize_endpoints([
        tech_endpoint("/play/{songId}/{transcode}", "GET", "oas3", "/app/api-docs/api.yaml"),
        tech_endpoint("/play/{songId}/{transcode?}", "GET", "php_laravel", "/app/routes/web.php"),
      ])
      result.map(&.url).should eq(["/play/{songId}/{transcode?}"])
      result[0].details.technology.should eq("php_laravel")
    end

    it "does not unify placeholders that split one technology's routes" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        tech_endpoint("/users/:id", "GET", "js_express", "/app/app.js", 3),
        tech_endpoint("/users/:username", "GET", "js_express", "/app/app.js", 7),
        tech_endpoint("/users/:id", "GET", "js_express", "/app/app.js", 9),
        tech_endpoint("/users/{userId}", "GET", "oas3", "/app/openapi.json"),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result.map(&.url).sort!.should eq(["/users/:id", "/users/:username", "/users/{userId}"])
      result.find!(&.url.==("/users/:username")).details.code_paths.map(&.line).should eq([7])
    end

    # chi/gorilla `{id:[0-9]+}` and stdlib net/http `{id}` are one route.
    # `chi/` sorts before `stdlib/`, so first-wins used to keep the chi
    # spelling and still tag `go_http` — a pattern Go 1.22 ServeMux rejects.
    # benhoyt/go-routing registers the same handlers both ways.
    it "drops a regex constraint a merged code route does not carry" do
      optimizer = EndpointOptimizer.new(logger, options)
      route = "/api/widgets/{slug}/parts/%s/update"
      chi = tech_endpoint(route % "{id:[0-9]+}", "POST", "go_chi", "chi/route.go", 11)
      chi.params << Param.new("slug", "", "path")
      chi.params << Param.new("id", "", "path")
      mux = tech_endpoint(route % "{id:[0-9]+}", "POST", "go_mux", "mux/route.go", 8)
      http = tech_endpoint(route % "{id}", "POST", "go_http", "stdlib/route.go", 7)
      http.params << Param.new("id", "", "path")
      http.params << Param.new("limit", "", "query")

      result = optimizer.optimize_endpoints([chi, mux, http])
      result.size.should eq(1)
      result[0].url.should eq(route % "{id}")
      result[0].details.technology.should eq("go_chi")
      result[0].details.technologies.should eq(["go_chi", "go_http", "go_mux"])
      result[0].details.code_paths.map(&.path).should eq(["chi/route.go", "mux/route.go", "stdlib/route.go"])
      result[0].params.map(&.name).should eq(["slug", "id", "limit"])

      # The unconstrained registration sorting first stays unconstrained.
      http_first = tech_endpoint(route % "{id}", "POST", "go_http", "a_stdlib/route.go")
      chi_later = tech_endpoint(route % "{id:[0-9]+}", "POST", "go_chi", "z_chi/route.go")
      reversed = optimizer.optimize_endpoints([http_first, chi_later])
      reversed.size.should eq(1)
      reversed[0].url.should eq(route % "{id}")
      reversed[0].details.technologies.should eq(["go_chi", "go_http"])
    end

    it "keeps a regex constraint when the only bare spelling is a specification" do
      optimizer = EndpointOptimizer.new(logger, options)
      spec = tech_endpoint("/items/{id}", "GET", "oas3", "openapi.yaml")
      laravel = tech_endpoint("/items/{id:[0-9]+}", "GET", "php_laravel", "routes/web.php")

      result = optimizer.optimize_endpoints([spec, laravel])
      result.size.should eq(1)
      result[0].url.should eq("/items/{id:[0-9]+}")
      result[0].details.technology.should eq("php_laravel")
      result[0].details.technologies.should eq(["oas3", "php_laravel"])

      # The document sorting first is promoted onto the code spelling.
      spec_first = tech_endpoint("/items/{id}", "GET", "oas3", "a.yaml")
      code_later = tech_endpoint("/items/{id:[0-9]+}", "GET", "go_chi", "z.go")
      promoted = optimizer.optimize_endpoints([spec_first, code_later])
      promoted.map(&.url).should eq(["/items/{id:[0-9]+}"])
      promoted[0].details.technologies.should eq(["go_chi", "oas3"])
    end

    it "keeps the winner's constraint when every code spelling is constrained" do
      optimizer = EndpointOptimizer.new(logger, options)
      result = optimizer.optimize_endpoints([
        tech_endpoint("/users/{id:[0-9]+}", "GET", "go_chi", "chi.go"),
        tech_endpoint("/users/{id:\\d+}", "GET", "go_mux", "mux.go"),
      ])
      result.size.should eq(1)
      result[0].url.should eq("/users/{id:[0-9]+}")
      result[0].details.technologies.should eq(["go_chi", "go_mux"])
    end

    # The constraint is what splits these chi routes. A stdlib `{type}`
    # beside them must not pull both into one unconstrained endpoint.
    it "does not merge chi routes a constraint splits into a stdlib wildcard" do
      optimizer = EndpointOptimizer.new(logger, options)
      result = optimizer.optimize_endpoints([
        tech_endpoint("/repos/{type:issues}", "GET", "go_chi", "chi/route.go", 1),
        tech_endpoint("/repos/{type:pulls}", "GET", "go_chi", "chi/route.go", 2),
        tech_endpoint("/repos/{type}", "GET", "go_http", "stdlib/route.go"),
      ])
      result.map(&.url).sort!.should eq(["/repos/{type:issues}", "/repos/{type:pulls}", "/repos/{type}"])
    end

    it "keeps QUERY endpoints instead of downgrading them to GET" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/api/search", "QUERY"),
        Endpoint.new("/api/search", "query"), # same endpoint, lowercase verb
        Endpoint.new("/api/search", "GET"),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result.map(&.method).sort!.should eq(["GET", "QUERY"])
    end

    # An analyzer that can tell a param exists but not what it is called
    # (`request.getCookies()` hands back the whole jar) used to stand that
    # in with an empty name, and every builder rendered the hole:
    # `curl --cookie '='`, an empty `└──` node in plain output, and a
    # `{"name": "", "in": "cookie"}` entry that makes the OAS document
    # invalid. Unsendable names are dropped here alongside spaced ones.
    it "drops params whose name is blank or contains a space" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/test", "GET", [
          Param.new("", "", "cookie"),
          Param.new("   ", "", "query"),
          Param.new("two words", "", "query"),
          Param.new("session_id", "", "cookie"),
        ]),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result[0].params.map(&.name).should eq(["session_id"])
    end

    # `push_param` / `merge_params` / the graphql merges all dedup on
    # (name, param_type), and `params_to_hash` collapses on it regardless —
    # but an analyzer that appends straight to `params` bypasses all of them,
    # and the duplicate reached the report as two conflicting values for one
    # field (`-H 'Host: a' -H 'Host: b'`).
    it "collapses repeated (name, param_type) params, first value wins" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/test", "GET", [
          Param.new("Host", "api.example.com", "header"),
          Param.new("Host", "internal.example.com", "header"),
          # Same name in a different bucket is a different param and stays.
          Param.new("Host", "query-value", "query"),
        ]),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result[0].params.map { |p| {p.name, p.value, p.param_type} }.should eq([
        {"Host", "api.example.com", "header"},
        {"Host", "query-value", "query"},
      ])
    end

    it "collapses body aliases into one canonical JSON param" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/test", "POST", [
          Param.new("name", "from-body", "body"),
          Param.new("name", "from-json", "json"),
        ]),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result[0].params.map { |param| {param.name, param.value, param.param_type, param.request_type} }.should eq([
        {"name", "from-body", "body", "json"},
      ])
    end

    it "collapses body aliases when duplicate endpoints are merged" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/test", "POST", [Param.new("name", "from-body", "body")]),
        Endpoint.new("/test", "POST", [Param.new("name", "from-json", "json")]),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result.size.should eq(1)
      result[0].params.map { |param| {param.name, param.value, param.param_type, param.request_type} }.should eq([
        {"name", "from-body", "body", "json"},
      ])
    end

    it "collapses body aliases when duplicate GraphQL operations are merged" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/graphql#Mutation.update", "POST", [Param.new("input", "from-body", "body")]),
        Endpoint.new("/graphql#Mutation.update", "POST", [Param.new("input", "from-json", "json")]),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result.size.should eq(1)
      result[0].params.map { |param| {param.name, param.value, param.param_type, param.request_type} }.should eq([
        {"input", "from-body", "body", "json"},
      ])
    end

    it "keeps extension methods distinct from GET and merges their case variants" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/test", "INVALID_METHOD"),
        Endpoint.new("/test", "GET"),
        Endpoint.new("/test", "propfind", [Param.new("depth", "", "header")]),
        Endpoint.new("/test", "PROPFIND", [Param.new("fields", "", "query")]),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result.map(&.method).sort!.should eq(["GET", "INVALID_METHOD", "PROPFIND"])
      result.find!(&.method.==("PROPFIND")).params.map(&.name).sort!.should eq(["depth", "fields"])
      result.find!(&.method.==("GET")).params.should be_empty
    end

    it "accepts RFC 9110 token punctuation and digits" do
      method = "x-09!#$%&'*+.^_`|~"
      result = EndpointOptimizer.new(logger, options).optimize_endpoints([Endpoint.new("/test", method)])
      result.first.method.should eq(method.upcase)
      result.first.resolution.should be_nil
    end

    it "reports malformed methods as unresolved alongside real routes" do
      optimizer = EndpointOptimizer.new(logger, options)
      ["", " GET", "GET\n", "get/post", "ſend"].each do |method|
        malformed = Endpoint.new("/test", method, [Param.new("input", "", "query")])
        malformed.resolution = {"handler" => Endpoint::RESOLUTION_HEURISTIC}
        result = optimizer.optimize_endpoints([malformed, Endpoint.new("/test", "GET")])

        result.map(&.method).sort!.should eq(["GET", "UNKNOWN METHOD"])
        unresolved = result.find!(&.method.==("UNKNOWN METHOD"))
        unresolved.params.map(&.name).should eq(["input"])
        unresolved.resolution.should eq({"handler" => "heuristic", "method" => "unresolved"})
      end
    end

    it "preserves ANY as a valid HTTP method" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/test", "ANY"),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result[0].method.should eq("ANY")
    end

    it "canonicalizes valid methods to upper case" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/test", "get"),
        Endpoint.new("/test", "Post"),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      # Assert the set, not the sequence: `optimize_endpoints` orders by
      # source location, which these path-less fixtures don't have.
      result.map(&.method).sort!.should eq(["GET", "POST"])
    end

    it "deduplicates endpoints whose methods differ only in case" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/api/users", "get"),
        Endpoint.new("/api/users", "GET"), # same endpoint, different casing
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result.size.should eq(1)
      result[0].method.should eq("GET")
    end

    it "merges callees and code paths from duplicated endpoints" do
      optimizer = EndpointOptimizer.new(logger, options)
      interface_endpoint = Endpoint.new(
        "/api/users", "GET", Details.new(PathInfo.new("UserApi.kt", 10))
      )
      implementation_endpoint = Endpoint.new(
        "/api/users", "GET", Details.new(PathInfo.new("UserController.kt", 20))
      )
      implementation_endpoint.push_callee(Callee.new("service.list", path: "UserController.kt", line: 21))

      result = optimizer.optimize_endpoints([interface_endpoint, implementation_endpoint])

      result.size.should eq(1)
      result[0].callees.map(&.name).should eq(["service.list"])
      result[0].details.code_paths.map(&.path).should eq(["UserApi.kt", "UserController.kt"])
    end

    {"kotlin_spring", "java_spring", "js_express", "go_gin"}.each do |technology|
      it "keeps identical #{technology} endpoints from separate build modules distinct" do
        optimizer = EndpointOptimizer.new(logger, options)
        temp_dir = File.join(Dir.tempdir, "noir-optimizer-modules-#{Process.pid}-#{Time.utc.to_unix_ms}")
        module_a = File.join(temp_dir, "data-r2dbc")
        module_b = File.join(temp_dir, "webclient")
        controller_a = File.join(module_a, "src/main/kotlin/com/example/demo/PostController.kt")
        controller_b = File.join(module_b, "src/main/kotlin/com/example/demo/PostController.kt")

        begin
          Dir.mkdir_p(File.dirname(controller_a))
          Dir.mkdir_p(File.dirname(controller_b))
          File.write(File.join(module_a, "pom.xml"), "<project></project>")
          File.write(File.join(module_b, "pom.xml"), "<project></project>")
          File.write(controller_a, "class PostController")
          File.write(controller_b, "class PostController")

          endpoint_a = Endpoint.new("/posts", "GET", Details.new(PathInfo.new(controller_a, 12)))
          endpoint_b = Endpoint.new("/posts", "GET", Details.new(PathInfo.new(controller_b, 18)))
          endpoint_a.details.technology = technology
          endpoint_b.details.technology = technology
          endpoint_a.push_callee(Callee.new("postRepository.findAll", path: controller_a, line: 13))
          endpoint_b.push_callee(Callee.new("client.get", path: controller_b, line: 19))

          result = optimizer.optimize_endpoints([endpoint_a, endpoint_b])

          result.size.should eq(2)
          result.map(&.details.code_paths.size).should eq([1, 1])
          result.flat_map(&.callees.map(&.name)).sort!.should eq(["client.get", "postRepository.findAll"])
        ensure
          FileUtils.rm_rf(temp_dir) if Dir.exists?(temp_dir)
        end
      end
    end

    describe "details.project" do
      it "names each monorepo app relative to the scan base and keeps the same route apart" do
        optimizer = EndpointOptimizer.new(logger, options)
        temp_dir = File.join(Dir.tempdir, "noir-optimizer-project-#{Process.pid}-#{Time.utc.to_unix_ms}")
        orders = File.join(temp_dir, "services/orders")
        users = File.join(temp_dir, "services/users")

        begin
          {orders, users}.each do |dir|
            Dir.mkdir_p(dir)
            File.write(File.join(dir, "pyproject.toml"), "[project]")
            File.write(File.join(dir, "app.py"), "")
          end
          options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])

          result = optimizer.optimize([
            tech_endpoint("/items", "POST", "python_flask", File.join(users, "app.py"), 4),
            tech_endpoint("/items", "POST", "python_flask", File.join(orders, "app.py"), 4),
          ])

          result.map(&.details.project).should eq(["services/orders", "services/users"])
        ensure
          options.delete("base")
          FileUtils.rm_rf(temp_dir) if Dir.exists?(temp_dir)
        end
      end

      it "leaves it empty for a single project at the scan base, a spec and a manifest-less source" do
        optimizer = EndpointOptimizer.new(logger, options)
        temp_dir = File.join(Dir.tempdir, "noir-optimizer-project-base-#{Process.pid}-#{Time.utc.to_unix_ms}")
        loose = File.join(temp_dir, "loose")

        begin
          Dir.mkdir_p(loose)
          File.write(File.join(temp_dir, "pyproject.toml"), "[project]")
          File.write(File.join(temp_dir, "app.py"), "")
          File.write(File.join(temp_dir, "openapi.yaml"), "")
          options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])

          result = optimizer.optimize([
            tech_endpoint("/a", "GET", "python_flask", File.join(temp_dir, "app.py")),
            tech_endpoint("/b", "GET", "oas3", File.join(temp_dir, "openapi.yaml")),
          ])
          result.map(&.details.project).should eq(["", ""])

          # A manifest above the base is the directory the user stepped out of,
          # not a project of this scan.
          options["base"] = YAML::Any.new([YAML::Any.new(loose)])
          optimizer.optimize([tech_endpoint("/c", "GET", "python_flask", File.join(temp_dir, "app.py"))]).first.details.project.should eq("")
        ensure
          options.delete("base")
          FileUtils.rm_rf(temp_dir) if Dir.exists?(temp_dir)
        end
      end
    end

    it "keeps handlers with different request conditions apart" do
      optimizer = EndpointOptimizer.new(logger, options)
      build = ->(line : Int32, conditions : Array(Param)) do
        endpoint = Endpoint.new("/gate/reset", "GET", conditions, Details.new(PathInfo.new("GateController.java", line)))
        endpoint.details.technology = "java_spring"
        endpoint.route_conditions = conditions
        endpoint
      end
      ticket = [Param.new("ticket", "", "query")]

      result = optimizer.optimize_endpoints([
        build.call(7, [] of Param),
        build.call(10, ticket),
        build.call(13, [Param.new("relink", "", "query")]),
        build.call(16, ticket),
      ])

      result.map { |endpoint| {endpoint.params.map(&.name), endpoint.details.code_paths.map(&.line)} }.should eq([
        {[] of String, [7]},
        {["ticket"], [10, 16]},
        {["relink"], [13]},
      ])
    end

    it "keeps the programs of a multi-program Go module distinct, and merges within one program" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-gomulti-#{Process.pid}-#{Time.utc.to_unix_ms}")
      upload_single = File.join(temp_dir, "upload-file/single/main.go")
      upload_multi = File.join(temp_dir, "upload-file/multiple/main.go")
      helper = File.join(temp_dir, "upload-file/multiple/routes.go")

      begin
        {upload_single, upload_multi}.each do |main|
          Dir.mkdir_p(File.dirname(main))
          File.write(main, "// license\npackage main\n\nfunc main() {}\n")
        end
        File.write(helper, "package main\n\nfunc routes() {}\n")
        File.write(File.join(temp_dir, "go.mod"), "module example.com/examples\n")
        register_files(temp_dir)

        a = tech_endpoint("/upload", "POST", "go_gin", upload_single, 15)
        b = tech_endpoint("/upload", "POST", "go_gin", upload_multi, 15)
        c = tech_endpoint("/upload", "POST", "go_gin", helper, 3)

        result = optimizer.optimize_endpoints([a, b, c])
        result.size.should eq(2)
        paths = result.map(&.details.code_paths.map(&.path).sort!)
        paths.should contain([upload_single])
        paths.should contain([upload_multi, helper].sort!)
      ensure
        CodeLocator.instance.reset_files
        FileUtils.rm_rf(temp_dir)
      end
    end

    describe "Python apps sharing one manifest" do
      py_endpoint = ->(url : String, technology : String, path : String, param : String) do
        endpoint = tech_endpoint(url, "POST", technology, path, 9)
        endpoint.params = [Param.new(param, "", "json")]
        endpoint
      end

      it "keeps two FastAPI apps that serve the same route apart" do
        optimizer = EndpointOptimizer.new(logger, options)
        temp_dir = File.join(Dir.tempdir, "noir-optimizer-pyapps-#{Process.pid}-#{Time.utc.to_unix_ms}")
        web = File.join(temp_dir, "services/web/pkg_web/app.py")
        web_router = File.join(temp_dir, "services/web/pkg_web/routers/items.py")
        jobs = File.join(temp_dir, "services/jobs/pkg_jobs/server.py")

        begin
          {web, web_router, jobs}.each { |file| Dir.mkdir_p(File.dirname(file)) }
          File.write(web, "from fastapi import FastAPI\n\napp = FastAPI()\n")
          File.write(web_router, "from fastapi import APIRouter\n\nrouter = APIRouter()\n")
          File.write(jobs, "import fastapi\n\napp: fastapi.FastAPI = fastapi.FastAPI(title=\"jobs\")\n")
          File.write(File.join(temp_dir, "pyproject.toml"), "[project]\nname = \"demo\"\n")
          register_files(temp_dir)
          options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])

          result = optimizer.optimize_endpoints([
            py_endpoint.call("/api/lookup", "python_fastapi", web, "term"),
            py_endpoint.call("/api/items", "python_fastapi", web_router, "name"),
            py_endpoint.call("/api/lookup", "python_fastapi", jobs, "source_ref"),
          ])

          result.map { |endpoint| {endpoint.url, endpoint.params.map(&.name), endpoint.details.project} }.sort!.should eq([
            {"/api/items", ["name"], "services/web/pkg_web"},
            {"/api/lookup", ["source_ref"], "services/jobs/pkg_jobs"},
            {"/api/lookup", ["term"], "services/web/pkg_web"},
          ])
        ensure
          options.delete("base")
          CodeLocator.instance.reset_files
          FileUtils.rm_rf(temp_dir)
        end
      end

      it "keeps two Flask apps under one requirements.txt apart, a factory-built one included" do
        optimizer = EndpointOptimizer.new(logger, options)
        temp_dir = File.join(Dir.tempdir, "noir-optimizer-pyflask-#{Process.pid}-#{Time.utc.to_unix_ms}")
        first = File.join(temp_dir, "a/app.py")
        second = File.join(temp_dir, "b/__init__.py")
        second_view = File.join(temp_dir, "b/views/search.py")

        begin
          {first, second, second_view}.each { |file| Dir.mkdir_p(File.dirname(file)) }
          File.write(first, "from flask import Flask\napp = Flask(__name__)\n")
          File.write(second, "from flask import Flask\n\ndef create_app():\n    app = Flask(__name__)\n    return app\n")
          File.write(second_view, "from flask import Blueprint\nbp = Blueprint(\"search\", __name__)\n")
          File.write(File.join(temp_dir, "requirements.txt"), "flask\n")
          register_files(temp_dir)

          result = optimizer.optimize_endpoints([
            py_endpoint.call("/search", "python_flask", first, "alpha"),
            py_endpoint.call("/search", "python_flask", second_view, "beta"),
          ])

          result.map(&.params.map(&.name)).sort!.should eq([["alpha"], ["beta"]])
        ensure
          CodeLocator.instance.reset_files
          FileUtils.rm_rf(temp_dir)
        end
      end

      it "keeps one app whole: routers in many files, a mounted sub-app, a test app and a hidden copy" do
        optimizer = EndpointOptimizer.new(logger, options)
        temp_dir = File.join(Dir.tempdir, "noir-optimizer-pyone-#{Process.pid}-#{Time.utc.to_unix_ms}")
        main = File.join(temp_dir, "demo/main.py")
        nested = File.join(temp_dir, "demo/routers/orders.py")
        sibling = File.join(temp_dir, "routes/orders.py")
        sub_app = File.join(temp_dir, "demo/admin/app.py")
        test_app = File.join(temp_dir, "test_app.py")
        copy = File.join(temp_dir, ".snapshot/demo/main.py")

        begin
          {main, nested, sibling, sub_app, copy}.each { |file| Dir.mkdir_p(File.dirname(file)) }
          File.write(main, "from fastapi import FastAPI\napp = FastAPI()\n")
          File.write(nested, "from fastapi import APIRouter\nrouter = APIRouter()\n")
          File.write(sibling, "from fastapi import APIRouter\nrouter = APIRouter()\n")
          File.write(sub_app, "from fastapi import FastAPI\nadmin = FastAPI()\n")
          File.write(test_app, "from fastapi import FastAPI\napp = FastAPI()\n")
          File.write(copy, "from fastapi import FastAPI\napp = FastAPI()\n")
          File.write(File.join(temp_dir, "pyproject.toml"), "[project]\nname = \"demo\"\n")
          register_files(temp_dir)
          CodeLocator.instance.register_path(copy) # the glob skips dot dirs
          options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])

          result = optimizer.optimize_endpoints([
            py_endpoint.call("/orders", "python_fastapi", nested, "item"),
            py_endpoint.call("/orders", "python_fastapi", sibling, "note"),
            py_endpoint.call("/health", "python_fastapi", main, "probe"),
            py_endpoint.call("/health", "python_fastapi", copy, "probe"),
            py_endpoint.call("/backoffice/widgets", "python_fastapi", sub_app, "name"),
          ])

          result.map { |endpoint| {endpoint.url, endpoint.params.map(&.name).sort!, endpoint.details.project} }.sort!.should eq([
            {"/backoffice/widgets", ["name"], ""},
            {"/health", ["probe"], ""},
            {"/orders", ["item", "note"], ""},
          ])
        ensure
          options.delete("base")
          CodeLocator.instance.reset_files
          FileUtils.rm_rf(temp_dir)
        end
      end
    end

    it "reads a Go package clause whose 4 KB head ends inside a multibyte character" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-goutf8-#{Process.pid}-#{Time.utc.to_unix_ms}")
      single = File.join(temp_dir, "single/main.go")
      multi = File.join(temp_dir, "multiple/main.go")

      begin
        {single, multi}.each do |main|
          Dir.mkdir_p(File.dirname(main))
          # 17 bytes, then 3-byte characters: byte 4096 falls inside one.
          File.write(main, "package main\n\n// #{"가" * 1400}\nfunc main() {}\n")
        end
        File.write(File.join(temp_dir, "go.mod"), "module example.com/examples\n")
        register_files(temp_dir)

        a = tech_endpoint("/upload", "POST", "go_gin", single, 15)
        b = tech_endpoint("/upload", "POST", "go_gin", multi, 15)
        optimizer.optimize_endpoints([a, b]).size.should eq(2)
      ensure
        CodeLocator.instance.reset_files
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "finds a Go package clause below a license header longer than 4 KB" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-golonghead-#{Process.pid}-#{Time.utc.to_unix_ms}")
      single = File.join(temp_dir, "single/main.go")
      multi = File.join(temp_dir, "multiple/main.go")

      begin
        {single, multi}.each do |main|
          Dir.mkdir_p(File.dirname(main))
          # 4203-byte header: byte 4096 falls inside a `€`, and the clause after it.
          File.write(main, "// #{"€" * 1400}\npackage main\n\nfunc main() {}\n")
        end
        File.write(File.join(temp_dir, "go.mod"), "module example.com/examples\n")
        register_files(temp_dir)

        a = tech_endpoint("/upload", "POST", "go_gin", single, 15)
        b = tech_endpoint("/upload", "POST", "go_gin", multi, 15)
        optimizer.optimize_endpoints([a, b]).size.should eq(2)
      ensure
        CodeLocator.instance.reset_files
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "finds the root manifest of a `-b .` scan, whose paths start with ./" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-godot-#{Process.pid}-#{Time.utc.to_unix_ms}")

      begin
        {"cmd/a", "cmd/b"}.each do |dir|
          Dir.mkdir_p(File.join(temp_dir, dir))
          File.write(File.join(temp_dir, dir, "main.go"), "package main\n\nfunc main() {}\n")
        end
        File.write(File.join(temp_dir, "go.mod"), "module example.com/multi\n")

        Dir.cd(temp_dir) do
          register_files(".")
          a = tech_endpoint("/upload", "POST", "go_gin", "./cmd/a/main.go", 8)
          b = tech_endpoint("/upload", "POST", "go_gin", "./cmd/b/main.go", 8)
          optimizer.optimize_endpoints([a, b]).size.should eq(2)
        end
      ensure
        CodeLocator.instance.reset_files
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "does not scope a source by a manifest above the scan base" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-abovebase-#{Process.pid}-#{Time.utc.to_unix_ms}")
      base = File.join(temp_dir, "fixtures")

      begin
        Dir.mkdir_p(File.join(base, "kemal/src"))
        Dir.mkdir_p(File.join(base, "sinatra"))
        File.write(File.join(temp_dir, "shard.yml"), "name: checkout\n")
        File.write(File.join(base, "kemal/shard.yml"), "name: app\n")
        options["base"] = YAML::Any.new([YAML::Any.new(base)])

        # The Sinatra app is unscoped and remains distinct from the scoped
        # Kemal app. The checkout manifest sits above the scan base.
        result = optimizer.optimize_endpoints([
          tech_endpoint("/", "GET", "crystal_kemal", File.join(base, "kemal/src/app.cr")),
          tech_endpoint("/", "GET", "ruby_sinatra", File.join(base, "sinatra/app.rb")),
        ])
        result.size.should eq(2)
        result.find! { |endpoint| endpoint.details.technology == "ruby_sinatra" }.details.origins.first.project.should be_nil
      ensure
        options.delete("base")
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "splits the programs of a `-b module/cmd` scan, whose go.mod is above the base" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-gocmdbase-#{Process.pid}-#{Time.utc.to_unix_ms}")
      base = File.join(temp_dir, "cmd")

      begin
        {"a", "b"}.each do |dir|
          Dir.mkdir_p(File.join(base, dir))
          File.write(File.join(base, dir, "main.go"), "package main\n\nfunc main() {}\n")
        end
        File.write(File.join(temp_dir, "go.mod"), "module example.com/multi\n")
        register_files(temp_dir)
        options["base"] = YAML::Any.new([YAML::Any.new(base)])

        a = tech_endpoint("/upload", "POST", "go_gin", File.join(base, "a/main.go"), 8)
        b = tech_endpoint("/upload", "POST", "go_gin", File.join(base, "b/main.go"), 8)
        optimizer.optimize_endpoints([a, b]).size.should eq(2)
      ensure
        options.delete("base")
        CodeLocator.instance.reset_files
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "keeps two scan bases apart when their manifests sit above them" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-siblingbases-#{Process.pid}-#{Time.utc.to_unix_ms}")
      bases = ["a", "b"].map { |app| File.join(temp_dir, app, "src") }

      begin
        bases.each do |base|
          Dir.mkdir_p(base)
          File.write(File.join(File.dirname(base), "package.json"), "{}")
        end
        options["base"] = YAML::Any.new(bases.map { |base| YAML::Any.new(base) })

        a = tech_endpoint("/login", "POST", "js_express", File.join(bases[0], "app.js"), 3)
        b = tech_endpoint("/login", "POST", "js_express", File.join(bases[1], "app.js"), 3)
        optimizer.optimize_endpoints([a, b]).size.should eq(2)
      ensure
        options.delete("base")
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "preserves the rows across independent bases and scopes an explicitly scanned nested base" do
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-otherbase-#{Process.pid}-#{Time.utc.to_unix_ms}")
      nb = File.join(temp_dir, "nb")
      other = File.join(temp_dir, "other")

      begin
        Dir.mkdir_p(File.join(nb, "web"))
        Dir.mkdir_p(File.join(nb, "sub"))
        Dir.mkdir_p(other)
        File.write(File.join(nb, "web/package.json"), "{}")
        File.write(File.join(other, "package.json"), "{}")

        counts = [[nb], [nb, other], [nb, File.join(nb, "sub")]].map do |bases|
          options["base"] = YAML::Any.new(bases.map { |base| YAML::Any.new(base) })
          EndpointOptimizer.new(logger, options).optimize_endpoints([
            tech_endpoint("/x", "GET", "js_express", File.join(nb, "server.js"), 2),
            tech_endpoint("/x", "GET", "js_express", File.join(nb, "web/server.js"), 2),
            tech_endpoint("/x", "GET", "js_express", File.join(nb, "sub/server.js"), 2),
            tech_endpoint("/x", "GET", "oas3", File.join(nb, "openapi.yaml"), 4),
          ]).size
        end
        counts.should eq([2, 2, 3])
      ensure
        options.delete("base")
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "does not count a Go program the scan excluded" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-goexcluded-#{Process.pid}-#{Time.utc.to_unix_ms}")
      tool = File.join(temp_dir, "tool/main.go")

      begin
        {"tool", "vendored"}.each do |dir|
          Dir.mkdir_p(File.join(temp_dir, dir))
          File.write(File.join(temp_dir, dir, "main.go"), "package main\n\nfunc main() {}\n")
        end
        File.write(File.join(temp_dir, "go.mod"), "module example.com/tool\n")
        options["base"] = YAML::Any.new([YAML::Any.new(temp_dir)])
        # `--exclude-path vendored`: the walk never registers that program.
        CodeLocator.instance.register_path(tool)

        result = optimizer.optimize([tech_endpoint("/run", "GET", "go_gin", tool, 5)])
        result.first.details.project.should eq("")
      ensure
        options.delete("base")
        CodeLocator.instance.reset_files
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "reads a Go package clause past a BOM, a block comment and indentation" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-goclause-#{Process.pid}-#{Time.utc.to_unix_ms}")
      blockc = File.join(temp_dir, "blockc/main.go")
      indent = File.join(temp_dir, "indent/main.go")

      begin
        Dir.mkdir_p(File.dirname(blockc))
        Dir.mkdir_p(File.dirname(indent))
        # The comment's own `package` line is prose, not the clause.
        File.write(blockc, "﻿/*\npackage docs for foo\n*/\npackage main\n")
        File.write(indent, "/* a */ /* b\n*/  package main\n")
        File.write(File.join(temp_dir, "go.mod"), "module example.com/examples\n")
        register_files(temp_dir)

        a = tech_endpoint("/upload", "POST", "go_gin", blockc, 5)
        b = tech_endpoint("/upload", "POST", "go_gin", indent, 5)
        optimizer.optimize_endpoints([a, b]).size.should eq(2)
      ensure
        CodeLocator.instance.reset_files
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "reads a Bazel BUILD file that is not valid UTF-8" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-bazelbytes-#{Process.pid}-#{Time.utc.to_unix_ms}")

      begin
        {"svc/a", "svc/b"}.each do |dir|
          Dir.mkdir_p(File.join(temp_dir, dir))
          # A Latin-1 comment (0xE9) ahead of the rule.
          File.write(File.join(temp_dir, dir, "BUILD"), Bytes[0x23, 0x20, 0x63, 0x61, 0x66, 0xe9, 0x0a] + "go_binary(name = \"x\")\n".to_slice)
          File.write(File.join(temp_dir, dir, "main.go"), "package main\n")
        end

        a = tech_endpoint("/health", "GET", "go_gin", File.join(temp_dir, "svc/a/main.go"))
        b = tech_endpoint("/health", "GET", "go_gin", File.join(temp_dir, "svc/b/main.go"))
        optimizer.optimize_endpoints([a, b]).size.should eq(2)
      ensure
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "keeps one module scope for a single-program Go module" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-gosingle-#{Process.pid}-#{Time.utc.to_unix_ms}")
      main = File.join(temp_dir, "cmd/api/main.go")
      handler = File.join(temp_dir, "internal/handlers/health.go")

      begin
        Dir.mkdir_p(File.dirname(main))
        Dir.mkdir_p(File.dirname(handler))
        File.write(main, "package main\n\nfunc main() {}\n")
        File.write(handler, "package handlers\n")
        File.write(File.join(temp_dir, "go.mod"), "module example.com/app\n")

        a = tech_endpoint("/health", "GET", "go_gin", main, 9)
        b = tech_endpoint("/health", "GET", "go_gin", handler, 4)
        optimizer.optimize_endpoints([a, b]).size.should eq(1)
      ensure
        FileUtils.rm_rf(temp_dir)
      end
    end

    it "keeps multi-module endpoints distinct even when a collection shares the path" do
      # Regression: a collection sharing the path adds a second technology, which
      # previously neutralized the build-module scope for every endpoint at that
      # path and collapsed the two distinct module endpoints into one.
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-3way-#{Process.pid}-#{Time.utc.to_unix_ms}")
      module_a = File.join(temp_dir, "data-r2dbc")
      module_b = File.join(temp_dir, "webclient")
      controller_a = File.join(module_a, "src/main/kotlin/com/example/PostController.kt")
      controller_b = File.join(module_b, "src/main/kotlin/com/example/PostController.kt")
      collection_path = File.join(temp_dir, "insomnia.yml")

      begin
        Dir.mkdir_p(File.dirname(controller_a))
        Dir.mkdir_p(File.dirname(controller_b))
        File.write(File.join(module_a, "pom.xml"), "<project></project>")
        File.write(File.join(module_b, "pom.xml"), "<project></project>")
        File.write(controller_a, "class PostController")
        File.write(controller_b, "class PostController")
        File.write(collection_path, "_type: export")

        endpoint_a = Endpoint.new("/posts", "GET", Details.new(PathInfo.new(controller_a, 12)))
        endpoint_b = Endpoint.new("/posts", "GET", Details.new(PathInfo.new(controller_b, 18)))
        endpoint_a.details.technology = "kotlin_spring"
        endpoint_b.details.technology = "kotlin_spring"

        collection_details = Details.new(PathInfo.new(collection_path, 1))
        collection_details.technology = "insomnia"
        collection_endpoint = Endpoint.new("/posts", "GET", [] of Param, collection_details)

        result = optimizer.optimize_endpoints([collection_endpoint, endpoint_a, endpoint_b])

        kotlin_results = result.select { |endpoint| endpoint.details.technology == "kotlin_spring" }
        kotlin_results.size.should eq(2)
        kotlin_results.flat_map(&.details.code_paths.map(&.path)).sort!.should eq([controller_a, controller_b].sort!)
      ensure
        FileUtils.rm_rf(temp_dir) if Dir.exists?(temp_dir)
      end
    end

    it "keeps distinct Kotlin Spring static assets from separate build modules" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-static-modules-#{Process.pid}-#{Time.utc.to_unix_ms}")
      module_a = File.join(temp_dir, "webflux")
      module_b = File.join(temp_dir, "r2dbc")
      static_a = File.join(module_a, "src/main/resources/static/css/style.css")
      static_b = File.join(module_b, "src/main/resources/static/css/style.css")

      begin
        Dir.mkdir_p(File.dirname(static_a))
        Dir.mkdir_p(File.dirname(static_b))
        File.write(File.join(module_a, "build.gradle.kts"), "plugins {}")
        File.write(File.join(module_b, "build.gradle.kts"), "plugins {}")
        File.write(static_a, "body{}")
        File.write(static_b, "body{}")

        endpoint_a = Endpoint.new("/css/style.css", "GET", Details.new(PathInfo.new(static_a)))
        endpoint_b = Endpoint.new("/css/style.css", "GET", Details.new(PathInfo.new(static_b)))
        endpoint_a.details.technology = "kotlin_spring"
        endpoint_b.details.technology = "kotlin_spring"

        result = optimizer.optimize_endpoints([endpoint_a, endpoint_b])

        result.size.should eq(2)
        result.map { |endpoint| endpoint.details.code_paths.map(&.path) }.sort!.should eq([[static_a], [static_b]].sort!)
      ensure
        FileUtils.rm_rf(temp_dir) if Dir.exists?(temp_dir)
      end
    end

    it "still merges a scoped Kotlin Spring endpoint with the same endpoint from a collection" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-cross-tech-#{Process.pid}-#{Time.utc.to_unix_ms}")
      module_dir = File.join(temp_dir, "api")
      controller_path = File.join(module_dir, "src/main/kotlin/com/example/TagController.kt")
      collection_path = File.join(temp_dir, "insomnia.yml")

      begin
        Dir.mkdir_p(File.dirname(controller_path))
        File.write(File.join(module_dir, "pom.xml"), "<project></project>")
        File.write(controller_path, "class TagController")
        File.write(collection_path, "_type: export")

        kotlin_endpoint = Endpoint.new(
          "/v1/tags", "GET", [Param.new("limit", "", "query")],
          Details.new(PathInfo.new(controller_path, 10))
        )
        kotlin_endpoint.details.technology = "kotlin_spring"
        kotlin_endpoint.push_callee(Callee.new("tagService.list", path: controller_path, line: 11))

        collection_details = Details.new(PathInfo.new(collection_path, 1))
        collection_details.technology = "insomnia"
        collection_endpoint = Endpoint.new(
          "/v1/tags", "GET", [Param.new("User-Agent", "", "header")],
          collection_details
        )

        result = optimizer.optimize_endpoints([collection_endpoint, kotlin_endpoint])

        result.size.should eq(1)
        result[0].params.map { |param| "#{param.name}:#{param.param_type}" }.sort!.should eq(["limit:query"])
        result[0].callees.map(&.name).should eq(["tagService.list"])
        result[0].details.code_paths.map(&.path).should eq([controller_path, collection_path])
      ensure
        FileUtils.rm_rf(temp_dir) if Dir.exists?(temp_dir)
      end
    end

    it "does not leak code paths across OAS endpoints that reused Details" do
      optimizer = EndpointOptimizer.new(logger, options)

      oas_details = Details.new(PathInfo.new("openapi.json", 1))
      oas_details.technology = "oas3"
      oas_tags = Endpoint.new("/api/tags", "GET", oas_details)
      oas_users = Endpoint.new("/api/users", "POST", oas_details)

      tags_details = Details.new(PathInfo.new("tags.py", 12))
      tags_details.technology = "python_litestar"
      tags_endpoint = Endpoint.new("/api/tags", "GET", tags_details)

      users_details = Details.new(PathInfo.new("users.py", 24))
      users_details.technology = "python_litestar"
      users_endpoint = Endpoint.new("/api/users", "POST", users_details)

      result = optimizer.optimize_endpoints([oas_tags, oas_users, tags_endpoint, users_endpoint])

      result.size.should eq(2)
      tags = result.find! { |endpoint| endpoint.url == "/api/tags" }
      users = result.find! { |endpoint| endpoint.url == "/api/users" }

      tags.details.code_paths.map(&.path).should eq(["tags.py", "openapi.json"])
      users.details.code_paths.map(&.path).should eq(["users.py", "openapi.json"])
    end

    it "promotes implementation context when a specification duplicate sorts first" do
      optimizer = EndpointOptimizer.new(logger, options)

      [
        {
          document_technology:       "oas3",
          document_path:             "a-openapi.yaml",
          implementation_technology: "java_spring",
          implementation_path:       "b-Handler.java",
        },
        {
          document_technology:       "grpc",
          document_path:             "a-service.proto",
          implementation_technology: "go_grpc",
          implementation_path:       "b-handler.go",
        },
      ].each do |entry|
        document = tech_endpoint("/users", "GET", entry[:document_technology], entry[:document_path])
        implementation = tech_endpoint("/users", "GET", entry[:implementation_technology], entry[:implementation_path])

        result = optimizer.optimize_endpoints([document, implementation])

        result.size.should eq(1)
        result[0].details.technology.should eq(entry[:implementation_technology])
        result[0].details.code_paths.map(&.path).should eq([entry[:implementation_path], entry[:document_path]])
      end
    end

    it "merges Postman colon path templates with Kotlin Spring brace templates" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-postman-colon-#{Process.pid}-#{Time.utc.to_unix_ms}")
      module_dir = File.join(temp_dir, "api")
      controller_path = File.join(module_dir, "src/main/kotlin/com/example/ArticleController.kt")
      collection_path = File.join(temp_dir, "postman.json")

      begin
        Dir.mkdir_p(File.dirname(controller_path))
        File.write(File.join(module_dir, "build.gradle.kts"), "plugins {}")
        File.write(controller_path, "class ArticleController")
        File.write(collection_path, "{}")

        kotlin_endpoint = Endpoint.new(
          "/articles/{slug}", "GET", [Param.new("slug", "", "path")],
          Details.new(PathInfo.new(controller_path, 23))
        )
        kotlin_endpoint.details.technology = "kotlin_spring"
        kotlin_endpoint.push_callee(Callee.new("articleService.findBySlug", path: controller_path, line: 24))

        collection_details = Details.new(PathInfo.new(collection_path, 1))
        collection_details.technology = "postman"
        collection_endpoint = Endpoint.new("/articles/:slug", "GET", collection_details)

        result = optimizer.optimize_endpoints([kotlin_endpoint, collection_endpoint])

        result.size.should eq(1)
        result[0].url.should eq("/articles/{slug}")
        result[0].params.map { |param| "#{param.name}:#{param.param_type}" }.should eq(["slug:path"])
        result[0].callees.map(&.name).should eq(["articleService.findBySlug"])
        result[0].details.code_paths.map(&.path).should eq([controller_path, collection_path])
      ensure
        FileUtils.rm_rf(temp_dir) if Dir.exists?(temp_dir)
      end
    end

    it "promotes source context when a collection duplicate is seen before Kotlin Spring" do
      optimizer = EndpointOptimizer.new(logger, options)
      controller_path = "TagController.kt"
      collection_path = "insomnia.json"

      collection_details = Details.new(PathInfo.new(collection_path, 1))
      collection_details.technology = "insomnia"
      collection_endpoint = Endpoint.new(
        "/v1/tags", "GET", [Param.new("User-Agent", "", "header")],
        collection_details
      )

      kotlin_details = Details.new(PathInfo.new(controller_path, 27))
      kotlin_details.technology = "kotlin_spring"
      kotlin_endpoint = Endpoint.new(
        "/v1/tags", "GET", [Param.new("limit", "", "query")],
        kotlin_details
      )
      kotlin_endpoint.push_callee(Callee.new("tagService.findWithPagination", path: controller_path, line: 28))

      result = optimizer.optimize_endpoints([collection_endpoint, kotlin_endpoint])

      result.size.should eq(1)
      result[0].details.technology.should eq("kotlin_spring")
      result[0].details.code_paths.map(&.path).should eq([controller_path, collection_path])
      result[0].callees.map(&.name).should eq(["tagService.findWithPagination"])
      result[0].params.map { |param| "#{param.name}:#{param.param_type}" }.sort!.should eq(["limit:query"])
    end

    it "keeps meaningful collection headers when merging with source endpoints" do
      optimizer = EndpointOptimizer.new(logger, options)
      controller_path = "TagController.kt"
      collection_path = "postman.json"

      kotlin_details = Details.new(PathInfo.new(controller_path, 27))
      kotlin_details.technology = "kotlin_spring"
      kotlin_endpoint = Endpoint.new(
        "/v1/tags", "GET", [Param.new("limit", "", "query")],
        kotlin_details
      )

      collection_details = Details.new(PathInfo.new(collection_path, 1))
      collection_details.technology = "postman"
      collection_endpoint = Endpoint.new(
        "/v1/tags", "GET", [
        Param.new("User-Agent", "PostmanRuntime", "header"),
        Param.new("Authorization", "Bearer token", "header"),
        Param.new("X-Tenant", "demo", "header"),
      ],
        collection_details
      )

      result = optimizer.optimize_endpoints([kotlin_endpoint, collection_endpoint])

      result.size.should eq(1)
      result[0].params.map { |param| "#{param.name}:#{param.param_type}" }.sort!.should eq([
        "Authorization:header",
        "X-Tenant:header",
        "limit:query",
      ])
    end

    it "folds a .http concrete example into the code route without its browser headers" do
      optimizer = EndpointOptimizer.new(logger, options)

      code = tech_endpoint("/api/gadgets/item/{itemId}", "GET", "java_spring", "src/main/java/GadgetController.java", 5)
      code.params << Param.new("itemId", "", "path")

      http_file = tech_endpoint("/api/gadgets/item/42", "GET", "http_file", "requests/manual.http", 1)
      %w[Cookie Origin Referer X-Tenant].each { |name| http_file.params << Param.new(name, "", "header") }

      result = optimizer.optimize_endpoints([code, http_file])

      result.map(&.url).should eq(["/api/gadgets/item/{itemId}"])
      result[0].params.map { |param| "#{param.name}:#{param.param_type}" }.sort!.should eq([
        "X-Tenant:header",
        "itemId:path",
      ])
    end

    it "drops body-less collection GraphQL transport placeholders when operation endpoints exist" do
      optimizer = EndpointOptimizer.new(logger, options)
      collection_details = Details.new(PathInfo.new("insomnia.json", 1))
      collection_details.technology = "insomnia"
      transport = Endpoint.new(
        "/graphql", "POST", [Param.new("User-Agent", "insomnia/8.5.1", "header")],
        collection_details
      )

      operation_details = Details.new(PathInfo.new("schema.graphqls", 2))
      operation_details.technology = "graphql_sdl"
      operation = Endpoint.new(
        "/graphql#Query.books", "POST",
        [Param.new("graphql_query_books", "query { books }", "json")],
        operation_details
      )
      operation.add_tag(Tag.new("graphql", "Query.books", "graphql_sdl_analyzer"))

      result = optimizer.optimize_endpoints([transport, operation])

      result.map(&.url).should eq(["/graphql#Query.books"])
    end

    it "keeps collection GraphQL transport endpoints with meaningful body or auth context" do
      optimizer = EndpointOptimizer.new(logger, options)
      body_details = Details.new(PathInfo.new("insomnia.json", 1))
      body_details.technology = "insomnia"
      body_transport = Endpoint.new(
        "/graphql", "POST", [Param.new("query", "query { books }", "json")],
        body_details
      )

      auth_details = Details.new(PathInfo.new("postman.json", 1))
      auth_details.technology = "postman"
      auth_transport = Endpoint.new(
        "/api/graphql", "POST", [Param.new("Authorization", "Bearer token", "header")],
        auth_details
      )

      operation_details = Details.new(PathInfo.new("schema.graphqls", 2))
      operation_details.technology = "graphql_sdl"
      operation = Endpoint.new(
        "/graphql#Query.books", "POST",
        [Param.new("graphql_query_books", "query { books }", "json")],
        operation_details
      )

      api_operation_details = Details.new(PathInfo.new("ArticleController.kt", 12))
      api_operation_details.technology = "kotlin_spring"
      api_operation = Endpoint.new(
        "/api/graphql#Query.article", "POST",
        [Param.new("graphql_query_article", "query { article }", "json")],
        api_operation_details
      )

      result = optimizer.optimize_endpoints([body_transport, auth_transport, operation, api_operation])

      result.map(&.url).sort!.should eq([
        "/api/graphql",
        "/api/graphql#Query.article",
        "/graphql",
        "/graphql#Query.books",
      ])
    end

    it "merges collection concrete examples into Kotlin Spring templates without swallowing static routes" do
      optimizer = EndpointOptimizer.new(logger, options)
      controller_path = "TagController.kt"
      collection_path = "insomnia.json"

      template_endpoint = Endpoint.new(
        "/v1/tags/{id}", "GET", [Param.new("id", "", "path")],
        Details.new(PathInfo.new(controller_path, 30))
      )
      template_endpoint.details.technology = "kotlin_spring"
      template_endpoint.push_callee(Callee.new("tagService.findById", path: controller_path, line: 31))

      count_endpoint = Endpoint.new(
        "/v1/tags/count", "GET", [] of Param,
        Details.new(PathInfo.new(controller_path, 20))
      )
      count_endpoint.details.technology = "kotlin_spring"

      example_details = Details.new(PathInfo.new(collection_path, 1))
      example_details.technology = "insomnia"
      example_endpoint = Endpoint.new(
        "/v1/tags/1", "GET", [Param.new("User-Agent", "", "header")],
        example_details
      )

      count_collection_details = Details.new(PathInfo.new(collection_path, 2))
      count_collection_details.technology = "insomnia"
      count_collection_endpoint = Endpoint.new(
        "/v1/tags/count", "GET", [Param.new("User-Agent", "", "header")],
        count_collection_details
      )

      result = optimizer.optimize_endpoints([
        example_endpoint,
        count_collection_endpoint,
        template_endpoint,
        count_endpoint,
      ])

      result.map(&.url).sort!.should eq(["/v1/tags/count", "/v1/tags/{id}"])
      template = result.find! { |endpoint| endpoint.url == "/v1/tags/{id}" }
      template.params.map { |param| "#{param.name}:#{param.param_type}" }.sort!.should eq(["id:path"])
      template.callees.map(&.name).should eq(["tagService.findById"])
      template.details.code_paths.map(&.path).should eq([controller_path, collection_path])

      count = result.find! { |endpoint| endpoint.url == "/v1/tags/count" }
      count.details.technology.should eq("kotlin_spring")
      count.details.code_paths.map(&.path).should eq([controller_path, collection_path])
    end

    it "merges collection examples that contain Postman path variables into source templates" do
      optimizer = EndpointOptimizer.new(logger, options)
      controller_path = "ProfileController.kt"
      collection_path = "postman.json"

      template_endpoint = Endpoint.new(
        "/profiles/{username}", "GET", [Param.new("username", "", "path")],
        Details.new(PathInfo.new(controller_path, 12))
      )
      template_endpoint.details.technology = "kotlin_spring"
      template_endpoint.push_callee(Callee.new("profileService.find", path: controller_path, line: 13))

      collection_details = Details.new(PathInfo.new(collection_path, 1))
      collection_details.technology = "postman"
      example_endpoint = Endpoint.new("/profiles/celeb_:USERNAME", "GET", collection_details)

      result = optimizer.optimize_endpoints([example_endpoint, template_endpoint])

      result.size.should eq(1)
      result[0].url.should eq("/profiles/{username}")
      result[0].params.map { |param| "#{param.name}:#{param.param_type}" }.should eq(["username:path"])
      result[0].callees.map(&.name).should eq(["profileService.find"])
      result[0].details.code_paths.map(&.path).should eq([controller_path, collection_path])
    end

    it "prefers GraphQL SDL argument names while keeping Kotlin Spring context" do
      optimizer = EndpointOptimizer.new(logger, options)
      content_param = Param.new("content", "", "json")
      content_param.add_tag(Tag.new("graphql-input-field", "input", "kotlin_spring_graphql_analyzer"))
      user_id_param = Param.new("userId", "", "json")
      user_id_param.add_tag(Tag.new("graphql-input-field", "input", "kotlin_spring_graphql_analyzer"))
      kotlin_params = [
        Param.new("id", "", "json"),
        content_param,
        user_id_param,
        Param.new("graphql_mutation_addComment", "mutation($id: String, $input: AddCommentInput) { addComment(id: $id, input: $input) }", "json"),
      ]
      kotlin_endpoint = Endpoint.new(
        "/graphql#Mutation.addComment", "POST", kotlin_params,
        Details.new(PathInfo.new("ArticleController.kt", 39))
      )
      kotlin_endpoint.add_tag(Tag.new("graphql", "Mutation.addComment", "kotlin_spring_graphql_analyzer"))
      kotlin_endpoint.push_callee(Callee.new("articleService.addComment", path: "ArticleController.kt", line: 44))

      sdl_params = [
        Param.new("articleId", "", "json"),
        Param.new("input", "", "json"),
        Param.new("graphql_mutation_addComment", "mutation($articleId: ID!, $input: AddCommentInput!) { addComment(articleId: $articleId, input: $input) }", "json"),
      ]
      sdl_details = Details.new(PathInfo.new("schema.graphqls", 8))
      sdl_details.technology = "graphql_sdl"
      sdl_endpoint = Endpoint.new(
        "/graphql#Mutation.addComment", "POST", sdl_params,
        sdl_details
      )
      sdl_endpoint.add_tag(Tag.new("graphql", "Mutation.addComment", "graphql_sdl_analyzer"))

      result = optimizer.optimize_endpoints([kotlin_endpoint, sdl_endpoint])

      result.size.should eq(1)
      result[0].params.map(&.name).should eq(["content", "userId", "graphql_mutation_addComment", "articleId"])
      result[0].params.find { |param| param.name == "id" }.should be_nil
      result[0].params.find { |param| param.name == "input" }.should be_nil
      doc_param = result[0].params.find { |param| param.name == "graphql_mutation_addComment" }
      doc_param.should_not be_nil
      doc_param.not_nil!.value.should contain("articleId")
      result[0].tags.map { |tag| "#{tag.name}:#{tag.description}:#{tag.tagger}" }.should eq([
        "graphql:Mutation.addComment:graphql_sdl_analyzer",
      ])
      result[0].callees.map(&.name).should eq(["articleService.addComment"])
      result[0].details.code_paths.map(&.path).should eq(["ArticleController.kt", "schema.graphqls"])
    end

    # `merge_graphql_params` used to take `target` by value and assign
    # `target.details` on that copy. `target.params << …` survived because
    # `Array` is a reference, so the SDL document replaced the runtime one
    # (asserted below) while the `graphql_sdl` technology promotion right
    # underneath it was silently dropped — half the method landed.
    it "promotes the SDL technology onto the surviving GraphQL duplicate" do
      optimizer = EndpointOptimizer.new(logger, options)

      runtime_details = Details.new(PathInfo.new("app.js", 12))
      runtime_details.technology = "javascript_graphql_yoga"
      runtime_endpoint = Endpoint.new(
        "/graphql#Query.user", "POST",
        [Param.new("graphql_query", "query { user { id } }", "json")],
        runtime_details
      )

      sdl_details = Details.new(PathInfo.new("schema.graphqls", 4))
      sdl_details.technology = "graphql_sdl"
      sdl_endpoint = Endpoint.new(
        "/graphql#Query.user", "POST",
        [Param.new("graphql_query", "query SDLVERSION($id: ID!) { user(id: $id) { id } }", "json")],
        sdl_details
      )

      # "app.js" sorts before "schema.graphqls", so the runtime endpoint is
      # the one kept and the SDL one is the source being merged in.
      result = optimizer.optimize_endpoints([runtime_endpoint, sdl_endpoint])

      result.size.should eq(1)
      doc_param = result[0].params.find! { |param| param.name == "graphql_query" }
      doc_param.value.should contain("SDLVERSION")
      result[0].details.technology.should eq("graphql_sdl")
    end

    # The dedup merged four collections and threw every scalar the losing
    # endpoint carried away. `protocol` is the consequential one: taggers run
    # *after* the optimizer and the `websocket` tagger keys off exactly this field,
    # so a `ws` endpoint that lost the source-location tiebreak to a plain
    # HTTP one at the same path silently stopped being tagged.
    it "carries the losing duplicate's protocol, metadata and status code" do
      optimizer = EndpointOptimizer.new(logger, options)

      http_endpoint = Endpoint.new("/chat", "GET", [] of Param, Details.new(PathInfo.new("a_http.py", 3)))

      ws_details = Details.new(PathInfo.new("b_ws.py", 9))
      ws_details.status_code = 101
      ws_endpoint = Endpoint.new("/chat", "GET", [] of Param, ws_details)
      ws_endpoint.protocol = "ws"
      ws_endpoint.kind = "channel"
      ws_endpoint.metadata = {"channel" => "room:lobby"}

      # "a_http.py" sorts first, so the HTTP endpoint wins the tiebreak and
      # the websocket facts are the ones at risk of being dropped.
      result = optimizer.optimize_endpoints([http_endpoint, ws_endpoint])

      result.size.should eq(1)
      result[0].protocol.should eq("ws")
      result[0].kind.should eq("channel")
      result[0].metadata.should eq({"channel" => "room:lobby"})
      result[0].details.status_code.should eq(101)
    end

    it "does not overwrite scalars the surviving duplicate already carries" do
      optimizer = EndpointOptimizer.new(logger, options)

      winner_details = Details.new(PathInfo.new("a_first.py", 1))
      winner_details.status_code = 200
      winner = Endpoint.new("/chat", "GET", [] of Param, winner_details)
      winner.protocol = "wss"
      winner.metadata = {"source" => "winner"}

      loser_details = Details.new(PathInfo.new("b_second.py", 1))
      loser_details.status_code = 101
      loser = Endpoint.new("/chat", "GET", [] of Param, loser_details)
      loser.protocol = "ws"
      loser.metadata = {"source" => "loser"}

      result = optimizer.optimize_endpoints([winner, loser])

      result.size.should eq(1)
      result[0].protocol.should eq("wss")
      result[0].metadata.should eq({"source" => "winner"})
      result[0].details.status_code.should eq(200)
    end

    # A row without the mark was not shown to resolve the claim, so a merge
    # keeps a claim either side marks, whichever row wins (#3567).
    it "keeps a resolution mark either duplicate carries" do
      optimizer = EndpointOptimizer.new(logger, options)
      marked = Endpoint.new("/status", "GET", [] of Param, Details.new(PathInfo.new("api.gen.go", 44)))
      marked.resolution = {"prefix" => Endpoint::RESOLUTION_UNRESOLVED, "handler" => Endpoint::RESOLUTION_HEURISTIC, "guard" => Endpoint::RESOLUTION_HEURISTIC}
      plain = Endpoint.new("/status", "GET", [] of Param, Details.new(PathInfo.new("openapi.yaml", 3)))

      [[marked, plain], [plain, marked]].each do |endpoints|
        result = optimizer.optimize_endpoints(endpoints)
        result.size.should eq(1)
        result[0].resolution.should eq({"prefix" => "unresolved", "handler" => "heuristic", "guard" => "heuristic"})
      end
      optimizer.optimize_endpoints([plain, plain]).first.resolution.should be_nil
    end

    it "keeps a registrar template only when none of that call's defaults preserve its handler" do
      optimizer = EndpointOptimizer.new(logger, options)
      fixed = tech_endpoint("/post/:id", "GET", "js_express", "activity.js")
      fixed.handler = Handler.new("activity")
      registrar = tech_endpoint("/post/:id", "GET", "js_express", "routes.js", 7)
      registrar.prefix_template = Endpoint::PrefixTemplate.new("/${name}/:id")
      registrar.handler = Handler.new("redirect")
      registrar.push_param(Param.new("view", "", "query"))
      registrar.mark_resolution("prefix", Endpoint::RESOLUTION_HEURISTIC)

      rows = optimizer.optimize_endpoints([fixed, registrar])
      fallback = rows.find!(&.url.==("/{name}/:id"))
      fallback.handler.should eq(registrar.handler)
      fallback.params.should eq(registrar.params)
      fallback.details.code_paths.should eq([PathInfo.new("routes.js", 7)])
      fallback.resolution.should eq({"prefix" => "unresolved"})

      alternate = registrar
      alternate.url = "/article/:id"
      rows = optimizer.optimize_endpoints([fixed, registrar, alternate])
      rows.map(&.url).sort!.should eq(["/article/:id", "/post/:id"])
      rows.find!(&.url.==("/article/:id")).resolution.should eq({"prefix" => "heuristic"})

      # A different call on the same line cannot stand in for the registrar.
      alternate.prefix_template = Endpoint::PrefixTemplate.new("/${name}/:id")
      rows = optimizer.optimize_endpoints([fixed, registrar, alternate])
      rows.find!(&.url.==("/{name}/:id")).handler.should eq(registrar.handler)
    end

    it "unions different resolution claims when duplicates merge" do
      prefix = Endpoint.new("/status", "GET")
      prefix.resolution = {"prefix" => "unresolved"}
      handler = Endpoint.new("/status", "GET")
      handler.resolution = {"handler" => "heuristic", "guard" => "heuristic"}
      [[prefix, handler], [handler, prefix]].each do |rows|
        EndpointOptimizer.new(logger, options).optimize_endpoints(rows).first.resolution
          .should eq({"prefix" => "unresolved", "handler" => "heuristic", "guard" => "heuristic"})
      end
    end

    # `internal` marks a declaration of a request the app *makes*
    # (`@FeignClient`, `@HttpExchange`), which `Deliver#probe_all`
    # reads to skip probing. A served route at the same address is the
    # endpoint; the client contributes only where it was declared, so its
    # params do not leak into the served route whichever file sorts first.
    it "keeps the served route primary when it dedups with an outbound declaration" do
      optimizer = EndpointOptimizer.new(logger, options)

      client = Endpoint.new("/users", "GET", [Param.new("ticker", "", "query")], Details.new(PathInfo.new("a_client.java", 5)), true)
      served = Endpoint.new("/users", "GET", [Param.new("sym", "", "query")], Details.new(PathInfo.new("b_controller.java", 7)), false)

      [[client, served], [served, client]].each do |endpoints|
        result = optimizer.optimize_endpoints(endpoints)

        result.size.should eq(1)
        result[0].internal.should be_false
        result[0].params.map(&.name).should eq(["sym"])
        result[0].details.code_paths.map(&.path).should eq(["b_controller.java", "a_client.java"])
      end
    end

    it "keeps internal when both duplicates are outbound declarations" do
      optimizer = EndpointOptimizer.new(logger, options)

      first = Endpoint.new("/users", "GET", [] of Param, Details.new(PathInfo.new("a_client.java", 5)), true)
      second = Endpoint.new("/users", "GET", [] of Param, Details.new(PathInfo.new("b_client.java", 7)), true)

      result = optimizer.optimize_endpoints([first, second])

      result.size.should eq(1)
      result[0].internal.should be_true
    end

    it "keeps other handler locations on merged routes without sharing them with siblings" do
      optimizer = EndpointOptimizer.new(logger, options)
      shared = Handler.new("serve", "base.rb", 4)
      first = tech_endpoint("/status", "GET", "ruby_rails", "routes.rb", 1)
      first.handler = shared
      sibling = tech_endpoint("/ready", "GET", "ruby_rails", "routes.rb", 2)
      sibling.handler = shared
      alternate = tech_endpoint("/status", "GET", "ruby_rails", "routes.rb", 3)
      alternate.handler = Handler.new("serve", "base.rb", 4)
      alternate.handler.not_nil!.dispatch_path = "another_controller.rb"

      rows = optimizer.optimize_endpoints([first, sibling, alternate])

      merged = rows.find!(&.url.==("/status")).handler.not_nil!
      merged.location.should eq(shared.location)
      merged.other_locations.should eq([alternate.handler.not_nil!.location])
      rows.find!(&.url.==("/ready")).handler.not_nil!.other_locations.should be_nil
      shared.other_locations.should be_nil
    end

    it "makes the code handler primary over infra declarations that sort first" do
      optimizer = EndpointOptimizer.new(logger, options)

      ingress = Endpoint.new("/", "GET", Details.new(PathInfo.new("deploy/ingress.yaml")))
      ingress.details.technology = "k8s_ingress"
      http_file = tech_endpoint("/", "GET", "http_file", "requests/home.http", 1)
      code = tech_endpoint("/", "GET", "java_spring", "src/HomeController.java", 7)

      result = optimizer.optimize_endpoints([ingress, http_file, code])

      result.size.should eq(1)
      result[0].details.technology.should eq("java_spring")
      result[0].details.code_paths.first.path.should eq("src/HomeController.java")
    end

    it "does not demote a schema-generated backend whose paths are .json files" do
      optimizer = EndpointOptimizer.new(logger, options)

      strapi = tech_endpoint("/api/articles", "GET", "strapi", "a/content-types/article/schema.json", 1)
      express = tech_endpoint("/api/articles", "GET", "js_express", "b/server.js", 9)

      result = optimizer.optimize_endpoints([strapi, express])

      result[0].details.technology.should eq("strapi")
      result[0].details.code_paths.first.path.should eq("a/content-types/article/schema.json")
    end

    it "keeps every distinct value of a merged tag" do
      optimizer = EndpointOptimizer.new(logger, options)

      staging = tech_endpoint("/", "GET", "k8s_ingress", "deploy/staging.yaml")
      staging.add_tag(Tag.new("ingress-host", "staging.example.test", "k8s_ingress_analyzer"))
      live = tech_endpoint("/", "GET", "k8s_ingress", "deploy/live.yaml")
      live.add_tag(Tag.new("ingress-host", "live.example.test", "k8s_ingress_analyzer"))
      again = tech_endpoint("/", "GET", "k8s_ingress", "deploy/z.yaml")
      again.add_tag(Tag.new("ingress-host", "live.example.test", "k8s_ingress_analyzer"))

      result = optimizer.optimize_endpoints([staging, live, again])

      result[0].tags.map(&.description).should eq(["live.example.test", "staging.example.test"])
    end

    describe "spec-only tag" do
      it "tags spec operations no code analyzer reported" do
        optimizer = EndpointOptimizer.new(logger, options)

        endpoints = [
          tech_endpoint("/served", "GET", "oas3", "openapi.yaml", 3),
          tech_endpoint("/served", "GET", "go_gin", "main.go", 9),
          tech_endpoint("/published", "GET", "openrpc", "openrpc.json", 5),
          tech_endpoint("/routed", "GET", "k8s_ingress", "ingress.yaml", 2),
        ]

        result = optimizer.optimize_endpoints(endpoints)

        tagged = result.select(&.tags.any?(&.name.==("spec-only"))).map(&.url)
        tagged.should eq(["/published"])
      end

      # Strapi serves its content types; the documentation plugin's OAS file
      # describes those same routes and must not read as unimplemented just
      # because another code tech is in the scan.
      it "does not tag spec operations a schema-generated backend serves" do
        optimizer = EndpointOptimizer.new(logger, options)

        endpoints = [
          tech_endpoint("/api/articles", "GET", "oas3", "src/extensions/documentation/full_documentation.json", 3),
          tech_endpoint("/api/articles", "GET", "strapi", "src/api/article/content-types/article/schema.json", 1),
          tech_endpoint("/health", "GET", "js_express", "server.js", 9),
        ]

        result = optimizer.optimize_endpoints(endpoints)

        result.flat_map(&.tags).map(&.name).should_not contain("spec-only")
        result.find!(&.url.==("/api/articles")).details.technology.should eq("strapi")
      end

      it "tags nothing when no code analyzer reported a route" do
        optimizer = EndpointOptimizer.new(logger, options)

        result = optimizer.optimize_endpoints([tech_endpoint("/published", "GET", "oas3", "openapi.yaml", 3)])

        result[0].tags.should be_empty
      end
    end

    # The dedup kept the winner's `technology` and discarded the loser's, so
    # a route declared by both a Go router and the project's swagger document
    # was reported as Go only. `code_paths` proved a second file existed, but
    # nothing said which analyzer read it; scanning casdoor whole attributed
    # 9 endpoints to `oas2` when its `swagger/` directory alone yields 235.
    describe "contributing technologies" do
      it "lists only the endpoint's own technology when nothing merged into it" do
        optimizer = EndpointOptimizer.new(logger, options)

        result = optimizer.optimize_endpoints([tech_endpoint("/api/users", "GET", "go_gin", "router.go")])

        result.size.should eq(1)
        result[0].details.technology.should eq("go_gin")
        result[0].details.technologies.should eq(["go_gin"])
      end

      it "keeps both technologies when two analyzers report the same endpoint" do
        optimizer = EndpointOptimizer.new(logger, options)

        # "routers/" sorts before "swagger/", so the Go route wins and the
        # spec's technology is the one that used to be lost.
        go = tech_endpoint("/api/users", "GET", "go_beego", "routers/router.go", 42)
        spec = tech_endpoint("/api/users", "GET", "oas2", "swagger/swagger.json", 1300)

        result = optimizer.optimize_endpoints([go, spec])

        result.size.should eq(1)
        result[0].details.technology.should eq("go_beego")
        result[0].details.technologies.should eq(["go_beego", "oas2"])
        result[0].details.code_paths.map(&.path).should eq(["routers/router.go", "swagger/swagger.json"])
      end

      it "accumulates every technology when an endpoint absorbs three duplicates" do
        optimizer = EndpointOptimizer.new(logger, options)

        endpoints = [
          tech_endpoint("/api/users", "GET", "oas3", "d_openapi.yaml"),
          tech_endpoint("/api/users", "GET", "go_beego", "a_router.go"),
          tech_endpoint("/api/users", "GET", "k8s_ingress", "c_ingress.yaml"),
          tech_endpoint("/api/users", "GET", "har", "b_capture.har"),
        ]

        result = optimizer.optimize_endpoints(endpoints)

        result.size.should eq(1)
        result[0].details.technology.should eq("go_beego")
        result[0].details.technologies.should eq(["go_beego", "har", "k8s_ingress", "oas3"])
      end

      it "does not repeat a technology two files of the same framework share" do
        optimizer = EndpointOptimizer.new(logger, options)

        endpoints = [
          tech_endpoint("/health", "GET", "go_gin", "a.go"),
          tech_endpoint("/health", "GET", "go_gin", "b.go"),
        ]

        result = optimizer.optimize_endpoints(endpoints)

        result.size.should eq(1)
        result[0].details.technologies.should eq(["go_gin"])
      end

      it "keeps distinct endpoints' technology lists apart" do
        optimizer = EndpointOptimizer.new(logger, options)

        endpoints = [
          tech_endpoint("/a", "GET", "go_gin", "a.go"),
          tech_endpoint("/a", "GET", "oas3", "openapi.yaml"),
          tech_endpoint("/b", "GET", "oas3", "openapi.yaml", 2),
        ]

        result = optimizer.optimize_endpoints(endpoints)

        result.size.should eq(2)
        by_url = result.to_h { |endpoint| {endpoint.url, endpoint.details.technologies} }
        by_url["/a"].should eq(["go_gin", "oas3"])
        by_url["/b"].should eq(["oas3"])
      end

      # `promote_source_context` replaces a collection winner's `technology`
      # with the framework's. Both belong in the list: the promotion changes
      # which one is "the" technology, not which ones contributed.
      it "lists the collection technology after a source promotion replaced it" do
        optimizer = EndpointOptimizer.new(logger, options)

        collection = tech_endpoint("/api/users", "GET", "postman", "a_collection.json")
        source = tech_endpoint("/api/users", "GET", "kotlin_spring", "b_controller.kt")

        result = optimizer.optimize_endpoints([collection, source])

        result.size.should eq(1)
        result[0].details.technology.should eq("kotlin_spring")
        result[0].details.technologies.should eq(["kotlin_spring", "postman"])
      end

      # Same for the GraphQL SDL promotion in `merge_graphql_params`.
      it "lists the runtime technology after the SDL promotion replaced it" do
        optimizer = EndpointOptimizer.new(logger, options)

        runtime = tech_endpoint("/graphql#Query.user", "POST", "javascript_graphql_yoga", "app.js")
        runtime.params << Param.new("graphql_query", "query { user { id } }", "json")
        sdl = tech_endpoint("/graphql#Query.user", "POST", "graphql_sdl", "schema.graphqls")
        sdl.params << Param.new("graphql_query", "query Q($id: ID!) { user(id: $id) { id } }", "json")

        result = optimizer.optimize_endpoints([runtime, sdl])

        result.size.should eq(1)
        result[0].details.technology.should eq("graphql_sdl")
        result[0].details.technologies.should eq(["graphql_sdl", "javascript_graphql_yoga"])
      end

      # Collection concrete examples merge into templates in a second pass
      # (`merge_concrete_example_endpoints`), not the main dedup loop.
      it "records the collection technology when a concrete example folds into a template" do
        optimizer = EndpointOptimizer.new(logger, options)

        template = tech_endpoint("/api/users/{id}", "GET", "kotlin_spring", "a_controller.kt")
        example = tech_endpoint("/api/users/42", "GET", "postman", "b_collection.json")

        result = optimizer.optimize_endpoints([template, example])

        result.size.should eq(1)
        result[0].url.should eq("/api/users/{id}")
        result[0].details.technology.should eq("kotlin_spring")
        result[0].details.technologies.should eq(["kotlin_spring", "postman"])
      end

      it "folds a concrete example into the first matching template only" do
        optimizer = EndpointOptimizer.new(logger, options)

        result = optimizer.optimize_endpoints([
          tech_endpoint("/{v}/users/{id}", "GET", "go_gin", "a.go"),
          tech_endpoint("/{v}/users/7", "GET", "go_echo", "b.go"),
          tech_endpoint("/1/users/42", "POST", "postman", "c.json"),
          tech_endpoint("/1/users/7", "GET", "postman", "c.json"),
        ])

        result.map(&.url).should eq(["/{v}/users/{id}", "/{v}/users/7", "/1/users/42"])
        result[0].details.code_paths.map(&.path).should eq(["a.go", "c.json"])
        result[1].details.code_paths.map(&.path).should eq(["b.go"])
      end

      # Every concrete request used to re-test every endpoint as a template:
      # 4000 Postman requests took 13s.
      it "merges a large collection in linear time" do
        optimizer = EndpointOptimizer.new(logger, options)
        endpoints = (0...8000).map { |i| tech_endpoint("/items#{i}/#{i}", "GET", "postman", "c.json") }
        endpoints << tech_endpoint("/items0/{id}", "GET", "go_gin", "a.go")

        result = [] of Endpoint
        elapsed = Time.measure { result = optimizer.optimize_endpoints(endpoints) }

        result.size.should eq(8000)
        elapsed.should be < 5.seconds
      end

      # A collection `:id` URL is a source and a template at once, so every
      # request used to be tested against every other one.
      it "merges a collection of path-variable requests in linear time" do
        timed = ->(n : Int32) do
          endpoints = (0...n).map { |i| tech_endpoint("/p#{i}/:id", "GET", "postman", "c.json") }
          result = [] of Endpoint
          elapsed = measure_without_gc { result = EndpointOptimizer.new(logger, options).optimize_endpoints(endpoints) }
          result.size.should eq(n)
          elapsed
        end

        small = (0...3).min_of { timed.call(1500) }
        large = (0...3).min_of { timed.call(3000) }
        # Linear is ~2x; the pairwise scan was ~4x.
        (large < small * 3 || large < 50.milliseconds).should be_true
      end

      it "orders the list the same way whichever duplicate sorts first" do
        optimizer = EndpointOptimizer.new(logger, options)

        forward = optimizer.optimize_endpoints([
          tech_endpoint("/x", "GET", "oas3", "a.yaml"),
          tech_endpoint("/x", "GET", "go_gin", "b.go"),
        ])
        reverse = optimizer.optimize_endpoints([
          tech_endpoint("/x", "GET", "go_gin", "a.go"),
          tech_endpoint("/x", "GET", "oas3", "b.yaml"),
        ])

        forward[0].details.technology.should eq("go_gin")
        reverse[0].details.technology.should eq("go_gin")
        forward[0].details.technologies.should eq(reverse[0].details.technologies)
      end
    end

    it "still merges Kotlin Spring GraphQL endpoints with SDL when the controller is under a build module" do
      optimizer = EndpointOptimizer.new(logger, options)
      temp_dir = File.join(Dir.tempdir, "noir-optimizer-graphql-#{Process.pid}-#{Time.utc.to_unix_ms}")
      module_dir = File.join(temp_dir, "graphql-app")
      controller_path = File.join(module_dir, "src/main/kotlin/com/example/ArticleController.kt")
      schema_path = File.join(temp_dir, "schema.graphqls")

      begin
        Dir.mkdir_p(File.dirname(controller_path))
        File.write(File.join(module_dir, "pom.xml"), "<project></project>")
        File.write(controller_path, "class ArticleController")
        File.write(schema_path, "type Query { article(id: ID!): Article }")

        kotlin_endpoint = Endpoint.new(
          "/graphql#Query.article", "POST",
          [Param.new("graphql_query_article", "query($id: ID!) { article(id: $id) }", "json")],
          Details.new(PathInfo.new(controller_path, 12))
        )
        kotlin_endpoint.details.technology = "kotlin_spring"
        kotlin_endpoint.add_tag(Tag.new("graphql", "Query.article", "kotlin_spring_graphql_analyzer"))
        kotlin_endpoint.push_callee(Callee.new("articleService.findArticle", path: controller_path, line: 13))

        sdl_details = Details.new(PathInfo.new(schema_path, 1))
        sdl_details.technology = "graphql_sdl"
        sdl_endpoint = Endpoint.new(
          "/graphql#Query.article", "POST",
          [Param.new("id", "", "json"), Param.new("graphql_query_article", "query($id: ID!) { article(id: $id) }", "json")],
          sdl_details
        )
        sdl_endpoint.add_tag(Tag.new("graphql", "Query.article", "graphql_sdl_analyzer"))

        result = optimizer.optimize_endpoints([kotlin_endpoint, sdl_endpoint])

        result.size.should eq(1)
        result[0].params.map(&.name).should eq(["graphql_query_article", "id"])
        result[0].callees.map(&.name).should eq(["articleService.findArticle"])
        result[0].details.code_paths.map(&.path).should eq([controller_path, schema_path])
      ensure
        FileUtils.rm_rf(temp_dir) if Dir.exists?(temp_dir)
      end
    end

    it "normalizes URLs with slashes" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("api/users", "GET"),   # missing leading slash
        Endpoint.new("//api//data", "GET"), # double slashes
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result.map(&.url).sort!.should eq(["/api/data", "/api/users"])
    end

    it "does not corrupt absolute URLs while normalizing slashes" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("https://api.example.com/v1/users", "GET"),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result[0].url.should eq("https://api.example.com/v1/users")
    end

    it "collapses path slashes without touching an embedded URL in the query" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        # The double slash in `https://` inside the query value must
        # survive; only the redundant `//` in the path is collapsed.
        Endpoint.new("//auth//callback?redirect_uri=https://app.example/cb", "GET"),
      ]

      result = optimizer.optimize_endpoints(endpoints)
      result[0].url.should eq("/auth/callback?redirect_uri=https://app.example/cb")
    end

    it "strips Spring inline regex constraints from path variables" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/users/{id:[0-9]+}", "GET"),
        Endpoint.new("/files/{path:.*}", "GET"),
        Endpoint.new("/a/{x:[^/]+}/b/{y}", "GET"),
      ]

      result = optimizer.normalize_url_shapes(endpoints)
      result[0].url.should eq("/users/{id}")
      result[1].url.should eq("/files/{path}")
      result[2].url.should eq("/a/{x}/b/{y}")
    end

    it "strips inline regex constraints that carry their own {n} quantifier" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/items/{id:[0-9]{3}}", "GET"),
        Endpoint.new("/zip/{code:\\d{5}}/x", "GET"),
        Endpoint.new("/d/{day:\\d{1,2}}-{month:[a-z]{3}}", "GET"),
        Endpoint.new("/archive/\\d{4}/", "GET"), # bare quantifier, no name
      ]

      result = optimizer.normalize_url_shapes(endpoints)
      result[0].url.should eq("/items/{id}")
      result[1].url.should eq("/zip/{code}/x")
      result[2].url.should eq("/d/{day}-{month}")
      result[3].url.should eq("/archive/\\d{4}/")
    end

    it "writes Starlette's {p:path} converter as the rest-of-path {*p}" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [Endpoint.new("/files/{file_path:path}", "GET"), Endpoint.new("/x/{p:paths}", "GET")]

      result = optimizer.normalize_url_shapes(endpoints)
      result.map(&.url).should eq(["/files/{*file_path}", "/x/{p}"])
      optimizer.add_path_parameters(result)[0].params.map(&.name).should eq(["file_path"])
    end

    it "leaves a regex route's pattern alone" do
      optimizer = EndpointOptimizer.new(logger, options)
      regex = Endpoint.new("/user/(?<id>\\d+)", "GET")
      regex.kind = "regex"

      optimizer.normalize_url_shapes([regex])[0].url.should eq("/user/(?<id>\\d+)")
      optimizer.optimize_endpoints([regex])[0].url.should eq("/user/(?<id>\\d+)")
    end

    it "keeps a chi / gorilla regex constraint, which picks the route" do
      optimizer = EndpointOptimizer.new(logger, options)
      chi = Details.new(PathInfo.new("routers/web/web.go", 1))
      chi.technology = "go_chi"
      endpoints = [
        Endpoint.new("/{owner}/{repo}/{type:issues}/{index}", "GET", chi),
        Endpoint.new("/{owner}/{repo}/{type:pulls}/{index}", "GET", chi),
        Endpoint.new("/{owner}/{repo}/objects/{sha:[a-f0-9]{7,64}}", "GET", chi),
        Endpoint.new("/users/{id:[0-9]+}", "GET"),
      ]

      result = optimizer.optimize(endpoints).to_h { |ep| {ep.url, ep.params.map(&.name)} }
      result.should eq({
        "/{owner}/{repo}/{type:issues}/{index}"        => ["owner", "repo", "type", "index"],
        "/{owner}/{repo}/{type:pulls}/{index}"         => ["owner", "repo", "type", "index"],
        "/{owner}/{repo}/objects/{sha:[a-f0-9]{7,64}}" => ["owner", "repo", "sha"],
        "/users/{id}"                                  => ["id"],
      })
    end

    it "matches braces past unbalanced openers and escapes" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/a/{{id:[0-9]}", "GET"),
        Endpoint.new("/a/{x/{id:\\d{3}}", "GET"),
        Endpoint.new("/a/{id:\\}x}/y", "GET"),
      ]

      result = optimizer.normalize_url_shapes(endpoints)
      result[0].url.should eq("/a/{{id}")
      result[1].url.should eq("/a/{x/{id}")
      result[2].url.should eq("/a/{id}/y")
    end

    # Each unbalanced `{` used to rescan to the end of the URL.
    it "normalizes a URL full of unbalanced braces in linear time" do
      optimizer = EndpointOptimizer.new(logger, options)
      urls = ["/" + "{" * 20000, "/b" + "{/a" * 20000, "/c" + "{a:" * 20000]
      endpoints = urls.map { |url| Endpoint.new(url, "GET") }

      result = [] of Endpoint
      elapsed = Time.measure { result = optimizer.optimize_endpoints(endpoints) }

      result.size.should eq(3)
      elapsed.should be < 5.seconds
    end

    it "normalizes Django re_path named groups even when the body contains \\d / \\w classes" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/(?P<organization_slug>[^/]+)/issues/(?P<group_id>\\d+)/", "GET"),
        Endpoint.new("/api/0/(?P<event_id>[A-Fa-f0-9-]{32,36})/", "GET"),
      ]

      result = optimizer.normalize_url_shapes(endpoints)
      result[0].url.should eq("/{organization_slug}/issues/{group_id}/")
      result[1].url.should eq("/api/0/{event_id}/")
    end

    # `(?P<name>…)` is Python's spelling; `(?<name>…)` is what Perl 5.10+,
    # PCRE, .NET, Java, Ruby and JavaScript use. Only the first was handled,
    # so Dancer2's `get qr{/ticket/(?<code>[0-9]+)}` reached reports as the
    # literal URL `/ticket/(?<code>[0-9]+)` — disagreeing with the `code` path
    # param the analyzer had already recorded for it.
    it "normalizes plain (?<name>...) capture groups too" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/ticket/(?<code>[0-9]+)", "GET"),
        Endpoint.new("/(?<org>[^/]+)/issues/(?<id>\\d+)/", "GET"),
      ]

      result = optimizer.normalize_url_shapes(endpoints)
      result[0].url.should eq("/ticket/{code}")
      result[1].url.should eq("/{org}/issues/{id}/")
    end

    it "leaves lookbehind assertions alone" do
      # `(?<=` and `(?<!` open a lookbehind, not a name.
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/files/(?<=v2)report", "GET"),
        Endpoint.new("/files/(?<!beta)report", "GET"),
      ]

      result = optimizer.normalize_url_shapes(endpoints)
      result[0].url.should eq("/files/(?<=v2)report")
      result[1].url.should eq("/files/(?<!beta)report")
    end

    it "still skips verbatim Express regex-literal routes" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/^\\/api\\/(\\d+)$/", "GET"),
      ]

      result = optimizer.normalize_url_shapes(endpoints)
      result[0].url.should eq("/^\\/api\\/(\\d+)$/")
    end

    it "leaves regex anchors and literal dollar signs to the analyzers" do
      # Only the analyzer knows whether a route is a regex, so it strips the
      # anchors (`Noir::URLPath.strip_regex_anchors`). Here a `^` or `$` is
      # path text whatever the technology.
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        tech_endpoint("/^tags/?$", "GET", "python_django", "urls.py"),
        tech_endpoint("/dollar$", "GET", "ruby_grape", "api.rb"),
        tech_endpoint("/dollar$", "GET", "js_express", "app.js"),
        tech_endpoint("/price/$", "GET", "js_express", "app.js"),
        tech_endpoint("/^caret", "GET", "js_express", "app.js"),
        tech_endpoint("/keep$mid", "GET", "js_express", "app.js"),
        tech_endpoint("/dollar$", "GET", "python_flask", "app.py"),
        tech_endpoint("/^start", "GET", "ruby_sinatra", "app.rb"),
        tech_endpoint("/dollar$", "GET", "ruby_rails", "routes.rb"),
        tech_endpoint("/dollar$", "GET", "java_spring", "Ctrl.java"),
        tech_endpoint("/dollar$", "GET", "php_laravel", "web.php"),
        tech_endpoint("/dollar$", "GET", "oas3", "openapi.yaml"),
      ]

      result = optimizer.normalize_url_shapes(endpoints)
      result.map(&.url).should eq(endpoints.map(&.url))
    end
  end

  describe "combine_url_and_endpoints" do
    it "combines target URL with endpoints" do
      options["url"] = YAML::Any.new("https://example.com")
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/api/users", "GET"),
        Endpoint.new("api/data", "POST"),
      ]

      result = optimizer.combine_url_and_endpoints(endpoints)
      result[0].url.should eq("https://example.com/api/users")
      result[1].url.should eq("https://example.com/api/data")
    end

    it "returns unchanged endpoints when no target URL" do
      options["url"] = YAML::Any.new("")
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/api/users", "GET"),
      ]

      result = optimizer.combine_url_and_endpoints(endpoints)
      result[0].url.should eq("/api/users")
    end

    it "strips the target only as a leading prefix, not inside query values" do
      options["url"] = YAML::Any.new("https://example.com")
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        # The target host appears in a query value, not as a prefix — a
        # blanket gsub would drop it and corrupt the redirect target.
        Endpoint.new("/proxy?next=https://example.com/login", "GET"),
        # Already-prefixed endpoint should be de-duplicated to a single prefix.
        Endpoint.new("https://example.com/api/users", "GET"),
      ]

      result = optimizer.combine_url_and_endpoints(endpoints)
      result[0].url.should eq("https://example.com/proxy?next=https://example.com/login")
      result[1].url.should eq("https://example.com/api/users")
    end

    it "passes through absolute endpoint URLs on a different host" do
      options["url"] = YAML::Any.new("https://example.com")
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("https://cdn.other.com/assets/app.js", "GET"),
      ]

      result = optimizer.combine_url_and_endpoints(endpoints)
      # The scheme `//` must survive (no collapse) and the target must
      # not be prepended onto a self-contained absolute URL.
      result[0].url.should eq("https://cdn.other.com/assets/app.js")
    end
  end

  describe "add_path_parameters" do
    it "keeps literal Elixir interpolation markers alongside real placeholders" do
      optimizer = EndpointOptimizer.new(logger, options)
      path = %q(/한글/#{literal}/{version}/:id)
      endpoints = %w[elixir_phoenix elixir_plug elixir_bandit js_express].map do |tech|
        tech_endpoint(path, "GET", tech, "router.ex")
      end

      result = optimizer.add_path_parameters(endpoints)
      result.first(3).each do |endpoint|
        endpoint.url.should eq(path)
        endpoint.params.map(&.name).should eq(["version", "id"])
      end
      result.last.params.map(&.name).should eq(["literal", "version", "id"])
    end

    it "extracts parameters from curly brace patterns" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/users/{id}", "GET"),
        Endpoint.new("/posts/{id}/comments/{comment_id}", "GET"),
      ]

      result = optimizer.add_path_parameters(endpoints)
      result[0].params.size.should eq(1)
      result[0].params[0].name.should eq("id")
      result[0].params[0].param_type.should eq("path")

      result[1].params.size.should eq(2)
      result[1].params[0].name.should eq("id")
      result[1].params[1].name.should eq("comment_id")
    end

    # #3298: JAX-RS and Spring bind `{client-uuid}` / `{role.name}`; the
    # braces delimit the name, so `-` and `.` belong to it.
    it "keeps brace params whose names contain - or ." do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/clients/{client-uuid}/roles/{role.name}", "GET"),
        Endpoint.new("/x/{-bad}/{bad.}/{a b}", "GET"),
      ]

      result = optimizer.add_path_parameters(endpoints)
      result[0].params.map(&.name).should eq(["client-uuid", "role.name"])
      result[0].params.all? { |p| p.param_type == "path" }.should be_true
      result[1].params.should be_empty
    end

    it "extracts every variable from a comma-packed segment" do
      optimizer = EndpointOptimizer.new(logger, options)
      # Spring's matrix-style mapping packs sibling path variables into one
      # segment separated by commas (e.g.
      # @GetMapping("/bbox/{xMin},{yMin},{xMax},{yMax}")). Each is a path
      # param; only the first used to be captured.
      endpoints = [
        Endpoint.new("/bbox/{xMin},{yMin},{xMax},{yMax}", "GET"),
        Endpoint.new("/user/{userName}/location/{x},{y}", "PUT"),
      ]

      result = optimizer.add_path_parameters(endpoints)
      result[0].params.map(&.name).should eq(["xMin", "yMin", "xMax", "yMax"])
      result[0].params.all? { |p| p.param_type == "path" }.should be_true
      result[1].params.map(&.name).should eq(["userName", "x", "y"])
    end

    it "does not treat regex quantifiers as curly brace path params" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/archive/\\d{4}/", "GET"),
        Endpoint.new("/archive/{year}/", "GET"),
      ]

      result = optimizer.add_path_parameters(endpoints)

      result[0].params.should be_empty
      result[1].params.map(&.name).should eq(["year"])
    end

    it "extracts parameters from colon patterns" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/users/:id", "GET"),
        Endpoint.new("/posts/:post_id/edit", "GET"),
      ]

      result = optimizer.add_path_parameters(endpoints)
      result[0].params.size.should eq(1)
      result[0].params[0].name.should eq("id")

      result[1].params.size.should eq(1)
      result[1].params[0].name.should eq("post_id")
    end

    it "strips colon path parameter suffixes from the parameter name" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/geo/:ip?", "GET"),          # Fiber / Express optional segment
        Endpoint.new("/users/:id(\\d+)", "GET"),   # Express regex-constrained segment
        Endpoint.new("/assets/:file.json", "GET"), # Play/format suffix
      ]

      result = optimizer.add_path_parameters(endpoints)
      result[0].params.map(&.name).should eq(["ip"])
      result[1].params.map(&.name).should eq(["id"])
      result[2].params.map(&.name).should eq(["file"])
    end

    it "does not duplicate a path param the analyzer already recorded with a type" do
      optimizer = EndpointOptimizer.new(logger, options)
      # Haskell's Servant/Yesod analyzers store the captured type in the param
      # `value` (e.g. `Capture "id" Int`). The URL-derived param has an empty
      # value, so an exact-struct dedup used to miss it and add a duplicate.
      endpoints = [
        Endpoint.new("/users/:id", "GET", [Param.new("id", "Int", "path")]),
        Endpoint.new("/sites/{site_id}", "GET", [Param.new("site_id", "SiteId", "path")]),
        Endpoint.new("/files/*path", "GET", [Param.new("path", "Text", "path")]),
      ]

      result = optimizer.add_path_parameters(endpoints)
      result.each do |endpoint|
        path_params = endpoint.params.select { |param| param.param_type == "path" }
        path_params.size.should eq(1)
        # The analyzer-supplied type must survive (no empty-value clobber).
        path_params[0].value.should_not eq("")
      end
    end

    it "reconciles ruby path params against same-named query/body params" do
      optimizer = EndpointOptimizer.new(logger, options)
      ruby_details = Details.new
      ruby_details.technology = "ruby_rails"
      other_details = Details.new
      other_details.technology = "lucky"

      endpoints = [
        # Rack frameworks merge path captures into params, so the body
        # `params[:id]` for /users/:id IS the path value — drop the query dup.
        Endpoint.new("/users/:id", "GET", [Param.new("id", "", "query"), Param.new("token", "", "query")], ruby_details),
        # Non-ruby (Lucky) keeps separate typed path/query buckets — keep both.
        Endpoint.new("/users/:id", "GET", [Param.new("id", "", "query")], other_details),
      ]

      result = optimizer.add_path_parameters(endpoints)

      ruby_params = result[0].params
      ruby_params.count { |p| p.name == "id" }.should eq(1)
      ruby_params.find! { |p| p.name == "id" }.param_type.should eq("path")
      ruby_params.any? { |p| p.name == "token" && p.param_type == "query" }.should be_true

      result[1].params.count { |p| p.name == "id" }.should eq(2) # path + query both kept
    end

    it "names catch-all path variables without the leading asterisk" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/files/{*path}", "GET"), # Spring / Armeria / ASP.NET
        Endpoint.new("/static/{*remaining}/raw", "GET"),
      ]

      result = optimizer.add_path_parameters(endpoints)
      result[0].params.size.should eq(1)
      result[0].params[0].name.should eq("path")
      result[0].params[0].param_type.should eq("path")

      result[1].params.size.should eq(1)
      result[1].params[0].name.should eq("remaining")
    end

    it "names optional and multi-segment brace params without their markers" do
      optimizer = EndpointOptimizer.new(logger, options)
      result = optimizer.add_path_parameters([
        Endpoint.new("/users/{userId}/posts/{postId?}", "GET"), # hapi / ASP.NET optional
        Endpoint.new("/files/{path*}", "GET"),                  # hapi multi-segment
        Endpoint.new("/pair/{parts*2}", "GET"),
      ])
      result[0].params.map(&.name).should eq(["userId", "postId"])
      result[1].params.map(&.name).should eq(["path"])
      result[2].params.map(&.name).should eq(["parts"])
    end

    it "ignores bare glob splats that are not real parameter names" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/glob/**", "GET"),      # Armeria glob: captures `*`, not a name
        Endpoint.new("/assets/*file", "GET"), # named splat is still a parameter
      ]

      result = optimizer.add_path_parameters(endpoints)
      result[0].params.size.should eq(0)

      result[1].params.size.should eq(1)
      result[1].params[0].name.should eq("file")
      result[1].params[0].param_type.should eq("path")
    end

    it "extracts parameters from angle bracket patterns" do
      optimizer = EndpointOptimizer.new(logger, options)
      flask = Details.new
      flask.technology = "python_flask"
      django = Details.new
      django.technology = "python_django"
      marten = Details.new
      marten.technology = "crystal_marten"
      express = Details.new
      express.technology = "js_express"

      endpoints = [
        Endpoint.new("/users/<id>", "GET", [] of Param, flask),
        Endpoint.new("/posts/<int:post_id>", "GET", [] of Param, django), # Django style
        Endpoint.new("/items/<name:str>", "GET", [] of Param, marten),    # Marten style
        # Express keeps the brackets. They are not placeholders, and a
        # partial `<word>` must not become a path param.
        Endpoint.new("/files/<id>", "GET", [] of Param, express),
        Endpoint.new("/users/<script>alert(1)</script>", "GET", [] of Param, express),
        Endpoint.new("/plain/<id>", "GET"),
      ]

      result = optimizer.add_path_parameters(endpoints)
      result[0].params.size.should eq(1)
      result[0].params[0].name.should eq("id")

      result[1].params.size.should eq(1)
      result[1].params[0].name.should eq("post_id")

      result[2].params.size.should eq(1)
      result[2].params[0].name.should eq("name")

      result[3].params.should be_empty
      result[3].url.should eq("/files/<id>")
      result[4].params.should be_empty
      result[4].url.should eq("/users/<script>alert(1)</script>")
      result[5].params.map(&.name).should eq(["id"])
    end

    it "splits colon params joined by a hyphen or a dot" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [
        Endpoint.new("/flights/:from-:to", "GET"),       # Express docs
        Endpoint.new("/plantae/:genus.:species", "GET"), # Express docs
        Endpoint.new("/maven/:group-id/:artifact-id", "GET"),
      ]

      result = optimizer.add_path_parameters(endpoints)
      result[0].params.map(&.name).should eq(["from", "to"])
      result[1].params.map(&.name).should eq(["genus", "species"])
      result[2].params.map(&.name).should eq(["group-id", "artifact-id"])
    end

    it "names a regex placeholder whose constraint has an {n} quantifier" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [Endpoint.new("/items/{id:[0-9]{3}}", "GET")]

      result = optimizer.add_path_parameters(endpoints)
      result[0].params.map(&.name).should eq(["id"])
    end

    it "takes the name after the converter for Django and Flask placeholders" do
      optimizer = EndpointOptimizer.new(logger, options)
      django = Details.new
      django.technology = "python_django"
      flask = Details.new
      flask.technology = "python_flask"
      sanic = Details.new
      sanic.technology = "python_sanic"
      marten = Details.new
      marten.technology = "crystal_marten"

      endpoints = [
        # Custom converter from `register_converter(..., "yyyy")`.
        Endpoint.new("/articles/<yyyy:year>/", "GET", [] of Param, django),
        # Werkzeug converters with arguments.
        Endpoint.new("/n/<int(signed=True):num>", "GET", [] of Param, flask),
        Endpoint.new("/k/<any(about, help):page>", "GET", [] of Param, flask),
        # Name-first frameworks keep their order.
        Endpoint.new("/users/<id:int>", "GET", [] of Param, sanic),
        Endpoint.new("/posts/<pk:custom>", "GET", [] of Param, marten),
        # Name-first, and not converter-first: arguments are still not part
        # of the name (`float(signed=True)` must not survive as the param).
        Endpoint.new("/v/<float(signed=True):ratio>", "GET", [] of Param, sanic),
      ]

      result = optimizer.add_path_parameters(endpoints)
      result.map(&.params.map(&.name)).should eq([["year"], ["num"], ["page"], ["id"], ["pk"], ["ratio"]])
    end

    it "lets a path param the analyzer recorded settle the angle-bracket order" do
      optimizer = EndpointOptimizer.new(logger, options)
      endpoints = [Endpoint.new("/r/<report_id:hexid>", "GET", [Param.new("report_id", "", "path")])]

      result = optimizer.add_path_parameters(endpoints)
      result[0].params.map(&.name).should eq(["report_id"])
    end

    describe "with a path value configured" do
      it "does not rewrite a param whose name extends another's" do
        options["set_pvalue"] = YAML::Any.new([YAML::Any.new("FUZZ")])
        optimizer = EndpointOptimizer.new(logger, options)
        endpoints = [
          Endpoint.new("/users/:id/files/:identifier", "GET"),
          Endpoint.new("/a/:id-:idx", "GET"),
          Endpoint.new("/s/*path/t/*pathname", "GET"),
          Endpoint.new("/flights/:from-:to", "GET"),
        ]

        result = optimizer.add_path_parameters(endpoints)
        result[0].url.should eq("/users/FUZZ/files/FUZZ")
        result[1].url.should eq("/a/FUZZ-FUZZ")
        result[2].url.should eq("/s/FUZZ/t/FUZZ")
        result[3].url.should eq("/flights/FUZZ-FUZZ")
      end

      it "substitutes only the named param and leaves its neighbours alone" do
        options["set_pvalue_path"] = YAML::Any.new([YAML::Any.new("id=7")])
        optimizer = EndpointOptimizer.new(logger, options)
        endpoints = [
          Endpoint.new("/users/:id/files/:identifier", "GET"),
          Endpoint.new("/a/:id-:idx", "GET"),
          Endpoint.new("/b/{id}/{identifier}", "GET"),
        ]

        result = optimizer.add_path_parameters(endpoints)
        result[0].url.should eq("/users/7/files/:identifier")
        result[1].url.should eq("/a/7-:idx")
        result[2].url.should eq("/b/7/{identifier}")
      end

      it "replaces a colon param's constraint and modifier but keeps a format suffix" do
        options["set_pvalue_path"] = YAML::Any.new([YAML::Any.new("id=7"), YAML::Any.new("lang=en")])
        optimizer = EndpointOptimizer.new(logger, options)
        endpoints = [
          Endpoint.new("/users/:id(\\d+)", "GET"),
          Endpoint.new("/geo/:id?", "GET"),
          Endpoint.new("/docs/:lang.json", "GET"),
        ]

        result = optimizer.add_path_parameters(endpoints)
        result[0].url.should eq("/users/7")
        result[1].url.should eq("/geo/7")
        result[2].url.should eq("/docs/en.json")
      end

      it "keeps a query string that follows a colon param" do
        options["set_pvalue"] = YAML::Any.new([YAML::Any.new("FUZZ")])
        optimizer = EndpointOptimizer.new(logger, options)
        endpoints = [
          Endpoint.new("/u/:id?sort=asc", "GET"),
          Endpoint.new("/u/:id?/edit", "GET"),  # optional segment marker
          Endpoint.new("/r/:from?-:to", "GET"), # optional before a joined param
          Endpoint.new("/v/:id?", "GET"),       # optional at the end
        ]

        result = optimizer.add_path_parameters(endpoints)
        result[0].url.should eq("/u/FUZZ?sort=asc")
        result[1].url.should eq("/u/FUZZ/edit")
        result[2].url.should eq("/r/FUZZ-FUZZ")
        result[3].url.should eq("/v/FUZZ")
      end

      it "replaces an Express constraint that has its own {n} quantifier" do
        options["set_pvalue"] = YAML::Any.new([YAML::Any.new("FUZZ")])
        optimizer = EndpointOptimizer.new(logger, options)
        endpoints = [
          Endpoint.new("/u/:id(\\d{3})", "GET"),
          Endpoint.new("/u/:id(\\d{3})/x/:name", "GET"),
        ]

        result = optimizer.add_path_parameters(endpoints)
        result[0].url.should eq("/u/FUZZ")
        result[1].url.should eq("/u/FUZZ/x/FUZZ")
        result[1].params.map(&.name).should eq(["id", "name"])
      end

      it "replaces a whole regex placeholder whose constraint has an {n} quantifier" do
        options["set_pvalue_path"] = YAML::Any.new([YAML::Any.new("id=7")])
        optimizer = EndpointOptimizer.new(logger, options)
        endpoints = [Endpoint.new("/items/{id:[0-9]{3}}", "GET")]

        result = optimizer.add_path_parameters(endpoints)
        result[0].url.should eq("/items/7")
      end

      it "records the substituted value on the path param" do
        options["set_pvalue_path"] = YAML::Any.new([YAML::Any.new("id=7")])
        optimizer = EndpointOptimizer.new(logger, options)
        endpoints = [Endpoint.new("/users/{id}/{name}", "GET")]

        result = optimizer.add_path_parameters(endpoints)
        result[0].params.map { |param| {param.name, param.value} }.should eq([{"id", "7"}, {"name", ""}])
      end
    end
  end

  describe "apply_pvalue" do
    it "applies configured parameter values" do
      options["set_pvalue"] = YAML::Any.new([YAML::Any.new("name=FUZZ")])
      optimizer = EndpointOptimizer.new(logger, options)

      result = optimizer.apply_pvalue("query", "name", "original")
      result.should eq("FUZZ")
    end

    it "returns original value when no configuration matches" do
      options["set_pvalue"] = YAML::Any.new([] of YAML::Any)
      optimizer = EndpointOptimizer.new(logger, options)

      result = optimizer.apply_pvalue("query", "unknown", "original")
      result.should eq("original")
    end

    it "applies a json rule to a param the analyzer spelled `body`" do
      options["set_pvalue_json"] = YAML::Any.new([YAML::Any.new("id=FUZZ")])
      optimizer = EndpointOptimizer.new(logger, options)

      # `body` is the alias fourteen analyzers use for a request-body field.
      # Rules are keyed by the canonical bucket, so the lookup has to be too.
      endpoint = Endpoint.new("/deleteUser", "POST")
      endpoint.push_param(Param.new("id", "", "body"))

      result = optimizer.optimize([endpoint])
      result[0].params[0].value.should eq("FUZZ")
    end
  end

  describe "full optimization workflow" do
    it "runs complete optimization pipeline" do
      options["url"] = YAML::Any.new("https://api.example.com")
      options["set_pvalue"] = YAML::Any.new([YAML::Any.new("id=123")])
      optimizer = EndpointOptimizer.new(logger, options)

      endpoints = [
        Endpoint.new("/users/{id}", "GET"),
        Endpoint.new("users/{id}", "GET"), # duplicate with different slash
        Endpoint.new("/posts/:post_id", "POST"),
      ]

      result = optimizer.optimize(endpoints)

      # Should have 2 unique endpoints after deduplication
      result.size.should eq(2)

      # URLs should be combined with target URL
      result.all?(&.url.includes?("https://api.example.com")).should be_true

      # Parameters should be extracted. Look endpoints up by URL rather
      # than by index — ordering follows the source-location sort.
      users = result.find!(&.url.includes?("/users/"))
      posts = result.find!(&.url.includes?("/posts/"))

      users.params.size.should eq(1)
      users.params[0].name.should eq("id")
      users.params[0].param_type.should eq("path")

      posts.params.size.should eq(1)
      posts.params[0].name.should eq("post_id")
      posts.params[0].param_type.should eq("path")
    end
  end
end

describe "EndpointOptimizer source-document merges" do
  logger = NoirLogger.new(false, false, false, false)

  it "keeps the code's path params when a collection that sorts first is promoted" do
    optimizer = EndpointOptimizer.new(logger, create_test_options)
    collection = tech_endpoint("/users/:userId", "GET", "postman", "aaa.postman_collection.json")
    collection.params << Param.new("userId", "42", "path")
    code = tech_endpoint("/users/:id", "GET", "js_express", "server.js", 3)
    code.params << Param.new("id", "", "path")
    code.params << Param.new("q", "", "query")

    result = optimizer.optimize_endpoints([collection, code])
    result.size.should eq(1)
    result[0].url.should eq("/users/:id")
    result[0].params.map { |param| {param.name, param.param_type} }.sort!.should eq([{"id", "path"}, {"q", "query"}])
  end

  it "keeps a noise-named header the code reads when a collection sorts first" do
    optimizer = EndpointOptimizer.new(logger, create_test_options)
    collection = tech_endpoint("/cors", "POST", "postman", "aaa.postman_collection.json")
    collection.params << Param.new("Accept", "", "header")
    code = tech_endpoint("/cors", "POST", "js_express", "server.js", 3)
    code.params << Param.new("origin", "", "header")

    result = optimizer.optimize_endpoints([collection, code])
    result[0].params.map(&.name).should eq(["origin"])
  end

  it "gives struct copies their own params and tags" do
    optimizer = EndpointOptimizer.new(logger, create_test_options)
    admin = tech_endpoint("/admin/stats", "GET", "rust_warp", "main.rs", 7)
    open = admin
    open.url = "/public/stats"

    result = optimizer.optimize_endpoints([admin, open])
    result[0].params << Param.new("leak", "", "path")
    result[0].add_tag(Tag.new("admin", "", "test"))
    result[1].params.should be_empty
    result[1].tags.should be_empty
  end

  it "folds a concrete collection request into a colon or angle-bracket template" do
    optimizer = EndpointOptimizer.new(logger, create_test_options)
    result = optimizer.optimize_endpoints([
      tech_endpoint("/users/:id", "GET", "js_express", "server.js", 3),
      tech_endpoint("/items/<int:id>", "GET", "python_flask", "app.py", 3),
      tech_endpoint("/users/42", "GET", "postman", "c.postman_collection.json"),
      tech_endpoint("/items/7", "GET", "postman", "c.postman_collection.json"),
    ])
    result.map(&.url).sort!.should eq(["/items/<int:id>", "/users/:id"])
  end

  it "prefers a rule naming the param over a type-wide default regardless of order" do
    options = create_test_options
    options["set_pvalue_query"] = YAML::Any.new([YAML::Any.new("1"), YAML::Any.new("limit=10")])
    optimizer = EndpointOptimizer.new(logger, options)
    optimizer.apply_pvalue("query", "limit", "").should eq("10")
    optimizer.apply_pvalue("query", "page", "").should eq("1")
  end

  it "keeps a URL value whole instead of splitting it at the scheme colon" do
    options = create_test_options
    options["set_pvalue_query"] = YAML::Any.new([YAML::Any.new("https://evil.example/")])
    optimizer = EndpointOptimizer.new(logger, options)
    optimizer.apply_pvalue("query", "q", "").should eq("https://evil.example/")

    options["set_pvalue_query"] = YAML::Any.new([YAML::Any.new("http://localhost:8080/cb?a=b")])
    EndpointOptimizer.new(logger, options).apply_pvalue("query", "q", "").should eq("http://localhost:8080/cb?a=b")
    options["set_pvalue_query"] = YAML::Any.new([YAML::Any.new("cb=http://localhost:8080/x")])
    EndpointOptimizer.new(logger, options).apply_pvalue("query", "cb", "").should eq("http://localhost:8080/x")
  end

  it "keeps two collection templates that would fold into each other" do
    optimizer = EndpointOptimizer.new(logger, create_test_options)
    result = optimizer.optimize_endpoints([
      tech_endpoint("/users/:userId", "GET", "postman", "c.postman_collection.json"),
      tech_endpoint("/users/:id", "GET", "postman", "c.postman_collection.json"),
    ])
    result.size.should eq(1)
  end

  it "does not copy extra body params from an http_file into a merged code endpoint" do
    optimizer = EndpointOptimizer.new(logger, create_test_options)

    code_ep = Endpoint.new("/api/v2/echo", "POST", [Param.new("message", "", "json")])
    code_ep.details = tech_details("src/echo.cr", 14, "crystal_kemal")

    http_ep = Endpoint.new("/api/v2/echo", "POST", [
      Param.new("message", "hello", "json"),
      Param.new("timestamp", "2025-01-01T00:00:00Z", "json"),
      Param.new("debug", "true", "json"),
    ])
    http_ep.details = tech_details("requests/api.http", 22, "http_file")

    merged = optimizer.optimize_endpoints([code_ep, http_ep])
    merged.size.should eq(1)
    merged[0].params.map(&.name).should eq(["message"])
    merged[0].params.first.value.should eq("hello")
  end

  it "keeps a test request's form fields off a handler that reads its own params" do
    optimizer = EndpointOptimizer.new(logger, create_test_options)

    code_ep = Endpoint.new("/password/reset", "POST", [Param.new("token", "", "query"), Param.new("password", "", "query")])
    code_ep.details = tech_details("src/main/java/x/C.java", 5, "java_spring")

    http_ep = Endpoint.new("/password/reset", "POST", [
      Param.new("userId", "42", "form"),
      Param.new("password", "example-pass", "form"),
      Param.new("passwordConfirm", "example-pass", "form"),
    ])
    http_ep.details = tech_details("src/test/http/probe.http", 2, "http_file")

    {[code_ep, http_ep], [http_ep, code_ep]}.each do |order|
      merged = optimizer.optimize_endpoints(order)
      merged.size.should eq(1)
      merged[0].params.map { |p| "#{p.param_type}:#{p.name}" }.sort!.should eq(["query:password", "query:token"])
    end
  end

  it "keeps a test request's body for a handler that reads only a header" do
    optimizer = EndpointOptimizer.new(logger, create_test_options)

    code_ep = Endpoint.new("/whole", "POST", [Param.new("x-api-key", "", "header")])
    code_ep.details = tech_details("app.js", 4, "js_express")

    http_ep = Endpoint.new("/whole", "POST", [Param.new("title", "t", "json")])
    http_ep.details = tech_details("requests.http", 8, "http_file")

    merged = optimizer.optimize_endpoints([code_ep, http_ep])
    merged.size.should eq(1)
    merged[0].params.map(&.name).sort!.should eq(["title", "x-api-key"])
  end

  it "keeps a test request's body as the hint for a handler with no params of its own" do
    optimizer = EndpointOptimizer.new(logger, create_test_options)

    code_ep = Endpoint.new("/items/{id}", "PUT", [Param.new("id", "", "path")])
    code_ep.details = tech_details("src/items.js", 3, "js_express")

    http_ep = Endpoint.new("/items/7", "PUT", [Param.new("name", "lamp", "json")])
    http_ep.details = tech_details("requests/api.http", 4, "http_file")

    merged = optimizer.optimize_endpoints([code_ep, http_ep])
    merged.size.should eq(1)
    merged[0].params.map(&.name).sort!.should eq(["id", "name"])
  end
end

private def tech_details(path : String, line : Int32, technology : String) : Details
  details = Details.new(PathInfo.new(path, line))
  details.technology = technology
  details
end
