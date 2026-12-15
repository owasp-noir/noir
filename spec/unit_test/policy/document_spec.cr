require "../../spec_helper"
require "../../../src/policy/document"

private EXAMPLE = <<-YAML
  version: 1
  rules:
    - id: public-api-documented
      match:
        url: "/public/**"
      require:
        seen_in: openapi
      severity: error
    - id: public-api-versioned
      match: {method: [get, POST], seen_in: code, url: "/public/**"}
      require: {url: "/public/v[0123456789]/*"}
      severity: warning
  YAML

describe Noir::Policy::Document do
  it "parses the documentation example and a second rule in order" do
    rules = Noir::Policy::Document.parse(EXAMPLE)
    rules.map(&.id).should eq(%w[public-api-documented public-api-versioned])
    rules.first.documentation.should eq("openapi")
    rules.last.selection.methods.should eq(%w[GET POST])
    rules.last.required_url.should eq("/public/v[0123456789]/*")
  end

  it "accepts standard YAML tags, canonical technologies and custom method tokens" do
    source = EXAMPLE.sub("version: 1", "version: !!int 1")
      .sub("method: [get, POST]", "method: !!seq [get, PROPFIND], tech: [python_flask, oas3]")
      .sub("severity: warning", "severity: !!str warning")
    selection = Noir::Policy::Document.parse(source).last.selection
    selection.methods.should eq(%w[GET PROPFIND])
    selection.techs.should eq(%w[python_flask oas3])
  end

  it "rejects bad documents and identifies bad fields" do
    {
      EXAMPLE.sub("version: 1", "version: !env 1")                             => "policy.version",
      EXAMPLE.sub("rules:", "rules: !custom")                                  => "policy.rules",
      EXAMPLE.sub("match:", "match: !custom")                                  => "public-api-documented.match",
      EXAMPLE.sub(%q("/public/**"), "!env ROUTE")                              => "public-api-documented.match.url",
      EXAMPLE.sub("[get, POST]", "!custom [get, POST]")                        => "public-api-versioned.match.method",
      EXAMPLE.sub("[get, POST]", "GET POST")                                   => "public-api-versioned.match.method",
      EXAMPLE.sub("method: [get, POST]", "tech: [python_flask, python_flaks]") => "public-api-versioned.match.tech",
      EXAMPLE.sub("method: [get, POST]", "tech: flask")                        => "public-api-versioned.match.tech",
      "version: 2"                                                             => "version",
      "version: '1'"                                                           => "version",
      "version: 1\nrules: []"                                                  => "rules",
      "version: 1\nother: true"                                                => "other",
      EXAMPLE + "\n---\nversion: 1"                                            => "one policy",
      EXAMPLE.sub("version: 1", "rules: [")                                    => "invalid YAML",
      EXAMPLE.sub("versioned", "documented")                                   => "id duplicates public-api-documented",
      EXAMPLE.sub("severity: error", "ignore: true")                           => "public-api-documented.ignore",
      EXAMPLE.sub("error", "warn")                                             => "public-api-documented.severity",
      EXAMPLE.sub("url:", "uri:")                                              => "public-api-documented.match.uri",
      EXAMPLE.sub("seen_in:", "view:")                                         => "public-api-documented.require.view",
      EXAMPLE.sub("openapi", "oas4")                                           => "public-api-documented.require.seen_in",
      EXAMPLE.sub("openapi", "null")                                           => "public-api-documented.require.seen_in",
      EXAMPLE.sub("openapi", "openapi\n      seen_in: spec")                   => "duplicate field rule public-api-documented.require.seen_in",
      EXAMPLE.sub("[get, POST]", "[]")                                         => "public-api-versioned.match.method",
      EXAMPLE.sub("[get, POST]", "[get, 2]")                                   => "public-api-versioned.match.method",
      EXAMPLE.sub("code,", "unknown,")                                         => "public-api-versioned.match.seen_in",
      EXAMPLE.sub(%q({url: "/public/v[0123456789]/*"}), "{}")                  => "public-api-versioned.require",
    }.each do |source, expected|
      error = expect_raises(Noir::Policy::Invalid) { Noir::Policy::Document.parse(source) }
      error.message.to_s.should contain(expected)
    end
  end
end
