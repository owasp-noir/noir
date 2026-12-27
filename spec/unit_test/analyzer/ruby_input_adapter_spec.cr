require "../../spec_helper"
require "../../../src/analyzer/analyzers/ruby/sinatra"
require "../../../src/analyzer/analyzers/ruby/padrino"
require "../../../src/analyzer/analyzers/ruby/roda"
require "../../../src/analyzer/analyzers/ruby/webrick"

%w[sinatra padrino roda webrick].each do |framework|
  describe "Ruby #{framework} input fixture adapter" do
    it "matches every expected route and input through the real adapter" do
      fixture = File.expand_path("../../functional_test/fixtures/ruby/#{framework}_input_provenance", __DIR__)
      tester = File.expand_path("../../functional_test/testers/ruby/#{framework}_input_provenance_spec.yml", __DIR__)
      data = YAML.parse(File.read(tester))
      options = create_test_options
      options["base"] = YAML::Any.new([YAML::Any.new(fixture)])
      locator = CodeLocator.instance
      locator.reset_files
      Noir::ExtractionResultCache.clear_all
      Dir.glob(File.join(fixture, "**", "*.rb")).sort!.each { |path| locator.register_file(path, File.read(path)) }
      analyzer = case framework
                 when "sinatra" then Analyzer::Ruby::Sinatra.new(options)
                 when "padrino" then Analyzer::Ruby::Padrino.new(options)
                 when "roda"    then Analyzer::Ruby::Roda.new(options)
                 else                Analyzer::Ruby::Webrick.new(options)
                 end
      endpoints = locator.with_scan_files { analyzer.analyze }.not_nil!
      actual = endpoints.to_h do |endpoint|
        { {endpoint.method, endpoint.url}, endpoint.params.map { |param| {param.name, param.param_type} }.sort! }
      end
      expected = data["endpoints"].as_a.to_h do |endpoint|
        params = endpoint["params"]?.try(&.as_a.map { |param| {param["name"].as_s, param["type"].as_s} }.sort!) || [] of Tuple(String, String)
        { {endpoint["method"].as_s, endpoint["url"].as_s}, params }
      end
      endpoints.size.should eq(data["counts"]["endpoints"].as_i)
      actual.should eq(expected)
    ensure
      CodeLocator.instance.reset_files
    end
  end
end
