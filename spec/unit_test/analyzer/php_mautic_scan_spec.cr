require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/mautic"

class MauticScanSpecHarness < Analyzer::Php::Mautic
  def candidates : Array(String)
    scan_target_files
  end
end

describe Analyzer::Php::Mautic do
  it "scans only bundle route config files" do
    locator = CodeLocator.instance
    locator.clear_all
    route_config = "/repo/plugins/FooBundle/Config/config.php"
    locator.register_path(route_config)
    locator.register_path("/repo/src/config/config.php")
    locator.register_path("/repo/plugins/FooBundle/Config/services.php")

    MauticScanSpecHarness.new(create_test_options).candidates.should eq([route_config])
  ensure
    CodeLocator.instance.clear_all
  end
end
