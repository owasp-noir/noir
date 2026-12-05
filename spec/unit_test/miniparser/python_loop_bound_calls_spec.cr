require "spec"
require "../../../src/miniparsers/python_route_extractor_ts"

private alias Extractor = Noir::TreeSitterPythonRouteExtractor

describe "Noir::TreeSitterPythonRouteExtractor.loop_bound_calls" do
  it "unpacks a named table of tuples into one call per row" do
    source = <<-PY
      TABLE = [("/a", ha, ["GET"]), ("/b", hb, {"PUT"})]
      for p, h, m in TABLE:
          app.add_api_route(p, h, methods=m)
      PY
    Extractor.loop_bound_calls(source)[{2, 4}].should eq([
      %(app.add_api_route("/a", ha, methods=["GET"])),
      %(app.add_api_route("/b", hb, methods={"PUT"})),
    ])
  end

  it "reads inline lists, dict items, keywords, f-strings and nested loops" do
    source = <<-PY
      for p in ["/x", "/y"]:
          app.add_api_route(path=p, endpoint=h)
      for k, v in {"/d": hd}.items():
          app.add_api_route(k, v)
      for slug in ["one"]:
          app.add_api_route(f"/s/{slug}", h)
      for ver in ["v1", "v2"]:
          for tail in ["/t"]:
              app.add_api_route("/" + ver + tail, h)
      PY
    calls = Extractor.loop_bound_calls(source)
    calls[{1, 4}].should eq([%(app.add_api_route(path="/x", endpoint=h)), %(app.add_api_route(path="/y", endpoint=h))])
    calls[{3, 4}].should eq([%(app.add_api_route("/d", hd))])
    calls[{5, 4}].should eq([%(app.add_api_route(f"/s/one", h))])
    calls[{8, 8}].should eq([%(app.add_api_route("/" + "v1" + "/t", h)), %(app.add_api_route("/" + "v2" + "/t", h))])
  end

  it "binds each loop to its own table when target names repeat" do
    source = <<-PY
      A = [("/a", ha)]
      B = [("/b", hb)]
      for p, h in A:
          app.add_api_route(p, h)
      for p, h in B:
          app.add_api_route(p, h)
      PY
    calls = Extractor.loop_bound_calls(source)
    calls[{3, 4}].should eq([%(app.add_api_route("/a", ha))])
    calls[{5, 4}].should eq([%(app.add_api_route("/b", hb))])
  end

  it "reads a module table from a function and an imported one through the block" do
    source = <<-PY
      from tables import ROUTES
      LOCAL = [("/l", hl)]
      def register(application):
          for p, h in LOCAL:
              application.add_api_route(p, h)
      for p, h in ROUTES:
          app.add_api_route(p, h)
      PY
    calls = Extractor.loop_bound_calls(source) { |name| name == "ROUTES" ? %([("/i", hi)]) : nil }
    calls[{4, 8}].should eq([%(application.add_api_route("/l", hl))])
    calls[{6, 4}].should eq([%(app.add_api_route("/i", hi))])
  end

  it "keeps each call's iterations when two calls share a row" do
    source = <<-PY
      for q in ["/q1", "/q2"]:
          api.add_api_route(q, hx); admin.add_api_route(q + "/z", hx)
      PY
    calls = Extractor.loop_bound_calls(source)
    calls[{1, 4}].should eq([%(api.add_api_route("/q1", hx)), %(api.add_api_route("/q2", hx))])
    calls[{1, 30}].should eq([%(admin.add_api_route("/q1" + "/z", hx)), %(admin.add_api_route("/q2" + "/z", hx))])
  end

  it "keeps a nested scope and names the loop does not bind as written" do
    source = <<-PY
      for p in ["/a"]:
          app.add_api_route(p, lambda p: p, methods=m)
          m = ["POST"]
      PY
    Extractor.loop_bound_calls(source)[{1, 4}].should eq([%(app.add_api_route("/a", lambda p: p, methods=m))])
  end

  it "leaves a loop unread when it can skip the call, the table changes or a name is rebound" do
    source = <<-PY
      T = [("/a", ha)]
      for p, h in T:
          if p == "/a":
              continue
          app.add_api_route(p, h)
      G = [("/g", hg)]
      G.append(("/h", hh))
      for p, h in G:
          app.add_api_route(p, h)
      for p in ["/r"]:
          p = p + "/x"
          app.add_api_route(p, h)
      def f(T2):
          for p in T2:
              app.add_api_route(p, h)
      for p in make():
          app.add_api_route(p, h)
      PY
    Extractor.loop_bound_calls(source).should be_empty
  end
end

describe "Noir::TreeSitterPythonRouteExtractor.loop_bound_calls (enclosing loops and exits)" do
  it "drops an inner loop's rows when an enclosing loop the call reads is not read" do
    source = <<-PY
      prefix = "/const"
      for prefix in get_prefixes():
          for tail in ["/one", "/two"]:
              app.add_api_route(prefix + tail, ha)
      PY
    Extractor.loop_bound_calls(source).should be_empty
  end

  it "reads an inner loop when the call does not read the enclosing loop" do
    source = <<-PY
      for attempt in range(2):
          for p in ["/a", "/b"]:
              app.add_api_route(p, h)
      PY
    Extractor.loop_bound_calls(source)[{2, 8}].should eq([%(app.add_api_route("/a", h)), %(app.add_api_route("/b", h))])
  end

  it "keeps only the first row when the body exits after the call" do
    source = <<-PY
      ROUTES = [("/brk/a", ha, ["GET"]), ("/brk/b", hb, ["POST"])]
      for p, h, m in ROUTES:
          app.add_api_route(p, h, methods=m)
          break
      def register(application):
          for p in ["/ret/a", "/ret/b"]:
              application.add_api_route(p, h)
              return
      for p in ["/inner/a", "/inner/b"]:
          for q in ["/x", "/y"]:
              app.add_api_route(p + q, h)
          else:
              break
      PY
    calls = Extractor.loop_bound_calls(source)
    calls[{2, 4}].should eq([%(app.add_api_route("/brk/a", ha, methods=["GET"]))])
    calls[{6, 8}].should eq([%(application.add_api_route("/ret/a", h))])
    calls[{10, 8}].should eq([%(app.add_api_route("/inner/a" + "/x", h)), %(app.add_api_route("/inner/a" + "/y", h))])
  end
end

describe "Noir::TreeSitterPythonRouteExtractor.module_table_literal" do
  it "returns a table bound once and only read by loops" do
    Extractor.module_table_literal(%(T = [("/a", h)]\nfor p, x in T:\n    pass\n), "T").should eq(%([("/a", h)]))
  end

  it "refuses a table that is rebound, mutated or bound in a function" do
    Extractor.module_table_literal(%(T = ["/a"]\nT = ["/b"]\n), "T").should be_nil
    Extractor.module_table_literal(%(T = ["/a"]\nT += ["/b"]\n), "T").should be_nil
    Extractor.module_table_literal(%(T = ["/a"]\nT[0] = "/b"\n), "T").should be_nil
    Extractor.module_table_literal(%(def f():\n    T = ["/a"]\n), "T").should be_nil
  end
end
