require "../../spec_helper"
require "../../../src/analyzer/engines/javascript_engine"

private class JavascriptStaticStringProbe < Analyzer::Javascript::JavascriptEngine
  def value(node : LibTreeSitter::TSNode, source : String)
    decode_string(node, source)
  end
end

describe "JavaScript engine static strings" do
  it "decodes escaped paths and retains escaped interpolation as literal text" do
    probe = JavascriptStaticStringProbe.new(create_test_options)
    source = %q(const paths = ['/\x61pi/\uD83D\uDE80', `/\${fixed}`, `/dynamic/${id}`];)
    values = [] of String?
    Noir::TreeSitter.parse_js_family(source, "routes.ts") do |root|
      Noir::TreeSitter.walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node).in?("string", "template_string")
        values << probe.value(node, source)
      end
    end
    values.should eq(["/api/🚀", "/${fixed}", nil])
  end
end
