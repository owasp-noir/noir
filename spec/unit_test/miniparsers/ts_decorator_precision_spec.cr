require "spec"
require "../../../src/miniparsers/ts_decorator_extractor"

describe "TypeScript decorated controller precision" do
  it "keeps static decorators off instance routes" do
    source = "@Controller() class C { @Get('/static') static factory() {} @Get('/live') live() {} }"
    Noir::TsDecoratorExtractor.extract(source, "c.ts").first.methods.map(&.name).should eq(["live"])
  end
end
