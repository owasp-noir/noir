require "spec"
require "../../../src/miniparsers/tornado_routes"

private def show(expr : Noir::TornadoRoutes::Expr?) : String
  return "none" unless expr
  parts = expr.parts.map { |part| show(part) }
  case expr.kind
  in .literal? then "#{expr.prefix}<#{expr.text}>"
  in .name?    then expr.text
  in .concat?  then "(#{parts.join(" + ")})"
  in .format?  then "(#{parts[0]} % #{expr.text})"
  end
end

describe Noir::TornadoRoutes do
  it "reads a string expression and rejects any other" do
    {
      %q(API + r"/users/(\d+)")   => %q((API + r</users/(\d+)>)),
      %q((A + cfg.B)\n + f"/{C}") => %q(((A + cfg.B) + f</{C}>)),
      %q("/a" r"/b")              => %q((</a> + r</b>)),
      %q(API + "/%s/%s" % (A, B)) => %q((API + (</%s/%s> % (A, B)))),
      %q(BARE)                    => %q(BARE),
      %q(API * 2)                 => "none",
      %q(API + str(1))            => "none",
      %q("/a".strip() + "/b")     => "none",
      %q("/a" if DEBUG else "/b") => "none",
      %q(API + PATHS["users"])    => "none",
    }.each do |text, expected|
      show(Noir::TornadoRoutes.expression(text.gsub("\\n", "\n"))).should eq(expected)
    end
  end

  it "keeps a literal's spelling next to its decoded value" do
    literal = Noir::TornadoRoutes.expression(%q("/(\\\\d+)")).as(Noir::TornadoRoutes::Expr)
    literal.text.should eq(%q(/(\\\\d+)))
    literal.value.should eq(%q(/(\\d+)))
  end

  it "gives each route the row of its enclosing definition" do
    routes = Noir::TornadoRoutes.extract(<<-PY)
      handlers = [(API + "/a", A)]
      class Site:
          def tables(self):
              handlers = [(API + "/b", B), ("/c", C)]
      build = lambda API: Application([(API + "/d", D), ("/e", E)])
      PY
    routes.map { |route| {show(route.expr), route.scope} }.should eq([
      {"(API + </a>)", nil}, {"(API + </b>)", 2}, {"</c>", 2}, {"</e>", nil},
    ])
    routes.map(&.pattern).should eq([nil, nil, "/c", "/e"])
    routes.map(&.nested).should eq([false, false, false, true])
  end

  it "lists the bindings that are not plain assignments" do
    found = Noir::TornadoRoutes.rebindings(<<-PY)
      A = "/a"
      A += "/b"
      B, (C, *D) = parts
      if (J := B):
          pass
      from settings import *
      def build(items):
          global E, F
          E = "/e"
          for G in items:
              with open(G) as H:
                  print(F)
          match items:
              case {"k": Kind(k=[I])}:
                  pass
      PY
    found.reject(&.declared).map { |item| {item.name, item.scope} }.uniq!.should eq([
      {"A", nil}, {"B", nil}, {"C", nil}, {"D", nil}, {"J", nil}, {"*", nil}, {"G", 6}, {"H", 6},
      {"Kind", 6}, {"k", 6}, {"I", 6},
    ])
    found.select(&.declared).map { |item| {item.name, item.scope, item.declared} }.should eq([
      {"E", 6, "global_statement"}, {"F", 6, "global_statement"},
    ])
  end
end
