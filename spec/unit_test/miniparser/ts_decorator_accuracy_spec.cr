require "spec"
require "../../../src/miniparsers/ts_decorator_extractor"

describe "TypeScript decorator boundaries" do
  it "skips sources without decorator markers" do
    source = "export class Plain { method() { return <string>value; } }"
    Noir::TsDecoratorExtractor.extract(source, "plain.ts").should be_empty
  end

  it "preserves casts when a TypeScript extension is uppercase" do
    source = "@Controller('items') class Items { @Get() get() { return <string>value; } @Post() post() {} }"
    Noir::TsDecoratorExtractor.extract(source, "items.TS").first.methods.map(&.name).should eq(["get", "post"])
  end

  it "keeps sibling field decorators away from methods and nested classes" do
    source = "@Controller('items') class Items { @Inject() service: Service; @Get() get() { @Controller('inner') class Inner { @Post() post() {} } } }"
    classes = Noir::TsDecoratorExtractor.extract(source, "items.ts")
    classes.map(&.name).should eq(["Items", "Inner"])
    classes.first.methods.first.decorators.map(&.name).should eq(["Get"])
    classes.last.methods.first.decorators.map(&.name).should eq(["Post"])
  end
end
