require "spec"
require "../../../src/miniparsers/grape_route_extractor"

private def view(source : String) : {Noir::RubySourceIndex, Noir::RubyConstantTable::View}
  index = Noir::RubySourceIndex.parse(source)
  constants = Noir::RubyConstantTable.new.tap(&.add("a.rb", source, index))
  {index, constants.view("a.rb", index.scopes)}
end

private def routes(body : String) : Array(String)
  index, constants = view("class Service < Grape::API\n#{body}\nend")
  Noir::GrapeRouteExtractor.extract(index, constants).flat_map do |entry|
    place = entry.place
    parts = place && place.constant ? place.parts : entry.prefixes
    entry.paths.map { |path| (parts + [path]).reject(&.empty?).join("/") }
  end
end

describe "Noir::GrapeRouteExtractor constants" do
  source = <<-'RUBY'
    P = '/api'
    VER = 'v1'
    V = %w[v1 v2]
    class Service < Grape::API
      prefix P
      version VER
      mount Other => P + '/other'
      namespace(res) { get(V) { 1 } }
      V.each { |v| get("#{v}/#{P}") { 1 } }
    end
    mount Service, at: Gone::PATH
    mount Plain => '/plain'
    RUBY

  it "reads settings, mounts, lists and loops through the table" do
    index, constants = view(source)
    mounts, entries = Noir::GrapeRouteExtractor.extract(index, constants).partition { |entry| !entry.target.empty? }
    mounts.map(&.target).should eq(%w[Other Service Plain])
    mounts.map(&.place.try(&.parts.join('/'))).should eq(["api/other/api/v1", "{PATH}", "plain"])
    entries.map(&.place.try(&.parts)).should eq([["api", "v1", "{res}"], ["api", "v1"], ["api", "v1"]])
    entries.map(&.paths).should eq([["v1", "v2"], ["v1//api"], ["v2//api"]])
    names = index.calls.flat_map { |call| Noir::GrapeRouteExtractor.constant_names(call, index.calls) }
    names.to_set.should eq(Set{"P", "VER", "V", "Gone::", "PATH"})
  end

  it "leaves constants out without a table" do
    index, _ = view(source)
    entry = Noir::GrapeRouteExtractor.extract(index).find!(&.target.empty?)
    entry.prefixes.should eq(["", "", "{res}"])
    entry.place.should be_nil
  end

  it "keeps a constant setting to its block" do
    routes("A = 'a'; B = 'b'\nversion A do\nget(:x) { 1 }\nversion(B) { get(:y) { 1 } }\nget(:z) { 1 }\nend\nget(:out) { 1 }")
      .should eq(%w[a/x b/y a/z out])
    routes("A = 'a'; B = 'b'\nget(:early) { 1 }\nversion A\nget(:x) { 1 }\nversion B\nget(:y) { 1 }").should eq(%w[early a/x b/y])
    routes("P = 'p'\nnamespace(:in) { prefix P; get(:x) { 1 } }\nget(:out) { 1 }").should eq(%w[p/in/x out])
    routes("A = 'a'\nversion 'l'\nversion(A) { get(:x) { 1 } }\nget(:out) { 1 }").should eq(%w[a/x l/out])
  end

  it "applies the innermost prefix and version, then every namespace" do
    place = Noir::GrapeRouteExtractor::Place
    outer = place.new("api", "v1", mount: "/m", spaces: %w[a])
    (outer + place.new(version: "v2", constant: true, mount: "/n", spaces: %w[b/c])).parts.should eq(%w[m n api v2 a b c])
    index, constants = view("class A < Grape::API\nP = 'p'\nprefix :early\nget(:x) { 1 }\nprefix P\nend")
    set = Noir::GrapeRouteExtractor.settings_at("A", nil, index.calls, constants)
    set.should eq(place.new("p", nil, true))
  end

  it "adds no version when its strategy may not be the path" do
    routes("V = 'v'; O = { using: :header }\nversion V, **O\nget(:x) { 1 }").should eq(["x"])
    routes("V = 'v'; S = :header\nversion V, using: S\nget(:x) { 1 }").should eq(["x"])
    routes("V = 'v'\nversion V, using: :header\nget(V) { 1 }").should eq(["v"])
  end

  it "does not follow a loop variable that is shadowed or changed" do
    routes("%w[c d].each { |x| [1, 2].each { |x| put(x) { 1 } } }").uniq.should eq(["{x}"])
    routes("S = %w[a b]\nS.each do |x|\nx = \"pre-\#{x}\"\nget(x) { 1 }\nnamespace(x) { get(:n) { 1 } }\nend").should eq(["{x}", "{x}/n"])
    routes("S = %w[a b]\nS.each { |x| [1, 2].each { |x| get(x) { 1 } } }").should eq(["{x}"])
    routes("S = %w[a b]\nS.each { |x| x << '-more'; get(\"\#{x}/t\") { 1 } }").should eq(["{x}/t"])
    routes("S = %w[a b]\nS.each { |x| get(x) { 1 } }\n%w[c].each { |y| get(y) { 1 } }").should eq(["a", "b", "{y}"])
  end

  it "does not read a conditional setting as always set" do
    routes("P = 'p'\nprefix P if ENV['X']\nget(:x) { 1 }").should eq(["x"])
    routes("P = 'p'\nunless ENV['X'].nil?\nprefix P\nend\nget(:x) { 1 }").should eq(["x"])
    routes("A = 'a'; B = 'b'\nif ENV['X']\nprefix A\nelse\nprefix B\nend\nget(:x) { 1 }").should eq(["x"])
    routes("P = 'p'; V = 'v2'\nversion 'v1'\nprefix P if ENV['X']\nversion V if ENV['X']\nget(:x) { 1 }").should eq(["v1/x"])
    routes("P = 'p'\nENV['X'] && prefix(P)\nget(:x) { 1 }").should eq(["x"])
  end

  it "keeps a placeholder for an expression it cannot evaluate" do
    head = "A = 'a'; B = 'b'\n"
    routes("#{head}namespace(ENV['N'] ? A : B) { get(:x) { 1 } }").should eq(["{ENV}/x"])
    routes("#{head}namespace(ENV['N'] || A) { get(:x) { 1 } }").should eq(["{ENV}/x"])
    routes("#{head}post('%s/fmt' % A) { 1 }").should eq(["{A}"])
    routes("#{head}namespace(:l) { get(ENV['N'] || A) { 1 } }").should eq(["l/{ENV}"])
    routes("#{head}namespace(A) { get(name) { 1 } }").should eq(["a/{name}"])
  end

  it "reads the first version of a constant list" do
    routes("V = %w[v1 v2].freeze\nversion V, using: :path\nget(:x) { 1 }").should eq(["v1/x"])
  end
end
