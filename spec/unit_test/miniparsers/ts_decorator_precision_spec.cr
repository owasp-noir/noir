require "spec"
require "../../../src/miniparsers/ts_decorator_extractor"

describe "TypeScript decorated controller precision" do
  it "keeps static decorators off instance routes" do
    source = "@Controller() class C { @Get('/static') static factory() {} @Get('/live') live() {} }"
    Noir::TsDecoratorExtractor.extract(source, "c.ts").first.methods.map(&.name).should eq(["live"])
  end

  it "keeps accessor decorators off callable routes" do
    source = "@Controller() class C { @Get('/get') get value() { return 1 } @Post('/set') set value(v: number) {} @Get('/live') live() {} }"
    Noir::TsDecoratorExtractor.extract(source, "c.ts").first.methods.map(&.name).should eq(["live"])
  end

  it "does not turn constructor metadata into an endpoint" do
    source = "@Controller() class C { @Get('/wrong') constructor() {} @Get('/live') live() {} }"
    Noir::TsDecoratorExtractor.extract(source, "c.ts").first.methods.map(&.name).should eq(["live"])
  end

  it "excludes runtime private methods while retaining TypeScript private handlers" do
    source = "@Controller() class C { @Get('/hidden') #hidden() {} @Get('/live') private live() {} }"
    Noir::TsDecoratorExtractor.extract(source, "c.ts").first.methods.map(&.name).should eq(["live"])
  end

  it "unwraps parenthesized decorator expressions" do
    source = "@(Controller('/items')) class C { @(Get('/live')) live(@Query('q') q: string) {} }"
    klass = Noir::TsDecoratorExtractor.extract(source, "c.ts").first
    klass.decorators.first.name.should eq("Controller")
    klass.methods.first.decorators.first.name.should eq("Get")
    klass.methods.first.params.first.decorators.first.name.should eq("Query")
  end

  it "decodes literal method keys for handler names" do
    source = %q(@Controller() class C { @Get('/a') 'quoted'() {} @Get('/b') ['computed']() {} @Get('/c') ['constructor']() {} })
    Noir::TsDecoratorExtractor.extract(source, "c.ts").first.methods.map(&.name).should eq(%w[quoted computed])
  end
end
