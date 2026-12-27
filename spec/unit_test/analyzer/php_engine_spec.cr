require "../../spec_helper"
require "../../../src/models/code_locator"
require "../../../src/analyzer/engines/php_engine"

class PhpEngineSpecHarness < Analyzer::Php::PhpEngine
  def analyze_file(path : String) : Array(Endpoint)
    [] of Endpoint
  end

  def method_body_after(content : String, start_pos : Int32) : Tuple(String, Int32)?
    extract_php_method_body_after(content, start_pos)
  end

  # Exposes the protected helper so the spec below can lock in the
  # `$var` / `{$var}` / `${var}` → `{var}` rewrite without going
  # through a full Laravel route scan.
  def interpolate(path : String) : String
    normalize_php_interpolation(path)
  end

  def project_root_for(path : String) : String
    composer_project_root(path)
  end

  def request_params(body : String) : Array(Param)
    illuminate_request_params(body)
  end

  def superglobal_reads(body : String) : Array(Tuple(String, String))
    lexer = Noir::PhpLexer.new(body, php_mode: true)
    reads = [] of Tuple(String, String)
    each_superglobal_read(body, lexer) { |source, name| reads << {source, name} }
    reads
  end

  def json_keys(body : String, variables : Array(String)) : Array(String)
    lexer = Noir::PhpLexer.new(body, php_mode: true)
    php_json_keys(body, variables, lexer)
  end

  def executable_match(content : String, pattern : Regex) : String?
    offsets = Noir::CharOffsets.new(content)
    lexer = Noir::PhpLexer.new(content)
    match = next_php_code_match(offsets, lexer, pattern, 0)
    match.try { |found| offsets.slice(offsets.begin(found), offsets.end(found)) }
  end
end

