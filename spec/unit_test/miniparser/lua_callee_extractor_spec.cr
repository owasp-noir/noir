require "spec"
require "../../../src/miniparsers/lua_callee_extractor"

describe Noir::LuaCalleeExtractor do
  it "extracts Lua receiver, method, bare, and command-style callees" do
    body = <<-LUA
      local users = UserService:list(self.params.page)
      Audit.write("users")
      render_json(users)
      ngx.say "ok"
      local ignored = "Fake.call()"
      -- Commented.call()
      print("debug")
      LUA

    callees = Noir::LuaCalleeExtractor.callees_for_body(body, "app.lua", 10)
    callees.map { |name, _, line| {name, line} }.should eq([
      {"UserService.list", 10},
      {"Audit.write", 11},
      {"render_json", 12},
      {"ngx.say", 13},
    ])
  end

  it "skips nested local function bodies in handler callees" do
    body = <<-LUA
      local helper = function()
        Hidden.call()
      end
      return Visible.call()
      LUA

    callees = Noir::LuaCalleeExtractor.callees_for_body(body, "app.lua", 20)
    callees.map { |name, _, line| {name, line} }.should eq([
      {"Visible.call", 23},
    ])
  end

  it "extracts inline function bodies with nested Lua blocks" do
    source = <<-LUA
      app:get("/users", function(self)
        if self.params.id then
          return Users.find(self.params.id)
        end

        return Users.list()
      end)
      LUA

    start = source.index!("function")
    body = Noir::LuaCalleeExtractor.extract_function_after(source, start)
    body.should_not be_nil

    body.try do |body_text, start_line|
      start_line.should eq(1)
      Noir::LuaCalleeExtractor.callees_for_body(body_text, "app.lua", start_line).map { |name, _, line| {name, line} }.should eq([
        {"Users.find", 3},
        {"Users.list", 6},
      ])
    end
  end

  it "indexes named function and function-valued table bodies" do
    source = <<-LUA
      local named_profile = function(self)
        return Profiles.find(self.params.id)
      end

      function app:dashboard(self)
        return Dashboard.load()
      end
      LUA

    bodies = Noir::LuaCalleeExtractor.function_bodies(source, "app.lua")
    bodies.keys.sort!.should eq(["app:dashboard", "dashboard", "named_profile"])

    profile = bodies["named_profile"]
    Noir::LuaCalleeExtractor.callees_for_body(profile[:body], profile[:path], profile[:start_line]).map(&.[0]).should eq([
      "Profiles.find",
    ])

    dashboard = bodies["dashboard"]
    Noir::LuaCalleeExtractor.callees_for_body(dashboard[:body], dashboard[:path], dashboard[:start_line]).map(&.[0]).should eq([
      "Dashboard.load",
    ])
  end

  it "does not index fake functions from Lua comments or long strings" do
    source = <<-LUA
      --[[ dashboard = function(self)
        Ghost.call()
      end ]]

      local text = [[
        named_profile = function(self)
          Hidden.call()
        end
      ]]

      local dashboard = function(self)
        return Dashboard.load()
      end
      LUA

    bodies = Noir::LuaCalleeExtractor.function_bodies(source, "app.lua")
    bodies.keys.sort!.should eq(["dashboard"])
    dashboard = bodies["dashboard"]
    Noir::LuaCalleeExtractor.callees_for_body(dashboard[:body], dashboard[:path], dashboard[:start_line]).map(&.[0]).should eq([
      "Dashboard.load",
    ])
  end

  it "extracts callees from MoonScript indented route bodies" do
    body_text = <<-MOON
          moon_service.load @params
          @render "profile"
          render_moon "home"
      MOON

    Noir::LuaCalleeExtractor.callees_for_body(body_text, "app.moon", 3).map { |name, _, line| {name, line} }.should eq([
      {"moon_service.load", 3},
      {"self.render", 4},
      {"render_moon", 5},
    ])
  end

  it "treats MoonScript keywords as callees only in .moon sources" do
    body = <<-SRC
      local Animal = class("Animal")
      import("mymodule")
      return switch(Animal)
      SRC

    lua = Noir::LuaCalleeExtractor.callees_for_body(body, "app.lua", 1).map(&.[0])
    lua.should contain("class")
    lua.should contain("import")
    lua.should contain("switch")

    moon = Noir::LuaCalleeExtractor.callees_for_body(body, "app.moon", 1).map(&.[0])
    moon.should_not contain("class")
    moon.should_not contain("import")
    moon.should_not contain("switch")
  end

  it "captures a whole MoonScript respond_to action region without leaking adjacent routes" do
    source = <<-MOON
      class extends lapis.Application
        [profile: "/profile"]: respond_to {
          GET: => load_profile @params
          POST: => save_profile @params
        }
        [next: "/next"]: => other_call!
      MOON

    value_start = source.index!("respond_to") - 2 # just past the route header's ':'
    region = Noir::LuaCalleeExtractor.moonscript_value_region(source, value_start)
    region.should_not be_nil

    region.try do |text, start_line|
      start_line.should eq(2)
      text.should contain("respond_to")
      text.should contain("load_profile")
      text.should contain("save_profile")
      text.should_not contain("other_call")
    end
  end

  it "distinguishes Lua variable reads from MoonScript commands" do
    body = <<-LUA
      local value = cached or fallback()
      local item = items [key]
      return list(a and b, record [index])
      LUA
    Noir::LuaCalleeExtractor.callees_for_body(body, "data.lua", 1).map(&.[0]).should eq %w[fallback list]
    moon = "  return render value\nreturn cached or compute()\nreturn result if ready"
    Noir::LuaCalleeExtractor.callees_for_body(moon, "data.moon", 1).map(&.[0]).should eq %w[render compute]
  end

  it "reports a spaced or multiline receiver once, on its first line" do
    body = <<-LUA
      store --[[ 메모 ]] . items : save { value = transform(x) }
      store
        . items
        : load ("key")
      string . format ("%s", x)
      return prefix..suffix(x)
      LUA
    calls = Noir::LuaCalleeExtractor.callees_for_body(body, "book.lua", 7)
    calls.map { |name, _, line| {name, line} }.should eq [
      {"store.items.save", 7}, {"transform", 7}, {"store.items.load", 8}, {"suffix", 12},
    ]
  end

  it "recognizes receivers with adjacent table, short and long string arguments" do
    body = %q(store:save{}; view.label"ok"; view.detail[=[ready]=])
    Noir::LuaCalleeExtractor.callees_for_body(body, "book.lua", 1).map(&.[0]).should eq %w[store.save view.label view.detail]
  end

  it "bounds nested do blocks in a loop iterator and skips nested functions" do
    source = <<-LUA
      function list()
        for x in factory(function()
          do hidden() end
        end) do
          while ready(x) do
            repeat step(x) until done(x)
          end
        end
        return result()
      end
      outside()
      LUA
    body, row = Noir::LuaCalleeExtractor.extract_function_at(source, 0).not_nil!
    Noir::LuaCalleeExtractor.callees_for_body(body, "list.lua", row).map(&.[0]).should eq %w[factory ready step done result]
  end

  it "keeps allocation bounded on one long line of calls" do
    body = (0...1200).join("; ") { |i| "items.save#{i}(value)" }
    before = GC.stats.total_bytes
    calls = Noir::LuaCalleeExtractor.callees_for_body(body, "data.lua", 1)
    allocated = GC.stats.total_bytes - before
    calls.size.should eq 1200
    calls.last[0].should eq "items.save1199"
    allocated.should be < 4 * 1024 * 1024
  end

  it "ends a short comment at any Lua newline and counts paired breaks once" do
    ["\n", "\r", "\r\n", "\n\r"].each do |eol|
      source = "first() -- 메모 hidden()#{eol}second()#{eol}third()"
      calls = Noir::LuaCalleeExtractor.callees_for_body(source, "notes.lua", 7)
      calls.map { |name, _, line| {name, line} }.should eq [
        {"first", 7}, {"second", 8}, {"third", 9},
      ]
    end
  end

  it "keeps both characters of paired line breaks in masked spans" do
    source = "--[=[가\r\n--]=] 'a\\\n\rb' [[\r\nx]] -- 🐈\rnext()"
    code = Noir::LuaCalleeExtractor.strip_non_code(source)
    comments = Noir::LuaCalleeExtractor.strip_comments(source)
    [code, comments].each do |view|
      view.size.should eq source.size
      view.index!("next").should eq source.index!("next")
      source.each_char_with_index do |char, i|
        view[i].should eq char if char == '\n' || char == '\r'
      end
    end
    comments.should contain("'a\\\n\rb'")
    code.should_not contain("b")
    code.should contain("[[")
  end

  it "keeps short string contents and blanks real comments and long strings" do
    source = %q(show("--[=[data]=]", 'x--y'); --[[hidden]] write([==[text]==]))
    comments = Noir::LuaCalleeExtractor.strip_comments(source)
    comments.should contain(%q(show("--[=[data]=]", 'x--y')))
    comments.should_not contain("hidden")
    comments.should_not contain("text")
    Noir::LuaCalleeExtractor.strip_comments(source.chars).should eq comments
    Noir::LuaCalleeExtractor.strip_non_code(source.chars).should eq Noir::LuaCalleeExtractor.strip_non_code(source)
  end

  it "uses the same line numbers for direct and indexed function bodies" do
    source = "-- 설명\rlocal f = function(\r\nx\n\r)\rwrite(x) -- end\rend"
    body, row = Noir::LuaCalleeExtractor.extract_function_after(source, 0).not_nil!
    row.should eq 4
    body.should contain("write(x)")
    indexed = Noir::LuaCalleeExtractor.function_bodies(source, "notes.lua")["f"]
    indexed[:body].should eq body
    indexed[:start_line].should eq row
  end

  it "keeps line breaks in nested functions without exposing their calls" do
    body = "local f = function()\rinside()\n\rend\r\noutside()"
    Noir::LuaCalleeExtractor.callees_for_body(body, "a.lua", 1).should eq [{"outside", "a.lua", 4}]
  end
end
