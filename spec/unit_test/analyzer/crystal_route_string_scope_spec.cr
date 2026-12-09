require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/crystal/amber"
require "../../../src/analyzer/analyzers/crystal/grip"
require "../../../src/analyzer/analyzers/crystal/http"
require "../../../src/analyzer/analyzers/crystal/kemal"

describe "Crystal route strings" do
  it "ignores route-shaped documentation in the shared and framework-specific matchers" do
    amber = Analyzer::Crystal::Amber.new(create_test_options)
    amber_endpoint = amber.line_to_endpoint(
      %(message = "Example: get '/amber-ghost', ApplicationController, :show"; get "/real", ApplicationController, :index)
    )
    amber_endpoint.method.should eq("GET")
    amber_endpoint.url.should eq("/real")

    kemal = Analyzer::Crystal::Kemal.new(create_test_options)
    kemal.line_to_endpoint(%(message = "Example: get '/kemal-ghost' do")).method.should be_empty

    router_endpoint = kemal.router_line_to_endpoint(
      %(message = "Example: api.get '/router-ghost' do"),
      Set{"api"}
    ).first
    router_endpoint.method.should be_empty

    grip = Analyzer::Crystal::Grip.new(create_test_options)
    grip.line_to_endpoint(%(message = "Example: get '/grip-ghost'"), [] of String).method.should be_empty
  end

  it "ignores request path comparisons inside strings while keeping real HTTP routes" do
    temp_dir = File.tempname("crystal_http_quoted_route")
    Dir.mkdir_p(temp_dir)
    temp_file = File.join(temp_dir, "server.cr")
    File.write(temp_file, <<-CRYSTAL)
      doc = "context.request.path == '/http-ghost'"
      server = HTTP::Server.new do |context|
        if context.request.method == "POST" && context.request.path == "/real"
          context.response.print "ok"
        end
      end
      CRYSTAL

    endpoints = Analyzer::Crystal::Http.new(create_test_options).analyze_file(temp_file)
    endpoints.map { |endpoint| "#{endpoint.method} #{endpoint.url}" }.should eq(["POST /real"])
  ensure
    FileUtils.rm_rf(temp_dir) if temp_dir
  end
end
