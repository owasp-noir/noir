require "spec"
require "../../../src/miniparsers/sinatra_extensions"

private EXT  = "module Ext\n  def self.registered(app)\n    app.get('/x') {}\n  end\nend\n"
private BASE = "class App < Sinatra::Base\n  register Ext\nend\n"

private def extensions(files : Hash(String, String)) : Noir::SinatraExtensions
  Noir::SinatraExtensions.new(files.keys, ->(path : String) { files[path] })
end

# The apps handed to the first hook of ext.rb.
private def apps(ext : String, app : String, **others) : Array(String)
  files = {"ext.rb" => ext, "app.rb" => app}
  others.each { |name, source| files[name.to_s.sub("__", "/").sub("_ru", ".ru").sub("_rb", ".rb")] = source }
  extensions(files).targets("ext.rb", 0).map(&.app)
end

private def hook_routes(body : String, head = "def self.registered(app)", kind = "module") : Array(String)
  source = "#{kind} Ext\n#{head}\n#{body}\nend\nend"
  Noir::RubyRouteExtractor.extract(source, require_block: true, hooks: true).select(&.hook).map { |route| route.prefixes.join + route.path }
end

describe Noir::SinatraExtensions do
  it "finds the app that registers a module" do
    apps(EXT, BASE).should eq(["App"])
    apps(EXT, "class App < Sinatra::Base\nend\nApp.register Ext").should eq(["App"])
    apps(EXT, "class Base < Sinatra::Base\nend\nclass App < Base\n  register Ext\nend").should eq(["App"])
    apps(EXT, "require 'sinatra'\nregister Ext").should eq(["Sinatra::Application"])
    apps(EXT, "require 'sinatra'\nSinatra.register Ext").should eq(["Sinatra::Application"])
    apps(EXT.gsub("registered", "included"), BASE.sub("register", "helpers")).should eq(["App"])
  end

  it "keeps the files and namespaces of the calls that lead to a hook" do
    found = extensions({
      "ext.rb"   => EXT,
      "outer.rb" => "module Outer\n  def self.registered(app)\n    app.namespace('/b') { register Ext }\n  end\nend",
      "app.rb"   => "class App < Sinatra::Base\n  namespace('/a') { register Outer }\nend",
    })
    target = found.targets("ext.rb", 0).first
    target.path.should eq("app.rb")
    target.namespaces.map(&.[0]).should eq(["app.rb", "outer.rb"])
    found.live?("outer.rb").should be_true
    found.live?("app.rb").should be_true
    found.targets("app.rb", 0).should be_empty
  end

  it "finds no app when the call or the module is not sure" do
    [
      "class App < Sinatra::Base\nend",
      "class App < Sidekiq::Web\n  register Ext\nend",
      "Sidekiq::Web.register Ext",
      "class App < Sinatra::Base\n  def self.go\n    register Ext\n  end\nend",
      "class App < Sinatra::Base\n  class << self\n    register Ext\n  end\nend",
      "class App < Sinatra::Base\n  register extension\nend",
      "class App < Sinatra::Base\n  include Ext\nend",
      "App = Sinatra.new { register Ext }",
      "module Other\n  register Ext\nend",
      "#{BASE}Ext = Gone",
    ].each { |app| apps(EXT, app).should be_empty }
    apps(EXT, BASE, other_rb: EXT).should be_empty
    apps(EXT, "class Base\n  module Ext\n  end\nend\nclass App < Base\n  register Ext\nend").should be_empty
    apps(EXT.gsub("registered", "included"), "include Ext").should be_empty
  end

  it "lets files below the hook's own open its module again" do
    apps(EXT, BASE, ext__version_rb: "module Ext\n  VERSION = 1\nend").should eq(["App"])
    apps(EXT, BASE, other_rb: "module Ext\nend").should be_empty
  end

  it "keeps the classic app beside a modular one only when it runs" do
    both = "#{BASE}Sinatra.register Ext\n"
    apps(EXT, both).should eq(["App"])
    apps(EXT, "require 'sinatra'\n#{both}").should eq(["App", "Sinatra::Application"])
    apps(EXT, "require 'sinatra'\n#{both}", config_ru: "run App").should eq(["App"])
    apps(EXT, both, config_ru: "run Sinatra::Application").should eq(["App", "Sinatra::Application"])
  end

  it "leaves the classic app out when it is the only one and does not run" do
    apps(EXT, "require 'sinatra/base'\nSinatra.register Ext").should be_empty
    apps(EXT, "Sinatra.register Ext", config_ru: "run App").should be_empty
    apps(EXT, "Sinatra.register Ext", config_ru: "Sinatra::Application.set :x, 1\nrun App # not Sinatra::Application").should be_empty
    apps(EXT, "Sinatra.register Ext\nclass App < SomeGem::Base\n  register Ext\nend", config_ru: "map('/api') { run App }").should be_empty
    apps(EXT, "Sinatra.register Ext\nApi = Sinatra.new { register Ext }", config_ru: "map('/api') { run Api }").should be_empty
    apps(EXT, "Sinatra.register Ext", config_ru: "run Sinatra::Application").should eq(["Sinatra::Application"])
  end

  it "asks the nearest rackup file whether the classic app runs" do
    files = {"ext.rb" => EXT, "a/app.rb" => "Sinatra.register Ext", "config.ru" => "run Sinatra::Application", "a/config.ru" => "run App"}
    extensions(files).targets("ext.rb", 0).should be_empty
    extensions(files.reject("a/config.ru")).targets("ext.rb", 0).size.should eq(1)
  end

  it "tells when the app may be below a path in a way that is not read" do
    {
      "run App.new" => false, "map('/x') { run App.new }" => true, "map('/x') { use App }" => true, "use App\nmap('/x') { run Other }" => false,
      "run Rack::URLMap.new('/x' => App.new)" => true, "mount App, at: '/x'" => true, "run App\nmount Other, at: '/x'" => false,
      # On a builder, `self` or another router, or in a rackup file that code runs.
      "b = Rack::Builder.new\nb.map('/x') { run App }\nrun b" => true, "run(Rack::Builder.new { |b| b.map('/x') { run App } })" => true,
      "self.map('/x') { run App }" => true, "server.mount '/x', Handler, App.new" => true, "match '/x' => App, via: :all" => true,
      "class Main < Roda\n  route { |r| r.on('x') { r.run App } }\nend" => true, "run Object.const_get('App')" => true,
      "api = -> { run App }\nmap('/x', &api)" => true, "def api\n  run App\nend\nmap('/x') { api }" => true,
      # Through a variable, a builder, another name or a class that inherits from it.
      "{ '/x' => App }.each { |path, app| map(path) { run app } }" => true, "map '/x' do\n  app = App\n  run app\nend" => true,
      "run Rack::Builder.new { map('/x') { run App.new } }" => true, "run Rack::URLMap.new(apps)" => true, "api = Rack::Builder.new { run App }\nmap('/x') { run api }" => true,
      "Api = App\nmap('/x') { run Api }" => true, "run App\nb.map('/x') { run App }" => true,
      # What is not the app, or is it at `/`.
      "run App # not map('/x') { run App }\nmap('/y') { run ->(env) { env } }" => false, "use App\nmap('/x') { run app }" => false, "App.set :x, 1\nrun App" => false,
    }.each do |code, below|
      found = extensions({"web/ext.rb" => EXT, "web/app.rb" => BASE, "web/config.ru" => code})
      found.hosts(found.targets("web/ext.rb", 0).first).nil?.should eq(below)
    end
  end

  it "needs a rackup file elsewhere to run the app too" do
    {
      "map('/x') { run App.new }" => true, "map('/x') { run app }" => true, "run App" => false,
      "{ '/x' => App }.each { |path, app| map(path) { run app } }" => true, "app = App\nmap(path) { run app }" => true,
    }.each do |code, below|
      found = extensions({"lib/ext.rb" => EXT, "lib/app.rb" => BASE, "web/config.ru" => code})
      found.hosts(found.targets("lib/ext.rb", 0).first).nil?.should eq(below)
    end
    twice = extensions({"lib/ext.rb" => EXT, "lib/app.rb" => BASE, "web/app.rb" => "class App < Sinatra::Base\nend", "web/config.ru" => "run App"})
    twice.hosts(twice.targets("lib/ext.rb", 0).first).should be_nil
  end

  it "finds no app when code runs a rackup file" do
    apps(EXT, BASE, config_ru: "map('/x') { run Rack::Builder.parse_file('web/config.ru') }").should be_empty
  end

  it "finds what has the app as middleware or inherits from it" do
    {
      "class Main < Sinatra::Base\n  use App\nend" => ["Main"], "class Main < Sinatra::Base\nend\nMain.use App" => ["Main"],
      "use App" => ["Sinatra::Application"], "class Main < Sinatra::Base\n  use Other\nend" => [] of String, "class Heir < App\nend" => ["Heir"],
      "class Main < SomeGem::Base\n  use App\nend" => nil, "stack.use App" => nil, "config.middleware.use App" => nil,
      # Through a variable or a method.
      "LIST = [App]\nclass Main < Sinatra::Base\n  LIST.each { |app| use app }\nend" => nil,
      "class Main < Sinatra::Base\n  def self.with(app)\n    use app\n  end\n  with App\nend" => nil,
      "class App\n  Registry.add('/x', self)\nend" => nil,
    }.each do |code, hosts|
      found = extensions({"ext.rb" => EXT, "app.rb" => BASE, "main.rb" => code})
      found.hosts(found.targets("ext.rb", 0).first).try(&.map(&.app)).should eq(hosts)
    end
  end

  it "ends when modules register each other" do
    loop_to = ->(name : String, other : String) { "module #{name}\n  def self.registered(app)\n    app.register #{other}\n    app.get('/x') {}\n  end\nend\n" }
    apps(loop_to.call("Ext", "Two"), loop_to.call("Two", "Ext") + BASE).should eq(["App"])
  end

  it "looks a module up from the innermost scope out" do
    found = extensions({"a.rb" => "module Ext\nend\nmodule A\n  module Ext\n  end\n  class Base\n  end\nend\nclass B < A::Base\nend"})
    found.locate("Ext", ["A::App", "A"]).should eq("A::Ext")
    found.locate("::Ext", ["A"]).should eq("Ext")
    found.locate("Ext", ["C"]).should eq("Ext")
    found.locate("Gone", ["A"]).should be_nil
    found.ancestors("B").should eq(Set{"A::Base"})
  end
