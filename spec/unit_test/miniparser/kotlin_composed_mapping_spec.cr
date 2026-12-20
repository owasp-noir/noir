require "spec"
require "../../../src/miniparsers/kotlin_route_extractor_ts"

private def composed_routes(*sources : String) : Array(Tuple(String, String, Bool))
  metas = Noir::TreeSitterKotlinRouteExtractor::MetaMappings.new
  sources.each do |source|
    Noir::TreeSitter.parse_kotlin(source) do |root|
      Noir::TreeSitterKotlinRouteExtractor.extract_meta_mappings_from(root, source, metas)
    end
  end
  routes = [] of Tuple(String, String, Bool)
  sources.each do |source|
    constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(source)
    Noir::TreeSitter.parse_kotlin(source) do |root|
      Noir::TreeSitterKotlinRouteExtractor.extract_routes_from(root, source, constants, meta_mappings: metas).each do |route|
        routes << {route.verb, route.path, route.prefix_unresolved?}
      end
    end
  end
  routes
end

COMPOSED_META = <<-KT
  @RequestMapping(method = [RequestMethod.GET])
  annotation class AdminGet(
      @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
      val value: Array<String> = []
  )

  @RequestMapping
  annotation class Flex(
      @get:AliasFor(annotation = RequestMapping::class)
      val path: Array<String> = [],
      @get:AliasFor(annotation = RequestMapping::class, attribute = "method")
      val verbs: Array<RequestMethod> = [],
      @get:AliasFor(annotation = RequestMapping::class, attribute = "produces")
      val produces: Array<String> = []
  )

  @RequestMapping(method = [RequestMethod.GET], path = ["/static"])
  annotation class StaticGet(
      @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
      val value: Array<String> = []
  )

  @RequestMapping(method = [RequestMethod.GET])
  annotation class Plain(val value: Array<String> = [])
  KT

describe "Noir::TreeSitterKotlinRouteExtractor composed mappings" do
  it "reads aliased path and method arguments at each use" do
    controller = <<-KT
      @RestController
      @RequestMapping("/api")
      class C {
          @AdminGet(["/a", "/b"])
          fun a() = ""

          @AdminGet(value = arrayOf("/c"))
          fun c() = ""

          @Flex(["/d"], verbs = [RequestMethod.PUT, RequestMethod.PATCH], produces = ["text/plain"])
          fun d() = ""

          @StaticGet(["/e"])
          fun e() = ""
      }
      KT

    composed_routes(COMPOSED_META, controller).should eq([
      {"GET", "/api/a", false},
      {"GET", "/api/b", false},
      {"GET", "/api/c", false},
      {"PUT", "/api/d", false},
      {"PATCH", "/api/d", false},
      {"GET", "/api/e", false},
    ])
  end

  it "flags the declaration's values when an argument is not certain" do
    controller = <<-KT
      @RestController
      class C {
          @Plain(["/not-a-path"])
          fun plain() = ""

          @AdminGet([Unknown.PATH])
          fun unknown() = ""

          @AdminGet(*paths)
          fun spread() = ""

          @Flex(path = ["/x"], ["/y"])
          fun mixed() = ""

          @AdminGet(other = ["/z"])
          fun unnamed() = ""

          @StaticGet
          fun bare() = ""
      }
      KT

    composed_routes(COMPOSED_META, controller).should eq([
      {"GET", "", true},
      {"GET", "", true},
      {"GET", "", true},
      {"ANY", "", true},
      {"GET", "", true},
      {"GET", "/static", false},
    ])
  end

  it "does not read aliases when two annotation classes share a name" do
    other = <<-KT
      package other

      @RequestMapping(method = [RequestMethod.GET])
      annotation class AdminGet(val value: Array<String> = [])
      KT
    controller = <<-KT
      @RestController
      class C {
          @AdminGet(["/a"])
          fun a() = ""
      }
      KT

    composed_routes(COMPOSED_META, other, controller).should eq([{"GET", "", true}])
  end

  it "reads a composed class prefix on a class the grammar leaves outside" do
    meta = <<-KT
      @RequestMapping
      annotation class ApiRoot(
          @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
          val value: Array<String> = []
      )
      KT
    controller = <<-KT
      @RestController
      @RequestMapping("/first")
      class First {
          @GetMapping("/f")
          fun f() = ""
      }

      @ApiRoot(["/v9"])
      class Second {
          @AdminGet(["/deep"])
          fun deep() = ""
      }
      KT

    composed_routes(COMPOSED_META, meta, controller).should eq([
      {"GET", "/first/f", false},
      {"GET", "/v9/deep", false},
    ])
  end

  it "binds every positional argument to a vararg parameter" do
    meta = <<-KT
      @RequestMapping(method = [RequestMethod.POST])
      annotation class Var(
          @get:AliasFor(annotation = RequestMapping::class, attribute = "path")
          vararg val value: String
      )
      KT
    controller = <<-KT
      @RestController
      @RequestMapping("/r")
      class C {
          @Var("/v2", "/v3")
          fun a() = ""

          @Var(value = ["/n"])
          fun b() = ""

          @Var("/ok", Unknown.PATH)
          fun c() = ""
      }
      KT

    composed_routes(meta, controller).should eq([
      {"POST", "/r/v2", false},
      {"POST", "/r/v3", false},
      {"POST", "/r/n", false},
      {"POST", "/r", true},
    ])
  end

  it "resolves a name several annotation types share through the imports" do
    one = Noir::TreeSitterKotlinRouteExtractor::MetaMapping.new("GET", ["/one"], [] of String)
    two = Noir::TreeSitterKotlinRouteExtractor::MetaMapping.new("GET", ["/two"], [] of String)
    candidates = Noir::TreeSitterKotlinRouteExtractor::MetaCandidates{
      "M" => [{"a.one", one.as(Noir::TreeSitterKotlinRouteExtractor::MetaMapping?)}, {"a.two", two}, {"a.plain", nil}],
    }
    base = Noir::TreeSitterKotlinRouteExtractor::MetaMappings.new
    resolve = ->(source : String) { Noir::TreeSitterKotlinRouteExtractor.meta_mappings_for_source(source, base, candidates)["M"]? }

    Noir::TreeSitterKotlinRouteExtractor.annotation_declarations("package a.one\nannotation internal class M\npublic @interface J {}")
      .should eq({"a.one", ["M", "J"]})
    Noir::TreeSitterKotlinRouteExtractor.annotation_declarations("package a.one\n/*\nannotation class Fake\n*/")
      .should eq({"a.one", [] of String})
    resolve.call("package a.web\nimport a.two.M\n@M fun f() {}").should eq(two)
    resolve.call("package a.one\n@M fun f() {}").should eq(one)
    resolve.call("package a.one\n/*\nimport a.two.M\n*/\n@M fun f() {}").should eq(one)
    resolve.call("package a.web\nimport a.two.*\n@M fun f() {}").should eq(two)
    resolve.call("package a.one\n// @M fun commented() {}").should be_nil
    resolve.call("package a.web\nimport a.plain.M\n@M fun f() {}").should be_nil
    resolve.call("package a.web\n@M fun f() {}").should be_nil
    resolve.call("package a.web\nimport a.one.*\nimport a.two.*\n@M fun f() {}").should be_nil
    resolve.call("package a.web\nimport a.one.M\n@a.two.M fun f() {}").should be_nil
  end
end
