require "../../../spec_helper"
require "file_utils"
require "json"
require "../../../../src/analyzer/analyzers/specification/oas3"
require "../../../../src/models/code_locator"
require "../../../../src/models/locator_keys"

private def analyze_oas3(filename : String, content : String) : Array(Endpoint)
  dir = File.tempname("noir_oas32")
  Dir.mkdir_p(dir)
  path = File.join(dir, filename)
  File.write(path, content)
  CodeLocator.instance.clear_all
  key = filename.ends_with?(".json") ? Noir::LocatorKeys::OAS3_JSON : Noir::LocatorKeys::OAS3_YAML
  CodeLocator.instance.push(key, path)
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(dir)])
  Analyzer::Specification::Oas3.new(options).analyze
ensure
  CodeLocator.instance.clear_all
  FileUtils.rm_rf(dir) if dir
end

private def json_names(endpoint : Endpoint, type : String) : Array(String)
  endpoint.params.select { |param| param.param_type == type }.map(&.name).sort!
end

describe "OAS 3.2 additionalOperations and discriminators" do
  it "reads additionalOperations and discriminator subtypes from JSON" do
    endpoints = analyze_oas3("openapi.json", <<-JSON)
      {
        "openapi": "3.2.0",
        "info": {"title": "t", "version": "1"},
        "paths": {
          "/trips/{id}": {
            "parameters": [
              {"name": "id", "in": "path", "required": true, "schema": {"type": "string"}},
              {"name": "verbose", "in": "query", "schema": {"type": "boolean"}}
            ],
            "additionalOperations": {
              "SUBSCRIBE": {"operationId": "subscribe-trip", "responses": {"200": {"description": "ok"}}},
              "LINK": {"operationId": "link-trip", "responses": {"200": {"description": "ok"}}}
            }
          },
          "/stations": {"get": {"responses": {"200": {"description": "ok"}}}},
          "/document": {
            "put": {
              "requestBody": {"content": {"application/json": {"schema": {"$ref": "#/components/schemas/Doc"}}}},
              "responses": {"200": {"description": "ok"}}
            }
          },
          "/pet": {
            "put": {
              "requestBody": {"content": {"application/json": {"schema": {"$ref": "#/components/schemas/Pet"}}}},
              "responses": {"200": {"description": "ok"}}
            }
          }
        },
        "components": {
          "schemas": {
            "Doc": {
              "type": "object",
              "discriminator": {"propertyName": "docType", "mapping": {"article": "#/components/schemas/DocArticle"}},
              "properties": {"docType": {"type": "string"}}
            },
            "DocArticle": {
              "allOf": [
                {"$ref": "#/components/schemas/Doc"},
                {"type": "object", "properties": {"headline": {"type": "string"}}}
              ]
            },
            "Pet": {
              "type": "object",
              "discriminator": {"propertyName": "petType"},
              "properties": {"petType": {"type": "string"}}
            },
            "PetCat": {
              "allOf": [
                {"$ref": "#/components/schemas/Pet"},
                {"type": "object", "properties": {"huntingSkill": {"type": "string"}}}
              ]
            }
          }
        }
      }
      JSON

    rows = endpoints.map { |endpoint| "#{endpoint.method} #{endpoint.url}" }.sort!
    rows.should eq(["GET /stations", "LINK /trips/{id}", "PUT /document", "PUT /pet", "SUBSCRIBE /trips/{id}"])

    subscribe = endpoints.find { |endpoint| endpoint.method == "SUBSCRIBE" }
    subscribe.should_not be_nil
    if subscribe
      json_names(subscribe, "query").should eq(["verbose"])
      verbose = subscribe.params.find! { |param| param.name == "verbose" }
      verbose.schema.not_nil!.data_type.should eq("boolean")
      verbose.required.should be_false
    end
    document = endpoints.find { |endpoint| endpoint.url == "/document" }
    document.should_not be_nil
    if document
      json_names(document, "json").should eq(["docType", "headline"])
      document.params.find! { |param| param.name == "headline" }.schema.not_nil!.data_type.should eq("string")
    end
    pet = endpoints.find { |endpoint| endpoint.url == "/pet" }
    pet.should_not be_nil
    if pet
      json_names(pet, "json").should eq(["huntingSkill", "petType"])
    end
  end

  it "preserves nested request-body types through JSON and YAML schema references" do
    json = <<-JSON
      {
        "openapi": "3.2.0",
        "info": {"title": "t", "version": "1"},
        "paths": {
          "/orders": {
            "post": {
              "requestBody": {"content": {"application/json": {"schema": {"$ref": "#/components/schemas/Order"}}}},
              "responses": {"200": {"description": "ok"}}
            }
          }
        },
        "components": {
          "schemas": {
            "Order": {
              "type": "object",
              "required": ["items"],
              "properties": {"items": {"type": "array", "items": {"$ref": "#/components/schemas/Line"}}}
            },
            "Line": {
              "type": "object",
              "required": ["quantity"],
              "properties": {"quantity": {"type": "integer"}}
            }
          }
        }
      }
      JSON

    [{"openapi.json", json}, {"openapi.yaml", YAML.parse(json).to_yaml}].each do |entry|
      filename, content = entry
      endpoints = analyze_oas3(filename, content)
      items = endpoints.first.params.find! { |param| param.name == "items" }
      items.required.should be_true
      array = items.schema.not_nil!
      array.data_type.should eq("array")
      line = array.items.not_nil!
      line.data_type.should eq("object")
      quantity = line.properties.not_nil!.find! { |param| param.name == "quantity" }
      quantity.required.should be_true
      quantity.schema.not_nil!.data_type.should eq("integer")
    end
  end
