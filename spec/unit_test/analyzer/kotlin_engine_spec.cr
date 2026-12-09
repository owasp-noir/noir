require "../../spec_helper"
require "../../../src/analyzer/engines/kotlin_engine"

describe Analyzer::Kotlin::KotlinEngine do
  it "excludes Gradle test fixture sources" do
    Analyzer::Kotlin::KotlinEngine.test_path?("/src/testFixtures/kotlin/com/example/Routes.kt").should be_true
    Analyzer::Kotlin::KotlinEngine.test_path?("/testFixtures/kotlin/com/example/Routes.kt").should be_true
    Analyzer::Kotlin::KotlinEngine.test_path?("/src/main/kotlin/com/example/Routes.kt").should be_false
  end
end
