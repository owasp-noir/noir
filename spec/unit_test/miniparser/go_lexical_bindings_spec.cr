require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"

# With `LEXICAL_BINDINGS` (chi) a name is read at the declaration that
# reaches its use, not from a package-wide map keyed by the bare name.
private def lexical_values(extra = {} of String => String) : Hash(String, String)
  values = {Noir::TreeSitterGoRouteExtractor::LEXICAL_BINDINGS => ""}
  extra.each { |k, v| values[k] = v }
  values
end

private def summary(routes) : Array(String)
  routes.map { |r| "#{r.verb} #{r.path}#{r.prefix_unresolved? ? " (unresolved)" : ""}" }.sort!
end

describe "Noir::TreeSitterGoRouteExtractor lexical bindings" do
  it "keeps the literal tail of a local built from a runtime base and an unread prefix mark" do
    source = <<-GO
      package main
      var pkgBase = cfg.Load().BasePath + "/pkg"
      func main() {
          base := cfg.Load().BasePath + "/v1"
          r.Route(base, func(r chi.Router) {
              r.Get("/status", h)
          })
          r.Route(pkgBase, func(r chi.Router) {
              r.Get("/item", h)
          })
          p := cfg.Load().BasePath + "/pathvar"
          r.Get(p, h)
      }
      func lit(r chi.Router) {
          base := "/lita"
          r.Route(base, func(r chi.Router) {
              r.Get("/one", h)
          })
      }
      GO

    values = lexical_values
    routes = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source, external_string_values: values)
    summary(routes).should eq([
      "GET /lita/one",
      "GET /pathvar (unresolved)",
      "GET /pkg/item (unresolved)",
      "GET /v1/status (unresolved)",
    ])
  end

  it "leaves parameters and names assigned in a branch unread instead of borrowing another value" do
    source = <<-GO
      package main
      const base = "/pkg-const"
      func withParam(r chi.Router, base string) {
          r.Route(base, func(r chi.Router) {
              r.Get("/param", h)
          })
      }
      func cond(r chi.Router, admin bool) {
          cbase := "/c1"
          if admin {
              cbase = "/c2"
          }
          r.Route(cbase, func(r chi.Router) {
              r.Get("/cond", h)
          })
      }
      func straight(r chi.Router) {
          sbase := "/s1"
          sbase = sbase + "/s2"
          a, b := "/ma", "/mb"
          r.Get(b, h)
          r.Route(sbase, func(r chi.Router) {
              r.Get(base, h)
          })
      }
      GO

    routes = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source, external_string_values: lexical_values)
    summary(routes).should eq([
      "GET /cond (unresolved)",
      "GET /mb",
      "GET /param (unresolved)",
      "GET /s1/s2/pkg-const",
    ])
  end

  it "keeps the flat map without the sentinel" do
    source = <<-GO
      package main
      func main() {
          base := "/flat"
          r.Get(base, h)
      }
      GO
    Noir::TreeSitterGoRouteExtractor.extract_string_values(source)["base"]?.should eq("/flat")
    Noir::TreeSitterGoRouteExtractor.extract_string_values(source, top_level_only: true).has_key?("base").should be_false
  end

  it "reads a local of a case or default clause, not the package name it shadows" do
    source = <<-GO
      package main
      const p = "/pkgp"
      func main() {
          r := chi.NewRouter()
          switch mode {
          case 1:
              p := "/case"
              r.Get(p+"/c", h)
          case 2:
              r.Get(p+"/two", h)
          }
          switch v := x.(type) {
          case string:
              p := "/typ"
              r.Get(p+"/t", h)
          }
          select {
          case p := <-ch:
              r.Get(p+"/recv", h)
          default:
              p := "/sel"
              r.Get(p+"/s", h)
          }
          r.Get(p+"/after", h)
      }
      GO

    values = lexical_values({"p" => "/pkgp"})
    routes = Noir::TreeSitterGoRouteExtractor.extract_chi_routes(source, external_string_values: values)
    summary(routes).should eq([
      "GET /case/c",
      "GET /pkgp/after",
      "GET /pkgp/two",
      "GET /sel/s",
      "GET /typ/t",
    ])
  end

  it "reads a Mount prefix at its call" do
    source = <<-GO
      package main
      func main() {
          mbase := cfg.Load().BasePath + "/mnt"
          r.Mount(mbase, sub())
          lit := "/lit"
          r.Mount(lit, sub())
      }
      GO
    unread = Noir::TreeSitterGoRouteExtractor::UNREAD_PREFIX
    Noir::TreeSitterGoRouteExtractor.chi_mount_prefix(source, 3, lexical_values).should eq("#{unread}/mnt")
    Noir::TreeSitterGoRouteExtractor.chi_mount_prefix(source, 5, lexical_values).should eq("/lit")
    Noir::TreeSitterGoRouteExtractor.chi_mount_prefix(source, 1, lexical_values).should be_nil
  end
end
