require "spec"
require "../../../src/miniparsers/groovy_source_index"

describe Noir::GroovySourceIndex do
  it "binds multiline calls and closures to their owner" do
    index = Noir::GroovySourceIndex.new(<<-SOURCE)
      group "/v1", { // }
        "/상품"(controller: build("a,b"), method: 'POST') {
          x = /[{}]/
        }
      }
      "/outside"(action: 'index')
      SOURCE
    group, call, nested, sibling = index.statements
    call.scope.should eq group.block
    nested.scope.should eq call.block
    sibling.scope.should be_nil
    index.arguments(call.start + 5).should eq [%q(controller: build("a,b")), "method: 'POST'"]
    sibling.row.should eq 6
  end

  it "retains separate argument lists on one builder chain" do
    index = Noir::GroovySourceIndex.new(<<-SOURCE)
      builder()
        .addCommand('add', command)
        .addCommand('remove', new Remove(config(1, 2)))
      SOURCE
    index.statements.size.should eq 1
    calls = index.statements.first.code.scan(/\.addCommand\(/)
    calls.map { |call| index.arguments(call.end(0) - 1) }.should eq [
      ["'add'", "command"],
      ["'remove'", "new Remove(config(1, 2))"],
    ]
  end

  it "keeps option declarations on one line separate" do
    index = Noir::GroovySourceIndex.new("cli.a('a;b'); cli.b(\n longOpt: 'book')")
    index.statements.map(&.row).should eq [1, 1]
  end
end
