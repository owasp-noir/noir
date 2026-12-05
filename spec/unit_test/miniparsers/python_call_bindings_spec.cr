require "spec"
require "../../../src/miniparsers/python_call_bindings"

private alias Bindings = Noir::PythonCallBindings

private def flags(lines : Array(String)) : Array(Bool)
  Array.new(lines.size, false)
end

describe Noir::PythonCallBindings do
  it "finds the def or class a line sits in" do
    lines = ["x = 1", "def f(a):", "    if a:", "        y = 2", "class C:", "    z = 3"]
    Bindings.enclosing_scope(lines, 0, flags(lines)).should be_nil
    Bindings.enclosing_scope(lines, 3, flags(lines)).should eq(1)
    Bindings.enclosing_scope(lines, 5, flags(lines)).should eq(4)
  end

  it "lists the bindings of a name per scope" do
    lines = ["view = A.as_view('a')", "def f():", "    view = B.as_view('b')", "    use(view)"]
    Bindings.bindings(lines, "view", nil, flags(lines)).should eq([0])
    Bindings.bindings(lines, "view", 1, flags(lines)).should eq([2])
  end

  it "reads the literal loop a statement runs directly in" do
    lines = ["for model, name in [(User, 'users'), (Story, 'stories')]:", "    register(app, model, name)"]
    targets, rows, header = Bindings.loop_rows(lines, 1) { nil }.not_nil!
    targets.should eq(["model", "name"])
    rows.should eq([{"model" => "User", "name" => "'users'"}, {"model" => "Story", "name" => "'stories'"}])
    header.should eq(0)
  end

  it "leaves a loop unread when it is not literal, rebinds a target or can leave early" do
    Bindings.loop_rows(["for name in names():", "    register(name)"], 1) { nil }.should be_nil
    Bindings.loop_rows(["for name in ['a']:", "    name = 'b'", "    register(name)"], 2) { nil }.should be_nil
    Bindings.loop_rows(["for name in ['a']:", "    if x:", "        break", "    register(name)"], 3) { nil }.should be_nil
  end

  it "lists the def and calls of a function" do
    lines = ["def mount(bp, name):", "    pass", "mount(a_bp, 'x')", "def setup():", "    helpers.mount(b_bp, 'y')"]
    sites = Bindings.call_sites(lines, "mount", flags(lines)).not_nil!
    sites.map { |site| {site.index, site.callee, site.definition, site.scope} }.should eq([
      {0, "mount", true, nil}, {2, "mount", false, nil}, {4, "helpers.mount", false, 3},
    ])
  end

  it "gives up on a mention that is not one readable call" do
    Bindings.call_sites(["handlers = [mount]"], "mount", [false]).should be_nil
    Bindings.call_sites(["from x import mount as m"], "mount", [false]).should be_nil
    Bindings.call_sites(["# mount(a)", "x = 1"], "mount", [false, false]).should eq([] of Bindings::Site)
  end

  it "binds call arguments to parameters" do
    Bindings.call_arguments("mount(a_bp, name='x')", "mount", ["bp", "name"]).should eq({"bp" => "a_bp", "name" => "'x'"})
    Bindings.call_arguments("h.mount(a_bp, 'x')", "h.mount", ["bp", "name"]).should eq({"bp" => "a_bp", "name" => "'x'"})
    Bindings.call_arguments("mount(*args)", "mount", ["bp"]).should be_nil
    Bindings.call_arguments("mount(a, b)", "mount", ["bp"]).should be_nil
  end

  it "finds a statement that rebinds a name" do
    lines = ["x = 1", "for name in y:", "    pass", "name += 'a'"]
    Bindings.rebinds?(lines, 0, 1, ["name"]).should be_false
    Bindings.rebinds?(lines, 1, 2, ["name"]).should be_true
    Bindings.rebinds?(lines, 3, 4, ["name"]).should be_true
  end

  it "strips a trailing comment outside strings" do
    Bindings.code("f('#x')  # note").should eq("f('#x')  ")
    Bindings.code("f(\"a\\\"#\")").should eq("f(\"a\\\"#\")")
  end
end
