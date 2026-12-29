require "spec"
require "../../../src/miniparsers/python_streamlit"

private def streamlit_app(source : String)
  Noir::PythonStreamlit.new(Noir::PythonSourceIndex.parse(source))
end

describe Noir::PythonStreamlit do
  it "uses navigation order, resolves sections and skips unregistered pages and external links" do
    app = streamlit_app(<<-PY)
      from streamlit import Page as P, navigation as nav
      unused = P("draft.py")
      sales = P("2_Sales Report.py")
      home = P("welcome.py", url_path="home")
      sections = {"Start": [home, sales], "Links": [P("https://example.org"), P("logs.py", url_path="/history/")]}
      nav(sections).run()
      PY
    app.pages.map(&.path).should eq ["", "Sales_Report", "history"]
  end

  it "respects an explicit default and scopes query reads to the registered callable" do
    app = streamlit_app(<<-PY)
      import streamlit as st
      def search():
          st.write(st.query_params.get("q"), st.query_params.get_all("tag"))
      st.navigation([st.Page(search), st.Page("index.py", default=True)]).run()
      PY
    pages = app.pages
    pages.map(&.path).should eq ["search", ""]
    app.query_keys.should be_empty
    app.query_keys(pages.first.scope).should eq ["q", "tag"]
  end

  it "excludes writes, inactive code, shadowed names and unrelated callbacks" do
    app = streamlit_app(<<-PY)
      import streamlit as st
      st.query_params["write"] = "x"
      st.query_params.lang = "en"
      if False:
          st.write(st.query_params["dead"])
      st.title(st.query_params["name"])
      st.write(st.query_params.region)
      st = Other()
      st.navigation(["other.py"])
      st.write(st.query_params.get("other"))
      PY
    app.navigation.should be_nil
    app.query_keys.should eq ["name", "region"]
  end

  it "normalizes legacy filenames" do
    Noir::PythonStreamlit.script_name("02_📊_Sales  Report.py").should eq "Sales_Report"
    Noir::PythonStreamlit.script_name("42.py").should eq "42"
    Noir::PythonStreamlit.script_name(".hidden.py").should be_nil
  end

  it "keeps query keys local to the selected page when reusing the index" do
    app = streamlit_app(<<-PY)
      import streamlit as st
      URL = "stats"
      st.write(st.query_params.lang)
      def home(): st.write(st.query_params["id"])
      def report(): st.write(st.query_params.get_all("tag"))
      st.navigation([home, st.Page(report, url_path=URL)])
      PY
    home, report = app.pages
    report.path.should eq "stats"
    app.query_keys(report.scope).should eq ["tag"]
    app.query_keys(home.scope).should eq ["id"]
    app.query_keys.should eq ["lang"]
  end

  it "resolves script constants at Page construction and ignores later assignments" do
    app = streamlit_app(<<-PY)
      import streamlit as st
      FILE = "sections/2_Sales.py"
      sales = st.Page(FILE)
      FILE = "other.py"
      st.navigation(["home.py", sales])
      PY
    app.page_scripts.should eq ["sections/2_Sales.py"]
    app.pages.map(&.path).should eq ["", "Sales"]
  end

  it "matches the full Page expression and resolves constant query keys" do
    app = streamlit_app(<<-PY)
      import streamlit as st
      KEY = 'tags'
      st.query_params.get_all(KEY)
      saved = st.Page('목록.py')
      other = st.Page('discard.py').other()
      st.navigation(['home.py', saved, other, st.Page('skip.py').other()])
      PY
    app.pages.map(&.path).should eq ["", "목록"]
    app.query_keys.should eq ["tags"]
  end
end
