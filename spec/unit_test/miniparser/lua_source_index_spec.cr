require "spec"
require "../../../src/miniparsers/lua_source_index"

describe Noir::LuaSourceIndex do
  it "reads only closed long strings and discards the initial newline" do
    index = Noir::LuaSourceIndex.new("require [[router]]\nr:get([==[\r\n/가]=]b]==], f)\nr:get([[/a]] .. id, f)\nr:get([=[/open]]")
    index.calls.select(&.name.in?("require", "get")).map(&.first.try(&.text)).should eq(["router", "/가]=]b", nil, nil])
  end

  it "bounds calls and strings in Lua source including call sugar" do
    index = Noir::LuaSourceIndex.new(<<-LUA)
      local r = require "routes"
      --[=[ app:get('/ghost', h) ]=]
      local sample = [[ r:get("/hidden", h) ]]
      r:get(
        "name", "/안녕,()",
        function() return nested(")") end)
      LUA
    index.calls.map(&.name).should eq %w[require get function nested]
    index.calls.first.assigned.should eq "r"
    index.calls.first.first.try(&.text).should eq "routes"
    index.calls[1].second.try(&.text).should eq "/안녕,()"
    index.calls[1].row.should eq 4
    index.calls[1].close.should eq index.source.size - 1
  end

  it "separates direct and nested table fields" do
    index = Noir::LuaSourceIndex.new(%({["/x"] = {["GET"] = h, config = {POST = f}}}))
    keys = [] of String
    index.each_string_key { |key, _, _| keys << key }
    keys.should eq ["/x", "GET"]
    index.fields(0).map(&.[0]).should eq ["/x"]
    index.fields(10).map(&.[0]).should eq ["GET", "config"]
  end

  it "folds only complete literal concatenations, including named arguments and keys" do
    index = Noir::LuaSourceIndex.new(<<-LUA)
      app:get("/prefix/" .. name, h)
      app:get("name", "/book" .. -- comment
        [=[/list]=], h)
      app:get('/it\\'s', h)
      return {["/a" .. "/b"] = h, ["/a" .. id] = h}
      LUA
    index.calls.map(&.first.try(&.text)).should eq [nil, "name", "/it's", nil]
    index.calls[1].second.try(&.text).should eq "/book/list"
    keys = [] of String
    index.each_string_key { |key, _, _| keys << key }
    keys.should eq ["/a/b"]
  end

  it "keeps whitespace around a field access distinct from concatenation" do
    index = Noir::LuaSourceIndex.new(%(obj . app:get("/fake", h)\nreturn a .. app:get("/real", h)))
    index.calls.map(&.first.try(&.text)).should eq ["/real"]
  end

  it "skips closure locals and assignments between direct fields" do
    index = Noir::LuaSourceIndex.new(%({GET=function() local x, POST = 1, 2; PATCH = f end; ["HEAD"]=h}))
    index.fields(0).map(&.[0]).should eq %w[GET HEAD]
  end

  it "decodes short-string escapes without moving the source offsets" do
    source = %q(emit("가\0659\x2e\u{1F408}", 'it\'s \\ok'))
    call = Noir::LuaSourceIndex.new(source).calls.first
    call.first.try(&.text).should eq "가A9.🐈"
    call.first.try(&.finish).should eq source.index!(',')
    call.second.try(&.text).should eq "it's \\ok"
    call.close.should eq source.size - 1
  end

  it "treats numeric escapes as bytes and validates UTF-8 after concatenation" do
    source = %q(emit("\xEA" .. "\176\128", "\0\9\99"))
    call = Noir::LuaSourceIndex.new(source).calls.first
    call.first.try(&.text).should eq "가"
    call.second.try(&.text).should eq "\0\tc"
  end

  it "skips whitespace after backslash z and folds continued newlines" do
    ["\n", "\r\n", "\n\r", "\r"].each do |newline|
      source = "emit('a\\z \t#{newline} b\\#{newline}c', 'd')"
      call = Noir::LuaSourceIndex.new(source).calls.first
      call.first.try(&.text).should eq "ab\nc"
      call.second.try(&.text).should eq "d"
      call.close.should eq source.size - 1
    end
  end

  it "leaves long strings and escaped backslashes alone" do
    call = Noir::LuaSourceIndex.new(%q(emit([=[\x41\n]=], "\\n"))).calls.first
    call.first.try(&.text).should eq %q(\x41\n)
    call.second.try(&.text).should eq %q(\n)
  end

  it "rejects invalid escapes and non-text bytes without losing the next call" do
    [%q(\x1), %q(\256), %q(\u{}), %q(\u{dfff}), %q(\u{110000}), %q(\x80), %q(\q), "\n"].each do |bad|
      source = "emit('prefix' .. 'x#{bad}'); emit('next')"
      Noir::LuaSourceIndex.new(source).calls.map(&.first.try(&.text)).should eq [nil, "next"]
    end
  end

  it "folds nested groups across comments and keeps both argument boundaries" do
    source = %q(emit((("\xEA") .. --[[join]] ("\176\128")), ("n" .. ("e" .. [[xt]])) ))
    call = Noir::LuaSourceIndex.new(source).calls.first
    call.first.try(&.text).should eq "가"
    call.first.try(&.finish).should eq source.index!(',')
    call.second.try(&.text).should eq "next"
    call.second.try(&.finish).should eq source.size - 2
    call.close.should eq source.size - 1
  end

  it "requires the whole argument to be a string expression" do
    index = Noir::LuaSourceIndex.new(<<-LUA)
      emit("a" == name)
      emit("b" and false, "ignored")
      emit("c" .. (suffix))
      emit(("d"):upper())
      emit("e", ("1") + 1)
      emit("f", "g" .. "h" ~= value)
      LUA
    calls = index.calls.select { |call| call.name == "emit" }
    calls.map(&.first.try(&.text)).should eq [nil, nil, nil, nil, "e", "f"]
    calls.compact_map(&.second).should be_empty
  end

  it "shares grouped key parsing across field access and table iteration" do
    index = Noir::LuaSourceIndex.new(%({[("a" .. ("b"))] = 1, [("c" == v)] = 2}))
    index.field_at(1).try(&.text).should eq "ab"
    index.fields(0).map(&.[0]).should eq ["ab"]
    keys = [] of String
    index.each_string_key { |key, _, _| keys << key }
    keys.should eq ["ab"]
  end

  it "handles deep grouping without recursive calls" do
    source = "emit(" + "(" * 10_000 + "'ok'" + ")" * 10_000 + ")"
    call = Noir::LuaSourceIndex.new(source).calls.first
    call.first.try(&.text).should eq "ok"
    call.first.try(&.finish).should eq source.size - 1
  end

  it "keeps call names, receivers and assignments aligned around comments" do
    source = <<-LUA
      -- 설명
      local value_2 = obj --[[ note ]] : emit_1 ("ok")
      t . value = collect [[text]]
      return prefix..obj.send{}..finish()
      LUA
    calls = Noir::LuaSourceIndex.new(source).calls
    calls.map(&.name).should eq %w[emit_1 collect send finish]
    calls.map(&.receiver).should eq ["obj", nil, "obj", nil]
    calls.map(&.assigned).should eq ["value_2", nil, nil, nil]
    calls.first.start.should eq source.index!("obj")
    calls.first.row.should eq 2
    calls[1].first.try(&.text).should eq "text"
  end

  it "skips nested member suffixes and numeric tokens" do
    index = Noir::LuaSourceIndex.new(%(obj . store : put("x"); t[1] . read(); 42(); ok()))
    index.calls.map(&.name).should eq ["ok"]
  end

  it "ends a shorthand argument before operators on the result" do
    source = %q(::again:: emit "a" .. "b"; emit [[c]] .. suffix; emit "\x80")
    calls = Noir::LuaSourceIndex.new(source).calls
    calls.map(&.first.try(&.text)).should eq ["a", "c", nil]
    calls.first.first.try(&.finish).should eq source.index!(" ..")
  end

  it "keeps an expression after a CR-terminated comment in the argument" do
    source = "emit('a' -- note\r == 'b'\n)\remit('c' -- note\r .. 'd'\n)"
    calls = Noir::LuaSourceIndex.new(source).calls
    calls.map(&.first.try(&.text)).should eq [nil, "cd"]
    calls.map(&.row).should eq [1, 4]
    calls.last.close.should eq source.size - 1
  end

  it "keeps aligned raw and masked offsets after mixed line breaks" do
    source = "-- 🐈\r\n\rwrite([=[\n\r가\r나\r\n다]=])\n\remit('x')"
    index = Noir::LuaSourceIndex.new(source)
    index.calls.map(&.row).should eq [3, 7]
    index.calls.first.first.try(&.text).should eq "가\n나\n다"
    index.calls.each do |call|
      index.offsets.line(call.start).should eq call.row
      index.mask.line(call.start).should eq call.row
    end
  end

  it "reuses unchanged source views and stops shorthand at a CR" do
    source = "local x = book[key]\remit(value)"
    index = Noir::LuaSourceIndex.new(source)
    index.mask.same?(index.offsets).should be_true
    index.source.same?(source).should be_true
    index.calls.first.row.should eq 2

    text = "emit '가'\rmore()"
    call = Noir::LuaSourceIndex.new(text).calls.first
    call.limits(text, call.first.not_nil!.finish).should eq({text.index!('\r'), text.size})
  end
end
