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
end
