require "../../../spec_helper"
require "../../../../src/compare/inputs"
require "../../../../src/compare/report"

private CONTRACT_ROOT = "./spec/functional_test/fixtures/compare"

private def compare_fixture(format)
  spec = Noir::Compare::Inputs.document("#{CONTRACT_ROOT}/selected.yaml")
  code = Noir::Compare::Inputs.implementation(Noir::Compare::Inputs.options(CONTRACT_ROOT))
  String.build { |io| Noir::Compare::Report.new(code, spec).write(io, format) }
end

describe "OpenAPI contract comparison", tags: "functional" do
  it "keeps the selected contract separate through the final JSON report" do
    report = JSON.parse(compare_fixture("json"))
    report["summary"].as_h.transform_values(&.as_i).should eq({
      "matches" => 1, "code_only" => 1, "spec_only" => 1,
      "mismatched" => 1, "incomplete" => 0, "ambiguous" => 1,
    })
    report["matches"][0]["code"]["path"].should eq("/ready")
    report["code_only"][0]["path"].should eq("/local")
    report["spec_only"][0]["path"].should eq("/remote")
    report["ambiguous"][0]["code"].as_a.map(&.["path"].as_s).should eq(%w[/items/{id} /items/{sku}])
    report.to_json.should_not contain("unrelated.json")
    order = report["mismatched"][0]
    order["path_parameters"]["id"].should eq("orderId")
    fields = order["differences"].as_a.to_h { |diff| {(diff["code"].as_h? ? diff["code"] : diff["spec"])["name"].as_s, diff} }
    currency = fields["currency"]
    currency["changed"].should eq(["required"])
    currency["code"]["constraints"]["required"].as_bool.should be_true
    currency["spec"]["constraints"]["required"].as_bool.should be_false
    currency["code"]["sources"][0]["path"].as_s.should end_with("app.py")
    currency["code"]["sources"][0]["line"].as_i.should eq(13)
    currency["spec"]["sources"][0]["path"].as_s.should end_with("selected.yaml")
    currency["spec"]["sources"][0]["line"].as_i.should eq(5)
    fields["quantity"]["changed"].should eq(["type"])
    fields["quantity"]["code"]["constraints"]["data_type"].should eq("integer")
    fields["quantity"]["spec"]["constraints"]["data_type"].should eq("string")
    fields["note"]["spec"].raw.should be_nil
    fields["comment"]["code"].raw.should be_nil
    fields["id"]["unknown"].should eq(["type", "required"])
    fields["id"]["spec"]["constraints"]["data_type"].should eq("integer")
  end

  it "prints both values and declaration locations in text" do
    text = compare_fixture("text")
    text.should contain("app.py:13")
    text.should contain("selected.yaml:5")
    text.should contain("code json.currency type=string required=true")
    text.should contain("spec json.currency type=string required=false")
    text.should contain("ambiguous=1")
    text.should_not contain("/other")
  end

  it "leaves normal scan merging intact after a comparison" do
    compare_fixture("json")
    app = NoirRunner.new(Noir::Compare::Inputs.options(CONTRACT_ROOT))
    app.detect
    app.analyze
    ready = app.endpoints.select { |ep| ep.url == "/ready" }
    ready.size.should eq(1)
    ready.first.params.map(&.name).should contain("extra")
    ready.first.details.code_paths.map { |loc| File.basename(loc.path) }.sort!.should eq(%w[app.py selected.yaml unrelated.json])
  end
end
