require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/thinkphp"

class ThinkPHPScanSpecHarness < Analyzer::Php::ThinkPHP
  def candidates : Array(String)
    scan_target_files
  end
end

describe Analyzer::Php::ThinkPHP do
  it "scans route definitions and controller files only" do
    locator = CodeLocator.instance
    locator.clear_all
    expected = [
      "/repo/app/shop/route/app.php",
      "/repo/app/admin/controller/User.php",
      "/repo/config/route.php",
    ]
    (expected + [
      "/repo/app/Service/UserService.php",
      "/repo/application/config/database.php",
    ]).each { |path| locator.register_file(path, "<?php") }

    ThinkPHPScanSpecHarness.new(create_test_options).candidates.should eq(expected)
  ensure
    CodeLocator.instance.clear_all
  end
end
