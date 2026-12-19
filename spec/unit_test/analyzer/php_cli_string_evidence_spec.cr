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

  it "ignores request-shaped input reads inside PHP strings" do
    locator = CodeLocator.instance
    locator.clear_all
    locator.register_file("/repo/command.php", <<-'PHP')
      <?php
      getopt('a');
      $documentation = "$argv[2] getenv('SECRET') $_ENV['TOKEN']";
      PHP

    endpoints = Analyzer::Php::Cli.new(create_test_options).analyze
    endpoints.size.should eq(1)
    endpoints.first.params.map(&.name).should eq(["a"])
  ensure
    CodeLocator.instance.clear_all
  end

  it "ignores Artisan signatures inside PHP strings" do
    locator = CodeLocator.instance
    locator.clear_all
    locator.register_file("/repo/app/Console/PublishCommand.php", <<-'PHP')
      <?php
      class PublishCommand extends Command {
          protected $signature = 'publish {post}';
          private $documentation = "protected $signature = 'ghost {secret}'";
      }
      PHP

    endpoints = Analyzer::Php::Cli.new(create_test_options).analyze
    endpoints.map(&.url).should eq(["cli://Console/publish"])
    endpoints.first.params.map(&.name).should eq(["post"])
  ensure
    CodeLocator.instance.clear_all
  end
end
