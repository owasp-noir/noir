require "spec"
require "../../../src/miniparsers/go_request_param_extractor"

private def handler_inputs(code, framework = :gin, params = nil, extra = "", method = "GET", path = "/items/:id", middleware = false)
  param = params || (framework == :gin ? "c *gin.Context" : "c echo.Context")
  package_path = framework == :gin ? "github.com/gin-gonic/gin" : "github.com/labstack/echo/v4"
  body = "func handle(#{param}) {\n#{code}\n}"
  file = "/app/input.go"
  files = {file => "package app\nimport \"#{package_path}\"\n#{extra}\n#{body}"}
  bodies = Noir::GoCalleeExtractor::LazyPackageBodies.new(files)
  resolver = Noir::GoRequestParamExtractor::Resolver.new(bodies, files, {} of String => String, framework.to_s)
  ep = Endpoint.new(path, method)
  Noir::GoRequestParamExtractor.apply_context_reads(body.lines, [ep], file, resolver, middleware)
  ep.params.map { |p| {p.name, p.param_type} }.sort!
end

describe "Go handler receiver identity" do
  it "separates a store query from the Gin context" do
    handler_inputs(%(store.Query("ghost"); c.Query("real"))).should eq([{"real", "query"}])
  end

  it "does not suppress a Gin context called db" do
    handler_inputs(%(db.Query("page")), params: "db *gin.Context").should eq([{"page", "query"}])
  end

  it "ignores an unrelated Echo query source" do
    handler_inputs(%(client.QueryParam("ghost"); c.QueryParam("ok")), :echo).should eq([{"ok", "query"}])
  end

  it "ignores another object's nested request" do
    handler_inputs(%(client.Request.Header.Get("out"); c.Request.Header.Get("in"))).should eq([{"in", "header"}])
  end

  it "excludes an outbound request created by the handler" do
    handler_inputs(%(other, _ := http.NewRequest("GET", "/", nil); other.Header.Get("out"))).should be_empty
  end

  it "ignores a non-framework context import" do
    handler_inputs(%(x.Query("ghost")), params: "x *sql.Context", extra: %(import sql "example.org/sql")).should be_empty
  end

  it "keeps an imported Gin alias" do
    handler_inputs(%(ctx.Query("q")), params: "ctx *web.Context", extra: %(import web "github.com/gin-gonic/gin")).should eq([{"q", "query"}])
  end

  it "accepts a context type alias" do
    handler_inputs(%(ctx.Query("q")), params: "ctx *Web", extra: "type Web = gin.Context").should eq([{"q", "query"}])
  end

  it "accepts an embedded Echo context" do
    handler_inputs(%(ctx.QueryParam("q")), :echo, "ctx *Web", "type Web struct { echo.Context }").should eq([{"q", "query"}])
  end

  it "does not treat a regular field as an embedded context" do
    handler_inputs(%(ctx.Query("ghost")), params: "ctx *Web", extra: "type Web struct { client *gin.Context }").should be_empty
  end

  it "excludes same-named methods of other typed helper parameters" do
    handler_inputs(%(builder.GetHeader("ghost"); builder.Cookie("other")), params: "builder *Client").should be_empty
  end

  it "keeps the request parameter of a net/http helper" do
    handler_inputs(%(r.Header.Get("name"); r.Cookie("sid")), params: "r *http.Request").should eq([{"name", "header"}, {"sid", "cookie"}])
  end

  it "rejects an unrelated Param read even when the path contains its slot" do
    handler_inputs(%(router.Param("id")), :echo).should be_empty
  end

  it "ignores unrelated collection lookups in an Echo handler" do
    handler_inputs(%(other.QueryParams().Get("ghost"); other.PostForm.Has("hidden")), :echo).should be_empty
  end
end

