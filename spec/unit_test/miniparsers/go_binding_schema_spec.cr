require "spec"
require "../../../src/miniparsers/go_binding"

describe Noir::GoBinding do
  it "preserves the Go JSON shape and Gin's explicit validation requirements" do
    path = "/test/input.go"
    source = <<-GO
      package p
      type Filter struct {
          Enabled bool
      }
      type Input struct {
          Limit int TAGjson:"limit" binding:"required"TAG
          Filters []Filter TAGjson:"filters"TAG
          Skip int TAGjson:"-"TAG
      }
      GO
    source = source.gsub("TAG", '\u0060')
    index = Noir::GoStructFields::Index.new({path => source}, {} of String => String)
    destination = Noir::GoBinding::Destination.new("Input", path)
    params = Noir::GoBinding.params("gin_json", "POST", destination, index)
    params.map(&.name).should eq(["limit", "filters"])
    params[0].required.should be_true
    params[0].schema.not_nil!.data_type.should eq("integer")
    nested = params[1].schema.not_nil!.items.not_nil!.properties.not_nil!.first
    nested.name.should eq("Enabled")
    nested.schema.not_nil!.data_type.should eq("boolean")
    Noir::GoBinding.params("json", "POST", destination, index)[0].required.should be_nil
  end
end
