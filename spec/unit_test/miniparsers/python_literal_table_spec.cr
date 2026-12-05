require "spec"
require "../../../src/miniparsers/python_literal_table"

private alias Table = Noir::PythonLiteralTable

private def comprehension(text : String, tables = {} of String => String)
  Table.comprehension(text) { |name| tables[name]? }
end

describe Noir::PythonLiteralTable do
  describe ".items" do
    it "reads a flat list, tuple or set" do
      Table.items(%(["a", 'b', views.c])).should eq([%("a"), %('b'), "views.c"])
      Table.items(%(("a",))).should eq([%("a")])
      Table.items(%({"a", "b"})).should eq([%("a"), %("b")])
    end

    it "does not read a parenthesized string or a mismatched literal as a tuple" do
      Table.items(%(("ab"))).should be_nil
      Table.items("[\"a\", \"b\")").should be_nil
      Table.items(%(["a", make()])).should be_nil
    end
  end

  describe ".module_binding" do
    it "reads a table only loops read" do
      lines = [%(SECTIONS = {), %(    "docs": views.docs,), %(}), %(urlpatterns = [path(k, v) for k, v in SECTIONS.items()])]
      Table.module_binding(lines, "SECTIONS").should eq(%({ "docs": views.docs, }))
    end

    it "refuses a table something else touches" do
      Table.module_binding([%(T = ["a"]), %(T.append("b"))], "T").should be_nil
      Table.module_binding([%(T = ["a"]), %(T = ["b"])], "T").should be_nil
      Table.module_binding([%(T = ["a"]), %(for k in T: T.clear())], "T").should be_nil
      Table.module_binding([%(def f():), %(    T = ["b"]), %(T = ["a"])], "T").should be_nil
    end
  end

  describe ".comprehension" do
    it "binds the targets of a dict's items" do
      result = comprehension(%([path(f"{name}/", view) for name, view in SECTIONS.items()]),
        {"SECTIONS" => %({"docs": views.docs, "blog": views.blog})}).not_nil!
      result.element.should eq(%(path(f"{name}/", view)))
      result.rows.should eq([{"name" => %("docs"), "view" => "views.docs"}, {"name" => %("blog"), "view" => "views.blog"}])
    end

    it "walks a list of pairs or of strings" do
      comprehension(%([path(p, v) for (p, v) in [("a/", x), ("b/", y)]])).not_nil!.rows.size.should eq(2)
      comprehension(%([path(f"{n}/", v) for n in ("a", "b")])).not_nil!.rows.map(&.["n"]).should eq([%("a"), %("b")])
    end

    it "applies a filter against a real tuple or a literal" do
      rows = comprehension(%([path(k, v) for k, v in {"a": x, "b": y, "c": z}.items() if k not in ("b", "c")])).not_nil!.rows
      rows.map(&.["k"]).should eq([%("a")])
      comprehension(%([path(k, v) for k, v in {"a": x, "b": y}.items() if k != "a"])).not_nil!.rows.map(&.["k"]).should eq([%("b")])
    end

    it "leaves a substring test, an unknown table or a nested loop unread" do
      comprehension(%([path(k, v) for k, v in {"a": x}.items() if k not in ("ab")])).should be_nil
      comprehension(%([path(k, v) for k, v in TABLE.items()])).should be_nil
      comprehension(%([path(k, v) for k in A for v in B])).should be_nil
      comprehension(%([path(k, v) for k, v in {"a": x}.items() if len(k) > 1])).should be_nil
      comprehension(%([path("a", v)] + [path(k, v) for k, v in {"a": x}.items()])).should be_nil
    end
  end

  describe ".bind" do
    row = {"name" => %("docs"), "view" => "views.docs"}

    it "fills f-string fields and whole-argument targets" do
      Table.bind(%(path(f"{name}/", view, name=name)), row).should eq(%(path("docs/", views.docs, name="docs")))
      Table.bind(%(path(rf"^{name}/{{x}}$", view.as_view())), row).should be_nil
      Table.bind(%(re_path(rf"^{name}/$", views.page)), row).should eq(%(re_path(r"^docs/$", views.page)))
    end

    it "refuses a target it cannot place or a field left unbound" do
      Table.bind(%(path("%s/" % name, view)), row).should be_nil
      Table.bind(%(path("{}/".format(name), view)), row).should be_nil
      Table.bind(%(path(f"{name}/{other}/", view)), row).should be_nil
      Table.bind(%(path(f"{view}/", view)), row).should be_nil
    end
  end
end
