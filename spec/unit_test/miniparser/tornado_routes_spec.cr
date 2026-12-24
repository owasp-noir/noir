require "spec"
require "../../../src/miniparsers/tornado_routes"

describe Noir::TornadoRoutes do
  it "reads only registered tables and preserves regexes and handler locations" do
    source = <<-'PY'
      example = "(r'/fake', Fake)"
      other = [("/ignored", Other)]
      routes = [(r"/items/(\d+)", Items), url("/tree/%s" % GROUP, pkg.Group)]
      app = Application(handlers=routes)
      app.add_handlers(".*", [URLSpec(r"/health", Health)])
      PY
    routes = Noir::TornadoRoutes.extract(source)
    routes.map(&.pattern).should eq([%q(/items/(\d+)), "/tree/%s", "/health"])
    routes.map(&.row).should eq([2, 2, 4])
    routes[1].format.should eq("GROUP")
    routes[1].handler.should eq("pkg.Group")
  end
end
