require "file_utils"
require "../../spec_helper"
require "../../../src/utils/http_symbols"
require "../../../src/analyzer/analyzers/php/laminas"

private def laminas_config_methods(source : String) : Array(String)
  dir = File.tempname("noir_laminas_methods")
  path = File.join(dir, "config", "routes.php")
  Dir.mkdir_p(File.dirname(path))
  File.write(path, source)
  Analyzer::Php::Laminas.new(create_test_options).analyze_file(path)
    .map { |endpoint| "#{endpoint.method} #{endpoint.url}" }.sort!
ensure
  FileUtils.rm_rf(dir) if dir
end

describe Analyzer::Php::Laminas do
  it "matches complete HTTP method tokens in route options" do
    laminas_config_methods(<<-PHP).should eq(["GET /items", "PATCH /updates", "POST /constant"])
      <?php
      return ['router' => ['routes' => [
          'items' => ['options' => ['route' => '/items', 'methods' => ['POSTER', 'GET']]],
          'updates' => ['options' => ['route' => '/updates', 'methods' => ['HTTP_METHOD_ANYTHING', 'PATCH']]],
          'constant' => ['options' => ['route' => '/constant', 'methods' => [Request::METHOD_POST]]],
      ]]];
      PHP
  end
end
