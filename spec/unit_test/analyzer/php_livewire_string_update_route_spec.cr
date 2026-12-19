require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/livewire"

describe Analyzer::Php::Livewire do
  it "does not move the update endpoint for route text inside a string" do
    locator = CodeLocator.instance
    locator.clear_all
    locator.register_file("/repo/composer.json", "{}")
    locator.register_file("/repo/app/Livewire/EditPost.php", <<-PHP)
      <?php
      namespace App\\Livewire;
      use Livewire\\Component;
      class EditPost extends Component {
          public function save() {}
      }
      PHP
    locator.register_file("/repo/app/Providers/AppServiceProvider.php", <<-PHP)
      <?php
      $docs = "Livewire::setUpdateRoute(function () { Route::post('/ghost'); });";
      PHP

    endpoints = Analyzer::Php::Livewire.new(create_test_options).analyze
    endpoints.map(&.url).should eq(["/livewire/update#edit-post.save"])
  ensure
    CodeLocator.instance.clear_all
  end
end
