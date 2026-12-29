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
