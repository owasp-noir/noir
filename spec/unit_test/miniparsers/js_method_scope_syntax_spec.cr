require "spec"
require "../../../src/miniparsers/js_request_method_scope"
require "../../../src/miniparsers/js_request_fields"

private def method_scope_keys(body : String)
  source = "export default function handler(req, res) { #{body} }"
  Noir::JSRequestMethodScope.new(source, ["GET", "POST"]).sources("handler.ts")
    .transform_values { |text| Noir::JSRequestFields.new(text).map(&.name) }
end

describe "JavaScript method scope syntax" do
  it "keeps overwritten method branches reachable through local request aliases" do
    check = "if (req.method === 'POST') { req.query.post; } else { req.query.get; }"
    method_scope_keys("const alias = req; const copy = alias; copy.method = 'POST'; #{check}")
      .should eq({"GET" => ["post", "get"], "POST" => ["post", "get"]})
    method_scope_keys("let alias; alias = req; alias['method'] = 'POST'; #{check}")
      .should eq({"GET" => ["post", "get"], "POST" => ["post", "get"]})
  end

  it "preserves large literal-only header handlers and still resolves Unicode constants" do
    source = "export default function handler(req) { #{"req.headers['x-id'];" * 1000} }"
    scopes = Noir::JSRequestMethodScope.new(source, ["GET", "POST"]).sources("handler.ts")
    scopes.should eq({"GET" => source, "POST" => source})
    source = "const 토큰 = 'x-id'; export default function handler(req) { req.headers[토큰]; }"
    scoped = Noir::JSRequestMethodScope.new(source, ["GET"]).sources("handler.ts")["GET"]
    Noir::JSRequestFields.new(scoped).map { |field| {field.name, field.unresolved} }.should eq([{"x-id", false}])
  end

  it "keeps constant key resolution conservative around unrelated indexed uses" do
    source = %q(const TOKEN = 'x-id'; export default function handler(req) { other[TOKEN]; req.headers[TOKEN]; })
    scoped = Noir::JSRequestMethodScope.new(source, ["GET"]).sources("handler.ts")["GET"]
    Noir::JSRequestFields.new(scoped).map { |field| {field.name, field.unresolved} }
      .should eq([{"TOKEN", true}])
  end

  it "resolves constants on quoted header and cookie containers" do
    source = %q(const TOKEN = 'x-id'; const SESSION = 'sid'; export default function handler(req) { req['headers'][TOKEN]; req[`cookies`][SESSION]; })
    scoped = Noir::JSRequestMethodScope.new(source, ["GET"]).sources("handler.ts")["GET"]
    Noir::JSRequestFields.new(scoped).map { |field| {field.type, field.name, field.unresolved} }
      .should eq([{"header", "x-id", false}, {"cookie", "sid", false}])
  end

  it "resolves escaped and static template header constants without guessing dynamic values" do
    source = %q(const TOKEN = `x-\u0069d`; export default function handler(req) { req.headers[TOKEN]; })
    scoped = Noir::JSRequestMethodScope.new(source, ["GET"]).sources("handler.ts")["GET"]
    Noir::JSRequestFields.new(scoped).map { |field| {field.name, field.unresolved} }
      .should eq([{"x-id", false}])
  end

  it "keeps request method overrides conservative through grouped targets" do
    check = "if (req.method === 'POST') { req.query.post; } else { req.query.get; }"
    method_scope_keys("(req).method = 'GET'; #{check}")
      .should eq({"GET" => ["post", "get"], "POST" => ["post", "get"]})
    method_scope_keys("(req)['method'] = 'GET'; #{check}")
      .should eq({"GET" => ["post", "get"], "POST" => ["post", "get"]})
  end

  it "skips unreachable conjunction operands and branches for other methods" do
    method_scope_keys("if (req.method === 'POST' && req.query.enabled) { req.query.post; } else { req.query.other; }")
      .should eq({"GET" => ["other"], "POST" => ["enabled", "post", "other"]})
  end

  it "follows renamed destructured request method aliases" do
    method_scope_keys("const { method: verb } = req; if (verb === 'POST') { req.query.post; } else { req.query.get; }")
      .should eq({"GET" => ["get"], "POST" => ["post"]})
    method_scope_keys("const { 'method': verb } = req; if (verb === 'POST') { req.query.post; } else { req.query.get; }")
      .should eq({"GET" => ["get"], "POST" => ["post"]})
  end

  it "recognizes bracket spaced and grouped request method references" do
    method_scope_keys("if ((req)['method'] === 'POST') { req.query.post; } else { req.query.get; }")
      .should eq({"GET" => ["get"], "POST" => ["post"]})
    method_scope_keys("const verb = (req . method); if (verb === 'POST') { req.query.post; } else { req.query.get; }")
      .should eq({"GET" => ["get"], "POST" => ["post"]})
  end

  it "scopes reversed equality tests without depending on literal order" do
    method_scope_keys("if ('POST' === req.method) { req.query.post; } else { req.query.get; }")
      .should eq({"GET" => ["get"], "POST" => ["post"]})
  end

  it "keeps scoping after known non-method request writes and stops for unknown keys" do
    check = "if (req.method === 'POST') { req.query.post; } else { req.query.get; }"
    method_scope_keys("req['body'] = local; #{check}")
      .should eq({"GET" => ["get"], "POST" => ["post"]})
    method_scope_keys("req[key] = local; #{check}")
      .should eq({"GET" => ["post", "get"], "POST" => ["post", "get"]})
  end

  it "keeps method scoping after writes to unrelated object methods" do
    method_scope_keys("other.method = 'GET'; if (req.method === 'POST') { req.query.post; } else { req.query.get; }")
      .should eq({"GET" => ["get"], "POST" => ["post"]})
  end

  it "decodes static template and escaped method tests and switch labels" do
    method_scope_keys(%q(if (req.method === `P\x4fST`) { req.query.post; } else { req.query.get; }))
      .should eq({"GET" => ["get"], "POST" => ["post"]})
    method_scope_keys(%q(switch (req.method) { case `G\x45T`: req.query.get; break; case 'POST': req.query.post; break; }))
      .should eq({"GET" => ["get"], "POST" => ["post"]})
  end
end
