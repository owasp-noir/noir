require "spec"
require "../../../src/miniparsers/react_router_config_extractor_ts"

private alias RRExtractor = Noir::TreeSitterReactRouterConfigExtractor

private def rr_config(source : String, modules = {} of String => String) : RRExtractor::Config
  loader = RRExtractor::Loader.new { |_, specifier| modules[specifier]?.try { |text| {"app/#{specifier}.ts", text} } }
  RRExtractor.extract(source, "app/routes.ts", loader)
end

private def rr_paths(source : String, modules = {} of String => String) : Array(String)
  rr_config(source, modules).routes.map(&.path)
end

describe "React Router constant paths" do
  it "reads the constant visible where it is used" do
    rr_paths(<<-TS).should eq(["/tours/now", "/archive/old", "/e"])
      const BASE = "tours", E = "e";
      const typed: (E: string) => void = () => {};
      const archive = () => { const BASE = "archive"; return prefix(BASE, [route("old", "o.tsx")]); };
      export default [...prefix(BASE, [route("now", "n.tsx")]), ...archive(), route(E, "e.tsx")];
      TS
  end

  {
    "a parameter"          => %(const f = (P) => [route(P, "x.tsx")]; export default [...f("r")];),
    "a destructured name"  => %(const f = ({ P }) => [route(P, "x.tsx")]; export default [...f({})];),
    "a function's own let" => %(const f = () => { let P = x; return [route(P, "x.tsx")] }; export default f();),
  }.each do |kind, use|
    it "lets #{kind} hide the outer constant" do
      config = rr_config(%(const P = "outer"; #{use}))
      config.routes.should be_empty
      config.unresolved?.should be_true
    end
  end

  {
    "reassigned"              => %(let P = "a"; P = "b"; export default [route(P, "x.tsx")];),
    "assigned later"          => %(let P; if (x) { P = "a"; } export default [route(P, "x.tsx")];),
    "set in a nested block"   => %(if (x) { var P = "a"; } export default [route(P, "x.tsx")];),
    "written to"              => %(const o = { P: "a" } as const; (o as any).P = "b"; export default [route(o.P, "x.tsx")];),
    "written by an alias"     => %(const o = { P: "a" } as const; const q: any = o; q.P = "b"; export default [route(o.P, "x.tsx")];),
    "handed to a call"        => %(const o = { P: "a" } as const; patch(o); export default [route(o.P, "x.tsx")];),
    "assigned over"           => %(const o = { p: { P: "a" } } as const; Object.assign(o.p, z); export default [route(o.p.P, "x.tsx")];),
    "hidden by a spread"      => %(const o = { P: "a", ...z } as const; export default [route(o.P, "x.tsx")];),
    "from the environment"    => %(const P = process.env.P ?? "a"; export default [route(P, "x.tsx")];),
    "one of two"              => %(export default [route(x ? "a" : "b", "x.tsx")];),
    "a sum"                   => %(const P = 1 + 2; export default [route(`v${P}`, "x.tsx")];),
    "written to by a pattern" => %(const o = { p: { P: "a" } } as const; const { p } = o; p.P = "b"; export default [route(o.p.P, "x.tsx")];),
    "written to by a holder"  => %(const o = { P: "a" } as const; const q = { o }; q.o.P = "b"; export default [route(o.P, "x.tsx")];),
    "written to by a method"  => %(const o = { P: "a", set(v) { this.P = v; } } as const; o.set("b"); export default [route(o.P, "x.tsx")];),
    "a partly read template"  => %(const P = "a"; export default [route(`${P}/${z}`, "x.tsx")];),
    "a cycle"                 => %(const P = Q; const Q = P; export default [route(P, "x.tsx")];),
    "in a broken file"        => %(const P = "a"; const = 3; export default [route(P, "x.tsx")];),
  }.each do |kind, source|
    it "leaves out a path that is #{kind}" do
      rr_paths(source).should be_empty
    end
  end

  it "reads objects, numbers and concatenation" do
    rr_paths(<<-TS).should eq(["/z", "/b/c", "/v2/x"])
      const V = 2;
      const o = { a: "a", ...rest, a: "z", b: { "c-d": "b" } } as const;
      type Values = (typeof o)[keyof typeof o];
      export default [route(o.a, "a.tsx"), route(o.b["c-d"] + "/c", "b.tsx"), ...prefix(`v${V}`, [route("x", "x.tsx")])];
      TS
  end

  it "follows imports, and stays out when two `export *` offer the name" do
    source = %(import { A, D, NS, S } from "main"; export default [route(A, "a.tsx"), route(D, "d.tsx"), route(NS.S, "n.tsx"), route(S, "s.tsx")];)
    main = %(import { S as T } from "one"; export const A = `${T}/a`; export { default as D } from "one"; export * as NS from "one"; export * from "one";)
    one = %(export const S = "s"; export default "d";)
    rr_paths(source, {"main" => main, "one" => one}).should eq(["/s/a", "/d", "/s", "/s"])
    rr_paths(source, {"main" => main + %( export * from "two";), "one" => one, "two" => one}).should eq(["/s/a", "/d", "/s"])
    rr_paths(source, {"main" => main + %( export * from "pkg";), "one" => one}).should eq(["/s/a", "/d", "/s"])
    rr_paths(source).should be_empty
    rr_paths(%(import { S } from "x"; export default [route(S, "s.tsx")];), {"x" => %(export * from "y";), "y" => %(export * from "x";)}).should be_empty
  end

  it "takes an object of another module only `as const`" do
    source = %(import { O } from "o"; import "mut"; export default [route(O.a, "a.tsx")];)
    mut = %(import { O } from "o"; O.a = "b";)
    rr_paths(source, {"o" => %(export const O = { a: "a" };), "mut" => mut}).should be_empty
    rr_paths(source, {"o" => %(export const O = { a: "a" } as const;)}).should eq(["/a"])
  end

  it "follows the array visible where it is used" do
    source = <<-TS
      const kids = [route("a", "a.tsx")];
      const other = () => { const kids = [route("b", "b.tsx")]; return prefix("other", kids); };
      export default [...prefix("main", kids), ...other()];
      TS
    rr_paths(source).should eq(["/main/a", "/other/b"])
  end

  # Every expected path carries its prefix; the unprefixed one is not served.
  {
    "a function returns"          => { %(function kids() { return [route("k", "k.tsx")]; } export default [...prefix(P, kids())];), ["/p/k"] },
    "a function returns, literal" => { %(function kids() { return [route("k", "k.tsx")]; } export default [route(P, "p.tsx"), ...prefix("q", kids())];), ["/p", "/q/k"] },
    "a followed export returns"   => { %(function build() { const kids = [route("k", "k.tsx")]; return prefix(P, kids); } export default build();), ["/p/k"] },
    "a layout wraps"              => { %(const kids = [route("k", "k.tsx")]; export default [...prefix(P, [layout("l.tsx", [route(null, "n.tsx", kids)])])];), ["/p/k"] },
    "are spread and also bare"    => { %(const kids = [route("k", "k.tsx")]; export default [...kids, ...prefix(P, [...kids])];), ["/k", "/p/k"] },
  }.each do |kind, (source, paths)|
    it "keeps the prefix of children that #{kind}" do
      rr_paths(%(const P = "p"; #{source})).should eq(paths)
    end
  end

  # The array may lose, move or prefix its routes on the way to the export.
  # Those with a constant are left out, and the rest reads as it always has:
  # a literal below shows up only where it did without any constant support.
  {
    "a copy with a prefix"        => { %(let api = [route(P, "u.tsx"), route("posts", "p.tsx")]; api = prefix("api", api); export default [route("about", "a.tsx"), ...api];), ["/about", "/posts"] },
    "a prefixed export"           => { %(let r = [route(P, "a.tsx")]; r = prefix("x", r); export default r;), [] of String },
    "an imported helper"          => { %(import { withLocale } from "h"; export default [route("health", "h.tsx"), ...withLocale([route(P, "s.tsx"), ...prefix(P, [route("cart", "c.tsx")])])];), ["/health"] },
    "an imported section"         => { %(import { section } from "h"; export default [...section("adm", [route(P, "c.tsx")])];), [] of String },
    "a helper named like prefix"  => { %(import { prefix } from "h"; export default [route("a", "a.tsx"), ...prefix(P, [route("c", "c.tsx")])];), ["/a"] },
    "a wrapper named route"       => { %(const route = (p, f) => make("x/" + p, f); export default [route(P, "c.tsx")];), [] of String },
    "a curried helper"            => { %(const mk = (p) => (r) => prefix(p, r); const sec = mk("adm"); export default [...sec([route(P, "c.tsx")])];), [] of String },
    "a curried call"              => { %(const mk = (p) => (r) => prefix(p, r); export default [...mk("adm")([route(P, "c.tsx")])];), [] of String },
    "a helper of this file"       => { %(const sec = (r) => prefix("adm", r); export default [...sec([route(P, "c.tsx")])];), [] of String },
    "map() with another path"     => { %(const kids = [route(P, "k.tsx")]; export default kids.map((r) => ({ ...r, path: "v-" + r.path }));), [] of String },
    "map() below a prefix"        => { %(const kids = [route("k", "k.tsx")]; export default [route("a", "a.tsx"), ...prefix(P, kids.map((r) => ({ ...r, path: "v-" + r.path })))];), ["/a"] },
    "an object spread"            => { %(export default [{ ...route(P, "h.tsx"), path: "zz" }];), [] of String },
    "slice()"                     => { %(const kids = [route("k", "k.tsx"), route("j", "j.tsx")]; export default [route("a", "a.tsx"), ...prefix(P, kids.slice(1))];), ["/a"] },
    "filter()"                    => { %(const kids = [route("k", "k.tsx")]; export default [route("a", "a.tsx"), ...prefix(P, kids.filter((r) => r.path !== "k"))];), ["/a"] },
    "splice()"                    => { %(const kids = [route("k", "k.tsx")]; kids.splice(0, 1); export default [route("a", "a.tsx"), ...prefix(P, kids)];), ["/a"] },
    "splice() on the spot"        => { %(const kids = [route(P, "k.tsx")]; export default [...kids.splice(0, 0), ...kids];), [] of String },
    "pop()"                       => { %(const kids = [route(P, "k.tsx")]; kids.pop(); export default kids;), [] of String },
    "a new length"                => { %(const kids = [route(P, "k.tsx")]; kids.length = 0; export default kids;), [] of String },
    "a replaced item"             => { %(const kids = [route(P, "k.tsx")]; kids[0] = route("z", "z.tsx"); export default kids;), ["/z"] },
    "an item changed by an alias" => { %(const kids = [route(P, "k.tsx")]; const all = [...kids]; all[0].path = "z"; export default kids;), [] of String },
    "an item taken apart"         => { %(const kids = [route(P, "k.tsx")]; const [first] = kids; first.path = "z"; export default kids;), [] of String },
    "a call it is handed to"      => { %(const kids = [route(P, "k.tsx")]; strip(kids); export default kids;), [] of String },
    "a template tag"              => { %(const kids = [route(P, "k.tsx")]; strip`${kids}`; export default kids;), [] of String },
    "a function result changed"   => { %(const kids = [route(P, "k.tsx")]; const get = () => kids; get().pop(); export default kids;), [] of String },
    "an early return"             => { %(const f = () => { if (off) return []; return [route(P, "k.tsx")]; }; export default f();), [] of String },
    "a condition"                 => { %(export default [route("a", "a.tsx"), ...(off ? [] : [route(P, "k.tsx")])];), ["/a"] },
    "push() of a sibling"         => { %(const kids = [route(P, "k.tsx")]; kids.push(route("a", "a.tsx")); export default kids;), ["/a"] },
  }.each do |kind, (source, paths)|
    it "leaves out constant routes that go through #{kind}" do
      config = rr_config(%(const P = "p"; #{source}))
      config.routes.map(&.path).should eq(paths)
      config.unresolved?.should be_false
      config.declared?.should eq(!paths.empty?)
    end
  end

  it "adds to a config it cannot follow whole without claiming to be complete" do
    config = rr_config(%(import { conventional } from "h"; const P = "p"; export default [...prefix(P, [route("k", "k.tsx")]), ...conventional()];))
    config.routes.map(&.path).should eq(["/p/k"])
    config.declared?.should be_false
  end

  it "does not report children without the prefix it could not read" do
    config = rr_config(%(const kids = [route("kit", "k.tsx")]; export default [...prefix(process.env.P, kids)];))
    config.routes.should be_empty
    config.unresolved?.should be_true
    config.declared?.should be_true
  end

  {
    "a condition beside it"     => { %(export default [...prefix(P, kids), ...(x ? [route(P, "d.tsx")] : [])];), ["/p/kit"] },
    "an imported array"         => { %(import { more } from "m"; export default [...prefix(P, kids), ...prefix(P, more)];), ["/p/kit"] },
    "a spread inside the group" => { %(export default x ? prefix(P, [...kids]) : [];), [] of String },
    "a conditional export"      => { %(export default x ? [...prefix(P, kids)] : [];), [] of String },
    "a renamed export"          => { %(const all = [...prefix(P, kids)]; export { all as default };), [] of String },
    "push()"                    => { %(const all = [...prefix(P, kids)]; all.push(...prefix(P, [route("j", "j.tsx")])); export default all;), [] of String },
  }.each do |kind, (source, paths)|
    it "does not report an array under a constant prefix without it: #{kind}" do
      config = rr_config(%(const P = "p"; const kids = [route("kit", "k.tsx")]; #{source}))
      config.routes.map(&.path).should eq(paths)
      config.declared?.should be_true
    end
  end

  {
    "is used without the prefix as well" => { %(const g = { kids, all: prefix(P, kids) }; export default [...g.kids, ...g.all];), ["/kit"] },
    "goes under a root path"             => { %(const R = ""; const all = prefix(R, kids); export default all.filter(Boolean);), ["/kit"] },
    "holds absolute paths"               => { %(const abs = [route("/p/u", "u.tsx")]; const all = [route(P, "p.tsx", abs)]; export { all as default };), ["/kit", "/p/u"] },
  }.each do |kind, (source, paths)|
    it "keeps the routes of an array that #{kind}" do
      rr_paths(%(const P = "p"; const kids = [route("kit", "k.tsx")]; #{source})).uniq.should eq(paths)
    end
  end

  it "leaves the file convention on when no route was withheld" do
    rr_config(%(import { files } from "m"; const P = "p", U = "u"; const items = [route(U, "u.tsx")]; export default [...files, ...prefix(P, items)];)).declared?.should be_false
  end

  it "takes flatRoutes() under a constant root path for the app's own" do
    rr_config(%(const R = "/"; export default [route(R, "shell.tsx", await flatRoutes())];)).flat_routes?.should be_true
    # Read by the file convention instead.
    rr_config(%(const P = { home: "/" }; export default [route(P.home, "shell.tsx", await flatRoutes())];)).declared?.should be_false
  end

  it "keeps the other routes of a file whose export it cannot follow" do
    rr_paths(%(const P = "p"; const kids = [route("kit", "k.tsx")]; const all = [route("a", "a.tsx"), ...prefix(P, kids)]; export { all as default };)).uniq.should eq(["/a"])
  end

  it "reads the array visible where it is used beside a part it cannot follow" do
    paths = rr_paths(<<-TS)
      import { more } from "m";
      const API = "api", kids = [route("a", "a.tsx")];
      const other = () => { const kids = [route("b", "b.tsx")]; return prefix("other", kids); };
      export default [...prefix("main", kids), ...other(), ...prefix(API, more)];
      TS
    paths.should contain("/main/a")
    paths.should contain("/other/b")
    paths.should_not contain("/main/b")
  end

  it "does not take flatRoutes() under a constant prefix for the app's own" do
    config = rr_config(%(const A = "api"; export default [...prefix(A, [...(await flatRoutes())])];))
    config.flat_routes?.should be_false
    config.unresolved?.should be_true
    bound = rr_config(%(const A = "api"; const flat = await flatRoutes(); export default [...prefix(A, flat)];))
    bound.flat_routes?.should be_false
    bound.unresolved?.should be_true
  end
end
