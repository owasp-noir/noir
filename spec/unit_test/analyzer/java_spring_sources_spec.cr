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