describe Analyzer::Php::PhpEngine do
  it "extracts method bodies without treating strings or comments as braces" do
    content = <<-PHP
      <?php
      class DemoController {
          #[Route('/demo')]
          public function show(): JsonResponse
          {
              $literal = "{";
              /* } */
              if ($literal) {
                  return $this->json($literal);
              }
          }
      }
      PHP

    route_start = content.index("#[Route")
    route_start.should_not be_nil

    method_body = route_start ? PhpEngineSpecHarness.new(create_test_options).method_body_after(content, route_start) : nil
    method_body.should_not be_nil
    if method_body
      body, start_line = method_body
      start_line.should eq(5)
      body.should contain("$this->json")
      body.should_not contain("class DemoController")
    end
  end

  it "skips route-shaped strings and heredocs when locating executable PHP matches" do
    content = <<-PHP
      <?php
      $label = "méthode";
      $literal = '$router->get("/from-string", "Fake@show");';
      $doc = <<<'ROUTES'
      $router->get("/from-heredoc", "Fake@show");
      ROUTES;
      $router->get('/real', 'Real@show');
      PHP

    match = PhpEngineSpecHarness.new(create_test_options).executable_match(content, /\$router->get\s*\(\s*['"][^'"]+['"]\s*,/)
    match.should_not be_nil
    if found = match
      found.should contain("'/real'")
    end
  end

  # Pre-fix, PHP double-quoted-string interpolation leaked the
  # `$` / `${}` / `{$}` characters into the rendered URL. Each
  # shape now normalises to `{name}` so the path-parameter
  # extractor recognises it.
  it "rewrites $var, {$var}, ${var} interpolation into {var}" do
    harness = PhpEngineSpecHarness.new(create_test_options)
    harness.interpolate("/api/{$VERSION}/items").should eq("/api/{VERSION}/items")
    harness.interpolate("/api/${VERSION}/items").should eq("/api/{VERSION}/items")
    harness.interpolate("/api/$VERSION/items").should eq("/api/{VERSION}/items")
    # Plain text and existing braces stay untouched.
    harness.interpolate("/static/path").should eq("/static/path")
    harness.interpolate("/items/{id}").should eq("/items/{id}")
  end

  it "reads validation rule keys but not custom-message keys" do
    body = <<-PHP
      $request->validate(['title' => 'required', 'author.name' => 'string'], ['required' => 'Missing :attribute']);
      $this->validate($request, ['tags' => 'array']);
      Validator::make($request->only(['ignored']), ['slug' => 'alpha_dash'], ['slug.alpha_dash' => 'Bad slug']);
      // $request->validate(['commented' => 'required']);
      PHP

    names = PhpEngineSpecHarness.new(create_test_options).request_params(body).map(&.name)
    # `ignored` is read by `$request->only(...)`, not taken for a rule key.
    names.should eq(["ignored", "title", "author", "tags", "slug"])
  end

  it "reads superglobals across long multiline calls but ignores strings and comments" do
    body = <<-PHP
      $example = '$_GET["quoted"]';
      // $_POST['commented']
      $_GET
      [
        'real'
      ];
      filter_input(
        INPUT_POST,










        'submitted'
      );
      PHP

    PhpEngineSpecHarness.new(create_test_options).superglobal_reads(body).should eq([
      {"GET", "real"},
      {"POST", "submitted"},
    ])
  end

  it "decodes PHP quotes and slash pairs without ending a key early" do
    body = <<-PHP
      echo $_GET["user's"], $_COOKIE['a"b'], $_POST['can\\'t'], $_GET['x\\\\y'];
      echo $_GET['unchanged\\path'], $_GET["cost\\$usd"], $_GET["dynamic.$id"];
      PHP
    PhpEngineSpecHarness.new(create_test_options).superglobal_reads(body).should eq([
      {"GET", "user's"}, {"COOKIE", "a\"b"}, {"POST", "can't"}, {"GET", "x\\y"},
      {"GET", "unchanged\\path"}, {"GET", "cost$usd"},
    ])
  end

  it "distinguishes plain writes and class fields from reads, comparisons and updates" do
    body = <<-PHP
      $_POST['default'] = 1;
      echo Config:: $_GET['setting'], $$_GET['field'];
      $_GET['count'] += 1;
      $_GET['missing'] ??= '';
      $same = $_GET['left'] === $_GET['right'];
      $map = [$_GET['key'] => true];
      PHP
    PhpEngineSpecHarness.new(create_test_options).superglobal_reads(body).should eq(
      %w[count missing left right key].map { |name| {"GET", name} }
    )
  end

  it "accepts global filter functions, presence tests and named arguments" do
    body = <<-'PHP'
      echo '검색';
      FILTER_INPUT(INPUT_GET, 'upper');
      \filter_input(\INPUT_GET, 'global', FILTER_VALIDATE_INT);
      filter_input(type: INPUT_POST, var_name: 'submitted');
      filter_input(var_name: 'order', type: INPUT_GET);
      filter_has_var(INPUT_COOKIE, 'remember');
      PHP
    PhpEngineSpecHarness.new(create_test_options).superglobal_reads(body).should eq([
      {"GET", "upper"}, {"GET", "global"}, {"POST", "submitted"},
      {"GET", "order"}, {"COOKIE", "remember"},
    ])
  end

  it "rejects filter lookalikes and partially literal arguments" do
    body = <<-'PHP'
      my_filter_input(INPUT_GET, 'prefix');
      $obj-> filter_input(INPUT_GET, 'method');
      Foo::filter_input(INPUT_GET, 'static');
      Other\filter_input(INPUT_GET, 'namespace');
      $filter_input(INPUT_GET, 'variable');
      filter_input(INPUT_GET, 'prefix' . $id);
      filter_input(INPUT_GET, "with.$suffix");
      filter_has_var(INPUT_POST, 'prefix' . $id);
      PHP
    PhpEngineSpecHarness.new(create_test_options).superglobal_reads(body).should be_empty
  end

  it "uses only static first-level JSON reads, including nullsafe properties" do
    body = <<-PHP
      echo "검색";
      echo $data["key.$i"], $data["key.\\$i"], $data['a]b'];
      echo $data?->field, $data?->method(), $data->other();
      $data['default'] = 1;
      $data->status = false;
      echo $data['nested']['inner'];
      PHP
    PhpEngineSpecHarness.new(create_test_options).json_keys(body, ["data"]).should eq(["key.$i", "a]b", "field", "nested"])
  end

  it "scans decoded JSON variables once and preserves per-variable key order" do
    body = <<-PHP
      $note = 'é';
      $second['alpha'];
      $first['alpha'];
      $second['beta'];
      $first->gamma;
      $second->delta;
      $first['alpha'];
      $example = '$first->quoted';
      $first->toArray();
      PHP

    PhpEngineSpecHarness.new(create_test_options).json_keys(body, ["first", "second"]).should eq([
      "alpha",
      "gamma",
      "beta",
      "delta",
    ])
  end

  it "finds the nearest Composer root and respects path boundaries" do
    base = File.tempname("php_composer_roots")
    app = File.join(base, "app")
    nested = File.join(app, "packages", "api")
    sibling = File.join(base, "app2")

    CodeLocator.instance.clear_all
    [app, nested, sibling].each do |root|
      CodeLocator.instance.register_file(File.join(root, "composer.json"), "{}")
    end

    analyzer = PhpEngineSpecHarness.new(create_test_options)
    analyzer.project_root_for(File.join(nested, "src", "Controller.php")).should eq(nested)
    analyzer.project_root_for(File.join(app, "routes", "api.php")).should eq(app)
    analyzer.project_root_for(File.join(sibling, "routes", "api.php")).should eq(sibling)
    analyzer.project_root_for(File.join(base, "app3", "routes", "api.php")).should eq("")
  ensure
    CodeLocator.instance.clear_all
  end

  it "resolves Composer roots in a large monorepo by walking path ancestors" do
    base = File.tempname("php_composer_monorepo")
    roots = (0...12).map { |index| File.join(base, "apps", "app#{index}") }

    CodeLocator.instance.clear_all
    roots.each do |root|
      CodeLocator.instance.register_file(File.join(root, "composer.json"), "{}")
    end

    analyzer = PhpEngineSpecHarness.new(create_test_options)
    analyzer.project_root_for(File.join(roots.last, "routes", "api.php")).should eq(roots.last)
    analyzer.project_root_for(File.join(base, "apps", "app12", "routes", "api.php")).should eq("")
  ensure
    CodeLocator.instance.clear_all
  end
end
