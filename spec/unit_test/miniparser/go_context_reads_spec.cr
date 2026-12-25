require "spec"
require "../../../src/miniparsers/go_context_reads"

private def context_keys(source, framework = :gin, method = "GET", path = "/items")
  ep = Endpoint.new(path, method)
  Noir::GoContextReads.apply(source.lines, [ep], framework)
  ep.params.map { |param| {param.name, param.request_type} }
end

describe Noir::GoContextReads do
  it "captures both cookies and the intervening request header" do
    context_keys(%(c.Cookie("a"); c.Request().Header.Get("X"); c.Cookie("b")), :echo).should eq([
      {"a", "cookie"}, {"X", "header"}, {"b", "cookie"},
    ])
  end

  it "keeps nested reads in Gin defaults" do
    context_keys(%(c.DefaultQuery("page", c.GetHeader("X")); c.DefaultPostForm("data", "none"))).should eq([
      {"page", "query"}, {"X", "header"}, {"data", "form"},
    ])
  end

  it "reads Gin collection variants and uploads" do
    context_keys(%(c.GetQueryArray("q"); c.QueryMap("m"); c.GetPostFormMap("f"); c.FormFile("file"))).should eq([
      {"q", "query"}, {"m", "query"}, {"f", "form"}, {"file", "form"},
    ])
  end

  it "recognizes a split selector and a trailing argument comma" do
    context_keys("c.Request().URL.\n Query().\n Has(\n `enabled`,\n )", :echo).should eq([{"enabled", "query"}])
  end

  it "handles Echo query map methods and indexing" do
    context_keys(%(c.QueryParams().Get("a"); c.QueryParams().Has("b"); c.QueryParams()[`c`]), :echo).should eq([
      {"a", "query"}, {"b", "query"}, {"c", "query"},
    ])
  end

  it "ignores headers returned by a response writer and setter calls" do
    context_keys(%(w.Header().Get("out"); resp.Header.Get("out"); c.Header("X", "v"); c.SetCookie("out", "v"))).should be_empty
  end

  it "skips SQL and route registrations while keeping nested reads" do
    context_keys(%(db.Query("SELECT 1"); tx.Query("SELECT 2"); r.Query("/items", h); db.Query(sql, c.Query("id")))).should eq([{"id", "query"}])
  end

  it "does not invent keys from identifiers or string fragments" do
    context_keys(%(c.QueryParam(name); c.QueryParam("id" + suffix); c.QueryParam(""); r.Cookie(key)), :echo).should be_empty
  end

  it "rejects map writes, retaining comparisons and the right hand side" do
    source = %(r.Header["a"] = r.Header["b"]; r.Form["c"] = nil; r.PostForm["d"] == nil; r.URL.Query()["e"] = nil)
    context_keys(source).should eq([{"b", "header"}, {"d", "form"}])
  end

  it "ignores code examples inside raw strings across lines" do
    source = <<-GO
      s := `example:
      c.Query("ghost")
      r.Header["X"]`; c.Query("real")
      GO
    context_keys(source).should eq([{"real", "query"}])
  end

  it "skips quoted examples and Go rune literals containing fences" do
    source = <<-GO
      x := '`'; y := '"'; s := "c.Query(`ghost`)"; c.Query(`real`)
      GO
    context_keys(source).should eq([{"real", "query"}])
  end

  it "decodes UTF-8 bytes, code points and escaped quotes" do
    source = <<-'GO'
      c.Query("\xc3\251\u03a9\U0001F600\"!")
      GO
    context_keys(source).should eq([{"éΩ😀\"!", "query"}])
  end

  it "keeps backslashes and spaces in raw keys and drops carriage returns" do
    context_keys("c.Query(` a\\b\rc `)").should eq([{" a\\bc ", "query"}])
  end

  it "deduplicates repeated names within each type" do
    context_keys(%(c.Query("session"); c.Cookie("session"); c.Query("session"))).should eq([
      {"session", "query"}, {"session", "cookie"},
    ])
  end

  it "keeps framework-specific APIs separate" do
    context_keys(%(c.QueryParam("q"); c.QueryParams().Get("s"))).should be_empty
    context_keys(%(c.Query("q"); c.GetHeader("X"); c.PostForm("f")), :echo).should be_empty
  end

  it "attributes form values per HTTP verb with independent tags" do
    eps = %w[GET POST PUT PATCH DELETE].map { |verb| Endpoint.new("/shared", verb) }
    Noir::GoContextReads.apply([%(c.FormValue("mixed"); r.PostFormValue("body"))], eps, :echo)
    eps.map { |ep| ep.params.map(&.request_type) }.should eq([
      %w[query form], %w[form form], %w[form form], %w[form form], %w[query form],
    ])
    eps[0].params[0].tags.same?(eps[1].params[0].tags).should be_false
  end

  it "checks a whole Echo slot name and a wildcard" do
    context_keys(%(c.Param("id"); c.Param("id2"); c.Param("*")), :echo, path: "/v/:id2/*").should eq([
      {"id2", "path"}, {"*", "path"},
    ])
  end

  it "filters decoded middleware path reads separately on each Gin route" do
    eps = [Endpoint.new("/v/:id", "GET"), Endpoint.new("/v/:id2", "GET"), Endpoint.new("/*id", "GET")]
    Noir::GoContextReads.apply(["c.Param(", "`id`,", "); c.GetHeader(\"X\")"], eps, :gin, middleware: true)
    eps.map { |ep| ep.params.map(&.name) }.should eq([%w[id X], %w[X], %w[id X]])
  end

  it "preserves Gin parameters on handlers with unresolved group prefixes" do
    context_keys(%(c.Param("tenant"))).should eq([{"tenant", "path"}])
  end

  it "does not backtrack through a long incomplete argument" do
    context_keys("c.Query(\"part\"#{" " * 50000}+ rest); c.Query(\"ok\")").should eq([{"ok", "query"}])
  end
end
