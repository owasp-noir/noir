require "spec"
require "../../../src/miniparsers/aiohttp_app_graph"

# Every `add_get` path in `sources` with the prefixes its router gets.
# `named` stands for what bare names give in `app.py`.
private def mounted(sources : Hash(String, String), symbols = {} of String => Hash(String, Tuple(String, String)),
                    named = {} of String => Array(String)) : Hash(String, Array(String))
  files = sources.to_h do |path, text|
    syntax = Noir::PythonSourceIndex.parse("from aiohttp import web\n#{text}")
    uses = Noir::PythonNameUses.new("from aiohttp import web\n#{text}")
    known = symbols[path]? || {} of String => Tuple(String, String)
    {path, Noir::AiohttpAppGraph::Source.new(syntax, uses, known, path == "app.py" ? named : {} of String => Array(String))}
  end
  graph = Noir::AiohttpAppGraph.new(files) do |prefixes, edges|
    # A small stand-in for the engine's walk; these graphs have no cycle.
    edges.size.times do
      edges.each do |parent, mount, child|
        (prefixes[parent]? || [] of String).each do |prefix|
          full = prefix == Noir::AiohttpAppGraph::UNKNOWN ? prefix : prefix + mount
          list = prefixes[child] ||= [] of String
          list << full unless list.includes?(full)
        end
      end
    end
  end
  files.each_with_object({} of String => Array(String)) do |(path, source), found|
    source.syntax.calls.select(&.name.==("add_get")).each do |call|
      name = Noir::AiohttpAppGraph.receiver_name(call.receiver)
      found[call.args.first.literal.to_s] = graph.prefixes(path, call, call.receiver, name).sort
    end
  end
end

