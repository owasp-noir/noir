require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/laravel"

private def laravel_bootstrap_health_routes(source : String) : Array(String)
  dir = File.tempname("noir_laravel_health")
  path = File.join(dir, "bootstrap", "app.php")
  Dir.mkdir_p(File.dirname(path))
  File.write(path, source)
  Analyzer::Php::Laravel.new(create_test_options).analyze_file(path)
    .select(&.url.in?("/up", "/nested", "/other"))
    .map { |endpoint| "#{endpoint.method} #{endpoint.url}" }.sort!
ensure
  FileUtils.rm_rf(dir) if dir
end

describe Analyzer::Php::Laravel do
  it "does not read health from a later unrelated call" do
    laravel_bootstrap_health_routes(<<-PHP).should be_empty
      <?php
      $app = Application::configure()->withRouting(web: __DIR__.'/../routes/web.php');
      registerStatus(health: '/other');
      PHP
  end

  it "reads only top-level health arguments in withRouting" do
    laravel_bootstrap_health_routes(<<-PHP).should eq(["GET /up"])
      <?php
      $app = Application::configure()->withRouting(
          then: function () { registerStatus(health: '/nested'); },
          health: '/up',
      );
      PHP
  end
end
