require "file_utils"
require "../../../../spec_helper"
require "../../../../../src/models/code_locator"
require "../../../../../src/analyzer/analyzers/javascript/fastify"

private def with_fastify_file(content : String, &)
  dir = File.tempname("fastify_url_spec")
  Dir.mkdir_p(dir)
  path = File.join(dir, "app.js")
  File.write(path, content)
  locator = CodeLocator.instance
  locator.clear_all
  locator.register_file(path, content)
  begin
    yield path
  ensure
    locator.clear_all
    FileUtils.rm_rf(dir)
  end
end

describe "Fastify route url handling" do
  options = create_test_options

  it "accepts string literals and template literals without substitutions" do
    content = <<-JS
      const fastify = require('fastify')();
      fastify.route({ method: 'GET', url: '/literal', handler: async () => ({}) });
      fastify.route({ method: 'POST', url: `/template_clean`, handler: async () => ({}) });
      JS
    with_fastify_file(content) do |path|
      opts = options.dup
      opts["base"] = YAML::Any.new([YAML::Any.new(File.dirname(path))])
      endpoints = Analyzer::Javascript::Fastify.new(opts).analyze
      endpoints.map(&.url).sort!.should eq(["/literal", "/template_clean"])
    end
  end

  it "resolves complete paths from literals and local constants" do
    content = <<-JS
      const fastify = require('fastify')();
      const base = "/dynamic";
      fastify.route({ method: 'GET', url: '/' + 'x', handler: async () => ({}) });
      fastify.route({ method: 'GET', url: base, handler: async () => ({}) });
      fastify.route({ method: 'GET', url: base + '/tail', handler: async () => ({}) });
      JS
    with_fastify_file(content) do |path|
      opts = options.dup
      opts["base"] = YAML::Any.new([YAML::Any.new(File.dirname(path))])
      endpoints = Analyzer::Javascript::Fastify.new(opts).analyze
      endpoints.map(&.url).sort!.should eq(["/dynamic", "/dynamic/tail", "/x"])
    end
  end

  it "does not emit partial prefixes for runtime values" do
    content = <<-JS
      const fastify = require('fastify')();
      const id = process.env.USER_ID;
      fastify.route({ method: 'GET', url: '/users/' + id, handler: async () => ({}) });
      fastify.route({ method: 'GET', url: `/template/${id}`, handler: async () => ({}) });
      JS
    with_fastify_file(content) do |path|
      opts = options.dup
      opts["base"] = YAML::Any.new([YAML::Any.new(File.dirname(path))])
      endpoints = Analyzer::Javascript::Fastify.new(opts).analyze
      endpoints.should be_empty
    end
  end
end
