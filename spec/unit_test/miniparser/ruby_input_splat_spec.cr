require "spec"
require "../../../src/miniparsers/ruby_request_extractor"

describe "Ruby input literal splats" do
  cases = [
    {"reads a statically splatted index", "params[*[:page]]", "query:page"},
    {"reads a splatted fetch key", "params.fetch(*[:page])", "query:page"},
    {"keeps a fetch default out of the key set", "params.fetch(*[:page, :fallback])", "query:page"},
    {"reads only the top-level splatted dig key", "params.dig(*[:filter, :name])", "query:filter"},
    {"reads all splatted values_at keys", "params.values_at(*[:page, :sort])", "query:page query:sort"},
    {"reads all splatted fetch_values keys", "params.fetch_values(*[:page, :sort])", "query:page query:sort"},
    {"reads all splatted slice keys", "params.slice(*[:page, :sort])", "query:page query:sort"},
    {"reads all splatted extracted keys", "params.extract!(*[:page, :sort])", "query:page query:sort"},
    {"reads a splatted membership key", "params.key?(*[:page])", "query:page"},
    {"reads a splatted association key", "params.assoc(*[:page])", "query:page"},
    {"reads a splatted consumed key", "params.delete(*[:page])", "query:page"},
    {"unwraps a parenthesized literal array", "params[*([:page])]", "query:page"},
    {"expands nested splats and deduplicates their keys", "params.values_at(*[:page, *[:sort, :page]], :limit)", "query:limit query:page query:sort"},
    {"preserves a fixed key beside an empty splat", "params[:page, *[]]", "query:page"},
    {"rejects an empty splatted fetch", "params.fetch(*[])", ""},
    {"rejects multiple splatted index arguments", "params[*[:ghost, :extra]]", ""},
    {"rejects excessive fetch arguments hidden in a splat", "params.fetch(:ghost, *[:default, :extra])", ""},
    {"rejects excessive predicate arguments hidden in a splat", "params.key?(:ghost, *[:extra])", ""},
    {"keeps an unknown leading splat position uncertain", "params.fetch(*other, :ghost)", ""},
  ]
  cases.each do |name, source, expected|
    it name do
      Noir::RubyRequestExtractor.extract_rack(source).map { |param| "#{param.type}:#{param.name}" }.sort!.should eq(expected.split)
    end
  end

  it "bounds large expansions and keeps analyzing later statements" do
    names = (0...300).map { |i| "field_#{i}" }
    source = "params.values_at(*[#{names.map { |name| ":#{name}" }.join(',')}]); cookies[:sid]"
    actual = Noir::RubyRequestExtractor.extract_rack(source)
    actual.select(&.type.==("query")).map(&.name).should eq(names.first(256))
    actual.select(&.type.==("cookie")).map(&.name).should eq(["sid"])
  end
end
