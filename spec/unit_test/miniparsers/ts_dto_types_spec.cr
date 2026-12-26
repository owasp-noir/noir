require "spec"
require "../../../src/miniparsers/ts_dto_resolver"

describe Noir::TsDtoResolver do
  it "resolves a returned class only at a factory call, including mapped and nested bases" do
    source = <<-TS
      function paging(size: number) {
        class Page { page = 0; limit = size; }
        return Page;
      }
      const filters = () => {
        class Filter extends paging(10) { search?: string; }
        return Filter;
      };
      class Input extends filters() { active: boolean; }
      class Selection extends PickType(Input, ['page', 'search'] as const) {}
      TS
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Input", "dto.ts").should eq(["active", "search", "page", "limit"])
    resolver.fields("Selection", "dto.ts").should eq(["search", "page"])
    resolver.fields("paging", "dto.ts").should be_nil
  end

  it "rejects ambiguous and recursive class factories" do
    source = <<-TS
      class Other { wrong: string; }
      function choose(flag: boolean) {
        class Page { ghost: number; }
        return flag ? Page : Other;
      }
      function recurse() {
        class Loop extends recurse() { ghost: number; }
        return Loop;
      }
      function configure(Other: any) {
        class Page extends Other { limit: number; }
        return Page;
      }
      class Shadowed extends configure(Chosen) {}
      class Dynamic extends choose(true) {}
      class Cycle extends recurse() {}
      TS
    resolver = Noir::TsDtoResolver.new { |_| source }
    resolver.fields("Shadowed", "dto.ts").should be_nil
    resolver.fields("Dynamic", "dto.ts").should be_nil
    resolver.fields("Cycle", "dto.ts").should be_nil
  end

  it "reads literal NestJS enums, explicitly validated fields, and typed optional members" do
    source = <<-TS
      enum Role { Reader = 'reader', Writer = 'writer' }
      export class SearchInput {
        @IsEnum(Role)
        role: string;
        @IsDefined()
        active: boolean;
        tags?: string[];
      }
      TS
    resolver = Noir::TsDtoResolver.new { |_| source }
    fields = resolver.field_metadata("SearchInput", "dto.ts")

    role = fields["role"][0].not_nil!
    role.data_type.should eq("string")
    role.enum_values.should eq(["reader", "writer"])
    fields["active"][0].not_nil!.data_type.should eq("boolean")
    fields["active"][1].should be_true
    fields["tags"][0].not_nil!.items.not_nil!.data_type.should eq("string")
    fields["tags"][1].should be_false
  end
end
