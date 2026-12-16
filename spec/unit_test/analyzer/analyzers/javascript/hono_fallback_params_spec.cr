require "../../../../spec_helper"
require "../../../../../src/analyzer/analyzers/javascript/hono"

describe "Hono regex fallback parameters" do
  analyzer = Analyzer::Javascript::Hono.new(create_test_options)

  it "collects all request parameters on one line" do
    line = %q(const values = [c.req.query('page'), c.req.queries('tags'), c.req.param('id'), c.req.header('X-Trace')])
    analyzer.line_to_params(line).map { |p| "#{p.param_type}:#{p.name}" }.should eq([
      "query:page", "query:tags", "path:id", "header:X-Trace",
    ])
  end

  it "ignores example calls in strings and comments while keeping real calls" do
    line = %q(const example = "c.req.query('phantom')"; const real = c.req.query('page'); // c.req.header('X-Fake'))
    analyzer.line_to_params(line).map(&.name).should eq(["page"])
  end

  it "keeps body destructuring and cookies alongside query parameters" do
    line = %q(const { name, email } = await c.req.json(); const cookie = getCookie(c, 'session'); const q = c.req.query('page'))
    analyzer.line_to_params(line).map { |p| "#{p.param_type}:#{p.name}" }.sort!.should eq([
      "cookie:session", "json:email", "json:name", "query:page",
    ])
  end
end