end

describe "OAS composed request properties" do
  it "requires shared fields across alternatives and combines allOf requirements in YAML and JSON" do
    spec = <<-JSON
      {
        "openapi": "3.1.0",
        "info": {"title":"Catalog","version":"1"},
        "paths": {
          "/products": {
            "post": {
              "requestBody": {
                "content": {
                  "application/json": {
                    "schema": {
                      "required": ["kind"],
                      "oneOf": [
                        {"allOf": [{"$ref":"#/components/schemas/Base"}, {"properties":{"size":{"type":"integer"}}, "required":["size"]}]},
                        {"allOf": [{"$ref":"#/components/schemas/Base"}, {"properties":{"weight":{"type":"integer"}}, "required":["weight"]}]}
                      ],
                      "anyOf": [
                        {"properties":{"code":{}, "owner":{}}, "required":["code","owner"]},
                        {"required":["code"]}
                      ]
                    }
                  }
                }
              }
            }
          }
        },
        "components": {
          "schemas": {
            "Base": {
              "properties":{"name":{"type":"string"},"kind":{"type":"string"},"id":{"readOnly":true}},
              "required":["name","id"]
            }
          }
        }
      }
      JSON

    {"oas.json", "oas.yaml"}.each do |file|
      endpoint = analyze_oas3(file, spec).first
      endpoint.params.select { |param| param.required == true }.map(&.name).sort!.should eq(%w[code kind name])
      endpoint.params.select { |param| param.required == false }.map(&.name).sort!.should eq(%w[owner size weight])
    end
  end
end

