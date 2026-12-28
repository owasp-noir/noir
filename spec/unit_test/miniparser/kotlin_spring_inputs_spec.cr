require "spec"
require "../../../src/models/logger"
require "../../../src/miniparsers/kotlin_parameter_extractor_ts"

private alias KotlinInputs = Noir::TreeSitterKotlinParameterExtractor

private def spring_input_rows(signature : String, body = "", verb = "GET", functional = false, format = nil)
  source = "class Api {\nfun read(#{signature}) {\n#{body}\n}\n}"
  fields = {"Message" => [KotlinInputs::FieldInfo.new("subject", "public", true, "")]}
  rows = [] of {String, String, String}
  Noir::TreeSitter.parse_kotlin(source) do |root|
    method = KotlinInputs.index_functions_from(root, source)["Api#read"]
    params = if functional
               KotlinInputs.extract_server_request_parameters_from_method(method, source, verb, format, fields)
             else
               KotlinInputs.extract_method_parameters_from_method(method, source, verb, format, fields,
                 {"Keys.PAGE" => "page", "GLOBAL" => "unrelated"}, {"LIMIT" => "10", "FIELD" => "field"})
             end
    params.each { |p| rows << {p.name, p.param_type, p.value} }
  end
  rows.sort
end

private def mvc_inputs(signature : String, body = "", verb = "GET", format = nil)
  spring_input_rows(signature, body, verb, format: format).map { |name, type, _| {name, type} }
end

private def functional_inputs(body : String, signature = "r: ServerRequest", verb = "POST")
  spring_input_rows(signature, body, verb, true).map { |name, type, _| {name, type} }
end

describe "Kotlin Spring argument bindings" do
  it "keeps a named request map as a single input" do
    mvc_inputs(%(@RequestParam(name = "filters") values: Map<String,String>), %(values["internal"])).should eq([{"filters", "query"}])
  end

  it "takes keys from mutable maps and multi-value maps" do
    mvc_inputs("@RequestParam a: MutableMap<String,String>, @RequestParam b: MultiValueMap<String,String>",
      %(a["term"]; b.getFirst("order"))).should eq([{"order", "query"}, {"term", "query"}])
  end

  it "does not invent a key for an unread multi-value map" do
    mvc_inputs("@RequestParam all: MultiValueMap<String,String>").should be_empty
  end

  it "binds named DTO parts by part name" do
    mvc_inputs(%(@RequestPart("data") input: Message), verb: "POST").should eq([{"data", "form"}])
  end

  it "binds multipart collections without carrying their format forward" do
    mvc_inputs(%(@RequestPart(name = "photos") files: List<MultipartFile>, @RequestParam size: Int), verb: "POST").should eq([{"photos", "form"}, {"size", "query"}])
  end

  it "recognizes implicit arrays of files and servlet parts" do
    mvc_inputs("files: Array<MultipartFile>, part: jakarta.servlet.http.Part").should eq([{"files", "form"}, {"part", "form"}])
  end

  it "skips value injection but keeps ordinary validation annotations" do
    mvc_inputs(%(@Value("config") settings: String, @NotBlank name: String)).should eq([{"name", "query"}])
  end

  it "uses a pageable qualifier on all three controls" do
    mvc_inputs(%(@Qualifier("recent") page: Pageable)).should eq([{"recent_page", "query"}, {"recent_size", "query"}, {"recent_sort", "query"}])
  end

  it "binds a standalone Spring Sort to its query key" do
    mvc_inputs(%(@Qualifier("team") order: Sort)).should eq([{"team_sort", "query"}])
  end

  it "honors constant defaults and complete name expressions" do
    spring_input_rows(%(@RequestParam(name = ("max" + "Size"), defaultValue = LIMIT) n: Int)).should eq([{"maxSize", "query", "10"}])
  end

  it "falls back to the argument for dynamic or blank names" do
    mvc_inputs(%(@RequestParam("pre-$runtime") q: String, @RequestHeader("") agent: String)).should eq([{"agent", "header"}, {"q", "query"}])
  end

  it "uses Kotlin logical names for backtick identifiers" do
    mvc_inputs("@RequestParam `in`: String, @CookieValue `when`: String").should eq([{"in", "query"}, {"when", "cookie"}])
  end

  it "avoids a variable name for a mutable JSON body map" do
    mvc_inputs("@RequestBody payload: MutableMap<String,Any>", verb: "POST").should be_empty
  end
