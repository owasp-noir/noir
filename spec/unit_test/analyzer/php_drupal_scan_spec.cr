require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/drupal"

class DrupalScanSpecHarness < Analyzer::Php::Drupal
  def candidates : Array(String)
    scan_target_files
  end
end

describe Analyzer::Php::Drupal do
  it "scans route YAML and PHP controller files only" do
    locator = CodeLocator.instance
    locator.clear_all
    route_yaml = "/repo/modules/custom/demo/demo.routing.yml"
    route_yaml_long = "/repo/modules/custom/demo/demo.routing.yaml"
    controller = "/repo/modules/custom/demo/src/Controller/DemoController.php"
    [
      controller,
      route_yaml_long,
      "/repo/modules/custom/demo/demo.services.yml",
      route_yaml,
      "/repo/modules/custom/demo/demo.info.yml",
    ].each { |path| locator.register_path(path) }

    DrupalScanSpecHarness.new(create_test_options).candidates.should eq([route_yaml, route_yaml_long, controller])
  ensure
    CodeLocator.instance.clear_all
  end
end
