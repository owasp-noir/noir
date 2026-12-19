require "../../spec_helper"
require "../../../src/compare/report"

private def contract_param(name, location = "query", type = "string", required = false, choices = nil)
  param = Param.new(name, "", location)
  param.schema = ParamSchema.new(type, enum_values: choices) if type
  param.required = required
  param
end

private def contract_report(code, spec)
  left = Endpoint.new("/orders/:id", "POST", code, Details.new(PathInfo.new("app.rb", 12)))
  right = Endpoint.new("/orders/{orderId}", "POST", spec, Details.new(PathInfo.new("api.yml", 31)))
  Noir::Compare::Report.new([left], [right])
end

describe "OpenAPI contract comparison" do
  it "reserves exact pairs before resolving equivalent templates, regardless of order" do
    code = [Endpoint.new("/a/:id", "get"), Endpoint.new("/a/{x}", "GET")]
    spec = [Endpoint.new("/a/{x}", "GET"), Endpoint.new("/a/{y}", "GET")]
    report = Noir::Compare::Report.new(code, spec)
    report.matches.map(&.path_parameters).should eq([{"x" => "x"}, {"id" => "y"}])
    report.matches.should eq(Noir::Compare::Report.new(code.reverse, spec.reverse).matches)
  end

  it "keeps literal segments, case, catch-all paths, optional slots and verbs distinct" do
    paths = %w[/a/last /A/:item /a/*rest /a/{rest:path} /a/:item? /a/{*rest} /a/<path:rest>]
    code = paths.map { |path| Endpoint.new(path, "GET") }
    code << Endpoint.new("/a/:id", "DELETE")
    report = Noir::Compare::Report.new(code, [Endpoint.new("/a/{id}", "GET")])
    report.routes.code_only.size.should eq(code.size)
    report.routes.spec_only.size.should eq(1)
    report.routes.ambiguous.should be_empty
  end

  it "does not treat literal braces or action suffixes as interchangeable variables" do
    code = [Endpoint.new("/orders/:id", "GET"), Endpoint.new("/books:search", "POST")]
    spec = [Endpoint.new("/orders/{}", "GET"), Endpoint.new("/books:cancel", "POST")]
    routes = Noir::Compare::Routes.match(code, spec)
    routes.pairs.should be_empty
    routes.code_only.size.should eq(2)
    routes.spec_only.size.should eq(2)
  end

  it "keeps header matching case insensitive without losing the name of a moved field" do
    code = [contract_param("X-Region", "header"), contract_param("X-Mode", "header")]
    spec = [contract_param("x-region", "header"), contract_param("X-Mode", "query")]
    changes = contract_report(code, spec).mismatched.first.differences
    changes.map(&.changed).should eq([["location"]])
    changes.first.code.not_nil!.name.should eq("X-Mode")
  end

  it "reserves all ambiguous candidates and reports them deterministically" do
    code = [Endpoint.new("/a/:id", "GET")]
    spec = [Endpoint.new("/a/{z}", "GET"), Endpoint.new("/a/{a}", "GET")]
    routes = Noir::Compare::Routes.match(code, spec)
    routes.ambiguous.first.spec.map(&.path).should eq(%w[/a/{a} /a/{z}])
    routes.ambiguous.should eq(Noir::Compare::Routes.match(code, spec.reverse).ambiguous)
    routes.spec_only.should be_empty
    routes.pairs.should be_empty
  end

  it "maps path names only and compares enum membership independently of order" do
    left = ["red", "blue"] of ParamSchema::Scalar
    right = left.reverse
    code = [contract_param("id", "path", "string", true, left), contract_param("id")]
    spec = [contract_param("orderId", "path", "string", true, right), contract_param("id")]
    contract_report(code, spec).matches.size.should eq(1)
    spec.first.schema.not_nil!.enum_values.not_nil! << "green"
    result = contract_report(code, spec)
    diff = result.mismatched.first.differences.first
    diff.changed.should eq(["enum"])
    diff.code.not_nil!.name.should eq("id")
    diff.spec.not_nil!.name.should eq("orderId")
    left.clear
    diff.code.not_nil!.constraints.enum_values.should eq(%w[red blue])
  end

  it "reports compatible additions, absent fields, moves and both sides of a constraint change" do
    code = [contract_param("added"), contract_param("currency", "json", "integer", true)]
    spec = [contract_param("removed"), contract_param("currency", "form")]
    report = contract_report(code, spec)
    changes = report.mismatched.first.differences
    changes.map(&.changed).should eq([%w[location type required], ["presence"], ["presence"]])
    changes.first.code.not_nil!.sources.first.line.should eq(12)
    changes.first.spec.not_nil!.sources.first.path.should eq("api.yml")
    changes[1].spec.should be_nil
    changes[2].code.should be_nil
    changes[1].code.not_nil!.constraints.required.should be_false
  end

  it "keeps unknown metadata distinct from false and from confirmed differences" do
    code = [contract_param("x", "query", nil, nil)]
    result = contract_report(code, [contract_param("x")])
    result.incomplete.first.differences.first.unknown.should eq(%w[type required])
    result.matches.should be_empty
    contract_report(code, code).incomplete.size.should eq(1)
    diff = contract_report(code, [contract_param("x", "form")]).mismatched.first.differences.first
    diff.changed.should eq(["location"])
    diff.unknown.should eq(%w[type required])
  end

  it "compares nested object properties inside array items" do
    fields = ["string", "integer"].map do |type|
      param = contract_param("items", "json")
      item = ParamSchema.new("object", properties: [contract_param("price", "json", type)])
      param.schema = ParamSchema.new("array", items: item)
      param
    end
    diff = contract_report([fields.first], [fields.last]).mismatched.first.differences.first
    diff.code.not_nil!.name.should eq("items[].price")
    diff.changed.should eq(["type"])
  end
end
