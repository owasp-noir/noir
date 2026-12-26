require "../../../spec_helper"
require "../../../../src/models/code_locator"
require "../../../../src/analyzer/analyzers/specification/k8s_gateway_api"

private def analyze_gateway_api(content : String)
  path = File.tempname("httproute", ".yaml")
  File.write(path, content)
  locator = CodeLocator.instance
  locator.clear Noir::LocatorKeys::K8S_GATEWAY_API_SPEC
  locator.push Noir::LocatorKeys::K8S_GATEWAY_API_SPEC, path

  options = create_test_options
  analyzer = Analyzer::Specification::K8sGatewayApi.new options
  analyzer.analyze
ensure
  File.delete(path) if path && File.exists?(path)
end

private def tag_descriptions(endpoint : Endpoint, name : String) : Array(String)
  endpoint.tags.select { |t| t.name == name }.map(&.description)
end

describe "Kubernetes Gateway API Analyzer" do
  it "extracts each match with method + path" do
    endpoints = analyze_gateway_api <<-YAML
      apiVersion: gateway.networking.k8s.io/v1
      kind: HTTPRoute
      metadata: {name: api-route}
      spec:
        hostnames: ["api.example.com"]
        rules:
          - matches:
              - method: GET
                path:
                  type: PathPrefix
                  value: /v1/users
              - method: POST
                path:
                  type: Exact
                  value: /v1/users
            backendRefs: [{name: users, port: 8080}]
      YAML

    endpoints.map { |e| {e.url, e.method} }.sort!.should eq([
      {"/v1/users", "GET"},
      {"/v1/users", "POST"},
    ])
    endpoints.each { |e| tag_descriptions(e, "gateway-host").should eq ["api.example.com"] }
  end

  it "supports object-shaped method matchers (exact / prefix / regex)" do
    endpoints = analyze_gateway_api <<-YAML
      apiVersion: gateway.networking.k8s.io/v1
      kind: HTTPRoute
      metadata: {name: r}
      spec:
        rules:
          - matches:
              - method: {exact: PUT}
                path: {type: PathPrefix, value: /update}
      YAML
    endpoints.size.should eq 1
    endpoints[0].method.should eq "PUT"
  end

  it "keeps rewritten backend paths as metadata on the public route" do
    endpoints = analyze_gateway_api <<-YAML
      apiVersion: gateway.networking.k8s.io/v1
      kind: HTTPRoute
      metadata: {name: r}
      spec:
        rules:
          - matches:
              - path: {type: PathPrefix, value: /v2}
            filters:
              - type: URLRewrite
                urlRewrite:
                  path:
                    type: ReplaceFullPath
                    replaceFullPath: /v1
      YAML
    endpoints.map(&.url).should eq ["/v2"]
    tag_descriptions(endpoints[0], "gateway-source").should eq ["match"]
    tag_descriptions(endpoints[0], "gateway-rewrite-path").should eq ["/v1"]
  end

  # A Helm chart's manifest is a Go template, not YAML; it used to yield
  # nothing and no error. Templated values read as unknown and are dropped.
  it "reads a Helm-templated manifest" do
    endpoints = analyze_gateway_api <<-YAML
      {{- if .Values.gateway.enabled }}
      apiVersion: gateway.networking.k8s.io/v1
      kind: HTTPRoute
      metadata:
        name: {{ include "app.fullname" . }}
      spec:
        hostnames:
          - shop.example.com
          - {{ .Values.extraHost }}
        rules:
          - matches:
              - path:
                  type: PathPrefix
                  value: /cart
                method: GET
            backendRefs:
              - name: {{ .Values.service.name }}
                port: 80
      {{- end }}
      YAML

    endpoints.map { |e| {e.url, e.method} }.should eq([{"/cart", "GET"}])
    endpoints.flat_map { |e| tag_descriptions(e, "gateway-host") }.should eq(["shop.example.com"])
  end
end

describe "Kubernetes Gateway API gRPC matching" do
  it "keeps metadata-only matches and regex selectors distinct from malformed methods" do
    endpoints = analyze_gateway_api <<-YAML
      apiVersion: gateway.networking.k8s.io/v1
      kind: GRPCRoute
      spec:
        hostnames: [books.example.com]
        rules:
          - matches:
              - headers: [{name: version, value: beta}]
              - method: {type: RegularExpression, service: '^catalog$', method: '^List|Read$'}
              - method: {type: Other, service: unknown}
              - method: {service: a/b}
              - method: {method: 42}
              - method: {}
              - method: null
          - matches: null
      YAML

    endpoints.map(&.url).should eq(["/*/*", "/(?:catalog)/(?:List|Read)"])
    endpoints.each do |endpoint|
      endpoint.protocol.should eq("grpc")
      endpoint.method.should eq("POST")
      tag_descriptions(endpoint, "gateway-host").should eq(["books.example.com"])
    end
    endpoints.first.params.map { |p| {p.name, p.param_type, p.value} }.should eq([{"version", "header", "beta"}])
    endpoints.last.kind.should eq("regex")
    endpoints.last.params.should be_empty
  end
end
