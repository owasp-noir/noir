require "../../spec_helper"
require "../../../src/models/request_schema_diff"

private def request_field(name = "locale", type : String? = "string", required : Bool? = false,
                          location = "json", values : Array(ParamSchema::Scalar)? = nil)
  field = Param.new(name, "", location)
  field.required = required
  field.schema = ParamSchema.new(type, enum_values: values) if type
  field
end

describe Noir::RequestSchemaDiff do
  it "matches body aliases by location, ignoring examples and field order" do
    old = request_field(location: "body")
    old.value = "en"
    other = request_field(location: "query")
    Noir::RequestSchemaDiff.compare([old, other], [other, request_field]).changes.should be_empty

    diff = Noir::RequestSchemaDiff.compare([old, other], [request_field(required: true), other])
    diff.added.should be_empty
    diff.removed.should be_empty
    diff.changes.size.should eq(1)
    field = diff.changes.first
    field.param_type.should eq("json")
    field.name.should eq("locale")
    field.before.not_nil!.required.should be_false
    field.after.not_nil!.required.should be_true
    field.breaking?.should be_true
  end

  it "preserves missing fields and separates new required, optional and unknown inputs" do
    fields = [request_field(required: true), request_field("opt"), request_field("maybe", required: nil)]
    diff = Noir::RequestSchemaDiff.compare([] of Param, fields)
    diff.added.should eq(fields)
    diff.changes.map(&.classification).should eq(%w[breaking compatible unverified])
    diff.changes.each(&.before.should(be_nil))
    removed = Noir::RequestSchemaDiff.compare(fields, [] of Param)
    removed.removed.should eq(fields)
    removed.changes.each do |change|
      change.after.should be_nil
      change.classification.should eq("unverified")
    end
  end

  it "does not assume that an input of unknown type or requiredness was optional" do
    known = request_field(required: true)
    [request_field(required: nil), request_field(type: nil, required: true)].each do |unknown|
      Noir::RequestSchemaDiff.compare([unknown], [known]).changes.first.classification.should eq("unverified")
      Noir::RequestSchemaDiff.compare([known], [unknown]).changes.first.classification.should eq("unverified")
    end
    # The type was lost but the change in requiredness is conclusive.
    Noir::RequestSchemaDiff.compare([request_field], [request_field(type: nil, required: true)]).changes.first.breaking?.should be_true
  end

  it "recognizes incompatible types and widening from integer to number" do
    integer = request_field(type: "integer")
    number = request_field(type: "number")
    Noir::RequestSchemaDiff.compare([request_field], [integer]).changes.first.breaking?.should be_true
    Noir::RequestSchemaDiff.compare([integer], [number]).changes.first.classification.should eq("compatible")
    Noir::RequestSchemaDiff.compare([number], [integer]).changes.first.breaking?.should be_true
    Noir::RequestSchemaDiff.compare([request_field(required: true)], [request_field]).changes.first.classification.should eq("compatible")
  end

  it "compares enum choices as typed sets, including replacement and expansion" do
    old = request_field(values: ["en", "ko"] of ParamSchema::Scalar)
    reordered = request_field(values: ["ko", "en", "en"] of ParamSchema::Scalar)
    Noir::RequestSchemaDiff.compare([old], [reordered]).changes.should be_empty
    current = request_field(values: ["ko"] of ParamSchema::Scalar)
    change = Noir::RequestSchemaDiff.compare([old], [current]).changes.first
    change.breaking?.should be_true
    change.before.not_nil!.enum_values.should eq(["en", "ko"])
    change.after.not_nil!.enum_values.should eq(["ko"])
    Noir::RequestSchemaDiff.compare([current], [old]).changes.first.classification.should eq("compatible")
    Noir::RequestSchemaDiff.compare([old], [request_field]).changes.first.classification.should eq("compatible")
    replaced = request_field(values: ["ko", "es"] of ParamSchema::Scalar)
    Noir::RequestSchemaDiff.compare([old], [replaced]).changes.first.breaking?.should be_true
  end

  it "only flags a new restriction when it excludes previously valid values" do
    boolean = request_field(type: "boolean")
    both = request_field(type: "boolean", values: [true, false] of ParamSchema::Scalar)
    yes = request_field(type: "boolean", values: [true] of ParamSchema::Scalar)
    Noir::RequestSchemaDiff.compare([boolean], [both]).changes.first.classification.should eq("compatible")
    Noir::RequestSchemaDiff.compare([boolean], [yes]).changes.first.classification.should eq("breaking")
    Noir::RequestSchemaDiff.compare([request_field(type: nil)], [yes]).changes.first.classification.should eq("unverified")
    numbers = request_field(type: "number", values: [1_i64, 2.0] of ParamSchema::Scalar)
    integers = request_field(type: "integer")
    Noir::RequestSchemaDiff.compare([numbers], [integers]).changes.first.classification.should eq("compatible")
  end

  it "distinguishes unknown object properties from a known empty list" do
    opaque = request_field("options", type: "object")
    empty = opaque
    empty.schema = ParamSchema.new("object", properties: [] of Param)
    known = opaque
    known.schema = ParamSchema.new("object", properties: [request_field(required: true)])

    change = Noir::RequestSchemaDiff.compare([opaque], [known]).changes.first
    change.name.should eq("options.locale")
    change.classification.should eq("unverified")
    change.before.not_nil!.required.should be_nil
    change.after.not_nil!.required.should be_true
    reverse = Noir::RequestSchemaDiff.compare([known], [opaque]).changes.first
    reverse.classification.should eq("unverified")
    reverse.before.not_nil!.required.should be_true
    reverse.after.not_nil!.required.should be_nil
    Noir::RequestSchemaDiff.compare([empty], [known]).changes.first.breaking?.should be_true
  end

  it "compares nested fields and array items only inside existing containers" do
    reports = ->(field : Param) do
      param = request_field("reports")
      param.schema = ParamSchema.new("array", items: ParamSchema.new("object", properties: [field]))
      param
    end
    old = reports.call(request_field)
    current = reports.call(request_field(required: true))
    diff = Noir::RequestSchemaDiff.compare([old], [current])
    diff.changes.map(&.name).should eq(["reports[].locale"])
    diff.changes.first.breaking?.should be_true
    Noir::RequestSchemaDiff.compare([] of Param, [current]).changes.map(&.classification).should eq(["compatible"])

    current.schema = ParamSchema.new("array", items: ParamSchema.new("integer"))
    Noir::RequestSchemaDiff.compare([old], [current]).changes.first.name.should eq("reports[]")
  end
