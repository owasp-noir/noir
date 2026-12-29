require "spec"
require "../../../src/miniparsers/scala_syntax"

describe Noir::ScalaSyntax do
  it "removes the full triple-quote delimiter" do
    values = [] of String
    Noir::ScalaSyntax.parse(%q(get("""/users"""); post(s"""/orders"""))) do |root|
      root.each("call_expression") do |call|
        call.args.first.string_value.try { |value| values << value }
      end
    end
    values.should eq(["/users", "/orders"])
  end

  it "preserves chained calls, literal commas, and lambda parameters" do
    calls = [] of String
    Noir::ScalaSyntax.parse(%(path("café,users" / IntNumber) { id => (get & parameter("q")) { q => ok } })) do |root|
      root.each("call_expression") do |call|
        next unless call.body
        calls.concat(call.function.operands("&").map(&.name))
        if call.name == "path"
          call.args.first.operands("/").map(&.text).should eq([%("café,users"), "IntNumber"])
          call.lambda_params.should eq(["id"])
        end
      end
    end
    calls.should eq(["path", "get", "parameter"])
  end

  it "keeps captures but skips nested lambdas that rebind a request" do
    source = <<-SCALA
      val reads = values.map { item =>
        val keep = request.queryParam("first")
        xs.map { (request: Other) => request.queryParam("wrong") }
        xs.map { x => request.queryParam("second") }
        xs.map: request =>
          request.queryParam("hidden")
      }
      SCALA
    keys = [] of String
    Noir::ScalaSyntax.parse(source) do |root|
      root.each_in_scope("request", "call_expression") do |call|
        next unless call.name == "queryParam"
        call.args.first.literal_key.try { |key| keys << key }
      end
    end
    keys.should eq(["first", "second"])
  end

  it "reads Scala 3 colon blocks and wrapped case patterns" do
    cases = [] of String
    Noir::ScalaSyntax.parse("object R:\n  val routes = serve:\n    case GET -> Root /\n      \"ok\" => success\n") do |root|
      root.each("case_clause") { |clause| cases << clause.field("pattern").not_nil!.text }
    end
    cases.should eq(["GET -> Root /\n      \"ok\""])
  end
end

describe "Scala 3 colon arguments" do
  it "distinguishes a lambda parameter from the indented body" do
    source = "def save = Action(parse.json): request =>\n  request.headers.get(\"Trace\")\n"
    names = [] of String
    Noir::ScalaSyntax.parse(source) do |root|
      root.each_call do |call|
        next unless call.name == "Action"
        call.lambda_params.should eq(["request"])
        call.body.not_nil!.each_call { |nested| names << nested.name }
      end
    end
    names.should eq(["get"])
  end
end
