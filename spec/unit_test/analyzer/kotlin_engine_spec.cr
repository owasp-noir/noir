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
end
