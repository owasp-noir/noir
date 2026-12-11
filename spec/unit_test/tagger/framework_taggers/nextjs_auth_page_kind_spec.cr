require "../../../spec_helper"
require "../../../../src/tagger/tagger"

describe "NextjsAuthTagger page and config endpoints" do
  fixture_base = File.expand_path("../../../functional_test/fixtures/javascript/nextjs_auth", __DIR__)

  tag = ->(kind : String) do
    noir_options = create_test_options
    noir_options["base"] = YAML::Any.new(fixture_base)
    details = Details.new(PathInfo.new("#{fixture_base}/app/api/me/route.ts", 4))
    details.technology = "js_nextjs"
    endpoint = Endpoint.new("/x", "GET", [] of Param, details)
    endpoint.kind = kind
    NextjsAuthTagger.new(noir_options).perform([endpoint])
    endpoint.tags
  end

  before_each do
    CodeLocator.instance.clear_all
  end

  it "still tags a route handler that replies 401" do
    tag.call("").map(&.name).should eq(["auth"])
  end

  it "does not read a page, rewrite or redirect as a handler body" do
    ["page", "rewrite", "redirect"].each do |kind|
      tag.call(kind).should be_empty
    end
  end
end
