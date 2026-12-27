require "spec"
require "../../../src/analyzer/analyzers/kotlin/ktor"

private def kotlin_method_placements(*contents : String)
  sources = contents.to_a.map_with_index do |content, index|
    Analyzer::Kotlin::Ktor::MountPrefixes::Source.new("#{index}.kt", "module",
      Noir::TreeSitterKotlinKtorRouteExtractor.extract_file_routes(content))
  end
  prefixes = Analyzer::Kotlin::Ktor::MountPrefixes.new(sources)
  result = [] of {String, String, String?}
  sources.each do |source|
    source.file.routes.each_with_index do |route, index|
      prefixes.for_route(source, index).each do |prefix, guard, method|
        result << {method || route.verb, Analyzer::Kotlin::Ktor::MountPrefixes.join(prefix, route.path), guard}
      end
    end
  end
  result.sort_by { |row| {row[0], row[1]} }
end

describe "Ktor method constrained mounts" do
  it "preserves route metadata when specializing a helper method" do
    route = Noir::TreeSitterKotlinKtorRouteExtractor.extract_routes(<<-KT, include_callees: true).first
      fun Route.shared() { handle { call.parameters["page"]; call.receive<Payload>(); storage.save() } }
      KT
    copy = route.with_path("/new", "POST")
    copy.verb.should eq("POST")
    copy.path.should eq("/new")
    copy.query_params.should eq(["page"])
    copy.receive_type.should eq("Payload")
    copy.has_body?.should be_true
    route.callees.should_not be_empty
    copy.callees.should eq(route.callees)
    route.verb.should eq("ANY")
    route.with_path("/other").verb.should eq("ANY")
  end

  it "records the method in force at a function call" do
    file = Noir::TreeSitterKotlinKtorRouteExtractor.extract_file_routes(<<-KT)
      fun Route.api() { method(HttpMethod.Get) { shared() } }
      KT
    file.mounts.find { |mount| mount.name == "shared" }.try(&.method_constraint).should eq("GET")
  end

  it "carries methods through multiple files and helper functions" do
    actual = kotlin_method_placements(<<-KT, <<-KT, <<-KT)
      fun Route.api() {
          route("/read") { method(HttpMethod.Get) { bridge() } }
          route("/write") { method(HttpMethod.Post) { bridge() } }
      }
      KT
      fun Route.bridge() { shared() }
      KT
      fun Route.shared() { handle {}; get("/fixed") {} }
      KT
    actual.should eq([
      {"GET", "/read", nil},
      {"GET", "/read/fixed", nil},
      {"POST", "/write", nil},
    ])
  end

  it "rejects incompatible constraints across helper calls" do
    kotlin_method_placements(<<-KT, <<-KT).should be_empty
      fun Route.api() { method(HttpMethod.Get) { onlyPost() } }
      KT
      fun Route.onlyPost() { post("/post") {} }
      KT
  end

  it "rejects contradictory constraints across several mount edges" do
    kotlin_method_placements(<<-KT, <<-KT, <<-KT).should be_empty
      fun Route.api() { method(HttpMethod.Get) { bridge() } }
      KT
      fun Route.bridge() { method(HttpMethod.Post) { shared() } }
      KT
      fun Route.shared() { handle {} }
      KT
  end

  it "keeps authentication guards separate for different methods" do
    actual = kotlin_method_placements(<<-KT, <<-KT)
      fun Route.api() {
          method(HttpMethod.Get) { shared() }
          authenticate("realm") { method(HttpMethod.Post) { shared() } }
      }
      KT
      fun Route.shared() { handle {} }
      KT
    actual.should eq([
      {"GET", "/", nil},
      {"POST", "/", "Ktor authenticate(\"realm\") block"},
    ])
  end

  it "keeps a method open when another call site guards the same placement" do
    actual = kotlin_method_placements(<<-KT, <<-KT)
      fun Route.api() {
          authenticate("realm") { method(HttpMethod.Get) { shared() } }
          method(HttpMethod.Get) { shared() }
      }
      KT
      fun Route.shared() { handle {} }
      KT
    actual.should eq([{"GET", "/", nil}])
  end

  it "retains an unconstrained helper's ANY method" do
    actual = kotlin_method_placements(<<-KT, <<-KT)
      fun Route.api() { route("/open") { shared() } }
      KT
      fun Route.shared() { handle {} }
      KT
    actual.should eq([{"ANY", "/open", nil}])
  end
end