end

describe "Kotlin Spring servlet and map reads" do
  it "ignores comments and documentation while keeping executable templates" do
    body = <<-KT
      // r.getParameter("ghost")
      /* r.getHeader("X-No") */
      val text = """r.getHeader("X-Example")"""
      val live = "${r.getParameter("term")}"
      KT
    mvc_inputs("r: HttpServletRequest", body).should eq([{"term", "query"}])
  end

  it "does not match a property of the same name" do
    mvc_inputs("r: HttpServletRequest", %(client.r.getHeader("X-Out"); (r).getHeader("X-In"))).should eq([{"X-In", "header"}])
  end

  it "handles nullable requests, comments and repeated parameter values" do
    mvc_inputs("r: HttpServletRequest?", %(r?.getParameterValues(/*key*/ "tag"); r!!.getHeaders("X-Tag"))).should eq([{"X-Tag", "header"}, {"tag", "query"}])
  end

  it "reads numeric and date headers" do
    mvc_inputs("r: HttpServletRequest", %(r.getIntHeader("Level"); r.getDateHeader("Since"))).should eq([{"Level", "header"}, {"Since", "header"}])
  end

  it "reads explicitly selected servlet parts" do
    mvc_inputs("r: HttpServletRequest", %(r.getPart("photo")), "POST").should eq([{"photo", "form"}])
  end

  it "tracks parameter map properties and getters" do
    mvc_inputs("r: HttpServletRequest", %(val args = r.parameterMap; args["page"]; r.getParameterMap().containsKey("token")), "POST").should eq([{"page", "form"}, {"token", "form"}])
  end

  it "supports NativeWebRequest and WebRequest" do
    mvc_inputs("r: NativeWebRequest, other: WebRequest", %(r.getParameter("id"); other.getHeader("X"))).should eq([{"X", "header"}, {"id", "query"}])
  end

  it "distinguishes a bound map from a nested lambda argument" do
    mvc_inputs("@RequestHeader h: HttpHeaders", %(val copy = h; xs.map { h -> h["no"]; copy.getFirst("X") }; h["Y"])).should eq([{"X", "header"}, {"Y", "header"}])
  end

  it "follows request aliases only until reassignment" do
    mvc_inputs("r: HttpServletRequest", %(var alias = r; alias.getParameter("n"); alias = other; alias.getHeader("bad"))).should eq([{"n", "query"}])
  end

  it "keeps loop variables local to the loop" do
    mvc_inputs("@RequestParam p: Map<String,String>", %(for (p in rows) { p["skip"] }; p.getValue("live"))).should eq([{"live", "query"}])
  end

  it "ignores writes while reading the assigned value" do
    mvc_inputs("@RequestParam p: MutableMap<String,String>", %(p["out"] = p["in"])).should eq([{"in", "query"}])
  end

  it "requires a complete static key" do
    mvc_inputs("r: HttpServletRequest", %(r.getParameter("partial" + suffix); r.getHeader("X-" + "ID"); r.getParameter("bad-$id"))).should eq([{"X-ID", "header"}])
  end

  it "resolves project, local and HTTP header constants" do
    mvc_inputs("r: HttpServletRequest", %(r.getParameter(Keys.PAGE); r.getHeader(HttpHeaders.IF_NONE_MATCH); r.getParameter(FIELD))).should eq([{"If-None-Match", "header"}, {"field", "query"}, {"page", "query"}])
  end

  it "ignores unused locals but keeps called local functions" do
    body = "fun unused() = r.getHeader(\"bad\")\nfun readId() = r.getHeader(\"id\")\nreadId()"
    mvc_inputs("r: HttpServletRequest", body).should eq([{"id", "header"}])
  end

  it "deduplicates by location and visits nested arguments" do
    mvc_inputs("@RequestParam q: Map<String,String>, @RequestHeader h: HttpHeaders",
      %(q.getOrDefault("n", h.getFirst("n")); q["n"])).should eq([{"n", "header"}, {"n", "query"}])
  end
end

