require "spec"
require "../../../src/miniparsers/python_request_fields"

private alias HelperKeys = Noir::PythonRequestKeys

private def helper_key(text : String, values = {} of String => String)
  HelperKeys.resolve(text, HelperKeys::Lookup.new { |name| values[name]? })
end

describe "Python key helper validation" do
  it "resolves a helper qualified by more than one namespace" do
    fn = HelperKeys.helper("def named(part): return part + '_key'", {} of String => String)
    functions = HelperKeys::Functions.new { |name| fn if name == "pkg.keys.named" }
    HelperKeys.resolve("pkg.keys.named('page')", HelperKeys::Lookup.new { |_| nil }, functions).should eq("page_key")
    functions = HelperKeys::Functions.new { |name| fn if name == "pkg.keys.join" }
    HelperKeys.resolve("pkg.keys.join('page')", HelperKeys::Lookup.new { |_| nil }, functions).should eq("page_key")
  end

  it "binds reordered keyword arguments by name" do
    fn = HelperKeys.helper("def named(first, last): return first + '_' + last", {} of String => String)
    HelperKeys.resolve("named(last='size', first='page')", HelperKeys::Lookup.new { |_| nil }, HelperKeys::Functions.new { |_| fn }).should eq("page_size")
  end

  it "rejects duplicate helper parameters" do
    HelperKeys.helper("def named(part, part): return part", {} of String => String).should be_nil
  end

  it "rejects positional arguments after keywords" do
    fn = HelperKeys.helper("def named(first, last): return first + last", {} of String => String)
    HelperKeys.resolve("named(first='page', 'size')", HelperKeys::Lookup.new { |_| nil }, HelperKeys::Functions.new { |_| fn }).should be_nil
  end

  it "rejects duplicate call keywords" do
    fn = HelperKeys.helper("def named(first, last): return first + last", {} of String => String)
    HelperKeys.resolve("named(first='page', first='size')", HelperKeys::Lookup.new { |_| nil }, HelperKeys::Functions.new { |_| fn }).should be_nil
  end

  it "keeps variadic helpers opaque" do
    HelperKeys.helper("def named(*parts): return 'page'", {} of String => String).should be_nil
    HelperKeys.helper("def named(**parts): return 'page'", {} of String => String).should be_nil
  end

  it "does not borrow an attribute from a shadowed helper global" do
    fn = HelperKeys.helper("def named(config): return config.NAME", {"config.NAME" => "wrong"})
    HelperKeys.resolve("named('page')", HelperKeys::Lookup.new { |_| nil }, HelperKeys::Functions.new { |_| fn }).should be_nil
  end

  it "keeps descriptor namespaces opaque" do
    HelperKeys.namespace(%q(type('K', (), {'__getattribute__': 'wrong'}))).should be_nil
  end

  it "resolves a selected literal argument before forwarding" do
    fn = HelperKeys.helper("def named(part): return part + '_key'", {} of String => String)
    HelperKeys.resolve("named(('old', 'page')[1])", HelperKeys::Lookup.new { |_| nil }, HelperKeys::Functions.new { |_| fn }).should eq("page_key")
  end

  it "does not call a helper hidden by a local value" do
    fn = HelperKeys.helper("def named(): return 'wrong'", {} of String => String)
    Noir::PythonRequestFields.extract(Noir::PythonSourceIndex.parse("named = other; request.args[named()]"), "request", {"args" => "query"},
      key_functions: HelperKeys::Functions.new { |_| fn }).should be_empty
  end

  it "does not recursively invoke nested helpers" do
    fn = HelperKeys.helper("def named(part): return part", {} of String => String)
    HelperKeys.resolve("named(named('page'))", HelperKeys::Lookup.new { |_| nil }, HelperKeys::Functions.new { |_| fn }).should be_nil
  end

  it "does not execute a recursive helper return" do
    fn = HelperKeys.helper("def named(): return named()", {} of String => String)
    HelperKeys.resolve("named()", HelperKeys::Lookup.new { |_| nil }, HelperKeys::Functions.new { |_| fn }).should be_nil
  end
end
