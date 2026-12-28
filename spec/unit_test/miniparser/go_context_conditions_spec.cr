require "spec"
require "../../../src/miniparsers/go_request_param_extractor"

private def guarded_inputs(code, framework = "gin", method = "GET", url = "/items", middleware = false, extra = "")
  package, param = case framework
                   when "fiber" then {"github.com/gofiber/fiber/v3", "web.Ctx"}
                   when "echo"  then {"github.com/labstack/echo/v4", "web.Context"}
                   else              {"github.com/gin-gonic/gin", "*web.Context"}
                   end
  body = "func handle(c #{param}) {\n#{code}\n}"
  file = "/app/input.go"
  files = {file => "package app\nimport web \"#{package}\"\n#{extra}\n#{body}"}
  bodies = Noir::GoCalleeExtractor::LazyPackageBodies.new(files)
  resolver = Noir::GoRequestParamExtractor::Resolver.new(bodies, files, {} of String => String, framework)
  ep = Endpoint.new(url, method)
  Noir::GoRequestParamExtractor.apply_context_reads(body.lines, [ep], file, resolver, middleware)
  ep.params.map { |p| {p.name, p.param_type} }.sort!
end

describe "Framework request conditions" do
  it "keeps both branches for ANY" do
    guarded_inputs(%(if c.Request.Method == "POST" { c.Query("a") } else { c.Query("b") }), method: "ANY").should eq([{"a", "query"}, {"b", "query"}])
  end

  it "does not treat a shadowed package as a method constant" do
    guarded_inputs(<<-GO, extra: %(import "net/http")).should eq([{"keep", "query"}])
      http := settings()
      if c.Request.Method == http.MethodPost { c.Query("keep") }
      GO
  end

  it "keeps the right side of an unresolved condition" do
    guarded_inputs(%(if enabled() && c.Request.Method == "GET" { c.Query("keep") })).should eq([{"keep", "query"}])
  end

  it "skips the right side of a true disjunction" do
    guarded_inputs(%(if c.Request.Method == "GET" || c.Query("skip") != "" { c.Query("keep") })).should eq([{"keep", "query"}])
  end

  it "honors fallthrough in an Echo method switch" do
    guarded_inputs(<<-GO, "echo").should eq([{"a", "query"}, {"b", "query"}])
      switch c.Request().Method {
      case "GET":
        c.QueryParam("a")
        fallthrough
      case "POST":
        c.QueryParam("b")
      default:
        c.QueryParam("skip")
      }
      GO
  end

  it "keeps reads after an Echo request replacement" do
    guarded_inputs(%(c.SetRequest(other); if c.Request().Method == "POST" { c.QueryParam("keep") }), "echo").should eq([{"keep", "query"}])
  end

  it "checks Fiber method values and imported method constants" do
    guarded_inputs(%(verb := c.Method; if verb() == web.MethodPost { c.Query("skip") }), "fiber").should be_empty
  end

  it "recognizes a multiline Fiber setter through a method value" do
    guarded_inputs(<<-GO, "fiber").should eq([{"keep", "query"}])
      set := c.Method
      set(
        "POST",
      )
      if c.Method() == "POST" { c.Query("keep") }
      GO
  end
end

describe "Fiber request receiver checks" do
  it "distinguishes response headers from requests" do
    guarded_inputs(%(c.GetRespHeader("x"); c.GetRespHeaders()["y"]; c.Get("in")), "fiber").should eq([{"in", "header"}])
  end

  it "checks defaults on the literal shortcut" do
    guarded_inputs(%(c.Get("X", "fallback")\nc.Query("q", "page")\nc.FormFile("skip", "extra")), "fiber").should eq([{"X", "header"}, {"q", "query"}])
  end

  it "keeps optional slots and wildcards in middleware" do
    guarded_inputs(%(p := c.AllParams(); c.Params("*1"); p["id"]; c.Params("absent")), "fiber", url: "/:id?/*", middleware: true).should eq([{"*1", "path"}, {"id", "path"}])
  end

  it "rejects a different package's Ctx type" do
    guarded_inputs(%(func(x other.Ctx) { x.Query("wrong") }(store)), "fiber", extra: %(import other "example.org/client")).should be_empty
  end

  it "captures the original method before shadowing" do
    guarded_inputs(%(get := c.Get; { c := cache(); c.Get("out"); get("in") }), "fiber").should eq([{"in", "header"}])
  end
end
