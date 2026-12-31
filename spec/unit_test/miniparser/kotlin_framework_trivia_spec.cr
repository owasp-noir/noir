require "spec"
require "../../../src/miniparsers/kotlin_route_extractor_ts"

private alias TriviaExtractor = Noir::TreeSitterKotlinRouteExtractor

describe "Kotlin JVM framework trivia" do
  it "keeps a commented Micronaut controller prefix" do
    source = %(@Controller(/* base */ "/api") class Api { @Get("/live") fun read() = "ok" })
    TriviaExtractor.extract_micronaut_routes(source).map(&.path).should eq(["/api/live"])
  end

  it "keeps a commented Micronaut method path" do
    source = %(@Controller("/api") class Api { @Get(/* path */ "/live") fun read() = "ok" })
    TriviaExtractor.extract_micronaut_routes(source).map(&.path).should eq(["/api/live"])
  end

  it "keeps a commented Micronaut query name" do
    source = %(@Controller("/api") class Api { @Get("/live") fun read(@QueryValue(/* key */ "page") value: String) = value })
    TriviaExtractor.extract_micronaut_routes(source).first.params.map(&.name).should eq(["page"])
  end

  it "keeps a commented JAX-RS class prefix" do
    source = %(@Path(/* base */ "/api") class Api { @GET @Path("/live") fun read() = "ok" })
    TriviaExtractor.extract_jaxrs_routes(source).map(&.path).should eq(["/api/live"])
  end

  it "keeps a commented JAX-RS method path" do
    source = %(@Path("/api") class Api { @GET @Path(/* path */ "/live") fun read() = "ok" })
    TriviaExtractor.extract_jaxrs_routes(source).map(&.path).should eq(["/api/live"])
  end

  it "keeps a commented JAX-RS header name" do
    source = %(@Path("/api") class Api { @GET fun read(@HeaderParam(/* key */ "X-Key") value: String) = value })
    TriviaExtractor.extract_jaxrs_routes(source).first.params.map { |p| {p.name, p.param_type} }.should eq([{"X-Key", "header"}])
  end

  it "keeps a commented Armeria method path" do
    source = %(class Api { @Get(/* path */ "/live") fun read() = "ok" })
    paths = [] of String
    Noir::TreeSitter.parse_kotlin(source) { |root| paths = TriviaExtractor.extract_armeria_routes_from(root, source).map(&.path) }
    paths.should eq(["/live"])
  end

  it "keeps a commented Armeria prefix" do
    source = %(@PathPrefix(/* base */ "/api") class Api { @Get("/live") fun read() = "ok" })
    paths = [] of String
    Noir::TreeSitter.parse_kotlin(source) { |root| paths = TriviaExtractor.extract_armeria_routes_from(root, source).map(&.path) }
    paths.should eq(["/api/live"])
  end

  it "keeps a commented GraphQL query field" do
    source = %(class Api { @QueryMapping(/* field */ "books") fun read() = books() })
    fields = [] of String
    Noir::TreeSitter.parse_kotlin(source) { |root| fields = TriviaExtractor.extract_graphql_routes_from(root, source).map(&.field_name) }
    fields.should eq(["books"])
  end

  it "keeps a commented GraphQL schema type and field" do
    source = %(class Api { @SchemaMapping(typeName = /* type */ "Book", field = /* field */ "author") fun read(book: Book) = author(book) })
    fields = [] of Tuple(String, String)
    Noir::TreeSitter.parse_kotlin(source) { |root| fields = TriviaExtractor.extract_graphql_routes_from(root, source).map { |r| {r.root_kind, r.field_name} } }
    fields.should eq([{"Book", "author"}])
  end

  it "keeps a commented STOMP destination" do
    source = %(class Api { @MessageMapping(/* path */ "/messages") fun read() = "ok" })
    paths = [] of String
    Noir::TreeSitter.parse_kotlin(source) { |root| paths = TriviaExtractor.extract_stomp_routes_from(root, source).map(&.path) }
    paths.should eq(["/messages"])
  end

  it "keeps multiple commented WebSocket handshake paths" do
    source = %(fun configure(registry: StompEndpointRegistry) { registry.addEndpoint(/* path */ "/ws", "/events") })
    paths = [] of String
    Noir::TreeSitter.parse_kotlin(source) { |root| paths = TriviaExtractor.extract_stomp_routes_from(root, source).map(&.path) }
    paths.should eq(["/ws", "/events"])
  end
end
