require "spec"
require "../../../src/utils/request_body_example"

private def json_param(name : String, value : String, schema : ParamSchema? = nil, type : String = "json") : Param
  param = Param.new(name, value, type)
  param.schema = schema if schema
  param
end

private def body(*params : Param) : String
  Noir::RequestBodyExample.json(params.to_a)
end

describe Noir::RequestBodyExample do
  describe ".json" do
    it "samples an integer as 0 when there is no value" do
      body(json_param("id", "", ParamSchema.new("integer"))).should eq(%({"id":0}))
    end

    it "samples a number as 0.0 when there is no value" do
      body(json_param("price", "", ParamSchema.new("number"))).should eq(%({"price":0.0}))
    end

    it "keeps an explicit number" do
      body(json_param("price", "1.5", ParamSchema.new("number"))).should eq(%({"price":1.5}))
    end

    it "keeps an explicit value that is not valid for the type as text" do
      body(json_param("flag", "yes", ParamSchema.new("boolean"))).should eq(%({"flag":"yes"}))
    end

    it "prefers an explicit value over the enum" do
      schema = ParamSchema.new("integer", enum_values: [3_i64] of ParamSchema::Scalar)
      body(json_param("n", "7", schema)).should eq(%({"n":7}))
    end

    it "samples the first enum value when there is no value" do
      schema = ParamSchema.new("integer", enum_values: [3_i64, 4_i64] of ParamSchema::Scalar)
      body(json_param("n", "", schema)).should eq(%({"n":3}))
    end

    it "samples an array without items as an empty array" do
      body(json_param("list", "", ParamSchema.new("array"))).should eq(%({"list":[]}))
    end

    it "keeps an explicit array" do
      body(json_param("list", "[1,2]", ParamSchema.new("array"))).should eq(%({"list":[1,2]}))
    end

    it "samples null as null" do
      body(json_param("nothing", "", ParamSchema.new("null"))).should eq(%({"nothing":null}))
    end

    it "samples an object without properties as an empty object" do
      body(json_param("obj", "", ParamSchema.new("object"))).should eq(%({"obj":{}}))
    end

    it "samples an unknown type as an empty string" do
      body(json_param("x", "", ParamSchema.new("uuid"))).should eq(%({"x":""}))
    end

    it "keeps the value of a parameter without a schema as a string" do
      body(json_param("name", "abc")).should eq(%({"name":"abc"}))
    end

    it "only includes json parameters" do
      body(json_param("q", "1", type: "query")).should eq("{}")
    end

    it "returns an empty object without parameters" do
      Noir::RequestBodyExample.json([] of Param).should eq("{}")
    end

    it "keeps the last of two parameters with the same name" do
      body(json_param("a", "1"), json_param("a", "2")).should eq(%({"a":"2"}))
    end
  end
end
