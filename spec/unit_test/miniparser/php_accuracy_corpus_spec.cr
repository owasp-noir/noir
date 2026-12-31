require "spec"
require "../../support/php_accuracy_corpus"

describe "PHP labeled accuracy corpus" do
  Noir::PhpAccuracyCorpus::CASES.each do |sample|
    it sample.label do
      Noir::PhpAccuracyCorpus.actual(sample).should eq(sample.expected.sort)
    end
  end
end
