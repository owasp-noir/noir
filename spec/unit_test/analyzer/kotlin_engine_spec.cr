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
end
