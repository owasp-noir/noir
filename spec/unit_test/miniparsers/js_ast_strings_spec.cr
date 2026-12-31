require "spec"
require "../../../src/miniparsers/js_ts_ast_helpers"

private struct JavascriptAstStringProbe
  include Noir::JSTSAstHelpers

  def value(node : LibTreeSitter::TSNode, source : String)
    decode_string(node, source)
  end
end

private def helper_js_string(expression : String)
  source = "const value = #{expression};"
  value = ""
  Noir::TreeSitter.parse_js_family(source, "literal.ts") do |root|
    Noir::TreeSitter.walk(root) do |node|
      next unless Noir::TreeSitter.node_type(node) == "variable_declarator"
      Noir::TreeSitter.field(node, "value").try { |expr| value = JavascriptAstStringProbe.new.value(expr, source) }
    end
  end
  value
end

describe "JavaScript AST string helpers" do
  it "decodes static routes while preserving dynamic route placeholders" do
    helper_js_string(%q('/\uD83D\uDE80')).should eq("/🚀")
    helper_js_string(%q(`/\x61pi`)).should eq("/api")
    helper_js_string(%q(`/users/${id}`)).should eq("/users/{id}")
    helper_js_string(%q(`\${fixed}`)).should eq("${fixed}")
  end
end
