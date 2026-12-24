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
end