describe "OAS nested composition" do
  it "keeps common requirements on array elements and does not flatten them into the parent" do
    spec = <<-JSON
      {
        "openapi": "3.1.0",
        "info": {"title":"Trip","version":"1"},
        "paths": {
          "/trips": {
            "post": {
              "requestBody": {
                "content": {
                  "application/json": {
                    "schema": {
                      "type":"object",
                      "properties":{"filters":{"type":"array","items":{"$ref":"#/components/schemas/Filter"}}}
                    }
                  }
                }
              }
            }
          }
        },
        "components":{"schemas":{
          "Filter":{
            "required":["kind"],
            "oneOf":[
              {"allOf":[{"$ref":"#/components/schemas/Base"},{"properties":{"price":{"type":"number"},"unit":{"type":"string","enum":["USD"]}},"required":["price"]}]},
              {"allOf":[{"$ref":"#/components/schemas/Base"},{"properties":{"hours":{"type":"integer"},"unit":{"type":"string","const":"h"}},"required":["hours"]}]}
            ]
          },
          "Base":{
            "required":["group","internal"],
            "properties":{
              "kind":{"type":"string"},
              "group":{"type":"integer"},
              "internal":{"type":"boolean","readOnly":true},
              "details":{"anyOf":[{"properties":{"key":{"type":"string"}},"required":["key"]},{"properties":{"key":{"type":"string"},"label":{}},"required":["key","label"]}]}
            }
          }
        }}
      }
      JSON
    {"trip.json", "trip.yaml"}.each do |file|
      params = analyze_oas3(file, spec).first.params
      params.map(&.name).should eq(["filters"])
      params.first.required.should be_false
      fields = params.first.schema.not_nil!.items.not_nil!.properties.not_nil!
      fields.select { |p| p.required == true }.map(&.name).sort!.should eq(%w[group kind])
      fields.select { |p| p.required == false }.map(&.name).sort!.should eq(%w[details hours price unit])
      fields.find! { |p| p.name == "unit" }.schema.not_nil!.enum_values.should eq(%w[USD h])
      details = fields.find! { |p| p.name == "details" }.schema.not_nil!.properties.not_nil!
      details.map { |p| {p.name, p.required} }.should eq([{"key", true}, {"label", false}])
    end
  end
end

describe "OAS recursive request fields" do
  it "cuts only ancestor references and does not reuse a truncated sibling schema" do
    json = <<-JSON
      {
        "openapi": "3.1.0",
        "info": {"title":"Graph","version":"1"},
        "paths": {"/nodes":{"post":{"requestBody":{"content":{"application/json":{
          "schema":{"$ref":"#/components/schemas/Node"}
        }}}}}},
        "components":{"schemas":{
          "Node":{"type":"object","required":["self"],"properties":{
            "self":{"$ref":"#/components/schemas/Node"},
            "left":{"$ref":"#/components/schemas/A"},
            "right":{"$ref":"#/components/schemas/B"},
            "again":{"$ref":"#/components/schemas/A"}
          }},
          "A":{"type":"object","properties":{"child":{"$ref":"#/components/schemas/Link"}}},
          "B":{"type":"object","properties":{"child":{"$ref":"#/components/schemas/Link"}}},
          "Link":{"oneOf":[{"properties":{"parent":{"$ref":"#/components/schemas/A"}}},{"properties":{"label":{"type":"string"}}}]}
        }}
      }
      JSON
    [{"graph.json", json}, {"graph.yaml", YAML.parse(json).to_yaml}].each do |file, content|
      params = analyze_oas3(file, content).first.params
      params.map(&.name).should eq(%w[self left right again])
      params.first.required.should be_true
      params.first.schema.should be_nil
      params[1..].each do |side|
        child = side.schema.not_nil!.properties.not_nil!.first
        fields = child.schema.not_nil!.properties.not_nil!
        fields.map(&.name).should eq(%w[parent label])
        if side.name == "right"
          fields.first.schema.not_nil!.properties.not_nil!.first.schema.should be_nil
        else
          fields.first.schema.should be_nil
        end
      end
    end
  end

  it "also joins nested objects when the choices are on the request root" do
    input = <<-YAML
      openapi: 3.1.0
      info: {title: Schedule, version: '1'}
      paths:
        /schedule:
          post:
            requestBody:
              content:
                application/json:
                  schema:
                    oneOf:
                      - properties:
                          meta:
                            required: [day, week]
                            properties: {day: {type: string}, week: {type: integer}}
                      - properties:
                          meta:
                            required: [day, month]
                            properties: {day: {type: integer}, month: {type: integer}}
      YAML
    fields = analyze_oas3("root.yaml", input).first.params.first.schema.not_nil!.properties.not_nil!
    fields.map { |p| {p.name, p.required} }.should eq([{"day", true}, {"week", false}, {"month", false}])
    fields.first.schema.should be_nil
  end

  it "joins numeric types and preserves shared nested fields without narrowing conflicting alternatives" do
    json = <<-JSON
      {
        "openapi":"3.1.0",
        "info":{"title":"Choices","version":"1"},
        "paths":{"/example":{"post":{"requestBody":{"content":{"application/json":{"schema":{
          "properties":{"choice":{"anyOf":[
            {"properties":{
              "amount":{"type":"integer"},"day":{"type":"string","enum":["sun"]},
              "values":{"type":"array","items":{"type":"integer"}},
              "meta":{"type":"object","required":["id","name"],"properties":{"id":{"type":"integer"},"name":{"type":"string"}}}
            },"required":["amount","day"]},
            {"properties":{
              "amount":{"type":"number"},"day":{"type":"integer"},
              "values":{"type":"array","items":{"type":"string"}},
              "meta":{"type":"object","required":["id","code"],"properties":{"id":{"type":"integer"},"code":{"type":"string"}}}
            },"required":["amount","day"]},
            {"properties":{"day":{"type":"integer"}},"required":["day"]}
          ]}}
        }}}}}}}
      }
      JSON
    [{"choices.json", json}, {"choices.yml", YAML.parse(json).to_yaml}].each do |file, content|
      choice = analyze_oas3(file, content).first.params.first
      fields = choice.schema.not_nil!.properties.not_nil!
      fields.find! { |p| p.name == "amount" }.schema.not_nil!.data_type.should eq("number")
      day = fields.find! { |p| p.name == "day" }
      day.required.should be_true
      day.schema.should be_nil
      fields.find! { |p| p.name == "values" }.schema.not_nil!.items.should be_nil
      meta = fields.find! { |p| p.name == "meta" }.schema.not_nil!.properties.not_nil!
      meta.map { |p| {p.name, p.required} }.should eq([{"id", true}, {"name", false}, {"code", false}])
    end
  end
