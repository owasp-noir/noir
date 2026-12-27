require "../../spec_helper"
require "../../../src/analyzer/engines/kotlin_engine"

describe Analyzer::Kotlin::KotlinEngine do
  it "excludes Gradle test fixture sources" do
    Analyzer::Kotlin::KotlinEngine.test_path?("/src/testFixtures/kotlin/com/example/Routes.kt").should be_true
    Analyzer::Kotlin::KotlinEngine.test_path?("/testFixtures/kotlin/com/example/Routes.kt").should be_true
    Analyzer::Kotlin::KotlinEngine.test_path?("/src/main/kotlin/com/example/Routes.kt").should be_false
  end

  it "excludes target-specific Kotlin test source sets" do
    [
      "/src/androidUnitTest/kotlin/com/example/Routes.kt",
      "/src/androidInstrumentedTest/kotlin/com/example/Routes.kt",
      "/src/iosSimulatorArm64Test/kotlin/com/example/Routes.kt",
      "/src/wasmJsTest/kotlin/com/example/Routes.kt",
    ].each do |path|
      Analyzer::Kotlin::KotlinEngine.test_path?(path).should be_true
    end
  end

  it "keeps production Kotlin source sets" do
    [
      "/src/main/kotlin/com/example/UnitTestSupport.kt",
      "/src/androidMain/kotlin/com/example/Routes.kt",
    ].each do |path|
      Analyzer::Kotlin::KotlinEngine.test_path?(path).should be_false
    end
  end

  it "ignores Java type references in comments and Kotlin string literals" do
    source = <<-KOTLIN
      package demo
      // CommentClient.ROUTES
      object Routes {
        val docs = """DocumentedClient.ROUTES"""
        val route = Service.ROUTES
      }
      KOTLIN

    Analyzer::Kotlin::KotlinEngine.referenced_java_type_names(source).should eq(Set{"Service"})
  end

  it "skips Ktor routing markers found only in comments and strings" do
    Analyzer::Kotlin::KotlinEngine.potential_ktor_route_file?("// routing { get(\"/x\") { } }").should be_false
    Analyzer::Kotlin::KotlinEngine.potential_ktor_route_file?("val docs = \"Route.get('/x')\"").should be_false
    Analyzer::Kotlin::KotlinEngine.potential_ktor_route_file?("import io.ktor.server.routing.get").should be_true
  end

  it "skips Kotlin model candidates found only in comments and strings" do
    Analyzer::Kotlin::KotlinEngine.potential_type_declaration_file?("// data class User(val name: String)").should be_false
    Analyzer::Kotlin::KotlinEngine.potential_type_declaration_file?("val docs = \"class User\"").should be_false
    Analyzer::Kotlin::KotlinEngine.potential_type_declaration_file?("data class User(val name: String)").should be_true
  end

  it "keeps Ktor source roles consistent without interpreting documentation as code" do
    {
      "@Resource(\"/users\") data class Users(val id: String)\nfun Route.users() {}" => {true, true, true},
      "// @Resource class Users\nval docs = \"routing class User\""                  => {false, false, false},
      "data class User(val name: String)"                                            => {false, false, true},
      "import io.ktor.server.routing.get"                                            => {false, true, false},
      "val version = 1"                                                              => {false, false, false},
    }.each do |source, expected|
      Analyzer::Kotlin::KotlinEngine.ktor_source_roles(source).should eq(expected)
    end
  end
end

describe "Kotlin source gate regressions" do
  it "keeps Route extensions with whitespace around the receiver separator" do
    Analyzer::Kotlin::KotlinEngine.ktor_source_roles("fun Route . api() { get(\"/live\") {} }")[1].should be_true
  end

  it "keeps fully qualified Ktor resource annotations" do
    Analyzer::Kotlin::KotlinEngine.ktor_source_roles("@io.ktor.resources.Resource(\"/users\") data class Users(val id: String)")[0].should be_true
  end

  it "rejects route marker lookalikes without constructing Kotlin trees" do
    Analyzer::Kotlin::KotlinEngine.ktor_source_roles("val rerouting = true\nfun OtherRoute.api() {}")[1].should be_false
  end
end

describe "Kotlin Java constant import aliases" do
  it "finds the declaring Java type behind a Kotlin import alias" do
    source = "import com.example.Paths as ApiPaths\nfun route() = ApiPaths.ROOT + com.other.ApiPaths.OTHER"
    Analyzer::Kotlin::KotlinEngine.referenced_java_type_names(source).should eq(Set{"Paths", "ApiPaths"})
  end

  it "sees a Java constant inside a Kotlin template while ignoring surrounding prose" do
    source = %(import api.Paths as P\nval route = """Demo.TEXT ${P.BASE}/x""")
    Analyzer::Kotlin::KotlinEngine.referenced_java_type_names(source).should eq(Set{"Paths", "P"})
  end

  it "does not use commented Java type aliases" do
    source = "// import com.example.Paths as ApiPaths\nfun route() = ApiPaths.ROOT"
    Analyzer::Kotlin::KotlinEngine.referenced_java_type_names(source).should eq(Set{"ApiPaths"})
  end
end

describe "Kotlin Routing receiver source gates" do
  it "keeps the Routing receiver supported by the Ktor extractor" do
    Analyzer::Kotlin::KotlinEngine.ktor_source_roles("fun Routing . api() { get(\"/live\") {} }")[1].should be_true
  end
end

describe "http4k source selection" do
  it "skips model files and examples without executable registrations" do
    source = %(import org.http4k.core.Request\nclass Model(val r: Request)\n// routes("/x" bind GET to h))
    Analyzer::Kotlin::KotlinEngine.http4k_source_roles(source).should eq({false, false})
    Analyzer::Kotlin::KotlinEngine.http4k_source_roles("import org.http4k.core.Request\nclass Model").should eq({false, false})
  end

  it "keeps bare route arguments and contracts with no bind" do
    {"routes(GET to handler)", "contract { routes += api() }"}.each do |expr|
      source = "import org.http4k.core.*\nval app = #{expr}"
      Analyzer::Kotlin::KotlinEngine.http4k_source_roles(source).should eq({true, false})
    end
  end

  it "indexes contract helpers without an http4k marker" do
    source = %(fun item() = "/item" bindContract GET to handler)
    Analyzer::Kotlin::KotlinEngine.http4k_source_roles(source).should eq({false, true})
  end
end
