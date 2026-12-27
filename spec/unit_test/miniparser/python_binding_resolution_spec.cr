require "spec"
require "../../../src/miniparsers/python_source_index"

describe "Python indexed binding resolution" do
  it "keeps a unique returned call when an alternative return cannot run" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      def factory():
          if False:
              return other()
          return make()
      def bare():
          if False:
              return
          return make()
      PYTHON
    index.functions.each { |fn| index.returned_call(fn.row).try(&.name).should eq("make") }
  end

  it "distinguishes root imports from module aliases" do
    index = Noir::PythonSourceIndex.parse(<<-PYTHON)
      import package.routes
      package.routes.create()
      import package.routes as routes
      routes.create()
      PYTHON
    index.imports.map(&.name).should eq(%w[package routes])
    index.calls.each do |call|
      index.import_target(call.callee, call.scope, call.row).should eq("package.routes.create")
    end
  end

  {0, 40}.each do |padding|
    it "preserves lexical and branch resolution with #{padding} unrelated bindings" do
      source = String.build do |io|
        padding.times { |i| io << "unrelated_#{i} = None\n" }
        io << <<-PYTHON
          from package import create
          create()
          if enabled:
              create = custom
              create()
          else:
              create()
          create()
          def inner():
              create()
              create = custom
          PYTHON
      end
      index = Noir::PythonSourceIndex.parse(source)
      index.calls.map { |call| index.import_target(call.callee, call.scope, call.row) }
        .should eq(["package.create", nil, "package.create", nil, nil])
    end

    it "keeps the latest same-name binding with #{padding} unrelated bindings" do
      source = String.build do |io|
        padding.times { |i| io << "unrelated_#{i} = None\n" }
        io << <<-PYTHON
          from old import create
          from current import create
          create()
          PYTHON
      end
      index = Noir::PythonSourceIndex.parse(source)
      call = index.calls.first
      index.import_target(call.callee, call.scope, call.row).should eq("current.create")
    end
  end
end
