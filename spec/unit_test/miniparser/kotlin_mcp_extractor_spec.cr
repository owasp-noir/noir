require "../../spec_helper"
require "../../../src/miniparsers/kotlin_mcp_extractor"

describe Noir::KotlinMcpExtractor do
  it "skips SDK package examples in comments and strings" do
    Noir::KotlinMcpExtractor.potential_source?("// import #{Noir::KotlinMcpExtractor::SDK}.server.Server").should be_false
    Noir::KotlinMcpExtractor.potential_source?("val docs = \"import #{Noir::KotlinMcpExtractor::SDK}.server.Server\"").should be_false
  end

  it "keeps files importing the Kotlin MCP SDK" do
    Noir::KotlinMcpExtractor.potential_source?("import #{Noir::KotlinMcpExtractor::SDK}.server.*").should be_true
  end
end
