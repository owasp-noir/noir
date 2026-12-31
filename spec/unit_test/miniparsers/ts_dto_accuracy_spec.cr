require "spec"
require "../../../src/miniparsers/ts_dto_resolver"

describe "TypeScript DTO accuracy" do
  it "uses the TypeScript grammar for uppercase module extensions" do
    source = "const value = <string>input; export class Input { id: string; }"
    %w[input.TS input.MTS input.CTS].each do |path|
      Noir::TsDtoResolver.new { |_| source }.fields("Input", path).should eq(["id"])
    end
  end
end
