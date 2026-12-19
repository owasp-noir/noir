require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/magento"

class MagentoScanSpecHarness < Analyzer::Php::Magento
  def candidates : Array(String)
    scan_target_files
  end
end

describe Analyzer::Php::Magento do
  it "scans only web API XML and controller PHP files" do
    locator = CodeLocator.instance
    locator.clear_all
    controller = "/repo/app/code/Vendor/Module/Controller/Index.php"
    webapi = "/repo/app/code/Vendor/Module/etc/webapi.xml"
    [
      controller,
      webapi,
      "/repo/app/code/Vendor/Module/Model/Product.php",
      "/repo/app/code/Vendor/Module/etc/routes.xml",
      "/repo/app/code/Vendor/Module/etc/module.xml",
      "/repo/app/code/Vendor/Module/etc/di.xml",
    ].each { |path| locator.register_path(path) }

    MagentoScanSpecHarness.new(create_test_options).candidates.should eq([controller, webapi])
  ensure
    CodeLocator.instance.clear_all
  end

  it "resolves package module controllers using etc/module.xml" do
    root = File.expand_path("spec/functional_test/fixtures/php/magento")
    module_root = File.join(root, "packages", "magento", "module-catalog")
    files = [
      File.join(module_root, "etc", "module.xml"),
      File.join(module_root, "etc", "frontend", "routes.xml"),
      File.join(module_root, "Controller", "Product", "View.php"),
    ]
    locator = CodeLocator.instance
    locator.clear_all
    files.each { |path| locator.register_path(path) }
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(root)])

    Analyzer::Php::Magento.new(options).analyze.map { |endpoint| "#{endpoint.method} #{endpoint.url}" }
      .should contain("GET /catalog/product/view")
  ensure
    CodeLocator.instance.clear_all
  end
end
