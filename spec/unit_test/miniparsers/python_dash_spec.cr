require "spec"
require "../../../src/miniparsers/python_dash"

describe Noir::PythonDash do
  it "distinguishes client prefixes, unknown server prefixes and unrelated constructors" do
    source = <<-PY
      import dash as d
      from other import Dash
      Dash()
      d.Dash(requests_pathname_prefix="/public/")
      d.Dash(routes_pathname_prefix=settings.base)
      if False:
          d.Dash()
      PY
    parsed = Noir::PythonDash.new(Noir::PythonSourceIndex.parse(source), "app.py")
    parsed.apps.map(&.prefix).should eq ["/", nil]
  end

  it "infers nested pages and skips dynamic paths" do
    source = <<-PY
      from dash import register_page as page
      page(__name__)
      page(__name__, path=dynamic())
      page("pages.Hello_World")
      PY
    parsed = Noir::PythonDash.new(Noir::PythonSourceIndex.parse(source), "src/pages/team/About_Us.py")
    parsed.pages.map(&.path).should eq ["team/about-us", "hello-world"]
  end
end
