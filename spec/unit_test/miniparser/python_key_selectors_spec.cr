require "spec"
require "../../../src/miniparsers/python_request_fields"

private alias SelectorKeys = Noir::PythonRequestKeys

private def selector_key(text : String, values = {} of String => String)
  SelectorKeys.resolve(text, SelectorKeys::Lookup.new { |name| values[name]? })
end

describe "Python key literal selectors" do
  {
    "'page'[0]"                            => "p",
    "'검색'[1]"                              => "색",
    "'page'[-1]"                           => "e",
    "('unused', 'page')[1]"                => "page",
    "['page', 'size'][0]"                  => "page",
    "{'key': 'page'}['key']"               => "page",
    "{'key': 'old', 'key': 'page'}['key']" => "page",
    "'page_size'[:4]"                      => "page",
    "'page_size'[-4:]"                     => "size",
    "'검색어'[:2]"                            => "검색",
  }.each do |source, expected|
    it "resolves the literal selector #{source}" do
      selector_key(source).should eq(expected)
    end
  end

  [
    "'page'[12]",
    "{'other': unknown, 'key': 'page'}['key']",
    "'page'[dynamic]",
    "values[0]",
    "'page'[1.0]",
    "'page'[True]",
  ].each do |source|
    it "rejects the unsupported selector #{source}" do
      selector_key(source).should be_nil
    end
  end

  it "keeps a tuple index distinct from a single index" do
    selector_key("'page'[0,]").should be_nil
    selector_key("['page'][0,]").should be_nil
  end

  it "clamps slice bounds and preserves an empty slice" do
    selector_key("'page'[-100:100]").should eq("page")
    selector_key("'page'[3:1]").should eq("")
    selector_key("'page'[999999999999999999:]").should be_nil
  end
end
