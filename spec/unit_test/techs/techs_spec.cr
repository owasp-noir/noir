require "../../spec_helper"
require "../../../src/techs/techs"
require "../../../src/tagger/tagger"

describe "Similar to tech" do
  it "basic" do
    NoirTechs.similar_to_tech("rails").should eq "ruby_rails"
  end

  it "basic2" do
    NoirTechs.similar_to_tech("ruby-rails").should eq "ruby_rails"
  end

  it "Upper case" do
    NoirTechs.similar_to_tech("Rails").should eq "ruby_rails"
  end

  it "False case" do
    NoirTechs.similar_to_tech("Noir").should_not eq "ruby_rails"
  end

  # Regression: mixed-case aliases used to be dead because only the user input
  # was lowercased while the stored alias was compared verbatim. The comparison
  # is now case-insensitive on both sides.
  it "resolves mixed-case aliases regardless of typed casing" do
    NoirTechs.similar_to_tech("BaseHTTPRequestHandler").should eq "python_http_server"
    NoirTechs.similar_to_tech("basehttprequesthandler").should eq "python_http_server"
    NoirTechs.similar_to_tech("WEBrick::HTTPServer").should eq "ruby_webrick"
    NoirTechs.similar_to_tech("abstractservlet").should eq "ruby_webrick"
  end
end

describe "Supported metadata schema" do
  it "looks up language support by exact catalog key" do
    NoirTechs.techs.each do |key, info|
      NoirTechs.language_tech?(key.to_s).should eq(info.has_key?(:language))
    end
    NoirTechs.language_tech?("rails").should be_false
    NoirTechs.language_tech?("JS_EXPRESS").should be_false
    NoirTechs.language_tech?("unknown").should be_false
  end

  # Every framework-level tech (one with a :framework key) should declare
  # :static_path and :websocket explicitly so `noir list techs` renders a
  # consistent shape across siblings instead of silently omitting lines.
  it "declares static_path and websocket for every framework tech" do
    missing = [] of String
    NoirTechs.techs.each do |key, info|
      next unless info.has_key?(:framework)
      supported = info[:supported]?
      next unless supported.is_a?(Hash)
      unless supported.has_key?(:static_path) && supported.has_key?(:websocket)
        missing << key.to_s
      end
    end
    missing.should be_empty
  end
end

# Library consumers compile against the raw literal's inferred type.
private module CatalogContract
  alias Flags = Hash(Symbol, Bool)
  alias Supported = Hash(Symbol, Bool | Flags)
  alias Implementation = Hash(Symbol, Array(String) | Bool | Supported)
  alias Framework = Hash(Symbol, Array(String) | String | Supported)
  alias WithImplementationContext = Hash(Symbol, Array(String) | Bool | Supported | Flags)
  alias WithFrameworkContext = Hash(Symbol, Array(String) | String | Supported | Flags)
  alias Catalog = Hash(Symbol, Implementation | Framework | WithImplementationContext | WithFrameworkContext)
end

describe "catalog type" do
  it "preserves the inferred type exposed to library consumers" do
    typeof(NoirTechs.techs).to_s.should eq(CatalogContract::Catalog.to_s)
  end
end

describe "Get Techs" do
  techs = NoirTechs.techs
  techs.each do |k, v|
    it "#{k} in techs" do
      v.should_not be_empty
    end
  end
end

describe "Context support metadata" do
  it "marks functional callee coverage separately from generic AI context buckets" do
    NoirTechs.context_supported?("js_express", "callee").should be_true
    NoirTechs.context_supported?("go_pocketbase", "callee").should be_true
    NoirTechs.context_supported?("js_express", "guards").should be_true
    NoirTechs.context_supported?("js_express", "sinks").should be_true
    NoirTechs.context_supported?("js_express", "validators").should be_true
    NoirTechs.context_supported?("js_express", "signals").should be_true
  end

  it "keeps specification imports out of source-analysis context support" do
    NoirTechs.context_supported?("oas3", "callee").should be_false
    NoirTechs.context_supported?("oas3", "sinks").should be_false
    NoirTechs.context_supported?("oas3", "signals").should be_false
  end

  it "marks every framework auth tagger target as guard-supported" do
    target_techs = NoirTaggers::FRAMEWORK_ENTRIES.flat_map do |entry|
      NoirTaggers.target_techs(entry.key)
    end.uniq!

    target_techs.each do |tech|
      NoirTechs.context_supported?(tech, "guards").should be_true
    end
  end
end
