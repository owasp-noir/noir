require "spec"
require "../../../src/miniparsers/rust_struct_fields"

private def rust_wire_shape(attributes : String, field : String = "value", container : String = "")
  Noir::RustStructFields.parse("#{container}\nstruct Data { #{attributes}\n#{field}: String }")["Data"]
end

describe "Rust struct field attributes" do
  it "keeps a field when skip occurs only inside a predicate string" do
    rust_wire_shape(%q(#[serde(skip_serializing_if = "skip")])).fields.should eq(["value"])
  end

  it "keeps a field when flatten occurs only inside a predicate string" do
    shape = rust_wire_shape(%q(#[serde(skip_serializing_if = "flatten")]))
    shape.fields.should eq(["value"])
    shape.flattened.should be_empty
  end

  it "ignores skip and flatten in comments" do
    shape = rust_wire_shape(%q(#[serde(/* skip, flatten */ default)]))
    shape.fields.should eq(["value"])
    shape.flattened.should be_empty
  end

  it "ignores options nested in a different attribute namespace" do
    rust_wire_shape(%q(#[custom(serde(skip))])).fields.should eq(["value"])
    rust_wire_shape(%q(#[custom(field(name = "wrong"))])).fields.should eq(["value"])
  end

  it "ignores quoted flags in nested serde options" do
    rust_wire_shape(%q(#[serde(bound(deserialize = "skip, flatten"))])).fields.should eq(["value"])
  end

  it "decodes raw string field renames" do
    rust_wire_shape(%q(#[serde(rename = r#"wire-name"#)])).fields.should eq(["wire-name"])
  end

  it "preserves an explicitly empty wire name" do
    rust_wire_shape(%q(#[serde(rename = "")])).fields.should eq([""])
  end

  it "decodes escaped field renames once" do
    rust_wire_shape(%q(#[serde(rename = "wire\u{2d}name\"x")])).fields.should eq(["wire-name\"x"])
  end

  it "reads deserialize names independently of serialize names" do
    rust_wire_shape(%q(#[serde(rename(serialize = "out", deserialize = r#"in"#))])).fields.should eq(["in"])
  end

  it "uses container deserialize rules while leaving serialize-only names alone" do
    shape = rust_wire_shape(%q(#[serde(rename(serialize = "out"))]), "first_name",
      %q(#[serde(rename_all(serialize = "UPPERCASE", deserialize = "camelCase"))]))
    shape.fields.should eq(["firstName"])
  end

  it "does not confuse field rename_all with a container rule" do
    shape = rust_wire_shape(%q(#[serde(rename = "explicit")]), "first_name", %q(#[custom(serde(rename_all = "UPPERCASE"))]))
    shape.fields.should eq(["explicit"])
    rust_wire_shape("", "first_name", %q(#[custom(serde(rename_all = "UPPERCASE"))])).fields.should eq(["first_name"])
  end

  it "accepts comments and raw identifiers in actual flags" do
    rust_wire_shape(%q(#[r#serde(r#skip)])).fields.should be_empty
    shape = rust_wire_shape(%q(#[serde(/* keep the type */ flatten)]))
    shape.fields.should be_empty
    shape.flattened.should eq(["String"])
  end

  it "keeps serialize-only skipped fields and omits deserialization skips" do
    rust_wire_shape(%q(#[serde(skip_serializing)])).fields.should eq(["value"])
    rust_wire_shape(%q(#[serde(skip_deserializing)])).fields.should be_empty
    rust_wire_shape(%q(#[serde(skip, flatten)])).flattened.should be_empty
  end

  it "reads Rocket uncased names as decoded literals" do
    rust_wire_shape(%q(#[field(name = uncased(r#"X-Wire"#))])).fields.should eq(["X-Wire"])
  end

  it "does not interpret nested format names as field options" do
    rust_wire_shape(%q(#[serde(with = "x::rename", default = "flatten")])).fields.should eq(["value"])
  end

  it "keeps serde lowercase and snake_case field names unchanged" do
    Noir::RustStructFields.recase("HTTP_Code", "lowercase").should eq("HTTP_Code")
    Noir::RustStructFields.recase("HTTP_Code", "snake_case").should eq("HTTP_Code")
  end

  it "preserves existing capitals when applying PascalCase and camelCase" do
    Noir::RustStructFields.recase("HTTP_code", "PascalCase").should eq("HTTPCode")
    Noir::RustStructFields.recase("HTTP_code", "camelCase").should eq("hTTPCode")
  end

  it "preserves leading, trailing and consecutive underscores in kebab rules" do
    Noir::RustStructFields.recase("_first__name_", "kebab-case").should eq("-first--name-")
    Noir::RustStructFields.recase("_first__name_", "SCREAMING-KEBAB-CASE").should eq("-FIRST--NAME-")
  end

  it "uses ASCII casing for Unicode identifiers like serde" do
    Noir::RustStructFields.recase("éclair_name", "UPPERCASE").should eq("éCLAIR_NAME")
    Noir::RustStructFields.recase("éclair_name", "PascalCase").should eq("éclairName")
  end

  it "normalizes raw struct identifiers" do
    Noir::RustStructFields.parse("struct r#type { r#match: String }")["type"].fields.should eq(["match"])
  end

  it "does not choose between conflicting cfg struct shapes" do
    structs = Noir::RustStructFields.parse(<<-RUST)
      #[cfg(feature = "a")]
      struct Data { one: String }
      #[cfg(not(feature = "a"))]
      struct Data { two: String }
      RUST
    structs.should be_empty
  end
end
