require "../../../spec_helper"
require "../../../../src/models/code_locator"
require "../../../../src/analyzer/analyzers/specification/serverless_framework"

private def analyze_serverless(content : String, ext = ".yml")
  path = File.tempname("serverless", ext)
  File.write(path, content)
  locator = CodeLocator.instance
  locator.clear Noir::LocatorKeys::SERVERLESS_FRAMEWORK_SPEC
  locator.push Noir::LocatorKeys::SERVERLESS_FRAMEWORK_SPEC, path

  options = create_test_options
  analyzer = Analyzer::Specification::ServerlessFramework.new options
  analyzer.analyze
ensure
  File.delete(path) if path && File.exists?(path)
end

private def tag_descriptions(endpoint : Endpoint, name : String) : Array(String)
  endpoint.tags.select { |t| t.name == name }.map(&.description)
end

describe "Serverless Framework Analyzer" do
  it "extracts http events with method/path under provider stage" do
    endpoints = analyze_serverless <<-YAML
      service: my-api
      provider:
        name: aws
        stage: dev
      functions:
        listUsers:
          handler: src/users.list
          events:
            - http:
                method: get
                path: /users
                cors: true
        createUser:
          handler: src/users.create
          events:
            - http:
                method: post
                path: /users
                authorizer: aws_iam
      YAML

    endpoints.map { |e| {e.url, e.method} }.sort!.should eq([
      {"/dev/users", "GET"},
      {"/dev/users", "POST"},
    ])
  end

  it "supports httpApi events with v2 HTTP API" do
    endpoints = analyze_serverless <<-YAML
      service: my-api
      provider:
        name: aws
      functions:
        getUser:
          handler: x
          events:
            - httpApi:
                method: GET
                path: /users/{id}
      YAML

    endpoints.size.should eq 1
    endpoints[0].url.should eq "/users/{id}"
    endpoints[0].method.should eq "GET"
    tag_descriptions(endpoints[0], "serverless-event").should eq ["httpapi"]
  end

  it "leaves the provider stage off httpApi URLs" do
    endpoints = analyze_serverless <<-YAML
      service: my-api
      provider:
        name: aws
        stage: prod
      functions:
        getUser:
          handler: x
          events:
            - httpApi: GET /users/{id}
            - http: GET /legacy
      YAML

    endpoints.map(&.url).should eq ["/users/{id}", "/prod/legacy"]
    tag_descriptions(endpoints[0], "serverless-stage").should be_empty
  end

  it "parses shorthand `METHOD /path` form" do
    endpoints = analyze_serverless <<-YAML
      service: my-api
      provider:
        name: aws
      functions:
        ping:
          handler: x
          events:
            - http: GET /health
      YAML

    endpoints.size.should eq 1
    endpoints[0].url.should eq "/health"
    endpoints[0].method.should eq "GET"
  end

  it "tags cors, private, and authorizer flags" do
    endpoints = analyze_serverless <<-YAML
      service: my-api
      provider:
        name: aws
      functions:
        a:
          handler: x
          events:
            - http:
                method: get
                path: /a
                cors: true
                private: true
                authorizer:
                  name: customAuth
      YAML

    endpoint = endpoints[0]
    tag_descriptions(endpoint, "serverless-cors").should eq ["true"]
    tag_descriptions(endpoint, "serverless-private").should eq ["true"]
    tag_descriptions(endpoint, "serverless-auth").should eq ["customAuth"]
    # An API key and an authorizer are both checks noir cannot read.
    Access.of(endpoint).map { |clause| clause.any_of.map(&.to_s) + [clause.source] }.should eq([
      ["unresolved", "authorizer: customAuth"],
      ["unresolved", "private: true"],
    ])
    endpoint.tags.reject(&.name.in?("serverless-auth", "serverless-private")).map(&.requires).uniq!.should eq([nil])
  end

  it "parses serverless.json variants" do
    json = <<-JSON
      {
        "service": "my-api",
        "provider": {"name": "aws", "stage": "prod"},
        "functions": {
          "a": {"events": [{"http": {"method": "post", "path": "/a"}}]}
        }
      }
      JSON
    endpoints = analyze_serverless(json, ".json")
    endpoints.size.should eq 1
    endpoints[0].url.should eq "/prod/a"
    endpoints[0].method.should eq "POST"
  end
end

describe "Serverless Framework Analyzer (request parameters)" do
  it "preserves required and optional REST inputs without copying integration mappings" do
    yaml = <<-YAML
      service: example
      provider: {name: aws}
      functions:
        search:
          handler: search
          events:
            - http:
                method: get
                path: /items/{id}
                request:
                  parameters:
                    querystrings: {q: true, sort: false, invalid: null}
                    headers:
                      X-Mode: {required: false, mappedValue: 'context.stage'}
                    paths: {id: true, missing: true}
                  template: {internal: true}
            - httpApi:
                method: GET
                path: /other
                request:
                  parameters:
                    querystrings: {ignored: true}
      YAML
    [analyze_serverless(yaml), analyze_serverless(YAML.parse(yaml).to_json, ".json")].each do |endpoints|
      endpoints.size.should eq(2)
      endpoints.first.params.map { |p| {p.name, p.param_type, p.required} }.should eq([
        {"q", "query", true}, {"sort", "query", false}, {"X-Mode", "header", false}, {"id", "path", true},
      ])
      endpoints.last.params.should be_empty
    end
  end
end
