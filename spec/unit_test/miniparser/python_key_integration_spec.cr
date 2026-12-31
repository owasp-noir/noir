require "spec"
require "../../../src/miniparsers/python_request_fields"

describe "Python computed key integration" do
  it "resolves a module key built with a named separator" do
    index = Noir::PythonSourceIndex.parse("SEP = '_'\nKEY = SEP.join(['page', 'size'])")
    index.request_key_strings["KEY"].should eq("page_size")
  end

  it "tracks selected keys through the source index and request events" do
    index = Noir::PythonSourceIndex.parse("KEY = ('old', 'page')[1]\nrequest.args[KEY]\nrequest.args[{'name': 'limit'}['name']]")
    index.request_key_strings["KEY"].should eq("page")
    Noir::PythonRequestFields.extract(index, "request", {"args" => "query"})
      .should eq([{"page", "query"}, {"limit", "query"}])
  end

  it "keeps cached expressions local to their request bindings" do
    source = "KEY = 'outer'\ndef handler(KEY):\n    return request.args[KEY[0]]"
    index = Noir::PythonSourceIndex.parse(source)
    Noir::PythonRequestFields.extract(index, "request", {"args" => "query"}, constants: {"KEY" => "outer"}).should be_empty
    source = "KEY = 'first'; request.args[f'{KEY}']; KEY = 'second'; request.args[f'{KEY}']"
    Noir::PythonRequestFields.extract(source, "request", {"args" => "query"})
      .should eq([{"first", "query"}, {"second", "query"}])
  end

  it "rebuilds evicted plans without retaining evaluation results" do
    lookup = Noir::PythonRequestKeys::Lookup.new { |name| "page" if name == "KEY" }
    1000.times do |i|
      Noir::PythonRequestKeys.resolve("KEY + '_#{i}'", lookup).should eq("page_#{i}")
    end
    lookup = Noir::PythonRequestKeys::Lookup.new { |_| "new" }
    Noir::PythonRequestKeys.resolve("KEY + '_0'", lookup).should eq("new_0")
  end

  it "accepts a large flat expression within the input and output limits" do
    lookup = Noir::PythonRequestKeys::Lookup.new { |_| nil }
    expression = "'-'.join([#{Array.new(200, "'x'").join(',')}])"
    Noir::PythonRequestKeys.resolve(expression, lookup).should eq(Array.new(200, "x").join('-'))
    Noir::PythonRequestKeys.resolve("'normal' + '_key'", lookup).should eq("normal_key")
  end

  it "shares plans across workers without sharing their lookups" do
    channel = Channel(Bool).new
    16.times do |i|
      spawn do
        value = i.to_s
        lookup = Noir::PythonRequestKeys::Lookup.new { |_| value }
        channel.send(Noir::PythonRequestKeys.resolve("KEY + '_worker'", lookup) == "#{value}_worker")
      end
    end
    16.times { channel.receive.should be_true }
  end

  it "does not use a type namespace's empty attribute as a scalar key" do
    ["obj", "obj + ''", "obj[0]", "f'{obj}'"].each do |key|
      source = "obj = type('Keys', (), {'': 'wrong'}); request.args[#{key}]"
      Noir::PythonRequestFields.extract(source, "request", {"args" => "query"}).should be_empty
    end
  end

  it "hides global constants and helpers behind future local writes" do
    index = Noir::PythonSourceIndex.parse("def handler(request):\n    request.args[NAME]\n    NAME = dynamic")
    Noir::PythonRequestFields.extract(index, "request", {"args" => "query"}, constants: {"NAME" => "outer"}).should be_empty
    index = Noir::PythonSourceIndex.parse("def handler(request):\n    return request.args[named()]\n    named = dynamic")
    fn = Noir::PythonRequestKeys.helper("def named(): return 'wrong'", {} of String => String)
    Noir::PythonRequestFields.extract(index, "request", {"args" => "query"},
      key_functions: Noir::PythonRequestKeys::Functions.new { |_| fn }).should be_empty
  end
end
