require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/java/spring"

private class SpringSourceReads < Analyzer::Java::Spring
  getter reads = Hash(String, Int32).new(0)

  def read_file_content(path : String) : String
    @reads[File.basename(path)] += 1
    super
  end
end

private def spring_source_scan(files : Hash(String, String), &)
  root = File.tempname("spring_sources")
  locator = CodeLocator.instance
  locator.clear_all
  files.each do |name, body|
    path = File.join(root, "src/main", name.ends_with?(".java") ? "java/demo" : "resources", name)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, body)
    locator.register_file(path, body)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(root)])
  scanner = SpringSourceReads.new(options)
  yield scanner.analyze, scanner.reads
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(root) if root && Dir.exists?(root)
end

describe "Java Spring route source selection" do
  it "uses Spring path combination for inherited interface and abstract base methods" do
    spring_source_scan({
      "Orders.java" => <<-JAVA,
        package demo;
        import org.springframework.web.bind.annotation.*;
        @RequestMapping("/shop/*")
        interface Orders { @GetMapping("/orders") String list(); }

        @RestController class Store implements Orders {
          public String list() { return ""; }
        }
        JAVA
      "Archive.java" => <<-JAVA,
        package demo;
        import org.springframework.web.bind.annotation.*;
        abstract class Base { @GetMapping("/old") String old() { return ""; } }

        @RestController @RequestMapping("/archive/**") class Archive extends Base {}
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/archive/old", "/shop/orders"])
    end
  end

  it "resolves nested contracts in the declaring scope without replacing package-level contracts" do
    spring_source_scan({
      "Module.java" => <<-JAVA,
        package demo;
        import org.springframework.web.bind.annotation.*;
        @RequestMapping("/top")
        interface Api { @GetMapping("/top-level") String list(); }
        @RestController class Top implements Api { public String list() { return ""; } }

        interface Module {
          @RequestMapping("/nested/*")
          interface Api { @GetMapping("/items") String list(); }
          interface Catalog extends Api {}
          @RestController class Store implements Catalog {
            public String list() { return ""; }
            @PostMapping("/new") void create() {}
          }
        }
        @RestController @RequestMapping("/other")
        class Other implements Module.Api { public String list() { return ""; } }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/nested/items", "/nested/new", "/other/items", "/top/top-level"])
    end
  end

  it "resolves an imported enclosing type when the implementation names its nested API" do
    spring_source_scan({
      "Endpoints.java" => <<-JAVA,
        package contracts;
        import org.springframework.web.bind.annotation.*;
        public interface Endpoints {
          interface Api { @GetMapping("/items") String list(); }
        }
        JAVA
      "Store.java" => <<-JAVA,
        package demo;
        import contracts.Endpoints;
        import org.springframework.web.bind.annotation.*;
        @RestController class Store implements Endpoints.Api {
          public String list() { return ""; }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).should eq(["/items"])
    end
  end

  it "leaves unrelated classes out of the contract and route passes while keeping module resources" do
    spring_source_scan({
      "Service.java"           => "package demo; class Service { int total() { return 3; } }",
      "application.properties" => "server.servlet.context-path=/site",
      "static/app.js"          => "const value = 1;",
    }) do |endpoints, reads|
      endpoints.map(&.url).should eq(["/site/app.js"])
      # The module index and Spring web setup each need the source once.
      reads["Service.java"].should be <= 2
    end
  end

  it "keeps controller constants, DTOs and the module's Jackson settings with a single config read" do
    controller = <<-JAVA
      package demo;
      import org.springframework.web.bind.annotation.*;
      @RestController
      class Items {
        @PostMapping(Paths.ITEMS)
        String save(@RequestBody Body body) { return body.displayName(); }
      }
      JAVA
    spring_source_scan({
      "application.properties" => "server.servlet.context-path=/app\nspring.jackson.property-naming-strategy=SNAKE_CASE",
      "Paths.java"             => %(package demo; class Paths { static final String ITEMS = "/items"; }),
      "Body.java"              => "package demo; record Body(String displayName) {}",
      "Items.java"             => controller,
    }) do |endpoints, reads|
      endpoints.map(&.url).should eq(["/app/items"])
      endpoints.first.params.map(&.name).should eq(["display_name"])
      reads["application.properties"].should eq(1)
    end
  end

  it "keeps standalone nest and split builder calls through comments without reviving commented routes" do
    spring_source_scan({
      "Nothing.java" => %(class Nothing { /* route().GET("/ignored", this::list); */ }),
      "Routes.java"  => <<-JAVA,
        package demo;
        import org.springframework.web.reactive.function.server.*;
        import static org.springframework.web.reactive.function.server.RouterFunctions.*;
        class Routes {
          Object tree() {
            return nest /* prefix */ (RequestPredicates.path("/root"), b -> b.GET("/items", this::list));
          }
          Object chain() {
            RouterFunctions.Builder b = route /* builder */ ();
            b. /* verb */ GET ("/search", this::list);
            return b.build();
          }
          Object list(ServerRequest req) { return req.queryParam("page"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/root/items", "/search"])
      endpoints.map(&.params.map(&.name)).should eq([["page"], ["page"]])
    end
  end

  it "keeps filters in a file without a controller or functional router" do
    spring_source_scan({
      "Security.java" => <<-JAVA,
        package demo;
        class Security {
          SecurityFilterChain filters(HttpSecurity http) throws Exception {
            http.formLogin(f -> f.loginProcessingUrl("/signin"));
            return http.build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |ep| {ep.method, ep.url} }.should eq([{"POST", "/signin"}])
    end
  end
end

describe "Java Spring functional predicates" do
  it "intersects method sets and distributes over grouped paths without duplicating alternatives" do
    spring_source_scan({
      "Shop.java" => <<-JAVA,
        import org.springframework.web.reactive.function.server.*;
        class Shop {
          static final String BASE = "/shop";
          RouterFunction<ServerResponse> shop() {
            return route(methods(HttpMethod.GET, HttpMethod.POST)
                .and(methods(POST, DELETE))
                .and(path(BASE + "/one").or(path("/two")).or(path("/two"))), this::save);
          }
          Object save(ServerRequest req) { return req.headers().firstHeader("X-Token"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url, e.params.map(&.name)} }.should eq([
        {"POST", "/shop/one", ["X-Token"]},
        {"POST", "/two", ["X-Token"]},
      ])
    end
  end

  it "keeps each alternative on its own source line with the correct local handler" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        import org.springframework.web.reactive.function.server.*;
        class First {
          RouterFunction<ServerResponse> first() {
            String note = "검색";
            return route(
              RequestPredicates.GET("/items").or(
              RequestPredicates.POST("/new")), this::read);
          }
          Object read(ServerRequest req) { return req.queryParam("page"); }
        }
        class Second {
          RouterFunction<ServerResponse> second() {
            return route(path("/other").and(method(DELETE)), this::read);
          }
          Object read(ServerRequest req) { return req.queryParam("other"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url, e.details.code_paths.first.line, e.handler.try(&.name), e.params.map(&.name)} }.should eq([
        {"GET", "/items", 6, "First.read", ["page"]},
        {"POST", "/new", 7, "First.read", ["page"]},
        {"DELETE", "/other", 13, "Second.read", ["other"]},
      ])
    end
  end

  it "removes conflicting predicates without turning negated or unknown calls into positive routes" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        import org.springframework.web.reactive.function.server.*;
        class Routes {
          RouterFunction<ServerResponse> routes() {
            return route(GET("/a").and(method(POST)), this::handle)
              .andRoute(GET("/b").and(path("/c")), this::handle)
              .andRoute(RequestPredicates.GET("/d").negate(), this::handle)
              .andRoute(GET("/e").and(path("/e").negate()), this::handle)
              .andRoute(path("/f").and(method(dynamic)), this::handle)
              .andRoute(client.GET("/outbound"), this::handle)
              .andRoute(methods(GET, POST, PUT).and(methods(GET, PUT).negate()).and(path("/ok")), this::handle);
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"POST", "/ok"}])
    end
  end

  it "constrains builder predicates to their verb and retains inline request inputs under a prefix" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        import org.springframework.web.reactive.function.server.*;
        class Routes {
          RouterFunction<ServerResponse> routes() {
            return route().path("/api", b -> b
              .GET("/bad", method(POST), this::ignored)
              .GET(path("/bad2").and(method(POST)), this::ignored)
              .POST(path("/x").or(path("/y")), req -> req.queryParam("name"))
              .GET(method(GET), req -> req.queryParam("all"))).build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url, e.params.map(&.name)} }.should eq([
        {"POST", "/api/x", ["name"]},
        {"POST", "/api/y", ["name"]},
        {"GET", "/api", ["all"]},
      ])
    end
  end

  it "handles functional and annotated registrations in the same file" do
    spring_source_scan({
      "Shop.java" => <<-JAVA,
        import org.springframework.web.bind.annotation.*;
        import org.springframework.web.reactive.function.server.*;
        @RestController class Shop {
          @GetMapping("/status") String status() { return "ok"; }
          RouterFunction<ServerResponse> routes() {
            return route(path("/public"), this::handle)
              .andRoute(path("/shop/**").and(GET("/shop/items")), this::handle);
          }
        }
        JAVA
      "Unrelated.java" => %(class Other { Object other(){ return route(path("/ghost"), this::other); } }),
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/status"}, {"ANY", "/public"}, {"GET", "/shop/items"}])
    end
  end
end

describe "Java Spring nested predicates" do
  it "consumes both sides of a nested AND and preserves path variables across andNest" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        import org.springframework.web.reactive.function.server.*;
        class Routes {
          RouterFunction<ServerResponse> build() {
            String note = "한글";
            return nest(path("/api").and(GET("/v1")), route(path("/items"), this::read))
              .andNest(RequestPredicates.GET("{foo}"),
                nest(GET("/{bar}"), route(GET("/{baz}"), this::read)));
          }
          Object read(ServerRequest req) { return req.queryParam("page"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url, e.handler.try(&.name), e.details.code_paths.first.line} }.should eq([
        {"GET", "/api/v1/items", "Routes.read", 5},
        {"GET", "/{foo}/{bar}/{baz}", "Routes.read", 7},
      ])
    end
  end

  it "keeps OR branches paired and ignores an already consumed literal prefix" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        import org.springframework.web.reactive.function.server.*;
        class Routes {
          RouterFunction<ServerResponse> build() {
            return nest(GET("/a").or(POST("/b")).or(GET("/a/hidden")),
              route(path("/x"), this::read).andRoute(POST("/y"), this::save));
          }
          Object read(ServerRequest req) { return req.queryParam("page"); }
          Object save(ServerRequest req) { return req.headers().firstHeader("X-Trace"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url, e.params.map(&.name)} }.should eq([
        {"GET", "/a/x", ["page"]}, {"POST", "/b/x", ["page"]}, {"POST", "/b/y", ["X-Trace"]},
      ])
    end
  end

  it "intersects nested methods without changing sibling builders or inventing root paths" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        import org.springframework.web.reactive.function.server.*;
        class Routes {
          RouterFunction<ServerResponse> build() {
            return route()
              .nest(method(GET), b -> b.GET(this::read).POST("/no", this::save))
              .nest(methods(GET, POST).and(path("/a")), b -> b
                .nest(methods(POST, PUT), c -> c.POST(this::save).GET("/bad", this::read)))
              .GET("/health", this::read).build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"POST", "/a"}, {"GET", "/health"}])
    end
  end

  it "applies negations to remaining paths and methods without mounting negative paths" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        import org.springframework.web.reactive.function.server.*;
        class Routes {
          RouterFunction<ServerResponse> build() {
            return nest(path("/api").and(path("/hidden").negate()).and(method(POST).negate()),
              route(GET("/hidden"), this::read).andRoute(POST("/x"), this::save)
                .andRoute(GET("/visible"), this::read));
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/api/visible"}])
    end
  end

  it "carries method and path choices to the same supplier and still resolves request DTOs" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        package demo;
        import org.springframework.web.reactive.function.server.*;
        import java.util.function.Supplier;
        class Routes {
          RouterFunction<ServerResponse> build() {
            return route().nest(POST("/a"), items()).nest(PUT("/b"), this.items()).build();
          }
          Supplier<RouterFunction<ServerResponse>> items() {
            return () -> route(path("/x"), this::handle);
          }
          Object handle(ServerRequest req) { return req.bodyToMono(Item.class); }
        }
        JAVA
      "Item.java" => "package demo; public class Item { public String title; }",
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url, e.params.map(&.name)} }.should eq([
        {"POST", "/a/x", ["title"]}, {"PUT", "/b/x", ["title"]},
      ])
    end
  end

  it "keeps known prefixes on either side of a dynamic alternative" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        import org.springframework.web.reactive.function.server.*;
        class Routes {
          RouterFunction<ServerResponse> build(String other) {
            return nest(path("/first").or(path(other).and(method(POST))), route(GET("/x"), this::read))
              .andNest(path(other).and(method(PUT)).or(GET("/last")), route(GET("/y"), this::read));
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/first/x"}, {"GET", "/last/y"}])
    end
  end
end

describe "Java Spring router composition" do
  it "combines typed child mounts before emitting leaves even when the child is read first" do
    spring_source_scan({
      "Child.java" => <<-JAVA,
        package demo;
        import org.springframework.web.reactive.function.server.*;
        class Child {
          RouterFunction<ServerResponse> routes() {
            return route(path("/item"), this::read);
          }
          Object read(ServerRequest req) { return req.queryParam("page"); }
        }
        JAVA
      "Middle.java" => <<-JAVA,
        package demo;
        import org.springframework.web.reactive.function.server.*;
        class Middle {
          Child child;
          RouterFunction<ServerResponse> routes() {
            return route().path("/v1", child::routes).build();
          }
        }
        JAVA
      "Main.java" => <<-JAVA,
        package demo;
        import org.springframework.web.reactive.function.server.*;
        class Main {
          RouterFunction<ServerResponse> routes(Middle middle) {
            return nest(GET("/a"), middle.routes()).andNest(POST("/b"), middle.routes());
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url, e.handler.try(&.name), e.params.map(&.name), e.details.code_paths.first.line} }.should eq([
        {"GET", "/a/v1/item", "Child.read", ["page"], 5},
        {"POST", "/b/v1/item", "Child.read", ["page"], 5},
      ])
    end
  end

  it "uses only the imported type and the matching zero-argument overload" do
    spring_source_scan({
      "Main.java" => <<-JAVA,
        package demo;
        import api.Child;
        import org.springframework.web.reactive.function.server.*;
        class Main {
          private Child child;
          RouterFunction<ServerResponse> routes() {
            return nest(path("/api"),this.child.routes());
          }
        }
        JAVA
      "First.java" => <<-JAVA,
        package api;
        class Child {
          RouterFunction<ServerResponse> routes() { return route(GET("/one"), this::load); }
          RouterFunction<ServerResponse> routes(int n) { return route(GET("/two"), this::load); }
        }
        JAVA
      "Second.java" => <<-JAVA,
        package elsewhere;
        class Child {
          RouterFunction<ServerResponse> routes() { return route(GET("/three"), this::load); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/api/one", "/three", "/two"])
    end
  end

  it "keeps an independent bean and rejects conflicting method mounts" do
    spring_source_scan({
      "Parent.java" => <<-JAVA,
        class Parent {
          RouterFunction<ServerResponse> routes() {
            return nest(POST("/hidden"), new Child().api()).andNest(GET("/public"), new Child().api());
          }
        }
        JAVA
      "Child.java" => <<-JAVA,
        class Child {
          @Bean RouterFunction<ServerResponse> api() { return route(GET("/x"), this::load); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/public/x", "/x"])
    end
  end

  it "binds final predicate fields and static factories at their usage lines" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        package demo;
        import static rules.Filters.READ;
        import rules.Filters;
        class Routes {
          RouterFunction<ServerResponse> routes() {
            return route(READ, this::read)
              .andRoute(Filters.write(), this::save);
          }
          Object read(ServerRequest req) { return req.queryParam("q"); }
          Object save(ServerRequest req) { return req.headers().firstHeader("X-Name"); }
        }
        JAVA
      "Filters.java" => <<-JAVA,
        package rules;
        class Filters {
          static final String ROOT = "/items";
          static final RequestPredicate READ = GET(ROOT);
          static RequestPredicate write() { return POST(ROOT).or(PUT("/update")); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url, e.params.map(&.name), e.details.code_paths.first.line} }.should eq([
        {"GET", "/items", ["q"], 6},
        {"POST", "/items", ["X-Name"], 7},
        {"PUT", "/update", ["X-Name"], 7},
      ])
    end
  end

  it "distinguishes a native nesting predicate from a lambda that only tests its path" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RequestPredicate prefix() { return path("/a").and(GET("/b")); }
          RequestPredicate update() { return r -> r.method() == HttpMethod.PUT && r.path().equals("/x"); }
          RequestPredicate unknown() { return r -> other.path().equals("/bad"); }
          RouterFunction<ServerResponse> routes() {
            return nest(prefix(),route(path("/x"), this::read))
              .andRoute(update(), this::save)
              .andRoute(unknown(), this::save);
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/a/b/x"}, {"PUT", "/x"}])
    end
  end

  it "resolves a final local separately from its field and rejects an unknown parameter" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          final RequestPredicate read = POST("/field");
          RouterFunction<ServerResponse> local() {
            final RequestPredicate read = GET("/local");
            return route(read, this::load).andRoute(this.read, this::save);
          }
          RouterFunction<ServerResponse> unknown(RequestPredicate read) {
            return route(read, this::ignored);
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/local"}, {"POST", "/field"}])
    end
  end

  it "keeps the unmounted receiver and resolves a constructed handler only in its declaring class" do
    spring_source_scan({
      "Parent.java" => <<-JAVA,
        class Parent {
          Child child;
          RouterFunction<ServerResponse> routes() {
            return child.routes().andNest(path("/copy"), child.routes());
          }
        }
        JAVA
      "Child.java" => <<-JAVA,
        class Child {
          static RouterFunction<ServerResponse> routes() { return route(GET("/x"), new Child()::load); }
          Object load(ServerRequest req) { return req.queryParam("page"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.url, e.handler.try(&.name), e.params.map(&.name)} }.should eq([
        {"/x", "Child.load", ["page"]}, {"/copy/x", "Child.load", ["page"]},
      ])
    end
  end
end

describe "Java Spring router composition prefilter" do
  it "skips inline-only builders but keeps factories mounted within their callbacks" do
    inline = %(route().nest(path("/api"), b -> b.GET("/x", this::read)).build())
    Noir::JavaRouterComposition.mount_candidate?(inline).should be_false
    mixed = %(route().path("/v1", b -> b.nest(GET("/docs"), child::routes)).build())
    Noir::JavaRouterComposition.mount_candidate?(mixed).should be_true
    Noir::JavaRouterComposition.mount_candidate?(%(nest(path("/api"), () -> other.routes()))).should be_true
  end
end

describe "Java Spring router predicate arguments" do
  it "binds each call independently at the registration line" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          static final String p = "/field";
          static final String ROOT = "/api";
          RequestPredicate endpoint(HttpMethod verb, final String p) {
            return method(verb).and(path(ROOT + p));
          }
          RouterFunction<ServerResponse> routes() {
            return route(endpoint(HttpMethod.GET, "/x"), this::load)
              .andRoute(this.endpoint(HttpMethod.POST, "/y"), this::save);
          }
          Object load(ServerRequest req) { return req.queryParam("page"); }
          Object save(ServerRequest req) { return req.headers().firstHeader("X-Trace"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url, e.params.map(&.name), e.details.code_paths.first.line} }.should eq([
        {"GET", "/api/x", ["page"], 8},
        {"POST", "/api/y", ["X-Trace"], 9},
      ])
    end
  end

  it "keeps argument order and constants in the correct file across wrappers" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        package demo;
        import static rules.Filters.wrap;
        class Routes {
          static final String ROOT = "/caller";
          RouterFunction<ServerResponse> routes() {
            final RequestPredicate filter = wrap(ROOT + "/x", "/y");
            return route(filter, this::read);
          }
        }
        JAVA
      "Filters.java" => <<-JAVA,
        package rules;
        class Filters {
          static final String ROOT = "/rules";
          static RequestPredicate wrap(String x, String y) { return pair(y, x); }
          static RequestPredicate pair(String x, String y) { return GET(y).or(POST(ROOT + x)); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/caller/x"}, {"POST", "/rules/y"}])
    end
  end

  it "composes predicate arguments with exclusions and builder constraints" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RequestPredicate without(RequestPredicate p, HttpMethod v) { return p.and(method(v).negate()); }
          RequestPredicate writes(String path) { return POST(path); }
          RouterFunction<ServerResponse> routes() {
            return route().GET(without(GET("/a").or(POST("/b")), HttpMethod.POST), this::load)
              .GET(writes("/bad"), this::load)
              .POST(writes("/c"), this::save).build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/a"}, {"POST", "/c"}])
    end
  end

  it "consumes nested paths only when the same wrapper is used as a prefix" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RequestPredicate wrap(RequestPredicate value) { return value; }
          RequestPredicate both(String a, String b) { return wrap(path(a).and(path(b))); }
          RouterFunction<ServerResponse> routes() {
            return nest(both("/a", "/b"), new Child().routes())
              .andRoute(both("/a", "/b"), this::wrong);
          }
        }
        JAVA
      "Child.java" => <<-JAVA,
        class Child {
          RouterFunction<ServerResponse> routes() { return route(GET("/x"), this::read); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/a/b/x"}])
    end
  end

  it "recognizes predicate calls on newly constructed receivers" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> routes() {
            return route(new Filters().match("/items"), this::read);
          }
        }
        JAVA
      "Filters.java" => <<-JAVA,
        class Filters {
          RequestPredicate match(String p) { return GET(p); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/items"}])
    end
  end

  it "retains the known OR alternative when a router parameter shadows a constant" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          static final String P = "/wrong";
          RequestPredicate either(String p) { return GET("/known").or(POST(p)); }
          RouterFunction<ServerResponse> routes(String P) {
            return route(either(P), this::read);
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/known"}])
    end
  end

  it "distinguishes arities and stops at overload ambiguity, cycles or dynamic arguments" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RequestPredicate read(String p) { return GET(p); }
          RequestPredicate read(HttpMethod v) { return custom(v); }
          RequestPredicate read() { return read("/known", HttpMethod.GET); }
          RequestPredicate read(String p, HttpMethod v) { return path(p).and(method(v)); }
          RequestPredicate loop(String p) { return loop(p + "/more"); }
          RouterFunction<ServerResponse> routes(String unknown) {
            return route(read("/ambiguous"), this::wrong)
              .andRoute(loop("/cycle"), this::wrong)
              .andRoute(read(unknown, HttpMethod.POST), this::wrong)
              .andRoute(read(), this::read);
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/known"}])
    end
  end
end

describe "Java Spring router arguments" do
  it "passes a shadowing formal into a predicate without losing its fixed alternative" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          static final String P = "/wrong";
          RequestPredicate either(String path) { return GET("/fixed").or(POST(path)); }
          RouterFunction<ServerResponse> routes() { return page("/new"); }
          RouterFunction<ServerResponse> page(String P) {
            return route(either(P), this::read);
          }
          Object read(ServerRequest req) { return req.queryParam("page"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url, e.params.map(&.name), e.details.code_paths.first.line} }.should eq([
        {"GET", "/fixed", ["page"], 6},
        {"POST", "/new", ["page"], 6},
      ])
    end
  end

  it "keeps forwarded pairs in order and does not cross their paths" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() {
            return wrap("/one", "a").and(wrap("/two", "b"));
          }
          RouterFunction<ServerResponse> wrap(String path, String prefix) {
            return this.page("/" + prefix, path);
          }
          RouterFunction<ServerResponse> page(final String a, String b) {
            return route().GET(a + b, this::read).build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).should eq(["/a/one", "/b/two"])
    end
  end

  it "relates each call to its own mount and keeps method restrictions" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        package demo;
        import api.Child;
        class Routes {
          static final String ROOT = "/caller";
          Child child;
          RouterFunction<ServerResponse> root() {
            return nest(path("/a"), child.page(ROOT + "/one"))
              .andNest(path("/b"), child.page("/two"))
              .andNest(POST("/c"), child.page("/impossible"));
          }
        }
        JAVA
      "Child.java" => <<-JAVA,
        package api;
        class Child {
          static final String ROOT = "/child";
          RouterFunction<ServerResponse> page(String path) {
            return route(GET(ROOT + path), this::read);
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).should eq(["/a/child/caller/one", "/b/child/two"])
    end
  end

  it "distinguishes overloads by arity and skips unsupported signatures" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() {
            return page("/one").and(page("/two", "/x")).and(conflict("/wrong"));
          }
          RouterFunction<ServerResponse> page(String path) { return route(GET(path), this::read); }
          RouterFunction<ServerResponse> page(String a, String b) { return route(POST(a + b), this::save); }
          RouterFunction<ServerResponse> conflict(String path) { return route(POST(path), this::save); }
          RouterFunction<ServerResponse> conflict(int n) { return other(); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/one"}, {"POST", "/two/x"}])
    end
  end

  it "uses arguments inside a builder callback and static import" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        package demo;
        import static api.Pages.page;
        class Routes {
          RouterFunction<ServerResponse> root() { return route().path("/api", () -> page("/v1")).build(); }
        }
        JAVA
      "Pages.java" => <<-JAVA,
        package api;
        class Pages {
          static RouterFunction<ServerResponse> page(String root) {
            return route().path(root, b -> b.GET("/x", handler::read)).build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).should eq(["/api/v1/x"])
    end
  end

  it "leaves a runtime prefix unresolved and skips its pattern-less verbs" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() { return page(loadPrefix()); }
          RouterFunction<ServerResponse> page(String p) {
            return route().path(p, b -> b.GET("/x", this::read).POST(this::write)).build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |e| {e.method, e.url} }.should eq([{"GET", "/x"}])
      endpoints.first.resolution.should eq({"prefix" => "unresolved"})
    end
  end

  it "does not invent paths from unrelated calls, reassigned parameters or recursive forwarding" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() {
            page("/discarded");
            return loop("/start").and(changed("/stale")).andRoute(GET("/ok"), this::read);
          }
          RouterFunction<ServerResponse> page(String p) { return route(GET(p), this::read); }
          RouterFunction<ServerResponse> changed(String p) { p = unknown(); return route(GET(p), this::read); }
          RouterFunction<ServerResponse> loop(String p) { return loop(p + "/x").and(page(p)); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).should eq(["/ok"])
    end
  end
end

describe "Java Spring router collection arguments" do
  it "pairs each list with its own suffix, including forwarded scalars and duplicate entries" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          static final String BASE = "/a";
          RouterFunction<ServerResponse> root() {
            return via(BASE).and(pages(java.util.Arrays.asList("/b", "/b"), "/y"));
          }
          RouterFunction<ServerResponse> via(String prefix) {
            return pages(List.of(prefix, prefix + "/inner"), "/x");
          }
          RouterFunction<ServerResponse> pages(final java.util.List<java.lang.String> roots, String suffix) {
            RouterFunctions.Builder b = route();
            roots.stream().forEach(p -> b.path(p, r -> r.GET(suffix, this::read)));
            return b.build();
          }
          Object read(ServerRequest req) { return req.queryParam("page"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/a/inner/x", "/a/x", "/b/y"])
      endpoints.each do |ep|
        ep.params.map(&.name).should eq(["page"])
        ep.resolution.should be_nil
      end
    end
  end

  it "forwards an array to a different file and keeps the outer mount on direct verbs" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() {
            return nest(path("/v1"), via(new String[]{"/left", "/right"}));
          }
          RouterFunction<ServerResponse> via(String[] args) { return new Pages().pages(args); }
        }
        JAVA
      "Pages.java" => <<-JAVA,
        class Pages {
          RouterFunction<ServerResponse> pages(String names[]) {
            RouterFunctions.Builder b = route();
            for (String name : names) { b.POST(name, this::write); }
            return b.build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |ep| {ep.method, ep.url} }.sort!.should eq([{"POST", "/v1/left"}, {"POST", "/v1/right"}])
    end
  end

  it "keeps empty tables distinct from unknown ones and leaves siblings alone" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() { return pages(List.of(), new String[]{}); }
          RouterFunction<ServerResponse> pages(List<String> roots, String[] names) {
            RouterFunctions.Builder b = route();
            roots.forEach(p -> b.path(p, r -> r.GET("/x", this::read)));
            for (String name : names) { b.POST(name, this::write); }
            return b.GET("/other", this::read).build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).should eq(["/other"])
    end
  end

  it "does not use partially known, changed, escaped or conditionally skipped tables" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() {
            return mixed(List.of("/a", load())).and(changed(new String[]{"/b"}))
              .and(escaped(Arrays.asList("/c"))).and(filtered(List.of("/d")));
          }
          RouterFunction<ServerResponse> mixed(List<String> roots) {
            RouterFunctions.Builder b = route();
            roots.forEach(p -> b.path(p, r -> r.GET("/mixed", this::read)));
            return b.build();
          }
          RouterFunction<ServerResponse> changed(String[] roots) {
            RouterFunctions.Builder b = route();
            roots[0] = load();
            for (String p : roots) { b.path(p, r -> r.GET("/changed", this::read)); }
            return b.build();
          }
          RouterFunction<ServerResponse> escaped(List<String> roots) {
            RouterFunctions.Builder b = route();
            edit(roots);
            roots.forEach(p -> b.path(p, r -> r.GET("/escaped", this::read)));
            return b.build();
          }
          RouterFunction<ServerResponse> filtered(List<String> roots) {
            RouterFunctions.Builder b = route();
            for (String p : roots) {
              if (skip(p)) continue;
              b.path(p, r -> r.GET("/filtered", this::read));
            }
            return b.build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/changed", "/escaped", "/filtered", "/mixed"])
      endpoints.each { |ep| ep.resolution.should eq({"prefix" => "unresolved"}) }
    end
  end

  it "pairs a repeated loop variable with its own prefix and keeps literal siblings" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          static final String p = "/wrong";
          RouterFunction<ServerResponse> root() { return pages(List.of("/a", "/b")); }
          RouterFunction<ServerResponse> pages(List<String> roots) {
            RouterFunctions.Builder b = route();
            roots.forEach(p -> b.path(p, r -> r.GET(p, this::read).POST("/ok", this::write)));
            return b.build();
          }
          Object read(ServerRequest req) { return req.queryParam("page"); }
          Object write(ServerRequest req) { return req.headers().firstHeader("X-Trace"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |ep| {ep.method, ep.url, ep.params.map(&.name)} }.sort!.should eq([
        {"GET", "/a/a", ["page"]}, {"GET", "/b/b", ["page"]},
        {"POST", "/a/ok", ["X-Trace"]}, {"POST", "/b/ok", ["X-Trace"]},
      ])
      endpoints.each(&.resolution.should(be_nil))
    end
  end

  it "keeps array entries paired across nested path builders and separate mounts" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() {
            return nest(path("/v1"), pages(new String[]{"/a", "/b"}))
              .andNest(path("/v2"), pages(new String[]{"/c"}));
          }
          RouterFunction<ServerResponse> pages(String[] roots) {
            RouterFunctions.Builder b = route();
            for (String p : roots) {
              b.path(p, r -> r.path("/중간", s -> s.path(p, t -> t.GET(p, this::read))));
            }
            return b.build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/v1/a/중간/a/a", "/v1/b/중간/b/b", "/v2/c/중간/c/c"])
      endpoints.each { |ep| ep.details.code_paths.first.line.should eq(9) }
    end
  end

  it "treats independent loops over one list separately even when the inner value is repeated" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() { return pages(List.of("/a", "/b")); }
          RouterFunction<ServerResponse> pages(List<String> roots) {
            RouterFunctions.Builder b = route();
            roots.forEach(p -> b.path(p, r ->
              roots.forEach(q -> r.path(q, t -> t.GET(q, this::read)))));
            return b.build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/a/a/a", "/a/b/b", "/b/a/a", "/b/b/b"])
    end
  end

  it "counts distinct loops toward the branch limit and discards an oversized product in full" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() {
            return pages(List.of("/1", "/2", "/3", "/4", "/5", "/6", "/7", "/8", "/9"));
          }
          RouterFunction<ServerResponse> pages(List<String> roots) {
            RouterFunctions.Builder b = route();
            roots.forEach(p -> b.path(p, r -> {
              r.GET(p, this::read);
              roots.forEach(q -> r.POST(q, this::write));
            }));
            return b.build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map { |ep| {ep.method, ep.url} }.sort!.should eq((1..9).map { |i| {"GET", "/#{i}/#{i}"} })
    end
  end

  it "skips conditional reads inside a builder lambda" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          static final String p = "/wrong";
          RouterFunction<ServerResponse> root() { return pages(List.of("/a", "/b")); }
          RouterFunction<ServerResponse> pages(List<String> roots) {
            RouterFunctions.Builder b = route();
            roots.forEach(p -> b.path(p, r -> {
              if (enabled(p)) r.GET(p, this::read);
              r.POST("/ok", this::write);
            }));
            return b.build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/a/ok", "/b/ok"])
    end
  end
end

describe "Java Spring local router collections" do
  it "replays straight-line additions and copies without mixing independent calls" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          static final String A = "/a";
          RouterFunction<ServerResponse> root() {
            final List<String> roots = new ArrayList<>(List.of(A));
            roots.add("/" + "b");
            roots.addAll(Arrays.asList("/c", "/b"));
            var more = Collections.singletonList("/d");
            return pages(List.copyOf(roots), "/x").and(pages(more, "/y"));
          }
          RouterFunction<ServerResponse> pages(List<String> prefixes, String leaf) {
            RouterFunctions.Builder b = route();
            prefixes.forEach(p -> b.path(p, r -> r.GET(leaf, this::read)));
            return b.build();
          }
          Object read(ServerRequest req) { return req.queryParam("page"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/a/x", "/b/x", "/c/x", "/d/y"])
      endpoints.each do |ep|
        ep.handler.try(&.name).should eq("Routes.read")
        ep.params.map(&.name).should eq(["page"])
        ep.resolution.should be_nil
      end
    end
  end

  it "takes snapshots at addAll and copyOf, before later writes to either source" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() {
            var original = new ArrayList<String>();
            original.add("/first");
            List<String> roots = new LinkedList<>();
            roots.addAll(original);
            original.add("/late");
            roots.add("/second");
            var saved = List.copyOf(roots);
            roots.clear();
            return pages(saved);
          }
          RouterFunction<ServerResponse> pages(List<String> roots) {
            RouterFunctions.Builder b = route();
            roots.forEach(p -> b.GET(p, this::read));
            return b.build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).sort!.should eq(["/first", "/second"])
    end
  end

  it "keeps Unicode, CRLF, handler and registration offsets aligned across blocks" do
    spring_source_scan({
      "Routes.java" => (<<-JAVA).gsub("\n", "\r\n"),
        class Routes {
          RouterFunction<ServerResponse> root() {
            String paths[] = {"/서울", "/제주"};
            return pages(paths).and(other());
          }
          RouterFunction<ServerResponse> pages(String[] roots) {
            RouterFunctions.Builder b = route();
            for (String p : roots) {
              b.path(p, r -> r.GET(p, this::read));
            }
            return b.build();
          }
          RouterFunction<ServerResponse> other() {
            return route().GET("/별", this::read)
              .POST("/moon", this::write).build();
          }
          Object read(ServerRequest req) { return req.queryParam("page"); }
          Object write(ServerRequest req) { return req.headers().firstHeader("X-Trace"); }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.sort_by(&.url).map { |ep| {ep.url, ep.details.code_paths.first.line, ep.handler.try(&.line)} }.should eq([
        {"/moon", 15, 18}, {"/별", 14, 17}, {"/서울/서울", 9, 17}, {"/제주/제주", 9, 17},
      ])
    end
  end

  it "distinguishes a known empty list from a list with runtime values" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() {
            var roots = new LinkedList<String>();
            return pages(roots);
          }
          RouterFunction<ServerResponse> pages(List<String> roots) {
            RouterFunctions.Builder b = route();
            roots.forEach(p -> b.path(p, r -> r.GET("/x", this::read)));
            return b.POST("/fixed", this::write).build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).should eq(["/fixed"])
    end
  end

  it "does not reuse a local array after an element write" do
    spring_source_scan({
      "Routes.java" => <<-JAVA,
        class Routes {
          RouterFunction<ServerResponse> root() {
            String[] roots = {"/stale"};
            roots[0] = load();
            return pages(roots);
          }
          RouterFunction<ServerResponse> pages(String[] roots) {
            RouterFunctions.Builder b = route();
            for (String p : roots) { b.path(p, r -> r.GET("/x", this::read)); }
            return b.build();
          }
        }
        JAVA
    }) do |endpoints, _|
      endpoints.map(&.url).should eq(["/x"])
      endpoints.first.resolution.should eq({"prefix" => "unresolved"})
    end
  end

  it "rejects branches, aliases, escapes, unknown entries and unmodeled writes" do
    [
      "if (enabled()) roots.add(\"/b\");",
      "var alias = roots; alias.add(\"/b\");",
      "edit(roots);",
      "roots.clear();",
      "roots = new ArrayList<>();",
      "roots.add(load());",
      "String part = load(); roots.add(part);",
      "roots.addAll(List.of(#{(1..64).map { |i| %("/#{i}") }.join(", ")}));",
    ].each do |update|
      spring_source_scan({
        "Routes.java" => <<-JAVA,
          class Routes {
            static final String part = "/wrong";
            RouterFunction<ServerResponse> root() {
              List<String> roots = new ArrayList<>();
              roots.add("/a");
              #{update}
              return pages(roots);
            }
            RouterFunction<ServerResponse> pages(List<String> roots) {
              RouterFunctions.Builder b = route();
              roots.forEach(p -> b.path(p, r -> r.GET("/x", this::read)));
              return b.build();
            }
          }
          JAVA
      }) do |endpoints, _|
        endpoints.map(&.url).should eq(["/x"])
        endpoints.first.resolution.should eq({"prefix" => "unresolved"})
      end
    end
  end
end
