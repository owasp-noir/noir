require "../../spec_helper"
require "../../../src/analyzer/analyzers/lua/lor"

class LorPrefixOrderProbe < Analyzer::Lua::Lor
  def prefixes_for(paths : Array(String)) : Hash(String, String)
    infos = paths.map { |path| build_file_info(path) }
    resolve_file_prefixes(infos, build_basename_index(infos))
  end
end

describe "Lua Lor nested mount prefixes" do
  it "waits for a parent prefix when the child file is scanned first" do
    base = File.expand_path("../../functional_test/fixtures/lua/lor", __DIR__)
    auth = File.join(base, "app/routes/auth.lua")
    wrapper = File.join(base, "app/router.lua")
    deep = File.join(base, "app/routes/deep.lua")
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(base)])

    LorPrefixOrderProbe.new(options).prefixes_for([auth, wrapper, deep])[deep].should eq("/auth/inner")
  end
end
