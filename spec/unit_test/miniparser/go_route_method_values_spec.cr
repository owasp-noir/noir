require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"

private HEAD = %(package main\nimport (\n  "net/http"\n  "github.com/gin-gonic/gin"\n)\n)

private def gin_routes(body, package_sources = [] of String, method_values = true)
  Noir::TreeSitterGoRouteExtractor.extract_routes(HEAD + body, handle_method: "Handle", handle_many_methods: ["Match"],
    package_sources: package_sources, method_values: method_values).map { |r| "#{r.verb} #{r.path}" }
end

private def in_main(statements)
  gin_routes("func main() {\n  r := gin.New()\n#{statements}\n}\n")
end

describe "Noir::TreeSitterGoRouteExtractor#method_value" do
  it "reads a local verb or slice of verbs at its declaration" do
    in_main(%(methods := []string{http.MethodGet, "POST", "GET"}\nr.Match(methods, "/w", h))).should eq(["GET /w", "POST /w"])
    in_main(%(m := http.MethodPut\nr.Handle(m, "/c", h))).should eq(["PUT /c"])
    in_main(%(var m = "DELETE"\nr.Handle(m, "/c", h))).should eq(["DELETE /c"])
    in_main(%(const m = http.MethodPatch\nr.Handle(m, "/c", h))).should eq(["PATCH /c"])
    in_main(%(a := "PATCH"\nb := a\nr.Handle(b, "/c", h))).should eq(["PATCH /c"])
    in_main(%(if m := "PUT"; true {\n  r.Handle(m, "/c", h)\n})).should eq(["PUT /c"])
  end

  it "reads the one package-level declaration across the package" do
    gin_routes(%(func main() { r := gin.New(); r.Match(ms, "/a", h); r.Handle(m, "/b", h) }\n),
      [%(package main\nvar ms = []string{"PUT"}\nconst m = http.MethodHead\n)]).should eq(["PUT /a", "HEAD /b"])
  end

  it "reads each function's own local of a shared name" do
    gin_routes(%(func a(r *gin.Engine) { m := "GET"; r.Handle(m, "/a", h) }\nfunc b(r *gin.Engine) { m := "POST"; r.Handle(m, "/b", h) }\n))
      .should eq(["GET /a", "POST /b"])
    gin_routes(%(var ms = []string{"GET"}\nfunc a(r *gin.Engine) { ms := []string{"PUT"}; ms = append(ms, "POST"); _ = ms }\nfunc b(r *gin.Engine) { r.Match(ms, "/b", h) }\n))
      .should eq(["GET /b"])
  end

  it "keeps a value whose other uses only read it" do
    in_main(%(m := "GET"\nlog(m)\nr.Handle(m, "/a", h))).should eq(["GET /a"])
    in_main(%(ms := []string{"GET"}\nfor _, v := range ms { _ = v }\n_ = len(ms)\nall := append([]string{"PUT"}, ms...)\n_ = all\nr.Match(ms, "/a", h))).should eq(["GET /a"])
  end

  it "leaves a value unread when it could hold another" do
    in_main(%(m := "GET"\nm = "POST"\nr.Handle(m, "/a", h))).should be_empty
    in_main(%(m := "GET"\nfunc() { m = "POST" }()\nr.Handle(m, "/a", h))).should be_empty
    in_main(%(m := "GET"\nm, x := "POST", 1\n_ = x\nr.Handle(m, "/a", h))).should be_empty
    in_main(%(m := "GET"\np := &m\n_ = p\nr.Handle(m, "/a", h))).should be_empty
    in_main(%(m := "GET"\nfor _, m = range []string{"PUT"} {}\nr.Handle(m, "/a", h))).should be_empty
    in_main(%(ms := []string{"GET"}\nms = append(ms, "PUT")\nr.Match(ms, "/a", h))).should be_empty
    in_main(%(ms := []string{"GET"}\nms[0] = "PUT"\nr.Match(ms, "/a", h))).should be_empty
    in_main(%(ms := []string{"GET"}\nsort.Strings(ms)\nr.Match(ms, "/a", h))).should be_empty
    in_main(%(ms := []string{"GET"}\nalias := ms\n_ = alias\nr.Match(ms, "/a", h))).should be_empty
    in_main(%(m := method()\nr.Handle(m, "/a", h))).should be_empty
    in_main(%(m, err := method()\n_ = err\nr.Handle(m, "/a", h))).should be_empty
    in_main(%(for _, m := range verbs { r.Handle(m, "/a", h) })).should be_empty
    gin_routes(%(func f(r *gin.Engine, m string) { r.Handle(m, "/a", h) }\n)).should be_empty
  end

  it "leaves a package-level value unread when the package could change it" do
    decl = %(package main\nvar ms = []string{"GET"}\n)
    use = %(func main() { r := gin.New(); r.Match(ms, "/a", h) }\n)
    gin_routes(use, [decl, %(package main\nfunc init() { ms = append(ms, "PUT") }\n)]).should be_empty
    gin_routes(use, [decl, %(package main\nvar ms = []string{"PUT"}\n)]).should be_empty
    gin_routes(use, [%(package main\nvar ms []string\n)]).should be_empty
    gin_routes(%(var a = b\nvar b = a\nfunc main() { r := gin.New(); r.Handle(a, "/a", h) }\n)).should be_empty
  end

  it "reads only verbs of the slot's kind" do
    in_main(%(m := "get"\nr.Handle(m, "/a", h))).should be_empty
    in_main(%(m := "PURGE"\nr.Handle(m, "/a", h))).should be_empty
    in_main(%(ms := []string{"GET", other}\nr.Match(ms, "/a", h))).should be_empty
    in_main(%(ms := []string{"GET"}\nr.Handle(ms, "/a", h))).should be_empty
    in_main(%(m := "GET"\nr.Match(m, "/a", h))).should be_empty
  end

  it "keeps a name that spells a verb and is otherwise unread, as before" do
    in_main(%(r.Handle(MethodGet, "/a", h))).should eq(["GET /a"])
  end

  it "leaves the method slot as before without method_values" do
    gin_routes(%(func main() { r := gin.New(); m := "PUT"; r.Handle(m, "/a", h) }\n), method_values: false).should be_empty
  end
end