describe Noir::AiohttpAppGraph do
  it "follows results and arguments into other modules" do
    app = <<-PYTHON
      from sub import make, setup
      app = web.Application()
      app.add_subapp("/a", make())
      other = web.Application()
      setup(target=other.router)
      app.add_subapp("/b", other)
      PYTHON
    sub = <<-PYTHON
      def make():
          built = web.Application()
          built.router.add_get("/x", h)
          return built
      def setup(target):
          target.add_get("/y", h)
      PYTHON
    symbols = {"app.py" => {"make" => {"sub.py", "make"}, "setup" => {"sub.py", "setup"}}}
    mounted({"app.py" => app, "sub.py" => sub}, symbols).should eq({"/x" => ["/a"], "/y" => ["/b"]})
  end

  it "keeps each call's own pair of a function that mounts its arguments" do
    mounted({"app.py" => <<-PYTHON}).should eq({"/1" => ["/a/x"], "/2" => ["/b/x"]})
      def mount(parent, child):
          parent.add_subapp("/x", child)
      app = web.Application()
      a = web.Application()
      b = web.Application()
      one = web.Application()
      one.router.add_get("/1", h)
      two = web.Application()
      two.router.add_get("/2", h)
      mount(a, one)
      mount(b, two)
      app.add_subapp("/a", a)
      app.add_subapp("/b", b)
      PYTHON
  end

  it "leaves an argument unresolved when one local app stands for several" do
    mounted({"app.py" => <<-PYTHON}).should eq({"/1" => [""], "/2" => [""]})
      def attach(root, routes):
          app = web.Application()
          app.add_routes(routes)
          root.add_subapp("/s", app)
      root = web.Application()
      one = web.RouteTableDef()
      one.add_get("/1", h)
      two = web.RouteTableDef()
      two.add_get("/2", h)
      attach(root, one)
      attach(root, two)
      PYTHON
  end

  it "keeps the prefixes of bare names for a function also reached by other calls" do
    mounted({"app.py" => <<-PYTHON}, named: {"admin" => ["/admin"]}).should eq({"/x" => ["/admin", "/s"]})
      def setup(admin):
          admin.router.add_get("/x", h)
      app = web.Application()
      sub = web.Application()
      app.add_subapp("/s", sub)
      setup(sub)
      for each in [setup]:
          each(app)
      PYTHON
  end

  it "tells a root app from the parameter that has its name" do
    names = {"app" => ["/a"]}
    mounted({"app.py" => <<-PYTHON}, named: names).should eq({"/health" => [""], "/invoices" => ["/a"]})
      def mount(root, app):
          root.add_subapp("/a", app)
      def create_app():
          app = web.Application()
          app.router.add_get("/health", h)
          billing = web.Application()
          billing.router.add_get("/invoices", h)
          mount(app, billing)
          return app
      PYTHON
    # Both apps are made by a function, one of them inside it under that name too.
    mounted({"app.py" => <<-PYTHON}, named: names).should eq({"/made" => ["", "/a"], "/health" => [""], "/invoices" => ["/a"]})
      def make():
          app = web.Application()
          app.router.add_get("/made", h)
          return app
      def mount(root, app):
          root.add_subapp("/a", app)
      app = make()
      app.router.add_get("/health", h)
      billing = make()
      billing.router.add_get("/invoices", h)
      mount(app, billing)
      PYTHON
  end

  it "does not give an unmounted app the prefix of a parameter with its name" do
    source = <<-PYTHON
      sub = web.Application()
      sub.router.add_get("/mod", h)
      def build(app, sub):
          app.add_subapp("/a", sub)
      PYTHON
    call = "\nroot = web.Application()\nother = web.Application()\nother.router.add_get('/other', h)\nbuild(root, other)"
    mounted({"app.py" => source + call}, named: {"sub" => ["/a"]}).should eq({"/mod" => [""], "/other" => ["/a"]})
    # Without a known caller the parameter may be that app.
    mounted({"app.py" => source}, named: {"sub" => ["/a"]}).should eq({"/mod" => ["/a"]})
  end

  it "tells a root app from one of a module that is not scanned" do
    source = <<-PYTHON
      import plugin
      app = web.Application()
      sub = web.Application()
      sub.router.add_get("/x", h)
      app.add_subapp("/s", sub)
      other = web.Application()
      other.add_subapp("/plugin", plugin.app)
      PYTHON
    mounted({"app.py" => source}, named: {"app" => ["/plugin"], "sub" => ["/plugin/s"]}).should eq({"/x" => ["/s"]})
    # A scanned path has that name: the import may lead to this very app.
    mounted({"app.py" => source, "plugin/core.py" => ""}, named: {"app" => ["/plugin"], "sub" => ["/plugin/s"]}).should eq({"/x" => ["/plugin/s"]})
  end

  it "follows a plain alias of a function" do
    source = <<-PYTHON
      def make():
          sub = web.Application()
          sub.router.add_get("/x", h)
          return sub
      build = again = make
      app = web.Application()
      app.add_subapp("/s", build())
      PYTHON
    mounted({"app.py" => source}).should eq({"/x" => ["/s"]})
    # Something else may call these.
    mounted({"app.py" => source + "\nrun(again)"}).should eq({"/x" => ["", "/s"]})
    mounted({"app.py" => source + "\nif flag:\n    again = other"}).should eq({"/x" => ["", "/s"]})
  end

  it "does not follow a function through a name that holds something else too" do
    make = <<-PYTHON
      def one():
          sub = web.Application()
          sub.router.add_get("/1", h)
          return sub
      def two():
          sub = web.Application()
          sub.router.add_get("/2", h)
          return sub
      app = web.Application()
      PYTHON
    plain = {"/1" => [""], "/2" => [""]}
    rebound = "build = one\napp.add_subapp('/a', build())\nbuild = two\napp.add_subapp('/b', build())"
    mounted({"app.py" => "#{make}\n#{rebound}"}).should eq(plain)
    mounted({"app.py" => "#{make}\ndef main():\n    #{rebound.gsub("\n", "\n    ")}"}).should eq(plain)
    mounted({"app.py" => "#{make}\ndef main(build):\n    build = one\n    app.add_subapp('/a', build())"}).should eq(plain)
    mounted({"app.py" => "#{make}\nclass M:\n    build = one\napp.add_subapp('/a', M().build())"}).should eq(plain)
    mounted({"app.py" => "#{make}\nclass M:\n    def run(self):\n        self.build = one\n        app.add_subapp('/a', self.build())"}).should eq(plain)
    # The plain path stays where the function is also reached another way.
    mounted({"app.py" => "#{make}\ndef serve(build=one):\n    run(build())\napp.add_subapp('/a', one())"}).should eq({"/1" => ["", "/a"], "/2" => [""]})
  end

  it "leaves static methods and an application class used twice unresolved" do
    mounted({"app.py" => <<-PYTHON}).should eq({"/static" => [""], "/class" => [""], "/init" => [""]})
      class Factory:
          @staticmethod
          def make():
              sub = web.Application()
              sub.router.add_get("/static", h)
              return sub
          @classmethod
          def build(cls):
              sub = web.Application()
              sub.router.add_get("/class", h)
              return sub
      class Part(web.Application):
          def __init__(self):
              super().__init__()
              self.router.add_get("/init", h)
      app = web.Application()
      app.add_subapp("/s", Factory.make())
      app.add_subapp("/c", Factory.build())
      app.add_subapp("/1", Part())
      app.add_subapp("/2", Part())
      PYTHON
  end

  it "does not hand on the prefix of an unknown result" do
    mounted({"app.py" => <<-PYTHON}).should eq({"/late" => [""]})
      def pick(item):
          if item:
              return item
          return web.Application()
      app = web.Application()
      app.add_subapp("/p", pick(unknown()))
      late = web.Application()
      late.router.add_get("/late", h)
      unknown().add_subapp("/z", late)
      PYTHON
  end

  it "does not join two instances of one class" do
    mounted({"app.py" => <<-PYTHON}).should eq({"/x" => [""]})
      class Part(web.Application):
          def late(self):
              self.router.add_get("/x", h)
      app = web.Application()
      one = Part()
      two = Part()
      one.late()
      app.add_subapp("/1", one)
      app.add_subapp("/2", two)
      PYTHON
  end

  it "does not guess what is added to an app that its function mounts and returns" do
    mounted({"app.py" => <<-PYTHON}).should eq({"/z" => ["/att"], "/filled" => [""], "/extra" => [""]})
      def attach(root):
          sub = web.Application()
          sub.router.add_get("/z", h)
          root.add_subapp("/att", sub)
          return sub
      def fill(target):
          target.router.add_get("/filled", h)
      root = web.Application()
      made = attach(root)
      made.router.add_get("/extra", h)
      fill(made)
      PYTHON
  end

  it "does not hand on a mount that a call may skip" do
    mounted({"app.py" => <<-PYTHON}, named: {"inner" => ["/int"]})["/extra"].should eq(["/int"])
      def make(root=None):
          sub = web.Application()
          if root is not None:
              root.add_subapp("/admin", sub)
          return sub
      site = make()
      inner = web.Application()
      inner.router.add_get("/extra", h)
      site.add_subapp("/int", inner)
      PYTHON
  end

  it "does not share the mounts of two calls to such a function" do
    mounted({"app.py" => <<-PYTHON})["/extra"].should eq([""])
      def attach(root):
          sub = web.Application()
          root.add_subapp("/att", sub)
          return sub
      one = web.Application()
      two = web.Application()
      one.add_subapp("/two", two)
      made = attach(one)
      attach(two)
      made.router.add_get("/extra", h)
      PYTHON
  end

  it "reads the name of a receiver" do
    Noir::AiohttpAppGraph.receiver_name("self.admin.router").should eq("admin")
  end
end
