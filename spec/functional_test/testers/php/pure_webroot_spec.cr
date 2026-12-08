require "file_utils"
require "../../func_spec.cr"

# Regression guard for #2358.
#
# `php_pure` used to emit a pseudo-endpoint for EVERY `.php` file, so a
# framework scan filled up with paths that are not web-reachable
# (`/config/app.php`, `/app/Models/User.php`). The workaround was to drop the
# analyzer entirely whenever a framework was detected — which also lost a
# legacy script sitting inside the document root, the one place it really is
# reachable.
#
# The fixture is the shape that broke: a composer-managed project with a
# `public/` document root, a legacy script inside it, and superglobal-carrying
# files outside it. `src/Internal.php` and `config/app.php` both reference
# `$_GET`/`$_POST` on purpose — carrying params must not be enough to make a
# file an endpoint when it cannot be served.
expected_endpoints = [
  Endpoint.new("/index.php", "GET", [
    Param.new("page", "", "query"),
  ]),
  Endpoint.new("/legacy-upload.php", "GET", [
    Param.new("user_id", "", "query"),
  ]),
  Endpoint.new("/legacy-upload.php", "POST", [
    Param.new("doc", "", "file"),
    Param.new("token", "", "form"),
  ]),
]

tester = FunctionalTester.new("fixtures/php/pure_webroot/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints)
tester.perform_tests

it "does not emit files outside the document root", tags: "functional" do
  urls = tester.app.endpoints.map(&.url)

  # Both carry superglobals; neither is servable.
  urls.should_not contain("/src/Internal.php")
  urls.should_not contain("/config/app.php")

  # URLs resolve against `public/`, not the scan base.
  urls.should_not contain("/public/index.php")
end

it "keeps served PHP scripts with Laravel-like routing text", tags: "functional" do
  root = File.tempname("php_served_routes")
  begin
    Dir.mkdir_p(File.join(root, "public/routes"))
    Dir.mkdir_p(File.join(root, "routes"))
    File.write(File.join(root, "public/index.php"), "<?php echo 'home';")
    File.write(File.join(root, "public/routes/web.php"), <<-'PHP')
      <?php
      use Illuminate\Support\Facades\Route;
      Route::get('/example', fn () => 'example');
      PHP
    File.write(File.join(root, "routes/api.php"), <<-'PHP')
      <?php
      use Illuminate\Support\Facades\Route;
      // Route::get('/example', fn () => 'example');
      echo 'standalone';
      PHP

    tester = FunctionalTester.new("served PHP scripts", nil, nil, {
      "base"       => YAML::Any.new([YAML::Any.new(root)]),
      "only_techs" => YAML::Any.new("php_pure"),
    })
    tester.endpoints.map(&.url).sort!.should eq %w[/index.php /routes/api.php /routes/web.php]
  ensure
    FileUtils.rm_rf(root)
  end
end
