require "spec"
require "../../../src/miniparsers/python_nicegui"

describe Noir::PythonNiceGUI do
  it "recognizes script mode and ignores UI event handlers" do
    source = <<-PY
      from nicegui import ui
      ui.button("Run", on_click=run)
      ui.run()
      PY
    Noir::PythonNiceGUI.new(Noir::PythonSourceIndex.parse(source)).routes.map(&.path).should eq ["/"]
  end

  it "ignores shadowed UI objects, unmounted pages and dynamic prefixes" do
    source = <<-PY
      from nicegui import ui, APIRouter, app
      router = APIRouter()
      @router.page('/draft')
      def draft(): pass
      app.include_router(router, prefix=prefix())
      ui = other
      @ui.page('/shadow')
      def shadow(): pass
      PY
    Noir::PythonNiceGUI.new(Noir::PythonSourceIndex.parse(source)).routes.should be_empty
  end

  it "resolves page aliases and definite strings at each registration" do
    source = <<-PY
      from nicegui import APIRouter, app
      from nicegui.ui import page as route
      path = "/start"
      @route(path)
      def start(): pass
      prefix = "/admin"
      router = APIRouter(prefix=prefix)
      @router.page(path)
      def admin(): pass
      app.include_router(router)
      path = choose()
      @route(path)
      def dynamic(): pass
      PY
    Noir::PythonNiceGUI.new(Noir::PythonSourceIndex.parse(source)).routes.map(&.path).should eq ["/start", "/admin/start"]
  end

  it "uses the imported widget name in script mode" do
    source = <<-PY
      from nicegui.ui import label as text, run
      text('Hello')
      run()
      PY
    Noir::PythonNiceGUI.new(Noir::PythonSourceIndex.parse(source)).routes.map(&.path).should eq ["/"]
  end
end
