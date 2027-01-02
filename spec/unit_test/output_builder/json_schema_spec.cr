require "../../spec_helper"
require "../../../src/output_builder/json"
require "../../../src/output_builder/jsonl"
require "../../../src/models/endpoint"
require "../../../src/models/passive_scan"
require "../../../src/models/openapi_coverage"
require "../../../src/utils/utils"
require "json"

# docs/static/schemas/report-v1.schema.json is the published contract for
# `noir scan -f json` (#4323). These examples keep it and the serializers in
# step: a field added to a model without a schema entry, a schema entry no
# model writes any more, and a field marked required that a report can omit
# all fail here. CI also validates real scans with a JSON Schema validator
# (scripts/validate_report_schema.sh); this covers the fields those scans
# might not reach.
private REPORT_SCHEMA_DIR  = File.join(__DIR__, "../../../docs/static/schemas")
private REPORT_SCHEMA_FILE = "report-v#{OutputBuilderJson::SCHEMA_VERSION}.schema.json"

private def schema_docs : Hash(String, JSON::Any)
  {REPORT_SCHEMA_FILE, "ai-context.schema.json"}.to_h do |name|
    {name, JSON.parse(File.read(File.join(REPORT_SCHEMA_DIR, name)))}
  end
end

# Enough of JSON Schema for the keywords these two files use. It records
# every property location it visits so the examples can ask which declared
# properties a report never exercised.
private class ReportSchemaWalker
  getter errors = [] of String
  getter visited = Set(String).new

  # With `minimal`, an object may hold only the properties its schema
  # requires: a report of bare models shows what is always written.
  def initialize(@docs : Hash(String, JSON::Any), @minimal = false)
  end

  def check(value : JSON::Any, at : String = "#{REPORT_SCHEMA_FILE}#", path : String = "$") : Nil
    check(value, node(at), at, path)
  end

  private def check(value : JSON::Any, schema : JSON::Any, at : String, path : String) : Nil
    if ref = schema["$ref"]?
      return check(value, resolve(ref.as_s, at), path)
    end

    if branches = schema["anyOf"]?
      matched = branches.as_a.each_index.any? do |index|
        branch = ReportSchemaWalker.new(@docs)
        branch.check(value, "#{at}/anyOf/#{index}", path)
        branch.errors.empty?
      end
      @errors << "#{path}: matches no anyOf branch" unless matched
      return
    end

    if expected = schema["const"]?
      @errors << "#{path}: #{value.to_json} is not #{expected.to_json}" unless value == expected
    end
    if choices = schema["enum"]?
      @errors << "#{path}: #{value.to_json} is not one of #{choices.to_json}" unless choices.as_a.includes?(value)
    end
    if type = schema["type"]?
      types = type.as_a?.try(&.map(&.as_s)) || [type.as_s]
      unless types.any? { |name| type?(value, name) }
        @errors << "#{path}: #{value.to_json} is not of type #{types.join(" or ")}"
        return
      end
    end
    if (minimum = schema["minimum"]?) && (number = value.as_i64?) && number < minimum.as_i64
      @errors << "#{path}: #{number} is below #{minimum}"
    end
    if (min_length = schema["minLength"]?) && (text = value.as_s?) && text.size < min_length.as_i
      @errors << "#{path}: shorter than #{min_length}"
    end

    if object = value.as_h?
      check_object(object, schema, at, path)
    elsif array = value.as_a?
      if (min_items = schema["minItems"]?) && array.size < min_items.as_i
        @errors << "#{path}: fewer than #{min_items} items"
      end
      if (max_items = schema["maxItems"]?) && array.size > max_items.as_i
        @errors << "#{path}: more than #{max_items} items"
      end
      if schema["items"]?
        array.each_with_index { |item, index| check(item, "#{at}/items", "#{path}[#{index}]") }
      end
    end
  end

  private def check_object(object : Hash(String, JSON::Any), schema : JSON::Any, at : String, path : String) : Nil
    properties = schema["properties"]?.try(&.as_h) || {} of String => JSON::Any
    required = schema["required"]?.try(&.as_a.map(&.as_s)) || [] of String
    (required - object.keys).each { |key| @errors << "#{path}: required `#{key}` is missing" }
    if (min_properties = schema["minProperties"]?) && object.size < min_properties.as_i
      @errors << "#{path}: fewer than #{min_properties} properties"
    end

    extra = schema["additionalProperties"]?
    object.each do |key, child|
      if properties.has_key?(key)
        location = "#{at}/properties/#{key}"
        @visited << location
        @errors << "#{path}.#{key}: written for a bare model but not required" if @minimal && !required.includes?(key)
        check(child, location, "#{path}.#{key}")
      elsif extra.try(&.as_h?)
        check(child, "#{at}/additionalProperties", "#{path}.#{key}")
      elsif extra.try(&.raw) == false
        @errors << "#{path}: `#{key}` is not in the schema"
      end
    end
  end

  private def type?(value : JSON::Any, name : String) : Bool
    raw = value.raw
    case name
    when "object"  then raw.is_a?(Hash)
    when "array"   then raw.is_a?(Array)
    when "string"  then raw.is_a?(String)
    when "integer" then raw.is_a?(Int64)
    when "number"  then raw.is_a?(Int64) || raw.is_a?(Float64)
    when "boolean" then raw.is_a?(Bool)
    else                false
    end
  end

  # `ref` is relative to the document holding `at`.
  private def resolve(ref : String, at : String) : String
    target, _, pointer = ref.partition('#')
    target = at.partition('#')[0] if target.empty?
    "#{target}##{pointer}"
  end

  private def node(location : String) : JSON::Any
    document, _, pointer = location.partition('#')
    pointer.split('/').reject(&.empty?).reduce(@docs[document]) do |current, key|
      current.as_a? ? current[key.to_i] : current[key]
    end
  end
