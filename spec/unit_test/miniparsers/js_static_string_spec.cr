require "spec"
require "../../../src/miniparsers/js_static_string"

private def static_js_string(expression : String)
  source = "const value = #{expression};"
  value = nil.as(String?)
  Noir::TreeSitter.parse_js_family(source, "literal.ts") do |root|
    Noir::TreeSitter.walk(root) do |node|
      next unless Noir::TreeSitter.node_type(node) == "variable_declarator"
      Noir::TreeSitter.field(node, "value").try { |expr| value = Noir::JSStaticString.value(expr, source) }
    end
  end
  value
end

describe Noir::JSStaticString do
  it "decodes complete AST literals through TypeScript wrappers" do
    static_js_string(%q(('/\u0061/한글' as const))).should eq("/a/한글")
    static_js_string(%q(`\${fixed}` satisfies string)).should eq("${fixed}")
    static_js_string(%q('')).should eq("")
  end

  it "does not turn template fragments or non-string expressions into constants" do
    static_js_string(%q(`/users/${id}`)).should be_nil
    static_js_string(%q('/prefix' + variable)).should be_nil
    static_js_string(%q(identifier)).should be_nil
  end
end
