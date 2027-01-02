require "spec"
require "../../../src/miniparsers/js_lexical_source"

private def lexical(code : String)
  Noir::JSLexicalSource.new("routes.ts", code)
end

private def at(source : Noir::JSLexicalSource, text : String) : Int32
  source.code.byte_index(text) || raise "no #{text}"
end

private def spans(source : Noir::JSLexicalSource, open : Int32) : Array(String)
  source.items(open).map { |from, to| source.code.byte_slice(from, to - from) }
end

describe Noir::JSLexicalSource do
  it "splits a bracket at its own commas" do
    spans(lexical("f([1, 2], 'é,)', { a: 1, b },)"), 1).should eq(["[1, 2]", "'é,)'", "{ a: 1, b }"])
  end

  it "finds the value behind a type, however nested" do
    source = lexical(<<-TS)
      const a: { path: string; kids?: { path: string }[] }[] = [1]
      const b: Array<{ x: () => void }> = 'two'
      const c
      const d = 4
      let e: number
      const f = (x) => x
      TS
    {"a" => "[1]", "b" => "'two'", "c" => nil, "d" => "4", "e" => nil}.each do |name, value|
      found = source.declaration(name, -1) || raise name
      from = source.initializer(found.at + 1)
      (from && source.code.byte_slice(from).lines.first).should eq(value)
    end
  end

  it "ends a statement only where nothing can continue it" do
    ends = ->(tail : String) { Noir::JSLexicalSource::STATEMENT_END.matches_at_byte_index?("]#{tail}", 1) }
    ["", ";", " as const;", " satisfies Routes\nexport", "\n\nconst b"].each { |tail| ends.call(tail).should be_true }
    [".map(f)", "\n\n  .map(f)", "\n[0]", " || b", ", c", " as Routes\n  .map(f)"].each { |tail| ends.call(tail).should be_false }
  end

  it "takes the innermost declaration in sight" do
    source = lexical("const a = 1; function f() { const a = 2; use(a) } function g() { use2(a) }")
    source.declaration("a", at(source, "use(")).try(&.at).should eq(at(source, "a = 2"))
    source.declaration("a", at(source, "use2(")).try(&.at).should eq(at(source, "a = 1"))
    source.declaration("missing", 0).should be_nil
  end

  it "lists the mentions of a name outside the blocks that declare it anew" do
    source = lexical("const a = 1; function f() { let a = 2; a++ } b('a', `${a}`, $a)")
    source.mentions("a", {-1, source.code.bytesize}).map(&.[0]).should eq([at(source, "a = 1"), at(source, "a}`")])
  end

  it "finds the bracket around an offset" do
    source = lexical("m({ k: [x] })")
    source.enclosing(at(source, "x"))[0].should eq(at(source, "[x"))
    source.enclosing(at(source, "x"), '{')[0].should eq(at(source, "{ k"))
    source.enclosing(0).should eq({-1, source.code.bytesize})
  end
end
