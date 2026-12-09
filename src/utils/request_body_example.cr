require "json"
require "../models/endpoint"

module Noir::RequestBodyExample
  def self.json(params : Array(Param)) : String
    params.select { |param| param.request_type == "json" }.to_h { |param| {param.name, value(param)} }.to_json
  end

  private def self.value(param : Param) : JSON::Any
    schema = param.schema
    return JSON::Any.new(param.value) unless schema
    if param.value.empty?
      sample(schema)
    else
      explicit(param.value, schema)
    end
  end

  private def self.explicit(text : String, schema : ParamSchema) : JSON::Any
    return JSON::Any.new(text) if schema.data_type == "string"
    parsed = JSON.parse(text)
    matches = case schema.data_type
              when "integer" then !parsed.as_i64?.nil?
              when "number"  then parsed.raw.is_a?(Int64 | Float64)
              when "boolean" then !parsed.as_bool?.nil?
              when "object"  then !parsed.as_h?.nil?
              when "array"   then !parsed.as_a?.nil?
              when "null"    then parsed.raw.nil?
              else                false
              end
    matches ? parsed : JSON::Any.new(text)
  rescue JSON::ParseException
    JSON::Any.new(text)
  end

  private def self.sample(schema : ParamSchema) : JSON::Any
    if (values = schema.enum_values) && !values.empty?
      return JSON::Any.new(values.first)
    end
    case schema.data_type
    when "integer" then JSON::Any.new(0_i64)
    when "number"  then JSON::Any.new(0.0)
    when "boolean" then JSON::Any.new(false)
    when "null"    then JSON::Any.new(nil)
    when "object"  then JSON::Any.new((schema.properties || [] of Param).to_h { |param| {param.name, value(param)} })
    when "array"   then JSON::Any.new(schema.items.try { |item| [sample(item)] } || [] of JSON::Any)
    else                JSON::Any.new("")
    end
  end
end