end

# Every property location the report schema declares, in the walker's spelling.
private def declared_properties(schema : JSON::Any, at : String = "#{REPORT_SCHEMA_FILE}#") : Array(String)
  found = [] of String
  object = schema.as_h? || return found
  if properties = object["properties"]?
    properties.as_h.each do |key, child|
      found << "#{at}/properties/#{key}"
      found.concat(declared_properties(child, "#{at}/properties/#{key}"))
    end
  end
  if definitions = object["$defs"]?
    definitions.as_h.each { |key, child| found.concat(declared_properties(child, "#{at}/$defs/#{key}")) }
  end
  {"items", "additionalProperties"}.each do |key|
    object[key]?.try { |child| found.concat(declared_properties(child, "#{at}/#{key}")) }
  end
  found
end

private def schema_test_passive_result : PassiveScanResult
  rule = PassiveScan.new(YAML.parse(<<-YAML))
    id: schema-rule
    info:
      name: "Schema rule"
      author: ["noir"]
      severity: "high"
      description: "Matches a debug flag"
      reference: ["https://example.com"]
    matchers-condition: "or"
    matchers:
      - type: "regex"
        patterns: ["DEBUG"]
        condition: "or"
    category: "misconfiguration"
    techs: ["*"]
    YAML
  PassiveScanResult.new(rule, "app.py", 3, "DEBUG = True")
end

# One endpoint carrying every optional field a model can write.
private def full_endpoint : Endpoint
  details = Details.new(PathInfo.new("app/routes.py", 12))
  details.status_code = 200
  details.technology = "python_flask"
  details.technologies = ["oas3", "python_flask"]
  details.project = "services/api"
  details.origins = [Origin.new("python_flask", "source", "services/api", "web", "v2", "api")]

  inner = Param.new("street", "", "json")
  schema = ParamSchema.new("object",
    enum_values: ["a", 1_i64, true, 1.5] of ParamSchema::Scalar,
    properties: [inner],
    items: ParamSchema.new("string", nullable: true, types: %w[string integer]))
  param = Param.new("address", "", "json")
  param.schema = schema
  param.required = true
  param.add_tag(Tag.new("pii", "Personal data", "pii"))

  clause = Access::Clause.new([Access::Atom.new(:role, "ADMIN")], "@roles_required", "app/routes.py", 11)
  endpoint = Endpoint.new("/users/{id}", "POST", [param], details, true)
  endpoint.protocol = "http"
  endpoint.kind = "page"
  endpoint.add_tag(Tag.new("auth", "Protected by @roles_required", "flask_auth", "app/routes.py", 11, [clause]))
  endpoint.push_callee(Callee.new("User.update", "app/models.py", 40))

  context = AIContext.new
  context.push_sink(AIContextEntry.new("sql", "db.execute", "callee", "SQL execution", "app/models.py", 41, 80, "41: db.execute(q)"))
  endpoint.ai_context = context

  service = ServiceEndpoint.new("services/billing", "GET", "/invoices", "v1")
  edge = ServiceEdge.new(service, "url", "app/routes.py", 20)
  endpoint.service_variant = "json"
  endpoint.calls = [ServiceCall.new(AIContextEntry.new("http_client", "requests.get"), "/invoices", "GET", [edge])]
  endpoint.called_by = [edge]
  endpoint.metadata = {"action" => "android.intent.action.VIEW"}

  handler = Handler.new("update_user", "app/routes.py", 13)
  handler.dispatch_path = "app/base.py"
  handler.other_locations = [Handler::Location.new("update_user", "app/legacy.py", 7, "app/base.py")]
  endpoint.handler = handler
  endpoint.mark_resolution("prefix", Endpoint::RESOLUTION_HEURISTIC)
  endpoint.ownership = [CodeOwnership.new("app/routes.py", ["@org/api", "@alice"], "/app/", ".github/CODEOWNERS")]
  endpoint
