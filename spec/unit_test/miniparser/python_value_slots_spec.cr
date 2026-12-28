require "spec"
require "../../../src/miniparsers/python_value_slots"

private def names(source : String)
  Noir::PythonValueSlots.new(source).names.map do |item|
    slot = item.slot
    flags = {grown: slot.grown, stored: slot.stored, unsure: slot.unsure}.to_a.select(&.[1]).map(&.[0].to_s)
    {item.text, slot.name, slot.row, flags.join(' ')}
  end
end

describe Noir::PythonValueSlots do
  it "names the binding, grown list or function that receives a value" do
    names(<<-PYTHON).should eq([{"a", "x", 0, ""}, {"b", "x", 0, "stored"}, {"c", "x", 1, "grown"}, {"d", "x", 2, "grown stored"}, {"e", "()", 3, ""}])
      x = a + [*b]
      x += c
      x.append(d)
      def f():
          return e if x else None
      PYTHON
  end

  it "gives an argument its call and its keyword or position" do
    source = "Mount(P, app, routes=[r], *rest)"
    slots = Noir::PythonValueSlots.new(source)
    slots.names.map { |item| {item.text, item.slot.name} }.should eq([{"P", "0"}, {"app", "1"}, {"r", "routes"}, {"rest", "*"}])
    slots.names.map(&.slot.call).uniq!.should eq([{0, source.bytesize}])
  end

  it "reads the name of a walrus or chained assignment where it is used" do
    names("Mount(p, app=(s := sub))").should eq([{"p", "0", 0, ""}, {"s", "app", 0, ""}, {"sub", "s", 0, ""}])
    names("if (s := sub):\n    pass").should eq([{"sub", "s", 0, ""}])
    names("a = b = sub").should eq([{"b", "a", 0, ""}, {"sub", "b", 0, ""}])
  end

  it "keeps the receiver of an expression it does not follow, with a mark" do
    names("Mount(p, routes=sub.routes[:])").last.should eq({"sub.routes", "routes", 0, "stored unsure"})
    names("x = {k: a}").should eq([{"k", "x", 0, "stored unsure"}, {"a", "x", 0, "stored unsure"}])
    names("def f(child=sub):\n    pass").should contain({"sub", "?", 0, "stored unsure"})
    names("x = a if y else b").should eq([{"a", "x", 0, "unsure"}, {"b", "x", 0, "unsure"}])
    names("lambda: sub").should eq([{"sub", "?", 0, "stored unsure"}])
  end

  it "passes an attribute of a call result on to the call" do
    calls = Noir::PythonValueSlots.new("Mount(p, app=make().router)\nMount(p, app=make().app)").calls.values
    calls.compact_map(&.slot).map { |slot| {slot.name, slot.unsure} }.should eq([{"app", false}, {"app", true}])
  end

  it "follows a copied list and hides the names of a comprehension or lambda" do
    names("x = [i for i in items]").should eq([{"items", "x", 0, ""}])
    calls = Noir::PythonValueSlots.new("x = [f(p) for p in y()]\nz = lambda q: g(q)").calls.values
    calls.map(&.hidden).should eq([[] of String, ["p"], ["q"]])
    calls.map(&.slot.try(&.name)).should eq(["?", "x", "z"])
  end

  it "binds the target of a loop or `with`, and stores in a pair, class or attribute" do
    names("for item in a:\n    pass\nwith b as c:\n    pass").should eq([{"a", "item", -1, "unsure"}, {"b", "c", -1, "unsure"}])
    names("x, y = b, c\ns.app = z\nclass K:\n    v = w").should eq([{"b", "x, y", 0, "stored"}, {"c", "x, y", 0, "stored"}, {"z", "s.app", 1, "stored"}, {"w", "v", 3, "stored"}])
  end

  it "reads an import path but no comment, docstring or comparison" do
    names(%(load("pkg.main:app"))).should eq([{"?.app", "0", 0, ""}])
    names(%(def f():\n    """* x + y"""\n# *x\nif x == y and f"{x}":\n    pass\n)).should be_empty
  end
end
