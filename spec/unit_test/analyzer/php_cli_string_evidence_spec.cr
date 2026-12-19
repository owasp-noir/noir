require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/cli"

describe Analyzer::Php::Cli do
  it "ignores CLI evidence that appears only inside a PHP string" do
    locator = CodeLocator.instance
    locator.clear_all
    locator.register_file("/repo/index.php", <<-'PHP')
      <?php
      $documentation = "getopt('ab')";
      PHP

    Analyzer::Php::Cli.new(create_test_options).analyze.should be_empty
  ensure
    CodeLocator.instance.clear_all
  end
end
