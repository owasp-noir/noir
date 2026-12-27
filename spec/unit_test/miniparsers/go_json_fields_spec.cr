require "spec"
require "../../../src/miniparsers/go_binding"

private def bound_fields(declarations : String, kind = "json", type = "Input")
  file = "/app/input.go"
  index = Noir::GoStructFields::Index.new({file => "package app\n#{declarations}\n"}, {} of String => String)
  Noir::GoBinding.params(kind, "POST", Noir::GoBinding::Destination.new(type, file), index)
end

# Each row is a complete set of declarations. The order follows Go's
# encoding/json field index order, including promoted fields.
describe "Go JSON field selection" do
  {
    {"uses the first occurrence of a tag", %q(type Input struct { A int `json:"first" json:"last"` }), %w[first]},
    {"stops at a malformed key", %q(type Input struct { A int `bad json:"ghost"` }), %w[A]},
    {"reads adjacent key pairs", %q(type Input struct { A int `db:"id"json:"real"` }), %w[real]},
    {"ignores a tag after a tab separator", %q(type Input struct { A int "db:\"id\"\tjson:\"ghost\"" }), %w[A]},
    {"unquotes interpreted struct tags", %q(type Input struct { A int "json:\"real\"" }), %w[real]},
    {"decodes a hex escape", %q(type Input struct { A int `json:"\x61bc"` }), %w[abc]},
    {"decodes an octal escape", %q(type Input struct { A int `json:"\141bc"` }), %w[abc]},
    {"decodes a Unicode escape", %q(type Input struct { A int `json:"\uD0A4"` }), %w[키]},
    {"decodes a multibyte sequence", %q(type Input struct { A int `json:"key-\xc3\xa9"` }), %w[key-é]},
    {"splits options after decoding", %q(type Input struct { A int `json:"id\x2cstring"` }), %w[id]},
    {"treats a dash with options as a literal key", %q(type Input struct { A int `json:"-,string"` }), %w[-]},
    {"omits an escaped dash", %q(type Input struct { A int `json:"\x2d"` }), [] of String},
    {"rejects a quoted name", %q(type Input struct { A int `json:"a\"b"` }), %w[A]},
    {"rejects a backslash in the wire name", %q(type Input struct { A int `json:"a\\b"` }), %w[A]},
    {"rejects an invalid escape", %q(type Input struct { A int `json:"\q"` }), %w[A]},
    {"rejects a control character", %q(type Input struct { A int `json:"a\nb"` }), %w[A]},
    {"rejects an unsupported symbol", %q(type Input struct { A int `json:"a★"` }), %w[A]},
    {"keeps punctuation and spaces", %q(type Input struct { A int `json:"x / y:2.0"` }), ["x / y:2.0"]},
    {"preserves a space key", %q(type Input struct { A int `json:" "` }), [" "]},
    {"drops two equally tagged siblings", %q(type Input struct { A int `json:"id"`; B bool `json:"id"`; C string }), %w[C]},
    {"drops a grouped tag collision", %q(type Input struct { A, B bool `json:"flag"` }), [] of String},
    {"excludes ambiguous promoted fields", %q(type A struct { ID int; Left bool }; type B struct { ID int; Right bool }; type Input struct { A; B }), %w[Left Right]},
    {"keeps the shallower field in position", %q(type A struct { ID int; Left bool }; type Input struct { A; ID string }), %w[Left ID]},
    {"prefers a named tag at equal depth", %q(type A struct { ID int }; type B struct { X string `json:"ID"` }; type Input struct { A; B }), %w[ID]},
    {"does not count options as a named tag", %q(type A struct { ID int }; type B struct { ID string `json:",string"` }; type Input struct { A; B }), [] of String},
    {"does not revive a deeper candidate after a tie", %q(type A struct { ID int }; type Input struct { A; X string `json:"ID"`; Y bool `json:"ID"` }), [] of String},
    {"tracks repeated promotion along both arms of a diamond", %q(type Leaf struct { Key string }; type A struct { Leaf }; type B struct { Leaf }; type Input struct { A; B }), [] of String},
    {"promotes anonymous fields with invalid names", %q(type A struct { ID int }; type Input struct { A `json:"★"` }), %w[ID]},
    {"retains a named private embedded struct", %q(type inner struct { ID int }; type Input struct { inner `json:"inner"` }), %w[inner]},
    {"stops promotion through a self pointer", %q(type Input struct { *Input; ID int }), %w[ID]},
    {"stops mutual embedding", %q(type Input struct { *Inner; ID int }; type Inner struct { *Input; Name string }), %w[Name ID]},
    {"keeps case distinct", %q(type Input struct { ID int; Other string `json:"id"` }), %w[ID id]},
    {"follows an alias to a struct pointer", %q(type Data struct { ID int }; type Input = *Data), %w[ID]},
    {"follows a parenthesized type", %q(type Data struct { ID int }; type Input (Data)), %w[ID]},
    {"accepts a Unicode type name", %q(type Δομή struct { ID int }; type Input = Δομή), %w[ID]},
    {"excludes private tagged fields", %q(type Input struct { private int `json:"ghost"`; A int }), %w[A]},
    {"distinguishes decimal digits from superscripts", %q(type Input struct { X int `json:"a²"`; Y int `json:"b٣"` }), %w[X b٣]},
    {"rejects an out of range octal byte", %q(type Input struct { X int `json:"\400"` }), %w[X]},
    {"rejects an escaped surrogate", %q(type Input struct { X int `json:"\ud800"` }), %w[X]},
    {"ignores escaped quotes in an earlier key", %q(type Input struct { X int `db:"a\"b" json:"next"` }), %w[next]},
    {"keeps an ignored first duplicate", %q(type Input struct { X int `json:"-" json:"ghost"` }), [] of String},
    {"ignores an invalid tag after a valid one", %q(type Input struct { X int `json:"seen" bad` }), %w[seen]},
    {"considers a named tag after an untagged tie", %q(type A struct { ID int }; type B struct { ID bool }; type C struct { X int `json:"ID"` }; type Input struct { A; B; C }), %w[ID]},
    {"keeps nested promotion under a repeated parent", %q(type Leaf struct { Key int }; type Mid struct { Leaf }; type A struct { Mid }; type B struct { Mid }; type Input struct { A; B }), %w[Key]},
  }.each do |description, source, expected|
    it description do
      bound_fields(source).map(&.name).should eq(expected)
    end
  end
