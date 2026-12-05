require "spec"
require "../../../src/miniparsers/kotlin_route_extractor_ts"

private def builder_routes(body : String, imports = "") : Array(Tuple(String, String))
  source = <<-KT
    package com.example

    import org.springframework.web.servlet.function.RequestPredicates
    import org.springframework.web.servlet.function.RouterFunctions
    #{imports}

    private const val BASE = "/base"

    @Configuration
    class Routes {
    #{body}
    }
    KT
  Noir::TreeSitterKotlinRouteExtractor.extract_routes(source).map { |route| {route.verb, route.path} }
end

describe "Noir::TreeSitterKotlinRouteExtractor route builder" do
  it "reads builder verbs, path/nest lambdas and add/and/andRoute composition" do
    routes = builder_routes(<<-KT)
      @Bean
      fun r(h: H): RouterFunction<ServerResponse> = RouterFunctions.route()
          .GET("/fn/{id}", RequestPredicates.accept(JSON), h::get)
          .POST("/fn", h::create)
          .path("/nested") { b ->
              b.nest(RequestPredicates.accept(JSON)) { c -> c.GET("/{id}", h::nGet).GET(h::nList) }
          }
          .build()
          .and(RouterFunctions.route().GET("/comp/b", h::cB).build())
          .andRoute(RequestPredicates.GET("/comp/c"), h::cC)
      KT
    routes.should eq([
      {"GET", "/fn/{id}"}, {"POST", "/fn"}, {"GET", "/nested/{id}"}, {"GET", "/nested"},
      {"GET", "/comp/b"}, {"GET", "/comp/c"},
    ])
  end

  it "fills the handler like the DSL and keeps lambda callees" do
    source = <<-KT
      package com.example

      class Routes {
          fun r(h: PetHandler) = RouterFunctions.route()
              .GET("/pets", h::list)
              .GET("/inline") { req -> audit.record(req) }
              .build()
      }
      KT
    routes = Noir::TreeSitterKotlinRouteExtractor.extract_routes(source)
    routes.map { |r| {r.path, r.class_name, r.method_name, r.handler_reference, r.line} }.should eq([
      {"/pets", "PetHandler", "list", "h::list", 4},
      {"/inline", "", "", nil, 5},
    ])
    routes[1].inline_callees.should eq([{name: "audit.record", line: 6}])
  end

  it "emits a local val builder once, under the prefix it is mounted at" do
    routes = builder_routes(<<-KT)
      fun one(h: H): RouterFunction<ServerResponse> {
          val b = RouterFunctions.route()
          b.GET("/one", h::a)
          return RouterFunctions.nest(RequestPredicates.path("/p"), b.build())
      }

      fun two(h: H): RouterFunction<ServerResponse> {
          val b = RouterFunctions.route().GET("/two", h::b).build()
          val unused = RouterFunctions.route().GET("/dead", h::d).build()
          return RouterFunctions.route().add(b).add(b).build()
      }
      KT
    routes.should eq([{"GET", "/p/one"}, {"GET", "/two"}])
  end

  it "resolves constants and imported route()/nest() roots" do
    routes = builder_routes(<<-KT, "import org.springframework.web.servlet.function.RouterFunctions.route")
      fun r(h: H) = route()
          .path(BASE) { b -> b.GET("/x", h::x) }
          .GET("$BASE/tpl", h::t)
          .path("/a") { b -> b.path("/b") { c -> c.DELETE("/leaf", h::l) } }
          .build()
      KT
    routes.should eq([{"GET", "/base/x"}, {"GET", "/base/tpl"}, {"DELETE", "/a/b/leaf"}])
  end

  it "leaves unknown paths, predicates and receivers unresolved" do
    routes = builder_routes(<<-KT)
      fun r(h: H, seg: String, pred: RequestPredicate) = RouterFunctions.route()
          .GET("/v/" + seg + "/x", h::computed)
          .GET("$seg/tpl", h::tpl)
          .GET(h::pathless)
          .nest(pred) { b -> b.GET("/under-unknown", h::u) }
          .path("/" + seg) { b -> b.GET("/under-computed", h::c) }
          .route(RequestPredicates.method(HttpMethod.GET).and(RequestPredicates.path("/m")), h::m)
          .route(RequestPredicates.path("/a").and(RequestPredicates.path("/b")), h::ab)
          .build()

      fun client(c: HttpClient, b: Builder) {
          c.GET("/client")
          b.GET("/param", h::p)
          listOf(1).forEach { b -> b.GET("/loop") }
      }
      KT
    routes.should be_empty
  end

  it "leaves router { } blocks to the DSL walker" do
    routes = builder_routes(<<-KT)
      fun dsl(h: H) = router {
          GET("/dsl", h::d)
      }

      fun builder(h: H) = RouterFunctions.route().GET("/builder", h::b).build()
      KT
    routes.should eq([{"GET", "/dsl"}, {"GET", "/builder"}])
  end

  it "does not resolve a parameter or local through a same-named constant" do
    routes = builder_routes(<<-KT)
      private fun crud(BASE: String, h: H) = RouterFunctions.route()
          .path(BASE) { b -> b.GET("/{id}", h::x) }
          .GET("$BASE/tpl", h::t)
          .build()

      @Bean
      fun r(h: H) = crud("/users", h).and(crud("/orders", h))

      @Bean
      fun local(h: H): RouterFunction<ServerResponse> {
          val BASE = pick()
          for (seg in segments) { println(seg) }
          return RouterFunctions.route().GET("$BASE/local", h::l).build()
      }
      KT
    routes.should be_empty
  end

  it "emits a helper function or class property only under the nest it is mounted at" do
    routes = builder_routes(<<-KT)
      private val users = RouterFunctions.route().GET("/users", h::u).build()

      private fun leaf(h: H) = RouterFunctions.route().GET("/x", h::x).build()

      @Bean
      fun api(h: H) = RouterFunctions.nest(RequestPredicates.path("/api"), leaf(h))

      @Bean
      fun api2() = RouterFunctions.route().nest(RequestPredicates.path("/api2")) { b -> b.add(users) }.build()

      fun outer(h: H): RouterFunction<ServerResponse> {
          fun inner() = RouterFunctions.route().GET("/inner", h::i).build()
          return RouterFunctions.nest(RequestPredicates.path("/o"), inner())
      }
      KT
    routes.should eq([{"GET", "/api/x"}, {"GET", "/api2/users"}])
  end

  it "keeps a val unchanged when and() composes it into a new router" do
    routes = builder_routes(<<-KT)
      fun r(h: H): RouterFunction<ServerResponse> {
          val a = RouterFunctions.route().GET("/a", h::a).build()
          val both = a.and(RouterFunctions.route().GET("/b", h::b).build())
          return RouterFunctions.nest(RequestPredicates.path("/p"), a).and(both)
      }
      KT
    routes.should eq([{"GET", "/p/a"}, {"GET", "/b"}, {"GET", "/a"}])
  end
end
