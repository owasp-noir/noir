require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/hyperf"

private def hyperf_attribute_routes(source : String) : Array(String)
  path = File.tempname("noir_hyperf_prefix", ".php")
  File.write(path, source)
  Analyzer::Php::Hyperf.new(create_test_options).analyze_file(path)
    .map { |endpoint| "#{endpoint.method} #{endpoint.url}" }.sort!
ensure
  File.delete(path) if path && File.exists?(path)
end

describe Analyzer::Php::Hyperf do
  it "ignores procedural route calls inside PHP strings" do
    hyperf_attribute_routes(<<-PHP).should eq(["GET /real"])
      <?php
      $example = "Router::get('/ghost', handler)";
      Router::get('/real', handler);
      PHP
  end

  it "ignores mapping attributes inside PHP strings" do
    hyperf_attribute_routes(<<-PHP).should be_empty
      <?php
      $example = "#[GetMapping(path: '/ghost')]";
      PHP
  end

  it "keeps character offsets when mapping text follows Unicode literals" do
    prefix = "界" * 100
    source = "<?php\n$example = \"#{prefix} #[GetMapping(path: '/ghost')]\";"
    hyperf_attribute_routes(source).should be_empty
  end

  it "keeps a controller prefix across a docblock and final modifier" do
    hyperf_attribute_routes(<<-PHP).should eq(["GET /api/ping"])
      <?php
      use HyperfHttpServerAnnotationController;
      use HyperfHttpServerAnnotationGetMapping;

      #[Controller(prefix: '/api')]
      /** Controller documentation. */
      final class PingController {
          #[GetMapping(path: '/ping')]
          public function ping() {}
      }
      PHP
  end

  it "keeps a controller prefix across blank lines" do
    hyperf_attribute_routes(<<-PHP).should eq(["GET /api/status"])
      <?php
      #[Controller(prefix: '/api')]


      class StatusController {
          #[GetMapping(path: '/status')]
          public function status() {}
      }
      PHP
  end

  it "keeps controller prefixes after multibyte comments" do
    comment = "界" * 100
    source = "<?php\n// #{comment}\n#[Controller(prefix: '/api')]\nclass PingController {\n  #[GetMapping(path: '/ping')]\n  public function ping() {}\n}"
    hyperf_attribute_routes(source).should eq(["GET /api/ping"])
  end
end
