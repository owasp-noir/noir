require "file_utils"
require "../../../../spec_helper"
require "../../../../../src/analyzer/analyzers/javascript/express/route_helper_scanner"

private def chain_forwards(source : String) : Array(Analyzer::Javascript::RouteHelperScanner::Forward)
  dir = File.tempname("noir-route-chain")
  Dir.mkdir_p(dir)
  file = File.join(dir, "helpers.js")
  File.write(file, source)
  scanner = Analyzer::Javascript::RouteHelperScanner.new([file], [dir], dir, NoirLogger.new(false, false, false, true))
  scanner.index
  scanner.helpers.values.flat_map(&.values.flat_map(&.forwards))
ensure
  FileUtils.rm_rf(dir) if dir
end

private def summary(forwards)
  forwards.map { |f| {f.verb, f.template, f.line, f.chain} }
end

describe Analyzer::Javascript::RouteHelperScanner do
  it "forwards each verb link of a route chain" do
    forwards = chain_forwards("function resource(app, base, ctl) {\n  app.route(base).get(ctl.list).post(ctl.create);\n  app.route(`${base}/:id`)\n    .put(ctl.update);\n}\n")
    summary(forwards).should eq [{"get", "${base}", 2, true}, {"post", "${base}", 2, true}, {"put", "${base}/:id", 4, true}]
    forwards.first.path_arg.should eq 1
  end

  it "forwards optional route-chain links through the call-site path" do
    forwards = chain_forwards("function resource(app, base, handler) {\n  app.route(`${base}/opt`)?.get(handler);\n}\n")
    summary(forwards).should eq [{"get", "${base}/opt", 2, true}]
  end

  it "forwards route chains with an optional receiver" do
    forwards = chain_forwards("function resource(app, base, handler) {\n  app?.route(`${base}/optional-receiver`).get(handler);\n}\n")
    summary(forwards).should eq [{"get", "${base}/optional-receiver", 2, true}]
  end

  it "keeps direct chains after non-ASCII literals and whitespace" do
    chain_forwards("function resource(app, base, handler) {\n  const label = '🙂';\n\u00A0  app.route(base).get(handler);\n}\n").size.should eq 1
  end

  it "skips a chain with a non-verb link and does not forward all" do
    chain_forwards("function r(app, base, h) {\n  app.route(base).get(h).foo(h).post(h);\n}\n").should be_empty
    summary(chain_forwards("function r(app, base, h) {\n  app.route(base).all(h).get(h);\n}\n")).should eq [{"get", "${base}", 2, true}]
  end

  it "skips a chain whose router or path parameter is reassigned" do
    chain_forwards("function r(app, base, h) {\n  app = express.Router();\n  app.route(base).get(h);\n}\n").should be_empty
    chain_forwards("function r(app, base, h) {\n  base += '/x';\n  app.route(base).get(h);\n}\n").should be_empty
    chain_forwards("function r(app, base, h) {\n  app.route(`${base}/z`).get(h);\n  [base] = ['/y'];\n}\n").should be_empty
    chain_forwards("function r(app, base, h) {\n  app.route(base).get(h);\n  if (h) { var base = '/v'; }\n}\n").should be_empty
    chain_forwards("function r(app, base, h) {\n  if (base === '/a') h();\n  app.route(base).get(h);\n}\n").size.should eq 1
  end

  it "skips a chain with a computed or non-call link" do
    chain_forwards("function r(app, base, h) {\n  app.route(base).get(h)[verb](h);\n}\n").should be_empty
    chain_forwards("function r(app, base, h) {\n  app.route(base).get(h).x;\n}\n").should be_empty
  end

  it "skips chains a nested callback, arrow or block can rebind" do
    chain_forwards("function r(app, base, h) {\n  ['/a'].forEach((base) => {\n    app.route(base).get(h);\n  });\n}\n").should be_empty
    chain_forwards("function r(app, base, h) {\n  ['/a'].forEach((base) => app.route(base).get(h));\n}\n").should be_empty
    chain_forwards("function r(app, base, h) {\n  const f = (base) =>\n    app.route(base).get(h);\n}\n").should be_empty
    chain_forwards("function r(app, base, h) {\n  if (h) {\n    app.route(base).get(h);\n  }\n}\n").should be_empty
  end

  it "does not forward a literal path, an argument-less verb or a non-parameter receiver" do
    chain_forwards("function r(app, base, h) {\n  app.route('/health').get(h);\n}\n").should be_empty
    chain_forwards("function r(app, base, h) {\n  app.route(base).get();\n}\n").should be_empty
    chain_forwards("function r(base, h) {\n  app.route(base).get(h);\n}\n").should be_empty
  end

  it "keeps a verb-call forward's template status beside a plain route chain" do
    dir = File.tempname("noir-route-chain")
    Dir.mkdir_p(dir)
    file = File.join(dir, "helpers.js")
    File.write(file, "function r(app, base, h) {\n  app.get(`${base}/count`, h);\n  app.route(base).get(h);\n}\n")
    scanner = Analyzer::Javascript::RouteHelperScanner.new([file], [dir], dir, NoirLogger.new(false, false, false, true))
    scanner.index
    scanner.template_sites(file).map(&.template).should eq ["${base}/count"]
    scanner.forward_lines(file).should be_empty
    scanner.chain_sites(file).map { |site| {site.line, site.verb, site.template} }.should eq [{3, "GET", "${base}"}]
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
