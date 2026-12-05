require "../../spec_helper"
require "../../../src/analyzer/analyzers/python/flask"

describe "Flask blueprint loop tables" do
  it "reads a dict table's key/value texts" do
    pairs = Analyzer::Python::FlaskFamily.loop_table_pairs(%({"/api/v1": users_v1, '/api/v2': views.bp,}), true)
    pairs.should eq([{"\"/api/v1\"", "users_v1"}, {"'/api/v2'", "views.bp"}])
  end

  it "reads a list or tuple of pairs in either order" do
    Analyzer::Python::FlaskFamily.loop_table_pairs(%([("/a", a), ["/b", b]]), false)
      .should eq([{"\"/a\"", "a"}, {"\"/b\"", "b"}])
    Analyzer::Python::FlaskFamily.loop_table_pairs(%(((a, "/a"), (b, "/b"))), false)
      .should eq([{"a", "\"/a\""}, {"b", "\"/b\""}])
    Analyzer::Python::FlaskFamily.loop_table_pairs(%(((a, "/a"),)), false)
      .should eq([{"a", "\"/a\""}])
  end

  it "rejects anything but plain strings and names" do
    Analyzer::Python::FlaskFamily.loop_table_pairs(%({"/a": a, **extra}), true).should be_nil
    Analyzer::Python::FlaskFamily.loop_table_pairs(%({f"/{v}": a}), true).should be_nil
    Analyzer::Python::FlaskFamily.loop_table_pairs(%({"/a": make()}), true).should be_nil
    Analyzer::Python::FlaskFamily.loop_table_pairs(%([("/a", a, 1)]), false).should be_nil
    Analyzer::Python::FlaskFamily.loop_table_pairs(%([("/a", a)] + more), false).should be_nil
    Analyzer::Python::FlaskFamily.loop_table_pairs(%({"/a": a}), false).should be_nil
    Analyzer::Python::FlaskFamily.loop_table_pairs(%([]), false).should be_nil
    # `(("/a", a))` is the 2-tuple itself, not a table of one pair.
    Analyzer::Python::FlaskFamily.loop_table_pairs(%((("/a", a))), false).should be_nil
  end

  it "reads plain string literals only" do
    Analyzer::Python::FlaskFamily.loop_string_value(%("/api")).should eq("/api")
    Analyzer::Python::FlaskFamily.loop_string_value("'/api'").should eq("/api")
    Analyzer::Python::FlaskFamily.loop_string_value("users_v1").should be_nil
    Analyzer::Python::FlaskFamily.loop_string_value(%("/a\\"b")).should be_nil
  end
end
