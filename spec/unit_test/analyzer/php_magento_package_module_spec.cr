require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/magento"

describe Analyzer::Php::Magento do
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
