require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/codeigniter"

private def codeigniter_routes(source : String) : Array(Tuple(String, String, Array(String)))
  dir = File.tempname("noir_codeigniter_regex")
  path = File.join(dir, "app/Config/Routes.php")
  Dir.mkdir_p(File.dirname(path))
  File.write(path, "<?php\n#{source}")
  Analyzer::Php::CodeIgniter.new(create_test_options).analyze_file(path)
    .map { |endpoint| {endpoint.url, endpoint.kind, endpoint.params.map(&.name)} }
ensure
  FileUtils.rm_rf(dir) if dir
end

describe "CodeIgniter regex routes" do
  it "marks only a pattern it cannot decode as a regex" do
    codeigniter_routes(<<-'PHP').should eq([
      $routes->get('a/([a-z]+)', 'A::b/$1');
      $routes->get('b/(\d+)|c', 'A::c/$1');
      $routes->resource('d/([a-z])\1', ['only' => ['show']]);
      PHP
      {"/a/{p1}", "", ["p1"]},
      {"/b/(\\d+)|c", "regex", [] of String},
      {"/d/([a-z])\\1/{id}", "regex", ["id"]},
    ])
  end

  it "decodes a path that is evaluated, in single and double quotes" do
    codeigniter_routes(<<-'PHP').should eq([
      const API = 'api/([a-z]+)';
      $area = 'area';
      $routes->get(API . '/(\\d+)', 'A::b/$1/$2');
      $routes->get("$area/(\\d+)$", 'A::c/$1');
      PHP
      {"/api/{p1}/{p2}", "", ["p1", "p2"]},
      {"/area/{p1}", "", ["p1"]},
    ])
  end

  it "keeps routes as written under a group prefix that is a regex" do
    codeigniter_routes(<<-'PHP').should eq([
      $routes->group('api/([a-z]{2})', static function ($routes) {
          $routes->get('x/(:num)', 'A::b/$1/$2');
          $routes->resource('photos', ['only' => ['show']]);
          $routes->group('in', static function ($routes) { $routes->get('y', 'A::c'); });
      });
      $routes->group('plain/(:num)', static function ($routes) {
          $routes->get('z/(\d+)', 'A::d/$1/$2');
      });
      PHP
      {"/api/([a-z]{2})/in/y", "regex", [] of String},
      {"/api/([a-z]{2})/x/{num}", "regex", ["num"]},
      {"/api/([a-z]{2})/photos/{id}", "regex", ["id"]},
      {"/plain/{num}/z/{p1}", "", ["num", "p1"]},
    ])
  end

  it "does not read the brackets of an interpolated expression as regex" do
    codeigniter_routes(<<-PHP).should eq([
      $routes->get("a/{$cfg->paths[0]}/(:num)", 'A::b');
      $routes->get("b/$arr[admin]/(:num)", 'A::b');
      $routes->get("c/$arr[0]/(:num)", 'A::b');
      $routes->get("d/{$cfg->slug()}/(:num)", 'A::b');
      $routes->get("e/{$cfg?->admin}/(:num)", 'A::b');
      PHP
      {"/a/{{cfg}->paths[0]}/{num}", "", ["cfg", "num"]},
      {"/b/{arr}[admin]/{num}", "", ["arr", "num"]},
      {"/c/{arr}[0]/{num}", "", ["arr", "num"]},
      {"/d/{{cfg}->slug()}/{num}", "", ["cfg", "num"]},
      {"/e/{{cfg}?->admin}/{num}", "", ["cfg", "num"]},
    ])
  end

  it "keeps an interpolated path as it was" do
    codeigniter_routes(<<-PHP).should eq([
      $routes->get("x/{$cfg->base}/y", 'A::b');
      $routes->get("$area/(:num)/", 'A::c');
      PHP
      {"/x/{{cfg}->base}/y", "", ["cfg"]},
      {"/{area}/{num}/", "", ["area", "num"]},
    ])
  end
end
