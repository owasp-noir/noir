require "../../../spec_helper"
require "../../../../src/models/code_locator"
require "../../../../src/analyzer/analyzers/specification/k8s_ingress"

private def analyze_ingress(content : String)
  path = File.tempname("ingress", ".yaml")
  File.write(path, content)
  locator = CodeLocator.instance
  locator.clear Noir::LocatorKeys::K8S_INGRESS_SPEC
  locator.push Noir::LocatorKeys::K8S_INGRESS_SPEC, path

  options = create_test_options
  analyzer = Analyzer::Specification::K8sIngress.new options
  analyzer.analyze
ensure
  File.delete(path) if path && File.exists?(path)
end

private def tag_descriptions(endpoint : Endpoint, name : String) : Array(String)
  endpoint.tags.select { |t| t.name == name }.map(&.description)
end

describe "Kubernetes Ingress Analyzer" do
  it "keeps rewrite targets as metadata instead of public routes" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: rewritten
        annotations:
          nginx.ingress.kubernetes.io/rewrite-target: /internal/$1
      spec:
        rules:
          - host: api.example.com
            http:
              paths:
                - path: /public
                  pathType: Prefix
                  backend: {service: {name: app, port: {number: 80}}}
      YAML

    endpoints.map(&.url).should eq ["/public"]
    tag_descriptions(endpoints[0], "ingress-rewrite-target").should eq ["/internal/$1"]
    tag_descriptions(endpoints[0], "ingress-source").should eq ["rule"]
  end

  it "does not expose rewrite targets from Helm templates" do
    endpoints = analyze_ingress <<-YAML
      {{- if .Values.ingress.enabled }}
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: rewritten
        annotations:
          nginx.ingress.kubernetes.io/rewrite-target: /internal
      spec:
        rules:
          - host: api.example.com
            http:
              paths:
                - path: /public
                  pathType: Prefix
      {{- end }}
      YAML

    endpoints.map(&.url).should eq ["/public"]
    tag_descriptions(endpoints[0], "ingress-rewrite-target").should eq ["/internal"]
    tag_descriptions(endpoints[0], "ingress-source").should eq ["template"]
  end

  it "extracts each path under spec.rules[].http.paths" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: api-ingress
      spec:
        rules:
          - host: api.example.com
            http:
              paths:
                - path: /v1/users
                  pathType: Prefix
                - path: /v1/users/.*
                  pathType: ImplementationSpecific
      YAML

    endpoints.map(&.url).sort!.should eq ["/v1/users", "/v1/users/.*"]
    endpoints.sort_by(&.url).map(&.details.code_paths.first.line).should eq [10, 12]
    endpoints.each do |e|
      e.method.should eq "ANY"
      tag_descriptions(e, "ingress-host").should eq ["api.example.com"]
    end
  end

  # An unresolved template token stands for a host the deploy fills in.
  it "does not read a template placeholder host as a host" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: widgets
        annotations:
          nginx.ingress.kubernetes.io/server-snippet: |
            location /snippet { proxy_pass http://widgets; }
      spec:
        rules:
        - host: __INGRESS_HOST__
          http:
            paths:
            - path: /a
              pathType: Prefix
        - host: "${INGRESS_HOST}"
          http:
            paths:
            - path: /b
              pathType: Prefix
        - host: "{{ .Values.host }}"
          http:
            paths:
            - path: /c
              pathType: Prefix
        - host: <ingress-host>
          http:
            paths:
            - path: /d
              pathType: Prefix
        - host: PLACEHOLDER
          http:
            paths:
            - path: /e
              pathType: Prefix
      YAML

    endpoints.map { |e| {e.url, tag_descriptions(e, "ingress-host")} }.sort!.should eq([
      {"/a", [] of String},
      {"/b", [] of String},
      {"/c", [] of String},
      {"/d", [] of String},
      {"/e", ["PLACEHOLDER"]},
      {"/snippet", [] of String},
      {"/snippet", [] of String},
      {"/snippet", [] of String},
      {"/snippet", [] of String},
      {"/snippet", ["PLACEHOLDER"]},
    ])
  end

  # The line was looked up by the source text, which still had the escapes.
  it "finds the line of a double-quoted path with escapes" do
    endpoints = analyze_ingress <<-'YAML'
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: demo
      spec:
        rules:
        - host: api.example.com
          http:
            paths:
            - path: "/files/(\\w+)\\.json"
              pathType: ImplementationSpecific
            - path: '/it''s'
              pathType: Exact
      YAML

    endpoints.map { |e| {e.url, e.details.code_paths.first.line} }.should eq([
      {"/files/(\\w+).json", 10},
      {"/it's", 12},
    ])
  end

  # ingress-nginx pastes the snippet into each host's `server` block.
  it "reads the locations of a server-snippet on every host of the Ingress" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: demo
        annotations:
          nginx.ingress.kubernetes.io/auth-url: https://auth.example.com/check
          nginx.ingress.kubernetes.io/server-snippet: |
            location = /internal/export {
              auth_basic "ops";
              proxy_pass http://backend;
            }
            location ~ ^/internal/ {
              deny all;
            }
            location /_probe { internal; }
      spec:
        tls:
        - hosts: [api.example.com]
        rules:
        - host: api.example.com
          http:
            paths:
            - path: /
              pathType: Prefix
        - host: www.example.com
          http:
            paths:
            - path: /
              pathType: Prefix
      YAML

    snippet = endpoints.select { |e| tag_descriptions(e, "ingress-source") == ["server-snippet"] }
    snippet.map { |e| {e.url, e.method, e.protocol, tag_descriptions(e, "ingress-host"), e.details.code_paths.first.line} }.should eq([
      {"/internal/export", "ANY", "https", ["api.example.com"], 8},
      {"/internal/export", "ANY", "http", ["www.example.com"], 8},
    ])
    # The snippet's own rule guards it, under the Ingress's tagger; the
    # Ingress's auth-url guards only the locations ingress-nginx generates.
    snippet.each do |e|
      e.tags.select(&.name.==("auth")).map { |t| {t.description, t.tagger, t.line} }.should eq([
        {"Protected by nginx auth_basic \"ops\"", Tag.declared_access_tagger("k8s_ingress"), 9},
      ])
    end
    endpoints.size.should eq(4)
  end

  it "gives a server-snippet the line of its own Ingress document" do
    endpoints = analyze_ingress <<-YAML
      # nginx.ingress.kubernetes.io/server-snippet: in a comment
      apiVersion: v1
      kind: ConfigMap
      metadata:
        name: cm
        annotations:
          nginx.ingress.kubernetes.io/server-snippet: |
            location /cm { proxy_pass http://x; }
      ---
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: demo
        annotations:
          nginx.ingress.kubernetes.io/server-snippet: |
            location /export { proxy_pass http://backend; }
      spec:
        rules:
        - host: api.example.com
          http:
            paths:
            - path: /
              pathType: Prefix
      YAML

    endpoints.sort_by(&.url).map { |e| {e.url, e.details.code_paths.first.line} }.should eq([{"/", 22}, {"/export", 16}])
  end

  it "gives a path repeated across rules and Ingresses the line of its own rule" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: items
      spec:
        template:
          spec:
            containers:
            - name: items
              livenessProbe:
                httpGet:
                  path: /
      ---
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: items
      spec:
        rules:
        - host: items.example.test
          http:
            paths:
            - path: /
              pathType: Prefix
              backend:
                service:
                  name: items
                  port:
                    number: 80
        - host: orders.example.test
          http:
            paths:
            - path: /
              pathType: Prefix
      ---
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: demo
      spec:
        rules:
        - host: demo.example.test
          http:
            paths:
            - path: /
              pathType: Prefix
      YAML

    endpoints.map { |e| {tag_descriptions(e, "ingress-host").first, e.details.code_paths.first.line} }.should eq([
      {"items.example.test", 23}, {"orders.example.test", 33}, {"demo.example.test", 45},
    ])
  end

  it "leaves the line of a `/` rule to that rule, not to an earlier path-less one" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: demo
      spec:
        rules:
        - host: items.example.test
          http:
            paths:
            - pathType: Prefix
              backend:
                service:
                  name: items
                  port:
                    number: 80
        - host: orders.example.test
          http:
            paths:
            - path: /
              pathType: Prefix
      YAML

    orders = endpoints.find! { |e| tag_descriptions(e, "ingress-host").first == "orders.example.test" }
    orders.details.code_paths.first.line.should eq(19)
  end

  it "tags every row of an Ingress whose annotation answers with a redirect" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: old-items
        annotations:
          nginx.ingress.kubernetes.io/permanent-redirect: https://cdn.example.test/items
      spec:
        rules:
        - host: items.example.test
          http:
            paths:
            - path: /old
              pathType: Prefix
      ---
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: moved-orders
        annotations:
          nginx.ingress.kubernetes.io/permanent-redirect: https://orders.example.test/new
          nginx.ingress.kubernetes.io/permanent-redirect-code: "308"
      spec:
        rules:
        - http:
            paths:
            - path: /orders
              pathType: Prefix
      ---
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: promo
        annotations:
          nginx.ingress.kubernetes.io/temporal-redirect: https://demo.example.test/promo
      spec:
        rules:
        - http:
            paths:
            - path: /promo
              pathType: Prefix
      ---
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: odd-code
        annotations:
          nginx.ingress.kubernetes.io/permanent-redirect: https://demo.example.test/items
          nginx.ingress.kubernetes.io/permanent-redirect-code: "200"
      spec:
        rules:
        - http:
            paths:
            - path: /legacy
              pathType: Prefix
      ---
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: served
      spec:
        rules:
        - http:
            paths:
            - path: /served
              pathType: Prefix
      YAML

    endpoints.map { |e| {e.url, tag_descriptions(e, "nginx-redirect")} }.should eq([
      {"/old", ["301 https://cdn.example.test/items"]},
      {"/orders", ["308 https://orders.example.test/new"]},
      {"/promo", ["302 https://demo.example.test/promo"]},
      {"/legacy", ["301 https://demo.example.test/items"]},
      {"/served", [] of String},
    ])
  end

  it "reads an Ingress inside a Helm named template" do
    endpoints = analyze_ingress <<-YAML
      {{- define "demo.ingress" }}
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: {{ .Release.Name }}-ingress
      spec:
        rules:
        - host: {{ .Values.domain }}
          http:
            paths:
            - path: /items
              pathType: Prefix
            - path: /metrics
              pathType: Exact
      {{- end }}
      YAML

    endpoints.map { |e| {e.url, e.method, e.details.code_paths.first.line} }.should eq([
      {"/items", "ANY", 11},
      {"/metrics", "ANY", 13},
    ])
  end

  it "marks endpoints with TLS hosts as https" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata: {name: tls-ingress}
      spec:
        tls:
          - hosts: ["secure.example.com"]
            secretName: tls-secret
        rules:
          - host: secure.example.com
            http:
              paths:
                - path: /admin
                  pathType: Prefix
      YAML

    endpoints.size.should eq 1
    endpoints[0].protocol.should eq "https"
  end

  it "handles multi-document YAML" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: v1
      kind: Service
      metadata: {name: users}
      ---
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata: {name: ing}
      spec:
        rules:
          - http:
              paths:
                - path: /probe
                  pathType: Exact
      YAML
    endpoints.size.should eq 1
    endpoints[0].url.should eq "/probe"
    tag_descriptions(endpoints[0], "ingress-path-type").should eq ["exact"]
  end

  it "extracts legacy extensions v1beta1 ingress paths" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: extensions/v1beta1
      kind: Ingress
      metadata: {name: legacy}
      spec:
        rules:
          - host: legacy.example.com
            http:
              paths:
                - path: /legacy
                  backend:
                    serviceName: legacy
                    servicePort: http
      YAML

    endpoints.size.should eq 1
    endpoints[0].url.should eq "/legacy"
    tag_descriptions(endpoints[0], "ingress-host").should eq ["legacy.example.com"]
    tag_descriptions(endpoints[0], "ingress-backend").should eq ["legacy"]
  end

  it "uses root path for defaultBackend and backend paths without explicit path" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata: {name: defaults}
      spec:
        defaultBackend:
          service:
            name: default-service
            port:
              number: 80
        rules:
          - http:
              paths:
                - backend:
                    service:
                      name: api
                      port:
                        number: 80
      YAML

    endpoints.map(&.url).sort!.should eq ["/", "/"]
    endpoints.map(&.method).should eq ["ANY", "ANY"]
    tag_descriptions(endpoints[0], "ingress-source").should eq ["default-backend"]
    tag_descriptions(endpoints[1], "ingress-source").should eq ["rule"]
    tag_descriptions(endpoints[0], "ingress-backend").should eq ["default-service"]
    tag_descriptions(endpoints[1], "ingress-backend").should eq ["api"]
  end

  it "extracts templated Helm ingress paths with safe defaults" do
    endpoints = analyze_ingress <<-YAML
      {{- if .Values.server.ingress.enabled }}
      apiVersion: networking.k8s.io/v1
      kind: Ingress
      metadata:
        name: {{ include "argo-cd.server.fullname" . }}
      spec:
        rules:
          - host: {{ tpl (.Values.server.ingress.hostname) $ }}
            http:
              paths:
                - path: {{ .Values.server.ingress.path }}
                  pathType: {{ default "Prefix" .Values.server.ingress.pathType }}
                  backend:
                    service:
                      name: {{ include "argo-cd.server.fullname" . }}
                - path: /grpc
                  pathType: Exact
                  backend:
                    service:
                      name: grpc
      {{- end }}
      YAML

    endpoints.map(&.url).sort!.should eq ["/", "/grpc"]
    sources = endpoints.map { |e| tag_descriptions(e, "ingress-source").first }
    sources.uniq!
    sources.should eq ["template"]
    tag_descriptions(endpoints.find! { |e| e.url == "/" }, "ingress-path-type").should eq ["prefix"]
    tag_descriptions(endpoints.find! { |e| e.url == "/grpc" }, "ingress-path-type").should eq ["exact"]
  end

  it "extracts ingress paths from Kubernetes List items" do
    endpoints = analyze_ingress <<-YAML
      apiVersion: v1
      kind: List
      items:
        - apiVersion: networking.k8s.io/v1
          kind: Ingress
          metadata: {name: listed}
          spec:
            rules:
              - http:
                  paths:
                    - path: /listed
                      pathType: Prefix
      YAML

    endpoints.size.should eq 1
    endpoints[0].url.should eq "/listed"
  end

  describe "auth annotations" do
    ingress = ->(annotations : String) do
      <<-YAML
        apiVersion: networking.k8s.io/v1
        kind: Ingress
        metadata:
          name: app
          annotations:
        #{annotations}
        spec:
          defaultBackend:
            service: {name: app, port: {number: 80}}
          rules:
          - host: app.example.com
            http:
              paths:
              - path: /
                pathType: Prefix
                backend:
                  service: {name: app, port: {number: 80}}
        YAML
    end
    guards = ->(endpoints : Array(Endpoint)) do
      endpoints.flat_map { |e| e.tags.select { |t| t.name == "auth" }.map(&.description) }.uniq!
    end

    it "guards every path of an Ingress that enforces auth" do
      {
        %(    nginx.ingress.kubernetes.io/auth-url: "https://auth.example.com/check")                                                 => "Protected by ingress-nginx auth-url https://auth.example.com/check",
        "    nginx.ingress.kubernetes.io/auth-type: basic\n    nginx.ingress.kubernetes.io/auth-secret: basic-auth"                   => "Protected by ingress-nginx auth-type basic",
        %(    nginx.ingress.kubernetes.io/auth-tls-secret: default/ca)                                                                => "Protected by ingress-nginx auth-tls-verify-client on",
        "    nginx.ingress.kubernetes.io/auth-tls-secret: default/ca\n    nginx.ingress.kubernetes.io/auth-tls-verify-client: \"on\"" => "Protected by ingress-nginx auth-tls-verify-client on",
      }.each do |annotations, expected|
        endpoints = analyze_ingress(ingress.call(annotations))
        endpoints.size.should eq(2)
        endpoints.each { |e| e.tags.count(&.name.==("auth")).should eq(1) }
        guards.call(endpoints).should eq([expected])
      end
    end

    it "does not guard annotations that admit callers without credentials" do
      [
        "    nginx.ingress.kubernetes.io/auth-type: basic",
        "    nginx.ingress.kubernetes.io/auth-tls-secret: default/ca\n    nginx.ingress.kubernetes.io/auth-tls-verify-client: optional",
        "    nginx.ingress.kubernetes.io/auth-tls-secret: default/ca\n    nginx.ingress.kubernetes.io/auth-tls-verify-client: optional_no_ca",
        %(    nginx.ingress.kubernetes.io/auth-url: ""),
        "    nginx.ingress.kubernetes.io/rewrite-target: /",
      ].each do |annotations|
        guards.call(analyze_ingress(ingress.call(annotations))).should be_empty
      end
    end

    # A Helm value can render the annotation empty.
    it "marks a guard that rests only on Helm values" do
      {
        %(    nginx.ingress.kubernetes.io/auth-url: "{{ .Values.ingress.authUrl }}")                                                                                                                => "Protected by ingress-nginx auth-url {{ .Values.ingress.authUrl }} (a setting can make it public)",
        "    nginx.ingress.kubernetes.io/auth-type: basic\n    nginx.ingress.kubernetes.io/auth-secret: '{{ if .Values.auth.enabled }}basic-auth{{ end }}'"                                         => "Protected by ingress-nginx auth-type basic (a setting can make it public)",
        "    nginx.ingress.kubernetes.io/auth-url: https://auth.example.com\n    nginx.ingress.kubernetes.io/auth-type: basic\n    nginx.ingress.kubernetes.io/auth-secret: '{{ .Values.secret }}'" => "Protected by ingress-nginx auth-url https://auth.example.com, auth-type basic",
      }.each do |annotations, expected|
        guards.call(analyze_ingress(ingress.call(annotations))).should eq([expected])
      end
    end

    it "gives no guard to an annotation inside a Helm if block" do
      endpoints = analyze_ingress <<-YAML
        apiVersion: networking.k8s.io/v1
        kind: Ingress
        metadata:
          name: app
          annotations:
            {{- if .Values.auth.enabled }}
            nginx.ingress.kubernetes.io/auth-url: "https://auth.example.com/check"
            {{- end }}
        spec:
          rules:
          - host: a.example.com
            http:
              paths:
              - path: /ifauth
                pathType: Prefix
                backend:
                  service: {name: a, port: {number: 80}}
        YAML

      endpoints.map(&.url).should eq(["/ifauth"])
      guards.call(endpoints).should be_empty
    end
  end
end
