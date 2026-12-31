require "spec"
require "../../../src/miniparsers/rust_struct_fields"

private def input_shape(field_attrs : String, container_attrs : String = "")
  Noir::RustStructFields.parse("#{container_attrs}\nstruct Input { #{field_attrs}\nfield_name: String }")["Input"]
end

describe "Rust struct input names" do
  it "includes a serde input alias beside the canonical field" do
    input_shape(%q(#[serde(alias = "legacy")])).fields.should eq(["field_name", "legacy"])
  end

  it "keeps all repeated input aliases in declaration order" do
    input_shape(%q(#[serde(alias = "old", alias = "older")])).fields.should eq(["field_name", "old", "older"])
  end

  it "combines an input alias with a field rename" do
    input_shape(%q(#[serde(rename = "current", alias = "legacy")])).fields.should eq(["current", "legacy"])
  end

  it "leaves aliases unchanged by a container rename rule" do
    input_shape(%q(#[serde(alias = "legacy_name")]), %q(#[serde(rename_all = "camelCase")])).fields.should eq(["fieldName", "legacy_name"])
  end

  it "decodes raw string aliases" do
    input_shape(%q(#[serde(alias = r#"old-name"#)])).fields.should eq(["field_name", "old-name"])
  end

  it "decodes escaped aliases once" do
    input_shape(%q(#[serde(alias = "old\u{2d}name")])).fields.should eq(["field_name", "old-name"])
  end

  it "includes aliases on serialize-only skipped fields" do
    input_shape(%q(#[serde(skip_serializing, alias = "legacy")])).fields.should eq(["field_name", "legacy"])
  end

  it "omits aliases on deserialize-skipped fields" do
    input_shape(%q(#[serde(skip_deserializing, alias = "legacy")])).fields.should be_empty
  end

  it "deduplicates canonical names and repeated aliases" do
    input_shape(%q(#[serde(alias = "field_name", alias = "old", alias = "old")])).fields.should eq(["field_name", "old"])
  end

  it "does not read aliases inside another option" do
    input_shape(%q(#[serde(bound(alias = "wrong"))])).fields.should eq(["field_name"])
  end

  it "does not apply serde aliases from an unrelated attribute" do
    input_shape(%q(#[other(alias = "wrong")])).fields.should eq(["field_name"])
  end

  it "does not promote a flattened field alias to an input field" do
    shape = input_shape(%q(#[serde(flatten, alias = "wrong")]))
    shape.fields.should be_empty
    shape.flattened.should eq(["String"])
  end

  it "reads a transparent named struct through its input type" do
    shape = input_shape("", "#[serde(transparent)]")
    shape.fields.should be_empty
    shape.flattened.should eq(["String"])
  end

  it "reads a serde from conversion through the wire type" do
    shape = input_shape("", %q(#[serde(from = "Wire")]))
    shape.fields.should be_empty
    shape.flattened.should eq(["Wire"])
  end

  it "reads a serde try_from conversion through the wire type" do
    shape = input_shape("", %q(#[serde(try_from = "crate::Wire")]))
    shape.fields.should be_empty
    shape.flattened.should eq(["crate::Wire"])
  end

  it "keeps fields for a serialization-only conversion" do
    input_shape("", %q(#[serde(into = "Wire")])).fields.should eq(["field_name"])
  end
end
