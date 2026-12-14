require "spec"
require "../../../src/models/endpoint"

describe ServiceEndpoint do
  it "leaves the variant key out of JSON and YAML when it is nil" do
    endpoint = ServiceEndpoint.new("orders", "GET", "/orders")

    json = JSON.parse(endpoint.to_json)
    json["project"].as_s.should eq("orders")
    json["method"].as_s.should eq("GET")
    json["url"].as_s.should eq("/orders")
    json.as_h.keys.sort!.should eq(%w[method project url])

    yaml = YAML.parse(endpoint.to_yaml)
    yaml["project"].as_s.should eq("orders")
    yaml["method"].as_s.should eq("GET")
    yaml["url"].as_s.should eq("/orders")
    yaml.as_h.keys.map(&.as_s).sort!.should eq(%w[method project url])
  end

  it "writes the variant to JSON and YAML when it is set" do
    endpoint = ServiceEndpoint.new("orders", "GET", "/orders", variant: "v2")

    json = JSON.parse(endpoint.to_json)
    json.as_h.keys.sort!.should eq(%w[method project url variant])
    json["variant"].as_s.should eq("v2")

    yaml = YAML.parse(endpoint.to_yaml)
    yaml.as_h.keys.map(&.as_s).sort!.should eq(%w[method project url variant])
    yaml["variant"].as_s.should eq("v2")
  end

  it "round-trips with and without a variant" do
    [nil, "v2"].each do |variant|
      endpoint = ServiceEndpoint.new("orders", "GET", "/orders", variant)

      ServiceEndpoint.from_json(endpoint.to_json).should eq(endpoint)
      ServiceEndpoint.from_yaml(endpoint.to_yaml).should eq(endpoint)
    end
  end
end

describe ServiceEdge do
  it "round-trips through JSON and YAML with the nested endpoint variant" do
    target = ServiceEndpoint.new("orders", "GET", "/orders", variant: "v2")
    edge = ServiceEdge.new(target, "path_exact", "src/client.cr", 12)

    json = JSON.parse(edge.to_json)
    json["endpoint"]["project"].as_s.should eq("orders")
    json["endpoint"]["method"].as_s.should eq("GET")
    json["endpoint"]["url"].as_s.should eq("/orders")
    json["endpoint"]["variant"].as_s.should eq("v2")
    json["matched_by"].as_s.should eq("path_exact")
    json["path"].as_s.should eq("src/client.cr")
    json["line"].as_i.should eq(12)

    yaml = YAML.parse(edge.to_yaml)
    yaml["endpoint"]["project"].as_s.should eq("orders")
    yaml["endpoint"]["method"].as_s.should eq("GET")
    yaml["endpoint"]["url"].as_s.should eq("/orders")
    yaml["endpoint"]["variant"].as_s.should eq("v2")
    yaml["matched_by"].as_s.should eq("path_exact")
    yaml["path"].as_s.should eq("src/client.cr")
    yaml["line"].as_i.should eq(12)

    ServiceEdge.from_json(edge.to_json).should eq(edge)
    ServiceEdge.from_yaml(edge.to_yaml).should eq(edge)
  end

  it "keeps the nested endpoint variant out of the output when it is nil" do
    target = ServiceEndpoint.new("orders", "GET", "/orders")
    edge = ServiceEdge.new(target, "path_exact", "src/client.cr", 12)

    JSON.parse(edge.to_json)["endpoint"].as_h.keys.sort!.should eq(%w[method project url])
    YAML.parse(edge.to_yaml)["endpoint"].as_h.keys.map(&.as_s).sort!.should eq(%w[method project url])
  end
end
