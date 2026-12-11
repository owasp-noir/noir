require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"

private UNREAD = Noir::TreeSitterGoRouteExtractor::UNREAD_PREFIX.to_s

private def accessor_prefixes(source, groups = {} of String => String, fields = Set(String).new, roots = {"Server" => Set{""}})
  Noir::TreeSitterGoRouteExtractor.accessor_prefixes(source, groups, fields, roots)
    .map { |a| {a.name, a.receiver, a.prefix} }
end

describe "Noir::TreeSitterGoRouteExtractor.accessor_prefixes" do
  it "reads a returned group chain, a local binding and a package-level name" do
    source = <<-GO
      package main
      const base = "/scim"
      func (s *Server) V1() *gin.RouterGroup { return s.Group("/sv1") }
      func (s *Server) V2() *gin.RouterGroup {
        g := s.Group("/sv2")
        return g
      }
      func (s *Server) V3() *gin.RouterGroup { return s.Group(base+"/v3", auth()) }
      func Api() *gin.RouterGroup { return eng.Group("/papi") }
      func Pv() *gin.RouterGroup { return pv }
      GO
    accessor_prefixes(source, {"g" => "/other", "pv" => "/pv"}).should eq([
      {"V1", "Server", "/sv1"},
      {"V2", "Server", "/sv2"},
      {"V3", "Server", "/scim/v3"},
      {"Api", nil, "/papi"},
      {"Pv", nil, "/pv"},
    ])
  end

  it "builds on another accessor's prefix" do
    source = <<-GO
      package main
      func (s *Server) Admin() *gin.RouterGroup { return s.V1().Group("/adm") }
      GO
    fields = Set{".V1()", "(Server).V1()"}
    accessor_prefixes(source, {"(Server).V1()" => "/sv1"}, fields).should eq([{"Admin", "Server", "/sv1/adm"}])
  end

  it "reads a receiver field only when it is a root router" do
    source = <<-GO
      package main
      func (a *App) V4() *gin.RouterGroup { return a.engine.Group("/v4") }
      func (a *App) V6() *gin.RouterGroup { return a.api.Group("/v6") }
      GO
    roots = {"App" => Set{"engine"}}
    accessor_prefixes(source, fields: Set{"engine", "api"}, roots: roots).should eq([
      {"V4", "App", "/v4"},
      {"V6", "App", "#{UNREAD}/v6"},
    ])
  end

  it "leaves unread a receiver of no known base and returns that disagree" do
    source = <<-GO
      package main
      func (p *Part) Items() *gin.RouterGroup { return p.Group("/items") }
      func (s *Server) Pick() *gin.RouterGroup {
        if s.x {
          return s.Group("/a")
        }
        return s.Group("/b")
      }
      GO
    accessor_prefixes(source).should eq([
      {"Items", "Part", "#{UNREAD}/items"},
      {"Pick", "Server", UNREAD},
    ])
  end

  it "keeps the name-only reading for a return that is not a group" do
    source = <<-GO
      package main
      func (s *Server) V1() *gin.RouterGroup { return newGroup() }
      GO
    accessor_prefixes(source).should eq([{"V1", "Server", ""}])
  end

  it "reads a local only from its own binding" do
    source = <<-GO
      package main
      func (s *Server) Re() *gin.RouterGroup {
        g := s.Group("/a")
        if s.x {
          g = s.Group("/b")
        }
        return g
      }
      func (s *Server) Re2() *gin.RouterGroup {
        var g *gin.RouterGroup
        g = s.Group("/c")
        return g
      }
      func (s *Server) Mk() *gin.RouterGroup {
        g := mk(s.Engine)
        return g
      }
      GO
    accessor_prefixes(source, {"g" => "/c"}).should eq([
      {"Re", "Server", UNREAD},
      {"Re2", "Server", "/c"},
      {"Mk", "Server", UNREAD},
    ])
  end

  it "leaves unread a package-level group variable the map does not hold" do
    source = <<-GO
      package main
      func V1() *gin.RouterGroup { return api.Group("/v") }
      func V2() *gin.RouterGroup { return eng.Group("/w") }
      func V3() *gin.RouterGroup { return api }
      GO
    groups = {} of String => String
    roots = {} of String => Set(String)
    found = Noir::TreeSitterGoRouteExtractor.accessor_prefixes(source, groups, Set(String).new, roots, group_vars: Set{"api"})
    found.map(&.prefix).should eq(["#{UNREAD}/v", "/w", UNREAD])
  end
end

describe "Noir::TreeSitterGoRouteExtractor.package_var_types" do
  it "lists the package-level variables with their declared or initializer type" do
    source = <<-GO
      package main
      var api *gin.RouterGroup
      var (
        a, b gin.IRouter
        c = gin.New()
      )
      var srv, n = &Server{}, 3
      func main() { var local *gin.RouterGroup }
      GO
    Noir::TreeSitterGoRouteExtractor.package_var_types(source).should eq({
      "api" => "*gin.RouterGroup", "a" => "gin.IRouter", "b" => "gin.IRouter",
      "c" => "gin.New()", "srv" => "Server", "n" => "",
    })
  end
end

describe "Noir::TreeSitterGoRouteExtractor typed accessor calls" do
  it "takes the receiver-typed key for a variable of a declared type" do
    source = <<-GO
      package main
      func main() {
        srv := &Server{}
        var oth *Other
        srv.V1().GET("/a", h)
        oth.V1().GET("/b", h)
        newServer().V1().GET("/c", h)
      }
      func reg(s Server) { s.V1().GET("/d", h) }
      GO
    groups = {".V1()" => "/any", "(Server).V1()" => "/sv1", "(Other).V1()" => "/other1"}
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, groups, router_fields: groups.keys.to_set)
    routes.map(&.path).should eq(["/sv1/a", "/other1/b", "/any/c", "/sv1/d"])
  end

  it "keeps the method-name key when no typed key is recorded" do
    source = <<-GO
      package main
      func main() {
        srv := &Server{}
        srv.V1().GET("/a", h)
      }
      GO
    routes = Noir::TreeSitterGoRouteExtractor.extract_routes(source, {".V1()" => "/v1"}, router_fields: Set{".V1()"})
    routes.map(&.path).should eq(["/v1/a"])
  end
end
