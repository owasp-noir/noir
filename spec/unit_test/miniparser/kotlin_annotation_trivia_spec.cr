require "spec"
require "../../../src/miniparsers/kotlin_route_extractor_ts"

private def trivia_routes(mapping : String, prefix : String = "")
  source = %(#{prefix}\n@RestController\nclass Api { #{mapping}\nfun read() = "ok" })
  Noir::TreeSitterKotlinRouteExtractor.extract_routes(source).map { |route| {route.verb, route.path} }
end

describe "Kotlin annotation trivia" do
  it "reads a positional path after a block comment" do
    trivia_routes(%(@GetMapping(/* path */ "/live"))).should eq([{"GET", "/live"}])
  end

  it "reads a named path before a trailing comment" do
    trivia_routes(%(@GetMapping(path = "/live" /* path */))).should eq([{"GET", "/live"}])
  end

  it "reads a positional constant after a comment" do
    trivia_routes(%(@GetMapping(/* key */ PATH)), %(const val PATH = "/live")).should eq([{"GET", "/live"}])
  end

  it "reads a parenthesized path after a comment" do
    trivia_routes(%(@GetMapping((/* path */ "/live")))).should eq([{"GET", "/live"}])
  end

  it "joins path literals separated by comments" do
    trivia_routes(%(@GetMapping("/live" /* left */ + /* right */ "/item"))).should eq([{"GET", "/live/item"}])
  end

  it "reads commented collection arguments" do
    trivia_routes(%(@GetMapping(path = /* values */ ["/a", /* next */ "/b"]))).should eq([{"GET", "/a"}, {"GET", "/b"}])
  end

  it "reads an array constructor argument after a comment" do
    trivia_routes(%(@GetMapping(arrayOf(/* first */ "/a", "/b")))).should eq([{"GET", "/a"}, {"GET", "/b"}])
  end

  it "keeps method constraints after comments" do
    trivia_routes(%(@RequestMapping("/live", method = /* verb */ [RequestMethod.POST]))).should eq([{"POST", "/live"}])
  end

  it "keeps every array method after argument comments" do
    trivia_routes(%(@RequestMapping("/live", method = arrayOf(/* verbs */ RequestMethod.GET, RequestMethod.HEAD)))).should eq([{"GET", "/live"}, {"HEAD", "/live"}])
  end

  it "keeps comments between a keyword and its assignment" do
    trivia_routes(%(@GetMapping(path /* key */ = /* value */ "/live"))).should eq([{"GET", "/live"}])
  end

  it "does not read an arbitrary call's string arguments as paths" do
    trivia_routes(%(@GetMapping(path = rewrite(/* input */ "/ghost")))).map(&.[1]).should_not contain("/ghost")
  end

  it "keeps comment-like text inside path literals" do
    trivia_routes(%(@GetMapping("/live/*/item"))).should eq([{"GET", "/live/*/item"}])
  end
end
