require "spec"
require "../../../src/miniparsers/dart_source_index"

describe Noir::DartSourceIndex do
  it "joins mixed adjacent strings and rejects unfinished parts" do
    Noir::DartComments.leading_string(%q('/유저' r"/a" """b""", handler)).should eq("/유저/ab")
    Noir::DartComments.leading_string(%q('/a' 'unfinished)).should be_nil
    Noir::DartComments.leading_string("handler").should be_nil
  end

  it "retains cascade receivers across nested calls and comments" do
    index = Noir::DartSourceIndex.new(<<-DART)
      /* 가 */ final r = Router()
        ..get('/a', (q) => f(')..fake('))
        ..post('/b', h);
      other.get('/x', h);
      DART
    index.calls.map(&.name).should eq %w[Router get f post get]
    constructor, first, _, second, direct = index.calls
    constructor.assigned.should eq "r"
    first.target.should eq constructor.open
    second.target.should eq constructor.open
    direct.receiver.should eq "other"
    index.arguments(first).should eq ["'/a'", "(q) => f(')..fake(')"]
    index.offsets.line(second.start).should eq 3
  end

  it "distinguishes chained calls from the direct calls inside their closures" do
    index = Noir::DartSourceIndex.new("app.chain([auth]).group('/api', (r) { r.get('/v', f); });")
    chain, group, child = index.calls
    group.target.should eq chain.open
    group.receiver.should be_nil
    child.receiver.should eq "r"
    index.arguments(group).first.should eq "'/api'"
  end

  it "keeps named arguments, generic commas and nested literal colons separate" do
    index = Noir::DartSourceIndex.new("GetPage(page: () => view<Map<K,V>>({'a': 'x,y'}), name: '/a',)")
    index.named_arguments(index.calls.first).should eq({"page" => "() => view<Map<K,V>>({'a': 'x,y'})", "name" => "'/a'"})
  end

  it "bounds multiline conditions and sibling statements by scope" do
    index = Noir::DartSourceIndex.new("if (a\n && b) { x(';'); } y();")
    index.statements.map(&.depth).should eq [0, 1, 0]
    index.statements.map(&.line).should eq [1, 2, 2]
  end
end
