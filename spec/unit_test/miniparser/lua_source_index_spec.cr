require "spec"
require "../../../src/miniparsers/lua_source_index"

describe Noir::LuaSourceIndex do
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
end
