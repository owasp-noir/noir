require "spec"
require "../../../src/miniparsers/kotlin_ktor_route_extractor_ts"

describe Noir::TreeSitterKotlinKtorRouteExtractor do
  it "emits routes from a flat routing block" do
    source = <<-KT
      routing {
          get("/") { call.respondText("hi") }
          post("/users") { call.respondText("ok") }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/"},
      {"POST", "/users"},
    ])
  end

  it "composes route() prefixes onto nested verbs" do
    source = <<-KT
      routing {
          route("/api") {
              get("/status") { }
              route("/v1") {
                  get("/health") { }
                  post("/submit") { }
              }
          }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/api/status"},
      {"GET", "/api/v1/health"},
      {"POST", "/api/v1/submit"},
    ])
  end

  it "extracts routes from Route extension functions" do
    source = <<-KT
      import io.ktor.server.routing.Route

      fun Route.customerRoutes() {
          route("/customer") {
              get { }
              post("/{id}") { }
          }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/customer"},
      {"POST", "/customer/{id}"},
    ])
  end

  it "extracts routes from modified Route extension functions" do
    source = <<-KT
      import io.ktor.server.routing.Route

      private fun Route.adminRoutes() {
          get("/admin") { }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/admin"},
    ])
  end

  it "extracts route(path, method) handlers" do
    source = <<-KT
      routing {
          route("/hello", HttpMethod.Get) {
              handle { call.respondText("ok") }
          }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/hello"},
    ])
  end

  it "resolves constant and templated route paths" do
    source = <<-KT
      package com.example

      object Paths {
          const val API = "/api"
      }

      const val USERS = "/users"

      routing {
          route(Paths.API + "/v1") {
              get(USERS) { }
              get("/tenants/$tenantId/items") { }
          }
      }
      KT

    constants = Noir::TreeSitterKotlinKtorRouteExtractor.extract_string_constants(source)
    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source, constants)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/api/v1/users"},
      {"GET", "/api/v1/tenants/{tenantId}/items"},
    ])
  end

  it "does not resolve route paths from project-wide bare constants" do
    source = <<-KT
      routing {
          get(USERS) { }
          route(API) {
              get("/nested") { }
          }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source, {
      "USERS" => "/wrong-users",
      "API"   => "/wrong-api",
    })
    routes.should be_empty
  end

  it "does not drop qualifiers when resolving route constants" do
    source = <<-KT
      routing {
          get(Other.API) { }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source, {
      "API" => "/wrong",
    })
    routes.should be_empty
  end

  it "treats install(RoutingRoot) as a routing entry point" do
    source = <<-KT
      fun Application.module() {
          install(RoutingRoot) {
              get("/installed") { }
          }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/installed"},
    ])
  end

  it "treats authenticate{} as a passthrough wrapper" do
    source = <<-KT
      routing {
          authenticate("auth-jwt") {
              get("/profile") { }
              route("/admin") {
                  get("/dashboard") { }
              }
          }
          get("/health") { }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/profile"},
      {"GET", "/admin/dashboard"},
      {"GET", "/health"},
    ])
  end

  it "supports all standard verbs" do
    source = <<-KT
      routing {
          get("/a") { }
          post("/b") { }
          put("/c") { }
          delete("/d") { }
          patch("/e") { }
          head("/f") { }
          options("/g") { }
          query("/h") { }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map(&.verb).should eq(["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS", "QUERY"])
  end

  it "extracts HTTP QUERY routes from verb builder, HttpMethod.Query, and nested route prefixes" do
    source = <<-KT
      routing {
          query("/search") {
              val query = call.receive<SearchRequest>()
              val filter = call.parameters["filter"]
          }
          route("/items", HttpMethod.Query) {
              handle { call.respondText("items") }
          }
          route("/actions") {
              method(HttpMethod.Query) {
                  handle { call.respondText("actions") }
              }
              query("/lookup") { }
          }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"QUERY", "/search"},
      {"QUERY", "/items"},
      {"QUERY", "/actions"},
      {"QUERY", "/actions/lookup"},
    ])
    routes[0].receive_type.should eq("SearchRequest")
    routes[0].has_body?.should be_true
    routes[0].query_params.should eq(["filter"])
  end

  describe "handler-body parameter scan" do
    it "captures call.receive<T>() as the receive_type" do
      source = <<-KT
        routing {
            post("/users") {
                val user = call.receive<User>()
                call.respondText("ok")
            }
        }
        KT

      route = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).first
      route.receive_type.should eq("User")
    end

    it "captures call.parameters[\"name\"] entries" do
      source = <<-KT
        routing {
            get("/items/{id}") {
                val id = call.parameters["id"]
                val category = call.parameters["category"]
            }
        }
        KT

      route = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).first
      route.query_params.should eq(["id", "category"])
    end

    it "captures call.request.headers[\"name\"] entries" do
      source = <<-KT
        routing {
            put("/x") {
                val key = call.request.headers["X-API-Key"]
                val auth = call.request.headers["Authorization"]
            }
        }
        KT

      route = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).first
      route.header_params.should eq(["X-API-Key", "Authorization"])
    end

    it "captures common query, header, body, and form access variants" do
      source = <<-KT
        routing {
            post("/profile") {
                val query = call.request.queryParameters["preview"]
                val page = call.request.queryParameters.get("page")
                val id = call.parameters.get("id")
                val apiKey = call.request.headers.get("X-API-Key")
                val auth = call.request.header("Authorization")
                val form = call.receiveParameters()
                val email = form["email"]
                val phone = form.get("phone")
                val body = call.receiveText()
            }
        }
        KT

      route = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).first
      route.has_body?.should be_true
      route.query_params.should eq(["preview", "page", "id"])
      route.header_params.should eq(["X-API-Key", "Authorization"])
      route.form_params.should eq(["email", "phone"])
    end

    it "treats call.receive<Parameters>() as a form body, like call.receiveParameters()" do
      source = <<-KT
        routing {
            post("/login") {
                val post = call.receive<Parameters>()
                val userId = post["userId"] ?: return@post call.respondRedirect("/login")
                val password = post.get("password")
                call.respondText("$userId $password")
            }
            post("/json") {
                val user = call.receive<User>()
            }
        }
        KT

      routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
      login = routes.find! { |r| r.path == "/login" }
      login.receive_type.should be_nil
      login.has_body?.should be_false
      login.form_params.should eq(["userId", "password"])

      json = routes.find! { |r| r.path == "/json" }
      json.receive_type.should eq("User")
      json.has_body?.should be_true
    end

    it "ignores params on sibling routes" do
      source = <<-KT
        routing {
            get("/a") {
                val id = call.parameters["a"]
            }
            get("/b") {
                val id = call.parameters["b"]
            }
        }
        KT

      routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
      routes[0].query_params.should eq(["a"])
      routes[1].query_params.should eq(["b"])
    end
  end

  it "uses the current route prefix for verb DSL calls without a path argument" do
    source = <<-KT
      routing {
          route("/items") {
              get { call.respondText("ok") }
          }
          get("/real") { }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/items"},
      {"GET", "/real"},
    ])
  end

  it "does not treat unrelated get calls as routes outside routing contexts" do
    source = <<-KT
      fun helper(client: HttpClient) {
          client.get("/external")
          get("/local-helper")
      }

      routing {
          get("/real") { }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map(&.path).should eq(["/real"])
  end

  it "tracks the source line of the verb call" do
    source = <<-KT
      routing {
          get("/a") { }
          get("/b") { }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    (routes[1].line - routes[0].line).should eq(1)
  end

  it "emits WebSocket and SSE handlers as GET routes" do
    source = <<-KT
      routing {
          webSocket("/echo") { }
          sse("/events") { }
          route("/v1") {
              webSocket("/feed") { }
          }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/echo"},
      {"GET", "/events"},
      {"GET", "/v1/feed"},
    ])
  end

  it "does not mistake a plugin config DSL lambda for an HTTP verb route" do
    source = <<-KT
      routing {
          install(CachingHeaders) {
              options { call, content -> null }
          }
          route("/index") {
              get { call.respondText("Index") }
          }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    # The `options { }` inside install(CachingHeaders) is config, not an
    # OPTIONS route; only the real GET /index should surface.
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/index"},
    ])
  end

  it "surfaces staticResources / staticFiles mounts as GET routes" do
    source = <<-KT
      routing {
          staticResources("/assets", "files")
          staticFiles("/r", File("uploads"))
          route("/v1") {
              staticResources("/static", "web") { }
          }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/assets"},
      {"GET", "/r"},
      {"GET", "/v1/static"},
    ])
  end

  describe "type-safe resource routing" do
    it "resolves @Resource routes, composing nested + parent paths" do
      source = <<-KT
        @Resource("/articles")
        class Articles {
            @Resource("new")
            class New(val parent: Articles)
            @Resource("{id}")
            class Id(val parent: Articles, val id: Long) {
                @Resource("edit")
                class Edit(val parent: Id)
            }
        }

        fun Application.module() {
            routing {
                get<Articles> { }
                get<Articles.New> { }
                post<Articles> { }
                get<Articles.Id> { }
                get<Articles.Id.Edit> { }
            }
        }
        KT

      resources = Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(source)
      paths = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resource_paths(resources)
      routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source, resource_paths: paths)
      routes.map { |r| {r.verb, r.path} }.should eq([
        {"GET", "/articles"},
        {"GET", "/articles/new"},
        {"POST", "/articles"},
        {"GET", "/articles/{id}"},
        {"GET", "/articles/{id}/edit"},
      ])
    end

    it "composes a constructor-property parent resource declared elsewhere" do
      api_module = <<-KT
        @Resource("/api")
        data object Root
        KT
      routes_module = <<-KT
        @Resource("/tags")
        class TagsResource(val root: Root = Root)

        fun Route.tagRoutes() {
            get<TagsResource> { }
        }
        KT

      resources = Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(api_module) +
                  Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(routes_module)
      paths = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resource_paths(resources)
      routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(routes_module, resource_paths: paths)
      routes.map { |r| {r.verb, r.path} }.should eq([
        {"GET", "/api/tags"},
      ])
    end

    it "leaves ambiguous simple parent resources unresolved" do
      alpha_root = <<-KT
        @Resource("/alpha")
        data object Root
        KT
      beta_root = <<-KT
        @Resource("/beta")
        data object Root
        KT
      child = <<-KT
        @Resource("/articles")
        class ArticleList(val root: Root, val limit: Int = 20)

        fun Route.articleRoutes() {
            get<ArticleList> { }
        }
        KT

      resources = Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(alpha_root) +
                  Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(beta_root) +
                  Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(child)
      paths = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resource_paths(resources)

      paths.has_key?("Root").should be_false
      route = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(child, resource_paths: paths).first
      route.not_nil!.path.should eq("/articles")
      route.not_nil!.query_params.should eq(["limit"])
    end

    it "resolves same-named resources through package-qualified types" do
      alpha = <<-KT
        package com.alpha

        @Resource("/alpha")
        class Root

        @Resource("/items")
        data class ItemList(val root: Root)
        KT
      beta = <<-KT
        package com.beta

        @Resource("/beta")
        class Root

        @Resource("/items")
        data class ItemList(val root: Root)
        KT
      routes_source = <<-KT
        fun Route.alphaRoutes() {
            get<com.alpha.ItemList> { }
            get<com.beta.ItemList> { }
        }
        KT

      resources = Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(alpha) +
                  Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(beta)
      paths = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resource_paths(resources)
      routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(routes_source, resource_paths: paths)
      routes.map(&.path).should eq(["/alpha/items", "/beta/items"])
    end

    it "resolves imported parent resources even when simple names collide" do
      alpha_root = <<-KT
        package com.alpha
        @Resource("/alpha")
        class Root
        KT
      beta_root = <<-KT
        package com.beta
        @Resource("/beta")
        class Root
        KT
      child = <<-KT
        package com.api
        import com.alpha.Root

        @Resource("/items")
        class ItemList(val root: Root)
        KT
      routes_source = <<-KT
        package com.api
        fun Route.routes() { get<ItemList> { } }
        KT

      resources = Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(alpha_root) +
                  Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(beta_root) +
                  Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(child)
      paths = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resource_paths(resources)
      routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(routes_source, resource_paths: paths)
      routes.map(&.path).should eq(["/alpha/items"])
    end

    it "resolves an imported simple name when resource classes collide across packages" do
      alpha = <<-KT
        package com.alpha

        @Resource("/alpha")
        class AlphaRoot

        @Resource("/items")
        class ItemList(val root: AlphaRoot)
        KT
      beta = <<-KT
        package com.beta

        @Resource("/beta")
        class BetaRoot

        @Resource("/items")
        class ItemList(val root: BetaRoot)
        KT
      alpha_routes = <<-KT
        package api.alpha
        import com.alpha.ItemList

        fun Route.routes() {
            get<ItemList> { }
        }
        KT
      beta_routes = <<-KT
        package api.beta
        import com.beta.ItemList

        fun Route.routes() {
            get<ItemList> { }
        }
        KT

      resources = Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(alpha) +
                  Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(beta)
      paths = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resource_paths(resources)
      alpha_result = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(alpha_routes, resource_paths: paths)
      beta_result = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(beta_routes, resource_paths: paths)
      alpha_result.map(&.path).should eq(["/alpha/items"])
      beta_result.map(&.path).should eq(["/beta/items"])
    end

    it "resolves resource aliases from wildcard imports" do
      alpha = <<-KT
        package com.alpha
        @Resource("/alpha")
        class ItemList
        KT
      beta = <<-KT
        package com.beta
        @Resource("/beta")
        class ItemList
        KT
      alpha_routes = <<-KT
        package api.alpha
        import com.alpha.*

        fun Route.routes() { get<ItemList> { } }
        KT
      beta_routes = <<-KT
        package api.beta
        import com.beta.*

        fun Route.routes() { get<ItemList> { } }
        KT

      resources = Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(alpha) +
                  Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(beta)
      paths = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resource_paths(resources)
      alpha_result = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(alpha_routes, resource_paths: paths)
      beta_result = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(beta_routes, resource_paths: paths)
      alpha_result.map(&.path).should eq(["/alpha"])
      beta_result.map(&.path).should eq(["/beta"])
    end

    it "does not treat an unrelated nested resource alias as a wildcard package type" do
      alpha = <<-KT
        package com.alpha
        @Resource("/alpha")
        class ItemList
        KT
      unrelated = <<-KT
        package api
        class com {
            class alpha {
                @Resource("/wrong")
                class Foo
            }
        }
        KT
      routes_source = <<-KT
        package api.routes
        import com.alpha.*

        fun Route.routes() { get<Foo> { } }
        KT

      resources = Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(alpha) +
                  Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(unrelated)
      paths = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resource_paths(resources)
      Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(routes_source, resource_paths: paths).should be_empty
    end

    it "resolves Kotlin import aliases for colliding resource types" do
      alpha = <<-KT
        package com.alpha
        @Resource("/alpha")
        class ItemList
        KT
      beta = <<-KT
        package com.beta
        @Resource("/beta")
        class ItemList
        KT
      alpha_routes = <<-KT
        package api.alpha
        import com.alpha.ItemList as AlphaItems

        fun Route.routes() { get<AlphaItems> { } }
        KT
      beta_routes = <<-KT
        package api.beta
        import com.beta.ItemList as BetaItems

        fun Route.routes() { get<BetaItems> { } }
        KT

      resources = Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(alpha) +
                  Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(beta)
      paths = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resource_paths(resources)
      alpha_result = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(alpha_routes, resource_paths: paths)
      beta_result = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(beta_routes, resource_paths: paths)
      alpha_result.map(&.path).should eq(["/alpha"])
      beta_result.map(&.path).should eq(["/beta"])
    end

    it "skips an unresolved type-safe route instead of emitting the bare prefix" do
      source = <<-KT
        fun Application.module() {
            routing {
                get<UnknownResource> { }
            }
        }
        KT

      Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source).should be_empty
    end

    it "treats a typed verb WITH a string path as a normal body route, not a resource" do
      # `post<EmailRequest>("/push/email") { }` (kopapi typed-body DSL):
      # the `<Type>` names the request body, the string is the real path.
      # Must NOT be mistaken for resource routing and dropped.
      source = <<-KT
        fun Route.notificationRoutes() {
            post<EmailRequest>("/push/email") { request -> }
            put<UpdateUser>("/users/{id}") { }
        }
        KT

      routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
      routes.map { |r| {r.verb, r.path, r.receive_type} }.should eq([
        {"POST", "/push/email", "EmailRequest"},
        {"PUT", "/users/{id}", "UpdateUser"},
      ])
    end

    it "recovers a @Resource class whose annotation tree-sitter detached behind comments" do
      # tree-sitter-kotlin mis-parses the first `@Resource` class when it
      # follows a block comment + KDoc that get absorbed into the
      # package_header: the annotation becomes a standalone
      # `prefix_expression` and the class loses its `modifiers`. The
      # collector must pair the orphaned path with the bare class so the
      # resource still resolves (youkube's VideoStream / MainCss).
      source = <<-KT
        package io.ktor.samples.youkube

        /*
         * Typed routes using the [Resources] plugin: https://ktor.io/docs/type-safe-routing.html
         */

        /**
         * A resource for a specific video stream by [id].
         */
        @Resource("/video/{id}")
        class VideoStream(val id: Long)

        @Resource("/video/page/{id}")
        class VideoPage(val id: Long)
        KT

      resources = Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(source)
      resources.map(&.simple_name).sort!.should eq(["VideoPage", "VideoStream"])
    end

    it "resolves resource<T> { } as a prefix wrapper for nested verbs and method/handle" do
      # `resource<Login> { authenticate { post { } }; method(Get) { handle<Login> { } } }`
      # — the typed analogue of `route("/login") { ... }`: nested verbs and
      # the path-less `method(...) { handle { } }` selector bind /login.
      source = <<-KT
        @Resource("/login")
        class Login(val userName: String = "")

        fun Route.login() {
            resource<Login> {
                authenticate("auth") {
                    post { }
                }
                method(HttpMethod.Get) {
                    handle<Login> { }
                }
            }
        }
        KT

      resources = Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(source)
      paths = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resource_paths(resources)
      routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source, resource_paths: paths)
      routes.map { |r| {r.verb, r.path, r.query_params} }.sort_by!(&.first).should eq([
        {"GET", "/login", ["userName"]},
        {"POST", "/login", ["userName"]},
      ])
    end

    it "extracts query parameters from @Resource constructor properties not in path template" do
      source = <<-KT
        data class UserSession(val userId: String)

        @Resource("/login")
        data class Login(val userId: String = "", val error: String = "")

        fun Application.module() {
            routing {
                get<Login> {
                    val user = call.sessions.get<UserSession>()
                    if (user != null) call.respondRedirect("/") else call.respondText("login form ${it.userId} ${it.error}")
                }
                post<Login> {
                    val post = call.receive<Parameters>()
                    val userId = post["userId"] ?: return@post call.respondRedirect("/login")
                    val password = post["password"] ?: return@post call.respondRedirect("/login")
                    call.respondText("$userId $password")
                }
            }
        }
        KT

      routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
      get_login = routes.find! { |r| r.verb == "GET" && r.path == "/login" }
      get_login.query_params.should eq(["userId", "error"])
      get_login.form_params.should be_empty
      get_login.has_body?.should be_false

      post_login = routes.find! { |r| r.verb == "POST" && r.path == "/login" }
      post_login.query_params.should eq(["userId", "error"])
      post_login.form_params.should eq(["userId", "password"])
      post_login.has_body?.should be_false
    end

    it "composes nested @Resource query params excluding path placeholders" do
      source = <<-KT
        @Resource("/articles")
        data class Articles(val sort: String? = "new") {
            @Resource("{id}")
            data class Id(
                val parent: Articles = Articles(),
                val id: Long,
                val includeComments: Boolean = false
            )
        }

        fun Application.module() {
            routing {
                get<Articles> { }
                get<Articles.Id> { }
            }
        }
        KT

      routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
      articles = routes.find! { |r| r.path == "/articles" }
      articles.query_params.should eq(["sort"])

      id_route = routes.find! { |r| r.path == "/articles/{id}" }
      id_route.query_params.should eq(["sort", "includeComments"])
    end
  end

  it "does not read a documented query parameter as a QUERY route" do
    # `.describe { parameters { query("name") { } } }` documents an endpoint;
    # it does not declare one. The parameter sub-DSL has the same shape as the
    # QUERY verb call — a name and a trailing lambda, inside routing — so
    # every documented query parameter used to surface as a route named after
    # the parameter. The route the block hangs off must survive.
    source = <<-KT
      routing {
          get("/stream-bytes") {
              call.respondText("ok")
          }.describe {
              tag("Dynamic data")
              summary = "Streams n random bytes"
              parameters {
                  query("chunk_size") {
                      description = "in bytes"
                  }
                  query("seed") { }
              }
          }
          query("/search") { }
      }
      KT

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/stream-bytes"},
      {"QUERY", "/search"},
    ])
  end

  it "ignores a commented-out const val shadowing the live declaration" do
    # `constants[name] ||= value` is first-wins, and the declaration regex used
    # to run over the raw source: a dead constant left above the real one
    # permanently shadowed it, so every route built from it reported a URL that
    # does not exist while the real one was lost.
    source = <<-KT
      package com.example

      object Paths {
          // deprecated: const val API = "/old-api"
          /* const val API = "/older-api" */
          const val API = "/api"
      }

      routing {
          route(Paths.API) {
              get("/users") { }
          }
      }
      KT

    constants = Noir::TreeSitterKotlinKtorRouteExtractor.extract_string_constants(source)
    constants["Paths.API"].should eq("/api")

    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source, constants)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/api/users"},
    ])
  end
end

describe "Ktor literal expressions" do
  it "reads commented paths and static keys without using dynamic fragments or defaults" do
    source = <<-KT
      routing {
          get("/" + /* comment */ "lookup") {
              call.request.queryParameters[("pa" + "ge")]
              call.request.header(("X-" + /* key */ "ID"))
              call.request.cookies[("sid")]
              call.request.headers.get(key, "fallback")
              call.request.queryParameters["prefix" + runtime]
              call.request.cookies["a" + "$dynamic"]
          }
      }
      KT
    routes = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(source)
    routes.map(&.path).should eq(["/lookup"])
    routes.first.query_params.should eq(["page"])
    routes.first.header_params.should eq(["X-ID"])
    routes.first.cookie_params.should eq(["sid"])
  end
end
