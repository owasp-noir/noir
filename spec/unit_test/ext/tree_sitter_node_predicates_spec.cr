require "spec"
require "../../../src/ext/tree_sitter/tree_sitter"

describe "Tree-sitter node predicates" do
  it "compares complete type names including embedded NUL bytes" do
    Noir::TreeSitter.parse_kotlin("val name = 1") do |root|
      Noir::TreeSitter.node_type?(root, "source_file").should be_true
      Noir::TreeSitter.node_type?(root, "source_file\0extra").should be_false
      Noir::TreeSitter.node_type?(root, "source").should be_false
      Noir::TreeSitter.node_type?(root, "").should be_false
    end
  end

  it "keeps the named-argument comment exclusion semantics" do
    Noir::TreeSitter.parse_kotlin("/* block */\n// line\nval name = 1") do |root|
      comments = [] of String
      Noir::TreeSitter.each_named_child(root) do |child|
        comments << Noir::TreeSitter.node_type(child) if Noir::TreeSitter.comment_node?(child)
      end
      comments.size.should eq(2)
      args = [] of String
      Noir::TreeSitter.each_named_arg(root) { |child| args << Noir::TreeSitter.node_type(child) }
      args.should eq(["property_declaration"])
    end
  end
end

describe "Tree-sitter named children" do
  it "keeps named comments in raw child reads and returns nil on leaves" do
    Noir::TreeSitter.parse_kotlin("// first\nval name = 1") do |root|
      comment = Noir::TreeSitter.first_named_child(root).not_nil!
      Noir::TreeSitter.comment_node?(comment).should be_true
      Noir::TreeSitter.first_named_child(comment).should be_nil
      argument = Noir::TreeSitter.first_named_arg(root).not_nil!
      Noir::TreeSitter.node_type(argument).should eq("property_declaration")
    end
  end

  it "returns nil for a parameter list containing only punctuation" do
    Noir::TreeSitter.parse_kotlin("fun ping() {}") do |root|
      declaration = Noir::TreeSitter.first_named_child(root).not_nil!
      parameters = nil
      Noir::TreeSitter.each_named_child(declaration) do |child|
        parameters = child if Noir::TreeSitter.node_type?(child, "function_value_parameters")
      end
      Noir::TreeSitter.first_named_child(parameters.not_nil!).should be_nil
    end
  end
end

describe "Kotlin node type cache" do
  it "matches native spellings including punctuation and recovery nodes" do
    Noir::TreeSitter.parse_kotlin("val sample = routes(\"/x\" bind GET to handler)\nval = )") do |root|
      pending = [root]
      seen = Set(String).new
      while node = pending.pop?
        name = Noir::TreeSitter.kotlin_node_type(node)
        name.should eq(Noir::TreeSitter.node_type(node))
        seen << name
        LibTreeSitter.ts_node_child_count(node).times do |i|
          pending << LibTreeSitter.ts_node_child(node, i.to_u32)
        end
      end
      seen.should contain("ERROR")
      seen.should contain("(")
    end
  end
end