end

describe "OAS request type lists and nullability" do
  it "keeps presence independent from nullability, including inner requirements and item types" do
    json = <<-JSON
      {
        "openapi":"3.1.0",
        "info":{"title":"Measurements","version":"1"},
        "paths":{"/measurements":{"post":{"requestBody":{"content":{"application/json":{"schema":{
          "type":"object","required":["reading","label"],
          "properties":{
            "reading":{"type":["null","string","number"]},
            "alternate":{"type":["number","string","null"]},
            "label":{"oneOf":[{"type":"null"},{"const":"sensor"}]},
            "values":{"type":["array","null"],"items":{"type":["integer","null"]}},
            "child":{"anyOf":[{"type":"null"},{"$ref":"#/components/schemas/Child"}]},
            "plain":{"$ref":"#/components/schemas/Child"},
            "legacy":{"type":"string","nullable":true}
          }
        }}}}}}},
        "components":{"schemas":{"Child":{"type":"object","required":["id"],"properties":{"id":{"type":"integer"}}}}}
      }
      JSON
    [{"types.json", json}, {"types.yaml", YAML.parse(json).to_yaml}].each do |file, content|
      params = analyze_oas3(file, content).first.params.to_h { |p| {p.name, p} }
      params["reading"].required.should be_true
      params["alternate"].required.should be_false
      %w[reading alternate].each do |name|
        schema = params[name].schema.not_nil!
        schema.types.should eq(%w[number string])
        schema.nullable.should be_true
        schema.detached_copy.types.should eq(schema.types)
      end
      label = params["label"].schema.not_nil!
      label.nullable.should be_true
      label.enum_values.should eq(["sensor"])
      values = params["values"].schema.not_nil!
      values.data_type.should eq("array")
      values.nullable.should be_true
      values.items.not_nil!.nullable.should be_true
      child = params["child"].schema.not_nil!
      child.nullable.should be_true
      child.properties.not_nil!.first.required.should be_true
      params["plain"].schema.not_nil!.nullable.should be_nil
      params["legacy"].schema.not_nil!.nullable.should be_nil
    end
  end

  it "preserves nullable required references in OpenAPI 3.0" do
    spec = <<-YAML
      openapi: 3.0.3
      info: {title: Pet, version: '1'}
      paths:
        /pet:
          patch:
            requestBody:
              content:
                application/json:
                  schema:
                    type: object
                    required: [age]
                    properties:
                      age: {$ref: '#/components/schemas/Age'}
      components:
        schemas:
          Age: {type: integer, nullable: true}
      YAML
    field = analyze_oas3("pet.yaml", spec).first.params.first
    field.required.should be_true
    field.schema.not_nil!.nullable.should be_true
  end
