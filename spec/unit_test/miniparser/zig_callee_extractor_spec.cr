require "spec"
require "../../../src/miniparsers/zig_callee_extractor"

describe Noir::ZigCalleeExtractor do
  it "extracts receiver-chain and bare callees, skipping keywords and builtins" do
    body = <<-ZIG
        const user = try userStore.find(id);
        if (user == null) return error.NotFound;
        try res.json(user, .{});
        log("done");
        const t = @import("std");
      ZIG

    callees = Noir::ZigCalleeExtractor.callees_for_body(body, "main.zig", 10)
    names = callees.map { |name, _, _| name }
    names.should contain("userStore.find")
    names.should contain("res.json")
    names.should contain("log")
    # `if`, `return`, `try`, the `@import` builtin and `error.NotFound` (no call
    # paren) must not surface as callees.
    names.should_not contain("if")
    names.should_not contain("return")
    names.should_not contain("@import")
  end

  it "drops calls inside comments and string literals" do
    body = <<-ZIG
        realCall();
        // commentedCall();
        const s = "stringCall()";
        const doc =
            \\\\ multilineCall()
        ;
      ZIG

    names = Noir::ZigCalleeExtractor.callees_for_body(body, "main.zig", 1).map { |n, _, _| n }
    names.should contain("realCall")
    names.should_not contain("commentedCall")
    names.should_not contain("stringCall")
    names.should_not contain("multilineCall")
  end

  it "filters std.* noise roots" do
    body = <<-ZIG
        std.debug.print("x", .{});
        businessLogic();
      ZIG

    names = Noir::ZigCalleeExtractor.callees_for_body(body, "main.zig", 1).map { |n, _, _| n }
    names.should contain("businessLogic")
    names.should_not contain("std.debug.print")
  end

  it "indexes function bodies by name with correct start lines" do
    source = <<-ZIG
      const std = @import("std");

      pub fn handler(req: *Request) !void {
          try doWork();
      }

      fn helper() void {}
      ZIG

    bodies = Noir::ZigCalleeExtractor.function_bodies(source, "main.zig")
    bodies.has_key?("handler").should be_true
    bodies.has_key?("helper").should be_true
    bodies["handler"][:body].should contain("doWork")
    bodies["handler"][:start_line].should eq(3)
  end

  it "keeps declaration and body lines separate for multiline signatures" do
    source = "\nfn handler(\n    req: u8,\n) void {\n    doWork();\n}"

    info = Noir::ZigCalleeExtractor.function_table(source, "main.zig").first
    info[:declaration_line].should eq(2)
    info[:start_line].should eq(4)
  end

  it "indexes functions declared with quoted identifiers" do
    source = "fn @\"error\"() void {\n    handleError();\n}"

    bodies = Noir::ZigCalleeExtractor.function_bodies(source, "main.zig")
    bodies.has_key?("@\"error\"").should be_true
    bodies["@\"error\""][:body].should contain("handleError")
  end

  it "maps character offsets to lines using newline indexes" do
    source = "한글\nbeta\n"
    starts = Noir::ZigCalleeExtractor.line_starts(source.chars)

    starts.should eq([0, 3, 8])
    [0, 2, 3, 7, 8, 99].map { |offset| Noir::ZigCalleeExtractor.line_at(starts, offset) }
      .should eq([1, 1, 2, 2, 3, 3])
    Noir::ZigCalleeExtractor.line_at(starts, -1).should eq(1)
    Noir::ZigCalleeExtractor.line_at(source, 3).should eq(2)
  end

  it "preserves callee line attribution after multi-byte text" do
    callees = Noir::ZigCalleeExtractor.callees_for_body("const label = \"한글\";\n    doWork();", "main.zig", 12)
    callees.should eq([{"doWork", "main.zig", 13}])
  end

  it "preserves string contents in strip_comments but blanks comments" do
    source = "const p = \"/api/users\"; // route\n"
    stripped = Noir::ZigCalleeExtractor.strip_comments(source)
    stripped.should contain("/api/users")
    stripped.should_not contain("route")
  end

  it "checks test-block ranges without scanning every range" do
    source = <<-ZIG
      test "one" {
        runOne();
      }
      test "two" {
        runTwo();
      }
      ZIG

    ranges = Noir::ZigCalleeExtractor.test_block_ranges(source)
    ranges.size.should eq(2)
    first = ranges.first
    Noir::ZigCalleeExtractor.in_test_block?(first.start + 1, ranges).should be_true
    Noir::ZigCalleeExtractor.in_test_block?(first.stop, ranges).should be_false
    Noir::ZigCalleeExtractor.in_test_block?(0, [] of Noir::ZigCalleeExtractor::TestBlockRange).should be_false

    nested = [
      Noir::ZigCalleeExtractor::TestBlockRange.new(1, 40, 40),
      Noir::ZigCalleeExtractor::TestBlockRange.new(10, 20, 40),
    ]
    Noir::ZigCalleeExtractor.in_test_block?(30, nested).should be_true
  end

  it "indexes many test blocks in a single brace pass" do
    source = String.build do |io|
      200.times do |index|
        io << "test \"case#{index}\" { run(); }\n"
      end
    end

    ranges = Noir::ZigCalleeExtractor.test_block_ranges(source)
    ranges.size.should eq(200)
    ranges.all? { |range| Noir::ZigCalleeExtractor.in_test_block?(range.start + 1, ranges) }.should be_true
  end

  it "skips anonymous struct return types when locating the body brace" do
    source = <<-ZIG
      fn make() struct { x: u32 } {
          return build();
      }
      ZIG

    bodies = Noir::ZigCalleeExtractor.function_bodies(source, "main.zig")
    bodies.has_key?("make").should be_true
    bodies["make"][:body].should contain("build")
    bodies["make"][:body].should_not contain("x: u32")
  end

  it "skips backing types and initializers in return types" do
    [
      "enum(u8) { red, green }",
      "packed struct(u32) { value: u32 }",
      "error{Invalid}!union(enum(u16)) { ok: u32, empty }",
      "union // tag\n (Tag) { a: u32, b: u8 }",
      "Result(.{ .options = .{ .enabled = true } })",
      "[size(.{ .count = 1 })]u8",
      "callconv(.{ .x86_64_sysv = .{} }) void",
      "*const fn (struct { value: u32 }) void",
      "Tinystruct",
    ].each do |signature|
      source = "fn make() #{signature} { return build(); }"
      info = Noir::ZigCalleeExtractor.function_table(source, "main.zig").first
      info[:body].should eq " return build(); "
      info[:open].should eq source.index!("{ return")
    end
  end

  it "does not index prototypes or cross the end of an incomplete container" do
    source = <<-ZIG
      extern fn other() enum(u8) { ready, done };
      const Local = struct {
          fn incomplete() void
      };
      fn real() void {}
      ZIG
    Noir::ZigCalleeExtractor.function_table(source, "main.zig").map(&.[:name]).should eq ["real"]
  end

  it "keeps quoted names distinct from builtins and bare keywords" do
    source = <<-ZIG
      fn @"write-item"() void {
          _ = @intCast(1);
          @"intCast"();
          @"error".@"404"();
          writer
              . @"write-item"();
          return .init();
      }
      ZIG
    body = Noir::ZigCalleeExtractor.function_bodies(source, "main.zig")["@\"write-item\""]
    Noir::ZigCalleeExtractor.callees_for_body(body[:body], "main.zig", body[:start_line]).should eq [
      {"@\"intCast\"", "main.zig", 3},
      {"@\"error\".@\"404\"", "main.zig", 4},
      {"writer.@\"write-item\"", "main.zig", 5},
    ]
  end

  it "attributes direct calls to their own function and preserves first-use lines" do
    source = <<-ZIG
      fn outer() void {
          const Local = struct {
              extern fn read() Result(u8);
              fn inner() void { shared(); hidden(); }
          };
          Local.inner();
          shared();
          shared();
      }
      ZIG
    bodies = Noir::ZigCalleeExtractor.function_bodies(source, "main.zig")
    outer = bodies["outer"]
    inner = bodies["inner"]
    Noir::ZigCalleeExtractor.callees_for_body(outer[:body], "main.zig", outer[:start_line]).should eq [
      {"Local.inner", "main.zig", 6},
      {"shared", "main.zig", 7},
    ]
    Noir::ZigCalleeExtractor.callees_for_body(inner[:body], "main.zig", inner[:start_line]).map(&.[0]).should eq ["shared", "hidden"]
  end

  it "keeps calls in local tests out of the enclosing function" do
    body = <<-ZIG
      beginWork();
      const Local = struct {
          test "한글 }" { if (ok()) { shared(); } }
          test @"test" { hidden(); }
          test { check(); }
          fn @"test"() void { separate(); }
      };
      shared();
      Local.@"test"();
      ZIG
    Noir::ZigCalleeExtractor.callees_for_body(body, "app.zig", 10).should eq [
      {"beginWork", "app.zig", 10},
      {"shared", "app.zig", 17},
      {"Local.@\"test\"", "app.zig", 18},
    ]
  end

  it "skips a local test even when there are no local functions" do
    body = "const Local = struct { test { skip(); } };\r\ncontest();"
    Noir::ZigCalleeExtractor.callees_for_body(body, "app.zig", 1).should eq [{"contest", "app.zig", 2}]
  end

  it "counts CRLF across filtered calls, duplicates and multiline access" do
    source = "go();\r\nstd.debug.print(\"한글\", .{});\r\ngo();\r\nqueue\r\n . push();\r\nendTask();"
    Noir::ZigCalleeExtractor.callees_for_body(source, "app.zig", 10).should eq [
      {"go", "app.zig", 10},
      {"queue.push", "app.zig", 13},
      {"endTask", "app.zig", 15},
    ]
  end
end
