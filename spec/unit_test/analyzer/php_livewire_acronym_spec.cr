require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/livewire"

private def livewire_acronym_urls(source : String) : Array(String)
  dir = File.tempname("noir_livewire_acronym")
  path = File.join(dir, "app", "Livewire", "API", "XMLParser.php")
  Dir.mkdir_p(File.dirname(path))
  File.write(path, source)
  Analyzer::Php::Livewire.new(create_test_options).analyze_file(path).map(&.url)
ensure
  FileUtils.rm_rf(dir) if dir
end

describe Analyzer::Php::Livewire do
  it "keeps uppercase runs together in component names" do
    livewire_acronym_urls(<<-'PHP').should eq(["/livewire/update#api.xml-parser.parse"])
      <?php
      namespace App\Livewire\API;
      use Livewire\Component;

      class XMLParser extends Component {
          public function parse() {}
      }
      PHP
  end
end