describe "Go request collection aliases" do
  it "follows two aliases of the request query" do
    handler_inputs(%(req := c.Request; q := req.URL.Query(); q.Get("term"))).should eq([{"term", "query"}])
  end

  it "follows an alias of the request URL" do
    handler_inputs(%(u := c.Request().URL; u.Query().Has("active")), :echo).should eq([{"active", "query"}])
  end

  it "reads indexes of an Echo query alias" do
    handler_inputs(%(params := c.QueryParams(); _ = params["ids"]), :echo).should eq([{"ids", "query"}])
  end

  it "reads incoming header values through a local alias" do
    handler_inputs(%(h := c.Request.Header; h.Values("X-Values"))).should eq([{"X-Values", "header"}])
  end

  it "tracks a cloned header map" do
    handler_inputs(%(h := c.Request().Header.Clone(); h.Get("X-Copy")), :echo).should eq([{"X-Copy", "header"}])
  end

  it "keeps a PostForm alias on GET" do
    handler_inputs(%(form := c.Request.PostForm; form.Has("submitted"))).should eq([{"submitted", "form"}])
  end

  it "classifies parsed form values by HTTP verb" do
    handler_inputs(%(values := c.Request().Form; values.Get("title")), :echo, method: "POST").should eq([{"title", "form"}])
  end

  it "preserves incoming provenance on a request with a new context" do
    handler_inputs(%(r := c.Request.WithContext(ctx); h := r.Header; _ = h["X-Context"])).should eq([{"X-Context", "header"}])
  end

  it "follows Gin copies and chained aliases" do
    handler_inputs(%(ctx := c.Copy(); h := ctx.Request.Header; headers := h; headers.Get("X"))).should eq([{"X", "header"}])
  end

  it "recognizes a parenthesized context and collection" do
    handler_inputs(%(q := ((c).QueryParams()); (q).Get("q")), :echo).should eq([{"q", "query"}])
  end

  it "pairs parallel alias declarations by position" do
    handler_inputs(%(h, q := c.Request.Header, c.Request.URL.Query(); q.Get("term"); h.Get("X"))).should eq([{"X", "header"}, {"term", "query"}])
  end

  it "rejects writes without losing their right hand reads" do
    handler_inputs(%(h := c.Request.Header; h["out"] = h["in"])).should eq([{"in", "header"}])
  end

  it "ignores header Has and query Values lookalikes" do
    handler_inputs(%(h := c.Request.Header; q := c.Request.URL.Query(); h.Has("ghost"); q.Values("ghost"))).should be_empty
  end
end

describe "Go context lexical bindings" do
  it "drops a context alias after reassignment" do
    handler_inputs(%(x := c; x.Query("first"); x = other; x.Query("ghost"))).should eq([{"first", "query"}])
  end

  it "restores the outer context after a block" do
    handler_inputs(%({ c := client; c.Query("ghost") }; c.Query("outer"))).should eq([{"outer", "query"}])
  end

  it "keeps an if initializer inside its condition and branches" do
    handler_inputs(%(if q := c.QueryParams(); q.Has("yes") { q.Get("then") }; q.Get("ghost")), :echo).should eq([{"then", "query"}, {"yes", "query"}])
  end

  it "separates closure parameters from the surrounding receiver" do
    handler_inputs(%(func(c *Client) { c.Query("ghost") }(client); c.Query("kept"))).should eq([{"kept", "query"}])
  end

  it "preserves the old collection when a context alias changes" do
    handler_inputs(%(ctx := c; h := ctx.Request.Header; ctx = other; h.Get("old"); ctx.GetHeader("ghost"))).should eq([{"old", "header"}])
  end

  it "switches collection types on reassignment" do
    handler_inputs(%(v := c.Request.PostForm; v.Get("form"); v = c.Request.URL.Query(); v.Get("query"))).should eq([{"form", "form"}, {"query", "query"}])
  end

  it "stops resolving a query alias replaced by local data" do
    handler_inputs(%(q := c.QueryParams(); q.Get("real"); q = url.Values{}; q.Get("ghost")), :echo).should eq([{"real", "query"}])
  end

  it "shadows a context in a range body only" do
    handler_inputs(%(for _, c := range clients { c.Cookie("ghost") }; c.Cookie("real"))).should eq([{"real", "cookie"}])
  end
end