end

describe "Noir::RubyRouteExtractor hooks" do
  it "reads what a hook adds to the app it is handed" do
    hook_routes("app.get('/a') {}\napp.post('/b', &handler)").should eq(["/a", "/b"])
    hook_routes("base.get('/a') {}", "def Ext.included base, *rest").should eq(["/a"])
    hook_routes("app.namespace('/n') { get('/a') {}\nnamespace('/m') { get('/b') {} }\napp.get('/c') {} }").should eq(["/n/a", "/n/m/b", "/c"])
    hook_routes("app.configure { app.get('/a') {} }\n%w[x].each { |x| app.get('/b') {} }").should eq(["/a", "/b"])
  end

  it "takes only the nearest rackup files as what runs the app" do
    own = extensions({"a/ext.rb" => EXT, "a/app.rb" => BASE, "a/config.ru" => "run App"})
    own.hosts(own.targets("a/ext.rb", 0).first).should eq([] of Noir::SinatraExtensions::Target)
    other = extensions({
      "a/ext.rb"    => EXT,
      "a/app.rb"    => "#{BASE}class Main < Sinatra::Base\n  use App\nend",
      "a/config.ru" => "map('/a') { run Main }",
      "b/app.rb"    => "class App < Sinatra::Base\nend",
      "b/config.ru" => "run App",
    })
    other.hosts(other.targets("a/ext.rb", 0).first).try(&.map(&.app)).should eq(["Main"])
  end

  it "finds no app for a hook that is defined again" do
    apps(EXT.sub(/end\n\z/, "  def self.registered(app)\n    app.set :x, 1\n  end\nend\n"), BASE).should be_empty
  end

  it "leaves out calls on anything else" do
    [
      "get('/a') {}", "client.get('/a') {}", "app.helpers { get('/a') {} }", "app.before { app.get('/a') {} }",
      "app = other\napp.get('/a') {}", "all.each { |app| app.get('/a') {} }", "-> { app.get('/a') {} }",
      "def x(app)\napp.get('/a') {}\nend", "client.class_eval { get('/a') {} }", "app.configure { get('/a') {} }",
    ].each { |body| hook_routes(body).should be_empty }
    hook_routes("app.get('/a') {}", "def registered(app)").should be_empty
    hook_routes("app.get('/a') {}", "def self.setup(app)").should be_empty
    hook_routes("app.get('/a') {}", "def self.registered(*app)").should be_empty
    hook_routes("app.get('/a') {}", kind: "class").should be_empty
    hook_routes("def registered(app)\napp.get('/a') {}\nend", "class << self").should eq(["/a"])
    hook_routes("private\ndef registered(app)\napp.get('/a') {}\nend", "class << self").should be_empty
  end

  it "leaves out what starts with something unknown" do
    hook_routes("app.get(\"\#{at}/x\") {}\napp.namespace(\"\#{at}\") { get('/a') {} }\napp.get(\"/b/\#{id}\") {}").should eq(["/b/{id}"])
  end

  it "leaves out what is in a namespace that is not read" do
    source = "module Ext\ndef self.registered(app)\napp.namespace(*at) { get('/a') {} }\napp.namespace(host: 'x') { get('/b') {} }\nend\nend"
    view = Noir::RubyConstantTable.new.view("ext.rb", Noir::RubySourceIndex.parse(source).scopes)
    Noir::RubyRouteExtractor.extract(source, view: view, hooks: true).map(&.path).should eq(["/b"])
  end

  it "reads no hook unless asked to" do
    source = "#{EXT}get('/plain') {}"
    Noir::RubyRouteExtractor.extract(source).map(&.path).should eq(["/plain"])
    Noir::RubyRouteExtractor.extract(source, hooks: true).map { |route| {route.path, route.hook} }.should eq([{"/x", 0}, {"/plain", nil}])
  end
end

describe "Noir::RubySourceIndex.uncommented" do
  it "leaves out comments only" do
    source = "# App\nclass App; end\nrun App # é App\n=begin\nApp\n=end\nx = 'App' \"\#{App}\" << Apps"
    Noir::RubySourceIndex.uncommented(source).scan(/\bApp\b/).size.should eq(4)
    Noir::RubySourceIndex.uncommented("a = 1").should eq("a = 1")
  end
end
