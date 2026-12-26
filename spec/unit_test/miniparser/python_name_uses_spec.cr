require "spec"
require "../../../src/miniparsers/python_name_uses"

describe Noir::PythonNameUses do
  it "records returned expressions with their function" do
    uses = Noir::PythonNameUses.new(<<-PYTHON)
      def make():
          def inner():
              return [one]
          return (await build())
      PYTHON
    uses.returns.map { |item| {item.scope, item.kind, item.text} }.should eq([{1, "list", "[one]"}, {0, "await", "await build()"}])
  end

  it "records names read as values and the ones kept in a container" do
    uses = Noir::PythonNameUses.new(<<-PYTHON)
      run(setup, key=mod.start)
      apps = {"a": admin}
      apps.append(sub)
      call()
      PYTHON
    uses.values.map { |item| {item.text, item.kept} }.should eq([{"setup", false}, {"mod.start", false}, {"admin", true}, {"sub", true}])
  end

  it "knows the names an assignment does not show" do
    uses = Noir::PythonNameUses.new(<<-PYTHON)
      left, right = pair()
      for item in items:
          pass
      with lock() as held:
          pass
      def start(app):
          global shared
          shared = app
          hook = lambda late: late
      PYTHON
    %w[left right item held].each { |name| uses.shadowed?(name, nil).should be_true }
    uses.shadowed?("left", 5).should be_false
    uses.shadowed?("shared", nil).should be_true
    uses.shadowed?("late", 5).should be_true
    uses.shadowed?("app", 5).should be_false
  end
end

describe Noir::PythonSourceIndex do
  it "locates argument and assigned values, inside parentheses too" do
    source = "x = (\n  make()\n)\nrun(a, key=await go())\n"
    index = Noir::PythonSourceIndex.parse(source)
    value = index.assignments.first
    source.byte_slice(value.start_byte, value.value.bytesize).should eq("make()")
    index.calls[1].args.map { |arg| source.byte_slice(arg.start_byte, arg.value.bytesize) }.should eq(["a", "await go()"])
  end
end
