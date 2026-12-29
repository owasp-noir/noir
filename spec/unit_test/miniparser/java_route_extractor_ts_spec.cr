require "spec"
require "../../../src/miniparsers/java_route_extractor_ts"

describe Noir::TreeSitterJavaRouteExtractor do
  it "combines Spring wildcard type mappings with relative and rooted method paths" do
    source = <<-JAVA
      @RequestMapping({"/hotels/*", "/archive/**"})
      class Hotels {
          @RequestMapping("{hotel}") void show() {}
          @GetMapping("/open") void open() {}
          @GetMapping void all() {}
      }
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).map(&.path).should eq([
      "/hotels/{hotel}", "/archive/{hotel}", "/hotels/open", "/archive/open", "/hotels/*", "/archive/**",
    ])
  end

  it "keeps a method path already matched by a trailing wildcard only within its segment scope" do
    source = <<-JAVA
      @RequestMapping("shop/*")
      class Shop {
          @GetMapping("/shop/items") void list() {}
          @GetMapping("/shop/items/{id}") void detail() {}
          @GetMapping("/shopping") void other() {}
      }

      @RequestMapping("/archive/**")
      class Archive {
          @GetMapping("/archive") void home() {}
          @GetMapping("archive/items/old") void old() {}
      }
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).map(&.path).should eq([
      "/shop/items", "shop/shop/items/{id}", "shop/shopping", "/archive", "archive/items/old",
    ])
  end

  it "checks path segments before replacing an already matched wildcard mapping" do
    source = <<-JAVA
      @RequestMapping("/v*/docs/*")
      class Versions {
          @GetMapping("/v2/docs/guide") void current() {}
          @GetMapping("/v2/docs/") void index() {}
          @GetMapping("/v2/docs/guide/") void trailing() {}
      }

      @RequestMapping("/docs/{id}/*")
      class PathVariable {
          @GetMapping("/docs/123/guide") void show() {}
      }
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).map(&.path).should eq([
      "/v2/docs/guide", "/v2/docs/", "/v*/docs/v2/docs/guide/", "/docs/{id}/docs/123/guide",
    ])
  end

  it "preserves an explicit type-level trailing slash and non-terminal wildcards" do
    source = <<-JAVA
      @RequestMapping({"/a/", "/b/*/items", "/c/file*"})
      class Paths {
          @GetMapping void index() {}
          @GetMapping("/info") void info() {}
      }
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).map(&.path).should eq([
      "/a/", "/b/*/items", "/c/file*", "/a/info", "/b/*/items/info", "/c/file*/info",
    ])
  end

  it "keeps nested controller paths, verbs and request conditions local to their type" do
    source = <<-JAVA
      @RestController
      @RequestMapping(path = "/admin", method = RequestMethod.POST, params = "draft", headers = "X-Admin")
      class Admin {
          @RequestMapping("/edit") void edit() {}

          @RestController @RequestMapping("/public")
          static class Pages {
              @GetMapping("/read") void read() {}
          }
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path, r.params.map(&.name).sort!} }.should eq([
      {"POST", "/admin/edit", ["X-Admin", "draft"]},
      {"GET", "/public/read", [] of String},
    ])
  end

  it "finds a controller declared inside a non-handler interface without publishing its contract" do
    source = <<-JAVA
      @RequestMapping("/contract")
      interface Module {
          @GetMapping("/template") void template();
          @RestController class Public {
              @GetMapping("/live") void live() {}
          }
      }
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).map(&.path).should eq(["/live"])
  end

  it "composes class-level and method-level @RequestMapping prefixes" do
    source = <<-JAVA
      package com.example;

      @RestController
      @RequestMapping("/api")
      public class UserController {
          @GetMapping("/users")
          public String list() { return ""; }

          @PostMapping("/users")
          public String create() { return ""; }
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path, r.method_name} }.should eq([
      {"GET", "/api/users", "list"},
      {"POST", "/api/users", "create"},
    ])
  end

  it "handles value = / path = keyword arguments" do
    source = <<-JAVA
      public class K {
          @GetMapping(value = "/x")
          public String a() { return ""; }

          @PostMapping(path = "/y", produces = "application/json")
          public String b() { return ""; }
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/x"},
      {"POST", "/y"},
    ])
  end

  it "derives the verb from RequestMethod for generic @RequestMapping" do
    source = <<-JAVA
      public class M {
          @RequestMapping(value = "/get", method = RequestMethod.GET)
          public String a() { return ""; }

          @RequestMapping(value = "/post", method = RequestMethod.POST)
          public String b() { return ""; }

          @RequestMapping("/default")
          public String c() { return ""; }
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/get"},
      {"POST", "/post"},
      # Spring @RequestMapping without a method condition matches all methods.
      {"ANY", "/default"},
    ])
  end

  it "normalises the separator when the class prefix has no leading slash" do
    # Common Spring idiom: `@RequestMapping("items")` at class level and
    # `@GetMapping("{id}")` at method level — neither has a leading `/`
    # but the resolved path should be `/items/{id}`.
    source = <<-JAVA
      @RequestMapping("items")
      public class C {
          @GetMapping("{id}")
          public String get() { return ""; }
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map(&.path).should eq(["items/{id}"])
  end

  it "handles multi-line annotations and trailing comments" do
    # Shape matches fixtures/java/spring/src/ItemController2.java. The
    # legacy lexer-based parser handles these with its own whitespace
    # eater; tree-sitter gets it for free.
    source = <<-JAVA
      @RestController
      @RequestMapping("items2")
      public class ItemController {
          @PostMapping(
              "/create" /* comment */
          )
          public String createItem() { return ""; }

          @PutMapping
          (
              "edit/"
          ) /* comment */
          public String editItem() { return ""; }
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"POST", "items2/create"},
      {"PUT", "items2/edit/"},
    ])
  end

  it "recognises fully-qualified annotation names" do
    source = <<-JAVA
      public class F {
          @org.springframework.web.bind.annotation.GetMapping("/fq")
          public String a() { return ""; }
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map(&.path).should eq(["/fq"])
  end

  it "ignores methods with non-mapping annotations" do
    source = <<-JAVA
      public class X {
          @Override
          public String toString() { return ""; }

          @Deprecated
          public void legacy() {}
      }
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).should be_empty
  end

  it "fans out path arrays on @RequestMapping" do
    # `@RequestMapping({"/a", "/b"})` and the keyword form both emit
    # one endpoint per path literal.
    source = <<-JAVA
      public class A {
          @GetMapping({"/a", "/b"})
          public void x() {}

          @RequestMapping(value = {"/c", "/d"}, method = RequestMethod.POST)
          public void y() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/a"},
      {"GET", "/b"},
      {"POST", "/c"},
      {"POST", "/d"},
    ])
  end

  it "preserves empty path literals in mapping arrays" do
    source = <<-JAVA
      @RequestMapping({"", "/api"})
      public class A {
          @GetMapping({"", "/health"})
          public void x() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    # A bare method path on `/api` collapses to `/api` (no trailing
    # slash) — Spring absorbs the empty segment into the class prefix.
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", ""},
      {"GET", "/api"},
      {"GET", "/health"},
      {"GET", "/api/health"},
    ])
  end

  it "fans out class-level path arrays across method mappings" do
    source = <<-JAVA
      @RequestMapping({"/api", "/internal"})
      public class A {
          @GetMapping("/users")
          public void x() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"GET", "/api/users"},
      {"GET", "/internal/users"},
    ])
  end

  it "resolves compile-time String constants and concatenated paths" do
    source = <<-JAVA
      package com.example;

      public final class ApiPaths {
          public static final String API = "/api";
          public static final String USERS = API + "/users";
          public static final String DETAIL = USERS + "/{id}";
      }

      @RestController
      public class UsersController {
          private static final String LOCAL = "/local";
          private static final String DETAIL = LOCAL + "/{id}";

          @GetMapping(ApiPaths.DETAIL)
          public void show() {}

          @PostMapping(path = DETAIL)
          public void local() {}
      }
      JAVA

    constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants(source)
    constants["ApiPaths.DETAIL"].should eq("/api/users/{id}")
    constants["UsersController.DETAIL"].should eq("/local/{id}")

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path, r.method_name} }.should eq([
      {"GET", "/api/users/{id}", "show"},
      {"POST", "/local/{id}", "local"},
    ])
  end

  it "does not resolve unknown qualified constants by short name" do
    source = <<-JAVA
      public class UsersController {
          private static final String PATH = "/local";

          @GetMapping(External.PATH)
          public void external() {}

          @GetMapping(PATH)
          public void local() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path, r.method_name} }.should eq([
      {"GET", "/local", "local"},
    ])
  end

  it "fans out method arrays in @RequestMapping" do
    # Matches fixtures/java/spring/src/ItemController.java: both the
    # single-method and array-method forms.
    source = <<-JAVA
      @RequestMapping("items")
      public class C {
          @RequestMapping("/requestmap/put", method = RequestMethod.PUT)
          public void a() {}

          @RequestMapping("/requestmap/delete", method = {RequestMethod.DELETE})
          public void b() {}

          @RequestMapping("/multiple/methods", method = {RequestMethod.GET, RequestMethod.POST})
          public void c() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"PUT", "items/requestmap/put"},
      {"DELETE", "items/requestmap/delete"},
      {"GET", "items/multiple/methods"},
      {"POST", "items/multiple/methods"},
    ])
  end

  it "applies class-level RequestMapping verbs to generic method mappings" do
    source = <<-JAVA
      @RequestMapping(value = "/legacy", method = {RequestMethod.POST, RequestMethod.PUT})
      public class LegacyController {
          @RequestMapping("/submit")
          public void submit() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"POST", "/legacy/submit"},
      {"PUT", "/legacy/submit"},
    ])
  end

  it "extracts Spring mapping params and headers conditions as endpoint params" do
    source = <<-JAVA
      @RequestMapping(value = "/tenant", params = "tenant")
      public class TenantController {
          @GetMapping(value = "/reports", params = {"mode=full", "!skip"}, headers = {"X-Client=mobile", "!X-Debug"})
          public void reports() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path, Noir::TreeSitterJavaRouteExtractor.request_params(r.params)} }.should eq([
      {"GET", "/tenant/reports", [
        Param.new("tenant", "", "query"),
        Param.new("mode", "full", "query"),
        Param.new("X-Client", "mobile", "header"),
      ]},
    ])
  end

  it "keeps presence, empty-value, negated and != conditions apart" do
    source = <<-JAVA
      public class C {
          @GetMapping(value = "/x", params = {"a", "b="})
          public String one() { return ""; }
          @GetMapping(value = "/x", params = {"a=", "b"})
          public String two() { return ""; }
          @GetMapping(value = "/y", params = {"a", "!b"}, headers = "!X-Mode")
          public String three() { return ""; }
          @GetMapping(value = "/z", params = {"c=1", "d!=2"})
          public String four() { return ""; }
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    # Same keys as the Kotlin extractor: `b` (present) is not `b=` (present
    # and empty), and `!b` (absent) is not "no condition".
    routes.map(&.params.map { |p| "#{p.param_type}:#{p.name}=#{p.value}" }).should eq([
      ["query:a=", "query:b=="],
      ["query:a==", "query:b="],
      ["query:a=", "query:!b=", "header:!X-Mode="],
      ["query:c=1", "query:d!=2="],
    ])
    routes.map { |r| Noir::TreeSitterJavaRouteExtractor.request_params(r.params).map { |p| "#{p.name}=#{p.value}" } }.should eq([
      ["a=", "b="],
      ["a=", "b="],
      ["a="],
      ["c=1", "d="],
    ])
  end

  it "extracts same-file Spring composed mapping annotations" do
    source = <<-JAVA
      package com.example;

      import org.springframework.web.bind.annotation.*;

      @RequestMapping("/internal")
      public @interface InternalApi {}

      @GetMapping("/reports")
      public @interface ReportsGet {}

      @RequestMapping(method = RequestMethod.POST)
      public @interface JsonPost {
          String value() default "";
      }

      @RestController
      @InternalApi
      public class ReportsController {
          @ReportsGet
          public String list() { return ""; }

          @JsonPost("/submit")
          public String submit() { return ""; }
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path, r.method_name} }.should eq([
      {"GET", "/internal/reports", "list"},
      {"POST", "/internal/submit", "submit"},
    ])
  end

  it "applies externally supplied Spring composed mapping annotations" do
    annotation_source = <<-JAVA
      package com.example.annotations;

      import org.springframework.web.bind.annotation.*;

      @RequestMapping("/external")
      public @interface ExternalApi {}

      @DeleteMapping
      public @interface ExternalDelete {
          String value() default "";
      }
      JAVA

    controller_source = <<-JAVA
      package com.example;

      import com.example.annotations.ExternalApi;
      import com.example.annotations.ExternalDelete;
      import org.springframework.web.bind.annotation.RestController;

      @RestController
      @ExternalApi
      public class ReportsController {
          @ExternalDelete("/reports/{id}")
          public void delete() {}
      }
      JAVA

    mappings = Hash(String, Noir::TreeSitterJavaRouteExtractor::ClassMapping).new
    Noir::TreeSitter.parse_java(annotation_source) do |root|
      mappings = Noir::TreeSitterJavaRouteExtractor.extract_meta_mappings_from(root, annotation_source)
    end

    routes = [] of Noir::TreeSitterJavaRouteExtractor::Route
    Noir::TreeSitter.parse_java(controller_source) do |root|
      routes = Noir::TreeSitterJavaRouteExtractor.extract_routes_from(root, controller_source, mappings)
    end

    routes.map { |r| {r.verb, r.path, r.method_name} }.should eq([
      {"DELETE", "/external/reports/{id}", "delete"},
    ])
  end

  it "retains pathless conditions and uses only the first mapping on each element" do
    source = <<-JAVA
      @RequestMapping(params="x", headers="X-App") @Shadow
      class Api {
          @GetMapping(path={"/a", "/a"}, params="x") @PostMapping("/b")
          void handle() {}
      }
      @RequestMapping("/ignored") @interface Shadow {}
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/a"}])
    routes.first.params.map { |p| {p.param_type, p.name} }.should eq([{"query", "x"}, {"header", "X-App"}])
  end

  it "distinguishes empty mapping arrays from unresolved paths" do
    source = <<-JAVA
      @RequestMapping("/api")
      class Api {
          @GetMapping(path={}) void list() {}
          @PostMapping({/* empty */}) void submit() {}
          @PutMapping(UNKNOWN) void update() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path, r.prefix_unresolved?} }.should eq([{"GET", "/api", false}, {"POST", "/api", false}])
  end

  it "ignores mappings explicitly retained only in source or class files" do
    source = <<-JAVA
      @Retention(RetentionPolicy.CLASS) @RequestMapping("/class") @interface Build {}
      @java.lang.annotation.Retention(value=SOURCE) @RequestMapping("/source") @interface Local {}
      @Retention(RetentionPolicy.RUNTIME) @RequestMapping("/runtime") @interface Live {}
      class Api {
          @Build void a() {}
          @Local void b() {}
          @Live void c() {}
      }
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).map(&.path).should eq(["/runtime"])
  end

  it "combines class verbs with composed method verbs and replaces the declared method default" do
    source = <<-JAVA
      @RequestMapping(method=GET) @interface Action {
          @AliasFor(annotation=RequestMapping.class, attribute="method")
          RequestMethod[] verb() default POST;
      }
      @RequestMapping(path="/api", method=PUT)
      class Api {
          @Action void create() {}
          @Action(verb={RequestMethod.DELETE, PUT}) void change() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.method_name, r.verb} }.sort!.should eq([
      {"change", "DELETE"}, {"change", "PUT"}, {"create", "POST"}, {"create", "PUT"},
    ])
  end

  it "resolves path defaults in the declaring file and explicit values in the controller" do
    declaration = <<-JAVA
      @RequestMapping(path="/ignored") @interface Api {
          String ROOT = "/v1";
          @org.springframework.core.annotation.AliasFor(annotation=org.springframework.web.bind.annotation.RequestMapping.class, value="value")
          String[] route() default {Api.ROOT, "/v2"};
      }
      JAVA
    source = <<-JAVA
      @Api class Books {
          static final String ROOT = "/books";
          @Api(route=ROOT + "/list") void list() {}
          @Api(route={}) void index() {}
      }
      JAVA

    mappings = Hash(String, Noir::TreeSitterJavaRouteExtractor::ClassMapping).new
    Noir::TreeSitter.parse_java(declaration) do |root|
      mappings = Noir::TreeSitterJavaRouteExtractor.extract_meta_mappings_from(root, declaration)
    end
    Noir::TreeSitter.parse_java(source) do |root|
      routes = Noir::TreeSitterJavaRouteExtractor.extract_routes_from(root, source, mappings)
      routes.map(&.path).sort!.should eq(["/v1", "/v1/books/list", "/v2", "/v2/books/list"])
    end
  end

  it "replaces only the aliased conditions and keeps absence constraints off the wire" do
    source = <<-JAVA
      @RequestMapping(path="/search", params="stale", headers="X-Api") @interface Search {
          @AliasFor(annotation=RequestMapping.class, attribute="params")
          String[] value() default {};
      }
      class Api {
          @Search({"!internal", "token=a=b"}) void search() {}
      }
      JAVA

    route = Noir::TreeSitterJavaRouteExtractor.extract_routes(source).first
    route.path.should eq("/search")
    route.params.map(&.name).sort!.should eq(["!internal", "X-Api", "token"])
    params = Noir::TreeSitterJavaRouteExtractor.request_params(route.params)
    params.map { |p| {p.param_type, p.name, p.value} }.sort!.should eq([{"header", "X-Api", ""}, {"query", "token", "a=b"}])
  end

  it "does not interpret a mapping name as a path or reuse overrides on later methods" do
    source = <<-JAVA
      @RequestMapping @interface Named {
          @AliasFor(annotation=RequestMapping /* target */ .class, attribute="name") String value() default "";
          @AliasFor(annotation=RequestMapping.class) String[] path() default "/default";
          @AliasFor(annotation=RequestMapping.class, attribute="headers") String[] needs() default "X-App";
      }
      class Api {
          @Named(path="/new", needs="X-Other") void a() {}
          @Named("description") void b() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.path, r.params.map(&.name)} }.should eq([{"/new", ["X-Other"]}, {"/default", ["X-App"]}])
  end

  it "ignores unrelated aliases and avoids fallback paths for unresolved overrides" do
    source = <<-JAVA
      @RequestMapping("/fixed") @interface Lookup {
          @AliasFor(annotation=RequestMapping.class, attribute="path") String[] route() default "/default";
          @AliasFor(annotation=Other.class, attribute="path") String label() default "";
          @other.AliasFor(annotation=RequestMapping.class, attribute="path") String note() default "";
      }
      class Api {
          @Lookup(label="/label", note="/note") void a() {}
          @Lookup(route=Missing.VALUE) void b() {}
      }
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).map(&.path).should eq(["/default"])
  end

  it "resolves reverse-declared composed mappings and successive aliases" do
    source = <<-JAVA
      @Layer @interface Top {
          @AliasFor(annotation=Layer.class, attribute="uri") String[] value() default "/default";
      }
      @Base @interface Layer {
          @AliasFor(annotation=Base.class, attribute="route") String[] uri() default {};
      }
      @RequestMapping(method=GET, headers="X-App") @interface Base {
          @AliasFor(annotation=RequestMapping.class, attribute="path") String[] route() default {};
      }
      @RequestMapping("/api") class Api {
          @Top({"/first", "/second"}) void list() {}
          @Top void index() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map(&.path).should eq(["/api/first", "/api/second", "/api/default"])
    routes.each do |route|
      route.verb.should eq("GET")
      route.params.map(&.name).should eq(["X-App"])
    end
  end

  it "does not share fixed arguments or alias names between sibling declarations" do
    source = <<-JAVA
      @RequestMapping(method=POST) @interface Action {
          @AliasFor(annotation=RequestMapping.class, attribute="path") String[] route() default {};
      }
      @Action(route="/start") @interface Start {}
      @Action(route="/end") @interface End {}
      class Api {
          @Start void start() {}
          @End void end() {}
          @Action(route="/other") void other() {}
      }
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).map(&.path).should eq(["/start", "/end", "/other"])
  end

  it "prefers the nearest mapping and keeps declaration order for equal distances" do
    source = <<-JAVA
      @RequestMapping(path="/deep", method=DELETE) @interface Base {}
      @Base @interface Layer {}
      @Layer @RequestMapping("/api") class Api {
          @Layer @GetMapping("/near") void a() {}
          @PostMapping("/first") @GetMapping("/second") void b() {}
          @GetMapping("/shortcut") @RequestMapping(path="/direct", method=PUT) void c() {}
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([{"GET", "/api/near"}, {"POST", "/api/first"}, {"PUT", "/api/direct"}])
  end

  it "does not follow cycles or compose a non-runtime ancestor" do
    source = <<-JAVA
      @B @interface A {}
      @A @interface B {}
      @Retention(RetentionPolicy.CLASS) @RequestMapping("/bad") @interface Hidden {}
      @Hidden @interface Alias {}
      class Api {
          @A void cyclic() {}
          @Alias void hidden() {}
          @GetMapping("/keep") void good() {}
      }
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).map(&.path).should eq(["/keep"])
  end

  it "keeps only local declarations when resolving an external parent" do
    parent = <<-JAVA
      @RequestMapping(method=POST) @interface Action {
          @AliasFor(annotation=RequestMapping.class, attribute="params") String[] needs() default {};
      }
      JAVA
    child = <<-JAVA
      @Action @interface Submit {
          @AliasFor(annotation=Action.class, attribute="needs") String[] checks() default "mode=live";
      }
      JAVA

    pending = Set(String).new
    mappings = Hash(String, Noir::TreeSitterJavaRouteExtractor::ClassMapping).new
    Noir::TreeSitter.parse_java(child) do |root|
      Noir::TreeSitterJavaRouteExtractor.extract_meta_mappings_from(root, child, pending: pending).should be_empty
    end
    pending.should eq(Set{"Action"})
    Noir::TreeSitter.parse_java(parent) do |root|
      mappings = Noir::TreeSitterJavaRouteExtractor.extract_meta_mappings_from(root, parent)
    end
    Noir::TreeSitter.parse_java(child) do |root|
      local = Noir::TreeSitterJavaRouteExtractor.extract_meta_mappings_from(root, child, external: mappings)
      local.keys.should eq(["Submit"])
      local["Submit"].params.map { |p| {p.name, p.value} }.should eq([{"mode", "live"}])
    end
  end

  it "extracts Spring Cloud Gateway Java route predicates" do
    source = <<-JAVA
      package com.example;

      public class GatewayRouteConfig {
          static final class GatewayPolicy {
              public static final String MCP_ENDPOINT_PATH = "/mcp";
          }

          RouteLocator customRouteLocator(RouteLocatorBuilder builder) {
              return builder.routes()
                  .route("post", r -> r.method(HttpMethod.POST).and().path(GatewayPolicy.MCP_ENDPOINT_PATH).uri("no://op"))
                  .route("multi", r -> r.method(HttpMethod.GET, HttpMethod.DELETE).and().path("/multi", "/alt").uri("no://op"))
                  .route("any", r -> r.path("/public/**").uri("no://op"))
                  .route("helper", r -> isPutRequestToMcpEndpoint(r).uri("no://op"))
                  .build();
          }

          private BooleanSpec isPutRequestToMcpEndpoint(PredicateSpec predicateSpec) {
              return predicateSpec.method(HttpMethod.PUT).and().path(GatewayPolicy.MCP_ENDPOINT_PATH);
          }
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"POST", "/mcp"},
      {"GET", "/multi"},
      {"GET", "/alt"},
      {"DELETE", "/multi"},
      {"DELETE", "/alt"},
      {"ANY", "/public/**"},
      {"PUT", "/mcp"},
    ])
  end

  it "keeps controller-interface mappings as definitions instead of standalone endpoints" do
    source = <<-JAVA
      package com.example;

      @RequestMapping("/catalog")
      public interface CatalogApi {
          @GetMapping("/{id}")
          Catalog getCatalog(@PathVariable("id") String id);
      }

      @RestController
      @RequestMapping("/api")
      public class CatalogController implements CatalogApi {}
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).should be_empty

    interface_routes = Hash(String, Array(Noir::TreeSitterJavaRouteExtractor::Route)).new
    implementations = [] of Noir::TreeSitterJavaRouteExtractor::ControllerInterfaceImplementation
    Noir::TreeSitter.parse_java(source) do |root|
      interface_routes = Noir::TreeSitterJavaRouteExtractor.extract_interface_routes_from(root, source)
      implementations = Noir::TreeSitterJavaRouteExtractor.extract_controller_interface_implementations_from(root, source)
    end

    interface_routes["CatalogApi"].map { |r| {r.verb, r.path, r.method_name} }.should eq([
      {"GET", "/catalog/{id}", "getCatalog"},
    ])
    implementations.map { |i| {i.class_name, i.interface_names, i.paths} }.should eq([
      {"CatalogController", ["CatalogApi"], ["/api"]},
    ])
  end

  it "preserves type parameters and parent arguments through unannotated contracts" do
    source = <<-JAVA
      interface Mid<K, V extends Model> extends api.Write<V, K>, Status {}
      abstract class Bridge<A> implements Mid<Long, A> {}
      @RestController class Books extends Bridge<Book> {}
      JAVA

    contracts = Hash(String, Noir::TreeSitterJavaRouteExtractor::Contract).new
    Noir::TreeSitter.parse_java(source) do |root|
      Noir::TreeSitterJavaRouteExtractor.extract_interface_routes_from(root, source, contracts: contracts)
      contracts["Mid"].parameters.should eq(["K", "V"])
      contracts["Mid"].parents.map(&.name).should eq(["api.Write", "Status"])
      contracts["Mid"].parents.first.arguments.should eq(["V", "K"])
      contracts["Bridge"].parents.first.arguments.should eq(["Long", "A"])
      impl = Noir::TreeSitterJavaRouteExtractor.extract_controller_interface_implementations_from(root, source).first
      impl.parents.first.name.should eq("Bridge")
      impl.parents.first.arguments.should eq(["Book"])
    end
  end

  it "substitutes whole variables in containers without rewriting qualified names" do
    bindings = {"T" => "Book"}
    Noir::TreeSitterJavaRouteExtractor.specialize("List<T[]>", bindings).should eq("List<Book[]>")
    Noir::TreeSitterJavaRouteExtractor.specialize("Map<Tag, example.T>", bindings).should eq("Map<Tag, example.T>")
    Noir::TreeSitterJavaRouteExtractor.specialize("T", bindings).should eq("Book")
  end

  it "compares erased parameter lists without collapsing explicitly qualified types" do
    types = Noir::TreeSitterJavaRouteExtractor.erased_types(["List<Book>", "T[]"], {"T" => "Long"})
    types.should eq(["List", "Long[]"])
    Noir::TreeSitterJavaRouteExtractor.same_signature?(types, ["java.util.List", "Long[]"]).should be_true
    Noir::TreeSitterJavaRouteExtractor.same_signature?(types, ["List", "Long"]).should be_false
    Noir::TreeSitterJavaRouteExtractor.same_signature?(types, ["List"]).should be_false
    Noir::TreeSitterJavaRouteExtractor.same_signature?(["java.util.Date"], ["java.sql.Date"]).should be_false
  end

  it "walks `interface_declaration` bodies for @FeignClient" do
    # Spring Cloud Feign interfaces are routes too; tree-sitter
    # emits `interface_declaration` for `public interface Foo { ... }`
    # rather than `class_declaration`.
    source = <<-JAVA
      @FeignClient(name = "inventory-service", url = "...")
      public interface InventoryClient {
          @PatchMapping("/api/v2/items/{id}/stock")
          void updateStock(@PathVariable Long id);

          @GetMapping("/api/v2/items")
          List<Item> list(@RequestParam String category);
      }
      JAVA

    routes = Noir::TreeSitterJavaRouteExtractor.extract_routes(source)
    routes.map { |r| {r.verb, r.path} }.should eq([
      {"PATCH", "/api/v2/items/{id}/stock"},
      {"GET", "/api/v2/items"},
    ])
  end

  it "reaches parity with the annotation-based portion of the Spring functional fixture" do
    # Sanity sweep: run the extractor over every .java file in the
    # bundled Spring fixture and confirm every annotation-based
    # endpoint the functional tester expects shows up in the
    # extracted set. Reactive `router().route()` endpoints are out of
    # scope for this extractor and are excluded from the check.
    fixture_dir = File.expand_path("../../../functional_test/fixtures/java/spring/src", __FILE__)

    found = Set(Tuple(String, String)).new
    Dir.glob("#{fixture_dir}/*.java") do |path|
      content = File.read(path)
      Noir::TreeSitterJavaRouteExtractor.extract_routes(content).each do |r|
        found << {r.verb, r.path}
      end
    end

    # Every annotation-based endpoint in `spring_spec.cr` should be
    # present. Paths match the class prefix exactly as declared in
    # each fixture — e.g. ItemController.java uses
    # `@RequestMapping("/items")`, so its routes come out with a
    # leading slash.
    expected = [
      # ItemController.java — class @RequestMapping("/items")
      {"GET", "/items/{id}"},
      {"PUT", "/items/update/{id}"},
      {"DELETE", "/items/delete/{id}"},
      {"PUT", "/items/requestmap/put"},
      {"DELETE", "/items/requestmap/delete"},
      {"ANY", "/items/any-method"},
      {"GET", "/items/multiple/methods"},
      {"POST", "/items/multiple/methods"},
      # ItemController2.java — class @RequestMapping("items2")
      {"GET", "items2/{id}"},
      {"POST", "items2/create"},
      {"PUT", "items2/edit/"},
      {"GET", "items2/{id}/thePath"},
      # InventoryClient.java — @FeignClient interface, no class prefix
      {"PATCH", "/api/v2/items/{id}/stock"},
      {"GET", "/api/v2/items"},
      {"POST", "/api/v2/items"},
      {"DELETE", "/api/v2/items/{id}"},
      # ComposedAnnotationController.java — same-file meta annotations
      {"GET", "/internal/reports"},
      {"POST", "/internal/submit"},
    ]
    missing = expected.reject { |e| found.includes?(e) }
    missing.should be_empty
  end

  it "reads implements/extends from the AST so a brace in a class annotation cannot truncate the header" do
    # `@RequestMapping({"/api"})` and `@CrossOrigin(origins = {...})` put a
    # `{` in the class node's text *before* `implements`. The header used to
    # be cut at the first `{` on the assumption it opened the class body, so
    # neither the interface nor the superclass was ever seen and every
    # inherited route silently vanished.
    source = <<-JAVA
      package com.example;

      @RequestMapping("/catalog")
      public interface CatalogApi {
          @GetMapping("/{id}")
          Catalog getCatalog(@PathVariable("id") String id);
      }

      @RequestMapping("/base")
      public abstract class BaseController {
          @DeleteMapping("/purge")
          void purge();
      }

      @RestController
      @CrossOrigin(origins = {"https://a.example", "https://b.example"})
      @RequestMapping({"/api"})
      public class CatalogController extends BaseController implements CatalogApi {}
      JAVA

    implementations = [] of Noir::TreeSitterJavaRouteExtractor::ControllerInterfaceImplementation
    Noir::TreeSitter.parse_java(source) do |root|
      implementations = Noir::TreeSitterJavaRouteExtractor.extract_controller_interface_implementations_from(root, source)
    end

    implementations.map { |i| {i.class_name, i.interface_names, i.paths} }.should eq([
      {"CatalogController", ["CatalogApi", "BaseController"], ["/api"]},
    ])
  end

  it "decodes escape sequences in string literals" do
    source = <<-'JAVA'
      public class K {
          @GetMapping("/r\u00e9sum\u00e9/tab\\path\"quoted")
          public String a() { return ""; }
      }
      JAVA

    Noir::TreeSitterJavaRouteExtractor.extract_routes(source).map(&.path).should eq([%(/résumé/tab\\path"quoted)])
  end
end