describe "Kotlin Spring functional request reads" do
  it "finds the request after an annotation and a default expression" do
    functional_inputs(%(r.queryParam("q")), %(@Marker("x") id: Int = getId(), r: org.springframework.web.reactive.function.server.ServerRequest)).should eq([{"q", "query"}])
  end

  it "reads queryParams and cookies through chained accessors" do
    functional_inputs(%(r.queryParams()["tag"]; r.cookies().getFirst("sid"))).should eq([{"sid", "cookie"}, {"tag", "query"}])
  end

  it "reads functional MVC param and params" do
    functional_inputs(%(r.param("item"); r.params().getFirst("order"))).should eq([{"item", "query"}, {"order", "query"}])
  end

  it "follows a header alias and nested HttpHeaders access" do
    functional_inputs(%(val h = r.headers(); h.firstHeader("X"); h.asHttpHeaders()["Y"])).should eq([{"X", "header"}, {"Y", "header"}])
  end

  it "rejects examples and dynamic keys" do
    functional_inputs(%(val docs = """r.queryParam("bad")"""; r.header("X-$suffix"); r.queryParam("pre" + key))).should be_empty
  end

  it "recognizes body types on nullable aliases and ignores other receivers" do
    functional_inputs(%(val input = r; input.awaitBodyOrNull<Message>(); client.r.bodyToMono<String>())).should eq([{"subject", "json"}])
  end

  it "accepts a qualified class token and reactive streams" do
    functional_inputs(%(r.bodyToFlux(models.Message::class.java))).should eq([{"subject", "json"}])
  end

  it "skips a downstream body and a shadowed lambda receiver" do
    functional_inputs(%(client.r.bodyToMono<Message>(); xs.map { r -> r.queryParam("bad") })).should be_empty
  end

  it "keeps outer captures and Kotlin scope aliases" do
    functional_inputs(%(r.let { req -> req.queryParam("page"); other.map { r.header("X") } })).should eq([{"X", "header"}, {"page", "query"}])
  end

  it "keeps GET free of inferred bodies" do
    functional_inputs(%(r.awaitBody<Message>(); r.header("X")), verb: "GET").should eq([{"X", "header"}])
  end
end

describe "Kotlin Spring input boundaries" do
  it "keeps header maps bound to the full header collection" do
    mvc_inputs(%(@RequestHeader("label") headers: HttpHeaders), %(headers.getFirst("X-Key"))).should eq([{"X-Key", "header"}])
  end

  it "rejects an accessor with the wrong arity" do
    mvc_inputs("@RequestParam q: Map<String,String>", %(q.getOrDefault("bad"); q.get("bad", 1))).should be_empty
  end

  it "visits calls in unresolved keys and in default expressions" do
    mvc_inputs("@RequestParam q: Map<String,String>", %(q[q.getOrDefault("first", q["second"])])).should eq([{"first", "query"}, {"second", "query"}])
  end

  it "isolates caught exceptions from the request" do
    mvc_inputs("r: HttpServletRequest", %(try { r.getHeader("X") } catch (r: Exception) { r.getHeader("bad") }; r.getHeader("Y"))).should eq([{"X", "header"}, {"Y", "header"}])
  end

  it "does not borrow a bare request key from another file" do
    mvc_inputs("r: HttpServletRequest", %(r.getParameter(GLOBAL))).should be_empty
  end

  it "respects local shadowing in concatenated keys" do
    body = %(val FIELD = dynamicName(); r.getHeader("X-" + FIELD))
    mvc_inputs("r: HttpServletRequest", body).should be_empty
  end

  it "restores a constant after a lambda shadows it" do
    body = %(rows.map { FIELD -> r.getHeader(FIELD) }; r.getParameter(FIELD))
    mvc_inputs("r: HttpServletRequest", body).should eq([{"field", "query"}])
  end

  it "checks argument scope before resolving a key" do
    mvc_inputs("r: HttpServletRequest, FIELD: String", %(r.getHeader(FIELD))).should eq([{"FIELD", "query"}])
  end

  it "restores a second receiver after a nested shadow" do
    body = %(rows.map { h -> h.getFirst("private"); r.getParameter("q") }; h.getFirst("X"))
    mvc_inputs("r: HttpServletRequest, @RequestHeader h: HttpHeaders", body).should eq([{"X", "header"}, {"q", "query"}])
  end
end
