require "../../func_spec.cr"

# The routes of the fixture are asserted in nestjs_router_module_tables_spec.yml.
tester = FunctionalTester.new("fixtures/typescript/nestjs_router_module_tables/", nil, [] of Endpoint)

describe "nestjs_router_module_tables route resolution", tags: "functional" do
  it "leaves a runtime path and a module mounted by two calls unresolved" do
    open = tester.endpoints.select(&.resolution).map(&.url).sort!
    open.should eq(["/api/env/ping", "/api/paths/ping", "/api/twice/ping"])
  end
end

describe "nestjs_router_module_unread_call route resolution", tags: "functional" do
  it "leaves modules that an unread call may mount unresolved" do
    unread = FunctionalTester.new("fixtures/typescript/nestjs_router_module_unread_call/", nil, [] of Endpoint)
    open = unread.endpoints.select(&.resolution).map(&.url).sort!
    open.should eq(["/called/ping", "/kid/ping", "/mapped/ping", "/pushed/ping", "/spread/ping", "/third/ping"])
  end
end
