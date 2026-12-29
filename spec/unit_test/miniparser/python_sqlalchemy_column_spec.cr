require "spec"
require "../../../src/miniparsers/python_sqlalchemy_column"
require "../../../src/miniparsers/python_dependency_factory"

private def mapped_name(member : String, imports = "", fallback = "", ref = "Record.field")
  code = <<-PYTHON
    from sqlalchemy import Column, String
    from sqlalchemy.orm import mapped_column, synonym, declared_attr
    #{imports}
    class Record(Base):
        __tablename__ = "records"
        #{member}
    #{fallback}
    PYTHON
  index = Noir::PythonSourceIndex.new(code)
  resolver = Noir::PythonSQLAlchemyColumn::Resolver.new { |_, _, _| nil }
  Noir::PythonSQLAlchemyColumn.resolve(ref, index, Int32::MAX, "", code, resolver)
end

describe Noir::PythonSQLAlchemyColumn do
  it "takes the key of an unnamed typed column" do
    mapped_name("field = Column(String)").should eq("field")
  end

  it "uses the physical name instead of the Python attribute" do
    mapped_name(%q(field = Column("client", String))).should eq("client")
  end

  it "recognizes the name keyword and a separate ORM key" do
    mapped_name(%q(field = Column(String, name="client", key="other"))).should eq("client")
  end

  it "recognizes mapped columns with type annotations" do
    mapped_name("field: Mapped[str] = mapped_column()").should eq("field")
  end

  it "follows a renamed SQLAlchemy import" do
    mapped_name("field = C(String(40))", "from sqlalchemy import Column as C").should eq("field")
  end

  it "resolves a qualified constructor and type" do
    mapped_name("field = sa.Column(sa.Integer)", "import sqlalchemy as sa").should eq("field")
  end

  it "does not accept a different library's Column" do
    mapped_name("field = Column(String)", "from other import Column").should be_nil
  end

  it "rejects dynamic positional names" do
    mapped_name("field = Column(NAME, String)").should be_nil
  end

  it "rejects a dynamic keyword name" do
    mapped_name("field = Column(String, name=runtime())").should be_nil
  end

  it "rejects an unresolved type or name factory" do
    mapped_name("field = Column(guess())").should be_nil
  end

  it "does not assume the name when keyword arguments are unpacked" do
    mapped_name("field = Column(String, **options)").should be_nil
  end

  it "ignores an unrelated function wrapping a column" do
    mapped_name("field = wrapper(Column(String))").should be_nil
  end

  it "stops at a redefined class" do
    mapped_name("field = Column(String)", fallback: "Record = replacement").should be_nil
  end

  it "does not reuse a column replaced on the class" do
    mapped_name("field = Column(String)", fallback: "Record.field = replacement").should be_nil
  end

  it "stops at a redefined column" do
    mapped_name("field = Column(String)\n    field = replacement").should be_nil
  end

  it "does not accept class attributes defined only conditionally" do
    mapped_name("if enabled:\n        field = Column(String)").should be_nil
  end

  it "follows a single synonym to its backing column" do
    mapped_name("original = Column('mapped', String)\n    field = synonym('original')").should eq("mapped")
  end

  it "uses the column returned through a declared synonym" do
    mapped_name("original = Column('mapped', String)\n    @declared_attr\n    def field(cls): return synonym('original')").should eq("mapped")
  end

  it "ignores a lookalike property" do
    mapped_name("original = Column('mapped', String)\n    @property\n    def field(self): return synonym('original')").should be_nil
  end

  it "bounds recursive synonyms" do
    mapped_name("other = synonym('field')\n    field = synonym('other')").should be_nil
  end

  it "does not fall back to a module attribute" do
    mapped_name("other = Column(String)", "field = Column(String)").should be_nil
  end
end

private def factory_column_input(invocation, assignment = "key = key or col.name")
  factory = Noir::PythonDependencyFactory
  syntax = Noir::PythonSourceIndex.new(<<-PYTHON)
    def make(col, key=None):
        #{assignment}
        def read(value: str = Query(alias=key)): pass
        return read
    PYTHON
  call = factory.invocation("Depends(#{invocation})").not_nil!
  lookup = ->(name : String, _formal : String?) { name == "Model.attr" ? "external" : nil }
  factory.bind(syntax, syntax.functions.first, call, syntax, Int32::MAX, lookup).not_nil!.aliases["value"]?
end

describe Noir::PythonDependencyFactory do
  it "distinguishes missing and unknown fallbacks" do
    factory_column_input("make(Model.attr)").should eq("external")
    factory_column_input("make(Model.attr, runtime())").should be_nil
  end

  it "does not use the column when an explicit alias wins" do
    factory_column_input("make(Model.attr, 'given')").should eq("given")
  end

  it "resolves a fallback for a known empty string" do
    factory_column_input("make(Model.attr, '')").should eq("external")
  end

  it "omits a field when the column cannot be resolved" do
    factory_column_input("make(Missing.attr)").should be_nil
  end

  it "does not reuse the caller's column after a reassignment" do
    factory_column_input("make(Model.attr)", "col = other\n    key = col.name").should be_nil
  end

  it "does not reuse a stale alias after a reassignment" do
    factory_column_input("make(Model.attr, 'old')", "key = runtime()\n    key = key or col.name").should be_nil
  end
end

private def typed_filter?(imports, hint = "Field")
  source = "#{imports}\ndef select(col: #{hint}): pass"
  index = Noir::PythonSourceIndex.new(source)
  Noir::PythonSQLAlchemyColumn.typed_column?(index, index.functions.last, "col", source.lines)
end

describe Noir::PythonSQLAlchemyColumn do
  it "recognizes an imported or qualified column type" do
    typed_filter?("from sqlalchemy import Column as Field").should be_true
    typed_filter?("import sqlalchemy as sa", "sa.Column").should be_true
    typed_filter?("from other import Column as Field").should be_false
  end

  it "requires a verified positive TYPE_CHECKING guard for conditional imports" do
    source = <<-PY
      from typing import TYPE_CHECKING as checking
      if checking:
          from sqlalchemy.sql import ColumnElement as Field
      PY
    typed_filter?(source).should be_true
    typed_filter?(source.sub("if checking", "if enabled")).should be_false
    typed_filter?(source.sub("from typing", "from other")).should be_false
    typed_filter?(source.sub("if checking:", "if checking:\n    pass\nelse:")).should be_false
    typed_filter?("Field = replacement\n#{source}").should be_false
    typed_filter?("#{source}\nfrom other import Field").should be_false
  end

  it "distinguishes an unavailable class from a present but ambiguous model" do
    source = "from models import Record as R"
    caller = Noir::PythonSourceIndex.new(source)
    missing = ->(name : String) { name.presence }
    absent = Noir::PythonSQLAlchemyColumn::Resolver.new { |_, _, _| nil }
    present = Noir::PythonSQLAlchemyColumn::Resolver.new { |_, _, _| {"models.py", "class Record(Base): pass", "Record"} }
    Noir::PythonSQLAlchemyColumn.resolve("R.field", caller, 2, "", source, absent, missing).should eq("field")
    Noir::PythonSQLAlchemyColumn.resolve("R.field", caller, 2, "", source, present, missing).should be_nil
    ["R = other", "R.field = other", "from other import R"].each do |write|
      code = "#{source}\n\n#{write}"
      index = Noir::PythonSourceIndex.new(code)
      Noir::PythonSQLAlchemyColumn.resolve("R.field", index, 1, "", code, absent, missing).should be_nil
    end
  end
end