end

private def full_report : JSON::Any
  builder = OutputBuilderJson.new(create_test_options)
  builder.io = IO::Memory.new
  builder.scan_technologies = ["python_flask"]
  builder.openapi_coverage = Noir::OpenAPICoverage.new
  builder.analyzer_failures = [AnalyzerFailure.new("go_gin", "analyzer raised")]
  builder.print([full_endpoint], [schema_test_passive_result])
  JSON.parse(builder.io.to_s)
end

describe "JSON report schema" do
  it "versions the report with the schema's constant" do
    report = full_report
    schema = schema_docs[REPORT_SCHEMA_FILE]

    report["schema_version"].as_i.should eq(OutputBuilderJson::SCHEMA_VERSION)
    schema["properties"]["schema_version"]["const"].as_i.should eq(OutputBuilderJson::SCHEMA_VERSION)
    schema["$id"].as_s.should end_with("/schemas/#{REPORT_SCHEMA_FILE}")
    report.as_h.keys.first.should eq("schema_version")
  end

  it "describes every field of a fully populated report" do
    walker = ReportSchemaWalker.new(schema_docs)
    walker.check(full_report)

    walker.errors.should be_empty
    # A declared property no model writes is a stale contract.
    (declared_properties(schema_docs[REPORT_SCHEMA_FILE]) - walker.visited.to_a).should be_empty
  end

  it "requires exactly the fields bare models always write" do
    endpoint = Endpoint.new("/health", "GET", [Param.new("verbose", "", "query")], Details.new(PathInfo.new("app.py")))
    endpoint.add_tag(Tag.new("health", "Health check", "health"))
    endpoint.push_callee(Callee.new("ping"))

    builder = OutputBuilderJson.new(create_test_options)
    builder.io = IO::Memory.new
    builder.analyzer_failures = [AnalyzerFailure.new("go_gin", "analyzer raised")]
    builder.print([endpoint], [schema_test_passive_result])

    walker = ReportSchemaWalker.new(schema_docs, minimal: true)
    walker.check(JSON.parse(builder.io.to_s))
    walker.errors.should be_empty
  end

  it "includes scan metadata even when no scan ran" do
    builder = OutputBuilderJson.new(create_test_options)
    builder.io = IO::Memory.new
    builder.print([] of Endpoint)
    report = JSON.parse(builder.io.to_s)

    report["scan_technologies"].as_a.should be_empty
    report["coverage"]["openapi"]["status"].as_s.should eq("disabled")
    %w[scan_technologies coverage].each do |key|
      incomplete = report.as_h.dup
      incomplete.delete(key)
      walker = ReportSchemaWalker.new(schema_docs)
      walker.check(JSON::Any.new(incomplete))
      walker.errors.should eq(["$: required `#{key}` is missing"])
    end
  end

  it "rejects a field the schema does not declare" do
    report = full_report.as_h
    report["endpoints"].as_a[0].as_h["undeclared"] = JSON::Any.new("x")

    walker = ReportSchemaWalker.new(schema_docs)
    walker.check(JSON::Any.new(report))
    walker.errors.should eq(["$.endpoints[0]: `undeclared` is not in the schema"])
  end

  it "matches each JSONL line to jsonl_line" do
    builder = OutputBuilderJsonl.new(create_test_options)
    builder.io = IO::Memory.new
    builder.analyzer_failures = [AnalyzerFailure.new("go_gin", "analyzer raised")]
    builder.print([full_endpoint], [schema_test_passive_result])

    lines = builder.io.to_s.lines
    lines.size.should eq(3)
    lines.each do |line|
      walker = ReportSchemaWalker.new(schema_docs)
      walker.check(JSON.parse(line), "#{REPORT_SCHEMA_FILE}#/$defs/jsonl_line")
      walker.errors.should be_empty
    end
  end
end
