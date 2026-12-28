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

describe "Framework key flow" do
  it "resolves the original range binding through a nested shadow" do
    guarded_inputs(<<-GO).should eq([{"inner", "query"}, {"outer", "header"}])
      for _, key := range []string{"outer"} {
        stored := key
        for _, key := range []string{"inner"} {
          c.Query(key)
          c.GetHeader(stored)
        }
      }
      GO
  end

  it "does not use an array index as the value" do
    guarded_inputs(%(for index := range []string{"wrong"} { c.Query(string(rune(index))) })).should be_empty
  end

  it "does not reuse a shadowed key for an unknown inner range" do
    guarded_inputs(<<-GO).should be_empty
      for _, key := range []string{"outer"} {
        for _, key := range incoming { c.Query(key) }
      }
      GO
  end

  it "does not resurrect a slice element replaced before iteration" do
    guarded_inputs(<<-GO).should be_empty
      fields := []string{"stale"}
      fields[0] = dynamic()
      for _, key := range fields { c.Query(key) }
      GO
  end

  it "does not prune a reassigned predicate" do
    guarded_inputs(<<-GO).should eq([{"a", "query"}, {"b", "query"}])
      enabled := c.Request.Method == "POST"
      enabled = external()
      if enabled { c.Query("a") } else { c.Query("b") }
      GO
  end

  it "keeps the tail when an earlier switch option might not return" do
    guarded_inputs(<<-GO).should eq([{"other", "query"}, {"tail", "query"}])
      switch {
      case flag():
        c.Query("other")
      case c.Request.Method == "GET":
        return
      }
      c.Query("tail")
      GO
  end

  it "skips later comma-separated tests after a match" do
    guarded_inputs(%(switch { case c.Request.Method == "GET", c.Query("skip") != "": c.Query("ok") })).should eq([{"ok", "query"}])
  end
end

describe "Framework range source boundaries" do
  it "keeps concrete siblings of a dynamic element" do
    guarded_inputs(%(for _, key := range []string{"page", input(), "size"} { c.Query(key) })).should eq([{"page", "query"}, {"size", "query"}])
  end

  it "ignores writes after the loop" do
    guarded_inputs(<<-GO).should eq([{"old", "query"}])
      fields := []string{"old"}
      for _, key := range fields { c.Query(key) }
      fields[0] = "new"
      GO
  end

  it "does not assume a list passed to another function is unchanged" do
    guarded_inputs(<<-GO).should be_empty
      fields := []string{"old"}
      update(fields)
      for _, key := range fields { c.Query(key) }
      GO
  end
end

describe "Framework multipart forms" do
  %w[gin echo fiber].each do |framework|
    it "reads files from #{framework} multipart results without file metadata" do
      guarded_inputs(<<-GO, framework, "POST").should eq([{"files", "form"}])
        form, err := c.MultipartForm()
        if err != nil { return }
        for _, file := range form.File["files"] {
          _ = file.Header.Get("Content-Type")
        }
        GO
    end

    it "follows #{framework} multipart value aliases" do
      guarded_inputs(<<-GO, framework).should eq([{"title", "form"}])
        read := c.MultipartForm
        form, _ := read()
        fields := form.Value
        key := "title"
        _ = fields[key][0]
        GO
    end

    it "ignores #{framework} multipart writes and unrelated maps" do
      guarded_inputs(<<-GO, framework, "POST").should be_empty
        form, _ := c.MultipartForm()
        form.Value["internal"] = []string{"new"}
        { form := other; _ = form.File["shadow"] }
        local, _ := client.MultipartForm()
        _ = local.File["local"]
        GO
    end
  end

  it "recognizes underlying request fields through Gin and Echo" do
    guarded_inputs(%(_ = c.Request.MultipartForm.File["photo"])).should eq([{"photo", "form"}])
    guarded_inputs(%(_ = c.Request().MultipartForm.Value["alt"]), "echo").should eq([{"alt", "form"}])
  end

  it "respects request method guards" do
    guarded_inputs(<<-GO).should eq([{"page", "query"}])
      if c.Request.Method == "POST" {
        form, _ := c.MultipartForm()
        _ = form.File["post"]
      } else { c.Query("page") }
      GO
  end
end
