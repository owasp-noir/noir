require "../../spec_helper"
require "../../../src/miniparsers/zig_source_index"

describe Noir::ZigSourceIndex do
  it "orders enclosing scopes and keeps sibling functions separate" do
    source = <<-ZIG
      fn a() void {
        const label = "한 }";
        if (enabled) { work(); }
      }
      fn b() void { other(); }
      ZIG
    syntax = Noir::ZigSourceIndex.new(source)
    functions = syntax.functions("app.zig")
    scopes = [] of Int32
    syntax.each_scope(source.index!("work")) { |i| scopes << i }
    scopes[1..].should eq [functions[0][:open], -1]
    syntax.scope_at(source.index!("other")).should eq functions[1][:open]
  end

  it "reads direct fields past nested literals, comments and function types" do
    syntax = Noir::ZigSourceIndex.new("{ first: T = .{ .nested = 1 }, // }\n second: fn (u8, u8) void, }")
    syntax.field_names(0).should eq ["first", "second"]
  end

  it "keeps masks aligned across escaped quotes, comments, chars and incomplete lines" do
    source = <<-ZIG
      const name = "한글 \\" // }"; const c = '}'; // }
      const unfinished = "missing
      fn next() void { run(); }

      ZIG
    syntax = Noir::ZigSourceIndex.new(source)
    syntax.text.should eq Noir::ZigCalleeExtractor.strip_comments(source)
    syntax.code.should eq Noir::ZigCalleeExtractor.strip_non_code(source)
    syntax.text.should contain("한글")
    syntax.code.should_not contain("한글")
    syntax.code.size.should eq source.size
    syntax.text.size.should eq source.size
    fn = syntax.functions("sample.zig").first
    fn[:declaration_line].should eq 3
    fn[:declaration].should eq source.index!("fn next")
    fn[:body].should eq " run(); "
  end

  it "skips tests named for declarations without hiding sibling code" do
    source = <<-ZIG
      test main { fake(); }
      test @"error" { fake(); }
      test "braces } {" { if (true) { fake(); } }
      fn main() void { real(); }
      ZIG
    syntax = Noir::ZigSourceIndex.new(source)
    syntax.tests.size.should eq 3
    names = [] of String
    syntax.each_runtime_match(/(fake|real)\(/) { |m| names << m[1] }
    names.should eq ["real"]
  end

  it "recognizes quoted fields after declarations and skips nested defaults" do
    syntax = Noir::ZigSourceIndex.new(%q({ pub const names = .{}; @"dry-run": bool, @"test": T = .{.inner = 0}, }))
    syntax.field_names(0).should eq ["dry-run", "test"]
  end

  it "matches standalone function boundaries when reusing delimiter pairs" do
    source = <<-ZIG
      // 설명
      test @"check-me" { fake(); }
      extern fn proto() union(enum) { ok, err };
      fn @"load-data"() Result(.{ .name = "}" }) {
          return build();
      }
      fn status() enum(u8) { ready, done } { return .ready; }
      ZIG
    syntax = Noir::ZigSourceIndex.new(source)
    syntax.in_test?(source.index!("fake")).should be_true
    functions = syntax.functions("app.zig")
    functions.should eq Noir::ZigCalleeExtractor.function_table(source, "app.zig")
    functions.map(&.[:name]).should eq ["@\"load-data\"", "status"]
    functions.first[:body].strip.should eq "return build();"
    functions.last[:body].strip.should eq "return .ready;"
  end
end
