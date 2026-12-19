require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/laravel"

class LaravelScanSpecHarness < Analyzer::Php::Laravel
  def candidates : Array(String)
    scan_target_files
  end
end

describe Analyzer::Php::Laravel do
  it "scans route files, providers, bootstrap routing, and controllers" do
    locator = CodeLocator.instance
    locator.clear_all
    expected = [
      "/repo/routes/web.php",
      "/repo/modules/Shop/Routes/api.php",
      "/repo/app/Providers/Route.php",
      "/repo/bootstrap/app.php",
      "/repo/app/Http/Controllers/HealthController.php",
    ]
    (expected + [
      "/repo/app/Services/HealthService.php",
      "/repo/vendor/acme/Widget.php",
    ]).each { |path| locator.register_file(path, "<?php") }

    LaravelScanSpecHarness.new(create_test_options).candidates.should eq(expected)
  ensure
    CodeLocator.instance.clear_all
  end
end
