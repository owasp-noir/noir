require "spec"
require "../../../src/miniparsers/rust_cfg"

describe Noir::RustCfg do
  describe ".test_only_attribute?" do
    it "evaluates boolean literals without interpreting raw flags or quoted values" do
      ["false", "not(true)", "any(false, test)", "all(unix, false)"].each do |predicate|
        Noir::RustCfg.test_only_attribute?("#[cfg(#{predicate})]").should be_true, predicate
      end
      ["true", "not(false)", "r#false", "not(r#true)", "any(test, true)", %q(feature = "false")].each do |predicate|
        Noir::RustCfg.test_only_attribute?("#[cfg(#{predicate})]").should be_false, predicate
      end
    end

    it "evaluates nested predicates with test disabled and features unknown" do
      ["test", "all(test,unix)", "any(test,all(test,unix))", "not(not(test))", "any()"].each do |predicate|
        Noir::RustCfg.test_only_attribute?("#[cfg(#{predicate})]").should be_true
      end
      ["unix", "not(test)", "any(test,unix)", "all()", "all(feature=\"test\")"].each do |predicate|
        Noir::RustCfg.test_only_attribute?("#[cfg(#{predicate})]").should be_false
      end
    end

    it "accepts an optional trailing comma on the cfg predicate" do
      Noir::RustCfg.test_only_attribute?("#[cfg(test,)]").should be_true
    end

    it "keeps commas and quotes in raw configuration strings opaque" do
      Noir::RustCfg.test_only_attribute?(%q(#[cfg(all(feature = r#"value", test, "tail"#))])).should be_false
    end

    it "accepts raw configuration strings before a real test predicate" do
      Noir::RustCfg.test_only_attribute?(%q(#[cfg(all(feature = r##"value"#,()"##, test))])).should be_true
    end

    it "accepts comments and trailing commas between nested predicates" do
      Noir::RustCfg.test_only_attribute?("# /* a */ ![cfg(all(/* outer /* inner */ */ test, unix,),)] // end").should be_true
    end

    it "requires the complete attribute to be valid before excluding code" do
      ["#[cfg(all(test unix))]", "#[cfg(all(test,,unix))]", "#[cfg(all(test,feature=))]",
       "#[cfg(all(test,feature=123))]", "#[cfg(all(test,custom(unix)))]",
       "#[cfg(test)] trailing", "#[cfg(all(test,))", "#[cfg(not(test,test))]",
       "#[cfg(test)] /* unfinished", "#[cfg(all(test, feature = \"unterminated))]"].each do |attribute|
        Noir::RustCfg.test_only_attribute?(attribute).should be_false, attribute
      end
    end

    it "treats key-value options as unknown even when named test" do
      Noir::RustCfg.test_only_attribute?(%q(#[cfg(test = "true")])).should be_false
    end

    it "does not confuse a raw identifier with a raw string" do
      Noir::RustCfg.test_only_attribute?("#[cfg(r#test)]").should be_true
    end

    it "bounds nesting without excluding code on an incomplete analysis" do
      attribute = "#[cfg(" + "all(" * 512 + "test" + ")" * 512 + ")]"
      Noir::RustCfg.test_only_attribute?(attribute).should be_false
    end

    it "handles wide predicates without losing a final test gate" do
      attribute = "#[cfg(all(" + "unix," * 10_000 + "test))]"
      Noir::RustCfg.test_only_attribute?(attribute).should be_true
    end
  end
end
