require "spec"
require "../../../src/miniparsers/swift_request_extractor"

private def swift_reads(source : String)
  rules = {
    {0, "headers", '['}       => "header",
    {0, "headers.first", '('} => "header",
    {0, "query", '['}         => "query",
    {0, "query.get", '('}     => "query",
    {0, "body", '\0'}         => "body",
  }
  Noir::SwiftRequestExtractor.extract(source, rules, ["req"])
end

describe Noir::SwiftRequestExtractor do
  it "excludes body assignments while keeping comparisons" do
    swift_reads("req.body /* write */ = value").should be_empty
    swift_reads("if req.body == nil {}").should eq([{"body", "json"}])
  end

  it "accepts comment gaps between header type members" do
    source = %q(req.headers.first(name: HTTPHeaders /* type */ .Name .userAgent))
    swift_reads(source).should eq([{"User-Agent", "header"}])
  end

  it "recognizes standard modules and rejects unrelated header names" do
    source = %q(req.headers[HTTPTypes.HTTPField.Name.host]; req.headers[NIOHTTP1.HTTPHeaders.Name.origin]; req.headers[Client.HTTPHeaders.Name.host])
    swift_reads(source).should eq([{"Host", "header"}, {"Origin", "header"}])
  end

  it "keeps transport header names out of query lookups" do
    source = %q(req.headers[.transferEncoding]; req.headers[.proxyAuthorization]; req.query[.via])
    swift_reads(source).should eq([{"Transfer-Encoding", "header"}, {"Proxy-Authorization", "header"}])
  end

  it "maps range and language header constants" do
    source = %q(req.headers[.contentRange]; req.headers[.contentLanguage]; req.headers[.unknown])
    swift_reads(source).should eq([{"Content-Range", "header"}, {"Content-Language", "header"}])
  end

  it "does not infer keys from dynamic subscripts" do
    source = %q(req.headers[selected]; req.query[key]; req.query[String.self, at: "page"])
    swift_reads(source).should eq([{"page", "query"}])
  end

  it "keeps separate tokens distinct in header identifiers" do
    swift_reads("req.headers[.user /* gap */ Agent]").should be_empty
  end
end
