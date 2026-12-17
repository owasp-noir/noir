require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/api_platform"

describe Analyzer::Php::ApiPlatform do
  it "reads a fully qualified operation attribute without an import" do
    path = File.tempname("api_platform_fqcn", ".php")
    File.write(path, <<-PHP)
      <?php
      namespace App\\Entity;
      #[\\ApiPlatform\\Metadata\\GetCollection(uriTemplate: '/direct')]
      final class Direct {}
      PHP

    found = Analyzer::Php::ApiPlatform.new(create_test_options).analyze_file(path)
    found.map { |endpoint| {endpoint.method, endpoint.url} }.should eq([{"GET", "/direct"}])
  ensure
    File.delete(path) if path && File.exists?(path)
  end
end
