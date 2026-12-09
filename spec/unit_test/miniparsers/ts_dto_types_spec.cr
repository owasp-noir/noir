require "spec"
require "../../../src/miniparsers/ts_dto_resolver"

describe Noir::TsDtoResolver do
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
