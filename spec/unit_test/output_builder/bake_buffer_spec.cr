require "../../spec_helper"
require "../../../src/models/output_builder"

describe "OutputBuilder buffered parameters" do
  it "keeps optional routes, inline overrides, empty values and tag order" do
    builder = OutputBuilder.new(create_test_options)
    pinned = Param.new("action", "save", "query")
    pinned.add_tag(Tag.new("first", "inline", "example"))
    blank = Param.new("action", "", "query")
    blank.add_tag(Tag.new("second", "empty", "example"))
    override = Param.new("action", "update", "query")
    override.add_tag(Tag.new("first", "duplicate", "other"))
    params = [pinned, blank, override, Param.new("q", "a b&+한글", "query"), Param.new("q", "", "query")]

    baked = builder.bake_endpoint("/café/:id??action=save", params)
    baked[:url].should eq("/café/:id%3F?action=save&action=update&q=a+b%26%2B%ED%95%9C%EA%B8%80&q=")
    baked[:tags].should eq(["first", "second"])
    params.map(&.value).should eq(["save", "", "update", "a b&+한글", ""])
  end

  it "preserves repeated form fields in input order" do
    builder = OutputBuilder.new(create_test_options)
    params = [Param.new("item", "one", "form"), Param.new("item", "", "form"), Param.new("item", "two + three", "form")]
    baked = builder.bake_endpoint("/submit", params)
    baked[:body].should eq("item=one&item=&item=two+%2B+three")
    baked[:body_type].should eq("form")
    baked[:url].should eq("/submit")
  end

  it "lets JSON replace form fields and keeps the last JSON value" do
    builder = OutputBuilder.new(create_test_options)
    params = [Param.new("form", "discard", "form"), Param.new("key", "first", "json"), Param.new("key", "last", "body")]
    baked = builder.bake_endpoint("/submit", params)
    baked[:body].should eq(%({"key":"last"}))
    baked[:body_type].should eq("json")
  end

  it "keeps buffers local to each endpoint including empty and redundant queries" do
    builder = OutputBuilder.new(create_test_options)
    params = Array.new(256) { |i| Param.new("field#{i}", "#{i}", "query") }
    expected = "/many?" + (0...256).map { |i| "field#{i}=#{i}" }.join('&')
    builder.bake_endpoint("/many", params)[:url].should eq(expected)

    empty = builder.bake_endpoint("/next/:id?", [] of Param)
    empty[:url].should eq("/next/:id?")
    empty[:body].should eq("")
    empty[:tags].should be_empty
    builder.bake_endpoint("/p?fixed=1", [Param.new("fixed", "1", "query")])[:url].should eq("/p?fixed=1")
  end
end
