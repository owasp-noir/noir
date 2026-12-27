require "../../spec_helper"
require "../../support/detector_rules"
require "../../../src/detector/detector"

describe "detector rule examples" do
  it "embeds every detector without its examples" do
    expected = {} of String => YAML::Any
    Noir::DetectorRules.each_definition(DetectorRuleFixtures::SOURCES) do |name, rule|
      rule.as_h.delete(YAML::Any.new("examples"))
      expected[name] = rule
    end
    actual = {} of String => YAML::Any
    Noir::DetectorRules.each_definition { |name, rule| actual[name] = rule }
    actual.should eq(expected)
  end

  registry = build_detector_list(create_test_options).index_by(&.name)
  Noir::DetectorRules.each_definition(DetectorRuleFixtures::SOURCES) do |name, rule|
    detector = registry[rule["key"].as_s]
    examples = rule["examples"]
    Noir::DetectorRules.check_keys(examples, %w[match no_match applicable inapplicable])

    describe name do
      %w[match no_match].each do |group|
        cases = examples[group].as_a
        cases.each_with_index(1) do |sample, index|
          Noir::DetectorRules.check_keys(sample, %w[path content])
          path = sample["path"].as_s
          it "#{group} #{index} (#{path})" do
            detector.applicable?(path).should be_true if group == "match"
            detector.detect(path, sample["content"].as_s).should eq(group == "match")
          end
        end
      end

      %w[applicable inapplicable].each do |group|
        next unless paths = examples[group]?
        paths.as_a.each do |path|
          it "#{group} (#{path})" do
            detector.applicable?(path.as_s).should eq(group == "applicable")
          end
        end
      end
    end
  end
end
