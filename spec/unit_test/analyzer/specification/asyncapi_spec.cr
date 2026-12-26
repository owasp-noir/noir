require "../../../spec_helper"
require "../../../../src/models/code_locator"
require "../../../../src/analyzer/analyzers/specification/asyncapi"

private def analyze_asyncapi(content : String, key, ext : String)
  path = File.tempname("asyncapi", ext)
  File.write(path, content)
  locator = CodeLocator.instance
  locator.clear key
  locator.push key, path

  Analyzer::Specification::AsyncApi.new(create_test_options).analyze
ensure
  CodeLocator.instance.clear key
  File.delete(path) if path && File.exists?(path)
end

private ONE_OF_YAML = <<-YAML
  asyncapi: 2.6.0
  info: {title: t, version: 1.0.0}
  channels:
    light/measured:
      subscribe:
        message:
          oneOf:
            - $ref: '#/components/messages/lightMeasured'
            - $ref: '#/components/messages/lightOff'
  components:
    messages:
      lightMeasured:
        payload:
          type: object
          properties:
            lumens: {type: integer}
            sentAt: {type: string}
      lightOff:
        payload:
          type: object
          properties:
            reason: {type: string}
            sentAt: {type: string}
  YAML

describe "AsyncAPI Analyzer" do
  it "collects payload params from every message of a 2.x oneOf (YAML)" do
    endpoints = analyze_asyncapi(ONE_OF_YAML, Noir::LocatorKeys::ASYNCAPI_YAML, ".yaml")
    endpoints.size.should eq(1)
    endpoints[0].params.map(&.name).should eq(["lumens", "sentAt", "reason"])
  end

  it "falls back to channel messages and unwraps a multi-format schema (JSON)" do
    json = <<-JSON
      {
        "asyncapi": "3.0.0",
        "info": {"title": "t", "version": "1.0.0"},
        "channels": {
          "rooms": {
            "address": "/rooms/{roomId}",
            "messages": {
              "chat": {"$ref": "#/components/messages/chat"}
            },
            "bindings": {
              "ws": {"query": {"type": "object", "properties": {"heartbeat": {"type": "boolean"}}}}
            }
          }
        },
        "operations": {
          "sendRoom": {"action": "send", "channel": {"$ref": "#/channels/rooms"}}
        },
        "components": {
          "messages": {
            "chat": {
              "payload": {
                "schemaFormat": "application/schema+json;version=draft-07",
                "schema": {"type": "object", "properties": {"text": {"type": "string"}}}
              }
            }
          }
        }
      }
      JSON

    endpoints = analyze_asyncapi(json, Noir::LocatorKeys::ASYNCAPI_JSON, ".json")
    endpoints.size.should eq(1)
    endpoints[0].params.map { |param| {param.name, param.param_type} }.sort!.should eq([
      {"heartbeat", "query"},
      {"roomId", "path"},
      {"text", "json"},
    ])
  end

  it "collects payload params from every message of a 2.x oneOf (JSON)" do
    json = YAML.parse(ONE_OF_YAML).to_json
    endpoints = analyze_asyncapi(json, Noir::LocatorKeys::ASYNCAPI_JSON, ".json")
    endpoints.size.should eq(1)
    endpoints[0].params.map(&.name).should eq(["lumens", "sentAt", "reason"])
  end
end

describe "AsyncAPI Analyzer (message schemas)" do
  it "keeps header and payload fields distinct across alternatives and cyclic references" do
    yaml = <<-YAML
      asyncapi: 3.1.0
      channels:
        events:
          address: events
          messages:
            changed:
              traits:
                - $ref: '#/components/messageTraits/trace'
                - headers: {properties: {locale: {type: string}}}
                - $ref: '#/components/messageTraits/missing'
              headers:
                $ref: '#/components/schemas/meta'
              payload:
                anyOf:
                  - $ref: '#/components/schemas/meta'
                  - oneOf:
                      - properties: {value: {type: string}}
                      - properties: {status: {type: string}}
                      - true
                    not:
                      properties: {ignored: {}}
      operations:
        update:
          action: receive
          channel: {$ref: '#/channels/events'}
      components:
        messageTraits:
          trace:
            headers:
              properties: {requestId: {type: string}}
        schemas:
          meta:
            properties: {id: {type: string}}
            allOf:
              - $ref: '#/components/schemas/meta'
      YAML
    [
      analyze_asyncapi(yaml, Noir::LocatorKeys::ASYNCAPI_YAML, ".yaml"),
      analyze_asyncapi(YAML.parse(yaml).to_json, Noir::LocatorKeys::ASYNCAPI_JSON, ".json"),
    ].each do |endpoints|
      endpoints.size.should eq(1)
      endpoints.first.params.map { |p| {p.name, p.param_type} }.sort!.should eq([
        {"id", "header"}, {"id", "json"}, {"locale", "header"}, {"requestId", "header"}, {"status", "json"}, {"value", "json"},
      ])
    end
  end
end
