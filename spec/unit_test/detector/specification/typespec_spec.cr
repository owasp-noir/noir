require "../../../spec_helper"
require "../../../../src/detector/detectors/specification/typespec"

describe "Detect TypeSpec" do
  options = create_test_options
  instance = Detector::Specification::TypeSpec.new options

  it "detects a @typespec/ import" do
    instance.detect("main.tsp", %(import "@typespec/http";)).should be_true
  end

  it "detects a decorator-only file" do
    instance.detect("pets.tsp", %(@route("/pets")\ninterface Pets {})).should be_true
    instance.detect("ops.tsp", "@get op list(): Pet[];").should be_true
    instance.detect("ops.tsp", "@post op create(): Pet;").should be_true
    instance.detect("ops.tsp", "@delete op remove(): void;").should be_true
  end

  it "rejects a .tsp file without markers" do
    instance.detect("main.tsp", "model Foo {}").should be_false
  end

  it "rejects a file that is not .tsp" do
    instance.detect("main.ts", %(import "@typespec/http";)).should be_false
  end

  it "code_locator" do
    locator = CodeLocator.instance
    locator.clear Noir::LocatorKeys::TYPESPEC_SPEC
    instance.detect("main.tsp", %(import "@typespec/http";))
    instance.detect("models.tsp", "model Foo {}")
    instance.detect("main.ts", %(import "@typespec/http";))
    locator.all(Noir::LocatorKeys::TYPESPEC_SPEC).should eq(["main.tsp"])
  end
end