describe "Go framework keys and method values" do
  it "resolves a package constant" do
    handler_inputs(%(c.Query(key)), extra: %(const key = "lang")).should eq([{"lang", "query"}])
  end

  it "resolves a local constant with concatenation" do
    handler_inputs(%(const prefix = "item"; c.QueryParam(prefix + "_id")), :echo).should eq([{"item_id", "query"}])
  end

  it "resolves a variable at each use" do
    handler_inputs(%(k := "before"; c.GetHeader(k); k = "after"; c.GetHeader(k))).should eq([{"after", "header"}, {"before", "header"}])
  end

  it "keeps a computed default key and a nested header read" do
    handler_inputs(%(const key = "page"; c.DefaultQuery(key, c.GetHeader("X-Page")))).should eq([{"X-Page", "header"}, {"page", "query"}])
  end

  it "skips a dynamic suffix" do
    handler_inputs(%(c.Query("prefix" + dynamic()))).should be_empty
  end

  it "resolves a Gin method value" do
    handler_inputs(%(read := c.Query; read("item"))).should eq([{"item", "query"}])
  end

  it "resolves an Echo method value" do
    handler_inputs(%(get := c.QueryParam; get("page")), :echo).should eq([{"page", "query"}])
  end

  it "resolves a method selected from a collection alias" do
    handler_inputs(%(h := c.Request.Header; get := h.Get; get("X"))).should eq([{"X", "header"}])
  end

  it "stops using a method value after replacement" do
    handler_inputs(%(read := c.Query; read("real"); read = client.Query; read("ghost"))).should eq([{"real", "query"}])
  end

  it "checks a resolved Echo path key against its slot" do
    handler_inputs(%(const key = "id"; c.Param(key); c.Param("id2")), :echo).should eq([{"id", "path"}])
  end

  it "filters a resolved middleware parameter per Gin route" do
    handler_inputs(%(const key = "id"; c.Param(key); c.Param("tenant")), middleware: true).should eq([{"id", "path"}])
  end

  it "separates a query and a cookie with the same key" do
    handler_inputs(%(const key = "sid"; c.Query(key); c.Cookie(key))).should eq([{"sid", "cookie"}, {"sid", "query"}])
  end

  it "keeps a valid read inside an unrelated call" do
    handler_inputs(%(client.Query(c.Query("real")))).should eq([{"real", "query"}])
  end
end

private def bound_inputs(code, framework = :gin, params = nil, extra = "")
  param = params || (framework == :gin ? "c *gin.Context" : "c echo.Context")
  body = "func handle(#{param}) {\nvar data struct { Name string `json:\"name\"` }\n#{code}\n}"
  file = "/app/binding.go"
  package_path = framework == :gin ? "github.com/gin-gonic/gin" : "github.com/labstack/echo/v4"
  files = {file => "package app\nimport \"#{package_path}\"\n#{extra}\n#{body}"}
  bodies = Noir::GoCalleeExtractor::LazyPackageBodies.new(files)
  resolver = Noir::GoRequestParamExtractor::Resolver.new(bodies, files, {} of String => String, framework.to_s)
  Noir::GoRequestParamExtractor.binding_params(body.lines, file, "POST", resolver).map { |p| {p.name, p.param_type} }.sort!
end

describe "Go context edge cases" do
  it "resolves a Gin binder through an alias" do
    bound_inputs("ctx := c; ctx.ShouldBindJSON(&data)").should eq([{"name", "json"}])
  end

  it "resolves an Echo binder through an alias" do
    bound_inputs("ctx := c; ctx.Bind(&data)", :echo).should eq([{"name", "json"}])
  end

  it "recognizes a copied Gin context at the binding call" do
    bound_inputs("c.Copy().ShouldBindJSON(&data)").should eq([{"name", "json"}])
  end

  it "ignores a bind on an unrelated package variable" do
    bound_inputs("store.Bind(&data)", :echo, extra: "var store Client").should be_empty
  end

  it "ignores a context from a different package at the binding call" do
    bound_inputs("ctx.ShouldBindJSON(&data)", params: "ctx *other.Context", extra: %(import other "example.org/other")).should be_empty
  end

  it "drops a binder after reassignment" do
    bound_inputs("ctx := c; ctx = other; ctx.Bind(&data)", :echo).should be_empty
  end

  it "accepts a type alias at the binding call" do
    bound_inputs("ctx.ShouldBindJSON(&data)", params: "ctx *Web", extra: "type Web = gin.Context").should eq([{"name", "json"}])
  end

  it "preserves an embedded context when reading a bound struct" do
    bound_inputs("ctx.Bind(&data)", :echo, "ctx *Web", "type Web struct { echo.Context }").should eq([{"name", "json"}])
  end

  it "retains the selected receiver when a method variable is invoked later" do
    handler_inputs(%(ctx := c; read := ctx.Query; ctx = client; read("page"))).should eq([{"page", "query"}])
  end

  it "keeps a header alias separate from a response writer" do
    handler_inputs(%(h := c.Request.Header; h.Get("in"); h = writer.Header(); h.Get("out"))).should eq([{"in", "header"}])
  end

  it "keeps chained method values for Echo query maps" do
    handler_inputs(%(values := c.QueryParams; get := values().Get; get("page")), :echo).should eq([{"page", "query"}])
  end

  it "does not accept a Gin-looking package under the wrong import" do
    handler_inputs(%(ctx.Query("ghost")), params: "ctx *web.Context", extra: %(import web "github.com/gin-gonic/ginclient")).should be_empty
  end
