require "spec"
require "../../../src/miniparsers/ts_dto_resolver"

describe "TypeScript DTO accuracy" do
  it "uses the TypeScript grammar for uppercase module extensions" do
    source = "const value = <string>input; export class Input { id: string; }"
    %w[input.TS input.MTS input.CTS].each do |path|
      Noir::TsDtoResolver.new { |_| source }.fields("Input", path).should eq(["id"])
    end
  end

  it "reads computed literal DTO keys without losing neighboring fields" do
    source = %q(class Input { ['x-id']: string; [('x-tag' as const)]: string; own: number; })
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(%w[x-id x-tag own])
  end

  it "normalizes numeric property names to their runtime keys" do
    source = "class Input { [42]: string; 0x10: string; 1_000: string; 1e2: string; 1.5: string; }"
    Noir::TsDtoResolver.new { |_| source }.fields("Input", "dto.ts").should eq(%w[42 16 1000 100 1.5])
  end
end