end

describe Noir::RequestSchemaDiff do
  it "allows widening a null-only field to a nullable enum" do
    only = request_field(type: "null")
    widened = request_field
    widened.schema = ParamSchema.new("string", nullable: true, enum_values: ["en"] of ParamSchema::Scalar)
    Noir::RequestSchemaDiff.compare([only], [widened]).changes.first.classification.should eq("compatible")
    Noir::RequestSchemaDiff.compare([widened], [only]).changes.first.breaking?.should be_true
    Noir::RequestSchemaDiff.compare([only], [request_field]).changes.first.breaking?.should be_true
  end

  it "distinguishes removing null or a type from widening a request field" do
    plain = request_field(type: "number")
    nullable = request_field
    nullable.schema = ParamSchema.new("number", nullable: true)
    union = request_field
    union.schema = ParamSchema.new("number", nullable: true, types: %w[number string])
    Noir::RequestSchemaDiff.compare([plain], [nullable]).changes.first.classification.should eq("compatible")
    Noir::RequestSchemaDiff.compare([nullable], [plain]).changes.first.breaking?.should be_true
    Noir::RequestSchemaDiff.compare([nullable], [union]).changes.first.classification.should eq("compatible")
    Noir::RequestSchemaDiff.compare([union], [nullable]).changes.first.breaking?.should be_true
  end
end