end

describe "Go context integration guards" do
  it "keeps promoted accessors on a narrowed Echo context" do
    handler_inputs(%(ctx := c.(*Web); ctx.QueryParam("ok")), :echo, extra: "type Web struct { echo.Context }").should eq([{"ok", "query"}])
  end

  it "ignores a write through a parenthesized index" do
    handler_inputs(%(h := c.Request.Header; (h["out"]) = h["in"])).should eq([{"in", "header"}])
  end

  it "ignores a binding package that only shares the Echo prefix" do
    bound_inputs("fake.Bind(&data)", :echo, extra: %(import fake "github.com/labstack/echoes")).should be_empty
  end

  it "keeps a supported Echo package binder" do
    bound_inputs("echo.BindBody(c, &data)", :echo).should eq([{"name", "json"}])
  end
end

describe "Simple Go handler calls" do
  it "keeps only inputs from the typed context" do
    handler_inputs(%(c.Query("q")\nc.Set("answer", 42)\nc.DefaultPostForm("user", "none"))).should eq([{"q", "query"}, {"user", "form"}])
  end

  it "falls back without emitting earlier reads twice" do
    handler_inputs(%(c.Query("q")\nstore.Query("ghost")\nc.GetHeader("X"))).should eq([{"X", "header"}, {"q", "query"}])
  end

  it "does not accept calls in multiline raw string examples" do
    handler_inputs(%(example := `\nc.Query("ghost")\n`\nc.Query("ok"))).should eq([{"ok", "query"}])
  end

  it "respects the context name even when it normally names a database" do
    handler_inputs(%(db.Query("q")\ndb.Query("q")), params: "db *gin.Context").should eq([{"q", "query"}])
  end
end

describe "Request keys supplied by framework callers" do
  it "resolves package constants and keeps repeated calls independent" do
    extra = <<-GO
      const prefix = "client-"
      func read(c *gin.Context, key string) { c.GetHeader(key) }
      GO
    bound_inputs(%(read(c, prefix + "id"); read(c, "other")), extra: extra).should eq([{"client-id", "header"}, {"other", "header"}])
  end

  it "does not attribute a key from a synthetic context to the handler" do
    extra = %(func read(c *gin.Context, key string) { c.Query(key) })
    bound_inputs(%(other := &gin.Context{}; read(other, "ignored")), extra: extra).should be_empty
  end

  it "ignores a call to a local function shadowing a request helper" do
    extra = %(func read(c *gin.Context, key string) { c.Query(key) })
    bound_inputs(%(read := noop; read(c, "ignored")), extra: extra).should be_empty
  end

  it "uses only the reachable method branch in a helper" do
    extra = <<-GO
      func read(c *gin.Context, key string) {
        if c.Request.Method == "GET" { c.Query(key) } else { c.PostForm(key) }
      }
      GO
    bound_inputs(%(read(c, "title")), extra: extra).should eq([{"title", "form"}])
  end

  it "retains bindings and request reads in the same helper" do
    extra = %(func read(c *gin.Context, dst any, key string) { c.ShouldBindJSON(dst); c.GetHeader(key) })
    bound_inputs(%(read(c, &data, "trace")), extra: extra).should eq([{"name", "json"}, {"trace", "header"}])
  end

  it "keeps request header shortcuts separate from response methods" do
    handler_inputs(%(c.ContentType(); c.Writer.Header().Get("unused"))).should eq([{"Content-Type", "header"}])
  end
end
