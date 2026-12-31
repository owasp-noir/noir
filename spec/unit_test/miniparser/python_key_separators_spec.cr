require "spec"
require "../../../src/miniparsers/python_request_fields"

private alias SeparatorKeys = Noir::PythonRequestKeys

private def separator_key(text : String, values = {} of String => String)
  SeparatorKeys.resolve(text, SeparatorKeys::Lookup.new { |name| values[name]? })
end

describe "Python key separator expressions" do
  {
    "SEP.join(['page', 'size'])"              => "page_size",
    "('-' + '_').join(('page', 'size'))"      => "page-_size",
    "f'{SEP}'.join(['page', 'size'])"         => "page_size",
    "'-'.join((['page', 'size']))"            => "page-size",
    "'-'.join(['page', # note\n 'size'])"     => "page-size",
    "'-'.join(())"                            => "",
    "SEP.join([FIRST, LAST])"                 => "page_size",
    "'-'.join(['_'.join(['a', 'b']), 'end'])" => "a_b-end",
  }.each do |source, expected|
    it "resolves the separator expression #{source}" do
      separator_key(source, {"SEP" => "_", "FIRST" => "page", "LAST" => "size"}).should eq(expected)
    end
  end

  [
    "unknown.join(['page', 'size'])",
    "b'-'.join(['page', 'size'])",
    "'-'.join(iterable=['page', 'size'])",
    "'-'.join(['page', *rest])",
  ].each do |source|
    it "leaves the uncertain join #{source} unresolved" do
      separator_key(source).should be_nil
    end
  end

  it "bounds a separator resolved from a symbol" do
    separator_key("SEP.join(['a', 'b'])", {"SEP" => "x" * (SeparatorKeys::MAX_SIZE + 1)}).should be_nil
  end

  it "bounds the combined join before allocation" do
    separator_key("SEP.join(['a', 'b', 'c'])", {"SEP" => "x" * 3000}).should be_nil
  end
end
