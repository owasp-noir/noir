require "../../../spec_helper"
require "../../../../src/models/code_locator"
require "../../../../src/analyzer/analyzers/specification/oas2"

describe "OAS2 form media types" do
  it "recognizes mixed-case form consumes in YAML and JSON" do
    yaml_path = File.tempname("oas2-form", ".yaml")
    json_path = File.tempname("oas2-form", ".json")
    File.write(yaml_path, <<-YAML)
      swagger: '2.0'
      info: {title: Form, version: '1'}
      consumes: [Application/X-Www-Form-Urlencoded]
      paths:
        /yaml:
          post:
            parameters:
              - name: payload
                in: body
                schema:
                  type: object
                  properties:
                    name: {type: string}
      YAML
    File.write(json_path, <<-JSON)
      {"swagger":"2.0","info":{"title":"Form","version":"1"},
       "consumes":["Multipart/Form-Data; boundary=abc"],
       "paths":{"/json":{"post":{"parameters":[{"name":"payload","in":"body",
       "schema":{"type":"object","properties":{"file":{"type":"string"}}}}]}}}}
      JSON

    locator = CodeLocator.instance
    locator.clear_all
    locator.push Noir::LocatorKeys::SWAGGER_YAML, yaml_path
    locator.push Noir::LocatorKeys::SWAGGER_JSON, json_path
    endpoints = Analyzer::Specification::Oas2.new(create_test_options).analyze

    endpoints.map { |e| {e.url, e.params.map { |p| {p.name, p.param_type} }} }.sort!.should eq([
      {"/json", [{"file", "form"}]},
      {"/yaml", [{"name", "form"}]},
    ])
  ensure
    CodeLocator.instance.clear_all
    File.delete(yaml_path) if yaml_path && File.exists?(yaml_path)
    File.delete(json_path) if json_path && File.exists?(json_path)
  end
end