end

describe "OAS enum and null constraints" do
  it "keeps contradictory null-only fields untyped" do
    doc = <<-YAML
      openapi: 3.1.0
      info: {title: Choices, version: "1"}
      paths:
        /test:
          post:
            requestBody:
              content:
                application/json:
                  schema:
                    type: object
                    properties:
                      scalar: {type: "null", not: {type: "null"}}
                      listed: {type: ["null"], enum: ["text"]}
                      valid: {type: ["null"], enum: [null]}
      YAML
    fields = analyze_oas3("null.yaml", doc).first.params.to_h { |p| {p.name, p.schema} }
    fields["scalar"].should be_nil
    fields["listed"].should be_nil
    fields["valid"].not_nil!.data_type.should eq("null")
  end

  it "intersects the declared types, enclosing enums and simple exclusions without changing shared references" do
    json = <<-JSON
      {
        "openapi":"3.1.0",
        "info":{"title":"Choices","version":"1"},
        "paths":{"/test":{"post":{"requestBody":{"content":{"application/json":{"schema":{
          "type":"object","properties":{
            "excluded":{"type":["string","null"],"not":{"enum":["known",null]}},
            "filtered":{"type":["string","null"],"enum":["known","null",42,null],"not":{"enum":["known",null]}},
            "guarded":{"type":["string","null"],"enum":["known","other",null],"not":{"type":"string","enum":["known",null]}},
            "outer":{"anyOf":[{"type":"string"},{"type":"null"}],"enum":["x"]},
            "one":{"oneOf":[{"$ref":"#/components/schemas/Kind"},{"type":"null"}]},
            "some":{"$ref":"#/components/schemas/Kind","enum":["a"]},
            "all":{"$ref":"#/components/schemas/Kind"},
            "only":{"type":["string","null"],"enum":[null]},
            "implicit":{"enum":[false,true,null]}
          }
        }}}}}}},
        "components":{"schemas":{"Kind":{"type":["string","null"],"enum":["a","b",null]}}}
      }
      JSON
    [{"kinds.json", json}, {"kinds.yaml", YAML.parse(json).to_yaml}].each do |file, content|
      fields = analyze_oas3(file, content).first.params.to_h { |p| {p.name, p.schema.not_nil!} }
      %w[excluded filtered outer one some].each { |key| fields[key].nullable.should be_nil }
      fields["excluded"].enum_values.should be_nil
      fields["filtered"].enum_values.should eq(["null"])
      fields["guarded"].nullable.should be_true
      fields["guarded"].enum_values.should eq(["other"])
      fields["outer"].enum_values.should eq(["x"])
      fields["some"].enum_values.should eq(["a"])
      fields["all"].nullable.should be_true
      fields["all"].enum_values.should eq(["a", "b"])
      fields["only"].data_type.should eq("null")
      fields["implicit"].enum_values.should eq([false, true])
      fields["implicit"].nullable.should be_true
    end
  end
end
