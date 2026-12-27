require "spec"
require "../../../src/miniparsers/js_route_imports"

private def router_bindings(source)
  result = [] of String
  Noir::JSRouteImports.each(source) do |local, file, exported|
    result << "#{local}:#{file}:#{exported}"
  end
  result
end

describe Noir::JSRouteImports do
  it "preserves both bindings in mixed clauses" do
    router_bindings(<<-JS).should eq(["primary:./list:", "admin:./list:router", "report:./list:report", "base:./service:", "api:./service:"])
      import primary, { router as admin, report } from './list';
      import base, * as api from './service';
      JS
  end
end
