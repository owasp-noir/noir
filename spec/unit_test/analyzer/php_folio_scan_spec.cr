require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/folio"

class FolioScanSpecHarness < Analyzer::Php::Folio
  def candidates : Array(String)
    scan_target_files
  end
end

describe Analyzer::Php::Folio do
  it "scans Blade page templates in the endpoint pass" do
    locator = CodeLocator.instance
    locator.clear_all
    first = "/repo/resources/views/pages/home.blade.php"
    nested = "/repo/resources/views/pages/docs/index.blade.php"
    [
      "/repo/app/Providers/FolioServiceProvider.php",
      first,
      "/repo/resources/views/pages/home.php",
      nested,
    ].each { |path| locator.register_file(path, "<?php") }

    FolioScanSpecHarness.new(create_test_options).candidates.should eq([first, nested])
  ensure
    CodeLocator.instance.clear_all
  end
end
