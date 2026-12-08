require "../../../spec_helper"
require "../../../../src/detector/detectors/specification/*"

describe "Detect Traefik dynamic config" do
  options = create_test_options
  instance = Detector::Specification::Traefik.new options

  it "detects traefik dynamic yaml" do
    content = <<-YAML
      http:
        routers:
          api:
            rule: "Host(`api.example.com`) && PathPrefix(`/v1`)"
      YAML

    instance.detect("traefik.yml", content).should be_true
  end

  it "detects ingressroute yaml" do
    content = <<-YAML
      apiVersion: traefik.io/v1alpha1
      kind: IngressRoute
      spec:
        routes:
          - match: Host(`example.com`) && Path(`/admin`)
      YAML

    instance.detect("ingressroute.yaml", content).should be_true
  end

  it "detects traefik toml" do
    content = <<-TOML
      [http.routers.api]
      rule = "Host(`api.example.com`) && PathPrefix(`/v1`)"
      TOML

    instance.detect("traefik.toml", content).should be_true
  end

  it "code_locator" do
    locator = CodeLocator.instance
    locator.clear Noir::LocatorKeys::TRAEFIK_SPEC
    instance.detect("traefik.yaml", "http:\n  routers:\n    api:\n      rule: \"Path(`/v1`)\"")
    locator.all(Noir::LocatorKeys::TRAEFIK_SPEC).should eq(["traefik.yaml"])
  end

  it "rejects unrelated yaml" do
    instance.detect("app.yaml", "version: '3.9'\nservices:\n  app:\n    image: test").should be_false
  end

  it "rejects marker-bearing yaml that is not a traefik config" do
    content = <<-YAML
      network:
        routers:
          - model: home
      YAML

    instance.detect("inventory.yaml", content).should be_false
  end

  it "detects Compose router rules in service and Swarm labels" do
    compose = <<-YAML
      x-labels: &labels
        traefik.http.routers.api.rule: 'PathPrefix(`/v1`)'
      services:
        api:
          image: test
          labels: *labels
      YAML
    swarm = <<-YAML
      services:
        api:
          image: test
          deploy:
            labels:
              - 'traefik.http.routers.api.rule=PathPrefix(`/v1`)'
      YAML
    instance.detect("compose.yml", compose).should be_true
    instance.detect("stack.yml", swarm).should be_true
  end

  it "requires a router rule in a supported Compose label collection" do
    compose = <<-YAML
      x-labels:
        traefik.http.routers.api.rule: 'PathPrefix(`/v1`)'
      services:
        api:
          image: test
          environment:
            EXAMPLE: 'traefik.http.routers.api.rule=PathPrefix(`/v1`)'
          labels:
            traefik.http.routers.api.entrypoints: web
      YAML
    instance.detect("compose.yml", compose).should be_false
  end

  it "detects multi-document yaml with IngressRoute in a later document" do
    content = <<-YAML
      apiVersion: v1
      kind: Service
      metadata:
        name: api
      ---
      apiVersion: traefik.io/v1alpha1
      kind: IngressRoute
      spec:
        routes:
          - match: PathPrefix(`/v1`)
      YAML

    instance.detect("manifests.yaml", content).should be_true
  end

  it "rejects commented traefik labels, commented TOML, and non-IngressRoute traefik.io CRDs" do
    compose = <<-YAML
      services:
        app:
          image: test
          # labels:
          #   - "traefik.http.routers.api.rule=PathPrefix(`/v1`)"
      YAML
    instance.detect("docker-compose.yml", compose).should be_false

    middleware = <<-YAML
      apiVersion: traefik.io/v1alpha1
      kind: Middleware
      metadata:
        name: strip
      YAML
    instance.detect("middleware.yaml", middleware).should be_false

    toml = "# [http.routers.api]\n# rule = \"Path(`/v1`)\"\n"
    instance.detect("traefik.toml", toml).should be_false
  end

  it "rejects invalid yaml even when it carries a traefik label" do
    instance.detect("broken.yaml", "labels:\n  - traefik.http.routers.api.rule: [broken").should be_false
  end
end