end

describe "Go binding schema selection" do
  it "uses the shallower schema and discards shadowed validation" do
    fields = bound_fields(%q(type Base struct { ID bool `json:"ID" binding:"required"` }; type Input struct { Base; ID int }), "gin_json")
    fields.size.should eq(1)
    fields.first.schema.try(&.data_type).should eq("integer")
    fields.first.required.should be_nil
  end

  it "keeps validation and type on a winning tag" do
    fields = bound_fields(%q(type Input struct { ID int; Name bool `json:"ID" binding:"required"` }), "gin_json")
    fields.size.should eq(1)
    fields.first.schema.try(&.data_type).should eq("boolean")
    fields.first.required.should be_true
  end

  it "applies string only to quotable scalars" do
    fields = bound_fields(%q(type Input struct { ID *uint64 `json:",string"`; Rate float64 `json:",omitempty,string"`; Flag bool `json:",string"`; Keys []int `json:",string"`; Count int `json:",strings"` }))
    fields.map(&.schema.try(&.data_type)).should eq(%w[string string string array integer])
    fields[3].schema.try(&.items.try(&.data_type)).should eq("integer")
  end

  it "follows named scalar, pointer, map and slice types" do
    fields = bound_fields(%q(type Count uint; type IDs []Count; type Flags map[string]bool; type Input struct { N **Count; Names IDs; Data Flags; Text Count `json:",string"` }))
    fields.map(&.schema.try(&.data_type)).should eq(%w[integer array object string])
    fields[1].schema.try(&.items.try(&.data_type)).should eq("integer")
  end

  it "selects within each nested object independently" do
    fields = bound_fields(%q(type Child struct { A int `json:"x"`; B bool `json:"x"`; C string }; type Input struct { First Child; Second []Child; X int `json:"x"` }))
    fields.map(&.name).should eq(%w[First Second x])
    fields.first.schema.try(&.properties.try(&.map(&.name))).should eq(["C"])
    fields[1].schema.try(&.items.try(&.properties.try(&.map(&.name)))).should eq(["C"])
  end

  it "does not apply JSON name conflicts to independent form keys" do
    fields = bound_fields(%q(type Input struct { A int `json:"x" form:"left"`; B bool `json:"x" form:"right"` }), "gin")
    fields.map { |field| {field.name, field.param_type} }.should eq([{"left", "form"}, {"right", "form"}])
  end

  it "keeps a named recursive field finite" do
    fields = bound_fields(%q(type Input struct { Next *Input; Value int }))
    fields.map(&.name).should eq(%w[Next Value])
    fields.first.schema.should be_nil
  end

  it "resolves imported scalar aliases relative to their declaring file" do
    files = {
      "/app/input.go"   => %q(package app; import m "app/model"; type Input struct { ID m.Count; Active m.Flag }),
      "/model/types.go" => %q(package model; import d "app/data"; type Count d.ID; type Flag bool),
      "/data/id.go"     => %q(package data; type ID uint64),
    }
    index = Noir::GoStructFields::Index.new(files, {"app/model" => "/model", "app/data" => "/data"})
    fields = Noir::GoBinding.params("json", "POST", Noir::GoBinding::Destination.new("Input", "/app/input.go"), index)
    fields.map(&.schema.try(&.data_type)).should eq(%w[integer boolean])
  end
end
