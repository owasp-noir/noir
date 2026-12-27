require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"

private HEAD = %(package main\nimport "github.com/labstack/echo/v5"\n)

private def methods_var(name, *sources)
  Noir::TreeSitterGoRouteExtractor.package_methods_var(name, sources.to_a, ["Match"])
end

private def match_routes(source, methods_vars = true, package_sources = [] of String)
  Noir::TreeSitterGoRouteExtractor.extract_routes(source, handle_many_methods: ["Match"], literal_join: true,
    package_sources: package_sources, methods_vars: methods_vars).map { |r| "#{r.verb} #{r.path}" }
end

describe "Noir::TreeSitterGoRouteExtractor#package_methods_var" do
  it "reads a package-level slice of verb literals and http.MethodX" do
    methods_var("m", HEAD + %(var m = []string{http.MethodPost, "PUT", http.MethodPost}\nfunc f() { e := echo.New(); e.Match(m, "/a", h) }\n))
      .should eq(["POST", "PUT"])
    methods_var("m", HEAD + %(var (\n  m = []string{"GET"}\n)\n)).should eq(["GET"])
  end

  it "reads a slice declared in another file of the package" do
    methods_var("m", HEAD + %(func f(g *echo.Group) { g.Match(m, "/a", h) }\n), %(package main\nvar m = []string{"PATCH"}\n))
      .should eq(["PATCH"])
  end

  it "keeps a slice spread into append" do
    methods_var("m", HEAD + %(var m = []string{"GET"}\nvar n = append([]string{"PUT"}, m...)\n)).should eq(["GET"])
  end

  it "leaves a slice unread when any other use could change it" do
    decl = HEAD + %(var m = []string{"GET"}\n)
    methods_var("m", decl, HEAD + %(func init() { m = append(m, "POST") }\n)).should be_nil
    methods_var("m", decl, HEAD + %(func init() { m[0] = "PUT" }\n)).should be_nil
    methods_var("m", decl, HEAD + %(func f() { e := echo.New(); m := []string{"PUT"}; e.Match(m, "/a", h) }\n)).should be_nil
    methods_var("m", decl, HEAD + %(func f(e *echo.Echo, m []string) { e.Match(m, "/a", h) }\n)).should be_nil
    methods_var("m", decl, HEAD + %(func f() { sort.Strings(m) }\n)).should be_nil
    methods_var("m", decl, HEAD + %(func f() { x := append(m, "PUT"); _ = x }\n)).should be_nil
    methods_var("m", decl, HEAD + %(func append(a []string, b ...string) []string { return a }\n)).should be_nil
    methods_var("m", decl, HEAD + %(var x Matcher\nfunc f() { x.Match(m, "/a", h) }\n)).should be_nil
  end

  it "leaves a slice unread unless every element is a known verb" do
    methods_var("m", %(package main\nvar m = []string{http.MethodGet, other}\n)).should be_nil
    methods_var("m", %(package main\nvar m = []string{"get"}\n)).should be_nil
    methods_var("m", %(package main\nvar m = []string{"PURGE"}\n)).should be_nil
    methods_var("m", %(package main\nvar m = []string{}\n)).should be_nil
    methods_var("m", %(package main\nvar m = []string{0: "GET"}\n)).should be_nil
    methods_var("m", %(package main\nvar m, n = []string{"GET"}, []string{"PUT"}\n)).should be_nil
    methods_var("m", HEAD + %(func f() { var m = []string{"GET"}; e := echo.New(); e.Match(m, "/a", h) }\n)).should be_nil
    methods_var("m", HEAD + %(func f() { e := echo.New(); e.Match(m, "/a", h) }\n)).should be_nil
  end
end

describe "Noir::TreeSitterGoRouteExtractor#echo_receiver?" do
  it "accepts only receivers certainly bound to an Echo router or group" do
    source = HEAD + <<-GO
      var pkg = echo.New()
      func f(p *echo.Group, q Other) {
        e := echo.New()
        g := e.Group("/a")
        h := g.Group("/b")
        var t *echo.Echo
        x := Matcher{}
        y := x.Group("/c")
        use(e, g, h, t, p, e.Group("/d"), pkg, q, x, y, s.router, x.Group("/e"))
      }
      GO
    results = [] of Bool
    Noir::TreeSitter.parse_go(source) do |root|
      Noir::TreeSitter.walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "call_expression" && Noir::TreeSitter.node_text(node, source).starts_with?("use(")
        args = Noir::TreeSitter.field(node, "arguments").not_nil!
        Noir::TreeSitter.each_named_arg(args) { |arg| results << Noir::TreeSitterGoRouteExtractor.echo_receiver?(arg, source) }
      end
    end
    results.should eq([true, true, true, true, true, true, false, false, false, false, false, false])
  end
end

describe "Noir::TreeSitterGoRouteExtractor extract_routes methods_vars" do
  source = HEAD + <<-GO
    var m = []string{http.MethodPost, http.MethodPut}
    var pats = []string{http.MethodGet}
    type Matcher struct{}
    var mt Matcher
    func main() {
      e := echo.New()
      g := e.Group("/admin")
      g.Match(m, "/config", h)
      e.Match(unknown, "/x", "/y", h)
      mt.Match(pats, "/fake", h)
      e.Match([]string{http.MethodGet}, "/inline", h)
    }
    GO

  it "reads the methods variable on an Echo receiver and never takes the path for a verb" do
    match_routes(source).should eq(["POST /admin/config", "PUT /admin/config", "GET /inline"])
  end

  it "never shifts a path into an unknown method slot when variable lookup is disabled" do
    match_routes(source, methods_vars: false).should eq(["GET /inline"])
  end
end
