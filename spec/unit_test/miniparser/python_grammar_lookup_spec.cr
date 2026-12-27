require "spec"
require "../../../src/miniparsers/python_source_index"

describe "Python grammar lookups" do
  it "agrees with ordinary node types for valid and recovered syntax" do
    sources = [
      "def read(req):\n    return [x for x in req.args if x]",
      "from app import client as main\n@main.get('/v1')\nasync def method(): pass",
      "if :\n    broken(\n    return ???",
    ]
    seen = Set(String).new
    sources.each do |source|
      Noir::TreeSitter.parse_python(source) do |root|
        Noir::TreeSitter.walk(root) do |node|
          kind = Noir::TreeSitter.node_type(node)
          Noir::TreeSitter.python_node_type(node).should eq(kind)
          seen << kind
        end
      end
    end
    seen.should contain("ERROR")
    seen.should contain("list_comprehension")
  end

  it "resolves both present and missing fields against the active Python grammar" do
    source = "target = request.args"
    Noir::TreeSitter.parse_python(source) do |root|
      Noir::TreeSitter.walk(root) do |node|
        %w[attribute object function arguments left right value body parameters missing].each do |name|
          id = Noir::TreeSitter.field_id(LibTreeSitter.tree_sitter_python, name)
          Noir::TreeSitter.field(node, id).try(&.id).should eq(Noir::TreeSitter.field(node, name).try(&.id))
        end
      end
    end
  end
end
