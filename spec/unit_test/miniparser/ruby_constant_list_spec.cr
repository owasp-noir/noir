require "spec"
require "../../../src/miniparsers/ruby_constant_list"

describe Noir::RubyConstantList do
  it "uses the named class method, tracks wrapped extensions and flags computed additions" do
    files = {
      "lib/site.rb"   => "module Site; def self.filters; @filters ||= %i[new top]; end; end",
      "app/plugin.rb" => "Site.filters.push(\n :recent\n); Site.filters << :starred; Site.filters.concat(other)",
    }
    result = Noir::RubyConstantList.resolve("Site.filters", files.keys) { |file| files[file] }.not_nil!
    result.values.should eq(%w[new top recent starred])
    result.complete.should be_false
  end
end
